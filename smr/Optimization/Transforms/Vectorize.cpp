#include "Passes.hpp"
#include "clang/CIR/Dialect/IR/CIRDialect.h"
#include "mlir/IR/BuiltinOps.h"
#include "mlir/IR/IRMapping.h"
#include "mlir/Interfaces/SideEffectInterfaces.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/ADT/StringSwitch.h"
#include "mlir/IR/IRMapping.h"

namespace optimization {
namespace {

/// An operation of the same kind as Op that computes Type from Operands.
mlir::Operation *createLike(mlir::OpBuilder &Builder, mlir::Location Loc,
                            mlir::Operation *Op, mlir::Type Type,
                            mlir::ValueRange Operands) {
  mlir::OperationState State(Loc, Op->getName());
  State.addOperands(Operands);
  State.addTypes(Type);
  return Builder.create(State);
}

bool isSupportedVectorElemType(mlir::Type Ty) {
  if (mlir::isa<cir::SingleType, cir::DoubleType>(Ty))
    return true;
  if (auto IntTy = mlir::dyn_cast<cir::IntType>(Ty)) {
    unsigned W = IntTy.getWidth();
    return W == 8 || W == 16 || W == 32 || W == 64;
  }
  return false;
}

unsigned getScalarByteAlignment(mlir::Type ElemTy) {
  if (mlir::isa<cir::SingleType>(ElemTy))
    return 4;
  if (mlir::isa<cir::DoubleType>(ElemTy))
    return 8;
  if (auto IntTy = mlir::dyn_cast<cir::IntType>(ElemTy))
    return IntTy.getWidth() / 8;
  return 4;
}

bool isSupportedVectorIntrinsic(cir::LLVMIntrinsicCallOp Intr) {
  return llvm::StringSwitch<bool>(Intr.getIntrinsicName())
      .Cases({"fma", "fmaf", "sqrt", "sqrtf", "fabs", "fabsf"}, true)
      .Default(false);
}

bool isInvariantInLoop(mlir::Value V, cir::ForOp ForOp) {
  mlir::Operation *Def = V.getDefiningOp();
  if (!Def)
    return !ForOp->isAncestor(V.getParentRegion()->getParentOp());
  if (!ForOp->isAncestor(Def))
    return true;
  if (auto Load = mlir::dyn_cast<cir::LoadOp>(Def)) {
    if (Load.getIsVolatile())
      return false;
    if (auto Slot = Load.getAddr().getDefiningOp<cir::AllocaOp>()) {
      bool Written = false;
      ForOp->walk([&](cir::StoreOp Store) {
        if (Store.getAddr() == Slot)
          Written = true;
      });
      return !Written;
    }
    return false;
  }
  if (Def->getNumRegions() == 0 && mlir::isPure(Def)) {
    return llvm::all_of(Def->getOperands(), [&](mlir::Value Operand) {
      return isInvariantInLoop(Operand, ForOp);
    });
  }
  return false;
}

static mlir::Block *getFuncEntryBlock(mlir::OpBuilder &B) {
  mlir::Operation *Parent = B.getInsertionBlock()->getParentOp();
  auto Func = llvm::dyn_cast<cir::FuncOp>(Parent);
  if (!Func)
    Func = Parent->getParentOfType<cir::FuncOp>();
  return Func ? &Func.getBody().front() : nullptr;
}

struct SecondaryIV {
  mlir::Value Slot;
  cir::IntType Type;
  cir::StoreOp StepStore;
  cir::LoadOp StepLoad;
  mlir::Operation *StepOp;
  mlir::Operation *StepConst;
  mlir::Value RuntimeStep;
  bool InStepBlock = false;
};

std::optional<SecondaryIV>
matchSecondaryIV(cir::StoreOp Store, cir::ForOp ForOp,
                 mlir::Value PrimaryIVSlot,
                 const llvm::DenseMap<mlir::Value, unsigned> &SlotStoreCount,
                 bool InStepBlock) {
  auto Slot = Store.getAddr().getDefiningOp<cir::AllocaOp>();
  if (!Slot || ForOp->isAncestor(Slot) || Slot.getResult() == PrimaryIVSlot)
    return std::nullopt;

  auto It = SlotStoreCount.find(Slot.getResult());
  if (It == SlotStoreCount.end() || It->second != 1)
    return std::nullopt;

  mlir::Value Val = Store.getValue();
  auto IntTy = mlir::dyn_cast<cir::IntType>(Val.getType());
  if (!IntTy)
    return std::nullopt;

  if (auto Inc = Val.getDefiningOp<cir::IncOp>()) {
    auto Load = Inc.getInput().getDefiningOp<cir::LoadOp>();
    if (Load && !Load.getIsVolatile() && Load.getAddr() == Slot.getResult() &&
        Load->getBlock() == Store->getBlock() &&
        Load->isBeforeInBlock(Store) && Inc->getBlock() == Store->getBlock()) {
      return SecondaryIV{Slot.getResult(),   IntTy,       Store,  Load,
                         Inc.getOperation(), nullptr,     nullptr,
                         InStepBlock};
    }
    return std::nullopt;
  }

  if (auto Add = Val.getDefiningOp<cir::AddOp>()) {
    auto checkAdd = [&](mlir::Value MaybeLoad,
                        mlir::Value MaybeStep) -> std::optional<SecondaryIV> {
      auto Load = MaybeLoad.getDefiningOp<cir::LoadOp>();
      if (!Load || Load.getIsVolatile() || Load.getAddr() != Slot.getResult())
        return std::nullopt;
      if (Load->getBlock() != Store->getBlock() ||
          !Load->isBeforeInBlock(Store) || Add->getBlock() != Store->getBlock())
        return std::nullopt;

      if (auto Const = MaybeStep.getDefiningOp<cir::ConstantOp>()) {
        auto IntAttr = mlir::dyn_cast<cir::IntAttr>(Const.getValue());
        if (!IntAttr || IntAttr.getValue() != 1)
          return std::nullopt;
        return SecondaryIV{Slot.getResult(),   IntTy,
                           Store,              Load,
                           Add.getOperation(), Const.getOperation(),
                           nullptr,            InStepBlock};
      }

      if (MaybeStep.getType() == IntTy && isInvariantInLoop(MaybeStep, ForOp)) {
        return SecondaryIV{Slot.getResult(),   IntTy,     Store,     Load,
                           Add.getOperation(), nullptr,   MaybeStep,
                           InStepBlock};
      }
      return std::nullopt;
    };
    if (auto Res = checkAdd(Add.getLhs(), Add.getRhs()))
      return Res;
    if (auto Res = checkAdd(Add.getRhs(), Add.getLhs()))
      return Res;
  }

  return std::nullopt;
}

struct ContiguousAccess {
  mlir::Value BasePtr;
  llvm::SmallVector<mlir::Value, 2> InvariantOffsets;
  llvm::SmallVector<mlir::Value, 2> RuntimeUnitStrides;
  int64_t ConstOffset = 0;
  mlir::Value IVSlot;
  cir::IntType IVType;
  mlir::Type StrideType;

  bool isSameAccess(const ContiguousAccess &Other) const {
    return BasePtr == Other.BasePtr && IVSlot == Other.IVSlot &&
           ConstOffset == Other.ConstOffset &&
           InvariantOffsets == Other.InvariantOffsets;
  }
};

std::optional<ContiguousAccess>
matchContiguousAccess(mlir::Value Addr, mlir::Value PrimaryIVSlot,
                      cir::IntType PrimaryIVType,
                      llvm::ArrayRef<SecondaryIV> SecondaryIVs,
                      const llvm::DenseMap<mlir::Value, mlir::Value> &ScratchDefs,
                      cir::ForOp ForOp,
                      llvm::SmallVectorImpl<mlir::Operation *> *MatchedOps =
                          nullptr) {
  auto PtrStride = Addr.getDefiningOp<cir::PtrStrideOp>();
  if (!PtrStride)
    return std::nullopt;

  mlir::Value Base = PtrStride.getBase();
  if (!isInvariantInLoop(Base, ForOp))
    return std::nullopt;

  mlir::Value Stride = PtrStride.getStride();
  mlir::Type StrideTy = Stride.getType();
  if (!mlir::isa<cir::IntType>(StrideTy))
    return std::nullopt;

  ContiguousAccess Access;
  Access.BasePtr = Base;
  Access.StrideType = StrideTy;

  llvm::SmallVector<mlir::Operation *, 8> LocalOps;
  LocalOps.push_back(PtrStride.getOperation());

  auto matchAffineStride = [&](auto &Self, mlir::Value V) -> bool {
    if (auto Cast = V.getDefiningOp<cir::CastOp>()) {
      if (Cast.getKind() != cir::CastKind::integral)
        return false;
      auto DstTy = mlir::dyn_cast<cir::IntType>(Cast.getType());
      auto SrcTy = mlir::dyn_cast<cir::IntType>(Cast.getSrc().getType());
      if (!DstTy || !SrcTy || DstTy.getWidth() < SrcTy.getWidth())
        return false;
      LocalOps.push_back(Cast.getOperation());
      return Self(Self, Cast.getSrc());
    }

    if (auto Add = V.getDefiningOp<cir::AddOp>()) {
      if (isInvariantInLoop(Add.getLhs(), ForOp)) {
        LocalOps.push_back(Add.getOperation());
        Access.InvariantOffsets.push_back(Add.getLhs());
        return Self(Self, Add.getRhs());
      }
      if (isInvariantInLoop(Add.getRhs(), ForOp)) {
        LocalOps.push_back(Add.getOperation());
        Access.InvariantOffsets.push_back(Add.getRhs());
        return Self(Self, Add.getLhs());
      }
      return false;
    }

    if (auto Mul = V.getDefiningOp<cir::MulOp>()) {
      auto checkMul = [&](mlir::Value MaybeInc, mlir::Value MaybeIV) -> bool {
        if (!isInvariantInLoop(MaybeInc, ForOp))
          return false;
        size_t SavedOps = LocalOps.size();
        size_t SavedOffs = Access.InvariantOffsets.size();
        size_t SavedStrides = Access.RuntimeUnitStrides.size();

        if (auto Const = MaybeInc.getDefiningOp<cir::ConstantOp>()) {
          auto IntAttr = mlir::dyn_cast<cir::IntAttr>(Const.getValue());
          if (!IntAttr || IntAttr.getValue() != 1)
            return false;
          LocalOps.push_back(Mul.getOperation());
          if (Self(Self, MaybeIV))
            return true;
        } else if (mlir::isa<cir::IntType>(MaybeInc.getType())) {
          LocalOps.push_back(Mul.getOperation());
          Access.RuntimeUnitStrides.push_back(MaybeInc);
          if (Self(Self, MaybeIV))
            return true;
        }

        LocalOps.truncate(SavedOps);
        Access.InvariantOffsets.truncate(SavedOffs);
        Access.RuntimeUnitStrides.truncate(SavedStrides);
        return false;
      };
      return checkMul(Mul.getLhs(), Mul.getRhs()) ||
             checkMul(Mul.getRhs(), Mul.getLhs());
    }

    if (auto Load = V.getDefiningOp<cir::LoadOp>()) {
      if (Load.getIsVolatile())
        return false;
      if (auto It = ScratchDefs.find(Load.getAddr()); It != ScratchDefs.end()) {
        LocalOps.push_back(Load.getOperation());
        return Self(Self, It->second);
      }
      if (Load.getAddr() == PrimaryIVSlot) {
        Access.IVSlot = PrimaryIVSlot;
        Access.IVType = PrimaryIVType;
        Access.ConstOffset = 0;
        LocalOps.push_back(Load.getOperation());
        return true;
      }
      for (const SecondaryIV &SecIV : SecondaryIVs) {
        if (Load.getAddr() == SecIV.Slot) {
          if (SecIV.InStepBlock) {
            Access.IVSlot = SecIV.Slot;
            Access.IVType = SecIV.Type;
            Access.ConstOffset = 0;
            LocalOps.push_back(Load.getOperation());
            return true;
          }
          if (Load->getBlock() != SecIV.StepStore->getBlock())
            return false;
          Access.IVSlot = SecIV.Slot;
          Access.IVType = SecIV.Type;
          Access.ConstOffset = Load->isBeforeInBlock(SecIV.StepStore) ? 0 : 1;
          LocalOps.push_back(Load.getOperation());
          return true;
        }
      }
      return false;
    }

    if (mlir::Operation *Def = V.getDefiningOp()) {
      for (const SecondaryIV &SecIV : SecondaryIVs) {
        if (!SecIV.InStepBlock && Def == SecIV.StepOp) {
          Access.IVSlot = SecIV.Slot;
          Access.IVType = SecIV.Type;
          Access.ConstOffset = 1;
          return true;
        }
      }
    }

    return false;
  };

  if (!matchAffineStride(matchAffineStride, Stride))
    return std::nullopt;

  if (MatchedOps)
    MatchedOps->append(LocalOps.begin(), LocalOps.end());
  return Access;
}

struct CanonicalForInfo {
  mlir::Value IVSlot;
  cir::IntType IVType;
  cir::CmpOp CondCmp;
  mlir::Value Bound;
  cir::StoreOp PrimaryStepStore;
  mlir::Value RuntimeStep;
};

std::optional<CanonicalForInfo> analyzeCanonicalFor(cir::ForOp ForOp) {
  if (!ForOp.getCond().hasOneBlock() || !ForOp.getBody().hasOneBlock() ||
      !ForOp.getStep().hasOneBlock())
    return std::nullopt;

  mlir::Block &CondBlock = ForOp.getCond().front();
  mlir::Block &StepBlock = ForOp.getStep().front();

  mlir::Operation *CondTerm = CondBlock.getTerminator();
  if (CondTerm->getNumOperands() != 1)
    return std::nullopt;
  auto Cmp = CondTerm->getOperand(0).getDefiningOp<cir::CmpOp>();
  if (!Cmp || (Cmp.getKind() != cir::CmpOpKind::lt &&
               Cmp.getKind() != cir::CmpOpKind::le))
    return std::nullopt;

  auto CondIVLoad = Cmp.getLhs().getDefiningOp<cir::LoadOp>();
  if (!CondIVLoad || CondIVLoad.getIsVolatile())
    return std::nullopt;

  mlir::Value IVSlot = CondIVLoad.getAddr();
  auto IVSlotOp = IVSlot.getDefiningOp<cir::AllocaOp>();
  if (!IVSlotOp || ForOp->isAncestor(IVSlotOp))
    return std::nullopt;

  auto IVTy = mlir::dyn_cast<cir::IntType>(CondIVLoad.getType());
  if (!IVTy || !IVTy.isSigned())
    return std::nullopt;

  mlir::Value Bound = Cmp.getRhs();
  if (!isInvariantInLoop(Bound, ForOp))
    return std::nullopt;

  cir::StoreOp StepStore = nullptr;
  for (mlir::Operation &Op : StepBlock.without_terminator()) {
    if (auto Store = mlir::dyn_cast<cir::StoreOp>(&Op)) {
      if (Store.getAddr() == IVSlot) {
        if (StepStore)
          return std::nullopt;
        StepStore = Store;
      }
    }
  }
  if (!StepStore)
    return std::nullopt;

  bool ValidStep = false;
  mlir::Value RuntimeStep = nullptr;
  if (auto Inc = StepStore.getValue().getDefiningOp<cir::IncOp>()) {
    if (auto Load = Inc.getInput().getDefiningOp<cir::LoadOp>())
      ValidStep = (!Load.getIsVolatile() && Load.getAddr() == IVSlot);
  } else if (auto Add = StepStore.getValue().getDefiningOp<cir::AddOp>()) {
    auto checkStepAdd = [&](mlir::Value MaybeLoad,
                            mlir::Value MaybeStep) -> bool {
      auto Load = MaybeLoad.getDefiningOp<cir::LoadOp>();
      if (!Load || Load.getIsVolatile() || Load.getAddr() != IVSlot)
        return false;
      if (auto Const = MaybeStep.getDefiningOp<cir::ConstantOp>()) {
        auto IntAttr = mlir::dyn_cast<cir::IntAttr>(Const.getValue());
        return IntAttr && IntAttr.getValue() == 1;
      }
      if (MaybeStep.getType() == IVTy && isInvariantInLoop(MaybeStep, ForOp)) {
        RuntimeStep = MaybeStep;
        return true;
      }
      return false;
    };
    ValidStep = checkStepAdd(Add.getLhs(), Add.getRhs()) ||
                checkStepAdd(Add.getRhs(), Add.getLhs());
  }
  if (!ValidStep)
    return std::nullopt;

  return CanonicalForInfo{IVSlot, IVTy, Cmp, Bound, StepStore, RuntimeStep};
}

mlir::Value
hoistInvariantBefore(mlir::Value V, mlir::Operation *InsertBefore,
                     cir::ForOp ForOp, mlir::OpBuilder &Builder,
                     llvm::DenseMap<mlir::Value, mlir::Value> &Cache) {
  if (auto It = Cache.find(V); It != Cache.end())
    return It->second;
  mlir::Operation *Def = V.getDefiningOp();
  if (!Def || !ForOp->isAncestor(Def)) {
    Cache[V] = V;
    return V;
  }

  mlir::IRMapping Map;
  for (mlir::Value Operand : Def->getOperands()) {
    Map.map(Operand, hoistInvariantBefore(Operand, InsertBefore, ForOp, Builder,
                                          Cache));
  }
  mlir::OpBuilder::InsertionGuard Guard(Builder);
  Builder.setInsertionPoint(InsertBefore);
  mlir::Operation *Cloned = Builder.clone(*Def, Map);
  mlir::Value Res =
      Cloned->getResult(mlir::cast<mlir::OpResult>(V).getResultNumber());
  Cache[V] = Res;
  return Res;
}

llvm::SmallVector<mlir::Value, 4> collectRuntimeUnitIncs(
    const CanonicalForInfo &Info, llvm::ArrayRef<SecondaryIV> SecondaryIVs,
    const std::optional<ContiguousAccess> &StoreAccess,
    const llvm::DenseMap<mlir::Operation *, ContiguousAccess> &ReadAccesses,
    mlir::Block &BodyBlock) {
  llvm::SmallVector<mlir::Value, 4> Result;
  llvm::SmallPtrSet<mlir::Value, 4> SeenValues;
  llvm::SmallPtrSet<mlir::Value, 4> SeenAllocaSlots;

  auto addInc = [&](mlir::Value V) {
    if (!V)
      return;
    while (auto Cast = V.getDefiningOp<cir::CastOp>()) {
      if (Cast.getKind() != cir::CastKind::integral)
        break;
      auto DstTy = mlir::dyn_cast<cir::IntType>(Cast.getType());
      auto SrcTy = mlir::dyn_cast<cir::IntType>(Cast.getSrc().getType());
      if (!DstTy || !SrcTy || SrcTy.getWidth() < 2 ||
          DstTy.getWidth() < SrcTy.getWidth())
        break;
      V = Cast.getSrc();
    }
    if (auto Load = V.getDefiningOp<cir::LoadOp>()) {
      if (Load.getAddr().getDefiningOp<cir::AllocaOp>()) {
        if (!SeenAllocaSlots.insert(Load.getAddr()).second)
          return;
        Result.push_back(V);
        return;
      }
    }
    if (SeenValues.insert(V).second)
      Result.push_back(V);
  };

  addInc(Info.RuntimeStep);
  for (const SecondaryIV &SecIV : SecondaryIVs)
    addInc(SecIV.RuntimeStep);
  if (StoreAccess) {
    for (mlir::Value Inc : StoreAccess->RuntimeUnitStrides)
      addInc(Inc);
  }
  for (mlir::Operation &Op : BodyBlock.without_terminator()) {
    if (auto It = ReadAccesses.find(&Op); It != ReadAccesses.end()) {
      for (mlir::Value Inc : It->second.RuntimeUnitStrides)
        addInc(Inc);
    }
  }
  return Result;
}

struct ElementwiseStore {
  cir::StoreOp Store;
  ContiguousAccess Access;
};

bool isInvariantAddr(mlir::Value V, cir::ForOp ForOp) {
  if (isInvariantInLoop(V, ForOp))
    return true;
  if (auto PS = V.getDefiningOp<cir::PtrStrideOp>())
    return isInvariantAddr(PS.getBase(), ForOp) &&
           isInvariantInLoop(PS.getStride(), ForOp);
  if (auto Cast = V.getDefiningOp<cir::CastOp>())
    return isInvariantAddr(Cast.getSrc(), ForOp);
  return false;
}

// Strip ptr_stride/cast to identify the underlying pointer source (using the
// alloca slot when loaded from a parameter alloca like %x, %mean, %variance).
mlir::Value getRootPtrIdentity(mlir::Value Addr) {
  while (true) {
    if (auto PS = Addr.getDefiningOp<cir::PtrStrideOp>()) {
      Addr = PS.getBase();
      continue;
    }
    if (auto Cast = Addr.getDefiningOp<cir::CastOp>()) {
      Addr = Cast.getSrc();
      continue;
    }
    break;
  }
  if (auto Load = Addr.getDefiningOp<cir::LoadOp>()) {
    if (Load.getAddr().getDefiningOp<cir::AllocaOp>())
      return Load.getAddr();
  }
  return Addr;
}

bool isPureMathOp(mlir::Operation *Op) {
  if (!Op || Op->getNumResults() != 1 ||
      !mlir::isa<cir::FPTypeInterface>(Op->getResult(0).getType()))
    return false;
  if (auto Call = mlir::dyn_cast<cir::CallOp>(Op)) {
    auto Callee = Call.getCallee();
    if (!Callee)
      return false;
    return *Callee == "sqrt" || *Callee == "sqrtf" || *Callee == "pow" ||
           *Callee == "powf" || *Callee == "fabs" || *Callee == "fabsf" ||
           *Callee == "exp" || *Callee == "expf" || *Callee == "log" ||
           *Callee == "logf";
  }
  if (auto Intr = mlir::dyn_cast<cir::LLVMIntrinsicCallOp>(Op))
    return isSupportedVectorIntrinsic(Intr);
  return Op->getName().getStringRef() == "cir.sqrt";
}

bool matchPowOp(mlir::Operation *Op, mlir::Value &Base, mlir::Value &Exp) {
  if (!Op || Op->getNumResults() != 1 || Op->getNumOperands() != 2 ||
      !mlir::isa<cir::FPTypeInterface>(Op->getResult(0).getType()))
    return false;
  if (auto Call = mlir::dyn_cast<cir::CallOp>(Op)) {
    auto Callee = Call.getCallee();
    if (!Callee || (*Callee != "pow" && *Callee != "powf"))
      return false;
    Base = Call->getOperand(0);
    Exp = Call->getOperand(1);
    return true;
  }
  if (auto Intr = mlir::dyn_cast<cir::LLVMIntrinsicCallOp>(Op)) {
    llvm::StringRef Name = Intr.getIntrinsicName();
    if (Name != "pow" && !Name.starts_with("llvm.pow"))
      return false;
    Base = Intr->getOperand(0);
    Exp = Intr->getOperand(1);
    return true;
  }
  return false;
}

bool isConstTwoFP(mlir::Value V) {
  while (auto Cast = V.getDefiningOp<cir::CastOp>()) {
    if (Cast.getKind() != cir::CastKind::floating &&
        Cast.getKind() != cir::CastKind::int_to_float)
      return false;
    V = Cast.getSrc();
  }
  if (auto Const = V.getDefiningOp<cir::ConstantOp>()) {
    if (auto FP = mlir::dyn_cast<cir::FPAttr>(Const.getValue()))
      return FP.getValue().isExactlyValue(2.0);
    if (auto Int = mlir::dyn_cast<cir::IntAttr>(Const.getValue()))
      return Int.getValue() == 2;
  }
  return false;
}



// Elementwise floating-point vector cast (extract -> scalar cast -> vec.create).
// Safe across CIR versions regardless of whether cir.cast(floating) accepts
// vector types directly; LLVM folds this into vector fpext/fptrunc.
mlir::Value emitVecFloatCast(mlir::OpBuilder &B, mlir::Location Loc,
                             cir::IntType IdxTy, mlir::Value SrcVec,
                             mlir::Type DstElemTy, unsigned VF) {
  auto SrcVecTy = mlir::cast<cir::VectorType>(SrcVec.getType());
  mlir::Type SrcElemTy = SrcVecTy.getElementType();
  auto DstVecTy = cir::VectorType::getFixed(DstElemTy, VF);
  llvm::SmallVector<mlir::Value, 8> Lanes;
  Lanes.reserve(VF);
  for (unsigned K = 0; K < VF; ++K) {
    auto Idx = cir::ConstantOp::create(B, Loc, IdxTy, cir::IntAttr::get(IdxTy, K));
    auto Elem = cir::VecExtractOp::create(B, Loc, SrcElemTy, SrcVec, Idx.getResult());
    auto Casted = cir::CastOp::create(B, Loc, DstElemTy, cir::CastKind::floating,
                                      Elem.getResult());
    Lanes.push_back(Casted.getResult());
  }
  return cir::VecCreateOp::create(B, Loc, DstVecTy, Lanes).getResult();
}

bool isSameInvariantAddr(mlir::Value A, mlir::Value B) {
  if (A == B)
    return true;
  mlir::Operation *OpA = A.getDefiningOp();
  mlir::Operation *OpB = B.getDefiningOp();
  if (!OpA || !OpB || OpA->getName() != OpB->getName() ||
      OpA->getNumOperands() != OpB->getNumOperands() ||
      OpA->getAttrs() != OpB->getAttrs())
    return false;
  if (!mlir::isa<cir::PtrStrideOp, cir::CastOp, cir::LoadOp>(OpA))
    return false;
  for (unsigned I = 0; I < OpA->getNumOperands(); ++I) {
    if (!isSameInvariantAddr(OpA->getOperand(I), OpB->getOperand(I)))
      return false;
  }
  return true;
}

llvm::SmallVector<mlir::Value, 4> collectRuntimeUnitIncs(
    const CanonicalForInfo &Info, llvm::ArrayRef<SecondaryIV> SecondaryIVs,
    llvm::ArrayRef<ElementwiseStore> ElemStores,
    const llvm::DenseMap<mlir::Operation *, ContiguousAccess> &ReadAccesses,
    mlir::Block &BodyBlock) {
  llvm::SmallVector<mlir::Value, 4> Result;
  llvm::SmallPtrSet<mlir::Value, 4> SeenValues;
  llvm::SmallPtrSet<mlir::Value, 4> SeenAllocaSlots;

  auto addInc = [&](mlir::Value V) {
    if (!V)
      return;
    while (auto Cast = V.getDefiningOp<cir::CastOp>()) {
      if (Cast.getKind() != cir::CastKind::integral)
        break;
      auto DstTy = mlir::dyn_cast<cir::IntType>(Cast.getType());
      auto SrcTy = mlir::dyn_cast<cir::IntType>(Cast.getSrc().getType());
      if (!DstTy || !SrcTy || SrcTy.getWidth() < 2 ||
          DstTy.getWidth() < SrcTy.getWidth())
        break;
      V = Cast.getSrc();
    }
    if (auto Load = V.getDefiningOp<cir::LoadOp>()) {
      if (Load.getAddr().getDefiningOp<cir::AllocaOp>()) {
        if (!SeenAllocaSlots.insert(Load.getAddr()).second)
          return;
        Result.push_back(V);
        return;
      }
    }
    if (SeenValues.insert(V).second)
      Result.push_back(V);
  };

  addInc(Info.RuntimeStep);
  for (const SecondaryIV &SecIV : SecondaryIVs)
    addInc(SecIV.RuntimeStep);
  for (const ElementwiseStore &ES : ElemStores) {
    for (mlir::Value Inc : ES.Access.RuntimeUnitStrides)
      addInc(Inc);
  }
  for (mlir::Operation &Op : BodyBlock.without_terminator()) {
    if (auto It = ReadAccesses.find(&Op); It != ReadAccesses.end()) {
      for (mlir::Value Inc : It->second.RuntimeUnitStrides)
        addInc(Inc);
    }
  }
  return Result;
}

mlir::Value buildUnitIncGuard(mlir::OpBuilder &Builder, mlir::Location Loc,
                              cir::ForOp ForOp, mlir::Type BoolTy,
                              llvm::ArrayRef<mlir::Value> RuntimeUnitIncs) {
  mlir::OpBuilder::InsertionGuard Guard(Builder);
  Builder.setInsertionPoint(ForOp);

  llvm::DenseMap<mlir::Value, mlir::Value> HoistCache;
  mlir::Value GuardCond = nullptr;
  for (mlir::Value Inc : RuntimeUnitIncs) {
    mlir::Value Hoisted = hoistInvariantBefore(Inc, ForOp.getOperation(), ForOp,
                                               Builder, HoistCache);
    auto IncIntTy = mlir::cast<cir::IntType>(Hoisted.getType());
    auto One = cir::ConstantOp::create(Builder, Loc, IncIntTy,
                                       cir::IntAttr::get(IncIntTy, 1));
    auto EqOne = cir::CmpOp::create(Builder, Loc, BoolTy, cir::CmpOpKind::eq,
                                    Hoisted, One.getResult());
    if (!GuardCond) {
      GuardCond = EqOne.getResult();
    } else {
      GuardCond = cir::SelectOp::create(Builder, Loc, GuardCond,
                                        EqOne.getResult(), GuardCond)
                      .getResult();
    }
  }
  return GuardCond;
}

class LoopVectorizer {
public:
  LoopVectorizer(cir::ForOp ForOp, mlir::OpBuilder &Builder, unsigned VF,
                 unsigned IC, bool AssumeNoAlias)
      : ForOp(ForOp), Builder(Builder), VF(VF), IC(IC),
        AssumeNoAlias(AssumeNoAlias) {}

  bool run() {
    if (VF < 2 || IC < 1)
      return false;

    auto Info = analyzeCanonicalFor(ForOp);
    if (!Info)
      return false;

    mlir::Block &BodyBlock = ForOp.getBody().front();
    mlir::Block &StepBlock = ForOp.getStep().front();

    // Unwrap a sole single-block cir.scope wrapping the loop body.
    mlir::Block *EffectiveBody = &BodyBlock;
    {
      auto Range = BodyBlock.without_terminator();
      auto It = Range.begin();
      if (It != Range.end() && std::next(It) == Range.end()) {
        if (auto Scope = mlir::dyn_cast<cir::ScopeOp>(&*It)) {
          if (Scope->getNumResults() == 0 && Scope->getNumRegions() == 1 &&
              Scope->getRegion(0).hasOneBlock()) {
            EffectiveBody = &Scope->getRegion(0).front();
          }
        }
      }
    }

    llvm::DenseMap<mlir::Value, unsigned> SlotStoreCount;
    for (mlir::Operation &Op : EffectiveBody->without_terminator()) {
      if (auto Store = mlir::dyn_cast<cir::StoreOp>(&Op)) {
        if (Store.getAddr() == Info->IVSlot)
          return false;
        if (auto Slot = Store.getAddr().getDefiningOp<cir::AllocaOp>())
          ++SlotStoreCount[Slot.getResult()];
      }
    }
    for (mlir::Operation &Op : StepBlock.without_terminator()) {
      if (auto Store = mlir::dyn_cast<cir::StoreOp>(&Op)) {
        if (Store.getAddr() == Info->IVSlot)
          continue;
        if (auto Slot = Store.getAddr().getDefiningOp<cir::AllocaOp>())
          ++SlotStoreCount[Slot.getResult()];
      }
    }

    llvm::SmallVector<SecondaryIV, 4> SecondaryIVs;
    for (mlir::Operation &Op : StepBlock.without_terminator()) {
      if (auto Store = mlir::dyn_cast<cir::StoreOp>(&Op)) {
        if (Store == Info->PrimaryStepStore)
          continue;
        auto SecIV = matchSecondaryIV(Store, ForOp, Info->IVSlot,
                                      SlotStoreCount, /*InStepBlock=*/true);
        if (!SecIV)
          return false;
        SecondaryIVs.push_back(*SecIV);
      } else if (auto Load = mlir::dyn_cast<cir::LoadOp>(&Op)) {
        if (Load.getIsVolatile())
          return false;
      } else if (Op.getNumRegions() != 0 || !mlir::isPure(&Op)) {
        return false;
      }
    }

    llvm::SmallVector<cir::StoreOp, 4> BodyNonSecStores;
    for (mlir::Operation &Op : EffectiveBody->without_terminator()) {
      auto Store = mlir::dyn_cast<cir::StoreOp>(&Op);
      if (!Store)
        continue;
      if (Store.getIsVolatile())
        return false;
      if (auto SecIV = matchSecondaryIV(Store, ForOp, Info->IVSlot,
                                        SlotStoreCount, /*InStepBlock=*/false)) {
        SecondaryIVs.push_back(*SecIV);
        continue;
      }
      BodyNonSecStores.push_back(Store);
    }

    llvm::SmallPtrSet<mlir::Operation *, 16> AllowedAuxOps;
    llvm::SmallPtrSet<mlir::Value, 4> SecondaryIVSlots;
    for (SecondaryIV &SecIV : SecondaryIVs) {
      SecondaryIVSlots.insert(SecIV.Slot);
      AllowedAuxOps.insert(SecIV.StepStore.getOperation());
      AllowedAuxOps.insert(SecIV.StepLoad.getOperation());
      AllowedAuxOps.insert(SecIV.StepOp);
      if (SecIV.StepConst)
        AllowedAuxOps.insert(SecIV.StepConst);
    }

    // Identify loop-local scratch allocas (single store in EffectiveBody, all
    // other uses are non-volatile loads strictly after that store in the same
    // block, no uses outside EffectiveBody).
    llvm::DenseMap<mlir::Value, mlir::Value> ScratchDefs;
    llvm::SmallVector<cir::StoreOp, 4> LoopStores;
    llvm::SmallPtrSet<mlir::Operation *, 4> LoopStoreSet;
    for (cir::StoreOp Store : BodyNonSecStores) {
      bool IsScratch = false;
      if (auto Slot = Store.getAddr().getDefiningOp<cir::AllocaOp>()) {
        mlir::Value SlotVal = Slot.getResult();
        auto It = SlotStoreCount.find(SlotVal);
        if (SlotVal != Info->IVSlot && !SecondaryIVSlots.contains(SlotVal) &&
            It != SlotStoreCount.end() && It->second == 1 &&
            Store.getValue() != SlotVal) {
          bool ValidScratch = true;
          for (mlir::OpOperand &Use : SlotVal.getUses()) {
            mlir::Operation *User = Use.getOwner();
            if (User == Store.getOperation())
              continue;
            auto Load = mlir::dyn_cast<cir::LoadOp>(User);
            if (!Load || Load.getIsVolatile() || Load.getAddr() != SlotVal ||
                Load->getBlock() != EffectiveBody ||
                !Store->isBeforeInBlock(Load)) {
              ValidScratch = false;
              break;
            }
          }
          if (ValidScratch) {
            IsScratch = true;
            ScratchDefs[SlotVal] = Store.getValue();
            AllowedAuxOps.insert(Store.getOperation());
            if (ForOp->isAncestor(Slot))
              AllowedAuxOps.insert(Slot.getOperation());
          }
        }
      }
      if (!IsScratch) {
        LoopStores.push_back(Store);
        LoopStoreSet.insert(Store.getOperation());
      }
    }
    if (LoopStores.empty())
      return false;

    mlir::Type ElemTy = LoopStores.front().getValue().getType();
    if (!mlir::isa<cir::FPTypeInterface, cir::IntType>(ElemTy))
      return false;
    for (cir::StoreOp Store : LoopStores) {
      if (Store.getValue().getType() != ElemTy)
        return false;
    }

    bool IsReduction = false;
    bool RedAccIsAlloca = false;
    mlir::Value RedAccAddr = nullptr;
    mlir::Type RedElemTy = ElemTy;
    cir::StoreOp RedStore = nullptr;
    cir::LoadOp RedAccLoad = nullptr;
    mlir::Value RedAccVal = nullptr;
    cir::BinaryOpInterface RedBinOp = nullptr;
    llvm::SmallVector<ElementwiseStore, 4> ElemStores;

    auto collectInLoopAddrOps = [&](auto &Self, mlir::Value V) -> void {
      mlir::Operation *Def = V.getDefiningOp();
      if (!Def || !ForOp->isAncestor(Def))
        return;
      if (!AllowedAuxOps.insert(Def).second)
        return;
      for (mlir::Value Opnd : Def->getOperands())
        Self(Self, Opnd);
    };

    if (LoopStores.size() == 1 &&
        isInvariantAddr(LoopStores[0].getAddr(), ForOp)) {
      cir::StoreOp CandStore = LoopStores[0];
      mlir::Value AccAddr = CandStore.getAddr();
      auto AccAlloca = AccAddr.getDefiningOp<cir::AllocaOp>();
      if (AccAlloca && (ForOp->isAncestor(AccAlloca) ||
                        AccAlloca.getResult() == Info->IVSlot))
        return false;
      if (AccAddr == Info->IVSlot || SecondaryIVSlots.contains(AccAddr) ||
          ScratchDefs.contains(AccAddr))
        return false;
      if (!AccAlloca && !AssumeNoAlias)
        return false;

      // Unwrap optional narrowing cast (e.g. double -> float) before store.
      mlir::Value RedVal = CandStore.getValue();
      cir::CastOp NarrowCast = nullptr;
      if (auto Cast = RedVal.getDefiningOp<cir::CastOp>()) {
        if (Cast.getKind() == cir::CastKind::floating &&
            mlir::isa<cir::FPTypeInterface>(Cast.getSrc().getType())) {
          NarrowCast = Cast;
          RedVal = Cast.getSrc();
        }
      }

      mlir::Operation *RedDef = RedVal.getDefiningOp();
      if (!mlir::isa_and_present<cir::FAddOp, cir::FMulOp, cir::FSubOp>(RedDef))
        return false;
      RedBinOp = mlir::cast<cir::BinaryOpInterface>(RedDef);
      RedElemTy = RedBinOp->getResult(0).getType();

      for (mlir::Operation &Op : EffectiveBody->without_terminator()) {
        if (auto Load = mlir::dyn_cast<cir::LoadOp>(&Op)) {
          if (isSameInvariantAddr(Load.getAddr(), AccAddr)) {
            if (RedAccLoad)
              return false;
            RedAccLoad = Load;
          }
        }
      }
      if (!RedAccLoad || RedAccLoad.getIsVolatile() ||
          !RedAccLoad->hasOneUse())
        return false;

      // Unwrap optional widening cast (e.g. float -> double) after load.
      RedAccVal = RedAccLoad.getResult();
      cir::CastOp WidenCast = nullptr;
      if (RedElemTy != ElemTy) {
        auto Cast = mlir::dyn_cast<cir::CastOp>(*RedAccLoad->user_begin());
        if (!Cast || Cast.getKind() != cir::CastKind::floating ||
            Cast.getType() != RedElemTy || !Cast->hasOneUse())
          return false;
        WidenCast = Cast;
        RedAccVal = Cast.getResult();
      }

      bool AccIsLhs = (RedBinOp.getLhs() == RedAccVal);
      bool AccIsRhs = (RedBinOp.getRhs() == RedAccVal);
      if (!AccIsLhs && !AccIsRhs)
        return false;
      if (mlir::isa<cir::FSubOp>(RedBinOp.getOperation()) && !AccIsLhs)
        return false;

      IsReduction = true;
      RedAccIsAlloca = static_cast<bool>(AccAlloca);
      RedAccAddr = AccAddr;
      RedStore = CandStore;
      if (NarrowCast)
        AllowedAuxOps.insert(NarrowCast.getOperation());
      if (WidenCast)
        AllowedAuxOps.insert(WidenCast.getOperation());
      collectInLoopAddrOps(collectInLoopAddrOps, RedAccAddr);
      collectInLoopAddrOps(collectInLoopAddrOps, RedAccLoad.getAddr());
    } else {
      for (cir::StoreOp Store : LoopStores) {
        llvm::SmallVector<mlir::Operation *, 8> MatchedStoreOps;
        auto StoreAcc = matchContiguousAccess(
            Store.getAddr(), Info->IVSlot, Info->IVType, SecondaryIVs,
            ScratchDefs, ForOp, &MatchedStoreOps);
        if (!StoreAcc)
          return false;
        AllowedAuxOps.insert(MatchedStoreOps.begin(), MatchedStoreOps.end());
        ElemStores.push_back({Store, std::move(*StoreAcc)});
      }
    }

    // Collect store root pointers so invariant pointer loads (mean[f],
    // variance[f], mean[i]) are only hoisted when they target a distinct base.
    llvm::SmallPtrSet<mlir::Value, 4> StoreRootPtrs;
    if (IsReduction)
      StoreRootPtrs.insert(getRootPtrIdentity(RedAccAddr));
    else
      for (ElementwiseStore &ES : ElemStores)
        StoreRootPtrs.insert(getRootPtrIdentity(ES.Store.getAddr()));

    // Extended loop-invariance check that also recognizes non-aliasing
    // invariant pointer loads (e.g. mean[f], variance[f]) and pure math calls
    // on invariant operands (e.g. sqrt(variance[f])).
    llvm::DenseMap<mlir::Value, bool> InvariantCache;
    auto isInvariantVal = [&](auto &Self, mlir::Value V) -> bool {
      if (auto It = InvariantCache.find(V); It != InvariantCache.end())
        return It->second;
      if (isInvariantInLoop(V, ForOp)) {
        InvariantCache[V] = true;
        return true;
      }
      mlir::Operation *Def = V.getDefiningOp();
      if (!Def || !ForOp->isAncestor(Def)) {
        InvariantCache[V] = true;
        return true;
      }
      InvariantCache[V] = false; // break cycles defensively
      bool Inv = false;
      if (auto Load = mlir::dyn_cast<cir::LoadOp>(Def)) {
        if (!Load.getIsVolatile() && AssumeNoAlias &&
            Load != RedAccLoad &&
            Load.getAddr() != Info->IVSlot &&
            !SecondaryIVSlots.contains(Load.getAddr()) &&
            !ScratchDefs.contains(Load.getAddr()) &&
            isInvariantAddr(Load.getAddr(), ForOp) &&
            !StoreRootPtrs.contains(getRootPtrIdentity(Load.getAddr()))) {
          Inv = true;
        }
      } else if (Def->getNumRegions() == 0 &&
                 (mlir::isPure(Def) || isPureMathOp(Def))) {
        Inv = llvm::all_of(Def->getOperands(), [&](mlir::Value Opnd) {
          return Self(Self, Opnd);
        });
      }
      InvariantCache[V] = Inv;
      return Inv;
    };

    // Pass 1: Match all contiguous array loads and record their address ops.
    llvm::DenseMap<mlir::Operation *, ContiguousAccess> ReadAccesses;
    for (mlir::Operation &Op : EffectiveBody->without_terminator()) {
      auto Load = mlir::dyn_cast<cir::LoadOp>(&Op);
      if (!Load || Load == RedAccLoad)
        continue;
      if (Load.getIsVolatile())
        return false;
      if (isInvariantVal(isInvariantVal, Load.getResult())) {
        collectInLoopAddrOps(collectInLoopAddrOps, Load.getAddr());
        continue;
      }
      if (Load.getAddr() == Info->IVSlot ||
          SecondaryIVSlots.contains(Load.getAddr()) ||
          ScratchDefs.contains(Load.getAddr()))
        continue;

      llvm::SmallVector<mlir::Operation *, 8> MatchedLoadOps;
      auto ReadAcc = matchContiguousAccess(
          Load.getAddr(), Info->IVSlot, Info->IVType, SecondaryIVs, ScratchDefs,
          ForOp, &MatchedLoadOps);
      if (!ReadAcc || Load.getType() != ElemTy)
        return false;
      AllowedAuxOps.insert(MatchedLoadOps.begin(), MatchedLoadOps.end());
      ReadAccesses[Load.getOperation()] = std::move(*ReadAcc);
    }

    auto isSupportedVecElemTy = [&](mlir::Type Ty) {
      if (Ty == ElemTy)
        return true;
      return mlir::isa<cir::FPTypeInterface>(ElemTy) &&
             mlir::isa<cir::FPTypeInterface>(Ty);
    };

    // Pass 2: Verify every operation in the body.
    for (mlir::Operation &Op : EffectiveBody->without_terminator()) {
      if (LoopStoreSet.contains(&Op) || &Op == RedAccLoad ||
          AllowedAuxOps.contains(&Op))
        continue;

      if (Op.getNumResults() > 0 &&
          llvm::all_of(Op.getResults(), [&](mlir::Value Res) {
            return isInvariantVal(isInvariantVal, Res);
          }))
        continue;

      if (auto Load = mlir::dyn_cast<cir::LoadOp>(&Op)) {
        if (Load.getIsVolatile())
          return false;
        if (Load.getAddr() == Info->IVSlot ||
            ScratchDefs.contains(Load.getAddr()) ||
            ReadAccesses.contains(Load.getOperation()))
          continue;
        return false;
      }

      mlir::Value PowBase, PowExp;
      if (matchPowOp(&Op, PowBase, PowExp) &&
          isSupportedVecElemTy(Op.getResult(0).getType()))
        continue;

      if (auto Intr = mlir::dyn_cast<cir::LLVMIntrinsicCallOp>(&Op)) {
        if (isSupportedVectorIntrinsic(Intr) && Intr->getNumResults() == 1 &&
            isSupportedVecElemTy(Intr.getType(0)))
          continue;
        return false;
      }

      if (Op.getNumRegions() > 0 || !mlir::isPure(&Op))
        return false;

      if (auto Cast = mlir::dyn_cast<cir::CastOp>(&Op)) {
        if (Cast.getKind() == cir::CastKind::floating &&
            isSupportedVecElemTy(Cast.getType()) &&
            isSupportedVecElemTy(Cast.getSrc().getType()))
          continue;
        return false;
      }

      if (mlir::isa<cir::BinaryOpInterface, cir::UnaryOpInterface>(&Op)) {
        if (!isSupportedVecElemTy(Op.getResult(0).getType()))
          return false;
        continue;
      }

      return false;
    }

    if (!IsReduction && !AssumeNoAlias) {
      for (const ElementwiseStore &ES : ElemStores) {
        for (const auto &Entry : ReadAccesses) {
          if (!Entry.second.isSameAccess(ES.Access))
            return false;
        }
        if (!ES.Access.isSameAccess(ElemStores.front().Access))
          return false;
      }
    }

    // Pass 3: Verify the data-flow DAG rooted at every stored expression is
    // fully vectorizable (allowing float<->double casts and pow).
    llvm::DenseMap<mlir::Value, bool> CanVecCache;
    auto canVectorizeExpr = [&](auto &Self, mlir::Value V) -> bool {
      if (auto It = CanVecCache.find(V); It != CanVecCache.end())
        return It->second;
      bool Ok = false;
      if (isSupportedVecElemTy(V.getType())) {
        if (isInvariantVal(isInvariantVal, V)) {
          Ok = true;
        } else if (auto Load = V.getDefiningOp<cir::LoadOp>()) {
          if (auto It = ScratchDefs.find(Load.getAddr());
              It != ScratchDefs.end())
            Ok = Self(Self, It->second);
          else
            Ok = ReadAccesses.contains(Load.getOperation());
        } else if (auto Cast = V.getDefiningOp<cir::CastOp>()) {
          Ok = Cast.getKind() == cir::CastKind::floating &&
               Self(Self, Cast.getSrc());
        } else if (auto Bin = V.getDefiningOp<cir::BinaryOpInterface>()) {
          Ok = Self(Self, Bin.getLhs()) && Self(Self, Bin.getRhs());
        } else if (auto Un = V.getDefiningOp<cir::UnaryOpInterface>()) {
          Ok = Self(Self, Un.getInput());
        } else if (mlir::Operation *Def = V.getDefiningOp()) {
          mlir::Value PowBase, PowExp;
          if (matchPowOp(Def, PowBase, PowExp)) {
            Ok = Self(Self, PowBase) && Self(Self, PowExp);
          } else if (auto Intr = mlir::dyn_cast<cir::LLVMIntrinsicCallOp>(Def)) {
            Ok = isSupportedVectorIntrinsic(Intr) &&
                 Intr->getNumResults() == 1 &&
                 llvm::all_of(Intr->getOperands(),
                              [&](mlir::Value Arg) { return Self(Self, Arg); });
          }
        }
      }
      CanVecCache[V] = Ok;
      return Ok;
    };

    mlir::Value RedRootExpr = nullptr;
    if (IsReduction) {
      RedRootExpr =
          (RedBinOp.getLhs() == RedAccVal) ? RedBinOp.getRhs() : RedBinOp.getLhs();
      if (!canVectorizeExpr(canVectorizeExpr, RedRootExpr))
        return false;
    } else {
      for (ElementwiseStore &ES : ElemStores) {
        if (!canVectorizeExpr(canVectorizeExpr, ES.Store.getValue()))
          return false;
      }
    }

    mlir::Location Loc = ForOp.getLoc();
    auto VecTy = cir::VectorType::getFixed(ElemTy, VF);
    auto VecPtrTy = cir::PointerType::get(VecTy);
    auto ElemPtrTy = cir::PointerType::get(ElemTy);
    unsigned ScalarAlign = getScalarByteAlignment(ElemTy);

    auto RedVecTy = cir::VectorType::getFixed(RedElemTy, VF);
    auto RedVecPtrTy = cir::PointerType::get(RedVecTy);
    unsigned RedScalarAlign = getScalarByteAlignment(RedElemTy);
    unsigned UnrollStep = VF * IC;

    auto RuntimeUnitIncs = collectRuntimeUnitIncs(
        *Info, SecondaryIVs, ElemStores, ReadAccesses, *EffectiveBody);

    auto emitVectorized = [&](mlir::OpBuilder &B, bool EmitClonedEpilogue) {
      // 1. Prepare vector accumulators (in RedElemTy for widened reductions).
      llvm::SmallVector<mlir::Value, 4> VecAccSlots;
      mlir::Value IVBefore = nullptr;
      if (IsReduction) {
        auto FPTy = mlir::cast<cir::FPTypeInterface>(RedElemTy);
        llvm::APFloat IdVal =
            mlir::isa<cir::FMulOp>(RedBinOp.getOperation())
                ? llvm::APFloat::getOne(FPTy.getFloatSemantics())
                : llvm::APFloat::getZero(FPTy.getFloatSemantics());
        auto IdScalar = cir::ConstantOp::create(
            B, Loc, RedElemTy, cir::FPAttr::get(RedElemTy, IdVal));
        auto IdVec =
            cir::VecSplatOp::create(B, Loc, RedVecTy, IdScalar.getResult());

        mlir::Block *EntryBlock = nullptr;
        if (auto Func = ForOp->getParentOfType<cir::FuncOp>())
          EntryBlock = &Func.getBody().front();

        for (unsigned Lane = 0; Lane < IC; ++Lane) {
          mlir::Value SlotVal;
          {
            mlir::OpBuilder::InsertionGuard Guard(B);
            if (EntryBlock)
              B.setInsertionPointToStart(EntryBlock);
            auto Slot = cir::AllocaOp::create(
                B, Loc, RedVecPtrTy, "vec.acc",
                B.getI64IntegerAttr(VF * RedScalarAlign));
            SlotVal = Slot.getResult();
          }
          auto InitSt =
              cir::StoreOp::create(B, Loc, IdVec.getResult(), SlotVal);
          InitSt->setAttr("alignment", B.getI64IntegerAttr(VF * RedScalarAlign));
          VecAccSlots.push_back(SlotVal);
        }

        if (!RedAccIsAlloca) {
          IVBefore =
              cir::LoadOp::create(B, Loc, Info->IVType, Info->IVSlot)
                  .getResult();
        }
      }

      // 2. Clone main loop with step i += (VF * IC) and secondary IVs += (VF * IC).
      auto MainLoop = mlir::cast<cir::ForOp>(B.clone(*ForOp));
      mlir::Block &MainCond = MainLoop.getCond().front();
      mlir::Block &MainBody = MainLoop.getBody().front();
      mlir::Block &MainStep = MainLoop.getStep().front();

      auto MainCmp =
          MainCond.getTerminator()->getOperand(0).getDefiningOp<cir::CmpOp>();
      B.setInsertionPoint(MainCmp);
      auto StepMinus1 = cir::ConstantOp::create(
          B, Loc, Info->IVType, cir::IntAttr::get(Info->IVType, UnrollStep - 1));
      mlir::Value VecBound = cir::SubOp::create(
          B, Loc, Info->IVType, MainCmp.getRhs(), StepMinus1.getResult());
      MainCmp.getRhsMutable().assign(VecBound);

      llvm::SmallVector<mlir::Operation *, 8> OldMainStepOps;
      for (mlir::Operation &Op : MainStep.without_terminator())
        OldMainStepOps.push_back(&Op);
      for (mlir::Operation *Op : llvm::reverse(OldMainStepOps))
        Op->erase();

      B.setInsertionPoint(MainStep.getTerminator());
      auto StepIV = cir::LoadOp::create(B, Loc, Info->IVType, Info->IVSlot);
      auto StepConst = cir::ConstantOp::create(
          B, Loc, Info->IVType, cir::IntAttr::get(Info->IVType, UnrollStep));
      mlir::Value NextIV = cir::AddOp::create(
          B, Loc, Info->IVType, StepIV.getResult(), StepConst.getResult());
      cir::StoreOp::create(B, Loc, NextIV, Info->IVSlot);

      for (const SecondaryIV &SecIV : SecondaryIVs) {
        auto SecStepIV = cir::LoadOp::create(B, Loc, SecIV.Type, SecIV.Slot);
        auto SecStepConst = cir::ConstantOp::create(
            B, Loc, SecIV.Type, cir::IntAttr::get(SecIV.Type, UnrollStep));
        mlir::Value SecNextIV = cir::AddOp::create(
            B, Loc, SecIV.Type, SecStepIV.getResult(),
            SecStepConst.getResult());
        cir::StoreOp::create(B, Loc, SecNextIV, SecIV.Slot);
      }

      // 3. Build vectorized loop body with IC parallel lanes.
      llvm::SmallVector<mlir::Operation *, 16> OldMainOps;
      for (mlir::Operation &Op : MainBody.without_terminator())
        OldMainOps.push_back(&Op);

      // Recursively hoist any loop-invariant op (including invariant ptr loads
      // like mean[f]/variance[f] and invariant math calls like sqrt(variance[f])).
      llvm::DenseMap<mlir::Value, mlir::Value> HoistedMap;
      auto hoistVal = [&](auto &Self, mlir::Value V) -> mlir::Value {
        if (auto It = HoistedMap.find(V); It != HoistedMap.end())
          return It->second;
        mlir::Operation *Def = V.getDefiningOp();
        if (!Def || !ForOp->isAncestor(Def)) {
          HoistedMap[V] = V;
          return V;
        }
        mlir::IRMapping Mapping;
        for (mlir::Value Opnd : Def->getOperands())
          Mapping.map(Opnd, Self(Self, Opnd));
        mlir::OpBuilder::InsertionGuard Guard(B);
        B.setInsertionPoint(MainLoop);
        mlir::Operation *Cloned = B.clone(*Def, Mapping);
        for (auto [OrigRes, NewRes] :
             llvm::zip(Def->getResults(), Cloned->getResults()))
          HoistedMap[OrigRes] = NewRes;
        return HoistedMap[V];
      };
      auto hoistBeforeMainLoop = [&](mlir::Value V) -> mlir::Value {
        return hoistVal(hoistVal, V);
      };

      mlir::Value HoistedRedAccAddr =
          IsReduction ? hoistBeforeMainLoop(RedAccAddr) : nullptr;

      llvm::DenseMap<mlir::Value, mlir::Value> HoistedAccessBases;
      auto getHoistedBasePtr = [&](mlir::Value OrigAddr,
                                   const ContiguousAccess &Acc) -> mlir::Value {
        if (auto It = HoistedAccessBases.find(OrigAddr);
            It != HoistedAccessBases.end())
          return It->second;

        mlir::Value BasePtr = hoistBeforeMainLoop(Acc.BasePtr);
        if (!Acc.InvariantOffsets.empty() || Acc.ConstOffset != 0) {
          mlir::OpBuilder::InsertionGuard Guard(B);
          B.setInsertionPoint(MainLoop);
          for (mlir::Value InvOff : Acc.InvariantOffsets) {
            mlir::Value HoistedOff = hoistBeforeMainLoop(InvOff);
            if (HoistedOff.getType() != Acc.StrideType) {
              HoistedOff = cir::CastOp::create(B, Loc, Acc.StrideType,
                                               cir::CastKind::integral,
                                               HoistedOff)
                               .getResult();
            }
            BasePtr = cir::PtrStrideOp::create(B, Loc, ElemPtrTy, BasePtr,
                                               HoistedOff)
                          .getResult();
          }
          if (Acc.ConstOffset != 0) {
            auto StrideIntTy = mlir::cast<cir::IntType>(Acc.StrideType);
            auto ConstOff = cir::ConstantOp::create(
                B, Loc, Acc.StrideType,
                cir::IntAttr::get(StrideIntTy, Acc.ConstOffset));
            BasePtr = cir::PtrStrideOp::create(B, Loc, ElemPtrTy, BasePtr,
                                               ConstOff.getResult())
                          .getResult();
          }
        }

        HoistedAccessBases[OrigAddr] = BasePtr;
        return BasePtr;
      };

      llvm::DenseMap<mlir::Value, mlir::Value> SplatCache;
      auto getSplatBeforeMainLoop = [&](mlir::Value ScalarVal) -> mlir::Value {
        mlir::Value Hoisted = hoistBeforeMainLoop(ScalarVal);
        auto It = SplatCache.find(Hoisted);
        if (It != SplatCache.end())
          return It->second;
        mlir::OpBuilder::InsertionGuard Guard(B);
        B.setInsertionPoint(MainLoop);
        auto CurVecTy = cir::VectorType::getFixed(Hoisted.getType(), VF);
        auto Splat = cir::VecSplatOp::create(B, Loc, CurVecTy, Hoisted);
        SplatCache[Hoisted] = Splat.getResult();
        return Splat.getResult();
      };

      B.setInsertionPoint(MainBody.getTerminator());
      llvm::DenseMap<mlir::Value, mlir::Value> BaseIVs;
      BaseIVs[Info->IVSlot] =
          cir::LoadOp::create(B, Loc, Info->IVType, Info->IVSlot).getResult();
      for (const SecondaryIV &SecIV : SecondaryIVs) {
        BaseIVs[SecIV.Slot] =
            cir::LoadOp::create(B, Loc, SecIV.Type, SecIV.Slot).getResult();
      }

      for (unsigned Lane = 0; Lane < IC; ++Lane) {
        llvm::DenseMap<mlir::Value, mlir::Value> LaneIVs;
        auto getLaneIV = [&](mlir::Value IVSlot,
                             cir::IntType IVType) -> mlir::Value {
          if (auto It = LaneIVs.find(IVSlot); It != LaneIVs.end())
            return It->second;
          mlir::Value Base = BaseIVs[IVSlot];
          mlir::Value Res = Base;
          if (Lane > 0) {
            auto Offset = cir::ConstantOp::create(
                B, Loc, IVType, cir::IntAttr::get(IVType, Lane * VF));
            Res = cir::AddOp::create(B, Loc, IVType, Base, Offset.getResult())
                      .getResult();
          }
          LaneIVs[IVSlot] = Res;
          return Res;
        };

        llvm::DenseMap<mlir::Value, mlir::Value> VecMap;
        auto vectorizeExpr = [&](auto &Self, mlir::Value V) -> mlir::Value {
          if (auto It = VecMap.find(V); It != VecMap.end())
            return It->second;

          if (isInvariantVal(isInvariantVal, V)) {
            mlir::Value Splat = getSplatBeforeMainLoop(V);
            VecMap[V] = Splat;
            return Splat;
          }

          if (auto Load = V.getDefiningOp<cir::LoadOp>()) {
            if (auto It = ScratchDefs.find(Load.getAddr());
                It != ScratchDefs.end()) {
              mlir::Value VVal = Self(Self, It->second);
              VecMap[V] = VVal;
              return VVal;
            }
            const ContiguousAccess &Acc = ReadAccesses[Load.getOperation()];
            mlir::Value BasePtr = getHoistedBasePtr(Load.getAddr(), Acc);
            mlir::Value Idx = getLaneIV(Acc.IVSlot, Acc.IVType);
            if (Acc.StrideType != Acc.IVType) {
              auto CastOp = cir::CastOp::create(B, Loc, Acc.StrideType,
                                                cir::CastKind::integral, Idx);
              Idx = CastOp.getResult();
            }
            auto ElemPtr =
                cir::PtrStrideOp::create(B, Loc, ElemPtrTy, BasePtr, Idx);
            auto VecPtr = cir::CastOp::create(
                B, Loc, VecPtrTy, cir::CastKind::bitcast, ElemPtr.getResult());
            auto VecLoad =
                cir::LoadOp::create(B, Loc, VecTy, VecPtr.getResult());
            VecLoad->setAttr("alignment", B.getI64IntegerAttr(ScalarAlign));
            VecMap[V] = VecLoad.getResult();
            return VecLoad.getResult();
          }

          auto CurVecTy = cir::VectorType::getFixed(V.getType(), VF);

          if (auto Cast = V.getDefiningOp<cir::CastOp>()) {
            mlir::Value VSrc = Self(Self, Cast.getSrc());
            mlir::Value VCast = emitVecFloatCast(B, Loc, Info->IVType, VSrc,
                                                 V.getType(), VF);
            VecMap[V] = VCast;
            return VCast;
          }

          if (auto Bin = V.getDefiningOp<cir::BinaryOpInterface>()) {
            mlir::Value VL = Self(Self, Bin.getLhs());
            mlir::Value VR = Self(Self, Bin.getRhs());
            mlir::Value VBin =
                createLike(B, Loc, Bin.getOperation(), CurVecTy, {VL, VR})
                    ->getResult(0);
            VecMap[V] = VBin;
            return VBin;
          }

          if (auto Un = V.getDefiningOp<cir::UnaryOpInterface>()) {
            mlir::Value VI = Self(Self, Un.getInput());
            mlir::Value VUn =
                createLike(B, Loc, Un.getOperation(), CurVecTy, {VI})
                    ->getResult(0);
            VecMap[V] = VUn;
            return VUn;
          }

          if (mlir::Operation *Def = V.getDefiningOp()) {
            mlir::Value PowBase, PowExp;
            if (matchPowOp(Def, PowBase, PowExp)) {
              mlir::Value VBase = Self(Self, PowBase);
              mlir::Value VRes;
              if (isConstTwoFP(PowExp)) {
                VRes = cir::FMulOp::create(B, Loc, VBase, VBase).getResult();
              } else {
                mlir::Value VExp = Self(Self, PowExp);
                auto VIntr = cir::LLVMIntrinsicCallOp::create(
                    B, Loc, B.getStringAttr("pow"), CurVecTy, {VBase, VExp});
                VRes = VIntr->getResult(0);
              }
              VecMap[V] = VRes;
              return VRes;
            }
            if (auto Intr = mlir::dyn_cast<cir::LLVMIntrinsicCallOp>(Def)) {
              llvm::SmallVector<mlir::Value, 4> VArgs;
              for (mlir::Value Arg : Intr->getOperands())
                VArgs.push_back(Self(Self, Arg));
              auto VIntr = cir::LLVMIntrinsicCallOp::create(
                  B, Loc, Intr.getIntrinsicNameAttr(), CurVecTy, VArgs);
              mlir::Value VRes = VIntr->getResult(0);
              VecMap[V] = VRes;
              return VRes;
            }
          }

          return nullptr;
        };

        if (IsReduction) {
          mlir::Value VecRHS = vectorizeExpr(vectorizeExpr, RedRootExpr);
          auto CurAcc =
              cir::LoadOp::create(B, Loc, RedVecTy, VecAccSlots[Lane]);
          CurAcc->setAttr("alignment",
                          B.getI64IntegerAttr(VF * RedScalarAlign));
          bool AccIsLhs = (RedBinOp.getLhs() == RedAccVal);
          mlir::Operation *NextAcc =
              createLike(B, Loc, RedBinOp.getOperation(), RedVecTy,
                         {AccIsLhs ? CurAcc.getResult() : VecRHS,
                          AccIsLhs ? VecRHS : CurAcc.getResult()});
          auto St = cir::StoreOp::create(B, Loc, NextAcc->getResult(0),
                                         VecAccSlots[Lane]);
          St->setAttr("alignment", B.getI64IntegerAttr(VF * RedScalarAlign));
        } else {
          for (ElementwiseStore &ES : ElemStores) {
            mlir::Value VecRHS =
                vectorizeExpr(vectorizeExpr, ES.Store.getValue());
            mlir::Value BasePtr =
                getHoistedBasePtr(ES.Store.getAddr(), ES.Access);
            mlir::Value Idx = getLaneIV(ES.Access.IVSlot, ES.Access.IVType);
            if (ES.Access.StrideType != ES.Access.IVType) {
              auto CastOp = cir::CastOp::create(B, Loc, ES.Access.StrideType,
                                                cir::CastKind::integral, Idx);
              Idx = CastOp.getResult();
            }
            auto DstElemPtr =
                cir::PtrStrideOp::create(B, Loc, ElemPtrTy, BasePtr, Idx);
            auto DstVecPtr = cir::CastOp::create(B, Loc, VecPtrTy,
                                                 cir::CastKind::bitcast,
                                                 DstElemPtr.getResult());
            auto St =
                cir::StoreOp::create(B, Loc, VecRHS, DstVecPtr.getResult());
            St->setAttr("alignment", B.getI64IntegerAttr(ScalarAlign));
          }
        }
      }

      // Erase the original scalar operations (or cir.scope) from MainLoop.
      for (mlir::Operation *Op : llvm::reverse(OldMainOps))
        Op->erase();

      // 4. Horizontal reduction after the vectorized loop.
      B.setInsertionPointAfter(MainLoop);
      if (IsReduction) {
        auto emitHorizontalReduce = [&](mlir::OpBuilder &HB) {
          bool CombineMul = mlir::isa<cir::FMulOp>(RedBinOp.getOperation());
          auto Combine = [&](mlir::Value Lhs, mlir::Value Rhs) -> mlir::Value {
            if (CombineMul)
              return cir::FMulOp::create(HB, Loc, Lhs, Rhs);
            return cir::FAddOp::create(HB, Loc, Lhs, Rhs);
          };

          llvm::SmallVector<mlir::Value, 4> VecAccs;
          for (unsigned Lane = 0; Lane < IC; ++Lane) {
            auto Ld =
                cir::LoadOp::create(HB, Loc, RedVecTy, VecAccSlots[Lane]);
            Ld->setAttr("alignment",
                        HB.getI64IntegerAttr(VF * RedScalarAlign));
            VecAccs.push_back(Ld.getResult());
          }

          while (VecAccs.size() > 1) {
            llvm::SmallVector<mlir::Value, 4> Next;
            for (size_t K = 0; K + 1 < VecAccs.size(); K += 2)
              Next.push_back(Combine(VecAccs[K], VecAccs[K + 1]));
            if (VecAccs.size() % 2 == 1)
              Next.push_back(VecAccs.back());
            VecAccs = std::move(Next);
          }

          llvm::SmallVector<mlir::Value, 8> Lanes;
          for (unsigned Lane = 0; Lane < VF; ++Lane) {
            auto Idx = cir::ConstantOp::create(
                HB, Loc, Info->IVType, cir::IntAttr::get(Info->IVType, Lane));
            auto Extracted = cir::VecExtractOp::create(
                HB, Loc, RedElemTy, VecAccs[0], Idx.getResult());
            Lanes.push_back(Extracted.getResult());
          }

          while (Lanes.size() > 1) {
            llvm::SmallVector<mlir::Value, 8> Next;
            for (size_t K = 0; K + 1 < Lanes.size(); K += 2)
              Next.push_back(Combine(Lanes[K], Lanes[K + 1]));
            if (Lanes.size() % 2 == 1)
              Next.push_back(Lanes.back());
            Lanes = std::move(Next);
          }

          auto OrigAccLd =
              cir::LoadOp::create(HB, Loc, ElemTy, HoistedRedAccAddr);
          if (auto Align = RedAccLoad->getAttr("alignment"))
            OrigAccLd->setAttr("alignment", Align);

          mlir::Value OrigAcc = OrigAccLd.getResult();
          if (RedElemTy != ElemTy) {
            OrigAcc = cir::CastOp::create(HB, Loc, RedElemTy,
                                          cir::CastKind::floating, OrigAcc)
                          .getResult();
          }

          mlir::Operation *Merged =
              createLike(HB, Loc, RedBinOp.getOperation(), RedElemTy,
                         {OrigAcc, Lanes[0]});
          mlir::Value FinalVal = Merged->getResult(0);
          if (RedElemTy != ElemTy) {
            FinalVal = cir::CastOp::create(HB, Loc, ElemTy,
                                           cir::CastKind::floating, FinalVal)
                           .getResult();
          }

          auto FinalSt =
              cir::StoreOp::create(HB, Loc, FinalVal, HoistedRedAccAddr);
          if (auto Align = RedStore->getAttr("alignment"))
            FinalSt->setAttr("alignment", Align);
        };

        if (RedAccIsAlloca) {
          emitHorizontalReduce(B);
        } else {
          auto IVAfter =
              cir::LoadOp::create(B, Loc, Info->IVType, Info->IVSlot);
          auto RanMain = cir::CmpOp::create(B, Loc, Info->CondCmp.getType(),
                                            cir::CmpOpKind::ne,
                                            IVAfter.getResult(), IVBefore);
          cir::IfOp::create(
              B, Loc, RanMain.getResult(), /*withElseRegion=*/false,
              /*thenBuilder=*/
              [&](mlir::OpBuilder &ThenB, mlir::Location L) {
                emitHorizontalReduce(ThenB);
                cir::YieldOp::create(ThenB, L);
              });
        }
      }

      // 5. Scalar epilogue loop for remaining elements (n % (VF * IC)).
      if (EmitClonedEpilogue)
        B.clone(*ForOp);
    };

    if (RuntimeUnitIncs.empty()) {
      Builder.setInsertionPoint(ForOp);
      emitVectorized(Builder, /*EmitClonedEpilogue=*/false);
      return true;
    }

    mlir::Type BoolTy = Info->CondCmp.getType();
    mlir::Value GuardCond =
        buildUnitIncGuard(Builder, Loc, ForOp, BoolTy, RuntimeUnitIncs);

    Builder.setInsertionPoint(ForOp);
    cir::IfOp::create(
        Builder, Loc, GuardCond, /*withElseRegion=*/true,
        /*thenBuilder=*/
        [&](mlir::OpBuilder &B, mlir::Location L) {
          emitVectorized(B, /*EmitClonedEpilogue=*/true);
          cir::YieldOp::create(B, L);
        },
        /*elseBuilder=*/
        [&](mlir::OpBuilder &B, mlir::Location L) {
          B.clone(*ForOp);
          cir::YieldOp::create(B, L);
        });

    ForOp->erase();
    return true;
  }

private:
  cir::ForOp ForOp;
  mlir::OpBuilder &Builder;
  unsigned VF;
  unsigned IC;
  bool AssumeNoAlias;
};

struct VectorizePass
    : public mlir::PassWrapper<VectorizePass,
                               mlir::OperationPass<cir::FuncOp>> {
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(VectorizePass)

  VectorizePass() = default;
  // The pass manager clones passes and does not copy their options.
  VectorizePass(const VectorizePass &Other)
      : PassWrapper(Other), Changed(Other.Changed) {
    VectorWidth = Other.VectorWidth.getValue();
    InterleaveCount = Other.InterleaveCount.getValue();
    AssumeNoAlias = Other.AssumeNoAlias.getValue();
  }
  VectorizePass(unsigned VF, unsigned IC, bool NoAlias, ChangeCounter *Counter)
      : Changed(Counter) {
    VectorWidth = VF;
    InterleaveCount = IC;
    AssumeNoAlias = NoAlias;
  }

  llvm::StringRef getArgument() const final { return "smr-vectorize"; }
  llvm::StringRef getDescription() const final {
    return "Vectorize canonical cir.for reduction and elementwise loops";
  }

  void runOnOperation() override {
    mlir::OpBuilder Builder(&getContext());
    llvm::SmallVector<cir::ForOp, 8> Loops;
    getOperation().walk<mlir::WalkOrder::PostOrder>(
        [&](cir::ForOp ForOp) { Loops.push_back(ForOp); });

    unsigned Vectorized = 0;
    for (cir::ForOp ForOp : Loops) {
      if (LoopVectorizer(ForOp, Builder, VectorWidth, InterleaveCount,
                         AssumeNoAlias)
              .run()) {
        ++Vectorized;
      }
    }

    if (Changed)
      *Changed += Vectorized;
  }

  ChangeCounter *Changed = nullptr;

  Option<unsigned> VectorWidth{
      *this, "vf",
      llvm::cl::desc("Vectorization factor (number of SIMD lanes)"),
      llvm::cl::init(8)};
  Option<unsigned> InterleaveCount{
      *this, "ic",
      llvm::cl::desc("Interleave count (parallel vector accumulators/streams)"),
      llvm::cl::init(2)};
  Option<bool> AssumeNoAlias{
      *this, "assume-no-alias",
      llvm::cl::desc("Assume array pointers do not overlap in elementwise loops"),
      llvm::cl::init(true)};
};

} // namespace

std::unique_ptr<mlir::Pass> createVectorizePass(unsigned VF, unsigned IC,
                                                bool AssumeNoAlias,
                                                ChangeCounter *Changed) {
  return std::make_unique<VectorizePass>(VF, IC, AssumeNoAlias, Changed);
}

void registerVectorizePass() { mlir::PassRegistration<VectorizePass>(); }

} // namespace optimization
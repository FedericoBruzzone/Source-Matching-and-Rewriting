#include "Analysis/CanonicalLoop.hpp"
#include "Passes.hpp"
#include "mlir/IR/IRMapping.h"
#include "mlir/IR/PatternMatch.h"
#include "mlir/Interfaces/SideEffectInterfaces.h"
#include "clang/CIR/Dialect/IR/CIRDialect.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/SmallVector.h"

namespace optimization {
namespace {

/// The operations that compute an address as a function of the IV: what has to
/// be recomputed to know the address of a later iteration. A prefetch is only
/// a hint, so an address that is not exact is harmless. What matters is that
/// recomputing it never faults.
class AddressCone {
public:
  AddressCone(CanonicalLoop Loop)
      : Loop(Loop), Statements(getBodyStatements(Loop.Loop)) {}

  /// The operations that depend on the IV, in the order of the body.
  llvm::SmallVector<mlir::Operation *> Ops;
  /// A load of a slot that the body writes once, before the load, becomes the
  /// value stored.
  llvm::DenseMap<mlir::Operation *, mlir::Value> Forwarded;
  /// The cone loads from memory, besides the IV, so a later iteration reads
  /// memory the loop reads only if it exists.
  bool NeedsGuard = false;
  /// The cone has something we cannot recompute: a call, a volatile load, a
  /// division.
  bool Failed = false;

  /// Whether Value depends on the IV. Records what it needs in Ops.
  bool varies(mlir::Value Value) {
    mlir::Operation *Def = Value.getDefiningOp();
    if (!Def || Def->getBlock() != &Statements)
      return false;
    if (auto Known = Seen.find(Value); Known != Seen.end())
      return Known->second;
    bool Varies = visit(Def);
    Seen[Value] = Varies;
    return Varies;
  }

private:
  bool visit(mlir::Operation *Def) {
    if (auto Load = mlir::dyn_cast<cir::LoadOp>(Def))
      return visitLoad(Load);

    bool Varies = false;
    for (mlir::Value Operand : Def->getOperands())
      Varies |= varies(Operand);
    if (!Varies)
      return false;
    if (Def->getNumRegions() != 0 || !mlir::isMemoryEffectFree(Def) ||
        mlir::isa<cir::DivOp, cir::RemOp>(Def)) {
      Failed = true;
      return false;
    }
    Ops.push_back(Def);
    return true;
  }

  bool visitLoad(cir::LoadOp Load) {
    if (Load.getIsVolatile()) {
      Failed = true;
      return false;
    }
    mlir::Value Addr = Load.getAddr();
    if (Addr == Loop.IV.getResult()) {
      Ops.push_back(Load);
      return true;
    }

    auto Slot = Addr.getDefiningOp<cir::AllocaOp>();
    if (!Slot) {
      if (!varies(Addr))
        return false;
      NeedsGuard = true;
      Ops.push_back(Load);
      return true;
    }

    llvm::SmallVector<cir::StoreOp> Writers;
    Loop.Loop.getBody().walk([&](cir::StoreOp Store) {
      if (Store.getAddr() == Slot.getResult())
        Writers.push_back(Store);
    });
    if (Writers.empty())
      return false;
    if (Writers.size() != 1 || Writers.front()->getBlock() != &Statements ||
        !Writers.front()->isBeforeInBlock(Load)) {
      Failed = true;
      return false;
    }
    mlir::Value Stored = Writers.front().getValue();
    if (!varies(Stored))
      return false;
    Forwarded[Load] = Stored;
    Ops.push_back(Load);
    return true;
  }

  CanonicalLoop Loop;
  mlir::Block &Statements;
  llvm::DenseMap<mlir::Value, bool> Seen;
};

/// Prefetches, before Load, the address that it reads Distance iterations
/// later. Returns false when the address does not change with the iteration or
/// cannot be recomputed.
bool prefetchAhead(CanonicalLoop Loop, cir::LoadOp Load, unsigned Distance) {
  AddressCone Cone(Loop);
  if (!Cone.varies(Load.getAddr()) || Cone.Failed)
    return false;

  mlir::IRRewriter Rewriter(Load.getContext());
  mlir::Location Loc = Load.getLoc();
  auto IVType = mlir::cast<cir::IntType>(Loop.IV.getAllocaType());
  auto VoidPtr =
      cir::PointerType::get(cir::VoidType::get(Rewriter.getContext()));

  // The IV of the iteration to prefetch for.
  Rewriter.setInsertionPoint(Load);
  auto Current = cir::LoadOp::create(Rewriter, Loc, IVType, Loop.IV);
  auto Offset = cir::ConstantOp::create(
      Rewriter, Loc,
      cir::IntAttr::get(IVType, static_cast<int64_t>(Distance) * Loop.Step));
  mlir::Value Ahead = cir::AddOp::create(Rewriter, Loc, IVType, Current, Offset);

  auto Emit = [&](mlir::OpBuilder &Builder, mlir::Location Loc) {
    mlir::IRMapping Mapping;
    for (mlir::Operation *Op : Cone.Ops) {
      auto Read = mlir::dyn_cast<cir::LoadOp>(Op);
      if (Read && Read.getAddr() == Loop.IV.getResult())
        Mapping.map(Read.getResult(), Ahead);
      else if (auto Stored = Cone.Forwarded.find(Op);
               Stored != Cone.Forwarded.end())
        Mapping.map(Op->getResult(0), Mapping.lookupOrDefault(Stored->second));
      else
        Builder.clone(*Op, Mapping);
    }
    mlir::Value Addr = Mapping.lookupOrDefault(Load.getAddr());
    mlir::Value Ptr = cir::CastOp::create(Builder, Loc, VoidPtr,
                                          cir::CastKind::bitcast, Addr);
    cir::PrefetchOp::create(Builder, Loc, Ptr, /*locality=*/3,
                            /*isWrite=*/false);
  };

  if (!Cone.NeedsGuard) {
    Emit(Rewriter, Loc);
    return true;
  }

  // The later iteration reads memory only if the loop gets there.
  mlir::IRMapping Bound;
  mlir::Value Limit = cloneValue(Rewriter, Loop.UpperBound,
                                 &Loop.Loop.getCond().front(), Bound);
  mlir::Value InRange = cir::CmpOp::create(
      Rewriter, Loc, cir::BoolType::get(Rewriter.getContext()), Loop.Pred,
      Ahead, Limit);
  cir::IfOp::create(Rewriter, Loc, InRange, /*withElseRegion=*/false,
                    [&](mlir::OpBuilder &Builder, mlir::Location Loc) {
                      Emit(Builder, Loc);
                      cir::YieldOp::create(Builder, Loc);
                    });
  return true;
}

/// Adds to the body of Loop a prefetch of what each load reads Distance
/// iterations later:
///
///   for (; i < n; ++i) { x = a[b[i]]; }
///
/// becomes
///
///   for (; i < n; ++i) {
///     prefetch(&b[i + D]);
///     if (i + D < n) prefetch(&a[b[i + D]]);
///     x = a[b[i]];
///   }
///
/// The loads that read the same address in every iteration are left alone. The
/// loads that depend on a value read from memory are guarded by the loop
/// condition, so the extra reads stay inside what the loop reads. Returns
/// whether it added a prefetch.
bool prefetch(CanonicalLoop Loop, unsigned Distance) {
  llvm::SmallVector<cir::LoadOp> Loads;
  for (mlir::Operation &Op : getBodyStatements(Loop.Loop))
    if (auto Load = mlir::dyn_cast<cir::LoadOp>(Op);
        Load && !Load.getIsVolatile() &&
        !Load.getAddr().getDefiningOp<cir::AllocaOp>())
      Loads.push_back(Load);

  bool Added = false;
  for (cir::LoadOp Load : Loads)
    Added |= prefetchAhead(Loop, Load, Distance);
  return Added;
}

struct PrefetchPass
    : public mlir::PassWrapper<PrefetchPass, mlir::OperationPass<cir::FuncOp>> {
  MLIR_DEFINE_EXPLICIT_INTERNAL_INLINE_TYPE_ID(PrefetchPass)

  PrefetchPass() = default;
  PrefetchPass(const PrefetchPass &Other)
      : PassWrapper(Other), Changed(Other.Changed) {}
  PrefetchPass(unsigned DistanceValue, ChangeCounter *Counter)
      : Changed(Counter) {
    Distance = DistanceValue;
  }

  llvm::StringRef getArgument() const final { return "smr-prefetch"; }
  llvm::StringRef getDescription() const final {
    return "Prefetch what the loads of innermost canonical cir.for loops read "
           "a few iterations later";
  }

  void runOnOperation() override {
    for (CanonicalLoop &Loop : getInnermostCanonicalLoops(getOperation()))
      if (prefetch(Loop, Distance) && Changed)
        ++*Changed;
  }

  ChangeCounter *Changed = nullptr;

  Option<unsigned> Distance{
      *this, "distance",
      llvm::cl::desc("Number of iterations to prefetch ahead"),
      llvm::cl::init(8)};
};

} // namespace

std::unique_ptr<mlir::Pass> createPrefetchPass(unsigned Distance,
                                               ChangeCounter *Changed) {
  return std::make_unique<PrefetchPass>(Distance, Changed);
}

void registerPrefetchPass() { mlir::PassRegistration<PrefetchPass>(); }

} // namespace optimization

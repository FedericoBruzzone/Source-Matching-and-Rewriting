#pragma once

#include "clang/CIR/Dialect/IR/CIRDialect.h"
#include "mlir/IR/IRMapping.h"
#include "llvm/ADT/SmallVector.h"
#include <optional>
#include <string>

namespace optimization {

/// A cir.for that counts up a memory IV by a constant step towards a bound
/// the loop does not change:
///
///   iv = lb;  for (; iv < ub; iv += step) body    (or iv <= ub)
///
/// The body does not write iv or ub, does not leak their address and does not
/// leave the loop early. Transformations can then clone the body and rewrite
/// cond and step without changing what the loop computes.
struct CanonicalLoop {
  cir::ForOp Loop;
  /// The cir.alloca holding the IV. Its type is the integer type of the IV.
  cir::AllocaOp IV;
  /// The value stored into the IV right before the loop, if there is one.
  std::optional<mlir::Value> LowerBound;
  /// The bound, computed in the cond region from values the loop keeps.
  mlir::Value UpperBound;
  /// lt or le, with the IV on the left.
  cir::CmpOpKind Pred;
  /// Constant and positive.
  int64_t Step;
  /// Known when both bounds are constants.
  std::optional<int64_t> TripCount;
};

/// Every use of Alloca reads or writes the slot directly: its address is not
/// stored or passed anywhere, so only the loads and stores we see touch it.
bool isPrivateSlot(cir::AllocaOp Alloca);

/// Recognizes Loop as a canonical loop. On failure, Reason (if given) says
/// which condition does not hold.
std::optional<CanonicalLoop> matchCanonicalLoop(cir::ForOp Loop,
                                                std::string *Reason = nullptr);

/// The canonical loops of Func that contain no other loop and whose body is a
/// single block.
llvm::SmallVector<CanonicalLoop> getInnermostCanonicalLoops(cir::FuncOp Func);

/// The block that holds the statements of the body of Loop. clang wraps the
/// body of a loop written with braces in a scope, and this is the block of that
/// scope.
mlir::Block &getBodyStatements(cir::ForOp Loop);

/// Clones the operations that compute Value inside Home, which is a block that
/// does not dominate the insertion point, and returns the clone of Value.
mlir::Value cloneValue(mlir::OpBuilder &Builder, mlir::Value Value,
                       mlir::Block *Home, mlir::IRMapping &Mapping);

} // namespace optimization

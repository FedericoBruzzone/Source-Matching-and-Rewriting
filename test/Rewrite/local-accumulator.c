// The loop of the pattern accumulates into sum, a variable the pattern declares
// before the loop. In the input that variable is read after the loop, so the
// replacement must accumulate into the input's sum, not into a copy of its own.
//
// RUN: smr %s %S/Inputs/local-accumulator.pat -o %t.mlir 2>&1 | FileCheck %s --check-prefix=LOG
// RUN: FileCheck %s --input-file=%t.mlir
//
// LOG: Applying rewrite

// CHECK-LABEL: cir.func {{.*}}@total(
// CHECK:         %[[SUM:.*]] = cir.alloca "sum"
// CHECK-NOT:     cir.alloca "sum"
// CHECK:         cir.for
// CHECK:         cir.prefetch
// CHECK:         %[[NEW:.*]] = cir.add {{.*}} : !s64i
// CHECK-NEXT:    cir.store {{.*}}%[[NEW]], %[[SUM]]
// CHECK:         cir.load {{.*}}%[[SUM]]
// CHECK:         cir.return
long total(int *a, int n) {
  long sum = 0;
  for (int i = 0; i < n; ++i)
    sum += a[i];
  return sum;
}

// A pattern selects the loop and prefetch(4) looks four iterations ahead.
//
// RUN: smr %s %S/Inputs/prefetch.pat -o %t.mlir | FileCheck %s --check-prefix=LOG
// RUN: FileCheck %s --input-file=%t.mlir
//
// LOG: Applying optimization: prefetch(4)

// CHECK-LABEL: cir.func {{.*}}@lookup(
// CHECK:         cir.for
// CHECK:           cir.const #cir.int<4>
// CHECK:           cir.if
// CHECK:             cir.prefetch
int lookup(int *indices, int *table, int n) {
  int sum = 0;
  for (int i = 0; i < n; ++i) {
    int idx = indices[i];
    sum += table[idx];
  }
  return sum;
}

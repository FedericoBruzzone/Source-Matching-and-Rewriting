// A match that leaves an argument of the pattern unbound has no value to give
// the replacement. The rewrite is dropped and the input stays as it is.
//
// RUN: smr %s %S/Inputs/unbound-argument.pat -o %t.mlir 2>&1 | FileCheck %s --check-prefix=LOG
// RUN: FileCheck %s --input-file=%t.mlir
//
// LOG: Removed rewrite {{[0-9]+}} due to problems with arguments.

// CHECK-LABEL: cir.func {{.*}}@chain(
// CHECK:         cir.for
// CHECK:         cir.for
// CHECK-NOT:     cir.for
// CHECK:         cir.return
void chain(float *a, float *b, float *c, int n) {
  for (int i = 0; i < n; ++i)
    a[i] = b[i];
  for (int i = 0; i < n; ++i)
    c[i] = a[i];
}

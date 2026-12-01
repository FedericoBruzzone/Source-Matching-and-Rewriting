// A pattern matches through its first operation with regions only. Replacing
// that loop with the whole pattern would leave the second loop of the input in
// place and run it twice, so the rewrite is dropped.
//
// RUN: smr %s %S/Inputs/two-loop-pattern.pat -o %t.mlir 2>&1 | FileCheck %s --check-prefix=LOG
// RUN: FileCheck %s --input-file=%t.mlir
//
// LOG: Removed rewrite {{[0-9]+}} due to problems with arguments.

// CHECK-LABEL: cir.func {{.*}}@pair(
// CHECK:         cir.for
// CHECK:         cir.for
// CHECK-NOT:     cir.for
// CHECK:         cir.return
void pair(float *a, float *b, int n) {
  for (int i = 0; i < n; ++i)
    a[i] = b[i];
  for (int i = 0; i < n; ++i)
    a[i] = b[i] + 1.0f;
}

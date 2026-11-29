// --smr-prefetch adds, to the innermost canonical loops, a prefetch of what
// each load reads a few iterations later (distance, 8 by default). The loads
// that depend on a value read from memory are guarded by the loop condition.
//
// RUN: clang -fclangir -ffp-contract=off -emit-cir %s -o %t.cir
// RUN: smr-opt --smr-prefetch %t.cir | FileCheck %s
// RUN: smr-opt --smr-prefetch=distance=3 %t.cir | FileCheck %s --check-prefix=DIST

struct entry { int key; int value; };

// The load of indices[i] is prefetched without a guard, the load of the table
// only when the later iteration is inside the loop.
// CHECK-LABEL: cir.func {{.*}} @lookup(
// CHECK:         cir.for
// CHECK:           cir.const #cir.int<8>
// CHECK:           cir.prefetch read locality(3) {{.*}} : !cir.ptr<!void>
// CHECK:           cir.cmp lt
// CHECK:           cir.if
// CHECK:             cir.get_member
// CHECK:             cir.prefetch read locality(3) {{.*}} : !cir.ptr<!void>
// CHECK:           }
// CHECK-NOT:       cir.prefetch
// CHECK:         cir.return
int lookup(int *indices, struct entry *table, int n) {
  int sum = 0;
  for (int i = 0; i < n; ++i) {
    int idx = indices[i];
    sum += table[idx].value;
  }
  return sum;
}

// CHECK-LABEL: cir.func {{.*}} @stream(
// CHECK:         cir.for
// CHECK:           cir.prefetch
// CHECK-NOT:       cir.prefetch
// CHECK-NOT:       cir.if
// CHECK:         cir.return
void stream(float *a, float *b, int n) {
  for (int i = 0; i < n; ++i)
    a[i] = b[i] * 2.0f;
}

// The distance is in iterations: with a step of 2 and a distance of 3 the
// prefetch is 6 values of i ahead.
// CHECK-LABEL: cir.func {{.*}} @step(
// DIST-LABEL: cir.func {{.*}} @step(
// DIST:         cir.const #cir.int<6>
// DIST:         cir.prefetch
void step(int *a, int *b, int n) {
  for (int i = 0; i < n; i += 2)
    a[i] = b[i];
}

// A load at the same address in every iteration has nothing to prefetch.
// CHECK-LABEL: cir.func {{.*}} @invariant(
// CHECK-NOT:     cir.prefetch
// CHECK:         cir.return
void invariant(int *a, int *p, int n) {
  for (int i = 0; i < n; ++i)
    a[i] = *p;
}

int f(int);

// The index comes from a call, which cannot be repeated.
// CHECK-LABEL: cir.func {{.*}} @call(
// CHECK-NOT:     cir.prefetch
// CHECK:         cir.return
void call(int *a, int *b, int n) {
  for (int i = 0; i < n; ++i)
    a[i] = b[f(i)];
}

// A division could trap in a later iteration.
// CHECK-LABEL: cir.func {{.*}} @divide(
// CHECK-NOT:     cir.prefetch
// CHECK:         cir.return
void divide(int *a, int *b, int n, int d) {
  for (int i = 0; i < n; ++i)
    a[i] = b[100 / (i + d)];
}

// A loop that is not canonical is left alone.
// CHECK-LABEL: cir.func {{.*}} @scan(
// CHECK-NOT:     cir.prefetch
// CHECK:         cir.return
void scan(int *a, int *b) {
  for (int i = 0; b[i] != 0; ++i)
    a[i] = b[i];
}

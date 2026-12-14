// fast_math marks the floating point operations of the matched code as fast,
// so that LLVM may reassociate the reduction and vectorize it. The rest of the
// module keeps strict semantics: a compensated sum must stay compensated.
//
// RUN: smr %s %S/Inputs/fast-math-flags.pat -o %t.mlir
// RUN: FileCheck %s --input-file=%t.mlir

// CHECK-LABEL: cir.func {{.*}}@dot(
// CHECK:         cir.fmul {{.*}} <fastmath_flags = [fast]>
// CHECK:         cir.fadd {{.*}} <fastmath_flags = [fast]>
// CHECK:         cir.return
double dot(double *x, double *y, int n) {
  double s = 0.0;
  for (int i = 0; i < n; ++i)
    s += x[i] * y[i];
  return s;
}

// CHECK-LABEL: cir.func {{.*}}@kahan(
// CHECK-NOT:     fastmath_flags
// CHECK:         cir.return
double kahan(double *x, int n) {
  double s = 0.0, c = 0.0;
  for (int i = 0; i < n; ++i) {
    double y = x[i] - c;
    double t = s + y;
    c = (t - s) - y;
    s = t;
  }
  return s;
}

// A program with a hot dot product and a compensated sum. Floating point
// reassociation lets the dot product be vectorized, and destroys the
// compensated sum. -ffast-math applies it to both, a pattern only to the dot
// product.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

double dot(double *x, double *y, int n);
double kahan(double *x, int n);

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 4096;
  int reps = argc > 2 ? atoi(argv[2]) : 50000;
  int m = argc > 3 ? atoi(argv[3]) : 1 << 20;

  double *x = bench_alloc(n * sizeof(double), 0);
  double *y = bench_alloc(n * sizeof(double), 1);
  uint64_t seed = 42;
  for (int i = 0; i < n; ++i) {
    x[i] = (double)(bench_rand(&seed) % 1000) / 997.0;
    y[i] = (double)(bench_rand(&seed) % 1000) / 991.0;
  }
  // One large value and many tiny ones: the naive sum loses every tiny one.
  double *z = bench_alloc(m * sizeof(double), 2);
  z[0] = 1.0;
  for (int i = 1; i < m; ++i)
    z[i] = 1e-16;

  double d = 0.0;
  double start = bench_now();
  for (int r = 0; r < reps; ++r)
    d += dot(x, y, n);
  double time_dot = bench_now() - start;

  start = bench_now();
  double k = kahan(z, m);
  double time_kahan = bench_now() - start;

  printf("check_dot=%.17g\ncheck_kahan=%.17g\n", d, k);
  printf("time=%.9f\ntime_dot=%.9f\ntime_kahan=%.9f\n", time_dot + time_kahan,
         time_dot, time_kahan);
  return 0;
}

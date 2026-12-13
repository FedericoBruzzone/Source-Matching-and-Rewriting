// A prefix sum, a recurrence that cannot be vectorized, next to independent
// floating point work that can. Together nothing is vectorized. Split, the
// second loop is. The arrays fit in the cache, so the loop is compute bound.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

void mixed(int *p, int *q, float *x, float *y, int n);

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 4096;
  int reps = argc > 2 ? atoi(argv[2]) : 50000;

  int *p = bench_alloc(n * sizeof(int), 0);
  int *q = bench_alloc(n * sizeof(int), 1);
  float *x = bench_alloc(n * sizeof(float), 2);
  float *y = bench_alloc(n * sizeof(float), 3);
  uint64_t seed = 42;
  for (int i = 0; i < n; ++i) {
    q[i] = (int)(bench_rand(&seed) % 7);
    x[i] = (float)(bench_rand(&seed) % 1000) / 100.0f;
  }

  double check = 0.0;
  double start = bench_now();
  for (int r = 0; r < reps; ++r) {
    p[0] = r;
    mixed(p, q, x, y, n);
    check += p[n - 1];
  }
  double time = bench_now() - start;

  for (int i = 1; i < n; ++i)
    check += y[i];
  printf("check=%.17g\ntime=%.9f\n", check, time);
  return 0;
}

// Matrix multiplication in the textbook i, j, k order. The k loop walks a
// column of b, one cache line and often one page per iteration, so without
// tiling nothing of b is reused from the cache.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

void matmul(double *a, double *b, double *c, int n);

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 1024;
  size_t bytes = (size_t)n * n * sizeof(double);

  double *a = bench_alloc(bytes, 0);
  double *b = bench_alloc(bytes, 1);
  double *c = bench_alloc(bytes, 2);
  uint64_t seed = 42;
  for (size_t i = 0; i < (size_t)n * n; ++i) {
    a[i] = (double)(bench_rand(&seed) % 100) / 64.0;
    b[i] = (double)(bench_rand(&seed) % 100) / 32.0;
    c[i] = 0.0;
  }

  double start = bench_now();
  matmul(a, b, c, n);
  double time = bench_now() - start;

  double check = 0.0;
  for (size_t i = 0; i < (size_t)n * n; ++i)
    check += c[i];
  printf("check=%.17g\ntime=%.9f\n", check, time);
  return 0;
}

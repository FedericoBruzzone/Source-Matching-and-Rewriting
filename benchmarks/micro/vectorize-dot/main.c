// A single precision dot product. Without permission to reassociate, LLVM
// keeps the additions in order and the loop scalar. The vectorize directive
// builds vector accumulators, -ffast-math lets LLVM do it for the whole file.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

float dot(float *x, float *y, int n);

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 4096;
  int reps = argc > 2 ? atoi(argv[2]) : 100000;

  float *x = bench_alloc(n * sizeof(float), 0);
  float *y = bench_alloc(n * sizeof(float), 1);
  uint64_t seed = 42;
  for (int i = 0; i < n; ++i) {
    x[i] = (float)(bench_rand(&seed) % 1000) / 997.0f;
    y[i] = (float)(bench_rand(&seed) % 1000) / 991.0f;
  }

  double check = 0.0;
  double start = bench_now();
  for (int r = 0; r < reps; ++r)
    check += dot(x, y, n);
  double time = bench_now() - start;

  printf("check=%.9g\ntime=%.9f\n", check / reps, time);
  return 0;
}

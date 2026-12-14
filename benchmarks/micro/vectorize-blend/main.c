// Eight arrays, three of them written. Proving at run time that none overlaps
// takes more checks than LLVM is willing to emit, so it leaves the loop
// scalar. The pattern states that the arrays do not overlap.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

void blend(float *o1, float *o2, float *o3, float *a, float *b, float *c,
           float *d, float *e, int n);

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 2048;
  int reps = argc > 2 ? atoi(argv[2]) : 100000;

  float *v[8];
  uint64_t seed = 42;
  for (int k = 0; k < 8; ++k) {
    v[k] = bench_alloc(n * sizeof(float), k);
    for (int i = 0; i < n; ++i)
      v[k][i] = (float)(bench_rand(&seed) % 1000) / 500.0f;
  }

  double start = bench_now();
  for (int r = 0; r < reps; ++r)
    blend(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], n);
  double time = bench_now() - start;

  double check = 0.0;
  for (int k = 0; k < 3; ++k)
    for (int i = 0; i < n; ++i)
      check += v[k][i];
  printf("check=%.17g\ntime=%.9f\n", check, time);
  return 0;
}

// Two element-wise sweeps per time step over arrays larger than the last
// level cache. Apart they stream six arrays per element and step, fused four:
// b[i] is used right after it is written.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

void step(float *a, float *b, float *c, int n, int steps);

int main(int argc, char **argv) {
  int n = argc > 1 ? atoi(argv[1]) : 1 << 24;
  int steps = argc > 2 ? atoi(argv[2]) : 10;

  float *a = bench_alloc(n * sizeof(float), 0);
  float *b = bench_alloc(n * sizeof(float), 1);
  float *c = bench_alloc(n * sizeof(float), 2);
  uint64_t seed = 42;
  for (int i = 0; i < n; ++i) {
    a[i] = (float)(bench_rand(&seed) % 1000) / 1000.0f;
    b[i] = 0.0f;
    c[i] = (float)(bench_rand(&seed) % 1000) / 4000.0f;
  }

  double start = bench_now();
  step(a, b, c, n, steps);
  double time = bench_now() - start;

  double check = 0.0;
  for (int i = 0; i < n; ++i)
    check += (double)a[i] + (double)b[i];
  printf("check=%.17g\ntime=%.9f\n", check, time);
  return 0;
}

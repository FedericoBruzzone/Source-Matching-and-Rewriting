// Random gather from a table much larger than the last level cache. The
// hardware prefetcher cannot predict the addresses, a software prefetch of
// table[indices[i + D]] can.
#include "bench.h"
#include <stdio.h>
#include <stdlib.h>

long gather(int *indices, int *table, int n);

int main(int argc, char **argv) {
  int table_log2 = argc > 1 ? atoi(argv[1]) : 25;
  int n = argc > 2 ? atoi(argv[2]) : 1 << 24;
  int reps = argc > 3 ? atoi(argv[3]) : 3;
  int size = 1 << table_log2;

  int *table = bench_alloc((size_t)size * sizeof(int), 0);
  int *indices = bench_alloc((size_t)n * sizeof(int), 1);
  uint64_t seed = 42;
  for (int i = 0; i < size; ++i)
    table[i] = (int)(bench_rand(&seed) & 0xffff);
  for (int i = 0; i < n; ++i)
    indices[i] = (int)(bench_rand(&seed) & (uint64_t)(size - 1));

  long check = 0;
  double start = bench_now();
  for (int r = 0; r < reps; ++r)
    check += gather(indices, table, n);
  double time = bench_now() - start;

  printf("check=%ld\ntime=%.9f\n", check, time);
  return 0;
}

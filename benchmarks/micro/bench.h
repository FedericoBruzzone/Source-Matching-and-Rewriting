#ifndef BENCH_H
#define BENCH_H

#include <stdint.h>
#include <stdlib.h>
#include <time.h>

static inline double bench_now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

// xorshift64, so every configuration sees the same input.
static inline uint64_t bench_rand(uint64_t *state) {
  uint64_t x = *state;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  return *state = x;
}

// Large buffers come from mmap, all aligned to a page. Arrays that share their
// low address bits make the core see false dependences between a store to one
// and a load from another (4K aliasing), which would hide the effect being
// measured. The k-th array starts k * 1088 bytes (17 cache lines) into its
// allocation. The memory is not freed, the process exits right after.
static inline void *bench_alloc(size_t bytes, int k) {
  char *p = malloc(bytes + 4096);
  return p + (size_t)k * 1088 % 4096;
}

#endif

c {
void step(float *a, float *b, float *c, int n, int steps) {
  for (int t = 0; t < steps; ++t) {
    for (int i = 0; i < n; ++i)
      b[i] = a[i] * 0.5f + c[i];
    for (int i = 0; i < n; ++i)
      a[i] = b[i] * 0.25f + c[i];
  }
}
} [fusion, unroll(4)]

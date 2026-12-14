c {
void mixed(int *p, int *q, float *x, float *y, int n) {
  for (int i = 1; i < n; ++i) {
    p[i] = p[i - 1] + q[i];
    y[i] = x[i] * x[i] * 0.5f + x[i] * 0.25f + 1.0f / (x[i] + 1.0f);
  }
}
} [fission]

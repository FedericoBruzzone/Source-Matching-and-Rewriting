c {
void blend(float *o1, float *o2, float *o3, float *a, float *b, float *c,
           float *d, float *e, int n) {
  for (int i = 0; i < n; ++i) {
    o1[i] = a[i] * b[i] + c[i];
    o2[i] = d[i] * e[i] - a[i];
    o3[i] = b[i] * c[i] + d[i] * e[i];
  }
}
} [vectorize]

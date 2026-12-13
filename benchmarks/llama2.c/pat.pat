$pipe_vec = [vectorize]

c {
void matmul0(float* xout, float* x, float* w, int n, int d) {
    for (int i = 0; i < d; i++) {
        float val = 0.0f;
        for (int j = 0; j < n; j++) {
            val += w[i * n + j] * x[j];
        }
        xout[i] = val;
    }
}
} [$pipe_vec]

c{
void sdot0(int N, float *x, float *y, float out)
{
  for (int i = 0; i < N; ++i) {
    out += x[i] * y[i];
  }
}
} [$pipe_vec]

c{
void rmsnorm0(int N, float *x, float *o, float *weight, float ss)
{
  for (int j = 0; j < N; j++) {
    o[j] = weight[j] * (ss * x[j]);
}
}
} [$pipe_vec]
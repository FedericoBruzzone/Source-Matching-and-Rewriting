c {
void nest_0(int n, int m,
   double alpha,
   double beta,
   double C[ 1200 + 0][1200 + 0],
   double A[ 1200 + 0][1000 + 0])
{
  int i, j, k;
  for (i = 0; i < n; i++) {
    for (j = 0; j <= i; j++)
      C[i][j] *= beta;
    for (k = 0; k < m; k++) {
      for (j = 0; j <= i; j++)
        C[i][j] += alpha * A[i][k] * A[j][k];
    }
  }
}
} [tiling(32), vectorize]

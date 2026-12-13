c {
void nest_0(int ni, int nj, int nk,
   double alpha,
   double beta,
   double C[ 1000 + 0][1100 + 0],
   double A[ 1000 + 0][1200 + 0],
   double B[ 1200 + 0][1100 + 0])
{
  int i, j, k;
  for (i = 0; i < ni; i++) {
    for (j = 0; j < nj; j++)
 C[i][j] *= beta;
    for (k = 0; k < nk; k++) {
       for (j = 0; j < nj; j++)
   C[i][j] += alpha * A[i][k] * B[k][j];
    }
  }
}
} [tiling(32), vectorize]

c {
void nest_0(int ni, int nj, int nk, int nl,
  double alpha,
  double beta,
  double tmp[ 800 + 0][900 + 0],
  double A[ 800 + 0][1100 + 0],
  double B[ 1100 + 0][900 + 0],
  double C[ 900 + 0][1200 + 0],
  double D[ 800 + 0][1200 + 0])
{
  int i, j, k;
  for (i = 0; i < ni; i++)
    for (j = 0; j < nj; j++)
      {
 tmp[i][j] = 0.0;
 for (k = 0; k < nk; ++k)
   tmp[i][j] += alpha * A[i][k] * B[k][j];
      }
}
} [tiling(32), vectorize]

c {
void nest_1(int ni, int nj, int nk, int nl,
  double alpha,
  double beta,
  double tmp[ 800 + 0][900 + 0],
  double A[ 800 + 0][1100 + 0],
  double B[ 1100 + 0][900 + 0],
  double C[ 900 + 0][1200 + 0],
  double D[ 800 + 0][1200 + 0])
{
  int i, j, k;
  for (i = 0; i < ni; i++)
    for (j = 0; j < nl; j++)
      {
 D[i][j] *= beta;
 for (k = 0; k < nj; ++k)
   D[i][j] += tmp[i][k] * C[k][j];
      }
}
} [tiling(32), vectorize]

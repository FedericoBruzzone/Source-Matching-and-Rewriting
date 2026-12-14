c {
void nest_0(int ni, int nj, int nk, int nl, int nm,
  double E[ 800 + 0][900 + 0],
  double A[ 800 + 0][1000 + 0],
  double B[ 1000 + 0][900 + 0],
  double F[ 900 + 0][1100 + 0],
  double C[ 900 + 0][1200 + 0],
  double D[ 1200 + 0][1100 + 0],
  double G[ 800 + 0][1100 + 0])
{
  int i, j, k;
  for (i = 0; i < ni; i++)
    for (j = 0; j < nj; j++)
      {
 E[i][j] = 0.0;
 for (k = 0; k < nk; ++k)
   E[i][j] += A[i][k] * B[k][j];
      }
}
} [tiling(32), vectorize]

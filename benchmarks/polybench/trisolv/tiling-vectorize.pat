c {
void nest_0(int n,
      double L[ 2000 + 0][2000 + 0],
      double x[ 2000 + 0],
      double b[ 2000 + 0])
{
  int i, j;
  for (i = 0; i < n; i++)
    {
      x[i] = b[i];
      for (j = 0; j <i; j++)
        x[i] -= L[i][j] * x[j];
      x[i] = x[i] / L[i][i];
    }
}
} [tiling(32), vectorize]

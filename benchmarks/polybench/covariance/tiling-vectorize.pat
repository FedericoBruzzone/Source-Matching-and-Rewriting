c {
void nest_0(int m, int n,
         double float_n,
         double data[ 1400 + 0][1200 + 0],
         double cov[ 1200 + 0][1200 + 0],
         double mean[ 1200 + 0])
{
  int i, j, k;
  for (j = 0; j < m; j++)
    {
      mean[j] = 0.0;
      for (i = 0; i < n; i++)
        mean[j] += data[i][j];
      mean[j] /= float_n;
    }
}
} [tiling(32), vectorize]

c {
void nest_1(int m, int n,
         double float_n,
         double data[ 1400 + 0][1200 + 0],
         double cov[ 1200 + 0][1200 + 0],
         double mean[ 1200 + 0])
{
  int i, j, k;
  for (i = 0; i < n; i++)
    for (j = 0; j < m; j++)
      data[i][j] -= mean[j];
}
} [tiling(32), vectorize]

c {
void nest_2(int m, int n,
         double float_n,
         double data[ 1400 + 0][1200 + 0],
         double cov[ 1200 + 0][1200 + 0],
         double mean[ 1200 + 0])
{
  int i, j, k;
  for (i = 0; i < m; i++)
    for (j = i; j < m; j++)
      {
        cov[i][j] = 0.0;
        for (k = 0; k < n; k++)
   cov[i][j] += data[k][i] * data[k][j];
        cov[i][j] /= (float_n - 1.0);
        cov[j][i] = cov[i][j];
      }
}
} [tiling(32), vectorize]

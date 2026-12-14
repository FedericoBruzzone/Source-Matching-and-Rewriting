c {
void nest_0(int m, int n,
   double float_n,
   double data[ 1400 + 0][1200 + 0],
   double corr[ 1200 + 0][1200 + 0],
   double mean[ 1200 + 0],
   double stddev[ 1200 + 0])
{
  int i, j, k;
  double eps = 0.1;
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
   double corr[ 1200 + 0][1200 + 0],
   double mean[ 1200 + 0],
   double stddev[ 1200 + 0])
{
  int i, j, k;
  double eps = 0.1;
  for (j = 0; j < m; j++)
    {
      stddev[j] = 0.0;
      for (i = 0; i < n; i++)
        stddev[j] += (data[i][j] - mean[j]) * (data[i][j] - mean[j]);
      stddev[j] /= float_n;
      stddev[j] = sqrt(stddev[j]);
      stddev[j] = stddev[j] <= eps ? 1.0 : stddev[j];
    }
}
} [tiling(32), vectorize]

c {
void nest_2(int m, int n,
   double float_n,
   double data[ 1400 + 0][1200 + 0],
   double corr[ 1200 + 0][1200 + 0],
   double mean[ 1200 + 0],
   double stddev[ 1200 + 0])
{
  int i, j, k;
  double eps = 0.1;
  for (i = 0; i < n; i++)
    for (j = 0; j < m; j++)
      {
        data[i][j] -= mean[j];
        data[i][j] /= sqrt(float_n) * stddev[j];
      }
}
} [tiling(32), vectorize]

c {
void nest_3(int m, int n,
   double float_n,
   double data[ 1400 + 0][1200 + 0],
   double corr[ 1200 + 0][1200 + 0],
   double mean[ 1200 + 0],
   double stddev[ 1200 + 0])
{
  int i, j, k;
  double eps = 0.1;
  for (i = 0; i < m-1; i++)
    {
      corr[i][i] = 1.0;
      for (j = i+1; j < m; j++)
        {
          corr[i][j] = 0.0;
          for (k = 0; k < n; k++)
            corr[i][j] += (data[k][i] * data[k][j]);
          corr[j][i] = corr[i][j];
        }
    }
}
} [tiling(32), vectorize]

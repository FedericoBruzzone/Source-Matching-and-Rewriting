c {
void nest_0(int m, int n,
   double alpha,
   double beta,
   double C[ 1000 + 0][1200 + 0],
   double A[ 1000 + 0][1000 + 0],
   double B[ 1000 + 0][1200 + 0])
{
  int i, j, k;
  double temp2;
  for (i = 0; i < m; i++)
      for (j = 0; j < n; j++ )
      {
        temp2 = 0;
        for (k = 0; k < i; k++) {
           C[k][j] += alpha*B[i][j] * A[i][k];
           temp2 += B[k][j] * A[i][k];
        }
        C[i][j] = beta * C[i][j] + alpha*B[i][j] * A[i][i] + alpha * temp2;
     }
}
} [tiling(32), vectorize]

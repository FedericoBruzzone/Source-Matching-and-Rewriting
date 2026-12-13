c {
void nest_0(int m, int n,
   double alpha,
   double A[ 1000 + 0][1000 + 0],
   double B[ 1000 + 0][1200 + 0])
{
  int i, j, k;
  for (i = 0; i < m; i++)
     for (j = 0; j < n; j++) {
        for (k = i+1; k < m; k++)
           B[i][j] += A[k][i] * B[k][j];
        B[i][j] = alpha * B[i][j];
     }
}
} [tiling(32), vectorize]

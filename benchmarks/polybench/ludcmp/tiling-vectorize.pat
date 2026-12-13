c {
void nest_0(int n,
     double A[ 2000 + 0][2000 + 0],
     double b[ 2000 + 0],
     double x[ 2000 + 0],
     double y[ 2000 + 0])
{
  int i, j, k;
  double w;
  for (i = 0; i < n; i++) {
    for (j = 0; j <i; j++) {
       w = A[i][j];
       for (k = 0; k < j; k++) {
          w -= A[i][k] * A[k][j];
       }
        A[i][j] = w / A[j][j];
    }
   for (j = i; j < n; j++) {
       w = A[i][j];
       for (k = 0; k < i; k++) {
          w -= A[i][k] * A[k][j];
       }
       A[i][j] = w;
    }
  }
}
} [tiling(32), vectorize]

c {
void nest_1(int n,
     double A[ 2000 + 0][2000 + 0],
     double b[ 2000 + 0],
     double x[ 2000 + 0],
     double y[ 2000 + 0])
{
  int i, j, k;
  double w;
  for (i = 0; i < n; i++) {
     w = b[i];
     for (j = 0; j < i; j++)
        w -= A[i][j] * y[j];
     y[i] = w;
  }
}
} [tiling(32), vectorize]

c {
void nest_2(int n,
     double A[ 2000 + 0][2000 + 0],
     double b[ 2000 + 0],
     double x[ 2000 + 0],
     double y[ 2000 + 0])
{
  int i, j, k;
  double w;
  for (i = n-1; i >=0; i--) {
     w = y[i];
     for (j = i+1; j < n; j++)
        w -= A[i][j] * x[j];
     x[i] = w / A[i][i];
  }
}
} [tiling(32), vectorize]

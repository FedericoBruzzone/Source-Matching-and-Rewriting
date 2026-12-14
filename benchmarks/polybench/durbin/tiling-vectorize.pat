c {
void nest_0(int n,
     double r[ 2000 + 0],
     double y[ 2000 + 0])
{
  double z[2000];
  double alpha;
  double beta;
  double sum;
  int i,k;
  for (k = 1; k < n; k++) {
   beta = (1-alpha*alpha)*beta;
   sum = 0.0;
   for (i=0; i<k; i++) {
      sum += r[k-i-1]*y[i];
   }
   alpha = - (r[k] + sum)/beta;
   for (i=0; i<k; i++) {
      z[i] = y[i] + alpha*y[k-i-1];
   }
   for (i=0; i<k; i++) {
     y[i] = z[i];
   }
   y[k] = alpha;
 }
}
} [tiling(32), vectorize]

double dot(double *x, double *y, int n) {
  double s = 0.0;
  for (int i = 0; i < n; ++i)
    s += x[i] * y[i];
  return s;
}

// Compensated summation. Reassociation proves the compensation c is zero and
// turns it back into the naive sum, so it must not be built with -ffast-math.
double kahan(double *x, int n) {
  double s = 0.0, c = 0.0;
  for (int i = 0; i < n; ++i) {
    double y = x[i] - c;
    double t = s + y;
    c = (t - s) - y;
    s = t;
  }
  return s;
}

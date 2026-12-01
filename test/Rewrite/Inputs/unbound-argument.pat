c {
void chain(float *a, float *b, float *c, int n)
{
  for (int i = 0; i < n; ++i)
    a[i] = b[i];
  for (int i = 0; i < n; ++i)
    c[i] = a[i];
}
} [dce]

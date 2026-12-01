c {
void pair(float *a, float *b, int n)
{
  for (int i = 0; i < n; ++i)
    a[i] = b[i];
  for (int i = 0; i < n; ++i)
    a[i] = b[i] + 1.0f;
}
} [dce]

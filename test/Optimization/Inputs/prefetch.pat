c {
int lookup(int *indices, int *table, int n)
{
  int sum = 0;
  for (int i = 0; i < n; ++i) {
    int idx = indices[i];
    sum += table[idx];
  }
  return sum;
}
} [prefetch(4)]

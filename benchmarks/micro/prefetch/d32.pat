c {
long gather(int *indices, int *table, int n) {
  long sum = 0;
  for (int i = 0; i < n; ++i)
    sum += table[indices[i]];
  return sum;
}
} [prefetch(32)]

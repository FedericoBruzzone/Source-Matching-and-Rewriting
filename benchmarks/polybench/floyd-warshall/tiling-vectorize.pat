c {
void nest_0(int n,
      int path[ 2800 + 0][2800 + 0])
{
  int i, j, k;
  for (k = 0; k < n; k++)
    {
      for(i = 0; i < n; i++)
 for (j = 0; j < n; j++)
   path[i][j] = path[i][j] < path[i][k] + path[k][j] ?
     path[i][j] : path[i][k] + path[k][j];
    }
}
} [tiling(32), vectorize]

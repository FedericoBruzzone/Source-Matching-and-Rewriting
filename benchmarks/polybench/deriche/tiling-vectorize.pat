c {
void nest_0(int w, int h, float alpha,
       float imgIn[ 4096 + 0][2160 + 0],
       float imgOut[ 4096 + 0][2160 + 0],
       float y1[ 4096 + 0][2160 + 0],
       float y2[ 4096 + 0][2160 + 0])
{
  int i,j;
  float xm1, tm1, ym1, ym2;
  float xp1, xp2;
  float tp1, tp2;
  float yp1, yp2;
  float k;
  float a1, a2, a3, a4, a5, a6, a7, a8;
  float b1, b2, c1, c2;
  for (i=0; i<w; i++) {
        ym1 = 0.0f;
        ym2 = 0.0f;
        xm1 = 0.0f;
        for (j=0; j<h; j++) {
            y1[i][j] = a1*imgIn[i][j] + a2*xm1 + b1*ym1 + b2*ym2;
            xm1 = imgIn[i][j];
            ym2 = ym1;
            ym1 = y1[i][j];
        }
    }
}
} [tiling(32), vectorize]

c {
void nest_1(int w, int h, float alpha,
       float imgIn[ 4096 + 0][2160 + 0],
       float imgOut[ 4096 + 0][2160 + 0],
       float y1[ 4096 + 0][2160 + 0],
       float y2[ 4096 + 0][2160 + 0])
{
  int i,j;
  float xm1, tm1, ym1, ym2;
  float xp1, xp2;
  float tp1, tp2;
  float yp1, yp2;
  float k;
  float a1, a2, a3, a4, a5, a6, a7, a8;
  float b1, b2, c1, c2;
  for (i=0; i<w; i++) {
        yp1 = 0.0f;
        yp2 = 0.0f;
        xp1 = 0.0f;
        xp2 = 0.0f;
        for (j=h-1; j>=0; j--) {
            y2[i][j] = a3*xp1 + a4*xp2 + b1*yp1 + b2*yp2;
            xp2 = xp1;
            xp1 = imgIn[i][j];
            yp2 = yp1;
            yp1 = y2[i][j];
        }
    }
}
} [tiling(32), vectorize]

c {
void nest_2(int w, int h, float alpha,
       float imgIn[ 4096 + 0][2160 + 0],
       float imgOut[ 4096 + 0][2160 + 0],
       float y1[ 4096 + 0][2160 + 0],
       float y2[ 4096 + 0][2160 + 0])
{
  int i,j;
  float xm1, tm1, ym1, ym2;
  float xp1, xp2;
  float tp1, tp2;
  float yp1, yp2;
  float k;
  float a1, a2, a3, a4, a5, a6, a7, a8;
  float b1, b2, c1, c2;
  for (i=0; i<w; i++)
        for (j=0; j<h; j++) {
            imgOut[i][j] = c1 * (y1[i][j] + y2[i][j]);
        }
}
} [tiling(32), vectorize]

c {
void nest_3(int w, int h, float alpha,
       float imgIn[ 4096 + 0][2160 + 0],
       float imgOut[ 4096 + 0][2160 + 0],
       float y1[ 4096 + 0][2160 + 0],
       float y2[ 4096 + 0][2160 + 0])
{
  int i,j;
  float xm1, tm1, ym1, ym2;
  float xp1, xp2;
  float tp1, tp2;
  float yp1, yp2;
  float k;
  float a1, a2, a3, a4, a5, a6, a7, a8;
  float b1, b2, c1, c2;
  for (j=0; j<h; j++) {
        tm1 = 0.0f;
        ym1 = 0.0f;
        ym2 = 0.0f;
        for (i=0; i<w; i++) {
            y1[i][j] = a5*imgOut[i][j] + a6*tm1 + b1*ym1 + b2*ym2;
            tm1 = imgOut[i][j];
            ym2 = ym1;
            ym1 = y1 [i][j];
        }
    }
}
} [tiling(32), vectorize]

c {
void nest_4(int w, int h, float alpha,
       float imgIn[ 4096 + 0][2160 + 0],
       float imgOut[ 4096 + 0][2160 + 0],
       float y1[ 4096 + 0][2160 + 0],
       float y2[ 4096 + 0][2160 + 0])
{
  int i,j;
  float xm1, tm1, ym1, ym2;
  float xp1, xp2;
  float tp1, tp2;
  float yp1, yp2;
  float k;
  float a1, a2, a3, a4, a5, a6, a7, a8;
  float b1, b2, c1, c2;
  for (j=0; j<h; j++) {
        tp1 = 0.0f;
        tp2 = 0.0f;
        yp1 = 0.0f;
        yp2 = 0.0f;
        for (i=w-1; i>=0; i--) {
            y2[i][j] = a7*tp1 + a8*tp2 + b1*yp1 + b2*yp2;
            tp2 = tp1;
            tp1 = imgOut[i][j];
            yp2 = yp1;
            yp1 = y2[i][j];
        }
    }
}
} [tiling(32), vectorize]

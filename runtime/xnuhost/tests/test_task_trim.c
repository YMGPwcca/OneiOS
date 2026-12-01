// SPDX-License-Identifier: MIT
#include "task_trim.h"
#include <assert.h>
int main(void) {
  uint64_t r=1536ull<<20;
  assert(!xh_trim_pressure(false,r,r));
  assert(!xh_trim_pressure(false,2048ull<<20,r));
  assert(xh_trim_pressure(false,r-1,r));
  assert(xh_trim_pressure(true,r,r));
  assert(!xh_trim_pressure(true,r+XH_TRIM_CALM_MARGIN,r));
  assert(xh_trim_due(40,10,0,0,false,30,30));
  assert(!xh_trim_due(40,10,0,1,false,30,30));
  assert(!xh_trim_due(40,10,0,0,true,30,30));
  assert(!xh_trim_due(40,30,20,0,false,10,30));
  assert(xh_trim_due(50,40,20,0,false,10,30));
  assert(!xh_trim_due(40,50,0,0,false,10,30));
  assert(!xh_trim_due(40,0,0,0,false,10,30));
  return 0;
}

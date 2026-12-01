/* SPDX-License-Identifier: MIT */
#include "ahb_flight.h"
#include "ahb_damage.h"
#include <assert.h>
#include <stdio.h>
int main(void)
{
  struct xhd_ahb_flight f = { .screen = -1 };
  unsigned release = 99;
  assert(xhd_ahb_pick(&f) == 0);
  uint64_t a = xhd_ahb_begin(&f, 0);
  assert(xhd_ahb_complete(&f, a, 0, false, &release) && !release);
  assert(f.screen == 0);
  uint64_t b = xhd_ahb_begin(&f, 1), c = xhd_ahb_begin(&f, 2);
  assert(b && c && xhd_ahb_pick(&f) == -1);
  assert(xhd_ahb_complete(&f, b, 1, false, &release) && !release);
  assert(xhd_ahb_pick(&f) == -1); /* no overwrite on coalesced callback */
  assert(xhd_ahb_complete(&f, c, 2, true, &release) && release == 3);
  assert(f.screen == 2 && xhd_ahb_pick(&f) == 0);
  a = xhd_ahb_begin(&f, 0); b = xhd_ahb_begin(&f, 1);
  assert(a && b && !xhd_ahb_complete(&f, b, 1, true, &release));
  assert(f.fault && xhd_ahb_pick(&f) == -1);
  f = (struct xhd_ahb_flight){ .screen = 0 };
  b = xhd_ahb_begin(&f, 1); c = xhd_ahb_begin(&f, 2);
  assert(xhd_ahb_complete(&f, b, 1, false, &release));
  assert(!xhd_ahb_complete(&f, c, 2, false, &release));
  assert(f.fault && xhd_ahb_pick(&f) == -1);
  struct xhd_ahb_damage d;
  xhd_ahb_damage_init(&d, 100, 100);
  struct xhd_rect a1 = {10, 10, 10, 10}, b1 = {20, 20, 10, 10};
  struct xhd_rect lock = xhd_ahb_damage_lock(&d, 0, a1);
  assert(lock.w == 100 && lock.h == 100);
  xhd_ahb_damage_post(&d, 0, &a1);
  xhd_ahb_damage_post(&d, 1, &b1);
  lock = xhd_ahb_damage_lock(&d, 0, a1);
  assert(lock.x == 10 && lock.y == 10 && lock.w == 20 && lock.h == 20);
  assert(d.stale[2].w == 100);
  xhd_ahb_damage_post(&d, 0, &a1);
  assert(!d.stale[0].w && d.stale[1].w == 10);
  puts("AHB ownership and dirty-slot regression");
  return 0;
}

/* SPDX-License-Identifier: MIT */
#ifndef ONEIOS_AHB_DAMAGE_H
#define ONEIOS_AHB_DAMAGE_H
#include "ahb_flight.h"
#include "xhd.h"

/* Only the display thread touches this state. Every slot starts invalid.
 * Pending flush damage is accumulated into all slots except the one updated
 * by the successful post. Never infer a slot's contents from callback order. */
struct xhd_ahb_damage { struct xhd_rect stale[XHD_AHB_SLOTS]; };
static inline void xhd_ahb_damage_init(struct xhd_ahb_damage *d, uint32_t w, uint32_t h)
{
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i)
    d->stale[i] = (struct xhd_rect){0, 0, w, h};
}
static inline struct xhd_rect xhd_ahb_damage_lock(const struct xhd_ahb_damage *d,
                                                unsigned slot, struct xhd_rect pending)
{
  xhd_rect_union(&pending, &d->stale[slot]);
  return pending;
}
static inline void xhd_ahb_damage_post(struct xhd_ahb_damage *d, unsigned slot,
                                       const struct xhd_rect *changed)
{
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i) {
    if (i == slot) d->stale[i] = (struct xhd_rect){0};
    else xhd_rect_union(&d->stale[i], changed);
  }
}
#endif

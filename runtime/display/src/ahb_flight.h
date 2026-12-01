/* SPDX-License-Identifier: MIT
 * Three-slot SurfaceControl ownership model, adapted from upstream dd438690.
 * Serialized by the NDK wrapper; no Android dependencies in host tests. */
#ifndef ONEIOS_AHB_FLIGHT_H
#define ONEIOS_AHB_FLIGHT_H
#include <stdbool.h>
#include <stdint.h>
enum { XHD_AHB_SLOTS = 3, XHD_AHB_MAX_PENDING = 2 };
struct xhd_ahb_flight {
  uint64_t next, pending[XHD_AHB_SLOTS];
  int screen;
  unsigned deferred, cursor;
  bool fault;
};
static inline unsigned xhd_ahb_count(const struct xhd_ahb_flight *f)
{
  unsigned n = 0;
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i) n += f->pending[i] != 0;
  return n;
}
static inline bool xhd_ahb_busy(const struct xhd_ahb_flight *f, unsigned i)
{
  return f->screen == (int)i || f->pending[i] || (f->deferred & (1u << i));
}
static inline int xhd_ahb_pick(const struct xhd_ahb_flight *f)
{
  if (f->fault || xhd_ahb_count(f) >= XHD_AHB_MAX_PENDING) return -1;
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i) {
    unsigned s = (f->cursor + i) % XHD_AHB_SLOTS;
    if (!xhd_ahb_busy(f, s)) return (int)s;
  }
  return -1;
}
static inline uint64_t xhd_ahb_begin(struct xhd_ahb_flight *f, unsigned slot)
{
  if (slot >= XHD_AHB_SLOTS || f->fault || f->next == UINT64_MAX ||
      xhd_ahb_count(f) >= XHD_AHB_MAX_PENDING || xhd_ahb_busy(f, slot)) return 0;
  f->cursor = (slot + 1) % XHD_AHB_SLOTS;
  return f->pending[slot] = ++f->next;
}
/* Return the slots whose prior contents may be released with this fence.
 * No fence + newer pending can mean SurfaceFlinger coalesced the posts.
 * Quarantine both candidates; do not guess on unordered or ambiguous final
 * callbacks. The caller must mark fault on failure to duplicate a fence. */
static inline bool xhd_ahb_complete(struct xhd_ahb_flight *f, uint64_t id, unsigned slot,
                                    bool fence, unsigned *release)
{
  *release = 0;
  if (f->fault || !id || slot >= XHD_AHB_SLOTS || f->pending[slot] != id) {
    f->fault = true; return false;
  }
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i)
    if (f->pending[i] && f->pending[i] < id) { f->fault = true; return false; }
  f->pending[slot] = 0;
  unsigned prev = f->screen < 0 ? 0u : 1u << (unsigned)f->screen;
  if (!fence && xhd_ahb_count(f)) {
    f->deferred |= prev | (1u << slot);
    return true;
  }
  if (!fence && f->deferred) {
    f->fault = true; return false;
  }
  *release = (prev | f->deferred) & ~(1u << slot);
  f->deferred = 0;
  f->screen = (int)slot;
  return true;
}
#endif

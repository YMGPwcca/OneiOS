// SPDX-License-Identifier: MIT
#ifndef XH_DRM_MAILBOX_H
#define XH_DRM_MAILBOX_H
#include <stdbool.h>
#include <stdint.h>
// All transitions are serialized by the display mutex. Only the worker
// touches the CRTC. A READY slot may be replaced, FRONT/FLIP may not.
enum { XHD_DRM_SLOTS = 3 };
struct xh_drm_mailbox {
  int front, flip, ready;
  uint64_t next, submitted;
  bool fault;
};
static inline int xh_drm_writable(const struct xh_drm_mailbox *m) {
  if (m->fault) return -1;
  if (m->ready >= 0) return m->ready;
  for (int i = 0; i < XHD_DRM_SLOTS; ++i)
    if (i != m->front && i != m->flip) return i;
  return -1;
}
static inline bool xh_drm_publish(struct xh_drm_mailbox *m, int slot) {
  if (slot < 0 || slot >= XHD_DRM_SLOTS || m->fault || slot == m->front ||
      slot == m->flip || (m->ready >= 0 && slot != m->ready)) return false;
  m->ready = slot;
  return true;
}
static inline uint64_t xh_drm_submit(struct xh_drm_mailbox *m) {
  if (m->fault || m->flip >= 0 || m->ready < 0 || m->next == UINT64_MAX) return 0;
  m->flip = m->ready; m->ready = -1;
  return m->submitted = ++m->next;
}
static inline bool xh_drm_complete(struct xh_drm_mailbox *m, uint64_t seq) {
  if (m->fault || !seq || m->flip < 0 || seq != m->submitted) {
    m->fault = true; return false;
  }
  m->front = m->flip; m->flip = -1; m->submitted = 0;
  return true;
}
#endif

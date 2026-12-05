/* SPDX-License-Identifier: MIT
 * Write-only AHB presentation: port of upstream 8ded46ce/dd438690.
 * Copies dirty regions from the existing XHD shadow, not zero-copy or panel evidence. */
#define _GNU_SOURCE
#include "ahb_present.h"
#include "ahb_flight.h"
#include "ahb_damage.h"
#include "xhd.h"
#include <android/hardware_buffer.h>
#include <android/surface_control.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

struct xhd_ahb {
  ASurfaceControl *child;
  AHardwareBuffer *buffer[XHD_AHB_SLOTS];
  uint32_t stride[XHD_AHB_SLOTS], w, h;
  int format, dataspace, hz, locked;
  int release[XHD_AHB_SLOTS];
  struct xhd_ahb_flight flight;
  struct xhd_ahb_damage damage;
  pthread_mutex_t mutex;
  pthread_cond_t changed;
  atomic_uint refs;
  bool closed, presented;
  unsigned long posts, transactions;
};
struct completion { struct xhd_ahb *a; uint64_t id; unsigned slot; };
static void drop(struct xhd_ahb *a)
{
  if (atomic_fetch_sub_explicit(&a->refs, 1, memory_order_acq_rel) != 1) return;
  if (a->child) ASurfaceControl_release(a->child);
  pthread_cond_destroy(&a->changed);
  pthread_mutex_destroy(&a->mutex);
  free(a);
}
static void completed(void *context, ASurfaceTransactionStats *stats)
{
  struct completion *c = context;
  struct xhd_ahb *a = c->a;
  pthread_mutex_lock(&a->mutex);
  if (!a->closed) {
    int fd = stats ? ASurfaceTransactionStats_getPreviousReleaseFenceFd(stats, a->child) : -1;
    unsigned release = 0;
    if (!stats || !xhd_ahb_complete(&a->flight, c->id, c->slot, fd >= 0, &release))
      a->flight.fault = true;
    else {
      for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i) if (release & (1u << i)) {
        if (a->release[i] >= 0) { a->flight.fault = true; break; }
        if (fd >= 0) {
          a->release[i] = fcntl(fd, F_DUPFD_CLOEXEC, 0);
          if (a->release[i] < 0) { a->flight.fault = true; break; }
        }
      }
    }
    if (fd >= 0) close(fd);
    if (!a->flight.fault) { a->presented = true; a->transactions++; }
    pthread_cond_broadcast(&a->changed);
  }
  pthread_mutex_unlock(&a->mutex);
  free(c);
  drop(a); /* pending callback retains the child and state across fallback */
}
bool xhd_ahb_close(struct xhd_ahb *a)
{
  if (!a) return true;
  pthread_mutex_lock(&a->mutex);
  a->closed = true;
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i)
    if (a->release[i] >= 0) { close(a->release[i]); a->release[i] = -1; }
  pthread_mutex_unlock(&a->mutex);
  bool detached = true;
  if (a->child) {
    ASurfaceTransaction *t = ASurfaceTransaction_create();
    detached = t != NULL;
    if (t) {
      ASurfaceTransaction_setVisibility(t, a->child, 0);
      ASurfaceTransaction_reparent(t, a->child, NULL);
      ASurfaceTransaction_apply(t);
      ASurfaceTransaction_delete(t);
    }
  }
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i)
    if (a->buffer[i]) AHardwareBuffer_release(a->buffer[i]);
  drop(a);
  return detached;
}
struct xhd_ahb *xhd_ahb_open(ANativeWindow *window, uint32_t w, uint32_t h, int format, int dataspace, int hz, const char **why)
{
  if (why) *why = NULL;
  if (format != XHD_BUFFER_BGRA_8888 && format != XHD_BUFFER_RGBX_8888) {
    if (why) *why = "frame format is not 8-bit BGRA/RGBX";
    return NULL;
  }
  AHardwareBuffer_Desc d = { .width = w, .height = h, .layers = 1, .format = (uint32_t)format,
    .usage = AHARDWAREBUFFER_USAGE_CPU_WRITE_RARELY | AHARDWAREBUFFER_USAGE_GPU_SAMPLED_IMAGE |
             AHARDWAREBUFFER_USAGE_COMPOSER_OVERLAY };
  if (!AHardwareBuffer_isSupported(&d)) {
    d.format = XHD_BUFFER_RGBX_8888;
    if (!AHardwareBuffer_isSupported(&d)) {
      if (why) *why = "AHardwareBuffer_isSupported refused the write-only/overlay usage";
      return NULL;
    }
  }
  struct xhd_ahb *a = calloc(1, sizeof *a);
  if (!a) { if (why) *why = "AHB state allocation failed"; return NULL; }
  if (pthread_mutex_init(&a->mutex, NULL)) { free(a); if (why) *why = "AHB mutex initialization failed"; return NULL; }
  pthread_condattr_t attr;
  if (pthread_condattr_init(&attr)) { pthread_mutex_destroy(&a->mutex); free(a); if (why) *why = "AHB condattr initialization failed"; return NULL; }
  int e = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
  if (!e) e = pthread_cond_init(&a->changed, &attr);
  pthread_condattr_destroy(&attr);
  if (e) { pthread_mutex_destroy(&a->mutex); free(a); if (why) *why = "AHB condition initialization failed"; return NULL; }
  atomic_init(&a->refs, 1);
  a->w = w; a->h = h; a->format = (int)d.format; a->dataspace = dataspace; a->hz = hz;
  a->locked = -1; a->flight.screen = -1;
  xhd_ahb_damage_init(&a->damage, w, h);
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i) a->release[i] = -1;
  /* Allocate first; do not create a visible child on an allocation failure. */
  for (unsigned i = 0; i < XHD_AHB_SLOTS; ++i) {
    if (AHardwareBuffer_allocate(&d, &a->buffer[i]) || !a->buffer[i]) { if (why) *why = "AHardwareBuffer_allocate failed"; goto fail; }
    AHardwareBuffer_Desc actual;
    AHardwareBuffer_describe(a->buffer[i], &actual);
    if (actual.stride < w || actual.stride > INT32_MAX || actual.width != w ||
        actual.height != h || actual.format != d.format) { if (why) *why = "AHardwareBuffer geometry/format mismatch"; goto fail; }
    a->stride[i] = actual.stride;
  }
  a->child = ASurfaceControl_createFromWindow(window, "OneiOS write-only frame");
  if (!a->child) { if (why) *why = "ASurfaceControl_createFromWindow failed"; goto fail; }
  return a;
fail:
  (void)xhd_ahb_close(a);
  return NULL;
}
int xhd_ahb_lock(struct xhd_ahb *a, ANativeWindow_Buffer *buffer, ARect *dirty)
{
  struct timespec deadline;
  if (clock_gettime(CLOCK_MONOTONIC, &deadline)) return -errno;
  deadline.tv_sec++;
  pthread_mutex_lock(&a->mutex);
  int slot;
  while ((slot = xhd_ahb_pick(&a->flight)) < 0 && !a->flight.fault) {
    if (pthread_cond_timedwait(&a->changed, &a->mutex, &deadline)) break;
  }
  if (slot < 0 || a->flight.fault) {
    pthread_mutex_unlock(&a->mutex);
    return -ETIMEDOUT;
  }
  int fd = a->release[slot]; a->release[slot] = -1;
  pthread_mutex_unlock(&a->mutex);
  if (fd >= 0) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    int n = poll(&p, 1, 200);
    close(fd);
    /* Never lock after a timeout or fence error. */
    if (n != 1 || !(p.revents & POLLIN) || (p.revents & (POLLERR | POLLHUP | POLLNVAL))) return -ETIMEDOUT;
  }
  struct xhd_rect wanted = {(uint32_t)dirty->left, (uint32_t)dirty->top,
    (uint32_t)(dirty->right - dirty->left), (uint32_t)(dirty->bottom - dirty->top)};
  if (!xhd_rect_clip(&wanted, a->w, a->h)) return -EINVAL;
  wanted = xhd_ahb_damage_lock(&a->damage, (unsigned)slot, wanted);
  *dirty = (ARect){(int32_t)wanted.x, (int32_t)wanted.y,
    (int32_t)(wanted.x + wanted.w), (int32_t)(wanted.y + wanted.h)};
  void *bits = NULL;
  int e = AHardwareBuffer_lock(a->buffer[slot], AHARDWAREBUFFER_USAGE_CPU_WRITE_RARELY, -1, dirty, &bits);
  if (e) return e;
  if (!bits) {
    int fence = -1;
    (void)AHardwareBuffer_unlock(a->buffer[slot], &fence);
    if (fence >= 0) close(fence);
    return -EFAULT;
  }
  a->locked = slot;
  *buffer = (ANativeWindow_Buffer){ .width = (int32_t)a->w, .height = (int32_t)a->h,
    .stride = (int32_t)a->stride[slot], .format = a->format, .bits = bits };
  return 0;
}
int xhd_ahb_post(struct xhd_ahb *a, bool valid, const struct xhd_rect *changed)
{
  if (a->locked < 0) return -EINVAL;
  unsigned slot = (unsigned)a->locked;
  a->locked = -1;
  int acquire = -1;
  int e = AHardwareBuffer_unlock(a->buffer[slot], &acquire);
  if (e || !valid) { if (acquire >= 0) close(acquire); return e ? e : -EINVAL; }
  ASurfaceTransaction *t = ASurfaceTransaction_create();
  struct completion *c = calloc(1, sizeof *c);
  if (!t || !c) {
    if (t) ASurfaceTransaction_delete(t);
    free(c);
    if (acquire >= 0) close(acquire);
    return -ENOMEM;
  }
  pthread_mutex_lock(&a->mutex);
  uint64_t id = xhd_ahb_begin(&a->flight, slot);
  if (id) atomic_fetch_add_explicit(&a->refs, 1, memory_order_relaxed);
  pthread_mutex_unlock(&a->mutex);
  if (!id) {
    free(c); ASurfaceTransaction_delete(t);
    if (acquire >= 0) close(acquire);
    return -EIO;
  }
  *c = (struct completion){ .a = a, .id = id, .slot = slot };
  ARect damage = { (int32_t)changed->x, (int32_t)changed->y,
    (int32_t)(changed->x + changed->w), (int32_t)(changed->y + changed->h) };
  if (!a->posts) damage = (ARect){0, 0, (int32_t)a->w, (int32_t)a->h};
  ASurfaceTransaction_setBuffer(t, a->child, a->buffer[slot], acquire);
  ASurfaceTransaction_setDamageRegion(t, a->child, &damage, 1);
  if (!a->posts) {
    ASurfaceTransaction_setVisibility(t, a->child, 1);
    ASurfaceTransaction_setBufferTransparency(t, a->child, 2);
    ASurfaceTransaction_setBufferDataSpace(t, a->child, a->dataspace);
    if (a->hz > 0) ASurfaceTransaction_setFrameRate(t, a->child, (float)a->hz, 0);
  }
  ASurfaceTransaction_setOnComplete(t, c, completed);
  ASurfaceTransaction_apply(t);
  ASurfaceTransaction_delete(t);
  xhd_ahb_damage_post(&a->damage, slot, changed);
  a->posts++;
  return 0;
}
bool xhd_ahb_presented(struct xhd_ahb *a, unsigned long *transactions)
{
  if (!a) return false;
  pthread_mutex_lock(&a->mutex);
  bool done = a->presented;
  if (transactions) *transactions = a->transactions;
  pthread_mutex_unlock(&a->mutex);
  return done;
}
int xhd_ahb_park(struct xhd_ahb *a)
{
  if (!a) return 0;
  struct timespec deadline;
  if (clock_gettime(CLOCK_MONOTONIC, &deadline)) return -errno;
  deadline.tv_sec++;
  pthread_mutex_lock(&a->mutex);
  int e = 0;
  while (!a->flight.fault && xhd_ahb_count(&a->flight) && !e)
    e = pthread_cond_timedwait(&a->changed, &a->mutex, &deadline);
  bool ok = !e && !a->flight.fault && !xhd_ahb_count(&a->flight) && a->locked < 0;
  pthread_mutex_unlock(&a->mutex);
  return ok ? 0 : -EIO;
}

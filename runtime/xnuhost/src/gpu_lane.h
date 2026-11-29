// SPDX-License-Identifier: MIT
#ifndef XH_GPU_LANE_H
#define XH_GPU_LANE_H
#include <stdbool.h>
#include <pthread.h>

// One command at a time; when both lanes wait, hand off to the other lane.
// This bounds queue-lock starvation, not the duration of a KGSL ioctl.
// Never enter while holding the device lock or pending-fence lock.
struct xh_gpu_lane {
  pthread_mutex_t lock;
  pthread_cond_t cv;
  unsigned waiting[2], next;
  bool busy;
};

static inline int xh_gpu_lane_init(struct xh_gpu_lane *g)
{
  g->waiting[0] = g->waiting[1] = g->next = 0;
  g->busy = false;
  int r = pthread_mutex_init(&g->lock, NULL);
  if (r) return r;
  r = pthread_cond_init(&g->cv, NULL);
  if (r) pthread_mutex_destroy(&g->lock);
  return r;
}

static inline void xh_gpu_lane_enter(struct xh_gpu_lane *g, unsigned lane)
{
  pthread_mutex_lock(&g->lock);
  g->waiting[lane]++;
  while (g->busy || (g->waiting[1-lane] && g->next != lane))
    pthread_cond_wait(&g->cv, &g->lock);
  g->waiting[lane]--;
  g->busy = true;
  g->next = 1-lane;
  pthread_mutex_unlock(&g->lock);
}

static inline void xh_gpu_lane_leave(struct xh_gpu_lane *g)
{
  pthread_mutex_lock(&g->lock);
  g->busy = false;
  if (g->waiting[0] || g->waiting[1]) pthread_cond_broadcast(&g->cv);
  pthread_mutex_unlock(&g->lock);
}
#endif

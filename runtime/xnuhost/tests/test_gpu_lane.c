// SPDX-License-Identifier: MIT
#include "gpu_lane.h"
#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

static struct xh_gpu_lane gate;
static unsigned count, order[2];
static atomic_int inside;
struct job { unsigned lane, rounds; bool record; };

static void *run(void *arg)
{
  const struct job *j = arg;
  for (unsigned i = 0; i < j->rounds; i++) {
    xh_gpu_lane_enter(&gate, j->lane);
    assert(atomic_fetch_add(&inside, 1) == 0);
    if (j->record) order[count] = j->lane;
    count++;
    assert(atomic_fetch_sub(&inside, 1) == 1);
    xh_gpu_lane_leave(&gate);
  }
  return NULL;
}

static void destroy_gate(void)
{
  assert(!pthread_cond_destroy(&gate.cv));
  assert(!pthread_mutex_destroy(&gate.lock));
}

int main(void)
{
  const struct timespec delay = { .tv_nsec = 1000000 };
  for (unsigned held = 0; held < 2; held++) {
    assert(!xh_gpu_lane_init(&gate));
    count = 0;
    xh_gpu_lane_enter(&gate, held);
    struct job j[2] = {{0, 1, true}, {1, 1, true}};
    pthread_t t[2];
    for (unsigned k = 0; k < 2; k++) assert(!pthread_create(&t[k], NULL, run, &j[k]));
    bool queued = false;
    for (unsigned i = 0; i < 5000 && !queued; i++) {
      pthread_mutex_lock(&gate.lock);
      queued = gate.waiting[0] && gate.waiting[1];
      pthread_mutex_unlock(&gate.lock);
      if (!queued) nanosleep(&delay, NULL);
    }
    assert(queued);
    xh_gpu_lane_leave(&gate);
    for (unsigned k = 0; k < 2; k++) assert(!pthread_join(t[k], NULL));
    assert(count == 2 && order[0] == 1-held && order[1] == held);
    destroy_gate();
  }
  assert(!xh_gpu_lane_init(&gate));
  count = 0;
  struct job j[2] = {{0, 50000, false}, {1, 50000, false}};
  pthread_t t[2];
  for (unsigned k = 0; k < 2; k++) assert(!pthread_create(&t[k], NULL, run, &j[k]));
  for (unsigned k = 0; k < 2; k++) assert(!pthread_join(t[k], NULL));
  assert(count == 100000 && !atomic_load(&inside));
  destroy_gate();
  puts("GPU_LANE_HANDOFF=PASS commands=100000 DEVICE_ACCESS=NONE");
  return 0;
}

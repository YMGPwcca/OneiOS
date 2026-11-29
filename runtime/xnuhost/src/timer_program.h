// SPDX-License-Identifier: MIT
#ifndef XH_TIMER_PROGRAM_H
#define XH_TIMER_PROGRAM_H
#include <stdbool.h>
#include <stdint.h>
#include <time.h>

// The vCPU owner is the sole programmer of its one-shot POSIX timer.
// This records successful requests, not the guest virtual timer line.
// Expiry alone does not update the cache; a failed syscall invalidates it.
enum xh_timer_program { XH_TIMER_UNKNOWN, XH_TIMER_ZERO, XH_TIMER_NONZERO };
static inline bool xh_timer_future_programmed(unsigned state)
{
  return state == XH_TIMER_NONZERO;
}
// A known earlier wake is sufficient for a later guest deadline, provided
// the signal handler revalidates the deadline and rearms on an early wake.
static inline bool xh_timer_can_coalesce(unsigned state, uint64_t host_at,
                                        uint64_t now, uint64_t deadline)
{
  return state == XH_TIMER_NONZERO && host_at > now && host_at <= deadline &&
         deadline != UINT64_MAX;
}
enum xh_timer_wake { XH_TIMER_IGNORE, XH_TIMER_RAISE, XH_TIMER_REARM };
static inline enum xh_timer_wake xh_timer_wake_action(bool armed, uint64_t deadline, uint64_t now)
{
  return !armed ? XH_TIMER_IGNORE : deadline <= now ? XH_TIMER_RAISE : XH_TIMER_REARM;
}
static inline int xh_timer_apply(unsigned *state, timer_t timer, const struct itimerspec *spec,
                                 uint64_t *calls, bool *skipped)
{
  bool zero = !spec->it_value.tv_sec && !spec->it_value.tv_nsec &&
              !spec->it_interval.tv_sec && !spec->it_interval.tv_nsec;
  *skipped = zero && *state == XH_TIMER_ZERO;
  if (*skipped) return 0;
  ++*calls;
  int rc = timer_settime(timer, 0, spec, NULL);
  *state = rc ? XH_TIMER_UNKNOWN : zero ? XH_TIMER_ZERO : XH_TIMER_NONZERO;
  return rc;
}
#endif

// SPDX-License-Identifier: MIT
#ifndef XH_TASK_TRIM_H
#define XH_TASK_TRIM_H
#include <stdbool.h>
#include <stdint.h>
#define XH_TRIM_IDLE_S 30u
#define XH_TRIM_PRESSURE_IDLE_S 10u
#define XH_TRIM_CALM_MARGIN (128ull << 20)
static inline bool xh_trim_pressure(bool pressed, uint64_t avail, uint64_t reserve) {
  return avail < reserve || (pressed && avail - reserve < XH_TRIM_CALM_MARGIN);
}
static inline bool xh_trim_due(uint64_t now, uint64_t last_active, uint64_t last_trim,
                              unsigned running, bool trimmed, uint64_t idle, uint64_t cooldown) {
  return !running && !trimmed && last_active && now >= last_active && now - last_active >= idle &&
         (!last_trim || (now >= last_trim && now - last_trim >= cooldown));
}
#endif

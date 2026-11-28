// SPDX-License-Identifier: MIT
#ifndef XH_TICK_SCALE_H
#define XH_TICK_SCALE_H
#include <stdint.h>

// Exact floor(ticks * 1e9 / hz); measured SM8850 counter is 19.2 MHz.
// Keep the original unsigned arithmetic for large inputs. hz != 0.
static inline uint64_t xh_ticks_to_ns(uint64_t ticks, uint64_t hz)
{
    if (hz == UINT64_C(19200000) && ticks <= UINT64_MAX / 625u)
        return ticks * 625u / 12u;
    if (ticks <= UINT64_MAX / UINT64_C(1000000000))
        return ticks * UINT64_C(1000000000) / hz;
    return ticks / hz * UINT64_C(1000000000) +
           ticks % hz * UINT64_C(1000000000) / hz;
}
#endif

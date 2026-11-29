/* SPDX-License-Identifier: MIT */
#ifndef XH_STOCK_OWNER_PROFILE_H
#define XH_STOCK_OWNER_PROFILE_H
#include <stdbool.h>
#include <stdint.h>

/* Called only after current-boot, stopped Framework, recovery and deadline
 * checks. Inputs compare trusted records; malformed own-presence matches
 * neither flag. Wire ABI unchanged. */
static inline bool xh_stock_own_presence_allowed(bool startup_only,
    bool own_off, bool own_on, bool duration_180, bool prime_default,
    bool frame_only, uint64_t remaining_ns)
{
    if (own_off == own_on) return false;
    if (own_off) return true;
    return !startup_only && duration_180 && prime_default && frame_only &&
        remaining_ns > 0 && remaining_ns <= UINT64_C(180000000000);
}
#endif

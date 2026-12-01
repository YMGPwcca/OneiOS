/* SPDX-License-Identifier: MIT */
/* Prototype ownership contract for a future imported scanout ring.
 * Callers must serialize access and supply actual observed fence completion.
 * Not wired into production XHD1; a capability result is not a lease proof. */
#ifndef ONEIOS_BUFFER_LEASE_H
#define ONEIOS_BUFFER_LEASE_H
#include <stdbool.h>
#include <stdint.h>
enum xh_lease_state { XHL_FREE, XHL_WRITING, XHL_READY, XHL_PRESENTED, XHL_RELEASING };
struct xh_buffer_lease {
    uint64_t generation, frame;
    enum xh_lease_state state;
};
static inline bool xhl_begin(struct xh_buffer_lease *l,uint64_t generation,uint64_t frame)
{
    if(!generation||!frame||l->state!=XHL_FREE||generation<l->generation||
       (generation==l->generation&&frame<=l->frame))return false;
    l->generation=generation;l->frame=frame;l->state=XHL_WRITING;return true;
}
static inline bool xhl_step(struct xh_buffer_lease *l,uint64_t g,uint64_t f,
                           enum xh_lease_state from,enum xh_lease_state to)
{
    if(l->generation!=g||l->frame!=f||l->state!=from)return false;
    if(!((from==XHL_WRITING&&to==XHL_READY)||(from==XHL_READY&&to==XHL_PRESENTED)||
         (from==XHL_PRESENTED&&to==XHL_RELEASING)))return false;
    l->state=to;return true;
}
static inline bool xhl_release(struct xh_buffer_lease *l,uint64_t g,uint64_t f,bool fence_signaled)
{
    if(!fence_signaled||l->generation!=g||l->frame!=f||l->state!=XHL_RELEASING)return false;
    l->state=XHL_FREE;return true;
}
#endif

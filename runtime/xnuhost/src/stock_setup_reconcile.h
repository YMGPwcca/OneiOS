/* SPDX-License-Identifier: MIT */
#ifndef ONEIOS_STOCK_SETUP_RECONCILE_H
#define ONEIOS_STOCK_SETUP_RECONCILE_H
#include <stdbool.h>
#include <stdint.h>
#include <errno.h>

/* Only pre-READY snapshot races. No extension of the independent session
 * deadline and no permission while the observation is inconclusive. A
 * dead root, actual group failure, or any other errno is terminal. */
#define XH_STOCK_RECONCILE_NS UINT64_C(3000000000)
struct xh_stock_reconcile { uint64_t since; bool active; };
static inline int xh_stock_setup_reconcile(struct xh_stock_reconcile *s,
    int rc,uint64_t now,uint64_t deadline)
{
    if(!s)return -EINVAL;
    if(now>=deadline)return -ETIMEDOUT;
    if(!rc){s->active=false;s->since=0;return 0;}
    if(rc!=-EAGAIN)return rc;
    if(!s->active){s->since=now;s->active=true;}
    if(now<s->since||now-s->since>=XH_STOCK_RECONCILE_NS)return -ESTALE;
    return -EAGAIN;
}
#endif

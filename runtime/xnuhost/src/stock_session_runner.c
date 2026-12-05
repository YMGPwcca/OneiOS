/* SPDX-License-Identifier: MIT */
#define _POSIX_C_SOURCE 200809L
#include "stock_session_runner.h"
#include <errno.h>
#include <string.h>
#include <unistd.h>
#include <stdio.h>
#include <time.h>

static bool same(const struct oneios_thermal_identity *a,const struct oneios_thermal_identity *b)
{
  return !memcmp(a->boot,b->boot,sizeof a->boot)&&
    !memcmp(a->generation,b->generation,sizeof a->generation)&&
    !memcmp(a->token,b->token,sizeof a->token);
}
/* A live launchd fork/exit burst invalidates non-atomic snapshots.
 * Retry ONLY EAGAIN, within one short absolute proof budget. Never cache
 * a successful proof across operations or accept an unresolved tree.
 * Controller freshness, per-IPC deadlines and the fixed session
 * deadline remain independent and are not extended by reconciliation. */
#define XH_STOCK_PROOF_NS UINT64_C(250000000)
typedef int (*proof_fn)(struct xh_stock_runner *,const void *);
static int verify_bounded(struct xh_stock_runner *r,proof_fn check,const void *arg,const char *label)
{
  uint64_t begin,now;
  if(!r||xhqs_now(&begin))return -EIO;
  if(begin>=r->deadline)return -ETIMEDOUT;
  uint64_t end=r->deadline-begin<XH_STOCK_PROOF_NS?r->deadline:begin+XH_STOCK_PROOF_NS;
  unsigned attempts=0;
  for(;;){
    if(xhqs_now(&now))return -EIO;
    if(now>=end)break;
    int rc=check(r,arg);
    attempts++;
    if(xhqs_now(&now))return -EIO;
    if(rc&&rc!=-EAGAIN){
      fprintf(stderr,"STOCK_RUNTIME_PROOF_FAULT site=%s rc=%d attempts=%u\n",label,rc,attempts);
      return rc;
    }
    if(now>=end)break;
    if(!rc){
      if(attempts>3)fprintf(stderr,"STOCK_RUNTIME_PROOF_RECONCILED site=%s attempts=%u elapsed_ms=%llu\n",
        label,attempts,(unsigned long long)((now-begin)/1000000u));
      return 0;
    }
    uint64_t delay=end-now;
    if(delay>2000000u)delay=2000000u;
    (void)nanosleep(&(struct timespec){.tv_nsec=(long)delay},NULL);
  }
  fprintf(stderr,"STOCK_RUNTIME_PROOF_EXPIRED site=%s attempts=%u; NOT_VERIFIED\n",label,attempts);
  return -ETIMEDOUT;
}
static int session_once(struct xh_stock_runner *r,const void *arg)
{
  const struct oneios_thermal_identity *id=arg;
  if(!id||!same(id,&r->session->id)||r->launch->owner_pid!=getpid()||
     r->launch->groups!=&r->session->groups||r->launch->phase!=ONEIOS_LAUNCH_RELEASED||
     r->peer->peer.pid!=r->launch->root[ONEIOS_GUEST_XNUHOST].pid)return -ESTALE;
  if(oneios_guest_launch_check_roots(r->launch)){
    int saved=errno;
    return saved?-saved:-EIO;
  }
  return r->verify(r->ctx,id);
}
static int verify_session(void *ctx,const struct oneios_thermal_identity *id)
{
  return verify_bounded(ctx,session_once,id,"session");
}
static int outer_once(struct xh_stock_runner *r,const void *arg)
{
  return r->outer(r->ctx,*(const bool *)arg);
}
static int outer_verify(void *ctx,bool parked)
{
  return verify_bounded(ctx,outer_once,&parked,"outer");
}
static bool reader_ok(const struct xh_stock_reader *a,const struct oneios_thermal_identity *id,
    enum xh_stock_sample_kind kind)
{
  return a&&a->ready&&!a->fault&&!a->pending&&a->owner==getpid()&&
    a->kind==kind&&same(&a->id,id);
}
int xh_stock_runner_bind(struct xh_stock_runner *r,struct oneios_stock_session *s,
    struct oneios_guest_launch *l,struct xhqs_owner *p,struct xh_stock_reader *raw,
    struct xh_stock_reader *native,uint64_t deadline,
    int (*verify)(void *,const struct oneios_thermal_identity *),
    int (*outer)(void *,bool),void *ctx)
{
  if(!r||r->attempted||!s||s->phase!=ONEIOS_STOCK_PREPARED||!s->groups_owned||
     !l||!p||!p->runtime_ready||!verify||!outer||
     !reader_ok(raw,&s->id,XH_STOCK_RAW)||
     (native&&!reader_ok(native,&s->id,XH_STOCK_NATIVE)))return -EINVAL;
  *r=(struct xh_stock_runner){.session=s,.launch=l,.peer=p,.raw=raw,.native=native,
    .deadline=deadline,.verify=verify,.outer=outer,.ctx=ctx,.attempted=true,
    .last=ONEIOS_THERMAL_REFUSED};
  int rc=xh_stock_supervisor_bind(&r->adapter,p,&s->groups,&s->id,deadline,
                                  verify_session,outer_verify,r,&r->ops);
  if(rc)return rc;
  r->bound=true;return 0;
}
/* Keep the most recent authenticated native observation only while
 * fresh. A pending newer read is not a fabricated zero; an actual read
 * failure invalidates the cache immediately. Pipeline the next request
 * so recovery does not depend on HAL winning a race with the raw reader. */
static void collect_native(struct xh_stock_runner *r)
{
  if(!r->native)return;
  if(r->native->fault){r->native_valid=false;return;}
  if(!r->native->pending)return;
  struct xh_stock_reading n;
  int rc=xh_stock_reader_take(r->native,false,&n);
  if(!rc){r->native_cache=n.native;r->native_valid=true;}
  else if(rc!=-EAGAIN)r->native_valid=false;
}
enum oneios_thermal_result xh_stock_runner_tick(struct xh_stock_runner *r)
{
  if(!r||!r->bound)return ONEIOS_THERMAL_REFUSED;
  if(r->activated&&r->last!=ONEIOS_THERMAL_RUNNING&&r->last!=ONEIOS_THERMAL_PAUSED)return r->last;
  uint64_t now,limit;
  struct xh_stock_reading raw;
  const struct oneios_thermal_sample *s=NULL;
  const struct oneios_thermal_native_sample *n=NULL;
  /* The outer membership proof has a 250ms absolute budget. Starting it
   * inside the final 250ms before the independent deadline can only end in
   * a false ETIMEDOUT fault and an early helper exit. Settle the already
   * authorized state until the owner's own deadline check exits cleanly.
   * This neither extends the deadline nor accepts a failed early proof:
   * before this boundary the same proof and fail-closed result apply. */
  if(!xhqs_now(&now)&&r->activated&&r->deadline&&
     (now>=r->deadline||now+XH_STOCK_PROOF_NS>=r->deadline)){
    if(!r->deadline_boundary_reported){
      r->deadline_boundary_reported=true;
      fprintf(stderr,"STOCK_RUNTIME_DEADLINE_BOUNDARY=settle deadline_ms=%llu now_ms=%llu remaining_ms=%llu result=%d token=%s\n",
        (unsigned long long)(r->deadline/1000000u),(unsigned long long)(now/1000000u),
        (unsigned long long)((r->deadline>now?r->deadline-now:0)/1000000u),(int)r->last,
        r->session->id.token);
    }
    return r->last==ONEIOS_THERMAL_PAUSED?ONEIOS_THERMAL_PAUSED:ONEIOS_THERMAL_RUNNING;
  }
  if(!xhqs_now(&now)&&now<r->deadline){
    uint64_t budget=(uint64_t)ONEIOS_THERMAL_MAX_SAMPLE_AGE_MS*1000000u;
    limit=r->deadline-now<budget?r->deadline:now+budget;
    collect_native(r);
    if(r->native&&!r->native->pending&&!r->native->fault &&
       xh_stock_reader_request(r->native,limit))r->native_valid=false;
    if(!xh_stock_reader_request(r->raw,limit)&&!xh_stock_reader_take(r->raw,true,&raw))
      s=&raw.raw;
    collect_native(r);
    if(r->native_valid&&!xhqs_now(&now)&&now/1000000u>=r->native_cache.ms&&
       now/1000000u-r->native_cache.ms<=ONEIOS_THERMAL_MAX_SAMPLE_AGE_MS)
      n=&r->native_cache;
    else r->native_valid=false;
  }
  if(!r->activated){
    r->activated=true;
    r->last=oneios_stock_session_activate_held_sample(r->session,&r->ops,&r->adapter,s,n,
        r->startup_hard,r->startup_paused);
  }else r->last=oneios_stock_session_tick_sample(r->session,s,n);
  if(r->last!=ONEIOS_THERMAL_RUNNING&&r->last!=ONEIOS_THERMAL_PAUSED){
    if(s)fprintf(stderr,"STOCK_RUNTIME_TICK_FAULT result=%d sample_seq=%llu sample_ms=%llu cpu_mc=%d gpu_mc=%d ddr_mc=%d severity=%d\n",
       r->last,(unsigned long long)s->seq,(unsigned long long)s->ms,s->cpu_mc,s->gpu_mc,s->ddr_mc,n?n->severity:-1);
    else fprintf(stderr,"STOCK_RUNTIME_TICK_FAULT result=%d raw_sample=UNAVAILABLE\n",r->last);
  }
  return r->last;
}


int xh_stock_runner_start_guest(struct xh_stock_runner *r)
{
  if(!r||!r->bound||!r->activated||r->peer->guest_started)return -EINVAL;
  if(r->startup_only)return -EPERM;
  if(r->last!=ONEIOS_THERMAL_RUNNING)return r->last==ONEIOS_THERMAL_PAUSED?-EAGAIN:-EPERM;
  struct oneios_thermal_controller *c=&r->session->controller;
  uint64_t now;
  if(xhqs_now(&now)||now>=r->deadline)return -ETIMEDOUT;
  uint64_t ms=now/1000000u;
  // Startup is an increase from zero guest execution. Unknown/stale
  // native observations, hard latch, or hot raw data must not release it.
  if(!c->ready||c->fault||c->paused||c->policy.hard||!c->last.seq||
     c->last.cpu_mc>=70000||c->last.gpu_mc>=70000||c->last.ddr_mc>=70000||
     ms<c->last.ms||ms-c->last.ms>ONEIOS_THERMAL_MAX_SAMPLE_AGE_MS||
     !r->native_valid||!c->last_native.seq||c->last_native.seq!=r->native_cache.seq||
     c->last_native.severity>=4||ms<c->last_native.ms||
     ms-c->last_native.ms>ONEIOS_THERMAL_MAX_SAMPLE_AGE_MS)return -EAGAIN;
  if(verify_session(r,&r->session->id)||outer_verify(r,false)||
     oneios_owned_groups_verify(&r->session->groups,false))return -EPERM;
  // Membership verification may take time. The START operation cannot
  // outlive either authorizing sample or the independent deadline.
  uint64_t oldest=c->last.ms<c->last_native.ms?c->last.ms:c->last_native.ms;
  if(oldest>UINT64_MAX/1000000u-ONEIOS_THERMAL_MAX_SAMPLE_AGE_MS)return -EOVERFLOW;
  uint64_t sample_end=(oldest+ONEIOS_THERMAL_MAX_SAMPLE_AGE_MS)*1000000u;
  if(xhqs_now(&now)||now>=r->deadline)return -ETIMEDOUT;
  if(now>=sample_end)return -EAGAIN;
  uint64_t budget=(uint64_t)ONEIOS_THERMAL_ACK_MS*1000000u;
  uint64_t limit=r->deadline-now<budget?r->deadline:now+budget;
  if(sample_end<limit)limit=sample_end;
  return xhqs_owner_start_until(r->peer,limit);
}

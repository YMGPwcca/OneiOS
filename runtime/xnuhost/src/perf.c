// SPDX-License-Identifier: MIT
// What one trip of an iOS thread through the kernel costs, step by step (docs/booter.md 2.6a). Counters and
// histograms that each vCPU thread keeps for itself without locks (task.c and cpu.c add to them), merged and
// printed by the main thread: every perf-log seconds (default 30; 0 = never on its own), at the stop and on SIGQUIT.
//   perf: 30.0 s: 112340 task traps (3745/s): syscall 80000, fault 20000, interrupt 9000, other 3340; ...
//   perf:   up        n ... mean ... p50 ... p90 ... p99 ... max ... (microseconds)
//   perf: cpu0 E: 56% of a core; of its wall time 31% kernel, 40% an iOS thread's turn, 29% idle; 3700 traps/s
// A step is a histogram of nanoseconds with four buckets per power of two, so a quantile is good to 19%.
#define _GNU_SOURCE
#include "xnuhost.h"
#include "tick_scale.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

bool xh_perf_detail_enabled;
static xh_perf shared_perf;               // for host calls outside a vCPU thread (none today)
static int perf_every = 30;
static uint64_t last_report;              // counter
static xh_perf last[XH_MAX_CPUS];         // the previous report's values, for the deltas
static uint64_t last_cpu_ns[XH_MAX_CPUS];
static uint64_t start_counter;

static unsigned bucket_of(uint64_t ns)
{
  if (ns < 4) return (unsigned)ns;
  unsigned top = 63u - (unsigned)__builtin_clzll(ns);        // >= 2
  unsigned b = top * 4 + (unsigned)((ns >> (top - 2)) & 3);  // 2 mantissa bits
  return b - 4 < XH_HIST_BUCKETS ? b - 4 : XH_HIST_BUCKETS - 1;
}

static uint64_t bucket_top(unsigned b)    // the largest ns that falls in bucket b
{
  if (b < 4) return b;
  unsigned top = (b + 4) / 4, m = (b + 4) % 4;
  return ((4ull + m + 1) << (top - 2)) - 1;
}

void xh_hist_add(xh_hist *h, uint64_t ns)
{
  h->n++;
  h->sum_ns += ns;
  if (ns > h->max_ns) h->max_ns = ns;
  h->b[bucket_of(ns)]++;
}

uint64_t xh_hist_quantile(const xh_hist *h, double q)
{
  if (!h->n) return 0;
  uint64_t want = (uint64_t)(q * (double)h->n), seen = 0;
  for (unsigned b = 0; b < XH_HIST_BUCKETS; b++) {
    seen += h->b[b];
    if (seen > want) { uint64_t top = bucket_top(b); return top < h->max_ns ? top : h->max_ns; }
  }
  return h->max_ns;
}

uint64_t xh_ticks_ns(uint64_t ticks)
{
  uint64_t hz = g_info.timebase_hz ? g_info.timebase_hz : xh_counter_hz();
  return xh_ticks_to_ns(ticks, hz);
}

xh_perf *xh_perf_self(void)
{
  xh_vcpu *v = xh_cpu_self();
  return v ? &v->perf : &shared_perf;
}

void xh_perf_init(const xh_config *c)
{
  perf_every = c->perf_log < 0 ? 30 : c->perf_log;
  xh_perf_detail_enabled = c->perf_task;
  start_counter = last_report = xh_counter();
}

static void hist_delta(xh_hist *out, const xh_hist *now, const xh_hist *then)
{
  out->n += now->n - (then ? then->n : 0);
  out->sum_ns += now->sum_ns - (then ? then->sum_ns : 0);
  if (now->max_ns > out->max_ns) out->max_ns = now->max_ns;      // the maximum is since the start
  for (unsigned b = 0; b < XH_HIST_BUCKETS; b++) out->b[b] += now->b[b] - (then ? then->b[b] : 0);
}

static void hist_line(const char *name, const xh_hist *h)
{
  if (!h->n) return;
  LOGI("perf:   %-18s n %8llu  mean %7.2f  p50 %7.2f  p90 %7.2f  p99 %8.2f  max %9.1f us", name, (unsigned long long)h->n,
       (double)h->sum_ns / (double)h->n / 1000.0, (double)xh_hist_quantile(h, 0.5) / 1000.0, (double)xh_hist_quantile(h, 0.9) / 1000.0,
       (double)xh_hist_quantile(h, 0.99) / 1000.0, (double)h->max_ns / 1000.0);
}

static uint64_t thread_cpu_ns(const xh_vcpu *v)
{
#if defined(__linux__)
  clockid_t id;
  struct timespec ts;
  if (!v->started || pthread_getcpuclockid(v->thread, &id) || clock_gettime(id, &ts)) return 0;
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
#else
  (void)v;
  return 0;
#endif
}

// The host CPU a thread last ran on (/proc/self/task/TID/stat field 39, "processor"), -1 if unknown. A named file per
// known thread: no directory walk (the phone's rule).
static int thread_psr(int tid)
{
#if defined(__linux__)
  char path[64], line[1024];
  snprintf(path, sizeof path, "/proc/self/task/%d/stat", tid);
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  size_t n = fread(line, 1, sizeof line - 1, f);
  fclose(f);
  line[n] = 0;
  char *p = strrchr(line, ')');
  if (!p) return -1;
  // after ") ": field 3 (state) onwards; the processor is field 39
  int field = 2;
  for (; *p && field < 39; p++) if (*p == ' ') field++;
  return field == 39 ? atoi(p) : -1;
#else
  (void)tid;
  return -1;
#endif
}

// Read-only evidence from the exact known vCPU thread.
static void detail_report(const xh_vcpu *v)
{
  char allowed[256] = "unknown", migrations[32] = "unknown";
#if defined(__linux__)
  char path[80], line[512];
  snprintf(path, sizeof path, "/proc/self/task/%d/status", v->tid);
  FILE *f = fopen(path, "r");
  if (f) {
    while (fgets(line, sizeof line, f))
      if (xh_detail_allowed_list(line, allowed, sizeof allowed)) break;
    fclose(f);
  }
  snprintf(path, sizeof path, "/proc/self/task/%d/sched", v->tid);
  f = fopen(path, "r");
  if (f) {
    unsigned long long n;
    while (fgets(line, sizeof line, f))
      if (sscanf(line, " se.nr_migrations : %llu", &n) == 1) {
        snprintf(migrations, sizeof migrations, "%llu", n);
        break;
      }
    fclose(f);
  }
#endif
  const xh_detail_profile *d = &v->detail;
  const char *const names[XH_DC_COUNT] = {
    "bsd_direct", "bsd_indirect", "mach", "platform", "fault_read",
    "fault_write", "fault_exec", "fault_unknown"
  };
  for (unsigned cls = 0; cls < XH_DC_COUNT; cls++) {
    uint64_t n = xh_detail_read(&d->intervals[cls]);
    if (n) LOGI("perf-detail: vcpu=%u class=%s intervals=%llu ge16_667ms=%llu "
                "(cumulative next-run interval excluding idle; not isolated syscall time)",
                v->cpu.index, names[cls], (unsigned long long)n,
                (unsigned long long)xh_detail_read(&d->over_budget[cls]));
  }
  LOGI("perf-timer: vcpu=%u same_future_skipped=%llu cancel_armed=%llu cancel_disarmed=%llu "
       "already_due=%llu arm_future=%llu host_errors=%llu (cumulative)",
       v->cpu.index, (unsigned long long)xh_detail_read(&d->timer[XH_DT_SAME_FUTURE]),
       (unsigned long long)xh_detail_read(&d->timer[XH_DT_CANCEL_ARMED]),
       (unsigned long long)xh_detail_read(&d->timer[XH_DT_CANCEL_DISARMED]),
       (unsigned long long)xh_detail_read(&d->timer[XH_DT_DUE]),
       (unsigned long long)xh_detail_read(&d->timer[XH_DT_ARM]),
       (unsigned long long)xh_detail_read(&d->timer[XH_DT_ERRORS]));
  LOGI("perf-timer-skip: vcpu=%u cancel_skipped=%llu due_skipped=%llu (cumulative)",
       v->cpu.index, (unsigned long long)xh_detail_read(&d->timer[XH_DT_CANCEL_SKIPPED]),
       (unsigned long long)xh_detail_read(&d->timer[XH_DT_DUE_SKIPPED]));
  for (unsigned side = 0; side < 2; side++)
    LOGI("perf-futex: vcpu=%u scope=%s returned=%llu changed=%llu signal=%llu timeout=%llu other=%llu "
         "(cumulative wait syscall outcomes; not proof of interrupt delivery)",
         v->cpu.index, side ? "idle" : "thread_run",
         (unsigned long long)xh_detail_read(&d->futex[side][XH_DW_RETURNED]),
         (unsigned long long)xh_detail_read(&d->futex[side][XH_DW_CHANGED]),
         (unsigned long long)xh_detail_read(&d->futex[side][XH_DW_SIGNAL]),
         (unsigned long long)xh_detail_read(&d->futex[side][XH_DW_TIMEOUT]),
         (unsigned long long)xh_detail_read(&d->futex[side][XH_DW_OTHER]));
  LOGI("perf-affinity: vcpu=%u tid=%d allowed=%s migrations=%s last_cpu=%d "
       "(kernel-reported mask and cumulative migrations; unknown if unavailable)",
       v->cpu.index, v->tid, allowed, migrations, thread_psr(v->tid));
}

void xh_perf_log(bool since_start)
{
  static const char *const names[XP_COUNT] = { "up (trap->vCPU)", "down (vCPU->task)", "kernel: syscall", "kernel: fault",
                                               "kernel: interrupt", "kernel: other", "order: map", "order: unmap",
                                               "order: protect", "order: clone", "maps by release", "kick" };
  uint64_t now = xh_counter(), wall = now - (since_start ? start_counter : last_report);
  double seconds = (double)xh_ticks_ns(wall) / 1e9;
  if (seconds <= 0) return;
  static xh_perf sum;                     // main thread only
  memset(&sum, 0, sizeof sum);
  for (unsigned i = 0; i < g_ncpu; i++) {
    const xh_perf *p = &g_vcpu[i].perf, *then = since_start ? NULL : &last[i];
    for (unsigned k = 0; k < XP_COUNT; k++) hist_delta(&sum.h[k], &p->h[k], then ? &then->h[k] : NULL);
    for (unsigned k = 0; k < 16; k++) sum.traps[k] += p->traps[k] - (then ? then->traps[k] : 0);
#define D(f) sum.f += p->f - (then ? then->f : 0)
    D(host_sleeps); D(task_sleeps); D(host_wakes); D(task_wakes); D(maps_deferred); D(maps_ordered); D(unmaps_deferred); D(unmaps_ordered); D(timer_sets); D(timer_calls); D(timer_coalesced); D(timer_early_rearm); D(timer_rearm_errors); D(empty_flush_skipped); D(map_ack_trap_ready); D(ops_joined); D(uclamp_sets); D(vuclamp_sets); D(kicks); D(kicks_skipped);
#undef D
  }
  uint64_t traps = 0;
  for (unsigned k = 0; k < 16; k++) traps += sum.traps[k];
  uint64_t other = traps - sum.traps[XH_TRAP_SYSCALL] - sum.traps[XH_TRAP_FAULT] - sum.traps[XH_TRAP_INTERRUPT];
  LOGI("perf: %.1f s%s: %llu task traps (%.0f/s): syscall %llu, fault %llu, interrupt %llu, other %llu; futex sleeps: vCPU %llu, "
       "iOS thread %llu (of %llu hand-offs each way); futex wakes %llu + %llu; task_map %llu carried by a release, %llu ordered; "
       "task_unmap %llu queued, %llu ordered; timer_set %llu (%llu to the host timer)", seconds, since_start ? " since the start" : "", (unsigned long long)traps, (double)traps / seconds,
       (unsigned long long)sum.traps[XH_TRAP_SYSCALL], (unsigned long long)sum.traps[XH_TRAP_FAULT], (unsigned long long)sum.traps[XH_TRAP_INTERRUPT],
       (unsigned long long)other, (unsigned long long)sum.host_sleeps, (unsigned long long)sum.task_sleeps, (unsigned long long)sum.h[XP_UP].n,
       (unsigned long long)sum.host_wakes, (unsigned long long)sum.task_wakes, (unsigned long long)sum.maps_deferred,
       (unsigned long long)sum.maps_ordered, (unsigned long long)sum.unmaps_deferred, (unsigned long long)sum.unmaps_ordered,
       (unsigned long long)sum.timer_sets, (unsigned long long)sum.timer_calls);
  LOGI("perf-timer-coalesce: reused %llu, early rearm %llu, rearm errors %llu",
       (unsigned long long)sum.timer_coalesced, (unsigned long long)sum.timer_early_rearm,
       (unsigned long long)sum.timer_rearm_errors);
  // host-overhead (2026-11-15): what the queue joined, the clamps given to iOS threads, the cross-vCPU signals.
  LOGI("perf:   queue: %llu maps and unmaps joined to the one before (one host call less each); uclamp: %llu given to iOS threads, "
       "%llu to vCPU threads; interrupt lines raised on other vCPUs: %llu signalled or woken, %llu already up (no signal)",
       (unsigned long long)sum.ops_joined, (unsigned long long)sum.uclamp_sets,
       (unsigned long long)sum.vuclamp_sets, (unsigned long long)sum.kicks, (unsigned long long)sum.kicks_skipped);
  LOGI("perf-order-skip: empty_flushes=%llu (vcpu totals for this report)",
       (unsigned long long)sum.empty_flush_skipped);
  LOGI("perf-ack-refresh: trap_already_ready=%llu (this report; not measured saved futex calls)",
       (unsigned long long)sum.map_ack_trap_ready);
  for (unsigned k = 0; k < XP_COUNT; k++) hist_line(names[k], &sum.h[k]);
  for (unsigned i = 0; i < g_ncpu; i++) {
    xh_vcpu *v = &g_vcpu[i];
    const xh_perf *p = &v->perf, *then = since_start ? NULL : &last[i];
    uint64_t cpu = thread_cpu_ns(v), cpu_then = since_start ? 0 : last_cpu_ns[i];
    uint64_t user = p->ticks_user - (then ? then->ticks_user : 0), idle = p->ticks_idle - (then ? then->ticks_idle : 0), t = 0;
    for (unsigned k = 0; k < 16; k++) t += p->traps[k] - (then ? then->traps[k] : 0);
    double w = (double)wall, kern = w - (double)user - (double)idle;
    if (v->started && w > 0)
      LOGI("perf: cpu%u: %.0f%% of a core; of its wall time %.0f%% kernel, %.0f%% an iOS thread's turn, %.0f%% idle; %.0f traps/s; "
           "last on host CPU %d", i,
           cpu >= cpu_then ? (double)(cpu - cpu_then) / 1e7 / seconds : 0.0, kern > 0 ? 100.0 * kern / w : 0.0,
           100.0 * (double)user / w, 100.0 * (double)idle / w, (double)t / seconds, thread_psr(v->tid));
    if (xh_perf_detail_enabled && v->started) detail_report(v);
    if (!since_start) { last[i] = *p; last_cpu_ns[i] = cpu; }
  }
  if (xh_cpu_place_report) xh_cpu_place_report();
  xh_task_perf_log();  // optional bounded per-task cumulative counters; no per-event logging
  if (!since_start) last_report = now;
}

void xh_perf_tick(void)
{
  if (perf_every <= 0) return;
  if (xh_ticks_ns(xh_counter() - last_report) >= (uint64_t)perf_every * 1000000000ull) xh_perf_log(false);
}

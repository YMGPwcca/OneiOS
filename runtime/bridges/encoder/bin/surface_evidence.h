// SPDX-License-Identifier: MIT
// Evidence from an explicitly requested stock Camera2 control; never an iOS capability.
#ifndef ONEIOS_SURFACE_EVIDENCE_H
#define ONEIOS_SURFACE_EVIDENCE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <math.h>
#define SURF_MAX 512
#define SURF_WARMUP 12
struct sample_series { int64_t ts[SURF_MAX]; unsigned n; bool clipped; };
static inline void sample_add(struct sample_series *s, int64_t t) {
    if (s->n == SURF_MAX) s->clipped = true; else s->ts[s->n++] = t;
}
struct cadence { double fps, max_gap_ms; bool accepted; };
// Units may differ; evaluate clock deltas within a single stream only. Never equate
// media PTS with the HAL's absolute time. Do not sort, synthesize or renumber samples.
static inline struct cadence evaluate(const struct sample_series *s, unsigned rate, int64_t units) {
    struct cadence c = {0};
    if (s->clipped || (rate != 30 && rate != 60) || units <= 0 ||
        s->n < SURF_WARMUP + rate + 1) return c;
    const int64_t *t = s->ts + SURF_WARMUP;
    unsigned n = s->n - SURF_WARMUP;
    if (t[0] < 0) return c;
    for (unsigned i = 1; i < n; ++i) {
        if (t[i] <= t[i-1]) return c;
        double gap = (double)(t[i] - t[i-1]) * 1000.0 / (double)units;
        if (gap > c.max_gap_ms) c.max_gap_ms = gap;
    }
    c.fps = (double)(n - 1) * (double)units / (double)(t[n-1] - t[0]);
    c.accepted = fabs(c.fps - rate) <= 0.05 * rate && c.max_gap_ms <= 2250.0 / rate;
    return c;
}
#endif

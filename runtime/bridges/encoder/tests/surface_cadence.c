// SPDX-License-Identifier: MIT
#include "../bin/surface_evidence.h"
#include <assert.h>
static struct sample_series serie(unsigned wanted, int64_t dt) {
    struct sample_series s = {0};
    for (unsigned i = 0; i < wanted; ++i) sample_add(&s, 5 + (int64_t)i * dt);
    return s;
}
int main(void) {
    // Sensor nanoseconds and encoder PTS microseconds; units and starting offset need not match.
    struct sample_series s = serie(130, 16666667), au = serie(130, 16667);
    assert(evaluate(&s, 60, 1000000000).accepted);
    assert(evaluate(&au, 60, 1000000).accepted);
    struct sample_series p30 = serie(80, 33333);
    assert(evaluate(&p30, 30, 1000000).accepted);
    assert(!evaluate(&p30, 60, 1000000).accepted); // labels cannot turn 30 into 60
    struct sample_series short_s = serie(50, 16667);
    assert(!evaluate(&short_s, 60, 1000000).accepted);
    au.ts[30] = au.ts[29];
    assert(!evaluate(&au, 60, 1000000).accepted);
    au = serie(130, 16667);
    for (unsigned i = 50; i < au.n; ++i) au.ts[i] += 16666;
    assert(evaluate(&au, 60, 1000000).accepted); // single 33 ms interval visible in report
    for (unsigned i = 70; i < au.n; ++i) au.ts[i] += 65000;
    assert(!evaluate(&au, 60, 1000000).accepted);
    au = serie(SURF_MAX + 1, 16667);
    assert(au.n == SURF_MAX && au.clipped && !evaluate(&au, 60, 1000000).accepted);
}

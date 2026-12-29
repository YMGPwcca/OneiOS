// SPDX-License-Identifier: MIT
#include "../bin/surface_evidence.h"
#include "../bin/surface_inventory.h"
#include <assert.h>
static struct sample_series serie(unsigned wanted, int64_t dt) {
    struct sample_series s = {0};
    for (unsigned i = 0; i < wanted; ++i) sample_add(&s, 5 + (int64_t)i * dt);
    return s;
}
int main(void) {
    // Wide group is identified by optical field of view and standard logical zoom,
    // not the Samsung-private ID seen in dumpsys.
    struct surface_camera_caps wide = {
        .rear = true, .logical = true, .request_fixed = true, .member_matches = true,
        .preview_private = true, .video_private = true, .preview_ns = 16666667, .video_ns = 16666667,
        .zoom_min = 0.6f, .zoom_max = 10, .focal_mm = 6.5f, .sensor_width_mm = 9.792f
    };
    assert(public_wide_attempt(wide, 60, 1000));
    assert(public_wide_attempt(wide, 60, 3000));
    assert(!public_wide_attempt(wide, 60, 12000));
    struct surface_camera_caps c = wide; c.focal_mm = 7.0f; c.sensor_width_mm = 3.648f;
    assert(!public_wide_attempt(c, 60, 1000));
    assert(!same_wide_anchor(wide, c));
    assert(same_wide_anchor(wide, wide));
    c = wide; c.focal_mm = 2.3f; assert(!public_wide_attempt(c, 60, 1000));
    c = wide; c.logical = false; assert(!public_wide_attempt(c, 60, 1000));
    c = wide; c.rear = false; assert(!public_wide_attempt(c, 60, 1000));
    c = wide; c.member_matches = false; assert(!public_mode_candidate(c, 60, 1000));
    c = wide; c.request_fixed = false; assert(!public_mode_candidate(c, 60, 1000));
    c = wide; c.preview_private = false; assert(!public_mode_candidate(c, 60, 1000));
    c = wide; c.video_private = false; assert(!public_mode_candidate(c, 60, 1000));
    c = wide; c.video_ns = 33333333;
    assert(!public_mode_candidate(c, 60, 1000) && public_mode_candidate(c, 30, 1000));
    assert(public_wide_attempt(c, 60, 1000)); // actual public Surface query can disagree with static duration
    c.video_ns = 0; assert(!public_mode_candidate(c, 30, 1000));
    c = wide; c.zoom_min = NAN; assert(!public_wide_attempt(c, 60, 1000));
    assert(!public_mode_candidate(wide, 24, 1000));
    assert(!public_mode_candidate(wide, 120, 1000));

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

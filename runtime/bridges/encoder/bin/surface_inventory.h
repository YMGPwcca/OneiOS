// SPDX-License-Identifier: MIT
#ifndef ONEIOS_SURFACE_INVENTORY_H
#define ONEIOS_SURFACE_INVENTORY_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <math.h>

// Characteristics checks are a necessary condition for a stock session, never
// evidence of successful open, a supported pair, cadence or encoder output.
struct surface_camera_caps {
    bool rear, logical, request_fixed, preview_private, video_private, member_matches;
    int64_t preview_ns, video_ns;
    float zoom_min, zoom_max, focal_mm, sensor_width_mm;
};
static inline bool available_at_rate(int64_t ns, unsigned fps) {
    // Normal camera metadata uses integer nanoseconds (e.g. 33333333).
    return ns > 0 && (fps == 30 || fps == 60) && ns <= (1000000000LL + fps - 1) / fps + 1;
}
static inline double horiz_fov(float focal_mm, float width_mm) {
    if (!isfinite(focal_mm) || focal_mm <= 0 || !isfinite(width_mm) || width_mm <= 0) return 0;
    return 2.0 * atan((double)width_mm / (2.0 * focal_mm)) * 57.29577951308232;
}
static inline bool public_mode_attempt(struct surface_camera_caps c, unsigned fps, int zoom_milli) {
    return (fps == 30 || fps == 60) && c.request_fixed && c.preview_private && c.video_private && c.member_matches &&
           (zoom_milli == 0 || ((float)zoom_milli / 1000 >= c.zoom_min && (float)zoom_milli / 1000 <= c.zoom_max));
}
static inline bool public_mode_candidate(struct surface_camera_caps c, unsigned fps, int zoom_milli) {
    return public_mode_attempt(c, fps, zoom_milli) &&
           available_at_rate(c.preview_ns, fps) && available_at_rate(c.video_ns, fps);
}
static inline bool public_wide_attempt(struct surface_camera_caps c, unsigned fps, int zoom_milli) {
    double fov = horiz_fov(c.focal_mm, c.sensor_width_mm);
    // Wide parent, not a focal-length-only comparison across sensor sizes, and
    // a verified standard zoom range that covers both sides of the anchor.
    return public_mode_attempt(c, fps, zoom_milli) && c.rear && c.logical &&
           c.zoom_min > 0 && c.zoom_min <= 0.8f && c.zoom_max >= 3.0f &&
           fov >= 50.0 && fov <= 90.0;
}
// Physical optics match the parent's calibrated anchor only when both focal
// length and sensor size agree (not just a similar FOV).
static inline bool same_wide_anchor(struct surface_camera_caps parent, struct surface_camera_caps child) {
    return parent.rear && child.rear && child.focal_mm > 0 && child.sensor_width_mm > 0 &&
           parent.focal_mm > 0 && parent.sensor_width_mm > 0 &&
           fabs((double)child.focal_mm / parent.focal_mm - 1.0) <= 0.05 &&
           fabs((double)child.sensor_width_mm / parent.sensor_width_mm - 1.0) <= 0.05;
}
#endif

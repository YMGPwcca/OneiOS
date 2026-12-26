/* SPDX-License-Identifier: MIT */
#include "camera_zoom_mapping.h"

#include <assert.h>
#include <math.h>

int main(void)
{
    const double rear_factors[] = {1, 2, 4, 8, 16, 80};
    const double rear_display[] = {0.5, 1, 2, 4, 8, 40};
    double factors[6] = {0};
    double displays[6] = {0};

    assert(oneios_camera_zoom_map_rear_photo(rear_factors, 6, rear_display, 6, factors, displays));
    const double expected_factors[] = {1.2, 2, 4, 6, 10, 20};
    const double expected_displays[] = {0.6, 1, 2, 3, 5, 10};
    for (unsigned i = 0; i < 6; ++i) {
        assert(fabs(factors[i] - expected_factors[i]) < 1e-9);
        assert(fabs(displays[i] - expected_displays[i]) < 1e-9);
    }

    /* 4K120 video's three-stop array must pass through untouched. */
    const double video_factors[] = {1, 2, 3};
    const double video_displays[] = {1, 2, 3};
    assert(!oneios_camera_zoom_map_rear_photo(video_factors, 3, video_displays, 3, factors, displays));

    /* Similar-looking but unobserved layouts fail closed without touching outputs. */
    const double wrong_factors[] = {1, 2, 3, 8, 16, 80};
    for (unsigned i = 0; i < 6; ++i) factors[i] = displays[i] = -99;
    assert(!oneios_camera_zoom_map_rear_photo(wrong_factors, 6, rear_display, 6, factors, displays));
    for (unsigned i = 0; i < 6; ++i) assert(factors[i] == -99 && displays[i] == -99);
    const struct OneIOSPhotoZoomPoints optics = {.ultra=.5, .wide=1, .tele=3, .supertele=4.7, .groupWide=2};
    assert(oneios_camera_zoom_from_profile(rear_factors, 6, rear_display, 6, &optics, factors, displays));
    assert(displays[0] == .5 && factors[0] == 1 && displays[3] == 3 && displays[4] == 4.7 && factors[4] == 9.4);
    // S26 explicit display detents use the V54 ultra-origin client group;
    // 2× and 10× remain digital, not extra physical devices.
    const struct OneIOSPhotoZoomPoints s26 = {.ultra=.6, .wide=1, .tele=3, .supertele=5, .groupWide=1/.6};
    assert(oneios_camera_zoom_from_profile(rear_factors, 6, rear_display, 6, &s26, factors, displays));
    for (unsigned i = 0; i < 6; ++i) {
        assert(fabs(displays[i] - expected_displays[i]) < 1e-9);
        assert(fabs(factors[i] - displays[i] / .6) < 1e-9);
    }
    // Legacy calibrated fields remain unchanged. Missing or
    // out-of-order optics must not be turned into imaginary 3x/5x buttons.
    struct OneIOSPhotoZoomPoints invalid = optics;
    invalid.supertele = 0;
    assert(!oneios_camera_zoom_from_profile(rear_factors, 6, rear_display, 6, &invalid, factors, displays));
    invalid = optics;
    invalid.groupWide = NAN;
    assert(!oneios_camera_zoom_from_profile(rear_factors, 6, rear_display, 6, &invalid, factors, displays));
    assert(!oneios_camera_zoom_from_profile(video_factors, 3, video_displays, 3, &optics, factors, displays));
    return 0;
}

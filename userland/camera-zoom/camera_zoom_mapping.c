/* SPDX-License-Identifier: MIT */
#include "camera_zoom_mapping.h"

#include <math.h>

static bool near(double actual, double expected)
{
    return isfinite(actual) && fabs(actual - expected) <= 1e-6;
}

static bool known_rear_photo_layout(const double *factors, size_t factor_count,
                                       const double *display_factors, size_t display_count)
{
    static const double expected_factors[6] = {1, 2, 4, 8, 16, 80};
    static const double expected_displays[6] = {0.5, 1, 2, 4, 8, 40};
    if (factor_count != 6 || display_count != 6) return false;
    for (size_t i = 0; i < 6; ++i) {
        if (!near(factors[i], expected_factors[i]) || !near(display_factors[i], expected_displays[i])) return false;
    }
    return true;
}

bool oneios_camera_zoom_from_profile(const double *factors, size_t count,
                                     const double *displays, size_t display_count,
                                     const struct OneIOSPhotoZoomPoints *p,
                                     double out[6], double out_displays[6])
{
    if (!p || !known_rear_photo_layout(factors,count,displays,display_count)) return false;
    // Two slots (2x, 10x) on this legacy UI are *digital crops*, not additional optics.
    const double stops[6] = {p->ultra, p->wide, 2, p->tele, p->supertele, 10};
    if (!near(p->wide, 1) || !isfinite(p->groupWide) || p->groupWide <= 0) return false;
    for (size_t i = 0; i < 6; ++i) {
        if (!isfinite(stops[i]) || stops[i] <= 0 || (i && stops[i] <= stops[i-1])
            || !isfinite(p->groupWide * stops[i])) return false;
    }
    for (size_t i = 0; i < 6; ++i) {
        out_displays[i] = stops[i];
        out[i] = stops[i] * p->groupWide;
    }
    return true;
}

bool oneios_camera_zoom_map_rear_photo(const double *factors, size_t count,
                                       const double *displays, size_t display_count,
                                       double out[6], double out_displays[6])
{
    // Pre-inventory V54/S26 compatibility only, never used to advertise a
    // missing optic in a profile with an explicit capability table.
    const struct OneIOSPhotoZoomPoints legacy = {.ultra=.6, .wide=1, .tele=3, .supertele=5, .groupWide=2};
    return oneios_camera_zoom_from_profile(factors,count,displays,display_count,&legacy,out,out_displays);
}

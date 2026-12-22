// SPDX-License-Identifier: GPL-3.0-or-later
// Pure preview-mode ranking shared by the Objective-C provider and Linux host test.
#ifndef ONEIOS_PREVIEW_SELECT_INC
#define ONEIOS_PREVIEW_SELECT_INC

#include <stdbool.h>

static inline bool oneios_preview_candidate_better(int width, int height, int fps,
                                                    bool have_best, int best_width,
                                                    int best_height, int best_fps,
                                                    int still_width, int still_height) {
  const long long area = (long long)width * height;
  const long long best_area = (long long)best_width * best_height;
  const long long hd_area = (long long)1280 * 720;
  const long long full_hd_area = (long long)1920 * 1080;
  const int preview_class = area >= hd_area && area <= full_hd_area ? 0 :
      (area <= full_hd_area ? 1 : 2);
  const int best_class = best_area >= hd_area && best_area <= full_hd_area ? 0 :
      (best_area <= full_hd_area ? 1 : 2);
  const int aspect_penalty = (long long)width * still_height == (long long)height * still_width ? 0 : 1;
  const int best_aspect_penalty = (long long)best_width * still_height == (long long)best_height * still_width ? 0 : 1;

  if (!have_best) return true;
  if (preview_class != best_class) return preview_class < best_class;
  if (aspect_penalty != best_aspect_penalty) return aspect_penalty < best_aspect_penalty;
  if (area != best_area) return area > best_area;
  return fps > best_fps;
}

#endif

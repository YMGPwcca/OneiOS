// SPDX-License-Identifier: GPL-3.0-or-later
// Linux-runnable: clang -std=c11 -Wall -Wextra -Werror preview_select_test.c -o /tmp/preview_select_test && /tmp/preview_select_test
#include <assert.h>
#include "preview_select.inc"

int main(void) {
  // A supported 1080p preview beats 4K for Photo, without changing its still dimensions.
  assert(oneios_preview_candidate_better(1920, 1080, 30, true, 3840, 2160, 30, 4000, 3000));
  assert(!oneios_preview_candidate_better(3840, 2160, 30, true, 1920, 1080, 30, 4000, 3000));

  // In the <=1080p class prefer an actually supported 4:3 preview when the profile has one.
  assert(oneios_preview_candidate_better(1440, 1080, 30, true, 1920, 1080, 30, 4000, 3000));
  assert(!oneios_preview_candidate_better(1920, 1080, 30, true, 1440, 1080, 30, 4000, 3000));

  // 720p loses to 1080p; when no HD-class choice exists, prefer VGA over 4K.
  assert(!oneios_preview_candidate_better(1280, 720, 60, true, 1920, 1080, 30, 4000, 3000));
  assert(oneios_preview_candidate_better(640, 480, 30, true, 3840, 2160, 30, 4000, 3000));
  assert(!oneios_preview_candidate_better(3840, 2160, 30, true, 640, 480, 30, 4000, 3000));

  // A lone 4K mode remains a valid fallback, and a real same-size higher rate wins ties.
  assert(oneios_preview_candidate_better(3840, 2160, 30, false, 0, 0, 0, 4000, 3000));
  assert(oneios_preview_candidate_better(3840, 2160, 30, true, 3840, 2160, 24, 4000, 3000));
  assert(!oneios_preview_candidate_better(3840, 2160, 24, true, 3840, 2160, 30, 4000, 3000));
  return 0;
}

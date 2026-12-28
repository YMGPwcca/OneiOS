// SPDX-License-Identifier: GPL-3.0-or-later
#include <assert.h>
#include "recording_pool_startup.inc"

int main(void) {
  assert(oneios_pool_startup_contract(true, true, true, false, true));
  assert(!oneios_pool_startup_contract(false, true, true, false, true)); // non-S26U
  assert(!oneios_pool_startup_contract(true, false, true, false, true));
  assert(!oneios_pool_startup_contract(true, true, false, false, true)); // constituent
  assert(!oneios_pool_startup_contract(true, true, true, true, true)); // front
  assert(!oneios_pool_startup_contract(true, true, true, false, false)); // unavailable HD60
  struct OneIOSPoolStartup s = {0};
  const uint64_t t = 1000000, second = t + ONEIOS_POOL_WINDOW_NS;
  const size_t nv12 = 1920 * 1080 * 3 / 2;
  const uintptr_t pool = 1;
  assert(!oneios_pool_startup_recording(&s, false, true, true, 1, 2, t));
  assert(!s.armed && !s.recording);
  assert(!oneios_pool_startup_recording(&s, true, true, false, 1, 2, t));
  assert(s.recording && !s.armed);
  // A late duplicate write from the same recording cannot arm a new graph.
  assert(!oneios_pool_startup_recording(&s, true, true, true, 3, 4, t));
  assert(!s.armed);
  assert(!oneios_pool_startup_recording(&s, true, false, true, 3, 4, t));
  assert(oneios_pool_startup_recording(&s, true, true, true, 3, 4, t));
  assert(!oneios_pool_startup_retry(&s, true, true, 3, 4, t, pool, nv12)); // not a current frame yet
  oneios_pool_startup_frame(&s, true, 3, 4, t);
  assert(!oneios_pool_startup_retry(&s, true, false, 3, 4, t, pool, nv12));
  assert(!s.retries && !s.pool);
  assert(!oneios_pool_startup_retry(&s, true, true, 3, 4, t, pool, 0));
  assert(!oneios_pool_startup_retry(&s, true, true, 3, 4, t, pool, OneIOSPoolSampleBytes + 1));
  assert(oneios_pool_startup_retry(&s, true, true, 3, 4, t, pool, nv12) == OneIOSPoolBase + OneIOSPoolExtra);
  assert(s.sampleBytes >= nv12 && (OneIOSPoolExtra * s.sampleBytes) <= OneIOSPoolExtraBytes);
  assert(s.sampleBytes % OneIOSPoolAlignment == 0 && s.retries == 1);
  uint64_t oldEpoch = s.epoch;
  assert(oneios_pool_startup_accept(&s, oldEpoch, true, 3, 4, t, pool, nv12));
  assert(!oneios_pool_startup_recording(&s, true, true, true, 3, 4, t + 10));
  assert(s.since == t && s.retries == 1);
  // Refuse another pool, even with the same size, inside the original epoch.
  assert(!oneios_pool_startup_retry(&s, true, true, 3, 4, t, pool + 1, nv12));
  assert(!oneios_pool_startup_accept(&s, oldEpoch, true, 3, 4, t, pool, nv12));
  assert(!s.armed && s.recording);
  assert(!oneios_pool_startup_recording(&s, true, true, true, 3, 4, t + 20));
  // Explicit Stop/format invalidation clears only the allowance; false -> true is a new edge.
  oneios_pool_startup_recording(&s, true, false, true, 3, 4, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 3, 4, t));
  assert(s.epoch != oldEpoch);
  assert(!oneios_pool_startup_accept(&s, oldEpoch, true, 3, 4, t, pool, nv12));
  assert(s.armed); // old allocation must not invalidate a newer recording
  oneios_pool_startup_cancel(&s);
  assert(!oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  assert(!s.armed);
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  oneios_pool_startup_frame(&s, true, 5, 6, t);
  assert(!oneios_pool_startup_retry(&s, true, true, 5, 7, t, pool, nv12));
  assert(!s.armed);
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  oneios_pool_startup_frame(&s, true, 5, 6, t);
  assert(!oneios_pool_startup_retry(&s, true, true, 7, 6, t, pool, nv12));
  assert(!s.armed);
  // The extra bytes cap is computed from aligned backing size, never a nominal FPS multiplier.
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  for (unsigned i = 0; i < OneIOSPoolFrames; ++i) {
    oneios_pool_startup_frame(&s, true, 5, 6, t);
    assert(oneios_pool_startup_retry(&s, true, true, 5, 6, t, pool, OneIOSPoolSampleBytes) ==
           OneIOSPoolBase + OneIOSPoolExtra);
  }
  assert(!oneios_pool_startup_retry(&s, true, true, 5, 6, t, pool, nv12));
  oneios_pool_startup_frame(&s, true, 5, 6, t);
  assert(!s.armed);
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  oneios_pool_startup_frame(&s, true, 5, 6, t);
  assert(!oneios_pool_startup_retry(&s, true, true, 5, 6, second, pool, nv12));
  assert(!s.armed); // strict monotonic deadline
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  oneios_pool_startup_frame(&s, true, 5, 6, t);
  assert(!oneios_pool_startup_retry(&s, false, true, 5, 6, t, pool, nv12));
  assert(!s.armed);
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(!oneios_pool_startup_recording(&s, true, true, true, 5, 6, 0)); // no clock
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  assert(oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  oneios_pool_startup_frame(&s, true, 5, 6, t);
  assert(oneios_pool_startup_retry(&s, true, true, 5, 6, t, pool, nv12));
  assert(!oneios_pool_startup_accept(&s, s.epoch, true, 5, 6, second, pool, nv12));
  assert(!s.armed);
  oneios_pool_startup_recording(&s, true, false, true, 5, 6, t);
  s.epoch = UINT64_MAX;
  assert(!oneios_pool_startup_recording(&s, true, true, true, 5, 6, t));
  return 0;
}

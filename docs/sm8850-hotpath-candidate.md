# SM8850 CPU/VM hot-path candidate

Baseline: physically observed 2026-11-29 session f83c119e, Edge 1, default
Prime-first. Panel handoff succeeded; UI remained extremely slow. 83
post-ready CFS samples: all 4603 periods throttled; median quota 20%.
4 GiB guarded prefault took 29.515 s; CPU0-to-ready took 44.437 s.
These observations are not a controlled comparison across Edge modes.

## Changes

- Event-driven pre-READY setup wait: poll the existing credentialed socket
  and pidfd with the previous 100 ms ceiling. A wake is not an ACK or
  admission. The owner still samples temperatures, checks the deadline,
  verifies containment and authenticates each request before grant.
  Removing the unconditional 100 ms cadence from 256 16 MiB checkpoints
  removes a theoretical 25.6 s of scheduled waiting, not necessarily
  25.6 s of measured phone startup. Sensor reads may be more frequent.
- Native deferred map queue: merge adjacent or partially overlapping
  mappings only for identical linear backing translation and protection.
  Preserve operation order, overflow checks and existing exact-range
  map/unmap handling. No new permissions or skipped invalidations.
- Hosted patch 0087: explicit cold ordinary RAM run, maximum four guest
  pages in a bounded aligned window. Require identical permitted
  protection, contiguous PA, and sticky absence history for each page.
  GPU/executable mappings, mapcheck, fault-around, refmod and hot
  mappings retain their existing behavior. Mark every attempted page
  before publication under the original locks; immediate submission
  rejection falls back to single-page demand. Deferred completion errors
  still follow the existing runtime error path. Report ranges, additional
  pages and immediate fallbacks separately from demand-map counts.

The experimental build-only switcher pins kernel, xnuhost, owner and
the physically verified panel DEX. It selects cold-run=4 only for the
explicit stock Edge 0 path. The XNU tunable itself defaults to 0.
No thermal threshold, quota, clock vote, 180 s deadline, recovery,
display, APFS seed, or existing phone installation is changed.

## Validation

Host models compiled and run with a C compiler: 4134 cold-run checks,
331776 map/unmap pairs (78264 merged), and a 32-checkpoint socket wait
model (3306 ms versus 102 ms including a deliberate 100 ms hold).
These are extracted helper/model results, not a full kernel, Android
native CI, sensor/containment E2E result or FPS claim. The committed
tests run the real setup IPC protocol and the native queue regression;
the build recipe requires the full kernel/ARM64/owner local CI before
publishing HOTPATH_BUILD=PASS. The full build requires the pinned
kernelcache, toolchain and NDK on the operator's WSL host.

Build only with scripts/phone/sm8850-hotpath-build-wsl.sh, exact
revision and the observed d4dff09 panel-repeat bundle. Retain
previous-native and previous-switch digests. There is deliberately no
live installer in this output: a new admission and operator decision
are required before staging any candidate. Do not run the old
switcher-only installer on these artifacts. The cold-fill model's
1024 sequential pages in 256 range submissions is an ideal case,
not a prediction of guest savings. Hot refmod churn remains open.

# SM8850 stable-60 physical qualification plan (prepared, not executed)

Status: host-side candidate only. **Do not execute this plan without a separate
owner authorization for each bounded session.** No phone access, flashing,
live admission change, thermal/CPU policy change, or tracker write is part of
R6. The earlier 600 s and unrestricted sustained-run commands are retired.

The Control A evidence corrections (atomic receipt, bounded SurfaceFlinger
collector and thermal replay) are in
`docs/perf/sm8850-control-a-corrections-20261205.md`. Those corrected scripts
are source-only and are not part of the existing R6 package or its B/C
switches. Recovery must be requalified before any B/C session; the next
authorized physical action is the read-only readiness command in that
document.

## 2026-12-06 candidate update

The next candidate is the CPU-policy payload described in
`docs/perf/sm8850-cpu-recovery-candidate-20261206.md`:
`out/release/sm8850-stable60-cpu-20261206/CPU`, switch SHA-256
`46f0c76b1876935fb7ed28340b8662582a38de0c64af8f3cc18d9d31d6ef83ec` and one
new `oneios-stock-session` owner SHA-256
`76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35`.
It is corrected A plus the opt-in `interactive-v1` stock CPU policy (50% UI
initial demand, 50% predictive floor, 70 C immediate cut retained) and the
deadline-boundary owner fix. The transaction is valid only over installed
corrected A. Recovery must be requalified before any B/C or interactive
session. B/C remain suspended. This update is host-side only; no physical
result is claimed.

## Candidate and control

- Candidate branch: `perf/sm8850-stable60`, final code tip `828a16ca`.
- Control: the currently admitted stock runtime on the phone, byte-identical
  to its installed package; record its exact runtime id, package SHA-256,
  `bin/xnuhost` SHA-256 and stock driver manifest before any candidate run.
- Candidate: the final `ci-local.sh all` package
  `out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst`, 5,887,974 bytes,
  SHA-256 `d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04`,
  manifest commit `828a16ca` and `bin/xnuhost` `ce4ba387…`; also record the
  exact Mach-O SHA-256, CDHash, runtime id
  (`464b068ce19d98dfeeb7638f4fa30690` for the current RT overlay stack),
  `oneios-driver.json`, `previous-native.sha256` and `native.sha256` in the
  admission receipt. Never substitute a different iOS build/profile or reuse
  the old admission token.
- The prepared-blob selector (`ONEIOS_GPU_BLOB_PREP=1`) is a process
  environment switch in the C runtime; its default is absent/0. If the stock
  owner's launcher cannot set the variable for `xnuhost`, the candidate run is
  invalid and must not be simulated by editing the stock wrapper.
- Target display mode: 60 Hz, 1440x3120, stock brightness and thermal policy.
  Do not target 120 Hz in this qualification.

## Current stock gate (not bypassable)

The current stock-managed owner is `oneios-stock-session`; the admitted profile
is `stock-ui-v1` plus `perf-frame` for **180 s**, with the six stock
owner/admission pins and the root-owned watchdog manifest. The return path is
`oneios_return.sh`, armed by the switch before the stop.

`scripts/phone/sm8850-600s-thermal-telemetry.py` declares
`LIVE_THERMAL_POLICY_READY = False` and refuses a new session
(`SM8850_THERMAL_POLICY=BLOCKED_LEGACY_RETIRED; stock-managed thermal runner
and non-reboot guest quiesce not integrated/qualified`). Do not use that
runner for control or candidate, and do not bypass the gate. The old 180 s
full-run and 600 s policies are not the current owner.

## Order (recovery first)

1. **Recovery qualification.** Establish the existing stock return path and
   verify a safe return to One UI before any interactive session. Read-only
   preflight: fingerprint `SM-S948B:m3q:SM8850`, enforcing root,
   `data.consumed`, no existing `xnuhost`/session, and the root-owned watchdog
   manifest; verify the admitted control package against
   `previous-native.sha256` and `runtime.sha256`. A failed recovery
   qualification stops the campaign; do not proceed.
2. **Admitted control session** for 180 s (`stock-ui-v1` + `perf-frame`) under
   the existing stock owner, using the currently admitted control package.
3. **Candidate smoke session** for 180 s after a fresh owner admission of the
   final runtime package, with the selector set only in the launching process
   environment. Stop on any panic, GPU fault, black screen, unresponsive touch
   or thermal excursion.
4. **Candidate second 180 s session** only if the first is valid and the stop
   conditions were not hit. Do not extend beyond 180 s until a new thermal
   policy is separately designed and qualified.
5. Repeat the control/candidate pair only if both runs are valid.

## Measurements

- Unique presented frames/s and frame-interval distribution (p50, p95, p99,
  max), missed/vblank and repeated-frame counts, from the display side; do not
  report compositor posts as presented FPS.
- GPU queue latency from `gpu-queue-trace`: fast/slow wait and service,
  `submit_service`, `blob_service`, `flush_service`, `dependency_wait`.
- Prepared/fallback/commit/discard telemetry, fence and copy latency,
  retired-to-flush; CPU/GPU/DDR temperatures and throttling; page faults and
  memory pressure; host CPU utilization.
- Touch-to-photon or the closest existing end-to-end latency marker.
- Any `GPU_FAST_BEFORE_SLOW` capability line from the host test is not a
  physical FPS claim; only the phone measurements count.

## Acceptance

- Approximately 58-60 unique presented FPS during the bounded normal UI run at
  60 Hz, with consistent frame pacing and responsive touch.
- No recovery regression, thermal-policy change, black screen, kernel panic,
  GPU fault, queue starvation, or unbounded fence/copy growth.
- Candidate must not degrade the admitted control beyond agreed bounds; record
  every deviation rather than selecting favorable windows.

## Stop conditions

Stop immediately and return to One UI if any of: recovery check fails; kernel
panic or GPU reset/fault; display black/scanout failure; sustained temperature
above the stock hard limit or repeated soft-throttle without recovery; touch
unresponsive; battery/thermal safety concern; evidence of a leaked FD, partial
resource, duplicate completion or false drain; owner request.

## Rollback artifacts

- The admitted control package, `bin/xnuhost`, `oneios-stock-session`, driver
  manifest and package SHA-256, byte-identical to the installed control.
- The stock One UI recovery path and any required boot image; no live admission
  pins are modified by this plan.
- The candidate package and Metal addon are retained separately with hashes;
  rollback restores the control, not a regenerated build.
- Logs and the measurement archive are copied off the phone before rollback.

## Explicit non-goals

No 120 Hz target, no speculative FPS tuning after 58-60 is physically achieved;
functional testing takes priority. No thermal/CPU policy, live admission, APK
deployment, Metal provider admission or tracker mutation is included.

## Proposed commands (not executed)

These are the proposed invocations for a separately authorized operator; the
runner's own `--help` and preflight must be checked first, and the existing
admission/recovery rules are not changed by this document. Tokens below are
owner-supplied admission tokens, not constants.

```sh
# 0. Read-only preflight only; no takeover. This is the current owner's
#    check path, not the retired 600 s telemetry runner.
/system/bin/sh "$stage/oneios_switch.sh" --framework-check run \
  180 stock-ui-v1 perf-frame

# 1. After recovery qualification and a fresh owner admission for the final
#    R6 package, a bounded 180 s candidate session. The runtime package and
#    its native/previous hashes must already have been staged and verified;
#    the selector is set only in the launch environment.
ONEIOS_GPU_BLOB_PREP=1 /system/bin/sh "$stage/oneios_switch.sh" \
  --framework-session run \
  I_ACCEPT_SM8850_FRAMEWORK_TAKEOVER <owner-token> \
  I_ACCEPT_SM8850_FIRST_STOCK_BOOT_180S_REBOOT_RISK \
  180 stock-ui-v1 perf-frame

# 2. Control session: restore the byte-identical admitted control package and
#    repeat the same 180 s owner path without the selector. Do not reuse the
#    candidate's admission receipt.

# 3. The existing oneios_return.sh path is armed by the switch before the stop;
#    verify the return to One UI before any further candidate run. Do not launch
#    a second run until the return and stock admission are verified.
```

Runtime staging, when separately authorized, uses the existing stock owner
package:
`/system/bin/sh stage.sh "$incoming" refresh-stock-runtime`, followed by
`sha256sum -c previous-native.sha256`, `native.sha256` and `runtime.sha256`.
The exact candidate/control package paths, runtime ids, manifest hashes and
session serial must be filled from the reviewed artifacts. The Metal addon is
admitted separately by its NativeAdrenoMetal/Turnip CDHashes; it is not part of
this C runtime package.

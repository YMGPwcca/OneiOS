# SM8850 stable-60 physical qualification plan (prepared, not executed)

Status: host-side candidate only. **Do not execute this plan without a separate
owner authorization for each bounded session.** No phone access, flashing,
live admission change, thermal/CPU policy change, or tracker write is part of R5.

## Candidate and control

- Candidate branch: `perf/sm8850-stable60`.
- Control: the currently admitted runtime as installed on the phone; record its
  exact runtime id, package SHA-256 and driver manifest before any candidate run.
- Candidate: the artifacts produced by this branch, with exact Mach-O SHA-256,
  CDHash, `.oneios-rt-id` (`464b068ce19d98dfeeb7638f4fa30690` for the current
  overlay stack), `oneios-driver.json` and package SHA-256 recorded in the run
  receipt. Never substitute a different iOS build/profile.
- Target display mode: 60 Hz, 1440x3120, stock brightness and thermal policy.
  Do not target 120 Hz in this qualification.

## Order (recovery first)

1. **Recovery qualification.** Establish the existing stock recovery path and
   verify a safe return to One UI before any interactive candidate session.
   A failed recovery qualification stops the campaign; do not proceed to UI.
2. **Admitted control session** (60 s idle, 60 s scroll, 60 s app launch).
3. **Candidate smoke session** (short, separately authorized; stop on any
   panic, GPU fault, black screen, unresponsive touch or thermal excursion).
4. **Candidate sustained UI session** (target 10 min of normal scrolling,
   launches, notifications and video; 60 Hz).
5. Repeat the control/candidate order only if the first pair is valid and the
   stop conditions were not hit.

## Measurements

- Unique presented frames/s and frame-interval distribution (p50, p95, p99,
  max), missed/vblank and repeated-frame counts, from the display side; do not
  report compositor posts as presented FPS.
- GPU queue latency from `gpu-queue-trace`: fast/slow wait and service,
  `submit_service`, `blob_service`, `flush_service`, `dependency_wait`.
- Fence and copy latency, and retired-to-flush; CPU/GPU/DDR temperatures and
  throttling; page faults and memory pressure; host CPU utilization.
- Touch-to-photon or the closest existing end-to-end latency marker.
- Any `GPU_FAST_BEFORE_SLOW` capability line from the host test is not a
  physical FPS claim; only the phone measurements count.

## Acceptance

- Approximately 58-60 unique presented FPS during sustained normal UI at 60 Hz,
  with consistent frame pacing and responsive touch.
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

- The admitted runtime package and driver manifest, byte-identical to the
  installed control, with SHA-256/CDHash recorded.
- The stock One UI recovery path and any required boot image; no live admission
  pins are modified by this plan.
- The candidate package and manifest are retained separately with hashes; a
  rollback restores the control, not a regenerated build.
- Logs and the measurement archive are copied off the phone before rollback.

## Explicit non-goals

No 120 Hz target, no speculative FPS tuning after 58-60 is physically achieved;
functional testing takes priority. No thermal/CPU policy, live admission, APK
deployment, or tracker mutation is included.

## Proposed commands (not executed)

These are the proposed invocations for a separately authorized operator; the
runner's own `--help` and preflight must be checked first, and the existing
admission/recovery rules are not changed by this document.

```sh
# 0. Read-only help/preflight only; no takeover.
python3 scripts/phone/sm8850-600s-thermal-telemetry.py --help
python3 scripts/phone/sm8850-600s-thermal-telemetry.py --self-test
python3 scripts/phone/sm8850-600s-thermal-telemetry.py --preflight-only   --repo /path/to/OneiOS --serial <SERIAL>

# 1. After recovery qualification and explicit owner authorization: a bounded
#    candidate session, 60 Hz, stock thermal policy, no rearm.
python3 scripts/phone/sm8850-600s-thermal-telemetry.py   --repo /path/to/OneiOS --serial <SERIAL> --duration 60   --perf-profile frame --interaction-profile swipe-60s --no-rearm

# 2. Control session under the same runner and duration, after restoring the
#    byte-identical admitted control package.
python3 scripts/phone/sm8850-600s-thermal-telemetry.py   --repo /path/to/OneiOS --serial <SERIAL> --duration 60   --perf-profile frame --interaction-profile swipe-60s --no-rearm

# 3. Recovery return check before any further candidate run.
python3 scripts/phone/observe-s26-recovery.py --help
```

The exact candidate/control package paths, runtime ids, manifest hashes and
session serial must be filled from the reviewed artifacts; the commands must
not be run from this branch without a new owner authorization.

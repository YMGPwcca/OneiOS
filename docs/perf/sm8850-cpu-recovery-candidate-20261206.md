# SM8850 CPU policy and recovery-boundary candidate — 2026-12-06

Status: host-side source and payload candidate prepared. **Not physically
tested.** No phone access, ADB, rearm, deployment, live admission change or
thermal threshold change was performed. The previous 600 s runner remains
retired; the existing stock-managed 180 s contract is unchanged.

## Evidence used

Latest corrected-A physical archive
`oneios-corrected-A-live-c60068e9aef441beabbfbd00e5eb091e` (tar SHA-256
`8840d2f90be181bebeb45ae5239c5a01e1e06bc4fa290f09992c8170ce6c42e3`) reports:

- SF refresh period `16666664 ns`; compositor cadence proxy 19.18/s, median
  active post cadence 6.82/s. Neither is physical presented FPS.
- CPU quota 10% in 121/154 owner runtime samples; CFS throttled in
  8167/8434 periods.
- All eight `STOCK_CPU_THROTTLE` markers had `predicted=1`; measured CPU
  maximum was 61.9 C, below the 70 C target.
- Display copy maximum 60.519 ms.
- Previous Control A: 8/8 predictive markers, 121/154 runtime samples at 10%.

The recovery archive's `stock-owner.log` ends at 879.929 s (deadline 880 s):

```text
STOCK_RUNTIME_PROOF_EXPIRED site=outer attempts=1; NOT_VERIFIED
STOCK_RUNTIME_TICK_FAULT result=3 sample_seq=1410 sample_ms=879929 ...
STOCK_OWNER_CONTROLLER_RESULT=3
STOCK_OWNER_EXIT=-5
```

The watcher then observed a dead framework helper and requested return before
the independent deadline guard published its reason, producing an empty
generation-bound receipt. `framework.elapsed` and `return.request` were absent.

## Root causes

### CPU starvation

The baseline stock policy starts at 10%, raises in 5-point steps only after
five cool samples and 5 s, and cuts to 10% on the first predictive sample with
a 5 C/s rise below 70 C. At the observed 60–65 C load band this repeatedly
reduced demand to 10% while the measured target was never reached. The 20 ms
CFS period and 10% quota starve all guest vCPUs together.

### Deadline-boundary false fault

`verify_bounded()` gives the outer membership proof a 250 ms absolute budget.
A tick at 879.929 s leaves only 71 ms before the hard deadline, so the proof
can only expire; the controller reports `FAULT_UNCONFIRMED`, the owner exits
`-5`, and the watcher classifies the exit as helper failure before the deadline
guard fires. This is a boundary-coordination defect, not evidence of a real
early XNUHost failure.

## Corrections

### Opt-in `interactive-v1` stock CPU policy

- Selection is the exact process environment value
  `ONEIOS_STOCK_CPU_POLICY=interactive-v1`, read once by controller init.
  Absence or any other value keeps the reviewed baseline policy unchanged.
- The candidate payload sets it only as a literal assignment on the setsid'd
  stock-owner launch. It is not exported or forwarded generally.
- Candidate UI initial demand is 50%; startup-only remains 10%.
- Predictive reduction requires two consecutive rising real samples, uses a
  500 ms projection, reduces by at most 20 points, and has a 50% floor while
  below 70 C. It still cuts to 10% immediately at >=70 C, native severity >=4,
  auxiliary limits, or a raw policy fault.
- CFS period remains 20 ms. The 70 C measured target, 80/90 C raw thresholds,
  native HAL severity, auxiliary limits, stale-sample fail-closed behavior,
  pause/drain/freeze/resume, and independent recovery remain unchanged.
- Baseline remains the default and is used as the negative control.

### Deadline-boundary recovery coordination

- `xh_stock_runner_tick()` settles the already-authorized state and does not
  start an outer proof whose 250 ms budget cannot finish before the deadline.
  It logs one generation-bound `STOCK_RUNTIME_DEADLINE_BOUNDARY=settle` line.
- The owner exits `0` at the deadline, never `-5`, and logs
  `STOCK_OWNER_DEADLINE_EXIT` with deadline, now and token.
- The watcher treats a dead stock owner as a deadline return only when the
  boot, generation, launch and stock-admission records match and
  `stock.owner.fault` is absent; otherwise it keeps the specific helper-exit
  reason, including the fault text.
- The independent mandatory reboot, deadline guard, receipt no-replace and
  generation/boot binding are unchanged. A genuine early helper fault is not
  relabeled as a deadline return.

## Payloads

Generated at
`out/release/sm8850-stable60-cpu-20261206/` from the installed Control A
native set plus one newly built owner; B/C remain suspended and are not part
of this physical candidate.

| Variant | Native set | Switch SHA-256 | Purpose |
|---|---|---|---|
| A | installed six unchanged | `e48764caad1f172cdebff9b94a2c9ba0be4210c070216140a272b67d3acf9661` | corrected recovery/collector control |
| B | R6 mixed | `8562fc73f5ceb2ff37f23433a7b9c5f7797535d6a6f2ad424d9794824d6ca45d` | suspended selector OFF |
| C | R6 mixed | `b489702005b8280477da06a41cfcb6bc368d0f025bc0c0471d893c8efde6e8fc` | suspended selector ON |
| CPU | five installed + new owner `76badbcf...` | `46f0c76b1876935fb7ed28340b8662582a38de0c64af8f3cc18d9d31d6ef83ec` | one physical candidate: corrected A + CPU policy |

CPU payload review manifest SHA-256:
`55dd912019abab46343ff9e06cc116fe98caf708bccd4b576c451b1ec3c7e216`.
CPU payload manifest SHA-256:
`e9f146c7bb5f35df379fbd7e2b0137a3dc635c8c0ccd26bb2cf79439c15f9977`.

The CPU candidate changes `oneios_switch.sh` and `oneios-stock-session`
relative to A. The five other native binaries, display DEX/Edge profile,
kernel, GPU addon, trustcache and guest image remain unchanged. The switch
changes the UI initial budget, receipt text, exact owner environment
assignment and the one owner admission pin; the new owner carries the CPU
policy and the deadline-boundary fix. The transaction is valid only after
corrected A is installed (switch `e48764ca...`, return `b4156849...`).

## Next physical transaction

`scripts/phone/sm8850-stable60-cpu-stage-windows.ps1` implements one
noninteractive Windows PowerShell 7 transaction for the next bounded recovery
step. It:

1. Verifies the exact CPU payload on WSL and copies it to Windows temp.
2. Reads the installed corrected-A state and the six installed native hashes;
   the immediately preceding incomplete watcher receipt is recorded as
   incomplete, not misclassified as a deadline qualification.
3. Pushes the payload recursively, creates a root-owned bootstrap copy and
   runs the real `prepare.sh` -> `bootstrap.sh` transaction; it requires the
   installed A switch `e48764ca...` and return `b4156849...`.
4. Verifies the staged CPU switch, return and owner hashes and runs the
   existing bounded 20-second Framework-only recovery smoke.
5. Verifies the new generation-bound receipt and `framework.elapsed`, collects
   the SHA-256-checked Base64 TAR, and never starts iOS, rearms Data or stages
   B/C.

Physical presented-FPS qualification remains unverified; the target is 58–60
unique presented FPS at 60 Hz during bounded normal interaction, followed by
functional testing.

## Remaining limitations

- No physical CPU-policy or recovery-boundary result yet.
- The 50% floor is a policy candidate, not a calibrated thermal optimum.
- SurfaceFlinger presentation telemetry remains unavailable in the archived
  session; compositor posts are not reported as FPS.
- The mandatory recovery session must be requalified separately before any
  interactive candidate session.
- No claim is made that the baseline policy or the candidate is safe beyond
  the existing bounded 180 s stock-managed contract.

## 2026-12-07 addendum — actual installed control and later evidence

The device is actually running OneiOS `07c9b94932908d254e680149a3fb7f9d85b5e76c`
with switcher `e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973`,
not the earlier assumed `e48764ca...` path. The CPU payload remains
byte-identical, but its wrapper now accepts either `e9f5d009...` or
`e48764ca...` and passes the exact installed switch to the verified prepare
transaction. The payload's recorded base remains `e48764ca...`; this is an
explicit migration override, not a rebuilt CPU candidate.

The later archive
`oneios-corrected-A-live-c60068e9aef441beabbfbd00e5eb091e` contains 140
SurfaceFlinger snapshots at a `16666664 ns` refresh period and a 19.18/s
manual-span compositor cadence proxy. That is real collector evidence, but it
is still not unique presented FPS. The same archive's `stock-owner.log`
contains **27** predictive throttle markers, not eight; the eight-marker
result belongs to an earlier archive. The CPU-only and efficiency outputs and
their current hashes are recorded in
`docs/perf/sm8850-efficiency-candidate-20261207.md`.

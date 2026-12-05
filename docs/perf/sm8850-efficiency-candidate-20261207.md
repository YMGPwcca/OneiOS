# SM8850 stable-60 efficiency candidate — 2026-12-07

Status: host-side CPU and efficiency candidates prepared for independent
physical validation. **Neither candidate has been deployed.** No phone, ADB,
rearm, Framework takeover, live admission change, thermal-policy change or
tracker write occurred.

Base revisions:

- OneiOS `752498e9ff53f9f1b970c45051cae19c01f652d2`
- OneOS `d98bed13cf8b276fd424bc3b8ab8605671e56fd6`

The CPU-only candidate remains byte-identical to the completed interactive-v1
candidate. The efficiency candidate adds only the reviewed missing efficiency
changes and a changed display helper pair.

## Physical evidence used

Archive
`oneios-corrected-A-live-c60068e9aef441beabbfbd00e5eb091e`, `device-logs.tar`
SHA-256
`8840d2f90be181bebeb45ae5239c5a01e1e06bc4fa290f09992c8170ce6c42e3`.

Replaying `stock-owner.log` through `scripts/phone/sm8850-thermal-replay.py`
shows 2,506 owner runtime samples, 2,506 owner-ready samples, and **27**
`STOCK_CPU_THROTTLE` markers. All 27 are classified
`predictive_approach`; every marker moved the quota to 10% while the measured
CPU maximum was 84.1 C and the sampled target was 70 C. CFS samples were
throttled for 2,878,131 of 3,268,471 periods (88.06%). This is the actual
oscillation the interactive-v1 candidate changes.

The historical “eight markers” figure comes from the earlier Control A
archive; it is not the count in this archive. The owner-ready marker is not a
guest-userspace-ready marker.

## Source-to-artifact matrix

| Item | Source | Artifact state | Classification |
|---|---|---|---|
| Interactive-v1 stock CPU policy | `app/switcher/native/sm8850_thermal_controller.c` | `oneios-stock-session` `76badbcf...` | LOCAL / CPU candidate |
| 50% predictive floor, two-sample hysteresis | same controller | same owner | LOCAL / CPU candidate |
| Measured 70 C and hard/native/auxiliary paths | same controller | same owner | PRESERVED |
| Work-scoped uclamp | `runtime/xnuhost/src/task.c`, `cpu.c` | new `xnuhost` `3900edb1...` | SOURCE PRESENT + BUILT |
| GPU idle boost release | `runtime/xnuhost/build/android/drm2kgsl/patched/drm2kgsl_renderer.c` (`kgsl_vcpu_sync_locked`) | compiled into runtime; no separate artifact | ALREADY PRESENT / verified host test |
| Write-only AHardwareBuffer present path | `runtime/display/src/jni.c`, `ahb_present.c` | new launcher `a237b983...`, lib `c9f8fc18...` | NEW / efficiency candidate |
| SurfaceFlinger collector | existing switch/return and display collector | unchanged DEX `5a6d169e...` | PRESERVED |
| Timer coalescing, deferred map ACK, task trim | existing `runtime/xnuhost/src` | new xnuhost includes existing code | ALREADY PRESENT |
| ASTC hardware decode | absent in the local C guest Metal path | not changed | DEFERRED: requires guest Metal/kernel ABI change |
| Rust Metal allocation pool / keep-room | upstream Rust runtime only | not changed | DEFERRED: separate runtime lane |
| Guest kernel, GPU addon, trustcache, guest image | existing pins | unchanged | PRESERVED |

## Upstream references inspected

- `experimental/upstream-runtime/docs/switches.md`: `uclamp-rule=work`.
- `experimental/upstream-runtime/runtime/xnuhost/drm2kgsl/patches/0014-release-vcpu-boost-when-idle.patch`.
- `experimental/upstream-runtime/docs/gpu.md` section 2.4d (idle boost and
  fence-retirement step-down).
- `experimental/upstream-runtime/runtime/display/src/xhd/present.rs`
  (AHB presentation reference for the existing C implementation).
- `experimental/upstream-runtime/docs/s24-fps-heat-camera.md` (thermal
  context; not a license to repeat unsafe temperature excursions).

Only the C runtime behavior needed for this candidate was changed. The
isolated Rust pin remains `293a8faf573b379afbdd5b186c56d3b56600b3d6`.

## CPU policy

`interactive-v1` is selected only by the exact process environment
`ONEIOS_STOCK_CPU_POLICY=interactive-v1`; it is not exported globally by the
switch. It:

- keeps the measured 70 C target and all hard/native/auxiliary limits;
- requires two consecutive rising samples before a predictive reduction;
- reduces by at most 20 points and never below the 50% predictive floor;
- keeps the measured-target path an immediate 10% cut;
- never authorizes a reduction after a stale native sample or a fault.

The new C regression replays the 27 observed (previous, current) pairs from
the physical log through the production controller. It asserts no pause, no
fault, and a floor of at least 50% on every step. The pre-existing baseline
path remains the negative control and still drops to 10% in
`stock_predictive_quota_replay`.

## GPU/power and display

The renderer already contains the idle boost release and fence/clock hold
behavior; a new source change was not justified. The host `test_drm2kgsl`
scenario “CPU boost expires while a constrained queue remains alive” is part
of the C runtime test target and passed.

The efficiency candidate changes the installed display pair because the
installed `b670...` launcher / `62728...` library predate the AHB path. The
new helper logs `display-present=ahb` only when
`ONEIOS_DISPLAY_PRESENT=ahb` is selected; otherwise it logs
`display-present=window` or an explicit fallback reason. AHB is write-only,
uses bounded in-flight ownership, and remains behind the existing display
fallback. Physical AHB rendering is **not** established by these host tests.

## Active-path audit (2026-12-07)

- The installed `e9f5d009...` switch contains **no** `ONEIOS_DISPLAY_PRESENT`;
  its `b670...` launcher and `62728...` library are the pre-AHB pair. The
  helper only attempts AHB when that variable is exactly `ahb`, so the
  installed control path is the window path, not AHB.
- The EFF switch contains exactly two `ONEIOS_DISPLAY_PRESENT=ahb` launch
  sites: the stock-managed helper and the direct display helper. Its EFF-only
  collector overlay recognizes the `OneiOS write-only frame` SurfaceControl
  child and prefers it over the parent layer; the CPU-only candidate retains
  the reviewed collector bytes unchanged.
- The EFF launcher/library strings contain `display-present=ahb`,
  `AHB lock/fence failure`, and the write-only buffer path. The CPU-only
  payload leaves the old display pair unchanged.
- The EFF `xnuhost` contains `gpu: deadline budgets: default %u us, slow
  cadence %u us` and `vCPU uclamp.min`; the physical switch passes `--hz 60`,
  which makes the no-deadline budget `16667 us`. The host policy test checks
  that exact fallback and the retirement/background paths.
- The guest kernel, GPU addon, trustcache, DEX and thermal controller pins are
  unchanged in both candidates.

## Payloads

Output directory:
`out/release/sm8850-stable60-cpu-eff-20261207`.

| Variant | Review SHA-256 | Switch SHA-256 | Native changes |
|---|---|---|---|
| A control | `0ff9d755627f2d146d20b26c8e17dcc9efea4d1d19e11e876677103e6bc16d75` | `e48764ca...` | unchanged |
| CPU-only | `55dd912019abab46343ff9e06cc116fe98caf708bccd4b576c451b1ec3c7e216` | `46f0c76b...` | owner only |
| B (selector OFF) | `ac3bb84550f5c6343d7b9c4be5ad43b45ab0e8d763944361a03464ecbe58548d` | `8562fc73...` | R6 mixed payload |
| C (selector ON) | `d3f2fcfd38f417b024ef4408cd55fe99c1f367957c88ffe3d0427b93e3bb0216` | `b4897020...` | R6 mixed payload |
| EFF | `46fb71a9c8edac8e47cc06d8a47211294c1821f1d1659d9601537a10707e97e6` | `72a02122...` | owner, xnuhost, display, lib |

- CPU payload checksum:
  `e9f146c7bb5f35df379fbd7e2b0137a3dc635c8c0ccd26bb2cf79439c15f9977`.
- EFF payload checksum:
  `fed530c8725c4a61ac6241a0244a89fae8e0ee1e70513fbe78d7c5df2fe231d3`.

Native hashes in EFF:

```
3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960  xnuhost
76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35  oneios-stock-session
a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6  oneios-display
5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479  oneios-display.dex
c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51  liboneios-display.so
527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f  thermalctl
```

The CPU-only payload records the reviewed base `e487...`; the deployment
wrapper passes the actual installed `e9f5...` switch to the same verified
prepare transaction. The EFF payload records the actual installed base
`e9f5...`.

## Local verification

- `python3 scripts/phone/test-sm8850-stable60-payloads.py`: 8 tests PASS,
  including the actual prepare transaction fixture for EFF, the CPU-only-to-EFF previous-state transaction, exact final
  display/owner/xnuhost bytes, preserved DEX/thermal bytes, and EFF-only stage
  selection.
- `cc ... test_sm8850_thermal_controller.c ...`: `THERMAL_CONTROLLER=PASS
  checks=1155 DEVICE_ACCESS=NONE`, including the 27-pair observed replay.
- `make -C runtime/display test`: 340 checks, 57 frame checks, buffer-lease
  prototype PASS, AHB ownership regression PASS, 24 mode checks, 0 failures.
- `make -C runtime/xnuhost test`: GPU policy 405 checks/0 failures, GPU lane
  handoff 100,000 commands PASS, drm2kgsl idle-boost test included.
- CPU and EFF wrapper static checks: 1 + 1 tests PASS; both PowerShell files
  parse with PARSE_OK.
- SurfaceFlinger collector classifier/dispatch tests: 5 tests PASS, including
the EFF AHB child-layer selection against the generated payload.
- Recovery-wrapper checks: 2 tests PASS.

No full 13-lane CI was rerun because only host staging scripts, the C
controller test, display candidate build and payload generation changed;
the earlier CPU-only 13-lane result remains the baseline for unchanged code.
This is a targeted-qualification statement, not a new 13/13 claim.

## Physical transaction

One noninteractive PowerShell 7 command:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File '\\wsl$\archlinux\tmp\oneios-upstream-ci.koWaCT\source\scripts\phone\sm8850-stable60-eff-stage-windows.ps1'
```

The wrapper verifies healthy One UI, SELinux Enforcing, the exact installed
corrected-A or CPU-only native pair, a clean session, and an exact rollback.
It pushes with Windows `adb.exe`, stages through the root-owned transaction,
runs only the separate 20-second Framework recovery smoke, verifies the
generation-bound receipt and boot change, and collects logs. It does not
launch iOS, rearm APFS, stage B/C, or start a 180-second session.

CPU-only migration uses
`sm8850-stable60-cpu-stage-windows.ps1`; it accepts the actual installed
`e9f5...` switch and passes the exact previous switch to prepare.

## Remaining limitations

- EFF AHB rendering is not physically qualified.
- The EFF wrapper's recovery smoke does not exercise the 180-second interactive
  workload; the next separately authorized session must measure unique
  presented frames, frame-time percentiles, GPU/fence/copy latency, page
  faults, CFS throttling and temperatures.
- The CPU-only candidate's recorded base is `e487...`; its wrapper supplies
  the actual `e9f5...` previous-switch value. This is a migration override,
  not a byte change to the CPU candidate.
- ASTC and Rust allocation-pool changes remain deferred because they require
  a different guest Metal/kernel ABI or the isolated Rust runtime.
- No claim is made that compositor post cadence is physical FPS.

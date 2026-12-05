# SM8850 Control A corrections — evidence, code and A/B/C readiness

Status: host-side corrections prepared, not installed, not physically requalified.
Session `88990d63d3df4f7c9a85be7eec05544a`; boot
`7d4683ac-9d52-4e4a-b924-9b07c6be3089`. No phone, ADB, rearm, deployment,
thermal/CPU policy change or live admission change was performed by this work.

## Physical facts used

- Real iOS boot; guest ready; first frame; 8 vCPUs; KGSL backend.
- Framework duration exactly 180 s; Android rebooted with healthy One UI.
- `return.outcome`:
  `reboot-deadline-or-manual 1796475730 who=watcher reason=framework deadline reached at 1476 (deadline 1476)`
- `return.log` contains both required paths: `framework-deadline` first, then
  `watcher`, each reaching the reboot-only branch.
- `control/framework.elapsed` is absent.
- Active post cadence maximum 45.25/s; maximum posting rate 31.69/s; neither is
  physical presented FPS.
- CPU quota 10% in 121/154 owner samples; CFS throttled in 8139/8383 periods
  as reported by the host extraction (the full-session owner log replay gives
  651566/718224 sampled periods).
- Blob service maximum 119.853 ms; slow queue wait maximum 121.294 ms; fast
  queue wait maximum 1.529 ms; display lock maximum 60.066 ms; display copy
  maximum 40.538 ms.

## 1. Recovery receipt

### Root cause

The deadline guard publishes `return.request` and invokes
`oneios_return.sh framework-deadline`; the watcher independently sees the same
request and invokes `oneios_return.sh watcher`. Both reached the SM8850
reboot-only branch and both executed a plain `>` to the same
`return.outcome`. The watcher wrote last, so the final receipt named the
messenger. This was not a different recovery decision: both lines and both
reboot calls are present in the archived logs.

`framework.elapsed` was gated on the guest PID/mount namespace still being
readable at the exact deadline instant. At 1476 s the deadline was valid even
though that auxiliary check did not produce a marker. The missing marker was
therefore an evidence-write bug, not a missing deadline.

### Correction

- `oneios_return.sh` now publishes the first complete receipt with an atomic
  no-replace hard link. A writer killed before the link leaves no visible
  partial `return.outcome`; another writer may then publish.
- Generation and boot must match the control record before a receipt is
  accepted. A stale generation or stale boot is refused.
- The receipt is attributed to the deadline origin when the request says
  `framework deadline reached…`, even if the watcher wins the race. The actual
  actor remains recorded as `actor=watcher`; the full line also carries
  `generation=…` and `boot=…`.
- The legacy exact early-return line (`inplace … One UI was never stopped`) is
  preserved for existing parsers; final in-place and failsafe lines are also
  no-replace.
- Guard and failsafe writes use the same publisher. Both independent reboot
  callers still run: the test fixture observes two `sys.powerctl` writes.
- `framework.elapsed` is now written atomically whenever the deadline expires,
  independent of guest PID/namespace readability. Its body remains exactly the
  request reason so the existing return comparison still works.

### Verification

`scripts/phone/test-sm8850-return-receipt.py` executes the production
`outcome_publish()` in a fake root, not a Python copy. It covers:

- eight concurrent writers: one complete line, no interleaving;
- writer killed after its full temporary record but before the no-replace
  link: no receipt, next writer wins;
- stale generation and stale boot: refused;
- existing receipt: never replaced;
- actual concurrent `framework-deadline` + `watcher` early reboot path: one
  deadline-attributed receipt and two independent reboots;
- atomic, guest-health-independent `framework.elapsed` source contract.

Result: 8 tests, 14 counted checks, PASS (`RETURN_RECEIPT_CHECKS=14`). The source static checks are
explicitly identified as source contracts; the early-return concurrency test
uses the real shell branch.

## 2. Why `sf-present.log` was absent

The only collector before this correction was in
`scripts/phone/sm8850-stock-follow-windows.ps1`, in its `observe` path. That is
a host follower, not an installed session component. The Control A launcher
did not run the follower with `observe`, so no process ever queried
SurfaceFlinger and no file was created. This is consistent with the evidence
directory: `control/display.log` and host logs exist, while no
`sf-present.log` was produced for the session.

The installed display helper creates the exact BLAST layer `OneiOS display`
(and a background layer). Android 17 SurfaceFlinger `--list` exposes it as
`RequestedLayerState{OneiOS display (BLAST)#N z=…}`; the collector accepts only
one exact match and records candidates when the match is absent or ambiguous.
The host follower now defers to the in-session collector when the installed
switch advertises `--sf-present`, so the two writers cannot mix one log.

### Correction

`oneios_switch.sh --sf-present TOKEN GENERATION` is now started by the switch
at `Session running`, outside the guest, and writes only:

`$STAGE/launches/<token>/sf-present.log`

It is bounded by the session state, exact launch token, watchdog generation,
boot ID, the framework deadline plus 5 s, and 300 samples. It records:

- `SF_COLLECT_BEGIN` / `SF_COLLECT_END`;
- `SF_PROBE` with list return code and exact-match count;
- raw `dumpsys SurfaceFlinger --latency` rows (desired, actual, ready ns);
- `SF_SUMMARY` with row count, desired-present rows, valid actual rows, unique
  actual timestamps and duplicate actual timestamps;
- `SF_UNAVAILABLE reason=…` for command failure, no layer, ambiguous layer or
  latency failure;
- `SF_LAYER_CANDIDATE` lines for diagnosis.

`scripts/phone/sm8850-sf-present.py` classifies the log without inventing FPS:
`physical_fps` is null, `physical_fps_claim=false`, `repeated_frames` is null
and `repeated_frames_claim=false`. Unique actual timestamps are not guest
frames; duplicate actual timestamps are not repeated guest frames;
desired/actual latency rows are not physical panel presentation proof.

### Verification

- `scripts/phone/test-sm8850-sf-present.py`: 4 tests PASS, including the actual
  switch mode with a fake `dumpsys`, raw rows, summary, and unavailable reason.
- `scripts/phone/test-sm8850-thermal-replay.py`: 1 test PASS. Replaying the
  actual owner log reports 154 samples, 8 markers (all `predictive_approach`),
  121/154 samples at 10%, and no sample at/above 70 C.
- Shell syntax: `sh -n` and `dash -n` PASS for both modified scripts.
- No real SurfaceFlinger query or phone access was performed.

## 3. Thermal controller replay

Source: `app/switcher/native/sm8850_thermal_controller.c`, `stock_adjust()`.
A marker is emitted when the controller reduces the owned CPU leaf to 10%.
The observed session (154 owner runtime samples) has:

| Fact | Value |
|---|---|
| CPU samples at/above 70 °C | 0 |
| CPU range | 44.8–61.9 °C |
| Native severity | 0 in all 154 samples |
| Auxiliary limits crossed | none (reported limit 100) |
| Quota counts | 10%: 121, 15%: 15, 20%: 4, 25%: 5, 30%: 4, 35%: 5 |
| `STOCK_CPU_THROTTLE` markers | 8 |
| Marker causes | predictive approach: 8 |
| `ready=1` | 154 (owner ready, not guest userspace) |

Every marker has `predicted=1` and CPU below 70 °C. The generic policy raised
the initial 10% budget in 5-point steps; a fresh rising pair (e.g. 59.8→65.2 °C
at controller cadence) passed the 500 ms lookahead and immediately reduced it
to 10%. This is the sustained-10%/oscillation cause. It is not measured
temperature ≥70 °C, native severity, auxiliary thermal limits, or stale-sample
fault.

`STOCK_RUNTIME_SAMPLE … ready=1` is the stock owner READY handshake. It does
not mean guest userspace is ready; the guest's readiness is
`session/ready`/`xnuhost` evidence and must be reported separately.

No production threshold or policy was changed. Regression
`stock_predictive_quota_replay()` in
`app/tests/test_sm8850_thermal_controller.c` drives the real controller with
an initial 10% leaf, cooling ramp, rising approach, sustained 65 °C samples and
repeated cool/approach cycles. It asserts the 10% reduction, no pause/fault,
and the observed oscillation band. The controller suite reports
`THERMAL_CONTROLLER=PASS checks=977 DEVICE_ACCESS=NONE`; the policy parity
and stock-source tests report 8640 and 54 checks respectively.

## 4. R6 A/B/C preparation

The existing R6 runtime package and pins are preserved:

- package: `out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst`
- SHA-256: `d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04`
- manifest commit: `828a16cab6d3831b96837a9757397ccc9fe48007`
- xnuhost: `ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4`
- owner: `eed7b40dbc875f636cfbcfbcf7fac2ac5905c5b611e57c52b8f49fb9dba93349`
- OneOS: `c9580d98040555d50cc3b805fbf870503b39a79f`

Offline receipt tests: 11/11 PASS; actual `prepare.sh`/`framework-stage.sh`
transaction tests: 7/7 PASS. The OFF and ON payloads differ only in the
candidate selector block:

| Config | Runtime/switch | Selector | Purpose |
|---|---|---|---|
| A | installed control `07c9b949…` / switch `d0a0455b…` / return `34917de6…` | absent | admitted control, unchanged six |
| B | mixed R6 package, OFF switch `73e70872…` | `ONEIOS_GPU_BLOB_PREP=0` | runtime-only OFF |
| C | same mixed R6 package, ON switch `93ba6ae4…` | `ONEIOS_GPU_BLOB_PREP=1` | runtime-only ON |

Reproduce the B/C payloads without touching the package or device:

```sh
python3 scripts/phone/sm8850-r6-candidate-receipt.py \
  --runtime-package out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst \
  --output out/integration/r6-b --selector off --payload
python3 scripts/phone/sm8850-r6-candidate-receipt.py \
  --runtime-package out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst \
  --output out/integration/r6-c --selector on --payload
```

Both B/C retain the installed `oneios-display`, Edge handoff DEX,
`liboneios-display.so`, `thermalctl`, kernel, GPU addon, trustcache and guest.
`refresh-stock-runtime` replaces only `xnuhost` and
`oneios-stock-session`. The canonical launcher still does not forward the
selector; the generated candidate switch sets it explicitly.

The correction scripts in this change are **not** in those payloads: B/C were
generated from the exported installed control switch (`d0a0455b…`), not from
the new source. An install of the corrected scripts requires a new reviewed
payload and is not part of this A/B/C preparation. This is the main remaining
blocker for physically validating the receipt and SF collector.

Common comparison contract for A/B/C: `stock-ui-v1`, `perf-frame`, 180 s,
Edge spill 0, own presence 1, CPU profile default, 60 Hz target, same six
installed display/thermal files, same kernel/addon/trustcache/guest.

## 5. Next operator action

Recovery is not strictly qualified: the historical receipt is incomplete and
the corrected receipt/collector are not installed. Therefore the next safe
physical operation is **read-only readiness**, not a guest session and not a
B/C staging transaction. It must not rearm, stop Framework, stage, or launch.

```powershell
$adb='C:\Users\Pwcca\AppData\Local\Android\Sdk\platform-tools\adb.exe'; $stamp=Get-Date -Format 'yyyyMMddTHHmmssZ'; $log=Join-Path $env:TEMP "oneios-r7-readiness-$stamp.log"; $evidence=Join-Path $env:TEMP "oneios-r7-readiness-$stamp"; New-Item -ItemType Directory -Path $evidence | Out-Null; wsl.exe -d archlinux -- bash -lc "cd /tmp/oneios-upstream-ci.koWaCT/source && exec bash scripts/phone/sm8850-r7-readiness.sh" 2>&1 | Tee-Object -FilePath $log; $rc=$LASTEXITCODE; try { & $adb shell -n -T "su -c 'cat /data/adb/oneios-m3q-framework/return.outcome; cat /data/adb/oneios-m3q-framework/control/state'" 2>&1 | Tee-Object -FilePath (Join-Path $evidence 'installed-state.txt') } catch { $_ | Out-String | Set-Content (Join-Path $evidence 'installed-state.txt') }; Copy-Item -LiteralPath $log -Destination (Join-Path $evidence 'readiness.log') -ErrorAction SilentlyContinue; try { Get-Content -Raw $log | Set-Clipboard } catch {}; Write-Host "READINESS_LOG=$log"; Write-Host "READINESS_EVIDENCE=$evidence"; Write-Host "READINESS_EXIT=$rc"
```

This command only reads. It uses Windows native `adb.exe` and does not pipe a
shell script through WSL. It does not qualify recovery; a `READINESS=PASS`
still requires the separately authorized recovery procedure and a valid
current-boot manifest.

B/C staging commands are prepared but **not authorized** until the corrected
scripts have a reviewed payload, recovery is requalified, and the owner approves
the staging/session sequence. Do not reuse the old R6 ON switch as evidence
for the new receipt/collector.

Deployable corrected A/B/C payloads, exact hashes and the next recovery transaction are in
`docs/perf/sm8850-corrected-payloads-20261205.md`.

## 6. Corrected source hashes

- `app/switcher/assets/oneios_switch.sh`: `cc637fb407eee175edb3190ac77752f7e370c0bfefb8c62f6e150c6dbb2d6d77`
- `app/switcher/assets/oneios_return.sh`: `b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22`
- `app/tests/test_sm8850_thermal_controller.c`: `6f54579e94f1168b299b15c967d5f076fcd0e78258fab7995c7e9e6eb87264c3`
- `scripts/phone/sm8850-sf-present.py`: `24597e6418ba0441187dac21c1655e318ea611636d83cc75988c6bfe69899043`
- `scripts/phone/sm8850-thermal-replay.py`: `ddad0471469a8d4f0080a4c6e39a488778cef59b871904d7b4f31ef4767cbb76`
- `scripts/phone/test-sm8850-return-receipt.py`: `e2793aa1bd8c71970589d36793b38280cdf9ae0dc62a600ecf7cec2e3b5aa4a9`
- `scripts/phone/test-sm8850-sf-present.py`: `c92ee3245c28ecff443b753e6d1b5cea68829e155fcab61e1ff9e2f462bc279c`
- `scripts/phone/test-sm8850-thermal-replay.py`: `fbab85afed1c6c8e3b26a473c3b5e57212340fdcf4c1f741f6a8fae8ccd4addd`

These are the source hashes, not the installed control switch/return pins
(`d0a0455b…` / `34917de6…`). Replacing the installed pins requires a new
reviewed recovery payload.

## 7. Open blockers

- Corrected switch/return are not installed; the Control A receipt remains a
  valid historical artifact and must not be rewritten.
- `framework.elapsed` historical absence is explained and fixed in source, not
  physically exercised.
- SF collector needs a session with SurfaceFlinger and the exact layer present;
  no phone execution here.
- Thermal replay is source/evidence analysis; it does not prove concurrent XNU
  correctness or authorize a policy change.
- B/C physical runs remain blocked by recovery requalification and a reviewed
  corrected payload; C remains blocked even after staging until B and recovery
  are accepted.
- No 60 FPS claim is made: post cadence and latency rows are not unique
  presented FPS.

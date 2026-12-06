# SM8850 / Galaxy S26 Ultra: the upstream-first integration

Status 2026-12-06. The Galaxy S26 Ultra port runs **upstream OneiOS as the source of truth**. The fork's SM8850
performance runtime (its custom CPU quota controller, independent thermal guard, AHardwareBuffer presentation path
and root-only Framework-takeover scripts) is not in the execution path. This page records the pins, what upstream
already implements for this phone, the one fork-specific configuration that remains, and the hardware behaviours
that are still unqualified.

The phone's facts stay in [s26.md](s26.md) and the app's side in the OneOS fork's `docs/oneios.md`. This page is the
integration record, not a new device claim.

## 1. Pins

| Part | Revision | Source |
|---|---|---|
| OneiOS | `edd62b739d3477ccf6fa81e2971caf85661987e8` (2026-12-04, `upstream/main` then) | branch `integration/sm8850-upstream` |
| OneOS (the app) | `eccc7c93b310a25063d726cb7455b3d467e756ea` (upstream `oneios`; the OneiOS commit's own app pin) | branch `integration/sm8850-upstream`, this repo's `app` submodule |
| Guest image | iOS 27.0.1 **24A446**, iPhone18,2, `profiles/ios-27.0.1-iPhone18,2.toml` | the set already qualified on the phone; `oneios-tool build image` reproduces it from that profile |
| Hosted kernel, upstream reference | `kernel-xnu-12377.121.6-ios-27.0.1-24A446-f0de0d88fa28`, sha256 `6038b0d0b9a0eca7076510c1b85422503e3a111578d89a4134052b3a15bb34de` | `kernel/release-kernel.txt`; the build made here is in section 6 |
| GPU host side | virglrenderer `7e17c8e814e963912fc1e4e737137a31b5efa027`, NativeAdreno `627836d507ef08037fff2f9b12e9274ba7b2a4f3`, NativeMetal `b0d6a07a3da3e23486593aff235904177e94a3ff` | `scripts/setup/get-references.sh` |
| Metal translator | metal2vulkan `624bab3918de5b978e1101517abca2b4fa426565`, mesa-droidvm `cecc0e96d7193c72356a31abb0cc589e4fc0415e` | same |
| Guest display | NativeMobileDisplay `ed08bd437b93772d4c41d74633af12446918f18a` | same |
| XNU source | UniXNU-droidvm `f9121cdc629d64cbd148980cdeef1f069c7f0068` (`wip/hackintosh`) | `kernel/pins.sh` |

The session contract is ABI 1 (`runtime/xnuhost/src/config.rs` rejects any other value); a runtime package carries
the same number (`runtime/package/test.sh`). The app's switch refuses a runtime or image set whose ABI/format does
not agree with it (`oneios_switch.sh` `stage_checks`, `check_list`).

## 2. Why `edd62b73` and not the newest upstream

The documented S24 Ultra December 4 runtime (docs/gpu.md, "S24 Ultra frame pacing during the 24B156 upgrade") was
identification `1e33e8fa99ff` **dirty**. `edd62b73` is the reproducible tip of that day: its history is `1e33e8fa`
plus the two commits that made the dirty tree's behaviour, and it pins OneOS `eccc7c93` itself.

| Commit | What it fixed in the documented build |
|---|---|
| `f050f883` "cpu-ui-hold-ms keeps interactive cores warm between beats; frame-gap-probe attributes the 50 ms gap" | the two settings themselves |
| `edd62b73` "Apply session CPU hold and account for frame gaps" | the merge of `cpu-ui-hold-ms` and `frame-gap-probe` into `GIVEN_KEYS`; the dirty build parsed them but the session file's values were dropped |

The revision carries the December 4 24B156 migration and the S24 Ultra frame-pacing evidence (`9d5564b8`,
`c57018b2`, `ec2a3d2c`, `854a4252`, `6c645a3a`). It deliberately does **not** carry what came after:

- `e158f744` thermal clock step, `ab2fb123` keystore KeyMint, `ca16b245` device identity, `23fdb122` cellular,
  `189548cc` sapd — unrelated to this port, and not in the documented session;
- `a172c308` (PR #124, 2026-12-06) the codebase perf audit. It has no phone evidence, and it fails the branch's own
  `runtime/host-tests.sh` lint lane: two `xh-core` unsafe blocks/impls have no safety comment (`core/src/fd.rs:314`,
  `core/src/mmio.rs:84`), so `cargo clippy --target aarch64-linux-android -D warnings` fails. That is a source-level
  regression in the newest tree, not a reason to adapt the port; the December 4 commit's only lint defect is two
  over-long lines in `imageset.rs`, which this branch formats (`4d595bb4`).

So the dirty build's behaviour is reproducible from `edd62b73` without a working tree, and the qualification
transaction's first boot is the first test of exactly that tree on this phone.

## 3. What upstream already implements for SM8850

The S26 Ultra is not a fork. Upstream has:

| Area | Upstream implementation |
|---|---|
| Host identity | `galaxy-s26-ultra` row in `runtime/bridges/hw/host_device.rs` (`SM-S948*`, `m3q`, `SM8850`, `canoe`; `takeover: true`; `ONEIOS_BRIGHT_MAX=2300`, `ONEIOS_AUDIO_PROBE_PREFILL=1`) and the same table in `tools/oneios-tool` (checked against the bridges' by a test) |
| CPU | the Oryon rule: 2 E (cpu4-5, lent) + 6 P vCPUs; work-scoped uclamp (`uclamp-rule=work`), per-vCPU threads |
| Thermal | the thermal bridge's Samsung/treble backends; the `cpu-hw-trip-*` pseudo zones are excluded (`thermal` since port-sm8850); case/battery/SoC levels; `thermal-cap-dwell-ms`, `thermal-cap-uclamp-max` |
| Display, guest | `NativeMobileDisplay` on the collection's `IOMobileFramebufferLegacy`: the panel's native mode, the vsync tick at the panel rate, `sheng-vsync`, `sheng-vsync-grid`, the `display-ack=send` answer |
| Display, host | `DisplayBackend::Drm` (`xh-drm-copy` KMS path) for the takeover; the display helper's shm/`display-present=ahb` path is the fallback for a session without DRM |
| GPU | the whole coherent stack: xnuhost's virtio-gpu 3D, drm2kgsl on KGSL, NativeAdreno/NativeMetal, metal2vulkan, Turnip (Mesa's `a8xx_gen2`, which knows the Adreno 829/840/X2), ASTC, fences, the shader/pipeline caches, BO cache and memory pressure |
| Session | boot_id-bound baseline and stale-session refusal, root-only staged artifacts, the watcher, the bounded `ONEIOS_RETURN_MAX` (600 s), the return's Gate A/B checks and its reboot failsafe, SELinux Enforcing check, the takeover's CPU cap and restore |

The OneOS side is upstream's `oneios` branch: the S26 Ultra profile `s-ultra-8850` is offered, the app warns with
what is known and never refuses it (the owner's rule), `oneios_switch.sh` takes `session-mode=takeover` when the
host row says `takeover=yes`, and `display=drm` in the image's `xnuhost.conf` makes the switch skip the display
helper because xnuhost is DRM master.

## 4. The SM8850-only differences that remain

1. **The qualification session configuration** (not a runtime change): `session-mode=takeover`, `display=drm`,
   `hz=60`, and the return's fixed bound. `hz=60` is the guest's cadence; the panel is command-mode LTPO and its
   DRM mode list on this phone is 1440x3120 / 1080x2340 / 720x1560, all 120 Hz, so 60 is presented as every other
   beat and the DDIC's LFD still idles below it. The regression test
   `config::tests::sm8850_qualification_session_is_drm_at_60_hz` pins the effective values (host row, takeover,
   `DisplayBackend::Drm`, `hz=60`, and the refusal of `rgba16f` on the KMS path).
2. **No S26-only thermal threshold override.** Upstream's S25 Ultra row sets `ONEIOS_THERMAL_SOC_TRIPS=1` and
   `ONEIOS_THERMAL_SOC_SAMPLES=3`; this port does **not** copy it to the S26 Ultra. The fork's own record
   (`docs/SM8850_THERMAL_GUARD.md`, `docs/SM8850_WATCHDOG_ACCEPTANCE.md`) says the sensor thresholds, units and
   trip semantics on `S948BXXS4BZIG` are not qualified, and the S26 Ultra's `cpu-hw-trip-*` zones read a constant
   105000. Copying the S24/S25 rule would be an unverified threshold change; the case-driven levels stay upstream's.
3. **Watchdog hand-off and in-place return are unqualified on this firmware.** The recorded evidence: a stable
   `system_server` holds `/dev/watchdog` (10:130), the numbered node is `/dev/watchdog0` (242:0), `identity`/`state`/
   `timeout` are unreadable, and a magic close after the framework stop returned `EBUSY`. Upstream's feeder handles
   this by writing its magic close to `/dev/watchdog` and to the nodes `system_server` had open
   (`softdog_nodes`), retrying every 2 s; whether that wins the race on SM8850 is exactly what the bounded
   qualification run checks. Until it does, the return's failsafe (a restart into One UI) is the documented way
   back, and the transaction stops on the first failed gate rather than extending the session.
4. **No AHardwareBuffer presentation as the primary path.** `display-present=ahb` remains available as the
   fallback it is in upstream (the display helper's three write-only buffers); the DRM/KMS backend is what the
   qualification session selects.
5. **The qualification session's independent safety, in the app scripts only.** A positive
   `config/session.max=180` makes `oneios_switch.sh` arm a deadline from kernel uptime before the framework stops,
   bind it to the boot id and session token, and have `--watch` return when it expires — whether or not a PC, adb or
   the guest is healthy. The switch also starts `--thermal-guard`, a separate root process outside xnuhost's
   namespace and cgroup. It records the relevant zone identities once, then publishes a heartbeat bound to the
   boot, session token, guard pid and process start time every second. The watcher fails closed on a missing,
   stale, foreign or non-OK heartbeat, a changed sensor set, or a threshold crossing (prior envelope 90/95/95 °C
   junction, 48/50/70 °C battery/LRP/AP). The guard writes no clock, trip, governor or SELinux state and never
   changes the deadline. The receipt (`control/deadline.receipt`) is written before the return starts and completed
   with `inplace` or `failsafe`; `qualify.ps1` validates every field against the pre-session boot and session token.
   An ordinary session without `session.max` keeps upstream's behaviour (no cap, no guard).
   The prior envelope is the fork's last physically qualified one; this is not a new SM8850 calibration, and
   changing it needs separate operator approval.
6. **Migration from the installed AHB1 stage.** `migrate-ahb1.sh` inventories
   `/data/adb/oneios-m3q-framework` read-only, using the actual image-relative `image.sha256`/`image.ids` (24
   files on this firmware), copies every image file and the Data privately (not hard links, so no later
   kernel/add-on write can reach AHB1), preserves `data.consumed` byte for byte, regenerates `image.ids` from the
   copied inodes, verifies every relative hash and the Data copy, and atomically renames the previous
   `/data/local/tmp/oneios` aside. `rollback` restores that previous stage and keeps the migrated one under
   `…failed.<token>`; `-RollbackOnly` requires one matching journal or an explicit `-MigrationToken`. AHB1 and its
   Data are never modified, and a copied consumed Data volume is recorded as consumed, never rearmed or treated as
   fresh.
7. **Bundle metadata and kernel input.** The runtime package's exact
   `oneios-runtime-<version>-arm64.runtime.json` is resolved from `MANIFEST.sha256`; no `runtime.json` alias or
   fixed entry count is used. The bundle carries the decoded 24A446 kernelcache whose SHA-256
   (`349c4692…`) is the input recorded by `kernel.kc.build.json`; the transaction admits it only through upstream
   `oneios_root.sh kbinput`, which checks size and hash again, and `finish kernel` still runs `kc_check_inputs()`.
8. **Measurement-only KMS instrumentation.** `runtime/xnuhost/src/display.rs` counts queued, committed and
   driver-confirmed completions (a signalled fence or `DRM_EVENT_FLIP_COMPLETE`), plus replaced frames, stale and
   duplicate events, and failed fence poll errors. A fence error/hangup frees the buffer but is never a completion.
   It reports the actual window duration and completion p50/p95/p99. `qualify.ps1` takes a pre-window log snapshot,
   measures only lines after the marked interactive interval start, and computes sustained FPS only from confirmed
   completions; queued/committed cadences are separate facts, and `measure.json` records the boot id, pre-session
   boot match, session token, interval boundaries and UTC sample time. This changes telemetry, not presentation
   behaviour.
9. **Windows ADB transport.** The WSL oneios-tool runs `bin/adb-transport.sh`; a root-script stdin call is
   converted to a pushed, hash-checked, root-owned 0500 script and executed in a separate root call, while every
   other adb invocation is forwarded to native Windows adb unchanged. This preserves upstream command semantics and
   avoids root stdin pipes across the WSL/Windows boundary.

## 5. Validation

Local, before any phone access:

```sh
cargo test --manifest-path runtime/Cargo.toml -p xnuhost sm8850_qualification_session_is_drm_at_60_hz
cargo test --manifest-path runtime/Cargo.toml -p xnuhost config::tests::session_mode
cargo test --manifest-path runtime/Cargo.toml -p xnuhost config::tests::host_device
cargo test --manifest-path runtime/Cargo.toml -p xnuhost --lib display::tests::
sh deploy/sm8850-upstream/tests/deadline-test.sh
sh deploy/sm8850-upstream/tests/thermal-guard-test.sh
sh deploy/sm8850-upstream/tests/thermal-heartbeat-test.sh
sh deploy/sm8850-upstream/tests/watcher-recovery-test.sh
sh deploy/sm8850-upstream/tests/adb-transport-test.sh
sh deploy/sm8850-upstream/tests/migration-test.sh
pwsh -File deploy/sm8850-upstream/qualify.ps1 -SelfTest
pwsh -File deploy/sm8850-upstream/tests/bundle-fixture-test.ps1
cargo test --manifest-path runtime/Cargo.toml -p oneios-phone host
runtime/host-tests.sh            # the full local CI, when the machine has the NDK and the references
kernel/tests/host.sh             # the hosted kernel's patch series, build record and generators
```

Results on the WSL Arch machine, 2026-12-07 (WSL2 6.18, rustc 1.98.0, NDK 28.2.13676358):

| Check | Result |
|---|---|
| targeted config/host tests (above) | 3 + 4 passed |
| KMS completion regressions | `queued_frames_do_not_become_completed_frames` and `failed_fence_is_not_a_completed_frame` passed (26 display tests) |
| deadline regression | absolute expiry after readiness, late watcher, stale boot/token, missing deadline, receipt: pass |
| thermal guard regression | normal bound heartbeat, 91 C emergency, lost battery sensor, foreign boot: pass |
| thermal heartbeat regression | stale, foreign-token and missing heartbeat request the return; a valid heartbeat does not: pass |
| watcher/return regression | expired ready guest + failed in-place return → reboot failsafe + `deadline-75` receipt: pass |
| migration regression | actual image-relative lists, private image/Data copies, consumed receipt, regenerated ids, verify, rollback, incomplete-publish restore, 24B156 refusal: pass |
| ADB transport regression | stdin root script admitted/executed with stdout/stderr/status; changed script refused; ordinary calls forwarded: pass |
| bundle contract regression | 23-entry layout refused without kernelcache; manifest-admitted `oneios-runtime-*.runtime.json` + receipt-bound kernelcache accepted (25 entries): pass |
| `runtime/host-tests.sh` | workspace pass; lint pass; lint-android pass; port pass; net-script pass; links pass; package pass (39/39); boot skipped (QEMU=0); metal-amd skipped (opt-in) |
| `kernel/tests/host.sh` | 22/22 (unchanged tree) |
| host Metal build (`METAL_RUNTIME=rt`) | bundle and add-on built, 4K-signed, CDHashes `f4ab854f…`/`0899c39a…` |
| hosted kernel build + prelink | 205 patches, source corecrypto only; audit 0 failures, stubs 666 good / 0 bad |
| PowerShell transaction `-SelfTest` | interval selection, failed fences, receipt validation, WSL paths, exit codes and timeouts pass |

GitHub Actions is the remote check; it is not used for the local loop. Nothing here ran on a phone.

## 6. Artifacts built for this branch (2026-12-06, WSL Arch)

| Artifact | Path | Identity |
|---|---|---|
| Runtime package | `out/release/oneios-runtime-0.0.0-sm8850-arm64.tar.zst` | 23,458,741 bytes, sha256 `0ef6684858977458baacfe7248f3ec5550be96e5f91293dabecff0bde3d3ffec` |
| Runtime manifest | `oneios-runtime-0.0.0-sm8850-arm64.runtime.json` | built from `21eb973e1314d907d20072c88ced96fb96ba5e30`; kernel `xnu-12377.121.6-ios-27.0.1-24A446-c0c0483bfed1`, Metal `iPhone18,2 24A446`, image formats `[1]`, session ABI `1` |
| Hosted kernel (Mach-O) | `out/kernel/current/xnu.macho` | 24,994,200 bytes, sha256 `6bf358852d3ac1f31527e98d9a05352e7421af81217cb7adb232a7a1fdacce6c`; 205 patches, source corecrypto only |
| Prelinked collection | `out/kernel/24A446-24A446/kernel.kc` | 96,583,680 bytes, sha256 `5607483b8358b4435419f1c5cd48694d429aca6f06132499c8f521c122969376`; audit 0 failures, stubs 666 good / 0 bad |
| Metal add-on (rt) | `out/metal-rt/NativeAdrenoMetal.gpuaddon` | 9,734,936 bytes, sha256 `8fb48ee6bb630f364e227f7413e49ba517c583d196149dddd3c4b4aa918786b8`; CDHashes `f4ab854faf872bc8436e704dddd6eea3e9c37052` (NativeAdrenoMetal), `0899c39a01047f9612365c02d0e493d944fbd93c` (libvulkan_freedreno.dylib) |
| Kernelcache input | `out/kernel-inputs/24A446/kernelcache.macho` | 78,135,296 bytes, sha256 `349c4692a6a85df0d396681f28d2d48dc04b95c6d60df0f94d84501e3d0c57e3`; exact `inputs.kernelcache.sha256` of `kernel.kc.build.json` |
| Qualification bundle | `out/sm8850-qual/bundle/` | `MANIFEST.sha256` sha256 `ce00dccbfeb3f016b496b1ea8e86f9cf39588aa67af92760cd79b99dc14f4851` (26 files: runtime, kernel, kernelcache, kb inputs, migration helper, adapter, scripts, tool, docs; transaction `6f14f672`, migration `fae6fde9`, adapter `e35f4237`, runtime `21eb973e`) |

Commands: `runtime/host-tests.sh` (local CI), `oneios-tool build kernel --profile 24A446 --out 24A446 --crypto
original`, `METAL_RUNTIME=rt userland/metal/build.sh all`, `deploy/sm8850-upstream/build-bundle.sh 0.0.0-sm8850`.
The package carries `kernel/xnu.macho`, `kernel/gpuaddon` and the built `oneios-tool`; the bundle adds the prelinked
`kernel.kc`, the prelink inputs, the migration helper and the upstream app scripts. The built bundle is preserved
outside the worktree at `/home/pwcca/projects/OneiOS/out/sm8850-upstream-qual-21eb973e/` (bundle plus its
`SHA256SUMS`; the runtime tar there is `0ef66848…`, the kernelcache `349c4692…`, the kernel `5607483b…`, the
add-on `8fb48ee6…`).

Remote verification: [pull request 11](https://github.com/YMGPwcca/OneiOS/pull/11) targets
`integration/baseline-dec4` (the pinned December 4 tree) so the branch is mergeable and reviewable. GitHub Actions
dispatched **no run** for the PR (opened, reopened and synchronize all checked), and a throwaway PR into the
repository's default branch produced none either; the last run on the repository is 2026-11-19, although the
repository reports Actions enabled. This is the fork's Actions execution state, not the branch's tree; the local CI
above is the current evidence, and the remote run is expected when Actions executes on this repository again.

## 7. Rollback and preservation
The branch is additive: `perf/sm8850-stable60` (`fed98c2d`), `r7/candidate-readiness` (`cd1d9c89`), the AHB1
installation and the AHB2 package are untouched. The phone's qualified image set and its Data backup are preserved
by the transaction: it stages the runtime beside the existing image, refuses on an ABI/format disagreement, and
returns (or reboots) before it changes the image or the Data volume. The app's kernel update keeps the previous
`kernel-build/<build-id>/` and writes a receipt; the image switch is the only step that writes the guest's Data.

Review: YMGPwcca/OneiOS pull request 11 (base integration/baseline-dec4, the pinned December 4 tree).

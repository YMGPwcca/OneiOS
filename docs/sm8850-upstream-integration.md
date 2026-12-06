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
| OneiOS | `a172c3081ff33b58392313561361d8b65831b4d4` (2026-12-06, `upstream/main`) | branch `integration/sm8850-upstream` |
| OneOS (the app) | `eccc7c93b310a25063d726cb7455b3d467e756ea` (upstream `oneios`) | branch `integration/sm8850-upstream`, this repo's `app` submodule |
| Guest image | iOS 27.0.1 **24A446**, iPhone18,2, `profiles/ios-27.0.1-iPhone18,2.toml` | the set already qualified on the phone; `oneios-tool build image` reproduces it from that profile |
| Hosted kernel | `kernel-xnu-12377.121.6-ios-27.0.1-24A446-f0de0d88fa28`, sha256 `6038b0d0b9a0eca7076510c1b85422503e3a111578d89a4134052b3a15bb34de` | `kernel/release-kernel.txt` |
| GPU host side | virglrenderer `7e17c8e814e963912fc1e4e737137a31b5efa027`, NativeAdreno `627836d507ef08037fff2f9b12e9274ba7b2a4f3`, NativeMetal `b0d6a07a3da3e23486593aff235904177e94a3ff` | `scripts/setup/get-references.sh` |
| Metal translator | metal2vulkan `624bab3918de5b978e1101517abca2b4fa426565`, mesa-droidvm `cecc0e96d7193c72356a31abb0cc589e4fc0415e` | same |
| Guest display | NativeMobileDisplay `ed08bd437b93772d4c41d74633af12446918f18a` | same |
| XNU source | UniXNU-droidvm `f9121cdc629d64cbd148980cdeef1f069c7f0068` (`wip/hackintosh`) | `kernel/pins.sh` |

The session contract is ABI 1 (`runtime/xnuhost/src/config.rs` rejects any other value); a runtime package carries
the same number (`runtime/package/test.sh`). The app's switch refuses a runtime or image set whose ABI/format does
not agree with it (`oneios_switch.sh` `stage_checks`, `check_list`).

## 2. Why `a172c308`

The documented S24 Ultra December 4 runtime (docs/gpu.md, "S24 Ultra frame pacing during the 24B156 upgrade") was
identification `1e33e8fa99ff` **dirty**. `1e33e8fa` is an ancestor of `a172c308`, and the two commits that made the
behaviour the dirty tree carried are ancestors too:

| Commit | What it fixed in the documented build |
|---|---|
| `edd62b73` "Apply session CPU hold and account for frame gaps" | the merge of `cpu-ui-hold-ms` and `frame-gap-probe` into `GIVEN_KEYS`; the dirty build parsed them but the session file's values were dropped |
| `f050f883` "cpu-ui-hold-ms keeps interactive cores warm between beats; frame-gap-probe attributes the 50 ms gap" | the two settings themselves |

So the dirty build's behaviour is reproducible from `a172c308` without carrying a working tree. The revision also
contains the December 4 24B156 migration and the S24 Ultra frame-pacing evidence (`9d5564b8`, `c57018b2`,
`ec2a3d2c`, `854a4252`, `6c645a3a`). What it has *after* December 4 is upstream's own work, not the fork's:

- `e158f744` thermal: the opt-in clock step instead of crowding eight vCPUs onto `0x63`;
- `ab2fb123` keystore KeyMint, `ca16b245` device identity, `23fdb122` cellular — unrelated to this port;
- `a172c308` (PR #124) the codebase perf audit: lock-free MMIO/verify, GICv3 wake outside the lock, zero-copy
  display/net/audio/video/SVM paths.

The last one has no phone evidence of its own. It is kept because it is upstream's coherent tree, not a fork layer;
the qualification transaction's first boot is its first check on this phone.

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

## 5. Validation

Local, before any phone access:

```sh
cargo test --manifest-path runtime/Cargo.toml -p xnuhost sm8850_qualification_session_is_drm_at_60_hz
cargo test --manifest-path runtime/Cargo.toml -p xnuhost config::tests::session_mode
cargo test --manifest-path runtime/Cargo.toml -p xnuhost config::tests::host_device
cargo test --manifest-path runtime/Cargo.toml -p oneios-phone host
runtime/host-tests.sh            # the full local CI, when the machine has the NDK and the references
```

The build and deployment artifacts, and their hashes, are in the qualification bundle directory recorded with the
release of this branch. GitHub Actions is the remote check; it is not used for the local loop.

## 6. Artifacts built for this branch (2026-12-06, WSL Arch)

| Artifact | Path | Identity |
|---|---|---|
| Runtime package | `out/release/oneios-runtime-0.0.0-sm8850-arm64.tar.zst` | 23,576,687 bytes, sha256 `a121cc5138ab7d6649711dfe6d4de07903ae13bc34c81d671fea322b43f4ba7f` |
| Runtime manifest | `...runtime.json` | kernel `xnu-12377.121.6-ios-27.0.1-24A446-42cce04c9a2d`, Metal `iPhone18,2 24A446`, image formats `[1]`, session ABI `1` |
| Hosted kernel (Mach-O) | `out/kernel/current/xnu.macho` | sha256 `16e8fcdd09ec075f6d5380092d765e0025c58c3ac4712b90dc728fcfd94f0f4c` |
| Prelinked collection | `out/kernel/24A446-24A446/kernel.kc` | 96,583,680 bytes, sha256 `a91f2e2947d7dc67a36220316c0cd000a65db01a095e52c728f8509e224e1971`; audit 0 failures, stubs 666 good / 0 bad |
| Metal add-on (rt) | `out/metal-rt/NativeAdrenoMetal.gpuaddon` | 9,735,272 bytes, sha256 `5bbedae46108e1e70fa79d1cdd4bd84b7651f6fef219c405af0cf6fef960779f`; CDHashes `857a72de97b835cc39601300a3e1249192147841` (NativeAdrenoMetal), `a37221286794321fd9ae5b048b9f97a90dfa1721` (libvulkan_freedreno.dylib) |
| Qualification bundle | `out/sm8850-qual/bundle/` | `MANIFEST.sha256` sha256 `77292ee5b49c70d3c464b18a16288ba6a4682f1d302bc06936648ae36030157e` |

Commands: `runtime/host-tests.sh` (local CI), `oneios-tool build kernel --profile 24A446 --out 24A446 --crypto
original`, `METAL_RUNTIME=rt userland/metal/build.sh all`, `deploy/sm8850-upstream/build-bundle.sh 0.0.0-sm8850`.
The package carries `kernel/xnu.macho`, `kernel/gpuaddon` and the built `oneios-tool`; the bundle adds the prelinked
`kernel.kc` and the upstream app scripts.

## 7. Rollback and preservation
The branch is additive: `perf/sm8850-stable60` (`fed98c2d`), `r7/candidate-readiness` (`cd1d9c89`), the AHB1
installation and the AHB2 package are untouched. The phone's qualified image set and its Data backup are preserved
by the transaction: it stages the runtime beside the existing image, refuses on an ABI/format disagreement, and
returns (or reboots) before it changes the image or the Data volume. The app's kernel update keeps the previous
`kernel-build/<build-id>/` and writes a receipt; the image switch is the only step that writes the guest's Data.

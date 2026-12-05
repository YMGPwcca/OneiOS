# SM8850 stable-60 candidate: host-side status (2026-12-05)

Branch `perf/sm8850-stable60`, based on published R3 `2c5de7e9`.

## Source corrections

- **Overlay staging:** `userland/metal/build.sh` no longer assumes two overlays.
  `rt-overlay/stage.sh` validates the manifest's names, digests, uniqueness and
  the directory's exact patch set, stages exactly those files, and requires the
  fetched source otherwise pristine. `test_driver_profile.py` exercises the real
  script with four overlays, an unmanifested patch and a missing digest (10/10).
- **Runtime identity:** the complete applied stack is 25 patches (21 upstream +
  0031–0034); recomputing `sha256(PIN + patches/*.patch)` gives
  `464b068ce19d98dfeeb7638f4fa30690`, matching `overlays.sha256`. The build
  asserts the fetched `.oneios-rt-id` after applying the stack.
- **Kernel 0090:** optional env insertion reserves the mandatory `envv[]` NULL
  slot and the exact tail alignment padding; any addition failure rolls back
  string/pointer/envc accounting. Default remains off. The hosted kernel build
  contains the new 0090 strings.

## GPU preparation/commit split (host-side)

Implemented `blob_prepare`, `blob_prep_discard` and `create_blob_prepared`.
Only udmabuf creation runs before `xh_gpu_lane`; renderer import/bind/publication
remain under the gate. `create_blob` stays as the fallback, and a failed
preparation falls back to it. Generation, resource/context IDs, FD ownership,
response publication and drain accounting stay in the serialized commit.

Host capability test:
`GPU_FAST_BEFORE_SLOW=ATTAINED fast_before_slow=ATTAINED`, with a
`NOT_ATTAINED_NEGATIVE_CONTROL` run through the old path. The host suite also
checks dependent commands, failure/cleanup, close/drain with preparation in
flight, and the existing reset/ID/fence paths, plus the final reset-during-preparation and
refused-command discard regressions: **26,748 checks, 0 failed**, under
ASan/UBSan.

Telemetry now reports preparation count/mean/max and prepared-commit
count/mean/max separately from the fallback blob line for later physical
measurement.

## Real artifacts built

| Artifact | Status | Identity |
|---|---|---|
| Hosted XNU kernel | PASS | `out/kernel/current-hosted-port/xnu.macho`, 24,852,512 bytes, SHA-256 `56a5aca1a54b65c8d95c22e8559171b24a08ccc94c324c8a2db18e328904eee2`; arm64e Mach-O |
| Native C runtime package (pre-R6, superseded) | PASS | `out/release/oneios-runtime-0.0.0-upstreamport-arm64.tar.zst`, 5,885,430 bytes, SHA-256 `adc3f9bcf851c0060a4f43e73485d5f67265770990ce3f9bc93444ae61b548eb`; `runtime.json` commit `cc5daed388dbd0c191a766f37e6b5a5e5e93510d`, dirty false, 22 files; historical comparator only |
| Native C runtime package (final R6) | PASS | `out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst`, 5,887,974 bytes, SHA-256 `d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04`; `runtime.json` commit `828a16cab6d3831b96837a9757397ccc9fe48007`, dirty false, 22 files, session ABI 1; `bin/xnuhost` `ce4ba387…`; CI 13/13 package tests, ELF 8/8 |
| Android host tool | PASS | `out/release/oneios-tool-0.0.0-r5-android-arm64`, 14,803,816 bytes, SHA-256 `66c3ceeaa2dbcae8009160aabdf5d41a057211b430e1b646d8010b33482c0c63` |
| sm8850-rt Metal plug-in / Turnip dylib | **LOCAL BUILD PASS, ADMISSION PENDING** | `NativeAdrenoMetal` 14,895,152 B SHA-256 `51cc41344c22226108a0c4925397c292f684eb3a898ff802bddf0a9b28d6e24a` CDHash `3fbc0b31824e9f1dd6e9b5f33a3893cf66d344fe`; `libvulkan_freedreno.dylib` 16,738,224 B SHA-256 `da74a4659f789a76887f974bcdb717b030640f2bc7acb8aa06896218dd57496f` CDHash `48aa58c45ccbc95ddf79d102fb9e8cc05adda6f4`; iPhone18,2 24A446, SDK 27.1, minos 27.0 |
| GPU addon / verified driver manifest | **LOCAL BUILD PASS, ADMISSION PENDING** | `NativeAdrenoMetal.gpuaddon` 9,759,848 B SHA-256 `1aef5b5fbca6847f7fc104ab579874289f8ad32f7333756c32f4849e52ff38ec`; build JSON `e17b2a2c66880a4123a8edf94ffd8dff36ef5451705a484c5e9bd47af117ecfa`; `oneios-driver.json` runtime id `464b068ce19d98dfeeb7638f4fa30690`; provider admission and physical run remain pending |
| Prelinked kernel collection | **PRESENT, NOT LOADABLE** | `out/kernel-prelink-r6/kernel.kc` 96,567,296 B SHA-256 `4706f4acf3b8a1ea521455aa754824b7b0a1994cf065c3e59b4b304d55f0ab50`; `loadable: false`, `mapping_complete: false`, nine missing data bindings; not a boot-ready collection |
| OneOS APK | NOT REBUILT | app gitlink unchanged at `c9580d9`; no input change |

## Baseline Metal cache failures

The eight cache-directory/pipeline-blob tests that fail in the bounded Metal
suite fail identically on pristine `89fb420` without any overlay (all eight
were rerun on the pristine binary; 0 passed). They are baseline host/cache
failures, not candidate regressions; exact logs are in the R4 bundle. They do
not block the C runtime candidate but must not be reported as a green suite.

## Physical qualification

See `docs/perf/sm8850-stable60-physical-plan.md`. It is prepared only: no phone,
flash, admission, thermal/CPU policy or tracker mutation has occurred. The
plan now uses the current `oneios-stock-session` / `stock-ui-v1` + `perf-frame`
180 s owner; the retired 600 s gate is not used.

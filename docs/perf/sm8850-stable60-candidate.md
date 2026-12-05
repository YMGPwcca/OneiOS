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
flight, and the existing reset/ID/fence paths: 26,737 checks, 0 failed, under
ASan/UBSan.

Telemetry now reports preparation count/mean/max and prepared-commit
count/mean/max separately from the fallback blob line for later physical
measurement.

## Real artifacts built

| Artifact | Status | Identity |
|---|---|---|
| Hosted XNU kernel | PASS | `out/kernel/current-hosted-port/xnu.macho`, 24,852,512 bytes, SHA-256 `56a5aca1a54b65c8d95c22e8559171b24a08ccc94c324c8a2db18e328904eee2`; arm64e Mach-O |
| Native C runtime package (final clean tree) | PASS | `out/release/oneios-runtime-0.0.0-upstreamport-arm64.tar.zst`, 5,885,430 bytes, SHA-256 `adc3f9bcf851c0060a4f43e73485d5f67265770990ce3f9bc93444ae61b548eb`; `runtime.json` commit `cc5daed388dbd0c191a766f37e6b5a5e5e93510d`, dirty false, 22 files |
| Android host tool | PASS | `out/release/oneios-tool-0.0.0-r5-android-arm64`, 14,803,816 bytes, SHA-256 `66c3ceeaa2dbcae8009160aabdf5d41a057211b430e1b646d8010b33482c0c63` |
| sm8850-rt Metal plug-in / Turnip dylib | **BLOCKED** | no exact iOS 24A446 TBD stubs, no `out/ios27-cache`/`out/image/24A446/systemos.img`, and no ld64 in `out/ios-toolchain`; not substituting the 27.1 SDK |
| GPU addon / verified driver manifest | **BLOCKED** | depends on the plug-in |
| Prelinked kernel collection | **BLOCKED** | `out/kernel-inputs/24A446/kernelcache.macho` and the guest image set are absent; the reviewed `kits/XnuPrelink` is present |
| OneOS APK | NOT REBUILT | app gitlink unchanged at `c9580d9`; no input change |

## Baseline Metal cache failures

The eight cache-directory/pipeline-blob tests that fail in the bounded Metal
suite fail identically on pristine `89fb420` without any overlay (all eight
were rerun on the pristine binary; 0 passed). They are baseline host/cache
failures, not candidate regressions; exact logs are in the R4 bundle. They do
not block the C runtime candidate but must not be reported as a green suite.

## Physical qualification

See `docs/perf/sm8850-stable60-physical-plan.md`. It is prepared only: no phone,
flash, admission, thermal/CPU policy or tracker mutation has occurred.

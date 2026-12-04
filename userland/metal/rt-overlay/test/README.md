# RT overlay verification harness (test-only)

These files are **not** copied into the RT build. `userland/metal/build.sh`
copies only the manifest's `rt-overlay/*.patch` entries into the fetched
runtime's `userland/metal/rt/patches/`. The `test/` directory records how the
RED -> GREEN evidence was produced; it is not an overlay and is not in
`overlays.sha256`.

Pin: metal2vulkan `89fb4207967f7a354d3ae96b9d5f09d3ba852ad4`, upstream RT
`dd4386907925bf261b6e4a768b26428dde49d925`, rt patches 0001-0021.

1. Fetch the pin and apply rt patches 0001-0021 (upstream
   `userland/metal/rt/build.sh source` does this into `$M2V_RT_WORK/src`).
2. Apply the production overlays in name order:
   `0031-schedule-after-vk-queue-submit.patch`,
   `0032-a8unorm-fetch-no-double-swizzle.patch`,
   `0033-tests-scheduled-after-submit.patch`,
   `0034-a8-cache-test.patch`.
   `0033` and `0034` are **fork-local test-only identifiers**, not upstream
   patch numbers; upstream 0033/0034 are different changes.
   The `0000-test-fixture-pipeline-format-slots.patch` here is obsolete for
   this pin: the runtime's test-only `PipelineInner` has no `format_slots`
   field, and applying it breaks the test build. Do not apply it.
3. Build with a CPU Vulkan ICD (Lavapipe) and the validation layer:

```sh
export LD_LIBRARY_PATH=$HOME/vulkan-prefix/usr/lib
export VK_DRIVER_FILES=$HOME/vulkan-prefix/usr/share/vulkan/icd.d/lvp_icd.json
export VK_LAYER_PATH=$HOME/vulkan-prefix/usr/share/vulkan/explicit_layer.d
export RUSTFLAGS="--cfg m2v_cpu_icd"
CARGO_TARGET_DIR=... cargo +nightly-2026-11-03 test -p metal2vulkan-runtime --lib
CARGO_TARGET_DIR=... cargo +nightly-2026-11-03 test -p metal2vulkan --lib upstream_semantics_versions_are_stale
```

`--cfg m2v_gpu` selects non-CPU devices only; Lavapipe is
`PHYSICAL_DEVICE_TYPE_CPU` and needs `--cfg m2v_cpu_icd`. The R4
qualification runs the runtime suite one test per process with a 120-second
per-test timeout; the summary and ignored list are kept with the review
bundle.

`docs/sm8850-upstream-20261204.md` records the results and limitations
(submission-failure injection, a real Adreno render, and phone execution stay
open).

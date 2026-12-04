# RT overlay verification harness (test-only)

These files are **not** copied into the RT build. `userland/metal/build.sh`
copies only `rt-overlay/*.patch` (production overlays 0031 and 0032); the
`test/` directory exists so the RED -> GREEN evidence can be reproduced
against the pinned translator.

Pin: metal2vulkan `89fb4207967f7a354d3ae96b9d5f09d3ba852ad4`, upstream RT
`dd4386907925bf261b6e4a768b26428dde49d925`, rt patches 0001-0021.

1. Fetch the pin and apply rt patches 0001-0021 (upstream
   `userland/metal/rt/build.sh source` does this into `$M2V_RT_WORK/src`).
2. `git apply` `0000-test-fixture-pipeline-format-slots.patch` to every tree.
   It is test-only: `PipelineInner::for_test` (behind
   `#[cfg(all(test, any(m2v_gpu, m2v_cpu_icd)))]`) omits `format_slots` in the
   pinned source, so the on-device test module does not compile without it.
3. Append `command-schedule-tests.rs` to
   `crates/metal2vulkan-runtime/src/tests/command.rs` inside `on_device`, and
   `a8unorm-fetch-test.rs` to `crates/metal2vulkan/src/pipeline/compile/tests.rs`.
4. RED tree: apply only the test hunk of 0031
   (`crates/metal2vulkan-runtime/src/tests/command.rs`); GREEN tree: apply the
   full 0031 and 0032. Both trees get steps 2-3 identically.
5. Build/run with a CPU Vulkan ICD (Lavapipe) and the validation layer:

```sh
export LD_LIBRARY_PATH=$HOME/vulkan-prefix/usr/lib
export VK_DRIVER_FILES=$HOME/vulkan-prefix/usr/share/vulkan/icd.d/lvp_icd.json
export VK_LAYER_PATH=$HOME/vulkan-prefix/usr/share/vulkan/explicit_layer.d
export RUSTFLAGS="--cfg m2v_cpu_icd"
CARGO_TARGET_DIR=... cargo +nightly-2026-11-03 test -p metal2vulkan-runtime --lib \
  every_device_ -- --nocapture --test-threads=1
M2V_DUMP_SPIRV=/tmp/a8spv CARGO_TARGET_DIR=... cargo +nightly-2026-11-03 test \
  -p metal2vulkan a8unorm_framebuffer_fetch_is_not_double_swizzled -- --nocapture
```

`--cfg m2v_gpu` selects non-CPU devices only; Lavapipe is
`PHYSICAL_DEVICE_TYPE_CPU` and needs `--cfg m2v_cpu_icd`.

`docs/sm8850-upstream-20261204.md` records the observed results and the
limitations (submission-failure injection and a real Adreno run stay open).

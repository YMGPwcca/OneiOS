# SM8850 upstream port ledger — 2026-12-02

Branch in both repositories: `port/sm8850-upstream-20261202`.

Base OneiOS: `07c9b94932908d254e680149a3fb7f9d85b5e76c` (feat/sm8850-cpu-hotpath).
Base OneOS: `8f94b9ad893a6ee9953130f30f118f56daa8bc29` (feat/sm8850-cpu-hotpath).
Port OneOS gitlink: `2633432d5e57abcc40205f12f95c1c201fb87cd5`.

This is source work only. No build, host test, GitHub Actions run, deployment, live experiment or 60 FPS qualification was performed. The operator runs CI locally in WSL. Keep the stock-session admission rules, Prime-first configuration, adaptive thermal targets and quiesce/recovery gates; do not use the branch as proof of a safe live candidate. The new Metal source pin invalidates any qualification based on the old exact bundle hashes.

## Scope ledger

"Source" means implementation committed, not validated. "Partial" means the named implementation is committed but the rest is still open. "Inherited" means code already exists or is in the pinned dependency, not an independently qualified port.

| ID | Status | Source and disposition |
|---|---|---|
| GPU-01 | Source | 86a935b: A8xx bindless invalidation, interactive and RT candidate sources. Baseline unchanged. |
| GPU-02 | Partial | 0535291: coherent imports, batch unbind and ordered KGSL teardown. Remaining parent Rust-specific fence/DRM shutdown paths need C lifecycle review. |
| GPU-03 | Source | c2ce78a: warm governor retry without changing physical ratio, fake-policy test. |
| OS-01 | Partial | OneOS 1a471f2, 61960d8: returning state and tests; 2633432: fork APK release checks, exact URL and checksum. Runtime/kernel atomic update/config compatibility still open. |
| OS-02 | Partial | OneOS b34e40c USB debounce and 27ad6a1 exit/fatal parser. Parent mount layout fallback and producer exit records not ported. |
| DISP-01 | Source | c64d733, 3755eca: opt-in triple AHB with per-slot damage, 8-bit path only. |
| DISP-02 | Source | c64d733, 3755eca: completion IDs, release fences, fail-closed ambiguity, wait for in-flight completion before park. |
| DISP-03 | Partial | AHB asynchronous transactions; raw DRM asynchronous mailbox not ported. Do not change stock display ownership. |
| DISP-04 | Source | a199e3f, 0989979: guest display alignment and in-flight completion sleep guard. |
| CPU-01 | Inherited / partial | Existing 0045, 0080, 0081, 0082, 0084, 0087 cover pmap lock, shared-region protection/fanout, refmod and contiguous fill. Not a claim of exact Rust host shared-region optimization equivalence. |
| CPU-02 | Open | Parent Rust task-trim pressure mechanism does not map directly to C task lifetime. Do not add an unqualified reclaim loop. |
| CPU-03 | Partial | 0813c25 media event wakeups; existing timer_program.h coalesces earlier wake and rearms. Other parent monitoring work needs owner-aware review. |
| METAL-01 | Inherited / partial | RT snapshot dd438690 contains prewarm/cache work from cc997bd and prior RT sources; no independent acceptance or default enablement here. |
| METAL-02 | Source | 86a935b: texture prefetch patch for interactive profile, updated RT snapshot. |
| DISP-05 | Open | AHB still copies XHD shadow; existing buffer_probe/buffer_lease do not implement production zero-copy. |
| MEDIA-01 | Open | 0813c25 improves encoder worker; hardware decoder is not implemented by this change. |
| HAL-01 | Open | Additional motion and HAL work not ported. |
| NET-01 | Partial | 45ddbe4: UDP_L4 GRO segmentation IPv4/IPv6 and tests; AirDrop/AWDL remains open. |
| TOOL-01 | Partial | Fork APK updater in OneOS; Studio not integrated. |
| VM-01 | Open | Native EL1/KVM/Gunyah upstream uses different VMM/bridge ABI; no production port. |
| OS-03 | Open | iOS 27.2.1 (24B156) needs exact hosted ABI/prelink profiles and fresh admission. No kernel/image version switch; other upstream Android changes not bulk merged. |

## Performance checks to prioritize

1. GPU policy host test, renderer patch application, KGSL fake tests and real driver coherence (when independently authorized).
2. AHB flight/damage tests and Android NDK linkage. `ONEIOS_DISPLAY_PRESENT=ahb` is opt-in. XHD1 shadow copy remains; transaction-post statistics are not panel-presented FPS.
3. CPU/VM counters, media worker idle wakeups, UDP GRO checksums.
4. Metal driver-profile tests, exact runtime/translator pins and ordered patch application; record new artifact hashes.
5. OneOS root/model tests, especially returning state, USB and admission. Do not run a live takeover from CI.

Example offline test entry points from the checkout (operator only):

```sh
make -C runtime/display test
runtime/bridges/tests/host.sh
runtime/bridges/encoder/tests/host.sh
(cd userland/metal && python3 -m unittest test_driver_profile)
kernel/tests/host.sh
JOBS=8 ./scripts/ci-local.sh test
(cd app/app-android && ./gradlew :core:model:test :core:root:test)
```

Follow the existing local dependency and NDK setup. Host tests may skip Linux facilities unavailable in WSL (binderfs, udmabuf); do not call a skipped test a pass. No source-level claim of full seven-batch completion.

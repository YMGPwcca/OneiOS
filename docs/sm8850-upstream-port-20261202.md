# SM8850 upstream port ledger — 2026-12-02

Branch in both repositories: `port/sm8850-upstream-20261202`.

Base OneiOS: `07c9b94932908d254e680149a3fb7f9d85b5e76c` (feat/sm8850-cpu-hotpath).
Base OneOS: `8f94b9ad893a6ee9953130f30f118f56daa8bc29` (feat/sm8850-cpu-hotpath).
Port OneOS gitlink: `7ab551c0734b016692a59e60ff4d57102da2c9bb`.
Isolated Rust upstream gitlink: `293a8faf573b379afbdd5b186c56d3b56600b3d6`.

Source-only work. No build, tests, Actions, deployment or physical performance qualification was run by the author.
C XNUHost and the SM8850 stock admission/quiescence/thermal policy remain the default. The Rust
candidate is independently pinned and built, not a replacement for the C runtime, and its native
VM, HAL and codec paths must not be described as C-native ports. New Metal bundles and the 24B156
image require fresh qualification; no existing live admission digest has been changed.

## Scope ledger

| ID | Status | Implementation |
|---|---|---|
| GPU-01 | C/direct source | 86a935b: A8xx bindless invalidation and updated RT snapshot. |
| GPU-02 | C/direct source | 0535291 KGSL coherence/teardown; 172509d context-first reset and slow resource ordering; c7b2540 regression. Existing fence refusal accounting retained. |
| GPU-03 | C/direct source | c2ce78a adaptive warm governor. |
| OS-01 | Partial | OneOS 1a471f2,61960d8 returning-state fixes; 2633432,70ea650 fork APK/runtime release validation; 880b83e,70ea650 rollback journal for runtime/image activation. Parent standalone atomic kernel update and mutable config UI remain unported; use full verified restaging. |
| OS-02 | C/direct source, limited | OneOS b34e40c USB debounce and 27ad6a1 exit/fatal parser; b6cb33b,7ab551c exact staged-root remount fallback and setup exit logging. No supervising PID added, so a SIGKILL cannot be reported by the killed process. |
| DISP-01 | C/direct source | c64d733,3755eca opt-in AHB triple buffers, per-slot damage, 8-bit. |
| DISP-02 | C/direct source | c64d733,3755eca transaction/release fence and quiescence. |
| DISP-03 | C/direct source | f072c9d raw DRM mailbox, page-flip worker and shutdown. |
| DISP-04 | Direct source | a199e3f,0989979 display alignment/completion fix. |
| CPU-01 | Local equivalent | Existing 0045,0080,0081,0082,0084,0087; 0084 already ports selected upstream 0101 permission/refmod fast paths. Do not overlay upstream presence bit clearing onto deferred C ACK ordering. |
| CPU-02 | C/bench source | e0e53b5 idle task trim, bounded batches, pressure hysteresis, lifetime pin and unmap barrier; opt-in bench only. |
| CPU-03 | Partial | 0813c25 media event wakeups and existing timer_program.h. Upstream property waiter available in isolated Rust lane; not installed as stock takeover controller. |
| METAL-01 | Dependency source | RT snapshot dd438690 contains prewarm/cache work. No independent acceptance. |
| METAL-02 | Direct source | 86a935b texture prefetch/bindless and RT snapshot. |
| DISP-05 | Open | No complete producer-dma-buf-to-AHB zero-copy path in this port or the examined parent display path. AHB and DRM still copy XHD shadow; buffer_probe/buffer_lease are not production zero-copy. |
| MEDIA-01 | Isolated Rust | Pinned upstream hardware decode and codec path; C encoder remains unchanged apart from event-driven worker. |
| HAL-01 | Isolated Rust | Pinned upstream SSC motion/ALS and additional HAL code; not wired into C runtime. |
| NET-01 | Mixed | 45ddbe4 direct C UDP GRO; upstream AWDL/NECP/coexistence changes in isolated Rust source. |
| TOOL-01 | Direct source / limited | 4bc99ee Studio, gated C runtime diagnostics/build actions; fork release updates in OneOS. Rust-specific mutation commands disabled on C. |
| VM-01 | Isolated Rust | 4bc99ee pinned native EL1/KVM/Gunyah and Treble source/build lane. No C VMM or physical boot qualification. |
| OS-03 | Partial | 25889f5,b6aa606 exact 24B156 profile, ABI/prelink records, generator selection and APFS fix. 24A446 remains default. No bulk merge of grandparent Android guest changes or 24B156 admission. |

## Local CI

Run once from a checkout of this branch in WSL:

```sh
JOBS=8 bash scripts/ci-upstream-port.sh all
```

The wrapper gathers independent C-runtime, driver-profile, hosted-generator, OneOS model/root,
APK, Studio and isolated Rust host/build lane results under `out/ci-upstream-port/`.
Use the already configured Android SDK/NDK, JDK 21, mksh, Rust toolchain and Linux build tools.
The candidate submodule requires network access. Studio additionally requires its upstream GUI
build dependencies. The native-VM preflight is not a kernel build. Actual hosted 24B156 and native
EL1 kernels, image prelink and device compatibility remain separate owner-input checks.
WSL may not expose binderfs or udmabuf; a skipped test does not qualify that capability.
No script here starts a live session or claims 60 FPS. Do not merge as qualified based on source work alone.

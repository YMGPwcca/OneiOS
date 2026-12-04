# SM8850 upstream port ledger — 2026-12-02

Branch in both repositories: `port/sm8850-upstream-20261202`.

Continued on 2026-12-04 in `docs/sm8850-upstream-20261204.md` (new dated ledger; this scope ledger stays authoritative for its items).

Base OneiOS: `07c9b94932908d254e680149a3fb7f9d85b5e76c` (feat/sm8850-cpu-hotpath).
Base OneOS: `8f94b9ad893a6ee9953130f30f118f56daa8bc29` (feat/sm8850-cpu-hotpath).
Port OneOS gitlink: `7ab551c0734b016692a59e60ff4d57102da2c9bb`.
Isolated Rust upstream gitlink: `293a8faf573b379afbdd5b186c56d3b56600b3d6`.

The original port was source-only. On 2026-12-02 the owner completed the local WSL stabilization and final integration CI described below, using the port revisions and additional working-tree fixes. No GitHub Actions, device deployment or new physical performance qualification was performed during this stabilization.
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


## Stabilization qualification — 2026-12-02

Tested base revisions, with additional local stabilization changes:

- OneiOS: `9086cd2c45070286dc85e33650b8bef0e04f55d6`.
- OneOS: `7ab551c0734b016692a59e60ff4d57102da2c9bb`.
- Rust upstream: `293a8faf573b379afbdd5b186c56d3b56600b3d6`.
- Rust renderer: `7e17c8e814e963912fc1e4e737137a31b5efa027`.
- Environment: Arch Linux under WSL2, x86_64, Rust/Clippy 1.98.0,
  Android NDK 28.2.13676358, eight build jobs.

These are the tested base revisions, not a claim that the unmodified
base commits pass all checks.

| Qualification | Result |
|---|---|
| Final local integration | 13/13 lanes PASS |
| C runtime | Host regression, ARM64 build, ELF and packaging PASS |
| GPU policy simulation | 405 checks, zero failures |
| GPU lane handoff | 100,000 commands PASS |
| Downloader stabilization | Five runs, 135/135 tests PASS |
| OneOS model/safety/root | 673 PASS, zero failures, three skipped of 676 |
| C runtime import | PASS; final TAR identical to tested TAR |
| Real host oneios-tool protocol | PASS |
| Activation journal | 168 crash fixtures and 24 contention refusals PASS |
| Recovery dry-run | 76/76 PASS; evidence hashes reverified in final CI |
| Rust workspace | 619 PASS, zero failures, four ignored |
| Rust strict lint | Host and Android PASS |
| Rust wire ABI | Bridge and actuator C header checks PASS |
| Rust ELF regression | 12/12 PASS |
| Rust package regression | 28/28 PASS |
| Rust Android build | Six dynamic and eleven static ELF files; zero ELF failures |
| Port preflight | 29/29 PASS |
| Guest manager and OneOS Full Debug | Built and debug signatures verified |
| APK staging | 14 manifests, 403 payloads verified |

### Reproducible isolated Rust candidate

The upstream gitlink remains unchanged. The local overlay is
`experimental/upstream-runtime-patches/293a8faf-clippy.patch`, with SHA-256:

`9295fc7b120456c952de2e4a45570ab7970412e226421073034954613254f89c`

The candidate runner verifies the pin and patch and prepares a separate
content-addressed worktree. The overlay contains the wire-layout lint
fix and Android-specific exceptions for three confirmed false positives
on already-const TLS initializers. No global lint suppression is used.

The C runtime remains the production research default. The Rust
candidate is a separate host/build-qualified experiment.

### Coverage limitations and remaining gates

- WSL lacks binderfs and udmabuf; the corresponding real integration
  and GPU buffer-import tests were not qualified.
- QEMU user-mode does not establish native cache-maintenance,
  process_vm_readv/writev or Android scheduling behaviour.
- The Rust QEMU boot and AMD Metal lanes were skipped. Guest Metal
  plug-ins were not built.
- Native VM preflight and Gunyah packaging are not physical VM boot
  qualification. Native and hosted kernel/image builds remain separate.
- G22B patched-source audit requires the pre-0082 XNU tree.
- Activation journal fixtures exercise process interruption and command
  contention on WSL. They do not establish Android Toybox compatibility,
  power-loss durability, launcher/session exclusion, directory removal
  and recreation safety, or whole-import transaction ownership.
- The three OneOS skipped tests require the host services JAR,
  import-benchmark conditions and real session logs respectively.
- Physical watchdog handoff, Gates A/B/C, fresh iOS boot, thermal
  stability and 60/120 FPS remain unqualified for this stabilized tree.
- The old hybrid/fixed-frequency full-run policy remains retired.
  Existing stock admission gates and live artifact digests are unchanged.

The scope ledger above continues to describe port implementation status.
Host/build PASS must not be substituted for full per-item or physical
qualification.

### Local evidence

Operator-side evidence directories, not distributed artifacts:

- `out/ci-upstream-port/20261202T160935Z-20305/`
- `out/integration/final-ci-20261202T160920Z-20229/`
- `out/recovery/final-20261202T124721Z-1561104/recovery.json`

The final integration verified that the source fingerprints were
unchanged across CI. No firmware, private signing keys, Maven
credentials, APKs or generated runtime archives belong in Git.


### Post-CI activation integrity correction

Pre-commit review identified that an interrupted image activation
can stop preflight before runtime hashing, while the app inferred
that the runtime had passed verification.

The app now reports the runtime as not checked in that case.
The regression reproduced the original failure and passed after
the correction.

The subsequent OneOS test run passed 674 of 677 tests, with zero
failures and three skipped. The Full Debug APK was rebuilt, signed
with the debug certificate, and passed staging integrity checks.

The host tool was rebuilt from the reviewed source and copied out
of Cargo's mutable target directory. Its real protocol integration
test passed. Host tool SHA-256: `6d445fe5afcfa30a0c91d4d0b5fce8afaaf406a13f2efe43a542069b4f32d377`.

The original 13-lane integration remains the pre-correction baseline.
No switch, return, journal, CPU, thermal or runtime implementation
was changed by this correction. Recovery evidence hashes remain
unchanged.

Local evidence: `out/integration/activation-ui-resume-20261204T133701Z-241/`.

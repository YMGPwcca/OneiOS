# SM8850 guest CPU follow-up

Baseline: launch 2e69f26b951047b39dc2fc3f1b7a9b7d, archive SHA256 0f4318e9a971112641b34d6d45616a06034b9ee9cf0072dad7436fce4cb8a41a. Prime-first remains default. Frame cadence and cgroup quota deteriorated; neither proves causality. Stock owner and thermal/recovery policies are unchanged.

- 0080 limits user-pmap protect invalidation to at most eight changed ranges with conservative bounding fallback.
- 0081 retains conservative history of collided page offsets; 0082 own-presence is explicit, gated on the exact audited guest collection and markers.
- 0034/0083 add bounded opt-in BSD errno, madvise selector/length and Mach result attribution. Mach port-returning traps are distinguished from kern_return_t. Diagnostic output can perturb timing. Do not modify syscall semantics based on invocation counts.
- Timer fast path handles only an unchanged expired deadline and confirmed zero host timer, preserving level IRQ recomputation.
- Guest E/P descriptors and task contention require validated scheduler/placement measurements. Do not swap cluster roles or disable thermal limits on the strength of this regression. Fault-around remains disabled.

Build only: scripts/phone/sm8850-guest-cpu-build-wsl.sh REPO REV EMPTY_OUT PREVIOUS_NATIVE_BUNDLE [PINNED_KERNELCACHE]. It creates a detached worktree, prepares a missing canonical kernelcache using only the pinned kernelcache/device tree/BuildManifest IPSW members (not the full IPSW), checks the decoded SHA-256 against the kernel profile before compilation, runs host tests, builds hosted XNU plus release reference, prelinks/audits 24A446, validates the collection and runs native CI. No ADB. Review receipts before staging the new kernel using the existing pinned kernel-upgrade transaction. Native package substitutes the audited collection digest. After successful staging, use native/run.ps1 -GuestCpuCandidate explicitly. Do not call the new build a performance PASS without measured matched sessions.

Clean WSL bootstrap: fetch pinned Droid-VM-UniXNU before laying out Linux shims. To reuse the completed host tool and stamped toolchain from an interrupted build, set `ONEIOS_CPU_REUSE_WORKTREE` to that detached worktree; the wrapper checks tracked source identity before reuse and setup-toolchain rechecks its pin stamp. New guest compilation still uses a fresh exact-revision worktree. Keep the old worktree until the build completes.

# SM8850 owner GPU driver admission (candidate)

The local 2026-11-30 builds at 64898e1 produced both sm8850-interactive
and sm8850-rt for iPhone18,2 24A446, plus the optimized native runtime.
Host CI passed, including 100000 GPU lane commands and 225 RT unit tests
(two ignored child helpers). The actual KGSL and udmabuf paths, live
driver admission, and frame rate remain unqualified.

Use the existing scripts/phone/sm8850-takeover.py --prepare-driver with
the verified driver directory, profile, independently observed SHA-256
pins for both Mach-O binaries, the current installed kernel/addon/trust
pins, and a new --output directory. It reads the old root-owned sidecars
and inventory; it does not stage, rearm Data or boot a guest. The host
checks the addon stream against the independently built bundle, exact
target, manifest, CDHashes and binary pins, and preserves non-driver
addon members. It uniquely identifies the owner trust module using both
previous driver CDHashes and preserves every other module byte for
byte. All earlier owner trust entries remain admitted; only the two
new driver CDHashes may be added. The new owner UUID is derived from
the sorted entries, as in xnuhost's image-set owner trust generator.
The old sidecars and preparation record are retained locally.

Guest bundle modes are deterministic: the two Mach-O members are 0755;
metadata is 0644. Older addons used the host executable bit. Admission
can normalize those two permitted modes only after verifying every
member's exact bytes, manifest, independent binary SHA-256 pins and
CDHashes; original artifacts are never rewritten. Byte mismatches fail
with both hashes. The already-booted predecessor is read using its
independently pinned sidecar hash and legacy modes, not used to choose
new member modes.

For preparation only, an explicitly selected authorized paired TLS ADB
service serial can be used with --wireless-driver-inspection --serial
adb-..._adb-tls-connect._tcp. The wireless transport exposes only the
fixed read-only preflight and five allowlisted file reads. It does not
expose general shell execution, upload or staging. All other operations
retain the existing USB-only Phone transport; no wireless fallback.

--upgrade-driver --confirm repeats preparation and uses the existing
root-only image transaction under the start lock. It replaces only the
addon, trustcache and manifest (and the two associated stage inventory
tables); it saves the previous files and stays disarmed if publication
is interrupted. Kernel, OS, recovery scripts, thermal policy and
consumed Data are not modified. A separate Data rearm and explicitly
admitted runtime run are necessary. The archive is a recovery input,
not yet an independently qualified automated rollback command. Never
use a driver with an unmatched trustcache. Neither a successful offline
prepare nor a stage transaction is a GPU/boot/FPS qualification.

Run scripts/phone/test-sm8850-kernel-upgrade.py locally before contacting
the device. The old hotpath bundle's runtime installer must retain its
existing predecessor checks. Do not regenerate the already-tested
native bundle merely because this host-side transaction changed.

## Reuse an admitted pair

`--verify-prepared-driver` checks existing admission evidence offline, using
explicit original and prepared sidecar SHA-256 pins, the kernel pin and
profile. `--install-prepared-driver --confirm` and
`--rollback-prepared-driver --confirm` replay the verified forward or
reverse pair via the existing USB-only transaction. The reverse restores
exact predecessor bytes, including its owner trust module and manifest;
it does not regenerate a baseline trustcache. Every unrelated image
identity must remain unchanged. Current stage metadata is rechecked
under lock. No boot, Data rearm or native runtime change is implied.
This rollback is only for a finalized image with consumed Data; it does
not repair an interrupted/pending transaction or a running guest.
WSL Windows ADB upload paths are translated with wslpath before push.
Host regression and physical USB transfer remain separate qualifications.

## RT overlay (2026-12-04, corrected)

`userland/metal/rt-overlay/overlays.sha256` is the single source of the four
local RT patches, their SHA-256 digests and the resulting runtime id
`b3008720ad907bc6c91398e3343b6aad`. `userland/metal/build.sh` verifies the
manifest, copies exactly those names into the fetched upstream
`userland/metal/rt/patches/` (asserting the pristine tree gains no other
untracked file), and after the build asserts the fetched tree's
`.oneios-rt-id` equals the manifest id. `driver_profile.py` reads the same
manifest, so the script, the profile and `oneios-driver.json` cannot drift:

| Patch | Purpose | SHA-256 |
|---|---|---|
| 0031-schedule-after-vk-queue-submit | scheduled handlers and `wait_until_scheduled` strictly after `vkQueueSubmit2`, including held/grouped command buffers | `d9139ad0974f455a545eda9b64f49530a5ee146000568497367f1f5e4c94e7d5` |
| 0032-a8unorm-fetch-no-double-swizzle | do not re-apply `alpha_in_red` when the sampled view already carries `(0,0,0,R)`; `SEMANTICS_VERSION` is the fork-private `0x4F4E4501` | `a54f545eeecdbd2c9742cfd96f08b0cd34ea2a315b35007e350f5e6995681f37` |
| 0033-tests-scheduled-after-submit | test-only: the three upstream held-status tests now assert the post-0031 contract (`Committed` while held, not `Scheduled`) with a `#[cfg(test)]` staging counter instead of the removed status transition | `20b87877045bcd4233cf3b7b688be5763ef34887286ea3936441777573b07dd1` |
| 0034-a8-cache-test | test-only: artifacts at upstream semantics 2309/2310 or any non-fork value are `Stale` | `8abdb4a53af16aed1972c2634783d5ba4d2d2724d618d9098d31d4811f6185fb` |

The first two identifiers follow upstream: 0031 is used unchanged, 0032 is
this fork's adaptation. **0033 and 0034 are fork-local test-only identifiers,
not upstream patches with those numbers**; upstream 0033 and 0034 are
different changes and are not applied. The test-only tree is not part of the
driver build and is excluded from the runtime id's product claim beyond the
overlay manifest digest.

`verify_manifest` requires `runtime_id`, `local_rt_patches` and
`local_rt_patch_sha256` to match the manifest for a manifest that claims
overlays; a manifest with only part of the identity is refused. A pre-overlay
manifest is admitted only when its exact bytes are in
`LEGACY_RT_MANIFEST_SHA256`. That allowlist is empty in this tree because no
historical pre-overlay driver manifest is checked in: compatibility is
disabled rather than guessed, so a newly built no-overlay driver cannot take
the legacy exception. The tests pin a synthetic legacy manifest's digest to
exercise the allowlist and prove a one-byte change is refused.
`test_driver_profile` passes 6/6, including the mismatched-digest,
mismatched-id, legacy-allowlist and partial cases.

NativeMetal cache namespace, where source is present: the runtime exposes
`nmb_runtime_build()` from the compile-time `NMB_RUNTIME_ID`
(`external/NativeMetal/bridge/NativeMetalObjects.rs:311`), and the plugin's
`PrimeShaders.h:177` `buildId()` appends Turnip's `LC_UUID` and keys the
prime-done list with it, so a runtime or Turnip change re-primes every
library. The runtime shader-cache directory itself is caller-supplied
(`NativeBridgeMetalFrontend.mm:5046` passes the plugin's `.../m2v`
candidate), not runtime-ID-namespaced; stale artifacts are instead refused by
the runtime's own `SEMANTICS_VERSION` (fork-private `0x4F4E4501`, 0034). The
build tool that sets `NMB_RUNTIME_ID` is not in this repository, so the
end-to-end assignment of that id to the fork's overlay runtime id is not
verified here.

On Lavapipe (portable prefix, Khronos validation layer, `m2v_cpu_icd`), the
targeted runtime tests pass: the 0031 scheduled-handler test fails on the
unpatched tree and passes on the overlayed tree; the batch, empty, order,
failure and loss tests pass; the three adapted upstream tests pass. The 0032
A8Unorm check remains a SPIR-V lowering test: it shows the `[0, 1, 2, 4]`
double swizzle without the overlay and its absence with it, but no fragment
render/readback was executed. Not covered: Adreno 840 execution, a real
rendering test, forced hold-for-room (the batch test exercises hold/stage
paths but does not force the FIFO room state), submission-failure injection,
and the NativeMetal plug-in build. Nothing was booted and no frame rate is
claimed.

The lane-level audit also found, but did not change, a production defect:
`struct xh_gpu_lane` in `runtime/xnuhost/src/gpu_lane.h` has a single busy
lock and mutex; `slow_worker` holds the lane across `create_blob`, so a fast
`SUBMIT3D` and the slow 3-D submission serialize. The deterministic host test
(even under contention) reports `GPU_LANE_SERIALIZED=OBSERVED
fast_before_slow=NOT_ATTAINED`. A two-lane split is a design change and
requires owner approval.

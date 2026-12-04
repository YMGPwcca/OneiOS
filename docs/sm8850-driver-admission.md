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

## RT overlay (2026-12-04)

`userland/metal/build.sh` (profile `sm8850-rt`) copies two verified local
patches into the fetched upstream RT patch set before its build:
`0031-schedule-after-vk-queue-submit.patch` and
`0032-a8unorm-fetch-no-double-swizzle.patch` (adapted, `SEMANTICS_VERSION`
2308 -> 2309 at this pin). Their SHA-256 digests are pinned in the script and
in `driver_profile.py`, recorded in `oneios-driver.json`, and checked by
`verify_manifest`; the patched set's runtime id is
`3ef123c5007e4150bdb52ab4ae71e4ab`. On the host, metal2vulkan `89fb420` with rt
patches 0001-0021 plus both overlays compiles (`cargo check --lib`), and
`test_driver_profile` passes 6/6. The pinned test-only
`PipelineInner::for_test` omits `format_slots`; `rt-overlay/test/` carries the
minimal fixture patch and the RED/GREEN harness (it is not part of the RT
build). On Lavapipe (portable prefix, Khronos validation layer) the 0031 test
fails on the unpatched translator ("scheduled handler ran before
vkQueueSubmit2") and passes on the overlayed one; the batch,
empty-command-buffer and handler-order tests pass, and the existing
scheduled-handler and reported-loss tests pass. The 0032 A8Unorm test shows
the `[0, 1, 2, 4]` double swizzle without the overlay and its absence with it;
cache tests refuse other format/semantics versions. Not covered: Adreno 840
execution, forced hold-for-room, submission-failure injection. The iOS plug-in
was not built here, nothing was booted, and no frame rate is claimed.

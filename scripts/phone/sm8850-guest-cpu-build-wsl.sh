#!/usr/bin/env bash
# Build and audit only. Never contact ADB or stage/boot the phone.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
out=$(realpath "$3")
old=$(realpath "$4")
cache=$(realpath -m "${5:-$repo/out/kernel-inputs/24A446/kernelcache.macho}")
test "$(git -C "$repo" rev-parse FETCH_HEAD)" = "$rev"
test -d "$out" && test -z "$(ls -A "$out")"
# Only the canonical cache path may be provisioned automatically; a missing
# explicit alternative must never silently select a different input.
default_cache=$(realpath -m "$repo/out/kernel-inputs/24A446/kernelcache.macho")
if [ ! -f "$cache" ] && [ "$cache" != "$default_cache" ]; then
    echo "MISSING_EXPLICIT_PINNED_KERNELCACHE=$cache"
    exit 2
fi
oneos=$(git -C "$repo" rev-parse "$rev:app")
tmp=$(mktemp -d /tmp/oneios-guest-cpu.XXXXXX)
work=$tmp/source
echo "SOURCE_WORKTREE=$work"
echo "ONEIOS=$rev ONEOS=$oneos"
git -C "$repo" worktree add --detach "$work" "$rev"
cd "$work"
# Optional explicit reuse of an already built, revision-compatible host
# tool. Do not reuse source or patched XNU trees from a failed attempt.
# The toolchain bootstrap separately validates its own pinned stamp.
if [ -n "${ONEIOS_CPU_REUSE_WORKTREE:-}" ]; then
    reuse=$(realpath "$ONEIOS_CPU_REUSE_WORKTREE")
    test "$(git -C "$reuse" rev-parse --show-toplevel)" = "$reuse"
    test "$(git -C "$reuse" rev-parse HEAD:tools/oneios-tool)" = "$(git rev-parse HEAD:tools/oneios-tool)"
    git -C "$reuse" diff --quiet HEAD -- tools/oneios-tool
    if [ -x "$reuse/tools/oneios-tool/target/release/oneios-tool" ]; then
        export ONEIOS_TOOL="$reuse/tools/oneios-tool/target/release/oneios-tool"
        echo "REUSE_ONEIOS_TOOL=$ONEIOS_TOOL"
    fi
    if [ -f "$reuse/out/toolchain/.oneios-toolchain" ]; then
        test "$(git -C "$reuse" rev-parse HEAD:kernel/pins.sh)" = "$(git rev-parse HEAD:kernel/pins.sh)"
        export XNU_LINUX_PREFIX="$reuse/out/toolchain"
        echo "REUSE_XNU_LINUX_PREFIX=$XNU_LINUX_PREFIX"
    fi
fi
echo "===== VERIFY / PREPARE PINNED KERNELCACHE ====="
profile="$work/profiles/ios-27.0.1-iPhone18,2.toml"
kernel_profile="$work/kernel/unixnu/profiles/os/ios-27.0.1-24A446/profile.toml"
want=$(python3 - "$kernel_profile" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    print(tomllib.load(f)["kernel"]["prelink"]["kernelcache_sha256"])
PY
)
[[ "$want" =~ ^[0-9a-f]{64}$ ]]
if [ ! -f "$cache" ]; then
    echo "KERNELCACHE_MISSING: fetching only pinned kernel inputs"
    # Reuse already downloaded members in the original checkout, if present.
    # Otherwise kernel-inputs.sh selects OUT/ipsw and fetches just the
    # kernelcache, device tree and BuildManifest, using HTTP ranges.
    if [ -f "$repo/inputs/24A446/kernelcache.release.v54" ] &&
       [ -f "$repo/inputs/24A446/DeviceTree.v54ap.im4p" ]; then
        INPUTS="$repo/inputs/24A446" OUT="$(dirname "$cache")" \
            bash scripts/image/kernel-inputs.sh "$profile"
    else
        env -u INPUTS OUT="$(dirname "$cache")" \
            bash scripts/image/kernel-inputs.sh "$profile"
    fi
fi
printf '%s  %s\n' "$want" "$cache" | sha256sum -c -
echo "PINNED_KERNELCACHE=PASS"
echo "===== GUEST CPU HOST TESTS ====="
bash kernel/tests/host.sh
echo "===== BUILD HOSTED XNU ====="
JOBS="${JOBS:-8}" HOSTED_OUT=guestcpu XNU_FILESET_REFERENCE=1 bash kernel/build-hosted.sh
mapfile -t pmaps < <(find "$work/out/kernel-hosted-guestcpu" -type f -path '*/osfmk/arm64/hosted/hosted_pmap.h')
test "${#pmaps[@]}" = 1
python3 kernel/tests/test-fanout-presence.py --xnu-dir "${pmaps[0]%/osfmk/arm64/hosted/hosted_pmap.h}"
python3 kernel/tests/test-vm-hotpath-audit.py "${pmaps[0]%/osfmk/arm64/hosted/hosted_pmap.h}"
bash kernel/tests/host.sh
echo "===== FILESET PRELINK AND IMPORT AUDIT ====="
KERNEL="$work/out/kernel/current-hosted-guestcpu/xnu.macho" \
REFERENCE="$work/out/kernel/current-hosted-guestcpu/reference.macho" \
KERNELCACHE="$cache" OUT="$tmp/prelink" bash kernel/prelink/build.sh
mkdir "$out/kernel"
for f in kernel.kc kernel.kc.hashes kernel.kc.build.json kernel.kc.prelink.json kernel.kc.binds.json; do
    cp "$tmp/prelink/$f" "$out/kernel/"
done
K=$(sha256sum "$out/kernel/kernel.kc" | cut -d' ' -f1)
for marker in oneios-protect-runs oneios-own-presence oneios-cpu-diag oneios-fill-fast-fault oneios-upgrade-flush oneios-smp-complete oneios-vm-fast: oneios-madvise-window:; do
    grep -aFq "$marker" "$out/kernel/kernel.kc"
done
PYTHONPATH="$work/scripts/phone" python3 - "$out/kernel" "$K" <<'PY'
import sys
from pathlib import Path
from sm8850_kernel_upgrade import validate_candidate
d = Path(sys.argv[1])
validate_candidate(d / "kernel.kc", d / "kernel.kc.build.json", sys.argv[2])
print("GUEST_KERNEL_RECORD=PASS")
PY
(cd "$out/kernel"; sha256sum kernel.kc kernel.kc.hashes kernel.kc.build.json kernel.kc.prelink.json kernel.kc.binds.json > SHA256SUMS)
printf 'ONEIOS=%s\nONEOS=%s\nGUEST_KERNEL_SHA256=%s\n' "$rev" "$oneos" "$K" > "$out/revisions.txt"
echo "===== NATIVE CPU LOCAL CI / EXACT PACKAGE ====="
mkdir "$out/native"
ONEIOS_GUEST_KERNEL_SHA256="$K" bash scripts/phone/sm8850-stock-perf-build-wsl.sh "$repo" "$rev" "$out/native" "$old"
echo "GUEST_CPU_BUILD=PASS DEVICE_ACCESS=NONE"
echo "GUEST_KERNEL_SHA256=$K"
echo "BUNDLE=$(wslpath -w "$out")"

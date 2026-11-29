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
test -f "$cache" || { echo "MISSING_PINNED_KERNELCACHE=$cache"; exit 2; }
oneos=$(git -C "$repo" rev-parse "$rev:app")
tmp=$(mktemp -d /tmp/oneios-guest-cpu.XXXXXX)
work=$tmp/source
echo "SOURCE_WORKTREE=$work"
echo "ONEIOS=$rev ONEOS=$oneos"
git -C "$repo" worktree add --detach "$work" "$rev"
cd "$work"
echo "===== GUEST CPU HOST TESTS ====="
bash kernel/tests/host.sh
echo "===== BUILD HOSTED XNU ====="
JOBS="${JOBS:-8}" HOSTED_OUT=guestcpu XNU_FILESET_REFERENCE=1 bash kernel/build-hosted.sh
mapfile -t pmaps < <(find "$work/out/kernel-hosted-guestcpu" -type f -path '*/osfmk/arm64/hosted/hosted_pmap.h')
test "${#pmaps[@]}" = 1
python3 kernel/tests/test-fanout-presence.py --xnu-dir "${pmaps[0]%/osfmk/arm64/hosted/hosted_pmap.h}"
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
for marker in oneios-protect-runs oneios-own-presence oneios-cpu-diag; do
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

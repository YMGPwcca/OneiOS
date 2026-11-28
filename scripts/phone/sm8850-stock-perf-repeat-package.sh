#!/usr/bin/env bash
# Repeat the already installed exact stock-perf candidate. Host-only;
# no compile, ADB, runtime replacement, or change to candidate pins.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
old=$(realpath "$3")
out=$4
test ! -e "$out"
git -C "$repo" cat-file -e "$rev^{commit}"
(
    cd "$old"
    sha256sum -c host.sha256
    sha256sum -c payload.sha256
    sha256sum -c <<'HASH'
b45e19b2130dd0ec3de34b7a225c950ea1fa7802df899fd7dcd07a11ca0ad535  xnuhost
018f3a934c6f3dadfab5984a8f3b70c77aecab4ffc7d6e21a3410f371e5ff5be  oneios-stock-session
HASH
    grep -qx 'ONEIOS=a124c0a7043e8eea1ecf515e6cb515f63e51f2f2' source-revisions.txt
    grep -qx 'ONEOS=f4d446efb0d0a290cfb563da7d5ac8a167c0a039' source-revisions.txt
)
mkdir "$out"
D=$(realpath "$out")
# Copy only non-native deployment files. No previous-native manifest:
# the runner therefore uses the existing-runtime install/rearm route.
for f in image-copy oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh \
  oneios_sm8850_thermal_takeover_guard.sh native.sha256 stage.sh source-revisions.txt; do
    cp "$old/$f" "$D/"
done
prefix=scripts/phone
git -C "$repo" show "$rev:$prefix/sm8850-stock-first-boot-install.sh" > "$D/install.sh"
git -C "$repo" show "$rev:$prefix/sm8850-stock-first-boot-windows.ps1" > "$D/run.ps1"
for f in sm8850-stock-follow-windows.ps1 sm8850-frame-stall-report.py \
  sm8850-ios-interactive-perf.py sm8850_perf_metrics.py sm8850_stock_perf_evidence.py \
  test-sm8850-stock-perf-evidence.py; do
    git -C "$repo" show "$rev:$prefix/$f" > "$D/$f"
done
cd "$D"
printf 'HOST_REPEAT_REVISION=%s\n' "$rev" >> source-revisions.txt
python3 test-sm8850-stock-perf-evidence.py
for f in install.sh oneios_switch.sh stage.sh; do bash -n "$f"; done
sha256sum image-copy oneios_switch.sh oneios_return.sh \
  oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh \
  native.sha256 stage.sh > payload.sha256
sha256sum payload.sha256 install.sh run.ps1 sm8850-stock-follow-windows.ps1 \
  sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py \
  sm8850_stock_perf_evidence.py source-revisions.txt > host.sha256
sha256sum -c host.sha256
echo 'STOCK_PERF_REPEAT_PACKAGE=PASS NATIVE_BUILD=NONE NATIVE_RUNTIME_UPLOAD=NONE DEVICE_ACCESS=NONE'
echo "WINDOWS_PATH=$(wslpath -w "$D")"

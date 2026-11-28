#!/usr/bin/env bash
# Reuse only the verified, physically qualified six-artifact stage.
# No compile, no ADB, no device access.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
OLD=$(realpath "$1")
(
    cd "$OLD"
    sha256sum -c payload.sha256
    sha256sum -c <<'HASH'
edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41  xnuhost
aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d  oneios-stock-session
HASH
)
D=$(mktemp -d /mnt/c/Users/Public/oneios-first-stock-boot.XXXXXX)
cp "$OLD/image-copy" "$D/"
for f in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh; do
    cp "$R/app/switcher/assets/$f" "$D/"
done
cp "$R/scripts/phone/framework-stage.sh" "$D/stage.sh"
cp "$R/scripts/phone/sm8850-stock-first-boot-install.sh" "$D/install.sh"
cp "$R/scripts/phone/sm8850-stock-first-boot-windows.ps1" "$D/run.ps1"
for f in sm8850-stock-follow-windows.ps1 sm8850-frame-stall-report.py sm8850_perf_metrics.py sm8850_stock_perf_evidence.py; do
    cp "$R/scripts/phone/$f" "$D/"
done
cd "$D"
cat > native.sha256 <<'HASH'
edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41  xnuhost
aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d  oneios-stock-session
b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c  oneios-display
44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced  oneios-display.dex
62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6  liboneios-display.so
527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f  thermalctl
HASH
sha256sum image-copy oneios_switch.sh oneios_return.sh \
    oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh \
    native.sha256 stage.sh > payload.sha256
for f in stage.sh install.sh oneios_switch.sh; do bash -n "$f"; done
echo "FIRST_STOCK_BOOT_PACKAGE=PASS; NATIVE_BUILD=NONE; DEVICE_ACCESS=NONE"
WIN_PATH=$(wslpath -w "$D")
echo "WINDOWS_PATH=$WIN_PATH"
if [ -x /mnt/c/Windows/System32/clip.exe ] &&
    printf '%s' "$WIN_PATH" | timeout -k 1s 3s /mnt/c/Windows/System32/clip.exe
then
    echo "WINDOWS_CLIPBOARD=PASS"
else
    echo "WINDOWS_CLIPBOARD=UNAVAILABLE; use printed WINDOWS_PATH"
fi

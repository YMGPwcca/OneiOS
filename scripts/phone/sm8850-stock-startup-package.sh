#!/usr/bin/env bash
# Offline build and Windows-native ADB bundle; no device access.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
export NDK="${ANDROID_NDK_ROOT:-${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}}"
export ANDROID_NDK_ROOT="$NDK"
export ASAN_OPTIONS=detect_leaks=0
echo "===== LOCAL RAM AND LOADER REGRESSION ====="
make -C runtime/loader build/host/test_loader
runtime/loader/build/host/test_loader
make -C runtime/xnuhost -j"${JOBS:-8}" build/host/test_xnuhost
runtime/xnuhost/build/host/test_xnuhost --ramfix-only
JOBS="${JOBS:-8}" bash scripts/phone/sm8850-stock-session-e2e-local-ci.sh --owner-only
B="$R/runtime/xnuhost/build/android"
test "$(cat "$B/gpu3d.mode")" = drm2kgsl
D=$(mktemp -d /mnt/c/Users/Public/oneios-startup.XXXXXX)
cp "$B/xnuhost" "$B/oneios-stock-session" "$D/"
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang" \
  -std=c11 -Wall -Wextra -Werror -O2 scripts/phone/framework-image-copy.c -o "$D/image-copy"
for f in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh; do
  cp "$R/app/switcher/assets/$f" "$D/"
done
cp scripts/phone/framework-stage.sh "$D/stage.sh"
cp scripts/phone/sm8850-stock-startup-install.sh "$D/install.sh"
cp scripts/phone/sm8850-stock-startup-windows.ps1 "$D/run.ps1"
cd "$D"
sha256sum xnuhost oneios-stock-session > native.sha256
# Four unchanged installed artifacts, from verified physical stage receipt.
cat >> native.sha256 <<'HASH'
b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c  oneios-display
44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced  oneios-display.dex
62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6  liboneios-display.so
527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f  thermalctl
HASH
sha256sum xnuhost oneios-stock-session image-copy oneios_switch.sh oneios_return.sh \
  oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh native.sha256 stage.sh > payload.sha256
for f in stage.sh install.sh oneios_switch.sh; do bash -n "$f"; done
echo "STARTUP_PACKAGE=PASS DEVICE_ACCESS=NONE"
WIN_PATH=$(wslpath -w "$D")
echo "WINDOWS_PATH=$WIN_PATH"
# Windows clipboard is a convenience, not a prerequisite to packaging.
# Earlier WSL Windows-process discovery stalled; bound interop and always
# retain the printed path if clip.exe is unavailable or times out.
if [ -x /mnt/c/Windows/System32/clip.exe ] &&
    printf '%s' "$WIN_PATH" | timeout -k 1s 3s /mnt/c/Windows/System32/clip.exe
then
    echo "WINDOWS_CLIPBOARD=PASS"
else
    echo "WINDOWS_CLIPBOARD=UNAVAILABLE; use printed WINDOWS_PATH"
fi

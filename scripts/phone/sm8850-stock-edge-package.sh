#!/usr/bin/env bash
# Package the already booted VM candidate with switcher-only Edge A/B.
# No kernel/native compilation, no ADB, no changes to old build receipts.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
old=$(realpath "$3")
out=$(realpath -m "$4")
test ! -e "$out"
test "$(git -C "$repo" rev-parse FETCH_HEAD)" = "$rev"
oneos=$(git -C "$repo" rev-parse "$rev:app")
base=7066675a0685508b1eeaa7e9e856a53bca3e29e5
oldos=88e44943f3406bc86a2e8c8e69ca7e3fc304c96e
previous_edge=37953fb5d64e12fadf78c881f632b175f4504a74
x=3ff98790cf07f7f761a3865b951fa7d19c660125dd6a4dd0ab60b6e9172ddb7a
o=08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3
k=6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319
echo "===== VERIFY EXACT EXISTING VM/SCHED BUILD ====="
(cd "$old"; sha256sum -c host.sha256; sha256sum -c payload.sha256;
 printf '%s  xnuhost\n%s  oneios-stock-session\n' "$x" "$o" | sha256sum -c -
 grep -Fx "ONEIOS=$base" source-revisions.txt
 grep -Fx "ONEOS=$oldos" source-revisions.txt
 grep -Fx "GUEST_KERNEL_SHA256=$k" source-revisions.txt
 grep -Fx 'CPU_PROFILE=default' source-revisions.txt
)
(cd "$old/../kernel"; sha256sum -c SHA256SUMS; printf '%s  kernel.kc\n' "$k" | sha256sum -c -)
git -C "$repo/app" fetch --no-tags origin feat/sm8850-cpu-hotpath
test "$(git -C "$repo/app" rev-parse FETCH_HEAD)" = "$oneos"
work=$(mktemp -d /tmp/oneios-edge-package.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
git -C "$repo" archive "$rev" scripts/phone runtime/display runtime/host.mk | tar -xf - -C "$work"
mkdir "$work/app"
git -C "$repo/app" archive "$oneos" switcher/assets/oneios_switch.sh tests/test_sm8850_perf_profile.py | tar -xf - -C "$work/app"
cd "$work"
echo "===== OFFLINE EDGE PROFILE CONTRACT ====="
python3 app/tests/test_sm8850_perf_profile.py
python3 scripts/phone/test-sm8850-stock-follower.py
python3 scripts/phone/test-sm8850-stock-edge.py
bash -n app/switcher/assets/oneios_switch.sh
echo "===== BUILD AND TEST DISPLAY DEX ONLY ====="
make -C runtime/display build/host/modes/TestModes.class
java -cp runtime/display/build/host/modes TestModes
make -C runtime/display build/android/oneios-display.dex
dex=$(sha256sum runtime/display/build/android/oneios-display.dex | cut -d' ' -f1)
test "$(grep -Fc 'pin=ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET' app/switcher/assets/oneios_switch.sh)" = 1
test "$dex" != 44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced
# Reconstruct old packaged switcher to verify the baseline.
git -C "$repo/app" show "$oldos:switcher/assets/oneios_switch.sh" > old-switch.sh
pin_switch() {
    local f=$1
    local ox=edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41
    local oo=aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d
    test "$(grep -Fc "$ox:xnuhost" "$f")" = 1
    test "$(grep -Fc "$oo:oneios-stock-session" "$f")" = 1
    test "$(grep -Fc 'guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET' "$f")" = 1
    sed -i "s/$ox:xnuhost/$x:xnuhost/; s/$oo:oneios-stock-session/$o:oneios-stock-session/; s/guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET/guest_pin=$k/" "$f"
    sed -i "s/CPU0=CONTROLLER_AUTHORIZED_ONLY/PERF_CANDIDATE_ONEIOS=$base; PERF_CANDIDATE_ONEOS=$oldos; PERF_CANDIDATE_XNUHOST=$x; PERF_CANDIDATE_OWNER=$o; CPU0=CONTROLLER_AUTHORIZED_ONLY/" "$f"
}
pin_switch old-switch.sh
cmp old-switch.sh "$old/oneios_switch.sh"
# The physical device has already installed the previous Edge switcher.
# Reconstruct its exact packaged digest using the same pins, rather than
# accepting the old pre-Edge baseline or an arbitrary live script hash.
git -C "$repo/app" show "$previous_edge:switcher/assets/oneios_switch.sh" > previous-edge-switch.sh
pin_switch previous-edge-switch.sh
pin_switch app/switcher/assets/oneios_switch.sh
sed -i "s/pin=ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET/pin=$dex/" app/switcher/assets/oneios_switch.sh
mkdir "$out"
for f in xnuhost oneios-stock-session image-copy oneios_return.sh oneios_sm8850_thermal_cap.sh \
    oneios_sm8850_thermal_takeover_guard.sh native.sha256 \
    sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py sm8850_stock_perf_evidence.py; do
    cp "$old/$f" "$out/"
done
cp app/switcher/assets/oneios_switch.sh "$out/"
cp scripts/phone/framework-stage.sh "$out/stage.sh"
cp runtime/display/build/android/oneios-display.dex "$out/"
cp "$out/native.sha256" "$out/previous-native.sha256"
test "$(grep -Fc '44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced  oneios-display.dex' "$out/native.sha256")" = 1
sed -i "s/^44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced  oneios-display.dex$/$dex  oneios-display.dex/" "$out/native.sha256"
cp scripts/phone/sm8850-stock-edge-install.sh "$out/install.sh"
cp scripts/phone/sm8850-stock-edge-windows.ps1 "$out/run.ps1"
cp scripts/phone/sm8850-stock-follow-windows.ps1 "$out/"
cp "$old/source-revisions.txt" "$out/source-revisions.txt"
printf '%s  oneios_switch.sh\n' "$(sha256sum previous-edge-switch.sh | cut -d' ' -f1)" > "$out/previous-switch.sha256"
cd "$out"
printf 'EDGE_TOOLS_ONEIOS=%s\nEDGE_SWITCHER_ONEOS=%s\nEDGE_PROFILE_ALLOWED=0,1,2\nSTOCK_PANEL_DISPLAY_DEX_SHA256=%s\n' "$rev" "$oneos" "$dex" >> source-revisions.txt
sha256sum image-copy oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh \
    oneios_sm8850_thermal_takeover_guard.sh native.sha256 previous-native.sha256 previous-switch.sha256 stage.sh oneios-display.dex > payload.sha256
for f in oneios_switch.sh stage.sh install.sh; do bash -n "$f"; done
sha256sum xnuhost oneios-stock-session payload.sha256 install.sh run.ps1 sm8850-stock-follow-windows.ps1 \
    sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py \
    sm8850_stock_perf_evidence.py source-revisions.txt > host.sha256
sha256sum -c host.sha256
sha256sum -c payload.sha256
sha256sum -c --ignore-missing native.sha256
echo "EDGE_AB_PACKAGE=PASS KERNEL_BUILD=NONE XNUHOST_BUILD=NONE DISPLAY_DEX_BUILD=PASS DEVICE_ACCESS=NONE"
echo "WINDOWS_PATH=$(wslpath -w "$out")"

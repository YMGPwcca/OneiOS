#!/usr/bin/env bash
# Repeat the physically unconfirmed panel handoff using the exact tested bundle.
# Restore the standard consumed-Data rearm installer, never reuse a consumed clone.
# No native/kernel/DEX compilation; no ADB or old bundle modifications.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
old=$(realpath "$3")
out=$(realpath -m "$4")
test ! -e "$out"
test "$(git -C "$repo" rev-parse FETCH_HEAD)" = "$rev"
oneos=$(git -C "$repo" rev-parse "$rev:app")
prior=195baca64db2f76876a725c79c71c1d2e58ebab7
prior_os=7a6c96417fcdb2bfce3a389ec0954cb17ecfb5ca
base=7066675a0685508b1eeaa7e9e856a53bca3e29e5
base_os=88e44943f3406bc86a2e8c8e69ca7e3fc304c96e
x=3ff98790cf07f7f761a3865b951fa7d19c660125dd6a4dd0ab60b6e9172ddb7a
owner=08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3
k=6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319
dex=8d47d63bb436df0f59dbaff1913ee26e05486c45d97cbc6268e44a7ca45d7585
echo "===== VERIFY EXACT ALREADY INSTALLED DISPLAY HANDOFF ====="
(
    cd "$old"
    sha256sum -c host.sha256
    sha256sum -c payload.sha256
    printf '%s  xnuhost\n%s  oneios-stock-session\n%s  oneios-display.dex\n' "$x" "$owner" "$dex" | sha256sum -c -
    grep -Fx "ONEIOS=$base" source-revisions.txt
    grep -Fx "ONEOS=$base_os" source-revisions.txt
    grep -Fx "EDGE_TOOLS_ONEIOS=$prior" source-revisions.txt
    grep -Fx "EDGE_SWITCHER_ONEOS=$prior_os" source-revisions.txt
    grep -Fx "GUEST_KERNEL_SHA256=$k" source-revisions.txt
    grep -Fx "STOCK_PANEL_DISPLAY_DEX_SHA256=$dex" source-revisions.txt
    grep -Fx 'CPU_PROFILE=default' source-revisions.txt
    grep -Fx "$dex  oneios-display.dex" native.sha256
    sha256sum -c --ignore-missing native.sha256
)
git -C "$repo/app" fetch --no-tags origin feat/sm8850-cpu-hotpath
test "$(git -C "$repo/app" rev-parse FETCH_HEAD)" = "$oneos"
work=$(mktemp -d /tmp/oneios-panel-resume.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
git -C "$repo" archive "$rev" scripts/phone | tar -xf - -C "$work"
mkdir "$work/app"
git -C "$repo/app" archive "$oneos" switcher/assets/oneios_switch.sh tests/test_sm8850_perf_profile.py | tar -xf - -C "$work/app"
cd "$work"
echo "===== OFFLINE EXACT ARTIFACT ADMISSION REGRESSION ====="
python3 app/tests/test_sm8850_perf_profile.py
python3 scripts/phone/test-sm8850-stock-follower.py
python3 scripts/phone/test-sm8850-stock-edge.py
python3 scripts/phone/test-sm8850-stock-panel-reuse.py
bash -n app/switcher/assets/oneios_switch.sh
# Verify every host/device script that will be reused against the new revision.
cmp "$old/stage.sh" scripts/phone/framework-stage.sh
cmp "$old/install.sh" scripts/phone/sm8850-stock-panel-reuse-install.sh
cmp "$old/run.ps1" scripts/phone/sm8850-stock-edge-windows.ps1
git -C "$repo" show "$prior:scripts/phone/sm8850-stock-follow-windows.ps1" > previous-follower.ps1
cmp "$old/sm8850-stock-follow-windows.ps1" previous-follower.ps1
pin_switch() {
    local f=$1
    local ox=edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41
    local oo=aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d
    test "$(grep -Fc "$ox:xnuhost" "$f")" = 1
    test "$(grep -Fc "$oo:oneios-stock-session" "$f")" = 1
    test "$(grep -Fc 'guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET' "$f")" = 1
    test "$(grep -Fc 'pin=ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET' "$f")" = 1
    sed -i "s/$ox:xnuhost/$x:xnuhost/; s/$oo:oneios-stock-session/$owner:oneios-stock-session/; s/guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET/guest_pin=$k/; s/pin=ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET/pin=$dex/" "$f"
    sed -i "s/CPU0=CONTROLLER_AUTHORIZED_ONLY/PERF_CANDIDATE_ONEIOS=$base; PERF_CANDIDATE_ONEOS=$base_os; PERF_CANDIDATE_XNUHOST=$x; PERF_CANDIDATE_OWNER=$owner; CPU0=CONTROLLER_AUTHORIZED_ONLY/" "$f"
}
git -C "$repo/app" show "$prior_os:switcher/assets/oneios_switch.sh" > previous-switch.sh
pin_switch previous-switch.sh
cmp previous-switch.sh "$old/oneios_switch.sh"
pin_switch app/switcher/assets/oneios_switch.sh
cmp previous-switch.sh app/switcher/assets/oneios_switch.sh
grep -Fq 'STOCK_DISPLAY_DEX_ADMISSION=EXACT_EDGE_HANDOFF_PIN' app/switcher/assets/oneios_switch.sh
mkdir "$out"
for f in xnuhost oneios-stock-session oneios-display.dex image-copy \
    oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh \
    native.sha256 previous-native.sha256 stage.sh install.sh run.ps1 \
    sm8850-stock-follow-windows.ps1 sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py \
    sm8850_perf_metrics.py sm8850_stock_perf_evidence.py source-revisions.txt; do
    cp "$old/$f" "$out/"
done
cp app/switcher/assets/oneios_switch.sh "$out/"
cp scripts/phone/sm8850-stock-follow-windows.ps1 "$out/"
cp scripts/phone/sm8850-stock-edge-install.sh "$out/install.sh"
printf '%s  oneios_switch.sh\n' "$(sha256sum previous-switch.sh | cut -d' ' -f1)" > "$out/previous-switch.sha256"
cd "$out"
sed -i "s/^EDGE_TOOLS_ONEIOS=$prior$/EDGE_TOOLS_ONEIOS=$rev/; s/^EDGE_SWITCHER_ONEOS=$prior_os$/EDGE_SWITCHER_ONEOS=$oneos/" source-revisions.txt
sed -i '/^REUSE_UNCLAIMED_FROM_TOKEN=/d; /^REUSE_REARM_ARCHIVE=/d' source-revisions.txt
printf 'PANEL_REPEAT_FROM_ONEIOS=%s\nPANEL_REPEAT_FROM_ONEOS=%s\nAPFS_REARM=REQUIRED\n' "$prior" "$prior_os" >> source-revisions.txt
sha256sum image-copy oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh \
    oneios_sm8850_thermal_takeover_guard.sh native.sha256 previous-native.sha256 previous-switch.sha256 stage.sh oneios-display.dex > payload.sha256
sha256sum xnuhost oneios-stock-session payload.sha256 install.sh run.ps1 sm8850-stock-follow-windows.ps1 \
    sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py \
    sm8850_stock_perf_evidence.py source-revisions.txt > host.sha256
for f in oneios_switch.sh stage.sh install.sh; do bash -n "$f"; done
sha256sum -c host.sha256
sha256sum -c payload.sha256
sha256sum -c --ignore-missing native.sha256
echo "PANEL_REPEAT_PACKAGE=PASS KERNEL_BUILD=NONE XNUHOST_BUILD=NONE DISPLAY_DEX_BUILD=NONE DEVICE_ACCESS=NONE"
echo "WINDOWS_PATH=$(wslpath -w "$out")"

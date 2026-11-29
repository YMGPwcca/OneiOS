#!/usr/bin/env bash
# Host-only owner fix. Reuse exact installed kernel and native XNUHost.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
old=$(realpath "$3")
out=$(realpath -m "$4")
test ! -e "$out"
test "$(git -C "$repo" rev-parse FETCH_HEAD)" = "$rev"
oneos=$(git -C "$repo" rev-parse "$rev:app")
branch=feat/sm8850-cpu-hotpath
x=10bf658e4e9e14e0d156c1b7090ab4953c352c4a1c6d20e465e038aeba8eb0c0
old_o=018f3a934c6f3dadfab5984a8f3b70c77aecab4ffc7d6e21a3410f371e5ff5be
k=5e1557562611066752c5c3fd6051b0c7ccb762fe8e899d77413275d85f8b279b
(cd "$old"; sha256sum -c host.sha256; sha256sum -c payload.sha256;
 printf '%s  xnuhost\n%s  oneios-stock-session\n' "$x" "$old_o" | sha256sum -c -
 grep -Fx "GUEST_KERNEL_SHA256=$k" source-revisions.txt
 grep -Fx "CPU_PROFILE=default" source-revisions.txt
 grep -Fx 'ONEIOS=5d5ed36bdeda829da95c0bf1017b4c156c7c4d93' source-revisions.txt
 grep -Fx 'ONEOS=8797bf9f73ea8c079cff9599cea02534340c0ffe' source-revisions.txt
)
(cd "$old/../kernel"; sha256sum -c SHA256SUMS; printf '%s  kernel.kc\n' "$k" | sha256sum -c -)
git -C "$repo/app" fetch --no-tags origin "$branch"
test "$(git -C "$repo/app" rev-parse FETCH_HEAD)" = "$oneos"
work=$(mktemp -d /tmp/oneios-guest-cpu-owner.XXXXXX)
echo "SOURCE_EXPORT=$work"
git -C "$repo" archive "$rev" | tar -xf - -C "$work"
mkdir -p "$work/app"
git -C "$repo/app" archive "$oneos" | tar -xf - -C "$work/app"
cd "$work"
echo "===== STOCK OWNER GUEST CPU ADMISSION REGRESSION ====="
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -O2 -I runtime/xnuhost/src \
    runtime/xnuhost/tests/test_stock_owner_profile.c -o "$work/test-owner-profile"
"$work/test-owner-profile"
python3 app/tests/test_sm8850_perf_profile.py
echo "===== LOCAL OWNER E2E / ARM64 BUILD ONLY ====="
JOBS="${JOBS:-8}" bash scripts/phone/sm8850-stock-session-e2e-local-ci.sh --owner-no-xnuhost
new="$work/runtime/xnuhost/build/android/oneios-stock-session"
o=$(sha256sum "$new" | cut -d' ' -f1)
test "$o" != "$old_o"
grep -aFq 'STOCK_OWNER_GUEST_CPU_PROFILE=1' "$new"
mkdir "$out"
for f in xnuhost image-copy oneios_return.sh oneios_sm8850_thermal_cap.sh \
    oneios_sm8850_thermal_takeover_guard.sh stage.sh run.ps1 sm8850-stock-follow-windows.ps1 \
    sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py \
    sm8850_stock_perf_evidence.py; do cp "$old/$f" "$out/"; done
cp "$new" "$out/oneios-stock-session"
cp scripts/phone/sm8850-stock-cpu-install.sh "$out/install.sh"
cp app/switcher/assets/oneios_switch.sh "$out/"
cd "$out"
# Current installed manifest = previous candidate's NEW manifest.
# Only the owner digest changes.
cp "$old/native.sha256" previous-native.sha256
test "$(wc -l < previous-native.sha256)" = 6
grep -Fx "$x  xnuhost" previous-native.sha256
grep -Fx "$old_o  oneios-stock-session" previous-native.sha256
sed "s/^$old_o  oneios-stock-session$/$o  oneios-stock-session/" previous-native.sha256 > native.sha256
sha256sum -c --ignore-missing native.sha256
source_x=edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41
source_o=aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d
test "$(grep -Fc "$source_x:xnuhost" oneios_switch.sh)" = 1
test "$(grep -Fc "$source_o:oneios-stock-session" oneios_switch.sh)" = 1
test "$(grep -Fc 'guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET' oneios_switch.sh)" = 1
sed -i "s/$source_x:xnuhost/$x:xnuhost/; s/$source_o:oneios-stock-session/$o:oneios-stock-session/; s/guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET/guest_pin=$k/" oneios_switch.sh
sed -i "s/CPU0=CONTROLLER_AUTHORIZED_ONLY/PERF_CANDIDATE_ONEIOS=$rev; PERF_CANDIDATE_ONEOS=$oneos; PERF_CANDIDATE_XNUHOST=$x; PERF_CANDIDATE_OWNER=$o; CPU0=CONTROLLER_AUTHORIZED_ONLY/" oneios_switch.sh
sed -e "s/^ONEIOS=.*/ONEIOS=$rev/" -e "s/^ONEOS=.*/ONEOS=$oneos/" "$old/source-revisions.txt" > source-revisions.txt
printf 'XNUHOST_SOURCE_ONEIOS=5d5ed36bdeda829da95c0bf1017b4c156c7c4d93\nGUEST_KERNEL_SOURCE_ONEIOS=5d5ed36bdeda829da95c0bf1017b4c156c7c4d93\nOWNER_SOURCE_ONEIOS=%s\n' "$rev" >> source-revisions.txt
sha256sum xnuhost oneios-stock-session image-copy oneios_switch.sh oneios_return.sh \
    oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh \
    previous-native.sha256 native.sha256 stage.sh > payload.sha256
for f in oneios_switch.sh stage.sh install.sh; do bash -n "$f"; done
sha256sum payload.sha256 install.sh run.ps1 sm8850-stock-follow-windows.ps1 \
    sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py \
    sm8850_stock_perf_evidence.py source-revisions.txt > host.sha256
sha256sum -c host.sha256
sha256sum -c payload.sha256
echo "GUEST_CPU_OWNER_PACKAGE=PASS XNUHOST_BUILD=NONE GUEST_KERNEL_BUILD=NONE DEVICE_ACCESS=NONE"
echo "XNUHOST_SHA256=$x"
echo "OWNER_SHA256=$o"
echo "GUEST_KERNEL_SHA256=$k"
echo "WINDOWS_PATH=$(wslpath -w "$out")"

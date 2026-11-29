#!/usr/bin/env bash
# Consolidated host-only candidate build; no ADB or phone access.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
R=$PWD
OUT=$1
ONEIOS=$2
ONEOS=$3
OLD=$(realpath "$4")
test -d "$OUT" && test -z "$(ls -A "$OUT")"
D=$(realpath "$OUT")
export NDK="${ANDROID_NDK_ROOT:-${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}}"
export ANDROID_NDK_ROOT="$NDK"
export ASAN_OPTIONS=detect_leaks=0
test -x "$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang"
test -f external/virglrenderer/src/drm/drm2kgsl/drm2kgsl_renderer.c
JOBS="${JOBS:-8}"
# Reuse the exact owner from the last observed candidate, not a rebuild.
(cd "$OLD"; sha256sum -c host.sha256; sha256sum -c payload.sha256;
 sha256sum -c <<'HASH'
10bf658e4e9e14e0d156c1b7090ab4953c352c4a1c6d20e465e038aeba8eb0c0  xnuhost
08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3  oneios-stock-session
HASH
)
echo "===== LOCAL CPU REGRESSION / ARM64 ====="
python3 app/tests/test_sm8850_perf_profile.py
python3 scripts/phone/test-sm8850-perf-phase-a.py
make -C runtime/xnuhost -j"$JOBS" NDK="$NDK" test
make -C runtime/loader build/host/test_loader
(cd runtime/loader; build/host/test_loader)
python3 scripts/phone/test-sm8850-stock-perf-evidence.py
python3 scripts/phone/test-sm8850-stock-follower.py
python3 scripts/phone/test-sm8850-perf-phase-a.py \
    PhaseA.test_active_vs_all_and_budget_totals \
    PhaseA.test_legacy_and_empty_do_not_invent_active_metrics \
    PhaseA.test_partial_or_invalid_budget_not_in_denominator \
    PhaseA.test_cpu_merged_prefix_and_non_10_second_window \
    PhaseA.test_archive_identity_and_legacy_metadata \
    PhaseA.test_placement_evidence_does_not_pool_cumulative_values
JOBS="$JOBS" bash scripts/phone/sm8850-stock-session-e2e-local-ci.sh --owner-only
test "$(cat runtime/xnuhost/build/android/gpu3d.mode)" = drm2kgsl
cp runtime/xnuhost/build/android/xnuhost "$D/"
cp "$OLD/oneios-stock-session" "$D/"
grep -aFq 'SM8850_CPU_PROFILE_ABI=2' "$D/xnuhost"
grep -aFq 'STOCK_OWNER_GUEST_CPU_PROFILE=1' "$D/oneios-stock-session"
grep -aFq 'perf-timer-coalesce:' "$D/xnuhost"
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang" \
  -std=c11 -Wall -Wextra -Werror -O2 scripts/phone/framework-image-copy.c -o "$D/image-copy"
for f in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh; do
    cp "$R/app/switcher/assets/$f" "$D/"
done
cp scripts/phone/framework-stage.sh "$D/stage.sh"
cp scripts/phone/sm8850-stock-cpu-install.sh "$D/install.sh"
cp scripts/phone/sm8850-stock-cpu-windows.ps1 "$D/run.ps1"
for f in sm8850-stock-follow-windows.ps1 sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py sm8850_stock_perf_evidence.py; do
    cp "scripts/phone/$f" "$D/"
done
cd "$D"
cat > previous-native.sha256 <<'HASH'
10bf658e4e9e14e0d156c1b7090ab4953c352c4a1c6d20e465e038aeba8eb0c0  xnuhost
08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3  oneios-stock-session
b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c  oneios-display
44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced  oneios-display.dex
62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6  liboneios-display.so
527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f  thermalctl
HASH
X=$(sha256sum xnuhost | cut -d' ' -f1)
O=$(sha256sum oneios-stock-session | cut -d' ' -f1)
test "$O" = 08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3
for sha in "$X" "$O"; do
    test "${#sha}" = 64
    case "$sha" in *[!0-9a-f]*) exit 2 ;; esac
done
# Generate exactly two candidate hash substitutions after local CI.
# All six admission pins and the current-boot manifest remain enforced.
old_x=edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41
old_o=aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d
test "$(grep -Fc "$old_x:xnuhost" oneios_switch.sh)" = 1
test "$(grep -Fc "$old_o:oneios-stock-session" oneios_switch.sh)" = 1
sed -i "s/$old_x:xnuhost/$X:xnuhost/; s/$old_o:oneios-stock-session/$O:oneios-stock-session/" oneios_switch.sh
sed -i "s/CPU0=CONTROLLER_AUTHORIZED_ONLY/PERF_CANDIDATE_ONEIOS=$ONEIOS; PERF_CANDIDATE_ONEOS=$ONEOS; PERF_CANDIDATE_XNUHOST=$X; PERF_CANDIDATE_OWNER=$O; CPU0=CONTROLLER_AUTHORIZED_ONLY/" oneios_switch.sh
guest_pin=${ONEIOS_GUEST_KERNEL_SHA256:-}
if [ -n "$guest_pin" ]; then
    test "${#guest_pin}" = 64
    case "$guest_pin" in *[!0-9a-f]*) exit 2 ;; esac
    test "$(grep -Fc 'guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET' oneios_switch.sh)" = 1
    sed -i "s/guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET/guest_pin=$guest_pin/" oneios_switch.sh
fi
sha256sum xnuhost oneios-stock-session > native.sha256
tail -n +3 previous-native.sha256 >> native.sha256
sha256sum -c --ignore-missing native.sha256
printf 'ONEIOS=%s\nONEOS=%s\nVIRGLRENDERER=7e17c8e814e963912fc1e4e737137a31b5efa027\nPROFILE=180s-stock-ui-v1-perf-frame\nCPU_PROFILE_ABI=2\nCPU_PROFILE=default\n' "$ONEIOS" "$ONEOS" > source-revisions.txt
if [ -n "$guest_pin" ]; then printf 'GUEST_KERNEL_SHA256=%s\n' "$guest_pin" >> source-revisions.txt; fi
sha256sum xnuhost oneios-stock-session image-copy oneios_switch.sh oneios_return.sh \
    oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh \
    previous-native.sha256 native.sha256 stage.sh > payload.sha256
for f in oneios_switch.sh stage.sh install.sh; do bash -n "$f"; done
sha256sum payload.sha256 install.sh run.ps1 sm8850-stock-follow-windows.ps1 \
  sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py \
  sm8850_stock_perf_evidence.py source-revisions.txt > host.sha256
echo "STOCK_PERF_PACKAGE=PASS DEVICE_ACCESS=NONE"
echo "XNUHOST_SHA256=$X"
echo "OWNER_SHA256=$O"
WIN_PATH=$(wslpath -w "$D")
echo "WINDOWS_PATH=$WIN_PATH"
if [ -x /mnt/c/Windows/System32/clip.exe ]; then
    printf '%s' "$WIN_PATH" | timeout -k 1s 3s /mnt/c/Windows/System32/clip.exe || true
fi

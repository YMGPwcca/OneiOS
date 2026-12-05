#!/system/bin/sh
# On-device candidate staging preparation. This is NOT a read-only probe and
# must be run only after separate owner authorization. It verifies the actual
# installed control, refreshes the boot-bound thermal manifest through the
# existing framework-stage transaction, preserves rollback, and runs the
# read-only Edge recovery preflight. It never rearms Data, launches a guest,
# stops Framework, changes admission or changes thermal/CPU policy.
set -eu
incoming=$(cd "$(dirname "$0")" && pwd)
stage=/data/adb/oneios-m3q-framework
test "$(id -u)" = 0
test "$(getenforce)" = Enforcing
test "$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)" = SM-S948B:m3q:SM8850
test "$(getprop ro.build.fingerprint)" = samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys
test "$(getprop sys.boot_completed)" = 1
test "$(getprop init.svc.zygote)" = running
test "$(getprop init.svc.zygote_next)" = running
test -n "$(pidof system_server)"
test -z "$(pidof xnuhost oneios-stock-session 2>/dev/null || true)"
test -f "$stage/data.consumed"
test "$(stat -c '%u:%a:%h' "$stage/data.consumed")" = 0:600:1
test "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s
test -f "$stage/image/kernel.kc"
test -f "$stage/image/kernel.kc.gpuaddon"
test -f "$stage/image/kernel.kc.trustcache"
# The installed Edge profile is part of the control contract; do not let a
# candidate stage silently change it.
test "$(cat "$stage/control/framework.edge-spill" 2>/dev/null)" = 0
test "$(cat "$stage/control/framework.own-presence" 2>/dev/null)" = 1
test "$(cat "$stage/control/framework.cpu-profile" 2>/dev/null)" = default
test "$(cat "$stage/control/framework.stock-profile" 2>/dev/null)" = ui-v1
test "$(cat "$stage/control/framework.duration" 2>/dev/null)" = 180
test "$(cat "$stage/control/framework.perf-profile" 2>/dev/null)" = frame
test -f "$incoming/payload.sha256"
cd "$incoming"
sha256sum -c payload.sha256
# The current installed runtime, switch and return must be the exact export.
(cd "$stage/runtime"; sha256sum -c "$incoming/previous-native.sha256")
(cd "$stage"; sha256sum -c "$incoming/previous-switch.sha256")
(cd "$stage"; sha256sum -c "$incoming/previous-return.sha256")
# Preserve the current recovery helpers byte-for-byte in the incoming
# transaction. framework-stage.sh refuses a changed watchdog and archives
# all replaced scripts/manifests under .rollback.
for f in oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh oneios-watchdog; do
    test -f "$stage/$f" && test ! -L "$stage/$f"
    cp -p "$stage/$f" "$incoming/$f"
done
test -x "$incoming/stage.sh"
# refresh-stock-runtime rebuilds thermal.guard.manifest for the *current*
# boot from the phone's actual junction zones and preserves the old scripts,
# runtime and manifest in .rollback. It does not rearm Data.
/system/bin/sh "$incoming/stage.sh" "$incoming" refresh-stock-runtime
# Verify the new manifest and candidate runtime without touching Data.
boot=$(cat /proc/sys/kernel/random/boot_id)
test "$(awk 'NR==1 {print $2}' "$stage/thermal.guard.manifest")" = "$boot"
test "$(stat -c '%u:%a' "$stage/thermal.guard.manifest")" = 0:600
(cd "$stage/runtime"; sha256sum -c "$incoming/candidate-native.sha256")
test "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_switch.sh" | cut -d' ' -f1)"
test "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_return.sh" | cut -d' ' -f1)"
test -f "$stage/.rollback"
echo "CANDIDATE_STAGE=PREPARED"
echo "THERMAL_MANIFEST_BOOT=$boot"
echo "DATA=CONSUMED_UNCHANGED"
echo "ROLLBACK_DIR=$stage/.rollback"
echo "LIVE_FRAMEWORK_STOP=NO"
echo "REARM=NOT_RUN"
# Read-only recovery preflight with the exact installed Edge profile.
/system/bin/sh "$stage/oneios_switch.sh" --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0
echo "RECOVERY_PREFLIGHT=PASS"

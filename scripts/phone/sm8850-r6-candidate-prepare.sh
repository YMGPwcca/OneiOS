#!/system/bin/sh
# On-device candidate staging preparation. Run only from a root-owned,
# mode-0700 copy made by the bootstrap; this is not a read-only probe and
# must be separately authorized. It verifies the installed control, creates
# a mixed R6 runtime transaction (xnuhost + owner only), refreshes the
# current boot manifest through framework-stage.sh, preserves rollback, and
# runs the read-only Edge preflight. It never rearms Data or launches a guest.
set -eu
incoming=$(cd "$(dirname "$0")" && pwd)
stage=${ONEIOS_TEST_STAGE:-/data/adb/oneios-m3q-framework}
uid=${ONEIOS_TEST_UID:-0}
shbin=${ONEIOS_TEST_SHELL:-/system/bin/sh}
expect_kernel=${ONEIOS_TEST_CONTROL_KERNEL:-4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b}
expect_addon=${ONEIOS_TEST_CONTROL_ADDON:-1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c}
expect_trustcache=${ONEIOS_TEST_CONTROL_TRUSTCACHE:-cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88}
expect_xnuhost=${ONEIOS_TEST_CANDIDATE_XNUHOST:-ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4}
expect_owner=${ONEIOS_TEST_CANDIDATE_OWNER:-eed7b40dbc875f636cfbcfbcf7fac2ac5905c5b611e57c52b8f49fb9dba93349}
[ "$(id -u)" = "$uid" ]
[ "$(getenforce)" = Enforcing ]
[ "$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)" = SM-S948B:m3q:SM8850 ]
[ "$(getprop ro.build.fingerprint)" = samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys ]
[ "$(getprop sys.boot_completed)" = 1 ]
[ "$(getprop init.svc.zygote)" = running ]
[ "$(getprop init.svc.zygote_next)" = running ]
[ -n "$(pidof system_server)" ]
[ -z "$(pidof xnuhost oneios-stock-session 2>/dev/null || true)" ]
[ -f "$stage/data.consumed" ]
[ "$(stat -c '%u:%a:%h' "$stage/data.consumed")" = "$uid:600:1" ]
[ "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s ]
[ -f "$stage/image/kernel.kc" ]
[ -f "$stage/image/kernel.kc.gpuaddon" ]
[ -f "$stage/image/kernel.kc.trustcache" ]
[ "$(sha256sum "$stage/image/kernel.kc" | cut -d' ' -f1)" = "$expect_kernel" ]
[ "$(sha256sum "$stage/image/kernel.kc.gpuaddon" | cut -d' ' -f1)" = "$expect_addon" ]
[ "$(sha256sum "$stage/image/kernel.kc.trustcache" | cut -d' ' -f1)" = "$expect_trustcache" ]
# Preserve the installed Edge profile contract.
[ "$(cat "$stage/control/framework.edge-spill" 2>/dev/null)" = 0 ]
[ "$(cat "$stage/control/framework.own-presence" 2>/dev/null)" = 1 ]
[ "$(cat "$stage/control/framework.cpu-profile" 2>/dev/null)" = default ]
[ "$(cat "$stage/control/framework.stock-profile" 2>/dev/null)" = ui-v1 ]
[ "$(cat "$stage/control/framework.duration" 2>/dev/null)" = 180 ]
[ "$(cat "$stage/control/framework.perf-profile" 2>/dev/null)" = frame ]
# The incoming directory and every executable staging file must be trusted.
[ ! -L "$incoming" ] && [ "$(stat -c '%u:%a' "$incoming")" = "$uid:700" ]
for f in prepare.sh stage.sh oneios_switch.sh oneios_return.sh; do
    [ -f "$incoming/$f" ] && [ ! -L "$incoming/$f" ] &&
        [ "$(stat -c '%u:%a' "$incoming/$f")" = "$uid:700" ]
done
for f in native/xnuhost native/oneios-stock-session; do
    [ -f "$incoming/$f" ] && [ ! -L "$incoming/$f" ] &&
        [ "$(stat -c '%u:%a' "$incoming/$f")" = "$uid:700" ]
done
[ -f "$incoming/payload.sha256" ]
(cd "$incoming" && sha256sum -c payload.sha256 >/dev/null)
[ -f "$incoming/previous-native.sha256" ]
[ -f "$incoming/candidate-native.sha256" ]
[ -f "$incoming/native.sha256" ]
[ "$(wc -l < "$incoming/previous-native.sha256")" = 6 ]
[ "$(wc -l < "$incoming/candidate-native.sha256")" = 6 ]
[ "$(wc -l < "$incoming/native.sha256")" = 6 ]
cmp -s "$incoming/native.sha256" "$incoming/candidate-native.sha256"
# Verify current installed native/switch/return from stage/runtime/bin and
# stage, not from stage/runtime.
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/previous-native.sha256")
(cd "$stage" && sha256sum -c "$incoming/previous-switch.sha256")
(cd "$stage" && sha256sum -c "$incoming/previous-return.sha256")
if [ -e "$stage/.rollback" ] || [ -L "$stage/.rollback" ]; then
    [ -d "$stage/.rollback" ] && [ ! -L "$stage/.rollback" ] &&
        [ "$(stat -c '%u:%a' "$stage/.rollback")" = "$uid:700" ]
fi
# The stage transaction replaces only xnuhost and the stock owner. Verify
# the six-line native.sha256 and the two uploaded binaries before any write.
candidate_native() { awk -v n="$1" '$2 == n && length($1) == 64 {print $1}' "$incoming/native.sha256"; }
[ "$(candidate_native xnuhost)" = "$expect_xnuhost" ]
[ "$(candidate_native oneios-stock-session)" = "$expect_owner" ]
for name in oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    [ "$(candidate_native "$name")" = "$(awk -v n="$name" '$2 == n && length($1) == 64 {print $1}' "$incoming/previous-native.sha256")" ]
done
[ "$(sha256sum "$incoming/native/xnuhost" | cut -d' ' -f1)" = "$(candidate_native xnuhost)" ]
[ "$(sha256sum "$incoming/native/oneios-stock-session" | cut -d' ' -f1)" = "$(candidate_native oneios-stock-session)" ]
grep -aq 'STOCK_GUEST_START=AUTHORIZED_BY_CONTROLLER' "$incoming/native/xnuhost"
grep -aq 'SM8850_STOCK_OWNER_ABI=1' "$incoming/native/oneios-stock-session"
# Preserve the actual installed recovery helpers; never substitute them.
for f in oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh oneios-watchdog; do
    [ -f "$stage/$f" ] && [ ! -L "$stage/$f" ]
    cp -p "$stage/$f" "$incoming/$f"
done
[ -x "$incoming/stage.sh" ] || [ "$(stat -c '%a' "$incoming/stage.sh")" = "$uid:700" ]
# Supported transaction. It rebuilds the current-boot manifest, archives
# the old runtime/scripts/manifest under .rollback and touches no Data.
"$shbin" "$incoming/stage.sh" "$incoming" refresh-stock-runtime
boot=$(cat /proc/sys/kernel/random/boot_id)
[ "$(awk 'NR==1 {print $2}' "$stage/thermal.guard.manifest")" = "$boot" ]
[ "$(stat -c '%u:%a' "$stage/thermal.guard.manifest")" = "$uid:600" ]
[ -d "$stage/.rollback" ] && [ ! -L "$stage/.rollback" ] &&
    [ "$(stat -c '%u:%a' "$stage/.rollback")" = "$uid:700" ]
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/candidate-native.sha256")
for name in oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    [ "$(sha256sum "$stage/runtime/bin/$name" | cut -d' ' -f1)" = "$(candidate_native "$name")" ]
done
[ "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_switch.sh" | cut -d' ' -f1)" ]
[ "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_return.sh" | cut -d' ' -f1)" ]
echo "CANDIDATE_STAGE=PREPARED_MIXED_R6_TWO_FILE"
echo "THERMAL_MANIFEST_BOOT=$boot"
echo "DATA=CONSUMED_UNCHANGED"
echo "ROLLBACK_DIR=$stage/.rollback"
echo "LIVE_FRAMEWORK_STOP=NO"
echo "REARM=NOT_RUN"
"$shbin" "$stage/oneios_switch.sh" --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0
echo "RECOVERY_PREFLIGHT=PASS"

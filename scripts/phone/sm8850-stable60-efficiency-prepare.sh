#!/system/bin/sh
# CPU + verified efficiency candidate staging. Run only from a root-owned,
# mode-0700 copy made by the bootstrap. This transaction replaces xnuhost
# (work-scoped uclamp and current loader ASTC behavior) and
# oneios-stock-session (interactive-v1 CPU policy and deadline-boundary fix),
# keeps the four display/thermal artifacts byte-identical, refreshes the
# current-boot thermal manifest, preserves a rollback archive, and runs the
# read-only stock preflight. No Data rearm, no Framework stop and no launch.
set -eu
incoming=$(cd "$(dirname "$0")" && pwd)
stage=${ONEIOS_TEST_STAGE:-/data/adb/oneios-m3q-framework}
uid=${ONEIOS_TEST_UID:-0}
shbin=${ONEIOS_TEST_SHELL:-/system/bin/sh}
expect_kernel=${ONEIOS_TEST_CONTROL_KERNEL:-4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b}
expect_addon=${ONEIOS_TEST_CONTROL_ADDON:-1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c}
expect_trustcache=${ONEIOS_TEST_CONTROL_TRUSTCACHE:-cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88}
expect_xnuhost_old=${ONEIOS_TEST_CONTROL_XNUHOST:-aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1}
expect_xnuhost_new=${ONEIOS_TEST_CANDIDATE_XNUHOST_HASH:-3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960}
expect_owner_old=${ONEIOS_TEST_CONTROL_OWNER:-7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de}
expect_owner_new=${ONEIOS_TEST_CANDIDATE_OWNER_HASH:-76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35}
expect_display_old=${ONEIOS_TEST_CONTROL_DISPLAY:-b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c}
expect_display_new=${ONEIOS_TEST_CANDIDATE_DISPLAY_HASH:-a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6}
expect_dex=${ONEIOS_TEST_CONTROL_DEX:-5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479}
expect_lib_old=${ONEIOS_TEST_CONTROL_LIB:-62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6}
expect_lib_new=${ONEIOS_TEST_CANDIDATE_LIB_HASH:-c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51}
expect_thermal=${ONEIOS_TEST_CONTROL_THERMAL:-527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f}
expect_prev_switch=${ONEIOS_TEST_PREVIOUS_SWITCH:-e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973}
expect_prev_return=${ONEIOS_TEST_PREVIOUS_RETURN:-b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22}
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
[ "$(cat "$stage/control/framework.edge-spill" 2>/dev/null)" = 0 ]
[ "$(cat "$stage/control/framework.own-presence" 2>/dev/null)" = 1 ]
[ "$(cat "$stage/control/framework.cpu-profile" 2>/dev/null)" = default ]
[ "$(cat "$stage/control/framework.stock-profile" 2>/dev/null)" = ui-v1 ]
[ "$(cat "$stage/control/framework.duration" 2>/dev/null)" = 180 ]
[ "$(cat "$stage/control/framework.perf-profile" 2>/dev/null)" = frame ]
# This transaction is only valid after the corrected A recovery scripts were
# installed and their recovery smoke completed. It never silently starts from
# the older base switch.
[ "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$expect_prev_switch" ]
[ "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$expect_prev_return" ]
[ ! -L "$incoming" ] && [ "$(stat -c '%u:%a' "$incoming")" = "$uid:700" ]
for f in prepare.sh stage.sh oneios_switch.sh oneios_return.sh; do
    [ -f "$incoming/$f" ] && [ ! -L "$incoming/$f" ] &&
        [ "$(stat -c '%u:%a' "$incoming/$f")" = "$uid:700" ]
done
for f in native/xnuhost native/oneios-stock-session native/oneios-display native/liboneios-display.so; do
    [ -f "$incoming/$f" ] && [ ! -L "$incoming/$f" ] &&
        [ "$(stat -c '%u:%a' "$incoming/$f")" = "$uid:700" ]
    done
[ -f "$incoming/payload.sha256" ]
(cd "$incoming" && sha256sum -c payload.sha256 >/dev/null)
# Verify every installed native byte before changing anything.
for entry in \
    "$expect_xnuhost_old:xnuhost" \
    "$expect_owner_old:oneios-stock-session" \
    "$expect_display_old:oneios-display" \
    "$expect_dex:oneios-display.dex" \
    "$expect_lib_old:liboneios-display.so" \
    "$expect_thermal:thermalctl"; do
    want=${entry%%:*}; name=${entry#*:}
    [ -f "$stage/runtime/bin/$name" ] && [ ! -L "$stage/runtime/bin/$name" ]
    [ "$(sha256sum "$stage/runtime/bin/$name" | cut -d' ' -f1)" = "$want" ]
done
[ -f "$stage/runtime.sha256" ] && [ ! -L "$stage/runtime.sha256" ]
[ "$(wc -l < "$stage/runtime.sha256")" = 6 ]
if [ -e "$stage/.rollback" ] || [ -L "$stage/.rollback" ]; then
    [ -d "$stage/.rollback" ] && [ ! -L "$stage/.rollback" ] &&
        [ "$(stat -c '%u:%a' "$stage/.rollback")" = "$uid:700" ]
fi
# Preserve the actual installed helper scripts; never substitute them.
for f in oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh oneios-watchdog; do
    [ -f "$stage/$f" ] && [ ! -L "$stage/$f" ]
    cp -p "$stage/$f" "$incoming/$f"
done
# Prepare the complete six-file input expected by refresh-stock-runtime.
# The new xnuhost and owner come from the reviewed payload.
mkdir -m 700 -p "$incoming/native"
[ "$(sha256sum "$incoming/native/xnuhost" | cut -d' ' -f1)" = "$expect_xnuhost_new" ]
[ "$(sha256sum "$incoming/native/oneios-stock-session" | cut -d' ' -f1)" = "$expect_owner_new" ]
grep -aq 'SM8850_STOCK_OWNER_ABI=1' "$incoming/native/oneios-stock-session"
grep -aq 'STOCK_CPU_POLICY=interactive-v1' "$incoming/native/oneios-stock-session"
grep -aq 'STOCK_RUNTIME_DEADLINE_BOUNDARY=settle' "$incoming/native/oneios-stock-session"
grep -aq 'given to iOS threads, %llu to vCPU threads' "$incoming/native/xnuhost"
true > "$incoming/previous-native.sha256"
true > "$incoming/native.sha256"
for entry in \
    "$expect_xnuhost_old:xnuhost" \
    "$expect_owner_old:oneios-stock-session" \
    "$expect_display_old:oneios-display" \
    "$expect_dex:oneios-display.dex" \
    "$expect_lib_old:liboneios-display.so" \
    "$expect_thermal:thermalctl"; do
    printf '%s  %s\n' "${entry%%:*}" "${entry#*:}" >> "$incoming/previous-native.sha256"
done
for entry in \
    "$expect_xnuhost_new:xnuhost" \
    "$expect_owner_new:oneios-stock-session" \
    "$expect_display_new:oneios-display" \
    "$expect_dex:oneios-display.dex" \
    "$expect_lib_new:liboneios-display.so" \
    "$expect_thermal:thermalctl"; do
    printf '%s  %s\n' "${entry%%:*}" "${entry#*:}" >> "$incoming/native.sha256"
done
cp -p "$incoming/native.sha256" "$incoming/candidate-native.sha256"
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/previous-native.sha256")
"$shbin" "$incoming/stage.sh" "$incoming" refresh-stock-runtime
boot=$(cat /proc/sys/kernel/random/boot_id)
[ "$(awk 'NR==1 {print $2}' "$stage/thermal.guard.manifest")" = "$boot" ]
[ "$(stat -c '%u:%a' "$stage/thermal.guard.manifest")" = "$uid:600" ]
[ -d "$stage/.rollback" ] && [ ! -L "$stage/.rollback" ] &&
    [ "$(stat -c '%u:%a' "$stage/.rollback")" = "$uid:700" ]
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/candidate-native.sha256")
[ "$(sha256sum "$stage/runtime/bin/oneios-display" | cut -d' ' -f1)" = "$expect_display_new" ]
[ "$(sha256sum "$stage/runtime/bin/liboneios-display.so" | cut -d' ' -f1)" = "$expect_lib_new" ]
[ "$(sha256sum "$stage/runtime/bin/oneios-display.dex" | cut -d' ' -f1)" = "$expect_dex" ]
[ "$(sha256sum "$stage/runtime/bin/thermalctl" | cut -d' ' -f1)" = "$expect_thermal" ]
[ "$(sha256sum "$stage/runtime/bin/xnuhost" | cut -d' ' -f1)" = "$expect_xnuhost_new" ]
[ "$(sha256sum "$stage/runtime/bin/oneios-stock-session" | cut -d' ' -f1)" = "$expect_owner_new" ]
[ "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_switch.sh" | cut -d' ' -f1)" ]
[ "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_return.sh" | cut -d' ' -f1)" ]
echo "EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST"
echo "CPU_POLICY=interactive-v1"
echo "EFFICIENCY=work_scoped_uclamp+ahb_present"
echo "EFF_SWITCH_SHA256=$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)"
echo "EFF_RETURN_SHA256=$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)"
echo "EFF_OWNER_SHA256=$(sha256sum "$stage/runtime/bin/oneios-stock-session" | cut -d' ' -f1)"
echo "EFF_XNUHOST_SHA256=$(sha256sum "$stage/runtime/bin/xnuhost" | cut -d' ' -f1)"
echo "EFF_DISPLAY_SHA256=$(sha256sum "$stage/runtime/bin/oneios-display" | cut -d' ' -f1)"
echo "EFF_LIB_SHA256=$(sha256sum "$stage/runtime/bin/liboneios-display.so" | cut -d' ' -f1)"
echo "THERMAL_MANIFEST_BOOT=$boot"
echo "DATA=CONSUMED_UNCHANGED"
echo "ROLLBACK_DIR=$stage/.rollback"
echo "LIVE_FRAMEWORK_STOP=NO"
echo "REARM=NOT_RUN"
"$shbin" "$stage/oneios_switch.sh" --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0
echo "EFF_PREFLIGHT=PASS"

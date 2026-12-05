#!/system/bin/sh
# Corrected Control A recovery/collector overlay. Runs only from a root-owned,
# mode-0700 bootstrap copy. It changes the two recovery scripts and refreshes
# the boot-bound thermal manifest; the six installed native files, kernel,
# GPU addon, trustcache and guest image remain byte-for-byte unchanged.
set -eu
incoming=$(cd "$(dirname "$0")" && pwd)
stage=${ONEIOS_TEST_STAGE:-/data/adb/oneios-m3q-framework}
uid=${ONEIOS_TEST_UID:-0}
shbin=${ONEIOS_TEST_SHELL:-/system/bin/sh}
base_switch=d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644
base_return=34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094
control_kernel=${ONEIOS_TEST_CONTROL_KERNEL:-4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b}
control_addon=${ONEIOS_TEST_CONTROL_ADDON:-1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c}
control_trustcache=${ONEIOS_TEST_CONTROL_TRUSTCACHE:-cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88}
test "$(id -u)" = "$uid"
test "$(getenforce)" = Enforcing
test "$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)" = SM-S948B:m3q:SM8850
test "$(getprop ro.build.fingerprint)" = samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys
test "$(getprop sys.boot_completed)" = 1
test "$(getprop init.svc.zygote)" = running
test "$(getprop init.svc.zygote_next)" = running
test -n "$(pidof system_server)"
test -z "$(pidof xnuhost oneios-stock-session 2>/dev/null || true)"
test -f "$stage/data.consumed"
test "$(stat -c '%u:%a:%h' "$stage/data.consumed")" = "$uid:600:1"
test "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s
test "$(cat "$stage/control/framework.edge-spill")" = 0
test "$(cat "$stage/control/framework.own-presence")" = 1
test "$(cat "$stage/control/framework.cpu-profile")" = default
test "$(cat "$stage/control/framework.stock-profile" 2>/dev/null)" = ui-v1
test "$(cat "$stage/control/framework.duration" 2>/dev/null)" = 180
test "$(cat "$stage/control/framework.perf-profile" 2>/dev/null)" = frame
test -f "$stage/image/kernel.kc" && test -f "$stage/image/kernel.kc.gpuaddon" && test -f "$stage/image/kernel.kc.trustcache"
test "$(sha256sum "$stage/image/kernel.kc" | cut -d' ' -f1)" = "$control_kernel"
test "$(sha256sum "$stage/image/kernel.kc.gpuaddon" | cut -d' ' -f1)" = "$control_addon"
test "$(sha256sum "$stage/image/kernel.kc.trustcache" | cut -d' ' -f1)" = "$control_trustcache"
control_xnuhost=${ONEIOS_TEST_CONTROL_XNUHOST:-aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1}
control_owner=${ONEIOS_TEST_CONTROL_OWNER:-7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de}
control_display=${ONEIOS_TEST_CONTROL_DISPLAY:-b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c}
control_dex=${ONEIOS_TEST_CONTROL_DEX:-5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479}
control_lib=${ONEIOS_TEST_CONTROL_LIB:-62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6}
control_thermal=${ONEIOS_TEST_CONTROL_THERMAL:-527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f}
for entry in \
    "$control_xnuhost:xnuhost" \
    "$control_owner:oneios-stock-session" \
    "$control_display:oneios-display" \
    "$control_dex:oneios-display.dex" \
    "$control_lib:liboneios-display.so" \
    "$control_thermal:thermalctl"; do
    want=${entry%%:*}; name=${entry#*:}
    test "$(sha256sum "$stage/runtime/bin/$name" | cut -d' ' -f1)" = "$want"
done
test "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$base_switch"
test "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$base_return"
# The two incoming scripts are the reviewed correction overlay, not a
# canonical switch with different xnuhost/stock-owner admission pins.
test -f "$incoming/expected-scripts.sha256"
while read -r want path; do
    case "$path" in oneios_switch.sh|oneios_return.sh) ;; *) exit 2 ;; esac
    test -f "$incoming/$path" && test ! -L "$incoming/$path"
    test "$(sha256sum "$incoming/$path" | cut -d' ' -f1)" = "$want"
done < "$incoming/expected-scripts.sha256"
test -f "$incoming/payload.sha256"
test "$(stat -c '%u:%a' "$incoming")" = "$uid:700"
for f in prepare.sh stage.sh; do
    test -f "$incoming/$f" && test ! -L "$incoming/$f"
    test "$(stat -c '%u:%a' "$incoming/$f")" = "$uid:700"
done
(cd "$incoming" && sha256sum -c payload.sha256 >/dev/null)
free_kb=$(df -k "$stage" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
case "$free_kb" in ''|*[!0-9]*) free_kb=0;; esac
[ "$free_kb" -ge 31457280 ] || { echo "STORAGE_RESERVE_REFUSED"; exit 2; }
# Preserve every installed native byte. The four display/thermal files and
# the two stock runtime files are all copied, hashed, then revalidated.
mkdir -m 700 "$incoming/native"
for name in xnuhost oneios-stock-session oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    test -f "$stage/runtime/bin/$name" && test ! -L "$stage/runtime/bin/$name"
    cp -p "$stage/runtime/bin/$name" "$incoming/native/$name"
done
for name in oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh oneios-watchdog; do
    test -f "$stage/$name" && test ! -L "$stage/$name"
    cp -p "$stage/$name" "$incoming/$name"
done
true > "$incoming/previous-native.sha256"
true > "$incoming/native.sha256"
for name in xnuhost oneios-stock-session oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    h=$(sha256sum "$stage/runtime/bin/$name" | cut -d' ' -f1)
    printf '%s  %s\n' "$h" "$name" >> "$incoming/previous-native.sha256"
    printf '%s  %s\n' "$h" "$name" >> "$incoming/native.sha256"
done
cp -p "$incoming/previous-native.sha256" "$incoming/candidate-native.sha256"
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/previous-native.sha256")
"$shbin" "$incoming/stage.sh" "$incoming" refresh-stock-runtime
boot=$(cat /proc/sys/kernel/random/boot_id)
test "$(awk 'NR==1 {print $2}' "$stage/thermal.guard.manifest")" = "$boot"
test "$(stat -c '%u:%a' "$stage/thermal.guard.manifest")" = "$uid:600"
test -d "$stage/.rollback" && test ! -L "$stage/.rollback"
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/candidate-native.sha256")
test "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_switch.sh" | cut -d' ' -f1)"
test "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_return.sh" | cut -d' ' -f1)"
for name in xnuhost oneios-stock-session oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    test "$(sha256sum "$stage/runtime/bin/$name" | cut -d' ' -f1)" = "$(awk -v n="$name" '$2 == n {print $1}' "$incoming/candidate-native.sha256")"
done
echo "A_RECOVERY_OVERLAY=PREPARED"
echo "A_RECOVERY_NATIVE=UNCHANGED"
echo "A_RECOVERY_SWITCH_SHA256=$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)"
echo "A_RECOVERY_RETURN_SHA256=$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)"
echo "THERMAL_MANIFEST_BOOT=$boot"
echo "DATA=CONSUMED_UNCHANGED"
echo "REARM=NOT_RUN"
"$shbin" "$stage/oneios_switch.sh" --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0
echo "A_RECOVERY_PREFLIGHT=PASS"

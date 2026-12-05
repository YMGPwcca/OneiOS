#!/system/bin/sh
# Control A: preserve the exact installed runtime and recovery scripts and
# refresh only the boot-bound manifest through framework-stage.sh. This runs
# from a root-owned 0700 bootstrap copy, never from /data/local/tmp.
set -eu
incoming=$(cd "$(dirname "$0")" && pwd)
stage=/data/adb/oneios-m3q-framework
shbin=${ONEIOS_TEST_SHELL:-/system/bin/sh}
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
test "$(cat "$stage/control/framework.edge-spill")" = 0
test "$(cat "$stage/control/framework.own-presence")" = 1
test "$(cat "$stage/control/framework.cpu-profile")" = default
test "$(cat "$stage/control/framework.stock-profile" 2>/dev/null)" = ui-v1
test "$(cat "$stage/control/framework.duration" 2>/dev/null)" = 180
test "$(cat "$stage/control/framework.perf-profile" 2>/dev/null)" = frame
test -f "$stage/image/kernel.kc" && test -f "$stage/image/kernel.kc.gpuaddon" && test -f "$stage/image/kernel.kc.trustcache"
test "$(sha256sum "$stage/image/kernel.kc" | cut -d' ' -f1)" = 4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b
test "$(sha256sum "$stage/image/kernel.kc.gpuaddon" | cut -d' ' -f1)" = 1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c
test "$(sha256sum "$stage/image/kernel.kc.trustcache" | cut -d' ' -f1)" = cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88
for entry in \
    aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1:xnuhost \
    7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de:oneios-stock-session \
    b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c:oneios-display \
    5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479:oneios-display.dex \
    62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6:liboneios-display.so \
    527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f:thermalctl; do
    want=${entry%%:*}; name=${entry#*:}
    test "$(sha256sum "$stage/runtime/bin/$name" | cut -d' ' -f1)" = "$want"
done
test "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644
test "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = 34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094
# Same 30 GiB reserve plus 64 MiB headroom as framework-stage.sh.
free_kb=$(df -k "$stage" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
case "$free_kb" in ''|*[!0-9]*) free_kb=0;; esac
[ "$free_kb" -ge 31457280 ] || { echo "STORAGE_RESERVE_REFUSED"; exit 2; }
test -f "$incoming/payload.sha256"
test "$(stat -c '%u:%a' "$incoming")" = 0:700
for f in prepare.sh stage.sh; do
    [ -f "$incoming/$f" ] && [ ! -L "$incoming/$f" ] &&
        [ "$(stat -c '%u:%a' "$incoming/$f")" = 0:700 ]
done
(cd "$incoming" && sha256sum -c payload.sha256 >/dev/null)
# Preserve every installed native byte and the recovery helpers.
mkdir -m 700 "$incoming/native"
for name in xnuhost oneios-stock-session oneios-display oneios-display.dex liboneios-display.so thermalctl; do
    test -f "$stage/runtime/bin/$name" && test ! -L "$stage/runtime/bin/$name"
    cp -p "$stage/runtime/bin/$name" "$incoming/native/$name"
done
for name in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh oneios-watchdog; do
    test -f "$stage/$name" && test ! -L "$stage/$name"
    cp -p "$stage/$name" "$incoming/$name"
done
: > "$incoming/previous-native.sha256"
: > "$incoming/native.sha256"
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
test "$(stat -c '%u:%a' "$stage/thermal.guard.manifest")" = 0:600
test -d "$stage/.rollback" && test ! -L "$stage/.rollback"
(cd "$stage/runtime/bin" && sha256sum -c "$incoming/candidate-native.sha256")
test "$(sha256sum "$stage/oneios_switch.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_switch.sh" | cut -d' ' -f1)"
test "$(sha256sum "$stage/oneios_return.sh" | cut -d' ' -f1)" = "$(sha256sum "$incoming/oneios_return.sh" | cut -d' ' -f1)"
echo "CONTROL_A=PREPARED_MANIFEST_REFRESHED"
echo "CONTROL_A_NATIVE=UNCHANGED"
echo "CONTROL_A_RECOVERY_SCRIPTS=UNCHANGED"
echo "THERMAL_MANIFEST_BOOT=$boot"
echo "DATA=CONSUMED_UNCHANGED"
echo "REARM=NOT_RUN"
"$shbin" "$stage/oneios_switch.sh" --framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0
echo "CONTROL_A_PREFLIGHT=PASS"

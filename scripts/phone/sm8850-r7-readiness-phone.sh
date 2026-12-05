#!/system/bin/sh
# Read-only SM8850 readiness probe. Invoked via `su -c '/system/bin/sh -s'` with stdin
# from the host. It only reads properties, /proc, /sys and staged files.
# It never stops Framework, starts a guest, writes stage/control/Data,
# rearms Data, changes admission, or changes thermal/CPU policy.
set -u
S=/data/adb/oneios-m3q-framework
ok=1
block=""
say() { printf '%s\n' "$*"; }
bad() { ok=0; block="${block}${block:+,} $1"; say "BLOCK=$1"; }

say "READINESS_SCOPE=READ_ONLY_DEVICE_INSPECTION"
say "UID=$(id -u)"
[ "$(id -u)" = 0 ] || bad ROOT_NOT_AVAILABLE
say "SELINUX=$(getenforce 2>/dev/null || echo UNKNOWN)"
[ "$(getenforce 2>/dev/null)" = Enforcing ] || bad SELINUX_NOT_ENFORCING
prop() { getprop "$1" 2>/dev/null || true; }
say "MODEL=$(prop ro.product.model)"
say "DEVICE=$(prop ro.product.device)"
say "SOC=$(prop ro.soc.model)"
say "FINGERPRINT=$(prop ro.build.fingerprint)"
say "BOOT_COMPLETED=$(prop sys.boot_completed)"
say "ZYGOTE=$(prop init.svc.zygote)"
say "ZYGOTE_NEXT=$(prop init.svc.zygote_next)"
say "SYSTEM_SERVER_PID=$(pidof system_server 2>/dev/null || echo NONE)"
say "BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo UNKNOWN)"
[ "$(prop sys.boot_completed)" = 1 ] || bad ONE_UI_NOT_BOOT_COMPLETED
[ "$(prop init.svc.zygote)" = running ] || bad ONE_UI_ZYGOTE_NOT_RUNNING
[ "$(prop init.svc.zygote_next)" = running ] || bad ONE_UI_ZYGOTE_NEXT_NOT_RUNNING
[ -n "$(pidof system_server 2>/dev/null)" ] || bad ONE_UI_SYSTEM_SERVER_MISSING
[ "$(prop ro.product.model):$(prop ro.product.device):$(prop ro.soc.model)" = SM-S948B:m3q:SM8850 ] || bad DEVICE_IDENTITY_MISMATCH
[ "$(prop ro.build.fingerprint)" = 'samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys' ] || bad FIRMWARE_NOT_QUALIFIED

if [ -e "$S" ] && [ ! -L "$S" ]; then
    say "STAGE_PRESENT=YES"
    say "STAGE_MODE=$(stat -c '%u:%a' "$S" 2>/dev/null || echo UNKNOWN)"
else
    bad STAGE_MISSING
fi
[ -d "$S/control" ] || bad CONTROL_DIR_MISSING
[ -d "$S/runtime" ] || bad RUNTIME_DIR_MISSING
[ -f "$S/runtime.sha256" ] && [ ! -L "$S/runtime.sha256" ] || bad RUNTIME_MANIFEST_MISSING
[ -f "$S/oneios_switch.sh" ] || bad SWITCH_MISSING
[ -f "$S/oneios_return.sh" ] || bad RETURN_SCRIPT_MISSING
[ -f "$S/oneios-watchdog" ] || bad WATCHDOG_BINARY_MISSING
[ -f "$S/watchdog.qualification" ] || bad WATCHDOG_QUALIFICATION_MISSING
[ -f "$S/thermal.guard.manifest" ] || bad THERMAL_GUARD_MANIFEST_MISSING
[ -f "$S/data.consumed" ] || bad DATA_NOT_CONSUMED
[ -f "$S/data.consumed" ] && say "DATA_CONSUMED_MODE=$(stat -c '%u:%a:%h' "$S/data.consumed" 2>/dev/null || echo UNKNOWN)"
[ -f "$S/control/stopped" ] && say "CONTROL_STOPPED_PRESENT=YES" || say "CONTROL_STOPPED_PRESENT=NO"
[ -f "$S/session/ready" ] && say "SESSION_READY_PRESENT=YES" || say "SESSION_READY_PRESENT=NO"
[ -z "$(pidof xnuhost 2>/dev/null || true)" ] || bad XNUHOST_ALREADY_RUNNING
[ -z "$(pidof oneios-stock-session 2>/dev/null || true)" ] || bad STOCK_OWNER_ALREADY_RUNNING
for base in /dev/cpuctl /sys/fs/cgroup; do
    for leaf in "$base"/oneios_guest.*; do
        [ ! -e "$leaf" ] || bad "EXISTING_GUEST_LEAF=$leaf"
    done
done

if [ -f "$S/thermal.guard.manifest" ]; then
    say "THERMAL_GUARD_BOOT_FIELD=$(awk 'NR==1 {print $2}' "$S/thermal.guard.manifest" 2>/dev/null || echo UNKNOWN)"
    [ "$(awk 'NR==1 {print $2}' "$S/thermal.guard.manifest" 2>/dev/null)" = "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" ] || bad THERMAL_GUARD_NOT_CURRENT_BOOT
fi
if [ -f "$S/watchdog.qualification" ]; then
    say "WATCHDOG_QUALIFICATION=$(stat -c '%u:%a' "$S/watchdog.qualification" 2>/dev/null || echo UNKNOWN) SHA256=$(sha256sum "$S/watchdog.qualification" 2>/dev/null | cut -d' ' -f1 || echo UNKNOWN)"
fi
for f in oneios_switch.sh oneios_return.sh oneios-watchdog; do
    [ -f "$S/$f" ] && say "RECOVERY_FILE=$f SHA256=$(sha256sum "$S/$f" 2>/dev/null | cut -d' ' -f1 || echo UNKNOWN)"
done
[ -d "$S/runtime" ] && {
    cd "$S/runtime" || bad RUNTIME_DIR_UNREADABLE
    if [ -f "$S/runtime.sha256" ]; then
        if sha256sum -c "$S/runtime.sha256" >/dev/null 2>&1; then
            say "RUNTIME_SHA256_CHECK=PASS"
        else
            bad RUNTIME_SHA256_CHECK_FAILED
        fi
    fi
}
control_xnuhost=edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41
control_owner=aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d
control_display=b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c
control_dex=44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced
control_lib=62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6
control_thermal=527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f
for entry in \
    "$control_xnuhost:xnuhost" "$control_owner:oneios-stock-session" \
    "$control_display:oneios-display" "$control_dex:oneios-display.dex" \
    "$control_lib:liboneios-display.so" "$control_thermal:thermalctl"; do
    want=${entry%%:*}; name=${entry#*:}
    if [ -f "$S/runtime/bin/$name" ]; then
        actual=$(sha256sum "$S/runtime/bin/$name" | cut -d' ' -f1)
        say "SIX_$name=$actual"
        [ "$actual" = "$want" ] || bad "SIX_NOT_CONTROL_$name"
    else
        bad "SIX_MISSING_$name"
    fi
done
for entry in \
    6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319:image/kernel.kc:kernel \
    7ee34201d95d2b4d2a04f9acad7f8c31a1dd983409fa1fb34e57141955ea0a65:image/kernel.kc.gpuaddon:gpuaddon \
    7b69dcc3b31adf376c51d4c9ac4330417bfeed34ee321fa852c1482a59855e02:image/kernel.kc.trustcache:trustcache; do
    want=${entry%%:*}; rest=${entry#*:}; path=${rest%%:*}; label=${rest#*:}
    if [ -f "$S/$path" ]; then
        actual=$(sha256sum "$S/$path" | cut -d' ' -f1)
        case "$label" in
            kernel) up=KERNEL ;;
            gpuaddon) up=GPU_ADDON ;;
            trustcache) up=GPU_TRUSTCACHE ;;
            *) up=IMAGE ;;
        esac
        say "IMAGE_${up}_SHA256=$actual"
        [ "$actual" = "$want" ] || bad "IMAGE_${up}_NOT_CONTROL"
    else
        case "$label" in
            kernel) up=KERNEL ;;
            gpuaddon) up=GPU_ADDON ;;
            trustcache) up=GPU_TRUSTCACHE ;;
            *) up=IMAGE ;;
        esac
        bad "IMAGE_${up}_MISSING"
    fi
done

say "DATA_FREE_KB=$(df -k /data 2>/dev/null | awk 'NR==2 {print $4}' || echo UNKNOWN)"
say "DATA_INODES_FREE=$(df -i /data 2>/dev/null | awk 'NR==2 {print $4}' || echo UNKNOWN)"
say "CPU_ONLINE=$(cat /sys/devices/system/cpu/online 2>/dev/null || echo UNKNOWN)"
say "CPU_PRESSURE=/proc/pressure/cpu $(cat /proc/pressure/cpu 2>/dev/null | tr '\n' ';' || echo UNKNOWN)"
say "MEM_AVAILABLE_KB=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo UNKNOWN)"
max_t=0; max_z=
for z in /sys/class/thermal/thermal_zone*; do
    [ -r "$z/temp" ] || continue
    t=$(cat "$z/temp" 2>/dev/null) || continue
    case "$t" in ''|*[!0-9-]*) continue;; esac
    [ "$t" -gt "$max_t" ] && { max_t=$t; max_z=$(cat "$z/type" 2>/dev/null || basename "$z"); }
done
say "MAX_THERMAL_ZONE=$max_z"
say "MAX_THERMAL_TEMP=$max_t"
[ -r /sys/class/power_supply/battery/temp ] && say "BATTERY_TEMP=$(cat /sys/class/power_supply/battery/temp 2>/dev/null || echo UNKNOWN)"
[ -r /sys/class/power_supply/battery/capacity ] && say "BATTERY_CAPACITY=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null || echo UNKNOWN)"
[ "$max_t" -lt 80000 ] || bad THERMAL_ABOVE_80C
free_kb=$(df -k /data 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
case "$free_kb" in ''|*[!0-9]*) free_kb=0;; esac
[ "$free_kb" -ge 2097152 ] || bad STORAGE_BELOW_2GIB

# Report expected control and candidate identities without changing them.
say "EXPECTED_CONTROL_KERNEL=6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319"
say "EXPECTED_CONTROL_GPU_ADDON=7ee34201d95d2b4d2a04f9acad7f8c31a1dd983409fa1fb34e57141955ea0a65"
say "EXPECTED_CONTROL_TRUSTCACHE=7b69dcc3b31adf376c51d4c9ac4330417bfeed34ee321fa852c1482a59855e02"
say "CANDIDATE_PACKAGE=out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
say "CANDIDATE_PACKAGE_SHA256=d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04"
say "CANDIDATE_SELECTOR=OFF_OR_CANDIDATE_SWITCH_ON"
if [ "$ok" = 1 ]; then
    say "READINESS=PASS"
    say "RUNTIME_ONLY_PREFLIGHT=PASS_NO_LIVE_AUTHORIZATION"
    say "PROCEED=YES_ONLY_AFTER_OWNER_AUTHORIZATION"
else
    say "READINESS=BLOCKED"
    say "BLOCKERS=$block"
    say "PROCEED=NO"
fi
[ "$ok" = 1 ]

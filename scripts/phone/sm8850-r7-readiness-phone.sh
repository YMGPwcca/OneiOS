#!/system/bin/sh
# Read-only SM8850 readiness probe. Invoked via `su -c '/system/bin/sh -s'` with stdin
# from the host. It only reads properties, /proc, /sys and staged files.
# It never stops Framework, starts a guest, writes stage/control/Data,
# rearms Data, changes admission, or changes thermal/CPU policy.
set -u
S=/data/adb/oneios-m3q-framework
ok=1
block=""
expected_block=""
say() { printf '%s\n' "$*"; }
bad() { ok=0; block="${block}${block:+,} $1"; say "BLOCK=$1"; }
expected() { expected_block="${expected_block}${expected_block:+,} $1"; say "EXPECTED=$1"; }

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
if [ -f "$S/runtime.sha256" ]; then
    say "RUNTIME_MANIFEST_SHA256=$(sha256sum "$S/runtime.sha256" | cut -d' ' -f1)"
    [ "$(sha256sum "$S/runtime.sha256" | cut -d' ' -f1)" = 045c9be6ee82497e365d5cd00ea6df6226abd3833e7a6e6659e2675fd4fa4a4d ] || bad RUNTIME_MANIFEST_NOT_CONTROL
fi
if [ -f "$S/oneios_switch.sh" ]; then
    sw=$(sha256sum "$S/oneios_switch.sh" | cut -d' ' -f1)
    say "SWITCHER_SHA256=$sw"
    case "$sw" in
        d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644) say SWITCHER_VARIANT=CONTROL_A_BASE ;;
        e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973) say SWITCHER_VARIANT=CONTROL_A_CORRECTED ;;
        *) bad SWITCHER_NOT_APPROVED_CONTROL_A ;;
    esac
fi
if [ -f "$S/oneios_return.sh" ]; then
    ret=$(sha256sum "$S/oneios_return.sh" | cut -d' ' -f1)
    say "RETURN_SHA256=$ret"
    case "$ret" in
        34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094) say RETURN_VARIANT=CONTROL_A_BASE ;;
        b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22) say RETURN_VARIANT=CONTROL_A_CORRECTED ;;
        *) bad RETURN_NOT_APPROVED_CONTROL_A ;;
    esac
fi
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

# BEGIN READINESS_THERMAL_CLASSIFY
if [ -f "$S/thermal.guard.manifest" ]; then
    thermal_boot=$(awk 'NR==1 {print $2}' "$S/thermal.guard.manifest" 2>/dev/null || echo UNKNOWN)
    current_boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo UNKNOWN)
    control_boot=$(cat "$S/control/boot" 2>/dev/null || echo UNKNOWN)
    say "THERMAL_GUARD_BOOT_FIELD=$thermal_boot"
    say "THERMAL_GUARD_ZONE_COUNT=$(awk 'NR==1 {print $3}' "$S/thermal.guard.manifest" 2>/dev/null || echo UNKNOWN)"
    if [ "$thermal_boot" = "$current_boot" ]; then
        say "THERMAL_GUARD_CURRENT_BOOT=YES"
    elif [ "$control_boot" != UNKNOWN ] && [ "$thermal_boot" = "$control_boot" ] && [ "$control_boot" != "$current_boot" ] &&
         [ -z "$(pidof xnuhost oneios-stock-session 2>/dev/null || true)" ]; then
        expected THERMAL_MANIFEST_STALE_EXPECTED_REFRESH
        say "THERMAL_GUARD_STALE_EXPECTED=YES"
    else
        bad THERMAL_GUARD_NOT_CURRENT_BOOT
    fi
fi
# END READINESS_THERMAL_CLASSIFY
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
control_xnuhost=aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1
control_owner=7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de
control_display=b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c
control_dex=5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479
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
    4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b:image/kernel.kc:kernel \
    1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c:image/kernel.kc.gpuaddon:gpuaddon \
    cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88:image/kernel.kc.trustcache:trustcache; do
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

if [ -f "$S/image/manifest.json" ]; then
    say "IMAGE_MANIFEST_SHA256=$(sha256sum "$S/image/manifest.json" | cut -d' ' -f1)"
    grep -q '"build": "24A446"' "$S/image/manifest.json" 2>/dev/null || bad IMAGE_BUILD_NOT_24A446
    grep -q '"device": "iPhone18,2"' "$S/image/manifest.json" 2>/dev/null || bad IMAGE_DEVICE_NOT_IPHONE18_2
else
    bad IMAGE_MANIFEST_MISSING
fi
if [ -f "$S/image.sha256" ]; then
    if (cd "$S/image" && sha256sum -c "$S/image.sha256" >/dev/null 2>&1); then
        say "IMAGE_SHA256_CHECK=PASS"
    else
        bad IMAGE_SHA256_CHECK_FAILED
    fi
else
    bad IMAGE_SHA256_MISSING
fi

say "DATA_FREE_KB=$(df -k /data 2>/dev/null | awk 'NR==2 {print $4}' || echo UNKNOWN)"
say "DATA_INODES_FREE=$(df -i /data 2>/dev/null | awk 'NR==2 {print $4}' || echo UNKNOWN)"
say "CPU_ONLINE=$(cat /sys/devices/system/cpu/online 2>/dev/null || echo UNKNOWN)"
say "CPU_PRESSURE=/proc/pressure/cpu $(cat /proc/pressure/cpu 2>/dev/null | tr '\n' ';' || echo UNKNOWN)"
say "MEM_AVAILABLE_KB=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo UNKNOWN)"
max_t=0; max_z=
for z in /sys/class/thermal/thermal_zone*; do
    typ=$(cat "$z/type" 2>/dev/null || :)
    case "$typ" in cpu-hw-trip-*) continue ;; esac
    [ -r "$z/temp" ] || continue
    t=$(cat "$z/temp" 2>/dev/null) || continue
    case "$t" in ''|*[!0-9-]*) continue;; esac
    [ "$t" -gt "$max_t" ] && { max_t=$t; max_z=$typ; }
done
say "MAX_THERMAL_ZONE=$max_z"
say "MAX_THERMAL_TEMP=$max_t"
[ -r /sys/class/power_supply/battery/temp ] && say "BATTERY_TEMP=$(cat /sys/class/power_supply/battery/temp 2>/dev/null || echo UNKNOWN)"
[ -r /sys/class/power_supply/battery/capacity ] && say "BATTERY_CAPACITY=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null || echo UNKNOWN)"
[ "$max_t" -lt 80000 ] || bad THERMAL_ABOVE_80C
free_kb=$(df -k /data 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
case "$free_kb" in ''|*[!0-9]*) free_kb=0;; esac
# Same 30 GiB reserve plus 64 MiB headroom as framework-stage.sh.
[ "$free_kb" -ge $((31457280 + 65536)) ] || bad STORAGE_BELOW_CONTROL_RESERVE

# Report expected control and candidate identities without changing them.
say "EXPECTED_CONTROL_KERNEL=4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b"
say "EXPECTED_CONTROL_GPU_ADDON=1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c"
say "EXPECTED_CONTROL_TRUSTCACHE=cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88"

# The installed control is the Edge profile, not the default startup profile.
edge=$(cat "$S/control/framework.edge-spill" 2>/dev/null || :)
own=$(cat "$S/control/framework.own-presence" 2>/dev/null || :)
cpu=$(cat "$S/control/framework.cpu-profile" 2>/dev/null || :)
stock=$(cat "$S/control/framework.stock-profile" 2>/dev/null || :)
duration=$(cat "$S/control/framework.duration" 2>/dev/null || :)
perf=$(cat "$S/control/framework.perf-profile" 2>/dev/null || :)
say "EDGE_SPILL=$edge"
say "OWN_PRESENCE=$own"
say "CPU_PROFILE=$cpu"
say "STOCK_PROFILE=$stock"
say "DURATION=$duration"
say "PERF_PROFILE=$perf"
[ "$edge:$own:$cpu" = 0:1:default ] || bad EDGE_PROFILE_MISMATCH
[ "$stock" = ui-v1 ] && [ "$duration" = 180 ] && [ "$perf" = frame ] || bad EDGE_STOCK_CONTRACT_MISMATCH

# BEGIN READINESS_RETURN_CLASSIFY
# A reboot return is not automatically a helper failure. A deadline reason is
# retained as deadline evidence, but it is not promoted to strict recovery
# qualification. Only an unrecognized reboot reason is an unexpected blocker.
deadline_evidence=0
generation_bound=0
if [ -f "$S/return.outcome" ]; then
    outcome=$(cat "$S/return.outcome" 2>/dev/null || :)
    say "PRIOR_RETURN_OUTCOME=$outcome"
    case "$outcome" in
        *"generation="*"boot="*) generation_bound=1 ;;
    esac
    case "$outcome" in
        *"reason=framework deadline reached"*|*"framework deadline reached"*)
            deadline_evidence=1 ;;
    esac
    case "$outcome" in
        reboot-*)
            if [ "$deadline_evidence" = 1 ]; then
                say "PRIOR_RETURN_DEADLINE=EVIDENCE_PRESENT"
                say "PRIOR_RETURN_GENERATION_BOUND=$generation_bound"
                if [ "$generation_bound" = 1 ]; then
                    say "PRIOR_RETURN_STRICT_RECOVERY=NO_NOT_INDEPENDENTLY_QUALIFIED"
                else
                    say "PRIOR_RETURN_STRICT_RECOVERY=NO_HISTORICAL_OR_NOT_GENERATION_BOUND"
                fi
            else
                bad PRIOR_RETURN_NOT_DEADLINE_AUTO_RETURN
            fi ;;
        inplace*) ;;
        *) bad PRIOR_RETURN_UNRECOGNIZED ;;
    esac
else
    bad PRIOR_RETURN_OUTCOME_MISSING
fi
if [ -f "$S/return.log" ] && grep -q 'a framework recovery helper exited' "$S/return.log" 2>/dev/null; then
    say "PRIOR_RETURN_HELPER_EXIT=EVIDENCE_PRESENT"
    [ "$deadline_evidence" = 1 ] || bad PRIOR_RETURN_HELPER_EXIT_EVIDENCE
else
    say "PRIOR_RETURN_HELPER_EXIT=EVIDENCE_NOT_FOUND"
fi
# END READINESS_RETURN_CLASSIFY
say "RECOVERY_QUALIFIED=NO"
say "RECOVERY_QUALIFICATION=NOT_ESTABLISHED_PENDING_SEPARATELY_AUTHORIZED_RETURN"

say "CANDIDATE_PACKAGE=out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
say "CANDIDATE_PACKAGE_SHA256=d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04"
say "CANDIDATE_SELECTOR=OFF_OR_CANDIDATE_SWITCH_ON"
if [ "$ok" = 1 ] && [ -z "$expected_block" ]; then
    say "READINESS=PASS"
    say "RUNTIME_ONLY_PREFLIGHT=PASS_NO_LIVE_AUTHORIZATION"
    say "PROCEED=YES_ONLY_AFTER_OWNER_AUTHORIZATION"
elif [ "$ok" = 1 ]; then
    say "READINESS=READY_FOR_EXPECTED_REFRESH"
    say "EXPECTED_BLOCKERS=$expected_block"
    say "RUNTIME_ONLY_PREFLIGHT=PASS_EXPECTED_REFRESH_ONLY"
    say "PROCEED=YES_ONLY_FOR_CONTROL_A_REFRESH_AFTER_OWNER_AUTHORIZATION"
else
    say "READINESS=BLOCKED"
    say "BLOCKERS=$block"
    [ -z "$expected_block" ] || say "EXPECTED_BLOCKERS=$expected_block"
    say "PROCEED=NO"
fi
[ "$ok" = 1 ]

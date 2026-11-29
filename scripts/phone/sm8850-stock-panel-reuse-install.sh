#!/system/bin/sh
set -eu
umask 077
token=$1
expected=$2
profile=$3
own=$4
edge=$5
case "$profile:$own:$edge" in default:1:0|default:1:1|default:1:2) ;; *) exit 2 ;; esac
case "$token" in ''|*[!0-9a-f]*) exit 2 ;; esac
test "${#token}" = 32
src="/data/local/tmp/oneios-first-stock-boot.$token"
stage=/data/adb/oneios-m3q-framework
test "$(id -u)" = 0
test "$(getenforce)" = Enforcing
test "$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)" = SM-S948B:m3q:SM8850
test "$(getprop ro.build.fingerprint)" = samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys
test "$(getprop sys.boot_completed)" = 1
test "$(getprop init.svc.zygote)" = running
test "$(getprop init.svc.zygote_next)" = running
before=$(pidof system_server)
test -n "$before"
test -z "$(pidof xnuhost 2>/dev/null || true)"
test -z "$(pidof oneios-stock-session 2>/dev/null || true)"
test ! -e "$stage/data.consumed"
test ! -L "$stage/data.consumed"
test "$(readlink /proc/$$/ns/mnt)" = "$(readlink /proc/1/ns/mnt)"
for base in /dev/cpuctl /sys/fs/cgroup; do
    for leaf in "$base"/oneios_guest.*; do
        test ! -e "$leaf" || { echo "REFUSE_EXISTING_GUEST_LEAF=$leaf"; exit 3; }
    done
done
# BEGIN EXACT_UNCLAIMED_REUSE
# This resume package is for the exact already-collected pre-stop refusal.
# Never turn an arbitrary unmarked or previously claimed Data into fresh Data.
previous=3c0d81b376e349d8b9766d65c76bdc4e
previous_boot=231926c1-3244-43e0-af11-c91d2f1f1ba0
rearm_archive=consumed.zueHCDk9
private_file() {
    [ -f "$1" ] && [ ! -L "$1" ] &&
        [ "$(stat -c '%u:%a:%h' "$1")" = 0:600:1 ]
}
private_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] &&
        [ "$(stat -c '%u:%a' "$1")" = 0:700 ] &&
        [ "$(realpath "$1")" = "$1" ]
}
verify_prestop() {
    test "$(cat /proc/sys/kernel/random/boot_id)" = "$previous_boot"
    test "$(cat "$stage/control/boot")" = "$previous_boot"
    test "$(cat "$stage/control/framework.launch")" = "$previous"
    test "$(cat "$stage/control/state")" = returned
    test "$(cat "$stage/return.outcome")" = 'inplace 1795958926 One UI was never stopped'
    test "$(cat "$stage/launches/$previous/exit")" = 4
    grep -Fqx 'EDGE_PANEL_STOP_GATE=REFUSED; KEEP_ONEUI_SCREEN_ON' "$stage/launches/$previous/switch.log"
    for f in control/stopped data.consumed session/ready; do
        test ! -e "$stage/$f"
        test ! -L "$stage/$f"
    done
    test -z "$(pidof xnuhost oneios-stock-session oneios-display OneiOSDisplay 2>/dev/null || true)"
}
verify_unclaimed_data() (
    # Same lock contract as stage.sh and switcher; no new lock file.
    test -f "$stage/start.lock"
    test ! -L "$stage/start.lock"
    exec 8<"$stage/start.lock"
    flock -n 0 0<&8
    verify_prestop
    archive="$stage/.retired-data/$rearm_archive"
    private_dir "$stage/.retired-data"
    private_dir "$archive"
    private_file "$archive/data.consumed"
    private_file "$archive/rearm-source.sha256"
    private_dir "$stage/data"
    awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ {bad=1}
         $2=="data.img" {data++}
         $2=="unique-chip-id" {chip++}
         END {exit !(NR==2 && data==1 && chip==1 && !bad)}' "$archive/rearm-source.sha256"
    test -z "$(find "$stage/data" -mindepth 1 -maxdepth 1 ! -name data.img ! -name unique-chip-id -print -quit)"
    for name in data.img unique-chip-id; do
        current="$stage/data/$name"
        seed="/data/local/tmp/oneios-m3q-ios27-bench/data/$name"
        size=8
        [ "$name" != data.img ] || size=8589934592
        private_file "$current"
        test "$(realpath "$current")" = "$current"
        test "$(stat -c %s "$current")" = "$size"
        test -f "$seed"
        test ! -L "$seed"
        test "$(realpath "$seed")" = "$seed"
        test "$(stat -c '%d:%i' "$seed")" != "$(stat -c '%d:%i' "$current")"
    done
    # Compare the untouched clone to the exact archived rearm-source hashes.
    # No clone, deletion, marker removal or change to Data is performed.
    (cd "$stage/data"; sha256sum -c "$archive/rearm-source.sha256")
    verify_prestop
    echo "APFS_UNCLAIMED_REUSE=PASS previous=$previous archive=$rearm_archive"
)
# END EXACT_UNCLAIMED_REUSE
# BEGIN AUX_STARTUP_GATE
# Read-only early rejection using the SAME auxiliary limits as setup_cool.
# This is not a full thermal admission: native severity, CPU/GPU/DDR,
# freshness and controller checks remain exclusively with the stock owner.
read_aux() { cat "$1"; }
check_aux_cool() {
    bat=$(read_aux /sys/class/power_supply/battery/temp) || return 2
    lrp=$(read_aux /sys/class/power_supply/battery/lrp) || return 2
    ap=$(read_aux /sys/class/sec/sec-ap-thermistor/temperature) || return 2
    for value in "$bat" "$lrp" "$ap"; do
        case "$value" in ''|*[!0-9]*) echo 'AUX_STARTUP_SENSOR_INVALID'; return 2 ;; esac
        [ "${#value}" -le 4 ] && [ "$value" -le 1200 ] || { echo 'AUX_STARTUP_SENSOR_INVALID'; return 2; }
    done
    printf 'AUX_STARTUP_SAMPLE battery_dc=%s lrp_dc=%s board_ap_dc=%s\n' "$bat" "$lrp" "$ap"
    if [ "$bat" -ge 340 ] || [ "$lrp" -ge 370 ] || [ "$ap" -ge 450 ]; then
        echo 'AUX_STARTUP_REFUSED: need battery<34C, LRP<37C, AP<45C; no rearm or takeover'
        return 2
    fi
    echo 'AUX_STARTUP_PREFLIGHT=PASS (raw auxiliary readings only; owner still authoritative)'
}
# END AUX_STARTUP_GATE
check_aux_cool
incoming=$(mktemp -d /data/adb/oneios-first-stock-boot.XXXXXXXX)
echo "ROOT_INCOMING=$incoming"
for f in image-copy oneios_switch.sh oneios_return.sh \
    oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh previous-switch.sha256 previous-native.sha256 native.sha256 stage.sh oneios-display.dex payload.sha256; do
    test -f "$src/$f" && test ! -L "$src/$f"
    cp "$src/$f" "$incoming/$f"
done
cd "$incoming"
test "$(sha256sum payload.sha256 | cut -d' ' -f1)" = "$expected"
sha256sum -c payload.sha256
echo "===== VERIFY EXACT INSTALLED VM/SCHED BASELINE ====="
test "$(stat -c '%u:%a' "$stage")" = 0:700
test ! -L "$stage"
verify_prestop
for pending in "$stage"/image.ready.*-pending; do
    test ! -e "$pending" && test ! -L "$pending" || exit 2
done
test "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s
free=$(df -Pk "$stage" | awk 'NR==2 {print $4}')
test "$free" -ge 37748736 || { echo 'STORAGE_REFUSED: at least 36 GiB free required before rearm'; exit 2; }
# Reuse only the exact already installed display candidate.
(cd "$stage/runtime/bin"; sha256sum -c "$incoming/native.sha256")
(cd "$stage/runtime"; sha256sum -c "$stage/runtime.sha256")
sha256sum -c <<'HASH'
6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319  /data/adb/oneios-m3q-framework/image/kernel.kc
3ff98790cf07f7f761a3865b951fa7d19c660125dd6a4dd0ab60b6e9172ddb7a  /data/adb/oneios-m3q-framework/runtime/bin/xnuhost
08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3  /data/adb/oneios-m3q-framework/runtime/bin/oneios-stock-session
7ee34201d95d2b4d2a04f9acad7f8c31a1dd983409fa1fb34e57141955ea0a65  /data/adb/oneios-m3q-framework/image/kernel.kc.gpuaddon
7b69dcc3b31adf376c51d4c9ac4330417bfeed34ee321fa852c1482a59855e02  /data/adb/oneios-m3q-framework/image/kernel.kc.trustcache
HASH
for f in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh oneios-watchdog; do
    test ! -L "$stage/$f"
    test "$(stat -c '%u:%a' "$stage/$f")" = 0:700
done
for f in oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh; do
    cmp -s "$incoming/$f" "$stage/$f"
done
# Only old or already-installed new switcher is admitted.
if ! cmp -s "$incoming/oneios_switch.sh" "$stage/oneios_switch.sh"; then
    (cd "$stage"; sha256sum -c "$incoming/previous-switch.sha256")
fi
cp -p "$stage/oneios-watchdog" .
echo "===== UPDATE SWITCHER ONLY (PRESERVE ROLLBACK) ====="
/system/bin/sh stage.sh "$incoming" upgrade
cmp -s "$incoming/oneios_switch.sh" "$stage/oneios_switch.sh"
echo "EDGE_SWITCHER_UPGRADE=PASS KERNEL_REINSTALL=NONE XNUHOST_REINSTALL=NONE DISPLAY_DEX=UPDATED_OR_EXACT"
(cd "$stage/runtime/bin"; sha256sum -c "$incoming/native.sha256")
(cd "$stage/runtime"; sha256sum -c "$stage/runtime.sha256")
test "$(pidof system_server)" = "$before"
test "$(cat /proc/sys/kernel/random/boot_id)" = "$(awk 'NR==1 {print $2}' "$stage/thermal.guard.manifest")"
echo "===== VERIFY EXACT UNCLAIMED APFS DATA (NO REARM) ====="
verify_unclaimed_data
check_aux_cool
test "$(pidof system_server)" = "$before"
echo "===== FIRST BOOT PREFLIGHT WITH REUSED DATA ====="
set -- --framework-check run 180 stock-ui-v1 perf-frame "cpu-$profile"
set -- "$@" own-presence-1 "edge-spill-$edge"
/system/bin/sh "$stage/oneios_switch.sh" "$@"
check_aux_cool
verify_prestop
echo "FIRST_STOCK_BOOT_PREPARATION=PASS REARM=NONE NATIVE_REINSTALL=NONE"
# Do not launch here. The host explicitly issues the detached launch only
# after this command returns success. No retry or implicit Data deletion.

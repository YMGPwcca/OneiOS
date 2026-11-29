#!/system/bin/sh
set -eu
umask 077
token=$1
expected=$2
profile=$3
own=${4:-0}
case "$profile:$own" in default:0|legacy:0|default:1) ;; *) exit 2 ;; esac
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
test -f "$stage/data.consumed"
test "$(readlink /proc/$$/ns/mnt)" = "$(readlink /proc/1/ns/mnt)"
for base in /dev/cpuctl /sys/fs/cgroup; do
    for leaf in "$base"/oneios_guest.*; do
        test ! -e "$leaf" || { echo "REFUSE_EXISTING_GUEST_LEAF=$leaf"; exit 3; }
    done
done
incoming=$(mktemp -d /data/adb/oneios-first-stock-boot.XXXXXXXX)
echo "ROOT_INCOMING=$incoming"
for f in xnuhost oneios-stock-session image-copy oneios_switch.sh oneios_return.sh \
    oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh previous-native.sha256 native.sha256 stage.sh payload.sha256; do
    test -f "$src/$f" && test ! -L "$src/$f"
    cp "$src/$f" "$incoming/$f"
done
cd "$incoming"
test "$(sha256sum payload.sha256 | cut -d' ' -f1)" = "$expected"
sha256sum -c payload.sha256
echo "===== VERIFY PREVIOUS EXACT RUNTIME ====="
(cd "$stage/runtime/bin"; sha256sum -c "$incoming/previous-native.sha256")
(cd "$stage/runtime"; sha256sum -c "$stage/runtime.sha256")
test "$(stat -c '%u:%a' "$stage/oneios-watchdog")" = 0:700
test ! -L "$stage/oneios-watchdog"
cp -p "$stage/oneios-watchdog" .
mkdir -m 700 native
mv xnuhost oneios-stock-session native/
echo "===== REFRESH EXACT CPU CANDIDATE; SEE NATIVE HASH MANIFEST ====="
/system/bin/sh stage.sh "$incoming" refresh-stock-runtime
(cd "$stage/runtime/bin"; sha256sum -c "$incoming/native.sha256")
(cd "$stage/runtime"; sha256sum -c "$stage/runtime.sha256")
test "$(pidof system_server)" = "$before"
test "$(cat /proc/sys/kernel/random/boot_id)" = "$(awk 'NR==1 {print $2}' "$stage/thermal.guard.manifest")"
echo "===== FIRST BOOT PREFLIGHT BEFORE REARM ====="
set -- --framework-check run 180 stock-ui-v1 perf-frame "cpu-$profile"
[ "$own" = 0 ] || set -- "$@" own-presence-1
/system/bin/sh "$stage/oneios_switch.sh" "$@"
echo "===== REARM DATA (PRESERVE OLD) ====="
/system/bin/sh stage.sh "$incoming" rearm-data
test ! -e "$stage/data.consumed"
test "$(pidof system_server)" = "$before"
(cd "$stage/runtime/bin"; sha256sum -c "$incoming/native.sha256")
echo "===== FIRST BOOT PREFLIGHT AFTER REARM ====="
set -- --framework-check run 180 stock-ui-v1 perf-frame "cpu-$profile"
[ "$own" = 0 ] || set -- "$@" own-presence-1
/system/bin/sh "$stage/oneios_switch.sh" "$@"
echo "FIRST_STOCK_BOOT_PREPARATION=PASS"
# Do not launch here. The host explicitly issues the detached launch only
# after this command returns success. No retry or implicit Data deletion.

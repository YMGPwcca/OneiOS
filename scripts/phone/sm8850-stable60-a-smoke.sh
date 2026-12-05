#!/system/bin/sh
# Bounded Framework-only recovery smoke after corrected Control A is staged.
# It never starts xnuhost or touches APFS Data. The switch owns the mandatory
# 20-second deadline and reboot return.
set -eu
stage=/data/adb/oneios-m3q-framework
token=$1
case "$token" in ''|*[!0-9a-f]*) exit 2 ;; esac
[ "${#token}" = 32 ] || exit 2
[ "$(id -u)" = 0 ] || exit 2
[ "$(getenforce)" = Enforcing ] || exit 2
[ "$(cat "$stage/control/state" 2>/dev/null)" != running ] || exit 2
[ -z "$(pidof xnuhost oneios-stock-session 2>/dev/null || true)" ] || exit 2
mkdir -p "$stage/launches/$token"
bb=/data/adb/ksu/bin/busybox
[ -x "$bb" ] || bb=/data/adb/ap/bin/busybox
[ -x "$bb" ] || exit 2
"$bb" setsid /system/bin/sh -c '
    stage=/data/adb/oneios-m3q-framework
    token=$1
    /system/bin/sh "$stage/oneios_switch.sh" --framework-session reboot-smoke \
        I_ACCEPT_SM8850_FRAMEWORK_TAKEOVER "$token"
    rc=$?
    printf "%s\n" "$rc" > "$stage/launches/$token/exit"
' smoke "$token" </dev/null >"$stage/launches/$token/switch.log" 2>&1 &
echo "SMOKE_REQUESTED=$token"
echo "SMOKE_DURATION=20S_FRAMEWORK_ONLY_MANDATORY_REBOOT"

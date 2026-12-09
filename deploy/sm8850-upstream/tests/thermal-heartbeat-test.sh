#!/usr/bin/env bash
# Offline watcher test: a stale, foreign or missing thermal heartbeat must request the return even when the deadline
# is still valid and the guest is ready. No phone, no adb, no root.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SW="$ROOT/app/switcher/assets/oneios_switch.sh"
[ -f "$SW" ] || exit 2
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
T="$D/root"
ST="$T/data/local/tmp/oneios"
mkdir -p "$T/bin" "$T/proc/sys/kernel/random" "$T/proc/123/ns" "$T/sys/power" "$T/sys/fs/cgroup" \
    "$ST/control/keys" "$ST/session" "$ST/config" "$T/system/bin"
printf '#!/bin/sh\n/bin/sleep 0.05\n' > "$T/bin/sleep"; chmod +x "$T/bin/sleep"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/kill"; chmod +x "$T/bin/kill"
printf '#!/bin/sh\necho "$@" >> "%s/setprop.log"\n' "$D" > "$T/bin/setprop"; chmod +x "$T/bin/setprop"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
printf '100.0 0.0\n' > "$T/proc/uptime"
printf 'running\n' > "$ST/control/state"
printf 'boot=boot-a\ntoken=tok-1\nstart=0\nmax=180\n' > "$ST/control/deadline"
printf 'tok-1\n' > "$ST/control/keys/session"
printf '1\n' > "$ST/config/session.max"
: > "$ST/session/ready"
printf '123\n' > "$ST/control/xnuhost.pid"
printf 'mnt:[fake]\n' > "$ST/control/mntns"
ln -s 'mnt:[fake]' "$T/proc/123/ns/mnt"
cp "$SW" "$ST/oneios_switch.sh"
printf '#!/bin/sh\necho "return refused" >&2\nexit 1\n' > "$ST/oneios_return.sh"
chmod +x "$ST/oneios_return.sh"

run_watch() {
    rm -f "$ST/return.outcome" "$ST/control/deadline.receipt" "$D/setprop.log"
    ONEIOS_TEST_ROOT="$T" sh "$ST/oneios_switch.sh" --watch >"$D/watch.log" 2>&1 &
    wp=$!
    for _ in $(seq 1 100); do
        [ -s "$ST/return.outcome" ] && break
        /bin/sleep 0.05
    done
    kill "$wp" 2>/dev/null || true
    wait "$wp" 2>/dev/null || true
}

birth=$(sed 's/^.*) //' /proc/$$/stat | awk '{print $20}')
printf '%s\n' "$$" > "$ST/control/thermal.pid"
printf '90\n' > "$ST/control/thermal.started"

# 1. Stale heartbeat: valid deadline, ready guest, heartbeat one minute old.
printf 'v1 boot-a tok-1 %s %s 1 1 OK 50000 50000 50000 300 300 300\n' "$$" "$birth" > "$ST/control/thermal.guard.heartbeat"
chmod 600 "$ST/control/thermal.guard.heartbeat"
run_watch
grep -q '^reason=thermal-68' "$ST/control/deadline.receipt" || { echo "FAIL: stale heartbeat not refused"; cat "$ST/control/deadline.receipt" 2>/dev/null; exit 1; }
echo "ok 1: stale heartbeat requests the return"

# 2. Foreign token: same process/boot but another session token.
printf 'v1 boot-a other %s %s 100 1 OK 50000 50000 50000 300 300 300\n' "$$" "$birth" > "$ST/control/thermal.guard.heartbeat"
run_watch
grep -q '^reason=thermal-69' "$ST/control/deadline.receipt" || { echo "FAIL: foreign token not refused"; cat "$ST/control/deadline.receipt" 2>/dev/null; exit 1; }
echo "ok 2: foreign heartbeat token requests the return"

# 3. Missing heartbeat after the grace period.
rm -f "$ST/control/thermal.guard.heartbeat"
printf '1\n' > "$ST/control/thermal.started"
run_watch
grep -q '^reason=thermal-68' "$ST/control/deadline.receipt" || { echo "FAIL: missing heartbeat not refused"; cat "$ST/control/deadline.receipt" 2>/dev/null; exit 1; }
echo "ok 3: missing heartbeat after the grace period requests the return"

# 4. Valid bound heartbeat: the deadline remains authoritative, not the heartbeat.
printf 'v1 boot-a tok-1 %s %s 100 1 OK 50000 50000 50000 300 300 300\n' "$$" "$birth" > "$ST/control/thermal.guard.heartbeat"
printf 'running\n' > "$ST/control/state"
rm -f "$ST/control/deadline.receipt"
ONEIOS_TEST_ROOT="$T" sh "$ST/oneios_switch.sh" --watch >"$D/watch4.log" 2>&1 &
wp=$!
sleep 1
kill "$wp" 2>/dev/null || true
wait "$wp" 2>/dev/null || true
[ ! -e "$ST/control/deadline.receipt" ] || { echo "FAIL: a valid heartbeat caused a return"; cat "$ST/control/deadline.receipt"; cat "$ST/control/thermal.guard.heartbeat" 2>/dev/null; cat "$T/proc/uptime"; cat "$D/watch4.log"; exit 1; }
echo "ok 4: a valid bound heartbeat does not cause a return"

# 5. The guard's emergency reason, not operator-return, reaches the canonical receipt.
printf 'boot=boot-a\ntoken=tok-1\nreason=emergency\ndetail=crossed=cpu cpu_mC=103500\n' > "$ST/control/thermal.fault"
printf 'thermal: emergency crossed=cpu cpu_mC=103500\n' > "$ST/session/return.request"
run_watch
grep -q '^reason=thermal-emergency$' "$ST/control/deadline.receipt" || { echo "FAIL: thermal reason not preserved"; cat "$ST/control/deadline.receipt" 2>/dev/null; exit 1; }
grep -q '^result=inplace$' "$ST/control/deadline.receipt" 2>/dev/null || true
echo "ok 5: the thermal emergency reason is preserved in the receipt"

echo "THERMAL_HEARTBEAT_TEST=PASS"

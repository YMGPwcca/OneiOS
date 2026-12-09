#!/usr/bin/env bash
# Offline watcher test: an expired device deadline, a ready guest and a failing in-place return must still end in the
# reboot fallback, with a generation-bound receipt. No phone, no adb, no host.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SW="$ROOT/app/switcher/assets/oneios_switch.sh"
[ -f "$SW" ] || exit 2
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
T="$D/root"
ST="$T/data/local/tmp/oneios"
mkdir -p "$T/bin" "$T/proc/sys/kernel/random" "$T/proc/123/ns" "$T/sys/power" "$T/sys/fs/cgroup" \
    "$ST/control" "$ST/control/keys" "$ST/session" "$ST/config" "$T/system/bin"
printf '#!/bin/sh\n/bin/sleep 0.05\n' > "$T/bin/sleep"; chmod +x "$T/bin/sleep"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/kill"; chmod +x "$T/bin/kill"
printf '#!/bin/sh\necho "$@" >> "%s/setprop.log"\n' "$D" > "$T/bin/setprop"; chmod +x "$T/bin/setprop"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
printf '100.0 0.0\n' > "$T/proc/uptime"
printf 'running\n' > "$ST/control/state"
printf 'boot=boot-a\ntoken=tok-1\nstart=0\nmax=1\n' > "$ST/control/deadline"
printf 'tok-1\n' > "$ST/control/keys/session"
printf '1\n' > "$ST/config/session.max"
: > "$ST/session/ready"
printf '123\n' > "$ST/control/xnuhost.pid"
printf 'mnt:[fake]\n' > "$ST/control/mntns"
ln -s 'mnt:[fake]' "$T/proc/123/ns/mnt"
cp "$SW" "$ST/oneios_switch.sh"
printf '#!/bin/sh\necho "return refused" >&2\nexit 1\n' > "$ST/oneios_return.sh"
chmod +x "$ST/oneios_return.sh"
ONEIOS_TEST_ROOT="$T" sh "$ST/oneios_switch.sh" --watch >"$D/watch.log" 2>&1 &
wp=$!
for _ in $(seq 1 100); do
    [ -s "$ST/return.outcome" ] && break
    /bin/sleep 0.05
done
kill "$wp" 2>/dev/null || true
wait "$wp" 2>/dev/null || true
grep -q '^failsafe ' "$ST/return.outcome" || { echo "FAIL: no failsafe outcome"; cat "$ST/return.outcome" 2>/dev/null; cat "$D/watch.log"; exit 1; }
grep -q 'reboot,oneios-watcher-failsafe' "$D/setprop.log" || { echo "FAIL: no reboot request"; cat "$D/setprop.log" 2>/dev/null; cat "$D/watch.log"; exit 1; }
grep -q '^reason=deadline-75' "$ST/control/deadline.receipt" || { echo "FAIL: receipt"; cat "$ST/control/deadline.receipt" 2>/dev/null; exit 1; }
grep -q '^token=tok-1' "$ST/control/deadline.receipt" || { echo "FAIL: receipt token"; exit 1; }
echo "ok 1: expired deadline with a ready guest writes deadline-75"
echo "ok 2: a failing in-place return requests the reboot fallback"
echo "WATCHER_RECOVERY_TEST=PASS"

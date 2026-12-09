#!/usr/bin/env bash
# Offline deadline regression: absolute uptime expiry, readiness not extending it, stale boot/token, missing deadline,
# receipt identity. The switch's --deadline-test mode runs the real functions; no phone, no root.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SW="$ROOT/app/switcher/assets/oneios_switch.sh"
[ -f "$SW" ] || { echo "missing $SW"; exit 2; }
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
T="$D/root"
ST="$T/data/local/tmp/oneios"
mkdir -p "$T/bin" "$T/proc/sys/kernel/random" "$ST/control/keys" "$ST/session" "$ST/config"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
printf '100.00 0.00\n' > "$T/proc/uptime"
printf 'tok-1\n' > "$ST/control/keys/session"
cp "$SW" "$ST/oneios_switch.sh"
ONEIOS_TEST_ROOT="$T" sh "$ST/oneios_switch.sh" --deadline-test > "$D/out" 2>&1 ||
    { cat "$D/out"; exit 1; }
grep -q '^DEADLINE_TEST=PASS$' "$D/out" || { cat "$D/out"; exit 1; }
echo 'ok 1: absolute expiry, readiness, late watcher, stale boot/token, missing deadline and receipt'
echo 'DEADLINE_TEST=PASS'

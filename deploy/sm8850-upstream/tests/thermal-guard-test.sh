#!/usr/bin/env bash
# Offline regression tests for the independent SM8850 thermal guard, against a fixture sysfs and a fixture stage.
# Run from the integration checkout: deploy/sm8850-upstream/tests/thermal-guard-test.sh
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SW="$ROOT/app/switcher/assets/oneios_switch.sh"
[ -f "$SW" ] || { echo "missing $SW"; exit 2; }
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
T="$D/root"
mkdir -p "$T/bin" "$T/proc/sys/kernel/random" \
    "$T/sys/class/power_supply/battery" "$T/sys/class/sec/sec-ap-thermistor" \
    "$T/sys/class/thermal/thermal_zone0" "$T/sys/class/thermal/thermal_zone1" "$T/sys/class/thermal/thermal_zone2" \
    "$T/data/local/tmp/oneios/control" "$T/data/local/tmp/oneios/session" "$T/sys/power"
printf '#!/bin/sh\n/bin/sleep 0.2\n' > "$T/bin/sleep"
chmod +x "$T/bin/sleep"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
printf '100.0 0.0\n' > "$T/proc/uptime"
printf 'cpu-0-0\n' > "$T/sys/class/thermal/thermal_zone0/type"
printf '50000\n' > "$T/sys/class/thermal/thermal_zone0/temp"
printf 'gpuss-0\n' > "$T/sys/class/thermal/thermal_zone1/type"
printf '55000\n' > "$T/sys/class/thermal/thermal_zone1/temp"
printf 'ddr\n' > "$T/sys/class/thermal/thermal_zone2/type"
printf '52000\n' > "$T/sys/class/thermal/thermal_zone2/temp"
printf '320\n' > "$T/sys/class/power_supply/battery/temp"
printf '350\n' > "$T/sys/class/power_supply/battery/lrp"
printf '400\n' > "$T/sys/class/sec/sec-ap-thermistor/temperature"
CTL="$T/data/local/tmp/oneios/control"
printf 'boot=boot-a\ntoken=tok-1\nstart=100\nmax=180\n' > "$CTL/deadline"
printf 'running\n' > "$CTL/state"

run_guard() { # <seconds>; leaves its output in $D/guard.log
    ONEIOS_TEST_ROOT="$T" sh "$SW" --thermal-guard >"$D/guard.log" 2>&1 &
    gp=$!
    sleep "$1"
    kill "$gp" 2>/dev/null || true
    wait "$gp" 2>/dev/null || true
}
expect() { # <file> <text>
    grep -q "$2" "$1" || { echo "FAIL: $1 lacks '$2'"; cat "$1" 2>/dev/null; exit 1; }
}

# 1. Normal sensors: no fault.
rm -f "$CTL/thermal.fault" "$CTL/thermal.fault.tmp" "$T/data/local/tmp/oneios/session/return.request"
run_guard 1
[ ! -e "$CTL/thermal.fault" ] || { echo "FAIL: normal sample faulted"; cat "$CTL/thermal.fault"; exit 1; }
HB="$CTL/thermal.guard.heartbeat"
[ -f "$HB" ] && [ ! -L "$HB" ] || { echo "FAIL: no guard heartbeat"; exit 1; }
[ "$(stat -c '%u:%a' "$HB")" = "$(id -u):600" ] || { echo "FAIL: heartbeat trust"; exit 1; }
set -- $(cat "$HB")
[ $# -eq 14 ] && [ "$1" = v1 ] && [ "$2" = boot-a ] && [ "$3" = tok-1 ] && [ "$8" = OK ] ||
    { echo "FAIL: heartbeat format: $*"; exit 1; }
MAX="$CTL/thermal.guard.max"
[ -f "$MAX" ] || { echo "FAIL: no max-sensor diagnostic"; exit 1; }
grep -q 'cpu zone=0 type=cpu-0-0 raw=50000 identity=' "$MAX" || { echo "FAIL: CPU max diagnostic"; cat "$MAX"; exit 1; }
grep -q 'uptime=100' "$MAX" || { echo "FAIL: max diagnostic timestamp"; cat "$MAX"; exit 1; }
echo "ok 1: normal junction/auxiliary sample publishes a bound heartbeat and max-sensor diagnostics"

# 2. Emergency CPU junction: fault + the normal return request.
printf '91000\n' > "$T/sys/class/thermal/thermal_zone0/temp"
run_guard 1
expect "$CTL/thermal.fault" 'reason=emergency'
expect "$CTL/thermal.fault" 'diagnostic='
expect "$T/data/local/tmp/oneios/session/return.request" 'thermal: emergency'
echo "ok 2: 91 C CPU junction faults and requests the return"

# 3. Lost auxiliary sensor: fail closed after three misses.
printf '50000\n' > "$T/sys/class/thermal/thermal_zone0/temp"
rm -f "$T/sys/class/power_supply/battery/temp"
rm -f "$CTL/thermal.fault"
run_guard 1
expect "$CTL/thermal.fault" 'reason=sensor_identity'
echo "ok 3: missing battery sensor fails closed"

# 4. Another boot's token: fail closed before any threshold.
printf '320\n' > "$T/sys/class/power_supply/battery/temp"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
rm -f "$CTL/thermal.fault" "$T/data/local/tmp/oneios/session/return.request"
ONEIOS_TEST_ROOT="$T" sh "$SW" --thermal-guard >"$D/guard4.log" 2>&1 &
gp=$!
sleep 0.5
printf 'boot-b\n' > "$T/proc/sys/kernel/random/boot_id"
sleep 1
kill "$gp" 2>/dev/null || true
wait "$gp" 2>/dev/null || true
expect "$CTL/thermal.fault" 'reason=boot_changed'
echo "ok 4: a foreign boot identity fails closed"

echo "THERMAL_GUARD_TEST=PASS"

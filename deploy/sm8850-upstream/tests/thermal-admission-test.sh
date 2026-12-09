#!/usr/bin/env mksh
# Read-only thermal admission under mksh, using the exact production thermal_scan/thermal_admit functions.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SW="$ROOT/app/switcher/assets/oneios_switch.sh"
[ -f "$SW" ] || { echo "FAIL: no $SW"; exit 1; }
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT HUP INT TERM
T=$D/root
P=$T/proc
mkdir -p "$P/sys/kernel/random" "$T/sys/class/thermal" "$T/sys/class/power_supply/battery" "$T/sys/class/sec/sec-ap-thermistor"
printf 'boot-a\n' > "$P/sys/kernel/random/boot_id"
printf '100.0 0.0\n' > "$P/uptime"
for n in 0 1 2; do mkdir -p "$T/sys/class/thermal/thermal_zone$n"; done
printf 'cpu-0-0\n' > "$T/sys/class/thermal/thermal_zone0/type"
printf '50000\n' > "$T/sys/class/thermal/thermal_zone0/temp"
printf 'gpuss-0\n' > "$T/sys/class/thermal/thermal_zone1/type"
printf '55000\n' > "$T/sys/class/thermal/thermal_zone1/temp"
printf 'ddr\n' > "$T/sys/class/thermal/thermal_zone2/type"
printf '52000\n' > "$T/sys/class/thermal/thermal_zone2/temp"
printf '320\n' > "$T/sys/class/power_supply/battery/temp"
printf '350\n' > "$T/sys/class/power_supply/battery/lrp"
printf '400\n' > "$T/sys/class/sec/sec-ap-thermistor/temperature"
eval "$(sed -n '/^mono_now()/,/^}/p' "$SW")"
eval "$(sed -n '/^thermal_scan()/,/^}/p' "$SW")"
eval "$(sed -n '/^thermal_admit()/,/^}/p' "$SW")"
refuse() { echo "REFUSED: $*"; exit 2; }

out=$(thermal_admit 2>&1) || { echo "FAIL: cool admission refused"; echo "$out"; exit 1; }
echo "$out" | grep -q 'cpu zone=0 type=cpu-0-0 raw=50000 id=' || { echo "FAIL: missing CPU diagnostic"; echo "$out"; exit 1; }
echo "$out" | grep -q 'uptime=100' || { echo "FAIL: missing monotonic timestamp"; echo "$out"; exit 1; }
echo 'ok 1: cool admission records max zone, type, raw value, identity and uptime'

printf '91000\n' > "$T/sys/class/thermal/thermal_zone0/temp"
set +e
out=$(thermal_admit 2>&1); rc=$?
set -e
[ "$rc" = 2 ] || { echo "FAIL: hot CPU admission rc=$rc"; echo "$out"; exit 1; }
echo "$out" | grep -q 'REFUSED: thermal admission: cpu' || { echo "FAIL: hot CPU not refused"; echo "$out"; exit 1; }
echo "$out" | grep -q 'raw=91000' || { echo "FAIL: hot sample not diagnostic"; echo "$out"; exit 1; }
echo 'ok 2: 91 C CPU junction refuses before the framework stop'

printf '50000\n' > "$T/sys/class/thermal/thermal_zone0/temp"
printf '481\n' > "$T/sys/class/power_supply/battery/temp"
set +e
out=$(thermal_admit 2>&1); rc=$?
set -e
[ "$rc" = 2 ] || { echo "FAIL: hot battery admission rc=$rc"; echo "$out"; exit 1; }
echo "$out" | grep -q 'bat' || { echo "FAIL: hot battery not refused"; echo "$out"; exit 1; }
echo 'ok 3: 48.1 C battery auxiliary refuses'

printf '320\n' > "$T/sys/class/power_supply/battery/temp"
rm -f "$T/sys/class/power_supply/battery/temp"
set +e
out=$(thermal_admit 2>&1); rc=$?
set -e
[ "$rc" = 2 ] || { echo "FAIL: missing aux admission rc=$rc"; echo "$out"; exit 1; }
echo "$out" | grep -q 'unreadable or incomplete' || { echo "FAIL: missing aux not fail-closed"; echo "$out"; exit 1; }
echo 'ok 4: an incomplete sensor set fails closed'

echo 'THERMAL_ADMISSION_TEST=PASS'

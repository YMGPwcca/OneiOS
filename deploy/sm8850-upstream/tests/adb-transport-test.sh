#!/usr/bin/env bash
# Offline transport test: oneios-tool's root-script stdin call is admitted by hash through the Windows-adb adapter,
# while exit status and stderr survive; a changed admitted script is refused.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
ADAPTER="$ROOT/deploy/sm8850-upstream/adb-transport.sh"
FAKE="$ROOT/deploy/sm8850-upstream/tests/fake-adb.py"
[ -f "$ADAPTER" ] && [ -f "$FAKE" ] || exit 2
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
mkdir -p "$D/device/data/local/tmp" "$D/tmp"
export FAKE_ADB_ROOT="$D/device" ONEIOS_WINDOWS_ADB="$FAKE" ONEIOS_ADB_TMP="$D/tmp" ONEIOS_ADB_LOCAL_PATHS=1
chmod +x "$FAKE" "$ADAPTER"

printf 'printf "OUT:%s\\n" "$0"\nprintf "ERR\\n" >&2\nexit 7\n' > "$D/script.sh"
set +e
sh "$ADAPTER" shell "su -c 'sh -s'" < "$D/script.sh" > "$D/out" 2> "$D/err"
rc=$?
set -e
[ "$rc" = 7 ] || { echo "FAIL: exit status $rc, expected 7"; cat "$D/out" "$D/err"; exit 1; }
grep -q '^OUT:' "$D/out" || { echo "FAIL: stdout lost"; cat "$D/out"; exit 1; }
grep -q '^ERR$' "$D/err" || { echo "FAIL: stderr lost"; cat "$D/err"; exit 1; }
echo "ok 1: stdin root script runs with stdout/stderr/status"

FAKE_ADB_TAMPER=1 sh "$ADAPTER" shell "su -c 'sh -s'" < "$D/script.sh" > "$D/out2" 2> "$D/err2" && rc=0 || rc=$?
[ "$rc" = 126 ] || { echo "FAIL: tampered script exit $rc"; cat "$D/err2"; exit 1; }
grep -q 'hash changed' "$D/err2" || { echo "FAIL: tampered script not named"; cat "$D/err2"; exit 1; }
echo "ok 2: a changed admitted script is refused"

printf 'echo FORWARDED\n' > "$D/fwd.sh"
out=$(sh "$ADAPTER" shell 'echo FORWARDED')
[ "$out" = FORWARDED ] || { echo "FAIL: non-root shell not forwarded: $out"; exit 1; }
echo "ok 3: non-root adb calls are forwarded unchanged"

printf 'binary-payload\n' > "$D/local.bin"
sh "$ADAPTER" push "$D/local.bin" /data/local/tmp/local.bin
cmp -s "$D/local.bin" "$D/device/data/local/tmp/local.bin" || { echo "FAIL: push was not forwarded"; exit 1; }
echo "ok 4: local push paths are forwarded through the adapter"

echo "ADB_TRANSPORT_TEST=PASS"

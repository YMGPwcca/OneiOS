#!/usr/bin/env bash
# Host-only tests for scripts/phone/control-center.sh; the fake tool never calls adb.
set -eu
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../../.." && pwd)
WRAPPER=$ROOT/scripts/phone/control-center.sh
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
FAKE=$W/oneios-tool
LOG=$W/calls
EXPECTED=$W/expected

cat > "$FAKE" <<'FAKE_TOOL'
#!/bin/sh
printf '%s\0' CALL "$@" >> "$FAKE_TOOL_LOG"
last=
for arg do last=$arg; done
if [ "$last" = return ]; then
  exit "$FAKE_RETURN_STATUS"
fi
exit "$FAKE_RUNNER_STATUS"
FAKE_TOOL
chmod +x "$FAKE"

record() { printf '%s\0' CALL "$@" >> "$EXPECTED"; }
fail() { echo "FAILED: $*" >&2; exit 1; }

run_failure() {
  : > "$LOG"; : > "$EXPECTED"
  if ONEIOS_TOOL=$FAKE FAKE_TOOL_LOG=$LOG FAKE_RUNNER_STATUS=23 FAKE_RETURN_STATUS="$1" \
    "$WRAPPER" --serial 'serial with spaces' --cycles 2 --save 'path with spaces/*.log'; then
    status=0
  else
    status=$?
  fi
  [ "$status" -eq 23 ] || fail "runner exit was replaced by status $status (return status $1)"
  record phone --serial 'serial with spaces' ikernel transitions control-center --cycles 2 --save 'path with spaces/*.log'
  record phone --serial 'serial with spaces' return
  cmp -s "$EXPECTED" "$LOG" || fail "failure case did not preserve exact arguments or request return"
}

run_failure 0
run_failure 9

: > "$LOG"; : > "$EXPECTED"
if ONEIOS_TOOL=$FAKE FAKE_TOOL_LOG=$LOG FAKE_RUNNER_STATUS=0 FAKE_RETURN_STATUS=9 \
  "$WRAPPER" --serial S948B --cycles 1; then
  status=0
else
  status=$?
fi
[ "$status" -eq 0 ] || fail "successful runner exited $status"
record phone --serial S948B ikernel transitions control-center --cycles 1
cmp -s "$EXPECTED" "$LOG" || fail "successful runner unexpectedly requested return or changed arguments"
echo 'Control Center runner wrapper: 3 mocked cases passed'

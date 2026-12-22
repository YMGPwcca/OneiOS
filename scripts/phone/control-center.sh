#!/bin/sh
# Run Control Center transitions in an already-booted session. If the runner fails,
# request a return to One UI, but preserve the runner's original exit status.
#
#   scripts/phone/control-center.sh [--serial SERIAL] [TRANSITION_OPTION...]
#   ONEIOS_TOOL=/path/to/oneios-tool scripts/phone/control-center.sh --cycles 6 --save control-center.log
set -u

usage() {
  echo "usage: $0 [--serial SERIAL] [TRANSITION_OPTION...]" >&2
  exit 2
}

tool=${ONEIOS_TOOL:-oneios-tool}
serial_args=
if [ "${1:-}" = --serial ]; then
  [ "$#" -ge 2 ] && [ -n "$2" ] || usage
  serial=$2
  shift 2
  # Keep serial as a separately quoted argument at both call sites.
  serial_args=--serial
fi

if [ "$serial_args" = --serial ]; then
  "$tool" phone --serial "$serial" ikernel transitions control-center "$@"
else
  "$tool" phone ikernel transitions control-center "$@"
fi
runner_status=$?
[ "$runner_status" -eq 0 ] && exit 0

if [ "$serial_args" = --serial ]; then
  "$tool" phone --serial "$serial" return
else
  "$tool" phone return
fi
exit "$runner_status"

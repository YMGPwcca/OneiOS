#!/usr/bin/env bash
# Exercise the real shell dispatch without opening /dev/input or a phone.
set -Eeuo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
SW="$ROOT/app/switcher/assets/oneios_switch.sh"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
STAGE="$D/stage"
OWNER=$(id -u)
mkdir -p "$STAGE/bin"
# Both functions end with an unindented brace, so extract just those definitions.
for fn in root_only key_event_stream; do
    awk -v fn="$fn" 'index($0, fn "() {")==1 {in_fn=1} in_fn {print} in_fn && /^}$/ {exit}' "$SW"
done > "$D/functions.sh"
. "$D/functions.sh"
getevent() {
    [ "$*" = '-lq /dev/input/event13' ]
    printf '%s\n' LEGACY_READER
}
cat > "$STAGE/bin/oneios-keyevent" <<'SH'
#!/bin/sh
[ "$1" = /dev/input/event13 ] || exit 2
printf '%s\n' 'EV_KEY KEY_VOLUMEUP DOWN'
SH
chmod 0755 "$STAGE/bin/oneios-keyevent"
ONEIOS_KEYEVENT_REQUIRED=1
test "$(key_event_stream /dev/input/event13)" = 'EV_KEY KEY_VOLUMEUP DOWN'
chmod 0777 "$STAGE/bin/oneios-keyevent"
if key_event_stream /dev/input/event13; then echo "accepted unsafe helper" >&2; exit 1; fi
rm "$STAGE/bin/oneios-keyevent"
if key_event_stream /dev/input/event13; then echo "accepted missing required helper" >&2; exit 1; fi
ONEIOS_KEYEVENT_REQUIRED=0
test "$(key_event_stream /dev/input/event13)" = LEGACY_READER
ln -s "$D/missing" "$STAGE/bin/oneios-keyevent"
if key_event_stream /dev/input/event13; then echo "accepted dangling helper link" >&2; exit 1; fi
echo KEYEVENT_DISPATCH_TEST=PASS

#!/system/bin/sh
# Copy an adb-pushed payload into a unique root-owned mode-0700 staging
# directory, verify it, then run prepare.sh from that trusted copy. The
# transaction must never run directly from /data/local/tmp.
set -eu
src=$(cd "$(dirname "$0")" && pwd)
test "$(id -u)" = 0
test "$(getenforce)" = Enforcing
test -f "$src/payload.sha256"
tmp=$(mktemp -d /data/adb/oneios-r6-incoming.XXXXXXXX) || exit 2
chmod 700 "$tmp"
trap 'echo "TRUSTED_INCOMING=$tmp"' EXIT
while read -r hash path; do
    case "$path" in ''|/*|*..*) exit 2 ;; esac
    mkdir -p "$tmp/${path%/*}" 2>/dev/null || true
    test -f "$src/$path" && test ! -L "$src/$path" || exit 2
    cp -p "$src/$path" "$tmp/$path"
done < "$src/payload.sha256"
# Scripts and executable candidate artifacts are mode 0700; data stays 0600.
for f in prepare.sh stage.sh oneios_switch.sh oneios_return.sh native/xnuhost native/oneios-stock-session; do
    [ -e "$tmp/$f" ] && chmod 700 "$tmp/$f"
done
for f in payload.sha256 previous-native.sha256 candidate-native.sha256 native.sha256 \
         previous-switch.sha256 previous-return.sha256 previous-thermal.guard.manifest \
         previous-thermal.sha256 control-image.sha256; do
    [ -e "$tmp/$f" ] && chmod 600 "$tmp/$f"
done
test "$(stat -c '%u:%a' "$tmp")" = 0:700
cd "$tmp"
sha256sum -c payload.sha256 >/dev/null
exec /system/bin/sh "$tmp/prepare.sh"

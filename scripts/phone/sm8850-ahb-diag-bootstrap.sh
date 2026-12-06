#!/system/bin/sh
# Copy the AHB diagnostic bundle from the adb-pushed directory into a unique
# root-owned mode-0700 directory, verify every manifest entry, and print the
# trusted directory for the caller. No Framework, guest, APFS or partition
# operation is performed.
set -eu
src=$(cd "$(dirname "$0")" && pwd)
expected=${1:?expected payload.sha256 hash}
test "$(id -u)" = 0
test "$(getenforce)" = Enforcing
test -f "$src/payload.sha256"
test "$(sha256sum "$src/payload.sha256" | cut -d' ' -f1)" = "$expected"
tmp=$(mktemp -d /data/adb/oneios-ahb-diag.XXXXXXXX) || exit 2
chmod 700 "$tmp"
trap 'echo "AHB_DIAG_DIR=$tmp"' EXIT
cp -p "$src/payload.sha256" "$tmp/payload.sha256"
while read -r hash path; do
    case "$path" in ''|/*|*..*) exit 2 ;; esac
    d=$(dirname "$path")
    [ "$d" = . ] || mkdir -p "$tmp/$d" 2>/dev/null || true
    test -f "$src/$path" && test ! -L "$src/$path" || exit 2
    cp -p "$src/$path" "$tmp/$path"
done < "$src/payload.sha256"
chmod 700 "$tmp/displayctl" "$tmp/oneios-display"
chmod 600 "$tmp/liboneios-display.so" "$tmp/oneios-display.dex" "$tmp/payload.sha256"
test "$(stat -c '%u:%a' "$tmp")" = 0:700
cd "$tmp"
sha256sum -c payload.sha256 >/dev/null
printf 'AHB_DIAG_DIR=%s\n' "$tmp"

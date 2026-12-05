#!/system/bin/sh
# Read the post-reboot recovery logs and emit one SHA256-checked Base64 TAR.
# The archive is built below /data/local/tmp and removed after streaming; no
# stage, APFS Data, admission or thermal file is written.
set -eu
stage=/data/adb/oneios-m3q-framework
token=$1
case "$token" in ''|*[!0-9a-f]*) exit 2 ;; esac
[ "${#token}" = 32 ] || exit 2
[ "$(id -u)" = 0 ] || exit 2
tmp=$(mktemp -d /data/local/tmp/oneios-recovery.XXXXXX) || exit 2
trap 'rm -rf "$tmp"' EXIT
archive=$tmp/device-logs.tar
cd "$stage"
tar -cf "$archive" \
    return.outcome return.log switch.log \
    control session logs launches 2>/dev/null || true
[ -s "$archive" ] || exit 2
sha=$(sha256sum "$archive" | cut -d' ' -f1)
printf 'ARCHIVE_SHA256=%s\n' "$sha"
printf 'ARCHIVE_BYTES=%s\n' "$(stat -c %s "$archive")"
printf 'ARCHIVE_B64_BEGIN\n'
base64 "$archive"
printf '\nARCHIVE_B64_END\n'

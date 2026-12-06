#!/usr/bin/env bash
# Offline migration/rollback test against a representative AHB1 fixture. No root, no phone.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
MIG="$ROOT/deploy/sm8850-upstream/migrate-ahb1.sh"
[ -f "$MIG" ] || exit 2
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
T="$D/root"
A="$T/data/adb/oneios-m3q-framework"
S="$T/data/local/tmp/oneios"
mkdir -p "$T/proc/sys/kernel/random" "$A/image" "$A/data" "$S" "$T/data/local/tmp"
chmod 700 "$A" "$A/image" "$A/data"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
printf '100.0 0.0\n' > "$T/proc/uptime"
printf 'format=1\nversion=27.0.1\nbuild=24A446\n' > "$A/image.conf"
printf '#!/system/bin/sh\n' > "$A/oneios_switch.sh"; chmod 700 "$A/oneios_switch.sh"
printf 'image data\n' > "$A/image/os.img"
printf 'kernel\n' > "$A/image/kernel.kc"
printf '%s  image/kernel.kc\n' "$(sha256sum "$A/image/kernel.kc" | cut -d' ' -f1)" > "$A/image/kernel.kc.hashes"
printf '{"format":1,"build":"24A446"}\n' > "$A/image/manifest.json"
printf 'addon\n' > "$A/image/kernel.kc.gpuaddon"
( cd "$A" && sha256sum image/os.img image/kernel.kc image/kernel.kc.hashes image/manifest.json image/kernel.kc.gpuaddon > image.sha256 )
( cd "$A" && for f in image/os.img image/kernel.kc image/kernel.kc.hashes image/manifest.json image/kernel.kc.gpuaddon; do
    printf '%s  %s\n' "$(stat -c '%d:%i:%s:%Y' "$f")" "${f#image/}" >> image.ids
  done )
dd if=/dev/zero of="$A/data/data.img" bs=1024 count=1024 status=none
printf 'chip\n' > "$A/data/unique-chip-id"
printf 'old stage\n' > "$S/marker"
chmod 700 "$S"

export ONEIOS_TEST_ROOT="$T" ONEIOS_AHB1="$A" ONEIOS_STAGE="$S" ONEIOS_ALLOW_ANY_SWITCH=1
sh "$MIG" inventory > "$D/inventory"
grep -q '^MIGRATION_INVENTORY=OK$' "$D/inventory"
echo "ok 1: AHB1 inventory admits the fixture"

sh "$MIG" apply tok-1 > "$D/apply"
grep -q '^MIGRATION=APPLIED token=tok-1$' "$D/apply"
[ -f "$S/marker" ] && { echo "FAIL: the old stage is still live"; exit 1; }
[ -f "$S.pre-migration.tok-1/marker" ] || { echo "FAIL: previous stage not preserved"; exit 1; }
[ "$(stat -c %i "$S/image/os.img")" != "$(stat -c %i "$A/image/os.img")" ] || { echo "FAIL: image inode shared"; exit 1; }
cmp -s "$S/image/os.img" "$A/image/os.img" || { echo "FAIL: image copy differs"; exit 1; }
[ "$(stat -c %i "$S/data/data.img")" != "$(stat -c %i "$A/data/data.img")" ] || { echo "FAIL: Data inode shared"; exit 1; }
cmp -s "$S/data/data.img" "$A/data/data.img" || { echo "FAIL: Data copy differs"; exit 1; }
echo "ok 2: apply publishes a new stage, copies image and Data privately, preserves the old stage"

sh "$MIG" verify > "$D/verify"
grep -q '^MIGRATION_VERIFY=OK$' "$D/verify"
echo "ok 3: the published stage verifies"

sh "$MIG" rollback tok-1 > "$D/rollback"
grep -q '^MIGRATION=ROLLED_BACK token=tok-1$' "$D/rollback"
[ -f "$S/marker" ] || { echo "FAIL: previous stage not restored"; exit 1; }
[ -f "$S.failed.tok-1/image/os.img" ] || { echo "FAIL: migrated stage not preserved"; exit 1; }
[ -f "$A/image/os.img" ] || { echo "FAIL: AHB1 changed"; exit 1; }
echo "ok 4: rollback restores the previous stage and keeps the migrated one"

if ONEIOS_TEST_DROP_PUBLISH=1 sh "$MIG" apply tok-drop >"$D/drop" 2>&1; then echo "FAIL: incomplete publish admitted"; exit 1; fi
grep -q 'previous stage was restored' "$D/drop" || { cat "$D/drop"; exit 1; }
[ -f "$S/marker" ] || { echo "FAIL: previous stage not restored after incomplete publish"; exit 1; }
[ -f "$S.failed.tok-drop/image/os.img" ] || { echo "FAIL: incomplete stage not preserved"; exit 1; }
echo "ok 5: an incomplete publish restores the previous stage"

printf 'format=1\nversion=27.0.1\nbuild=24B156\n' > "$A/image.conf"
if sh "$MIG" apply tok-2 >"$D/refuse" 2>&1; then echo "FAIL: wrong build admitted"; exit 1; fi
grep -q 'MIGRATION REFUSED' "$D/refuse"
[ ! -e "$S.new.tok-2" ] || { echo "FAIL: refused apply left a new stage"; exit 1; }
echo "ok 6: a non-24A446 image set is refused before mutation"

echo "MIGRATION_TEST=PASS"

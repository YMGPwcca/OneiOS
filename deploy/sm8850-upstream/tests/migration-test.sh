#!/usr/bin/env bash
# Offline migration/rollback test against the actual AHB1 inventory (image-relative lists, consumed Data,
# an old upstream stage with no image). No root, no phone.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
MIG="$ROOT/deploy/sm8850-upstream/migrate-ahb1.sh"
MIG_SH=${MIG_SH:-sh}
[ -f "$MIG" ] || exit 2
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
T="$D/root"
A="$T/data/adb/oneios-m3q-framework"
S="$T/data/local/tmp/oneios"
mkdir -p "$T/proc/sys/kernel/random" "$A/image/overlay/userland" "$A/image/trust" "$A/data" "$S/bin" "$T/data/local/tmp"
chmod 700 "$A" "$A/image" "$A/data" "$S" "$S/bin"
printf 'boot-a\n' > "$T/proc/sys/kernel/random/boot_id"
printf '100.0 0.0\n' > "$T/proc/uptime"
printf 'format=1\nversion=27.0.1\nbuild=24A446\n' > "$A/image.conf"
printf '#!/system/bin/sh\n' > "$A/oneios_switch.sh"; chmod 700 "$A/oneios_switch.sh"
for f in app.img app.img.hashes data.seed kernel.kc kernel.kc.gpuaddon kernel.kc.hashes kernel.kc.trustcache manifest.json os.img os.img.hashes systemos.img systemos.img.hashes; do
    printf '%s payload\n' "$f" > "$A/image/$f"
done
for f in overlay/userland/boot-contract.json overlay/userland/owner-trust.json overlay/userland/report.json overlay/userland/report.txt overlay/userland/tweaks.manifest.json overlay/userland/xnuhost.conf trust/app.root_hash trust/app.trustcache trust/os.root_hash trust/static.trustcache trust/system.root_hash trust/system.trustcache; do
    printf '%s payload\n' "$f" > "$A/image/$f"
done
( cd "$A/image" && sha256sum app.img app.img.hashes data.seed kernel.kc kernel.kc.gpuaddon kernel.kc.hashes kernel.kc.trustcache manifest.json os.img os.img.hashes systemos.img systemos.img.hashes overlay/userland/boot-contract.json overlay/userland/owner-trust.json overlay/userland/report.json overlay/userland/report.txt overlay/userland/tweaks.manifest.json overlay/userland/xnuhost.conf trust/app.root_hash trust/app.trustcache trust/os.root_hash trust/static.trustcache trust/system.root_hash trust/system.trustcache > "$A/image.sha256" )
( cd "$A/image" && for f in app.img app.img.hashes data.seed kernel.kc kernel.kc.gpuaddon kernel.kc.hashes kernel.kc.trustcache manifest.json os.img os.img.hashes systemos.img systemos.img.hashes overlay/userland/boot-contract.json overlay/userland/owner-trust.json overlay/userland/report.json overlay/userland/report.txt overlay/userland/tweaks.manifest.json overlay/userland/xnuhost.conf trust/app.root_hash trust/app.trustcache trust/os.root_hash trust/static.trustcache trust/system.root_hash trust/system.trustcache; do
    printf '%s  %s\n' "$(stat -c '%d:%i:%s:%Y' "$f")" "$f" >> "$A/image.ids"
  done )
chmod 600 "$A/image.sha256" "$A/image.ids"
dd if=/dev/zero of="$A/data/data.img" bs=1024 count=1024 status=none
printf 'chipid1\n' > "$A/data/unique-chip-id"
printf '41e05a0e-7488-4005-a3a8-9dd7353d5b56 77c9fe9cc4d84f58b8cea2cbc601ab52\n' > "$A/data.consumed"
chmod 600 "$A/data/data.img" "$A/data/unique-chip-id" "$A/data.consumed"
printf '#!/system/bin/sh\n' > "$S/bin/oneios_root.sh"
printf 'old switch\n' > "$S/oneios_switch.sh"
printf 'version=0.0.0-m3q.local\nformat=1\nsession_abi=1\n' > "$S/runtime.conf"

export ONEIOS_TEST_ROOT="$T" ONEIOS_AHB1="$A" ONEIOS_STAGE="$S" ONEIOS_ALLOW_ANY_SWITCH=1
"$MIG_SH" "$MIG" inventory > "$D/inventory"
grep -q '^MIGRATION_INVENTORY=OK$' "$D/inventory"
grep -q '^IMAGE_FILES=24$' "$D/inventory"
grep -q '^DATA_CONSUMED=41e05a0e-7488-4005-a3a8-9dd7353d5b56 77c9fe9cc4d84f58b8cea2cbc601ab52$' "$D/inventory"
echo "ok 1: actual-layout inventory admits image-relative lists and consumed Data"

"$MIG_SH" "$MIG" apply tok-1 > "$D/apply"
grep -q '^MIGRATION=APPLIED token=tok-1$' "$D/apply"
[ ! -f "$S/image.conf" ] || true
[ -f "$S/image/manifest.json" ] || { echo "FAIL: image not published"; exit 1; }
[ -f "$S/data.consumed" ] || { echo "FAIL: consumed receipt not preserved"; exit 1; }
cmp -s "$S/data.consumed" "$A/data.consumed" || { echo "FAIL: consumed receipt changed"; exit 1; }
[ -f "$S/image/overlay/userland/owner-trust.json" ] || { echo "FAIL: nested sidecar not copied"; exit 1; }
[ "$(stat -c %i "$S/image/kernel.kc")" != "$(stat -c %i "$A/image/kernel.kc")" ] || { echo "FAIL: image inode shared"; exit 1; }
[ "$(awk '$2=="kernel.kc"{print $1}' "$S/image.ids")" = "$(stat -c '%d:%i:%s:%Y' "$S/image/kernel.kc")" ] || { echo "FAIL: image.ids not regenerated"; exit 1; }
grep -q ' kernel.kc$' "$S/image.ids" || { echo "FAIL: prefixed image.ids"; exit 1; }
if grep -q ' image/' "$S/image.ids" "$S/image.sha256"; then echo "FAIL: image/ prefix retained"; exit 1; fi
echo "ok 2: apply copies image/Data privately, preserves the receipt and regenerates ids"

"$MIG_SH" "$MIG" verify > "$D/verify"
grep -q '^MIGRATION_VERIFY=OK$' "$D/verify"
echo "ok 3: the published stage verifies"

"$MIG_SH" "$MIG" rollback tok-1 > "$D/rollback"
grep -q '^MIGRATION=ROLLED_BACK token=tok-1$' "$D/rollback"
[ -f "$S/oneios_switch.sh" ] || { echo "FAIL: previous stage not restored"; exit 1; }
[ -f "$S.failed.tok-1/image/manifest.json" ] || { echo "FAIL: migrated stage not preserved"; exit 1; }
[ -f "$A/image/os.img" ] || { echo "FAIL: AHB1 changed"; exit 1; }
echo "ok 4: rollback restores the previous stage and keeps the migrated one"

if ONEIOS_TEST_DROP_PUBLISH=1 "$MIG_SH" "$MIG" apply tok-drop >"$D/drop" 2>&1; then echo "FAIL: incomplete publish admitted"; exit 1; fi
grep -q 'previous stage was restored' "$D/drop" || { cat "$D/drop"; exit 1; }
[ -f "$S/oneios_switch.sh" ] || { echo "FAIL: previous stage not restored after incomplete publish"; exit 1; }
[ -f "$S.failed.tok-drop/image/os.img" ] || { echo "FAIL: incomplete stage not preserved"; exit 1; }
echo "ok 5: an incomplete publish restores the previous stage"

printf 'format=1\nversion=27.0.1\nbuild=24B156\n' > "$A/image.conf"
if "$MIG_SH" "$MIG" apply tok-2 >"$D/refuse" 2>&1; then echo "FAIL: wrong build admitted"; exit 1; fi
grep -q 'MIGRATION REFUSED' "$D/refuse"
[ ! -e "$S.new.tok-2" ] || { echo "FAIL: refused apply left a new stage"; exit 1; }
echo "ok 6: a non-24A446 image set is refused before mutation"

echo "MIGRATION_TEST=PASS"

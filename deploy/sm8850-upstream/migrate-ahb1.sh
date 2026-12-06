#!/system/bin/sh
# Transactional migration from the physically installed SM8850 AHB1 stage to the upstream OneOS stage.
#   migrate-ahb1.sh inventory
#   migrate-ahb1.sh apply <token>
#   migrate-ahb1.sh rollback <token>
#   migrate-ahb1.sh verify
# The AHB1 stage is never modified: its image files are hard-linked (same filesystem), its Data is copied, and the
# previous /data/local/tmp/oneios is renamed aside. The journal names every path, so a partial publish is recoverable.
# Tests set ONEIOS_TEST_ROOT to a fixture (no root, no props); production requires root and the exact device.
set -u
umask 077
LC_ALL=C; export LC_ALL

T="${ONEIOS_TEST_ROOT:-}"
A="${ONEIOS_AHB1:-$T/data/adb/oneios-m3q-framework}"
S="${ONEIOS_STAGE:-$T/data/local/tmp/oneios}"
TOKEN=${2:-}
J="$S.migration.$TOKEN"
fail() { echo "MIGRATION REFUSED: $*" >&2; exit 2; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
OWNER=0
[ -z "$T" ] || OWNER=$(id -u)
root_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    set -- $(stat -c '%u %a' "$1" 2>/dev/null)
    [ "$1" = "$OWNER" ] || return 1
    [ $((0$2 & 022)) -eq 0 ]
}
hash_of() { sha256sum "$1" | cut -d' ' -f1; }
boot_id() { cat "$T/proc/sys/kernel/random/boot_id" 2>/dev/null; }
uptime_s() { read -r up _ < "$T/proc/uptime" 2>/dev/null; echo "${up%%.*}"; }
free_kb() { df -Pk "$(dirname "$S")" 2>/dev/null | awk 'NR==2 {print $4}'; }

admission() {
    if [ -n "$T" ]; then
        [ "$(id -u)" != 0 ] || fail "the fixture migration is for tests, never as root"
    else
        [ "$(id -u)" = 0 ] || fail "root is required"
        [ "$(getenforce 2>/dev/null)" = Enforcing ] || fail "SELinux is not Enforcing"
        [ "$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)" = SM-S948B:m3q:SM8850 ] ||
            fail "not the supported SM-S948B/m3q/SM8850"
        case "$(getprop ro.build.fingerprint)" in *S948BXXS4BZIG*) ;; *) fail "firmware is not S948BXXS4BZIG" ;; esac
        [ "$(getprop sys.boot_completed)" = 1 ] || fail "One UI boot is not complete"
        [ "$(getprop init.svc.zygote)" = running ] && pidof system_server >/dev/null 2>&1 ||
            fail "One UI framework is not running"
        pidof xnuhost oneios-display OneiOSDisplay >/dev/null 2>&1 && fail "a guest or display helper is running"
        [ -s "$S/control/state" ] && case "$(cat "$S/control/state")" in starting|running|returning) fail "a session is open" ;; esac
    fi
    root_dir "$A" || fail "AHB1 stage is not root-owned without group or other write: $A"
    [ ! -L "$A" ] || fail "AHB1 stage is a symlink"
    for f in image.conf image.sha256 image.ids image/manifest.json data/data.img data/unique-chip-id; do
        [ -f "$A/$f" ] && [ ! -L "$A/$f" ] || fail "AHB1 lacks $f"
    done
    root_dir "$A/image" || fail "AHB1 image directory is not root-owned without group or other write"
    grep -qx 'format=1' "$A/image.conf" && grep -qx 'build=24A446' "$A/image.conf" ||
        fail "AHB1 image.conf is not format 1 / 24A446"
    if [ -z "$T" ] && [ "${ONEIOS_ALLOW_ANY_SWITCH:-0}" != 1 ]; then
        h=$(sha256sum "$A/oneios_switch.sh" 2>/dev/null | cut -d' ' -f1)
        [ "$h" = 9f226c302acbe16ae9193144c85701833793cc6375e720cdd292f495a206ab94 ] ||
            fail "AHB1 switch is not the installed 9f226c30 build (got ${h:-none})"
    fi
    # Image identities and the small sidecar hashes, as the AHB1 kernel upgrade does.
    while read -r identity name; do
        case "$name" in ''|/*|*..*|*[!A-Za-z0-9._/+-]*) fail "unsafe image identity path '$name'" ;; esac
        f="$A/image/$name"
        [ -f "$f" ] && [ ! -L "$f" ] || fail "AHB1 image file missing: $name"
        [ "$(realpath "$f" 2>/dev/null)" = "$f" ] || fail "AHB1 image path resolves outside: $name"
        [ "$(stat -c '%d:%i:%s:%Y' "$f")" = "$identity" ] || fail "AHB1 image identity changed: $name"
    done < "$A/image.ids"
    for name in kernel.kc kernel.kc.hashes manifest.json kernel.kc.gpuaddon; do
        grep -q "  image/$name\$" "$A/image.sha256" || continue
        expected=$(awk -v n="image/$name" '$2==n {print $1}' "$A/image.sha256")
        [ "$expected" = "$(hash_of "$A/image/$name")" ] || fail "AHB1 $name hash mismatch"
    done
    sz=$(stat -c %s "$A/data/data.img" 2>/dev/null)
    is_uint "$sz" && [ "$sz" -gt 0 ] && [ "$sz" -le 17179869184 ] || fail "AHB1 Data size '$sz' is not a 16 GiB-or-less store"
    img_kb=$(du -sk "$A/image" 2>/dev/null | awk '{print $1}')
    is_uint "$img_kb" && [ "$img_kb" -gt 0 ] || fail "cannot size the AHB1 image set"
    free=$(free_kb); is_uint "$free" || fail "cannot read free space"
    need=$(( img_kb + (sz / 1024) + 2097152 ))
    [ "$free" -ge "$need" ] || fail "not enough free space: ${free} KiB, need ${need} KiB for the image and Data copies"
}

inventory() {
    admission
    echo "MIGRATION_INVENTORY=OK"
    echo "AHB1=$A"
    echo "STAGE=$S"
    echo "BOOT=$(boot_id)"
    echo "UPTIME=$(uptime_s)"
    echo "IMAGE_CONF=$(tr '\n' ' ' < "$A/image.conf")"
    echo "DATA_BYTES=$(stat -c %s "$A/data/data.img")"
    echo "DATA_SHA256=$(sha256sum "$A/data/data.img" | cut -d' ' -f1)"
    echo "IMAGE_FILES=$(wc -l < "$A/image.ids")"
    echo "FREE_KB=$(free_kb)"
    [ ! -d "$S" ] || echo "EXISTING_STAGE=$(stat -c '%u:%a' "$S")"
}

apply() {
    [ -n "$TOKEN" ] && [ "$(echo "$TOKEN" | tr -d 'A-Za-z0-9._-')" = "" ] || fail "token"
    admission
    [ ! -e "$S.new.$TOKEN" ] && [ ! -e "$S.pre-migration.$TOKEN" ] || fail "token paths already exist"
    token=$TOKEN
    NEW="$S.new.$token"
    OLD="$S.pre-migration.$token"
    J="$S.migration.$token"
    mkdir -m 700 "$NEW" "$NEW/image" "$NEW/data" "$J" || fail "cannot create the new stage"
    root_dir "$NEW" && root_dir "$NEW/image" && root_dir "$NEW/data" || fail "new stage is not private"
    # Image: private copies. Hard links would share inodes with AHB1, and a later kernel/add-on write through the
    # new stage could then change the preserved installation.
    while read -r identity name; do
        mkdir -p "$(dirname "$NEW/image/$name")" || fail "mkdir image/$name"
        cp -a "$A/image/$name" "$NEW/image/$name" || fail "copy image/$name"
        [ "$(stat -c '%s' "$NEW/image/$name")" = "$(printf '%s' "$identity" | cut -d: -f3)" ] ||
            fail "copied image size changed: $name"
    done < "$A/image.ids"
    for f in image.conf image.sha256 image.ids; do cp -p "$A/$f" "$NEW/$f" || fail "copy $f"; done
    cp "$A/data/data.img" "$NEW/data/data.img" || fail "copy data.img"
    cp -p "$A/data/unique-chip-id" "$NEW/data/unique-chip-id" || fail "copy unique-chip-id"
    chmod 0600 "$NEW/data/data.img" "$NEW/data/unique-chip-id"
    [ "$(stat -c %s "$NEW/data/data.img")" = "$(stat -c %s "$A/data/data.img")" ] || fail "Data copy size changed"
    [ "$(hash_of "$NEW/data/data.img")" = "$(hash_of "$A/data/data.img")" ] || fail "Data copy hash changed"
    # Admission of the published set before it exists: every listed image file hashes.
    ( cd "$NEW" && sha256sum -c image.sha256 >/dev/null 2>&1 ) || fail "new image set does not verify"
    {
        echo "token=$token"
        echo "boot=$(boot_id)"
        echo "uptime=$(uptime_s)"
        echo "ahb1=$A"
        echo "stage=$S"
        echo "new=$NEW"
        echo "old=$OLD"
        echo "data_sha256=$(hash_of "$NEW/data/data.img")"
        echo "image_sha256=$(hash_of "$NEW/image.sha256")"
    } > "$J/journal" || fail "cannot write the journal"
    chmod 0600 "$J/journal"
    sync
    if [ -e "$S" ]; then mv "$S" "$OLD" || fail "cannot set the previous stage aside"; fi
    if ! mv "$NEW" "$S"; then
        [ ! -e "$OLD" ] || mv "$OLD" "$S"
        fail "publishing the new stage failed; the previous stage is back"
    fi
    sync
    if [ -n "$T" ] && [ "${ONEIOS_TEST_DROP_PUBLISH:-0}" = 1 ]; then rm -f "$S/image/manifest.json"; fi
    if [ ! -f "$S/image.conf" ] || [ ! -f "$S/data/data.img" ] || [ ! -f "$S/image/manifest.json" ]; then
        failed="$S.failed.$token"
        [ ! -e "$failed" ] || fail "published stage is incomplete and $failed exists (journal $J/journal)"
        mv "$S" "$failed" 2>/dev/null || fail "published stage is incomplete and cannot be set aside (journal $J/journal)"
        if [ -e "$OLD" ]; then
            mv "$OLD" "$S" || fail "published stage is incomplete; the previous stage is at $OLD"
            fail "published stage is incomplete; the previous stage was restored and the new one is at $failed"
        fi
        fail "published stage is incomplete; no previous stage to restore (new stage at $failed)"
    fi
    echo "MIGRATION=APPLIED token=$token"
    echo "MIGRATION_JOURNAL=$J/journal"
    [ ! -e "$OLD" ] || echo "PREVIOUS_STAGE=$OLD"
}

rollback() {
    [ -n "$TOKEN" ] || fail "token"
    J="$S.migration.$TOKEN"
    [ -f "$J/journal" ] || fail "no journal $J/journal"
    token=$(sed -n 's/^token=//p' "$J/journal" | head -n 1)
    [ "$token" = "$TOKEN" ] || fail "journal token mismatch"
    old=$(sed -n 's/^old=//p' "$J/journal" | head -n 1)
    stage=$(sed -n 's/^stage=//p' "$J/journal" | head -n 1)
    [ "$stage" = "$S" ] || fail "journal names another stage"
    [ -n "$old" ] && [ -d "$old" ] && [ ! -L "$old" ] || fail "the previous stage is missing: $old"
    failed="$S.failed.$TOKEN"
    if [ -e "$S" ]; then
        [ ! -e "$failed" ] || fail "failed-stage name exists: $failed"
        mv "$S" "$failed" || fail "cannot preserve the migrated stage"
    fi
    mv "$old" "$S" || fail "cannot restore the previous stage (it is at $old)"
    sync
    echo "MIGRATION=ROLLED_BACK token=$TOKEN"
    echo "MIGRATED_STAGE_KEPT=$failed"
}

verify() {
    admission
    for f in image.conf image.sha256 image.ids image/manifest.json data/data.img data/unique-chip-id; do
        [ -f "$S/$f" ] && [ ! -L "$S/$f" ] || fail "stage lacks $f"
    done
    ( cd "$S" && sha256sum -c image.sha256 >/dev/null 2>&1 ) || fail "stage image set does not verify"
    grep -qx 'format=1' "$S/image.conf" && grep -qx 'build=24A446' "$S/image.conf" || fail "stage image.conf"
    [ "$(stat -c %s "$S/data/data.img")" -gt 0 ] || fail "stage Data is empty"
    echo "MIGRATION_VERIFY=OK"
}

case "${1:-}" in
    inventory) inventory ;;
    apply) apply ;;
    rollback) rollback ;;
    verify) verify ;;
    *) fail "usage: migrate-ahb1.sh inventory|apply <token>|rollback <token>|verify" ;;
esac

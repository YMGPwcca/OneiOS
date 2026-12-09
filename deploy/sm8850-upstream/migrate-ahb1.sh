#!/system/bin/sh
# Transactional migration from the physically installed SM8850 AHB1 stage to the upstream OneOS stage.
#   migrate-ahb1.sh inventory
#   migrate-ahb1.sh apply <token>
#   migrate-ahb1.sh rollback <token>
#   migrate-ahb1.sh verify
# AHB1 is never modified. The image set and Data are copied privately, image.ids is regenerated from the copies, and
# the consumed-Data receipt is preserved byte for byte. The journal names every path, so a partial publish recovers.
# Tests set ONEIOS_TEST_ROOT to a fixture (no root, no props); production requires root and the exact device.
set -u
umask 077
LC_ALL=C; export LC_ALL

T="${ONEIOS_TEST_ROOT:-}"
A="${ONEIOS_AHB1:-$T/data/adb/oneios-m3q-framework}"
S="${ONEIOS_STAGE:-$T/data/local/tmp/oneios}"
TOKEN=${2:-}
J="$S.migration.$TOKEN"
if [ -n "$T" ]; then
    W=$(mktemp -d "$T/mig.XXXXXX") || { echo "MIGRATION REFUSED: no work directory" >&2; exit 2; }
else
    W="/data/local/tmp/oneios-mig.$$"
    rm -rf "$W" && mkdir -m 700 "$W" || { echo "MIGRATION REFUSED: no private work directory" >&2; exit 2; }
fi
trap 'rm -rf "$W"' EXIT
fail() { echo "MIGRATION REFUSED: $*" >&2; exit 2; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
required_kb() { # <image_kb> <data_bytes>: image + rounded-up Data KiB + 2 GiB reserve
    awk -v i="$1" -v b="$2" 'BEGIN {
        if (i !~ /^[0-9]+$/ || b !~ /^[0-9]+$/) exit 1;
        printf "%.0f\n", i + int((b + 1023) / 1024) + 2097152
    }'
}
space_ok() { # <free_kb> <need_kb>: compare without shell integer overflow
    awk -v f="$1" -v n="$2" 'BEGIN {
        if (f !~ /^[0-9]+$/ || n !~ /^[0-9]+$/) exit 1;
        if (f + 0 >= n + 0) exit 0;
        exit 1
    }'
}
OWNER=0
[ -z "$T" ] || OWNER=$(id -u)
root_dir() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    set -- $(stat -c '%u %a' "$1" 2>/dev/null)
    [ $# -eq 2 ] || return 1
    [ "$1" = "$OWNER" ] || return 1
    mode=$2
    case "$mode" in
        0[0-7][0-7][0-7]) mode=${mode#0} ;;
        [0-7][0-7][0-7]) ;;
        *) return 1 ;;
    esac
    group=${mode%?}; group=${group#?}
    other=${mode#??}
    case "$group$other" in *[2367]*) return 1 ;; esac
    return 0
}
private_file() {
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    set -- $(stat -c '%u %a %h' "$1" 2>/dev/null)
    [ "$1" = "$OWNER" ] && [ "$2" = 600 ] && [ "$3" = 1 ]
}
hash_of() { sha256sum "$1" | cut -d' ' -f1; }
boot_id() { cat "$T/proc/sys/kernel/random/boot_id" 2>/dev/null; }
uptime_s() { read -r up _ < "$T/proc/uptime" 2>/dev/null; echo "${up%%.*}"; }
free_kb() { df -Pk "$(dirname "$S")" 2>/dev/null | awk 'NR==2 {print $4}'; }

# The actual AHB1 lists name files relative to image/ (the upstream check_list contract). Older fixtures may carry
# the image/ prefix; normalize both forms into a scratch copy and refuse anything else.
norm_sha() {
    awk 'NF == 2 && length($1) == 64 && $1 ~ /^[0-9a-f]+$/ {
        n=$2; sub(/^image\//, "", n);
        if (n == "" || n ~ /^\// || n ~ /(^|\/)\.\.(\/|$)/ || n ~ /[^A-Za-z0-9._+\/-]/) bad=1;
        else print $1 "  " n;
    } !(NF == 2 && length($1) == 64 && $1 ~ /^[0-9a-f]+$/) { bad=1 } END { exit bad }' "$1"
}
norm_ids() {
    awk 'NF == 2 {
        n=$2; sub(/^image\//, "", n);
        if (n == "" || n ~ /^\// || n ~ /(^|\/)\.\.(\/|$)/ || n ~ /[^A-Za-z0-9._+\/-]/) bad=1;
        else print $1 " " n;
    } !(NF == 2 && $1 ~ /^[0-9]+:[0-9]+:[0-9]+:[0-9]+$/) { bad=1 } END { exit bad }' "$1"
}
check_lists() { # <image.sha256> <image.ids>
    awk '{print $2}' "$1" | sort > "$W/sha.names"
    awk '{print $2}' "$2" | sort > "$W/ids.names"
    cmp -s "$W/sha.names" "$W/ids.names" || fail "image.sha256 and image.ids name different files"
    [ "$(sort "$W/sha.names" | uniq -d | head -n 1)" = "" ] || fail "duplicate image name"
    [ "$(sort "$W/ids.names" | uniq -d | head -n 1)" = "" ] || fail "duplicate image.ids name"
}
verify_image() { # <stage> <normalized sha file>
    d=$1 sums=$2
    [ -f "$d/image/manifest.json" ] && [ ! -L "$d/image/manifest.json" ] || fail "$d has no image/manifest.json"
    ( cd "$d/image" && sha256sum -c "$sums" >/dev/null 2>&1 ) || fail "$d image does not verify against image.sha256"
    while read -r identity name; do
        f="$d/image/$name"
        [ -f "$f" ] && [ ! -L "$f" ] || fail "$d/image/$name is missing or a link"
        [ "$(stat -c '%d:%i:%s:%Y' "$f")" = "$identity" ] || fail "$d/image/$name changed since image.ids was written"
    done < "$d/image.ids"
}
receipt_fields() { # <file> <uuid-var> <token-var>
    f=$1
    private_file "$f" || fail "data.consumed is not a root-owned 0600 single-link file"
    read -r ru rh rest < "$f"
    [ -n "$ru" ] && [ -n "$rh" ] && [ -z "$rest" ] || fail "data.consumed is not '<id> <value>'"
    case "$ru" in ????????-????-????-????-????????????) ;; *) fail "data.consumed id is not a UUID" ;; esac
    case "$rh" in *[!0-9a-fA-F]*) fail "data.consumed value is not hexadecimal" ;; esac
    [ ${#rh} -ge 32 ] && [ ${#rh} -le 64 ] || fail "data.consumed value length"
    eval "$2=\$ru"; eval "$3=\$rh"
}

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
    root_dir "$A" || fail "AHB1 stage is not root-owned without group/other write: $A"
    [ ! -L "$A" ] || fail "AHB1 stage is a symlink"
    for f in image.conf image.sha256 image.ids image/manifest.json data/data.img data/unique-chip-id data.consumed; do
        [ -f "$A/$f" ] && [ ! -L "$A/$f" ] || fail "AHB1 lacks $f"
    done
    root_dir "$A/image" || fail "AHB1 image directory is not root-owned without group/other write"
    root_dir "$A/data" || fail "AHB1 data directory is not root-owned without group/other write"
    grep -qx 'format=1' "$A/image.conf" && grep -qx 'build=24A446' "$A/image.conf" ||
        fail "AHB1 image.conf is not format 1 / 24A446"
    if [ -z "$T" ] && [ "${ONEIOS_ALLOW_ANY_SWITCH:-0}" != 1 ]; then
        h=$(sha256sum "$A/oneios_switch.sh" 2>/dev/null | cut -d' ' -f1)
        [ "$h" = 9f226c302acbe16ae9193144c85701833793cc6375e720cdd292f495a206ab94 ] ||
            fail "AHB1 switch is not the installed 9f226c30 build (got ${h:-none})"
    fi
    norm_sha "$A/image.sha256" > "$W/image.sha256" || fail "AHB1 image.sha256 is malformed"
    norm_ids "$A/image.ids" > "$W/image.ids" || fail "AHB1 image.ids is malformed"
    check_lists "$W/image.sha256" "$W/image.ids"
    while read -r identity name; do
        f="$A/image/$name"
        [ -f "$f" ] && [ ! -L "$f" ] || fail "AHB1 image file missing: $name"
        [ "$(realpath "$f" 2>/dev/null)" = "$f" ] || fail "AHB1 image path resolves outside: $name"
        [ "$(stat -c '%d:%i:%s:%Y' "$f")" = "$identity" ] || fail "AHB1 image identity changed: $name"
    done < "$W/image.ids"
    ( cd "$A/image" && sha256sum -c "$W/image.sha256" >/dev/null 2>&1 ) || fail "AHB1 image does not verify against image.sha256"
    receipt_fields "$A/data.consumed" UUID VALUE
    private_file "$A/data/data.img" || fail "AHB1 Data is not a root-owned 0600 single-link file"
    private_file "$A/data/unique-chip-id" || fail "AHB1 unique-chip-id is not a root-owned 0600 single-link file"
    if [ -z "$T" ]; then
        [ "$(stat -c %s "$A/data/data.img")" = 8589934592 ] || fail "AHB1 Data is not the 8 GiB one-shot store"
    else
        [ "$(stat -c %s "$A/data/data.img")" -gt 0 ] || fail "AHB1 fixture Data is empty"
    fi
    [ "$(stat -c %s "$A/data/unique-chip-id")" = 8 ] || fail "AHB1 unique-chip-id is not 8 bytes"
    sz=$(stat -c %s "$A/data/data.img")
    img_kb=$(du -sk "$A/image" 2>/dev/null | awk '{print $1}')
    is_uint "$img_kb" && [ "$img_kb" -gt 0 ] || fail "cannot size the AHB1 image set"
    is_uint "$sz" || fail "cannot size the AHB1 Data store"
    free=$(free_kb); is_uint "$free" || fail "cannot read free space"
    need=$(required_kb "$img_kb" "$sz") || fail "cannot calculate the required space"
    is_uint "$need" || fail "cannot calculate the required space"
    space_ok "$free" "$need" || fail "not enough free space: ${free} KiB, need ${need} KiB for the image and Data copies"
}

inventory() {
    admission
    echo "MIGRATION_INVENTORY=OK"
    echo "AHB1=$A"
    echo "STAGE=$S"
    echo "BOOT=$(boot_id)"
    echo "UPTIME=$(uptime_s)"
    echo "IMAGE_CONF=$(tr '\n' ' ' < "$A/image.conf")"
    echo "IMAGE_FILES=$(wc -l < "$W/image.ids")"
    echo "DATA_BYTES=$(stat -c %s "$A/data/data.img")"
    echo "DATA_SHA256=$(hash_of "$A/data/data.img")"
    echo "DATA_CONSUMED=$(cat "$A/data.consumed")"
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
    # Private image copies; hard links would share inodes and let a later kernel/add-on write reach AHB1.
    while read -r identity name; do
        mkdir -p "$(dirname "$NEW/image/$name")" || fail "mkdir image/$name"
        cp -a "$A/image/$name" "$NEW/image/$name" || fail "copy image/$name"
        [ "$(stat -c '%s' "$NEW/image/$name")" = "$(printf '%s' "$identity" | cut -d: -f3)" ] ||
            fail "copied image size changed: $name"
    done < "$W/image.ids"
    cp -p "$A/image.conf" "$NEW/image.conf" || fail "copy image.conf"
    cp "$W/image.sha256" "$NEW/image.sha256" && chmod 0600 "$NEW/image.sha256" || fail "write image.sha256"
    cp "$A/data/data.img" "$NEW/data/data.img" || fail "copy data.img"
    cp -p "$A/data/unique-chip-id" "$NEW/data/unique-chip-id" || fail "copy unique-chip-id"
    cp -p "$A/data.consumed" "$NEW/data.consumed" || fail "copy data.consumed"
    chmod 0600 "$NEW/data/data.img" "$NEW/data/unique-chip-id" "$NEW/data.consumed"
    [ "$(stat -c %s "$NEW/data/data.img")" = "$(stat -c %s "$A/data/data.img")" ] || fail "Data copy size changed"
    [ "$(hash_of "$NEW/data/data.img")" = "$(hash_of "$A/data/data.img")" ] || fail "Data copy hash changed"
    cmp -s "$NEW/data/unique-chip-id" "$A/data/unique-chip-id" || fail "unique-chip-id copy changed"
    cmp -s "$NEW/data.consumed" "$A/data.consumed" || fail "consumed-Data receipt changed"
    # Regenerate the identity list from the private copies: destination inodes and mtimes differ from AHB1.
    : > "$NEW/image.ids" && chmod 0600 "$NEW/image.ids" || fail "write image.ids"
    while read -r identity name; do
        f="$NEW/image/$name"
        printf '%s %s\n' "$(stat -c '%d:%i:%s:%Y' "$f")" "$name" >> "$NEW/image.ids" || fail "record image.ids"
    done < "$W/image.ids"
    verify_image "$NEW" "$NEW/image.sha256"
    receipt_fields "$NEW/data.consumed" UUID VALUE
    {
        echo "token=$token"
        echo "boot=$(boot_id)"
        echo "uptime=$(uptime_s)"
        echo "ahb1=$A"
        echo "stage=$S"
        echo "new=$NEW"
        echo "old=$OLD"
        echo "image_files=$(wc -l < "$NEW/image.ids")"
        echo "data_sha256=$(hash_of "$NEW/data/data.img")"
        echo "data_receipt_sha256=$(hash_of "$NEW/data.consumed")"
        echo "data_status=consumed-copy-not-rearmed"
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
    if [ ! -f "$S/image.conf" ] || [ ! -f "$S/data/data.img" ] || [ ! -f "$S/data.consumed" ] || [ ! -f "$S/image/manifest.json" ]; then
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
    for f in image.conf image.sha256 image.ids image/manifest.json data/data.img data/unique-chip-id data.consumed; do
        [ -f "$S/$f" ] && [ ! -L "$S/$f" ] || fail "stage lacks $f"
    done
    verify_image "$S" "$S/image.sha256"
    if [ -z "$T" ]; then
        [ "$(stat -c %s "$S/data/data.img")" = 8589934592 ] || fail "stage Data is not 8 GiB"
    else
        [ "$(stat -c %s "$S/data/data.img")" -gt 0 ] || fail "fixture Data is empty"
    fi
    receipt_fields "$S/data.consumed" UUID VALUE
    echo "MIGRATION_VERIFY=OK"
}

case "${1:-}" in
    inventory) inventory ;;
    apply) apply ;;
    rollback) rollback ;;
    verify) verify ;;
    *) fail "usage: migrate-ahb1.sh inventory|apply <token>|rollback <token>|verify" ;;
esac

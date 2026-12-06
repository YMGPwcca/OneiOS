#!/usr/bin/env mksh
# Run the real migration permission and space functions under mksh. The Android production shell is mksh, where
# leading-zero arithmetic constants are decimal unless prefixed explicitly; permission checks must not depend on that.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
MIG=$ROOT/deploy/sm8850-upstream/migrate-ahb1.sh
[ -f "$MIG" ] || { echo "FAIL: no $MIG"; exit 1; }
eval "$(sed -n '/^is_uint()/,/^}/p' "$MIG")"
eval "$(sed -n '/^required_kb()/,/^}/p' "$MIG")"
eval "$(sed -n '/^space_ok()/,/^}/p' "$MIG")"
eval "$(sed -n '/^root_dir()/,/^}/p' "$MIG")"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT HUP INT TERM
OWNER=$(id -u)
fails=0
check() { # <label> <command...>
    label=$1; shift
    if "$@"; then return 0; fi
    echo "FAIL: $label"; fails=$((fails + 1)); return 1
}
reject() { # <label> <path>
    if root_dir "$2"; then echo "FAIL: $1 accepted"; fails=$((fails + 1)); fi
}
mkdir -m 700 "$D/700" "$D/750" "$D/755"
chmod 750 "$D/750"
chmod 755 "$D/755"
for m in 700 750 755; do check "mode $m accepted" root_dir "$D/$m"; done

mkdir -m 720 "$D/720"; chmod 720 "$D/720"
mkdir -m 702 "$D/702"; chmod 702 "$D/702"
mkdir -m 770 "$D/770"; chmod 770 "$D/770"
mkdir -m 776 "$D/776"; chmod 776 "$D/776"
for m in 720 702 770 776; do reject "group/other write mode $m" "$D/$m"; done

mkdir -m 700 "$D/foreign"
if [ "$(id -u)" = 0 ]; then chown 1234:1234 "$D/foreign"; fi
saved=$OWNER
OWNER=0
reject "foreign owner" "$D/foreign"
OWNER=$saved

ln -s "$D/700" "$D/link"
reject "symlink" "$D/link"

stat() { return 1; }
reject "failed stat" "$D/700"
stat() { printf '%s 0755\n' "$OWNER"; }
check "leading-zero 0755 accepted" root_dir "$D/700"
stat() { printf '%s 0770\n' "$OWNER"; }
reject "leading-zero 0770 group write" "$D/700"
unset -f stat

if root_dir "$D/does-not-exist"; then echo "FAIL: missing path accepted"; fails=$((fails + 1)); fi

truncate -s 8589934592 "$D/data.img"
bytes=$(stat -c %s "$D/data.img")
[ "$bytes" = 8589934592 ] || { echo "FAIL: sparse Data size $bytes"; fails=$((fails + 1)); }
need=$(required_kb 16539758 "$bytes")
[ "$need" = 27025518 ] || { echo "FAIL: required_kb=$need, want 27025518"; fails=$((fails + 1)); }
[ "$(required_kb 1 1025)" = 2097155 ] || { echo "FAIL: KiB rounding"; fails=$((fails + 1)); }
space_ok 27025518 27025518 || { echo "FAIL: exact free space refused"; fails=$((fails + 1)); }
if space_ok 27025517 27025518; then echo "FAIL: insufficient space accepted"; fails=$((fails + 1)); fi
if required_kb 12x 1 >/dev/null 2>&1; then echo "FAIL: malformed image size accepted"; fails=$((fails + 1)); fi
if required_kb 1 12x >/dev/null 2>&1; then echo "FAIL: malformed Data size accepted"; fails=$((fails + 1)); fi

[ "$fails" = 0 ] || { echo "MIGRATE_MKSH_TEST=FAIL ($fails)"; exit 1; }
echo "MIGRATE_MKSH_TEST=PASS"

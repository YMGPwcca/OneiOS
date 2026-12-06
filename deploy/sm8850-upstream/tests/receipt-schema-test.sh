#!/bin/sh
# The return script replaces the canonical result/outcome fields. Appending them a second time makes
# Test-ReceiptText reject a valid return, so exercise the exact production helper against a receipt that
# already carries both fields.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
script=$here/../../../app/switcher/assets/oneios_return.sh
[ -f "$script" ] || { echo "FAIL: no $script"; exit 1; }
eval "$(sed -n '/^receipt_note()/,/^}/p' "$script")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM
f=$tmp/deadline.receipt
cat > "$f" <<'EOF'
boot=boot-a
token=tok-1
start=10
max=180
end=20
reason=operator-return
watcher_pid=42
watcher_birth=7
xnuhost_pid=43
xnuhost_birth=8
result=inplace
outcome=inplace 1
EOF
receipt_note "$f" result failsafe
receipt_note "$f" outcome "failsafe 2"
[ "$(grep -c '^result=' "$f")" = 1 ] || { echo "FAIL: repeated result"; cat "$f"; exit 1; }
[ "$(grep -c '^outcome=' "$f")" = 1 ] || { echo "FAIL: repeated outcome"; cat "$f"; exit 1; }
grep -qx 'result=failsafe' "$f" || { echo "FAIL: result not replaced"; cat "$f"; exit 1; }
grep -qx 'outcome=failsafe 2' "$f" || { echo "FAIL: outcome not replaced"; cat "$f"; exit 1; }
receipt_note "$f" result inplace
receipt_note "$f" outcome "inplace 3"
[ "$(grep -c '^result=' "$f")" = 1 ] || { echo "FAIL: repeated result after inplace"; cat "$f"; exit 1; }
[ "$(grep -c '^outcome=' "$f")" = 1 ] || { echo "FAIL: repeated outcome after inplace"; cat "$f"; exit 1; }
grep -qx 'result=inplace' "$f" || { echo "FAIL: inplace result"; cat "$f"; exit 1; }
grep -qx 'outcome=inplace 3' "$f" || { echo "FAIL: inplace outcome"; cat "$f"; exit 1; }
echo 'receipt-schema-test=PASS'

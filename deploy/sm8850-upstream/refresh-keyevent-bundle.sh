#!/usr/bin/env bash
# Refresh only the session scripts/helper in a verified qualification bundle.
# Preserve every other admitted byte, including runtime, kernel and Metal.
set -Eeuo pipefail
[ "$#" -eq 2 ] || { echo "usage: $0 OLD_BUNDLE NEW_BUNDLE" >&2; exit 2; }
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OLD=$(realpath "$1")
NEW=$(realpath -m "$2")
test ! -e "$NEW"
test -s "$OLD/MANIFEST.sha256"
( cd "$OLD"; sha256sum --strict -c MANIFEST.sha256 )
PIN=$(git -C "$ROOT" rev-parse HEAD:app)
test "$(git -C "$ROOT/app" rev-parse HEAD)" = "$PIN"
git -C "$ROOT/app" diff --exit-code HEAD -- switcher/native/oneios_keyevent.c switcher/assets/oneios_switch.sh
mkdir -p "$NEW/scripts"
trap 'echo "bundle preparation failed; do not deploy $NEW" >&2' ERR
# Never overwrite hardlinks to the original bundle. Replace only explicitly
# named script/tool files; the admitted runtime and kernel are unchanged.
declare -A seen
while IFS= read -r line; do
    [[ "$line" =~ ^[0-9a-fA-F]{64}\ \ (.+)$ ]] || exit 1
    rel=${BASH_REMATCH[1]}
    case "$rel" in ''|/*|*..*|MANIFEST.sha256) exit 1 ;; esac
    test -z "${seen[$rel]:-}"
    seen[$rel]=1
    test -f "$OLD/$rel" && test ! -L "$OLD/$rel"
    case "$rel" in
        scripts/oneios_switch.sh|scripts/oneios-keyevent|qualify.ps1|README.md) ;;
        *) mkdir -p "$NEW/$(dirname "$rel")"
           ln "$OLD/$rel" "$NEW/$rel" || cp --reflink=auto -p "$OLD/$rel" "$NEW/$rel" ;;
    esac
done < "$OLD/MANIFEST.sha256"
test -n "${seen[scripts/oneios_switch.sh]:-}"
cp "$ROOT/app/switcher/assets/oneios_switch.sh" "$NEW/scripts/"
cp "$ROOT/deploy/sm8850-upstream/qualify.ps1" "$ROOT/deploy/sm8850-upstream/README.md" "$NEW/"
bash "$ROOT/deploy/sm8850-upstream/build-keyevent.sh" "$NEW/scripts/oneios-keyevent"
sh -n "$NEW/scripts/oneios_switch.sh"
( cd "$NEW"; find . -type f ! -name MANIFEST.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sed 's| \./| |' > MANIFEST.sha256; sha256sum --strict -c MANIFEST.sha256 )
while IFS= read -r line; do
    rel=${line:66}
    case "$rel" in scripts/oneios_switch.sh|scripts/oneios-keyevent|qualify.ps1|README.md) ;; *) grep -Fx -- "$line" "$NEW/MANIFEST.sha256" >/dev/null ;; esac
done < "$OLD/MANIFEST.sha256"
echo RUNTIME_KERNEL_METAL_UNCHANGED=PASS
echo KEYEVENT_BUNDLE=PASS
echo PHONE_MUTATIONS=NONE
echo BUNDLE="$NEW"

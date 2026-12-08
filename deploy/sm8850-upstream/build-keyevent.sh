#!/usr/bin/env bash
# Build only the independent key reader; never build or stage XNU/Metal.
set -Eeuo pipefail
[ "$#" -eq 1 ] || { echo "usage: $0 OUTPUT_BINARY" >&2; exit 2; }
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=$(realpath -m "$1")
PIN=$(git -C "$ROOT" rev-parse HEAD:app)
test "$(git -C "$ROOT/app" rev-parse HEAD)" = "$PIN"
SRC="$ROOT/app/switcher/native/oneios_keyevent.c"
git -C "$ROOT/app" diff --exit-code HEAD -- switcher/native/oneios_keyevent.c switcher/assets/oneios_switch.sh
test -s "$SRC"
NDK="${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}"
CC_ANDROID="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android28-clang"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror "$SRC" -o "$tmp/keyevent-host"
"$tmp/keyevent-host" --self-test
test -x "$CC_ANDROID"
"$CC_ANDROID" -std=c11 -O2 -Wall -Wextra -Werror -fPIE -pie "$SRC" -o "$tmp/oneios-keyevent"
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-readelf" -h "$tmp/oneios-keyevent" | grep -E 'Machine:.*AArch64'
mkdir -p "$(dirname "$OUT")"
install -m 0755 "$tmp/oneios-keyevent" "$OUT"
sha256sum "$OUT"
echo KEYEVENT_BUILD=PASS

#!/usr/bin/env bash
# Host side of the read-only readiness inspection. This script only runs
# `adb devices`, `adb get-state` and one `adb shell` invocation whose stdin
# is the read-only phone probe. It never pushes, pulls, roots adbd, stops
# Framework, starts a guest, writes a device file, rearm Data or changes
# admission/thermal/CPU policy.
set -u
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
ADB=${ADB:-}
if [ -z "$ADB" ]; then
    for candidate in "$HOME/Android/Sdk/platform-tools/adb" \
                      /mnt/c/Users/Pwcca/AppData/Local/Android/Sdk/platform-tools/adb.exe \
                      /mnt/c/Users/Pwcca/AppData/Local/Android/Sdk/platform-tools/adb; do
        [ -x "$candidate" ] && { ADB=$candidate; break; }
    done
fi
[ -n "$ADB" ] || ADB=$(command -v adb 2>/dev/null || true)
[ -n "$ADB" ] && [ -x "$ADB" ] || { echo "READINESS=BLOCKED ADB_NOT_FOUND" >&2; exit 2; }
TO=${ADB_TIMEOUT:-25}
ALT=${ANDROID_SERIAL:-}
ADB_ARGS=()
[ -z "$ALT" ] || ADB_ARGS=(-s "$ALT")
say() { printf '%s\n' "$*"; }
say "READINESS_HOST=SCOPE_READ_ONLY"
say "ADB=$ADB"
say "SERIAL=${ALT:-auto}"
out=$(timeout -k 2 "${TO}s" "$ADB" "${ADB_ARGS[@]}" devices -l 2>&1) || { say "$out"; say READINESS=BLOCKED_ADB; exit 2; }
printf '%s\n' "$out"
state=$(timeout -k 2 "${TO}s" "$ADB" "${ADB_ARGS[@]}" get-state 2>&1) || { say "GET_STATE=$state"; say READINESS=BLOCKED_ADB_STATE; exit 2; }
say "GET_STATE=$state"
[ "$state" = device ] || { say READINESS=BLOCKED_NO_DEVICE; exit 2; }
local_sha=$(sha256sum "$ROOT/out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst" 2>/dev/null | cut -d' ' -f1 || true)
say "CANDIDATE_PACKAGE_SHA256_LOCAL=${local_sha:-MISSING}"
[ "$local_sha" = d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04 ] || {
    say "READINESS=BLOCKED_CANDIDATE_PACKAGE_MISMATCH"
    exit 2
}
set +e
timeout -k 3 "${TO}s" "$ADB" "${ADB_ARGS[@]}" shell -T "su -c '/system/bin/sh -s'" < "$ROOT/scripts/phone/sm8850-r7-readiness-phone.sh"
rc=$?
set -e
say "PHONE_PROBE_RC=$rc"
[ "$rc" = 0 ] || say "READINESS=BLOCKED_PHONE_PROBE"
exit "$rc"

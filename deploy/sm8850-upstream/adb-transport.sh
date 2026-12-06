#!/bin/sh
# ADB transport adapter for oneios-tool running in WSL against Windows adb.exe.
# oneios-tool sends root scripts on stdin (`adb shell su -c 'sh -s'`); Windows adb.exe cannot reliably carry that pipe
# from WSL. This adapter turns only that call into a hash-admitted file transfer + root-owned execution; every other
# adb call is forwarded unchanged.
set -u
ADB=${ONEIOS_WINDOWS_ADB:-}
[ -n "$ADB" ] && [ -x "$ADB" ] || { echo "adb-transport: ONEIOS_WINDOWS_ADB is not executable" >&2; exit 127; }
TMP=${ONEIOS_ADB_TMP:-/tmp}
mkdir -p "$TMP" || exit 127

prefix=
if [ "${1:-}" = -s ] && [ $# -ge 3 ]; then
    prefix="$1 $2"
    shift 2
fi
verb=${1:-}
[ $# -gt 0 ] && shift
last=
[ $# -gt 0 ] && eval "last=\${$#}"
winpath() {
    if [ "${ONEIOS_ADB_LOCAL_PATHS:-0}" = 1 ]; then printf '%s\n' "$1"; else wslpath -w "$1"; fi
}

case "$verb" in
    push)
        [ $# -eq 2 ] || { echo "adb-transport: push needs a local and a device path" >&2; exit 2; }
        src=$(winpath "$1") || exit 127
        exec "$ADB" $prefix push "$src" "$2"
        ;;
    pull)
        [ $# -eq 2 ] || { echo "adb-transport: pull needs a device and a local path" >&2; exit 2; }
        dst=$(winpath "$2") || exit 127
        exec "$ADB" $prefix pull "$1" "$dst"
        ;;
    install)
        [ $# -ge 1 ] || { echo "adb-transport: install needs an APK path" >&2; exit 2; }
        apk=$(winpath "$1") || exit 127
        shift
        exec "$ADB" $prefix install "$apk" "$@"
        ;;
esac

case "$verb" in
    shell)
        case "$last" in
            "su -c 'sh -s'"|"sh -s")
                # Read the complete script before starting any device work.
                work=$(mktemp -d "$TMP/oneios-adb.XXXXXX") || exit 127
                trap 'rm -rf "$work"' EXIT HUP INT TERM
                script="$work/run.sh"
                cat > "$script" || exit 127
                chmod 600 "$script"
                tok="$$.$(date +%s)"
                shell_path="/data/local/tmp/oneios-adb.$tok.sh"
                root_dir="/data/local/tmp/oneios-adb-root.$tok"
                root_script="$root_dir/run.sh"
                sha=$(sha256sum "$script" | cut -d' ' -f1) || exit 127
                if [ "$last" = "sh -s" ]; then su=""; else su="su -c"; fi
                # adb push needs a Windows-visible path.
                if [ "${ONEIOS_ADB_LOCAL_PATHS:-0}" = 1 ]; then win=$script; else win=$(wslpath -w "$script" 2>/dev/null) || exit 127; fi
                if ! $ADB $prefix push "$win" "$shell_path" >/dev/null 2>&1; then
                    echo "adb-transport: push of the root script failed" >&2
                    exit 127
                fi
                prep="rm -rf $root_dir; mkdir -m 700 $root_dir; cp $shell_path $root_script; chmod 500 $root_script; sha256sum $root_script; rm -f $shell_path"
                if [ -n "$su" ]; then
                    $ADB $prefix shell "su -c '$prep'" >/dev/null || { echo "adb-transport: root admission failed" >&2; exit 127; }
                else
                    $ADB $prefix shell "$prep" >/dev/null || { echo "adb-transport: root admission failed" >&2; exit 127; }
                fi
                got=
                if [ -n "$su" ]; then
                    got=$($ADB $prefix shell "su -c 'sha256sum $root_script'" 2>/dev/null | cut -d' ' -f1)
                else
                    got=$($ADB $prefix shell "sha256sum $root_script" 2>/dev/null | cut -d' ' -f1)
                fi
                if [ "$got" != "$sha" ]; then
                    echo "adb-transport: admitted script hash changed ($got vs $sha)" >&2
                    if [ -n "$su" ]; then $ADB $prefix shell "su -c 'rm -rf $root_dir'" >/dev/null 2>&1; else $ADB $prefix shell "rm -rf $root_dir" >/dev/null 2>&1; fi
                    exit 126
                fi
                if [ -n "$su" ]; then
                    $ADB $prefix shell "su -c 'sh $root_script'"
                else
                    $ADB $prefix shell "sh $root_script"
                fi
                rc=$?
                if [ -n "$su" ]; then $ADB $prefix shell "su -c 'rm -rf $root_dir'" >/dev/null 2>&1; else $ADB $prefix shell "rm -rf $root_dir" >/dev/null 2>&1; fi
                exit $rc
                ;;
        esac
        ;;
esac
exec "$ADB" $prefix "$verb" "$@"

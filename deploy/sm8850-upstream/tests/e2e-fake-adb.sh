#!/bin/bash
# Stateful fake adb for the end-to-end transaction test. It executes device shell commands inside a user-namespace
# chroot whose /data is the fixture, so the production migration and installer scripts run unchanged.
set -u
echo "$*" >> /tmp/oneios-e2e/adb.log
DEV=/tmp/oneios-e2e/device
export ONEIOS_ALLOW_ANY_SWITCH=1
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        -s) shift 2 ;;
        *) args+=("$1"); shift ;;
    esac
done
[ ${#args[@]} -gt 0 ] || exit 2
verb=${args[0]}
if [ "$verb" = devices ]; then printf 'List of devices attached\nfake\tdevice\n'; exit 0; fi
if [ "$verb" = push ]; then
    [ ${#args[@]} -eq 3 ] || exit 2
    src=${args[1]}
    if [ ! -f "$src" ]; then
        for c in $(find /tmp/oneios-e2e/bundle -type f 2>/dev/null); do
            case "$src" in *"$(basename "$c")") src=$c; break ;; esac
        done
    fi
    if [ ! -f "$src" ]; then
        base=${src##*Temp}
        [ ! -f "/mnt/c/Users/Pwcca/AppData/Local/Temp/$base" ] || src="/mnt/c/Users/Pwcca/AppData/Local/Temp/$base"
    fi
    if [ ! -f "$src" ]; then
        case "$src" in [A-Za-z]:\\*) src=$(wslpath -u "$src") ;; esac
    fi
    dst="$DEV${args[2]}"
    mkdir -p "$(dirname "$dst")"
    cp --sparse=always "$src" "$dst"
    echo '1 file pushed'
    exit 0
fi
if [ "$verb" = pull ]; then
    [ ${#args[@]} -eq 3 ] || exit 2
    src="$DEV${args[1]}"
    dst=${args[2]}
    case "$dst" in [A-Za-z]:\\*) dst=$(wslpath -u "$dst") ;; esac
    cp --sparse=always "$src" "$dst"
    exit 0
fi
if [ "$verb" = shell ]; then
    cmd="${args[*]:1}"
    case "$cmd" in
        "su -c '"*"'") cmd=${cmd#su -c \'}; cmd=${cmd%\'} ;;
    esac
    case "$cmd" in
        echo\ *" | base64 -d | sh"*)
            b64=${cmd#echo }
            b64=${b64%% | base64*}
            cmd=$(printf '%s' "$b64" | base64 -d) || exit 2
            ;;
    esac
    # Model a live reporting stream between the two production marker reads.
    # The real phone appends these independently of a host log transfer.
    case "$cmd" in
        *'LINES=%s\n'*'UPTIME=%s\n'*)
            S="$DEV/data/local/tmp/oneios"
            tok=$(sed -n 's/^token=//p' "$S/control/deadline")
            prev=$(cat /tmp/oneios-e2e/measurement-mark 2>/dev/null)
            if [ "$prev" = "$tok" ]; then
                printf '%s.done\n' "$tok" > /tmp/oneios-e2e/measurement-mark
                for i in 1 2; do
                    printf 'display: 10 s: KMS 600 queued, 600 committed, 600 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 16.7/17.0/18.0 ms\n' >> "$S/session/xnuhost.log"
                done
            elif [ "$prev" != "$tok.done" ]; then
                printf '%s\n' "$tok" > /tmp/oneios-e2e/measurement-mark
            fi ;;
    esac
    # The two upstream root operations that would require a real Android root tool are modeled here. Everything
    # else (migration, installer, hashes) executes the production shell script in the fake /data.
    case "$cmd" in
        *"bin/oneios_root.sh kbinput kernelcache.macho"*)
            src=$(printf '%s' "$cmd" | sed -n 's/.*< \([^ ]*\).*/\1/p')
            mkdir -p "$DEV/data/local/tmp/oneios/kb"
            cp "$DEV$src" "$DEV/data/local/tmp/oneios/kb/kernelcache.macho"
            sha=$(sha256sum "$DEV/data/local/tmp/oneios/kb/kernelcache.macho" | cut -d' ' -f1)
            chmod 600 "$DEV/data/local/tmp/oneios/kb/kernelcache.macho"
            printf '%s\n' "$sha" > "$DEV/data/local/tmp/oneios/kb/kernelcache.sha256"
            echo '@@OK kbinput kernelcache.macho'
            exit 0 ;;
        *"bin/oneios_root.sh finish kernel"*)
            if [ -f /tmp/oneios-e2e/fail-finish ]; then echo '@@FAIL finish kernel'; exit 1; fi
            mkdir -p "$DEV/data/local/tmp/oneios/image"
            cp "$DEV/data/local/tmp/oneios/make-kernel/out/kernel.kc" "$DEV/data/local/tmp/oneios/image/kernel.kc"
            cp "$DEV/data/local/tmp/oneios/make-kernel/out/kernel.kc.hashes" "$DEV/data/local/tmp/oneios/image/kernel.kc.hashes"
            grep -v '^kernel_build_id=' "$DEV/data/local/tmp/oneios/image.conf" > "$DEV/data/local/tmp/oneios/image.conf.new" || true
            printf 'kernel_build_id=%s\n' "$(cat /tmp/oneios-e2e/wantbid)" >> "$DEV/data/local/tmp/oneios/image.conf.new"
            mv "$DEV/data/local/tmp/oneios/image.conf.new" "$DEV/data/local/tmp/oneios/image.conf"
            echo '@@OK finish kernel'
            exit 0 ;;
    esac
    unshare -r -m bash -c '
        R=$1; CMD=$2
        mount --rbind /usr "$R/usr"
        mount --rbind /etc "$R/etc"
        mount --rbind /dev "$R/dev"
        mount --rbind /proc "$R/proc"
        exec chroot "$R" /bin/sh -c "PATH=/system/bin:/usr/bin:/bin; export PATH; $CMD"
    ' _ "$DEV" "$cmd"
    exit $?
fi
exit 2

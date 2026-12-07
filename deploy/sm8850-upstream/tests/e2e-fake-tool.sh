#!/bin/bash
# Stateful substitute for the WSL oneios-tool commands the transaction drives. It manipulates the same fake /data.
set -u
DEV=/tmp/oneios-e2e/device
ST="$DEV/data/local/tmp/oneios"
UPT=$(cut -d. -f1 /proc/uptime)
BOOT=$(cat /proc/sys/kernel/random/boot_id)
[ "${1:-}" = phone ] && shift
cmd=${1:-}
shift || true
case "$cmd" in
    status) echo "@@RESULT ready"; echo "stage $ST" ;;
    conf)
        op=${1:-show}
        case "$op" in
            show) [ -f "$ST/config/xnuhost.conf" ] && cat "$ST/config/xnuhost.conf" || printf 'session-mode=takeover\ndisplay=drm\nhz=60\n' ;;
            push) mkdir -p "$ST/config"; cp "$2" "$ST/config/xnuhost.conf"; echo "@@OK conf push" ;;
            clear) rm -f "$ST/config/xnuhost.conf"; echo "@@OK conf clear" ;;
            *) exit 2 ;;
        esac ;;
    stage)
        mkdir -p "$ST/runtime" "$ST/bin"
        printf 'version=0.0.0-e2e\nformat=1\nsession_abi=1\nxnuhost=bin/xnuhost\nimage_formats=1\nplaceholder=0\n' > "$ST/runtime.conf"
        printf 'e2e  kernel/xnu.macho\n' > "$ST/runtime.sha256"
        echo "@@OK stage runtime" ;;
    addon) echo "@@OK addon" ;;
    image-check) echo "image: manifest.json and staged files agree" ;;
    switch)
        if [ "$(cat /tmp/oneios-e2e/switch-mode 2>/dev/null)" = async-resume ]; then
            # The acknowledgement is asynchronous: a pre-started watcher creates the next generation.
            : > /tmp/oneios-e2e/switch-trigger
            echo "@@OK switch"
            exit 0
        fi
        mkdir -p "$ST/control/keys" "$ST/session" "$ST/config"
        printf 'e2e.token\n' > "$ST/control/keys/session"
        printf 'boot=%s\ntoken=e2e.token\nstart=%s\nmax=180\n' "$BOOT" "$UPT" > "$ST/control/deadline"
        if [ "$(cat /tmp/oneios-e2e/switch-mode 2>/dev/null)" = thermal-early ]; then
            printf 'starting\n' > "$ST/control/state"
            printf 'boot=%s\ntoken=e2e.token\nuptime=%s\nreason=emergency\ndetail=crossed=cpu cpu_mC=103500 gpu_mC=53200 ddr_mC=55200 bat_dC=332 lrp_dC=351 ap_dC=400\n' "$BOOT" "$UPT" > "$ST/control/thermal.fault"
            printf 'thermal: emergency crossed=cpu cpu_mC=103500 gpu_mC=53200 ddr_mC=55200 bat_dC=332 lrp_dC=351 ap_dC=400\n' > "$ST/session/return.request"
            : > "$ST/session/xnuhost.log"
            (
                sleep 2
                printf 'returning\n' > "$ST/control/state"
                cat > "$ST/control/deadline.receipt.tmp" <<EOF
boot=$BOOT
token=e2e.token
start=$UPT
max=180
end=$((UPT+2))
reason=thermal-emergency
watcher_pid=4242
watcher_birth=55
xnuhost_pid=unknown
xnuhost_birth=unknown
EOF
                mv "$ST/control/deadline.receipt.tmp" "$ST/control/deadline.receipt"
                sleep 4
                printf 'inplace %s %s\n' "$(date +%s)" "$BOOT" > "$ST/return.outcome"
                printf 'result=inplace\noutcome=%s\n' "$(cat "$ST/return.outcome")" >> "$ST/control/deadline.receipt"
                : > "$ST/control/keys/session"
                printf 'returned\n' > "$ST/control/state"
            ) </dev/null >/dev/null 2>&1 &
            echo "@@OK switch"
            exit 0
        fi
        printf 'running\n' > "$ST/control/state"
        printf '4242\n' > "$ST/control/watcher.pid"
        printf 'e2e\n' > "$ST/control/mntns"
        printf '123\n' > "$ST/control/xnuhost.pid"
        : > "$ST/session/ready"
        printf 'display: 10 s: KMS 1 queued, 1 committed, 1 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 8.3/8.5/8.9 ms\n' > "$ST/session/xnuhost.log"
        [ -f /tmp/oneios-e2e/return-mode ] || printf 'normal\n' > /tmp/oneios-e2e/return-mode
        echo "@@OK switch" ;;
    cpu)
        out=
        while [ $# -gt 0 ]; do [ "$1" = --out ] && out=$2; shift; done
        [ -n "$out" ] && printf 'fake cpu trace\n' > "$out"
        echo "cpu: fake trace" ;;
    log)
        out=
        while [ $# -gt 0 ]; do [ "$1" = --save ] && out=$2; shift; done
        printf 'display: 10 s: KMS 600 queued, 600 committed, 600 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 8.3/8.5/8.9 ms\n' >> "$ST/session/xnuhost.log"
        printf 'display: 10 s: KMS 600 queued, 600 committed, 600 completed, 0 replaced before completion, 0 stale, 0 duplicate events, 0 failed fences, 0 copies waited for a buffer, 0 late (> 50 ms), 0 flipped later over 10.0 s; by atomic; interval p50/p95/p99 8.3/8.5/8.9 ms\n' >> "$ST/session/xnuhost.log"
        printf 'frame: 10 s: 300 guest frames (30.0/s)\n' >> "$ST/session/xnuhost.log"
        [ -n "$out" ] && cp "$ST/session/xnuhost.log" "$out"
        echo "phone log: saved" ;;
    sums) echo "sums: e2e" ;;
    return)
        tok=$(cat "$ST/control/keys/session" 2>/dev/null || echo e2e.token)
        if [ -f "$ST/control/deadline.receipt" ]; then :; else
            if [ "$(cat /tmp/oneios-e2e/switch-mode 2>/dev/null)" = thermal-early ]; then
                reason=thermal-emergency
                xpid=unknown
                xbirth=unknown
            else
                reason=operator-return
                xpid=123
                xbirth=66
            fi
            cat > "$ST/control/deadline.receipt" <<EOF
boot=$BOOT
token=$tok
start=$((UPT-10))
max=180
end=$UPT
reason=$reason
watcher_pid=4242
watcher_birth=55
xnuhost_pid=$xpid
xnuhost_birth=$xbirth
EOF
        fi
        if [ "$(cat /tmp/oneios-e2e/return-mode 2>/dev/null)" = badreceipt ]; then
            printf 'result=inplace\noutcome=failsafe 1\n' >> "$ST/control/deadline.receipt"
            echo 'One UI restored in place'
            exit 0
        fi
        printf 'inplace %s %s\n' "$(date +%s)" "$BOOT" > "$ST/return.outcome"
        printf 'result=inplace\noutcome=%s\n' "$(cat "$ST/return.outcome")" >> "$ST/control/deadline.receipt"
        printf 'returned\n' > "$ST/control/state"
        : > "$ST/control/keys/session"
        rm -f "$ST/session/ready" "$ST/control/xnuhost.pid"
        echo "One UI restored in place" ;;
    *) echo "fake oneios-tool: unsupported $cmd $*" >&2; exit 2 ;;
esac

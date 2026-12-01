#!/system/bin/sh
# Invoked from a new, root-owned upload directory by sm8850-takeover.py.
set -eu
umask 077
incoming=$1
operation=$2
discard_retired=0
if [ "$operation" = rearm-data-prune ]; then
    operation=rearm-data
    discard_retired=1
fi
stage=/data/adb/oneios-m3q-framework
bench=/data/local/tmp/oneios-m3q-ios27-bench
MIN_FREE=31457280

fail() { echo "STAGING REFUSED: $*" >&2; exit 2; }
root_dir() { [ ! -L "$1" ] && [ "$(stat -c '%u:%a' "$1")" = 0:700 ]; }
file_id() { stat -c '%d:%i:%s:%Y:%Z' "$1"; }
hash_of() { sha256sum "$1" | cut -d' ' -f1; }

[ "$(id -u)" = 0 ] && root_dir /data/adb && root_dir "$incoming" || fail "untrusted stage parent"
[ "$(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)" = SM-S948B:m3q:SM8850 ] ||
    fail "device identity changed"
[ "$(getprop sys.boot_completed)" = 1 ] && [ "$(getenforce)" = Enforcing ] ||
    fail "One UI must be running and SELinux enforcing"
[ "$(getprop init.svc.zygote)" = running ] && pidof system_server >/dev/null || fail "Framework unavailable"

root_file() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u:%a' "$1")" = 0:700 ]
}
# Pin the current boot's actual junction sensors for the independent
# root-side guard. Exclude pseudo trip-temperature zones; the caller
# verifies every ID/type on each sample. This operation never writes sysfs.
thermal_manifest_build() {
    tmp="$incoming/thermal.guard.zones.$"
    : > "$tmp" || fail "cannot allocate sensor manifest"
    count=0; cpu=0; gpu=0; ddr=0
    for z in /sys/class/thermal/thermal_zone[0-9]*; do
        [ -d "$z" ] || continue
        idx=${z##*thermal_zone}
        case "$idx" in ''|*[!0-9]*) fail "invalid thermal zone id" ;; esac
        [ "$idx" -le 255 ] || fail "invalid thermal zone index"
        typ=$(cat "$z/type" 2>/dev/null) || fail "unreadable thermal zone"
        grp=
        case "$typ" in
            cpu-hw-trip-*) continue ;;
            cpu-*|cpuss-*) grp=cpu; cpu=$((cpu+1)) ;;
            gpuss-*) grp=gpu; gpu=$((gpu+1)) ;;
            ddr) grp=ddr; ddr=$((ddr+1)) ;;
            xo-therm) grp=xo ;;
            *) continue ;;
        esac
        case "$typ" in ''|*[!a-zA-Z0-9._-]*) fail "unsafe thermal zone type" ;; esac
        printf 'z %s %s %s\n' "$idx" "$typ" "$grp" >> "$tmp" || fail "cannot write sensor map"
        count=$((count+1))
        [ "$count" -le 96 ] || fail "too many supported thermal zones"
    done
    [ "$cpu" -gt 0 ] && [ "$gpu" -gt 0 ] && [ "$ddr" -gt 0 ] ||
        fail "missing required CPU/GPU/DDR junction sensor"
    boot=$(cat /proc/sys/kernel/random/boot_id) || fail "cannot read sensor map boot ID"
    { printf 'v1 %s %s\n' "$boot" "$count"; cat "$tmp"; } > "$incoming/thermal.guard.manifest" ||
        fail "cannot finalize sensor map"
    rm -f "$tmp"
    chmod 600 "$incoming/thermal.guard.manifest"
    echo "SM8850_THERMAL_SENSOR_MANIFEST=BOOT_PINNED count=$count cpu=$cpu gpu=$gpu ddr=$ddr"
}
install_stage() {
    if [ ! -d "$stage" ]; then
        mkdir -m 700 "$stage" || fail "cannot create the experimental stage"
    fi
    root_dir "$stage" || fail "untrusted experimental stage"
    [ ! -L "$stage/start.lock" ] || fail "untrusted start lock"
    # Android mksh does not inherit exec-opened FD 8 into external commands.
    # Duplicate the same open file description into flock's FD 0.
    exec 8>>"$stage/start.lock"
    flock -n 0 0<&8 || fail "a switch or stage operation is starting"
    state=$(cat "$stage/control/state" 2>/dev/null || :)
    case "$state" in
        starting|running|returning)
            [ -s "$stage/control/boot" ] &&
                [ "$(cat "$stage/control/boot")" != "$(cat /proc/sys/kernel/random/boot_id)" ] ||
                fail "experimental session still open on this boot" ;;
    esac
    # Never stage over a live XNU or iOS helper, even with stale control files.
    if pidof xnuhost xnuhost-gui-bench xnuhost-tasks OneiOSDisplay oneios-display >/dev/null 2>&1; then
        fail "guest or display helper active during stage installation"
    fi
    [ "$(getprop init.svc.zygote)" = running ] &&
        pidof system_server >/dev/null 2>&1 ||
        fail "Android Framework not healthy before staging"
    for name in oneios_switch.sh oneios_return.sh oneios-watchdog oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh; do
        [ -f "$incoming/$name" ] && [ ! -L "$incoming/$name" ] ||
            fail "untrusted incoming $name"
        if [ -e "$stage/$name" ] || [ -L "$stage/$name" ]; then
            root_file "$stage/$name" || fail "untrusted installed $name"
        fi
    done
    thermal_manifest_build
    if [ -e "$stage/thermal.guard.manifest" ] || [ -L "$stage/thermal.guard.manifest" ]; then
        [ ! -L "$stage/thermal.guard.manifest" ] &&
            [ "$(stat -c '%u:%a' "$stage/thermal.guard.manifest")" = 0:600 ] ||
            fail "untrusted installed sensor manifest"
    fi
    # The native watchdog supervisor is not being changed by this
    # OneOS compatibility patch. Do not silently swap its binary.
    if [ -e "$stage/oneios-watchdog" ] &&
        ! cmp -s "$incoming/oneios-watchdog" "$stage/oneios-watchdog"; then
        fail "native watchdog supervisor changed; require separate qualification"
    fi
    if [ "$operation" = upgrade ]; then
        for name in oneios_switch.sh oneios_return.sh oneios-watchdog; do
            [ -f "$stage/$name" ] || fail "cannot upgrade incomplete stage $name"
        done
        if cmp -s "$incoming/oneios_switch.sh" "$stage/oneios_switch.sh" &&
           cmp -s "$incoming/oneios_return.sh" "$stage/oneios_return.sh" &&
           cmp -s "$incoming/oneios_sm8850_thermal_cap.sh" "$stage/oneios_sm8850_thermal_cap.sh" &&
           cmp -s "$incoming/oneios_sm8850_thermal_takeover_guard.sh" "$stage/oneios_sm8850_thermal_takeover_guard.sh" &&
           cmp -s "$incoming/thermal.guard.manifest" "$stage/thermal.guard.manifest"; then
            echo "Experimental recovery scripts are already identical"
            return 0
        fi
        [ ! -L "$stage/.rollback" ] || fail "untrusted rollback directory"
        [ -d "$stage/.rollback" ] || mkdir -m 700 "$stage/.rollback" ||
            fail "cannot create rollback archive directory"
        root_dir "$stage/.rollback" || fail "untrusted rollback archive directory"
        backup=$(mktemp -d "$stage/.rollback/oneos-compat.XXXXXXXX") ||
            fail "cannot allocate rollback archive"
        root_dir "$backup" || fail "untrusted rollback archive"
        for name in oneios_switch.sh oneios_return.sh oneios-watchdog oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh thermal.guard.manifest; do
            [ -e "$stage/$name" ] || continue
            cp -p "$stage/$name" "$backup/$name" || fail "backup failed for $name"
            cmp -s "$stage/$name" "$backup/$name" || fail "backup verification failed for $name"
            sha256sum "$backup/$name" >> "$backup/old.sha256" ||
                fail "cannot record previous file hash"
        done
        # Prepare files before replacing anything. The old scripts remain
        # in .rollback with original hashes and the live logs stay untouched.
        for name in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh thermal.guard.manifest; do
            [ ! -e "$stage/$name.oneios-new" ] && [ ! -L "$stage/$name.oneios-new" ] ||
                fail "unexpected pending stage upgrade for $name"
            perm=700
            [ "$name" != thermal.guard.manifest ] || perm=600
            install -m "$perm" "$incoming/$name" "$stage/$name.oneios-new" ||
                fail "cannot stage replacement $name"
            cmp -s "$incoming/$name" "$stage/$name.oneios-new" ||
                fail "replacement verification failed for $name"
        done
        for name in oneios_switch.sh oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh thermal.guard.manifest; do
            mv -f "$stage/$name.oneios-new" "$stage/$name" ||
                fail "cannot atomically install $name"
            sha256sum "$stage/$name" >> "$backup/new.sha256" ||
                fail "cannot record installed file hash"
        done
        echo "ONEOS_STAGE_UPGRADE=PASS_BACKUP_PRESERVED:$backup"
        return 0
    fi
    for name in oneios_switch.sh oneios_return.sh oneios-watchdog oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh thermal.guard.manifest; do
        perm=700
        [ "$name" != thermal.guard.manifest ] || perm=600
        if [ -e "$stage/$name" ]; then
            [ ! -L "$stage/$name" ] && cmp -s "$incoming/$name" "$stage/$name" ||
                fail "existing $name differs; run the separately confirmed reboot stage-check upgrade"
        else
            install -m "$perm" "$incoming/$name" "$stage/$name" ||
                fail "cannot install missing stage artifact $name"
        fi
    done
}

case "$operation" in
    install|upgrade) install_stage; exit ;;
    probe|prepare|rearm-data|upgrade-runtime|upgrade-stock-runtime|refresh-stock-runtime|refresh-stock-display|refresh-stock-ui|upgrade-kernel|upgrade-driver|prune-retired-data) ;;
    *) fail "unknown staging operation" ;;
esac

# Rebuilding xnuhost locally is not the same as installing it. A normal
# prepare MUST refuse to overwrite an already-consumed one-shot guest Data
# clone. This separately-confirmed native upgrade updates only the four
# 3D/touch runtime artifacts. The consumed APFS Data and its marker remain
# untouched, so a separate rearm-data is still required for the next launch.
# BEGIN SM8850_NATIVE_RUNTIME_UPGRADE
upgrade_native_runtime() {
    stock_runtime=0
    stock_refresh=0
    display_refresh=0
    ui_refresh=0
    if [ "$operation" = refresh-stock-ui ]; then
        ui_refresh=1
        operation=refresh-stock-runtime
    fi
    if [ "$operation" = refresh-stock-display ]; then
        display_refresh=1
        operation=refresh-stock-runtime
    fi
    if [ "$operation" = refresh-stock-runtime ]; then
        stock_runtime=1
        stock_refresh=1
        operation=upgrade-stock-runtime
    fi
    if [ "$operation" = upgrade-stock-runtime ]; then
        stock_runtime=1
        # Refresh the boot-pinned manifest and source switcher in the
        # existing rollback-preserving install path. No watchdog swap.
        operation=upgrade
        install_stage
        operation=upgrade-stock-runtime
    else
        install_stage
    fi
    [ -f "$stage/data.consumed" ] && [ ! -L "$stage/data.consumed" ] &&
        [ "$(stat -c '%u:%a:%h' "$stage/data.consumed")" = 0:600:1 ] ||
        fail "native upgrade requires already-consumed one-shot Data (rearm separately)"
    [ -f "$stage/image.ready" ] && [ ! -L "$stage/image.ready" ] &&
        [ "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s ] ||
        fail "native upgrade requires completed SM8850 image stage"
    [ -f "$stage/runtime.conf" ] &&
        grep -qx 'xnuhost=bin/xnuhost' "$stage/runtime.conf" ||
        fail "native upgrade requires the pinned 3D runtime profile"
    [ -d "$stage/runtime" ] && root_dir "$stage/runtime" &&
        [ -d "$stage/runtime/bin" ] && root_dir "$stage/runtime/bin" &&
        [ ! -L "$stage/runtime.sha256" ] && [ -f "$stage/runtime.sha256" ] ||
        fail "existing runtime stage is not trusted"
    names="xnuhost oneios-display oneios-display.dex liboneios-display.so"
    expected_count=4
    if [ "$stock_runtime" = 1 ]; then
        names="$names oneios-stock-session thermalctl"
        expected_count=6
    fi
    old_names="xnuhost oneios-display oneios-display.dex liboneios-display.so"
    old_count=4
    if [ "$stock_refresh" = 1 ]; then
        old_names="$names"
        old_count=6
    fi
    [ -f "$incoming/native.sha256" ] && [ ! -L "$incoming/native.sha256" ] &&
        [ "$(wc -l < "$incoming/native.sha256")" -eq "$expected_count" ] &&
        [ "$(wc -l < "$stage/runtime.sha256")" -eq "$old_count" ] ||
        fail "runtime upgrade requires complete native hashes and matching previous runtime"
    # Revalidate every previous artifact before replacing anything.
    for name in $old_names; do
        old="$stage/runtime/bin/$name"
        installed=$(awk -v n="bin/$name" '$2 == n && length($1) == 64 {print $1}' "$stage/runtime.sha256")
        case "$installed" in ''|*[!0-9a-f]*) fail "invalid installed digest: $name" ;; esac
        [ "${#installed}" = 64 ] && [ -f "$old" ] && [ ! -L "$old" ] &&
            [ "$(stat -c '%u:%h' "$old")" = 0:1 ] &&
            [ "$(hash_of "$old")" = "$installed" ] ||
            fail "old runtime integrity failure: $name"
    done
    if [ "$stock_runtime" = 1 ]; then
        if [ "$stock_refresh" = 0 ]; then
            for name in oneios-stock-session thermalctl; do
                [ ! -e "$stage/runtime/bin/$name" ] && [ ! -L "$stage/runtime/bin/$name" ] ||
                    fail "unexpected existing stock binary: $name"
            done
        fi
        [ "$(find "$stage/runtime" -type f | wc -l)" -eq "$old_count" ] &&
            [ -z "$(find "$stage/runtime" -type l -print -quit)" ] ||
            fail "unexpected runtime contents; preserve and inspect"
    fi
    mkdir -m 700 "$incoming/runtime-next" "$incoming/runtime-next/bin" ||
        fail "cannot allocate replacement native runtime"
    : > "$incoming/runtime-next.sha256"
    for name in $names; do
        source="$incoming/native/$name"
        old="$stage/runtime/bin/$name"
        dest="$incoming/runtime-next/bin/$name"
        if [ "$display_refresh" = 1 ]; then
            # Exact dex-only replacement. Keep all other binaries byte-for-byte.
            [ "$name" = oneios-display.dex ] || source="$old"
        elif [ "$stock_refresh" = 1 ]; then
            case "$name" in
                xnuhost|oneios-stock-session) ;;
                oneios-display.dex) [ "$ui_refresh" = 1 ] || source="$old" ;;
                *) source="$old" ;;
            esac
        fi
        [ -f "$source" ] && [ ! -L "$source" ] &&
            [ "$(stat -c %s "$source")" -ge 256 ] ||
            fail "invalid incoming native artifact: $name"
        expected=$(awk -v n="$name" '$2 == n && length($1) == 64 {print $1}' "$incoming/native.sha256")
        case "$expected" in ''|*[!0-9a-f]*) fail "invalid native digest entry: $name" ;; esac
        [ "${#expected}" = 64 ] && [ "$(hash_of "$source")" = "$expected" ] ||
            fail "native source hash mismatch: $name"
        perm=400
        case "$name" in xnuhost|oneios-display|oneios-stock-session|thermalctl) perm=700 ;; esac
        install -m "$perm" "$source" "$dest" ||
            fail "cannot install replacement native artifact: $name"
        [ "$(hash_of "$dest")" = "$expected" ] ||
            fail "native replacement checksum mismatch: $name"
        printf '%s  bin/%s\n' "$expected" "$name" >> "$incoming/runtime-next.sha256" ||
            fail "cannot record replacement native digest"
        printf 'NATIVE_RUNTIME_SHA256=%s:%s\n' "$name" "$expected"
    done
    if [ "$stock_runtime" = 1 ]; then
        grep -Fq 'STOCK_GUEST_START=AUTHORIZED_BY_CONTROLLER' "$incoming/runtime-next/bin/xnuhost" ||
            fail "missing stock startup integration marker"
        "$incoming/runtime-next/bin/oneios-stock-session" --build-info |
            grep -q 'SM8850_STOCK_OWNER_ABI=1' || fail "stock owner ABI mismatch"
    fi
    [ ! -e "$stage/image.ready.runtime-pending" ] &&
        [ ! -L "$stage/image.ready.runtime-pending" ] ||
        fail "previous interrupted native runtime upgrade: manual recovery required"
    [ ! -L "$stage/.rollback" ] || fail "untrusted rollback folder"
    [ -d "$stage/.rollback" ] || mkdir -m 700 "$stage/.rollback" ||
        fail "cannot create rollback folder"
    root_dir "$stage/.rollback" || fail "untrusted rollback folder"
    archive=$(mktemp -d "$stage/.rollback/runtime.XXXXXXXX") ||
        fail "cannot allocate native runtime backup"
    root_dir "$archive" || fail "untrusted runtime archive"
    # Revoke guest admission FIRST. Every failure from here leaves the
    # ready marker absent; old binaries and manifest stay in the archive.
    mv "$stage/image.ready" "$stage/image.ready.runtime-pending" ||
        fail "cannot disarm stage for native runtime upgrade"
    mv "$stage/runtime" "$archive/runtime" ||
        fail "cannot preserve previous runtime"
    mv "$stage/runtime.sha256" "$archive/runtime.sha256" ||
        fail "cannot preserve previous runtime manifest"
    mv "$incoming/runtime-next" "$stage/runtime" ||
        fail "cannot publish new native runtime"
    mv "$incoming/runtime-next.sha256" "$stage/runtime.sha256" ||
        fail "cannot publish new runtime manifest"
    sync
    mv "$stage/image.ready.runtime-pending" "$stage/image.ready" ||
        fail "cannot re-enable stage after native runtime upgrade"
    echo "NATIVE_RUNTIME_UPGRADE=PASS_BACKUP_PRESERVED:$archive"
    echo "APFS_DATA=CONSUMED_STILL_REQUIRES_SEPARATE_REARM"
    if [ "$stock_runtime" = 1 ]; then
        echo "STOCK_RUNTIME_STAGE=PASS; LIVE_ADMISSION=NONE"
    fi
    echo "LIVE_FRAMEWORK_STOP=NO"
}
# END SM8850_NATIVE_RUNTIME_UPGRADE
if [ "$operation" = upgrade-runtime ] || [ "$operation" = upgrade-stock-runtime ] ||
   [ "$operation" = refresh-stock-runtime ] || [ "$operation" = refresh-stock-display ] ||
   [ "$operation" = refresh-stock-ui ]; then
    upgrade_native_runtime
    exit 0
fi
# BEGIN SM8850_KERNEL_UPGRADE
# Do not call install_stage: this transaction never refreshes recovery scripts,
# thermal manifests, native runtime or the consumed APFS Data.
upgrade_guest_kernel() {
    case "${1:-upgrade-kernel}" in
        upgrade-kernel) replace_names='kernel.kc kernel.kc.hashes manifest.json'; tag=kernel; record=new-kernel-record.json ;;
        upgrade-driver) replace_names='kernel.kc.gpuaddon kernel.kc.trustcache manifest.json'; tag=driver; record=new-driver-record.json ;;
        *) fail 'invalid image upgrade operation' ;;
    esac
    private_kernel_file() {
        [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u:%a:%h' "$1")" = 0:600:1 ]
    }
    root_dir "$stage" && root_dir "$stage/image" || fail "untrusted image stage"
    [ ! -L "$stage/start.lock" ] || fail "untrusted start lock"
    exec 8>>"$stage/start.lock"
    flock -n 0 0<&8 || fail "a switch or stage operation is starting"
    state=$(cat "$stage/control/state" 2>/dev/null || :)
    case "$state" in
        starting|running|returning)
            [ -s "$stage/control/boot" ] &&
                [ "$(cat "$stage/control/boot")" != "$(cat /proc/sys/kernel/random/boot_id)" ] ||
                fail "experimental session still open on this boot" ;;
    esac
    if pidof xnuhost xnuhost-gui-bench xnuhost-tasks OneiOSDisplay oneios-display >/dev/null 2>&1; then
        fail "guest or display helper active during kernel upgrade"
    fi
    [ "$(getprop init.svc.zygote)" = running ] && pidof system_server >/dev/null 2>&1 ||
        fail "Framework unavailable"
    private_kernel_file "$stage/data.consumed" || fail "kernel upgrade requires consumed Data; rearm separately"
    private_kernel_file "$stage/image.ready" &&
        [ "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s ] ||
        fail "kernel upgrade requires finalized image"
    for pending in "$stage"/image.ready.*-pending; do
        [ ! -e "$pending" ] && [ ! -L "$pending" ] || fail "interrupted stage transaction: $pending"
    done
    grep -qx 'format=1' "$stage/image.conf" && grep -qx 'build=24A446' "$stage/image.conf" &&
        grep -qx 'xnuhost=bin/xnuhost' "$stage/runtime.conf" ||
        fail "unexpected image or runtime profile"
    for name in image.sha256 image.ids; do
        private_kernel_file "$stage/$name" &&
            cmp -s "$stage/$name" "$incoming/old.$name" ||
            fail "stage inventory changed during host preparation: $name"
    done
    cmp -s "$stage/image/manifest.json" "$incoming/old.manifest.json" ||
        fail "manifest changed during host preparation"
    # Recheck EVERY stored inode/size/mtime without rereading the giant APFS
    # volumes. Hash the kernel, its chunks, manifest and both sidecars.
    while read -r identity name; do
        case "$name" in ''|/*|*..*|*[!a-zA-Z0-9._/+-]*) fail "unsafe image identity path" ;; esac
        old="$stage/image/$name"
        [ "$(realpath "$old")" = "$old" ] && private_kernel_file "$old" &&
            [ "$(stat -c '%d:%i:%s:%Y' "$old")" = "$identity" ] ||
            fail "installed image identity mismatch: $name"
    done < "$stage/image.ids"
    for name in kernel.kc kernel.kc.hashes manifest.json kernel.kc.gpuaddon kernel.kc.trustcache; do
        expected=$(awk -v n="$name" '$2==n && length($1)==64 {print $1}' "$stage/image.sha256")
        [ "$expected" = "$(hash_of "$stage/image/$name")" ] ||
            fail "installed kernel or sidecar hash mismatch: $name"
    done
    [ "$(wc -l < "$incoming/next.sha256")" -eq 3 ] || fail "expected exactly three replacement hashes"
    : > "$incoming/next.ids"
    for name in $replace_names; do
        new="$incoming/new/$name"
        expected=$(awk -v n="$name" '$2==n && length($1)==64 {print $1}' "$incoming/next.sha256")
        case "$expected" in ''|*[!0-9a-f]*) fail "invalid replacement digest: $name" ;; esac
        [ "$expected" = "$(hash_of "$new")" ] && private_kernel_file "$new" ||
            fail "replacement hash or identity mismatch: $name"
        [ "$(stat -c %d "$new")" = "$(stat -c %d "$stage/image")" ] ||
            fail "replacement is not on the image filesystem"
        printf '%s  %s\n' "$(stat -c '%d:%i:%s:%Y' "$new")" "$name" >> "$incoming/next.ids"
    done
    # Rewrite only three rows; all other stage hash and identity rows stay intact.
    for kind in sha256 ids; do
        awk 'NR==FNR { nextval[$2]=$1; next }
             $2 in nextval { print nextval[$2] "  " $2; next }
             { print }' "$incoming/next.$kind" "$stage/image.$kind" > "$incoming/image.$kind"
        [ "$(wc -l < "$incoming/image.$kind")" = "$(wc -l < "$stage/image.$kind")" ] ||
            fail "replacement inventory length changed"
    done
    [ "$(df -Pk "$stage" | awk 'NR==2 {print $4}')" -ge "$((MIN_FREE + 65536))" ] ||
        fail "kernel upgrade would cross storage reserve"
    [ ! -L "$stage/.rollback" ] || fail "untrusted rollback folder"
    [ -d "$stage/.rollback" ] || mkdir -m 700 "$stage/.rollback"
    root_dir "$stage/.rollback" || fail "untrusted rollback folder"
    private_kernel_file "$incoming/$record" || fail "missing private upgrade record"
    archive=$(mktemp -d "$stage/.rollback/$tag.XXXXXXXX") || fail "cannot allocate image rollback"
    mkdir -m 700 "$archive/image"
    cp -p "$stage/image.ready" "$archive/image.ready"
    cp -p "$incoming/$record" "$archive/$record"
    cp -p "$incoming/next.sha256" "$archive/next.sha256"
    if [ "$tag" = kernel ]; then
        echo "KERNEL_ROLLBACK_ARCHIVE=$archive"
    else
        echo "GPU_DRIVER_ROLLBACK_ARCHIVE=$archive"
    fi
    # Revoke admission before the first rename. Every interrupted publication
    # remains disarmed; the old inodes are preserved in the archive or stage.
    mv "$stage/image.ready" "$stage/image.ready.$tag-pending"
    sync
    for name in $replace_names; do
        mv "$stage/image/$name" "$archive/image/$name"
    done
    for name in image.sha256 image.ids; do
        mv "$stage/$name" "$archive/$name"
    done
    for name in $replace_names; do
        mv "$incoming/new/$name" "$stage/image/$name"
    done
    for name in image.sha256 image.ids; do
        mv "$incoming/$name" "$stage/$name"
    done
    for name in $replace_names; do
        expected=$(awk -v n="$name" '$2==n {print $1}' "$stage/image.sha256")
        identity=$(awk -v n="$name" '$2==n {print $1}' "$stage/image.ids")
        [ "$expected" = "$(hash_of "$stage/image/$name")" ] &&
            [ "$identity" = "$(stat -c '%d:%i:%s:%Y' "$stage/image/$name")" ] ||
            fail "published kernel inventory mismatch: $name"
    done
    sync
    mv "$stage/image.ready.$tag-pending" "$stage/image.ready"
    sync
    if [ "$tag" = kernel ]; then
        echo "KERNEL_UPGRADE=PASS_BACKUP_PRESERVED:$archive"
        echo "GPU_ADDON_AND_TRUSTCACHE=UNCHANGED_RUNTIME_COMPATIBILITY_UNTESTED"
    else
        echo "GPU_DRIVER_UPGRADE=PASS_BACKUP_PRESERVED:$archive"
        echo "GPU_ADDON_SHA256=$(hash_of "$stage/image/kernel.kc.gpuaddon")"
        echo "GPU_TRUSTCACHE_SHA256=$(hash_of "$stage/image/kernel.kc.trustcache")"
        echo "GPU_DRIVER_RUNTIME_COMPATIBILITY=UNTESTED"
    fi
    echo "KERNEL_SHA256=$(hash_of "$stage/image/kernel.kc")"
    echo "APFS_DATA=CONSUMED_STILL_REQUIRES_SEPARATE_REARM"
    echo "LIVE_FRAMEWORK_STOP=NO"
}
# END SM8850_KERNEL_UPGRADE
if [ "$operation" = upgrade-kernel ] || [ "$operation" = upgrade-driver ]; then
    upgrade_guest_kernel "$operation"
    exit 0
fi
if [ "$operation" = prune-retired-data ] || [ "$discard_retired" = 1 ]; then
    [ -f "$incoming/prune-retired-data.sh" ] && [ ! -L "$incoming/prune-retired-data.sh" ] ||
        fail "missing retired Data prune helper"
    . "$incoming/prune-retired-data.sh"
fi
if [ "$operation" = prune-retired-data ]; then
    [ -d "$stage" ] && root_dir "$stage" && [ ! -L "$stage/start.lock" ] ||
        fail "untrusted retired Data stage or lock"
    exec 8>>"$stage/start.lock"
    flock -n 0 0<&8 || fail "a switch or stage operation is starting"
    prune_retired_data_locked
    echo "LIVE_FRAMEWORK_STOP=NO"
    exit 0
fi
chmod 700 "$incoming/image-copy"
printf 'SM8850 reflink probe\n' > "$incoming/source"
: > "$incoming/destination"
if "$incoming/image-copy" reflink "$incoming/source" "$incoming/destination"; then
    cmp -s "$incoming/source" "$incoming/destination" || fail "errored reflink validation"
    printf 'changed clone\n' > "$incoming/destination"
    grep -qx 'SM8850 reflink probe' "$incoming/source" || fail "reflink write changed the source"
    clone=reflink
else
    [ "$?" = 3 ] || fail "unexpected failure in reflink probe"
    clone=sparse
    truncate -s 2M "$incoming/source"
    : > "$incoming/sparse"
    "$incoming/image-copy" sparse "$incoming/source" "$incoming/sparse"
    cmp -s "$incoming/source" "$incoming/sparse" || fail "sparse copy changed probe data"
    printf 'Sparse probe size=%s bytes, allocated=%s blocks\n' \
        "$(stat -c %s "$incoming/sparse")" "$(stat -c %b "$incoming/sparse")"
fi
printf 'Filesystem %s, selected clone method %s\n' "$(stat -f -c %T "$incoming")" "$clone"
[ "$operation" != probe ] || exit 0
if pidof xnuhost xnuhost-gui-bench xnuhost-tasks OneiOSDisplay oneios-display >/dev/null; then
    fail "benchmark or display process active"
fi

# Every attempted guest takeover consumes the APFS clone before Framework
# stop. The earlier real guest subsequently WROTE to that private clone.
# Rearm only from the ORIGINAL benchmark Data seed, never from consumed
# guest Data. Keep the previous Data and data.consumed as an archived pair;
# preserve evidence even when guest Data was modified. No image rebuild.
if [ "$operation" = rearm-data ]; then
    install_stage
    # One physical failure was specifically Android BusyBox refusing a
    # single-file remount. Verify the REPLACEMENT directory-bind strategy
    # using the phone's own BusyBox, F2FS and isolated mount namespace,
    # while One UI and its Framework are healthy. No global mount changes.
    bb_probe=
    for candidate in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
        [ ! -x "$candidate" ] || { bb_probe=$candidate; break; }
    done
    [ -n "$bb_probe" ] || fail "root manager BusyBox missing for isolated mount probe"
    mkdir -m 700 "$incoming/mount-source" "$incoming/mount-target" ||
        fail "cannot create mount namespace probe"
    mkdir -p "$incoming/mount-source/data" "$incoming/mount-source/session/tmp" "$incoming/mount-source/control"
    # BusyBox on this Samsung failed a single-operand remount even for a
    # directory bind; use SOURCE+TARGET as in the live guest --inner path.
    # The probe must run in an unshared namespace while One UI is running.
    if ! "$bb_probe" unshare -m /system/bin/sh -s -- "$incoming/mount-source" "$incoming/mount-target" "$bb_probe" <<'ONEIOS_MOUNT_PROBE'
set -eu
src=$1 dst=$2 bb=$3
"$bb" mount --make-rprivate /
"$bb" mount --bind "$src" "$dst"
for d in data session; do
    "$bb" mount --bind "$dst/$d" "$dst/$d"
done
"$bb" mount -o remount,bind,ro "$dst" "$dst"
if true 2>/dev/null > "$dst/.unexpected-write"; then exit 12; fi
if true 2>/dev/null > "$dst/control/.unexpected-write"; then exit 13; fi
for writable in "$dst/data" "$dst/session/tmp"; do
    p="$writable/.probe-write.$$"
    (set -C; true 2>/dev/null > "$p") || exit 14
    rm -f "$p" || exit 15
done
ONEIOS_MOUNT_PROBE
    then
        fail "Android BusyBox cannot create read-only guest stage and writable Data/session mounts"
    fi
    echo "SM8850_MOUNT_NAMESPACE_PROBE=PASS_NO_FRAMEWORK_STOP"
    [ "$(cat "$stage/image.ready" 2>/dev/null)" = sm8850-ios27-3d-8cpu-600s ] &&
        [ "$(sed -n 's/^xnuhost=//p' "$stage/runtime.conf" 2>/dev/null)" = bin/xnuhost ] ||
        fail "prepared 3D image/runtime stage was not verified"
    [ -f "$stage/data.consumed" ] && [ ! -L "$stage/data.consumed" ] &&
        [ "$(stat -c '%u:%a:%h' "$stage/data.consumed")" = 0:600:1 ] ||
        fail "the one-shot APFS Data consumption record is missing or untrusted"
    [ -d "$stage/data" ] && root_dir "$stage/data" ||
        fail "consumed Data directory missing or untrusted"
    extra=$(find "$stage/data" -mindepth 1 -maxdepth 1 ! -name data.img ! -name unique-chip-id -print -quit)
    [ -z "$extra" ] || fail "consumed Data has unexpected files; preserve and inspect manually"
    if [ "$discard_retired" = 1 ]; then
        prune_retired_data_locked
    fi
    # Prefer the established full logical-size budget. On low-space phones
    # only, use the same measured sparse helper as the visual runner. It
    # pre-scans nonzero 4 KiB pages before writing Data payload and requires
    # the 30 GiB reserve, 64 MiB headroom and an additional 2 GiB margin.
    rearm_free=$(df -Pk "$stage" | awk 'NR==2 {print $4}')
    case "$rearm_free" in ''|*[!0-9]*) fail "unreadable Data rearm free space" ;; esac
    rearm_clone="$clone"
    if [ "$rearm_free" -lt "$((MIN_FREE + 8388608 + 65536))" ]; then
        [ "$rearm_free" -ge "$((MIN_FREE + 65536 + 2097152))" ] ||
            fail "not enough free space for reserve and compact copy margin"
        rearm_clone=compact
        echo "APFS_REARM_COPY=MEASURED_COMPACT; STORAGE_RESERVE_UNCHANGED"
    fi
    # The original benchmark Data is a DIFFERENT file from the guest's
    # private, already-consumed clone. The guest is allowed to modify its
    # clone, so equality with the original is NOT a valid rearm predicate.
    # Still verify each original file's fixed path, size, regular inode,
    # single link, SHA-256 and stable identity throughout cloning.
    # Historical source authenticity cannot be inferred from a newly
    # computed hash; this is the operator-selected existing benchmark seed.
    mkdir -m 700 "$incoming/data" || fail "cannot prepare isolated replacement Data"
    for name in data.img unique-chip-id; do
        old="$stage/data/$name"
        source="$bench/data/$name"
        [ -f "$old" ] && [ ! -L "$old" ] &&
            [ "$(stat -c '%u:%a:%h' "$old")" = 0:600:1 ] ||
            fail "consumed Data input is not private: $name"
        [ "$(realpath "$source")" = "$source" ] && [ -f "$source" ] &&
            [ ! -L "$source" ] || fail "original Data seed is unsafe: $name"
        expected_size=8
        [ "$name" != data.img ] || expected_size=8589934592
        [ "$(stat -c %s "$old")" = "$expected_size" ] &&
            [ "$(stat -c %s "$source")" = "$expected_size" ] ||
            fail "APFS Data size changed: $name"
        [ "$(stat -c %h "$source")" = 1 ] &&
            [ "$(stat -c '%d:%i' "$source")" != "$(stat -c '%d:%i' "$old")" ] ||
            fail "APFS original seed aliases the already-consumed guest Data: $name"
        source_id=$(file_id "$source") || fail "cannot identify Data seed: $name"
        source_sha=$(hash_of "$source") || fail "cannot hash original Data seed: $name"
        old_id=$(file_id "$old") || fail "cannot identify guest Data: $name"
        old_sha=$(hash_of "$old") || fail "cannot hash consumed guest Data: $name"
        [ "$(file_id "$old")" = "$old_id" ] ||
            fail "consumed guest Data changed during rearm inspection: $name"
        if [ "$old_sha" != "$source_sha" ]; then
            # Expected after a REAL iOS guest ran. The consumed guest's
            # writable state will be MOVED TO AN ARCHIVE, never overwritten.
            echo "APFS_CONSUMED_GUEST_DATA=MODIFIED_PRESERVE_OLD:$name"
            echo "APFS_REARM_ORIGINAL_SOURCE=EXISTING_BENCHMARK_SEED_NOT_HISTORICALLY_ATTESTED"
        else
            echo "APFS_CONSUMED_GUEST_DATA=MATCHES_SOURCE_STILL_PRESERVE_OLD:$name"
        fi
        printf '%s  %s\n' "$old_sha" "$name" >> "$incoming/consumed-data.sha256" ||
            fail "cannot record consumed guest Data digest"
        printf '%s  %s\n' "$source_sha" "$name" >> "$incoming/rearm-source.sha256" ||
            fail "cannot record benchmark seed digest"
        dest="$incoming/data/$name"
        (set -C; true > "$dest") || fail "replacement Data output already exists: $name"
        method="$clone"
        [ "$name" != data.img ] || method="$rearm_clone"
        timeout -s TERM 900 "$incoming/image-copy" "$method" "$source" "$dest" ||
            fail "failed to clone untouched APFS source: $name (check compact required bytes)"
        [ "$(stat -c '%s:%h' "$dest")" = "$expected_size:1" ] &&
            [ "$(stat -c '%d:%i' "$dest")" != "$(stat -c '%d:%i' "$source")" ] &&
            [ "$(hash_of "$dest")" = "$source_sha" ] &&
            [ "$(file_id "$source")" = "$source_id" ] ||
            fail "replacement Data clone hash or source identity changed: $name"
        echo "APFS_DATA_FRESH_CLONE_VERIFIED=$name"
    done
    sync
    [ "$(df -Pk "$stage" | awk 'NR==2 {print $4}')" -ge "$((MIN_FREE + 65536))" ] ||
        fail "Data rearm would cross reserve; existing guest Data and ready marker unchanged"
    [ ! -e "$stage/image.ready.rearm-pending" ] &&
        [ ! -L "$stage/image.ready.rearm-pending" ] ||
        fail "previous incomplete Data rearm; manual recovery required"
    [ ! -L "$stage/.retired-data" ] || fail "untrusted consumed Data archive"
    [ -d "$stage/.retired-data" ] ||
        mkdir -m 700 "$stage/.retired-data" || fail "cannot create consumed Data archive"
    root_dir "$stage/.retired-data" || fail "untrusted consumed Data archive"
    archive=$(mktemp -d "$stage/.retired-data/consumed.XXXXXXXX") ||
        fail "cannot allocate consumed Data archive"
    root_dir "$archive" || fail "untrusted consumed Data archive entry"
    # Fail-closed: revoke guest admission FIRST. No crash or concurrent
    # observer may see a ready marker while Data is being replaced.
    mv "$stage/image.ready" "$stage/image.ready.rearm-pending" ||
        fail "could not disarm staged image for Data rearm"
    mv "$stage/data" "$archive/data" ||
        fail "could not archive consumed APFS Data"
    mv "$stage/data.consumed" "$archive/data.consumed" ||
        fail "could not archive consumed Data record"
    # Archive both hashes for later comparison without modifying the
    # 8 GiB guest snapshot or its historical consumption marker.
    mv "$incoming/consumed-data.sha256" "$archive/consumed-data.sha256" ||
        fail "could not archive consumed guest Data digests"
    mv "$incoming/rearm-source.sha256" "$archive/rearm-source.sha256" ||
        fail "could not archive benchmark seed digests"
    mv "$incoming/data" "$stage/data" ||
        fail "could not publish new isolated APFS Data"
    sync
    mv "$stage/image.ready.rearm-pending" "$stage/image.ready" ||
        fail "could not re-arm verified image after fresh Data publish"
    echo "APFS_DATA_REARMED=YES"
    echo "PREVIOUS_DATA_ARCHIVED=$archive"
    if [ "$discard_retired" = 1 ]; then
        # Fresh clone is already independently verified and published. Retain
        # the previous consumption token and both hash inventories, not its
        # multi-GiB guest-writable payload. A prune error must not undo rearm.
        prune_retired_data_locked
    fi
    echo "LIVE_FRAMEWORK_STOP=NO"
    exit 0
fi

# The host validates the allowlist and supplies expected hashes from the
# validated bench. Runtime and image trees are assembled from listed files.
[ -s "$incoming/bench.sha256" ] || fail "empty benchmark manifest"
mkdir "$incoming/image" "$incoming/runtime" "$incoming/data"
mkdir -m 700 "$incoming/runtime/bin"
while read -r sha path; do
    case "$path" in image/*) ;; *) fail "unexpected non-image artifact path" ;; esac
    canonical=$(realpath "$bench/$path") || fail "source missing: $path"
    [ "$canonical" = "$bench/$path" ] && [ -f "$canonical" ] || fail "source is not a regular benchmark file: $path"
done < "$incoming/bench.sha256"
for name in data.img unique-chip-id; do
    [ "$(realpath "$bench/data/$name")" = "$bench/data/$name" ] && [ -f "$bench/data/$name" ] ||
        fail "invalid APFS Data input $name"
done
[ "$(stat -c %s "$bench/data/data.img")" = 8589934592 ] &&
    [ "$(stat -c %s "$bench/data/unique-chip-id")" = 8 ] || fail "unexpected APFS Data input sizes"

free=$(df -Pk "$incoming" | awk 'NR==2 {print $4}')
estimated=0
if [ "$clone" = sparse ]; then
    # Reserve the source's full logical sizes. Sparse copying can use less,
    # and F2FS compression can make a destination larger than stat's blocks.
    estimated=$(
        { awk '{print $2}' "$incoming/bench.sha256"; printf '%s\n' data/data.img data/unique-chip-id; } |
            while read -r path; do stat -c %s "$bench/$path" || exit 2; done |
            awk '{ bytes += $1 } END { printf "%.0f", int((bytes + 1023)/1024) }'
    )
fi
printf 'free=%s KiB reserve=%s KiB clone_upper_bound=%s KiB\n' "$free" "$MIN_FREE" "$estimated"
[ "$free" -ge "$((MIN_FREE + estimated + 65536))" ] ||
    fail "insufficient space for an isolated snapshot and the benchmark reserve"

install_stage
# Earlier reboot-only smokes intentionally created an EMPTY $stage/data
# even though no iOS guest was ever started. Preserve any non-empty tree,
# but allow replacing this verified empty placeholder with a fresh clone.
if [ -d "$stage/data" ]; then
    root_dir "$stage/data" || fail "untrusted existing stage Data placeholder"
    [ ! -L "$stage/data" ] || fail "stage Data is a symlink"
    [ ! -e "$stage/data.consumed" ] || fail "one-shot Data was already used"
    [ -z "$(find "$stage/data" -mindepth 1 -maxdepth 1 -print -quit)" ] ||
        fail "existing Data directory has contents; preserve it"
    rmdir "$stage/data" || fail "could not retire empty smoke Data placeholder"
fi
for name in runtime image data runtime.conf image.conf runtime.sha256 image.sha256 image.ids image.ready; do
    [ ! -e "$stage/$name" ] && [ ! -L "$stage/$name" ] || fail "existing output $name needs preservation"
done

copy_one() {
    from=$1 to=$2 expected=$3
    [ "$(realpath "$from")" = "$from" ] && [ -f "$from" ] || fail "source changed: $from"
    before=$(file_id "$from") || fail "source identity unavailable: $from"
    mkdir -p "${to%/*}"
    (set -C; true > "$to") || fail "destination already exists"
    "$incoming/image-copy" "$clone" "$from" "$to" || fail "clone failed: $from"
    [ "$(stat -c '%s:%h' "$to")" = "$(stat -c %s "$from"):1" ] &&
        [ "$(stat -c '%d:%i' "$from")" != "$(stat -c '%d:%i' "$to")" ] || fail "clone identity/size mismatch: $from"
    [ "$(hash_of "$to")" = "$expected" ] && [ "$(file_id "$from")" = "$before" ] ||
        fail "clone hash or source identity changed: $from"
    printf '%s %s bytes %s\n' "$clone" "$(stat -c %s "$to")" "${to#"$incoming/"}"
}

: > "$incoming/runtime.sha256"
: > "$incoming/image.sha256"
: > "$incoming/image.ids"
while read -r sha path; do
    dest=$path
    copy_one "$bench/$path" "$incoming/$dest" "$sha"
    printf '%s  %s\n' "$sha" "${dest#*/}" >> "$incoming/${dest%%/*}.sha256"
    if [ "${dest%%/*}" = image ]; then
        printf '%s  %s\n' "$(stat -c '%d:%i:%s:%Y' "$incoming/$dest")" "${dest#*/}" >> "$incoming/image.ids"
    fi
done < "$incoming/bench.sha256"
for name in data.img unique-chip-id; do
    from="$bench/data/$name"
    data_before=$(file_id "$from")
    data_sha=$(hash_of "$from")
    copy_one "$from" "$incoming/data/$name" "$data_sha"
    [ "$(file_id "$from")" = "$data_before" ] || fail "APFS source changed while hashing"
done
# Import the exact 3D/touch-capable binaries from the same local build as
# the validated non-takeover SHM demo. Never accept old 2D bench binaries
# as the active takeover runtime. Validate on device after the ADB tar upload.
[ -f "$incoming/native.sha256" ] && [ ! -L "$incoming/native.sha256" ] ||
    fail "signed 3D runtime artifact checksum list missing"
[ "$(wc -l < "$incoming/native.sha256")" -eq 4 ] ||
    fail "the GPU-3D artifact list must have exactly four expected files"
for name in xnuhost oneios-display oneios-display.dex liboneios-display.so; do
    path="$incoming/native/$name"
    [ -f "$path" ] && [ ! -L "$path" ] || fail "native 3D artifact missing: $name"
    expected=$(awk -v n="$name" '$2 == n && length($1) == 64 {print $1}' "$incoming/native.sha256")
    case "$expected" in ''|*[!0-9a-f]*) fail "bad GPU artifact hash for $name" ;; esac
    [ "${#expected}" = 64 ] || fail "invalid GPU hash length for $name"
    [ "$(hash_of "$path")" = "$expected" ] ||
        fail "GPU artifact was modified while uploading: $name"
    [ "$(stat -c %s "$path")" -ge 256 ] || fail "empty GPU artifact: $name"
    [ ! -L "$incoming/runtime/bin/$name" ] || fail "symlinked runtime target: $name"
    install -m 700 "$path" "$incoming/runtime/bin/$name" ||
        fail "could not stage GPU artifact $name"
    [ "$(hash_of "$incoming/runtime/bin/$name")" = "$expected" ] ||
        fail "GPU runtime staging hash mismatch: $name"
    awk -v n="bin/$name" '$2 != n {print}' "$incoming/runtime.sha256" > "$incoming/runtime.sha256.new" ||
        fail "cannot update staged runtime hash list"
    mv "$incoming/runtime.sha256.new" "$incoming/runtime.sha256"
    printf '%s  bin/%s\n' "$expected" "$name" >> "$incoming/runtime.sha256"
done
chmod 700 "$incoming/runtime/bin/xnuhost" "$incoming/runtime/bin/oneios-display"
chmod 400 "$incoming/runtime/bin/liboneios-display.so" "$incoming/runtime/bin/oneios-display.dex"
printf 'version=sm8850-ios27-3d-8cpu-600s\nsession_abi=1\nxnuhost=bin/xnuhost\nimage_formats=1\nplaceholder=0\n' > "$incoming/runtime.conf"
printf 'format=1\nversion=27.0.1\nbuild=24A446\n' > "$incoming/image.conf"
[ "$(df -Pk "$stage" | awk 'NR==2 {print $4}')" -ge "$MIN_FREE" ] || fail "benchmark reserve crossed"
# Publish the completion marker last. An interrupted installation is
# incomplete and will never be admitted by the switch.
for name in data image runtime image.sha256 image.ids image.conf runtime.sha256 runtime.conf; do
    mv "$incoming/$name" "$stage/$name"
done
sync
printf 'sm8850-ios27-3d-8cpu-600s\n' > "$stage/image.ready"
echo "Verified GPU-3D xnuhost/display, 8-vCPU configuration and independent one-shot APFS Data snapshot staged at $stage"
echo "GUEST_TAKEOVER_LIVE_AUTHORIZED=NO (requires separate watchdog and unassisted-recovery qualification)"

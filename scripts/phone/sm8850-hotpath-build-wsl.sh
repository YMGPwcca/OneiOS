#!/usr/bin/env bash
# Hot-path candidate build and audit only. Never contact ADB or stage/boot the phone.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
out=$(realpath "$3")
old=$(realpath "$4")
# Explicitly reuse the physically observed Hot Path guest when only host
# graphics code changed. The fourth argument is its native directory.
reuse_guest=${ONEIOS_HOTPATH_REUSE_GUEST:-0}
render_scale=${ONEIOS_HOTPATH_RENDER_SCALE:-3}
build_metal=${ONEIOS_HOTPATH_BUILD_METAL:-0}
ui_latency=${ONEIOS_HOTPATH_UI_LATENCY:-0}
case "$ui_latency" in 0|1) ;; *) exit 2;; esac
if [ "$ui_latency" = 1 ]; then
    test "$reuse_guest:$render_scale:$build_metal" = 1:2:0
fi
case "$build_metal" in 0|1|rt|both) ;; *) echo "invalid Metal build flag"; exit 2;; esac
case "$reuse_guest" in 0|1) ;; *) echo "invalid guest reuse"; exit 2;; esac
case "$render_scale" in 2|3) ;; *) echo "invalid render scale"; exit 2;; esac
cache=$(realpath -m "${5:-$repo/out/kernel-inputs/24A446/kernelcache.macho}")
test "$(git -C "$repo" rev-parse FETCH_HEAD)" = "$rev"
test -d "$out" && test -z "$(ls -A "$out")"
# Only the canonical cache path may be provisioned automatically; a missing
# explicit alternative must never silently select a different input.
default_cache=$(realpath -m "$repo/out/kernel-inputs/24A446/kernelcache.macho")
if [ "$reuse_guest" = 0 ] && [ ! -f "$cache" ] && [ "$cache" != "$default_cache" ]; then
    echo "MISSING_EXPLICIT_PINNED_KERNELCACHE=$cache"
    exit 2
fi
oneos=$(git -C "$repo" rev-parse "$rev:app")
if [ "$ui_latency" = 1 ]; then
    test "$oneos" = aedf87e52b3c5bd9cb27356acdf16a272d2c711c
else
    test "$oneos" = 7a6c96417fcdb2bfce3a389ec0954cb17ecfb5ca
fi
base=7066675a0685508b1eeaa7e9e856a53bca3e29e5
base_os=88e44943f3406bc86a2e8c8e69ca7e3fc304c96e
prior=d4dff09e39f7466f2a64c4a71fb6a816edfe59f1
old_x=3ff98790cf07f7f761a3865b951fa7d19c660125dd6a4dd0ab60b6e9172ddb7a
old_o=08c3e5fe97467e6ddee22c8a11bcbaedf02b959e034dbb601105c820d4fc03f3
old_k=6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319
dex=8d47d63bb436df0f59dbaff1913ee26e05486c45d97cbc6268e44a7ca45d7585
virgl=7e17c8e814e963912fc1e4e737137a31b5efa027
if [ "$ui_latency" = 1 ]; then
    # Physically observed RT + 2x predecessor, November 30.
    base=64898e1c8cba7029122c1238417fb201bb6f5bee
    base_os=7a6c96417fcdb2bfce3a389ec0954cb17ecfb5ca
    prior=$base
    old_x=68bedd40dabbb08408e844a89a9516d53ec0b26ef605b9cb7ed16db0c2609c9f
    old_o=c835ef25c2f8245baa7563ffffae0bc5200d931ac9eac01487ef15aabf9dbb68
    old_k=4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b
    git -C "$repo" merge-base --is-ancestor "$base" "$rev"
    git -C "$repo" diff --quiet "$base" "$rev" -- kernel profiles tools/oneios-tool runtime/xnuhost ':!runtime/xnuhost/tools/stock-session-owner.c'
elif [ "$reuse_guest" = 1 ]; then
    # Last booted candidate, session 5ad8b8ed29a145c2b5fda658517ce618.
    base=e1bc5e0397138f2169129de7bdb5e9b83d83ba37
    base_os=$oneos
    prior=$base
    old_x=a5be07cce255197be5066586fc97cb51aa44941b420fb4c7c74887ffaa71f56f
    old_o=34c2ad4c915cbacd5a8dc2e0bcc9119734c961cc9fe096294ca983b8c815726f
    old_k=4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b
    git -C "$repo" merge-base --is-ancestor "$base" "$rev"
    git -C "$repo" diff --quiet "$base" "$rev" -- kernel profiles tools/oneios-tool app
fi
old_dex=$dex
echo "===== VERIFY PHYSICALLY OBSERVED PREDECESSOR ====="
(
    cd "$old"
    sha256sum -c host.sha256
    sha256sum -c payload.sha256
    printf '%s  xnuhost\n%s  oneios-stock-session\n%s  oneios-display.dex\n' "$old_x" "$old_o" "$dex" | sha256sum -c -
    grep -Fx "ONEIOS=$base" source-revisions.txt
    grep -Fx "ONEOS=$base_os" source-revisions.txt
    if [ "$reuse_guest" = 1 ]; then
        grep -Fx "VIRGLRENDERER=$virgl" source-revisions.txt
        grep -Fx "EDGE_PROFILE=0" source-revisions.txt
        grep -Fx "COLD_RUN=4" source-revisions.txt
    else
        grep -Fx "EDGE_TOOLS_ONEIOS=$prior" source-revisions.txt
        grep -Fx "EDGE_SWITCHER_ONEOS=$oneos" source-revisions.txt
    fi
    grep -Fx "GUEST_KERNEL_SHA256=$old_k" source-revisions.txt
    grep -Fx 'CPU_PROFILE=default' source-revisions.txt
    grep -Fx "STOCK_PANEL_DISPLAY_DEX_SHA256=$dex" source-revisions.txt
    sha256sum -c --ignore-missing native.sha256
)
git -C "$repo/app" fetch --no-tags origin "$oneos" </dev/null
test "$(git -C "$repo/app" rev-parse FETCH_HEAD)" = "$oneos"
resume=0
if [ -n "${ONEIOS_HOTPATH_RESUME_WORKTREE:-}" ]; then
    test "$ui_latency:$reuse_guest:$render_scale:$build_metal" = 1:1:2:0
    previous=76b191a643b67714c2adf63bb8e85851db3fdb70
    previous_os=8f05c82f7e1d8f7ef5e894cbc12ec8f8e57ba641
    work=$(realpath "$ONEIOS_HOTPATH_RESUME_WORKTREE")
    tmp=$(dirname "$work")
    test "$work" = /tmp/oneios-hotpath.ybSLXM/source
    test "$(git -C "$work" rev-parse HEAD)" = "$previous"
    test "$(git -C "$work" rev-parse --path-format=absolute --git-common-dir)" = "$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)"
    git -C "$work" diff --quiet --ignore-submodules=all HEAD --
    test "$(git -C "$repo" rev-parse "$previous:app")" = "$previous_os"
    git -C "$repo" diff --quiet "$previous" "$rev" -- . ':!app' ':!scripts/phone/sm8850-hotpath-build-wsl.sh'
    git -C "$repo/app" diff --quiet "$previous_os" "$oneos" -- . ':!tests/test_sm8850_owned_groups.c'
    evidence=$(realpath "${ONEIOS_HOTPATH_RESUME_LOG:?previous CI log required}")
    grep -Fxq "SOURCE_WORKTREE=$work" "$evidence"
    grep -Fxq "ONEIOS=$previous ONEOS=$previous_os" "$evidence"
    grep -Fxq 'xnuhost tests: 26719 checks, 0 failed' "$evidence"
    grep -Fxq 'GPU_LANE_HANDOFF=PASS commands=100000 DEVICE_ACCESS=NONE' "$evidence"
    grep -Fxq 'loader tests: 180 checks, 0 failed' "$evidence"
    grep -Fxq 'FAIL line 204: !oneios_owned_groups_prepare_ui_latency(&x.g) (errno=1)' "$evidence"
    test -x "$work/runtime/xnuhost/build/host/test_xnuhost"
    test -x "$work/runtime/loader/build/host/test_loader"
    git -C "$work" -c submodule.recurse=false switch --detach "$rev"
    resume=1
    echo "RESUME_FROM_CFS_FIXTURE_FAILURE=YES"
    echo "PRIOR_CI_EVIDENCE=$evidence"
else
    tmp=$(mktemp -d /tmp/oneios-hotpath.XXXXXX)
    work=$tmp/source
    git -C "$repo" worktree add --detach "$work" "$rev"
fi
echo "SOURCE_WORKTREE=$work"
echo "ONEIOS=$rev ONEOS=$oneos"
cd "$work"
# Optional explicit reuse of an already built, revision-compatible host
# tool. Do not reuse source or patched XNU trees from a failed attempt.
# The toolchain bootstrap separately validates its own pinned stamp.
if [ -n "${ONEIOS_CPU_REUSE_WORKTREE:-}" ]; then
    reuse=$(realpath "$ONEIOS_CPU_REUSE_WORKTREE")
    test "$(git -C "$reuse" rev-parse --show-toplevel)" = "$reuse"
    test "$(git -C "$reuse" rev-parse HEAD:tools/oneios-tool)" = "$(git rev-parse HEAD:tools/oneios-tool)"
    git -C "$reuse" diff --quiet HEAD -- tools/oneios-tool
    if [ -x "$reuse/tools/oneios-tool/target/release/oneios-tool" ]; then
        export ONEIOS_TOOL="$reuse/tools/oneios-tool/target/release/oneios-tool"
        echo "REUSE_ONEIOS_TOOL=$ONEIOS_TOOL"
    fi
    if [ -f "$reuse/out/toolchain/.oneios-toolchain" ]; then
        test "$(git -C "$reuse" rev-parse HEAD:kernel/pins.sh)" = "$(git rev-parse HEAD:kernel/pins.sh)"
        export XNU_LINUX_PREFIX="$reuse/out/toolchain"
        echo "REUSE_XNU_LINUX_PREFIX=$XNU_LINUX_PREFIX"
    fi
fi
if [ "$reuse_guest" = 1 ]; then
    echo "===== REUSE EXACT BOOTED GUEST KERNEL ====="
    old_kernel=$(realpath "$old/../kernel")
    (cd "$old_kernel"; sha256sum -c SHA256SUMS)
    printf '%s  %s\n' "$old_k" "$old_kernel/kernel.kc" | sha256sum -c -
    mkdir "$out/kernel"
    for f in kernel.kc kernel.kc.hashes kernel.kc.build.json kernel.kc.prelink.json kernel.kc.binds.json; do
        cp "$old_kernel/$f" "$out/kernel/"
    done
else
echo "===== VERIFY / PREPARE PINNED KERNELCACHE ====="
profile="$work/profiles/ios-27.0.1-iPhone18,2.toml"
kernel_profile="$work/kernel/unixnu/profiles/os/ios-27.0.1-24A446/profile.toml"
want=$(python3 - "$kernel_profile" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    print(tomllib.load(f)["kernel"]["prelink"]["kernelcache_sha256"])
PY
)
[[ "$want" =~ ^[0-9a-f]{64}$ ]]
if [ ! -f "$cache" ]; then
    echo "KERNELCACHE_MISSING: fetching only pinned kernel inputs"
    # Reuse already downloaded members in the original checkout, if present.
    # Otherwise kernel-inputs.sh selects OUT/ipsw and fetches just the
    # kernelcache, device tree and BuildManifest, using HTTP ranges.
    if [ -f "$repo/inputs/24A446/kernelcache.release.v54" ] &&
       [ -f "$repo/inputs/24A446/DeviceTree.v54ap.im4p" ]; then
        INPUTS="$repo/inputs/24A446" OUT="$(dirname "$cache")" \
            bash scripts/image/kernel-inputs.sh "$profile"
    else
        env -u INPUTS OUT="$(dirname "$cache")" \
            bash scripts/image/kernel-inputs.sh "$profile"
    fi
fi
printf '%s  %s\n' "$want" "$cache" | sha256sum -c -
echo "PINNED_KERNELCACHE=PASS"
echo "===== GUEST CPU HOST TESTS ====="
bash kernel/tests/host.sh
echo "===== BUILD HOSTED XNU ====="
JOBS="${JOBS:-8}" HOSTED_OUT=guestcpu XNU_FILESET_REFERENCE=1 bash kernel/build-hosted.sh
mapfile -t pmaps < <(find "$work/out/kernel-hosted-guestcpu" -type f -path '*/osfmk/arm64/hosted/hosted_pmap.h')
test "${#pmaps[@]}" = 1
python3 kernel/tests/test-fanout-presence.py --xnu-dir "${pmaps[0]%/osfmk/arm64/hosted/hosted_pmap.h}"
python3 kernel/tests/test-vm-hotpath-audit.py "${pmaps[0]%/osfmk/arm64/hosted/hosted_pmap.h}"
bash kernel/tests/host.sh
echo "===== FILESET PRELINK AND IMPORT AUDIT ====="
KERNEL="$work/out/kernel/current-hosted-guestcpu/xnu.macho" \
REFERENCE="$work/out/kernel/current-hosted-guestcpu/reference.macho" \
KERNELCACHE="$cache" OUT="$tmp/prelink" bash kernel/prelink/build.sh
mkdir "$out/kernel"
for f in kernel.kc kernel.kc.hashes kernel.kc.build.json kernel.kc.prelink.json kernel.kc.binds.json; do
    cp "$tmp/prelink/$f" "$out/kernel/"
done
fi
K=$(sha256sum "$out/kernel/kernel.kc" | cut -d' ' -f1)
if [ "$reuse_guest" = 1 ]; then
    test "$K" = "$old_k"
    echo "HOTPATH_GUEST_REUSED=1"
fi
for marker in oneios-protect-runs oneios-own-presence oneios-cpu-diag oneios-fill-fast-fault oneios-upgrade-flush oneios-smp-complete oneios-vm-fast: oneios-madvise-window: oneios-cold-run oneios-cold-run:; do
    grep -aFq "$marker" "$out/kernel/kernel.kc"
done
PYTHONPATH="$work/scripts/phone" python3 - "$out/kernel" "$K" <<'PY'
import sys
from pathlib import Path
from sm8850_kernel_upgrade import validate_candidate
d = Path(sys.argv[1])
validate_candidate(d / "kernel.kc", d / "kernel.kc.build.json", sys.argv[2])
print("GUEST_KERNEL_RECORD=PASS")
PY
(cd "$out/kernel"; sha256sum kernel.kc kernel.kc.hashes kernel.kc.build.json kernel.kc.prelink.json kernel.kc.binds.json > SHA256SUMS)
printf 'ONEIOS=%s\nONEOS=%s\nGUEST_KERNEL_SHA256=%s\n' "$rev" "$oneos" "$K" > "$out/revisions.txt"
echo "===== EXACT NATIVE SOURCE INPUTS ====="
mkdir -p "$work/app" "$work/external"
git -C "$repo/app" archive "$oneos" | tar -xf - -C "$work/app"
if [ "$resume" = 1 ]; then
    test -f "$work/external/virglrenderer/src/drm/drm2kgsl/drm2kgsl_renderer.c"
    echo "VIRGL_SOURCE_REUSED_FOR_OWNER_ONLY=YES"
elif git -C "$repo/external/virglrenderer" cat-file -e "$virgl^{commit}" 2>/dev/null; then
    mkdir -p "$work/external/virglrenderer"
    git -C "$repo/external/virglrenderer" archive "$virgl" | tar -xf - -C "$work/external/virglrenderer"
else
    REF_DIR="$work/external" bash scripts/setup/get-references.sh virglrenderer
    test "$(git -C "$work/external/virglrenderer" rev-parse HEAD)" = "$virgl"
fi
export NDK="${ANDROID_NDK_ROOT:-${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}}"
export ANDROID_NDK_ROOT="$NDK"
export ASAN_OPTIONS=detect_leaks=0
JOBS="${JOBS:-8}"
test -x "$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android30-clang"
echo "===== LOCAL ARM64 / STOCK OWNER CI ====="
python3 -m unittest discover -s userland/metal -p test_driver_profile.py
python3 app/tests/test_sm8850_perf_profile.py
python3 scripts/phone/test-sm8850-stock-edge.py
python3 scripts/phone/test-sm8850-stock-follower.py
python3 scripts/phone/test-sm8850-stock-perf-evidence.py
python3 scripts/phone/test-sm8850-kernel-upgrade.py
python3 scripts/phone/test-sm8850-perf-phase-a.py
if [ "$resume" = 1 ]; then
    echo "XNUHOST_AND_LOADER_CI=REUSED_EXACT_UNCHANGED_SOURCE_PRIOR_PASS"
else
    make -C runtime/xnuhost -j"$JOBS" NDK="$NDK" test
    make -C runtime/loader build/host/test_loader
    (cd runtime/loader; build/host/test_loader)
fi
if [ "$ui_latency" = 1 ]; then
    python3 scripts/phone/test-sm8850-stock-ab.py
    python3 scripts/phone/test-sm8850-native-runtime-upgrade.py
    cc -std=gnu11 -O2 -Wall -Wextra -Werror -pthread app/tests/test_sm8850_owned_groups.c -o "$tmp/test-owned-groups"
    "$tmp/test-owned-groups"
    JOBS="$JOBS" bash scripts/phone/sm8850-stock-session-e2e-local-ci.sh --owner-no-xnuhost
    make -C runtime/display -j"$JOBS" NDK="$NDK" test
    make -C runtime/display -j"$JOBS" NDK="$NDK" build/android/oneios-display.dex build/android/displayctl
else
    JOBS="$JOBS" bash scripts/phone/sm8850-stock-session-e2e-local-ci.sh --owner-only
    test "$(cat runtime/xnuhost/build/android/gpu3d.mode)" = drm2kgsl
fi
echo "===== PACKAGE PINNED HOTPATH CANDIDATE (NO LIVE INSTALLER) ====="
D="$out/native"
mkdir "$D"
cp runtime/xnuhost/build/android/oneios-stock-session "$D/"
if [ "$ui_latency" = 1 ]; then
    cp "$old/xnuhost" "$D/"
    cp runtime/display/build/android/oneios-display.dex "$D/"
    mkdir "$out/diagnostics"
    cp runtime/display/build/android/displayctl "$out/diagnostics/"
    (cd "$out/diagnostics"; sha256sum displayctl > SHA256SUMS)
    dex=$(sha256sum "$D/oneios-display.dex" | cut -d' ' -f1)
    test "$dex" != "$old_dex"
else
    cp runtime/xnuhost/build/android/xnuhost "$D/"
fi
grep -aFq 'SM8850_CPU_PROFILE_ABI=2' "$D/xnuhost"
grep -aFq 'STOCK_OWNER_GUEST_CPU_PROFILE=1' "$D/oneios-stock-session"
grep -aFq 'STOCK_SETUP_WAIT=EVENT_DRIVEN_MAX_100MS' "$D/oneios-stock-session"
grep -aFq 'perf-timer-coalesce:' "$D/xnuhost"
X=$(sha256sum "$D/xnuhost" | cut -d' ' -f1)
O=$(sha256sum "$D/oneios-stock-session" | cut -d' ' -f1)
if [ "$ui_latency" = 1 ]; then
    test "$X" = "$old_x"
    test "$O" != "$old_o"
else
    test "$X" != "$old_x"
fi
if [ "$reuse_guest" = 0 ]; then
    test "$O" != "$old_o"
    test "$K" != "$old_k"
else
    test "$K" = "$old_k"
fi
# The switcher source is identical to the one already on the phone.
# Reconstruct and compare its exact previous pins before generating new ones.
pin_switch() {
    local f=$1 x=$2 o=$3 k=$4 src=$5 os=$6 dex_pin=$7
    local ox=edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41
    local oo=aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d
    test "$(grep -Fc "$ox:xnuhost" "$f")" = 1
    test "$(grep -Fc "$oo:oneios-stock-session" "$f")" = 1
    test "$(grep -Fc 'guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET' "$f")" = 1
    test "$(grep -Fc 'pin=ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET' "$f")" = 1
    sed -i "s/$ox:xnuhost/$x:xnuhost/; s/$oo:oneios-stock-session/$o:oneios-stock-session/; s/guest_pin=ONEIOS_CPU_GUEST_KERNEL_SHA256_UNSET/guest_pin=$k/; s/pin=ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET/pin=$dex_pin/" "$f"
    sed -i "s/CPU0=CONTROLLER_AUTHORIZED_ONLY/PERF_CANDIDATE_ONEIOS=$src; PERF_CANDIDATE_ONEOS=$os; PERF_CANDIDATE_XNUHOST=$x; PERF_CANDIDATE_OWNER=$o; CPU0=CONTROLLER_AUTHORIZED_ONLY/" "$f"
}
# Reconstruct the exact previous switcher; the latest observed guest
# included the cold-run patch. Keep the default @3x prior unchanged.
patch_edge() {
    python3 - "$1" "$2" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
scale = sys.argv[2]
s = p.read_text()
old = 'own_boot_arg="$own_boot_arg oneios-edge-spill=$edge_spill" ;;'
new = '''own_boot_arg="$own_boot_arg oneios-edge-spill=$edge_spill"
                    if [ "$edge_spill" = 0 ]; then
                        own_boot_arg="$own_boot_arg oneios-cold-run=4"
                        echo "ONEIOS_COLD_RUN_REQUESTED=4"'''
if scale == "2":
    # Later CLI overrides apply only to explicit stock Edge 0. 360x780
    # logical points are unchanged; SurfaceControl scales the buffer.
    new += '''
                        set -- "$@" --width 720 --height 1560 --scale 2
                        echo "ONEIOS_RENDER_PROFILE=720x1560@2x"'''
new += '''
                    fi ;;'''
assert s.count(old) == 1
assert "oneios-cold-run=" not in s
assert s.count('--width 1080 --height 2340 --hz 60 "$@"') == 1
p.write_text(s.replace(old, new))
PY
}
if [ "$ui_latency" = 1 ]; then
    git -C "$repo/app" show "$base_os:switcher/assets/oneios_switch.sh" > "$tmp/previous-switch.sh"
else
    cp app/switcher/assets/oneios_switch.sh "$tmp/previous-switch.sh"
fi
pin_switch "$tmp/previous-switch.sh" "$old_x" "$old_o" "$old_k" "$base" "$base_os" "$old_dex"
if [ "$ui_latency" = 1 ]; then
    patch_edge "$tmp/previous-switch.sh" 2
elif [ "$reuse_guest" = 1 ]; then
    patch_edge "$tmp/previous-switch.sh" 3
fi
cmp "$tmp/previous-switch.sh" "$old/oneios_switch.sh"
cp app/switcher/assets/oneios_switch.sh "$D/oneios_switch.sh"
pin_switch "$D/oneios_switch.sh" "$X" "$O" "$K" "$rev" "$oneos" "$dex"
patch_edge "$D/oneios_switch.sh" "$render_scale"
bash -n "$D/oneios_switch.sh"
for f in oneios_return.sh oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh; do
    cmp "$old/$f" "app/switcher/assets/$f"
    cp "$old/$f" "$D/"
done
# This native bundle deliberately retains the physically observed stager.
# Driver admission is a separate host transaction, not a runtime update.
if [ "$reuse_guest" = 1 ]; then
    git show "$base:scripts/phone/framework-stage.sh" > "$tmp/previous-stage.sh"
    cmp "$old/stage.sh" "$tmp/previous-stage.sh"
else
    cmp "$old/stage.sh" scripts/phone/framework-stage.sh
fi
cp "$old/image-copy" "$D/"
if [ "$ui_latency" = 1 ]; then
    cp scripts/phone/framework-stage.sh "$D/stage.sh"
    cp scripts/phone/sm8850_stock_ab.py "$D/"
else
    cp "$old/stage.sh" "$old/oneios-display.dex" "$D/"
fi
for f in sm8850-stock-follow-windows.ps1 sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py sm8850_perf_metrics.py sm8850_stock_perf_evidence.py; do
    cp "scripts/phone/$f" "$D/"
done
cd "$D"
cp "$old/native.sha256" previous-native.sha256
# Preserve the four unchanged companion pins (display binary, DEX,
# display .so and thermalctl). The other two must match the rebuilt files.
python3 - "$X" "$O" "$old_x" "$old_o" "$old_dex" "$dex" <<'PY'
import sys
from pathlib import Path
x, o, old_x, old_o, old_dex, dex = sys.argv[1:]
lines = Path("previous-native.sha256").read_text().splitlines()
old = {name: h for h, name in (line.split() for line in lines)}
assert len(lines) == len(old) == 6
assert old == {
    "xnuhost": old_x, "oneios-stock-session": old_o,
    "oneios-display": "b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c",
    "oneios-display.dex": old_dex,
    "liboneios-display.so": "62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6",
    "thermalctl": "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f",
}
old.update(xnuhost=x, **{"oneios-stock-session": o, "oneios-display.dex": dex})
Path("native.sha256").write_text("".join(f"{h}  {name}\n" for name,h in old.items()))
PY
printf '%s  oneios_switch.sh\n' "$(sha256sum "$tmp/previous-switch.sh" | cut -d' ' -f1)" > previous-switch.sha256
printf 'ONEIOS=%s\nONEOS=%s\nVIRGLRENDERER=%s\nGUEST_KERNEL_SHA256=%s\nPREVIOUS_KERNEL_SHA256=%s\nCPU_PROFILE_ABI=2\nCPU_PROFILE=default\nEDGE_PROFILE=0\nCOLD_RUN=4\nSTOCK_PANEL_DISPLAY_DEX_SHA256=%s\nPREVIOUS_PACKAGE_ONEIOS=%s\nRENDER_SCALE=%s\nREUSE_GUEST=%s\nLIVE_INSTALLER=NOT_INCLUDED\n' "$rev" "$oneos" "$virgl" "$K" "$old_k" "$dex" "$prior" "$render_scale" "$reuse_guest" > source-revisions.txt
if [ "$ui_latency" = 1 ]; then
    printf 'STOCK_UI_CFS_PERIOD_US=10000\nMETAL_PREWARM=off\n' >> source-revisions.txt
fi
sha256sum xnuhost oneios-stock-session oneios_switch.sh oneios_return.sh \
    oneios_sm8850_thermal_cap.sh oneios_sm8850_thermal_takeover_guard.sh \
    stage.sh image-copy oneios-display.dex native.sha256 previous-native.sha256 \
    previous-switch.sha256 > payload.sha256
sha256sum payload.sha256 source-revisions.txt sm8850-stock-follow-windows.ps1 \
    sm8850-frame-stall-report.py sm8850-ios-interactive-perf.py \
    sm8850_perf_metrics.py sm8850_stock_perf_evidence.py > host.sha256
if [ "$ui_latency" = 1 ]; then
    sha256sum sm8850_stock_ab.py >> host.sha256
fi
sha256sum -c host.sha256
sha256sum -c payload.sha256
sha256sum -c --ignore-missing native.sha256
(cd "$out/kernel"; sha256sum -c SHA256SUMS)
echo "NATIVE_HOTPATH_BUILD=PASS DEVICE_ACCESS=NONE"
if [ "$build_metal" != 0 ]; then
    echo "===== BUILD ISOLATED GUEST METAL DRIVER ====="
    cd "$work"
    # Preserve the existing owner-supplied SDK and shared-cache stubs.
    # A missing toolchain stops here; it does not fetch an Apple image.
    export IOS_LD="${IOS_LD:-$repo/out/ios-toolchain/cctools/bin/ld}"
    export IOS_TBD="${IOS_TBD:-$repo/out/ios27-tbd}"
    test -f "$IOS_TBD/usr/lib/libSystem.B.tbd" || {
        echo "METAL_BUILD_BLOCKED=MISSING_GUEST_TBDS ($IOS_TBD)"
        exit 2
    }
    bash scripts/setup/ios-toolchain.sh
    test -x "$IOS_LD"
    # Reuse the canonical pinned source caches, never a floating branch.
    mkdir -p "$repo/external" "$work/external"
    (
        . kernel/pins.sh
        while read -r name url commit branch; do
            if [ "$name" = Droid-VM-UniXNU ]; then
                pin_fetch "$repo/external" "$name" "$url" "$commit" "$branch"
            fi
        done < <(pin_rows "$PINS_SOURCES")
    )
    REF_DIR="$repo/external" bash scripts/setup/get-references.sh \
        NativeMetal NativeAdreno NativeMobileDisplay AdrenoPM4 metal2vulkan mesa-droidvm
    while read -r name pin; do
        source_dir="$repo/external/$name"
        test "$(git -C "$source_dir" rev-parse HEAD)" = "$pin"
        test -z "$(git -C "$source_dir" status --porcelain --untracked-files=normal)"
        if [ -e "$work/external/$name" ]; then
            test "$(realpath "$work/external/$name")" = "$(realpath "$source_dir")"
        else
            ln -s "$source_dir" "$work/external/$name"
        fi
    done <<'PINS'
Droid-VM-UniXNU 62d0b11773ec17561fb409ed6e4c5adfa29ff45b
NativeMetal b0d6a07a3da3e23486593aff235904177e94a3ff
NativeAdreno 627836d507ef08037fff2f9b12e9274ba7b2a4f3
NativeMobileDisplay ed08bd437b93772d4c41d74633af12446918f18a
AdrenoPM4 282606b528b2595bc4274ea7490b62b323f35a5f
metal2vulkan 624bab3918de5b978e1101517abca2b4fa426565
mesa-droidvm cecc0e96d7193c72356a31abb0cc589e4fc0415e
PINS
    profiles=()
    case "$build_metal" in
        1) profiles=(sm8850-interactive) ;;
        rt) profiles=(sm8850-rt) ;;
        both) profiles=(sm8850-interactive sm8850-rt) ;;
    esac
    for profile in "${profiles[@]}"; do
        export ONEIOS_METAL_PROFILE="$profile"
        export METAL_WORK="$work/out/metal-$profile"
        export METAL_OUT="$work/out/userland-metal-$profile"
        JOBS="$JOBS" bash userland/metal/build.sh all
        bash userland/metal/build.sh verify
        dir="$out/driver"
        [ "$profile" != sm8850-rt ] || dir="$out/driver-rt"
        mkdir "$dir"
        cp -r "$METAL_OUT/NativeAdrenoMetal.bundle" "$dir/"
        cp "$METAL_OUT/NativeAdrenoMetal.gpuaddon" \
           "$METAL_OUT/NativeAdrenoMetal.build.json" \
           "$METAL_OUT/NativeAdrenoMetal.check.txt" "$dir/"
        if [ "$profile" = sm8850-rt ]; then
            cp "$METAL_OUT/NativeAdrenoMetal.runtime" "$dir/"
        fi
        (
            cd "$dir"
            find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
            sha256sum -c SHA256SUMS
        )
        echo "METAL_DRIVER_BUILD=PASS PROFILE=$profile"
    done
    echo "METAL_DRIVER_ADMISSION=PENDING"
    echo "GPUADDON_NOT_INSTALLED=YES"
fi
echo "HOTPATH_BUILD=PASS DEVICE_ACCESS=NONE LIVE_INSTALLER=NOT_INCLUDED"
echo "GUEST_KERNEL_SHA256=$K"
echo "XNUHOST_SHA256=$X"
echo "OWNER_SHA256=$O"
echo "BUNDLE=$(wslpath -w "$out")"

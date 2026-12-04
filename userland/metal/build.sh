#!/bin/bash
# Build the Metal plug-in, NativeAdrenoMetal.bundle, for iOS 27 arm64e on macOS (Xcode) or Linux, for this guest's shared cache.
#
#   scripts/bg.sh metal userland/metal/build.sh            everything (about 25 minutes the first time)
#   userland/metal/build.sh stage|turnip|plugin|finish|addon   one step
#   ONEIOS_METAL_PROFILE=sm8850-interactive userland/metal/build.sh all   isolated experimental guest driver
#   ONEIOS_METAL_PROFILE=sm8850-rt userland/metal/build.sh all   pinned upstream RT bridge + rt-overlay/0031, offline candidate only
#
# What is built (docs/gpu.md section 7, docs/userland.md 7.1):
#   libvulkan_freedreno.dylib   Mesa's Turnip (external/mesa-droidvm cecc0e9 + Droid-VM-UniXNU patches/mesa, the list of
#                               scripts/data/adreno-compiler-inputs.json) with the darwin virtio-gpu backend, a Mach-O dylib
#   libadreno_metal_bridge.a    metal2vulkan (external/metal2vulkan 624bab3 + NativeMetal bridge/patches + Droid-VM-UniXNU
#                               patches/metal2vulkan) behind NativeMetal's C ABI; Rust, arm64e-apple-ios, std from source
#   NativeAdrenoMetal           external/NativeMetal b0d6a07: the plug-in and the Metal frontend, linked with the bridge
#                               (GpuScanoutPresenter.h includes the wire header of external/NativeMobileDisplay)
#   -> out/userland/NativeAdrenoMetal.bundle (Info.plist, NativeAdrenoMetal, libvulkan_freedreno.dylib, oneios-target)
#      out/userland/NativeAdrenoMetal.gpuaddon: the bundle as the kernel.kc.gpuaddon sidecar (build.sh addon makes it alone)
#      out/userland/NativeAdrenoMetal.build.json: the SDK and stubs used, the pins, sizes and CDHashes
#
# How: the kernel base's own build scripts (Droid-VM-UniXNU scripts/build-turnip-darwin.py, build-adreno-metal-bridge.py,
# build-adreno-metal-plugin.py, --target ios27) run from a staged copy of its tree (out/metal/root), with this folder's
# shim/ in front of PATH: xcrun's clang is scripts/ios/ios-clang (so every link is against the guest's stubs), codesign
# is scripts/ios/ios-sign.py (byte for byte Apple's codesign for a thin file; no bundle seal), strip and nm the linker's
# siblings. On macOS ios-clang is Xcode's clang and ld, and xcrun's other answers are Xcode's; on Linux the cross toolchain.
# The staged copies differ from upstream in the few lines `stage` prints. Before the compile, the plug-in's shared
# cache addresses are replaced with this guest's (hooks/<product>-<build>.json) and two OneiOS files are appended for
# backboardd (drivers/brightness/BacklightMode.inc; DisplayWide.inc: half floats with oneios-display-wide=1); `finish` then marks the bundle with
# `oneios-target`, which is what lets userland/roottweak place it.
#
# Needs: scripts/setup/ios-toolchain.sh says "ok"; scripts/setup/get-references.sh (NativeMetal, NativeAdreno,
# NativeMobileDisplay, AdrenoPM4, metal2vulkan, mesa-droidvm, Droid-VM-UniXNU); meson, ninja, glslang, glslc, spirv-val, bison, flex, llvm-as,
# llvm-objcopy, llvm-ar, python3 with mako and yaml; rustup with 1.98.0 and its rust-src
# (rustup toolchain install 1.98.0 && rustup +1.98.0 component add rust-src).
# macOS: brew install ninja glslang shaderc spirv-tools bison llvm (LLVM's tools are found in `brew --prefix llvm`/bin,
# Homebrew's bison is put before /usr/bin's 2.3); uv pip install --python "$(command -v python3)" meson mako pyyaml.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
HERE=$ROOT/userland/metal
. "$ROOT/scripts/ios/env.sh"
TARGET_ID=${ONEIOS_METAL_TARGET:-iPhone18,2 24A446}
HOOKS=$HERE/hooks/${TARGET_ID/ /-}.json
PROFILE=${ONEIOS_METAL_PROFILE:-baseline}
case "$PROFILE" in
  baseline) default_work=$ROOT/out/metal; default_out=$ROOT/out/userland ;;
  sm8850-interactive) default_work=$ROOT/out/metal-sm8850-interactive; default_out=$ROOT/out/userland-metal-sm8850-interactive ;;
  sm8850-rt) default_work=$ROOT/out/metal-sm8850-rt; default_out=$ROOT/out/userland-metal-sm8850-rt ;;
  *) echo "metal: unknown driver profile: $PROFILE" >&2; exit 2 ;;
esac
W=${METAL_WORK:-$default_work}
R=$W/root
EXT=$ROOT/external
BASE=$EXT/Droid-VM-UniXNU
OUT=${METAL_OUT:-$default_out}
PROFILE_ID=$(printf '%s\n%s\n' "$PROFILE" "$TARGET_ID")
BUILT=$R/build/adreno-metal-plugin27/NativeAdrenoMetal.bundle
RECEIPT=$W/driver-build.json
export PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$HERE:$ROOT/userland${PYTHONPATH:+:$PYTHONPATH}"
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN)}
RT_HOST_PATH=$PATH
export PATH="$HERE/shim:$PATH"
AR=llvm-ar
if [ "$IOS_HOST" = Darwin ]; then
  # Homebrew's LLVM is keg-only: its llvm-ar here, its llvm-as and llvm-objcopy found by the base's scripts themselves
  LLVM_BIN=${LLVM_BIN:-$(brew --prefix llvm 2>/dev/null || echo /opt/homebrew/opt/llvm)/bin}
  if [ -x "$LLVM_BIN/llvm-ar" ]; then AR=$LLVM_BIN/llvm-ar; else AR=$(/usr/bin/xcrun --sdk iphoneos --find ar); fi
fi
# cc-rs (the Rust crates' C and assembly) and rustc's own probes: the same compiler and SDK. On macOS SDKROOT stays
# unset: the crates' build scripts are linked for the Mac with its SDK, and rustc asks xcrun (the shim) for iOS's.
[ "$IOS_HOST" = Darwin ] || export SDKROOT=$IOS_SDK
export CC_arm64e_apple_ios=$IOS_DIR/ios-clang CXX_arm64e_apple_ios=$IOS_DIR/ios-clang++
export AR_arm64e_apple_ios=$AR CARGO_TARGET_ARM64E_APPLE_IOS_LINKER=$IOS_DIR/ios-clang

say() { echo "metal: $*"; }

require_stage() {
  [ -f "$W/driver-profile" ] && [ "$(cat "$W/driver-profile")" = "$PROFILE_ID" ] &&
    [ -f "$W/driver-stage.ok" ] || { echo "metal: run stage for this exact profile and target first" >&2; exit 1; }
}

stage() {
  [ -f "$HOOKS" ] || { echo "metal: no $HOOKS: the plug-in's shared cache addresses are not known for $TARGET_ID" >&2; exit 1; }
  for d in Droid-VM-UniXNU NativeMetal NativeAdreno NativeMobileDisplay AdrenoPM4 metal2vulkan mesa-droidvm; do
    [ -d "$EXT/$d" ] || { echo "metal: no external/$d (scripts/setup/get-references.sh $d)" >&2; exit 1; }
  done
  if [ -f "$W/driver-profile" ]; then
    [ "$(cat "$W/driver-profile")" = "$PROFILE_ID" ] || { echo "metal: work directory belongs to a different driver profile or target" >&2; exit 1; }
  elif [ "$PROFILE" != baseline ] && [ -e "$R" ]; then
    echo "metal: experimental profile needs an unused or matching work directory" >&2; exit 1
  fi
  mkdir -p "$W"
  printf '%s\n' "$PROFILE_ID" > "$W/driver-profile"
  rm -f "$W/driver-stage.ok" "$RECEIPT"
  mkdir -p "$R/drivers" "$R/kits" "$R/.cache/gpu-reference" "$R/.cache/mesa-venv/bin" "$R/.cache/mesa-tools/bin" "$R/build"
  rsync -a --delete "$BASE/scripts/" "$R/scripts/"
  rsync -a --delete "$BASE/patches/" "$R/patches/"
  # The upstream bridge uses an explicit PATCHES list. Copy only the
  # selected source patches and add them to that list below. 0103 would
  # conflict with the upstream 0019 block-size implementation.
  python3 - "$HERE" "$R" "$PROFILE" <<'PYPROFILE'
from pathlib import Path
from shutil import copyfile
import sys
from driver_profile import patch_names
here, root, profile = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
for name in patch_names(profile):
    copyfile(here / 'patches/metal2vulkan' / name, root / 'patches/metal2vulkan' / ('9' + name))
    print('metal: selected source patch', name)
PYPROFILE
  rsync -a --delete --exclude .git "$EXT/NativeMetal/" "$R/drivers/AdrenoMetal/"
  rsync -a --delete --exclude .git "$EXT/NativeAdreno/" "$R/drivers/Adreno740/"
  rsync -a --delete --exclude .git "$EXT/NativeMobileDisplay/" "$R/drivers/GopFramebuffer/"
  rsync -a --delete --exclude .git "$EXT/AdrenoPM4/" "$R/kits/AdrenoPM4/"
  ln -sf "$(command -v meson)" "$R/.cache/mesa-venv/bin/meson"
  # macOS's own bison is 2.3: Homebrew's goes first (the base's scripts put .cache/mesa-tools/bin first in PATH)
  if [ "$IOS_HOST" = Darwin ] && [ -x "$(brew --prefix bison 2>/dev/null)/bin/bison" ]; then
    ln -sf "$(brew --prefix bison)/bin/bison" "$R/.cache/mesa-tools/bin/bison"
  fi
  if [ ! -d "$R/.cache/mesa-work/.git" ]; then
    git clone -q "$EXT/mesa-droidvm" "$R/.cache/mesa-work"
    python3 - "$R" <<'EOF'
import json, subprocess, sys
root = sys.argv[1]
for patch in json.load(open(root + '/scripts/data/adreno-compiler-inputs.json'))['patches']:
    subprocess.run(['git', '-C', root + '/.cache/mesa-work', 'apply', root + '/' + patch], check=True)
EOF
    say "Mesa $(git -C "$R/.cache/mesa-work" rev-parse --short HEAD) with the recorded patches in $R/.cache/mesa-work"
  fi
  cp "$HERE/trace-turnip-init.patch" "$R/patches/mesa/"
  if ! git -C "$R/.cache/mesa-work" apply --reverse --check "$HERE/trace-turnip-init.patch" 2>/dev/null; then
    git -C "$R/.cache/mesa-work" apply "$HERE/trace-turnip-init.patch"
  fi
  # Keep the source patch stack and manifest driven by the same profile.
  # The RT profile gets both A8xx fixes via its exact upstream snapshot.
  # No changes to the external Mesa checkout.
  local p name selected_mesa
  selected_mesa=$(python3 -c 'import sys; from driver_profile import mesa_patch_names; print("\n".join(mesa_patch_names(sys.argv[1])))' "$PROFILE")
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    p="$HERE/patches/mesa/$name"
    cp "$p" "$R/patches/mesa/"
    if ! git -C "$R/.cache/mesa-work" apply --reverse --check "$p" 2>/dev/null; then
      git -C "$R/.cache/mesa-work" apply --check "$p"
      git -C "$R/.cache/mesa-work" apply "$p"
    fi
  done <<< "$selected_mesa"
  cp "$HERE/trace-metal-vulkan-init.patch" "$R/patches/metal2vulkan/"
  cp "$HERE/trace-metal-surfaces.patch" "$R/patches/"
  [ -d "$R/.cache/gpu-reference/metal2vulkan/.git" ] || git clone -q "$EXT/metal2vulkan" "$R/.cache/gpu-reference/metal2vulkan"
  # The staged scripts and sources: what differs from upstream, each said.
  # clang 23's -Wunused-but-set-global: Xcode 27.2's clang 21 does not know it (and -Werror makes an unknown
  # warning option an error), so the plug-in script is told about it only when the compiler knows it
  local knows=0
  echo 'int x;' | "$IOS_DIR/ios-clang" -Werror -Wno-error=unused-but-set-global -x c -c - -o /dev/null 2>/dev/null && knows=1
  python3 - "$R" "$HOOKS" "$JOBS" "$knows" "$PROFILE" <<'EOF'
import json, re, sys
from pathlib import Path
from driver_profile import stage_bridge, stage_frontend, mesa_patch_names
root, hooks, jobs, knows = Path(sys.argv[1]), json.load(open(sys.argv[2])), sys.argv[3], sys.argv[4] == '1'
profile = sys.argv[5]

pins = root / 'scripts/data/adreno-compiler-inputs.json'
source = json.loads(pins.read_text())
source['patches'].append('patches/mesa/trace-turnip-init.patch')
source['patches'].extend('patches/mesa/' + name for name in mesa_patch_names(profile))
pins.write_text(json.dumps(source, indent=2) + '\n')

def edit(path, pairs):
    text = (root / path).read_text()
    for old, new, why in pairs:
        if text.count(old) != 1:
            sys.exit(f'metal: {path} no longer has exactly one {old!r}')
        text = text.replace(old, new)
        print(f'metal: staged {path}: {why}')
    (root / path).write_text(text)

edit('scripts/build-turnip-darwin.py', [
    ("env.update(CC=find('clang'), CXX=find('clang++'), CFLAGS='', CXXFLAGS='', CPPFLAGS='', LDFLAGS='')",
     "env.update(CC='clang', CXX='clang++', CFLAGS='', CXXFLAGS='', CPPFLAGS='', LDFLAGS='')",
     "meson's build-machine compiler is the host's clang (on a Mac xcrun's clang is both)"),
    ("flags = ['-target', triple, '-isysroot', sdk, '-fstack-protector-strong']",
     "flags = ['-target', triple, '-isysroot', sdk, '-fstack-protector-strong', '-DHAVE_DLFCN_H', '-D_DARWIN_C_SOURCE=1']",
     "iOS cross-compile: expose Darwin dladdr declarations"),
    ("'-j6'", "'-j%s'" % jobs, 'ninja jobs'),
])
edit('scripts/build-adreno-metal-bridge.py', [
    ('timeout=1800)', 'timeout=10800)', 'a longer limit for the fat-LTO Rust build'),
])
bridge = root / 'scripts/build-adreno-metal-bridge.py'
bridge.write_text(stage_bridge(bridge.read_text(), profile))
print('metal: explicit bridge patch stack for', profile)
edit('scripts/build-adreno-metal-plugin.py', [
    ("subprocess.run(['python3', ROOT / 'scripts/gen-turnip-replay.py'], check=True)\n", '',
     "no TurnipReplay.h: it is recorded on a Mac's host simulation, and NativeAdrenoUserTest.h includes it only when it exists"),
    ('staged_frontend.write_text(frontend)\n',
     'staged_frontend.write_text(frontend)\n'
     "subprocess.run(['patch', '-s', '-F', '0', '-d', OUT, '-p1', '-i', ROOT / 'patches/trace-metal-surfaces.patch'], check=True)\n",
     'instrument the frontend after the upstream replacements'),
] + ([
    ("'-Wall', '-Wextra', '-Werror',", "'-Wall', '-Wextra', '-Werror', '-Wno-error=unused-but-set-global',",
     "clang 23's -Wunused-but-set-global (gZeroRest), which Xcode's clang does not have, is not an error"),
] if knows else []))
# The frontend at b0d6a07 has the caller-by-framework answer of supportsFamily: for RenderBox and WebGPU; the base's
# plug-in script inserts its own, newer one (ANGLE too) before installAnswers and the two collide. The frontend's
# goes, the script's is inserted.
frontend = root / 'drivers/AdrenoMetal/NativeBridgeMetalFrontend.mm'
text = frontend.read_text()
begin, end = 'static BOOL (*gFamilyAnswer)(id,SEL,NSInteger);\n', 'static void installAnswers(Class cls) {\n'
if text.count(begin) != 1 or text.count(end) != 1 or text.index(begin) > text.index(end):
    sys.exit('metal: NativeBridgeMetalFrontend.mm: the supportsFamily: caller block is not where it was')
frontend.write_text(stage_frontend(text[:text.index(begin)] + text[text.index(end):], profile))
print("metal: staged NativeBridgeMetalFrontend.mm: its supportsFamily: caller block removed; build-adreno-metal-plugin.py inserts the base's (RenderBox, WebGPU, ANGLE)")
# The plug-in's shared cache addresses: upstream's are the iPad17,3 24A446 cache's.
plugin = root / 'drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm'
text = plugin.read_text()
anchor, branch = hooks['anchor'], hooks['branch']
for item in [anchor] + hooks['replace']:
    if not re.search(re.escape(item['upstream']) + r'(?![0-9a-fA-F])', text):
        sys.exit(f'metal: NativeAdrenoMetalPlugin.mm has no {item["upstream"]}: the hooks file is for another revision')
    text, n = re.subn(re.escape(item['upstream']) + r'(?![0-9a-fA-F])', item['value'], text)
    if item['upstream'] != item['value']:
        print(f'metal: staged NativeAdrenoMetalPlugin.mm: {item["upstream"]} -> {item["value"]} ({n} places): {item.get("what", item.get("symbol"))}')
for fixed in (branch['address'], f'word != {branch["word"]}'):
    if fixed not in text:
        sys.exit(f'metal: NativeAdrenoMetalPlugin.mm has no {fixed!r}')
# Every address the arm64e code uses must now be one the hooks file names.
known = {i['value'] for i in hooks['replace']} | {i['value'] for i in hooks['same']} | {anchor['value']}
arm64e_only = text[text.index('setenv("CA_DISABLE_FRAMEBUFFER_COMPRESSION"'):]
arm64e_only = arm64e_only[:arm64e_only.index('#endif')] + text[text.index('static unsigned patchFramebufferBranch'):text.index('static unsigned gReports')]
unknown = sorted(set(re.findall(r'0x1[0-9a-f]{8}\b', arm64e_only)) - known)
if unknown:
    sys.exit('metal: shared cache addresses in the arm64e code that the hooks file does not name: ' + ', '.join(unknown))
plugin.write_text(text)
edit('drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm', [
    ('        exceptiondiag::start();',
     '        if (bootArgSet("oneios-vk-init=1")) {\n'
     '            setenv("ONEIOS_VK_INIT", "1", 1);\n'
     '            setenv("NATIVE_METAL_WARNINGS", "1", 1);\n'
     '        }\n'
     '        if (bootArgSet("oneios-surface-trace=1")) setenv("ONEIOS_SURFACE_TRACE", "1", 1);\n'
     '        exceptiondiag::start();',
     'enable opt-in initialization and IOSurface diagnostics for every plug-in client'),
])
EOF
  # drivers/brightness/BacklightMode.inc (owner: brightness): backboardd's CoreBrightness gets BLControl, not the
  # VMBLControl that vmm-present selects, so the slider reaches the backlight service. The plug-in is the OneiOS code
  # that runs in backboardd; the file is appended whole, so its constructor is in the plug-in's image.
  cat "$ROOT/drivers/brightness/BacklightMode.inc" >> "$R/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm"
  say "staged NativeAdrenoMetalPlugin.mm: drivers/brightness/BacklightMode.inc appended (backboardd: initBLControl: mode 3 -> 1)"
  # userland/metal/DisplayWide.inc (owner: display): with the kernel's oneios-display-wide=1 (xnuhost's
  # display-format=rgba16f) backboardd's framebuffer is half floats ('RGhA'), which the display path then keeps whole.
  cat "$HERE/DisplayWide.inc" >> "$R/drivers/AdrenoMetal/NativeAdrenoMetalPlugin.mm"
  say "staged NativeAdrenoMetalPlugin.mm: userland/metal/DisplayWide.inc appended (backboardd: CA_FORCE_FP16_FRAMEBUFFER with oneios-display-wide=1)"
  touch "$W/driver-stage.ok"
}

turnip() {
  require_stage
  rm -f "$RECEIPT"
  (cd "$R" && python3 scripts/build-turnip-darwin.py --target ios27)
}

plugin() {
  require_stage
  rm -f "$RECEIPT"
  (cd "$R" && python3 scripts/build-adreno-metal-plugin.py --target ios27)
  python3 - "$BUILT" "$RECEIPT" "$PROFILE" "$TARGET_ID" "$R" <<'PYPROFILE'
import json, sys
from pathlib import Path
from driver_profile import binary_hashes, patch_names, mesa_patch_names
bundle, receipt, profile, target, staged = sys.argv[1:]
turnip = json.loads((Path(staged) / 'build/mesa-tu-ios27/builtin-build-profile.json').read_text())
Path(receipt).write_text(json.dumps(dict(profile=profile, target=target, files=binary_hashes(bundle),
    local_shader_patches=list(patch_names(profile)), local_mesa_patches=list(mesa_patch_names(profile)), turnip=turnip), indent=2) + '\n')
PYPROFILE
}

finish() {
  require_stage
  local built=$BUILT bundle=$OUT/NativeAdrenoMetal.bundle
  [ -f "$RECEIPT" ] || { echo "metal: no fresh plugin build receipt" >&2; exit 1; }
  python3 - "$built" "$RECEIPT" "$PROFILE" "$TARGET_ID" <<'PYPROFILE'
import json, sys
from pathlib import Path
from driver_profile import binary_hashes, patch_names, mesa_patch_names
bundle, receipt, profile, target = sys.argv[1:]
record = json.loads(Path(receipt).read_text())
if record['profile'] != profile or record['target'] != target or record['files'] != binary_hashes(bundle) or record['local_shader_patches'] != list(patch_names(profile)) or record['local_mesa_patches'] != list(mesa_patch_names(profile)):
    raise SystemExit('metal: stale or different driver build receipt')
PYPROFILE
  mkdir -p "$OUT"
  rm -rf "$bundle"
  cp -r "$built" "$bundle"
  # The file userland/roottweak looks for: this bundle's addresses are this guest's.
  echo "$TARGET_ID" > "$bundle/oneios-target"
  "$IOS_DIR/macho-check.py" --local "$bundle/libvulkan_freedreno.dylib" "$bundle/NativeAdrenoMetal" "$bundle/libvulkan_freedreno.dylib" | tee "$OUT/NativeAdrenoMetal.check.txt"
  python3 - "$ROOT" "$R" "$bundle" "$OUT/NativeAdrenoMetal.build.json" "$HOOKS" "$TARGET_ID" "$PROFILE" "$RECEIPT" <<'EOF'
import json, os, subprocess, sys
from pathlib import Path
from driver_profile import describe_binaries, patch_names, mesa_patch_names
root, staged, bundle, record, hooks, target, profile, receipt = sys.argv[1:9]
sys.path.insert(0, os.path.join(root, 'userland'))
from roottweak import macho
def head(path):
    return subprocess.run(['git', '-C', path, 'rev-parse', 'HEAD'], capture_output=True, text=True).stdout.strip()
files = describe_binaries(bundle, macho.describe)
build = json.loads(Path(receipt).read_text())
manifest = dict(schema=1, target=target, profile=profile, transport='darwin-virtgpu-drm',
                files=files, local_shader_patches=list(patch_names(profile)),
                local_mesa_patches=list(mesa_patch_names(profile)),
                turnip=build['turnip'])
Path(bundle, 'oneios-driver.json').write_text(json.dumps(manifest, indent=2, sort_keys=True) + '\n')
env = os.environ
tbd = os.path.join(env['IOS_TBD'], 'tbd.json')
json.dump({
    'bundle': 'NativeAdrenoMetal.bundle', 'target': target, 'files': files,
    'driver_profile': profile, 'driver_manifest': manifest,
    'cdhashes': sorted(f['cdhash'] for f in files.values()),
    'sdk': {'path': env['IOS_SDK'], 'version': env['IOS_SDK_VERSION']},
    'stubs': json.load(open(tbd)) if os.path.exists(tbd) else None,
    'deployment_target': env['IOS_MIN'], 'clang': subprocess.run([env['IOS_CLANG'], '--version'], capture_output=True, text=True).stdout.splitlines()[0],
    'ld64': env['IOS_LD_VERSION'] or None,
    'linker': (subprocess.run([env['IOS_LD'], '-v'], capture_output=True, text=True).stderr.splitlines() or [''])[0].strip(),
    'rustc': subprocess.run(['rustc', '+1.98.0', '--version'], capture_output=True, text=True).stdout.strip(),
    'sources': {name: head(os.path.join(root, 'external', name)) for name in
                ('NativeMetal', 'metal2vulkan', 'mesa-droidvm', 'Droid-VM-UniXNU', 'NativeAdreno', 'AdrenoPM4')},
    'hooks': os.path.relpath(hooks, root), 'check': 'macho-check.py passed against the stubs above',
}, open(record, 'w'), indent=2)
print('metal: built for', target)
for name, f in files.items():
    print(f'metal:   {name}: {f["bytes"]} bytes, CDHash {f["cdhash"]} ({f["arch"]}, {f["page_size"]}-byte pages)')
print('metal:   SDK', env['IOS_SDK_VERSION'], env['IOS_SDK'])
EOF
  say "bundle $bundle; record $OUT/NativeAdrenoMetal.build.json"
}

# The bundle as a GPU addon: the sidecar kernel.kc.gpuaddon (format NGPUADD2, the format of Droid-VM-UniXNU's
# make-gpu-addon.py). xnuhost hands it to the kernel, which writes it into /private/var/ngpu before its addon mount
# (0031-gpu-addon-mount.patch), so the Data store survives a rebuilt plug-in. The bundle's CDHashes must be in the
# image's overlay/userland/owner-trust.json all the same; this is for changing the plug-in without a new Data seed.
addon() {
  local bundle=$OUT/NativeAdrenoMetal.bundle
  [ -f "$bundle/NativeAdrenoMetal" ] || { echo "metal: no bundle in $OUT: run the build first" >&2; exit 1; }
  python3 - "$bundle" "$OUT/NativeAdrenoMetal.gpuaddon" "$TARGET_ID" "$PROFILE" <<'EOF2'
import os, struct, sys, zlib
from driver_profile import bundle_member_mode, verify_manifest
from roottweak import macho
bundle, output, target, profile = sys.argv[1:5]
verify_manifest(bundle, target, profile, macho.describe)
files = []
for current, dirs, names in os.walk(bundle):
    dirs.sort()
    if any(os.path.islink(os.path.join(current, d)) for d in dirs):
        raise SystemExit('metal: symlink in driver bundle')
    for name in sorted(names):
        path = os.path.join(current, name)
        if os.path.islink(path) or not os.path.isfile(path):
            raise SystemExit('metal: nonregular bundle member: ' + path)
        rel = os.path.relpath(path, bundle).replace(os.sep, '/')
        files.append(('addons/NativeAdrenoMetal.bundle/' + rel, bundle_member_mode(rel), open(path, 'rb').read()))
files.append(('addons/NativeAdrenoMetal.publish', 0o644, b'1\n'))
def pad(data):
    return data + bytes(-len(data) % 8)
body = b''
for name, mode, data in files:
    encoded = name.encode() + b'\0'
    assert len(encoded) <= 160
    packed = zlib.compress(data, 9)
    body += struct.pack('<IIQQ', len(encoded), mode, len(data), len(packed)) + pad(encoded) + pad(packed)
blob = b'NGPUADD2' + struct.pack('<IIQ', len(files), 0, 24 + len(body)) + body
assert len(blob) <= 64 << 20, 'over xnuhost\'s 64 MiB limit for the sidecar'
open(output, 'wb').write(blob)
print(f'metal: {output}: {len(files)} files, {len(blob)} bytes')
EOF2
}

# Build the RT port in an isolated source checkout. The upstream frontend
# edits and ABI bridge are paired; do not link RT to our legacy frontend.
# The pinned upstream checkout supplies the whole RT patch stack, including
# its newer Turnip fixes. It never supplies the live switcher or kernel.
# Host correctness audit of the exact already-built RT source. No iOS
# plugin rebuild, phone access, cache seeding or no-op shim success claim.
rt_audit() {
  local saved driver
  saved=$(realpath "${ONEIOS_RT_AUDIT_ROOT:?Set the existing isolated rt-source directory}")
  driver=$(realpath "${ONEIOS_RT_AUDIT_DRIVER:?Set an explicit real host Vulkan driver, e.g. lavapipe}")
  test -f "$driver"
  test "$(git -C "$saved/upstream" rev-parse HEAD)" = dd4386907925bf261b6e4a768b26428dde49d925
  test "$(git -C "$saved/m2v-rt/src" rev-parse HEAD)" = 89fb4207967f7a354d3ae96b9d5f09d3ba852ad4
  test "$(cat "$saved/m2v-rt/src/.oneios-rt-id")" = 1abba9e661a00e1b33a011c645d80616
  test -z "${LD_PRELOAD:-}" || { echo 'RT_AUDIT=REFUSED_PRELOAD'; return 2; }
  (
    cd "$saved/upstream"
    export M2V_RT_WORK="$saved/m2v-rt"
    bash userland/metal/rt/build.sh check
    "$M2V_RT_WORK/target/release/m2v-rt-check" "$driver" --selftest
    "$M2V_RT_WORK/target/release/abi_smoke" "$driver"
    if [ -n "${ONEIOS_RT_AUDIT_METALLIBS:-}" ]; then
      local libdir
      libdir=$(realpath "$ONEIOS_RT_AUDIT_METALLIBS")
      mapfile -d '' -t libs < <(find "$libdir" -type f -name '*.metallib' -print0 | sort -z)
      test "${#libs[@]}" -gt 0 && test "${#libs[@]}" -le 512
      "$M2V_RT_WORK/target/release/m2v-rt-check" "$driver" --census "${libs[@]}"
    else
      echo 'RT_METALLIB_CENSUS=NOT_RUN_NO_EXACT_LOCAL_LIBRARIES'
    fi
  )
  echo 'RT_HOST_CORRECTNESS_AUDIT=COMPLETED; ADRENO_AND_UI_CORRECTNESS=UNQUALIFIED'
}

rt_build() {
  local upstream=dd4386907925bf261b6e4a768b26428dde49d925
  local runtime=89fb4207967f7a354d3ae96b9d5f09d3ba852ad4
  [ "$TARGET_ID" = "iPhone18,2 24A446" ] || { echo "metal: RT candidate not qualified for this target" >&2; return 1; }
  [ -s "$IOS_TBD/usr/lib/libSystem.B.tbd" ] || { echo "metal: RT requires exact guest TBDs" >&2; return 1; }
  [ ! -e "$OUT/NativeAdrenoMetal.bundle" ] && [ ! -e "$OUT/NativeAdrenoMetal.gpuaddon" ] || {
    echo "metal: use an unused RT output directory" >&2; return 1;
  }
  mkdir -p "$W" "$OUT"
  local tmp src refs name pin source_dir
  tmp=$(mktemp -d "$W/rt-source.XXXXXXXX")
  src=$tmp/upstream
  git init -q "$src"
  git -C "$src" remote add origin https://github.com/akshaynexus/OneiOS.git
  git -C "$src" fetch -q --no-tags --depth 1 origin "$upstream"
  test "$(git -C "$src" rev-parse FETCH_HEAD)" = "$upstream"
  git -C "$src" checkout -q --detach FETCH_HEAD
  test "$(git -C "$src" rev-parse HEAD)" = "$upstream"
  grep -Fx "PIN=$runtime" "$src/userland/metal/rt/build.sh"
  # Local patches on top of the pinned upstream rt patch set: 0031 fires
  # scheduled handlers and wait_until_scheduled only after vkQueueSubmit2
  # succeeds, so CoreAnimation's RESOURCE_FLUSH sees the submitted frame;
  # 0032 stops the A8Unorm [[color(n)]] double swizzle (SEMANTICS_VERSION
  # 2308 -> 2309 on this pin). The fetched tree stays pristine except for
  # these copies; the build applies patches/*.patch in name order, after 0021.
  # One manifest is the single source of the overlay names, digests and the resulting
  # runtime id; the shell and driver_profile.py both read it.
  rt_overlay_dir=$ROOT/userland/metal/rt-overlay
  rt_overlay_manifest=$rt_overlay_dir/overlays.sha256
  rt_runtime_id=$(sed -n 's/^# runtime-id=//p' "$rt_overlay_manifest")
  test -n "$rt_runtime_id"
  ( cd "$rt_overlay_dir" && sha256sum -c overlays.sha256 )
  rt_names=$(awk '!/^#/ && NF {print $2}' "$rt_overlay_manifest")
  test "$(printf '%s\n' $rt_names | wc -l)" = 2
  for rt_overlay_name in $rt_names; do
    test ! -e "$src/userland/metal/rt/patches/$rt_overlay_name"
    cp "$rt_overlay_dir/$rt_overlay_name" "$src/userland/metal/rt/patches/$rt_overlay_name"
  done
  rt_expected=$(for rt_overlay_name in $rt_names; do echo "userland/metal/rt/patches/$rt_overlay_name"; done | sort)
  test "$(git -C "$src" status --porcelain --untracked-files=all | sed -n 's/^?? //p' | sort)" = "$rt_expected"
  refs=$src/external
  mkdir "$refs"
  # The RT script creates a worktree and fetches into the translator repo.
  # Give it a private clone, never write into the legacy source cache.
  while read -r name pin; do
    source_dir="$EXT/$name"
    test "$(git -C "$source_dir" rev-parse HEAD)" = "$pin"
    test -z "$(git -C "$source_dir" status --porcelain --untracked-files=normal)"
    if [ "$name" = metal2vulkan ]; then
      git clone -q --no-hardlinks --no-checkout "$source_dir" "$refs/$name"
      git -C "$refs/$name" checkout -q --detach "$pin"
      git -C "$refs/$name" remote set-url origin https://github.com/steelbrain/metal2vulkan.git
      git -C "$refs/$name" fetch -q --no-tags --depth 1 origin "$runtime"
      test "$(git -C "$refs/$name" rev-parse FETCH_HEAD)" = "$runtime"
    else
      ln -s "$(realpath "$source_dir")" "$refs/$name"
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
  # Drop the legacy shim and tool selection, not the owner's SDK/ld/stubs.
  (
    unset ONEIOS_TOOL IOS_DIR IOS_REPO
    export PATH="$RT_HOST_PATH"
    export METAL_RUNTIME=rt ONEIOS_METAL_EXT="$refs"
    export METAL_WORK="$tmp/build" METAL_OUT="$tmp/output" M2V_RT_WORK="$tmp/m2v-rt"
    export ONEIOS_METAL_TARGET="$TARGET_ID"
    cd "$src"
    bash userland/metal/rt/build.sh test
    bash userland/metal/build.sh all
  )
  test "$(cat "$tmp/m2v-rt/src/.oneios-rt-id")" = "$rt_runtime_id"
  test "$(cat "$tmp/output/NativeAdrenoMetal.runtime")" = rt
  test "$(cat "$tmp/output/NativeAdrenoMetal.bundle/oneios-target")" = "$TARGET_ID"
  python3 - "$tmp" "$OUT" "$TARGET_ID" "$upstream" "$runtime" "$rt_runtime_id" "$rt_overlay_manifest" <<'PYRT'
import json, shutil, sys
from pathlib import Path
from driver_profile import describe_binaries, verify_manifest
from roottweak import macho
tmp, out = map(Path, sys.argv[1:3])
target, upstream, runtime, rt_runtime_id, rt_overlay_manifest = sys.argv[3:]
manifest = Path(rt_overlay_manifest).read_text().splitlines()
rt_patches, rt_digests = [], []
for line in manifest:
    if line.startswith('#') or not line.strip():
        continue
    digest, name = line.split()
    rt_patches.append(name)
    rt_digests.append(digest)
built = tmp / 'output' / 'NativeAdrenoMetal.bundle'
record = dict(schema=1, target=target, profile='sm8850-rt',
              transport='darwin-virtgpu-drm', runtime='rt', upstream=upstream,
              runtime_pin=runtime, local_shader_patches=[], local_mesa_patches=[],
              runtime_id=rt_runtime_id,
              local_rt_patches=rt_patches,
              local_rt_patch_sha256=rt_digests,
              files=describe_binaries(built, macho.describe))
(built / 'oneios-driver.json').write_text(json.dumps(record, sort_keys=True, indent=2) + '\n')
verify_manifest(built, target, 'sm8850-rt', macho.describe)
shutil.copytree(built, out / built.name)
for name in ('NativeAdrenoMetal.build.json', 'NativeAdrenoMetal.check.txt', 'NativeAdrenoMetal.runtime'):
    shutil.copy2(tmp / 'output' / name, out / name)
PYRT
  say "RT source and build logs: $tmp"
  say "RT bundle ready for local packaging, admission still pending"
}

say "profile $PROFILE; SDK $IOS_SDK_VERSION ($IOS_SDK); stubs $([ -f "$IOS_TBD/usr/lib/libSystem.B.tbd" ] && echo "$IOS_TBD" || echo "none: the SDK's own"); target $IOS_TARGET"
if [ "$PROFILE" = sm8850-rt ]; then
  case "${1:-all}" in
    all) rt_build; addon; exit 0 ;;
    audit) rt_audit; exit 0 ;;
    verify|addon) ;;
    *) echo "metal: RT supports all, verify and addon; split legacy build steps are not RT" >&2; exit 2 ;;
  esac
fi
case "${1:-all}" in
  verify)
    python3 - "$OUT/NativeAdrenoMetal.bundle" "$TARGET_ID" "$PROFILE" <<'PYPROFILE'
import json, sys
from driver_profile import verify_manifest
from roottweak import macho
print(json.dumps(verify_manifest(*sys.argv[1:], macho.describe), indent=2))
PYPROFILE
    ;;
  stage) stage ;;
  turnip) turnip ;;
  plugin) plugin ;;
  finish) finish; addon ;;
  addon) addon ;;
  all) stage; turnip; plugin; finish; addon ;;
  *) sed -n '2,6p' "$0"; exit 2 ;;
esac

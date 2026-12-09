#!/usr/bin/env bash
# Build the SM8850 / Galaxy S26 Ultra qualification bundle from this checkout (WSL Arch).
#   deploy/sm8850-upstream/build-bundle.sh [VERSION]
# Inputs it uses when present:
#   out/metal                 userland/metal/build.sh's add-on  -> METAL_DIR (the GPU stack in the package)
#   out/kernel/current        xnu.macho + its build record     -> KERNEL_DIR (the runtime's kernel)
#   app/... upstream scripts  -> bundle/scripts (installed by qualify.ps1, with a backup)
# Writes out/sm8850-qual/bundle/: the runtime package, its runtime.json, the Linux oneios-tool the
# transaction drives, the session scripts and config, and a manifest of every file's SHA-256.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
VERSION=${1:-0.0.0-sm8850}
export CARGO_TERM_COLOR=never
export NDK=${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}

# Match upstream release packaging: the boot addon and its own CDHash list
# must travel in the runtime, not only as a separate qualification input.
if [ -d "$ROOT/out/metal-rt" ]; then export METAL_DIR=$ROOT/out/metal-rt
elif [ -d "$ROOT/out/metal" ]; then export METAL_DIR=$ROOT/out/metal
else echo "bundle: missing Metal build output" >&2; exit 1; fi
export REQUIRE_METAL=1 METAL_BOOT_ADDON=1
export KERNEL_DIR="$ROOT/out/kernel/current" REQUIRE_KERNEL=1
test -f "$KERNEL_DIR/xnu.macho"
test -s "$METAL_DIR/NativeAdrenoMetal.gpuaddon"
test -s "$METAL_DIR/NativeAdrenoMetal.gpuaddon.cdhashes"
test "$(cat "$METAL_DIR/NativeAdrenoMetal.bundle/oneios-target")" = 'iPhone18,2 24A446'

cargo build --release --manifest-path tools/oneios-tool/Cargo.toml
TOOL=$ROOT/tools/oneios-tool/target/release/oneios-tool
"$TOOL" build package "$VERSION"

# Verify the actual archive before replacing the old qualification bundle.
# Copy the package's own pair, never a second independently selected output.
PACKED=$(mktemp -d)
trap 'rm -rf "$PACKED"' EXIT
tar --zstd -xf "$ROOT/out/release/oneios-runtime-$VERSION-arm64.tar.zst" -C "$PACKED" kernel/gpuaddon kernel/gpuaddon.cdhashes
cmp "$METAL_DIR/NativeAdrenoMetal.gpuaddon" "$PACKED/kernel/gpuaddon"
cmp "$METAL_DIR/NativeAdrenoMetal.gpuaddon.cdhashes" "$PACKED/kernel/gpuaddon.cdhashes"
echo "bundle: upstream runtime boot-addon pair verified"

B=$ROOT/out/sm8850-qual/bundle
rm -rf "$B"
mkdir -p "$B/bin" "$B/scripts"
cp "$ROOT/out/release/oneios-runtime-$VERSION-arm64.tar.zst" "$B/"
cp "$ROOT/out/release/oneios-runtime-$VERSION-arm64.tar.zst.sha256" "$B/"
cp "$ROOT/out/release/oneios-runtime-$VERSION-arm64.runtime.json" "$B/"
cp "$TOOL" "$B/bin/oneios-tool-linux-x86_64"
cp "$ROOT/deploy/sm8850-upstream/session.conf" "$B/"
cp "$ROOT/deploy/sm8850-upstream/session.max" "$B/"
cp "$ROOT/deploy/sm8850-upstream/migrate-ahb1.sh" "$B/"
cp "$ROOT/deploy/sm8850-upstream/qualify.ps1" "$B/"
cp "$ROOT/deploy/sm8850-upstream/README.md" "$B/"
cp "$ROOT/deploy/sm8850-upstream/adb-transport.sh" "$B/bin/adb-transport.sh"
chmod 0755 "$B/bin/adb-transport.sh"
# The upstream session scripts the transaction installs into $STAGE (with a rollback copy of the old ones).
cp "$ROOT/app/app-android/app/src/full/assets/root/oneios_root.sh" "$B/scripts/oneios_root.sh"
cp "$ROOT/app/switcher/assets/oneios_switch.sh" "$B/scripts/oneios_switch.sh"
cp "$ROOT/app/switcher/assets/oneios_return.sh" "$B/scripts/oneios_return.sh"
bash "$ROOT/deploy/sm8850-upstream/build-keyevent.sh" "$B/scripts/oneios-keyevent"
# A kernel.kc built here, when the bundle carries one, for the image's kernel update.
for d in "$ROOT"/out/kernel/*/; do
    [ -f "$d/kernel.kc" ] || continue
    [ -f "$d/kernel.kc.hashes" ] || continue
    mkdir -p "$B/kernel"
    cp "$d/kernel.kc" "$d/kernel.kc.hashes" "$B/kernel/"
    cp "$d"/*.json "$B/kernel/" 2>/dev/null || true
    break
done
# The standalone copy is only a byte-identical qualification input, not a
# substitute for the packaged runtime boot addon.
mkdir -p "$B/kernel"
cp "$PACKED/kernel/gpuaddon" "$PACKED/kernel/gpuaddon.cdhashes" "$B/kernel/"
cp "$ROOT/deploy/sm8850-upstream/audit-graphics.py" "$B/"
# The prelink inputs the phone's `finish kernel` checks against the staged kernelcache. The JSONs are ours; the
# decoded Apple kernelcache is copied only when it is the exact input recorded by the built kernel's receipt.
mkdir -p "$B/kb"
cp "$ROOT/kernel/prelink/reviewed-24A446-v54.json" "$B/kb/reviewed.json"
cp "$ROOT/kernel/prelink/pairs-24A446.json" "$B/kb/pairs.json"
cp "$ROOT/kernel/prelink/stubs-24A446.json" "$B/kb/stubs.json"
cp "$ROOT/kernel/prelink/lead/reviewed-lead-24A446-v54.json" "$B/kb/lead.json"
cp "$ROOT/kernel/prelink/user/reviewed-user-24A446-v54.json" "$B/kb/user.json"
cp "$ROOT/kernel/unixnu/profiles/os/ios-27.0.1-24A446/profile.toml" "$B/kb/profile.toml"
REC="$B/kernel/kernel.kc.build.json"
[ -f "$REC" ] || { echo "bundle: no kernel.kc.build.json: cannot admit a kernelcache input" >&2; exit 1; }
KCPATH=$(sed -n '/"kernelcache": {/,/}/p' "$REC" | sed -n 's/.*"path": "\([^"]*\)".*/\1/p' | head -n 1)
KCSHA=$(sed -n '/"kernelcache": {/,/}/p' "$REC" | sed -n 's/.*"sha256": "\([0-9a-f]*\)".*/\1/p' | head -n 1)
[ -n "$KCPATH" ] && [ -n "$KCSHA" ] && [ -f "$KCPATH" ] && [ ! -L "$KCPATH" ] ||
    { echo "bundle: the kernel build receipt's kernelcache is missing or unsafe: ${KCPATH:-none}" >&2; exit 1; }
[ "$(sha256sum "$KCPATH" | cut -d' ' -f1)" = "$KCSHA" ] ||
    { echo "bundle: the kernelcache no longer matches the kernel build receipt" >&2; exit 1; }
cp "$KCPATH" "$B/kb/kernelcache.macho"
printf '%s\n' "$KCSHA" > "$B/kb/kernelcache.sha256"
( cd "$B" && find . -type f ! -name MANIFEST.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sed 's| \./| |' > MANIFEST.sha256 )
echo "bundle: $B"
ls -la "$B" "$B/bin" "$B/scripts"

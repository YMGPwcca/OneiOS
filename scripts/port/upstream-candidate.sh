#!/usr/bin/env bash
# Isolated upstream source lane: no adb, deployment or phone operations.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SRC="$ROOT/experimental/upstream-runtime"
PIN=293a8faf573b379afbdd5b186c56d3b56600b3d6
case "${1:-}" in
  init) git -C "$ROOT" submodule update --init -- experimental/upstream-runtime; exit ;;
  check|host|vm-check|runtime|gunyah|studio) ;;
  *) echo "usage: $0 init|check|host|vm-check|runtime|gunyah|studio" >&2; exit 2 ;;
esac
test -f "$SRC/runtime/Cargo.toml" || { echo "Initialize the candidate with $0 init" >&2; exit 1; }
test "$(git -C "$SRC" rev-parse HEAD)" = "$PIN"
test -z "$(git -C "$SRC" status --porcelain --untracked-files=no)"
export ONEIOS_REPO="$SRC"
export CARGO_TARGET_DIR="$ROOT/out/upstream-rust-candidate/cargo"
mkdir -p "$ROOT/out/upstream-rust-candidate"
cd "$SRC"
case "$1" in
  check) printf 'UPSTREAM_CANDIDATE=%s\n' "$PIN" ;;
  host) bash runtime/host-tests.sh --suite ;;
  vm-check) bash kernel/build-native-vm.sh --check ;;
  runtime) bash runtime/build.sh --with-gunyah "$ROOT/out/upstream-rust-candidate/runtime" ;;
  gunyah) bash runtime/build.sh gunyah "$ROOT/out/upstream-rust-candidate/gunyah" ;;
  studio) cargo test --manifest-path tools/oneios-gui/Cargo.toml --locked ;;
esac

#!/usr/bin/env bash
# One command for the operator's local WSL CI; no device access or deployment.
# Collect every lane's result instead of stopping at the first test failure.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
mode=${1:-all}
case "$mode" in test|all) ;; *) echo "usage: $0 [test|all]" >&2; exit 2 ;; esac
JOBS=${JOBS:-8}
export JOBS
export ANDROID_NDK_ROOT="${ANDROID_NDK_ROOT:-${NDK:-$HOME/Android/Sdk/ndk/28.2.13676358}}"
export NDK="$ANDROID_NDK_ROOT"
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
logdir="$ROOT/out/ci-upstream-port/$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$logdir"
summary="$logdir/summary.txt"
{
  echo "ONEIOS=$(git rev-parse HEAD)"
  echo "MODE=$mode"
  git ls-tree HEAD app experimental/upstream-runtime
} | tee "$summary"
failed=0
run() {
  local name=$1
  shift
  echo "===== $name ====="
  if "$@" 2>&1 | tee "$logdir/$name.log"; then
    echo "$name: PASS (inspect log for skips)" | tee -a "$summary"
  else
    echo "$name: FAIL" | tee -a "$summary"
    failed=1
  fi
}
skip() { echo "$1: BLOCKED ($2)" | tee -a "$summary"; failed=1; }
run checkout-app git submodule update --init -- app
if [ -f app/app-android/gradlew ] && [ "$(git -C app rev-parse HEAD)" = "$(git ls-tree HEAD app | awk '{print $3}')" ]; then
  run c-runtime bash scripts/ci-local.sh "$mode" 0.0.0-upstream-port
  run metal-profiles bash -c 'cd userland/metal && python3 -m unittest test_driver_profile'
  run hosted-generators cargo test --manifest-path tools/oneios-tool/Cargo.toml --workspace --locked
  run guest-manager bash -c 'cd app && scripts/build-guest-manager.sh --debug'
  run oneos-tests bash -c 'cd app/app-android && ./gradlew --max-workers="$JOBS" :core:model:test :core:safety:test :core:root:testDebugUnitTest'
  if [ "$mode" = all ]; then
    run oneos-apk bash -c 'cd app/app-android && ./gradlew --max-workers="$JOBS" :app:assembleFullDebug'
  fi
else
  skip c-runtime "app submodule missing or wrong revision"
  skip oneos-tests "app submodule missing or wrong revision"
fi
run studio cargo test --manifest-path tools/oneios-gui/Cargo.toml --locked
run checkout-rust bash scripts/port/upstream-candidate.sh init
if bash scripts/port/upstream-candidate.sh check; then
  run upstream-deps bash -c 'cd experimental/upstream-runtime && scripts/setup/get-references.sh virglrenderer'
  run upstream-runtime-host bash scripts/port/upstream-candidate.sh host
  run upstream-vm-preflight bash scripts/port/upstream-candidate.sh vm-check
  if [ "$mode" = all ]; then
    run upstream-runtime-build bash scripts/port/upstream-candidate.sh runtime
  fi
else
  skip upstream-runtime-host "candidate missing or wrong revision"
fi
echo "===== LOCAL CI SUMMARY ====="
cat "$summary"
echo "LOGDIR=$logdir"
echo "No phone was accessed. Native kernel/image builds and live qualification are not part of this CI."
exit "$failed"

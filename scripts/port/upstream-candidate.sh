#!/usr/bin/env bash
# Keep the upstream gitlink pristine. Apply the qualified local overlay
# only inside a separate, content-addressed build worktree.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

UPSTREAM="$ROOT/experimental/upstream-runtime"

PIN=293a8faf573b379afbdd5b186c56d3b56600b3d6
VIRGL_PIN=7e17c8e814e963912fc1e4e737137a31b5efa027

PATCH="$ROOT/experimental/upstream-runtime-patches/293a8faf-clippy.patch"

PATCH_SHA=9295fc7b120456c952de2e4a45570ab7970412e226421073034954613254f89c

BASE="$ROOT/out/upstream-rust-candidate"
WORK="$BASE/worktree-$PATCH_SHA"

case "${1:-}" in
    init)
        git -C "$ROOT" submodule update --init -- experimental/upstream-runtime
        exit
        ;;
    check|prepare|host|vm-check|runtime|gunyah|studio)
        ;;
    *)
        echo "usage: $0 init|check|prepare|host|vm-check|runtime|gunyah|studio" >&2
        exit 2
        ;;
esac

test -f "$UPSTREAM/runtime/Cargo.toml"
test "$(git -C "$UPSTREAM" rev-parse HEAD)" = "$PIN"

test -z "$(
    git -C "$UPSTREAM" status --porcelain --untracked-files=no
)"

printf '%s  %s\n' "$PATCH_SHA" "$PATCH" | sha256sum -c -

git -C "$UPSTREAM" apply --check "$PATCH"

if [ "$1" = check ]; then
    echo "UPSTREAM_CANDIDATE=$PIN"
    echo "UPSTREAM_OVERLAY_SHA256=$PATCH_SHA"
    exit
fi

mkdir -p "$BASE"

exec 9>"$BASE/overlay.lock"
flock -x 9

RENDERER="$UPSTREAM/external/virglrenderer"

test -f "$RENDERER/src/drm/drm2kgsl/drm2kgsl_renderer.c"
test "$(git -C "$RENDERER" rev-parse HEAD)" = "$VIRGL_PIN"

test -z "$(
    git -C "$RENDERER" status --porcelain --untracked-files=no
)"

if [ ! -e "$WORK" ]; then

    git -C "$UPSTREAM" worktree add --detach "$WORK" "$PIN"

    git -C "$WORK" apply "$PATCH"

    test ! -L "$WORK/external"

    mkdir -p "$WORK/external"

    git clone --local --no-checkout \
        "$RENDERER" "$WORK/external/virglrenderer"

    git -C "$WORK/external/virglrenderer" \
        checkout --detach "$VIRGL_PIN"

fi

verify_worktree() {

    test "$(git -C "$WORK" rev-parse HEAD)" = "$PIN"

    git -C "$WORK" diff --cached --quiet

    git -C "$WORK" diff --check

    test -z "$(
        git -C "$WORK" ls-files --others --exclude-standard
    )"

    # Build the expected patched index separately, then compare
    # the actual worktree against it. Never stage the real index.
    local expected

    expected=$(mktemp "$BASE/expected-index.XXXXXX")

    rm -f "$expected"

    (
        trap 'rm -f "$expected"' EXIT

        export GIT_INDEX_FILE="$expected"

        git -C "$UPSTREAM" read-tree "$PIN"

        git -C "$UPSTREAM" apply --cached "$PATCH"

        git -C "$WORK" diff \
            --exit-code \
            --no-ext-diff \
            --ignore-submodules=all --
    )

    test "$(
        git -C "$WORK/external/virglrenderer" rev-parse HEAD
    )" = "$VIRGL_PIN"

    test -z "$(
        git -C "$WORK/external/virglrenderer" status \
            --porcelain --untracked-files=no
    )"
}

verify_worktree

export ONEIOS_REPO="$WORK"
export VIRGL="$WORK/external/virglrenderer"

export CARGO_TARGET_DIR="$BASE/cargo-$PATCH_SHA"

echo "UPSTREAM_BASE=$PIN"
echo "UPSTREAM_OVERLAY_SHA256=$PATCH_SHA"
echo "UPSTREAM_BUILD_WORKTREE=$WORK"

cd "$WORK"

rc=0

case "$1" in
    prepare)
        echo "PATCHED_WORKTREE=PASS"
        ;;
    host)
        bash runtime/host-tests.sh --suite || rc=$?
        ;;
    vm-check)
        bash kernel/build-native-vm.sh --check || rc=$?
        ;;
    runtime)
        bash runtime/build.sh --with-gunyah "$BASE/runtime" || rc=$?
        ;;
    gunyah)
        bash runtime/build.sh gunyah "$BASE/gunyah" || rc=$?
        ;;
    studio)
        cargo test \
            --manifest-path tools/oneios-gui/Cargo.toml \
            --locked || rc=$?
        ;;
esac

verify_worktree

test "$(git -C "$UPSTREAM" rev-parse HEAD)" = "$PIN"

test -z "$(
    git -C "$UPSTREAM" status --porcelain --untracked-files=no
)"

exit "$rc"

#!/usr/bin/env bash
# Execute this script from the exact selected commit; never edit the worktree.
set -Eeuo pipefail
repo=$(realpath "$1")
rev=$2
out=$(realpath "$3")
old=$(realpath "$4")
branch=feat/sm8850-cpu-hotpath
virgl=7e17c8e814e963912fc1e4e737137a31b5efa027
test "$(git -C "$repo" rev-parse FETCH_HEAD)" = "$rev"
oneos=$(git -C "$repo" rev-parse "$rev:app")
git -C "$repo/app" fetch --no-tags origin "$branch" </dev/null
test "$(git -C "$repo/app" rev-parse FETCH_HEAD)" = "$oneos"
work=$(mktemp -d /tmp/oneios-stock-perf.XXXXXX)
echo "SOURCE_EXPORT=$work"
echo "ONEIOS=$rev"
echo "ONEOS=$oneos"
git -C "$repo" archive "$rev" | tar -xf - -C "$work"
mkdir -p "$work/app" "$work/external"
git -C "$repo/app" archive "$oneos" | tar -xf - -C "$work/app"
if git -C "$repo/external/virglrenderer" cat-file -e "$virgl^{commit}" 2>/dev/null; then
    mkdir -p "$work/external/virglrenderer"
    git -C "$repo/external/virglrenderer" archive "$virgl" | tar -xf - -C "$work/external/virglrenderer"
else
    (cd "$work"; REF_DIR="$work/external" bash scripts/setup/get-references.sh virglrenderer)
    test "$(git -C "$work/external/virglrenderer" rev-parse HEAD)" = "$virgl"
fi
cd "$work"
log="$work/local-ci.log"
echo "LOCAL_CI_LOG=$log"
if ! JOBS="${JOBS:-8}" bash scripts/phone/sm8850-stock-perf-package.sh "$out" "$rev" "$oneos" "$old" 2>&1 | tee "$log"; then
    cp "$log" "$out/local-ci.log"
    echo "LOCAL_CI_OR_PACKAGE=FAIL; DEVICE_ACCESS=NONE"
    exit 1
fi
cp "$log" "$out/local-ci.log"
echo "LOCAL_CI_AND_PACKAGE=PASS; DEVICE_ACCESS=NONE"

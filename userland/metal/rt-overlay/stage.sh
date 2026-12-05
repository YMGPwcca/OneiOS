#!/usr/bin/env bash
# Stage exactly the overlay set declared by overlays.sha256 into the fetched
# runtime's userland/metal/rt/patches. The manifest is the only source of the
# names; the count is not fixed in this script. Called by build.sh.
set -euo pipefail
src=${1:?usage: stage.sh FETCHED_RUNTIME_ROOT}
overlay_dir=${2:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
manifest=$overlay_dir/overlays.sha256
test -f "$manifest"
runtime_id=$(sed -n 's/^# runtime-id=//p' "$manifest")
test -n "$runtime_id"
test "$(printf '%s\n' "$runtime_id" | wc -l)" = 1
( cd "$overlay_dir" && sha256sum -c overlays.sha256 >/dev/null )
names=$(awk '!/^#/ && NF {print $2}' "$manifest")
test -n "$names"
test -z "$(printf '%s\n' $names | sort | uniq -d)"
# Every manifest name is a plain filename, and the directory's patch set is
# exactly the manifest's: an unmanifested patch cannot be staged silently.
on_disk=$(find "$overlay_dir" -maxdepth 1 -type f -name '*.patch' -printf '%f\n' | sort)
test "$(printf '%s\n' $names | sort)" = "$on_disk"
for name in $names; do
  test "$(basename "$name")" = "$name"
  test -f "$overlay_dir/$name"
  test -d "$src/userland/metal/rt/patches"
  test ! -e "$src/userland/metal/rt/patches/$name"
  cp "$overlay_dir/$name" "$src/userland/metal/rt/patches/$name"
done
expected=$(for name in $names; do echo "userland/metal/rt/patches/$name"; done | sort)
actual=$(git -C "$src" status --porcelain --untracked-files=all | sed -n 's/^?? //p' | sort)
test "$actual" = "$expected"
# The source must otherwise be pristine: staging adds untracked files only.
test -z "$(git -C "$src" status --porcelain --untracked-files=all | grep -v '^?? ' || true)"
printf '%s\n' "$names"

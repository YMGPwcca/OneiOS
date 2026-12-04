#!/bin/bash
# Host tests of kernel/ that need only a native C compiler and no network: script syntax, pin tables, patch series
# files, the profile and the build-record writer. Run by CI and by hand: kernel/tests/host.sh
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$ROOT"
pass=0
ok() { pass=$((pass + 1)); echo "ok $pass: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

for f in kernel/*.sh kernel/lib/*.sh kernel/linux/*.sh kernel/prelink/*.sh kernel/tests/*.sh scripts/image/kernel-inputs.sh; do bash -n "$f" || fail "syntax: $f"; done
for f in kernel/*.py kernel/linux/*.py; do [ -e "$f" ] || continue; python3 -I -m py_compile "$f" || fail "syntax: $f"; done
ok "script syntax"

# Regression: the hosted build used to consume UniXNU's Linux shims
# before fetching UniXNU, which failed on a clean WSL checkout.
python3 -I - <<'PY'
from pathlib import Path
s = Path("kernel/build-hosted.sh").read_text()
fetch = s.index('"$ROOT/kernel/fetch.sh" Droid-VM-UniXNU')
layout = s.index('"$ROOT/kernel/linux/unixnu-layout.sh"', fetch)
assert fetch < layout
s = Path("kernel/linux/unixnu-layout.sh").read_text()
assert s.index('"$ROOT/kernel/fetch.sh" Droid-VM-UniXNU') < s.index('rm -rf "$DST"')
assert s.index('pinned source lacks scripts/linux/') < s.index('rm -rf "$DST"')
PY
ok "clean hosted toolchain dependency order"

# The portable helpers (kernel/lib/host.sh) with this host's tools: GNU on Linux, BSD on macOS.
. kernel/lib/host.sh
t=$(mktemp -d)
printf 'abc\n' > "$t/f"
[ "$(file_size "$t/f")" = 4 ] || fail "file_size"
[ "$(sha256 "$t/f")" = edeaaff3f1774ad2888673770c6d64097e391bc362d7d6fb34982ddf0efd18cb ] || fail "sha256"
sed_i 's/b/x/' "$t/f"; [ "$(cat "$t/f")" = axc ] || fail "sed_i"
[ "$(host_jobs)" -ge 1 ] || fail "host_jobs"
rm -rf "$t"
ok "portable helpers ($(uname -s))"

. kernel/pins.sh
for table in "$PINS_SOURCES" "$PINS_TOOLCHAIN"; do
  pin_rows "$table" | while read -r name url commit branch; do
    [[ $commit =~ ^[0-9a-f]{40}$ ]] || fail "pin $name: '$commit' is not a full commit"
    [[ $url == https://github.com/*.git ]] || fail "pin $name: url $url"
    [ -n "$branch" ] || fail "pin $name: no branch"
  done
done
[[ $XNU_COMMIT =~ ^[0-9a-f]{40}$ ]] || fail "XNU_COMMIT"
ok "pins are full commits"

python3 kernel/tests/test-fanout-presence.py || fail "0081 conservative presence model"
ok "0081 conservative presence model"

python3 kernel/tests/test-own-presence.py || fail "0082 conservative own-pmap model"
ok "0082 conservative own-pmap model"

python3 kernel/tests/test-protect-ranges.py || fail "0080 sparse protect ranges"
ok "0080 sparse protect ranges"
python3 kernel/tests/test-cold-run.py || fail "0087 cold contiguous fill"
ok "0087 cold contiguous fill"

python3 kernel/tests/test-madv-skip.py || fail "0089 madvise skip predicate"
ok "0089 madvise skip predicate"

python3 kernel/tests/test-malloc-reclaim.py || fail "0090 malloc reclaim matcher"
ok "0090 malloc reclaim matcher"

# The series and profile checks are `oneios-tool kernel series-check` (kernel/tests/series-check.py until 2026-11-13),
# and the build record writer is `oneios-tool kernel build-record` (kernel/build-record.py until then). Both run
# here when the tool is built (CI builds it first); `cargo test` in tools/oneios-tool runs the record's checks and
# the frozen record of the Python writer, tools/oneios-tool/tests/kernelpy the frozen cases of series-check.
tool=${ONEIOS_TOOL:-tools/oneios-tool/target/release/oneios-tool}
if [ -x "$tool" ]; then
  "$tool" kernel series-check || fail "series"
  ok "patch series and profile"
  "$tool" kernel build-record --self-test || fail "build record"
  ok "build record"
else
  echo "skipped: patch series and profile, build record (no $tool: cargo build --release --manifest-path tools/oneios-tool/Cargo.toml)"
fi
echo "all $pass tests passed"

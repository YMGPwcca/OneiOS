#!/usr/bin/env bash
# Repack a verified legacy qualification runtime with the exact same native
# payload and the audited addon pair. All work is local; no adb or phone access.
# Usage: repack-runtime-addon.sh OLD_BUNDLE NEW_DIR PINNED_SWITCH_SCRIPT
set -Eeuo pipefail
[ "$#" -eq 3 ] || { echo "usage: $0 OLD_BUNDLE NEW_DIR PINNED_SWITCH_SCRIPT" >&2; exit 2; }
OLD=$(realpath "$1")
D=$(realpath -m "$2")
SW=$(realpath "$3")
SRC=$(cd "$(dirname "$0")" && pwd)
[ ! -e "$D" ] || { echo "output already exists: $D" >&2; exit 1; }
( cd "$OLD"; sha256sum --strict -c MANIFEST.sha256 )
mkdir -p "$D/runtime" "$D/bundle"
B="$D/bundle"
R="$D/runtime"
TOOL="$OLD/bin/oneios-tool-linux-x86_64"
mapfile -t tars < <(find "$OLD" -maxdepth 1 -name 'oneios-runtime-*.tar.zst' -type f)
[ "${#tars[@]}" = 1 ]
TAR="${tars[0]}"
BASE="${TAR##*/}"
META="${BASE%.tar.zst}.runtime.json"
# Verify all original runtime bytes and manifest records before adding files.
tar --zstd -xf "$TAR" -C "$R"
cmp "$OLD/$META" "$R/runtime.json"
cp "$R/runtime.json" "$D/original.runtime.json"
python3 - "$R" "$D/original.runtime.json" "$TOOL" "$OLD" <<'PY'
import hashlib, json, pathlib, shutil, subprocess, sys
r, manifest, tool, old = map(pathlib.Path, sys.argv[1:])
j = json.loads(manifest.read_text())
assert j["format"] == 1 and j["arch"] == "arm64" and j["session_abi"] == 1 and not j["placeholder"]
original = {f["path"]:f for f in j["files"]}
assert len(original)==len(j["files"])
def check(path, item):
    assert path.is_file() and not path.is_symlink(), path
    assert path.stat().st_size == item["size"], path
    with path.open("rb") as f:
        assert hashlib.file_digest(f,"sha256").hexdigest() == item["sha256"], path
for name, item in original.items():
    p=pathlib.PurePosixPath(name)
    assert not p.is_absolute() and ".." not in p.parts, name
    check(r/name,item)
actual={str(p.relative_to(r)) for p in r.rglob("*") if p.is_file()}
assert actual==set(original)|{"runtime.json"}, actual.symmetric_difference(set(original)|{"runtime.json"})
pair={"kernel/gpuaddon","kernel/gpuaddon.cdhashes"}
assert not (pair & set(original)), "already packaged"
assert not any(n.startswith("kernel/24A446/gpuaddon") for n in original)
for name in pair:
    shutil.copyfile(old/name,r/name)
    (r/name).chmod(0o644)
# Use upstream manifest generator and its package checker, not a handwritten
# replacement. Keep the original native build provenance.
subprocess.run([str(tool),"package","manifest",str(r),j["version"],
                j["git"]["commit"],"1" if j["git"]["dirty"] else "0",
                j["min_oneos_fork"],"0"],check=True)
new=json.loads((r/"runtime.json").read_text())
newfiles={f["path"]:f for f in new["files"]}
assert set(newfiles)==set(original)|pair
for name, item in original.items():
    assert newfiles[name]==item, f"native payload record changed: {name}"
    check(r/name,item)
for name in pair:
    check(r/name,newfiles[name])
    assert (r/name).read_bytes()==(old/name).read_bytes(), name
assert {k:v for k,v in new.items() if k!="files"} == {k:v for k,v in j.items() if k!="files"}, "runtime metadata changed"
print("ORIGINAL_PAYLOAD_UNCHANGED=PASS")
print("UPSTREAM_RUNTIME_ADDON_PAIR=PASS")
print("RUNTIME_BYTES="+str(sum(f["size"] for f in newfiles.values())))
PY

# A new bundle, never modify hardlinked files from the verified old one.
while IFS= read -r line; do
    rel=${line:66}
    case "$rel" in ''|/*|*..*) exit 1 ;; esac
    mkdir -p "$B/$(dirname "$rel")"
    case "$rel" in
        "$BASE"|"$BASE.sha256"|"$META"|qualify.ps1|README.md|scripts/oneios_switch.sh|scripts/oneios-keyevent|audit-graphics.py) ;;
        *) ln "$OLD/$rel" "$B/$rel" ;;
    esac
done < "$OLD/MANIFEST.sha256"
cp "$SRC/qualify.ps1" "$SRC/README.md" "$SRC/audit-graphics.py" "$B/"
cp "$SW" "$B/scripts/oneios_switch.sh"
if grep -q "^key_event_stream()" "$SW"; then
    bash "$SRC/build-keyevent.sh" "$B/scripts/oneios-keyevent"
fi
cp "$R/runtime.json" "$B/$META"
# Archive the exact prepared runtime with its generated manifest first.
( cd "$R"; { echo runtime.json; find . -type f ! -name runtime.json -printf '%P\n' | LC_ALL=C sort; } ) > "$D/members"
"$TOOL" package archive "$R" "$D/members" 0 "$D/runtime.tar"
zstd -q -T0 -3 "$D/runtime.tar" -o "$B/$BASE"
( cd "$B"; sha256sum "$BASE" > "$BASE.sha256"; find . -type f ! -name MANIFEST.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sed 's| \./| |' > MANIFEST.sha256; sha256sum --strict -c MANIFEST.sha256; sha256sum MANIFEST.sha256 )
echo RUNTIME_REPACK=PASS
echo NATIVE_REBUILD=NONE
echo PHONE_MUTATIONS=NONE

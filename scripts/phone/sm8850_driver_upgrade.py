"""Host-side GPU addon admission for the pinned SM8850 guest.

Only owner-built, SHA-256-pinned drivers are considered. Keep Apple's trust
modules, all pre-existing owner grants and non-driver addon files unchanged.
This module does not boot a guest, change SELinux or modify Android.
"""
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shlex
import struct
import subprocess
import sys
import zlib

from sm8850_kernel_upgrade import (CHUNK, HEX, NAMES, SIDECARS, STAGE, digest,
                                   obj, require, table, valid_path, upload_kernel_payload)

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "userland"))
sys.path.insert(0, str(ROOT / "userland/metal"))
from roottweak import macho
from driver_profile import BINARIES, bundle_member_mode, verify_manifest

TARGET = "iPhone18,2 24A446"
PREFIX = "addons/NativeAdrenoMetal.bundle/"
PUBLISH = "addons/NativeAdrenoMetal.publish"
BUNDLE_FILES = {"NativeAdrenoMetal", "libvulkan_freedreno.dylib",
                "Info.plist", "oneios-target", "oneios-driver.json"}
MAX_ADDON, MAX_EXPANDED, MAX_TRUST = 64 << 20, 256 << 20, 16 << 20


def unpack_addon(raw):
    require(24 <= len(raw) <= MAX_ADDON and raw[:8] == b"NGPUADD2", "Invalid GPU addon")
    count, reserved, total = struct.unpack_from("<IIQ", raw, 8)
    require(0 < count <= 1024 and reserved == 0 and total == len(raw), "Invalid addon header")
    entries, at, expanded = {}, 24, 0

    def field(length):
        nonlocal at
        end = at + length
        padded = end + (-length % 8)
        require(padded <= len(raw) and not any(raw[end:padded]), "Invalid addon field or padding")
        result, at = raw[at:end], padded
        return result

    for _ in range(count):
        require(at + 24 <= len(raw), "Truncated addon entry")
        path_bytes, mode, size, packed = struct.unpack_from("<IIQQ", raw, at)
        at += 24
        expanded += size
        require(2 <= path_bytes <= 160 and mode in (0o644, 0o755)
                and expanded <= MAX_EXPANDED and 0 < packed <= MAX_ADDON,
                "Invalid addon entry bounds")
        path = field(path_bytes)
        require(path[-1:] == b"\0" and b"\0" not in path[:-1], "Invalid addon path terminator")
        name = path[:-1].decode("ascii")
        require(valid_path(name) and name not in entries, "Unsafe or duplicate addon member")
        compressed = field(packed)
        decoder = zlib.decompressobj()
        data = decoder.decompress(compressed, size + 1)
        require(len(data) == size and decoder.eof and not decoder.unused_data
                and not decoder.unconsumed_tail, "Invalid addon zlib stream")
        entries[name] = (mode, data)
    require(at == len(raw), "Trailing GPU addon bytes")
    for name in entries:
        require(not any(str(p) in entries for p in PurePosixPath(name).parents if str(p) != "."),
                "Addon file used as parent directory")
    return entries


def pack_addon(entries):
    def padded(data):
        return data + bytes(-len(data) % 8)
    body = bytearray()
    for name, (mode, data) in sorted(entries.items()):
        path = name.encode("ascii") + b"\0"
        packed = zlib.compress(data, 9)
        body.extend(struct.pack("<IIQQ", len(path), mode, len(data), len(packed)))
        body.extend(padded(path))
        body.extend(padded(packed))
    result = b"NGPUADD2" + struct.pack("<IIQ", len(entries), 0, 24 + len(body)) + body
    require(unpack_addon(result) == entries, "Addon round-trip mismatch")
    return bytes(result)


def driver_hashes(entries, *, installed_legacy=False):
    hashes = {}
    for name, kind in BINARIES.items():
        require(PREFIX + name in entries, "Missing driver binary " + name)
        mode, data = entries[PREFIX + name]
        allowed_modes = (0o644, 0o755) if installed_legacy else (0o755,)
        require(mode in allowed_modes and data[:4] == b"\xcf\xfa\xed\xfe", "Invalid driver binary " + name)
        infos = macho.describe(data)
        require(len(infos) == 1, "Not a thin driver binary")
        info = infos[0]
        require((info["arch"], info["platform"], info["filetype"], info["page_size"], info["hash"])
                == ("arm64e", "ios", kind, 4096, "sha256"), "Incompatible driver code directory")
        hashes[name] = info["cdhash"]
    require(len(set(hashes.values())) == 2, "Duplicate driver CDHash")
    return hashes


def validate_driver(directory, profile, plugin_sha, turnip_sha):
    require(profile in ("sm8850-interactive", "sm8850-rt"), "Unknown candidate profile")
    require(all(HEX.fullmatch(h) for h in (plugin_sha, turnip_sha)), "Invalid candidate binary pin")
    directory = Path(directory)
    bundle = directory / "NativeAdrenoMetal.bundle"
    addon = directory / "NativeAdrenoMetal.gpuaddon"
    require(not directory.is_symlink() and bundle.is_dir() and not bundle.is_symlink()
            and addon.is_file() and not addon.is_symlink() and addon.stat().st_size <= MAX_ADDON,
            "Invalid candidate path or size")
    require({p.name for p in bundle.iterdir()} == BUNDLE_FILES, "Unexpected candidate bundle files")
    require(all(p.is_file() and not p.is_symlink() and p.stat().st_size <= MAX_ADDON
                for p in bundle.iterdir()), "Nonregular candidate bundle member")
    record = verify_manifest(bundle, TARGET, profile, macho.describe)
    require(record["files"]["NativeAdrenoMetal"]["sha256"] == plugin_sha
            and record["files"]["libvulkan_freedreno.dylib"]["sha256"] == turnip_sha,
            "Candidate differs from independently observed binary pins")
    raw = addon.read_bytes()
    entries = unpack_addon(raw)
    require(set(entries) == {PREFIX + name for name in BUNDLE_FILES} | {PUBLISH},
            "Unexpected candidate addon members")
    normalized = dict(entries)
    mode_changes = []
    for name in sorted(BUNDLE_FILES):
        mode, data = entries[PREFIX + name]
        expected = (bundle / name).read_bytes()
        require(data == expected,
                "Addon differs from verified bundle bytes: " + name +
                " addon_sha256=" + digest(data) + " bundle_sha256=" + digest(expected))
        wanted = bundle_member_mode(name)
        if mode != wanted:
            mode_changes.append((name, mode, wanted))
            normalized[PREFIX + name] = (wanted, data)
    require(entries[PUBLISH] == (0o644, b"1\n")
            and normalized[PREFIX + "oneios-target"] == (0o644, (TARGET + "\n").encode()),
            "Wrong GPU target or publish marker")
    require(all(digest(entries[PREFIX + name][1]) == pin for name, pin in
                zip(BINARIES, (plugin_sha, turnip_sha))), "Addon binary SHA-256 differs from observed pins")
    require(obj(entries[PREFIX + "oneios-driver.json"][1], "addon driver manifest") == record,
            "Addon manifest changed during inspection")
    require(driver_hashes(normalized) == {n: record["files"][n]["cdhash"] for n in BINARIES},
            "Addon CDHashes differ from manifest")
    if mode_changes:
        # Older builders used host X_OK. Only mode fields may change, and
        # only after the complete bundle, manifest and independent pins agree.
        repaired = pack_addon(normalized)
        require({n: data for n, (_, data) in unpack_addon(repaired).items()} ==
                {n: data for n, (_, data) in entries.items()},
                "Repack changed addon contents")
        for name, before, after in mode_changes:
            print(f"GPU_ADDON_MODE_NORMALIZED={name} {before:04o}->{after:04o}", flush=True)
        print("GPU_ADDON_ORIGINAL_SHA256=" + digest(raw), flush=True)
        print("GPU_ADDON_NORMALIZED_SHA256=" + digest(repaired), flush=True)
        return repaired
    return raw


def trust_modules(raw):
    require(8 <= len(raw) <= MAX_TRUST, "Invalid trust bundle size")
    count, = struct.unpack_from("<I", raw)
    require(1 <= count <= 128 and 4 + count * 4 <= len(raw), "Invalid trust module count")
    starts = (*struct.unpack_from("<" + "I" * count, raw, 4), len(raw))
    require(starts[0] == 4 + count * 4, "Invalid first trust module offset")
    modules = []
    for start, end in zip(starts, starts[1:]):
        require(start % 4 == 0 and 24 <= end - start and end <= len(raw),
                "Invalid trust module offsets")
        module = raw[start:end]
        version, _, entries = struct.unpack_from("<I16sI", module)
        require(version == 2 and len(module) == 24 + 24 * entries, "Invalid trust v2 module")
        rows = [module[i:i + 24] for i in range(24, len(module), 24)]
        require(all(1 <= row[20] <= 4 for row in rows)
                and all(a[:20] < b[:20] for a, b in zip(rows, rows[1:])),
                "Invalid trust module entries")
        modules.append((module, rows))
    return modules


def add_driver_trust(raw, old_hashes, new_hashes):
    modules = trust_modules(raw)
    old = {bytes.fromhex(v) for v in old_hashes.values()}
    new = {bytes.fromhex(v) for v in new_hashes.values()}
    require(len(old) == len(new) == 2 and old != new, "Invalid or unchanged driver CDHashes")
    owner = [i for i, (_, rows) in enumerate(modules)
             if old <= {row[:20] for row in rows if row[20:] == b"\x02\0\0\0"}]
    require(len(owner) == 1, "Cannot uniquely identify existing owner module by both old driver CDHashes")
    index = owner[0]
    require(not any(row[:20] in new for i, (_, rows) in enumerate(modules) if i != index for row in rows),
            "New driver CDHash unexpectedly appears in another trust module")
    rows = {row[:20]: row for row in modules[index][1]}
    for h in new:
        require(h not in rows or rows[h][20:] == b"\x02\0\0\0", "Conflicting owner trust entry")
        rows[h] = h + b"\x02\0\0\0"
    body = b"".join(rows[h] for h in sorted(rows))
    replacement = struct.pack("<I16sI", 2, hashlib.sha256(body).digest()[:16], len(rows)) + body
    data = [m for m, _ in modules]
    data[index] = replacement
    starts, at = [], 4 + 4 * len(data)
    for module in data:
        starts.append(at)
        at += len(module)
    updated = struct.pack("<" + "I" * (1 + len(data)), len(data), *starts) + b"".join(data)
    require([m for m, _ in trust_modules(updated)] == data, "Trust bundle round-trip mismatch")
    return updated, index


def make_driver_payload(candidate, old_addon, old_trust, old_manifest, old_sha, old_ids, pins, profile):
    sums, ids = table(old_sha), table(old_ids, identity=True)
    require(sums.keys() == ids.keys() and set(NAMES + SIDECARS) <= sums.keys(),
            "Incomplete stage inventory")
    for name in ("kernel.kc", *SIDECARS):
        require(HEX.fullmatch(pins.get(name, "")) and sums[name] == pins[name],
                "Unexpected installed pin: " + name)
    for name, data in zip(SIDECARS, (old_addon, old_trust)):
        require(digest(data) == sums[name] and len(data) == int(ids[name].split(":")[2]),
                "Installed sidecar bytes differ from inventory: " + name)
    require(digest(old_manifest) == sums["manifest.json"]
            and len(old_manifest) == int(ids["manifest.json"].split(":")[2]), "Installed manifest digest mismatch")
    manifest = obj(old_manifest, "image manifest")
    require(all(manifest.get(k) == v for k, v in {
        "format": 1, "name": "oneios-image", "version": "27.0.1", "build": "24A446",
        "device": "iPhone18,2", "arch": "arm64e", "kernel": "kernel.kc", "chunk": CHUNK,
    }.items()), "Unexpected image format, device or build")
    entries = {}
    require(isinstance(manifest.get("files"), list), "Missing manifest inventory")
    for entry in manifest["files"]:
        require(isinstance(entry, dict), "Invalid manifest entry")
        name = entry.get("path")
        require(valid_path(name) and name not in entries and name != "manifest.json" and name in sums
                and entry.get("sha256") == sums[name] and type(entry.get("size")) is int
                and entry["size"] == int(ids[name].split(":")[2]), "Manifest differs from stage inventory")
        entries[name] = entry
    require({"kernel.kc", "kernel.kc.hashes"} <= entries.keys(), "Missing manifest kernel entries")
    old, new = unpack_addon(old_addon), unpack_addon(candidate)
    require(set(new) == {PREFIX + n for n in BUNDLE_FILES} | {PUBLISH}, "Unexpected candidate addon members")
    require(not any(n.startswith(PREFIX) and n[len(PREFIX):] not in BUNDLE_FILES for n in old),
            "Installed driver contains unknown bundle members; no silent discard")
    if PREFIX + "oneios-target" in old:
        require(old[PREFIX + "oneios-target"][1] == (TARGET + "\n").encode(), "Installed driver target mismatch")
    # The installed predecessor is independently SHA-256 pinned and has
    # already booted. Its legacy permission metadata is not reused for the
    # new binaries; accept either historically emitted mode for inspection.
    old_hashes, new_hashes = driver_hashes(old, installed_legacy=True), driver_hashes(new)
    merged = {n: item for n, item in old.items() if not n.startswith(PREFIX) and n != PUBLISH}
    merged.update(new)
    next_addon = pack_addon(merged)
    next_trust, owner = add_driver_trust(old_trust, old_hashes, new_hashes)
    changes = dict(zip(SIDECARS, (next_addon, next_trust)))
    modified = False
    for name, data in changes.items():
        if name in entries:
            entries[name].update(size=len(data), sha256=digest(data))
            modified = True
    changes["manifest.json"] = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode() if modified else old_manifest
    record = {
        "profile": profile, "target": TARGET, "kernel_sha256": sums["kernel.kc"],
        "old": {n: sums[n] for n in SIDECARS}, "new": {n: digest(changes[n]) for n in SIDECARS},
        "old_driver_cdhashes": old_hashes, "new_driver_cdhashes": new_hashes,
        "owner_module_index": owner, "apple_modules_unchanged": True,
        "existing_owner_entries_preserved": True, "runtime_qualified": False,
        "non_driver_addon_members_preserved": sorted(set(old) - {n for n in old if n.startswith(PREFIX) or n == PUBLISH}),
    }
    result = {"new/" + name: data for name, data in changes.items()}
    result.update({
        "old.manifest.json": old_manifest, "old.image.sha256": old_sha, "old.image.ids": old_ids,
        "next.sha256": "".join(f"{digest(data)}  {name}\n" for name, data in changes.items()).encode(),
        "new-driver-record.json": (json.dumps(record, indent=2, sort_keys=True) + "\n").encode(),
    })
    return result



DRIVER_READ_NAMES = frozenset({
    "image.sha256", "image.ids", "image/manifest.json",
    *("image/" + n for n in SIDECARS),
})
DRIVER_READ_PREFLIGHT = r"""set -eu
stage=/data/adb/oneios-m3q-framework
fail() { echo "DRIVER_READ_PREFLIGHT=REFUSED: $*" >&2; exit 2; }
[ "$(id -u)" = 0 ] || fail "root unavailable"
for dir in /data/adb "$stage" "$stage/image"; do
    [ -d "$dir" ] && [ ! -L "$dir" ] && [ "$(stat -c '%u:%a' "$dir")" = 0:700 ] || fail "untrusted directory $dir"
done
[ "$(getprop sys.boot_completed)" = 1 ] || fail "Android boot not complete"
[ "$(getenforce)" = Enforcing ] || fail "SELinux not enforcing"
[ "$(getprop init.svc.zygote)" = running ] || fail "zygote not running"
pidof system_server >/dev/null || fail "system_server unavailable"
if pidof xnuhost xnuhost-gui-bench xnuhost-tasks OneiOSDisplay oneios-display >/dev/null 2>&1; then
    fail "guest/helper is active"
fi
for marker in "$stage/data.consumed" "$stage/image.ready"; do
    [ -f "$marker" ] && [ ! -L "$marker" ] && [ "$(stat -c '%u:%a:%h' "$marker")" = 0:600:1 ] || fail "missing or untrusted marker $marker"
done
[ "$(cat "$stage/image.ready")" = sm8850-ios27-3d-8cpu-600s ] || fail "unexpected image ready marker"
state=$(cat "$stage/control/state" 2>/dev/null || :)
case "$state" in
    starting|running|returning)
        [ -s "$stage/control/boot" ] && [ "$(cat "$stage/control/boot")" != "$(cat /proc/sys/kernel/random/boot_id)" ] || fail "session still active on current boot" ;;
esac
for pending in "$stage"/image.ready.*-pending; do
    [ ! -e "$pending" ] && [ ! -L "$pending" ] || fail "incomplete publication $pending"
done
for path in "$stage/image.sha256" "$stage/image.ids" "$stage/image/manifest.json" "$stage/image/kernel.kc.gpuaddon" "$stage/image/kernel.kc.trustcache"; do
    [ -f "$path" ] && [ ! -L "$path" ] && [ "$(stat -c '%u:%a:%h' "$path")" = 0:600:1 ] || fail "missing or untrusted file $path"
    case "$path" in
        */kernel.kc.gpuaddon) limit=67108864 ;;
        */kernel.kc.trustcache) limit=16777216 ;;
        *) limit=4194304 ;;
    esac
    [ "$(stat -c %s "$path")" -le "$limit" ] || fail "oversize file $path"
done
echo "DRIVER_READ_PREFLIGHT=PASS"
"""


class WirelessDriverInspection:
    """Opt-in paired TLS ADB, restricted to the fixed driver inspection reads.

    No general shell/call/push interface; never a transport for staging or
    takeover. The USB Phone class and its admission rules stay unchanged.
    """

    def __init__(self, adb, serial):
        require(isinstance(serial, str) and re.fullmatch(
            r"adb-[A-Za-z0-9_-]+\._adb-tls-connect\._tcp", serial),
            "Wireless inspection requires an explicit paired TLS ADB serial")
        adb = str(adb)
        listing = subprocess.check_output([adb, "devices", "-l"], text=True, timeout=15)
        rows = [row.split() for row in listing.splitlines()]
        matches = [row for row in rows if len(row) >= 2 and row[0] == serial]
        require(len(matches) == 1 and matches[0][1] == "device",
                "Wireless ADB serial absent, unauthorized or ambiguous")
        self.command = [adb, "-s", serial]
        identity = subprocess.run(
            self.command + ["shell", "-T",
                            "echo $(getprop ro.product.model):$(getprop ro.product.device):$(getprop ro.soc.model)"],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            check=True, timeout=15).stdout.decode().strip()
        require(identity == "SM-S948B:m3q:SM8850", "Unexpected wireless inspection device: " + identity)
        print("DRIVER_INSPECTION_TRANSPORT=WIRELESS_TLS_READ_ONLY", flush=True)

    def root(self, script, *, binary=False, **options):
        require((not binary and script == DRIVER_READ_PREFLIGHT) or
                (binary and script in {"cat " + STAGE + "/" + name for name in DRIVER_READ_NAMES}),
                "Wireless inspection refuses non-allowlisted root operation")
        args = ["exec-out"] if binary else ["shell", "-T"]
        return subprocess.run(self.command + args + ["su -c " + shlex.quote(script)], **options)


def prepare_driver(phone, directory, profile, plugin_sha, turnip_sha, pins, output, stager, *, apply=False):
    require(not (apply and isinstance(phone, WirelessDriverInspection)),
            "Wireless inspection cannot stage a driver")
    candidate = validate_driver(directory, profile, plugin_sha, turnip_sha)
    require(not Path(output).exists(), "Choose an unused evidence directory")
    # Read-only preflight. The device transaction repeats admission under its
    # existing start lock before changing a single staged file.
    phone.root(DRIVER_READ_PREFLIGHT, stdin=subprocess.DEVNULL, check=True, timeout=30)

    def read(name):
        return phone.root(f"cat {STAGE}/{name}", binary=True, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, check=True, timeout=90).stdout

    print("GPU_ADDON_CONTENT_VERIFIED=YES; READING_PREDECESSOR=YES", flush=True)
    sums, ids = read("image.sha256"), read("image.ids")
    old_addon, old_trust = (read("image/" + n) for n in SIDECARS)
    old_manifest = read("image/manifest.json")
    require(sums == read("image.sha256") and ids == read("image.ids"), "Stage inventory changed during inspection")
    payload = make_driver_payload(candidate, old_addon, old_trust, old_manifest, sums, ids, pins, profile)
    payload["stage.sh"] = stager.read_bytes()
    output = Path(output)
    output.mkdir(parents=True, mode=0o700)
    for name, data in {**payload, "previous/" + SIDECARS[0]: old_addon,
                       "previous/" + SIDECARS[1]: old_trust}.items():
        target = output / name
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("xb") as f:
            f.write(data)
        target.chmod(0o600)
    print(payload["new-driver-record.json"].decode(), end="", flush=True)
    print("GPU_DRIVER_ADMISSION=PASS_OFFLINE PROFILE=" + profile, flush=True)
    print("GPU_DRIVER_EVIDENCE=" + str(output), flush=True)
    if not apply:
        print("GPU_DRIVER_STAGE=NOT_INSTALLED DEVICE_WRITES=NONE", flush=True)
        return 0
    return upload_kernel_payload(phone, payload, operation="upgrade-driver")


# Reuse an already prepared, independently pinned pair without another build
# or downloading the original sidecars. Both directions use the same
# root-side disarm/backup/publication transaction.
DRIVER_REPLACE = (*SIDECARS, "manifest.json")


def load_prepared_driver(directory, old_pins, new_pins, profile):
    directory = Path(directory)
    require(directory.is_dir() and not directory.is_symlink(), "Invalid prepared driver directory")
    for sub in ("new", "previous"):
        path = directory / sub
        require(path.is_dir() and not path.is_symlink(), "Invalid prepared driver " + sub)
    for name in ("kernel.kc", *SIDECARS):
        require(isinstance(old_pins.get(name), str) and HEX.fullmatch(old_pins[name]),
                "Invalid original pin: " + name)
    for name in SIDECARS:
        require(isinstance(new_pins.get(name), str) and HEX.fullmatch(new_pins[name]),
                "Invalid prepared pin: " + name)

    def read(name, limit=4 << 20):
        p = directory / name
        require(p.is_file() and not p.is_symlink() and 0 < p.stat().st_size <= limit,
                "Missing or invalid prepared file: " + name)
        data = p.read_bytes()
        require(0 < len(data) <= limit, "Prepared file exceeds bound: " + name)
        return data

    old = {
        SIDECARS[0]: read("previous/" + SIDECARS[0], MAX_ADDON),
        SIDECARS[1]: read("previous/" + SIDECARS[1], MAX_TRUST),
        "manifest.json": read("old.manifest.json"),
    }
    new = {
        SIDECARS[0]: read("new/" + SIDECARS[0], MAX_ADDON),
        SIDECARS[1]: read("new/" + SIDECARS[1], MAX_TRUST),
        "manifest.json": read("new/manifest.json"),
    }
    for name in SIDECARS:
        require(digest(old[name]) == old_pins[name], "Original sidecar pin mismatch: " + name)
        require(digest(new[name]) == new_pins[name], "Prepared sidecar pin mismatch: " + name)
    sha, ids = read("old.image.sha256"), read("old.image.ids")
    # Independently reconstruct the prepared pair from the saved predecessor
    # and exactly the six candidate members. Reject any additional changes.
    entries = unpack_addon(new[SIDECARS[0]])
    wanted = {PREFIX + name for name in BUNDLE_FILES} | {PUBLISH}
    require(wanted <= entries.keys(), "Incomplete prepared driver addon")
    candidate = pack_addon({name: entries[name] for name in wanted})
    expected = make_driver_payload(candidate, old[SIDECARS[0]], old[SIDECARS[1]],
                                   old["manifest.json"], sha, ids, old_pins, profile)
    for name in DRIVER_REPLACE:
        require(new[name] == expected["new/" + name],
                "Prepared sidecar or manifest differs from reconstruction: " + name)
    require(read("new-driver-record.json") == expected["new-driver-record.json"]
            and read("next.sha256") == expected["next.sha256"],
            "Prepared admission record or inventory differs from reconstruction")
    print("PREPARED_DRIVER_VERIFIED=YES PROFILE=" + profile, flush=True)
    return old, new, sha, ids, expected["new-driver-record.json"]


def prepared_transaction_payload(prepared, live_manifest, live_sha, live_ids, *, rollback=False):
    old, new, original_sha, original_ids, record = prepared
    source, target = (new, old) if rollback else (old, new)
    expected = table(original_sha)
    original_identity = table(original_ids, identity=True)
    for name in DRIVER_REPLACE:
        expected[name] = digest(source[name])
    sums, ids = table(live_sha), table(live_ids, identity=True)
    require(sums == expected and ids.keys() == expected.keys(),
            "Live image inventory differs from pinned prepared predecessor")
    require(live_manifest == source["manifest.json"], "Live manifest differs from prepared predecessor")
    for name in expected:
        if name in DRIVER_REPLACE:
            require(int(ids[name].split(":")[2]) == len(source[name]),
                    "Live sidecar size differs: " + name)
        else:
            require(ids[name] == original_identity[name],
                    "Unrelated staged image identity changed: " + name)
    action = "rollback" if rollback else "install"
    receipt = {"action": action, "prepared": obj(record, "prepared driver record"),
               "from": {name: digest(source[name]) for name in DRIVER_REPLACE},
               "to": {name: digest(target[name]) for name in DRIVER_REPLACE}}
    result = {"new/" + name: target[name] for name in DRIVER_REPLACE}
    result.update({
        "old.manifest.json": live_manifest, "old.image.sha256": live_sha, "old.image.ids": live_ids,
        "next.sha256": "".join(f"{digest(target[name])}  {name}\n" for name in DRIVER_REPLACE).encode(),
        "new-driver-record.json": (json.dumps(receipt, indent=2, sort_keys=True) + "\n").encode(),
    })
    return result


def publish_prepared_driver(phone, prepared, stager, *, rollback=False):
    require(not isinstance(phone, WirelessDriverInspection), "Prepared publication requires USB")
    phone.root(DRIVER_READ_PREFLIGHT, stdin=subprocess.DEVNULL, check=True, timeout=30)

    def read(name):
        return phone.root(f"cat {STAGE}/{name}", binary=True, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, check=True, timeout=30).stdout

    sums, ids = read("image.sha256"), read("image.ids")
    manifest = read("image/manifest.json")
    require(sums == read("image.sha256") and ids == read("image.ids"),
            "Stage inventory changed during prepared publication preflight")
    payload = prepared_transaction_payload(prepared, manifest, sums, ids, rollback=rollback)
    # Never execute the stage.sh stored in the evidence directory.
    payload["stage.sh"] = stager.read_bytes()
    action = "ROLLBACK" if rollback else "INSTALL"
    print("PREPARED_DRIVER_TRANSACTION=" + action, flush=True)
    rc = upload_kernel_payload(phone, payload, operation="upgrade-driver")
    if rc == 0:
        print("PREPARED_DRIVER_" + action + "=PASS_STAGE_ONLY", flush=True)
    return rc

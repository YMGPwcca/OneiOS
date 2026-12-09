#!/usr/bin/env python3
"""Read-only SM8850 artifact audit. Never changes a phone or a trust cache.

The upstream loader's version-2 sidecar layout is in runtime/loader/src/boot.rs.
Use the existing OneiOS tool to independently recover the CDHashes from the
actual NGPUADD2 binary; do not infer them from owner-trust.json alone.
"""
import argparse
import hashlib
import json
import pathlib
import struct
import subprocess
import tempfile
import zlib


def need(ok, message):
    if not ok:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def trust_entries(data):
    need(len(data) >= 8, "short trust-cache sidecar")
    count, = struct.unpack_from("<I", data)
    need(1 <= count <= 128 and 4 + 4 * count <= len(data), "invalid module count")
    offsets = list(struct.unpack_from("<" + "I" * count, data, 4)) + [len(data)]
    result = {}
    for i, (a, b) in enumerate(zip(offsets, offsets[1:])):
        need(a >= 4 + count * 4 and a % 4 == 0 and a + 24 <= b <= len(data),
             "invalid module boundaries")
        version, = struct.unpack_from("<I", data, a)
        n, = struct.unpack_from("<I", data, a + 20)
        need(version == 2 and b - a == 24 + n * 24, "not a complete v2 module")
        prior = b""
        for p in range(a + 24, b, 24):
            h = data[p:p+20]
            need(prior < h and 1 <= data[p+20] <= 4, "invalid entry order or hash type")
            prior = h
            result.setdefault(h.hex(), []).append((i, data[p+20], data[p+21]))
        print(f"TRUST_MODULE={i} entries={n} uuid={data[a+4:a+20].hex()}")
    return result


def cdhash_list(text):
    result = set()
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split(maxsplit=1)
        need(len(fields) == 2 and len(fields[0]) == 40, "invalid CDHash list")
        need(len(bytes.fromhex(fields[0])) == 20, "invalid CDHash")
        item = (fields[0].lower(), fields[1])
        need(item not in result, "duplicate CDHash record")
        result.add(item)
    need(result, "empty CDHash list")
    return result


def addon_targets(blob):
    # The original addon was already validated by oneios-tool ios addon --merge.
    need(len(blob) >= 24 and blob[:8] == b"NGPUADD2", "not NGPUADD2")
    count, reserved, total = struct.unpack_from("<IIQ", blob, 8)
    need(0 < count <= 4096 and reserved == 0 and total == len(blob), "bad addon header")
    at = 24
    targets = {}
    for _ in range(count):
        need(at + 24 <= len(blob), "cut addon entry")
        nlen, mode, size, packed = struct.unpack_from("<IIQQ", blob, at)
        at += 24
        need(2 <= nlen <= 4096 and at + nlen <= len(blob), "cut addon name")
        name = blob[at:at+nlen]
        need(name.endswith(b"\0") and b"\0" not in name[:-1], "invalid addon name")
        name = name[:-1].decode()
        at += (nlen + 7) & ~7
        need(packed > 0 and at + packed <= len(blob), "cut compressed record")
        if name.endswith("/oneios-target"):
            need(0 < size <= 1024 and packed <= 4096, "invalid target record size")
            dec = zlib.decompressobj()
            value = dec.decompress(blob[at:at+packed], size + 1)
            need(len(value) == size and dec.eof and not dec.unused_data and not dec.unconsumed_tail,
                 "invalid target record")
            need(name not in targets, "duplicate target")
            targets[name] = value.decode().strip()
        at += (packed + 7) & ~7
    need(at == len(blob), "trailing or truncated addon data")
    return targets


def self_test():
    h = bytes.fromhex("11" * 20)
    h2 = bytes.fromhex("22" * 20)
    mod = struct.pack("<I16sI", 2, b"\0"*16, 1) + h + bytes([2, 0, 0, 0])
    valid = struct.pack("<II", 1, 8) + mod
    assert trust_entries(valid)[h.hex()] == [(0, 2, 0)]
    assert h2.hex() not in trust_entries(valid)
    for bad in (valid[:-1], b"", valid[:4]+struct.pack("<I", 9)+valid[8:]):
        try:
            trust_entries(bad)
        except ValueError:
            pass
        else:
            raise AssertionError("malformed trustcache accepted")
    assert cdhash_list("11"*20+" addons/a\n") == {(h.hex(), "addons/a")}
    # Target decoding must not treat arbitrary bytes as a target record.
    name = b"addons/NativeAdrenoMetal.bundle/oneios-target\0"
    target = b"iPhone18,2 24A446\n"
    compressed = zlib.compress(target)
    pad = lambda x: x + b"\0"*((-len(x)) % 8)
    rec = struct.pack("<IIQQ", len(name), 0o644, len(target), len(compressed)) + pad(name) + pad(compressed)
    blob = b"NGPUADD2" + struct.pack("<IIQ", 1, 0, 24+len(rec)) + rec
    assert addon_targets(blob) == {name[:-1].decode(): target.decode().strip()}
    print("GRAPHICS_AUDIT_SELFTEST=PASS")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--self-test", action="store_true")
    p.add_argument("--evidence", type=pathlib.Path)
    p.add_argument("--bundle", type=pathlib.Path)
    p.add_argument("--build", default="24A446")
    args = p.parse_args()
    if args.self_test:
        self_test()
        return 0
    need(args.evidence and args.bundle, "--evidence and --bundle are required")
    ev, bundle = args.evidence, args.bundle
    addon = ev / "kernel.kc.gpuaddon"
    blob = addon.read_bytes()
    print("IMAGE_ADDON_SHA256=" + sha(blob))
    expected_blob = (bundle / "kernel/gpuaddon").read_bytes()
    need(blob == expected_blob, "device image addon differs from the admitted bundle")
    declared = cdhash_list((bundle / "kernel/gpuaddon.cdhashes").read_text())
    with tempfile.TemporaryDirectory(prefix="oneios-graphics-audit-") as tmp:
        rebuilt = pathlib.Path(tmp) / "inspected.gpuaddon"
        subprocess.run([str(bundle / "bin/oneios-tool-linux-x86_64"),
                        "ios", "addon", str(rebuilt), "--merge", str(addon)], check=True)
        actual = cdhash_list(pathlib.Path(str(rebuilt)+".cdhashes").read_text())
    need(actual == declared, "actual addon CDHashes differ from bundle list")
    targets = addon_targets(blob)
    need(targets and all(t == "iPhone18,2 " + args.build for t in targets.values()),
         f"addon target does not match image: {targets}")
    need("addons/NativeAdrenoMetal.bundle/oneios-target" in targets,
         "NativeAdrenoMetal target missing")
    print("ADDON_TARGETS=" + json.dumps(targets, sort_keys=True))
    print("ADDON_BINARY_CDHASHES=PASS")
    owner = json.loads((ev / "owner-trust.json").read_text())
    need(owner.get("schema") == 1 and isinstance(owner.get("cdhashes"), list), "invalid owner manifest")
    owners = {h.lower() for h in owner["cdhashes"]}
    cache = (ev / "kernel.kc.trustcache").read_bytes()
    print("TRUSTCACHE_SHA256=" + sha(cache))
    entries = trust_entries(cache)
    missing = []
    for h, name in sorted(actual):
        in_owner = h in owners
        in_sidecar = any(kind == 2 for _, kind, _ in entries.get(h, []))
        print(f"CDHASH={h} owner={in_owner} sidecar_sha256={in_sidecar} file={name}")
        if not in_owner or not in_sidecar:
            missing.append(h)
    manifests = list(bundle.glob("oneios-runtime-*.runtime.json"))
    need(len(manifests) == 1, "ambiguous runtime manifest")
    files = {x["path"]: x for x in json.loads(manifests[0].read_text())["files"]}
    for base in (f"kernel/{args.build}/gpuaddon", "kernel/gpuaddon"):
        pair = (base, base+".cdhashes")
        print(f"PACKAGE_PAIR={base} present={all(x in files for x in pair)}")
        for path in pair:
            if path in files:
                print(f"PACKAGE_ENTRY={path} sha256={files[path]['sha256']}")
    if missing:
        print("IMAGE_OVERRIDE_TRUST_MISMATCH=YES")
        print("GRAPHICS_ARTIFACT_AUDIT=INCONSISTENT")
        return 2
    print("IMAGE_OVERRIDE_TRUST_MISMATCH=NO")
    print("GRAPHICS_ARTIFACT_AUDIT=CONSISTENT_METADATA")
    print("Note: guest acceptance and actual GPU execution still require physical proof.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, OSError, KeyError, TypeError, struct.error, subprocess.CalledProcessError) as e:
        print(f"GRAPHICS_ARTIFACT_AUDIT=ERROR {e}")
        raise SystemExit(1)

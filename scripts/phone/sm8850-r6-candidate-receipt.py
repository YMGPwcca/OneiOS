#!/usr/bin/env python3
"""Offline R6 candidate admission receipt and launcher overlay generator.

No device, ADB, root, live admission or thermal policy access. The canonical
OneOS switch and control artifact pins are read-only inputs; the generated
candidate switch and receipt are separate review artifacts.
"""
from __future__ import annotations
import argparse, hashlib, json, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CANONICAL_SWITCH = ROOT / "app/switcher/assets/oneios_switch.sh"
DEFAULT_PACKAGE = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
EXPECTED_PACKAGE = "d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04"
EXPECTED_COMMIT = "828a16cab6d3831b96837a9757397ccc9fe48007"
EXPECTED_RUNTIME_ID = "464b068ce19d98dfeeb7638f4fa30690"
CONTROL_PINS = {
    "xnuhost": "edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41",
    "oneios-stock-session": "aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d",
    "oneios-display": "b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c",
    "oneios-display.dex": "44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced",
    "liboneios-display.so": "62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6",
    "thermalctl": "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f",
}
ORDER = ("xnuhost", "oneios-stock-session", "oneios-display", "oneios-display.dex",
         "liboneios-display.so", "thermalctl")
PIN_RE = re.compile(r"([0-9a-f]{64}):([A-Za-z0-9._-]+)")
ANCHOR = '        AT="exec of /data/runtime/$R_XNUHOST"'

def sha(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()

def pins_from_switch(text: str) -> dict[str, str]:
    block = text.split("# BEGIN STOCK_STARTUP_ARTIFACT_PIN", 1)
    if len(block) != 2:
        raise ValueError("canonical switch has no stock artifact pin block")
    block = block[1].split("# END STOCK_STARTUP_ARTIFACT_PIN", 1)[0]
    found = {}
    for digest, name in PIN_RE.findall(block):
        if name in ORDER:
            if name in found:
                raise ValueError("duplicate pin " + name)
            found[name] = digest
    if set(found) != set(ORDER):
        raise ValueError("canonical pins are not the exact six names")
    return found

def extract_package(package: Path, tmp: Path) -> dict:
    if sha(package) != EXPECTED_PACKAGE:
        raise ValueError("runtime package SHA-256 is not the R6 package")
    with (tmp / "members").open("wb") as out:
        subprocess.run(["tar", "--zstd", "-tf", str(package)], check=True, stdout=out)
    members = [x for x in (tmp / "members").read_text().splitlines() if x]
    if any(x.startswith("/") or ".." in Path(x).parts for x in members):
        raise ValueError("unsafe member path in runtime package")
    subprocess.run(["tar", "--zstd", "-xf", str(package), "-C", str(tmp)], check=True)
    manifest = json.loads((tmp / "runtime.json").read_text())
    if manifest.get("format") != 1 or manifest.get("session_abi") != 1:
        raise ValueError("runtime format/session ABI is not 1")
    if manifest.get("git", {}).get("commit") != EXPECTED_COMMIT or manifest.get("git", {}).get("dirty") is not False:
        raise ValueError("runtime manifest commit/dirty is not the reviewed R6 manifest")
    if manifest.get("kernel") not in (None, {}):
        raise ValueError("runtime-only candidate must not carry a kernel")
    declared = {f["path"]: f for f in manifest.get("files", [])}
    for rel, meta in declared.items():
        p = tmp / rel
        if not p.is_file() or p.is_symlink():
            raise ValueError("runtime member missing/not regular: " + rel)
        if p.stat().st_size != meta.get("size") or sha(p) != meta.get("sha256"):
            raise ValueError("runtime member hash/size mismatch: " + rel)
    if any(rel.startswith("kernel/") or "NativeAdrenoMetal" in rel or rel.endswith(".gpuaddon")
           for rel in declared):
        raise ValueError("R6 runtime must not contain a kernel or Metal addon")
    six = {}
    for name in ORDER:
        meta = declared.get("bin/" + name) or declared.get("lib/" + name)
        if meta is None:
            raise ValueError("runtime package lacks " + name)
        six[name] = meta["sha256"]
    owner = (tmp / "bin/oneios-stock-session").read_bytes()
    if b"SM8850_STOCK_OWNER_ABI=1" not in owner:
        raise ValueError("owner ABI 1 marker missing")
    display = {
        "oneios-display": (tmp / "bin/oneios-display").read_bytes()[:4],
        "oneios-display.dex": (tmp / "lib/oneios-display.dex").read_bytes()[:4],
        "liboneios-display.so": (tmp / "bin/liboneios-display.so").read_bytes()[:4],
    }
    if not all(display.values()):
        raise ValueError("display member empty")
    return {"manifest": manifest, "six": six, "members": members}

def make_switch(canonical: str, control: dict[str, str], candidate: dict[str, str],
                selector: str) -> str:
    out = canonical
    for name in ORDER:
        old = f"{control[name]}:{name}"
        new = f"{candidate[name]}:{name}"
        if out.count(old) != 1:
            raise ValueError("canonical pin count is not one for " + name)
        out = out.replace(old, new, 1)
    if out.count(ANCHOR) != 1:
        raise ValueError("canonical exec anchor count is not one")
    value = "1" if selector == "on" else "0"
    block = (
        "        # BEGIN R6_GPU_BLOB_PREP_CANDIDATE\n"
        f"        ONEIOS_GPU_BLOB_PREP={value}\n"
        "        export ONEIOS_GPU_BLOB_PREP\n"
        '        echo "ONEIOS_GPU_BLOB_PREP=$ONEIOS_GPU_BLOB_PREP"\n'
        "        # END R6_GPU_BLOB_PREP_CANDIDATE\n"
    )
    if out.count("R6_GPU_BLOB_PREP_CANDIDATE") != 0:
        raise ValueError("canonical switch already contains a candidate selector")
    out = out.replace(ANCHOR, block + ANCHOR, 1)
    if out.count("R6_GPU_BLOB_PREP_CANDIDATE") != 2:
        raise ValueError("candidate selector block count is not exactly one")
    return out

def write_manifest(path: Path, values: dict[str, str]) -> None:
    path.write_text("".join(f"{values[n]}  {n}\n" for n in ORDER))

def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--runtime-package", type=Path, default=DEFAULT_PACKAGE)
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--selector", choices=("off", "on"), default="off")
    args = ap.parse_args(argv)
    canonical = CANONICAL_SWITCH.read_text()
    control = pins_from_switch(canonical)
    if control != CONTROL_PINS:
        raise SystemExit("canonical control pins changed; refusing candidate receipt")
    tmp = Path(tempfile.mkdtemp(prefix="r6-candidate-"))
    try:
        info = extract_package(args.runtime_package, tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    candidate = info["six"]
    switch = make_switch(canonical, control, candidate, args.selector)
    args.output.mkdir(parents=True, exist_ok=False)
    (args.output / "oneios_switch.sh").write_text(switch)
    for name in ("bash", "dash"):
        exe = shutil.which(name)
        if exe:
            subprocess.run([exe, "-n", str(args.output / "oneios_switch.sh")], check=True)
    write_manifest(args.output / "previous-native.sha256", control)
    write_manifest(args.output / "candidate-native.sha256", candidate)
    receipt = {
        "schema": 1,
        "status": "OFFLINE_CANDIDATE_RECEIPT_NOT_LIVE_ADMISSION",
        "candidate": {
            "runtime_package": str(args.runtime_package),
            "package_sha256": EXPECTED_PACKAGE,
            "manifest_commit": EXPECTED_COMMIT,
            "runtime_id": "NOT_IN_RUNTIME_ONLY_PACKAGE",
            "six": candidate,
            "switch_sha256": sha(args.output / "oneios_switch.sh"),
            "selector": "ON" if args.selector == "on" else "OFF",
        },
        "control": {"six": control, "unchanged": True},
        "abi": {"runtime_format": 1, "session_abi": 1, "owner_abi": 1,
                "display_members": ["oneios-display", "oneios-display.dex", "liboneios-display.so"]},
        "kernel_guest": {
            "kernel_in_runtime_package": False,
            "metal_addon_in_runtime_package": False,
            "metal_driver": "control-admitted driver unchanged; R6 Metal addon excluded",
            "guest_stack": "control image/kernel unchanged; verify current stage hashes before any physical run",
            "status": "REQUIRES_PHYSICAL_STAGE_VERIFICATION",
        },
        "admission": {
            "mode": "CANDIDATE_ONLY",
            "canonical_switch_modified": False,
            "control_rollback": "previous-native.sha256 is the exact old six-artifact set",
            "live_admission_changed": False,
        },
        "selector": {
            "environment": "ONEIOS_GPU_BLOB_PREP",
            "default": "OFF",
            "candidate_value": "1" if args.selector == "on" else "0",
            "propagation": "candidate switch fixed assignment; no unrestricted environment forwarding",
            "canonical_launcher": "does not forward ONEIOS_GPU_BLOB_PREP",
            "physical_on_blocked_until_candidate_switch_review": True,
            "candidate_switch_required": True,
        },
        "limitations": [
            "No device access or staging.",
            "The canonical launcher is unchanged and does not forward the selector.",
            "The candidate switch must be separately reviewed and installed; this receipt is not live admission.",
            "Kernel/guest compatibility is not proven without the installed stage hashes.",
            "Owner/display compatibility is hash/ABI checked offline, not physically executed.",
        ],
    }
    (args.output / "candidate-admission.json").write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    files = sorted(p for p in args.output.iterdir() if p.is_file() and p.name != "review.sha256")
    (args.output / "review.sha256").write_text("".join(f"{sha(p)}  {p.name}\n" for p in files))
    print("CANDIDATE_RECEIPT_READY=" + str(args.output))
    print("SELECTOR=" + ("ON" if args.selector == "on" else "OFF"))
    print("RUNTIME_SHA256=" + EXPECTED_PACKAGE)
    print("CANDIDATE_SWITCH_SHA256=" + sha(args.output / "oneios_switch.sh"))
    return 0

if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, subprocess.CalledProcessError, OSError) as exc:
        print("CANDIDATE_RECEIPT_REFUSED: " + str(exc), file=sys.stderr)
        raise SystemExit(2)

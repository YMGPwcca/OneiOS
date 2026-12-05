#!/usr/bin/env python3
"""Offline R6 candidate admission receipt for the actual installed SM8850 control.

The base switch and return script are the exact exported installed files. No
device, ADB, root, live admission or thermal policy access is performed. The
generated candidate switch preserves the installed Edge profile and only
replaces the runtime pins that differ; the control artifacts remain available
for byte-identical rollback.
"""
from __future__ import annotations
import argparse, hashlib, json, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONTROL = Path("/mnt/c/Users/Pwcca/Documents/oneios-physical-control")
BASE_SWITCH = CONTROL / "oneios_switch.sh"
BASE_RETURN = CONTROL / "oneios_return.sh"
BASE_SWITCH_SHA = "d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644"
BASE_RETURN_SHA = "34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094"
EXPECTED_PACKAGE = "d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04"
EXPECTED_COMMIT = "828a16cab6d3831b96837a9757397ccc9fe48007"
DEFAULT_PACKAGE = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
DEFAULT_BOOT = "72e4dc4a-951e-49a0-897a-f9746880db5b"
SESSION_BOOT = "45b20fa3-607a-45df-9947-e89af6917572"
# Actual six staged at the exported control. The installed Edge profile uses
# the panel pin for the dex; the startup block keeps the default dex pin.
CONTROL_SIX = {
    "xnuhost": "aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1",
    "oneios-stock-session": "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de",
    "oneios-display": "b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c",
    "oneios-display.dex": "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479",
    "liboneios-display.so": "62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6",
    "thermalctl": "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f",
}
CONTROL_STARTUP_DEX = "44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced"
CONTROL_PANEL_DEX = "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479"
CONTROL_KERNEL = "4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b"
CONTROL_ADDON = "1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c"
CONTROL_TRUSTCACHE = "cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88"
CONTROL_REV_ONEIOS = "07c9b94932908d254e680149a3fb7f9d85b5e76c"
CONTROL_REV_ONEOS = "8f94b9ad893a6ee9953130f30f118f56daa8bc29"
R6_ONEOS = "c9580d98040555d50cc3b805fbf870503b39a79f"
ORDER = ("xnuhost", "oneios-stock-session", "oneios-display", "oneios-display.dex",
         "liboneios-display.so", "thermalctl")
REPLACE = ("xnuhost", "oneios-stock-session")
PRESERVE = ("oneios-display", "oneios-display.dex", "liboneios-display.so", "thermalctl")
PIN_RE = re.compile(r"([0-9a-f]{64}):([A-Za-z0-9._-]+)")
PANEL_RE = re.compile(r"pin=([0-9a-f]{64})")
ANCHOR = '        AT="exec of /data/runtime/$R_XNUHOST"'

def sha(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()

def startup_pins(text: str) -> dict[str, str]:
    block = text.split("# BEGIN STOCK_STARTUP_ARTIFACT_PIN", 1)
    if len(block) != 2:
        raise ValueError("base switch has no stock artifact pin block")
    block = block[1].split("# END STOCK_STARTUP_ARTIFACT_PIN", 1)[0]
    found = {}
    for digest, name in PIN_RE.findall(block):
        if name in ORDER:
            if name in found:
                raise ValueError("duplicate startup pin " + name)
            found[name] = digest
    if set(found) != set(ORDER):
        raise ValueError("base startup pins are not the six names")
    return found

def panel_pin(text: str) -> str:
    block = text.split("# BEGIN STOCK_PANEL_DEX_PIN", 1)
    if len(block) != 2:
        raise ValueError("base switch has no panel dex pin block")
    block = block[1].split("# END STOCK_PANEL_DEX_PIN", 1)[0]
    found = PANEL_RE.findall(block)
    if len(found) != 1 or found[0] == "ONEIOS_STOCK_DISPLAY_DEX_SHA256_UNSET":
        raise ValueError("base panel dex pin is not a single hash")
    return found[0]

def verify_base(text: str, ret: Path) -> dict:
    if sha(BASE_SWITCH) != BASE_SWITCH_SHA:
        raise ValueError("installed switch hash changed")
    if sha(ret) != BASE_RETURN_SHA:
        raise ValueError("installed return hash changed")
    pins = startup_pins(text)
    if pins["oneios-display.dex"] != CONTROL_STARTUP_DEX:
        raise ValueError("installed startup dex pin is not the default pin")
    for name in REPLACE:
        if pins[name] != CONTROL_SIX[name]:
            raise ValueError("installed startup pin mismatch: " + name)
    panel = panel_pin(text)
    if panel != CONTROL_PANEL_DEX or CONTROL_SIX["oneios-display.dex"] != panel:
        raise ValueError("installed panel dex pin does not match the edge runtime")
    for needle in (
        "oneios-edge-spill=$edge_spill",
        "oneios-cold-run=4",
        "--width 720 --height 1560 --scale 2",
        f"guest_pin={CONTROL_KERNEL}",
        f"PERF_CANDIDATE_ONEIOS={CONTROL_REV_ONEIOS}",
        f"PERF_CANDIDATE_ONEOS={CONTROL_REV_ONEOS}",
    ):
        if needle not in text:
            raise ValueError("installed Edge/profile contract missing: " + needle)
    return {"startup": pins, "panel_dex": panel}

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
    for rel in ("bin/oneios-display", "lib/oneios-display.dex", "bin/liboneios-display.so"):
        if not (tmp / rel).read_bytes()[:4]:
            raise ValueError("display member empty: " + rel)
    return {"manifest": manifest, "six": six, "members": members}

def make_switch(base: str, pins: dict[str, str], candidate: dict[str, str], selector: str) -> str:
    out = base
    for name in REPLACE:
        old = f"{pins[name]}:{name}"
        new = f"{candidate[name]}:{name}"
        if out.count(old) != 1:
            raise ValueError("base pin count is not one for " + name)
        out = out.replace(old, new, 1)
    if candidate["oneios-display.dex"] != CONTROL_PANEL_DEX:
        raise ValueError("R6 dex is not the installed Edge handoff dex")
    if out.count(f"{CONTROL_STARTUP_DEX}:oneios-display.dex") != 1:
        raise ValueError("candidate must preserve the default startup dex pin")
    if out.count(f"pin={CONTROL_PANEL_DEX}") != 1:
        raise ValueError("candidate must preserve the Edge panel dex pin")
    old_identity = (
        f"PERF_CANDIDATE_ONEIOS={CONTROL_REV_ONEIOS}; "
        f"PERF_CANDIDATE_ONEOS={CONTROL_REV_ONEOS}; "
        f"PERF_CANDIDATE_XNUHOST={CONTROL_SIX['xnuhost']}; "
        f"PERF_CANDIDATE_OWNER={CONTROL_SIX['oneios-stock-session']}"
    )
    new_identity = (
        f"R6_CANDIDATE_ONEIOS={EXPECTED_COMMIT}; R6_CANDIDATE_ONEOS={R6_ONEOS}; "
        f"R6_CANDIDATE_XNUHOST={candidate['xnuhost']}; "
        f"R6_CANDIDATE_OWNER={candidate['oneios-stock-session']}; "
        f"R6_CONTROL_SWITCH={BASE_SWITCH_SHA}"
    )
    if out.count(old_identity) != 1:
        raise ValueError("base startup receipt identity count is not one")
    out = out.replace(old_identity, new_identity, 1)
    if out.count(ANCHOR) != 1:
        raise ValueError("base exec anchor count is not one")
    value = "1" if selector == "on" else "0"
    block = (
        "        # BEGIN R6_GPU_BLOB_PREP_CANDIDATE\n"
        f"        ONEIOS_GPU_BLOB_PREP={value}\n"
        "        export ONEIOS_GPU_BLOB_PREP\n"
        '        echo "ONEIOS_GPU_BLOB_PREP=$ONEIOS_GPU_BLOB_PREP"\n'
        '        echo "R6_CANDIDATE_SELECTOR=$ONEIOS_GPU_BLOB_PREP R6_CONTROL_SWITCH=' + BASE_SWITCH_SHA + '"\n'
        "        # END R6_GPU_BLOB_PREP_CANDIDATE\n"
    )
    if "R6_GPU_BLOB_PREP_CANDIDATE" in out:
        raise ValueError("base switch already contains a candidate selector")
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
    ap.add_argument("--base-switch", type=Path, default=BASE_SWITCH)
    ap.add_argument("--base-return", type=Path, default=BASE_RETURN)
    ap.add_argument("--current-boot", default=DEFAULT_BOOT)
    ap.add_argument("--payload", action="store_true",
                    help="copy the six R6 files and the staging scripts into the output")
    args = ap.parse_args(argv)
    if args.base_switch.resolve() != BASE_SWITCH.resolve():
        raise ValueError("only the exported installed switch is accepted")
    if args.base_return.resolve() != BASE_RETURN.resolve():
        raise ValueError("only the exported installed return is accepted")
    base = args.base_switch.read_text()
    info = verify_base(base, args.base_return)
    tmp = Path(tempfile.mkdtemp(prefix="r6-candidate-"))
    package = extract_package(args.runtime_package, tmp)
    r6_six = package["six"]
    # refresh-stock-runtime replaces only xnuhost and the stock owner; the
    # installed Edge display stack and thermalctl remain byte-for-byte.
    candidate = {name: (r6_six[name] if name in REPLACE else CONTROL_SIX[name])
                 for name in ORDER}
    switch = make_switch(base, info["startup"], candidate, args.selector)
    args.output.mkdir(parents=True, exist_ok=False)
    (args.output / "oneios_switch.sh").write_text(switch)
    shutil.copyfile(args.base_return, args.output / "oneios_return.sh")
    for name in ("bash", "dash"):
        exe = shutil.which(name)
        if exe:
            subprocess.run([exe, "-n", str(args.output / "oneios_switch.sh")], check=True)
            subprocess.run([exe, "-n", str(args.output / "oneios_return.sh")], check=True)
    write_manifest(args.output / "previous-native.sha256", CONTROL_SIX)
    write_manifest(args.output / "candidate-native.sha256", candidate)
    write_manifest(args.output / "native.sha256", candidate)
    (args.output / "previous-switch.sha256").write_text(f"{BASE_SWITCH_SHA}  oneios_switch.sh\n")
    (args.output / "previous-return.sha256").write_text(f"{BASE_RETURN_SHA}  oneios_return.sh\n")
    thermal_src = CONTROL / "thermal.guard.manifest"
    if thermal_src.is_file():
        shutil.copyfile(thermal_src, args.output / "previous-thermal.guard.manifest")
        (args.output / "previous-thermal.sha256").write_text(
            f"{sha(thermal_src)}  previous-thermal.guard.manifest\n")
    (args.output / "control-image.sha256").write_text(
        f"{CONTROL_KERNEL}  image/kernel.kc\n"
        f"{CONTROL_ADDON}  image/kernel.kc.gpuaddon\n"
        f"{CONTROL_TRUSTCACHE}  image/kernel.kc.trustcache\n")
    if args.payload:
        native = args.output / "native"
        native.mkdir()
        for name in ORDER:
            if name not in REPLACE:
                continue
            rel = ("lib/" if name == "oneios-display.dex" else "bin/") + name
            shutil.copyfile(tmp / rel, native / name)
        shutil.copyfile(ROOT / "scripts/phone/framework-stage.sh", args.output / "stage.sh")
        shutil.copyfile(ROOT / "scripts/phone/sm8850-r6-candidate-prepare.sh", args.output / "prepare.sh")
        shutil.copyfile(ROOT / "scripts/phone/sm8850-r6-candidate-bootstrap.sh", args.output / "bootstrap.sh")
        payload_files = []
        for pth in sorted(args.output.rglob("*")):
            if not pth.is_file() or pth.name in ("payload.sha256", "review.sha256", "candidate-admission.json"):
                continue
            payload_files.append(pth.relative_to(args.output).as_posix())
        (args.output / "payload.sha256").write_text(
            "".join(f"{sha(args.output / rel)}  {rel}\n" for rel in payload_files))
    shutil.rmtree(tmp, ignore_errors=True)
    thermal = CONTROL / "thermal.guard.manifest"
    thermal_boot = ""
    if thermal.is_file():
        first = thermal.read_text().splitlines()[0].split()
        thermal_boot = first[1] if len(first) >= 2 else ""
    prior_outcome = (CONTROL / "return.outcome").read_text().strip() if (CONTROL / "return.outcome").is_file() else ""
    receipt = {
        "schema": 2,
        "status": "OFFLINE_CANDIDATE_RECEIPT_NOT_LIVE_ADMISSION",
        "source": {
            "oneios": CONTROL_REV_ONEIOS,
            "oneos": CONTROL_REV_ONEOS,
            "installed_switch_sha256": BASE_SWITCH_SHA,
            "installed_return_sha256": BASE_RETURN_SHA,
            "base_switch_path": str(args.base_switch),
            "base_return_path": str(args.base_return),
        },
        "candidate": {
            "runtime_package": str(args.runtime_package),
            "package_sha256": EXPECTED_PACKAGE,
            "manifest_commit": EXPECTED_COMMIT,
            "six": candidate,
            "r6_package_six": r6_six,
            "changed": list(REPLACE),
            "preserved": list(PRESERVE),
            "mixed_staged_configuration": True,
            "switch_sha256": sha(args.output / "oneios_switch.sh"),
            "return_sha256": sha(args.output / "oneios_return.sh"),
            "selector": "ON" if args.selector == "on" else "OFF",
            "payload": args.payload,
        },
        "control": {
            "six": CONTROL_SIX,
            "unchanged": True,
            "startup_pin_dex": CONTROL_STARTUP_DEX,
            "panel_dex": CONTROL_PANEL_DEX,
            "switch_sha256": BASE_SWITCH_SHA,
            "return_sha256": BASE_RETURN_SHA,
        },
        "edge": {
            "spill": 0,
            "own_presence": 1,
            "cpu_profile": "default",
            "stock_profile": "ui-v1",
            "duration": 180,
            "perf_profile": "frame",
            "cold_run": 4,
            "render": "720x1560@2x",
            "guest_kernel": CONTROL_KERNEL,
            "status": "PRESERVED_FROM_INSTALLED_SWITCH",
        },
        "abi": {"runtime_format": 1, "session_abi": 1, "owner_abi": 1,
                "display_members": ["oneios-display", "oneios-display.dex", "liboneios-display.so"]},
        "kernel_guest": {
            "kernel_in_runtime_package": False,
            "metal_addon_in_runtime_package": False,
            "metal_driver": "control-admitted driver unchanged; R6 Metal addon excluded",
            "guest_stack": "iOS 27.0.1 24A446 iPhone18,2 unchanged; kernel/addon/trustcache remain the installed control",
            "kernel_sha256": CONTROL_KERNEL,
            "gpu_addon_sha256": CONTROL_ADDON,
            "trustcache_sha256": CONTROL_TRUSTCACHE,
            "status": "REQUIRES_PHYSICAL_STAGE_VERIFICATION",
        },
        "recovery": {
            "current_boot": args.current_boot,
            "session_boot": SESSION_BOOT,
            "thermal_manifest_boot": thermal_boot,
            "thermal_manifest_stale": thermal_boot != args.current_boot,
            "prior_return_outcome": prior_outcome,
            "prior_return_classification": "HELPER_EXIT_TRIGGERED_REBOOT_RETURN_NOT_NORMAL_DEADLINE",
            "prior_return_qualified": False,
            "previous_thermal_manifest_sha256": sha(CONTROL / "thermal.guard.manifest") if (CONTROL / "thermal.guard.manifest").is_file() else None,
        },
        "admission": {
            "mode": "CANDIDATE_ONLY",
            "canonical_switch_modified": False,
            "control_rollback": "previous-native.sha256 plus stage .rollback preserve exact installed six and scripts",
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
        "manifest_refresh": {
            "supported_procedure": "framework-stage.sh refresh-stock-runtime",
            "writes_manifest_for_current_boot": True,
            "requires_consumed_data": True,
            "requires_healthy_framework": True,
            "requires_guest_stopped": True,
            "preserves_rollback": True,
            "status": "PREPARED_NOT_EXECUTED",
        },
        "limitations": [
            "No device access or staging.",
            "The installed thermal manifest and session records belong to the previous boot; refresh and recovery qualification are required.",
            "The prior return was helper-exit triggered and is not a normal deadline qualification.",
            "Kernel/guest compatibility is not proven without the installed stage checks.",
            "The R6 Metal addon and non-loadable prelink are excluded.",
        ],
    }
    (args.output / "candidate-admission.json").write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
    files = sorted(p for p in args.output.iterdir() if p.is_file() and p.name != "review.sha256")
    (args.output / "review.sha256").write_text("".join(f"{sha(p)}  {p.name}\n" for p in files))
    print("CANDIDATE_RECEIPT_READY=" + str(args.output))
    print("SELECTOR=" + ("ON" if args.selector == "on" else "OFF"))
    print("RUNTIME_SHA256=" + EXPECTED_PACKAGE)
    print("CANDIDATE_SWITCH_SHA256=" + sha(args.output / "oneios_switch.sh"))
    print("CONTROL_SWITCH_SHA256=" + BASE_SWITCH_SHA)
    return 0

if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, subprocess.CalledProcessError, OSError) as exc:
        print("CANDIDATE_RECEIPT_REFUSED: " + str(exc), file=sys.stderr)
        raise SystemExit(2)

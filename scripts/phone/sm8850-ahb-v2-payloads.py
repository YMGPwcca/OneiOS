#!/usr/bin/env python3
"""Build the AHB -> AHB + interactive-v2 sequential migration.

The base must be the corrected AHB payload, not EFF. The image triplet is
preserved byte-for-byte and only the owner/selectors change.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from sm8850_sf_collector_patch import patch_switch

ROOT = Path(os.environ["ONEIOS_REPO"]) if "ONEIOS_REPO" in os.environ else Path(__file__).resolve().parents[2]
BASE_XNU = "3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960"
BASE_OWNER = "76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35"
DISPLAY = "a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6"
DEX = "bbb19542194a7f4cd245c1ea29b2857055d4d3f1758c0756c2fc83d11176d61e"
LIB = "cf074c0fdcd76d7b592e09a66f2bfcf306c90af4b359e4fdc4083ba86ef94578"
THERMAL = "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f"


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", type=Path, required=True)
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--owner", type=Path,
                    default=ROOT / "runtime/xnuhost/build/android/oneios-stock-session")
    args = ap.parse_args()
    if args.output.exists():
        raise SystemExit(f"output exists: {args.output}")
    base_switch = (args.base / "oneios_switch.sh").read_text()
    base_switch_sha = sha(args.base / "oneios_switch.sh")
    for name, want in (("xnuhost", BASE_XNU), ("oneios-stock-session", BASE_OWNER),
                       ("oneios-display", DISPLAY), ("oneios-display.dex", DEX),
                       ("liboneios-display.so", LIB)):
        if not (args.base / "native" / name).is_file() or sha(args.base / "native" / name) != want:
            raise SystemExit(f"base AHB native mismatch: {name}")
    owner = sha(args.owner)
    ob = args.owner.read_bytes()
    if owner == BASE_OWNER or b"STOCK_CPU_POLICY=interactive-v2" not in ob or b"SM8850_STOCK_OWNER_ABI=1" not in ob:
        raise SystemExit("owner is not the v2 owner")
    shutil.copytree(args.base, args.output)
    out = args.output
    shutil.copyfile(args.owner, out / "native/oneios-stock-session")
    (out / "native/oneios-stock-session").chmod(0o700)

    p = out / "prepare.sh"
    s = p.read_text()
    replacements = {
        "expect_prev_switch=${ONEIOS_TEST_PREVIOUS_SWITCH:-72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990}":
            "expect_prev_switch=${ONEIOS_TEST_PREVIOUS_SWITCH:-" + base_switch_sha + "}",
        "expect_owner_new=${ONEIOS_TEST_CANDIDATE_OWNER_HASH:-" + BASE_OWNER + "}":
            "expect_owner_new=${ONEIOS_TEST_CANDIDATE_OWNER_HASH:-" + owner + "}",
        "expect_dex_old=${ONEIOS_TEST_CONTROL_DEX:-" + "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479" + "}":
            "expect_dex_old=${ONEIOS_TEST_CONTROL_DEX:-" + DEX + "}",
        "expect_lib_old=${ONEIOS_TEST_CONTROL_LIB:-" + "c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51" + "}":
            "expect_lib_old=${ONEIOS_TEST_CONTROL_LIB:-" + LIB + "}",
        "expect_dex_new=${ONEIOS_TEST_CANDIDATE_DEX_HASH:-" + DEX + "}":
            "expect_dex_new=${ONEIOS_TEST_CANDIDATE_DEX_HASH:-" + DEX + "}",
        "expect_lib_new=${ONEIOS_TEST_CANDIDATE_LIB_HASH:-" + LIB + "}":
            "expect_lib_new=${ONEIOS_TEST_CANDIDATE_LIB_HASH:-" + LIB + "}",
        "grep -aq 'STOCK_CPU_POLICY=interactive-v1' \"$incoming/native/oneios-stock-session\"":
            "grep -aq 'STOCK_CPU_POLICY=interactive-v2' \"$incoming/native/oneios-stock-session\"",
        "echo \"CPU_POLICY=interactive-v1\"":
            "echo \"CPU_POLICY=interactive-v2\"",
        "AHB_CANDIDATE=PREPARED_DISPLAY_PARENT_HANDLE":
            "AHB2_CANDIDATE=PREPARED_AHB_INTERACTIVE_V2",
        "AHB_SWITCH_SHA256": "AHB2_SWITCH_SHA256",
        "AHB_RETURN_SHA256": "AHB2_RETURN_SHA256",
        "AHB_OWNER_SHA256": "AHB2_OWNER_SHA256",
        "AHB_XNUHOST_SHA256": "AHB2_XNUHOST_SHA256",
        "AHB_DISPLAY_SHA256": "AHB2_DISPLAY_SHA256",
        "AHB_LIB_SHA256": "AHB2_LIB_SHA256",
        "AHB_PREFLIGHT=PASS": "AHB2_PREFLIGHT=PASS",
    }
    for old, new in replacements.items():
        if old not in s:
            raise SystemExit(f"prepare anchor missing: {old[:60]}")
        s = s.replace(old, new)
    p.write_text(s)

    p = out / "oneios_switch.sh"
    s = p.read_text()
    if s.count(BASE_OWNER) < 2:
        raise SystemExit("switch owner pin/receipt count changed")
    s = s.replace(BASE_OWNER, owner)
    s = s.replace("PERF_CANDIDATE_CPU=interactive-v1", "PERF_CANDIDATE_CPU=interactive-v2")
    s = patch_switch(s)
    repo_revision = subprocess.check_output(
        ["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip()
    oneos_revision = subprocess.check_output(
        ["git", "-C", str(ROOT / "app"), "rev-parse", "HEAD"], text=True).strip()
    s = re.sub(r"PERF_CANDIDATE_ONEIOS=[0-9a-f]+",
               f"PERF_CANDIDATE_ONEIOS={repo_revision}", s, count=1)
    s = re.sub(r"PERF_CANDIDATE_ONEOS=[0-9a-f]+",
               f"PERF_CANDIDATE_ONEOS={oneos_revision}", s, count=1)
    if s.count("ONEIOS_STOCK_CPU_POLICY=interactive-v1") != 1:
        raise SystemExit("switch v1 selector count changed")
    s = s.replace("ONEIOS_STOCK_CPU_POLICY=interactive-v1", "ONEIOS_STOCK_CPU_POLICY=interactive-v2")
    if "liboneios-display.so" in s and LIB not in s:
        raise SystemExit("qualified library pin missing")
    p.write_text(s)

    (out / "previous-switch.sha256").write_text(f"{base_switch_sha}  oneios_switch.sh\n")
    prev = ''
    for h, n in ((BASE_XNU, "xnuhost"), (BASE_OWNER, "oneios-stock-session"),
                 (DISPLAY, "oneios-display"), (DEX, "oneios-display.dex"),
                 (LIB, "liboneios-display.so"), (THERMAL, "thermalctl")):
        prev += f"{h}  {n}\n"
    (out / "previous-native.sha256").write_text(prev)
    native = ''
    for h, n in ((BASE_XNU, "xnuhost"), (owner, "oneios-stock-session"),
                 (DISPLAY, "oneios-display"), (DEX, "oneios-display.dex"),
                 (LIB, "liboneios-display.so"), (THERMAL, "thermalctl")):
        native += f"{h}  {n}\n"
    (out / "native.sha256").write_text(native)
    (out / "candidate-native.sha256").write_text(native)
    (out / "expected-scripts.sha256").write_text(
        f"{sha(out / 'oneios_switch.sh')}  oneios_switch.sh\n"
        f"{sha(out / 'oneios_return.sh')}  oneios_return.sh\n")

    admission = json.loads((out / "admission.json").read_text())
    admission["variant"] = "AHB2"
    admission["status"] = "AHB_INTERACTIVE_V2_CANDIDATE_NOT_INSTALLED"
    admission["base_switch_sha256"] = base_switch_sha
    admission["corrected_switch_sha256"] = sha(out / "oneios_switch.sh")
    admission["candidate_owner_sha256"] = owner
    admission["native"]["oneios-stock-session"] = owner
    admission["native"]["oneios-display"] = DISPLAY
    admission["native"]["oneios-display.dex"] = DEX
    admission["native"]["liboneios-display.so"] = LIB
    admission["native_changed"] = ["oneios-stock-session"]
    admission["overlay"] = admission.get("overlay", []) + ["interactive_v2"]
    admission["policy"]["cpu"] = "interactive-v2"
    admission["policy"]["cpu_initial_budget"] = 50
    admission["policy"]["cpu_predictive_floor"] = 50
    (out / "admission.json").write_text(json.dumps(admission, indent=2, sort_keys=True) + "\n")

    files = sorted(p for p in out.rglob("*") if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
    (out / "payload.sha256").write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    files = sorted(p for p in out.rglob("*") if p.is_file() and p.name != "review.sha256")
    (out / "review.sha256").write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    print(f"AHB2_OUTPUT={out}")
    print(f"AHB2_SWITCH_SHA256={sha(out / 'oneios_switch.sh')}")
    print(f"AHB2_OWNER_SHA256={owner}")
    print(f"AHB2_PAYLOAD_SHA256={sha(out / 'payload.sha256')}")
    print(f"AHB2_REVIEW_SHA256={sha(out / 'review.sha256')}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

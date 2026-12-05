#!/usr/bin/env python3
"""Build an owner-only interactive-v2 candidate over the EFF payload."""
import argparse
import hashlib
import json
import os
import shutil
from pathlib import Path

ROOT = Path(os.environ["ONEIOS_REPO"]) if "ONEIOS_REPO" in os.environ else Path(__file__).resolve().parents[2]
EFF = ROOT / "out/release/sm8850-stable60-cpu-eff-20261207/EFF"
OLD_OWNER = "76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35"
OLD_SWITCH = "72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990"


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--eff", type=Path, default=EFF)
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--owner", type=Path,
                    default=ROOT / "runtime/xnuhost/build/android/oneios-stock-session")
    args = ap.parse_args()
    if args.output.exists():
        raise SystemExit(f"output exists: {args.output}")
    if sha(args.eff / "oneios_switch.sh") != OLD_SWITCH:
        raise SystemExit("base is not the reviewed EFF switch")
    owner = sha(args.owner)
    if owner == OLD_OWNER:
        raise SystemExit("owner is unchanged")
    data = args.owner.read_bytes()
    if b"STOCK_CPU_POLICY=interactive-v2" not in data or b"SM8850_STOCK_OWNER_ABI=1" not in data:
        raise SystemExit("owner does not carry the v2/owner markers")
    shutil.copytree(args.eff, args.output)
    out = args.output
    shutil.copyfile(args.owner, out / "native/oneios-stock-session")
    (out / "native/oneios-stock-session").chmod(0o700)

    p = out / "prepare.sh"
    s = p.read_text()
    s = s.replace("e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973", "72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990")
    s = s.replace("expect_owner_new=${ONEIOS_TEST_CANDIDATE_OWNER_HASH:-" + OLD_OWNER + "}",
                  "expect_owner_new=${ONEIOS_TEST_CANDIDATE_OWNER_HASH:-" + owner + "}", 1)
    s = s.replace("grep -aq 'STOCK_CPU_POLICY=interactive-v1' \"$incoming/native/oneios-stock-session\"",
                  "grep -aq 'STOCK_CPU_POLICY=interactive-v2' \"$incoming/native/oneios-stock-session\"", 1)
    s = s.replace("echo \"CPU_POLICY=interactive-v1\"", "echo \"CPU_POLICY=interactive-v2\"", 1)
    s = s.replace("EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST", "THV_CANDIDATE=PREPARED_GRADUATED_MEASURED")
    s = s.replace("EFF_", "THV_").replace("THV_PREFLIGHT", "THV_PREFLIGHT")
    s = s.replace("THV_PREFLIGHT=PASS", "THV_PREFLIGHT=PASS")
    s = s.replace("THV_PREFLIGHT=PASS", "THV_PREFLIGHT=PASS")
    s = s.replace("THV_SWITCH_SHA256", "THV_SWITCH_SHA256")
    p.write_text(s)

    p = out / "bootstrap.sh"
    s = p.read_text()
    s = s.replace("while read -r hash path; do",
                  "cp -p \"$src/payload.sha256\" \"$tmp/payload.sha256\"\nwhile read -r hash path; do", 1)
    p.write_text(s)

    p = out / "oneios_switch.sh"
    s = p.read_text()
    if s.count(OLD_OWNER) < 2:
        raise SystemExit("switch owner pin/receipt count changed")
    s = s.replace(OLD_OWNER, owner)
    if s.count("ONEIOS_STOCK_CPU_POLICY=interactive-v1") != 1:
        raise SystemExit("switch v1 selector count changed")
    s = s.replace("ONEIOS_STOCK_CPU_POLICY=interactive-v1", "ONEIOS_STOCK_CPU_POLICY=interactive-v2")
    p.write_text(s)

    (out / "previous-switch.sha256").write_text(f"{OLD_SWITCH}  oneios_switch.sh\n")
    prev = ''
    for h, n in ((OLD_OWNER, "oneios-stock-session"),):
        prev += f"{h}  {n}\n"
    # Keep the full EFF previous-native set, only changing the owner line.
    old_prev = (out / "previous-native.sha256").read_text()
    lines = []
    for line in old_prev.splitlines():
        if line.endswith(" oneios-stock-session"):
            lines.append(f"{OLD_OWNER}  oneios-stock-session")
        else:
            lines.append(line)
    (out / "previous-native.sha256").write_text("\n".join(lines) + "\n")
    old_native = (out / "native.sha256").read_text()
    lines = []
    for line in old_native.splitlines():
        if line.endswith(" oneios-stock-session"):
            lines.append(f"{owner}  oneios-stock-session")
        else:
            lines.append(line)
    native = "\n".join(lines) + "\n"
    (out / "native.sha256").write_text(native)
    (out / "candidate-native.sha256").write_text(native)
    (out / "expected-scripts.sha256").write_text(
        f"{sha(out / 'oneios_switch.sh')}  oneios_switch.sh\n"
        f"{sha(out / 'oneios_return.sh')}  oneios_return.sh\n")

    admission = json.loads((out / "admission.json").read_text())
    admission["variant"] = "THV"
    admission["status"] = "GRADUATED_MEASURED_THERMAL_CANDIDATE_NOT_INSTALLED"
    admission["base_switch_sha256"] = OLD_SWITCH
    admission["corrected_switch_sha256"] = sha(out / "oneios_switch.sh")
    admission["candidate_owner_sha256"] = owner
    admission["native"]["oneios-stock-session"] = owner
    admission["native_changed"] = ["oneios-stock-session"]
    admission["overlay"] = admission.get("overlay", []) + ["graduated_measured_v2"]
    admission["policy"]["cpu"] = "interactive-v2"
    admission["policy"]["cpu_initial_budget"] = 50
    admission["policy"]["cpu_predictive_floor"] = 50
    (out / "admission.json").write_text(json.dumps(admission, indent=2, sort_keys=True) + "\n")

    files = sorted(p for p in out.rglob("*") if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
    (out / "payload.sha256").write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    files = sorted(p for p in out.rglob("*") if p.is_file() and p.name != "review.sha256")
    (out / "review.sha256").write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    print(f"THV_OUTPUT={out}")
    print(f"THV_SWITCH_SHA256={sha(out / 'oneios_switch.sh')}")
    print(f"THV_OWNER_SHA256={owner}")
    print(f"THV_PAYLOAD_SHA256={sha(out / 'payload.sha256')}")
    print(f"THV_REVIEW_SHA256={sha(out / 'review.sha256')}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

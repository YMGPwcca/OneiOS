#!/usr/bin/env python3
"""Assemble the bounded display-only AHB diagnostic bundle."""
import argparse
import hashlib
import os
import shutil
from pathlib import Path

ROOT = Path(os.environ["ONEIOS_REPO"]) if "ONEIOS_REPO" in os.environ else Path(__file__).resolve().parents[2]
BUILD = ROOT / "runtime/display/build/android"


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--launcher", type=Path, default=BUILD / "oneios-display")
    ap.add_argument("--lib", type=Path, default=BUILD / "liboneios-display.so")
    ap.add_argument("--dex", type=Path, default=BUILD / "oneios-display.dex")
    ap.add_argument("--displayctl", type=Path, default=BUILD / "displayctl")
    ap.add_argument("--bootstrap", type=Path, required=True)
    args = ap.parse_args()
    if args.output.exists():
        raise SystemExit(f"output exists: {args.output}")
    args.output.mkdir(parents=True)
    for src, name, mode in ((args.launcher, "oneios-display", 0o700),
                            (args.lib, "liboneios-display.so", 0o600),
                            (args.dex, "oneios-display.dex", 0o600),
                            (args.displayctl, "displayctl", 0o700),
                            (args.bootstrap, "bootstrap.sh", 0o700)):
        if not src.is_file():
            raise SystemExit(f"missing {src}")
        dst = args.output / name
        shutil.copyfile(src, dst)
        dst.chmod(mode)
    files = sorted(p for p in args.output.rglob("*") if p.is_file() and p.name != "payload.sha256")
    (args.output / "payload.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(args.output)}\n" for p in files))
    print(f"DIAG_OUTPUT={args.output}")
    print(f"DIAG_PAYLOAD_SHA256={sha(args.output / 'payload.sha256')}")
    for name in ("oneios-display", "liboneios-display.so", "oneios-display.dex", "displayctl", "bootstrap.sh"):
        print(f"DIAG_{name.replace('.', '_').upper()}_SHA256={sha(args.output / name)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

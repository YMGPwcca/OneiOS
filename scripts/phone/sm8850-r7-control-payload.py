#!/usr/bin/env python3
"""Build the control-A manifest-refresh payload. No device access."""
import argparse, hashlib, shutil
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
def sha(p): return hashlib.sha256(Path(p).read_bytes()).hexdigest()
ap=argparse.ArgumentParser(); ap.add_argument("--output", type=Path, required=True); a=ap.parse_args()
a.output.mkdir(parents=True, exist_ok=False)
for src,dst in (("scripts/phone/sm8850-r7-control-refresh.sh","prepare.sh"),
                ("scripts/phone/framework-stage.sh","stage.sh"),
                ("scripts/phone/sm8850-r6-candidate-bootstrap.sh","bootstrap.sh")):
    shutil.copyfile(ROOT/src,a.output/dst)
files=sorted(p for p in a.output.iterdir() if p.name!="payload.sha256")
(a.output/"payload.sha256").write_text("".join(f"{sha(p)}  {p.name}\n" for p in files))
print("CONTROL_PAYLOAD="+str(a.output))

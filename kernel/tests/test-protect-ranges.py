#!/usr/bin/env python3
"""Test exact sparse pmap range helper from the patch, no XNU build required."""
from pathlib import Path
import os
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
patch = (ROOT / "kernel/patches/oneios-hosted/0080-shared-region-protect.patch").read_text()
section = patch.split("+++ b/osfmk/arm64/hosted/hosted_protect_ranges.h\n", 1)[1]
header = "\n".join(x[1:] for x in section.splitlines() if x.startswith("+")) + "\n"
with tempfile.TemporaryDirectory(prefix="oneios-protect-runs-") as tmp:
    p = Path(tmp)
    (p / "hosted_protect_ranges.h").write_text(header)
    subprocess.run(shlex.split(os.environ.get("CC", "cc")) +
                   ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-I", str(p),
                    str(ROOT / "kernel/tests/protect-ranges.c"), "-o", str(p / "test")], check=True)
    subprocess.run([str(p / "test")], check=True)

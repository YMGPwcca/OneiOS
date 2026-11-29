#!/usr/bin/env python3
"""Compile the actual 0087 run bounds and permission/PA predicate."""
import os
from pathlib import Path
import shlex
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
patch = root / "kernel/patches/oneios-hosted/0087-cold-contiguous-fill.patch"
body = patch.read_text().split("+++ b/osfmk/arm64/hosted/hosted_cold_run.h\n", 1)[1]
header = "\n".join(line[1:] for line in body.splitlines() if line.startswith("+")) + "\n"
with tempfile.TemporaryDirectory(prefix="oneios-cold-run-") as name:
    d = Path(name)
    (d / "hosted_cold_run.h").write_text(header)
    subprocess.run(shlex.split(os.environ.get("CC", "cc")) +
                   ["-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-I", name,
                    str(root / "kernel/tests/cold-run.c"), "-o", str(d / "test")], check=True)
    subprocess.run([str(d / "test")], check=True)

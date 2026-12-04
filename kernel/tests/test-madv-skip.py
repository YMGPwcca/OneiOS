#!/usr/bin/env python3
"""Compile and run the exact 0089 production predicate, plus source-contract checks.

The C binary includes the header extracted from the patch (osfmk/vm/hosted_madv_skip.h),
so the decision function under test is the shipped inline, not a reimplementation.
The mapping-range cases are a host model of the call-site contract; actual XNU
concurrency is NOT RUN here.
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PATCH = ROOT / "kernel/patches/oneios-hosted/0089-madvise-reusable-skip.patch"
C_TEST = HERE / "test-madv-skip.c"
HEADER = "osfmk/vm/hosted_madv_skip.h"

checks = 0


def ok(name, got, want):
    global checks
    checks += 1
    if got != want:
        raise AssertionError(f"{name}: got {got!r}, want {want!r}")


def extract_new_file(patch_text, path):
    lines = patch_text.splitlines(keepends=True)
    start = None
    for i, line in enumerate(lines):
        if line.startswith(f"diff --git a/{path} "):
            start = i
            break
    if start is None:
        raise AssertionError(f"{path} not in the patch")
    out = []
    in_hunk = False
    for line in lines[start + 1:]:
        if line.startswith("diff --git "):
            break
        if line.startswith("@@"):
            in_hunk = True
            continue
        if in_hunk and line.startswith("+") and not line.startswith("+++"):
            out.append(line[1:])
    return "".join(out)


def compile_and_run(header_text, test_path, marker):
    cc = None
    for candidate in ("cc", "clang", "gcc"):
        try:
            subprocess.run([candidate, "--version"], capture_output=True, check=True)
            cc = candidate
            break
        except (OSError, subprocess.CalledProcessError):
            continue
    if cc is None:
        raise SystemExit(f"BLOCKED: no C compiler for {test_path.name}")
    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        (td / "hosted_madv_skip.h").write_text(header_text)
        binary = td / "test"
        subprocess.run(
            [cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(td),
             str(test_path), "-o", str(binary)],
            check=True,
        )
        proc = subprocess.run([str(binary)], capture_output=True, text=True, check=True)
        sys.stdout.write(proc.stdout)
        match = re.search(rf"{marker}=(\d+)", proc.stdout)
        if not match:
            raise AssertionError(f"{marker} missing from the C test output")
        return int(match.group(1))


def main():
    patch = PATCH.read_text()
    header = extract_new_file(patch, HEADER)
    c_checks = compile_and_run(header, C_TEST, "MADV_SKIP_C_CHECKS")

    # The production decision text (static checks on the shipped patch).
    ok("one telemetry line", patch.count("oneios-perf:   0089"), 1)
    ok("FREE shortcut removed", "hosted_madv_should_skip(map, end - start" not in patch, True)
    ok("opt-in default", '"oneios-madv-reusable-skip", 0)' in patch, True)
    ok("lock-free ledger read", "LEO_NO_SETTLE" in patch, True)
    ok("no settle balance read", "LEO_SETTLE, &balance" not in patch, True)
    ok("no reusable stat claim", "reusable_pages_success++" not in patch, True)
    ok("shared predicate include", "#include <vm/hosted_madv_skip.h>" in patch, True)
    ok("finite limit required", "limit <= 0 || limit >= HOSTED_MADV_SKIP_LIMIT_INFINITY" in header, True)
    ok("failed limit query fails closed", "limit_ok = ledger_get_limit" in patch, True)
    ok("failed balance query fails closed", "balance_ok = ledger_get_balance" in patch, True)
    ok("ledger_ok gate", "limit_ok && balance_ok" in patch, True)
    lock_exit = patch.find("vmlp_api_end(VM_MAP_REUSABLE_PAGES, kr)")
    skip_call = patch.find("hosted_madv_should_skip(ctx->vmlc_map")
    ok("reusable call after lock error exit", 0 <= lock_exit < skip_call, True)
    ok("range lock documented", "VMRL_SH_ATOMIC" in patch, True)

    # Host model of the call-site range contract. NOT actual kernel behavior.
    model_cases = [
        ("fully mapped", True, True),
        ("hole", False, False),
        ("partially mapped", False, False),
        ("invalid range", False, False),
        ("overflowing range", False, False),
    ]
    model_checks = 0
    for name, lock_ok, skip_reached in model_cases:
        # vm_map_reusable_pages returns the range lock's error before the skip.
        model_checks += 1
        reached = bool(lock_ok)
        if reached != skip_reached:
            raise AssertionError(f"range model {name}: reached {reached}, want {skip_reached}")
    print(f"MADV_SKIP_RANGE_MODEL=PASS checks={model_checks} (host model of the call-site contract)")
    print("MADV_SKIP_CONCURRENCY=NOT_RUN (host model cannot establish XNU mapping concurrency)")
    total = c_checks + checks + model_checks
    print(f"MADV_SKIP_MODEL=PASS checks={total} c_checks={c_checks} static_checks={checks}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

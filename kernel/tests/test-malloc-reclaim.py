#!/usr/bin/env python3
"""Compile and run the exact 0090 matcher, plus source-contract checks.

The C binary includes the header extracted from the patch
(bsd/kern/hosted_malloc_reclaim.h), so the matcher under test is the shipped
inline. Boot-argument parsing and exec argument-space accounting are checked
statically; their kernel behavior is NOT RUN here.
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
PATCH = ROOT / "kernel/patches/oneios-hosted/0090-malloc-deferred-reclaim.patch"
C_TEST = HERE / "test-malloc-reclaim.c"
HEADER = "bsd/kern/hosted_malloc_reclaim.h"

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


def compile_and_run(header_text):
    cc = None
    for candidate in ("cc", "clang", "gcc"):
        try:
            subprocess.run([candidate, "--version"], capture_output=True, check=True)
            cc = candidate
            break
        except (OSError, subprocess.CalledProcessError):
            continue
    if cc is None:
        raise SystemExit("BLOCKED: no C compiler for the matcher test")
    with tempfile.TemporaryDirectory() as td:
        td = Path(td)
        (td / "hosted_malloc_reclaim.h").write_text(header_text)
        binary = td / "test"
        subprocess.run(
            [cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-I", str(td),
             str(C_TEST), "-o", str(binary)],
            check=True,
        )
        proc = subprocess.run([str(binary)], capture_output=True, text=True, check=True)
        sys.stdout.write(proc.stdout)
        match = re.search(r"MALLOC_RECLAIM_C_CHECKS=(\d+)", proc.stdout)
        if not match:
            raise AssertionError("MALLOC_RECLAIM_C_CHECKS missing")
        return int(match.group(1))


def main():
    patch = PATCH.read_text()
    header = extract_new_file(patch, HEADER)
    c_checks = compile_and_run(header)

    ok("matcher header included", '#include "hosted_malloc_reclaim.h"' in patch, True)
    ok("boot-arg name", 'PE_parse_boot_argn("oneios-malloc-reclaim"' in patch, True)
    ok("boot-arg bounds", "char list[256];" in patch and "sizeof(list)" in patch, True)
    ok("absence is off", "list[0] == '\\0'" in patch, True)
    ok("exact basename matcher", "hosted_malloc_reclaim_name_match(list, path)" in patch, True)
    ok("existing variables preserved", "strncmp(s, env[i], key) == 0" in patch, True)
    ok("envv NULL and padding reserved",
       "((size_t)missing + 1) * (size_t)ptr_size + pad" in patch, True)
    ok("alignment padding computed", "free_strings % (size_t)ptr_size" in patch, True)
    ok("optional failure rolls back", "rollback:" in patch and "ip_envc = saved_envc;" in patch, True)
    ok("optional failure never fails exec", "return error == E2BIG ? 0 : error;" not in patch, True)
    ok("internal security documented", "MallocAllowInternalSecurity" in patch, True)
    ok("three variables", patch.count('"Malloc') >= 3, True)

    # Host model of the argument-space preflight (not kernel ip_argspace behavior).
    cases = [
        # argspace, strspace, missing, need_strings, ptr_size, expected
        ("fits", 4096, 4096, 3, 64, 64, True),
        ("strings too big", 4096, 40, 3, 64, 64, False),
        ("slots too big", 40, 4096, 3, 64, 64, False),
        ("negative argspace", -1, 4096, 3, 64, 64, False),
        # Without the envv NULL slot the old preflight passed; it must not.
        ("exact without envv NULL", 256, 4096, 3, 64, 64, False),
        # 5 bytes of alignment padding after strings: 325 fits, 324 does not.
        ("with alignment padding", 325, 4091, 3, 64, 64, True),
        ("one byte short of padding", 324, 4091, 3, 64, 64, False),
        ("8-byte alignment fit", 99, 4093, 3, 64, 8, True),
        ("8-byte alignment short", 98, 4093, 3, 64, 8, False),
    ]
    model_checks = 0
    for name, argspace, strspace, missing, need, ptr, fits in cases:
        model_checks += 1
        reached = False
        if argspace >= 0 and strspace >= 0 and ptr > 0 and need <= strspace:
            free_strings = strspace - need
            pad = (ptr - (free_strings % ptr)) % ptr
            reached = need + (missing + 1) * ptr + pad <= argspace
        if reached != fits:
            raise AssertionError(f"argspace model {name}: {reached}, want {fits}")
    print(f"MALLOC_RECLAIM_ARGSPACE_MODEL=PASS checks={model_checks} (host model)")
    print("MALLOC_RECLAIM_BOOT_ARG=NOT_RUN (PE_parse_boot_argn truncation is kernel behavior)")
    total = c_checks + checks + model_checks
    print(f"MALLOC_RECLAIM_MODEL=PASS checks={total} c_checks={c_checks} static_checks={checks}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

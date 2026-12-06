#!/usr/bin/env python3
"""Build the reviewed AHB-parent correction over the installed EFF payload.

The EFF payload is copied byte-for-byte except for the three display files,
the display dex pin, the AHB-only staging selection, the AHB lifecycle
diagnostics already compiled into the new library, and the manifests.
No thermal policy, xnuhost, owner, kernel, addon, trustcache or guest image
bytes are changed.
"""
import argparse
import hashlib
import json
import os
import shutil
import subprocess
from pathlib import Path

ROOT = Path(os.environ["ONEIOS_REPO"]) if "ONEIOS_REPO" in os.environ else Path(__file__).resolve().parents[2]
EFF = ROOT / "out/release/sm8850-stable60-cpu-eff-20261207/EFF"
BUILD = ROOT / "runtime/display/build/android"
OLD_SWITCH = "72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990"
OLD_DEX = "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479"
OLD_DEX_EDGE = "44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced"
OLD_LIB = "c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51"
OLD_LAUNCHER = "a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6"
OLD_OWNER = "76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35"
OLD_XNU = "3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960"
OLD_THERMAL = "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f"


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_manifest(path: Path, *, include_payload: bool = False, include_review: bool = False):
    files = sorted(p for p in path.rglob("*") if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
    if include_payload and path.joinpath("payload.sha256").is_file():
        files.append(path / "payload.sha256")
    path.joinpath("review.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(path)}\n" for p in files))
    files = sorted(p for p in path.rglob("*") if p.is_file() and p.name != "payload.sha256")
    if include_review and path.joinpath("review.sha256").is_file():
        files.append(path / "review.sha256")
    path.joinpath("payload.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(path)}\n" for p in files))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--eff", type=Path, default=EFF)
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--display-launcher", type=Path, default=BUILD / "oneios-display")
    ap.add_argument("--display-lib", type=Path, default=BUILD / "liboneios-display.so")
    ap.add_argument("--display-dex", type=Path, default=BUILD / "oneios-display.dex")
    args = ap.parse_args()
    if args.output.exists():
        raise SystemExit(f"output exists: {args.output}")
    if not args.eff.is_dir():
        raise SystemExit(f"EFF directory missing: {args.eff}")
    if sha(args.eff / "oneios_switch.sh") != OLD_SWITCH:
        raise SystemExit("EFF base switch is not the reviewed 72a02122 switch")
    if not (args.eff / "native/oneios-display.dex").exists():
        # The EFF payload deliberately preserved the installed dex outside its
        # native directory. It is still required for the previous-state check.
        pass
    for p in (args.display_launcher, args.display_lib, args.display_dex):
        if not p.is_file():
            raise SystemExit(f"missing display artifact: {p}")
    launcher, lib, dex = sha(args.display_launcher), sha(args.display_lib), sha(args.display_dex)
    if launcher != OLD_LAUNCHER:
        raise SystemExit("display launcher changed; this correction expects the reviewed a237 launcher")
    if lib == OLD_LIB:
        raise SystemExit("display library is unchanged; no AHB correction")
    shutil.copytree(args.eff, args.output)
    out = args.output
    (out / "native").mkdir(exist_ok=True)
    shutil.copyfile(args.display_dex, out / "native/oneios-display.dex")
    (out / "native/oneios-display.dex").chmod(0o700)
    shutil.copyfile(args.display_lib, out / "native/liboneios-display.so")
    (out / "native/liboneios-display.so").chmod(0o700)
    shutil.copyfile(args.display_launcher, out / "native/oneios-display")
    (out / "native/oneios-display").chmod(0o700)

    # The EFF prepare preserves the old dex. The AHB update must accept and
    # install the new dex while verifying the old EFF dex as previous state.
    p = out / "prepare.sh"
    s = p.read_text()
    s = s.replace("e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973", "72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990")
    # Production defaults are the actual installed EFF state, not the older
    # corrected-A base. Keep these explicit even though tests can override.
    replacements = (
        ("expect_xnuhost_old=${ONEIOS_TEST_CONTROL_XNUHOST:-aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1}",
         "expect_xnuhost_old=${ONEIOS_TEST_CONTROL_XNUHOST:-3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960}"),
        ("expect_owner_old=${ONEIOS_TEST_CONTROL_OWNER:-7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de}",
         "expect_owner_old=${ONEIOS_TEST_CONTROL_OWNER:-76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35}"),
        ("expect_display_old=${ONEIOS_TEST_CONTROL_DISPLAY:-b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c}",
         "expect_display_old=${ONEIOS_TEST_CONTROL_DISPLAY:-a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6}"),
        ("expect_lib_old=${ONEIOS_TEST_CONTROL_LIB:-62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6}",
         "expect_lib_old=${ONEIOS_TEST_CONTROL_LIB:-c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51}"),
        ("expect_lib_new=${ONEIOS_TEST_CANDIDATE_LIB_HASH:-c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51}",
         "expect_lib_new=${ONEIOS_TEST_CANDIDATE_LIB_HASH:-cf074c0fdcd76d7b592e09a66f2bfcf306c90af4b359e4fdc4083ba86ef94578}"),
    )
    for old, new in replacements:
        if old not in s:
            raise SystemExit(f"prepare default anchor missing: {old[:40]}")
        s = s.replace(old, new, 1)
    old_def = "expect_dex=${ONEIOS_TEST_CONTROL_DEX:-" + OLD_DEX + "}"
    if old_def not in s:
        raise SystemExit("prepare dex definition anchor missing")
    s = s.replace(old_def, "expect_dex_old=${ONEIOS_TEST_CONTROL_DEX:-" + OLD_DEX + "}\n"
                  "expect_dex_new=${ONEIOS_TEST_CANDIDATE_DEX_HASH:-" + dex + "}", 1)
    s = s.replace("for f in native/xnuhost native/oneios-stock-session native/oneios-display native/liboneios-display.so; do",
                  "for f in native/xnuhost native/oneios-stock-session native/oneios-display native/oneios-display.dex native/liboneios-display.so; do", 1)
    old_prev = '    "$expect_dex:oneios-display.dex" \\'
    if old_prev not in s:
        raise SystemExit("previous dex entry missing")
    s = s.replace(old_prev, '    "$expect_dex_old:oneios-display.dex" \\', 1)
    if s.count('"$expect_dex:oneios-display.dex"') != 2:
        raise SystemExit("native/final dex entry count changed")
    s = s.replace('"$expect_dex:oneios-display.dex"', '"$expect_dex_new:oneios-display.dex"')
    s = s.replace("[ \"$(sha256sum \"$stage/runtime/bin/oneios-display.dex\" | cut -d' ' -f1)\" = \"$expect_dex\" ]",
                  "[ \"$(sha256sum \"$stage/runtime/bin/oneios-display.dex\" | cut -d' ' -f1)\" = \"$expect_dex_new\" ]")
    s = s.replace("EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST", "AHB_CANDIDATE=PREPARED_DISPLAY_PARENT_HANDLE")
    s = s.replace("EFF_SWITCH_SHA256", "AHB_SWITCH_SHA256").replace("EFF_RETURN_SHA256", "AHB_RETURN_SHA256")
    s = s.replace("EFF_OWNER_SHA256", "AHB_OWNER_SHA256").replace("EFF_XNUHOST_SHA256", "AHB_XNUHOST_SHA256")
    s = s.replace("EFF_DISPLAY_SHA256", "AHB_DISPLAY_SHA256").replace("EFF_LIB_SHA256", "AHB_LIB_SHA256")
    s = s.replace("EFF_PREFLIGHT=PASS", "AHB_PREFLIGHT=PASS")
    # Keep the previous-state block on the old dex even if a textual
    # replacement above touched it. The native block and final readback must
    # use the new dex.
    marker = 'true > "$incoming/previous-native.sha256"'
    idx = s.index(marker)
    end = s.index('done', idx)
    block = s[idx:end]
    block = block.replace('    "$expect_dex_new:oneios-display.dex" \\',
                          '    "$expect_dex_old:oneios-display.dex" \\', 1)
    s = s[:idx] + block + s[end:]
    if "$expect_dex:" in s:
        raise SystemExit("unconverted dex selector remains")
    p.write_text(s)

    p = out / "stage.sh"
    s = p.read_text()
    old = "                oneios-display|liboneios-display.so)\n"
    if old not in s:
        raise SystemExit("stage display source anchor missing")
    s = s.replace(old, "                oneios-display|liboneios-display.so|oneios-display.dex)\n", 1)
    p.write_text(s)

    p = out / "bootstrap.sh"
    s = p.read_text()
    s = s.replace('test -f "$src/payload.sha256"\n',
                  'expected=${1:?expected payload.sha256 hash}\n'
                  'test -f "$src/payload.sha256"\n'
                  'test "$(sha256sum "$src/payload.sha256" | cut -d\' \' -f1)" = "$expected"\n', 1)
    s = s.replace("while read -r hash path; do",
                  "cp -p \"$src/payload.sha256\" \"$tmp/payload.sha256\"\nwhile read -r hash path; do", 1)
    s = s.replace('mkdir -p "$tmp/${path%/*}" 2>/dev/null || true',
                  'd=$(dirname "$path")\n    [ "$d" = . ] || mkdir -p "$tmp/$d" 2>/dev/null || true')
    old = "native/xnuhost native/oneios-stock-session native/oneios-display native/liboneios-display.so; do"
    if old not in s:
        raise SystemExit("bootstrap chmod anchor missing")
    s = s.replace(old, "native/xnuhost native/oneios-stock-session native/oneios-display native/liboneios-display.so native/oneios-display.dex; do", 1)
    p.write_text(s)

    p = out / "oneios_switch.sh"
    s = p.read_text()
    for old_hash in (OLD_DEX, OLD_DEX_EDGE):
        if old_hash not in s:
            raise SystemExit(f"switch dex pin missing: {old_hash}")
        s = s.replace(old_hash, dex)
    if OLD_LIB not in s:
        raise SystemExit("switch library pin missing")
    s = s.replace(OLD_LIB, lib)
    old_receipt = ("PERF_CANDIDATE_ONEIOS=07c9b94932908d254e680149a3fb7f9d85b5e76c; "
                   "PERF_CANDIDATE_ONEOS=8f94b9ad893a6ee9953130f30f118f56daa8bc29; "
                   "PERF_CANDIDATE_XNUHOST=3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960; "
                   "PERF_CANDIDATE_OWNER=76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35")
    if old_receipt not in s:
        raise SystemExit("switch candidate receipt anchor missing")
    repo_revision = subprocess.check_output(
        ["git", "-C", str(ROOT), "rev-parse", "HEAD"], text=True).strip()
    oneos_revision = subprocess.check_output(
        ["git", "-C", str(ROOT / "app"), "rev-parse", "HEAD"], text=True).strip()
    xnu = sha(out / "native/xnuhost")
    owner = sha(out / "native/oneios-stock-session")
    receipt = (f"PERF_CANDIDATE_ONEIOS={repo_revision}; "
               f"PERF_CANDIDATE_ONEOS={oneos_revision}; "
               f"PERF_CANDIDATE_XNUHOST={xnu}; "
               f"PERF_CANDIDATE_OWNER={owner}; "
               "PERF_CANDIDATE_CPU=interactive-v1; "
               f"PERF_CANDIDATE_DISPLAY_LIB={lib}")
    s = s.replace(old_receipt, receipt, 1)
    p.write_text(s)

    # Previous state is the exact installed EFF switch and native set. The new
    # payload is the only thing that changes.
    (out / "previous-switch.sha256").write_text(f"{OLD_SWITCH}  oneios_switch.sh\n")
    prev = ''
    for h, n in ((OLD_XNU, "xnuhost"), (OLD_OWNER, "oneios-stock-session"),
                 (OLD_LAUNCHER, "oneios-display"), (OLD_DEX, "oneios-display.dex"),
                 (OLD_LIB, "liboneios-display.so"), (OLD_THERMAL, "thermalctl")):
        prev += f"{h}  {n}\n"
    (out / "previous-native.sha256").write_text(prev)
    native = ''
    for h, n in ((OLD_XNU, "xnuhost"), (OLD_OWNER, "oneios-stock-session"),
                 (launcher, "oneios-display"), (dex, "oneios-display.dex"),
                 (lib, "liboneios-display.so"), (OLD_THERMAL, "thermalctl")):
        native += f"{h}  {n}\n"
    (out / "native.sha256").write_text(native)
    (out / "candidate-native.sha256").write_text(native)
    (out / "expected-scripts.sha256").write_text(
        f"{sha(out / 'oneios_switch.sh')}  oneios_switch.sh\n"
        f"{sha(out / 'oneios_return.sh')}  oneios_return.sh\n")

    admission = json.loads((out / "admission.json").read_text())
    admission["variant"] = "AHB"
    admission["status"] = "AHB_PARENT_HANDLE_CANDIDATE_NOT_INSTALLED"
    admission["base_switch_sha256"] = OLD_SWITCH
    admission["corrected_switch_sha256"] = sha(out / "oneios_switch.sh")
    admission["candidate_display_dex_sha256"] = dex
    admission["native"]["oneios-display"] = launcher
    admission["native"]["oneios-display.dex"] = dex
    admission["native"]["liboneios-display.so"] = lib
    admission["native_changed"] = ["oneios-display", "oneios-display.dex", "liboneios-display.so"]
    admission["overlay"] = admission.get("overlay", []) + ["ahb_surface_parent_handle"]
    (out / "admission.json").write_text(json.dumps(admission, indent=2, sort_keys=True) + "\n")

    # Build payload and review manifests with the same path-relative format as
    # the established builder: payload excludes both manifests; review includes
    # payload and every other file.
    files = sorted(p for p in out.rglob("*") if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
    (out / "payload.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    files = sorted(p for p in out.rglob("*") if p.is_file() and p.name != "review.sha256")
    (out / "review.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    print(f"AHB_OUTPUT={out}")
    print(f"AHB_SWITCH_SHA256={sha(out / 'oneios_switch.sh')}")
    print(f"AHB_DEX_SHA256={dex}")
    print(f"AHB_LIB_SHA256={lib}")
    print(f"AHB_PAYLOAD_SHA256={sha(out / 'payload.sha256')}")
    print(f"AHB_REVIEW_SHA256={sha(out / 'review.sha256')}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

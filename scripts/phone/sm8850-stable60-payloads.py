#!/usr/bin/env python3
"""Build corrected A/B/C payloads from the reviewed physical variants.

A is the exported installed control with only the reviewed recovery/collector
overlay. B/C are the existing R6 mixed-native payloads with the same overlay.
Native pins, selector placement, kernel, GPU addon, trustcache, guest image
and thermal/CPU policy are not changed.
"""
from __future__ import annotations
import argparse
import hashlib
import importlib.util
import json
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONTROL = Path("/mnt/c/Users/Pwcca/Documents/oneios-physical-control")
APP = ROOT / "app/switcher/assets"
R6_SCRIPT = ROOT / "scripts/phone/sm8850-r6-candidate-receipt.py"
A_PREPARE = ROOT / "scripts/phone/sm8850-stable60-a-prepare.sh"
CPU_PREPARE = ROOT / "scripts/phone/sm8850-stable60-cpu-prepare.sh"
EFF_PREPARE = ROOT / "scripts/phone/sm8850-stable60-efficiency-prepare.sh"
DEFAULT_CANDIDATE_OWNER = ROOT / "runtime/xnuhost/build/android/oneios-stock-session"
DEFAULT_CANDIDATE_XNUHOST = ROOT / "runtime/xnuhost/build/android/xnuhost"
DEFAULT_CANDIDATE_DISPLAY = ROOT / "runtime/display/build/android/oneios-display"
DEFAULT_CANDIDATE_LIB = ROOT / "runtime/display/build/android/liboneios-display.so"
EFF_PREVIOUS_SWITCH_SHA = "e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973"
STAGE = ROOT / "scripts/phone/framework-stage.sh"
BOOTSTRAP = ROOT / "scripts/phone/sm8850-r6-candidate-bootstrap.sh"
A_SMOKE = ROOT / "scripts/phone/sm8850-stable60-a-smoke.sh"
A_COLLECT = ROOT / "scripts/phone/sm8850-stable60-a-collect.sh"
PACKAGE = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
PACKAGE_SHA = "d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04"
BASE_SWITCH_SHA = "d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644"
BASE_RETURN_SHA = "34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094"
CORRECTED_SWITCH_SHA = "ad671233714551261ab81ad402279f76cc66ca587677422a1c32cc11190b601e"
CORRECTED_RETURN_SHA = "b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22"
CONTROL_SIX = {
    "xnuhost": "aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1",
    "oneios-stock-session": "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de",
    "oneios-display": "b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c",
    "oneios-display.dex": "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479",
    "liboneios-display.so": "62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6",
    "thermalctl": "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f",
}
ORDER = ("xnuhost", "oneios-stock-session", "oneios-display", "oneios-display.dex",
         "liboneios-display.so", "thermalctl")


def sha(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def write_manifest(path: Path, names):
    path.write_text("".join(f"{sha(path.parent / n)}  {n}\n" for n in names))


def write_payload(path: Path):
    files = sorted(p for p in path.rglob("*") if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
    path.joinpath("payload.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(path).as_posix()}\n" for p in files))
    files = sorted(p for p in path.rglob("*") if p.is_file() and p.name != "review.sha256")
    path.joinpath("review.sha256").write_text(
        "".join(f"{sha(p)}  {p.relative_to(path).as_posix()}\n" for p in files))


def load_r6():
    spec = importlib.util.spec_from_file_location("r6_receipt", R6_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def verify_corrected_source():
    if sha(APP / "oneios_switch.sh") != CORRECTED_SWITCH_SHA:
        raise SystemExit("corrected switch hash changed")
    if sha(APP / "oneios_return.sh") != CORRECTED_RETURN_SHA:
        raise SystemExit("corrected return hash changed")
    if sha(CONTROL / "oneios_switch.sh") != BASE_SWITCH_SHA:
        raise SystemExit("exported control switch hash changed")
    if sha(CONTROL / "oneios_return.sh") != BASE_RETURN_SHA:
        raise SystemExit("exported control return hash changed")
    if not PACKAGE.is_file() or sha(PACKAGE) != PACKAGE_SHA:
        raise SystemExit("R6 package hash changed")


def apply_switch_overlay(base: str) -> str:
    """Apply only the reviewed corrections to an installed/R6 switch.

    The canonical tree also contains newer, unrelated admission and DEX pins.
    Extracting the correction blocks from it and splicing them into the exact
    reviewed base avoids importing any of those changes.
    """
    source = (APP / "oneios_switch.sh").read_text()
    header = "#   oneios_switch.sh --sf-present TOK GEN (internal) records bounded SurfaceFlinger latency rows\n"
    header_anchor = "#   oneios_switch.sh --usb-watch (internal) keeps adb on the USB gadget through the session\n"
    start = source.index("            # The deadline itself")
    end = source.index('        fi\n        publish_return_request "$why"', start)
    new_elapsed = source[start:end]
    old_elapsed = (
        "            mode=$(cat \"$CTL/framework.mode\" 2>/dev/null)\n"
        "            if [ \"$mode\" = run ]; then\n"
        "                guest_pid=$(cat \"$CTL/xnuhost.pid\" 2>/dev/null)\n"
        "                guest_ns=$(cat \"$CTL/mntns\" 2>/dev/null)\n"
        "                [ -n \"$guest_ns\" ] && [ \"$(readlink \"$P/$guest_pid/ns/mnt\" 2>/dev/null)\" = \"$guest_ns\" ] || mode=\n"
        "            fi\n"
        "            [ -z \"$mode\" ] || printf '%s\\n' \"$why\" > \"$CTL/framework.elapsed\"\n"
    )
    collector_start = source.index("# Session-scoped SurfaceFlinger presentation evidence.")
    collector_end = source.index("framework_pid_alive() {", collector_start)
    collector = source[collector_start:collector_end]
    dispatch_start = source.index("    --sf-present)")
    dispatch_end = source.index("    --framework-deadline)", dispatch_start)
    dispatch = source[dispatch_start:dispatch_end]
    spawn_start = source.index('if [ "$FRAMEWORK" = 1 ] && [ "$FW_MODE" = run ]; then\n    sf_token=')
    spawn_end = source.index('echo "=== [5/5]', spawn_start)
    spawn = source[spawn_start:spawn_end]
    # The deadline-bound stock-owner helper is part of the reviewed recovery
    # overlay. Extract the exact predicate and watcher branch from the
    # canonical source; never import unrelated canonical admission/DEX pins.
    helper_start = source.index("# The stock owner is a deadline-bounded helper.")
    helper_end = source.index("framework_stock_admitted() {", helper_start)
    helper = source[helper_start:helper_end]
    branch_start = source.index(
        '            if [ "$FRAMEWORK" = 1 ]; then\n'
        '                if ! { framework_recovery_ready')
    branch_end = source.index(
        '                framework_down || go "Android Framework restarted unexpectedly"',
        branch_start)
    new_branch = source[branch_start:branch_end]
    old_branch = (
        "            if [ \"$FRAMEWORK\" = 1 ]; then\n"
        "                framework_recovery_ready && framework_pid_alive \"$CTL/framework.stoploop\" ||\n"
        "                    go \"a framework recovery helper exited\"\n"
    )
    for name, snippet in (("header", header_anchor), ("elapsed", old_elapsed),
                          ("collector", "framework_pid_alive() {"),
                          ("dispatch", "    --framework-deadline)"),
                          ("spawn", 'echo "=== [5/5]'),
                          ("helper", "framework_stock_admitted() {"),
                          ("branch", old_branch)):
        if base.count(snippet) != 1:
            raise SystemExit(f"overlay base anchor count is not one: {name}")
    out = base.replace(header_anchor, header_anchor + header, 1)
    out = out.replace(old_elapsed, new_elapsed, 1)
    out = out.replace("framework_pid_alive() {", collector + "framework_pid_alive() {", 1)
    out = out.replace("    --framework-deadline)", dispatch + "    --framework-deadline)", 1)
    out = out.replace('echo "=== [5/5]', spawn + 'echo "=== [5/5]', 1)
    out = out.replace("framework_stock_admitted() {", helper + "framework_stock_admitted() {", 1)
    out = out.replace(old_branch, new_branch, 1)
    if out.count("--sf-present") != 3:
        raise SystemExit("overlay collector/dispatch/header count is not exactly three")
    if out.count("sf_present_collector()") != 1:
        raise SystemExit("overlay collector body changed")
    if out.count("stock_deadline_reached()") != 1:
        raise SystemExit("overlay deadline helper changed")
    return out


def apply_cpu_candidate(switch: str, owner_sha: str) -> str:
    """Select the one reviewed stock CPU candidate without touching pins.

    The exact literal environment assignment reaches only the setsid'd stock
    owner. The UI-profile initial demand is 50%; startup-only remains 10%.
    No global export, arbitrary environment forwarding or admission pin
    change is introduced.
    """
    budget_old = (
        "            FW_STOCK=1\n"
        "            FW_STOCK_BUDGET=10\n"
        '            echo "SM8850_STOCK_BOOT_TRIAL=180S; INITIAL_CPU_DEMAND_PCT=10'
    )
    budget_new = (
        "            FW_STOCK=1\n"
        "            FW_STOCK_BUDGET=50\n"
        '            echo "SM8850_STOCK_BOOT_TRIAL=180S; INITIAL_CPU_DEMAND_PCT=50'
    )
    if switch.count(budget_old) != 1:
        raise SystemExit("CPU candidate UI budget anchor is not unique")
    switch = switch.replace(budget_old, budget_new, 1)
    owner_old = '    "$BB" setsid "$SH" "$SELF" --stock-owner "$WD_GEN"'
    owner_new = '    ONEIOS_STOCK_CPU_POLICY=interactive-v1 "$BB" setsid "$SH" "$SELF" --stock-owner "$WD_GEN"'
    if switch.count(owner_old) != 1:
        raise SystemExit("CPU candidate owner launch anchor is not unique")
    switch = switch.replace(owner_old, owner_new, 1)
    old_owner_pin = "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de:oneios-stock-session"
    new_owner_pin = owner_sha + ":oneios-stock-session"
    if switch.count(old_owner_pin) != 1:
        raise SystemExit("CPU candidate owner admission pin is not unique")
    switch = switch.replace(old_owner_pin, new_owner_pin, 1)
    old_owner_receipt = "PERF_CANDIDATE_OWNER=7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de"
    new_owner_receipt = "PERF_CANDIDATE_OWNER=" + owner_sha
    if switch.count(old_owner_receipt) != 1:
        raise SystemExit("CPU candidate owner receipt is not unique")
    switch = switch.replace(old_owner_receipt, new_owner_receipt, 1)
    if switch.count("ONEIOS_STOCK_CPU_POLICY=") != 1:
        raise SystemExit("CPU candidate selector placement changed")
    if "export ONEIOS_STOCK_CPU_POLICY" in switch:
        raise SystemExit("CPU candidate must not export the selector")
    return switch


def apply_efficiency_candidate(switch: str, owner_sha: str, xnuhost_sha: str,
                               display_sha: str, lib_sha: str) -> str:
    """CPU policy plus the verified missing efficiency changes.

    The new xnuhost carries work-scoped uclamp. The display helper is launched
    with the write-only AHB path selected, and its reviewed launcher/library
    pins replace the older pair that does not implement that path. Nothing
    else in the GPU/display/guest stack changes.
    """
    switch = apply_cpu_candidate(switch, owner_sha)
    old_xnu = "aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1"
    if switch.count(old_xnu + ":xnuhost") != 1:
        raise SystemExit("efficiency xnuhost admission pin is not unique")
    switch = switch.replace(old_xnu + ":xnuhost", xnuhost_sha + ":xnuhost", 1)
    old_receipt = "PERF_CANDIDATE_XNUHOST=" + old_xnu
    if switch.count(old_receipt) != 1:
        raise SystemExit("efficiency xnuhost receipt is not unique")
    switch = switch.replace(old_receipt, "PERF_CANDIDATE_XNUHOST=" + xnuhost_sha, 1)
    old_display = "b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c:oneios-display"
    old_lib = "62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6:liboneios-display.so"
    if switch.count(old_display) != 1 or switch.count(old_lib) != 1:
        raise SystemExit("efficiency display admission pins are not unique")
    switch = switch.replace(old_display, display_sha + ":oneios-display", 1)
    switch = switch.replace(old_lib, lib_sha + ":liboneios-display.so", 1)
    stock_old = '        exec "$DH" "$@" >>"$CTL/display.log" 2>&1'
    stock_new = '        ONEIOS_DISPLAY_PRESENT=ahb exec "$DH" "$@" >>"$CTL/display.log" 2>&1'
    if switch.count(stock_old) != 1:
        raise SystemExit("stock display launch anchor is not unique")
    switch = switch.replace(stock_old, stock_new, 1)
    direct_old = '        "$BB" setsid "$DH" --socket "$SESSION/display.sock" --wait 30'
    direct_new = '        ONEIOS_DISPLAY_PRESENT=ahb "$BB" setsid "$DH" --socket "$SESSION/display.sock" --wait 30'
    if switch.count(direct_old) != 1:
        raise SystemExit("direct display launch anchor is not unique")
    switch = switch.replace(direct_old, direct_new, 1)
    if switch.count("ONEIOS_DISPLAY_PRESENT=ahb") != 2:
        raise SystemExit("efficiency display selection placement changed")
    return switch


def apply_efficiency_stage(text: str) -> str:
    old = '            case "$name" in\n                xnuhost|oneios-stock-session) ;;\n                oneios-display.dex) [ "$ui_refresh" = 1 ] || source="$old" ;;\n                *) source="$old" ;;\n            esac'
    new = '            case "$name" in\n                xnuhost|oneios-stock-session) ;;\n                oneios-display|liboneios-display.so)\n                    [ -f "$incoming/native/$name" ] || source="$old" ;;\n                oneios-display.dex) [ "$ui_refresh" = 1 ] || source="$old" ;;\n                *) source="$old" ;;\n            esac'
    if text.count(old) != 1:
        raise SystemExit("efficiency stage display anchor is not unique")
    return text.replace(old, new, 1)


def apply_efficiency_bootstrap(text: str) -> str:
    old = "for f in prepare.sh stage.sh oneios_switch.sh oneios_return.sh native/xnuhost native/oneios-stock-session; do"
    new = ("for f in prepare.sh stage.sh oneios_switch.sh oneios_return.sh "
           "native/xnuhost native/oneios-stock-session native/oneios-display "
           "native/liboneios-display.so; do")
    if text.count(old) != 1:
        raise SystemExit("efficiency bootstrap executable anchor is not unique")
    return text.replace(old, new, 1)


def apply_efficiency_collector(text: str) -> str:
    """Teach the EFF collector about the AHB child layer.

    The AHB helper posts an ASurfaceControl child named "OneiOS write-only frame";
    SurfaceFlinger lists that child separately from the parent "OneiOS display"
    layer. Prefer the child because its latency rows describe the buffers the
    EFF path actually posts. The CPU-only candidate keeps its reviewed collector
    bytes unchanged.
    """
    old_names = r"""        sf_names=$(printf '%s\n' "$sf_list" | sed -E 's/^RequestedLayerState\{(OneiOS display( ?\(BLAST\))?(#[0-9]+)?) z=-?[0-9]+\}$/\1/')"""
    new_names = r"""        sf_names=$(printf '%s\n' "$sf_list" | sed -E 's/^RequestedLayerState\{(OneiOS (display( ?\(BLAST\))?|write-only frame)(#[0-9]+)?) z=-?[0-9]+\}$/\1/')"""
    old_select = r"""        sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display ?\(BLAST\)(#[0-9]+)?$')
        sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        if [ "$sf_count" = 0 ]; then
            sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display(#[0-9]+)?$')
            sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        fi"""
    new_select = r"""        sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS write-only frame(#[0-9]+)?$')
        sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        if [ "$sf_count" = 0 ]; then
            sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display ?\(BLAST\)(#[0-9]+)?$')
            sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        fi
        if [ "$sf_count" = 0 ]; then
            sf_layer=$(printf '%s\n' "$sf_names" | grep -E '^OneiOS display(#[0-9]+)?$')
            sf_count=$(printf '%s\n' "$sf_layer" | grep -c .)
        fi"""
    if old_names not in text or old_select not in text:
        raise SystemExit("efficiency collector anchor is not unique")
    return text.replace(old_names, new_names, 1).replace(old_select, new_select, 1)


def corrected_a(out: Path, r6, cpu_candidate: bool = False,
                candidate_owner: Path | None = None,
                candidate_xnuhost: Path | None = None,
                candidate_display: Path | None = None,
                candidate_lib: Path | None = None,
                efficiency: bool = False) -> dict:
    out.mkdir(parents=True, exist_ok=False)
    base_switch = (CONTROL / "oneios_switch.sh").read_text()
    corrected_base = apply_switch_overlay(base_switch)
    native = dict(CONTROL_SIX)
    owner_sha = None
    xnuhost_sha = None
    if cpu_candidate or efficiency:
        if candidate_owner is None or not candidate_owner.is_file():
            raise SystemExit("CPU/efficiency candidate requires an exact --candidate-owner binary")
        owner_sha = sha(candidate_owner)
        ob = candidate_owner.read_bytes()
        if candidate_owner.stat().st_size < 256:
            raise SystemExit("candidate owner is implausibly small")
        if b"SM8850_STOCK_OWNER_ABI=1" not in ob:
            raise SystemExit("candidate owner lacks the owner ABI marker")
        if b"STOCK_CPU_POLICY=interactive-v1" not in ob:
            raise SystemExit("candidate owner lacks the selected policy marker")
        native["oneios-stock-session"] = owner_sha
    if efficiency:
        if candidate_xnuhost is None or not candidate_xnuhost.is_file():
            raise SystemExit("efficiency candidate requires an exact --candidate-xnuhost binary")
        xnuhost_sha = sha(candidate_xnuhost)
        xb = candidate_xnuhost.read_bytes()
        if candidate_xnuhost.stat().st_size < 256:
            raise SystemExit("candidate xnuhost is implausibly small")
        if b"given to iOS threads, %llu to vCPU threads" not in xb:
            raise SystemExit("candidate xnuhost lacks work-scoped uclamp telemetry")
        if b"STOCK_GUEST_START=AUTHORIZED_BY_CONTROLLER" not in xb:
            raise SystemExit("candidate xnuhost lacks stock startup marker")
        if candidate_display is None or candidate_lib is None or not candidate_display.is_file() or not candidate_lib.is_file():
            raise SystemExit("efficiency candidate requires exact display launcher and library binaries")
        display_sha = sha(candidate_display)
        lib_sha = sha(candidate_lib)
        native["oneios-display"] = display_sha
        native["liboneios-display.so"] = lib_sha
        native["xnuhost"] = xnuhost_sha
        corrected_switch = apply_efficiency_candidate(corrected_base, owner_sha, xnuhost_sha, display_sha, lib_sha)
        corrected_switch = apply_efficiency_collector(corrected_switch)
    elif cpu_candidate:
        corrected_switch = apply_cpu_candidate(corrected_base, owner_sha)
    else:
        corrected_switch = corrected_base
    (out / "oneios_switch.sh").write_text(corrected_switch)
    shutil.copyfile(APP / "oneios_return.sh", out / "oneios_return.sh")
    prepare = EFF_PREPARE if efficiency else CPU_PREPARE if cpu_candidate else A_PREPARE
    shutil.copyfile(prepare, out / "prepare.sh")
    stage_text = STAGE.read_text()
    if efficiency:
        stage_text = apply_efficiency_stage(stage_text)
    (out / "stage.sh").write_text(stage_text)
    bootstrap_text = BOOTSTRAP.read_text()
    if efficiency:
        bootstrap_text = apply_efficiency_bootstrap(bootstrap_text)
    (out / "bootstrap.sh").write_text(bootstrap_text)
    shutil.copyfile(A_SMOKE, out / "smoke.sh")
    shutil.copyfile(A_COLLECT, out / "collect.sh")
    for name in ("prepare.sh", "stage.sh", "bootstrap.sh", "smoke.sh", "collect.sh", "oneios_switch.sh", "oneios_return.sh"):
        (out / name).chmod(0o700)
    corrected_switch_sha = sha(out / "oneios_switch.sh")
    corrected_return_sha = sha(out / "oneios_return.sh")
    (out / "expected-scripts.sha256").write_text(
        f"{corrected_switch_sha}  oneios_switch.sh\n"
        f"{corrected_return_sha}  oneios_return.sh\n")
    # CPU/efficiency are native transactions over an admitted recovery state.
    previous_switch = (EFF_PREVIOUS_SWITCH_SHA if efficiency else
                       hashlib.sha256(corrected_base.encode()).hexdigest())
    if cpu_candidate or efficiency:
        (out / "native").mkdir()
        if owner_sha:
            shutil.copyfile(candidate_owner, out / "native/oneios-stock-session")
            (out / "native/oneios-stock-session").chmod(0o700)
        if efficiency:
            shutil.copyfile(candidate_xnuhost, out / "native/xnuhost")
            (out / "native/xnuhost").chmod(0o700)
            shutil.copyfile(candidate_display, out / "native/oneios-display")
            (out / "native/oneios-display").chmod(0o700)
            shutil.copyfile(candidate_lib, out / "native/liboneios-display.so")
            (out / "native/liboneios-display.so").chmod(0o700)
        (out / "previous-native.sha256").write_text("".join(
            f"{CONTROL_SIX[n]}  {n}\n" for n in ORDER))
        (out / "native.sha256").write_text("".join(
            f"{native[n]}  {n}\n" for n in ORDER))
        (out / "candidate-native.sha256").write_text((out / "native.sha256").read_text())
        (out / "previous-switch.sha256").write_text(
            f"{previous_switch}  oneios_switch.sh\n")
        (out / "previous-return.sha256").write_text(
            f"{corrected_return_sha}  oneios_return.sh\n")
    else:
        (out / "previous-switch.sha256").write_text(f"{BASE_SWITCH_SHA}  oneios_switch.sh\n")
        (out / "previous-return.sha256").write_text(f"{BASE_RETURN_SHA}  oneios_return.sh\n")
    (out / "control-image.sha256").write_text(
        "4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b  image/kernel.kc\n"
        "1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c  image/kernel.kc.gpuaddon\n"
        "cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88  image/kernel.kc.trustcache\n")
    pins = r6.startup_pins((CONTROL / "oneios_switch.sh").read_text())
    expected_pins = dict(pins)
    if owner_sha:
        expected_pins["oneios-stock-session"] = owner_sha
    if xnuhost_sha:
        expected_pins["xnuhost"] = xnuhost_sha
        expected_pins["oneios-display"] = display_sha
        expected_pins["liboneios-display.so"] = lib_sha
    corrected_pins = r6.startup_pins((out / "oneios_switch.sh").read_text())
    if corrected_pins != expected_pins or r6.panel_pin((out / "oneios_switch.sh").read_text()) != r6.panel_pin((CONTROL / "oneios_switch.sh").read_text()):
        raise SystemExit("candidate switch changed an admission pin")
    variant = "EFF" if efficiency else "CPU" if cpu_candidate else "A"
    changed = []
    if owner_sha:
        changed.append("oneios-stock-session")
    if xnuhost_sha:
        changed.extend(["xnuhost", "oneios-display", "liboneios-display.so"])
    admission = {
        "variant": variant,
        "status": "CORRECTED_RECOVERY_AND_CPU_EFFICIENCY_CANDIDATE_NOT_INSTALLED" if efficiency else
                  "CORRECTED_RECOVERY_AND_CPU_CANDIDATE_NOT_INSTALLED" if cpu_candidate else
                  "CORRECTED_RECOVERY_OVERLAY_NOT_INSTALLED",
        "native": native,
        "native_unchanged": not (cpu_candidate or efficiency),
        "native_changed": changed,
        "base_switch_sha256": previous_switch if (cpu_candidate or efficiency) else BASE_SWITCH_SHA,
        "base_return_sha256": corrected_return_sha if (cpu_candidate or efficiency) else BASE_RETURN_SHA,
        "corrected_switch_sha256": corrected_switch_sha,
        "corrected_return_sha256": corrected_return_sha,
        "candidate_owner_sha256": owner_sha,
        **({"candidate_xnuhost_sha256": xnuhost_sha} if efficiency else {}),
        "overlay": [
            "atomic_generation_bound_return_receipt",
            "framework_elapsed_deadline",
            "sf_present_collector",
            "stock_deadline_boundary_reason",
        ] + (["stock_cpu_interactive_v1"] if (cpu_candidate or efficiency) else []) +
            (["work_scoped_uclamp", "ahb_write_only_present"] if efficiency else []),
        "policy": {
            "profile": "stock-ui-v1",
            "perf": "frame",
            "duration": 180,
            "edge_spill": 0,
            "own_presence": 1,
            "cpu": "interactive-v1" if (cpu_candidate or efficiency) else "default",
            "cpu_initial_budget": 50 if (cpu_candidate or efficiency) else 10,
            "cpu_predictive_floor": 50 if (cpu_candidate or efficiency) else 10,
        },
        "rollback": ["oneios_switch.sh", "oneios_return.sh", "runtime", "thermal.guard.manifest"],
    }
    (out / "admission.json").write_text(json.dumps(admission, indent=2, sort_keys=True) + "\n")
    write_payload(out)
    return admission


def corrected_r6(out: Path, selector: str, r6) -> dict:
    tmp = Path(tempfile.mkdtemp(prefix=f"r6-{selector}-"))
    try:
        subprocess.run([
            "python3", str(R6_SCRIPT), "--runtime-package", str(PACKAGE),
            "--output", str(tmp / "payload"), "--selector", selector, "--payload",
        ], cwd=ROOT, check=True, capture_output=True, text=True)
        generated = tmp / "payload"
        base = (CONTROL / "oneios_switch.sh").read_text()
        control_return = CONTROL / "oneios_return.sh"
        info = r6.verify_base(base, control_return)
        (tmp / "extract").mkdir()
        package = r6.extract_package(PACKAGE, tmp / "extract")
        r6_six = package["six"]
        candidate = {name: (r6_six[name] if name in r6.REPLACE else CONTROL_SIX[name]) for name in ORDER}
        corrected_switch = apply_switch_overlay(r6.make_switch(base, info["startup"], candidate, selector))
        corrected_return = (APP / "oneios_return.sh").read_text()
        (generated / "oneios_switch.sh").write_text(corrected_switch)
        (generated / "oneios_return.sh").write_text(corrected_return)
        (generated / "oneios_switch.sh").chmod(0o700)
        (generated / "oneios_return.sh").chmod(0o700)
        # Verify the generated startup pins and Edge panel pin are unchanged
        # from the reviewed R6 candidate, not the canonical tree.
        expected_startup = dict(info["startup"])
        for name in ("xnuhost", "oneios-stock-session"):
            expected_startup[name] = candidate[name]
        if r6.startup_pins(corrected_switch) != expected_startup:
            raise SystemExit("B/C switch changed an admission pin")
        if r6.panel_pin(corrected_switch) != r6.panel_pin(base):
            raise SystemExit("B/C switch changed the Edge panel pin")
        if corrected_switch.count("ONEIOS_GPU_BLOB_PREP=1" if selector == "on" else "ONEIOS_GPU_BLOB_PREP=0") != 1:
            raise SystemExit("B/C selector placement changed")
        receipt_path = generated / "candidate-admission.json"
        receipt = json.loads(receipt_path.read_text())
        receipt["candidate"]["switch_sha256"] = sha(generated / "oneios_switch.sh")
        receipt["candidate"]["return_sha256"] = sha(generated / "oneios_return.sh")
        receipt["candidate"]["recovery_overlay"] = {
            "status": "APPLIED",
            "base_switch_sha256": BASE_SWITCH_SHA,
            "corrected_switch_sha256": sha(generated / "oneios_switch.sh"),
            "corrected_return_sha256": sha(generated / "oneios_return.sh"),
            "corrections": ["atomic_generation_bound_return_receipt", "framework_elapsed_deadline",
                            "sf_present_collector", "stock_deadline_boundary_reason"],
        }
        receipt["candidate"]["native_changed"] = ["xnuhost", "oneios-stock-session"]
        receipt["candidate"]["preserved"] = list(r6.PRESERVE)
        receipt["candidate"]["selector"] = "ON" if selector == "on" else "OFF"
        receipt_path.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
        # Refresh both manifests after replacing the two scripts and receipt.
        write_payload(generated)
        if out.exists():
            raise SystemExit(f"output exists: {out}")
        shutil.copytree(generated, out)
        return receipt
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--output", type=Path, required=True)
    ap.add_argument("--candidate-owner", type=Path,
                    help="exact built oneios-stock-session for the CPU candidates")
    ap.add_argument("--candidate-xnuhost", type=Path,
                    help="exact built xnuhost for the CPU+efficiency candidate")
    ap.add_argument("--candidate-display", type=Path,
                    help="exact built oneios-display launcher for the efficiency candidate")
    ap.add_argument("--candidate-lib", type=Path,
                    help="exact built liboneios-display.so for the efficiency candidate")
    args = ap.parse_args()
    verify_corrected_source()
    r6 = load_r6()
    args.output.mkdir(parents=True, exist_ok=False)
    a = corrected_a(args.output / "A", r6)
    b = corrected_r6(args.output / "B", "off", r6)
    c = corrected_r6(args.output / "C", "on", r6)
    owner = args.candidate_owner
    if owner is None and DEFAULT_CANDIDATE_OWNER.is_file():
        owner = DEFAULT_CANDIDATE_OWNER
    d = (corrected_a(args.output / "CPU", r6, cpu_candidate=True,
                     candidate_owner=owner) if owner else None)
    xnu = args.candidate_xnuhost
    if xnu is None and DEFAULT_CANDIDATE_XNUHOST.is_file():
        xnu = DEFAULT_CANDIDATE_XNUHOST
    disp = args.candidate_display if args.candidate_display else (DEFAULT_CANDIDATE_DISPLAY if DEFAULT_CANDIDATE_DISPLAY.is_file() else None)
    lib = args.candidate_lib if args.candidate_lib else (DEFAULT_CANDIDATE_LIB if DEFAULT_CANDIDATE_LIB.is_file() else None)
    e = (corrected_a(args.output / "EFF", r6, candidate_owner=owner,
                     candidate_xnuhost=xnu, candidate_display=disp, candidate_lib=lib,
                     efficiency=True) if owner and xnu and disp and lib else None)
    a_hash = sha(args.output / "A" / "oneios_switch.sh")
    b_hash = sha(args.output / "B" / "oneios_switch.sh")
    c_hash = sha(args.output / "C" / "oneios_switch.sh")
    d_hash = sha(args.output / "CPU" / "oneios_switch.sh") if d else None
    e_hash = sha(args.output / "EFF" / "oneios_switch.sh") if e else None
    b_native = (args.output / "B" / "native.sha256").read_text()
    c_native = (args.output / "C" / "native.sha256").read_text()
    b_previous = (args.output / "B" / "previous-native.sha256").read_text()
    c_previous = (args.output / "C" / "previous-native.sha256").read_text()
    if b_native != c_native or b_previous != c_previous:
        raise SystemExit("B/C native manifests differ")
    if b_hash == c_hash:
        raise SystemExit("B/C switches are not selector-distinct")
    summary = {
        "schema": 1,
        "package": {"path": str(PACKAGE), "sha256": PACKAGE_SHA},
        "A": {"switch": a_hash, "return": a["corrected_return_sha256"], "admission": a},
        "B": {"switch": b_hash, "return": b["candidate"]["return_sha256"], "selector": "OFF", "native_sha256": hashlib.sha256(b_native.encode()).hexdigest()},
        "C": {"switch": c_hash, "return": c["candidate"]["return_sha256"], "selector": "ON", "native_sha256": hashlib.sha256(c_native.encode()).hexdigest()},
        **({"CPU": {"switch": d_hash, "return": d["corrected_return_sha256"], "admission": d,
                    "cpu_policy": "interactive-v1", "initial_budget": 50}} if d else {}),
        **({"EFF": {"switch": e_hash, "return": e["corrected_return_sha256"], "admission": e,
                    "cpu_policy": "interactive-v1", "efficiency": ["work_scoped_uclamp", "ahb_present"]}} if e else {}),
    }
    (args.output / "payloads-summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n")
    root_names = []
    for variant in ("A", "B", "C", "CPU", "EFF"):
        if variant == "CPU" and d is None:
            continue
        if variant == "EFF" and e is None:
            continue
        for name in ("payload.sha256", "review.sha256", "oneios_switch.sh", "oneios_return.sh"):
            root_names.append(f"{variant}/{name}")
    (args.output / "payloads.sha256").write_text(
        "".join(f"{sha(args.output / rel)}  {rel}\n" for rel in root_names))
    for variant in ("A", "B", "C", "CPU", "EFF"):
        if variant == "CPU" and d is None:
            print("CPU_PAYLOAD=NOT_BUILT reason=candidate_owner_missing")
            continue
        if variant == "EFF" and e is None:
            print("EFF_PAYLOAD=NOT_BUILT reason=candidate_owner_or_xnuhost_missing")
            continue
        print(f"{variant}_PAYLOAD={args.output / variant}")
        print(f"{variant}_SWITCH_SHA256={summary[variant]['switch']}")
        print(f"{variant}_REVIEW_SHA256={sha(args.output / variant / 'review.sha256')}")
    print(f"CORRECTED_PAYLOADS={args.output}")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Execute the readiness probe's marked classification blocks in a host root."""

import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PHONE = ROOT / "scripts/phone/sm8850-r7-readiness-phone.sh"


def block(name):
    text = PHONE.read_text()
    match = re.search(r"# BEGIN " + name + r"\n(.*?)\n# END " + name, text, re.S)
    if not match:
        raise AssertionError(name)
    return match.group(1)


def run_block(name, root, extra_env=None):
    prelude = (
        f'S="{root}"\n'
        'ok=1\nblock=""\nexpected_block=""\n'
        'say() { printf "%s\\n" "$*"; }\n'
        'bad() { ok=0; block="${block}${block:+,} $1"; say "BLOCK=$1"; }\n'
        'expected() { expected_block="${expected_block}${expected_block:+,} $1"; say "EXPECTED=$1"; }\n'
    )
    script = prelude + block(name) + '\nprintf "FINAL_BLOCK=%s\\n" "$block"\n'
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    return subprocess.run(["sh", "-c", script], capture_output=True, text=True,
                          timeout=10, env=env)


class Classification(unittest.TestCase):
    def test_historical_deadline_is_not_a_reboot_helper_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "return.outcome").write_text(
                "reboot-deadline-or-manual 1796475730 who=watcher "
                "reason=framework deadline reached at 1476 (deadline 1476) \n")
            result = run_block("READINESS_RETURN_CLASSIFY", root)
        self.assertIn("PRIOR_RETURN_DEADLINE=EVIDENCE_PRESENT", result.stdout)
        self.assertNotIn("BLOCK=PRIOR_RETURN_NOT_DEADLINE", result.stdout)

    def test_unrelated_reboot_and_helper_exit_are_blockers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "return.outcome").write_text("reboot-key 1 who=watcher reason=keys\n")
            result = run_block("READINESS_RETURN_CLASSIFY", root)
            self.assertIn("BLOCK=PRIOR_RETURN_NOT_DEADLINE_AUTO_RETURN", result.stdout)
            (root / "return.outcome").write_text("reboot-deadline-or-manual 1 who=watcher reason=\n")
            (root / "return.log").write_text("a framework recovery helper exited\n")
            result = run_block("READINESS_RETURN_CLASSIFY", root)
            self.assertIn("BLOCK=PRIOR_RETURN_HELPER_EXIT_EVIDENCE", result.stdout)

    def test_stale_control_manifest_is_expected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "control").mkdir()
            (root / "thermal.guard.manifest").write_text(
                "v1 aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee 1\n")
            (root / "control/boot").write_text("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n")
            fake = root / "bin"
            fake.mkdir()
            (fake / "pidof").write_text("#!/bin/sh\nexit 1\n")
            (fake / "pidof").chmod(0o755)
            result = run_block("READINESS_THERMAL_CLASSIFY", root,
                               {"PATH": str(fake) + os.pathsep + os.environ.get("PATH", "")})
        self.assertIn("EXPECTED=THERMAL_MANIFEST_STALE_EXPECTED_REFRESH", result.stdout)
        self.assertNotIn("BLOCK=THERMAL_GUARD_NOT_CURRENT_BOOT", result.stdout)

    def test_manifest_from_another_boot_is_unexpected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "control").mkdir()
            (root / "thermal.guard.manifest").write_text(
                "v1 bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee 1\n")
            (root / "control/boot").write_text("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n")
            result = run_block("READINESS_THERMAL_CLASSIFY", root)
        self.assertIn("BLOCK=THERMAL_GUARD_NOT_CURRENT_BOOT", result.stdout)


if __name__ == "__main__":
    unittest.main()

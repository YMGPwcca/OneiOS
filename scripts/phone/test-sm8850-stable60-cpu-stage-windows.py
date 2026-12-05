#!/usr/bin/env python3
"""Static safety checks for the one-shot CPU staging/recovery wrapper.

This does not execute ADB or access a device. It verifies that the generated
operator transaction cannot silently launch iOS, rearm Data, stage B/C, or
require an interactive prompt, and that an incomplete prior receipt is not
claimed as a deadline qualification.
"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts/phone/sm8850-stable60-cpu-stage-windows.ps1"


class CpuStageWrapper(unittest.TestCase):
    def test_scope_and_transport(self):
        text = WRAPPER.read_text()
        self.assertIn("out/release/sm8850-stable60-cpu-eff-20261207/CPU", text)
        self.assertIn("CPU_CANDIDATE=PREPARED_ONE_FILE_OWNER", text)
        self.assertIn("CPU_SWITCH_SHA256=", text)
        self.assertIn("CPU_OWNER_SHA256=", text)
        self.assertIn("e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973", text)
        self.assertIn("ONEIOS_TEST_PREVIOUS_SWITCH=", text)
        self.assertIn("Get-ChildItem -LiteralPath $winPayload -Recurse -File", text)
        self.assertIn("bootstrap.sh", text)
        self.assertIn("smoke.sh", text)
        self.assertIn("PRIOR_RECEIPT=INCOMPLETE_OR_ABSENT", text)
        self.assertNotIn("HISTORICAL_DEADLINE_EVIDENCE_MISSING", text)
        self.assertNotIn("Read-Host", text)
        self.assertNotIn("rearm-data", text)
        self.assertNotIn("--framework-session run", text)
        self.assertIn("NO_IOS_LAUNCH=1", text)
        self.assertIn("NO_APFS_REARM=1", text)
        self.assertIn("NO_B_C_STAGE=1", text)
        self.assertIn("reason=framework deadline reached", text)
        self.assertIn("FRAMEWORK_ELAPSED_MISSING", text)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(CpuStageWrapper)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    print(f"CPU_STAGE_WRAPPER_CHECKS={result.testsRun}")
    raise SystemExit(0 if result.wasSuccessful() else 1)

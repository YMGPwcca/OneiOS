#!/usr/bin/env python3
"""Static safety checks for the noninteractive EFF staging wrapper."""

from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts/phone/sm8850-stable60-eff-stage-windows.ps1"


class EffStageWrapper(unittest.TestCase):
    def test_transaction_is_bounded_and_explicit(self):
        text = WRAPPER.read_text()
        self.assertIn("out/release/sm8850-stable60-cpu-eff-20261207/EFF", text)
        self.assertIn("EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST", text)
        self.assertIn("EFF_SWITCH_SHA256=", text)
        self.assertIn("EFF_RETURN_SHA256=", text)
        self.assertIn("EFF_OWNER_SHA256=", text)
        self.assertIn("EFF_XNUHOST_SHA256=", text)
        self.assertIn("EFF_DISPLAY_SHA256=", text)
        self.assertIn("EFF_LIB_SHA256=", text)
        self.assertIn("ONEIOS_TEST_PREVIOUS_SWITCH=", text)
        self.assertIn("ONEIOS_TEST_CONTROL_OWNER=", text)
        self.assertIn("e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973", text)
        self.assertIn("46f0c76b1876935fb7ed28340b8662582a38de0c64af8f3cc18d9d31d6ef83ec", text)
        self.assertIn("NATIVE_oneios-stock-session", text)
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


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(EffStageWrapper)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    print(f"EFF_STAGE_WRAPPER_CHECKS={result.testsRun}")
    raise SystemExit(0 if result.wasSuccessful() else 1)

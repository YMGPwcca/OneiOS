#!/usr/bin/env python3
"""Static contract for the Windows-native corrected-A recovery transaction."""

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/phone/sm8850-stable60-recovery-windows.ps1"


class RecoveryTransaction(unittest.TestCase):
    def test_uses_windows_adb_and_no_stdin_or_interactive_prompt(self):
        s = SCRIPT.read_text()
        for required in (
            "Get-FileHash", "FromBase64String", "ARCHIVE_SHA256",
            "smoke.sh", "collect.sh", "reboot-smoke", "--framework-check",
            "A_RECOVERY_OVERLAY=PREPARED", "generation=",
            "NO_IOS_LAUNCH", "NO_APFS_REARM", "NO_B_C_STAGE",
            "INSTALLED_NATIVE", "d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644",
            "34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094",
        ):
            self.assertIn(required, s)
        for forbidden in ("Read-Host", "adb root", "adb reboot", "adb shell am",
                          "rearm-data", "framework-session run", "ONEIOS_GPU_BLOB_PREP"):
            self.assertNotIn(forbidden, s)
        # WSL is used only to read/copy the local payload; ADB itself is native.
        for line in s.splitlines():
            if "wsl.exe" in line:
                self.assertNotIn("adb", line.lower())

    def test_a_payload_has_the_transaction_scripts(self):
        root = ROOT / "out/integration/stable60-corrected-20261205/A"
        if not root.is_dir():
            self.skipTest("payloads not generated in this checkout")
        for name in ("prepare.sh", "smoke.sh", "collect.sh", "payload.sha256", "review.sha256"):
            self.assertTrue((root / name).is_file(), name)


if __name__ == "__main__":
    unittest.main()

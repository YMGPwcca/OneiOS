#!/usr/bin/env python3
"""Static safety/order checks for the noninteractive EFF -> AHB live wrapper."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts/phone/sm8850-ahb-live-windows.ps1"


class AhbLiveWrapper(unittest.TestCase):
    def test_windows_adb_and_no_interactive_prompt(self):
        text = WRAPPER.read_text()
        self.assertIn("Get-Command adb.exe", text)
        self.assertNotIn("Read-Host", text)
        self.assertNotIn("adb.exe -d archlinux", text)
        self.assertNotIn("wsl.exe -d archlinux -- adb", text)
        self.assertIn("Set-Clipboard", text)

    def test_manifest_pin_before_prepare(self):
        text = WRAPPER.read_text()
        self.assertIn("$payloadHash", text)
        self.assertIn("bootstrap.sh $payloadHash", text)
        self.assertIn("sha256sum -c payload.sha256", text)
        self.assertLess(text.index("sha256sum -c payload.sha256"),
                        text.index("bootstrap.sh $payloadHash"))

    def test_prepare_then_rearm_then_launch(self):
        text = WRAPPER.read_text()
        prepare = text.index("bootstrap.sh $payloadHash")
        rearm = text.index("stage.sh $incoming rearm-data")
        preflight = text.index("--framework-check run 180 stock-ui-v1")
        launch = text.index("LIVE_LAUNCH_REQUESTED")
        collect = text.index("collect.sh $Token")
        self.assertLess(prepare, rearm)
        self.assertLess(rearm, preflight)
        self.assertLess(preflight, launch)
        self.assertLess(launch, collect)
        self.assertIn("APFS_DATA_REARMED=YES", text)
        self.assertIn("data.consumed", text)

    def test_launch_is_exact_and_bounded(self):
        text = WRAPPER.read_text()
        self.assertIn("I_ACCEPT_SM8850_FRAMEWORK_TAKEOVER", text)
        self.assertIn("I_ACCEPT_SM8850_FIRST_STOCK_BOOT_180S_REBOOT_RISK 180", text)
        self.assertIn("stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0", text)
        self.assertNotIn("stock-startup-v1", text)
        self.assertNotIn("600s", text)
        self.assertIn("setsid", text)

    def test_archive_verified_before_analysis(self):
        text = WRAPPER.read_text()
        verify = text.index("ARCHIVE_HASH_OR_SIZE_MISMATCH")
        sf = text.index("sm8850-sf-present.py")
        thermal = text.index("sm8850-thermal-replay.py")
        self.assertLess(verify, sf)
        self.assertLess(verify, thermal)
        self.assertIn("PHYSICAL_FPS_NOT_CLAIMED", text)
        self.assertIn("SF_PRESENT_LOG=MISSING", text)

    def test_recovery_is_required(self):
        text = WRAPPER.read_text()
        self.assertIn("RECOVERY_NOT_OBSERVED", text)
        self.assertIn("new boot", text)
        self.assertIn("One UI recovered", text)
        self.assertIn("1200", text)

    def test_recovery_receipt_is_bound_and_not_overclaimed(self):
        text = WRAPPER.read_text()
        self.assertIn("control/framework.launch", text)
        self.assertIn("control/boot", text)
        self.assertIn("return.outcome", text)
        self.assertIn("control/framework.elapsed", text)
        self.assertIn("RECOVERY_RECEIPT_MISSING", text)
        self.assertIn("RECOVERY_RECEIPT_BOOT_MISMATCH", text)
        self.assertIn("RECOVERY_RECEIPT_INCOMPLETE", text)
        self.assertIn("status = $recoveryReceipt", text)
        self.assertIn("FRAMEWORK_ELAPSED_PRESENT=$elapsedOk", text)
        control = text.index("recovery control launch matches this token")
        collect = text.index("collect.sh $Token")
        self.assertLess(control, collect)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Safety/order checks for the corrected AHB1 -> AHB2 physical transaction."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts/phone/sm8850-ahb2-live-windows.ps1"


class Ahb2LiveWrapper(unittest.TestCase):
    def test_windows_adb_and_noninteractive(self):
        text = WRAPPER.read_text()
        self.assertIn("Get-Command adb.exe", text)
        self.assertNotIn("Read-Host", text)
        self.assertNotIn("wsl.exe -d archlinux -- adb", text)
        self.assertIn("Set-Clipboard", text)

    def test_installed_ahb1_and_candidate_are_admitted(self):
        text = WRAPPER.read_text()
        self.assertIn("sm8850-ahb-v2-20261207/AHB2", text)
        self.assertIn("9f226c302acbe16ae9193144c85701833793cc6375e720cdd292f495a206ab94", text)
        self.assertIn("payload.sha256", text)
        self.assertIn("sha256sum -c payload.sha256", text)
        self.assertIn("expectedAhbSwitch", text)

    def test_trusted_image_copy_precedes_rearm(self):
        text = WRAPPER.read_text()
        helper = text.index("/data/adb/oneios-control-A-rearm.7KpoVNWS/image-copy")
        rearm = text.index("stage.sh $incoming rearm-data")
        copy = text.index("cp -p $helperSource $incoming/image-copy")
        self.assertLess(helper, copy)
        self.assertLess(copy, rearm)
        self.assertIn("IMAGE_COPY_HELPER_SHA256", text)
        self.assertIn("test ! -L $helperSource", text)

    def test_prepare_rearm_preflight_launch_collect(self):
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

    def test_strict_recovery_and_ahb_evidence_are_required(self):
        text = WRAPPER.read_text()
        self.assertIn("STRICT_RECOVERY_RECEIPT_REQUIRED", text)
        self.assertIn("AHB_INITIALIZED=1", text)
        self.assertIn("AHB_PRESENTING=1", text)
        self.assertIn("AHB_FALLBACK=0", text)
        self.assertIn("AHB_CHILD_LAYER_NOT_FOUND", text)
        self.assertIn("STOCK_OWNER_LOG_MISSING", text)
        self.assertIn("AHB_LAYER_SELECTED", text)
        self.assertIn("FRAMEWORK_ELAPSED_PRESENT", text)

    def test_archive_verified_before_analysis(self):
        text = WRAPPER.read_text()
        verify = text.index("ARCHIVE_HASH_OR_SIZE_MISMATCH")
        sf = text.index("sm8850-sf-present.py")
        thermal = text.index("sm8850-thermal-replay.py")
        self.assertLess(verify, sf)
        self.assertLess(verify, thermal)
        self.assertIn("PHYSICAL_FPS_NOT_CLAIMED", text)


if __name__ == "__main__":
    unittest.main()

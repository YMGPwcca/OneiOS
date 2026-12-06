#!/usr/bin/env python3
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WRAPPER = ROOT / "scripts/phone/sm8850-ahb-diag-windows.ps1"
BOOTSTRAP = ROOT / "scripts/phone/sm8850-ahb-diag-bootstrap.sh"
PAYLOAD = ROOT / "scripts/phone/sm8850-ahb-diag-payloads.py"


class AhbDiagnostic(unittest.TestCase):
    def test_java_uses_handle_capable_surface(self):
        java = (ROOT / "runtime/display/java/OneiOSDisplay.java").read_text()
        self.assertIn("createSurfaceWithHandle", java)
        self.assertIn("createSurface(queue, true)", java)
        self.assertIn("createSurface(backQueue, false)", java)

    def test_wrapper_is_bounded_and_requires_real_presentation(self):
        text = WRAPPER.read_text()
        self.assertIn("sm8850-ahb-diag-20261207", text)
        self.assertIn("ONEIOS_DISPLAY_PRESENT=ahb", text)
        self.assertIn("AHB_INITIALIZED=1", text)
        self.assertIn("AHB_PRESENTING=1 transactions=", text)
        self.assertIn("AHB_FALLBACK=window", text)
        self.assertIn("displayctl: ok", text)
        self.assertIn("helper removed its layer", text)
        self.assertIn("Compress-Archive", text)
        self.assertNotIn("Read-Host", text)
        self.assertNotIn("rearm-data", text)
        self.assertNotIn("--takeover", text)
        self.assertNotIn("--framework-session", text)
        self.assertIn("NO_FRAMEWORK_STOP=1", text)
        self.assertIn("NO_APFS_REARM=1", text)
        self.assertIn("$localPayload", text)

    def test_bootstrap_copies_and_verifies_manifest(self):
        text = BOOTSTRAP.read_text()
        self.assertIn("payload.sha256", text)
        self.assertIn("expected=${1:?expected payload.sha256 hash}", text)
        self.assertIn('cp -p "$src/payload.sha256" "$tmp/payload.sha256"', text)
        self.assertIn("sha256sum -c", text)
        self.assertIn("chmod 700", text)
        self.assertIn("chmod 600", text)
        self.assertNotIn("rearm", text)
        self.assertNotIn("reboot", text)

    def test_builder_has_explicit_manifest(self):
        text = PAYLOAD.read_text()
        self.assertIn("payload.sha256", text)
        self.assertIn("oneios-display.dex", text)
        self.assertIn("displayctl", text)


if __name__ == "__main__":
    unittest.main()

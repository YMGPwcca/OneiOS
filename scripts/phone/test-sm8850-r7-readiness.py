import shutil, subprocess, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PHONE = ROOT / "scripts/phone/sm8850-r7-readiness-phone.sh"
HOST = ROOT / "scripts/phone/sm8850-r7-readiness.sh"

class Readiness(unittest.TestCase):
    def test_phone_probe_is_read_only_and_checks_admitted_identity(self):
        s = PHONE.read_text()
        for required in (
            "SM-S948B:m3q:SM8850",
            "samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys",
            "edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41",
            "aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d",
            "6473ff53fe5dc7aeed6ce86ebdb015af9c086e24f5edc0cd6e597184a628e319",
            "7ee34201d95d2b4d2a04f9acad7f8c31a1dd983409fa1fb34e57141955ea0a65",
            "7b69dcc3b31adf376c51d4c9ac4330417bfeed34ee321fa852c1482a59855e02",
            "data.consumed",
            "sha256sum -c",
            "READINESS=PASS",
            "RUNTIME_ONLY_PREFLIGHT=PASS_NO_LIVE_AUTHORIZATION",
        ):
            self.assertIn(required, s)
        for forbidden in ("setprop ", "settings put", "mkdir ", "rm -", "reboot", "mount ", "framework-check run"):
            self.assertNotIn(forbidden, s)

    def test_host_probe_has_no_device_mutation_commands(self):
        s = HOST.read_text()
        self.assertIn("d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04", s)
        self.assertIn("shell -T", s)
        self.assertIn("su -c '/system/bin/sh -s'", s)
        for forbidden in ("adb push", "adb pull", "adb root", "adb reboot", "adb install", "adb uninstall", "adb shell pm", "adb shell am"):
            self.assertNotIn(forbidden, s)

    def test_shell_syntax(self):
        subprocess.run(["bash", "-n", str(HOST)], check=True)
        if shutil.which("dash"):
            subprocess.run(["dash", "-n", str(PHONE)], check=True)
        elif shutil.which("sh"):
            subprocess.run(["sh", "-n", str(PHONE)], check=True)

if __name__ == "__main__":
    unittest.main()

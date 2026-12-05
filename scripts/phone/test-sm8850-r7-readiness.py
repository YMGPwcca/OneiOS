import shutil, subprocess, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PHONE = ROOT / "scripts/phone/sm8850-r7-readiness-phone.sh"
HOST = ROOT / "scripts/phone/sm8850-r7-readiness.sh"

class Readiness(unittest.TestCase):
    def test_phone_probe_is_read_only_and_checks_actual_control(self):
        s = PHONE.read_text()
        for required in (
            "SM-S948B:m3q:SM8850",
            "samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys",
            "aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1",
            "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de",
            "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479",
            "4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b",
            "1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c",
            "cb2f306ab80cc12fbdbbdd14672367040600aacf5aeade7965ee04e781f6de88",
            "say \"EDGE_SPILL=$edge\"", "0:1:default",
            "EDGE_PROFILE_MISMATCH",
            "PRIOR_RETURN_DEADLINE=EVIDENCE_PRESENT",
            "PRIOR_RETURN_STRICT_RECOVERY=NO",
            "THERMAL_GUARD_STALE_EXPECTED=YES",
            "READINESS=READY_FOR_EXPECTED_REFRESH",
            "EXPECTED_BLOCKERS=",
            "e9f5d0095db6bc72263b613094b5aed193a5e32d3e95b820b1983c0efdbb6973",
            "b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22",
            "data.consumed",
            "sha256sum -c",
            "READINESS=PASS",
            "RUNTIME_ONLY_PREFLIGHT=PASS_NO_LIVE_AUTHORIZATION",
            "cpu-hw-trip-*) continue",
            "31457280",
            '"$S/return.outcome"',
            "RECOVERY_QUALIFIED=NO",
        ):
            self.assertIn(required, s)
        for forbidden in ("setprop ", "settings put", "mkdir ", "rm -", "mount ", "framework-check run"):
            self.assertNotIn(forbidden, s)

    def test_host_probe_has_no_device_mutation_commands(self):
        s = HOST.read_text()
        self.assertIn("d35394bb5630b4948ec68f6ee5485d6a7d254488382646774970ca0201142d04", s)
        self.assertIn("shell -n -T", s)
        self.assertIn("base64 -d", s)
        self.assertIn("su -c '$probe_cmd'", s)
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

import hashlib, json, os, shutil, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/phone/sm8850-r6-candidate-receipt.py"
PACKAGE = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
CANONICAL = ROOT / "app/switcher/assets/oneios_switch.sh"
OWNER = ROOT / "runtime/xnuhost/tools/stock-session-owner.c"

def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

def make(out, selector=None):
    cmd = ["python3", str(SCRIPT), "--output", str(out)]
    if selector is not None:
        cmd += ["--selector", selector]
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=60)

class Receipt(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="r6-receipt-test-"))
        cls.off = cls.tmp / "off"
        cls.on = cls.tmp / "on"
        cls.default = cls.tmp / "default"
        for out, sel in ((cls.off, "off"), (cls.on, "on")):
            r = make(out, sel)
            assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
        r = make(cls.default)
        assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_runtime_is_exact_complete_r6_and_abi(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertEqual(receipt["candidate"]["package_sha256"], sha(PACKAGE))
        self.assertEqual(receipt["abi"], {
            "display_members": ["oneios-display", "oneios-display.dex", "liboneios-display.so"],
            "owner_abi": 1, "runtime_format": 1, "session_abi": 1})
        self.assertFalse(receipt["kernel_guest"]["kernel_in_runtime_package"])
        self.assertFalse(receipt["kernel_guest"]["metal_addon_in_runtime_package"])
        for name, digest in receipt["candidate"]["six"].items():
            self.assertRegex(digest, r"^[0-9a-f]{64}$")
            self.assertIn(name, ("xnuhost", "oneios-stock-session", "oneios-display",
                                 "oneios-display.dex", "liboneios-display.so", "thermalctl"))
        self.assertEqual(receipt["candidate"]["six"]["xnuhost"],
                         "ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4")
        self.assertEqual(receipt["candidate"]["six"]["oneios-stock-session"],
                         "eed7b40dbc875f636cfbcfbcf7fac2ac5905c5b611e57c52b8f49fb9dba93349")

    def test_control_and_rollback_are_preserved(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertEqual(receipt["control"]["six"]["xnuhost"],
                         "edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41")
        self.assertEqual(receipt["control"]["six"]["oneios-stock-session"],
                         "aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d")
        self.assertTrue(receipt["control"]["unchanged"])
        self.assertEqual(receipt["admission"]["mode"], "CANDIDATE_ONLY")
        self.assertFalse(receipt["admission"]["canonical_switch_modified"])
        self.assertFalse(receipt["admission"]["live_admission_changed"])
        previous = (self.off / "previous-native.sha256").read_text()
        self.assertIn("edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41  xnuhost", previous)
        self.assertEqual(6, len(previous.splitlines()))

    def test_canonical_launcher_does_not_forward_selector(self):
        canonical = CANONICAL.read_text()
        self.assertNotIn("ONEIOS_GPU_BLOB_PREP", canonical)
        owner = OWNER.read_text()
        inner = owner.split('char *const inner_env[]=', 1)[1].split('int pass[]', 1)[0]
        self.assertNotIn("ONEIOS_GPU_BLOB_PREP", inner)
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertTrue(receipt["selector"]["physical_on_blocked_until_candidate_switch_review"])

    def test_candidate_switch_is_one_fixed_assignment_and_receipt_line(self):
        for out, value in ((self.off, "0"), (self.on, "1"), (self.default, "0")):
            switch = (out / "oneios_switch.sh").read_text()
            self.assertEqual(2, switch.count("R6_GPU_BLOB_PREP_CANDIDATE"))
            self.assertEqual(1, switch.count("ONEIOS_GPU_BLOB_PREP=" + value))
            self.assertIn('echo "ONEIOS_GPU_BLOB_PREP=$ONEIOS_GPU_BLOB_PREP"', switch)
            self.assertEqual(2, switch.count("ONEIOS_GPU_BLOB_PREP="))
            for exe in ("bash", "dash"):
                if shutil.which(exe):
                    subprocess.run([exe, "-n", str(out / "oneios_switch.sh")], check=True)
        self.assertEqual(json.loads((self.off / "candidate-admission.json").read_text())["candidate"]["selector"], "OFF")
        self.assertEqual(json.loads((self.on / "candidate-admission.json").read_text())["candidate"]["selector"], "ON")
        self.assertEqual(json.loads((self.default / "candidate-admission.json").read_text())["candidate"]["selector"], "OFF")

    def test_same_runtime_binary_off_on(self):
        a = json.loads((self.off / "candidate-admission.json").read_text())
        b = json.loads((self.on / "candidate-admission.json").read_text())
        self.assertEqual(a["candidate"]["package_sha256"], b["candidate"]["package_sha256"])
        self.assertEqual(a["candidate"]["six"], b["candidate"]["six"])
        self.assertNotEqual(a["candidate"]["switch_sha256"], b["candidate"]["switch_sha256"])
        for out in (self.off, self.on):
            sw = (out / "oneios_switch.sh").read_text()
            for name, digest in json.loads((out / "candidate-admission.json").read_text())["candidate"]["six"].items():
                self.assertEqual(1, sw.count(f"{digest}:{name}"))
            for digest in json.loads((out / "candidate-admission.json").read_text())["control"]["six"].values():
                self.assertNotIn(digest, sw)


    def test_startup_receipt_value_is_exact(self):
        for out, value in ((self.off, "0"), (self.on, "1")):
            switch = (out / "oneios_switch.sh").read_text().splitlines()
            start = switch.index("        # BEGIN R6_GPU_BLOB_PREP_CANDIDATE")
            end = switch.index("        # END R6_GPU_BLOB_PREP_CANDIDATE")
            block = "\n".join(x[8:] for x in switch[start:end + 1])
            r = subprocess.run(["sh", "-c", block + '\nprintf "%s" "$ONEIOS_GPU_BLOB_PREP"'],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(0, r.returncode, r.stderr)
            self.assertEqual(value, r.stdout.splitlines()[-1])

    def test_invalid_or_changed_input_is_refused(self):
        bad = self.tmp / "bad"
        r = make(bad, "invalid")
        self.assertEqual(2, r.returncode)
        self.assertIn("invalid choice", r.stderr)
        copied = self.tmp / "bad.tar.zst"
        shutil.copyfile(PACKAGE, copied)
        with copied.open("r+b") as f:
            f.seek(0); f.write(b"\0")
        out = self.tmp / "changed"
        r = subprocess.run(["python3", str(SCRIPT), "--runtime-package", str(copied),
                            "--output", str(out)], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(2, r.returncode)
        self.assertIn("CANDIDATE_RECEIPT_REFUSED", r.stderr)

if __name__ == "__main__":
    unittest.main()

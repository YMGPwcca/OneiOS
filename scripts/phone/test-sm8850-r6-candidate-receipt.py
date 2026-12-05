import hashlib, json, shutil, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/phone/sm8850-r6-candidate-receipt.py"
CONTROL = Path("/mnt/c/Users/Pwcca/Documents/oneios-physical-control")
BASE_SWITCH = CONTROL / "oneios_switch.sh"
BASE_RETURN = CONTROL / "oneios_return.sh"
PACKAGE = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
CANONICAL = ROOT / "app/switcher/assets/oneios_switch.sh"
OWNER = ROOT / "runtime/xnuhost/tools/stock-session-owner.c"

def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

def make(out, selector=None, payload=False):
    cmd = ["python3", str(SCRIPT), "--output", str(out)]
    if selector is not None:
        cmd += ["--selector", selector]
    if payload:
        cmd += ["--payload"]
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, timeout=90)

class Receipt(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="r6-receipt-test-"))
        cls.off = cls.tmp / "off"
        cls.on = cls.tmp / "on"
        cls.default = cls.tmp / "default"
        cls.payload = cls.tmp / "payload"
        for out, sel in ((cls.off, "off"), (cls.on, "on")):
            r = make(out, sel)
            assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
        r = make(cls.default)
        assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
        r = make(cls.payload, "on", payload=True)
        assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_exact_installed_control_and_export_hashes(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertEqual(receipt["source"]["installed_switch_sha256"], sha(BASE_SWITCH))
        self.assertEqual(receipt["source"]["installed_return_sha256"], sha(BASE_RETURN))
        self.assertEqual(receipt["source"]["oneios"], "07c9b94932908d254e680149a3fb7f9d85b5e76c")
        self.assertEqual(receipt["source"]["oneos"], "8f94b9ad893a6ee9953130f30f118f56daa8bc29")
        self.assertEqual(receipt["control"]["six"]["xnuhost"],
                         "aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1")
        self.assertEqual(receipt["control"]["six"]["oneios-stock-session"],
                         "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de")
        self.assertEqual(receipt["control"]["six"]["oneios-display.dex"],
                         "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479")
        self.assertEqual(receipt["control"]["startup_pin_dex"],
                         "44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced")

    def test_complete_r6_package_and_five_changed_pins(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertEqual(receipt["candidate"]["package_sha256"], sha(PACKAGE))
        self.assertEqual(receipt["candidate"]["six"]["xnuhost"],
                         "ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4")
        self.assertEqual(receipt["candidate"]["six"]["oneios-display.dex"],
                         "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479")
        self.assertEqual(set(receipt["candidate"]["changed_five"]), {
            "xnuhost", "oneios-stock-session", "oneios-display",
            "liboneios-display.so", "thermalctl"})
        self.assertFalse(receipt["kernel_guest"]["kernel_in_runtime_package"])
        self.assertFalse(receipt["kernel_guest"]["metal_addon_in_runtime_package"])

    def test_edge_profile_and_guest_are_preserved(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        edge = receipt["edge"]
        self.assertEqual(edge["spill"], 0)
        self.assertEqual(edge["own_presence"], 1)
        self.assertEqual(edge["cpu_profile"], "default")
        self.assertEqual(edge["cold_run"], 4)
        self.assertEqual(edge["render"], "720x1560@2x")
        self.assertEqual(edge["guest_kernel"],
                         "4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b")
        for out in (self.off, self.on):
            sw = (out / "oneios_switch.sh").read_text()
            for needle in ("oneios-edge-spill=$edge_spill", "oneios-cold-run=4",
                           "--width 720 --height 1560 --scale 2",
                           "guest_pin=4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b",
                           "PERF_CANDIDATE_ONEIOS=07c9b94932908d254e680149a3fb7f9d85b5e76c",
                           "PERF_CANDIDATE_ONEOS=8f94b9ad893a6ee9953130f30f118f56daa8bc29"):
                self.assertIn(needle, sw)

    def test_switch_pins_and_panel_contract(self):
        for out in (self.off, self.on):
            receipt = json.loads((out / "candidate-admission.json").read_text())
            sw = (out / "oneios_switch.sh").read_text()
            for name in ("xnuhost", "oneios-stock-session", "oneios-display",
                         "liboneios-display.so", "thermalctl"):
                self.assertEqual(1, sw.count(f"{receipt['candidate']['six'][name]}:{name}"))
                self.assertNotIn(f"{receipt['control']['six'][name]}:{name}", sw)
            self.assertEqual(1, sw.count(
                "44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced:oneios-display.dex"))
            self.assertEqual(1, sw.count(
                "pin=5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479"))
            self.assertEqual(sha(out / "oneios_return.sh"), sha(BASE_RETURN))
            self.assertEqual(1, sw.count("R6_GPU_BLOB_PREP_CANDIDATE") // 2)
            self.assertEqual(2, sw.count("R6_GPU_BLOB_PREP_CANDIDATE"))
            for exe in ("bash", "dash"):
                if shutil.which(exe):
                    subprocess.run([exe, "-n", str(out / "oneios_switch.sh")], check=True)
                    subprocess.run([exe, "-n", str(out / "oneios_return.sh")], check=True)

    def test_selector_off_on_and_startup_receipt(self):
        a = json.loads((self.off / "candidate-admission.json").read_text())
        b = json.loads((self.on / "candidate-admission.json").read_text())
        self.assertEqual(a["candidate"]["package_sha256"], b["candidate"]["package_sha256"])
        self.assertEqual(a["candidate"]["six"], b["candidate"]["six"])
        self.assertNotEqual(a["candidate"]["switch_sha256"], b["candidate"]["switch_sha256"])
        self.assertTrue(a["selector"]["physical_on_blocked_until_candidate_switch_review"])
        self.assertTrue(b["selector"]["physical_on_blocked_until_candidate_switch_review"])
        for out, value in ((self.off, "0"), (self.on, "1")):
            lines = (out / "oneios_switch.sh").read_text().splitlines()
            start = lines.index("        # BEGIN R6_GPU_BLOB_PREP_CANDIDATE")
            end = lines.index("        # END R6_GPU_BLOB_PREP_CANDIDATE")
            block = "\n".join(x[8:] for x in lines[start:end + 1])
            r = subprocess.run(["sh", "-c", block + '\nprintf "%s" "$ONEIOS_GPU_BLOB_PREP"'],
                               capture_output=True, text=True, timeout=10)
            self.assertEqual(0, r.returncode, r.stderr)
            self.assertEqual(value, r.stdout.splitlines()[-1])

    def test_canonical_launcher_does_not_forward_selector(self):
        canonical = CANONICAL.read_text()
        self.assertNotIn("ONEIOS_GPU_BLOB_PREP", canonical)
        owner = OWNER.read_text()
        inner = owner.split('char *const inner_env[]=', 1)[1].split('int pass[]', 1)[0]
        self.assertNotIn("ONEIOS_GPU_BLOB_PREP", inner)
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertFalse(receipt["admission"]["live_admission_changed"])
        self.assertEqual(receipt["admission"]["mode"], "CANDIDATE_ONLY")

    def test_prior_return_is_not_normal_deadline_qualification(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        self.assertEqual(receipt["recovery"]["session_boot"], "45b20fa3-607a-45df-9947-e89af6917572")
        self.assertEqual(receipt["recovery"]["current_boot"], "72e4dc4a-951e-49a0-897a-f9746880db5b")
        self.assertTrue(receipt["recovery"]["thermal_manifest_stale"])
        self.assertFalse(receipt["recovery"]["prior_return_qualified"])
        self.assertIn("HELPER_EXIT", receipt["recovery"]["prior_return_classification"])

    def test_manifests_and_rollback_are_exact(self):
        receipt = json.loads((self.off / "candidate-admission.json").read_text())
        previous = (self.off / "previous-native.sha256").read_text()
        for name, digest in receipt["control"]["six"].items():
            self.assertIn(f"{digest}  {name}", previous)
        self.assertEqual(6, len(previous.splitlines()))
        self.assertEqual((self.off / "previous-switch.sha256").read_text().split()[0], sha(BASE_SWITCH))
        self.assertEqual((self.off / "previous-return.sha256").read_text().split()[0], sha(BASE_RETURN))
        self.assertIn("4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b", (self.off / "control-image.sha256").read_text())

    def test_payload_contains_exact_six_and_staging_scripts(self):
        receipt = json.loads((self.payload / "candidate-admission.json").read_text())
        for name, digest in receipt["candidate"]["six"].items():
            self.assertEqual(sha(self.payload / "native" / name), digest)
        self.assertTrue((self.payload / "prepare.sh").is_file())
        self.assertTrue((self.payload / "stage.sh").is_file())
        self.assertEqual(sha(self.payload / "oneios_return.sh"), sha(BASE_RETURN))
        r = subprocess.run(["sha256sum", "-c", "payload.sha256"], cwd=self.payload,
                           capture_output=True, text=True)
        self.assertEqual(0, r.returncode, r.stderr)

    def test_prepare_uses_supported_refresh_and_no_rearm(self):
        prep = (self.payload / "prepare.sh").read_text()
        self.assertIn('stage.sh" "$incoming" refresh-stock-runtime', prep)
        self.assertIn("--framework-check run 180 stock-ui-v1 perf-frame cpu-default own-presence-1 edge-spill-0", prep)
        self.assertIn("REARM=NOT_RUN", prep)
        self.assertNotIn("rearm-data", prep)
        for exe in ("bash", "dash"):
            if shutil.which(exe):
                subprocess.run([exe, "-n", str(self.payload / "prepare.sh")], check=True)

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

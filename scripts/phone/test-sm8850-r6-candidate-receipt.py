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

    def receipt(self, out=None):
        return json.loads(((out or self.off) / "candidate-admission.json").read_text())

    def test_exact_installed_control_and_export_hashes(self):
        r = self.receipt()
        self.assertEqual(r["source"]["installed_switch_sha256"], sha(BASE_SWITCH))
        self.assertEqual(r["source"]["installed_return_sha256"], sha(BASE_RETURN))
        self.assertEqual(r["source"]["oneios"], "07c9b94932908d254e680149a3fb7f9d85b5e76c")
        self.assertEqual(r["source"]["oneos"], "8f94b9ad893a6ee9953130f30f118f56daa8bc29")
        self.assertEqual(r["control"]["six"], {
            "xnuhost": "aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1",
            "oneios-stock-session": "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de",
            "oneios-display": "b670ddbc1d9fbcb02fe40e74553cff4ac73d939ea9cb64bbe9e4528a0f07a24c",
            "oneios-display.dex": "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479",
            "liboneios-display.so": "62728b9cbcbb1b16c7154abea4d90df3febb454bc4263c71afb10b523ba790c6",
            "thermalctl": "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f"})

    def test_mixed_candidate_replaces_only_two_runtime_files(self):
        r = self.receipt()
        expected = dict(r["control"]["six"])
        expected["xnuhost"] = "ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4"
        expected["oneios-stock-session"] = "eed7b40dbc875f636cfbcfbcf7fac2ac5905c5b611e57c52b8f49fb9dba93349"
        self.assertEqual(r["candidate"]["six"], expected)
        self.assertEqual(set(r["candidate"]["changed"]), {"xnuhost", "oneios-stock-session"})
        self.assertEqual(set(r["candidate"]["preserved"]), {
            "oneios-display", "oneios-display.dex", "liboneios-display.so", "thermalctl"})
        self.assertTrue(r["candidate"]["mixed_staged_configuration"])
        self.assertEqual(r["candidate"]["package_sha256"], sha(PACKAGE))

    def test_edge_profile_and_guest_are_preserved(self):
        r = self.receipt()
        self.assertEqual((r["edge"]["spill"], r["edge"]["own_presence"], r["edge"]["cpu_profile"]),
                         (0, 1, "default"))
        self.assertEqual(r["edge"]["cold_run"], 4)
        self.assertEqual(r["edge"]["render"], "720x1560@2x")
        self.assertEqual(r["edge"]["guest_kernel"],
                         "4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b")
        for out in (self.off, self.on):
            sw = (out / "oneios_switch.sh").read_text()
            for needle in ("oneios-edge-spill=$edge_spill", "oneios-cold-run=4",
                           "--width 720 --height 1560 --scale 2",
                           "guest_pin=4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b",
                           "R6_CANDIDATE_ONEIOS=828a16cab6d3831b96837a9757397ccc9fe48007",
                           "R6_CANDIDATE_ONEOS=c9580d98040555d50cc3b805fbf870503b39a79f",
                           "R6_CANDIDATE_XNUHOST=ce4ba387298fd616d1654862278e96f7091490d8ebdced8e996bbac0adab2be4",
                           "R6_CANDIDATE_OWNER=eed7b40dbc875f636cfbcfbcf7fac2ac5905c5b611e57c52b8f49fb9dba93349"):
                self.assertIn(needle, sw)
            self.assertNotIn("PERF_CANDIDATE_XNUHOST=aa338c9d", sw)
            self.assertNotIn("PERF_CANDIDATE_OWNER=7263a4cf", sw)

    def test_switch_changes_two_pins_and_preserves_control_display(self):
        for out in (self.off, self.on):
            r = self.receipt(out)
            sw = (out / "oneios_switch.sh").read_text()
            for name in ("xnuhost", "oneios-stock-session"):
                self.assertEqual(1, sw.count(f"{r['candidate']['six'][name]}:{name}"))
                self.assertNotIn(f"{r['control']['six'][name]}:{name}", sw)
            for name in ("oneios-display", "liboneios-display.so", "thermalctl"):
                self.assertEqual(r['candidate']['six'][name], r['control']['six'][name])
                self.assertEqual(1, sw.count(f"{r['control']['six'][name]}:{name}"))
            self.assertEqual(1, sw.count(
                "44cc35c41dfeeea389301cd01f54bbdc8813a1515565650af9887ea3f3e98ced:oneios-display.dex"))
            self.assertEqual(1, sw.count(
                "pin=5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479"))
            self.assertEqual(sha(out / "oneios_return.sh"), sha(BASE_RETURN))
            for exe in ("bash", "dash"):
                if shutil.which(exe):
                    subprocess.run([exe, "-n", str(out / "oneios_switch.sh")], check=True)
                    subprocess.run([exe, "-n", str(out / "oneios_return.sh")], check=True)

    def test_selector_off_on_and_startup_receipt(self):
        a, b = self.receipt(self.off), self.receipt(self.on)
        self.assertEqual(a["candidate"]["six"], b["candidate"]["six"])
        self.assertNotEqual(a["candidate"]["switch_sha256"], b["candidate"]["switch_sha256"])
        for out, value in ((self.off, "0"), (self.on, "1")):
            lines = (out / "oneios_switch.sh").read_text().splitlines()
            start = lines.index("        # BEGIN R6_GPU_BLOB_PREP_CANDIDATE")
            end = lines.index("        # END R6_GPU_BLOB_PREP_CANDIDATE")
            block = "\n".join(x[8:] for x in lines[start:end + 1])
            rr = subprocess.run(["sh", "-c", block + '\nprintf "%s" "$ONEIOS_GPU_BLOB_PREP"'],
                                capture_output=True, text=True, timeout=10)
            self.assertEqual(0, rr.returncode, rr.stderr)
            self.assertEqual(value, rr.stdout.splitlines()[-1])

    def test_payload_has_exact_native_manifest_and_bootstrap(self):
        r = self.receipt(self.payload)
        lines = (self.payload / "native.sha256").read_text().splitlines()
        self.assertEqual(6, len(lines))
        for name, digest in r["candidate"]["six"].items():
            self.assertIn(f"{digest}  {name}", lines)
        self.assertEqual(sorted(p.name for p in (self.payload / "native").iterdir()),
                         ["oneios-stock-session", "xnuhost"])
        for f in ("bootstrap.sh", "prepare.sh", "stage.sh", "oneios_return.sh"):
            self.assertTrue((self.payload / f).is_file())
        b = (self.payload / "bootstrap.sh").read_text()
        self.assertIn("mktemp -d /data/adb/oneios-r6-incoming.", b)
        self.assertIn('chmod 700 "$tmp"', b)
        self.assertIn('exec /system/bin/sh "$tmp/prepare.sh"', b)
        rr = subprocess.run(["sha256sum", "-c", "payload.sha256"], cwd=self.payload,
                            capture_output=True, text=True)
        self.assertEqual(0, rr.returncode, rr.stderr)

    def test_prepare_verifies_bin_and_uses_supported_refresh(self):
        prep = (self.payload / "prepare.sh").read_text()
        self.assertIn('cd "$stage/runtime/bin" && sha256sum -c "$incoming/previous-native.sha256"', prep)
        self.assertIn('cd "$stage/runtime/bin" && sha256sum -c "$incoming/candidate-native.sha256"', prep)
        self.assertIn('"$incoming/stage.sh" "$incoming" refresh-stock-runtime', prep)
        self.assertIn("REARM=NOT_RUN", prep)
        self.assertNotIn("rearm-data", prep)
        for exe in ("bash", "dash"):
            if shutil.which(exe):
                subprocess.run([exe, "-n", str(self.payload / "prepare.sh")], check=True)

    def test_canonical_launcher_does_not_forward_selector(self):
        self.assertNotIn("ONEIOS_GPU_BLOB_PREP", CANONICAL.read_text())
        owner = OWNER.read_text()
        inner = owner.split('char *const inner_env[]=', 1)[1].split('int pass[]', 1)[0]
        self.assertNotIn("ONEIOS_GPU_BLOB_PREP", inner)
        r = self.receipt()
        self.assertEqual(r["admission"]["mode"], "CANDIDATE_ONLY")
        self.assertFalse(r["admission"]["live_admission_changed"])

    def test_prior_return_is_not_normal_deadline_qualification(self):
        r = self.receipt()
        self.assertEqual(r["recovery"]["session_boot"], "45b20fa3-607a-45df-9947-e89af6917572")
        self.assertEqual(r["recovery"]["current_boot"], "72e4dc4a-951e-49a0-897a-f9746880db5b")
        self.assertTrue(r["recovery"]["thermal_manifest_stale"])
        self.assertFalse(r["recovery"]["prior_return_qualified"])
        self.assertIn("HELPER_EXIT", r["recovery"]["prior_return_classification"])

    def test_manifests_and_rollback_are_exact(self):
        r = self.receipt()
        previous = (self.off / "previous-native.sha256").read_text()
        for name, digest in r["control"]["six"].items():
            self.assertIn(f"{digest}  {name}", previous)
        self.assertEqual(6, len(previous.splitlines()))
        self.assertEqual((self.off / "previous-switch.sha256").read_text().split()[0], sha(BASE_SWITCH))
        self.assertEqual((self.off / "previous-return.sha256").read_text().split()[0], sha(BASE_RETURN))
        self.assertIn("4cd9133d90fa77ef0eecdc4950fc05767d010628147f9cd698a3f6ba33ef558b",
                      (self.off / "control-image.sha256").read_text())

    def test_invalid_or_changed_input_is_refused(self):
        bad = self.tmp / "bad"
        rr = make(bad, "invalid")
        self.assertEqual(2, rr.returncode)
        copied = self.tmp / "bad.tar.zst"
        shutil.copyfile(PACKAGE, copied)
        with copied.open("r+b") as f:
            f.seek(0); f.write(b"\0")
        out = self.tmp / "changed"
        rr = subprocess.run(["python3", str(SCRIPT), "--runtime-package", str(copied),
                             "--output", str(out)], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(2, rr.returncode)
        self.assertIn("CANDIDATE_RECEIPT_REFUSED", rr.stderr)

if __name__ == "__main__":
    unittest.main()

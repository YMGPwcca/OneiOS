#!/usr/bin/env python3
"""Offline tests for corrected A/B/C payloads and the A transaction."""

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILDER = ROOT / "scripts/phone/sm8850-stable60-payloads.py"
AHB_BUILDER = ROOT / "scripts/phone/sm8850-ahb-payloads.py"
THV_BUILDER = ROOT / "scripts/phone/sm8850-thermal-v2-payloads.py"
CONTROL = Path("/mnt/c/Users/Pwcca/Documents/oneios-physical-control")
TOKEN = "0123456789abcdef0123456789abcdef"
BOOT = "11111111-2222-3333-4444-555555555555"


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def write_payload(path):
    files = sorted(p for p in path.iterdir() if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
    (path / "payload.sha256").write_text("".join(f"{sha(p)}  {p.name}\n" for p in files))
    files = sorted(p for p in path.iterdir() if p.is_file() and p.name != "review.sha256")
    (path / "review.sha256").write_text("".join(f"{sha(p)}  {p.name}\n" for p in files))


OLD_CPU = ROOT / "out/release/sm8850-stable60-cpu-eff-20261207/CPU/native/oneios-stock-session"
OLD_EFF = ROOT / "out/release/sm8850-stable60-cpu-eff-20261207/EFF/native"


class Payloads(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="stable60-payloads-"))
        cls.out = cls.tmp / "payloads"
        cls.result = subprocess.run(
            ["python3", str(BUILDER), "--output", str(cls.out),
             "--candidate-owner", str(OLD_CPU),
             "--candidate-display", str(OLD_EFF / "oneios-display"),
             "--candidate-lib", str(OLD_EFF / "liboneios-display.so")],
            cwd=ROOT, capture_output=True, text=True, timeout=180,
        )
        assert cls.result.returncode == 0, (cls.result.stdout, cls.result.stderr)
        ahb = subprocess.run(["python3", str(AHB_BUILDER), "--eff", str(cls.out / "EFF"), "--output", str(cls.out / "AHB")],
                             cwd=ROOT, capture_output=True, text=True, timeout=180)
        assert ahb.returncode == 0, (ahb.stdout, ahb.stderr)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_a_preserves_installed_admission_and_native_hashes(self):
        a = self.out / "A"
        admission = json.loads((a / "admission.json").read_text())
        self.assertTrue(admission["native_unchanged"])
        self.assertEqual(admission["base_switch_sha256"],
                         "d0a0455bcb0c8bfe313011bd224d4e1ad5b4b6e3172ab474abb2fd61eb585644")
        self.assertEqual(admission["base_return_sha256"],
                         "34917de6f7a1186dc3aa7ffff8a032e296ca5d667137e29b192bff51000b2094")
        self.assertEqual(sha(a / "oneios_return.sh"),
                         "b41568494187379611195ef3042d7abcdd6dbf9d6952d454d8cdc75acc5d5b22")
        self.assertNotIn("edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41",
                         (a / "oneios_switch.sh").read_text())
        self.assertIn("aa338c9dad2384fb488626507f247c53b947c457623d9a4e4f172952682588c1:xnuhost",
                      (a / "oneios_switch.sh").read_text())
        subprocess.run(["sha256sum", "-c", "expected-scripts.sha256"], cwd=a, check=True,
                       capture_output=True)
        subprocess.run(["sha256sum", "-c", "payload.sha256"], cwd=a, check=True,
                       capture_output=True)
        subprocess.run(["sha256sum", "-c", "review.sha256"], cwd=a, check=True,
                       capture_output=True)
        for name in ("smoke.sh", "collect.sh"):
            self.assertTrue((a / name).is_file())
            self.assertTrue(os.access(a / name, os.X_OK))

    def test_cpu_candidate_is_explicit_and_preserves_a_control(self):
        a = self.out / "A"
        d = self.out / "CPU"
        if not (d / "admission.json").is_file():
            self.skipTest("candidate owner binary not built")
        admission = json.loads((d / "admission.json").read_text())
        self.assertEqual("CPU", admission["variant"])
        self.assertEqual("interactive-v1", admission["policy"]["cpu"])
        self.assertEqual(50, admission["policy"]["cpu_initial_budget"])
        self.assertFalse(admission["native_unchanged"])
        self.assertEqual(["oneios-stock-session"], admission["native_changed"])
        a_switch = (a / "oneios_switch.sh").read_text()
        d_switch = (d / "oneios_switch.sh").read_text()
        self.assertNotIn("ONEIOS_STOCK_CPU_POLICY=", a_switch)
        self.assertIn("FW_STOCK_BUDGET=10", a_switch)
        self.assertEqual(1, d_switch.count("ONEIOS_STOCK_CPU_POLICY=interactive-v1"))
        self.assertNotIn("export ONEIOS_STOCK_CPU_POLICY", d_switch)
        self.assertIn("FW_STOCK_BUDGET=50", d_switch)
        self.assertIn("INITIAL_CPU_DEMAND_PCT=50", d_switch)
        # The candidate differs from A only by the reviewed CPU selector,
        # UI budget and the one new owner admission pin/receipt. All other
        # native and admission entries remain byte-identical.
        expected = d_switch.replace(
            "ONEIOS_STOCK_CPU_POLICY=interactive-v1 ", "", 1)
        expected = expected.replace("FW_STOCK_BUDGET=50", "FW_STOCK_BUDGET=10", 1)
        expected = expected.replace("INITIAL_CPU_DEMAND_PCT=50", "INITIAL_CPU_DEMAND_PCT=10", 1)
        owner = admission["candidate_owner_sha256"]
        old_owner = "7263a4cf54157b0b12d8d622c5ba6f8d424ddea97e9888b6e6c34d15b16086de"
        expected = expected.replace(owner + ":oneios-stock-session",
                                    old_owner + ":oneios-stock-session", 1)
        expected = expected.replace("PERF_CANDIDATE_OWNER=" + owner,
                                    "PERF_CANDIDATE_OWNER=" + old_owner, 1)
        self.assertEqual(a_switch, expected)
        a_admission = json.loads((a / "admission.json").read_text())
        self.assertEqual(a_admission["native"]["xnuhost"], admission["native"]["xnuhost"])
        self.assertNotEqual(a_admission["native"]["oneios-stock-session"],
                            admission["native"]["oneios-stock-session"])
        self.assertEqual(owner, admission["native"]["oneios-stock-session"])
        self.assertIn("stock_deadline_reached()", d_switch)
        for name in ("payload.sha256", "review.sha256", "expected-scripts.sha256"):
            subprocess.run(["sha256sum", "-c", name], cwd=d, check=True,
                           capture_output=True)

    def test_efficiency_candidate_is_explicit_and_preserves_cpu_only(self):
        cpu = self.out / "CPU"
        eff = self.out / "EFF"
        if not (eff / "admission.json").is_file():
            self.skipTest("candidate owner/xnuhost/display binaries not built")
        admission = json.loads((eff / "admission.json").read_text())
        self.assertEqual("EFF", admission["variant"])
        self.assertEqual("interactive-v1", admission["policy"]["cpu"])
        self.assertEqual(["oneios-stock-session", "xnuhost", "oneios-display", "liboneios-display.so"],
                         admission["native_changed"])
        self.assertEqual("work_scoped_uclamp", admission["overlay"][-2])
        self.assertEqual("ahb_write_only_present", admission["overlay"][-1])
        cpu_sw = (cpu / "oneios_switch.sh").read_text()
        eff_sw = (eff / "oneios_switch.sh").read_text()
        self.assertNotIn("ONEIOS_DISPLAY_PRESENT=ahb", cpu_sw)
        self.assertEqual(2, eff_sw.count("ONEIOS_DISPLAY_PRESENT=ahb"))
        self.assertIn("3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960", eff_sw)
        self.assertIn("a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6", eff_sw)
        self.assertIn("c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51", eff_sw)
        self.assertIn("oneios-display|liboneios-display.so", (eff / "stage.sh").read_text())
        self.assertIn("OneiOS write-only frame", eff_sw)
        self.assertNotIn("OneiOS write-only frame", cpu_sw)
        self.assertIn("expect_display_new", (eff / "prepare.sh").read_text())
        for name in ("payload.sha256", "review.sha256", "expected-scripts.sha256"):
            subprocess.run(["sha256sum", "-c", name], cwd=eff, check=True,
                           capture_output=True)

    def test_b_and_c_preserve_native_and_differ_only_by_selector(self):
        b = self.out / "B"
        c = self.out / "C"
        self.assertEqual(sha(b / "oneios_return.sh"), sha(c / "oneios_return.sh"))
        self.assertEqual((b / "native.sha256").read_text(), (c / "native.sha256").read_text())
        self.assertEqual((b / "previous-native.sha256").read_text(),
                         (c / "previous-native.sha256").read_text())
        b_sw = (b / "oneios_switch.sh").read_text()
        c_sw = (c / "oneios_switch.sh").read_text()
        self.assertNotEqual(b_sw, c_sw)
        self.assertEqual(b_sw.replace("ONEIOS_GPU_BLOB_PREP=0", "ONEIOS_GPU_BLOB_PREP=1", 1), c_sw)
        self.assertIn("ONEIOS_GPU_BLOB_PREP=0", b_sw)
        self.assertIn("ONEIOS_GPU_BLOB_PREP=1", c_sw)
        for text in (b_sw, c_sw):
            self.assertIn("sf_present_collector()", text)
            self.assertIn('mktemp "$CTL/.framework.elapsed.XXXXXX"', text)
            self.assertNotIn("edc22242ab58f625e78c651afa6a2390bc2eefcbbfbfa6097a1c9a64a0222c41", text)
            self.assertNotIn("aa0e102a00210a1d6a2100595e32d02f8df3701a6d241f11c098c7149ef08d0d", text)
        for text in ((b / "oneios_return.sh").read_text(), (c / "oneios_return.sh").read_text()):
            self.assertIn("outcome_publish()", text)
            self.assertIn("generation=", text)
        for variant, selector in (("B", "OFF"), ("C", "ON")):
            receipt = json.loads((self.out / variant / "candidate-admission.json").read_text())
            self.assertEqual(selector, receipt["candidate"]["selector"])
            self.assertEqual(sha(self.out / variant / "oneios_switch.sh"),
                             receipt["candidate"]["switch_sha256"])
            self.assertEqual(sha(self.out / variant / "oneios_return.sh"),
                             receipt["candidate"]["return_sha256"])
            self.assertEqual(receipt["candidate"]["recovery_overlay"]["status"], "APPLIED")
            subprocess.run(["sha256sum", "-c", "payload.sha256"], cwd=self.out / variant,
                           check=True, capture_output=True)
            subprocess.run(["sha256sum", "-c", "review.sha256"], cwd=self.out / variant,
                           check=True, capture_output=True)


class APrepare(unittest.TestCase):
    def fixture(self, root, variant="A"):
        stage = root / "stage"
        incoming = root / "incoming"
        fake = root / "fakebin"
        for path in (stage, incoming, fake):
            path.mkdir(mode=0o700)
        for path in (stage / "image", stage / "control", stage / "runtime", stage / "runtime/bin"):
            path.mkdir()
        (stage / "image.ready").write_text("sm8850-ios27-3d-8cpu-600s\n")
        (stage / "data.consumed").write_text("consumed\n")
        (stage / "data.consumed").chmod(0o600)
        (stage / "runtime.conf").write_text("version=sm8850-ios27-3d-8cpu-600s\n")
        for name, value in (("edge-spill", "0"), ("own-presence", "1"),
                            ("cpu-profile", "default"), ("stock-profile", "ui-v1"),
                            ("duration", "180"), ("perf-profile", "frame")):
            (stage / "control" / f"framework.{name}").write_text(value + "\n")
        for name, data in (("kernel.kc", b"kernel"), ("kernel.kc.gpuaddon", b"addon"),
                           ("kernel.kc.trustcache", b"trust")):
            (stage / "image" / name).write_bytes(data)
        native = {}
        for name in ("xnuhost", "oneios-stock-session", "oneios-display",
                     "oneios-display.dex", "liboneios-display.so", "thermalctl"):
            data = (name + "-native").encode().ljust(400, b"0")
            (stage / "runtime/bin" / name).write_bytes(data)
            (stage / "runtime/bin" / name).chmod(0o700 if name in ("xnuhost", "oneios-stock-session", "oneios-display") else 0o400)
            native[name] = hashlib.sha256(data).hexdigest()
        (stage / "runtime.sha256").write_text("".join(f"{native[n]}  bin/{n}\n" for n in native))
        for script in ("oneios_switch.sh", "oneios_return.sh",
                       "oneios_sm8850_thermal_cap.sh",
                       "oneios_sm8850_thermal_takeover_guard.sh", "oneios-watchdog"):
            (stage / script).write_text("#!/system/bin/sh\nexit 0\n")
            (stage / script).chmod(0o700)
        shutil.copyfile((self.payload_dir / "EFF/oneios_switch.sh") if variant in ("AHB", "THV") else (CONTROL / "oneios_switch.sh"), stage / "oneios_switch.sh")
        shutil.copyfile(CONTROL / "oneios_return.sh", stage / "oneios_return.sh")
        # Copy the generated payload, then use a fake preflight switch and a
        # host stage shim. The production prepare script remains untouched.
        src = Path(self.payload_dir) / variant
        for p in src.rglob("*"):
            if p.is_file():
                rel = p.relative_to(src)
                if rel.parts[0] == "native" and variant not in ("CPU", "EFF", "AHB", "THV"):
                    continue
                (incoming / rel).parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(p, incoming / rel)
        (incoming / "oneios_switch.sh").write_text(
            "#!/system/bin/sh\n[ \"$1\" = --framework-check ] && [ \"$2\" = run ] && "
            "[ \"$3\" = 180 ] && [ \"$4\" = stock-ui-v1 ] && [ \"$5\" = perf-frame ] && "
            "[ \"$6\" = cpu-default ] && [ \"$7\" = own-presence-1 ] && "
            "[ \"$8\" = edge-spill-0 ] && exit 0\nexit 2\n")
        (incoming / "oneios_switch.sh").chmod(0o700)
        (incoming / "expected-scripts.sha256").write_text(
            f"{sha(incoming / 'oneios_switch.sh')}  oneios_switch.sh\n"
            f"{sha(incoming / 'oneios_return.sh')}  oneios_return.sh\n")
        (incoming / "stage.sh").write_text(
            "#!/bin/sh\nset -eu\nroot=$TEST_ROOT; stage=$root/stage; incoming=$root/incoming\n"
            "test \"$1\" = \"$incoming\" && test \"$2\" = refresh-stock-runtime\n"
            "mkdir -m 700 -p \"$stage/.rollback/oneos-test\" \"$stage/.rollback/runtime-test\"\n"
            "chmod 700 \"$stage/.rollback\"\n"
            "cp -p \"$stage/oneios_switch.sh\" \"$stage/.rollback/oneos-test/oneios_switch.sh\"\n"
            "cp -p \"$stage/oneios_return.sh\" \"$stage/.rollback/oneos-test/oneios_return.sh\"\n"
            "cp -p \"$stage/runtime\" \"$stage/.rollback/runtime-test/runtime\" 2>/dev/null || true\n"
            "cp -p \"$incoming/oneios_switch.sh\" \"$stage/oneios_switch.sh\"\n"
            "cp -p \"$incoming/oneios_return.sh\" \"$stage/oneios_return.sh\"\n"
            "chmod u+w \"$stage/runtime/bin\"/*\n"
            "cp -p \"$incoming/native\"/* \"$stage/runtime/bin/\"\n"
            "printf 'v1 %s 1\\n' \"$(cat /proc/sys/kernel/random/boot_id)\" > \"$stage/thermal.guard.manifest\"\n"
            "chmod 600 \"$stage/thermal.guard.manifest\"\n")
        (incoming / "stage.sh").chmod(0o700)
        for name in ("prepare.sh", "oneios_switch.sh", "oneios_return.sh"):
            (incoming / name).chmod(0o700)
        for name, body in {
            "getenforce": "#!/bin/sh\necho Enforcing\n",
            "getprop": "#!/bin/sh\ncase \"$1\" in\n"
                       "ro.product.model) echo SM-S948B;; ro.product.device) echo m3q;; "
                       "ro.soc.model) echo SM8850;; "
                       "ro.build.fingerprint) echo samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys;; "
                       "sys.boot_completed) echo 1;; init.svc.zygote) echo running;; "
                       "init.svc.zygote_next) echo running;; *) echo;; esac\n",
            "pidof": "#!/bin/sh\ncase \"$1\" in system_server) echo 4242;; *) exit 1;; esac\n",
        }.items():
            (fake / name).write_text(body)
            (fake / name).chmod(0o700)
        write_payload(incoming)
        return stage, incoming, native

    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix="stable60-a-transaction-"))
        cls.payload_dir = cls.tmp / "payloads"
        subprocess.run(["python3", str(BUILDER), "--output", str(cls.payload_dir),
                        "--candidate-owner", str(OLD_CPU),
                        "--candidate-display", str(OLD_EFF / "oneios-display"),
                        "--candidate-lib", str(OLD_EFF / "liboneios-display.so")],
                       cwd=ROOT, check=True, capture_output=True, timeout=180)
        subprocess.run(["python3", str(AHB_BUILDER), "--eff", str(cls.payload_dir / "EFF"),
                        "--output", str(cls.payload_dir / "AHB")],
                       cwd=ROOT, check=True, capture_output=True, timeout=180)
        subprocess.run(["python3", str(THV_BUILDER), "--eff", str(cls.payload_dir / "EFF"),
                        "--output", str(cls.payload_dir / "THV")],
                       cwd=ROOT, check=True, capture_output=True, timeout=180)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_efficiency_prepare_replaces_owner_xnuhost_and_display(self):
        root = Path(tempfile.mkdtemp(prefix="eff-fixture-"))
        try:
            stage, incoming, native = self.fixture(root, "EFF")
            owner_new = sha(incoming / "native/oneios-stock-session")
            xnu_new = sha(incoming / "native/xnuhost")
            disp_new = sha(incoming / "native/oneios-display")
            lib_new = sha(incoming / "native/liboneios-display.so")
            fake = root / "fakebin"
            env = dict(os.environ)
            env.update({
                "TEST_ROOT": str(root), "ONEIOS_TEST_STAGE": str(stage),
                "ONEIOS_TEST_UID": str(os.getuid()), "ONEIOS_TEST_SHELL": "/bin/sh",
                "PATH": str(fake) + ":" + env["PATH"],
                "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
                "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
                "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
                "ONEIOS_TEST_CONTROL_XNUHOST": native["xnuhost"],
                "ONEIOS_TEST_CONTROL_OWNER": native["oneios-stock-session"],
                "ONEIOS_TEST_CANDIDATE_OWNER_HASH": owner_new,
                "ONEIOS_TEST_CANDIDATE_XNUHOST_HASH": xnu_new,
                "ONEIOS_TEST_CANDIDATE_DISPLAY_HASH": disp_new,
                "ONEIOS_TEST_CANDIDATE_LIB_HASH": lib_new,
                "ONEIOS_TEST_CONTROL_DISPLAY": native["oneios-display"],
                "ONEIOS_TEST_CONTROL_DEX": native["oneios-display.dex"],
                "ONEIOS_TEST_CONTROL_LIB": native["liboneios-display.so"],
                "ONEIOS_TEST_CONTROL_THERMAL": native["thermalctl"],
                "ONEIOS_TEST_PREVIOUS_SWITCH": sha(stage / "oneios_switch.sh"),
                "ONEIOS_TEST_PREVIOUS_RETURN": sha(stage / "oneios_return.sh"),
            })
            result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
            self.assertIn("EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST", result.stdout)
            self.assertIn("EFF_PREFLIGHT=PASS", result.stdout)
            self.assertEqual(xnu_new, sha(stage / "runtime/bin/xnuhost"))
            self.assertEqual(owner_new, sha(stage / "runtime/bin/oneios-stock-session"))
            self.assertEqual(disp_new, sha(stage / "runtime/bin/oneios-display"))
            self.assertEqual(lib_new, sha(stage / "runtime/bin/liboneios-display.so"))
            self.assertEqual(native["oneios-display.dex"], sha(stage / "runtime/bin/oneios-display.dex"))
            self.assertEqual(native["thermalctl"], sha(stage / "runtime/bin/thermalctl"))
        finally:
            shutil.rmtree(root, ignore_errors=True)

    def test_efficiency_prepare_accepts_cpu_only_previous_state(self):
        root = Path(tempfile.mkdtemp(prefix="eff-after-cpu-fixture-"))
        try:
            stage, incoming, native = self.fixture(root, "EFF")
            owner_new = sha(incoming / "native/oneios-stock-session")
            xnu_new = sha(incoming / "native/xnuhost")
            disp_new = sha(incoming / "native/oneios-display")
            lib_new = sha(incoming / "native/liboneios-display.so")
            # The CPU-only candidate changed the owner; it did not change the
            # old xnuhost or display pair.
            shutil.copyfile(incoming / "native/oneios-stock-session",
                            stage / "runtime/bin/oneios-stock-session")
            (stage / "runtime/bin/oneios-stock-session").chmod(0o700)
            fake = root / "fakebin"
            env = dict(os.environ)
            env.update({
                "TEST_ROOT": str(root), "ONEIOS_TEST_STAGE": str(stage),
                "ONEIOS_TEST_UID": str(os.getuid()), "ONEIOS_TEST_SHELL": "/bin/sh",
                "PATH": str(fake) + ":" + env["PATH"],
                "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
                "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
                "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
                "ONEIOS_TEST_CONTROL_XNUHOST": native["xnuhost"],
                "ONEIOS_TEST_CONTROL_OWNER": owner_new,
                "ONEIOS_TEST_CANDIDATE_OWNER_HASH": owner_new,
                "ONEIOS_TEST_CANDIDATE_XNUHOST_HASH": xnu_new,
                "ONEIOS_TEST_CANDIDATE_DISPLAY_HASH": disp_new,
                "ONEIOS_TEST_CANDIDATE_LIB_HASH": lib_new,
                "ONEIOS_TEST_CONTROL_DISPLAY": native["oneios-display"],
                "ONEIOS_TEST_CONTROL_DEX": native["oneios-display.dex"],
                "ONEIOS_TEST_CONTROL_LIB": native["liboneios-display.so"],
                "ONEIOS_TEST_CONTROL_THERMAL": native["thermalctl"],
                "ONEIOS_TEST_PREVIOUS_SWITCH": sha(stage / "oneios_switch.sh"),
                "ONEIOS_TEST_PREVIOUS_RETURN": sha(stage / "oneios_return.sh"),
            })
            result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
            self.assertIn("EFF_CANDIDATE=PREPARED_TWO_FILE_CPU_AND_XNUHOST", result.stdout)
            self.assertEqual(owner_new, sha(stage / "runtime/bin/oneios-stock-session"))
            self.assertEqual(xnu_new, sha(stage / "runtime/bin/xnuhost"))
            self.assertEqual(disp_new, sha(stage / "runtime/bin/oneios-display"))
            self.assertEqual(lib_new, sha(stage / "runtime/bin/liboneios-display.so"))
            self.assertEqual(native["oneios-display.dex"], sha(stage / "runtime/bin/oneios-display.dex"))
            self.assertEqual(native["thermalctl"], sha(stage / "runtime/bin/thermalctl"))
        finally:
            shutil.rmtree(root, ignore_errors=True)

    def test_thermal_v2_prepare_changes_only_the_owner(self):
        root = Path(tempfile.mkdtemp(prefix="thv-fixture-"))
        try:
            stage, incoming, native = self.fixture(root, "THV")
            owner = sha(incoming / "native/oneios-stock-session")
            xnu = sha(incoming / "native/xnuhost")
            disp = sha(incoming / "native/oneios-display")
            dex = native["oneios-display.dex"]
            lib = sha(incoming / "native/liboneios-display.so")
            fake = root / "fakebin"
            env = dict(os.environ)
            env.update({
                "TEST_ROOT": str(root), "ONEIOS_TEST_STAGE": str(stage),
                "ONEIOS_TEST_UID": str(os.getuid()), "ONEIOS_TEST_SHELL": "/bin/sh",
                "PATH": str(fake) + ":" + env["PATH"],
                "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
                "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
                "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
                "ONEIOS_TEST_CONTROL_XNUHOST": native["xnuhost"],
                "ONEIOS_TEST_CONTROL_OWNER": native["oneios-stock-session"],
                "ONEIOS_TEST_CANDIDATE_OWNER_HASH": owner,
                "ONEIOS_TEST_CANDIDATE_XNUHOST_HASH": xnu,
                "ONEIOS_TEST_CANDIDATE_DISPLAY_HASH": disp,
                "ONEIOS_TEST_CANDIDATE_DEX_HASH": dex,
                "ONEIOS_TEST_CANDIDATE_LIB_HASH": lib,
                "ONEIOS_TEST_CONTROL_DISPLAY": native["oneios-display"],
                "ONEIOS_TEST_CONTROL_DEX": native["oneios-display.dex"],
                "ONEIOS_TEST_CONTROL_LIB": native["liboneios-display.so"],
                "ONEIOS_TEST_CONTROL_THERMAL": native["thermalctl"],
                "ONEIOS_TEST_PREVIOUS_SWITCH": sha(stage / "oneios_switch.sh"),
                "ONEIOS_TEST_PREVIOUS_RETURN": sha(stage / "oneios_return.sh"),
            })
            result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
            self.assertIn("THV_CANDIDATE=PREPARED_GRADUATED_MEASURED", result.stdout)
            self.assertIn("THV_PREFLIGHT=PASS", result.stdout)
            self.assertEqual(owner, sha(stage / "runtime/bin/oneios-stock-session"))
            self.assertEqual(xnu, sha(stage / "runtime/bin/xnuhost"))
            self.assertEqual(disp, sha(stage / "runtime/bin/oneios-display"))
            self.assertEqual(dex, sha(stage / "runtime/bin/oneios-display.dex"))
            self.assertEqual(lib, sha(stage / "runtime/bin/liboneios-display.so"))
            self.assertEqual(native["thermalctl"], sha(stage / "runtime/bin/thermalctl"))
        finally:
            shutil.rmtree(root, ignore_errors=True)

    def test_ahb_prepare_migrates_only_the_display_triplet(self):
        root = Path(tempfile.mkdtemp(prefix="ahb-fixture-"))
        try:
            stage, incoming, native = self.fixture(root, "AHB")
            owner = sha(incoming / "native/oneios-stock-session")
            xnu = sha(incoming / "native/xnuhost")
            disp = sha(incoming / "native/oneios-display")
            dex = sha(incoming / "native/oneios-display.dex")
            lib = sha(incoming / "native/liboneios-display.so")
            fake = root / "fakebin"
            env = dict(os.environ)
            env.update({
                "TEST_ROOT": str(root), "ONEIOS_TEST_STAGE": str(stage),
                "ONEIOS_TEST_UID": str(os.getuid()), "ONEIOS_TEST_SHELL": "/bin/sh",
                "PATH": str(fake) + ":" + env["PATH"],
                "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
                "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
                "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
                "ONEIOS_TEST_CONTROL_XNUHOST": native["xnuhost"],
                "ONEIOS_TEST_CONTROL_OWNER": native["oneios-stock-session"],
                "ONEIOS_TEST_CANDIDATE_OWNER_HASH": owner,
                "ONEIOS_TEST_CANDIDATE_XNUHOST_HASH": xnu,
                "ONEIOS_TEST_CANDIDATE_DISPLAY_HASH": disp,
                "ONEIOS_TEST_CANDIDATE_DEX_HASH": dex,
                "ONEIOS_TEST_CANDIDATE_LIB_HASH": lib,
                "ONEIOS_TEST_CONTROL_DISPLAY": native["oneios-display"],
                "ONEIOS_TEST_CONTROL_DEX": native["oneios-display.dex"],
                "ONEIOS_TEST_CONTROL_LIB": native["liboneios-display.so"],
                "ONEIOS_TEST_CONTROL_THERMAL": native["thermalctl"],
                "ONEIOS_TEST_PREVIOUS_SWITCH": sha(stage / "oneios_switch.sh"),
                "ONEIOS_TEST_PREVIOUS_RETURN": sha(stage / "oneios_return.sh"),
            })
            result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
            self.assertIn("AHB_CANDIDATE=PREPARED_DISPLAY_PARENT_HANDLE", result.stdout)
            self.assertIn("AHB_PREFLIGHT=PASS", result.stdout)
            self.assertEqual(owner, sha(stage / "runtime/bin/oneios-stock-session"))
            self.assertEqual(xnu, sha(stage / "runtime/bin/xnuhost"))
            self.assertEqual(disp, sha(stage / "runtime/bin/oneios-display"))
            self.assertEqual(dex, sha(stage / "runtime/bin/oneios-display.dex"))
            self.assertEqual(lib, sha(stage / "runtime/bin/liboneios-display.so"))
            self.assertEqual(native["thermalctl"], sha(stage / "runtime/bin/thermalctl"))
        finally:
            shutil.rmtree(root, ignore_errors=True)

    def test_cpu_prepare_replaces_only_the_owner_and_preserves_five_native(self):
        root = Path(tempfile.mkdtemp(prefix="cpu-fixture-"))
        try:
            stage, incoming, native = self.fixture(root, "CPU")
            owner_new = sha(incoming / "native/oneios-stock-session")
            fake = root / "fakebin"
            env = dict(os.environ)
            env.update({
                "TEST_ROOT": str(root), "ONEIOS_TEST_STAGE": str(stage),
                "ONEIOS_TEST_UID": str(os.getuid()), "ONEIOS_TEST_SHELL": "/bin/sh",
                "PATH": str(fake) + ":" + env["PATH"],
                "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
                "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
                "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
                "ONEIOS_TEST_CONTROL_XNUHOST": native["xnuhost"],
                "ONEIOS_TEST_CONTROL_OWNER": native["oneios-stock-session"],
                "ONEIOS_TEST_CANDIDATE_OWNER_HASH": owner_new,
                "ONEIOS_TEST_CONTROL_DISPLAY": native["oneios-display"],
                "ONEIOS_TEST_CONTROL_DEX": native["oneios-display.dex"],
                "ONEIOS_TEST_CONTROL_LIB": native["liboneios-display.so"],
                "ONEIOS_TEST_CONTROL_THERMAL": native["thermalctl"],
                "ONEIOS_TEST_PREVIOUS_SWITCH": sha(stage / "oneios_switch.sh"),
                "ONEIOS_TEST_PREVIOUS_RETURN": sha(stage / "oneios_return.sh"),
            })
            result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
            self.assertIn("CPU_CANDIDATE=PREPARED_ONE_FILE_OWNER", result.stdout)
            self.assertIn("CPU_POLICY=interactive-v1", result.stdout)
            self.assertIn("CPU_PREFLIGHT=PASS", result.stdout)
            self.assertEqual(owner_new, sha(stage / "runtime/bin/oneios-stock-session"))
            for name in ("xnuhost", "oneios-display", "oneios-display.dex",
                         "liboneios-display.so", "thermalctl"):
                self.assertEqual(native[name], sha(stage / "runtime/bin" / name))
            self.assertEqual("consumed\n", (stage / "data.consumed").read_text())
            self.assertTrue((stage / ".rollback").is_dir())
        finally:
            shutil.rmtree(root, ignore_errors=True)

    def test_a_prepare_installs_only_corrected_scripts_and_preserves_native(self):
        root = Path(tempfile.mkdtemp(prefix="a-fixture-"))
        try:
            stage, incoming, native = self.fixture(root)
            fake = root / "fakebin"
            env = dict(os.environ)
            env.update({
                "TEST_ROOT": str(root), "ONEIOS_TEST_STAGE": str(stage),
                "ONEIOS_TEST_UID": str(os.getuid()), "ONEIOS_TEST_SHELL": "/bin/sh",
                "PATH": str(fake) + ":" + env["PATH"],
                "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
                "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
                "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
                "ONEIOS_TEST_CONTROL_XNUHOST": native["xnuhost"],
                "ONEIOS_TEST_CONTROL_OWNER": native["oneios-stock-session"],
                "ONEIOS_TEST_CONTROL_DISPLAY": native["oneios-display"],
                "ONEIOS_TEST_CONTROL_DEX": native["oneios-display.dex"],
                "ONEIOS_TEST_CONTROL_LIB": native["liboneios-display.so"],
                "ONEIOS_TEST_CONTROL_THERMAL": native["thermalctl"],
            })
            result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
            self.assertIn("A_RECOVERY_OVERLAY=PREPARED", result.stdout)
            self.assertIn("A_RECOVERY_PREFLIGHT=PASS", result.stdout)
            for name, digest in native.items():
                self.assertEqual(digest, sha(stage / "runtime/bin" / name))
            self.assertEqual(sha(incoming / "oneios_switch.sh"), sha(stage / "oneios_switch.sh"))
            self.assertEqual(sha(incoming / "oneios_return.sh"), sha(stage / "oneios_return.sh"))
            self.assertTrue((stage / ".rollback").is_dir())
            self.assertEqual("consumed\n", (stage / "data.consumed").read_text())
        finally:
            shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()

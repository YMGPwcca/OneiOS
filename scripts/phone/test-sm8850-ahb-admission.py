#!/usr/bin/env python3
"""Real-artifact admission/migration regression for the two AHB payloads.

Unlike the transaction fixtures, this test seeds the production prepare.sh
with the actual installed EFF native artifacts and does not override any
ONEIOS_TEST_* hash. It then compares every switch pin, prepare default,
previous/candidate manifest and actual artifact SHA-256.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
AHB1 = ROOT / "out/release/sm8850-ahb-20261207/AHB"
AHB2 = ROOT / "out/release/sm8850-ahb-v2-20261207/AHB2"
EFF = ROOT / "out/release/sm8850-stable60-cpu-eff-20261207/EFF/native"
R6 = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"
EFF_SWITCH = "72a02122adca76832c158184ba04d31442e311b4ec83eabd4086cef50d444990"
XNU = "3900edb147dea8e4082b61fdf6093f250a213d5288b5c4c0744783b47f7d5960"
OWNER1 = "76badbcf38ec6178c39018b937851009d5d775fefe7633a65d2e657d74144a35"
OWNER2 = "b4910aeaabb97e605bee1cfbb0f6045d11825170d318e4affac9eb7158676a5a"
DISPLAY = "a237b983c3de31e93ee854a7dda2fd38176fb0f74a5998f96ffeb1deee6259f6"
OLD_DEX = "5a6d169ead908afbf98874b5b6ae4932c1c820c5bead0216533490057eddb479"
DEX = "bbb19542194a7f4cd245c1ea29b2857055d4d3f1758c0756c2fc83d11176d61e"
OLD_LIB = "c9f8fc184d0273c8e3ccc321fe5b5f88d700ad3803915fd2d5abd7f950243f51"
LIB = "cf074c0fdcd76d7b592e09a66f2bfcf306c90af4b359e4fdc4083ba86ef94578"
THERMAL = "527a81c056f304e0e0b462cf008c3ab791f10acd5b8a7ada9b67df7b1c56208f"


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def pins(switch: Path) -> dict:
    text = switch.read_text()
    found = {}
    for h, n in re.findall(r"([0-9a-f]{64}):(xnuhost|oneios-stock-session|oneios-display\.dex|oneios-display|liboneios-display\.so|thermalctl)", text):
        found[n] = h
    return found


def defaults(prepare: Path) -> dict:
    text = prepare.read_text()
    return dict(re.findall(r"expect_(\w+)=\$\{[^:}]+:-([0-9a-f]{64})\}", text))


def manifest(path: Path) -> dict:
    out = {}
    for line in path.read_text().splitlines():
        h, n = line.split(None, 1)
        out[n.strip()] = h
    return out


class RealAdmission(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not AHB1.is_dir() or not AHB2.is_dir() or not EFF.is_dir() or not R6.is_file():
            raise unittest.SkipTest("real AHB payloads or R6 archive are absent")
        cls.tmp = Path(tempfile.mkdtemp(prefix="ahb-real-admission-"))
        subprocess.run(["tar", "--zstd", "-xf", str(R6), "-C", str(cls.tmp),
                        "lib/oneios-display.dex"], check=True)
        cls.eff_dex = cls.tmp / "lib/oneios-display.dex"
        assert sha(cls.eff_dex) == OLD_DEX

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def fixture(self, root, payload, previous_switch, previous_native):
        stage = root / "stage"; incoming = root / "incoming"; fake = root / "fakebin"
        for p in (stage, incoming, fake): p.mkdir(mode=0o700)
        for p in (stage / "image", stage / "control", stage / "runtime", stage / "runtime/bin"): p.mkdir()
        (stage / "image.ready").write_text("sm8850-ios27-3d-8cpu-600s\n")
        (stage / "data.consumed").write_text("consumed\n"); (stage / "data.consumed").chmod(0o600)
        (stage / "runtime.conf").write_text("version=sm8850-ios27-3d-8cpu-600s\n")
        for n, v in (("edge-spill","0"),("own-presence","1"),("cpu-profile","default"),
                     ("stock-profile","ui-v1"),("duration","180"),("perf-profile","frame")):
            (stage / "control" / f"framework.{n}").write_text(v + "\n")
        for n, b in (("kernel.kc",b"kernel"),("kernel.kc.gpuaddon",b"addon"),("kernel.kc.trustcache",b"trust")):
            (stage / "image" / n).write_bytes(b)
        stage_native = {}
        for n, src in previous_native.items():
            data = Path(src).read_bytes(); (stage / "runtime/bin" / n).write_bytes(data)
            (stage / "runtime/bin" / n).chmod(0o700 if n in ("xnuhost","oneios-stock-session","oneios-display") else 0o400)
            stage_native[n] = sha(stage / "runtime/bin" / n)
        # The thermalctl binary is not present in the workspace. Keep its
        # production pin in the switch/default checks; this one fixture-only
        # value is used so the real prepare transaction can run.
        (stage / "runtime/bin/thermalctl").write_bytes(b"fixture-thermal")
        (stage / "runtime/bin/thermalctl").chmod(0o400)
        stage_native["thermalctl"] = sha(stage / "runtime/bin/thermalctl")
        self.assertEqual(stage_native["oneios-display.dex"], sha(Path(previous_native["oneios-display.dex"])))
        (stage / "runtime.sha256").write_text("".join(f"{stage_native[n]}  bin/{n}\n" for n in stage_native))
        shutil.copyfile(previous_switch, stage / "oneios_switch.sh")
        shutil.copyfile(ROOT / "app/switcher/assets/oneios_return.sh", stage / "oneios_return.sh")
        for s in ("oneios_sm8850_thermal_cap.sh","oneios_sm8850_thermal_takeover_guard.sh","oneios-watchdog"):
            (stage / s).write_text("#!/system/bin/sh\nexit 0\n"); (stage / s).chmod(0o700)
        for p in payload.rglob("*"):
            if p.is_file():
                rel = p.relative_to(payload); (incoming / rel).parent.mkdir(parents=True, exist_ok=True)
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
        for n in ("prepare.sh","oneios_switch.sh","oneios_return.sh"): (incoming / n).chmod(0o700)
        files = sorted(p for p in incoming.rglob("*") if p.is_file() and p.name not in ("payload.sha256", "review.sha256"))
        (incoming / "payload.sha256").write_text(
            "".join(f"{sha(p)}  {p.relative_to(incoming)}\n" for p in files))
        for n, body in {
            "getenforce": "#!/bin/sh\necho Enforcing\n",
            "getprop": "#!/bin/sh\ncase \"$1\" in\n"
                       "ro.product.model) echo SM-S948B;; ro.product.device) echo m3q;; ro.soc.model) echo SM8850;; "
                       "ro.build.fingerprint) echo samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys;; "
                       "sys.boot_completed) echo 1;; init.svc.zygote) echo running;; "
                       "init.svc.zygote_next) echo running;; *) echo;; esac\n",
            "pidof": "#!/bin/sh\ncase \"$1\" in system_server) echo 4242;; *) exit 1;; esac\n",
        }.items():
            (fake / n).write_text(body); (fake / n).chmod(0o700)
        env = dict(os.environ)
        env.update({"TEST_ROOT":str(root), "ONEIOS_TEST_STAGE":str(stage),
                    "ONEIOS_TEST_UID":str(os.getuid()), "ONEIOS_TEST_SHELL":"/bin/sh",
                    # The guest image binaries are not present in this
                    # workspace; these three are fixture-only values. The
                    # native/switch defaults under test are not overridden.
                    "ONEIOS_TEST_CONTROL_KERNEL":sha(stage/"image/kernel.kc"),
                    "ONEIOS_TEST_CONTROL_ADDON":sha(stage/"image/kernel.kc.gpuaddon"),
                    "ONEIOS_TEST_CONTROL_TRUSTCACHE":sha(stage/"image/kernel.kc.trustcache"),
                    "ONEIOS_TEST_CONTROL_THERMAL":sha(stage/"runtime/bin/thermalctl"),
                    "PATH":str(fake)+":"+env["PATH"]})
        result = subprocess.run(["/bin/sh", str(incoming / "prepare.sh")], env=env,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
        return stage, incoming

    def test_bootstrap_handles_bare_names_and_verifies_before_execute(self):
        for payload in (AHB1, AHB2):
            text = (payload / "bootstrap.sh").read_text()
            self.assertIn('d=$(dirname "$path")', text)
            self.assertNotIn("${path%/*}", text)
            self.assertIn('expected=${1:?expected payload.sha256 hash}', text)
            self.assertLess(text.index('expected=${1:?expected payload.sha256 hash}'),
                            text.index('cp -p "$src/payload.sha256"'))
            self.assertLess(text.index('cp -p "$src/payload.sha256"'),
                            text.index("sha256sum -c payload.sha256"))
            self.assertLess(text.index("sha256sum -c payload.sha256"),
                            text.index("exec /system/bin/sh"))

    def test_ahb1_real_defaults_and_pins(self):
        p = pins(AHB1 / "oneios_switch.sh")
        self.assertEqual(p, {"xnuhost":XNU,"oneios-stock-session":OWNER1,"oneios-display":DISPLAY,
                             "oneios-display.dex":DEX,"liboneios-display.so":LIB,"thermalctl":THERMAL})
        self.assertNotIn(OLD_LIB, (AHB1/"oneios_switch.sh").read_text())
        a1 = json.loads((AHB1/"admission.json").read_text())
        self.assertEqual(a1["corrected_switch_sha256"], sha(AHB1/"oneios_switch.sh"))
        self.assertEqual(a1["base_switch_sha256"], EFF_SWITCH)
        d = defaults(AHB1 / "prepare.sh")
        self.assertEqual(d["xnuhost_old"], XNU)
        self.assertEqual(d["owner_old"], OWNER1)
        self.assertEqual(d["display_old"], DISPLAY)
        self.assertEqual(d["dex_old"], OLD_DEX)
        self.assertEqual(d["lib_old"], OLD_LIB)
        self.assertEqual(d["lib_new"], LIB)
        self.assertEqual(d["prev_switch"], EFF_SWITCH)
        self.assertEqual(manifest(AHB1/"previous-native.sha256"),
                         {"xnuhost":XNU,"oneios-stock-session":OWNER1,"oneios-display":DISPLAY,
                          "oneios-display.dex":OLD_DEX,"liboneios-display.so":OLD_LIB,"thermalctl":THERMAL})
        self.assertEqual(manifest(AHB1/"native.sha256"),
                         {"xnuhost":XNU,"oneios-stock-session":OWNER1,"oneios-display":DISPLAY,
                          "oneios-display.dex":DEX,"liboneios-display.so":LIB,"thermalctl":THERMAL})
        root = Path(tempfile.mkdtemp(prefix="ahb1-real-"))
        try:
            stage, _ = self.fixture(root, AHB1, ROOT/"out/release/sm8850-stable60-cpu-eff-20261207/EFF/oneios_switch.sh",
                                    {"xnuhost":EFF/"xnuhost","oneios-stock-session":EFF/"oneios-stock-session",
                                     "oneios-display":EFF/"oneios-display","oneios-display.dex":self.eff_dex,
                                     "liboneios-display.so":EFF/"liboneios-display.so"})
            self.assertEqual(sha(stage/"runtime/bin/oneios-display.dex"), DEX)
            self.assertEqual(sha(stage/"runtime/bin/liboneios-display.so"), LIB)
        finally: shutil.rmtree(root, ignore_errors=True)

    def test_ahb2_real_defaults_and_pins(self):
        p = pins(AHB2 / "oneios_switch.sh")
        self.assertEqual(p, {"xnuhost":XNU,"oneios-stock-session":OWNER2,"oneios-display":DISPLAY,
                             "oneios-display.dex":DEX,"liboneios-display.so":LIB,"thermalctl":THERMAL})
        d = defaults(AHB2 / "prepare.sh")
        self.assertEqual(d["prev_switch"], sha(AHB1 / "oneios_switch.sh"))
        a2 = json.loads((AHB2/"admission.json").read_text())
        self.assertEqual(a2["corrected_switch_sha256"], sha(AHB2/"oneios_switch.sh"))
        self.assertEqual(a2["base_switch_sha256"], sha(AHB1/"oneios_switch.sh"))
        self.assertEqual(d["owner_old"], OWNER1)
        self.assertEqual(d["owner_new"], OWNER2)
        self.assertIn("PERF_CANDIDATE_CPU=interactive-v2", (AHB2/"oneios_switch.sh").read_text())
        collector = (AHB2/"oneios_switch.sh").read_text()
        self.assertIn("BEGIN SF_AHB_LAYER_SELECTION", collector)
        self.assertIn("SF_LAYER_CANDIDATE", collector)
        self.assertIn("selection=%s", collector)
        owner = (AHB2/"native/oneios-stock-session").read_bytes()
        self.assertIn(b"STOCK_CPU_POLICY=interactive-v2", owner)
        self.assertIn("PERF_CANDIDATE_ONEIOS=", (AHB1/"oneios_switch.sh").read_text())
        self.assertIn("PERF_CANDIDATE_ONEOS=", (AHB1/"oneios_switch.sh").read_text())
        self.assertEqual(d["display_old"], DISPLAY)
        self.assertEqual(d["dex_old"], DEX)
        self.assertEqual(d["lib_old"], LIB)
        self.assertEqual(manifest(AHB2/"previous-native.sha256"),
                         {"xnuhost":XNU,"oneios-stock-session":OWNER1,"oneios-display":DISPLAY,
                          "oneios-display.dex":DEX,"liboneios-display.so":LIB,"thermalctl":THERMAL})
        self.assertEqual(manifest(AHB2/"native.sha256"),
                         {"xnuhost":XNU,"oneios-stock-session":OWNER2,"oneios-display":DISPLAY,
                          "oneios-display.dex":DEX,"liboneios-display.so":LIB,"thermalctl":THERMAL})
        root = Path(tempfile.mkdtemp(prefix="ahb2-real-"))
        try:
            stage, _ = self.fixture(root, AHB2, AHB1/"oneios_switch.sh",
                                    {"xnuhost":AHB1/"native/xnuhost","oneios-stock-session":AHB1/"native/oneios-stock-session",
                                     "oneios-display":AHB1/"native/oneios-display","oneios-display.dex":AHB1/"native/oneios-display.dex",
                                     "liboneios-display.so":AHB1/"native/liboneios-display.so"})
            self.assertEqual(sha(stage/"runtime/bin/oneios-stock-session"), OWNER2)
            self.assertEqual(sha(stage/"runtime/bin/liboneios-display.so"), LIB)
        finally: shutil.rmtree(root, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()

import hashlib, json, os, shutil, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CONTROL = Path("/mnt/c/Users/Pwcca/Documents/oneios-physical-control")
STAGER = ROOT / "scripts/phone/framework-stage.sh"
PREPARE = ROOT / "scripts/phone/sm8850-r6-candidate-prepare.sh"
PACKAGE = ROOT / "out/release/oneios-runtime-0.0.0-r6-arm64.tar.zst"

def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

def sha_from_bytes(data):
    return hashlib.sha256(data).hexdigest()

def extract(package, name):
    rel = "lib/" if name == "oneios-display.dex" else "bin/"
    p = subprocess.run(["tar", "--zstd", "-xOf", str(package), rel + name],
                       check=True, capture_output=True)
    return p.stdout

class Transaction(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        src = STAGER.read_text()
        begin = "# BEGIN SM8850_NATIVE_RUNTIME_UPGRADE\n"
        end = "# END SM8850_NATIVE_RUNTIME_UPGRADE"
        assert src.count(begin) == 1 and src.count(end) == 1
        actual = src.split(begin, 1)[1].split(end, 1)[0]
        actual = actual.replace('= 0:600:1 ]', '= "$TEST_UID:600:1" ]')
        actual = actual.replace('= 0:1 ]', '= "$TEST_UID:1" ]')
        old_owner_check = (
            '        "$incoming/runtime-next/bin/oneios-stock-session" --build-info |\n'
            '            grep -q \'SM8850_STOCK_OWNER_ABI=1\' || fail "stock owner ABI mismatch"'
        )
        new_owner_check = (
            '        grep -aq \'SM8850_STOCK_OWNER_ABI=1\' "$incoming/runtime-next/bin/oneios-stock-session" ||\n'
            '            fail "stock owner ABI mismatch"'
        )
        if old_owner_check not in actual:
            raise AssertionError("owner ABI execution line changed")
        actual = actual.replace(old_owner_check, new_owner_check)
        cls.actual = actual
        cls.shells = [x for x in (shutil.which("bash"), shutil.which("sh")) if x]

    def fixture(self, root):
        stage = root / "stage"
        incoming = root / "incoming"
        stage.mkdir(mode=0o700)
        incoming.mkdir(mode=0o700)
        for p in (stage / "image", stage / "control", stage / "runtime",
                  stage / "runtime/bin", incoming / "native"):
            p.mkdir(mode=0o700)
        (stage / "image.ready").write_text("sm8850-ios27-3d-8cpu-600s\n")
        (stage / "runtime.conf").write_text("version=sm8850-ios27-3d-8cpu-600s\nxnuhost=bin/xnuhost\n")
        (stage / "data.consumed").write_text("consumed\n")
        (stage / "data.consumed").chmod(0o600)
        (stage / "control/framework.edge-spill").write_text("0\n")
        (stage / "control/framework.own-presence").write_text("1\n")
        (stage / "control/framework.cpu-profile").write_text("default\n")
        (stage / "control/framework.stock-profile").write_text("ui-v1\n")
        (stage / "control/framework.duration").write_text("180\n")
        (stage / "control/framework.perf-profile").write_text("frame\n")
        # Synthetic control image files; expected hashes are test-injected.
        image = {"kernel.kc": b"kernel-control\n",
                 "kernel.kc.gpuaddon": b"addon-control\n",
                 "kernel.kc.trustcache": b"trustcache-control\n"}
        for name, data in image.items():
            (stage / "image" / name).write_bytes(data)
        # Real R6 candidate bytes. The extracted transaction is adjusted
        # only at its owner --build-info execution line so this host fixture
        # does not execute an Android ARM binary; the ABI marker is checked
        # directly, and the staged bytes remain exactly the R6 package bytes.
        actual_two = {
            "xnuhost": extract(PACKAGE, "xnuhost"),
            "oneios-stock-session": extract(PACKAGE, "oneios-stock-session"),
        }
        old = {}
        for name in ("xnuhost", "oneios-stock-session", "oneios-display",
                     "oneios-display.dex", "liboneios-display.so", "thermalctl"):
            p = stage / "runtime/bin" / name
            p.write_bytes((name + "-CONTROL").encode().ljust(400, b"0"))
            p.chmod(0o700 if name in ("xnuhost", "oneios-stock-session", "oneios-display") else 0o400)
            old[name] = sha(p)
        (stage / "runtime.sha256").write_text("".join(
            f"{old[n]}  bin/{n}\n" for n in old))
        shutil.copyfile(CONTROL / "oneios_switch.sh", stage / "oneios_switch.sh")
        shutil.copyfile(CONTROL / "oneios_return.sh", stage / "oneios_return.sh")
        for n in ("oneios_sm8850_thermal_cap.sh", "oneios_sm8850_thermal_takeover_guard.sh", "oneios-watchdog"):
            (stage / n).write_text("#!/system/bin/sh\nexit 0\n")
            (stage / n).chmod(0o700)
        # Candidate mixed six: R6 xnuhost/owner + installed four.
        candidate = dict(old)
        candidate["xnuhost"] = sha_from_bytes(actual_two["xnuhost"])
        candidate["oneios-stock-session"] = sha_from_bytes(actual_two["oneios-stock-session"])
        for name in ("xnuhost", "oneios-stock-session"):
            p = incoming / "native" / name
            p.write_bytes(actual_two[name])
            p.chmod(0o700)
        shutil.copyfile(CONTROL / "oneios_switch.sh", incoming / "oneios_switch.sh")
        shutil.copyfile(CONTROL / "oneios_return.sh", incoming / "oneios_return.sh")
        shutil.copyfile(PREPARE, incoming / "prepare.sh")
        (incoming / "stage.sh").write_text(self.stage_script())
        for n in ("prepare.sh", "stage.sh", "oneios_switch.sh", "oneios_return.sh"):
            (incoming / n).chmod(0o700)
        (incoming / "native").chmod(0o700)
        old_lines = "".join(f"{old[n]}  {n}\n" for n in old)
        cand_lines = "".join(f"{candidate[n]}  {n}\n" for n in candidate)
        (incoming / "previous-native.sha256").write_text(old_lines)
        (incoming / "candidate-native.sha256").write_text(cand_lines)
        (incoming / "native.sha256").write_text(cand_lines)
        (incoming / "previous-switch.sha256").write_text(f"{sha(CONTROL/'oneios_switch.sh')}  oneios_switch.sh\n")
        (incoming / "previous-return.sha256").write_text(f"{sha(CONTROL/'oneios_return.sh')}  oneios_return.sh\n")
        shutil.copyfile(CONTROL / "thermal.guard.manifest", incoming / "previous-thermal.guard.manifest")
        (incoming / "previous-thermal.sha256").write_text(
            f"{sha(CONTROL/'thermal.guard.manifest')}  previous-thermal.guard.manifest\n")
        (incoming / "control-image.sha256").write_text(
            f"{sha(stage/'image/kernel.kc')}  image/kernel.kc\n"
            f"{sha(stage/'image/kernel.kc.gpuaddon')}  image/kernel.kc.gpuaddon\n"
            f"{sha(stage/'image/kernel.kc.trustcache')}  image/kernel.kc.trustcache\n")
        # Add the fake switch preflight expected after the transaction.
        (incoming / "oneios_switch.sh").write_text(
            "#!/system/bin/sh\n"
            "[ \"$1\" = --framework-check ] && [ \"$2\" = run ] && [ \"$3\" = 180 ] && "
            "[ \"$4\" = stock-ui-v1 ] && [ \"$5\" = perf-frame ] && [ \"$6\" = cpu-default ] && "
            "[ \"$7\" = own-presence-1 ] && [ \"$8\" = edge-spill-0 ] && exit 0\nexit 2\n")
        (incoming / "oneios_switch.sh").chmod(0o700)
        # Stage script copies this preflight switch plus installed return.
        # regenerate payload after all files exist
        payload_files = []
        for p in sorted(incoming.rglob("*")):
            if p.is_file() and p.name != "payload.sha256":
                payload_files.append(p.relative_to(incoming).as_posix())
        (incoming / "payload.sha256").write_text(
            "".join(f"{sha(incoming/r)}  {r}\n" for r in payload_files))
        self.image_hash = {n: sha(stage / "image" / n) for n in image}
        self.old = old
        self.candidate = candidate
        return stage, incoming

    def stage_script(self):
        # The actual framework-stage native transaction, with only the
        # install_stage boundary shimmed to a controlled script publication
        # and a configurable interruption point. Thermal manifest creation is
        # host-simulated after the native function because /sys is not writable
        # in this fixture.
        return r'''#!/bin/sh
set -eu
TEST_ROOT=${TEST_ROOT:?}
TEST_UID=$(id -u)
stage="$TEST_ROOT/stage"
incoming="$TEST_ROOT/incoming"
operation=refresh-stock-runtime
fail() { echo "STAGING REFUSED: $*" >&2; exit 2; }
root_dir() { [ ! -L "$1" ] && [ "$(stat -c '%u:%a' "$1")" = "$TEST_UID:700" ]; }
hash_of() { sha256sum "$1" | cut -d' ' -f1; }
install_stage() {
  cp "$incoming/oneios_switch.sh" "$stage/oneios_switch.sh"
  cp "$incoming/oneios_return.sh" "$stage/oneios_return.sh"
  chmod 700 "$stage/oneios_switch.sh" "$stage/oneios_return.sh"
  if [ "${FAIL_MODE:-}" = after_scripts ]; then exit 91; fi
}
__ACTUAL__
upgrade_native_runtime
printf 'v1 %s 1\n' "$(cat /proc/sys/kernel/random/boot_id)" > "$stage/thermal.guard.manifest"
chmod 600 "$stage/thermal.guard.manifest"
if [ "${FAIL_MODE:-}" = after_runtime ]; then rm -f "$stage/image.ready"; exit 92; fi
exit 0
'''.replace("__ACTUAL__", self.actual)

    def execute(self, stage, incoming, shell, fail_mode=None):
        # prepare.sh is the actual script under test; only its test path,
        # owner, shell and synthetic image hashes are injected.
        env = dict(os.environ)
        env.update({
            "TEST_ROOT": str(stage.parent),
            "ONEIOS_TEST_STAGE": str(stage),
            "ONEIOS_TEST_UID": str(os.getuid()),
            "ONEIOS_TEST_SHELL": shutil.which("sh"),
            "ONEIOS_TEST_CONTROL_KERNEL": sha(stage / "image/kernel.kc"),
            "ONEIOS_TEST_CONTROL_ADDON": sha(stage / "image/kernel.kc.gpuaddon"),
            "ONEIOS_TEST_CONTROL_TRUSTCACHE": sha(stage / "image/kernel.kc.trustcache"),
            "ONEIOS_TEST_CANDIDATE_XNUHOST": self.candidate["xnuhost"],
            "ONEIOS_TEST_CANDIDATE_OWNER": self.candidate["oneios-stock-session"],
        })
        if fail_mode:
            env["FAIL_MODE"] = fail_mode
        # Fake Android property commands; no device access occurs.
        fake = incoming.parent / "fakebin"
        fake.mkdir(exist_ok=True)
        (fake / "getenforce").write_text("#!/bin/sh\necho Enforcing\n")
        (fake / "getprop").write_text(
            "#!/bin/sh\ncase \"$1\" in\n"
            "ro.product.model) echo SM-S948B;; ro.product.device) echo m3q;; "
            "ro.soc.model) echo SM8850;; "
            "ro.build.fingerprint) echo samsung/m3qxxx/m3q:17/CP2A.260605.016/S948BXXS4BZIG_OXM4BZIG:user/release-keys;; "
            "sys.boot_completed) echo 1;; init.svc.zygote) echo running;; "
            "init.svc.zygote_next) echo running;; *) echo;; esac\n")
        (fake / "pidof").write_text("#!/bin/sh\ncase \"$1\" in system_server) echo 4242;; *) exit 1;; esac\n")
        for p in fake.iterdir(): p.chmod(0o700)
        env["PATH"] = str(fake) + ":" + env["PATH"]
        return subprocess.run([shell, str(incoming / "prepare.sh")],
                              env=env, capture_output=True, text=True, timeout=30)

    def test_successful_mixed_prepare_and_exact_rollback(self):
        for shell in self.shells:
            with self.subTest(shell=shell), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                stage, incoming = self.fixture(root)
                old_bytes = {n: (stage / "runtime/bin" / n).read_bytes() for n in self.old}
                result = self.execute(stage, incoming, shell)
                self.assertEqual(0, result.returncode, (result.stdout, result.stderr))
                self.assertIn("CANDIDATE_STAGE=PREPARED_MIXED_R6_TWO_FILE", result.stdout)
                self.assertIn("RECOVERY_PREFLIGHT=PASS", result.stdout)
                self.assertEqual(self.candidate["xnuhost"], sha(stage / "runtime/bin/xnuhost"))
                self.assertEqual(self.candidate["oneios-stock-session"],
                                 sha(stage / "runtime/bin/oneios-stock-session"))
                for n in ("oneios-display", "oneios-display.dex", "liboneios-display.so", "thermalctl"):
                    self.assertEqual(self.old[n], sha(stage / "runtime/bin" / n))
                backups = list((stage / ".rollback").glob("runtime.*"))
                self.assertEqual(1, len(backups))
                for n, data in old_bytes.items():
                    self.assertEqual(data, (backups[0] / "runtime/bin" / n).read_bytes())
                self.assertTrue((stage / "image.ready").is_file())
                self.assertEqual("consumed\n", (stage / "data.consumed").read_text())

    def test_missing_native_manifest_refused_before_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage, incoming = self.fixture(Path(tmp))
            (incoming / "candidate-native.sha256").unlink()
            result = self.execute(stage, incoming, self.shells[0])
            self.assertNotEqual(0, result.returncode)
            self.assertTrue((stage / "image.ready").exists())
            self.assertFalse((stage / ".rollback").exists())

    def test_wrong_hash_refused_before_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage, incoming = self.fixture(Path(tmp))
            text = (incoming / "native.sha256").read_text()
            self.assertIn(self.candidate["xnuhost"], text)
            (incoming / "native.sha256").write_text(
                text.replace(self.candidate["xnuhost"], "0" * 64, 1))
            result = self.execute(stage, incoming, self.shells[0])
            self.assertNotEqual(0, result.returncode)
            self.assertTrue((stage / "image.ready").exists())

    def test_untrusted_incoming_and_wrong_modes_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage, incoming = self.fixture(Path(tmp))
            incoming.chmod(0o755)
            result = self.execute(stage, incoming, self.shells[0])
            self.assertNotEqual(0, result.returncode)
            incoming.chmod(0o700)
            (incoming / "stage.sh").chmod(0o644)
            result = self.execute(stage, incoming, self.shells[0])
            self.assertNotEqual(0, result.returncode)

    def test_incompatible_helper_refused_before_stage(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage, incoming = self.fixture(Path(tmp))
            (incoming / "native/oneios-stock-session").write_text("no ABI marker\n")
            # Recompute the hash entry so the failure is the ABI marker, not
            # a stale manifest.
            h = sha(incoming / "native/oneios-stock-session")
            text = (incoming / "native.sha256").read_text().replace(
                self.candidate["oneios-stock-session"], h)
            (incoming / "native.sha256").write_text(text)
            (incoming / "candidate-native.sha256").write_text(text)
            result = self.execute(stage, incoming, self.shells[0])
            self.assertNotEqual(0, result.returncode)
            self.assertTrue((stage / "image.ready").exists())

    def test_interruption_after_scripts_without_runtime_is_not_admitted(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage, incoming = self.fixture(Path(tmp))
            result = self.execute(stage, incoming, self.shells[0], fail_mode="after_scripts")
            self.assertNotEqual(0, result.returncode)
            # Candidate scripts are present but the old runtime remains; the
            # candidate switch pins the new two, so normal admission must fail.
            self.assertNotEqual(self.candidate["xnuhost"],
                                sha(stage / "runtime/bin/xnuhost"))
            self.assertNotIn("RECOVERY_PREFLIGHT=PASS", result.stdout)

    def test_interruption_after_runtime_removes_ready_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage, incoming = self.fixture(Path(tmp))
            result = self.execute(stage, incoming, self.shells[0], fail_mode="after_runtime")
            self.assertNotEqual(0, result.returncode)
            self.assertFalse((stage / "image.ready").exists())
            self.assertNotIn("RECOVERY_PREFLIGHT=PASS", result.stdout)

if __name__ == "__main__":
    unittest.main()

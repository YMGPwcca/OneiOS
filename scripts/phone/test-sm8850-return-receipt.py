#!/usr/bin/env python3
"""Execute the production return-receipt publisher in a test root.

No phone, root, session, reboot or real /proc access.  The script under test
is app/switcher/assets/oneios_return.sh; ONEIOS_TEST_RECEIPT_ONLY reaches the
same outcome_publish() used by the reboot-only deadline, watcher and guard
paths.  The checks count is printed so a zero exit cannot hide a skipped body.
"""

import os
import shutil
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RETURN = ROOT / "app/switcher/assets/oneios_return.sh"
BOOT = "11111111-2222-3333-4444-555555555555"
GEN = BOOT + ".100.200"


class ReceiptTest(unittest.TestCase):
    total_checks = 0

    def check(self, condition, message=None):
        self.__class__.total_checks += 1
        self.assertTrue(condition, message)

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="oneios-return-receipt."))
        self.stage = self.tmp / "data/local/tmp/oneios"
        (self.stage / "control").mkdir(parents=True)
        (self.tmp / "proc/sys/kernel/random").mkdir(parents=True)
        self.write("proc/sys/kernel/random/boot_id", BOOT + "\n")
        self.write("data/local/tmp/oneios/control/boot", BOOT + "\n")
        self.write("data/local/tmp/oneios/control/watchdog.generation", GEN + "\n")
        

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, rel, text):
        path = self.tmp / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def read(self, rel):
        return (self.tmp / rel).read_text()

    def env(self, **extra):
        env = os.environ.copy()
        env.update({
            "ONEIOS_TEST_ROOT": str(self.tmp),
            "ONEIOS_TEST_RECEIPT_ONLY": "1",
            "ONEIOS_TEST_SH": "/bin/sh",
        })
        env.update(extra)
        return env

    def run_receipt(self, who, generation, body, **extra):
        return subprocess.run(
            ["/bin/sh", str(RETURN), who, generation, body],
            env=self.env(**extra), capture_output=True, text=True, timeout=10,
        )

    def test_one_complete_winner_despite_concurrent_writers(self):
        bodies = [f"failsafe 1700000000 writer-{i} generation={GEN} boot={BOOT}" for i in range(8)]
        procs = [
            subprocess.Popen(
                ["/bin/sh", str(RETURN), "watcher", GEN, body],
                env=self.env(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            for body in bodies
        ]
        for proc in procs:
            proc.wait(timeout=10)
        self.check(True)
        lines = self.read("data/local/tmp/oneios/return.outcome").splitlines()
        self.assertEqual(1, len(lines), lines)
        self.assertIn(lines[0], bodies)
        self.assertIn(f"generation={GEN}", lines[0])
        self.assertIn(f"boot={BOOT}", lines[0])

    def test_interrupted_writer_leaves_no_receipt_and_next_writer_wins(self):
        first = subprocess.Popen(
            ["/bin/sh", str(RETURN), "watcher", GEN, "failsafe 1700000000 interrupted"],
            env=self.env(ONEIOS_TEST_OUTCOME_HOLD="1"),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True,
        )
        ready = self.stage / "control/outcome.ready"
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and not ready.exists():
            time.sleep(0.01)
        self.check(True)
        self.assertTrue(ready.exists(), "writer did not reach the pre-commit hold")
        os.killpg(first.pid, signal.SIGKILL)
        first.wait(timeout=10)
        self.check(True)
        self.assertFalse((self.stage / "return.outcome").exists())

        second = self.run_receipt("watcher", GEN, f"failsafe 1700000001 complete generation={GEN} boot={BOOT}")
        self.check(True)
        self.assertEqual(0, second.returncode, second.stderr)
        self.assertEqual(
            f"failsafe 1700000001 complete generation={GEN} boot={BOOT}\n",
            self.read("data/local/tmp/oneios/return.outcome"),
        )

    def test_stale_generation_cannot_publish(self):
        r = self.run_receipt("watcher", BOOT + ".999.999", "stale")
        self.check(True)
        self.assertNotEqual(0, r.returncode)
        self.assertFalse((self.stage / "return.outcome").exists())

    def test_stale_control_boot_cannot_publish(self):
        self.write("data/local/tmp/oneios/control/boot", "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n")
        r = self.run_receipt("watcher", GEN, "wrong boot")
        self.check(True)
        self.assertNotEqual(0, r.returncode)
        self.assertFalse((self.stage / "return.outcome").exists())

    def test_existing_receipt_is_never_replaced(self):
        self.write("data/local/tmp/oneios/return.outcome", f"first complete generation={GEN}\n")
        r = self.run_receipt("watcher", GEN, "second")
        self.check(True)
        self.assertNotEqual(0, r.returncode)
        self.assertEqual(f"first complete generation={GEN}\n", self.read("data/local/tmp/oneios/return.outcome"))

    def test_concurrent_deadline_and_watcher_keep_one_deadline_receipt(self):
        # Execute the real early reboot-only branch in a test root. Both
        # callers are independent (as on the phone) and both must still reboot.
        self.write("data/local/tmp/oneios/control/framework.return", "reboot\n")
        self.write("data/local/tmp/oneios/control/stopped", "stopped\n")
        self.write("data/local/tmp/oneios/session/return.request", "framework deadline reached at 1476 (deadline 1476)\n")
        self.write("data/local/tmp/oneios/control/state", "running\n")
        self.write("proc/uptime", "1476.00 0.00\n")
        for name, body in {
            "getprop": "#!/bin/sh\nexit 0\n",
            "pidof": "#!/bin/sh\nexit 1\n",
            "sleep": "#!/bin/sh\nexit 0\n",
            "setprop": f"#!/bin/sh\necho \"$*\" >> '{self.tmp}/setprop.log'\n",
        }.items():
            self.write("bin/" + name, body)
            (self.tmp / "bin" / name).chmod(0o755)
        env = self.env(ONEIOS_TEST_FRAMEWORK="1")
        env.pop("ONEIOS_TEST_RECEIPT_ONLY", None)
        procs = [
            subprocess.Popen(["/bin/sh", str(RETURN), who, GEN], env=env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            for who in ("framework-deadline", "watcher")
        ]
        for proc in procs:
            proc.wait(timeout=20)
        self.check(procs[0].returncode != 0 and procs[1].returncode != 0)
        lines = self.read("data/local/tmp/oneios/return.outcome").splitlines()
        self.check(len(lines) == 1, lines)
        self.assertIn("who=framework-deadline", lines[0])
        self.assertIn("generation=" + GEN, lines[0])
        self.assertIn("boot=" + BOOT, lines[0])
        self.check(len((self.tmp / "setprop.log").read_text().splitlines()) == 2)

    def test_deadline_elapsed_marker_is_atomic_and_not_guest_gated(self):
        source = (ROOT / "app/switcher/assets/oneios_switch.sh").read_text()
        self.check('mv -f "$elapsed_tmp" "$CTL/framework.elapsed"' in source)
        self.check('[ -z "$mode" ] || printf' not in source)
        self.check('mktemp "$CTL/.framework.elapsed.XXXXXX"' in source)

    def test_deadline_origin_is_normalised_before_the_race(self):
        # The origin normalisation lives in the reboot-only branch; check the
        # exact source token that makes a watcher receipt say framework-deadline.
        source = RETURN.read_text()
        self.check(True)
        self.assertIn('deadline-or-manual:"framework deadline reached"*) rwho=framework-deadline', source)
        self.assertIn('actor=${WHO}', source)
        self.assertIn('generation=${rgen:-unavailable}', source)

    def test_watcher_deadline_is_bound_and_never_masks_an_early_fault(self):
        source = (ROOT / "app/switcher/assets/oneios_switch.sh").read_text()
        self.check("stock_deadline_reached() {" in source)
        self.assertIn('[ ! -e "$CTL/stock.owner.fault" ] || return 1', source)
        self.assertIn('[ "$(cat "$CTL/framework.launch" 2>/dev/null)" = "$FW_LAUNCH" ]', source)
        self.assertIn('[ "$(cat "$CTL/framework.stock-admission" 2>/dev/null)" =', source)
        self.assertIn('if framework_stock_mode && stock_deadline_reached; then', source)
        self.assertIn('go "framework deadline reached at $(watchdog_now)', source)
        # An early helper fault still reaches the helper-exit branch with its
        # exact reason, even if the watcher wakes after the deadline.
        self.assertIn('go "a framework recovery helper exited${sfault:+ (stock $sfault)}"', source)
        self.assertLess(source.index('stock_deadline_reached; then'),
                        source.index('a framework recovery helper exited${sfault'))

    def test_runner_settles_before_its_outer_proof_expires(self):
        runner = (ROOT / "runtime/xnuhost/src/stock_session_runner.c").read_text()
        owner = (ROOT / "runtime/xnuhost/tools/stock-session-owner.c").read_text()
        self.check("now+XH_STOCK_PROOF_NS>=r->deadline" in runner)
        self.assertIn("STOCK_RUNTIME_DEADLINE_BOUNDARY=settle", runner)
        self.assertIn("deadline_boundary_reported", runner)
        self.assertIn("if(!xhqs_now(&at)&&o->deadline&&at>=o->deadline)return 0;", owner)
        # The controller-result fault path remains before its deadline guard.
        fault_at = owner.index('if(r!=ONEIOS_THERMAL_RUNNING&&r!=ONEIOS_THERMAL_PAUSED)')
        self.assertLess(fault_at, owner.index('at>=o->deadline)return 0;', fault_at))


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(ReceiptTest)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    print(f"RETURN_RECEIPT_CHECKS={ReceiptTest.total_checks}")
    raise SystemExit(0 if result.wasSuccessful() else 1)

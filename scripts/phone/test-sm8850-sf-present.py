#!/usr/bin/env python3
"""Offline tests for the raw SurfaceFlinger presentation classifier and collector."""

import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
FILE = HERE / "sm8850-sf-present.py"
spec = importlib.util.spec_from_file_location("sf_present", FILE)
SF = importlib.util.module_from_spec(spec)
spec.loader.exec_module(SF)

LOG = """SF_COLLECT_BEGIN token=0123456789abcdef0123456789abcdef boot=b generation=g pid=1 source=dumpsys_SurfaceFlinger_latency
SF_SEMANTICS=raw_desired_actual_ready_ns;unique_actual_is_not_guest_frame;compositor_posts_are_not_physical_fps
SF_PROBE mono_s=100 list_rc=0 exact_matches=1
SF_BEGIN mono_s=100 layer=OneiOS display (BLAST)#1
16666666
100 200 300
200 200 400
300 400 500
400 400 600
SF_END rc=0
SF_SUMMARY rows=4 desired_posts=4 valid_actual=4 unique_actual=2 repeated_actual=2 first_actual_ns=200 last_actual_ns=400
SF_PROBE mono_s=101 list_rc=0 exact_matches=0
SF_UNAVAILABLE reason=layer_not_found rc=0 exact_matches=0
SF_COLLECT_END reason=state_ended samples=2 token=0123456789abcdef0123456789abcdef
"""


class Classifier(unittest.TestCase):
    def test_distinguishes_unique_actual_repeated_actual_and_posts(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "sf-present.log"
            path.write_text(LOG)
            result = SF.classify(path)
        self.assertTrue(result["collector_present"])
        self.assertTrue(result["collector_complete"])
        self.assertEqual(4, result["sf_latency_rows"])
        self.assertEqual(4, result["sf_desired_posts"])
        self.assertEqual(2, result["sf_unique_actual_present"])
        self.assertEqual(2, result["sf_repeated_actual_timestamps"])
        self.assertFalse(result["physical_fps_claim"])
        self.assertIsNone(result["physical_fps"])
        self.assertIsNone(result["repeated_frames"])
        self.assertFalse(result["repeated_frames_claim"])
        self.assertIn("layer_not_found", result["unavailable"][0])

    def test_missing_collector_is_unavailable_not_zero_fps(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "sf-present.log"
            path.write_text("")
            result = SF.classify(path)
        self.assertFalse(result["collector_present"])
        self.assertFalse(result["available"])
        self.assertFalse(result["physical_fps_claim"])
        self.assertIsNone(result["physical_fps"])


class Collector(unittest.TestCase):
    TOKEN = "0123456789abcdef0123456789abcdef"

    def test_switch_starts_collection_scoped_to_the_exact_launch(self):
        source = (ROOT / "app/switcher/assets/oneios_switch.sh").read_text()
        self.assertIn("--sf-present", source)
        self.assertIn('"$CTL/framework.launch"', source)
        self.assertIn('sf-present.log"', source)
        self.assertIn("SF_SEMANTICS=", source)
        self.assertIn("compositor_posts_are_not_physical_fps", source)

    def test_efficiency_switch_prefers_the_ahb_child_layer(self):
        switch = ROOT / "out/release/sm8850-stable60-cpu-eff-20261207/EFF/oneios_switch.sh"
        if not switch.is_file():
            self.skipTest("generated EFF payload is not present")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "data/local/tmp/oneios"
            control = stage / "control"
            launch = stage / "launches" / self.TOKEN
            proc = root / "proc/sys/kernel/random"
            bindir = root / "bin"
            for path in (control, launch, proc, bindir):
                path.mkdir(parents=True)
            (proc / "boot_id").write_text("b\n")
            (root / "proc/uptime").write_text("1000.00 0.00\n")
            (control / "boot").write_text("b\n")
            (control / "watchdog.generation").write_text("g\n")
            (control / "framework.launch").write_text(self.TOKEN + "\n")
            (control / "framework.deadline").write_text("1100\n")
            (control / "state").write_text("running\n")
            fake = bindir / "dumpsys"
            fake.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = SurfaceFlinger ] && [ \"$2\" = --list ]; then\n"
                "  echo 'RequestedLayerState{OneiOS display#175 z=0}'\n"
                "  echo 'RequestedLayerState{OneiOS write-only frame#7 z=0}'\n"
                "  echo 'RequestedLayerState{unrelated z=0}'\n"
                "else\n"
                "  echo 16666666\n"
                "  echo '100 200 300'\n"
                "  echo '200 400 500'\n"
                f"  printf 'returned\\n' > '{control / 'state'}'\n"
                "fi\n"
            )
            fake.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "ONEIOS_TEST_ROOT": str(root),
                "ONEIOS_TEST_FRAMEWORK": "1",
                "TEST_ROOT": str(root),
                "PATH": str(bindir) + os.pathsep + env.get("PATH", ""),
            })
            result = subprocess.run(
                ["/bin/sh", str(switch), "--sf-present", self.TOKEN, "g"],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            out = (launch / "sf-present.log").read_text()
            self.assertIn("SF_BEGIN", out)
            self.assertIn("layer=OneiOS write-only frame#7", out)
            self.assertIn("exact_matches=1", out)
            self.assertIn("SF_SUMMARY rows=2", out)
            self.assertIn("unique_actual=2", out)
            parsed = SF.classify(launch / "sf-present.log")
            self.assertTrue(parsed["ahb_child_selected"])
            self.assertFalse(parsed["parent_fallback"])
            self.assertTrue(parsed["ahb_presentation_evidence"])

    def test_actual_switch_mode_writes_raw_rows_and_records_unavailable(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "data/local/tmp/oneios"
            control = stage / "control"
            launch = stage / "launches" / self.TOKEN
            proc = root / "proc/sys/kernel/random"
            bindir = root / "bin"
            for path in (control, launch, proc, bindir):
                path.mkdir(parents=True)
            (proc / "boot_id").write_text("b\n")
            (root / "proc/uptime").write_text("1000.00 0.00\n")
            (control / "boot").write_text("b\n")
            (control / "watchdog.generation").write_text("g\n")
            (control / "framework.launch").write_text(self.TOKEN + "\n")
            (control / "framework.deadline").write_text("1100\n")
            (control / "state").write_text("running\n")
            fake = bindir / "dumpsys"
            fake.write_text(
                "#!/bin/sh\n"
                f"if [ \"$1\" = SurfaceFlinger ] && [ \"$2\" = --list ]; then\n"
                "  echo 'RequestedLayerState{OneiOS display (BLAST)#1 z=0}'\n"
                "  echo 'RequestedLayerState{unrelated z=0}'\n"
                "else\n"
                "  echo 16666666\n"
                "  echo '100 200 300'\n"
                "  echo '200 400 500'\n"
                f"  printf 'returned\\n' > '{control / 'state'}'\n"
                "fi\n"
            )
            fake.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "ONEIOS_TEST_ROOT": str(root),
                "ONEIOS_TEST_FRAMEWORK": "1",
                "TEST_ROOT": str(root),
                "PATH": str(bindir) + os.pathsep + env.get("PATH", ""),
            })
            result = subprocess.run(
                ["/bin/sh", str(ROOT / "app/switcher/assets/oneios_switch.sh"),
                 "--sf-present", self.TOKEN, "g"],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            out = (launch / "sf-present.log").read_text()
            self.assertIn("SF_BEGIN", out)
            self.assertIn("100 200 300", out)
            self.assertIn("SF_SUMMARY rows=2", out)
            self.assertIn("unique_actual=2", out)
            self.assertIn("SF_COLLECT_END", out)
            self.assertIn("selection=parent_fallback", out)
            self.assertIn("SF_LAYER_CANDIDATE RequestedLayerState{OneiOS display", out)
            parsed = SF.classify(launch / "sf-present.log")
            self.assertFalse(parsed["ahb_child_selected"])
            self.assertTrue(parsed["parent_fallback"])
            self.assertFalse(parsed["ahb_presentation_evidence"])
            self.assertIn("ahb_child_not_found", " ".join(parsed["unavailable"]))


    def test_ahb2_generated_collector_prefers_child_and_records_candidates(self):
        switch = ROOT / "out/release/sm8850-ahb-v2-20261207/AHB2/oneios_switch.sh"
        if not switch.is_file():
            self.skipTest("generated AHB2 payload is not present")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "data/local/tmp/oneios"
            control = stage / "control"
            launch = stage / "launches" / self.TOKEN
            proc = root / "proc/sys/kernel/random"
            bindir = root / "bin"
            for path in (control, launch, proc, bindir):
                path.mkdir(parents=True)
            (proc / "boot_id").write_text("b\n")
            (root / "proc/uptime").write_text("1000.00 0.00\n")
            (control / "boot").write_text("b\n")
            (control / "watchdog.generation").write_text("g\n")
            (control / "framework.launch").write_text(self.TOKEN + "\n")
            (control / "framework.deadline").write_text("1100\n")
            (control / "state").write_text("running\n")
            fake = bindir / "dumpsys"
            fake.write_text(
                "#!/bin/sh\n"
                "if [ \"$1\" = SurfaceFlinger ] && [ \"$2\" = --list ]; then\n"
                "  echo 'RequestedLayerState{OneiOS display#175 z=0}'\n"
                "  echo 'RequestedLayerState{OneiOS write-only frame#7 z=0}'\n"
                "  echo 'RequestedLayerState{unrelated z=0}'\n"
                "else\n"
                "  echo 16666666\n"
                "  echo '100 200 300'\n"
                "  echo '200 400 500'\n"
                f"  printf 'returned\\n' > '{control / 'state'}'\n"
                "fi\n"
            )
            fake.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "ONEIOS_TEST_ROOT": str(root),
                "ONEIOS_TEST_FRAMEWORK": "1",
                "TEST_ROOT": str(root),
                "PATH": str(bindir) + os.pathsep + env.get("PATH", ""),
            })
            result = subprocess.run(
                ["/bin/sh", str(switch), "--sf-present", self.TOKEN, "g"],
                env=env, capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            out = (launch / "sf-present.log").read_text()
            self.assertIn("selection=ahb_child", out)
            self.assertIn("SF_LAYER_CANDIDATE RequestedLayerState{OneiOS write-only frame#7", out)
            self.assertIn("SF_SUMMARY rows=2", out)
            parsed = SF.classify(launch / "sf-present.log")
            self.assertTrue(parsed["ahb_child_selected"])
            self.assertFalse(parsed["parent_fallback"])
            self.assertTrue(parsed["ahb_presentation_evidence"])


if __name__ == "__main__":
    unittest.main()

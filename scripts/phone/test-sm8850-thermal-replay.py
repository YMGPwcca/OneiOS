#!/usr/bin/env python3
"""Offline check of the stock-owner thermal replay classifier."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

FILE = Path(__file__).with_name("sm8850-thermal-replay.py")
spec = importlib.util.spec_from_file_location("thermal_replay", FILE)
REPLAY = importlib.util.module_from_spec(spec)
spec.loader.exec_module(REPLAY)

LOG = """STOCK_OWNER_SESSION_BEGIN token=0123456789abcdef0123456789abcdef boot=b profile=ui-v1
STOCK_RUNTIME_SAMPLE ms=1000 cpu_mc=45000 gpu_mc=42000 ddr_mc=43000 battery_dc=314 lrp_dc=338 ap_dc=368 severity=0 quota_pct=35 ready=1
STOCK_CPU_THROTTLE target_mc=70000 cpu_mc=65200 previous_mc=59800 predicted=1 quota_pct=10
STOCK_CFS_SAMPLE token=0123456789abcdef0123456789abcdef boot=b mono_ms=1000 valid=1 quota_pct=10 period_us=20000 nr_periods=2 nr_throttled=2 throttled_time_ns=400000000
STOCK_RUNTIME_SAMPLE ms=1100 cpu_mc=70000 gpu_mc=42000 ddr_mc=43000 battery_dc=314 lrp_dc=338 ap_dc=368 severity=0 quota_pct=10 ready=1
STOCK_CPU_THROTTLE target_mc=70000 cpu_mc=70000 previous_mc=65000 predicted=0 quota_pct=10
STOCK_RUNTIME_SAMPLE ms=1200 cpu_mc=45000 gpu_mc=42000 ddr_mc=43000 battery_dc=350 lrp_dc=338 ap_dc=368 severity=0 quota_pct=10 ready=1
STOCK_CPU_THROTTLE target_mc=70000 cpu_mc=55000 previous_mc=45000 predicted=0 quota_pct=10
STOCK_OWNER_EXIT=0
"""


class Replay(unittest.TestCase):
    def test_attributes_prediction_measurement_and_auxiliary(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "stock-owner.log"
            path.write_text(LOG)
            result = REPLAY.replay(path, "0123456789abcdef0123456789abcdef")
        self.assertEqual(3, result["runtime_samples"])
        self.assertEqual(3, result["owner_ready_samples"])
        self.assertEqual("NOT_IN_THIS_LOG", result["guest_userspace_ready"])
        self.assertEqual(3, result["throttle_markers"])
        self.assertEqual(1, result["throttle_causes"]["predictive_approach"])
        self.assertEqual(1, result["throttle_causes"]["measured_cpu_target"])
        self.assertEqual(2, result["cfs_throttled_periods"])
        self.assertTrue(result["owner_ready_is_not_guest_ready"])

    def test_scopes_to_matching_boot_and_token(self):
        second = """STOCK_OWNER_SESSION_BEGIN token=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa boot=bbbb profile=ui-v1
STOCK_RUNTIME_SAMPLE ms=2000 cpu_mc=65000 gpu_mc=40000 ddr_mc=40000 battery_dc=300 lrp_dc=300 ap_dc=300 severity=0 quota_pct=10 ready=1
STOCK_OWNER_EXIT=0
"""
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "stock-owner.log"
            path.write_text(LOG + second)
            result = REPLAY.replay(path, "0123456789abcdef0123456789abcdef", "b")
            wrong_boot = REPLAY.replay(path, "0123456789abcdef0123456789abcdef", "other")
        self.assertEqual(3, result["runtime_samples"])
        self.assertEqual(3, result["throttle_markers"])
        self.assertEqual(0, wrong_boot["runtime_samples"])
        self.assertEqual("b", result["session_boot"])


if __name__ == "__main__":
    unittest.main()

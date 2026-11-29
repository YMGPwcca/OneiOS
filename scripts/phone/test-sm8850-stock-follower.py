#!/usr/bin/env python3
"""Offline packaging gate: detect duplicated here-strings and shell corruption.
Windows runner also parses the real PowerShell before any device access.
"""
from pathlib import Path
import re
import subprocess
import unittest

HERE = Path(__file__).resolve().parent

class FollowerTests(unittest.TestCase):
    def test_single_follower_and_embedded_shell(self):
        s = (HERE / "sm8850-stock-follow-windows.ps1").read_text()
        for marker in ("$Status=@'", "$Collect=@'", "$Clock=[Diagnostics.Stopwatch]",
                       "$faultReceipt=", "SESSION_RESULT=GUEST_READY_NOT_OBSERVED"):
            self.assertEqual(s.count(marker), 1, marker)
        blocks = re.findall(r"(?ms)^\$(Status|Collect)=@'\n(.*?)\n'@$", s)
        self.assertEqual([name for name, _ in blocks], ["Status", "Collect"])
        for name, body in blocks:
            subprocess.run(["bash", "-n"], input=body, text=True, check=True)
        status = blocks[0][1]
        self.assertIn(r"^OneiOS display ?\(BLAST\)(#[0-9]+)?$", status)
        self.assertIn(r"^OneiOS display(#[0-9]+)?$", status)
        self.assertEqual(status.count("SF_PROBE token="), 1)

    def test_parse_precedes_device_access_and_launch(self):
        s = (HERE / "sm8850-stock-cpu-windows.ps1").read_text()
        parse = "$FollowBlock = [scriptblock]::Create("
        self.assertEqual(s.count(parse), 1)
        self.assertLess(s.index(parse), s.index("Run-Adb 15 'get-state'"))
        self.assertLess(s.index(parse), s.index("Run-Adb 20 $LaunchCommand"))
        self.assertIn("& $FollowBlock -Bundle $Bundle -Token $Token -SessionBoot $SessionBoot", s)

if __name__ == "__main__":
    unittest.main()

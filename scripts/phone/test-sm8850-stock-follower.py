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

    def test_observed_one_ui_9_layer_listing_and_ambiguity(self):
        s = (HERE / "sm8850-stock-follow-windows.ps1").read_text()
        body = s.split("# BEGIN SF_EXACT_LAYER_SELECTION", 1)[1].split("# END SF_EXACT_LAYER_SELECTION", 1)[0]
        body = 'listed=$(cat)\n' + body + '\nprintf "COUNT=%s\\nLAYER=%s\\n" "$count" "$layer"'
        cases = (
            ("RequestedLayerState{OneiOS display#233 z=2147483646}", 1, "OneiOS display#233"),
            ("OneiOS display#233", 1, "OneiOS display#233"),
            ("RequestedLayerState{OneiOS display#233 z=2147483646}\n"
             "RequestedLayerState{OneiOS display (BLAST)#234 z=0}", 1, "OneiOS display (BLAST)#234"),
            ("RequestedLayerState{OneiOS display(BLAST)#234 z=-1}", 1, "OneiOS display(BLAST)#234"),
            ("RequestedLayerState{OneiOS display#233 z=1}\n"
             "RequestedLayerState{OneiOS display#234 z=2}", 2, None),
            ("RequestedLayerState{OneiOS display(BLAST)#233 z=1}\n"
             "RequestedLayerState{OneiOS display(BLAST)#234 z=2}", 2, None),
            ("RequestedLayerState{OneiOS display#233 z=1}\n"
             "OneiOS display#233", 2, None),
            ("RequestedLayerState{OneiOS display(BLAST)#233 z=1}\n"
             "OneiOS display(BLAST)#233", 2, None),
            ("", 0, ""),
            ("RequestedLayerState{Other OneiOS display#233 z=1}\n"
             "RequestedLayerState{OneiOS display background#233 z=1}\n"
             "RequestedLayerState{OneiOS display#233 z=1 other=2}\n"
             "OneiOS display#233 suffix", 0, ""),
        )
        for listing, count, layer in cases:
            with self.subTest(listing=listing):
                p = subprocess.run(["sh", "-c", body], input=listing+"\n",
                                   text=True, capture_output=True, check=True)
                self.assertEqual("COUNT="+str(count), p.stdout.splitlines()[0])
                if layer is not None:
                    self.assertEqual("LAYER="+layer, p.stdout.splitlines()[1])
        self.assertIn('if [ "$list_rc" = 0 ] && [ "$count" = 1 ]; then', s)

    def test_parse_precedes_device_access_and_launch(self):
        s = (HERE / "sm8850-stock-cpu-windows.ps1").read_text()
        parse = "$FollowBlock = [scriptblock]::Create("
        self.assertEqual(s.count(parse), 1)
        self.assertLess(s.index(parse), s.index("Run-Adb 15 'get-state'"))
        self.assertLess(s.index(parse), s.index("Run-Adb 20 $LaunchCommand"))
        self.assertIn("& $FollowBlock -Bundle $Bundle -Token $Token -SessionBoot $SessionBoot", s)

if __name__ == "__main__":
    unittest.main()

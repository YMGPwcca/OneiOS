#!/usr/bin/env python3
from pathlib import Path
import re
import subprocess
import unittest
HERE = Path(__file__).resolve().parent

class EdgeHost(unittest.TestCase):
    def test_installer_only_updates_switcher_and_rearms(self):
        s = (HERE / "sm8850-stock-edge-install.sh").read_text()
        subprocess.run(["bash", "-n"], input=s, text=True, check=True)
        self.assertNotIn("refresh-stock-runtime", s)
        self.assertNotIn("upgrade-kernel", s)
        self.assertIn("previous-switch.sha256", s)
        self.assertEqual(s.count('set -- "$@" own-presence-1 "edge-spill-$edge"'), 2)
        self.assertLess(s.index("STORAGE_REFUSED"), s.index('stage.sh "$incoming" upgrade'))
        self.assertLess(s.index("VERIFY EXACT INSTALLED VM/SCHED BASELINE"), s.index('stage.sh "$incoming" upgrade'))
        self.assertLess(s.index('stage.sh "$incoming" upgrade'), s.index('stage.sh "$incoming" rearm-data'))
        self.assertNotIn("prune-retired", s)

    def test_runner_parse_and_propagate(self):
        s = (HERE / "sm8850-stock-edge-windows.ps1").read_text()
        launch = re.findall(r"(?ms)^\$Launch = @'\n(.*?)\n'@$", s)
        self.assertEqual(len(launch), 1)
        subprocess.run(["bash", "-n"], input=launch[0], text=True, check=True)
        self.assertIn('default:1:0|default:1:1|default:1:2', launch[0])
        self.assertIn('set -- "$@" own-presence-1 "edge-spill-$edge"', launch[0])
        self.assertIn('launch "$token" "$profile" "$own" "$edge"', launch[0])
        self.assertIn('$Token $MH $CpuProfile $Own $EdgeSpill', s)
        self.assertIn('$Token $CpuProfile $Own $EdgeSpill', s)
        self.assertLess(s.index('$FollowBlock = [scriptblock]::Create('), s.index('Run-Adb 15'))
        self.assertIn("control/framework.edge-spill", (HERE / "sm8850-stock-follow-windows.ps1").read_text())

if __name__ == "__main__":
    unittest.main()

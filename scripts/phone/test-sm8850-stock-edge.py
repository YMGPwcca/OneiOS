#!/usr/bin/env python3
from pathlib import Path
import re
import subprocess
import unittest
HERE = Path(__file__).resolve().parent

class EdgeHost(unittest.TestCase):
    def test_installer_only_updates_switcher_and_display_dex_then_rearms(self):
        s = (HERE / "sm8850-stock-edge-install.sh").read_text()
        subprocess.run(["bash", "-n"], input=s, text=True, check=True)
        self.assertNotIn("refresh-stock-runtime", s)
        self.assertIn('stage.sh "$incoming" refresh-stock-display', s)
        self.assertIn("previous-native.sha256",s)
        stage = (HERE / "framework-stage.sh").read_text()
        self.assertIn('[ "$name" = oneios-display.dex ] || source="$old"',stage)
        self.assertLess(s.index('stage.sh "$incoming" refresh-stock-display'),s.index('stage.sh "$incoming" rearm-data'))
        self.assertNotIn("upgrade-kernel", s)
        self.assertIn("previous-switch.sha256", s)
        self.assertEqual(s.count('set -- "$@" own-presence-1 "edge-spill-$edge"'), 2)
        self.assertLess(s.index("STORAGE_REFUSED"), s.index('stage.sh "$incoming" upgrade'))
        self.assertLess(s.index("VERIFY EXACT INSTALLED VM/SCHED BASELINE"), s.index('stage.sh "$incoming" upgrade'))
        self.assertLess(s.index('stage.sh "$incoming" upgrade'), s.index('stage.sh "$incoming" rearm-data'))
        self.assertNotIn("prune-retired", s)

    def test_aux_gate_matches_stock_owner_and_rejects_before_rearm(self):
        s = (HERE / "sm8850-stock-edge-install.sh").read_text()
        body = s.split("# BEGIN AUX_STARTUP_GATE", 1)[1].split("# END AUX_STARTUP_GATE", 1)[0]
        body += '''
read_aux() {
    case "$1" in
        */battery/temp) printf '%s\\n' "$B" ;;
        */battery/lrp) printf '%s\\n' "$L" ;;
        */temperature) printf '%s\\n' "$A" ;;
        *) return 2 ;;
    esac
}
B=$1; L=$2; A=$3; check_aux_cool
'''
        cases = (
            ("339","369","449",0), ("320","350","430",0),
            ("340","369","449",2), ("339","370","449",2),
            ("339","369","450",2), ("347","360","372",2),
            ("378","383","408",2), ("","350","430",2),
            ("32x","350","430",2), ("-1","350","430",2),
            ("99999","350","430",2), ("320","350\n350","430",2),
            ("320","1201","430",2),
        )
        for b,l,a,expected in cases:
            with self.subTest(battery=b,lrp=l,ap=a):
                p = subprocess.run(["sh","-c",body,"test",b,l,a],capture_output=True,text=True)
                self.assertEqual(expected,p.returncode,p.stdout+p.stderr)
        calls = [m.start() for m in re.finditer(r"(?m)^check_aux_cool$",s)]
        self.assertEqual(2,len(calls))
        self.assertLess(calls[0],s.index("incoming=$(mktemp"))
        self.assertLess(calls[1],s.index('stage.sh "$incoming" rearm-data'))
        self.assertGreater(calls[1],s.index('stage.sh "$incoming" upgrade'))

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

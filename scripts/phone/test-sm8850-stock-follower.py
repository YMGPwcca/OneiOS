#!/usr/bin/env python3
"""Offline packaging gate: detect duplicated here-strings and shell corruption.
Windows runner also parses the real PowerShell before any device access.
"""
from pathlib import Path
import re
import subprocess
import tempfile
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

    def test_exact_same_boot_prestop_receipt(self):
        s = (HERE / "sm8850-stock-follow-windows.ps1").read_text()
        helpers = re.findall(r"(?ms)^# BEGIN EXACT_PRESTOP_RETURN\n(.*?)^# END EXACT_PRESTOP_RETURN$", s)
        self.assertEqual(2, len(helpers))
        self.assertEqual(helpers[0], helpers[1])
        # Mock only Android-specific probes; all file and receipt checks are real.
        helper = helpers[0].replace("cat /proc/sys/kernel/random/boot_id", "printf '%s' \"$CURRENT\"")
        tok = "a"*32
        boot = "231926c1-3244-43e0-af11-c91d2f1f1ba0"
        with tempfile.TemporaryDirectory() as td:
            st = Path(td)
            ctl = st / "control"
            ctl.mkdir()
            launches = st / "launches" / tok
            launches.mkdir(parents=True)
            defaults = {
                ctl/"boot": boot+"\n", ctl/"framework.launch": tok+"\n",
                ctl/"state": "returned\n", st/"return.outcome": "inplace 1795950000 One UI was never stopped\n",
                launches/"exit": "4\n",
            }
            mock = '''
getprop() { case "$1" in sys.boot_completed) printf '%s' "$COMPLETE";; init.svc.zygote) printf '%s' "$ZYGOTE";; esac; }
pidof() { if [ "$1" = system_server ]; then printf '%s' "$SS"; else [ "$ACTIVE" = 0 ] || printf '1234'; fi; }
CURRENT=$4; COMPLETE=$5; ZYGOTE=$6; SS=$7; ACTIVE=$8
'''
            cases = (
                ({}, boot,"1","running","9278","0",0),
                ({ctl/"state":"running\n"},boot,"1","running","9278","0",1),
                ({ctl/"stopped":"1\n"},boot,"1","running","9278","0",1),
                ({st/"return.outcome":"inplace 1795950000 other\n"},boot,"1","running","9278","0",1),
                ({st/"return.outcome":None},boot,"1","running","9278","0",1),
                ({st/"return.outcome":"inplace 1795950000 One UI was never stopped\nextra\n"},boot,"1","running","9278","0",1),
                ({ctl/"framework.launch":"b"*32+"\n"},boot,"1","running","9278","0",1),
                ({ctl/"boot":"other\n"},boot,"1","running","9278","0",1),
                ({launches/"exit":None},boot,"1","running","9278","0",1),
                ({launches/"exit":"no\n"},boot,"1","running","9278","0",1),
                ({launches/"exit":"999\n"},boot,"1","running","9278","0",1),
                ({},"other","1","running","9278","0",1),
                ({},boot,"0","running","9278","0",1),
                ({},boot,"1","stopped","9278","0",1),
                ({},boot,"1","running","","0",1),
                ({},boot,"1","running","9278","1",1),
            )
            for changes,cur,complete,zygote,ss,active,expected in cases:
                for f in set(defaults) | {ctl/"stopped"}:
                    f.unlink(missing_ok=True)
                for f,value in (defaults | changes).items():
                    if value is not None: f.write_text(value)
                p = subprocess.run(["sh","-c",helper+mock+'\nexact_prestop_return "$1" "$2" "$3"',
                                    "test",td,tok,boot,cur,complete,zygote,ss,active],capture_output=True,text=True)
                self.assertEqual(expected,p.returncode,(changes,cur,complete,zygote,ss,active,p.stderr))
        self.assertIn('$kv.early_return -eq \'1\'',s)
        self.assertIn('return_kind=PRE_STOP_SAME_BOOT',s)
        self.assertIn('flock -n 0 0<&8',s)
        self.assertIn("SESSION_RESULT=PRE_STOP_RETURN",s)

    def test_parse_precedes_device_access_and_launch(self):
        s = (HERE / "sm8850-stock-cpu-windows.ps1").read_text()
        parse = "$FollowBlock = [scriptblock]::Create("
        self.assertEqual(s.count(parse), 1)
        self.assertLess(s.index(parse), s.index("Run-Adb 15 'get-state'"))
        self.assertLess(s.index(parse), s.index("Run-Adb 20 $LaunchCommand"))
        self.assertIn("& $FollowBlock -Bundle $Bundle -Token $Token -SessionBoot $SessionBoot", s)

if __name__ == "__main__":
    unittest.main()

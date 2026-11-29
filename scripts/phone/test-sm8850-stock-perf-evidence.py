#!/usr/bin/env python3
import unittest
from sm8850_stock_perf_evidence import analyze, cfs, present

TOKEN="a"*32
BOOT="abcd"
META={"launch_id":TOKEN,"boot_id":BOOT}
PREFIX=f"STOCK_CFS_SAMPLE token={TOKEN} boot={BOOT} "
def c(ms,p,t,ns):
    return PREFIX+f"mono_ms={ms} valid=1 quota_pct=40 nr_periods={p} nr_throttled={t} throttled_time_ns={ns}"
def sf(rows, name="OneiOS display#2", rc=0):
    return f"SF_BEGIN token={TOKEN} boot={BOOT} layer={name}\n16666667\n"+rows+f"\nSF_END rc={rc}\n"

class Tests(unittest.TestCase):
    def test_cfs_delta(self):
        data="\n".join([c(1000,10,2,100),c(2000,20,7,500),c(3000,30,7,500)])
        r=cfs(data,META,[{"mono_ms":3000,"window_ms":2000}])
        self.assertEqual(r["totals"],{"nr_periods":20,"nr_throttled":5,"throttled_time_ns":400})
        self.assertEqual(r["display_windows"][0]["covered_ms"],2000)
    def test_invalid_and_other_token(self):
        data="\n".join([c(1000,10,2,100),PREFIX+"mono_ms=2000 valid=0 quota_pct=40",
                        c(3000,30,7,500),c(4000,1,0,0),c(5000,10,2,100).replace(TOKEN,"b"*32)])
        r=cfs(data,META,[])
        self.assertIsNone(r["totals"])
        self.assertEqual(r["rejected"],2)
    def test_present_dedupe(self):
        a="1 1000000000 2\n1 1016666667 2\n1 1033333334 2"
        r=present(sf(a)+sf(a),META,{"start_ms":900,"end_ms":1100})
        self.assertEqual(r["all_observed"]["gaps"],2)
        self.assertEqual(r["snapshots"],2)
    def test_present_exact_blast_layer(self):
        rows="1 1000000000 2\n1 1016666667 2"
        for name in ("OneiOS display(BLAST)#2", "OneiOS display (BLAST)#2"):
            self.assertEqual(present(sf(rows,name),META,{})["all_observed"]["gaps"],1)
        for name in ("OneiOS display background#2", "Other OneiOS display#2"):
            self.assertEqual(present(sf(rows,name),META,{})["all_observed"]["gaps"],0)
    def test_present_invalid(self):
        a="1 9223372036854775807 2\n0 0 0\n1 1000000000 2"
        r=present(sf(a)+sf("1 1020000000 2\n1 1040000000 2",rc=1),META,{"start_ms":0,"end_ms":5000})
        self.assertEqual(r["all_observed"]["gaps"],0)
        self.assertEqual(r["status"],"UNAVAILABLE")
    def test_panel_observations(self):
        from sm8850_stock_perf_evidence import panel_observations
        p = f"PANEL_SAMPLE token={TOKEN} boot={BOOT} uptime_s=42 ready=1 brightness=22 actual_brightness=NA max_brightness=12750 bl_power=0"
        probe = f"SF_PROBE token={TOKEN} boot={BOOT} uptime_s=42 list_rc=0 exact_matches=0"
        r = panel_observations(p+"\n"+p.replace(TOKEN,"b"*32)+"\n"+probe,META)
        self.assertEqual(len(r["samples"]),1)
        self.assertEqual(r["samples"][0]["brightness"],22)
        self.assertNotIn("actual_brightness",r["samples"][0])
        self.assertEqual(r["sf_probes"][0]["exact_matches"],0)
    def test_manual_proxy(self):
        host="[ 2.000] xnuhost I input: touch: 15 frames in 1000 ms, 1 contact\n[ 9.000] xnuhost I input: touch: 12 frames in 1000 ms, 1 contact"
        display="oneios-display: perf: mono_ms=7000 window_ms=5000 posts=100 active_cadence=27.38 active_gaps=99 active_over_60=60 active_over_120=80"
        r=analyze(host,display,"","",META)
        self.assertEqual(r["manual_interaction"]["whole_windows"],1)
        self.assertEqual(r["manual_interaction"]["median_active_post_cadence"],27.38)
        self.assertEqual(r["acceptance"],"NOT_QUALIFIED_60FPS")
if __name__=="__main__":
    unittest.main()

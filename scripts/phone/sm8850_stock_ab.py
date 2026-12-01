"""Offline A/B gate for the two exact, previously admitted SM8850 drivers.

No ADB, tar extraction, device writes, or performance claims from unmatched
trials. Manual interactions are descriptive, never a controlled workload.
"""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
import tarfile
from sm8850_stock_perf_evidence import analyze

PAIRS = {
    "sm8850-rt": ("1ccaa8dcf1b18bf5c1320315bae103be173043eacbd8e22485ec666ad92a8ad0",
                   "9f8186fe010ce4d541adf749b33c190e3e82d4af45789bf9eba3aad5bf0b4df4"),
    "sm8850-interactive": ("1972a69b91a74556eaa004b646f19118d9fd4f15c256e207c749eca12f70347c",
                            "6f6119173a39b2f03391e159e3a13e4572ee83e2a7c8c6b138d63b210eb1fe45"),
}
SIDECARS = ("kernel.kc.gpuaddon", "kernel.kc.trustcache")
CONFIG = ("framework.mode", "framework.duration", "framework.stock-profile",
          "framework.cpu-profile", "framework.perf-profile", "framework.interaction-profile",
          "framework.own-presence", "framework.edge-spill")

def require(ok, what):
    if not ok:
        raise ValueError(what)

def inventory(raw):
    out = {}
    for line in raw.splitlines():
        m = re.fullmatch(r"([a-f0-9]{64})\s+([A-Za-z0-9_./+-]+)", line)
        require(m and m[2] not in out and ".." not in m[2] and not m[2].startswith("/"),
                "malformed or duplicate hash inventory")
        out[m[2]] = m[1]
    require(out, "empty inventory")
    return out

def collect(path, token):
    require(re.fullmatch(r"[a-f0-9]{32}", token), "invalid launch token")
    with tarfile.open(path, "r:*") as tf:
        members = {}
        for m in tf.getmembers():
            require(m.name not in members, "duplicate archive member")
            members[m.name] = m
        def read(name, maximum=4<<20):
            m = members.get(name)
            require(m is not None and m.isfile() and 0 < m.size <= maximum,
                    "missing/invalid archive member: " + name)
            with tf.extractfile(m) as f:
                raw = f.read(maximum+1)
            require(len(raw) <= maximum, "oversized archive member")
            return raw.decode("utf-8", "replace")
        require(read("control/framework.launch",256).strip()==token, "launch mismatch")
        boot=read("control/boot",256).strip()
        require(re.fullmatch(r"[a-f0-9-]{36}",boot), "invalid boot identity")
        cfg={n:read("control/"+n,256).strip() for n in CONFIG}
        meta={"launch_id":token,"boot_id":boot}
        host=read("session/xnuhost.log",80<<20)
        display=read("control/display.log",80<<20)
        stock=analyze(host,display,read("stock-owner.log",80<<20),
                      read(f"launches/{token}/sf-present.log"),meta)
        image=inventory(read("image.sha256"))
        runtime=inventory(read("runtime.sha256"))
        require(set(SIDECARS)<=image.keys() and "kernel.kc" in image, "incomplete image pins")
        pair=tuple(image[n] for n in SIDECARS)
        profile=next((k for k,v in PAIRS.items() if v==pair),None)
        require(profile, "archive driver pair is not a pinned admitted profile")
        geom=re.findall(r"display: \w+, guest frame (\d+x\d+) at (\d+) Hz, @(\d+)x",host)
        require(len(geom)==1, "guest geometry absent or ambiguous")
        args=re.findall(r'boot-args "([^"]+)"',host)
        # Match only the host placement record, not later guest logging.
        require(args, "host boot args absent")
        words=args[0].split()
        prewarm=[w for w in words if w.startswith("oneios-prewarm")]
        return {"token":token,"boot":boot,"profile":profile,"config":cfg,"runtime":runtime,
                "image":{n:h for n,h in image.items() if n not in (*SIDECARS,"manifest.json")},
                "geometry":geom[0],"bootargs":words,"prewarm":prewarm,
                "refresh_gate":stock["surfaceflinger_present"]["refresh_gate"],
                "periods_ns":stock["surfaceflinger_present"]["refresh_periods_ns"],
                "present":stock["surfaceflinger_present"]["manual_span_active_gap_proxy"],
                "ready_to_present":stock["surfaceflinger_present"]["frame_ready_to_present"],
                "manual":stock["manual_interaction"],
                "guest_faults":stock["guest_faults"]["counts_by_process"],
                "cpu_periods_us":sorted({x["period_us"] for x in stock["cfs"]["samples"]
                                          if "period_us" in x}),
                "return":read("return.outcome",4096).strip(),
                "guest_ready":bool(read("session/ready",4096))}

def compare(a,b):
    issues=[]
    for key in ("config","runtime","image","geometry","bootargs","cpu_periods_us"):
        if a[key]!=b[key]:
            issues.append("mismatch:"+key)
    if a["token"]==b["token"] or a["boot"]==b["boot"]:
        issues.append("not independent boots")
    if {a["profile"],b["profile"]}!=set(PAIRS):
        issues.append("not RT versus Legacy")
    if any(x["refresh_gate"]!="OBSERVED_AT_LEAST_60_CLASS" for x in (a,b)):
        issues.append("compositor refresh not >=60 class in both trials")
    if any(x["prewarm"] for x in (a,b)):
        issues.append("cold A/B must not enable prewarm")
    if any(not x["guest_ready"] or "deadline" not in x["return"] for x in (a,b)):
        issues.append("guest-ready/recovery evidence incomplete")
    # Never declare a winner from manual gestures. Even scripted gestures
    # do not prove matching UI state or optical present.
    return {"status":"CONFIG_MATCH_DESCRIPTIVE_ONLY" if not issues else "NOT_COMPARABLE",
            "issues":issues,"runs":[a,b],
            "scope":"same pinned runtime/image/bootargs, different admitted pairs; no identical workload or visual correctness proof",
            "qualified_60fps":False}

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rt",type=Path,required=True)
    parser.add_argument("--rt-launch",required=True)
    parser.add_argument("--legacy",type=Path,required=True)
    parser.add_argument("--legacy-launch",required=True)
    parser.add_argument("--output",type=Path)
    a=parser.parse_args()
    report=compare(collect(a.rt,a.rt_launch),collect(a.legacy,a.legacy_launch))
    raw=json.dumps(report,indent=2,sort_keys=True)+"\n"
    if a.output:
        with a.output.open("x") as f: f.write(raw)
    print(raw,end="")
    return 0 if report["status"]=="CONFIG_MATCH_DESCRIPTIVE_ONLY" else 2

if __name__=="__main__":
    raise SystemExit(main())

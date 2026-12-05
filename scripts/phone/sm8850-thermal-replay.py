#!/usr/bin/env python3
"""Read a stock-owner.log without a phone and classify quota transitions.

This is evidence analysis, not a second controller. It attributes observed
STOCK_CPU_THROTTLE lines from the surrounding raw sample and reports the
owner's ready marker separately from any guest-userspace readiness file.
"""

import argparse
import json
import re
import sys
from collections import Counter
from pathlib import Path

RUNTIME = re.compile(
    r"STOCK_RUNTIME_SAMPLE ms=(\d+) cpu_mc=(-?\d+) gpu_mc=(-?\d+) ddr_mc=(-?\d+) "
    r"battery_dc=(-?\d+) lrp_dc=(-?\d+) ap_dc=(-?\d+) severity=(-?\d+) quota_pct=(\d+) ready=(\d+)"
)
THROTTLE = re.compile(
    r"STOCK_CPU_THROTTLE target_mc=(\d+) cpu_mc=(\d+) previous_mc=(\d+) predicted=(\d+) quota_pct=(\d+)"
)
CFS = re.compile(
    r"STOCK_CFS_SAMPLE token=(\S+) boot=(\S+) mono_ms=(\d+) valid=(\d) quota_pct=(\d+) "
    r"period_us=(\d+) nr_periods=(\d+) nr_throttled=(\d+) throttled_time_ns=(\d+)"
)


def classify_marker(sample, marker):
    _, cpu, _, predicted, _ = marker
    if predicted:
        return "predictive_approach"
    if cpu >= 70000:
        return "measured_cpu_target"
    if sample and sample["severity"] >= 4:
        return "native_severity"
    if sample and (sample["battery_dc"] >= 340 or sample["lrp_dc"] >= 370 or sample["ap_dc"] >= 450):
        return "auxiliary_limit"
    return "unclassified"


def replay(path, token=None, boot=None):
    samples, markers, cfs = [], [], []
    current = None
    active = token is None and boot is None
    for line in Path(path).read_text(errors="replace").splitlines():
        if "STOCK_OWNER_SESSION_BEGIN" in line:
            active = ((token is None or f"token={token}" in line) and
                      (boot is None or f"boot={boot}" in line))
            current = None
            continue
        if token is not None and "STOCK_OWNER_EXIT" in line:
            active = False
            continue
        if not active:
            continue
        match = RUNTIME.search(line)
        if match:
            current = {
                "ms": int(match.group(1)), "cpu_mc": int(match.group(2)),
                "gpu_mc": int(match.group(3)), "ddr_mc": int(match.group(4)),
                "battery_dc": int(match.group(5)), "lrp_dc": int(match.group(6)),
                "ap_dc": int(match.group(7)), "severity": int(match.group(8)),
                "quota_pct": int(match.group(9)), "owner_ready": int(match.group(10)),
            }
            samples.append(current)
            continue
        match = THROTTLE.search(line)
        if match:
            marker = tuple(map(int, match.groups()))
            markers.append({"sample": current, "values": marker,
                            "cause": classify_marker(current, marker)})
            continue
        match = CFS.search(line)
        if match:
            if token and match.group(1) != token:
                continue
            if boot and match.group(2) != boot:
                continue
            cfs.append({
                "token": match.group(1), "mono_ms": int(match.group(3)),
                "valid": int(match.group(4)), "quota_pct": int(match.group(5)),
                "period_us": int(match.group(6)), "nr_periods": int(match.group(7)),
                "nr_throttled": int(match.group(8)), "throttled_time_ns": int(match.group(9)),
            })
    if token:
        samples = [item for item in samples if item["owner_ready"] == 1]
    quotas = Counter(item["quota_pct"] for item in samples)
    causes = Counter(item["cause"] for item in markers)
    throttled = [item for item in cfs if item["valid"] and item["nr_periods"]]
    # CFS counters are cumulative per session. The physical headline
    # (8270/8549 for EFF) is the last-first delta, not the sum of samples.
    if len(throttled) >= 2:
        first, last = throttled[0], throttled[-1]
        periods = last["nr_periods"] - first["nr_periods"]
        throttled_periods = last["nr_throttled"] - first["nr_throttled"]
        if periods < 0 or throttled_periods < 0:
            periods = sum(item["nr_periods"] for item in throttled)
            throttled_periods = sum(item["nr_throttled"] for item in throttled)
    else:
        periods = throttled[0]["nr_periods"] if throttled else 0
        throttled_periods = throttled[0]["nr_throttled"] if throttled else 0
    result = {
        "source": str(path),
        "session_token": token or "all",
        "session_boot": boot or "all",
        "runtime_samples": len(samples),
        "owner_ready_samples": sum(item["owner_ready"] for item in samples),
        "guest_userspace_ready": "NOT_IN_THIS_LOG",
        "quota_pct_counts": dict(sorted(quotas.items())),
        "quota_pct_min": min(quotas) if quotas else None,
        "quota_pct_max": max(quotas) if quotas else None,
        "cpu_mc_min": min(item["cpu_mc"] for item in samples) if samples else None,
        "cpu_mc_max": max(item["cpu_mc"] for item in samples) if samples else None,
        "cpu_mc_at_or_above_70000": sum(item["cpu_mc"] >= 70000 for item in samples),
        "native_severity_counts": dict(sorted(Counter(item["severity"] for item in samples).items())),
        "throttle_markers": len(markers),
        "throttle_causes": dict(sorted(causes.items())),
        "throttle_events": [
            {"cause": item["cause"], "cpu_mc": item["values"][1],
             "previous_mc": item["values"][2], "predicted": item["values"][3],
             "new_quota_pct": item["values"][4]}
            for item in markers
        ],
        "cfs_samples": len(cfs),
        "cfs_throttled_periods": throttled_periods,
        "cfs_periods": periods,
        "cfs_throttled_ratio": (throttled_periods / periods if periods else None),
        "owner_ready_is_not_guest_ready": True,
    }
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("log", type=Path)
    parser.add_argument("--token")
    parser.add_argument("--boot")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    try:
        result = replay(args.log, args.token, args.boot)
    except OSError as error:
        print(f"THERMAL_REPLAY=UNAVAILABLE reason={error}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(result, indent=2, sort_keys=True))
    else:
        for key, value in result.items():
            if key == "throttle_events":
                for event in value:
                    print("THROTTLE_EVENT=" + json.dumps(event, sort_keys=True))
            else:
                print(f"{key}={json.dumps(value) if isinstance(value, (dict, list)) else value}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

"""Session-scoped read-only evidence; no claims of optical FPS or causality."""
import re
from collections import Counter
from statistics import median
from sm8850_perf_metrics import active_post_summary

INT = re.compile(r"(?<!\w)([a-z][a-z0-9_]*)=(\d+)(?![\w.])")
LAYER = re.compile(r"OneiOS display(?: ?\(BLAST\))?(?:#[0-9]+)?")
MAX_TS = 9223372036854775807

def ints(line):
    return {k: int(v) for k, v in INT.findall(line)}

def percentile(values, q):
    if not values:
        return None
    a = sorted(values)
    return a[max(0, (len(a) * q + 99) // 100 - 1)]

def cfs(owner, meta, display_rows):
    token, boot = meta.get("launch_id"), meta.get("boot_id")
    prefix = f"STOCK_CFS_SAMPLE token={token} boot={boot} "
    rows, intervals, rejected = [], [], 0
    prev = None
    keys = ("nr_periods", "nr_throttled", "throttled_time_ns")
    for line in (owner or "").splitlines():
        if not token or not boot or not line.startswith(prefix):
            continue
        r = ints(line[len(prefix):])
        valid = (r.get("valid") == 1 and r.get("period_us", 20000) in (10000, 20000)
                 and {"mono_ms", "quota_pct", *keys} <= r.keys()
                 and 10 <= r["quota_pct"] <= 100 and r["nr_throttled"] <= r["nr_periods"])
        if not valid:
            prev = None
            rejected += 1
            continue
        rows.append(r)
        if prev is not None:
            if (r["mono_ms"] > prev["mono_ms"] and r.get("period_us") == prev.get("period_us")
                    and all(r[k] >= prev[k] for k in keys)):
                delta = {k: r[k] - prev[k] for k in keys}
                if delta["nr_throttled"] <= delta["nr_periods"]:
                    intervals.append({"start_ms": prev["mono_ms"], "end_ms": r["mono_ms"],
                                      "quota_start_pct": prev["quota_pct"], "quota_end_pct": r["quota_pct"],
                                      "period_us": r.get("period_us"), **delta})
                else:
                    rejected += 1
            else:
                rejected += 1
        prev = r
    matched = []
    for w in display_rows:
        end = w.get("mono_ms")
        width = w.get("window_ms")
        if not isinstance(end, int) or not isinstance(width, int) or width <= 0:
            continue
        inside = [r for r in intervals if end-width <= r["start_ms"] < r["end_ms"] <= end]
        if inside:
            matched.append({"mono_ms": end, "window_ms": width,
                            "covered_ms": sum(r["end_ms"]-r["start_ms"] for r in inside),
                            **{k: sum(r[k] for r in inside) for k in keys}})
    return {"samples": rows, "intervals": intervals, "rejected": rejected,
            "display_windows": matched, "totals": {k: sum(r[k] for r in intervals) for k in keys} if intervals else None,
            "scope": "private cgroup v1 observed deltas; aggregate throttle time is not wall-clock stall or a per-frame cause"}

def manual(host, rows):
    pattern = re.compile(r"^\[\s*(\d+\.\d+)\].*?input: touch: (\d+) frames? in (\d+) ms")
    events = []
    for line in host.splitlines():
        m = pattern.search(line)
        if m:
            end = round(float(m[1])*1000)
            duration = int(m[3])
            if 0 < duration <= end:
                events.append({"start_ms": end-duration, "end_ms": end, "input_frames": int(m[2])})
    start = min((r["start_ms"] for r in events), default=None)
    end = max((r["end_ms"] for r in events), default=None)
    selected = [r for r in rows if start is not None and "mono_ms" in r and "window_ms" in r
                and start <= r["mono_ms"]-r["window_ms"] < r["mono_ms"] <= end]
    cadence = [r["active_cadence"] for r in selected if r.get("active_gaps", 0) >= 3 and r.get("active_cadence", 0)>0]
    return {"touch_intervals": events, "start_ms": start, "end_ms": end, "whole_windows": len(selected),
            "median_active_post_cadence": median(cadence) if cadence else None,
            "active_post_summary": active_post_summary(selected),
            "scope": "manual touch-summary span includes pauses; not animation-only or a touch-to-visible pairing"}

def present(log, meta, touch):
    token, boot = meta.get("launch_id"), meta.get("boot_id")
    prefix = f"SF_BEGIN token={token} boot={boot} layer="
    snapshots, invalid, layer, current, period = 0, 0, None, None, None
    intervals, ready_delays = {}, {}
    periods = Counter()
    for line in (log or "").splitlines():
        if line.startswith("SF_BEGIN "):
            if current is not None:
                invalid += 1
            name = line[len(prefix):] if token and boot and line.startswith(prefix) else ""
            current = [] if LAYER.fullmatch(name) else None
            period = None
            if current is not None:
                if layer is None:
                    layer = name
                if name != layer:
                    current = None
                    invalid += 1
        elif line.startswith("SF_END "):
            if current is not None and line == "SF_END rc=0" and period and current:
                snapshots += 1
                # FrameTracker: desiredPresentTime, actualPresentTime,
                # frameReadyTime. Do not bridge missing/pending rows.
                seq = [row[1] for row in current if row is not None]
                if seq and seq == sorted(seq):
                    periods[period] += 1
                    for row in current:
                        if row is not None and row[2] <= row[1]:
                            ready_delays[(row[1], row[2])] = row[1] - row[2]
                    for a,b in zip(current, current[1:]):
                        if a is not None and b is not None and a[1]<b[1]:
                            intervals[(a[1],b[1])] = b[1]-a[1]
                else:
                    invalid += 1
            elif current is not None:
                invalid += 1
            current, period = None, None
        elif current is not None:
            fields = line.split()
            if period is None and len(fields)==1 and fields[0].isdigit():
                v=int(fields[0])
                period=v if 1_000_000 <= v <= 1_000_000_000 else None
            elif len(fields)==3 and all(v.isdigit() for v in fields) and period is not None:
                row=tuple(map(int,fields))
                current.append(row if all(0<v<MAX_TS for v in row) else None)
            elif not fields:
                continue
            else:
                current = None
                invalid += 1
    if current is not None:
        invalid += 1
    start,end=touch.get("start_ms"),touch.get("end_ms")
    active=[d for (a,b),d in intervals.items() if start is not None and end is not None
            and start*1_000_000 <= a < b <= end*1_000_000]
    short=[d for d in active if d<=250_000_000]
    def stats(gaps):
        return {"gaps":len(gaps),"p50_ms":percentile(gaps,50)/1e6 if gaps else None,
                "p95_ms":percentile(gaps,95)/1e6 if gaps else None,
                "p99_ms":percentile(gaps,99)/1e6 if gaps else None,
                "over_60_budget":sum(d*60>1_000_000_000 for d in gaps),
                "cadence_hz":len(gaps)*1e9/sum(gaps) if gaps else None}
    low = sum(count for period, count in periods.items() if period > 16_850_000)
    refresh = ("UNAVAILABLE" if not periods else "LOW_OR_MIXED" if low else "OBSERVED_AT_LEAST_60_CLASS")
    return {"layer":layer,"snapshots":snapshots,"invalid_snapshots":invalid,
            "refresh_periods_ns":dict(sorted(periods.items())), "refresh_gate":refresh,
            "low_refresh_snapshots":low,
            "frame_ready_to_present":{
                "samples":len(ready_delays),
                **{f"p{q}_ms":percentile(list(ready_delays.values()), q)/1e6 if ready_delays else None
                   for q in (50,95,99)},
                "max_ms":max(ready_delays.values())/1e6 if ready_delays else None},
            "all_observed":stats(list(intervals.values())),"manual_span_active_gap_proxy":stats(short),
            "status":"COMPOSITOR_PRESENT_TIMESTAMPS_PARTIAL" if intervals else "UNAVAILABLE",
            "scope":"exact-layer SF FrameTracker history; incomplete coverage, no optical measurement or unique rendered-frame proof"}

def lifecycle(host):
    # Keep the actual samples with their own monotonic timestamps. Host
    # and guest allocations overlap; do not add them or label growth leak.
    patterns = {
        "available_mib": r"memory: host MemAvailable (\d+) MiB",
        "page_tables_mib": r"page tables (\d+) MiB",
        "guest_ram_swapped_mib": r"guest's RAM: \d+ MiB in the host's RAM, (\d+) MiB swapped",
        "host_swap_used_mib": r"host swap (\d+) of \d+ MiB used",
        "kgsl_imported_bytes": r"\bimported_mem (\d+)",
        "host_blob_count": r"gpu: \d+ s: host blobs (\d+)",
        "host_blob_mib": r"gpu: \d+ s: host blobs \d+ \((\d+) MiB\)",
        "guest_blob_count": r"oneios-gpu-memory:.*?live (\d+):",
        "guest_memorystatus_available_mib": r"memorystatus available (\d+) MiB",
    }
    series = {key: [] for key in patterns}
    for line in host.splitlines():
        stamp = re.match(r"^\[\s*(\d+\.\d+)\]", line)
        if not stamp:
            continue
        for key, pattern in patterns.items():
            if match := re.search(pattern,line):
                series[key].append({"mono_ms":round(float(stamp[1])*1000),"value":int(match[1])})
    return {"series":series,"scope":"observed snapshots; no allocation ownership or leak attribution"}

def panel_observations(log, meta):
    token, boot = meta.get("launch_id"), meta.get("boot_id")
    rows, probes = [], []
    if token and boot:
        for line in (log or "").splitlines():
            for kind, dest in (("PANEL_SAMPLE", rows), ("SF_PROBE", probes)):
                prefix = f"{kind} token={token} boot={boot} "
                if line.startswith(prefix):
                    fields = ints(line[len(prefix):])
                    if "uptime_s" in fields:
                        dest.append(fields)
    return {"samples": rows, "sf_probes": probes,
            "scope": "read-only sysfs/SurfaceFlinger samples; uptime is boottime, not frame CLOCK_MONOTONIC; no optical proof"}

# The existing kernel serial trace already carries exit/exception/backtrace
# evidence. Attribute by process+PID and exact timestamp, never by a nearby
# GPU line, and do not treat repeated diagnostics as repeated crashes.
EXIT = re.compile(r"^\[\s*(\d+\.\d+)\]\s+guest\s+sheng-exit: (\S+)\[(\d+)\] status (0x[0-9a-f]+) reason ns (\d+) code (0x[0-9a-f]+): (.*)$")
EXC = re.compile(r"^\[\s*(\d+\.\d+)\]\s+guest\s+sheng-exc: (\S+)\[(\d+)\] exception type=(0x[0-9a-f]+) code=(0x[0-9a-f]+) subcode=(0x[0-9a-f]+)")
STACK = re.compile(r"^\[\s*(\d+\.\d+)\]\s+guest\s+sheng-ubt sheng-exc: #(\d+) fp=0x[0-9a-f]+ ret=(0x[0-9a-f]+)")
SEEN = re.compile(r"^\[\s*(\d+\.\d+)\]\s+guest\s+oneios-(?:errno:|cpu-diag: kind=\d+|gpu-plugin:)\s+(\S+)\[(\d+)\]")
PLUGIN = re.compile(r"^\[\s*(\d+\.\d+)\]\s+guest\s+oneios-gpu-plugin: (\S+)\[(\d+)\] (?:code signature|library validation) of (\S+): error (\d+)")

def guest_faults(host):
    exits, exceptions, stacks, plugins, seen = [], {}, {}, {}, {}
    for line in host.splitlines():
        if m := EXIT.match(line):
            at, name, pid, status, namespace, code, detail = m.groups()
            exits.append({"mono_ms":round(float(at)*1000), "name":name, "pid":int(pid),
                          "status":status, "reason_namespace":int(namespace),
                          "reason_code":code, "detail":detail[:256], "_stamp":at})
        elif m := EXC.match(line):
            at, name, pid, kind, code, subcode = m.groups()
            exceptions[(at, name, int(pid))] = {"type":kind,"code":code,"subcode":subcode}
        elif m := STACK.match(line):
            at, index, addr = m.groups()
            rows = stacks.setdefault(at, [])
            if len(rows) < 64:
                rows.append((int(index), addr))
        if m := SEEN.match(line):
            at, name, pid = m.groups()
            seen.setdefault(name, {}).setdefault(int(pid), round(float(at)*1000))
        if m := PLUGIN.match(line):
            at, name, pid, binary, error = m.groups()
            if error == "0":
                plugins.setdefault((name,int(pid)), round(float(at)*1000))
    by_stamp = Counter(row["_stamp"] for row in exits)
    for row in exits:
        stamp = row.pop("_stamp")
        key = (row["name"],row["pid"])
        row["exception"] = exceptions.get((stamp,*key))
        row["backtrace_return_addresses"] = ([address for _,address in stacks.get(stamp, [])]
                                               if by_stamp[stamp] == 1 else [])
        first_plugin = plugins.get(key)
        row["plugin_validation_before_exit"] = first_plugin is not None and first_plugin <= row["mono_ms"]
        row["other_pids_seen_after_exit"] = sorted(
            ({"pid":pid,"first_seen_ms":at} for pid,at in seen.get(row["name"],{}).items()
             if pid != row["pid"] and at > row["mono_ms"]), key=lambda x:x["first_seen_ms"])
    return {"exits":exits, "counts_by_process":dict(Counter(r["name"] for r in exits)),
            "scope":"serial exit evidence only; unobserved validation is not proof of no GPU use; raw addresses need exact image slides and symbols"}

def analyze(host, display, owner, sf, meta):
    rows = []
    for line in display.splitlines():
        if "oneios-display: perf:" not in line:
            continue
        r = ints(line)
        m = re.search(r"\bactive_cadence=(\d+(?:\.\d+)?)",line)
        if m:
            r["active_cadence"]=float(m[1])
        if {"mono_ms","window_ms","posts"} <= r.keys() and r["window_ms"]>0:
            rows.append(r)
    touch=manual(host,rows)
    damage=[ints(line) for line in host.splitlines() if "display-damage:" in line]
    return {"cfs":cfs(owner,meta,rows),"manual_interaction":touch,
            "surfaceflinger_present":present(sf,meta,touch),
            "panel_observations":panel_observations(sf,meta),
            "blob_damage_windows":damage, "memory_lifecycle":lifecycle(host),
            "guest_faults":guest_faults(host),
            "acceptance":"NOT_QUALIFIED_60FPS"}

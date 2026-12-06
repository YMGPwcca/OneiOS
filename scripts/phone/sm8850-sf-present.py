#!/usr/bin/env python3
"""Classify raw SurfaceFlinger latency evidence from a OneiOS session.

The collector writes raw dumpsys --latency rows (desired, actual, ready ns).
This reader never turns compositor posts into physical FPS and never calls a
duplicate actual timestamp a repeated guest frame: that requires content or
scanout evidence this file does not contain.
"""

import argparse
import json
import re
import sys
from pathlib import Path

SUMMARY = re.compile(
    r"^SF_SUMMARY rows=(\d+) desired_posts=(\d+) valid_actual=(\d+) "
    r"unique_actual=(\d+) repeated_actual=(\d+) first_actual_ns=(\d+) last_actual_ns=(\d+)$"
)


def classify(path):
    text = Path(path).read_text(errors="replace")
    lines = text.splitlines()
    probes = 0
    begins = 0
    ends = 0
    summaries = []
    unavailable = []
    raw_rows = 0
    selections = []
    selected_layers = []
    layer_candidates = []
    child_matches = []
    parent_matches = []
    for line in lines:
        if line.startswith("SF_PROBE "):
            probes += 1
            fields = dict(re.findall(r"([A-Za-z_]+)=([^\s]+)", line))
            if "selection" in fields:
                selections.append(fields["selection"])
            if "child_matches" in fields:
                child_matches.append(int(fields["child_matches"]))
            if "parent_matches" in fields:
                parent_matches.append(int(fields["parent_matches"]))
        elif line.startswith("SF_BEGIN "):
            begins += 1
            match = re.search(r"\blayer=(.+)$", line)
            if match:
                selected_layers.append(match.group(1))
        elif line.startswith("SF_END "):
            ends += 1
        elif line.startswith("SF_UNAVAILABLE "):
            unavailable.append(line[len("SF_UNAVAILABLE "):])
        elif line.startswith("SF_LAYER_CANDIDATE "):
            candidate = line[len("SF_LAYER_CANDIDATE "):].strip()
            if candidate and candidate not in layer_candidates:
                layer_candidates.append(candidate)
        elif line.startswith("SF_SUMMARY "):
            match = SUMMARY.match(line)
            if match:
                summaries.append(dict(zip(
                    ("rows", "desired_posts", "valid_actual", "unique_actual",
                     "repeated_actual", "first_actual_ns", "last_actual_ns"),
                    map(int, match.groups()),
                )))
        elif re.match(r"^\d+\s+\d+\s+\d+$", line):
            raw_rows += 1
    rows = sum(item["rows"] for item in summaries)
    desired = sum(item["desired_posts"] for item in summaries)
    valid_actual = sum(item["valid_actual"] for item in summaries)
    unique_actual = sum(item["unique_actual"] for item in summaries)
    repeated_actual = sum(item["repeated_actual"] for item in summaries)
    complete = probes > 0 and begins == ends and bool(summaries)
    ahb_child_selected = "ahb_child" in selections or any(
        layer.startswith("OneiOS write-only frame") for layer in selected_layers)
    parent_fallback = "parent_fallback" in selections
    return {
        "source": str(path),
        "collector_present": "SF_COLLECT_BEGIN" in text,
        "collector_complete": "SF_COLLECT_END" in text,
        "probes": probes,
        "latency_queries": begins,
        "latency_completions": ends,
        "summaries": len(summaries),
        "raw_rows": raw_rows,
        "sf_latency_rows": rows,
        "sf_desired_posts": desired,
        "sf_valid_actual_present": valid_actual,
        "sf_unique_actual_present": unique_actual,
        "sf_repeated_actual_timestamps": repeated_actual,
        "repeated_frames": None,
        "repeated_frames_claim": False,
        "unavailable": unavailable,
        "layer_selections": sorted(set(selections)),
        "selected_layers": selected_layers,
        "layer_candidates": layer_candidates,
        "ahb_child_matches": max(child_matches) if child_matches else None,
        "parent_matches": max(parent_matches) if parent_matches else None,
        "ahb_child_selected": ahb_child_selected,
        "parent_fallback": parent_fallback,
        "ahb_presentation_evidence": complete and valid_actual > 0 and ahb_child_selected,
        "available": complete and valid_actual > 0,
        "physical_fps": None,
        "physical_fps_claim": False,
        "semantics": "compositor/latency evidence only; unique actual != guest frames, posts != physical FPS",
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("log", type=Path)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    try:
        result = classify(args.log)
    except OSError as error:
        print(f"SF_PRESENT=UNAVAILABLE reason={error}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(result, indent=2, sort_keys=True))
    else:
        for key, value in result.items():
            print(f"{key}={json.dumps(value, sort_keys=True) if isinstance(value, (list, dict)) else value}")
    return 0 if result["collector_present"] else 1


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Offline replay manifest and interval accounting. All source databases are read-only."""

import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import re
import sqlite3
import statistics

SAMPLE_SHA = "4286e8cec948162595eb5531ee536e9237b06c45a0f6fdd6b33b0c690291425c"
RECORD = re.compile(r"pipeline_timing stage=(\w+) id=\S+ start_us=(\d+) us=(\d+) outcome=(\w+)")


def intervals_us(intervals):
    total = end = 0
    for start, stop in sorted(intervals):
        total += max(0, stop - max(end, start))
        end = max(end, stop)
    return total


def summarize(lines):
    stages = {}
    intervals = []
    malformed = 0
    for line in lines:
        match = RECORD.search(line)
        if not match:
            malformed += int("pipeline_timing " in line)
            continue
        stage, start, duration, outcome = match.groups()
        interval = (int(start), int(start) + int(duration))
        stages.setdefault(stage, []).append((interval, outcome))
        if int(duration):
            intervals.append(interval)
    if not intervals or malformed:
        raise ValueError("Missing timings or incomplete trace records")
    summary = {}
    for stage, rows in sorted(stages.items()):
        elapsed = sorted(b - a for (a, b), _ in rows)
        summary[stage] = {
            "n": len(rows), "errors": sum(status == "error" for _, status in rows),
            "cancelled": sum(status == "cancelled" for _, status in rows),
            "union_s": intervals_us([row for row, _ in rows]) / 1e6,
            "median_ms": statistics.median(elapsed) / 1000,
            "p95_ms": elapsed[math.ceil(.95 * len(rows)) - 1] / 1000,
        }
    return {
        "observed_span_s": (max(b for _, b in intervals) - min(a for a, _ in intervals)) / 1e6,
        "busy_union_s": intervals_us(intervals) / 1e6,
        "input_mismatches": sum(v["n"] for k, v in summary.items() if k.endswith("_mismatch")),
        "stages": summary,
    }


def manifest(sample, source):
    with sample.open(encoding="utf-8-sig", newline="") as stream:
        rows = list(csv.DictReader(stream))
    if len(rows) != 100:
        raise ValueError("Expected the 100-item December 10 audit sample")
    ids = []
    db = sqlite3.connect(source.resolve().as_uri() + "?mode=ro", uri=True)
    try:
        db.execute("BEGIN")
        for index, row in enumerate(rows, start=1):
            if int(row["顺序"]) != index:
                raise ValueError("Sample order changed")
            args = (int(row["原片字节"]), int(row["时长_毫秒"]))
            if row["完整成功_1是0否"] == "1":
                # Local batch origin is 12:59:46.798 UTC+8.
                candidates = db.execute("""
                    SELECT a.id FROM segment_description d
                    JOIN segment s ON s.id=d.segment_id JOIN media_asset a ON a.id=s.asset_id
                    WHERE s.is_active=1 AND a.file_size=? AND a.duration_ms=?
                    GROUP BY a.id HAVING abs(max(d.created_at) -
                        (strftime('%s','2026-12-10 04:59:46')+0.798+?)) < 0.01
                """, args + (float(row["最终描述或失败_相对秒"]),)).fetchall()
            else:
                candidates = db.execute(
                    "SELECT id FROM media_asset WHERE file_size=? AND duration_ms=?", args
                ).fetchall()
            if len(candidates) != 1:
                raise ValueError(f"Sample {index} is missing or ambiguous")
            ids.append(candidates[0][0])
    finally:
        db.close()
    result = ("\n".join(ids) + "\n").encode()
    if hashlib.sha256(result).hexdigest() != SAMPLE_SHA or len(set(ids)) != 100:
        raise ValueError("The audited source set has changed")
    return result


LIMITED = ("physical_peak_bytes", "swap_bytes", "scratch_peak_bytes", "stored_bytes",
           "network_bytes", "peak_network_bps", "disk_read_bytes", "disk_write_bytes",
           "cpu_seconds", "gpu_seconds", "peak_watts", "joules", "foreground_p95_ms")


def compare(pairs, target):
    """Exact one-sided distribution-free lower bound on the median paired speedup."""
    if len(pairs) < 5 or target <= 0 or not math.isfinite(target):
        raise ValueError("At least five complete paired runs and a positive target are required")
    ratios, reasons = [], set()
    for pair in pairs:
        before, after = pair["baseline"], pair["candidate"]
        if not before["workload"] or before["workload"] != after["workload"] or before["workload"] != pairs[0]["baseline"]["workload"]:
            raise ValueError("Workload or cache state changed between runs")
        for run in (before, after):
            if not math.isfinite(run["wall_s"]) or run["wall_s"] <= 0:
                raise ValueError("Invalid wall duration")
            if not all(type(run[k]) in (int, float) and math.isfinite(run[k]) and run[k] >= 0 for k in LIMITED):
                raise ValueError("Invalid resource counters")
        if after["complete"] != before["total"] or before["total"] != after["total"] or after["total"] <= 0:
            reasons.add("coverage")
        if after["first_pass"] < before["first_pass"]:
            reasons.add("first_pass")
        for k in ("equivalent", "stable", "reviewed"):
            if after[k] is not True:
                reasons.add(k)
        for k in LIMITED:
            if after[k] > before[k]:
                reasons.add(k)
        ratios.append(before["wall_s"] / after["wall_s"])
    ratios.sort()
    n = len(ratios)
    cumulative = 0
    lower = ratios[0]
    for i, ratio in enumerate(ratios):
        cumulative += math.comb(n, i)
        if cumulative * 20 > 2 ** n:
            break
        lower = ratio
    if lower < target:
        reasons.add("speedup")
    return {"n": n, "median": statistics.median(ratios), "min": ratios[0], "max": ratios[-1],
            "lower_95": lower, "target": target, "rejected": sorted(reasons)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    replay = commands.add_parser("manifest")
    for name in ("sample", "source", "output"):
        replay.add_argument(name, type=Path)
    trace = commands.add_parser("trace")
    trace.add_argument("log", type=Path)
    pairs = commands.add_parser("compare")
    pairs.add_argument("runs", type=Path)
    pairs.add_argument("--target", type=float, default=100)
    args = parser.parse_args()
    if args.action == "manifest":
        payload = manifest(args.sample, args.source)
        with args.output.open("xb") as stream:
            stream.write(payload)
        print(f"100 items, sha256={SAMPLE_SHA}")
    elif args.action == "compare":
        result = compare(json.loads(args.runs.read_text()), args.target)
        print(json.dumps(result, indent=2))
        if result["rejected"]:
            raise SystemExit(2)
    else:
        with args.log.open(errors="replace") as stream:
            summary = summarize(stream)
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        if summary["input_mismatches"]:
            raise SystemExit(2)


if __name__ == "__main__":
    main()

"""Summarize one process's opt-in culling trace without emitting any input text or IDs."""

import argparse
from collections import Counter, defaultdict
import json
import re
import sys


RECORD = re.compile(
    r"pipeline_timing stage=((?:culling|comparison)_[a-z_]+) id=\S+ "
    r"start_us=(\d+) us=(\d+) outcome=(ok|error|cancelled)"
)


def covered(intervals):
    """Wall time of a union. Nested and overlapping stages count only once."""
    total = end = 0
    for left, right in sorted(intervals):
        total += max(0, right - max(end, left))
        end = max(end, right)
    return total


def summarize(lines):
    stages = defaultdict(list)
    outcomes = defaultdict(Counter)
    for line in lines:
        match = RECORD.fullmatch(line.strip())
        if not match:
            continue
        stage, start, elapsed, outcome = match.groups()
        start = int(start)
        stages[stage].append((start, start + int(elapsed)))
        outcomes[stage][outcome] += 1
    http = stages.get("culling_http", [])
    calibration = stages.get("culling_calibration", [])
    overlap = covered(http) + covered(calibration) - covered(http + calibration)
    return {
        "http_calibration_overlap_us": overlap,
        "calibration_outside_http_us": covered(calibration) - overlap,
        "stages": {
            stage: {"outcomes": dict(outcomes[stage]), "wall_us": covered(intervals)}
            for stage, intervals in sorted(stages.items())
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace", nargs="?", type=argparse.FileType("r"), default=sys.stdin)
    args = parser.parse_args()
    summary = summarize(args.trace)
    if not summary["stages"]:
        parser.error("No culling timing records in input")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()

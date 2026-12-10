#!/usr/bin/env python3
"""Evaluate production formula replay against unchanged, frozen human labels.

Run CullingFormulaReplayTests with the same protocol first. This evaluation
isolates formula changes; it is not fresh model inference or a prompt comparison.
"""
import argparse
import math
from pathlib import Path

from compare_culling_benchmark import compare
from culling_benchmark import correlation, digest, evaluate, ranks, read, write


def signal_diagnostics(spec, before, after):
    labels = {r["id"]: r["humanMean"] for r in spec["items"]}
    human, overall, dimensions = [], [], []
    changed = []
    old_map = {r["id"]: r for r in before["rows"]}
    for row in after["rows"]:
        new = row["final"]
        old = old_map[row["id"]]["final"]
        a, b = old["analysis"], new["analysis"]
        assert a["dimensionScores"] == b["dimensionScores"]
        assert a.get("photoCalibration") == b.get("photoCalibration")
        assert b["scoringVersion"] == "equal-mean-5-v1"
        calibration = b.get("photoCalibration")
        expected = (math.floor(max(0, min(5, 1 + 4 * calibration["visionScore"])) * 10 + .5) / 10
                    if calibration else None)
        assert b.get("overallScore") == expected
        human.append(labels[row["id"]])
        dimensions.append(b["dimensionScores"])
        overall.append(expected)
        if old["grade"] != new["grade"]:
            changed.append({"id": row["id"], "humanMean": labels[row["id"]],
                            "beforeGrade": old["grade"], "afterGrade": new["grade"],
                            "beforeScore": a["score"], "afterScore": b["score"],
                            "dimensionScores": b["dimensionScores"], "overallScore": expected})
    def rho(values):
        return correlation(ranks(human), ranks(values))
    return {"dimensionSpearman": [rho([d[i] for d in dimensions]) for i in range(5)],
            "fiveDimensionMeanSpearman": rho([sum(d) / 5 for d in dimensions]),
            "overallSpearman": rho(overall) if all(v is not None for v in overall) else None,
            "gradeChanges": changed}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--protocol", required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    protocol = read(args.protocol)
    scoring = Path(__file__).resolve().parents[1] / "Sources/MediaMemoryCore/Culling/CullingScoring.swift"
    assert digest(scoring.read_bytes()) == protocol["scoringSourceSHA256"]
    result = {"evaluationMode": "fixed-input-production-formula-replay", "protocol": protocol,
              "evaluatorSHA256": digest(Path(__file__).read_bytes()), "runs": {}}
    for run in protocol["runs"]:
        spec, before, after = (read(run[k]) for k in ["spec", "source", "destination"])
        assert digest(Path(run["source"]).read_bytes()) == run["sourcePredictionsSHA256"]
        assert before["benchmarkSHA256"] == digest(Path(run["spec"]).read_bytes())
        assert after["codeSHA256"] == protocol["scoringSourceSHA256"]
        assert after["evaluationMode"] == result["evaluationMode"]
        comparison = compare(spec, before, after)
        before_metrics, _ = evaluate(spec, before)
        comparison["beforeChecks"] = before_metrics["checks"]
        comparison["beforePassed"] = before_metrics["passed"]
        comparison["diagnostics"] = signal_diagnostics(spec, before, after)
        result["runs"][run["name"]] = comparison
        write(Path(run["destination"]).parent / "comparison.json", comparison)
        print(run["name"], flush=True)
        for key in ["spearman", "clearPairAccuracy", "topPrecision", "highRecallAt4Stars", "selectionPrecision", "lowPromotionRate"]:
            print(f"  {key}: {comparison['before'][key]:.4f} -> {comparison['after'][key]:.4f}", flush=True)
        print("  after checks:", comparison["afterChecks"], flush=True)
    write(args.output, result)


if __name__ == "__main__":
    main()

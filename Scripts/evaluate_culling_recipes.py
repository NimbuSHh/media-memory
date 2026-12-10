#!/usr/bin/env python3
"""Development-only comparison of explicit, equal-mean dimension sets.

This does not relabel full model inference: inputs are saved model sub-scores.
It never fits weights or uses human labels to alter any per-image prediction.
"""
import argparse
import math
from pathlib import Path

from culling_benchmark import digest, evaluate, metrics, read, write

RECIPES = {
    "six": [0, 1, 2, 3, 4, 5],
    "no-timing": [0, 1, 2, 4, 5],
    "aesthetic-four": [1, 2, 4, 5],
    "model-five": [0, 1, 2, 3, 4],
}
NAMES = ["technical", "composition", "lightColor", "moment", "expression", "overall"]


def recipe_rows(spec, predictions, recipe):
    evaluation, _ = evaluate(spec, predictions)
    if not evaluation["checks"]["coverage"] or not evaluation["checks"]["finished"]:
        raise ValueError("Incomplete inference cannot be used for candidate selection")
    labels = {r["id"]: r for r in spec["items"]}
    rows = []
    for row in predictions["rows"]:
        suggestion = row["final"]
        report = suggestion["analysis"]
        values = list(report["dimensionScores"])
        if len(values) != 5:
            raise ValueError("Exploratory recipes require the original five-dimension inputs")
        if report.get("overallScore") is None:
            raw = report["photoCalibration"]["visionScore"]
            overall = math.floor(max(0, min(5, 1 + 4 * raw)) * 10 + .5) / 10
        else:
            overall = report["overallScore"]
        values.append(overall)
        selected = [values[i] for i in RECIPES[recipe]]
        score = math.floor(sum(selected) / len(selected) * 100 + .5) / 100
        grade = -1 if suggestion["grade"] == -1 else max(1, math.floor(score + .5))
        rows.append({**labels[row["id"]], "score": score, "grade": grade,
                     "participatingScores": selected})
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--spec", required=True)
    parser.add_argument("--predictions", required=True)
    parser.add_argument("--output", required=True)
    args = parser.parse_args()
    spec, predictions = read(args.spec), read(args.predictions)
    if predictions["benchmarkSHA256"] != digest(Path(args.spec).read_bytes()):
        raise ValueError("Frozen sample differs from predictions")
    result = {"benchmark": spec["version"], "sourcePredictionsSHA256": digest(Path(args.predictions).read_bytes()),
              "sourceEvaluationMode": predictions.get("evaluationMode", "full-production-inference"),
              "evaluationMode": "development-equal-mean-recipe-replay", "recipes": {}}
    for recipe, indices in RECIPES.items():
        rows = recipe_rows(spec, predictions, recipe)
        result["recipes"][recipe] = {"dimensions": [NAMES[i] for i in indices],
                                    "metrics": metrics(rows, spec), "rows": rows}
        m = result["recipes"][recipe]["metrics"]
        print(recipe, {k: m[k] for k in ["spearman", "clearPairAccuracy", "topPrecision", "selectionPrecision", "highRecallAt4Stars", "lowPromotionRate"]})
    write(args.output, result)


if __name__ == "__main__":
    main()

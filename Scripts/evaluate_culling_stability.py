#!/usr/bin/env python3
"""Paired image-level evidence for replacing a frozen culling scorer.

This evaluator deliberately does not require the overall score to be the mean
of explanatory dimensions. The scorer's own tests must verify its formula and
stored provenance. P@20% and P@40% mean the fraction of human-good photographs,
not overlap with a human top-K list. No production state is changed here.

Example:
  python3 Scripts/evaluate_culling_stability.py --spec SPEC.json \
    --before BEFORE.json --after AFTER.json \
    --replicate BEFORE_2.json AFTER_2.json --output comparison.json

Without the second inference run, the report is provisional and adopt is false.
Repeated inference on the same images checks inference stability; it is not a
second independent test set. Thresholds must be frozen before test results are
inspected. This tool cannot establish that experimental discipline by itself.
"""

import argparse
from dataclasses import asdict, dataclass
import hashlib
import json
import math
from pathlib import Path

import numpy as np
from scipy.stats import rankdata


METRICS = (
    "spearman", "precisionAt20Percent", "precisionAt40Percent",
    "selectionPrecision", "highRecallAt4Stars", "selectedCount",
    "lowPromotionRate", "highDeletionCount",
)
EPSILON = 1e-12


@dataclass(frozen=True)
class Thresholds:
    humanHigh: float = .65
    humanLow: float = .35
    minSpearmanDelta: float = .02
    minPrecision40Delta: float = .03
    maxRecallDrop: float = .02

    def validate(self):
        values = asdict(self)
        if any(isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(v)
               for v in values.values()):
            raise ValueError("Thresholds must be finite numbers")
        if not 0 <= self.humanLow < self.humanHigh <= 1:
            raise ValueError("Human thresholds must satisfy 0 <= low < high <= 1")
        if not 0 <= self.minSpearmanDelta <= 2:
            raise ValueError("Invalid minimum Spearman improvement")
        if not 0 <= self.minPrecision40Delta <= 1 or not 0 <= self.maxRecallDrop <= 1:
            raise ValueError("Invalid precision or recall threshold")


def _number(value):
    return not isinstance(value, bool) and isinstance(value, (int, float)) and math.isfinite(value)


def _finite(value):
    value = float(value)
    return value if math.isfinite(value) else None


def _spec_items(spec):
    items = spec.get("items")
    if not isinstance(items, list) or len(items) < 2:
        raise ValueError("A benchmark needs at least two frozen photographs")
    ids = [r.get("id") for r in items]
    if any(not isinstance(i, str) or not i for i in ids) or len(set(ids)) != len(ids):
        raise ValueError("Frozen photograph IDs must be unique nonempty strings")
    if any(not _number(r.get("humanMean")) or not 0 <= r["humanMean"] <= 1 for r in items):
        raise ValueError("Human means must be finite values in 0..1")
    return items


def _extract(spec, predictions):
    """Keep failures in the denominator; never score a successful-only subset."""
    items = _spec_items(spec)
    rows = predictions.get("rows")
    if not isinstance(rows, list) or any(not isinstance(r, dict) for r in rows):
        raise ValueError("Predictions must contain a row for each frozen photograph")
    ids = [r.get("id") for r in rows]
    if any(not isinstance(i, str) for i in ids) or len(set(ids)) != len(ids) or set(ids) != {r["id"] for r in items}:
        raise ValueError("Predictions must contain every frozen ID exactly once, including failures")
    mapped = {r["id"]: r for r in rows}
    incomplete, scores, grades, versions, scales = [], [], [], set(), set()
    for item in items:
        row = mapped[item["id"]]
        suggestion = row.get("final")
        report = suggestion.get("analysis") if isinstance(suggestion, dict) else None
        reason = None
        if row.get("failure") is not None:
            reason = "recorded_failure"
        elif not isinstance(suggestion, dict) or not isinstance(report, dict):
            reason = "missing_final_analysis"
        else:
            issues = report.get("issues", [])
            if not isinstance(issues, list) or any(not isinstance(i, dict) for i in issues):
                raise ValueError("Invalid issues list")
            if any(i.get("code") == "detail_review_pending" for i in issues):
                reason = "detail_review_pending"
        if reason:
            incomplete.append({"id": item["id"], "reason": reason})
            continue
        score, grade = report.get("score"), suggestion.get("grade")
        version = report.get("scoringVersion")
        if version is not None and (not isinstance(version, str) or not version):
            raise ValueError("Invalid scoring version")
        # Existing unversioned reports use 0..100. Versioned scorers use 0..5
        # unless their run explicitly declares another positive scoreMaximum.
        maximum = predictions.get("scoreMaximum", 100 if version is None else 5)
        if not _number(maximum) or maximum <= 0:
            raise ValueError("Invalid scoreMaximum")
        if not _number(score) or not 0 <= score <= maximum:
            raise ValueError("Scores must be finite and inside the run's declared scale")
        if isinstance(grade, bool) or not isinstance(grade, int) or grade not in [-1, 1, 2, 3, 4, 5]:
            raise ValueError("Grades must be -1 or an integer from 1 through 5")
        versions.add(version)
        scales.add(maximum)
        scores.append(score)
        grades.append(grade)
    if len(versions) > 1 or len(scales) > 1:
        raise ValueError("Do not mix scoring versions or scales within one run")
    summary = {
        "count": len(items), "completedCount": len(items) - len(incomplete),
        "coverage": (len(items) - len(incomplete)) / len(items),
        "finished": predictions.get("finishedAt") is not None,
        "incompleteRows": incomplete,
        "scoringVersion": next(iter(versions)) if versions else None,
        "scoreMaximum": next(iter(scales)) if scales else None,
    }
    complete = summary["finished"] and not incomplete
    summary.update({key: None for key in METRICS})
    if not complete:
        return summary, None
    return summary, (
        np.asarray([r["humanMean"] for r in items], dtype=float),
        np.asarray(scores, dtype=float), np.asarray(grades, dtype=int),
    )


def _divide(numerator, denominator):
    numerator, denominator = np.broadcast_arrays(numerator, denominator)
    return np.divide(numerator, denominator, out=np.full(numerator.shape, np.nan), where=denominator != 0)


def _precision_at_fraction(scores, high, fraction):
    n = scores.shape[1]
    k = max(1, math.ceil(n * fraction))
    boundary = np.partition(scores, n - k, axis=1)[:, n-k:n-k+1]
    above, tied = scores > boundary, scores == boundary
    fraction_at_boundary = (k - above.sum(axis=1)) / tied.sum(axis=1)
    return ((above & high).sum(axis=1) + (tied & high).sum(axis=1) * fraction_at_boundary) / k


def _batch_metrics(human, scores, grades, thresholds):
    """Vectorized image resamples; no quadratic all-photo-pairs expansion."""
    human, scores, grades = (np.atleast_2d(a) for a in (human, scores, grades))
    human_rank, score_rank = rankdata(human, axis=1), rankdata(scores, axis=1)
    human_rank -= human_rank.mean(axis=1, keepdims=True)
    score_rank -= score_rank.mean(axis=1, keepdims=True)
    numerator = np.sum(human_rank * score_rank, axis=1)
    denominator = np.sqrt(np.sum(human_rank**2, axis=1) * np.sum(score_rank**2, axis=1))
    high, low, selected = human >= thresholds.humanHigh, human <= thresholds.humanLow, grades >= 4
    high_selected = (high & selected).sum(axis=1)
    return {
        "spearman": _divide(numerator, denominator),
        "precisionAt20Percent": _precision_at_fraction(scores, high, .2),
        "precisionAt40Percent": _precision_at_fraction(scores, high, .4),
        "selectionPrecision": _divide(high_selected, selected.sum(axis=1)),
        "highRecallAt4Stars": _divide(high_selected, high.sum(axis=1)),
        "selectedCount": selected.sum(axis=1).astype(float),
        "lowPromotionRate": _divide((low & selected).sum(axis=1), low.sum(axis=1)),
        "highDeletionCount": (high & (grades == -1)).sum(axis=1).astype(float),
    }


def point_metrics(human, scores, grades, thresholds=Thresholds()):
    thresholds.validate()
    human, scores, grades = (np.asarray(x) for x in (human, scores, grades))
    if human.ndim != 1 or human.size < 2 or human.shape != scores.shape or human.shape != grades.shape:
        raise ValueError("Metrics require equally sized one-dimensional image arrays")
    return {key: _finite(values[0]) for key, values in _batch_metrics(human, scores, grades, thresholds).items()}


def paired_bootstrap(human, old_scores, old_grades, new_scores, new_grades,
                     thresholds=Thresholds(), repetitions=5000, seed=20261028):
    if isinstance(repetitions, bool) or not isinstance(repetitions, int) or repetitions < 1:
        raise ValueError("Bootstrap repetitions must be a positive integer")
    rng = np.random.default_rng(seed)
    arrays = tuple(np.asarray(x) for x in (human, old_scores, old_grades, new_scores, new_grades))
    n = len(arrays[0])
    distributions = {key: [] for key in METRICS}
    for start in range(0, repetitions, 256):
        indices = rng.integers(0, n, size=(min(256, repetitions - start), n))
        sampled = [a[indices] for a in arrays]
        before = _batch_metrics(sampled[0], sampled[1], sampled[2], thresholds)
        after = _batch_metrics(sampled[0], sampled[3], sampled[4], thresholds)
        for key in METRICS:
            distributions[key].append(after[key] - before[key])
    intervals, valid_counts = {}, {}
    for key, chunks in distributions.items():
        values = np.concatenate(chunks)
        values = values[np.isfinite(values)]
        valid_counts[key] = len(values)
        intervals[key] = np.quantile(values, [.025, .975], method="linear").tolist() if len(values) else None
    return intervals, valid_counts


def _metadata(predictions):
    return {key: predictions.get(key) for key in (
        "benchmarkSHA256", "modelID", "engineVersion", "codeSHA256", "startedAt", "finishedAt",
    )} | {"evaluationMode": predictions.get("evaluationMode", "full-production-inference")}


def _check_pair(before, after, expected_sha=None):
    for predictions in (before, after):
        for key in ("benchmarkSHA256", "modelID", "engineVersion", "codeSHA256"):
            if not isinstance(predictions.get(key), str) or not predictions[key]:
                raise ValueError(f"Run provenance is missing {key}")
    for key in ("benchmarkSHA256", "modelID"):
        if before[key] != after[key]:
            raise ValueError(f"Paired runs must share {key}")
    if expected_sha is not None and before["benchmarkSHA256"] != expected_sha:
        raise ValueError("Frozen spec checksum differs from predictions")


def _point_checks(before, after, delta, thresholds):
    def present(key):
        return before.get(key) is not None and after.get(key) is not None
    return {
        "complete": before["finished"] and after["finished"] and before["coverage"] == 1 and after["coverage"] == 1,
        "spearmanImprovement": present("spearman") and delta["spearman"] + EPSILON >= thresholds.minSpearmanDelta,
        "precision40Improvement": present("precisionAt40Percent") and delta["precisionAt40Percent"] + EPSILON >= thresholds.minPrecision40Delta,
        "precision20NoRegression": present("precisionAt20Percent") and delta["precisionAt20Percent"] >= -EPSILON,
        "selectionPrecisionNoRegression": present("selectionPrecision") and delta["selectionPrecision"] >= -EPSILON,
        "recallWithinTolerance": present("highRecallAt4Stars") and delta["highRecallAt4Stars"] + EPSILON >= -thresholds.maxRecallDrop,
        "lowPromotionNoIncrease": present("lowPromotionRate") and delta["lowPromotionRate"] <= EPSILON,
        "noHighDeletion": present("highDeletionCount") and after["highDeletionCount"] == 0,
    }


def _one_comparison(spec, before, after, thresholds, repetitions, seed, expected_sha):
    _check_pair(before, after, expected_sha)
    old, old_arrays = _extract(spec, before)
    new, new_arrays = _extract(spec, after)
    intervals, counts = {key: None for key in METRICS}, {key: 0 for key in METRICS}
    if old_arrays is not None and new_arrays is not None:
        old.update(point_metrics(*old_arrays, thresholds))
        new.update(point_metrics(*new_arrays, thresholds))
        intervals, counts = paired_bootstrap(old_arrays[0], old_arrays[1], old_arrays[2],
                                            new_arrays[1], new_arrays[2], thresholds, repetitions, seed)
    delta = {key: new[key] - old[key] if old[key] is not None and new[key] is not None else None for key in METRICS}
    checks = _point_checks(old, new, delta, thresholds)
    return {
        "beforeProvenance": _metadata(before), "afterProvenance": _metadata(after),
        "before": old, "after": new, "delta": delta, "pairedDelta95CI": intervals,
        "validBootstrapSamples": counts, "pointChecks": checks, "pointPassed": all(checks.values()),
    }


def _check_replicate(first, second, name):
    for key in ("benchmarkSHA256", "modelID", "engineVersion", "codeSHA256"):
        if first.get(key) != second.get(key):
            raise ValueError(f"{name} replicate changed {key}; freeze the scorer before repeating")
    if first.get("evaluationMode", "full-production-inference") != second.get("evaluationMode", "full-production-inference"):
        raise ValueError(f"{name} replicate changed evaluationMode")
    if first.get("startedAt") is None or second.get("startedAt") is None or first["startedAt"] == second["startedAt"]:
        raise ValueError(f"{name} replicate needs a distinct recorded inference start time")


def compare(spec, before, after, *, replicate=None, thresholds=Thresholds(),
            repetitions=5000, seed=20261028, expected_sha=None):
    thresholds.validate()
    primary = _one_comparison(spec, before, after, thresholds, repetitions, seed, expected_sha)
    confidence_checks = {}
    for key in ("spearman", "precisionAt40Percent"):
        interval = primary["pairedDelta95CI"][key]
        confidence_checks[key] = bool(interval is not None and interval[0] > 0
                                      and primary["validBootstrapSamples"][key] >= math.ceil(repetitions * .95))
    repeated = None
    if replicate is not None:
        if not isinstance(replicate, (tuple, list)) or len(replicate) != 2:
            raise ValueError("Replicate must contain the second before and after runs")
        _check_replicate(before, replicate[0], "Before")
        _check_replicate(after, replicate[1], "After")
        repeated = _one_comparison(spec, *replicate, thresholds, repetitions, seed, expected_sha)
    checks = {
        "primaryPointConditions": primary["pointPassed"],
        "primarySpearman95LowerPositive": confidence_checks["spearman"],
        "primaryPrecision40_95LowerPositive": confidence_checks["precisionAt40Percent"],
        "replicatePresent": repeated is not None,
        "replicatePointConditions": repeated is not None and repeated["pointPassed"],
    }
    return {
        "schemaVersion": 1, "benchmark": spec.get("version"), "evaluationRole": spec.get("evaluationRole"),
        "sampleCount": len(spec["items"]), "thresholds": asdict(thresholds),
        "metricDefinitions": {
            "precisionAt20Percent": "Human mean >= humanHigh among the highest-scoring ceil(N*0.20) photographs; boundary ties have fractional membership.",
            "precisionAt40Percent": "Human mean >= humanHigh among the highest-scoring ceil(N*0.40) photographs; boundary ties have fractional membership.",
            "selectionPrecision": "Human-good fraction among actual grade >= 4 recommendations; undefined when none are recommended.",
            "lowPromotionRate": "Fraction of human mean <= humanLow assigned grade >= 4; undefined when no human-low photographs exist.",
        },
        "bootstrap": {
            "repetitions": repetitions, "seed": seed, "unit": "photograph",
            "pairing": "The same resampled photograph indices are used for before and after.",
            "interval": "Two-sided 95% percentile interval; undefined resamples excluded and valid counts reported; confidence gates require >=95% valid samples.",
            "limitations": "Image-level resampling assumes independent images; photographer/scene clusters and human-rater uncertainty are not modeled. Repeated inference on the same images is not independent sample validation.",
        },
        "primary": primary, "replicate": repeated, "adoptionChecks": checks,
        "primaryPassed": primary["pointPassed"] and all(confidence_checks.values()),
        "adopt": all(checks.values()),
        "decisionScope": "Statistical gate only. Valid frozen holdout provenance, source/formula checks, compatibility and product verification remain required before replacement.",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for key in ("spec", "before", "after", "output"):
        parser.add_argument("--" + key, type=Path, required=True)
    parser.add_argument("--replicate", nargs=2, type=Path, metavar=("BEFORE_2", "AFTER_2"))
    parser.add_argument("--repetitions", type=int, default=5000)
    parser.add_argument("--seed", type=int, default=20261028)
    parser.add_argument("--human-high", type=float, default=.65)
    parser.add_argument("--human-low", type=float, default=.35)
    parser.add_argument("--min-spearman-delta", type=float, default=.02)
    parser.add_argument("--min-precision40-delta", type=float, default=.03)
    parser.add_argument("--max-recall-drop", type=float, default=.02)
    parser.add_argument("--check", action="store_true", help="Exit 1 unless the complete adoption gate passes")
    args = parser.parse_args()
    def read(path):
        return json.loads(path.read_text())
    try:
        paths = [args.spec, args.before, args.after] + (args.replicate or [])
        if args.output.resolve() in [p.resolve() for p in paths]:
            raise ValueError("Output must not overwrite an input")
        if args.replicate and (args.before.resolve() == args.replicate[0].resolve()
                               or args.after.resolve() == args.replicate[1].resolve()):
            raise ValueError("Replicate must use newly generated prediction files")
        thresholds = Thresholds(args.human_high, args.human_low, args.min_spearman_delta,
                                args.min_precision40_delta, args.max_recall_drop)
        result = compare(read(args.spec), read(args.before), read(args.after),
                         replicate=tuple(read(p) for p in args.replicate) if args.replicate else None,
                         thresholds=thresholds, repetitions=args.repetitions, seed=args.seed,
                         expected_sha=hashlib.sha256(args.spec.read_bytes()).hexdigest())
        result["evaluatorSHA256"] = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
        result["inputFiles"] = {str(p.resolve()): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(result, ensure_ascii=False, indent=2, allow_nan=False) + "\n")
    except (ValueError, OSError, KeyError, TypeError) as error:
        parser.error(str(error))
    for key in ("spearman", "precisionAt20Percent", "precisionAt40Percent", "selectionPrecision", "highRecallAt4Stars"):
        p = result["primary"]
        print(f"{key}: {p['before'][key]} -> {p['after'][key]}; paired 95% delta CI {p['pairedDelta95CI'][key]}")
    print(f"Primary passed: {result['primaryPassed']}; replicate present: {bool(result['replicate'])}; adopt: {result['adopt']}")
    print(f"Saved: {args.output}")
    if args.check and not result["adopt"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()

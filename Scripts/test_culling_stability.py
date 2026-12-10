import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import numpy as np

from evaluate_culling_stability import Thresholds, compare, paired_bootstrap, point_metrics


def fixtures(n=200):
    human = np.linspace(0, 1, n)
    rng = np.random.default_rng(11)
    old_scores = np.clip(human * .3 + rng.uniform(0, .7, n), 0, 1) * 5
    new_scores = human * 5
    spec = {"version": "synthetic-frozen", "evaluationRole": "holdout",
            "items": [{"id": str(i), "humanMean": float(y)} for i, y in enumerate(human)]}
    def run(scores, name, started):
        cutoff = np.quantile(scores, .65)
        rows = [{"id": str(i), "final": {"grade": 4 if score >= cutoff else 2,
                 "analysis": {"score": float(score), "scoringVersion": name, "issues": [],
                              "dimensionScores": [3, 3, 3]}}} for i, score in enumerate(scores)]
        return {"benchmarkSHA256": "frozen", "codeSHA256": name, "engineVersion": name,
                "modelID": "local-model", "startedAt": started, "finishedAt": started + 10, "rows": rows}
    return spec, run(old_scores, "before", 10), run(new_scores, "after", 30)


def replicate(before, after):
    outputs = copy.deepcopy((before, after))
    for output in outputs:
        output["startedAt"] += 100
        output["finishedAt"] += 100
    return outputs


class CullingStabilityTests(unittest.TestCase):
    def test_good_fraction_at_k_has_fair_ties_and_is_not_top_list_overlap(self):
        human = np.array([.8, .8, .2, .2, .2])
        scores = np.array([5, 4, 4, 4, 1])
        grades = np.array([4, 4, 4, 4, 2])
        result = point_metrics(human, scores, grades)
        self.assertEqual(result["precisionAt20Percent"], 1)
        self.assertAlmostEqual(result["precisionAt40Percent"], 2/3)
        self.assertEqual(result["selectionPrecision"], .5)
        reversed_result = point_metrics(human[::-1], scores[::-1], grades[::-1])
        self.assertEqual(result, reversed_result)

    def test_constant_scores_have_undefined_rank_but_expected_good_precision(self):
        m = point_metrics([.1, .3, .5, .7, .9], [3]*5, [3]*5)
        self.assertIsNone(m["spearman"])
        self.assertAlmostEqual(m["precisionAt20Percent"], .4)
        self.assertAlmostEqual(m["precisionAt40Percent"], .4)
        self.assertIsNone(m["selectionPrecision"])
        self.assertEqual(m["highRecallAt4Stars"], 0)

    def test_identical_outputs_have_zero_paired_uncertainty(self):
        human = np.linspace(0, 1, 100)
        scores, grades = human * 5, np.where(human >= .65, 4, 2)
        intervals, counts = paired_bootstrap(human, scores, grades, scores, grades, repetitions=127)
        for key in intervals:
            self.assertEqual(intervals[key], [0, 0], key)
            self.assertEqual(counts[key], 127, key)

    def test_bootstrap_recomputes_ranks_and_is_reproducible(self):
        human = np.array([0, .2, .2, .4, .7, .9, 1])
        old = np.array([1, 3, 2, 5, 4, 7, 6])
        new = np.arange(7)
        grades = np.array([1, 1, 2, 3, 4, 5, 5])
        args = (human, old, grades, new, grades)
        one = paired_bootstrap(*args, repetitions=20, seed=345)
        self.assertEqual(one, paired_bootstrap(*args, repetitions=20, seed=345))
        # Independent scalar implementation: rankdata inside each resample,
        # rather than resampling ranks calculated on the original image list.
        from scipy.stats import spearmanr
        rng = np.random.default_rng(345)
        deltas = []
        for indices in rng.integers(0, 7, size=(20, 7)):
            deltas.append(spearmanr(human[indices], new[indices]).statistic
                          - spearmanr(human[indices], old[indices]).statistic)
        np.testing.assert_allclose(one[0]["spearman"], np.quantile(deltas, [.025, .975]), atol=1e-12)

    def test_failed_missing_and_pending_final_block_comparison_without_dropping_rows(self):
        spec, before, after = fixtures()
        after["rows"][0]["failure"] = ""  # Even an empty recorded error is failure.
        after["rows"][1].pop("final")
        after["rows"][2]["final"]["analysis"]["issues"] = [{"code": "detail_review_pending"}]
        result = compare(spec, before, after, repetitions=20)
        self.assertFalse(result["adopt"])
        self.assertFalse(result["primaryPassed"])
        final = result["primary"]["after"]
        self.assertEqual(final["coverage"], 197/200)
        self.assertEqual(final["count"], 200)
        self.assertEqual(final["completedCount"], 197)
        self.assertIsNone(final["spearman"])
        self.assertEqual(len(final["incompleteRows"]), 3)
        self.assertIsNone(result["primary"]["pairedDelta95CI"]["spearman"])

    def test_absent_finished_marker_blocks_adoption(self):
        spec, before, after = fixtures()
        after.pop("finishedAt")
        result = compare(spec, before, after, repetitions=20)
        self.assertFalse(result["primary"]["pointChecks"]["complete"])
        self.assertFalse(result["adopt"])
        self.assertIsNone(result["primary"]["after"]["spearman"])

    def test_duplicate_unknown_or_omitted_ids_are_rejected(self):
        for mutation in (lambda r: r.append(r[0]), lambda r: r.pop(), lambda r: r[0].update(id="unknown")):
            spec, before, after = fixtures()
            mutation(after["rows"])
            with self.assertRaisesRegex(ValueError, "every frozen ID"):
                compare(spec, before, after, repetitions=20)

    def test_invalid_scores_grades_and_mixed_scales_are_rejected(self):
        for score in (float("nan"), float("inf"), True, -1, 5.1):
            spec, before, after = fixtures()
            after["rows"][0]["final"]["analysis"]["score"] = score
            with self.assertRaises(ValueError):
                compare(spec, before, after, repetitions=20)
        for grade in (True, 0, 2.5, 6):
            spec, before, after = fixtures()
            after["rows"][0]["final"]["grade"] = grade
            with self.assertRaises(ValueError):
                compare(spec, before, after, repetitions=20)
        spec, before, after = fixtures()
        after["rows"][0]["final"]["analysis"].pop("scoringVersion")
        with self.assertRaisesRegex(ValueError, "mix scoring"):
            compare(spec, before, after, repetitions=20)

    def test_new_overall_score_need_not_equal_explanatory_dimensions(self):
        spec, before, after = fixtures()
        result = compare(spec, before, after, repetitions=20)
        self.assertEqual(result["primary"]["after"]["spearman"], 1)
        self.assertEqual(after["rows"][0]["final"]["analysis"]["dimensionScores"], [3, 3, 3])
        self.assertEqual(after["rows"][0]["final"]["analysis"]["score"], 0)

    def test_same_benchmark_model_and_matching_spec_hash_are_required(self):
        for key in ("benchmarkSHA256", "modelID"):
            spec, before, after = fixtures()
            after[key] = "different"
            with self.assertRaises(ValueError):
                compare(spec, before, after, repetitions=20)
        spec, before, after = fixtures()
        with self.assertRaisesRegex(ValueError, "checksum"):
            compare(spec, before, after, expected_sha="different", repetitions=20)

    def test_strong_improvement_requires_replicate_and_passes_only_with_it(self):
        spec, before, after = fixtures()
        result = compare(spec, before, after, repetitions=300)
        self.assertTrue(result["primaryPassed"])
        self.assertFalse(result["adopt"])
        self.assertFalse(result["adoptionChecks"]["replicatePresent"])
        result = compare(spec, before, after, replicate=replicate(before, after), repetitions=300)
        self.assertTrue(result["adopt"])
        json.dumps(result, allow_nan=False)

    def test_replicate_cannot_change_code_or_reuse_same_run(self):
        spec, before, after = fixtures()
        with self.assertRaisesRegex(ValueError, "distinct recorded"):
            compare(spec, before, after, replicate=(before, after), repetitions=20)
        second = replicate(before, after)
        second[1]["codeSHA256"] = "changed"
        with self.assertRaisesRegex(ValueError, "changed code"):
            compare(spec, before, after, replicate=second, repetitions=20)

    def test_second_run_regression_blocks_adoption(self):
        spec, before, after = fixtures()
        second = replicate(before, after)
        for old, new in zip(second[0]["rows"], second[1]["rows"]):
            new["final"]["analysis"]["score"] = old["final"]["analysis"]["score"]
            new["final"]["grade"] = old["final"]["grade"]
        result = compare(spec, before, after, replicate=second, repetitions=100)
        self.assertTrue(result["primaryPassed"])
        self.assertFalse(result["adopt"])
        self.assertFalse(result["replicate"]["pointChecks"]["spearmanImprovement"])

    def test_higher_precision_by_selecting_fewer_cannot_hide_recall_loss(self):
        spec, before, after = fixtures()
        for row in after["rows"]:
            row["final"]["grade"] = 4 if int(row["id"]) == 199 else 2
        result = compare(spec, before, after, repetitions=100)
        self.assertEqual(result["primary"]["after"]["selectionPrecision"], 1)
        self.assertFalse(result["primary"]["pointChecks"]["recallWithinTolerance"])
        self.assertFalse(result["primaryPassed"])

    def test_no_high_or_low_class_and_high_deletion_cannot_pass(self):
        spec, before, after = fixtures()
        for item in spec["items"]:
            item["humanMean"] = .4 + float(item["id"])/1000
        result = compare(spec, before, after, repetitions=30)
        self.assertIsNone(result["primary"]["after"]["highRecallAt4Stars"])
        self.assertIsNone(result["primary"]["after"]["lowPromotionRate"])
        self.assertFalse(result["primaryPassed"])
        spec, before, after = fixtures()
        after["rows"][-1]["final"]["grade"] = -1
        result = compare(spec, before, after, repetitions=30)
        self.assertFalse(result["primary"]["pointChecks"]["noHighDeletion"])

    def test_thresholds_are_explicit_and_invalid_values_are_rejected(self):
        spec, before, after = fixtures()
        thresholds = Thresholds(minSpearmanDelta=1.5)
        result = compare(spec, before, after, thresholds=thresholds, repetitions=20)
        self.assertEqual(result["thresholds"]["minSpearmanDelta"], 1.5)
        self.assertFalse(result["primaryPassed"])
        for thresholds in (Thresholds(humanLow=.8), Thresholds(minPrecision40Delta=-.1), Thresholds(maxRecallDrop=float("nan"))):
            with self.assertRaises(ValueError):
                compare(spec, before, after, thresholds=thresholds, repetitions=20)

    def test_cli_checks_file_checksum_and_writes_report_without_replacing_inputs(self):
        import hashlib
        spec, before, after = fixtures()
        script = Path(__file__).with_name("evaluate_culling_stability.py")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root/"spec.json").write_text(json.dumps(spec))
            sha = hashlib.sha256((root/"spec.json").read_bytes()).hexdigest()
            before["benchmarkSHA256"] = after["benchmarkSHA256"] = sha
            for name, value in (("before", before), ("after", after)):
                (root/f"{name}.json").write_text(json.dumps(value))
            command = [sys.executable, str(script), "--spec", str(root/"spec.json"),
                       "--before", str(root/"before.json"), "--after", str(root/"after.json"),
                       "--repetitions", "30", "--output", str(root/"report.json"), "--check"]
            process = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(process.returncode, 1, process.stderr)
            report = json.loads((root/"report.json").read_text())
            self.assertFalse(report["adopt"])
            self.assertEqual(len(report["inputFiles"]), 3)
            self.assertEqual(hashlib.sha256((root/"spec.json").read_bytes()).hexdigest(), sha)
            command[command.index("--output") + 1] = str(root/"after.json")
            process = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(process.returncode, 2)
            self.assertIn("must not overwrite", process.stderr)


if __name__ == "__main__":
    unittest.main()

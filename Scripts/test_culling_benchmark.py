import copy
import unittest

from culling_benchmark import describe_score, evaluate, metrics, ranks, top_weights, validate_score
from compare_culling_benchmark import compare


class CullingBenchmarkMetricTests(unittest.TestCase):
    def setUp(self):
        self.spec = {"humanHigh": .65, "humanLow": .35, "clearPairGap": .2, "topFraction": .2,
                     "gates": {"coverage": 1, "spearman": .5, "clearPairAccuracy": .8,
                               "topPrecision": .6, "highRecallAt4Stars": .7,
                               "lowPromotionRateMax": .1, "highDeletionCountMax": 0},
                     "items": [{"id": str(i), "humanMean": i / 10} for i in range(11)]}
        self.rows = [{**r, "score": round(r["humanMean"] * 100),
                      "grade": 4 if r["humanMean"] >= .65 else 2} for r in self.spec["items"]]

    def predictions(self):
        rows = []
        for r in self.rows:
            s = {"grade": r["grade"], "reason": "test", "analysis": {"score": r["score"], "issues": []}}
            rows.append({"id": r["id"], "overview": s, "final": copy.deepcopy(s)})
        return {"rows": rows, "finishedAt": 1}

    def test_mean_contract_and_missing_are_verified_independently(self):
        report = {"score": 4.1, "dimensionScores": [4]*5, "overallScore": 4.6, "scoringVersion": "equal-mean-5-v1"}
        validate_score(report, 4)
        self.assertIn("÷ 6 = 4.10 / 5", describe_score(report))
        for change in [{"score": 4.2}, {"overallScore": 4.7}, {"scoringVersion": "unknown"}, {"score": float("nan")}]:
            with self.assertRaises(ValueError): validate_score({**report, **change}, 4)
        with self.assertRaises(ValueError): validate_score(report, 5)
        validate_score({**report, "overallScore": None, "score": 4}, 4)
        validate_score({**report, "overallScore": 0, "score": 3.33}, 3)

    def test_photo_four_version_requires_exactly_its_visible_components(self):
        report = {"score": 4.24, "dimensionScores": [4,4,4.5,4.5], "overallScore": 4.2,
                  "scoringVersion": "equal-mean-photo-four-v1"}
        validate_score(report, 4)
        self.assertIn("÷ 5 = 4.24 / 5", describe_score(report))
        validate_score({**report, "overallScore": None, "score": 4.25}, 4)
        for changed in [{"dimensionScores": [4,4,4.5,4,4.5]},
                        {"scoringVersion": "equal-mean-5-v1"}, {"score": 4.2}]:
            with self.assertRaises(ValueError): validate_score({**report, **changed}, 4)

    def test_photo_tle_mean_rounds_exact_decimal_inputs(self):
        report = {"score": 3.53, "dimensionScores": [3.5,4.5,3], "overallScore": 3.1,
                  "scoringVersion": "equal-mean-photo-tle-v1"}
        validate_score(report, 4)
        self.assertIn("÷ 4 = 3.53 / 5", describe_score(report))
        validate_score({**report, "overallScore": None, "score": 3.67}, 4)
        validate_score({**report, "overallScore": 0, "score": 2.75}, 3)
        for changed in [{"dimensionScores": [3.5,4.5,3,4]}, {"dimensionScores": [3.2,4.5,3]},
                        {"scoringVersion": "equal-mean-5-v1"}, {"score": 3.52}]:
            with self.assertRaises(ValueError): validate_score({**report, **changed}, 4)

    def test_mixed_scales_cannot_enter_a_ranking(self):
        output = self.predictions()
        output["rows"][0]["overview"] = {"grade": 4, "reason": "mean", "analysis": {
            "score": 4, "dimensionScores": [4]*5, "scoringVersion": "equal-mean-5-v1"}}
        with self.assertRaises(ValueError): evaluate(self.spec, output)

    def test_perfect_and_reversed_ranking(self):
        result = metrics(self.rows, self.spec)
        for key in ["spearman", "clearPairAccuracy", "topPrecision", "highRecallAt4Stars"]:
            self.assertAlmostEqual(result[key], 1)
        reversed_rows = [{**r, "score": 100-r["score"]} for r in self.rows]
        result = metrics(reversed_rows, self.spec)
        self.assertAlmostEqual(result["spearman"], -1)
        self.assertEqual(result["clearPairAccuracy"], 0)
        self.assertEqual(result["topPrecision"], 0)

    def test_constant_predictions_cannot_pass(self):
        rows = [{**r, "score": 60, "grade": 3} for r in self.rows]
        m = metrics(rows, self.spec)
        self.assertIsNone(m["spearman"])
        self.assertEqual(m["clearPairAccuracy"], .5)
        self.assertAlmostEqual(m["topPrecision"], m["topK"] / len(rows))
        self.assertEqual(m["highRecallAt4Stars"], 0)
        output = self.predictions()
        for row in output["rows"]:
            row["final"]["analysis"]["score"] = 60
            row["final"]["grade"] = 3
        self.assertFalse(evaluate(self.spec, output)[0]["passed"])

    def test_ties_are_fractional_and_order_invariant(self):
        self.assertEqual(ranks([8, 1, 8, 4]), [2.5, 0, 2.5, 1])
        self.assertEqual(top_weights([9, 8, 8, 1], 2), [1, .5, .5, 0])
        rows = [{**r, "score": (r["score"] // 30)*30} for r in self.rows]
        self.assertEqual(metrics(rows, self.spec), metrics(list(reversed(rows)), self.spec))
        weights = top_weights([9, 8, 8, 1], 2)
        self.assertEqual(sum(w*w for w in weights) / 2, .75, "Independent tie breaks have fractional expected overlap even with identical rankings")

    def test_missing_failed_and_pending_detail_never_count_as_completed(self):
        output = self.predictions()
        self.assertTrue(evaluate(self.spec, output)[0]["passed"])
        output["rows"][0]["failure"] = "timeout"
        output["rows"][1]["final"] = None
        output["rows"][2]["final"]["analysis"]["issues"] = [{"code": "detail_review_pending"}]
        report, _ = evaluate(self.spec, output)
        self.assertFalse(report["passed"])
        self.assertEqual(report["stages"]["final"]["coverage"], 8/11)
        self.assertEqual(report["stages"]["overview"]["coverage"], 1)

    def test_duplicate_unknown_or_missing_ids_are_rejected(self):
        for mutation in [lambda r:r.append(r[0]), lambda r:r.pop(), lambda r:r[0].update(id="unknown")]:
            output = self.predictions()
            mutation(output["rows"])
            with self.assertRaises(ValueError):
                evaluate(self.spec, output)

    def test_low_aesthetics_is_not_a_deletion_label(self):
        rows = [{**r, "grade": -1} if r["humanMean"] <= .35 else r for r in self.rows]
        self.assertEqual(metrics(rows, self.spec)["highDeletionCount"], 0)
        rows[-1]["grade"] = -1
        self.assertEqual(metrics(rows, self.spec)["highDeletionCount"], 1)

    def test_unfinished_and_absent_class_cannot_pass(self):
        output = self.predictions()
        output.pop("finishedAt")
        self.assertFalse(evaluate(self.spec, output)[0]["passed"])
        neutral = [{**r, "humanMean": .5} for r in self.rows]
        m = metrics(neutral, self.spec)
        self.assertIsNone(m["highRecallAt4Stars"])
        self.assertIsNone(m["lowPromotionRate"])
        self.assertIsNone(m["clearPairAccuracy"])

    def test_paired_comparison_catches_new_false_promotions_and_lost_good_photos(self):
        self.spec["version"] = "synthetic"
        before = {**self.predictions(), "benchmarkSHA256": "same", "modelID": "model", "engineVersion": "old", "codeSHA256": "old"}
        after = copy.deepcopy(before)
        after["engineVersion"] = "new"
        after["rows"][0]["final"]["grade"] = 4
        after["rows"][5]["final"]["grade"] = 4
        after["rows"][-1]["final"]["grade"] = 2
        report = compare(self.spec, before, after, repetitions=20)
        self.assertEqual(report["afterEvaluationMode"], "full-production-inference")
        self.assertEqual(report["transitions"]["lowNewlyPromoted"], ["0"])
        self.assertEqual(report["transitions"]["highLost"], ["10"])
        self.assertEqual(report["transitions"]["middleNewlySelected"], ["5"])
        self.assertEqual(report["pairedDelta95CI"]["spearman"], [0, 0])
        after["evaluationMode"] = "development-v3-response-replay"
        self.assertEqual(compare(self.spec, before, after, repetitions=1)["afterEvaluationMode"], "development-v3-response-replay")
        after["modelID"] = "different"
        with self.assertRaises(ValueError): compare(self.spec, before, after, repetitions=1)
        after["modelID"] = "model"
        after["rows"][0]["failure"] = "missing"
        with self.assertRaises(ValueError): compare(self.spec, before, after, repetitions=1)


if __name__ == "__main__":
    unittest.main()

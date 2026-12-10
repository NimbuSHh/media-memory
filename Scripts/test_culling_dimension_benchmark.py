import unittest

from culling_dimension_benchmark import ranking_metrics


class DimensionMetricTests(unittest.TestCase):
    def testPerfectAndReversedRanks(self):
        self.assertAlmostEqual(ranking_metrics([-1, 0, 1], [1, 3, 5])["spearman"], 1)
        self.assertAlmostEqual(ranking_metrics([-1, 0, 1], [5, 3, 1])["spearman"], -1)
        self.assertEqual(ranking_metrics([-1, 0, 1], [5, 3, 1])["clearPairAccuracy"], 0)

    def testConstantOutputsAreNotPassedOffAsCorrect(self):
        result = ranking_metrics([-1, 0, 1], [3, 3, 3])
        self.assertIsNone(result["spearman"])
        self.assertEqual(result["clearPairAccuracy"], 0.5)

    def testNearbyHumanPreferencesDoNotCreateClearPairs(self):
        result = ranking_metrics([0, 0.2, 0.4], [1, 2, 3])
        self.assertEqual(result["clearPairCount"], 1)
        self.assertEqual(result["clearPairAccuracy"], 1)
        self.assertIsNone(ranking_metrics([0, 0.2], [1, 2])["clearPairAccuracy"])

    def testMalformedInputsCannotProduceMetrics(self):
        for human, predicted in [([0, 1], [2]), ([0, float("nan")], [1, 2]), ([0, 1], [1, float("inf")])]:
            with self.assertRaises(ValueError):
                ranking_metrics(human, predicted)


if __name__ == "__main__":
    unittest.main()

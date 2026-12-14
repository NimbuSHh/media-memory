import unittest

from summarize_culling_timings import summarize


class TimingTests(unittest.TestCase):
    def test_union_is_independent_of_completion_order_and_does_not_double_count(self):
        result = summarize([
            "pipeline_timing stage=culling_calibration id=a start_us=18 us=8 outcome=ok",
            "pipeline_timing stage=culling_http id=a start_us=11 us=2 outcome=cancelled",
            "pipeline_timing stage=culling_http id=a start_us=10 us=10 outcome=ok",
            "pipeline_timing stage=culling_calibration id=a start_us=12 us=4 outcome=error",
            "pipeline_timing stage=culling_view_published id=a start_us=27 us=0 outcome=ok",
        ])
        self.assertEqual(result["http_calibration_overlap_us"], 6)
        self.assertEqual(result["calibration_outside_http_us"], 6)
        self.assertEqual(result["stages"]["culling_http"]["wall_us"], 10)
        self.assertEqual(result["stages"]["culling_calibration"]["outcomes"], {"ok": 1, "error": 1})
        self.assertEqual(result["stages"]["culling_view_published"]["wall_us"], 0)

    def test_ignores_non_culling_records_and_drops_ids(self):
        result = summarize([
            "pipeline_timing stage=library id=sensitive start_us=0 us=1 outcome=ok",
            "pipeline_timing stage=comparison_gate id=sensitive start_us=0 us=2 outcome=ok",
            "unrelated text",
        ])
        self.assertEqual(list(result["stages"]), ["comparison_gate"])
        self.assertNotIn("sensitive", str(result))


if __name__ == "__main__":
    unittest.main()

import importlib.util
import os
from pathlib import Path
import sys
import types
import unittest
from unittest import mock

from pipeline_benchmark import LIMITED, compare, summarize


class PipelineTests(unittest.TestCase):
    def test_pair_gate_rejects_resource_or_tail_regression(self):
        base = dict.fromkeys(LIMITED, 10)
        base.update(workload="cold-list-1", wall_s=200, first_pass=99, complete=100, total=100)
        pairs = [dict(baseline=base, candidate=dict(base, wall_s=2, equivalent=True, stable=True, reviewed=True))
                 for _ in range(5)]
        self.assertFalse(compare(pairs, 100)["rejected"])
        pairs[1]["candidate"].update(physical_peak_bytes=11, wall_s=3, complete=99)
        result = compare(pairs, 100)
        self.assertEqual(result["median"], 100)
        self.assertEqual(result["rejected"], ["coverage", "physical_peak_bytes", "speedup"])
        with self.assertRaises(ValueError):
            compare(pairs[:4], 100)

    def test_nested_intervals_are_not_added(self):
        summary = summarize([
            "pipeline_timing stage=inputs_wait id=a start_us=10 us=100 outcome=ok",
            "pipeline_timing stage=audio id=b start_us=12 us=70 outcome=ok",
            "pipeline_timing stage=frames_mismatch id=a start_us=18 us=0 outcome=ok",
            "pipeline_timing stage=audio id=c start_us=150 us=10 outcome=cancelled",
        ])
        self.assertEqual(summary["busy_union_s"], 110 / 1e6)
        self.assertEqual(summary["observed_span_s"], 150 / 1e6)
        self.assertEqual(summary["input_mismatches"], 1)
        self.assertEqual(summary["stages"]["audio"]["cancelled"], 1)
        with self.assertRaises(ValueError):
            summarize(["pipeline_timing stage=bad"])

    @staticmethod
    def worker_module():
        root = Path(__file__).resolve().parents[1]
        path = root / "Sources/MediaMemoryCore/Resources/media_worker.py"
        spec = importlib.util.spec_from_file_location("media_worker", path)
        module = importlib.util.module_from_spec(spec)
        with mock.patch.dict(os.environ, MEDIA_MEMORY_WORK_ROOT=str(root), MEDIA_MEMORY_MODEL_ROOT=str(root)):
            spec.loader.exec_module(module)
        return module

    def test_worker_cache_limit_and_idle_lifecycle(self):
        module = self.worker_module()
        worker = module.Worker()
        mx = mock.Mock()
        images = mock.Mock()
        with mock.patch.dict(sys.modules, {"mlx": types.SimpleNamespace(core=mx), "mlx.core": mx,
                                           "omlx.utils.image": images}):
            for value, expected in [("invalid", 1024), ("0", 0), ("2048", 2048), ("-1", None)]:
                mx.reset_mock()
                with mock.patch.dict(os.environ, MEDIA_MEMORY_MLX_CACHE_MIB=value):
                    module.configure_cache()
                if expected is None:
                    mx.set_cache_limit.assert_not_called()
                else:
                    mx.set_cache_limit.assert_called_once_with(expected * 1024 * 1024)
            worker.embedding_model, worker.embedding_processor, worker.aligner = object(), object(), object()
            worker.handle({"operation": "trim"})
            self.assertIsNotNone(worker.aligner)
            worker.handle({"operation": "idle"})
            self.assertIsNone(worker.aligner)
            self.assertIsNotNone(worker.embedding_model)
            self.assertIsNotNone(worker.embedding_processor)
            worker.handle({"operation": "unload"})
            self.assertIsNone(worker.embedding_model)
            self.assertIsNone(worker.embedding_processor)
            self.assertEqual(mx.method_calls, [mock.call.synchronize(), mock.call.clear_cache()] * 3)
            self.assertEqual(images.clear_image_decode_cache.call_count, 3)

    @unittest.skipUnless(importlib.util.find_spec("numpy"), "needs NumPy")
    def test_worker_row_conversion_and_order(self):
        import numpy as np
        module = self.worker_module()
        worker = module.Worker()
        mx = types.SimpleNamespace(float32=np.float32, eval=lambda x: None)
        vectors = np.array([[3., 4.], [1., 0.]], dtype=np.float32)
        worker.embedding_model = types.SimpleNamespace(process=lambda items, processor: vectors[:len(items)])
        with mock.patch.dict(sys.modules, {"mlx": types.SimpleNamespace(core=mx), "mlx.core": mx}):
            with mock.patch.dict(os.environ, MEDIA_MEMORY_EMBEDDING_BUFFER="0"):
                reference = worker.embedding_rows([{}, {}])
            with mock.patch.dict(os.environ, MEDIA_MEMORY_EMBEDDING_BUFFER="1"):
                results = worker.embedding_rows([{}, {}])
            self.assertEqual(reference, results)
            self.assertEqual(results, [worker.vector_result(np.array(row.tolist(), dtype=np.float32)) for row in vectors])
            self.assertEqual(worker.embedding_rows([{}]), [results[0]])
            with self.assertRaises(ValueError):
                worker.embedding_rows([{}, {}, {}])
            for bad in ([0., 0.], [float("nan")], [float("inf")]):
                with self.assertRaises(ValueError):
                    worker.vector_result(np.asarray(bad, dtype=np.float32))


if __name__ == "__main__":
    unittest.main()

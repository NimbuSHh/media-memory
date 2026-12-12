#!/usr/bin/env python3
"""Compare two independent, same-shaped local embedding requests without touching the live worker."""

import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import resource
import statistics
import subprocess
import sys
import time


def run(path, width, memory_limit):
    import mlx.core as mx
    from PIL import Image
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources/MediaMemoryCore/Resources"))
    from media_worker import Worker, WORK_ROOT, MODEL_ROOT, require_below

    requests = json.loads(path.read_text())
    if len(requests) != 2:
        raise ValueError("Expected a pair of independent requests")
    shapes = []
    for request in requests:
        model = require_below(request["model_path"], MODEL_ROOT, "model")
        sizes = []
        for filename in request.get("image_paths", []):
            with Image.open(require_below(filename, WORK_ROOT, "image")) as image:
                sizes.append(image.size)
        shapes.append((model, request.get("instruction"), sizes))
    if shapes[0] != shapes[1]:
        raise ValueError("Only matching model, instruction, frame count and dimensions are supported")
    mx.set_memory_limit(memory_limit)
    worker = Worker()
    items = [worker.embedding_item(req) for req in requests]
    # Reject text padding differences before trying a combined run.
    tokenizer = worker.embedding_processor.tokenizer
    if len({len(tokenizer.encode(item["text"])) for item in items}) != 1:
        raise ValueError("Text token counts differ")
    durations, hashes = [], []
    for iteration in range(6):
        start = time.perf_counter()
        result = []
        for offset in range(0, 2, width):
            result.extend(worker.embedding_rows(items[offset:offset + width]))
        mx.synchronize()
        if iteration:
            durations.append(time.perf_counter() - start)
        hashes.append(hashlib.sha256(json.dumps(result, allow_nan=False).encode()).hexdigest())
    return dict(width=width, seconds=statistics.median(durations), digests=hashes,
                peak_mlx_bytes=mx.get_peak_memory(), peak_rss=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pair", type=Path)
    parser.add_argument("--mlx-bytes", type=int, required=True)
    parser.add_argument("--width", type=int, choices=[1, 2], help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.mlx_bytes <= 0 or not all(os.environ.get(v) for v in ("MEDIA_MEMORY_MODEL_ROOT", "MEDIA_MEMORY_WORK_ROOT")):
        parser.error("Specify an existing local model root, isolated work root and a positive MLX byte limit")
    if args.width:
        with contextlib.redirect_stdout(sys.stderr):
            result = run(args.pair, args.width, args.mlx_bytes)
        print(json.dumps(result))
        return
    def trial(width):
        output = subprocess.check_output([sys.executable, "-B", __file__, str(args.pair),
                                          "--mlx-bytes", str(args.mlx_bytes), "--width", str(width)])
        return json.loads(output)
    single = trial(1)
    if single["peak_mlx_bytes"] > args.mlx_bytes:
        raise SystemExit("Baseline exceeds the budget")
    batch = trial(2)
    identical = len(set(single.pop("digests") + batch.pop("digests"))) == 1
    within = all(batch[key] <= single[key] for key in ("peak_mlx_bytes", "peak_rss"))
    print(json.dumps(dict(single=single, batch=batch, identical=identical, within=within,
                          speedup=single["seconds"] / batch["seconds"])))
    if not (identical and within and batch["seconds"] < single["seconds"]):
        raise SystemExit(2)


if __name__ == "__main__":
    main()

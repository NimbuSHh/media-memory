#!/usr/bin/env python3
"""JSON-lines MLX worker for Media Memory.

Only paths below the configured oMLX model root and Media Memory work root are
accepted. The two distinct direct-loaded models may remain resident during one
build session, while all inference requests stay serialized by the Swift lane.
"""

from __future__ import annotations

import contextlib
import base64
import gc
import json
import mimetypes
import os
from pathlib import Path
import sys
from typing import Any


PROTOCOL_STDOUT = sys.stdout
MODEL_ROOT = Path(os.environ["MEDIA_MEMORY_MODEL_ROOT"]).expanduser().resolve()
WORK_ROOT = Path(os.environ["MEDIA_MEMORY_WORK_ROOT"]).expanduser().resolve()
TRACE_MEMORY = os.environ.get("MEDIA_MEMORY_PIPELINE_TIMINGS") == "1"


def configure_cache() -> None:
    # Limit only MLX's free buffer pool. The live graph must still fit unchanged.
    import mlx.core as mx

    try:
        limit = int(os.environ.get("MEDIA_MEMORY_MLX_CACHE_MIB", "1024"))
        if not -1 <= limit <= sys.maxsize // (1024 * 1024):
            raise ValueError()
    except ValueError:
        limit = 1024
    if limit >= 0 and hasattr(mx, "set_cache_limit"):
        mx.set_cache_limit(limit * 1024 * 1024)


def memory_stats(request: dict[str, Any]) -> dict[str, Any] | None:
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return None
    try:
        sizes = []
        if request.get("operation") == "embed":
            from PIL import Image
            for name in request.get("image_paths", []):
                with Image.open(require_below(name, WORK_ROOT, "image")) as image:
                    sizes.append(f"{image.width}x{image.height}")
        return {"active": mx.get_active_memory(), "cache": mx.get_cache_memory(),
                "peak": mx.get_peak_memory(), "sizes": sizes}
    except (AttributeError, RuntimeError, OSError, ValueError, ImportError):
        return None


def emit(payload: dict[str, Any]) -> None:
    PROTOCOL_STDOUT.write(json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n")
    PROTOCOL_STDOUT.flush()


def require_below(path_value: str, root: Path, kind: str) -> Path:
    path = Path(path_value).expanduser().resolve()
    try:
        path.relative_to(root)
    except ValueError as exc:
        raise ValueError(f"{kind} path is outside its allowed root") from exc
    if not path.exists():
        raise FileNotFoundError(f"{kind} path does not exist")
    return path


class Worker:
    def __init__(self) -> None:
        self.aligner = None
        self.embedding_model = None
        self.embedding_processor = None

    def unload(self) -> None:
        self.embedding_model = None
        self.embedding_processor = None
        self.trim(release_aligner=True)

    def trim(self, *, release_aligner: bool) -> None:
        # oMLX also caches decoded RGB images outside Metal. This is the
        # private worker's cache, independent of the HTTP serving process.
        clear_images = getattr(sys.modules.get("omlx.utils.image"), "clear_image_decode_cache", None)
        if clear_images is not None:
            clear_images()
        if release_aligner:
            self.aligner = None
            gc.collect()
        mx = sys.modules.get("mlx.core")
        if mx is not None:
            mx.synchronize()
            mx.clear_cache()

    def activate_aligner(self, model_path: Path) -> None:
        if self.aligner is not None:
            return
        from mlx_audio.stt.utils import load

        configure_cache()
        self.aligner = load(str(model_path), lazy=False)

    def activate_embedding(self, model_path: Path) -> None:
        if self.embedding_model is not None:
            return
        from omlx.models import mlx_embeddings_compat as compat

        compat.patch_qwen3_vl_processor_for_torch_free_image_loading()
        # A warm worker alternates image and text queries of different lengths.
        # Older oMLX versions don't ship this position-id compatibility fix.
        reset_positions = getattr(compat, "patch_qwen3_vl_position_ids_recompute", None)
        if reset_positions is not None:
            reset_positions()
        from mlx_embeddings import load

        configure_cache()
        self.embedding_model, self.embedding_processor = load(str(model_path), lazy=False)

    @staticmethod
    def image_data_uri(path: Path) -> str:
        mime_type = mimetypes.guess_type(path.name)[0] or "image/jpeg"
        encoded = base64.b64encode(path.read_bytes()).decode("ascii")
        return f"data:{mime_type};base64,{encoded}"

    def align(self, request: dict[str, Any]) -> dict[str, Any]:
        model_path = require_below(request["model_path"], MODEL_ROOT, "model")
        audio_path = require_below(request["audio_path"], WORK_ROOT, "audio")
        text = str(request["text"]).strip()
        if not text:
            return {"items": []}
        language = str(request.get("language") or "English")
        self.activate_aligner(model_path)
        result = self.aligner.generate(
            audio=str(audio_path),
            text=text,
            language=language,
        )
        return {
            "items": [
                {
                    "text": item.text,
                    "start_ms": int(round(item.start_time * 1000)),
                    "end_ms": int(round(item.end_time * 1000)),
                }
                for item in result.items
            ]
        }

    def embedding_item(self, request: dict[str, Any]) -> dict[str, Any]:
        model_path = require_below(request["model_path"], MODEL_ROOT, "model")
        image_paths = [
            require_below(value, WORK_ROOT, "image")
            for value in request.get("image_paths", [])
        ]
        self.activate_embedding(model_path)
        item: dict[str, Any] = {
            "text": str(request.get("text") or ""),
            "instruction": str(
                request.get("instruction")
                or "Represent this video moment for retrieval."
            ),
        }
        if image_paths:
            item["image"] = [self.image_data_uri(path) for path in image_paths]

        return item

    def embed(self, request: dict[str, Any]) -> dict[str, Any]:
        return self.embedding_rows([self.embedding_item(request)])[0]

    def embedding_rows(self, items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        import mlx.core as mx
        import numpy as np

        # Production always supplies a single item. The offline comparison
        # passes independent items to the same processor, never joined prompts.
        output = self.embedding_model.process(items, self.embedding_processor)
        # The model output is bfloat16. Convert it inside MLX before crossing
        # the Python buffer boundary; NumPy cannot consume MLX bfloat16 via
        # PEP 3118 directly.
        output = output.astype(mx.float32)
        mx.eval(output)
        vectors = None
        if os.environ.get("MEDIA_MEMORY_EMBEDDING_BUFFER", "1") == "1":
            try:
                vectors = np.asarray(output, dtype=np.float32)
            except (BufferError, TypeError, ValueError):
                # Older MLX releases may not expose a compatible float buffer.
                pass
        if vectors is None:
            vectors = np.array(output.tolist(), dtype=np.float32)
        if len(items) == 1:
            return [self.vector_result(vectors.reshape(-1))]
        if vectors.ndim != 2 or vectors.shape[0] != len(items):
            raise ValueError("expected one embedding row per independent input")
        return [self.vector_result(row) for row in vectors]

    @staticmethod
    def vector_result(vector: Any) -> dict[str, Any]:
        import numpy as np

        norm = float(np.linalg.norm(vector))
        if not np.isfinite(vector).all() or not np.isfinite(norm) or norm <= 0:
            raise ValueError("embedding output is not a finite non-zero vector")
        if abs(norm - 1.0) > 1e-3:
            vector = vector / norm
            norm = float(np.linalg.norm(vector))
        return {"dimension": int(vector.size), "norm": norm, "vector": vector.tolist()}

    def handle(self, request: dict[str, Any]) -> dict[str, Any]:
        operation = request.get("operation")
        if operation == "ping":
            return {"status": "ready"}
        if operation == "unload":
            self.unload()
            return {"status": "unloaded"}
        if operation in ("trim", "idle"):
            self.trim(release_aligner=operation == "idle")
            return {"status": "trimmed"}
        if operation == "align":
            return self.align(request)
        if operation == "embed":
            return self.embed(request)
        raise ValueError(f"unsupported operation: {operation}")


def main() -> None:
    worker = Worker()
    for line in sys.stdin:
        try:
            request = json.loads(line)
            with contextlib.redirect_stdout(sys.stderr):
                result = worker.handle(request)
            response = {"ok": True, "result": result}
            if TRACE_MEMORY:
                response["memory"] = memory_stats(request)
            emit(response)
        except Exception as exc:
            emit({"ok": False, "error": f"{type(exc).__name__}: {exc}"})


if __name__ == "__main__":
    main()

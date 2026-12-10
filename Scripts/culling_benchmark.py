#!/usr/bin/env python3
"""Frozen human-label benchmark; inference uses the production Swift analyzer.

Only `freeze` needs scipy. Other commands and metric tests use the standard library.
Downloaded photographs and local reports stay under .build, never in the app bundle.
"""
import argparse
import hashlib
import html
import json
import math
from pathlib import Path
import random
import statistics
import sys
import zipfile

REPO = Path(__file__).resolve().parents[1]
SPEC = REPO / "Benchmarks/Culling/aadb-v1.json"
SEED = "media-memory-culling-aadb-v1-20261027"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read(path):
    return json.loads(Path(path).read_text())


def write(path, value):
    Path(path).write_text(json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False) + "\n")


def freeze(args):
    from scipy.io import loadmat
    if SPEC.exists():
        raise ValueError("Frozen benchmark already exists; create a new version to change the sample.")
    mat = loadmat(args.labels)
    rows = [{"id": str(n[0]), "humanMean": round(float(s), 6)}
            for n, s in zip(mat["testNameList"][0], mat["testScore"][0])]
    assert len(rows) == 1000 and len({r["id"] for r in rows}) == 1000
    rows.sort(key=lambda r: digest((SEED + r["id"]).encode()))
    rows = rows[:120]  # Uniform hash sampling, independent of images, labels and model predictions.
    with zipfile.ZipFile(args.images) as archive:
        for row in rows:
            row["sha256"] = digest(archive.read("AADB_newtest_originalSize/" + row["id"]))
    spec = {
        "version": "aadb-v1", "seed": SEED, "population": 1000,
        "sampling": "First 120 official test IDs ordered by SHA256(seed + ID); no label filtering",
        "labelSource": "https://github.com/aimerykong/deepImageAestheticsAnalysis/blob/master/AADBinfo.mat",
        "imageSource": "https://drive.google.com/file/d/115qnIQ-9pl5Vt06RyFue3b6DabakATmJ/view",
        "paper": "https://ics.uci.edu/~fowlkes/papers/kslmf-eccv16.pdf",
        "labelsSHA256": digest(Path(args.labels).read_bytes()),
        "archiveSHA256": digest(Path(args.images).read_bytes()),
        "ratersPerImage": 5, "purpose": "", "humanHigh": 0.65, "humanLow": 0.35,
        "clearPairGap": 0.20, "topFraction": 0.20,
        "gates": {"coverage": 1.0, "spearman": 0.50, "clearPairAccuracy": 0.80,
                  "topPrecision": 0.60, "highRecallAt4Stars": 0.70,
                  "lowPromotionRateMax": 0.10, "highDeletionCountMax": 0},
        "items": rows,
    }
    SPEC.parent.mkdir(parents=True, exist_ok=True)
    write(SPEC, spec)
    print(f"Frozen {len(rows)} human-scored photographs: {SPEC}")


def freeze_holdout(args):
    """Select without consulting ratings or predictions; never overwrite a sealed set."""
    from scipy.io import loadmat
    target = Path(args.spec)
    if target.exists():
        raise ValueError("Holdout already exists; cannot replace samples after evaluation")
    exclusions = [read(path) for path in args.exclude]
    development = exclusions[0]
    if digest(Path(args.labels).read_bytes()) != development["labelsSHA256"] or digest(Path(args.images).read_bytes()) != development["archiveSHA256"]:
        raise ValueError("Holdout must use the same verified upstream dataset")
    if any(s["archiveSHA256"] != development["archiveSHA256"] or s["labelsSHA256"] != development["labelsSHA256"] for s in exclusions):
        raise ValueError("All excluded sets must use the same upstream data")
    excluded_ids = {r["id"] for s in exclusions for r in s["items"]}
    excluded_hashes = {r["sha256"] for s in exclusions for r in s["items"]}
    mat = loadmat(args.labels)
    labels = {str(n[0]): round(float(s), 6) for n,s in zip(mat["testNameList"][0], mat["testScore"][0])}
    seed = args.seed
    ids = sorted(set(labels) - excluded_ids, key=lambda name: digest((seed + name).encode()))
    rows = []
    with zipfile.ZipFile(args.images) as archive:
        for name in ids:
            sha = digest(archive.read("AADB_newtest_originalSize/" + name))
            if sha in excluded_hashes:
                continue
            rows.append({"id": name, "humanMean": labels[name], "sha256": sha})
            excluded_hashes.add(sha)
            if len(rows) == 120:
                break
    if len(rows) != 120:
        raise ValueError("Not enough independent files")
    spec = {**development, "version": args.version, "seed": seed,
            "sampling": "First 120 remaining test IDs by SHA256(seed + ID), excluding development IDs and identical file hashes; no label filtering",
            "excludedBenchmarkSHA256": [digest(Path(path).read_bytes()) for path in args.exclude],
            "evaluationRole": "holdout", "items": rows}
    target.parent.mkdir(parents=True, exist_ok=True)
    write(target, spec)
    print(f"Sealed {len(rows)} holdout files; no ID or file-hash overlap with development. Labels not displayed.")


def code_digest():
    # Include dirty sources: a Git commit alone cannot identify this implementation.
    paths = sorted((REPO / "Sources/MediaMemoryCore").rglob("*.swift"))
    learned = REPO / "Sources/MediaMemoryCore/Resources/culling-aesthetics-v1.json"
    if learned.exists():
        paths.append(learned)
    paths += [REPO / "Tests/MediaMemoryCoreTests/CullingBenchmarkTests.swift"]
    return digest(b"".join(str(p.relative_to(REPO)).encode() + b"\0" + p.read_bytes() for p in paths))


def prepare(args):
    spec_path = Path(args.spec)
    spec = read(spec_path)
    archive_path = Path(args.images)
    if digest(archive_path.read_bytes()) != spec["archiveSHA256"]:
        raise ValueError("Archive checksum differs from the frozen source")
    run = Path(args.run).resolve()
    run.mkdir(parents=True, exist_ok=False)
    (run / "images").mkdir()
    inputs = []
    with zipfile.ZipFile(archive_path) as archive:
        for item in spec["items"]:
            name = item["id"]
            if Path(name).name != name:
                raise ValueError("Invalid image ID")
            data = archive.read("AADB_newtest_originalSize/" + name)
            if digest(data) != item["sha256"]:
                raise ValueError(f"Image checksum differs: {name}")
            path = run / "images" / name
            path.write_bytes(data)
            inputs.append({"id": name, "path": str(path), "sha256": item["sha256"]})
    # No labels, human ranking or thresholds in the inference manifest.
    write(run / "inputs.json", {"benchmarkSHA256": digest(spec_path.read_bytes()),
          "codeSHA256": code_digest(), "purpose": spec["purpose"], "items": inputs})
    print(f"MEDIA_MEMORY_CULLING_BENCHMARK='{run}' swift test --filter CullingBenchmarkTests/testExplicitBenchmark")


def ranks(values):
    order = sorted(range(len(values)), key=values.__getitem__)
    result = [0.] * len(values)
    start = 0
    while start < len(order):
        end = start + 1
        while end < len(order) and values[order[end]] == values[order[start]]:
            end += 1
        for i in order[start:end]:
            result[i] = (start + end - 1) / 2
        start = end
    return result


def correlation(a, b):
    if len(a) < 2:
        return None
    ma, mb = statistics.mean(a), statistics.mean(b)
    den = math.sqrt(sum((x - ma)**2 for x in a) * sum((y - mb)**2 for y in b))
    return sum((x - ma) * (y - mb) for x, y in zip(a, b)) / den if den else None


def top_weights(values, k):
    """Fractional membership at the boundary, avoiding ID-based tie advantages."""
    cutoff = sorted(values, reverse=True)[k - 1]
    above = sum(v > cutoff for v in values)
    tied = sum(v == cutoff for v in values)
    return [1. if v > cutoff else (k - above) / tied if v == cutoff else 0. for v in values]


def ratio(a, b):
    return a / b if b else None


def metrics(rows, spec):
    n = len(rows)
    if not n:
        return {"count": 0}
    human = [r["humanMean"] for r in rows]
    scores = [r["score"] for r in rows]
    pairs = wins = ties = 0
    for i in range(n):
        for j in range(i):
            delta = human[i] - human[j]
            if abs(delta) + 1e-9 < spec["clearPairGap"]:
                continue
            pairs += 1
            product = delta * (scores[i] - scores[j])
            wins += product > 0
            ties += product == 0
    k = max(1, math.ceil(n * spec["topFraction"]))
    hw, mw = top_weights(human, k), top_weights(scores, k)
    high = [r for r in rows if r["humanMean"] >= spec["humanHigh"]]
    low = [r for r in rows if r["humanMean"] <= spec["humanLow"]]
    selected = [r for r in rows if r["grade"] >= 4]
    return {"count": n, "spearman": correlation(ranks(human), ranks(scores)),
            "clearPairCount": pairs, "clearPairTies": ties,
            "clearPairAccuracy": ratio(wins + 0.5 * ties, pairs),
            "topK": k, "topPrecision": sum(a*b for a,b in zip(hw,mw)) / k,
            "highCount": len(high), "lowCount": len(low), "selectedCount": len(selected),
            "highRecallAt4Stars": ratio(sum(r["grade"] >= 4 for r in high), len(high)),
            "selectionPrecision": ratio(sum(r["humanMean"] >= spec["humanHigh"] for r in selected), len(selected)),
            "lowPromotionRate": ratio(sum(r["grade"] >= 4 for r in low), len(low)),
            "highDeletionCount": sum(r["grade"] == -1 for r in high),
            "gradeCounts": {str(g): sum(r["grade"] == g for r in rows) for g in [-1, 1, 2, 3, 4, 5]}}


def bootstrap_spearman(rows):
    # Resample photographs, not the correlated all-pairs observations.
    rng = random.Random(20261027)
    values = []
    for _ in range(1000):
        sample = rng.choices(rows, k=len(rows))
        value = correlation(ranks([r["humanMean"] for r in sample]), ranks([r["score"] for r in sample]))
        if value is not None:
            values.append(value)
    values.sort()
    return [values[int(len(values)*.025)], values[min(len(values)-1, int(len(values)*.975))]] if values else None



def score_maximum(report):
    version = report.get("scoringVersion")
    if version is None:
        return 100
    if version in ["equal-mean-5-v1", "equal-mean-photo-four-v1", "equal-mean-photo-tle-v1"]:
        return 5
    raise ValueError("Unknown scoring version")


def validate_score(report, grade):
    score = report.get("score")
    maximum = score_maximum(report)
    if isinstance(score, bool) or not isinstance(score, (int, float)) or not math.isfinite(score) or not 0 <= score <= maximum:
        raise ValueError("Invalid prediction score")
    if isinstance(grade, bool) or not isinstance(grade, int) or grade not in [-1, 1, 2, 3, 4, 5]:
        raise ValueError("Invalid prediction grade")
    if maximum == 100:
        if score != int(score):
            raise ValueError("Historical scores must be integers")
        return
    dimensions = report.get("dimensionScores")
    expected_count = {"equal-mean-photo-four-v1": 4, "equal-mean-photo-tle-v1": 3}.get(report.get("scoringVersion"), 5)
    if not isinstance(dimensions, list) or len(dimensions) != expected_count:
        raise ValueError("Mean requires the dimensions declared by its scoring version")
    for value in dimensions:
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or not 0 <= value <= 5 or value * 2 != round(value * 2):
            raise ValueError("Invalid mean dimension")
    values = list(dimensions)
    overall = report.get("overallScore")
    if overall is not None:
        if isinstance(overall, bool) or not isinstance(overall, (int, float)) or not math.isfinite(overall) or not 0 <= overall <= 5 or abs(overall * 10 - round(overall * 10)) > 1e-9:
            raise ValueError("Invalid overall subscore")
        values.append(overall)
    units = sum(round(value * 10) for value in values)
    expected = math.floor(units * 10 / len(values) + .5) / 100
    if abs(score - expected) > 1e-9:
        raise ValueError("Total differs from the visible arithmetic mean")
    if grade != -1 and grade != max(1, math.floor(score + .5)):
        raise ValueError("Stars differ from the displayed mean")


def describe_score(report):
    if score_maximum(report) == 5:
        values = list(report["dimensionScores"])
        if report.get("overallScore") is not None:
            values.append(report["overallScore"])
        return "（" + " + ".join(f"{v:g}" for v in values) + f"）÷ {len(values)} = {report['score']:.2f} / 5"
    calibration = report.get("photoCalibration")
    dimensions = report.get("dimensionScores")
    if not dimensions:
        return f"旧版总分 {report['score']} / 100"
    base = math.floor(sum(v*w for v,w in zip(dimensions, [20,25,20,20,15])) / 5 + .5)
    if calibration:
        appearance = max(0, min(100, 20 + 80 * calibration["visionScore"]))
        return f"旧规则：五维基础 {base} × 50% + 观感 {appearance:.2f} × 50%，向下取整 = {report['score']} / 100"
    return f"旧规则：加权基础分 {base} / 100"

def evaluate(spec, predictions):
    expected = {r["id"]: r for r in spec["items"]}
    ids = [r["id"] for r in predictions["rows"]]
    if len(ids) != len(set(ids)) or set(ids) != set(expected):
        raise ValueError("Predictions must contain every frozen ID exactly once (including failures)")
    stages, examples = {}, []
    for stage in ["overview", "final"]:
        rows = []
        scales = set()
        for row in predictions["rows"]:
            suggestion = row.get(stage)
            if not suggestion or (stage == "final" and row.get("failure")):
                continue
            report = suggestion.get("analysis") or {}
            if stage == "final" and any(i["code"] == "detail_review_pending" for i in report.get("issues", [])):
                continue
            score, grade = report.get("score"), suggestion.get("grade")
            validate_score(report, grade)
            maximum = score_maximum(report)
            scales.add(maximum)
            if len(scales) > 1:
                raise ValueError("Do not mix score scales within one ranking")
            rows.append({**expected[row["id"]], "score": score, "scoreMaximum": maximum, "grade": grade, "reason": suggestion["reason"]})
        result = metrics(rows, spec)
        result["coverage"] = len(rows) / len(expected)
        result["spearman95CI"] = bootstrap_spearman(rows) if rows else None
        stages[stage] = result
        if stage == "final":
            examples = rows
    m, g = stages["final"], spec["gates"]
    checks = {key: m.get(key) is not None and m[key] >= g[key]
              for key in ["coverage", "spearman", "clearPairAccuracy", "topPrecision", "highRecallAt4Stars"]}
    checks["lowPromotionRate"] = m.get("lowPromotionRate") is not None and m["lowPromotionRate"] <= g["lowPromotionRateMax"]
    checks["highDeletionCount"] = m.get("highDeletionCount") is not None and m["highDeletionCount"] <= g["highDeletionCountMax"]
    checks["finished"] = predictions.get("finishedAt") is not None
    n = len(expected)
    k = max(1, math.ceil(n * spec["topFraction"]))
    human_weights = top_weights([r["humanMean"] for r in expected.values()], k)
    return {"stages": stages, "checks": checks, "passed": all(checks.values()),
            "chanceReference": {"clearPairAccuracy": .5, "topPrecision": math.ceil(n * spec["topFraction"]) / n},
            "humanRankingTopOverlapReference": sum(w*w for w in human_weights) / k,
            "constant3StarReference": metrics([{**r, "score": 60, "grade": 3} for r in expected.values()], spec)}, examples


def score(args):
    run = Path(args.run).resolve()
    spec_path = Path(args.spec)
    spec, predictions, inputs = read(spec_path), read(run / "predictions.json"), read(run / "inputs.json")
    if predictions["benchmarkSHA256"] != digest(spec_path.read_bytes()) or predictions["codeSHA256"] != inputs["codeSHA256"]:
        raise ValueError("Benchmark or code provenance mismatch")
    if predictions["benchmarkSHA256"] != inputs["benchmarkSHA256"]:
        raise ValueError("Input provenance mismatch")
    if [r["id"] for r in inputs["items"]] != [r["id"] for r in spec["items"]] or inputs["purpose"] != spec["purpose"]:
        raise ValueError("Inference order, membership or purpose differs from the frozen benchmark")
    expected = {r["id"]: r for r in spec["items"]}
    for item in inputs["items"]:
        if item["sha256"] != expected[item["id"]]["sha256"] or digest(Path(item["path"]).read_bytes()) != item["sha256"]:
            raise ValueError("Source image changed after inference")
    result, rows = evaluate(spec, predictions)
    result.update({"benchmark": spec["version"], "model": predictions["modelID"],
                   "engine": predictions["engineVersion"], "benchmarkSHA256": predictions["benchmarkSHA256"],
                   "codeSHA256": predictions["codeSHA256"], "overviewSeconds": predictions["overviewSeconds"],
                   "detailSeconds": sum(r.get("detailSeconds") or 0 for r in predictions["rows"]),
                   "detailCount": sum(r.get("detailSeconds") is not None for r in predictions["rows"])})
    result["evaluationMode"] = predictions.get("evaluationMode", "full-production-inference")
    calibrations = [((r.get("final") or {}).get("analysis") or {}).get("photoCalibration") for r in predictions["rows"]]
    result["photoCalibrationVersions"] = sorted({c["version"] for c in calibrations
                                                if isinstance(c, dict) and isinstance(c.get("version"), str)})
    if result["evaluationMode"] == "development-v3-response-replay":
        for key in ["cachedPredictionsSHA256", "cachedCodeSHA256", "replayHarnessSHA256", "cachedOverviewCount", "cachedDetailCount", "freshDetailCount"]:
            result[key] = predictions[key]
    result["evaluatorSHA256"] = digest(Path(__file__).read_bytes())
    detailed = [r for r in predictions["rows"] if r.get("detailSeconds") is not None and not r.get("failure") and r.get("final")]
    result["detailTransitions"] = {
        "upgraded": sum(r["final"]["grade"] > r["overview"]["grade"] for r in detailed),
        "downgraded": sum(r["final"]["grade"] < r["overview"]["grade"] for r in detailed),
        "meanScoreDelta": statistics.mean(r["final"]["analysis"]["score"] - r["overview"]["analysis"]["score"] for r in detailed) if detailed else None,
    }
    write(run / "metrics.json", result)
    make_html(run, result, rows, spec)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    if args.check and not result["passed"]:
        return 1
    return 0


def make_html(run, result, rows, spec):
    esc = html.escape
    mode_note = (f"开发回放：复用{result['cachedOverviewCount']}张初评和{result['cachedDetailCount']}张细节的既有模型输出，重新计算观感并补跑{result['freshDetailCount']}张真实模型细节。不是整批重新推理，耗时不能与完整模型运行比较。"
                 if result.get("evaluationMode") == "development-v3-response-replay" else "完整生产流程推理：本轮初评及必要细节均实际调用模型。")
    metric_names = {"coverage": "完成比例", "spearman": "与人工排序相关度", "clearPairAccuracy": "明显好坏排序正确率",
                    "topPrecision": "前20%重合率", "highRecallAt4Stars": "人工好片进入4–5星比例",
                    "selectionPrecision": "4–5星中人工好片比例", "lowPromotionRate": "人工低分被评4–5星比例"}
    table = "".join(f"<tr><td>{label}</td>" + "".join(f"<td>{fmt(result['stages'][s].get(key), percent=key != 'spearman')}</td>" for s in ['overview','final']) + "</tr>" for key,label in metric_names.items())
    failed = [metric_names.get(k, {"highDeletionCount": "人工高分被判删除候选", "finished": "完整运行"}.get(k, k))
              for k,v in result['checks'].items() if not v]
    ci = result['stages']['final'].get('spearman95CI')
    ci_text = f"{ci[0]:.3f}–{ci[1]:.3f}" if ci else "不可计算"
    def cards(subset):
        return "".join(f'<article><img loading="lazy" src="images/{esc(r["id"])}"><p>人工 {r["humanMean"]:.2f} · 自动 {r["score"]}/{r["scoreMaximum"]} 分 · {r["grade"]}星</p><p>{esc(r["reason"])}</p><small>{esc(r["id"])}</small></article>' for r in subset)
    missed = sorted([r for r in rows if r['humanMean'] >= spec['humanHigh'] and r['grade'] < 4], key=lambda r:r['score'])
    promoted = sorted([r for r in rows if r['humanMean'] <= spec['humanLow'] and r['grade'] >= 4], key=lambda r:-r['score'])
    selected = sorted(rows, key=lambda r:(-r['score'], r['id']))
    doc = f'''<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>自动选片人工基准评测</title>
<style>body{{font:16px/1.6 system-ui;margin:32px auto;max-width:1250px;padding:0 20px;color:#20252c;background:#f5f6f8}}table{{border-collapse:collapse;background:white}}td,th{{padding:10px 20px;border-bottom:1px solid #ddd;text-align:left}}.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:16px}}article{{background:white;padding:16px;border-radius:8px;overflow-wrap:anywhere}}img{{width:100%;height:240px;object-fit:contain;background:#e8e8e8}}small{{color:#68707b}}h2{{margin-top:36px}}</style>
<h1>自动选片：{'达到本轮预设门槛' if result['passed'] else '未达到本轮预设门槛'}</h1>
<p><strong>{esc(mode_note)}</strong></p>
<p>{len(spec['items'])}张固定抽样真实照片 · AADB人工评分（研究设计为每张5人） · {esc(result['model'])} · {esc(result['engine'])}</p>
<p>人工0–1分来自AADB，不直接等于应用星级。并列排名按分数并列处理；相差至少0.20才计明显好坏。门槛是本项目预先约定的目标，不是行业标准。集合：{esc(spec['version'])}；是否参与调优以对应运行记录为准。</p>
<table><tr><th>指标</th><th>整体初评</th><th>细节后最终结果</th></tr>{table}</table>
<p>本次流程耗时：初评阶段 {result['overviewSeconds']:.1f} 秒，{result['detailCount']} 张细节阶段 {result['detailSeconds']:.1f} 秒。原始结果保存在同目录 predictions.json，指标保存在 metrics.json。</p>
<p>随机选择参考：明显好坏排序50%，前20%重合约20%。全部给三星不能通过排序与好片召回门槛。</p>
<p>排序相关度95%区间：{ci_text}。未通过项：{esc('、'.join(failed) or '无')}。</p>
<h2>漏选：人工喜欢，自动未进4–5星（{len(missed)}张）</h2><div class="grid">{cards(missed)}</div>
<h2>高估：人工低分，自动给4–5星（{len(promoted)}张）</h2><div class="grid">{cards(promoted)}</div>
<h2>全部照片，按自动分数排序</h2><div class="grid">{cards(selected)}</div>
<p>仅验证公开照片的审美排序和推荐；不证明视频、RAW、连拍去重或个人纪念价值的准确率。无真实废片标签，不能把人工审美低分等同于可删除。</p></html>'''
    (run / "report.html").write_text(doc)


def fmt(value, percent=False):
    return "不可计算" if value is None else f"{value:.1%}" if percent else f"{value:.3f}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subs = parser.add_subparsers(dest="command", required=True)
    p = subs.add_parser("freeze"); p.add_argument("--labels", required=True); p.add_argument("--images", required=True)
    p = subs.add_parser("freeze-holdout"); p.add_argument("--labels", required=True); p.add_argument("--images", required=True)
    p.add_argument("--exclude", nargs="+", default=[str(SPEC)]); p.add_argument("--spec", required=True)
    p.add_argument("--version", default="aadb-holdout-v1")
    p.add_argument("--seed", default="media-memory-culling-aadb-holdout-v1-20261027")
    p = subs.add_parser("prepare"); p.add_argument("--images", required=True); p.add_argument("--run", required=True); p.add_argument("--spec", default=str(SPEC))
    p = subs.add_parser("score"); p.add_argument("--run", required=True); p.add_argument("--check", action="store_true"); p.add_argument("--spec", default=str(SPEC))
    args = parser.parse_args()
    try:
        return {"freeze": freeze, "freeze-holdout": freeze_holdout, "prepare": prepare, "score": score}[args.command](args) or 0
    except (ValueError, KeyError, OSError, zipfile.BadZipFile) as error:
        parser.error(str(error))


if __name__ == "__main__":
    sys.exit(main())

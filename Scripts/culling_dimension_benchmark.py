#!/usr/bin/env python3
"""Partial human attribute proxies, kept separate from overall aesthetics.

These are ranking diagnostics, never calibrated truth for the app's 0–5 scores.
No ground truth for technical quality or moment is manufactured from aesthetics.
"""
import argparse
import html
import math
from pathlib import Path
import random
import statistics
import zipfile

from culling_benchmark import correlation, describe_score, digest, evaluate, ranks, read, score_maximum, write


PROXIES = {
    "composition": {"index": 1, "attributes": ["BalacingElements", "Object"],
                    "limitation": "Partial proxy: balance and subject emphasis, not all composition."},
    "lightColor": {"index": 2, "attributes": ["ColorHarmony", "Light"],
                   "limitation": "Partial proxy: harmony and lighting, not an absolute 0–5 reference."},
    "expression": {"index": 4, "attributes": ["Content"],
                   "limitation": "Interesting content, not full expression, emotion or personal value."},
}


def prepare(args):
    if Path(args.output).exists():
        raise ValueError("Do not overwrite a frozen label mapping")
    attributes = ["BalacingElements", "ColorHarmony", "Content", "DoF", "Light", "MotionBlur",
                  "Object", "Repetition", "RuleOfThirds", "Symmetry", "VividColor", "score"]
    maps = {}
    with zipfile.ZipFile(args.archive) as archive:
        for attribute in attributes:
            # NewRegression is the author's 1,000-image test split matching AADBinfo.mat.
            name = "imgListFiles_label/imgListTestNewRegression_" + attribute + ".txt"
            rows = [line.rsplit(None, 1) for line in archive.read(name).decode().splitlines()]
            maps[attribute] = {name: float(value) for name, value in rows}
            if len(maps[attribute]) != len(rows) or len(rows) != 1000:
                raise ValueError("Unexpected or duplicate labels")
    names = set(maps["score"])
    if any(set(values) != names for values in maps.values()):
        raise ValueError("Attribute identity mismatch")
    selected = {}
    for path in args.specs:
        for row in read(path)["items"]:
            i = row["id"]
            if i in selected or i not in names or abs(maps["score"][i] - row["humanMean"]) > 1e-6:
                raise ValueError("Identity, split or overall-score mismatch")
            selected[i] = {attribute: maps[attribute][i] for attribute in attributes if attribute != "score"}
    result = {
        "version": "aadb-attribute-proxies-v1",
        "sourceURL": "https://drive.google.com/file/d/11gIHoOLVhgHxP7AFehTuqpDgzFRbe5E3/view",
        "sourceDescription": "Public shared copy in the author-linked dataset folder; all selected test IDs and overall scores verified against frozen official manifests. No authenticated author checksum was available.",
        "archiveSHA256": digest(Path(args.archive).read_bytes()),
        "sourceFilePrefix": "imgListFiles_label/imgListTestNewRegression_",
        "specSHA256": {str(path): digest(Path(path).read_bytes()) for path in args.specs},
        "dimensionProxies": PROXIES,
        "unvalidatedDimensions": {
            "technical": "DoF and MotionBlur rate aesthetic effects, not complete technical quality. Intentional blur can be positive.",
            "moment": "No annotations for timing, gestures, expressions or presentation state.",
        },
        "items": selected,
    }
    write(args.output, result)
    print(f"Froze {len(selected)} attribute rows; all corresponding overall scores match. T/M explicitly unvalidated.")


def ranking_metrics(human, predicted):
    if len(human) != len(predicted) or not all(math.isfinite(x) for x in human + predicted):
        raise ValueError("Invalid dimension scores")
    pairs = wins = ties = 0
    for i, value in enumerate(human):
        for j in range(i):
            delta = value - human[j]
            if abs(delta) + 1e-9 < 0.4:
                continue
            product = delta * (predicted[i] - predicted[j])
            pairs += 1
            wins += product > 0
            ties += product == 0
    return {"spearman": correlation(ranks(human), ranks(predicted)), "clearPairCount": pairs,
            "clearPairAccuracy": (wins + ties * 0.5) / pairs if pairs else None}


def evaluate_dimensions(spec, labels, predictions):
    overall, _ = evaluate(spec, predictions)
    if not overall["checks"]["finished"] or not overall["checks"]["coverage"]:
        raise ValueError("Incomplete runs cannot establish dimension quality")
    rows = {row["id"]: row for row in predictions["rows"]}
    ids = [row["id"] for row in spec["items"]]
    stages = {}
    for stage in ["overview", "final"]:
        scores = [rows[i][stage]["analysis"]["dimensionScores"] for i in ids]
        if any(len(values) != 5 or any(not math.isfinite(v) or v < 0 or v > 5 for v in values) for values in scores):
            raise ValueError("Missing or invalid five dimensions")
        metrics = {}
        for key, proxy in labels["dimensionProxies"].items():
            human = [statistics.mean(labels["items"][i][a] for a in proxy["attributes"]) for i in ids]
            predicted = [values[proxy["index"]] for values in scores]
            metrics[key] = {**ranking_metrics(human, predicted), "limitation": proxy["limitation"],
                            "components": {a: ranking_metrics([labels["items"][i][a] for i in ids], predicted)
                                           for a in proxy["attributes"]}}
        correlations = [m["spearman"] for m in metrics.values()]
        evidence_count = sum(len(rows[i][stage]["analysis"].get("dimensionReasons") or []) == 5 for i in ids)
        stages[stage] = {"proxies": metrics,
                         "macroSpearman": statistics.mean(correlations) if all(v is not None for v in correlations) else None,
                         "dimensionEvidenceCount": evidence_count, "count": len(ids),
                         "allFiveEqualCount": sum(len(set(values)) == 1 for values in scores)}
    return {"benchmark": spec["version"], "engine": predictions["engineVersion"],
            "codeSHA256": predictions["codeSHA256"], "model": predictions["modelID"],
            "stages": stages, "unvalidatedDimensions": labels["unvalidatedDimensions"],
            "overallFinal": overall["stages"]["final"], "overallChecks": overall["checks"],
            "warning": "Partial human attribute ranking proxies, not absolute accuracy of the five app dimensions. Model-written reasons are not human evidence."}


def compare_dimensions(spec, labels, before, after, repetitions=1000):
    if before["modelID"] != after["modelID"] or before["benchmarkSHA256"] != after["benchmarkSHA256"]:
        raise ValueError("Comparison requires the same images and model")
    old = evaluate_dimensions(spec, labels, before)
    new = evaluate_dimensions(spec, labels, after)
    ids = [row["id"] for row in spec["items"]]
    old_rows, new_rows = ({r["id"]: r["final"]["analysis"]["dimensionScores"] for r in p["rows"]}
                          for p in [before, after])
    deltas = {key: [] for key in PROXIES}
    deltas["macroSpearman"] = []
    rng = random.Random(20261028)
    for _ in range(repetitions):
        chosen = rng.choices(ids, k=len(ids))
        sample_deltas = []
        for key, proxy in labels["dimensionProxies"].items():
            h = [statistics.mean(labels["items"][i][a] for a in proxy["attributes"]) for i in chosen]
            a, b = [correlation(ranks(h), ranks([rows[i][proxy["index"]] for i in chosen]))
                    for rows in [old_rows, new_rows]]
            if a is not None and b is not None:
                deltas[key].append(b - a)
                sample_deltas.append(b - a)
        if len(sample_deltas) == len(PROXIES):
            deltas["macroSpearman"].append(statistics.mean(sample_deltas))
    def interval(values):
        values = sorted(values)
        return [values[int(len(values) * .025)], values[min(len(values) - 1, int(len(values) * .975))]] if values else None
    return {"before": old, "after": new, "pairedDelta95CI": {key: interval(values) for key, values in deltas.items()},
            "bootstrap": f"{repetitions} paired image-level samples; seed 20261028. Individual photo pairs are not independent."}


def write_report(root, spec, labels, before, after, comparison):
    esc = html.escape
    names = {"composition": "构图：平衡与主体突出", "lightColor": "光色：和谐与用光", "expression": "表现力：内容吸引力"}
    def number(value):
        return "不可计算" if value is None else f"{value:.3f}"
    table = ""
    for key, name in names.items():
        old = comparison["before"]["stages"]["final"]["proxies"][key]["spearman"]
        new = comparison["after"]["stages"]["final"]["proxies"][key]["spearman"]
        ci = comparison["pairedDelta95CI"][key]
        interval = "不可计算" if ci is None else f"{ci[0]:+.3f}～{ci[1]:+.3f}"
        table += f"<tr><td>{name}</td><td>{number(old)}</td><td>{number(new)}</td><td>{interval}</td></tr>"
    old_rows, new_rows = ({r["id"]: r for r in p["rows"]} for p in [before, after])
    cards = []
    for item in spec["items"]:
        i = item["id"]
        a, b = (r[i]["final"]["analysis"] for r in [old_rows, new_rows])
        dimensions = "".join(f"<tr><td>{name}</td><td>{a['dimensionScores'][index]:g}</td><td>{b['dimensionScores'][index]:g}</td></tr>"
                             for index, name in enumerate(["技术", "构图", "光色", "时机", "表现力"]))
        reasons = b.get("dimensionReasons") or []
        reason_text = "".join(f"<li>{name}：{esc(reason)}</li>" for name, reason in zip(["技术", "构图", "光色", "时机", "表现力"], reasons))
        if not reason_text:
            reason_text = "<li>本次没有逐项依据</li>"
        composition = esc(describe_score(b))
        human = " · ".join(f"{names[k]} {statistics.mean(labels['items'][i][attr] for attr in proxy['attributes']):+.2f}"
                           for k, proxy in labels["dimensionProxies"].items())
        cards.append(f'''<article><img loading="lazy" src="images/{esc(i)}"><p>人工整体均分 {item['humanMean']:.2f} · 自动总分 {a['score']}/{score_maximum(a)} → {b['score']}/{score_maximum(b)}</p>
<p>{composition}</p><table><tr><th>子维度（满分5）</th><th>旧</th><th>新</th></tr>{dimensions}</table>
<p class="muted">人工属性代理（−1～1，与子分量纲不同）：{human}</p><details><summary>新版逐项模型依据</summary><ul>{reason_text}</ul></details><small>{esc(i)}</small></article>''')
    text = f'''<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>五维评分验证与分数组成</title>
<style>body{{font:16px/1.6 system-ui;max-width:1260px;margin:32px auto;padding:0 20px;background:#f5f6f8;color:#20252c}}table{{border-collapse:collapse;background:white;width:100%}}td,th{{padding:8px;border-bottom:1px solid #ddd;text-align:left}}.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(340px,1fr));gap:18px}}article{{background:white;padding:16px;border-radius:8px;overflow-wrap:anywhere}}img{{width:100%;height:240px;object-fit:contain;background:#eee}}small,.muted{{color:#68707b}}li{{margin-bottom:6px}}</style>
<h1>五维评分验证与分数组成</h1><p>{esc(spec['version'])} · {len(spec['items'])}张 · {esc(after['modelID'])}</p>
<p>评分规则以各报告版本为准：新版总分为同量程子分的等权平均，历史报告保留当时规则；下方逐张列出计算式。单项依据来自模型，用于解释，不能当成人工真值。</p>
<p>下表是与人工属性代理的排序相关度，越高越一致；不是准确率或逐项标准答案。技术质量、拍摄时机没有完整对应标签，本轮不声称验证了其准确率。样本是否参与调优见实验记录。</p>
<table><tr><th>人工代理覆盖范围</th><th>旧版相关度</th><th>新版相关度</th><th>差异95%区间</th></tr>{table}</table>
<p>三个代理平均相关度：{number(comparison['before']['stages']['final']['macroSpearman'])} → {number(comparison['after']['stages']['final']['macroSpearman'])}。<a href="comparison.html">整体选片结果对比</a> · <a href="report.html">全部总分指标</a></p>
<h2>全部样本，按冻结清单顺序</h2><div class="grid">{''.join(cards)}</div></html>'''
    (root / "dimensions.html").write_text(text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    prepare_parser = commands.add_parser("prepare")
    prepare_parser.add_argument("--archive", required=True)
    prepare_parser.add_argument("--specs", nargs="+", required=True)
    prepare_parser.add_argument("--output", required=True)
    score_parser = commands.add_parser("score")
    for arg in ["spec", "labels", "predictions", "output"]:
        score_parser.add_argument("--" + arg, required=True)
    score_parser.add_argument("--before")
    args = parser.parse_args()
    if args.command == "prepare":
        return prepare(args)
    spec, labels, predictions = read(args.spec), read(args.labels), read(args.predictions)
    if predictions["benchmarkSHA256"] != digest(Path(args.spec).read_bytes()):
        raise ValueError("Frozen spec differs from predictions")
    result = (compare_dimensions(spec, labels, read(args.before), predictions) if args.before
              else evaluate_dimensions(spec, labels, predictions))
    result["labelSHA256"] = digest(Path(args.labels).read_bytes())
    result["evaluatorSHA256"] = digest(Path(__file__).read_bytes())
    write(args.output, result)
    if args.before:
        write_report(Path(args.predictions).resolve().parent, spec, labels, read(args.before), predictions, result)
    final = result.get("after", result)["stages"]["final"]
    print({"macroSpearman": final["macroSpearman"], "proxies": {k: v["spearman"] for k, v in final["proxies"].items()},
           "evidenceCount": final["dimensionEvidenceCount"], "count": final["count"]})


if __name__ == "__main__":
    main()

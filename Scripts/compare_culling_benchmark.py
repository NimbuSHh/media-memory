#!/usr/bin/env python3
"""Compare two completed runs on exactly the same frozen images and model."""
import argparse
import html
import math
from pathlib import Path
import random

from culling_benchmark import describe_score, digest, evaluate, metrics, read, score_maximum, write


def interval(values):
    values = sorted(v for v in values if v is not None)
    return [values[int(len(values)*.025)], values[min(len(values)-1, int(len(values)*.975))]] if values else None


def compare(spec, before, after, repetitions=1000):
    if before["benchmarkSHA256"] != after["benchmarkSHA256"] or before["modelID"] != after["modelID"]:
        raise ValueError("Paired comparison requires the same frozen benchmark and model")
    old, old_rows = evaluate(spec, before)
    new, new_rows = evaluate(spec, after)
    if not all(result["checks"]["coverage"] and result["checks"]["finished"] for result in [old, new]):
        raise ValueError("Incomplete runs must not be presented as a paired quality comparison")
    old_map, new_map = ({r["id"]: r for r in rows} for rows in [old_rows, new_rows])
    ids = [r["id"] for r in spec["items"]]
    keys = ["spearman", "highRecallAt4Stars", "selectionPrecision", "lowPromotionRate", "topPrecision"]
    distributions = {key: [] for key in keys}
    rng = random.Random(20261027)
    for _ in range(repetitions):
        chosen = rng.choices(ids, k=len(ids))
        a, b = (metrics([mapping[i] for i in chosen], spec) for mapping in [old_map, new_map])
        for key in keys:
            distributions[key].append(b[key] - a[key] if a[key] is not None and b[key] is not None else None)
    transitions = {"highRecovered": [], "highLost": [], "lowNewlyPromoted": [], "lowNoLongerPromoted": [],
                   "middleNewlySelected": [], "middleNoLongerSelected": []}
    for i in ids:
        a, b = old_map[i], new_map[i]
        was, now = a["grade"] >= 4, b["grade"] >= 4
        if a["humanMean"] >= spec["humanHigh"]:
            if now and not was: transitions["highRecovered"].append(i)
            if was and not now: transitions["highLost"].append(i)
        if a["humanMean"] <= spec["humanLow"]:
            if now and not was: transitions["lowNewlyPromoted"].append(i)
            if was and not now: transitions["lowNoLongerPromoted"].append(i)
        if spec["humanLow"] < a["humanMean"] < spec["humanHigh"]:
            if now and not was: transitions["middleNewlySelected"].append(i)
            if was and not now: transitions["middleNoLongerSelected"].append(i)
    result = {
        "benchmark": spec["version"], "model": before["modelID"], "sampleCount": len(ids),
        "beforeEngine": before["engineVersion"], "afterEngine": after["engineVersion"],
        "beforeCodeSHA256": before["codeSHA256"], "afterCodeSHA256": after["codeSHA256"],
        "benchmarkSHA256": before["benchmarkSHA256"], "before": old["stages"]["final"],
        "beforeEvaluationMode": before.get("evaluationMode", "full-production-inference"),
        "afterEvaluationMode": after.get("evaluationMode", "full-production-inference"),
        "after": new["stages"]["final"], "afterChecks": new["checks"], "afterPassed": new["passed"],
        "pairedDelta95CI": {key: interval(values) for key, values in distributions.items()},
        "transitions": transitions,
        "bootstrap": "1000 paired image-level samples, seed 20261027; not independent photo-pair trials",
    }
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for key in ["spec", "before", "after", "output"]:
        p.add_argument("--" + key, required=True)
    args = p.parse_args()
    spec, before, after = read(args.spec), read(args.before), read(args.after)
    if before["benchmarkSHA256"] != digest(Path(args.spec).read_bytes()):
        p.error("Frozen spec checksum differs from predictions")
    result = compare(spec, before, after)
    result["comparisonSHA256"] = digest(Path(__file__).read_bytes())
    write(args.output, result)
    write_report(Path(args.after).resolve().parent, spec, before, after, result)
    print(f"Saved paired comparison: {args.output}")
    for key in ["spearman", "clearPairAccuracy", "topPrecision", "highRecallAt4Stars", "selectionPrecision", "lowPromotionRate"]:
        print(f"{key}: {result['before'].get(key)} -> {result['after'].get(key)}; paired 95% delta CI {result['pairedDelta95CI'].get(key)}")


def write_report(root, spec, before, after, result):
    esc = html.escape
    mode_note = ("新版为开发回放：复用不变的模型输出，重算观感并补跑新增细节；不是新的独立验证或整批重新推理。"
                 if result["afterEvaluationMode"] == "development-v3-response-replay" else "新版为完整生产流程推理。")
    labels = {r["id"]: r["humanMean"] for r in spec["items"]}
    old, new = ({r["id"]: r["final"] for r in p["rows"]} for p in [before, after])
    names = {"highRecallAt4Stars": "好片进入4–5星", "selectionPrecision": "4–5星中人工好片比例",
             "lowPromotionRate": "低分被推成4–5星", "topPrecision": "前20%榜单重合率",
             "clearPairAccuracy": "明显好坏排序正确率", "spearman": "与人工排序相关度"}
    def fmt(v, key):
        return "不可计算" if v is None else f"{v:.3f}" if key == "spearman" else f"{v:.1%}"
    table = "".join(f"<tr><td>{label}</td><td>{fmt(result['before'][k], k)}</td><td>{fmt(result['after'][k], k)}</td></tr>" for k,label in names.items())
    def cards(ids):
        out = []
        for i in ids:
            a, b = old[i], new[i]
            detail = f"<p>新版评分依据：{esc(describe_score(b['analysis']))}</p>"
            out.append(f'''<article><img loading="lazy" src="images/{esc(i)}"><p>人工 {labels[i]:.3f} · 旧版 {a['grade']}星/{a['analysis']['score']}/{score_maximum(a['analysis'])}分 → 新版 {b['grade']}星/{b['analysis']['score']}/{score_maximum(b['analysis'])}分</p>{detail}<p>旧：{esc(a['reason'])}</p><p>新：{esc(b['reason'])}</p><small>{esc(i)}</small></article>''')
        return "".join(out) or "<p>无。</p>"
    sections = [("救回的好片", result['transitions']['highRecovered']),
                ("新版漏掉、旧版选中的好片", result['transitions']['highLost']),
                ("不再优选的人工中间分照片", result['transitions'].get('middleNoLongerSelected', [])),
                ("新增优选的人工中间分照片", result['transitions'].get('middleNewlySelected', [])),
                ("新增的低分误推荐", result['transitions']['lowNewlyPromoted']),
                ("不再误推荐的人工低分照片", result['transitions']['lowNoLongerPromoted']),
                ("仍未选中的人工好片", [i for i in labels if labels[i] >= spec['humanHigh'] and new[i]['grade'] < 4])]
    blocks = "".join(f'<h2>{title}（{len(ids)}张）</h2><div class="grid">{cards(ids)}</div>' for title,ids in sections)
    text = f'''<!doctype html><html lang="zh-CN"><meta charset="utf-8"><title>自动选片优化前后对比</title>
<style>body{{font:16px/1.6 system-ui;max-width:1280px;margin:32px auto;padding:0 20px;background:#f5f6f8;color:#20252c}}table{{border-collapse:collapse;background:white}}td,th{{padding:10px 20px;border-bottom:1px solid #ddd;text-align:left}}.grid{{display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:16px}}article{{background:white;padding:16px;border-radius:8px;overflow-wrap:anywhere}}img{{width:100%;height:230px;object-fit:contain;background:#eee}}small{{color:#68707b}}h2{{margin-top:36px}}</style>
<h1>自动选片优化前后对比</h1><p>{esc(spec['version'])} · {result['sampleCount']}张 · {esc(result['model'])}</p>
<p>{esc(result['beforeEngine'])} → {esc(result['afterEngine'])}。同一批照片、同一描述模型的两阶段最终结果；评分方法与样本用途见实验记录。</p><p><strong>{esc(mode_note)}</strong></p>
<table><tr><th>指标</th><th>旧版</th><th>新版</th></tr>{table}</table>
<p>本页同时展示救回、退步和仍失败的例子；人工均分不是逐图绝对真理。新旧运行是否用于调优见对应运行记录。<a href="report.html">查看新版完整报告</a></p>{blocks}</html>'''
    (root / "comparison.html").write_text(text)


if __name__ == "__main__":
    main()

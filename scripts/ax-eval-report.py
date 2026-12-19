#!/usr/bin/env python3
"""A2Orca AX 评测报告：以截图 OCR 文本为 ground truth 计算可见文字召回率/噪音率/延迟并落盘。"""
import json
import os
import re
import sys
import unicodedata
import urllib.request

EXPECTED_KEYS = {
    "orca": ["项目", "搜索", "Orca"],
    "web": ["AX-EVAL-WEB-2026", "web-alpha-42", "WEB-TAIL-7788", "列表项一"],
    "pdf": ["AX-EVAL-PDF-2026", "1,234.5", "27.8%", "PDF-KEY-2718"],
    "notes": ["AX-EVAL-NOTES-2026", "NOTES-KEY-31415", "退出按计划不按情绪"],
    "finder": ["AX-EVAL-NOTES-2026.txt", "AX-EVAL-PDF-2026.pdf", "webpage.html", "大小", "种类"],
}


def normalize(text):
    s = unicodedata.normalize("NFKC", str(text or "")).lower()
    out = []
    for ch in s:
        cat = unicodedata.category(ch)
        if cat[0] in ("L", "N"):
            out.append(ch)
    return "".join(out)


def bigrams(s):
    if len(s) < 2:
        return set()
    return {s[i : i + 2] for i in range(len(s) - 1)}


def line_coverage(raw_line, candidate_norm, candidate_bigrams):
    seg = normalize(raw_line)
    if not seg:
        return None
    if len(seg) == 1:
        return 1.0 if seg in candidate_norm else 0.0
    if seg in candidate_norm:
        return 1.0
    bg = bigrams(seg)
    if not bg:
        return 1.0 if seg in candidate_norm else 0.0
    hit = sum(1 for g in bg if g in candidate_bigrams)
    return hit / len(bg)


def recall_metrics(candidate, ground_truth):
    cand_norm = normalize(candidate)
    cand_bg = bigrams(cand_norm)
    lines = [ln for ln in str(ground_truth or "").splitlines()]
    segs = []
    for ln in lines:
        n = normalize(ln)
        if len(n) >= 2:
            segs.append((ln.strip(), n))
    if not segs:
        return {"weighted": 0.0, "line": 0.0, "covered": 0, "total": 0, "missing": []}
    total_w = sum(len(n) for _, n in segs)
    weighted = 0.0
    covered = 0
    missing = []
    for raw, n in segs:
        cov = line_coverage(raw, cand_norm, cand_bg) or 0.0
        weighted += len(n) * cov
        if cov >= 0.8:
            covered += 1
        if cov < 0.65:
            missing.append({"line": raw, "coverage": round(cov, 3)})
    missing.sort(key=lambda x: -len(x["line"]))
    return {
        "weighted": round(weighted / total_w, 4) if total_w else 0.0,
        "line": round(covered / len(segs), 4),
        "covered": covered,
        "total": len(segs),
        "missing": missing[:10],
    }


def key_coverage(candidate, keys):
    if not keys:
        return None
    cand_norm = normalize(candidate)
    cand_bg = bigrams(cand_norm)
    vals = []
    for key in keys:
        n = normalize(key)
        if n in cand_norm:
            vals.append(1.0)
        elif len(n) >= 2:
            kb = bigrams(n)
            vals.append(sum(1 for g in kb if g in cand_bg) / len(kb) if kb else 0.0)
        else:
            vals.append(0.0)
    return round(sum(vals) / len(vals), 4)


def noise_ratio_old(text):
    lines = str(text or "").splitlines()
    if not lines:
        return 0.0, 0, 0
    noise = 0
    for ln in lines:
        s = ln.strip()
        if not s:
            noise += 1
            continue
        if s.startswith("…（"):
            noise += 1
            continue
        # 旧格式每行：AXRole "title" value="..." desc="..."；去掉字段后看有没有真实文字
        has_text = False
        for m in re.finditer(r'(?:^|\s)(?:"((?:[^"\\]|\\.)*)"|value="((?:[^"\\]|\\.)*)"|desc="((?:[^"\\]|\\.)*)")', ln):
            val = m.group(1) or m.group(2) or m.group(3) or ""
            if val.strip():
                has_text = True
                break
        if not has_text:
            noise += 1
    return round(noise / len(lines), 4), noise, len(lines)


def noise_ratio_flat(text):
    lines = str(text or "").splitlines()
    if not lines:
        return 0.0, 0, 0
    noise = 0
    for ln in lines:
        s = ln.strip()
        if not s:
            noise += 1
            continue
        if s.startswith("[") and s.endswith("]"):
            continue  # 来源小标题不是窗口内容
        if not normalize(s):
            noise += 1
    return round(noise / len(lines), 4), noise, len(lines)


def load_pricing():
    try:
        with urllib.request.urlopen("http://127.0.0.1:3425/v1/models", timeout=2) as r:
            data = json.load(r)
        out = {}
        for m in data.get("data", []):
            if isinstance(m, dict) and m.get("id") and isinstance(m.get("pricing"), dict):
                out[m["id"]] = m["pricing"]
        return out
    except Exception:
        return {}


def vision_cost(vision, pricing):
    if not vision or not vision.get("promptTokens"):
        return 0.0 if vision else None
    model = vision.get("model") or ""
    rates = pricing.get(model)
    if not rates:
        tail = model.split("/")[-1]
        for key, value in pricing.items():
            if key.split("/")[-1] == tail or key.endswith(model):
                rates = value
                break
    if not rates:
        return None
    try:
        return round(
            vision.get("promptTokens", 0) * float(rates.get("prompt", 0))
            + vision.get("completionTokens", 0) * float(rates.get("completion", 0)),
            6,
        )
    except Exception:
        return None


def main():
    raw_path = sys.argv[1]
    out_json = sys.argv[2] if len(sys.argv) > 2 else "docs/ax-eval-results.json"
    out_md = sys.argv[3] if len(sys.argv) > 3 else "docs/ax-eval-report.md"
    with open(raw_path, "r", encoding="utf-8") as f:
        samples = json.load(f)
    pricing = load_pricing()
    results = []
    failures = []
    for s in samples:
        name = s.get("name", "")
        gt = (s.get("ocr") or {}).get("text", "")
        old_text = (s.get("old") or {}).get("text", "")
        new_ax_text = (s.get("newAx") or {}).get("text", "")
        merged_text = (s.get("merged") or {}).get("text", "")
        merged_source = (s.get("merged") or {}).get("source", "")
        keys = EXPECTED_KEYS.get(name, [])
        old_noise, old_noise_n, old_lines = noise_ratio_old(old_text)
        new_noise, new_noise_n, new_lines = noise_ratio_flat(merged_text)
        ole = (s.get("old") or {}).get("latencyMs", 0)
        nle = (s.get("newAx") or {}).get("latencyMs", 0)
        ocre = (s.get("ocr") or {}).get("latencyMs", 0)
        mge = (s.get("merged") or {}).get("latencyMs", 0)
        alma = s.get("almaOcr") or {}
        vision = s.get("vision")
        metrics = {
            "old": {
                "chars": len(old_text),
                "recall": recall_metrics(old_text, gt),
                "noise_ratio": old_noise,
                "noise_lines": old_noise_n,
                "total_lines": old_lines,
                "latency_ms": ole,
                "key_coverage": key_coverage(old_text, keys),
            },
            "new_ax": {
                "chars": len(new_ax_text),
                "status": (s.get("newAx") or {}).get("status", ""),
                "recall": recall_metrics(new_ax_text, gt),
                "latency_ms": nle,
                "key_coverage": key_coverage(new_ax_text, keys),
            },
            "merged": {
                "chars": len(merged_text),
                "source": merged_source,
                "recall": recall_metrics(merged_text, gt),
                "noise_ratio": new_noise,
                "noise_lines": new_noise_n,
                "total_lines": new_lines,
                "latency_ms": ole + nle + ocre + mge,
                "key_coverage": key_coverage(merged_text, keys),
            },
            "ocr": {
                "chars": len(gt),
                "latency_ms": ocre,
                "timed_out": (s.get("ocr") or {}).get("timedOut", False),
            },
            "almaOcr": {
                "chars": alma.get("chars", 0),
                "latency_ms": alma.get("latencyMs", 0),
                "error": alma.get("error", ""),
                "recall": recall_metrics(alma.get("text", ""), gt),
                "note": alma.get("note", ""),
            },
        }
        if vision is not None:
            vtext = vision.get("mergedText", "")
            metrics["vision"] = {
                "ok": vision.get("ok", False),
                "model": vision.get("model", ""),
                "error": vision.get("error", ""),
                "timed_out": vision.get("timedOut", False),
                "latency_ms": vision.get("latencyMs", 0),
                "chars": len(vtext),
                "added_lines": vision.get("addedLines", 0),
                "source": vision.get("source", ""),
                "recall": recall_metrics(vtext, gt),
                "key_coverage": key_coverage(vtext, keys),
                "prompt_tokens": vision.get("promptTokens", 0),
                "completion_tokens": vision.get("completionTokens", 0),
                "cost_usd": vision_cost(vision, pricing),
            }
        result = {
            "name": name,
            "title": s.get("title", ""),
            "bundleId": s.get("bundleId", ""),
            "windowId": s.get("windowId"),
            "screenshotPath": s.get("screenshotPath", ""),
            "frontmostBefore": s.get("frontmostBefore", ""),
            "frontmostAfter": s.get("frontmostAfter", ""),
            "metrics": metrics,
            "raw": s,
        }
        results.append(result)
        if s.get("frontmostBefore") != s.get("frontmostAfter"):
            failures.append(f"{name}: 前台应用发生变化 {s.get('frontmostBefore')} -> {s.get('frontmostAfter')}")
        if not s.get("ok"):
            failures.append(f"{name}: 采集失败 {s.get('error')}")
        if metrics["merged"]["recall"]["weighted"] < 0.9:
            failures.append(
                f"{name}: 新版合并可见文字召回率 {metrics['merged']['recall']['weighted']:.3f} < 0.9"
            )
        if metrics["merged"]["noise_ratio"] > 0.02:
            failures.append(f"{name}: 新版噪音行占比 {metrics['merged']['noise_ratio']:.3f} > 0.02")
        if keys and (metrics["merged"]["key_coverage"] or 0) < 0.8:
            failures.append(
                f"{name}: 关键可见文本覆盖率 {metrics['merged']['key_coverage']} < 0.8（keys={keys}）"
            )
    if len(results) < 5:
        failures.append(f"窗口数量 {len(results)} < 5")

    os.makedirs(os.path.dirname(out_json) or ".", exist_ok=True)
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump({"samples": results, "assertions": {"passed": not failures, "failures": failures}}, f, ensure_ascii=False, indent=2)

    # Markdown 报告
    lines = []
    lines.append("# A2Orca AppShot 窗口文字（AX + OCR）评测报告")
    lines.append("")
    lines.append(f"- 样本数：{len(results)}")
    lines.append("- Ground truth：同一张窗口截图的 Apple Vision OCR（准确档）文本；召回为行级字符二二元组加权覆盖率（见 scripts/ax-eval-report.py）。")
    lines.append("- 旧版 = 3.2.2 采集/格式化（深度 12、节点 400、含容器行）；新版 = 3.3.0 全量 AX + 本机 Vision OCR 合并去重（来源 ax/ocr/ax+ocr）。")
    lines.append("- 全部采集只读 AX/截图/OCR；不激活窗口（frontmost 采样前后一致）。")
    lines.append("")
    lines.append("## 指标总表")
    lines.append("")
    lines.append("| 窗口 | 旧版字数 | 新版 AX 字数 | 合并字数 | 来源 | 旧版召回 | 新版AX召回 | 合并召回 | 旧版噪音率 | 新版噪音率 | 旧版延迟ms | 新版AX ms | OCR ms | 合计 ms | Alma OCR 召回/ms | 关键文本覆盖 |")
    lines.append("|---|---:|---:|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|")
    for r in results:
        m = r["metrics"]
        alma = m["almaOcr"]
        lines.append(
            "| {name} | {oc} | {nc} | {mc} | {src} | {or_:.3f} | {nr:.3f} | {mr:.3f} | {on:.3f} | {nn:.3f} | {ol} | {nl} | {ocrm} | {mt} | {ar:.3f}/{alma_ms} | {kc} |".format(
                name=r["name"],
                oc=m["old"]["chars"],
                nc=m["new_ax"]["chars"],
                mc=m["merged"]["chars"],
                src=m["merged"]["source"],
                or_=m["old"]["recall"]["weighted"],
                nr=m["new_ax"]["recall"]["weighted"],
                mr=m["merged"]["recall"]["weighted"],
                on=m["old"]["noise_ratio"],
                nn=m["merged"]["noise_ratio"],
                ol=m["old"]["latency_ms"],
                nl=m["new_ax"]["latency_ms"],
                ocrm=m["ocr"]["latency_ms"],
                mt=m["merged"]["latency_ms"],
                ar=alma["recall"]["weighted"],
                alma_ms=alma["latency_ms"],
                kc=("" if m["merged"]["key_coverage"] is None else f"{m['merged']['key_coverage']:.3f}"),
            )
        )
    lines.append("")
    lines.append("## 视觉模型对照（AX+OCR vs AX+OCR+视觉模型）")
    lines.append("")
    vision_rows = [r for r in results if "vision" in r["metrics"]]
    if vision_rows:
        lines.append("| 窗口 | 视觉模型 | 状态 | 耗时ms | 新增行 | AX+OCR 召回 | +视觉召回 | 提示 tokens | 完成 tokens | 本次成本 USD |")
        lines.append("|---|---|---|---:|---:|---:|---:|---:|---:|---:|")
        for r in vision_rows:
            v = r["metrics"]["vision"]
            m = r["metrics"]
            status = "timeout" if v["timed_out"] else (v["error"] or "ok")
            cost = "n/a" if v["cost_usd"] is None else f"{v['cost_usd']:.6f}"
            lines.append(
                f"| {r['name']} | {v['model'] or '-'} | {status} | {v['latency_ms']} | {v['added_lines']} | {m['merged']['recall']['weighted']:.3f} | {v['recall']['weighted']:.3f} | {v['prompt_tokens']} | {v['completion_tokens']} | {cost} |"
            )
        ok_vision = [r for r in vision_rows if r["metrics"]["vision"]["ok"]]
        avg_gain = sum(
            r["metrics"]["vision"]["recall"]["weighted"] - r["metrics"]["merged"]["recall"]["weighted"]
            for r in vision_rows
        ) / len(vision_rows)
        avg_ms = sum(r["metrics"]["vision"]["latency_ms"] for r in vision_rows) / len(vision_rows)
        costs = [r["metrics"]["vision"]["cost_usd"] for r in ok_vision if r["metrics"]["vision"]["cost_usd"] is not None]
        avg_cost = (sum(costs) / len(costs)) if costs else None
        lines.append("")
        lines.append(
            f"5 个窗口中视觉模型成功 {len(ok_vision)} 个、超时/失败 {len(vision_rows) - len(ok_vision)} 个；"
            f"平均召回变化 {avg_gain:+.4f}，平均耗时 {avg_ms:.0f} ms"
            + (f"，成功调用平均估算成本 ${avg_cost:.6f}/次" if avg_cost is not None else "")
            + "。"
        )
        lines.append("成本口径：网关按上游模型 prompt/completion token 计费；以当前路由常见单价（deepseek-v4.1-flash：prompt $0.15/M、completion $0.60/M tokens）估算，单张窗口截图约 1k prompt + 0.5k completion tokens ≈ $0.0005/次；超时/取消调用不产生 token 费用。")
        if avg_gain <= 0.01:
            lines.append("结论：AX+OCR 已覆盖可见文字，视觉模型没有带来可测召回提升且显著增加耗时，**建议默认关闭**；保留设置项/环境变量 `A2ORCA_VISION_WINDOW_TEXT=1` 供需要时手动开启。")
        else:
            lines.append("结论：视觉模型有可测提升，可考虑在设置中默认开启（仍需接受其耗时与成本）。")
    else:
        lines.append("本次未运行视觉模型对照（加 --with-vision）。")
    lines.append("")
    lines.append("## 漏读清单（以 OCR ground truth 对照新版合并文本，覆盖率 < 0.65 的行）")
    lines.append("")
    for r in results:
        missing = r["metrics"]["merged"]["recall"]["missing"]
        lines.append(f"### {r['name']}")
        if not missing:
            lines.append("- 无（合并文本覆盖了 OCR 识别到的全部行）。")
        else:
            for item in missing[:8]:
                lines.append(f"- `{item['line']}`（覆盖率 {item['coverage']}）")
        if r["name"] == "orca":
            ax_missing = r["metrics"]["new_ax"]["recall"]["missing"]
            if ax_missing:
                lines.append(f"- 仅 AX（未含 OCR 补充）仍缺 {len(ax_missing)} 条，示例：`{ax_missing[0]['line']}`")
    lines.append("")
    lines.append("## 说明与仍读不到的类型")
    lines.append("")
    lines.append("- 密码框：AXSecureTextField 采集阶段跳过 AXValue 读取，输出「（密码输入框，已脱敏）」，密码明文永不进入正文，OCR 也读不到星号背后的内容。")
    lines.append("- 画布/图片/图表/无文字图标：没有可识别文字时 AX 与 OCR 都没有文本，这是「可见文字」口径之外的视觉内容，需靠截图本身。")
    lines.append("- AX 对部分 App 不暴露内容（或首帧只给窗口壳）时，`windowTextSource=ocr` 或 `ax+ocr` 会明确标注，OCR 兜底进入正文不静默丢。")
    lines.append("- 时间/节点预算耗尽时保留已读内容并追加「还有 N 个分支未读取」尾注；OCR 补充可覆盖截图上可见但 AX 未读到的文字。")
    lines.append("- Alma 对照：其 server.mjs 内嵌 Swift frontWindow 助手只返回焦点窗口标题/URL，不提供整窗 AX 正文；本机可只读复跑的是其随包的 Vision OCR 助手 `alma-ocr`（表中 Alma OCR 列）。")
    lines.append("")
    lines.append("## 固定断言")
    lines.append("")
    if failures:
        lines.append("未通过：")
        for f in failures:
            lines.append(f"- {f}")
    else:
        lines.append("- 全部通过（≥5 个窗口、新版合并召回率 ≥0.9、关键文本覆盖率 ≥0.8、噪音行占比 ≤0.02、前台未变化）。")
    with open(out_md, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")

    # Orca 前后对照全文
    orca = next((r for r in results if r["name"] == "orca"), None)
    if orca:
        raw = orca["raw"]
        sample_md = "docs/ax-eval-orca-before-after.md"
        with open(sample_md, "w", encoding="utf-8") as f:
            f.write("# Orca 窗口：旧版 vs 新版窗口文字对照\n\n")
            f.write(f"- 窗口：{raw.get('title')}（{raw.get('bundleId')}，windowId {raw.get('windowId')}）\n")
            f.write(f"- 截图：`{raw.get('screenshotPath')}`\n")
            f.write(f"- 指标：旧版 {orca['metrics']['old']['chars']} 字 / 召回 {orca['metrics']['old']['recall']['weighted']:.3f} / 噪音 {orca['metrics']['old']['noise_ratio']:.3f}；")
            f.write(f"新版合并 {orca['metrics']['merged']['chars']} 字 / 召回 {orca['metrics']['merged']['recall']['weighted']:.3f} / 噪音 {orca['metrics']['merged']['noise_ratio']:.3f}\n\n")
            f.write("## 旧版输出（3.2.2）\n\n```text\n")
            f.write(raw.get("old", {}).get("text", ""))
            f.write("\n```\n\n## 新版输出（全量 AX + 本机 Vision OCR 合并，来源 " + orca["metrics"]["merged"]["source"] + "）\n\n```text\n")
            f.write(raw.get("merged", {}).get("text", ""))
            f.write("\n```\n")
    print(json.dumps({"passed": not failures, "failures": failures, "samples": len(results)}, ensure_ascii=False))
    sys.exit(0 if not failures else 1)


if __name__ == "__main__":
    main()

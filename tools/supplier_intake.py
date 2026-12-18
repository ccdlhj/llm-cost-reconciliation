#!/usr/bin/env python3
"""供应商文件接入工具：盘点 → 校验映射 → 渲染暂存 SQL/规范化 CSV → 台账登记。

设计原则（与 references/supplier-file-intake.md 一致）：
1. 不猜字段含义。inventory 只给统计量与样例，语义一栏永远输出「待确认」。
2. 未确认即阻断。validate-mapping 不通过，render 不产出可执行 SQL。
3. 保留原值。规范化 CSV 不做单位换算、不去重、不补 0，只重排列序并转存未映射列。

用法：
  python tools/supplier_intake.py inventory  <file> [--sheet NAME] [--out-dir intake]
  python tools/supplier_intake.py validate   <file> --mapping config/supplier-mapping.json
  python tools/supplier_intake.py render     <file> --mapping config/supplier-mapping.json \
                                             --params config/reconciliation-params.json --out-dir out
  python tools/supplier_intake.py register   <file> --register references/supplier-file-register.md \
                                             --vendor V --period 2026-11 --currency USD
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import re
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

# 暂存表列顺序：必须与 sql/06_supplier_staging.sql 的 DDL 完全一致
STAGING_COLUMNS = [
    "batch_id", "row_no", "source_file", "file_sha256", "loaded_at",
    "supplier_request_id", "supplier_ts", "model", "provider",
    "input_tokens", "output_tokens", "cache_read_tokens",
    "cache_write_5m_tokens", "cache_write_1h_tokens", "cache_write_total_tokens",
    "gpt_cache_write_tokens",
    "cost_total", "cost_input", "cost_output", "cost_cache_read", "cost_cache_write",
    "currency", "status", "billing_row_id", "invoice_id", "extra_json",
]

CANONICAL_VALUES = {
    "supplier_request_id", "supplier_ts", "model", "provider",
    "input_tokens", "output_tokens", "cache_read_tokens",
    "cache_write_5m_tokens", "cache_write_1h_tokens", "cache_write_total_tokens",
    "gpt_cache_write_tokens",
    "cost_total", "cost_input", "cost_output", "cost_cache_read", "cost_cache_write",
    "currency", "status", "invoice_id", "ignore",
}

UNITS = {"tokens", "currency", "text", "datetime", "ratio"}

NUM_RE = re.compile(r"^-?\d+(\.\d+)?$")
THOUSAND_SEP_RE = re.compile(r"^-?\d{1,3}(,\d{3})+(\.\d+)?$")

TOKEN_RE = re.compile(r"<([A-Z][A-Z0-9_]*)>")


# ---------------------------------------------------------------- 读取

@dataclass
class Table:
    sheets: dict[str, list[list[str]]] = field(default_factory=dict)
    encoding: str = ""
    delimiter: str = ""
    path: Path | None = None

    @property
    def name(self) -> str:
        return self.path.name if self.path else "?"


def _decode(raw: bytes) -> tuple[str, str]:
    for enc in ("utf-8-sig", "utf-8", "gb18030", "big5", "latin-1"):
        try:
            return raw.decode(enc), enc
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace"), "utf-8(replace)"


def _sniff_delimiter(sample: str) -> str:
    counts = {d: sample.count(d) for d in [",", "\t", ";", "|"]}
    best = max(counts, key=counts.get)
    return best if counts[best] > 0 else ","


def read_table(path: Path, sheet: str | None = None) -> Table:
    suffix = path.suffix.lower()
    t = Table(path=path)
    if suffix in {".csv", ".tsv", ".txt"}:
        text, enc = _decode(path.read_bytes())
        t.encoding = enc
        delim = "\t" if suffix == ".tsv" else _sniff_delimiter(text[:8192])
        t.delimiter = delim
        rows = [r for r in csv.reader(text.splitlines(), delimiter=delim)]
        t.sheets = {sheet or "(default)": rows}
        return t
    if suffix in {".xlsx", ".xlsm", ".xls"}:
        if suffix == ".xls":
            import xlrd  # type: ignore
            book = xlrd.open_workbook(str(path))
            for sh in book.sheets():
                rows = [[str(c.value) for c in sh.row(i)] for i in range(sh.nrows)]
                t.sheets[sh.name] = rows
        else:
            from openpyxl import load_workbook  # type: ignore
            wb = load_workbook(path, read_only=True, data_only=True)
            for name in wb.sheetnames:
                ws = wb[name]
                rows = [["" if v is None else str(v) for v in row] for row in ws.iter_rows(values_only=True)]
                t.sheets[name] = rows
            wb.close()
        t.encoding = "n/a (binary)"
        t.delimiter = "(sheet)"
        return t
    if suffix in {".json", ".jsonl"}:
        text, enc = _decode(path.read_bytes())
        t.encoding = enc
        records: list[dict[str, Any]] = []
        if suffix == ".jsonl":
            for line in text.splitlines():
                line = line.strip()
                if line:
                    records.append(json.loads(line))
        else:
            data = json.loads(text)
            if isinstance(data, dict):
                for key in ("data", "rows", "records", "items"):
                    if isinstance(data.get(key), list):
                        data = data[key]
                        break
            if not isinstance(data, list):
                raise SystemExit("JSON 顶层不是数组，也没有 data/rows/records/items 数组")
            records = data
        header: list[str] = []
        for rec in records:
            for k in rec:
                if k not in header:
                    header.append(k)
        rows = [header] + [[("" if rec.get(h) is None else str(rec.get(h))) for h in header] for rec in records]
        t.sheets = {sheet or "(default)": rows}
        return t
    raise SystemExit(f"不支持的文件类型：{suffix}（支持 csv/tsv/xlsx/xls/json/jsonl）")


def pick_sheet(t: Table, wanted: str | None) -> tuple[str, list[list[str]]]:
    if wanted:
        if wanted not in t.sheets:
            raise SystemExit(f"sheet 不存在：{wanted}，可选：{', '.join(t.sheets)}")
        return wanted, t.sheets[wanted]
    non_empty = [(n, r) for n, r in t.sheets.items() if any(any(c.strip() for c in row) for row in r)]
    if not non_empty:
        raise SystemExit("文件里没有任何非空 sheet")
    best = max(non_empty, key=lambda kv: len(kv[1]))
    return best


def normalize_header(row: list[str]) -> list[str]:
    return [str(c).strip().replace("\u3000", " ") for c in row]


# ---------------------------------------------------------------- 盘点

def column_stats(header: list[str], rows: list[list[str]]) -> list[dict[str, Any]]:
    out = []
    n = len(rows)
    for idx, name in enumerate(header):
        values = [(r[idx] if idx < len(r) else "") for r in rows]
        stripped = [v.strip() for v in values]
        non_empty = [v for v in stripped if v != ""]
        numeric = [v for v in non_empty if NUM_RE.match(v.replace(",", "")) if True] if non_empty else []
        nums = []
        for v in non_empty:
            cand = v.replace(",", "")
            if NUM_RE.match(cand):
                try:
                    nums.append(float(cand))
                except ValueError:
                    pass
        samples = []
        for v in non_empty:
            if v not in samples:
                samples.append(v)
            if len(samples) >= 5:
                break
        out.append({
            "column": name or f"(第{idx + 1}列，无表头)",
            "non_empty": len(non_empty),
            "null_rate": round(1 - len(non_empty) / n, 4) if n else None,
            "distinct": len(set(non_empty)),
            "numeric_like": len(numeric),
            "min": min(nums) if nums else None,
            "max": max(nums) if nums else None,
            "sum": round(sum(nums), 6) if nums else None,
            "negative": sum(1 for x in nums if x < 0),
            "thousand_sep": sum(1 for v in non_empty if THOUSAND_SEP_RE.match(v)),
            "leading_space": sum(1 for v in stripped if v != v.lstrip() or v != v.rstrip()),
            "max_len": max((len(v) for v in non_empty), default=0),
            "samples": samples,
        })
    return out


def file_fingerprint(path: Path) -> dict[str, Any]:
    raw = path.read_bytes()
    return {
        "path": str(path),
        "name": path.name,
        "size_bytes": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
        "md5_8": hashlib.md5(raw).hexdigest()[:8],
    }


def cmd_inventory(args: argparse.Namespace) -> int:
    path = Path(args.file)
    if not path.exists():
        raise SystemExit(f"文件不存在：{path}")
    table = read_table(path, args.sheet)
    sheet_name, rows = pick_sheet(table, args.sheet)
    if not rows:
        raise SystemExit("选中 sheet 为空")

    header = normalize_header(rows[0])
    body = rows[1:]
    while body and not any(c.strip() for c in body[-1]):
        body.pop()
    # 只做标记，不删除：疑似合计行（首列空、其余列有数）
    suspicious = [i + 2 for i, r in enumerate(body)
                  if (r[0].strip() == "" if r else True) and any(c.strip() for c in r[1:])]

    fp = file_fingerprint(path)
    stats = column_stats(header, body)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    stem = path.stem

    payload = {
        "file": fp,
        "encoding": table.encoding,
        "delimiter": table.delimiter,
        "sheet": sheet_name,
        "sheets": {k: len(v) for k, v in table.sheets.items()},
        "rows": len(body),
        "columns": header,
        "suspicious_rows": suspicious[:50],
        "stats": stats,
        "semantics": "待确认（本工具不推断任何字段含义）",
        "generated_at": datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds"),
    }
    (out_dir / f"{stem}.inventory.json").write_text(
        json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    md = [f"# 文件盘点：{path.name}", ""]
    md += [f"- 路径：`{fp['path']}`",
           f"- 大小：{fp['size_bytes']:,} 字节",
           f"- SHA256：`{fp['sha256']}`",
           f"- 编码 / 分隔符：{table.encoding} / `{table.delimiter}`",
           f"- sheet：{sheet_name}（全部：{', '.join(f'{k}={v}行' for k, v in payload['sheets'].items())}）",
           f"- 数据行数：{len(body):,}",
           f"- 列数：{len(header)}",
           ""]
    if suspicious:
        md += [f"> 提示：第 {', '.join(map(str, suspicious[:10]))} 行首列为空、其余列有值，可能是合计行或分组小计。"
               "本工具不删除任何行，请让使用者确认这些行的性质。", ""]
    md += ["## 字段统计（语义一律待确认）", "",
           "| # | 列名 | 非空 | 空值率 | 去重数 | 数值化 | 最小 | 最大 | 合计 | 负数 | 千分位 | 首尾空格 | 最大长度 | 样例 |",
           "|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|"]
    for i, s in enumerate(stats, 1):
        md.append(
            f"| {i} | `{s['column']}` | {s['non_empty']} | {s['null_rate']} | {s['distinct']} | {s['numeric_like']} | "
            f"{s['min'] if s['min'] is not None else ''} | {s['max'] if s['max'] is not None else ''} | "
            f"{s['sum'] if s['sum'] is not None else ''} | {s['negative']} | {s['thousand_sep']} | "
            f"{s['leading_space']} | {s['max_len']} | {', '.join(s['samples'][:3])} |")
    md += ["", "> 「数值化」列统计能被解析为数字的取值个数。它不是语义判断：`20260101` 也能算数字。"]
    (out_dir / f"{stem}.inventory.md").write_text("\n".join(md) + "\n", encoding="utf-8")

    q = [f"# 字段确认问卷：{path.name}", "",
         "所有列的语义当前均为**待确认**（本工具不做推断）。",
         "请使用者逐列填写含义与口径。**未填写前不进行任何对账计算。**", "",
         "## 一、逐列确认", "",
         "| # | 列名 | 样例值 | 含义（请填） | 单位/口径（请填） | 是否含缓存/税/折扣（请填） | 缺失如何表示（请填） |",
         "|---:|---|---|---|---|---|---|"]
    for i, s in enumerate(stats, 1):
        sample = " / ".join(str(x) for x in s["samples"][:2])
        q.append(f"| {i} | `{s['column']}` | {sample} |  |  |  |  |")
    q += ["", "## 二、十二个必答问题", "",
          "| 编号 | 问题 | 答复（请填） |", "|---|---|---|",
          "| Q1 | 文件粒度：请求 / 尝试 / 按天或按模型汇总？ |  |",
          "| Q2 | 是否包含失败、超时、被取消的请求？是否计费？ |  |",
          "| Q3 | 输入 token 是否已扣除缓存读取与缓存写入？ |  |",
          "| Q4 | 缓存读取、缓存写入分别是哪列？写入是否区分 5m/1h？ |  |",
          "| Q5 | 输出 token 是否包含思考/推理过程？ |  |",
          "| Q6 | 金额列是否含税、折扣、加价、最低消费？ |  |",
          "| Q7 | 币种？是否有汇率换算、用哪天汇率？ |  |",
          "| Q8 | 时间列是请求时间、计费时间还是账期日？时区？ |  |",
          "| Q9 | 账期口径与起止端点（含/不含）？ |  |",
          "| Q10 | 是否有重复行、补差行、负数冲销行？如何识别？ |  |",
          "| Q11 | 用哪几列唯一标识一条计费行？ |  |",
          "| Q12 | 文件金额是否等于开票金额？差异多少？ |  |",
          "", "## 三、确认留痕", "",
          "- 确认人：", "- 确认时间：", "- 答复原文（粘贴，不要改写）：", ""]
    (out_dir / f"{stem}.questionnaire.md").write_text("\n".join(q) + "\n", encoding="utf-8")

    print(f"盘点完成：{path.name}")
    print(f"  行数 {len(body):,} / 列数 {len(header)} / sheet {sheet_name}")
    print(f"  SHA256 {fp['sha256'][:16]}…")
    print(f"  产出：{out_dir / (stem + '.inventory.md')}")
    print(f"        {out_dir / (stem + '.inventory.json')}")
    print(f"        {out_dir / (stem + '.questionnaire.md')}")
    print("下一步：把问卷发给使用者，拿到答复后再填 config/supplier-mapping.json。")
    print("BLOCKED: 字段语义未确认前，不执行任何对账 SQL。")
    return 0


# ---------------------------------------------------------------- 校验

@dataclass
class CheckResult:
    errors: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)

    @property
    def ok(self) -> bool:
        return not self.errors


def load_mapping(path: Path) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def mapping_index(mapping: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {str(c.get("source_column", "")).strip(): c for c in mapping.get("columns", [])}


def validate(path: Path, mapping: dict[str, Any], check_hash: bool = True) -> CheckResult:
    res = CheckResult()
    table = read_table(path)
    sheet_name, rows = pick_sheet(table, None)
    if not rows:
        res.errors.append("文件为空")
        return res
    header = normalize_header(rows[0])
    idx = mapping_index(mapping)

    fp = file_fingerprint(path)
    file_block = mapping.get("file", {})
    if check_hash:
        declared = str(file_block.get("sha256", "")).strip()
        if declared and declared != fp["sha256"]:
            res.errors.append(f"映射中的 sha256 与当前文件不一致（可能换了文件）：映射 {declared[:12]}… / 文件 {fp['sha256'][:12]}…")

    # 每列都要有交代
    missing_cols = [h for h in header if h not in idx]
    if missing_cols:
        res.errors.append(f"{len(missing_cols)} 列未在映射中出现：{', '.join(missing_cols[:10])}")

    canon_seen: dict[str, str] = {}
    for col in header:
        entry = idx.get(col)
        if not entry:
            continue
        canonical = str(entry.get("canonical", "")).strip()
        if canonical not in CANONICAL_VALUES:
            res.errors.append(f"列 `{col}` 的 canonical 非法：`{canonical}`")
            continue
        if canonical == "ignore":
            if not str(entry.get("ignore_reason", "")).strip():
                res.errors.append(f"列 `{col}` 标记为 ignore 但没写 ignore_reason")
            continue
        if canonical in canon_seen and canon_seen[canonical] != col:
            res.errors.append(f"canonical `{canonical}` 被多列占用：`{canon_seen[canonical]}` 与 `{col}`")
        canon_seen[canonical] = col
        if not entry.get("confirmed"):
            res.errors.append(f"列 `{col}`（{canonical}）未确认：meaning/口径需使用者确认后把 confirmed 置 true")
        if not str(entry.get("meaning", "")).strip():
            res.errors.append(f"列 `{col}`（{canonical}）缺少 meaning")
        unit = str(entry.get("unit", "")).strip()
        if unit not in UNITS:
            res.errors.append(f"列 `{col}`（{canonical}）unit 非法：`{unit}`，可选 {sorted(UNITS)}")

    # 12 问
    sem = mapping.get("semantics", {})
    for key in ("Q1_grain", "Q2_failed_cancelled_billed", "Q3_input_net_of_cache",
                "Q4_cache_columns_and_tiers", "Q5_output_includes_thinking",
                "Q6_amount_scope_tax_discount_markup", "Q7_currency_and_fx",
                "Q8_time_semantics_tz", "Q9_period_boundary",
                "Q10_duplicate_adjustment_rows", "Q11_billing_row_key",
                "Q12_matches_invoice"):
        item = sem.get(key, {})
        if not item.get("answered"):
            res.errors.append(f"必答问题未答复：{key}")
        elif not str(item.get("answer", "")).strip():
            res.errors.append(f"{key} 标记 answered 但 answer 为空")

    # 文件块
    for k in ("vendor", "period_start", "period_end", "timezone", "currency", "grain", "batch_id"):
        if not str(file_block.get(k, "")).strip():
            res.errors.append(f"file.{k} 未填")
    if str(file_block.get("grain", "")).strip() not in {"request", "attempt", "daily_aggregate", ""}:
        res.errors.append(f"file.grain 非法：{file_block.get('grain')}")

    # 计费行唯一键
    key = mapping.get("billing_row_key") or []
    if not key:
        res.errors.append("billing_row_key 为空（Q11 未落到配置）")
    for k in key:
        if k not in CANONICAL_VALUES or k == "ignore":
            res.errors.append(f"billing_row_key 中的 `{k}` 不是合法 canonical")
        elif k not in canon_seen:
            res.errors.append(f"billing_row_key 里的 `{k}` 在文件中没有对应列")

    # 关键语义与列的一致性
    if canon_seen.get("input_tokens") and not sem.get("Q3_input_net_of_cache", {}).get("answered"):
        res.errors.append("有输入列但 Q3（输入是否已扣缓存）未答复")

    # 提示项
    if canon_seen.get("supplier_request_id") is None:
        res.warnings.append("文件没有请求 ID 列：只能做汇总级对账，报告需注明降级")
    if canon_seen.get("cost_total") is None and not any(k.startswith("cost_") for k in canon_seen):
        res.warnings.append("没有任何金额列：无法做成本对账")
    if len(rows) - 1 != int(file_block.get("row_count") or 0) and file_block.get("row_count"):
        res.warnings.append(f"映射声明行数 {file_block.get('row_count')} 与文件实际 {len(rows) - 1} 不一致")
    return res


def cmd_validate(args: argparse.Namespace) -> int:
    path = Path(args.file)
    mapping = load_mapping(Path(args.mapping))
    res = validate(path, mapping)
    for w in res.warnings:
        print(f"WARN  {w}")
    if not res.ok:
        for e in res.errors:
            print(f"BLOCK {e}")
        print(f"\n未通过：{len(res.errors)} 项。补齐后再渲染，不生成可执行 SQL。")
        return 2
    print("校验通过：字段已全部确认，映射与文件一致。")
    return 0


# ---------------------------------------------------------------- 渲染

def _try_bigint(col: str) -> str:
    return f"TRY_CAST(NULLIF(TRIM(r.{col}), '') AS BIGINT)"


def build_cache_write_expr(canon: dict[str, str]) -> str:
    if "cache_write_total_tokens" in canon:
        return f"COALESCE({_try_bigint('cache_write_total_tokens')}, 0)"
    parts = [c for c in ("cache_write_5m_tokens", "cache_write_1h_tokens") if c in canon]
    if parts:
        return " + ".join(f"COALESCE({_try_bigint(c)}, 0)" for c in parts)
    return "0"


def build_billing_key_expr(key: list[str]) -> str:
    cols = ", ".join(f"r.{k}" for k in key)
    return f"CONCAT_WS('|', {cols})"


def render_tokens(text: str, params: dict[str, Any]) -> tuple[str, list[str]]:
    missing: list[str] = []

    def repl(m: re.Match[str]) -> str:
        k = m.group(1)
        if k in params and str(params[k]) != "":
            return str(params[k])
        missing.append(k)
        return m.group(0)

    out = TOKEN_RE.sub(repl, text)
    return out, sorted(set(missing) | set(TOKEN_RE.findall(out)))


def write_normalized_csv(path: Path, header: list[str], rows: list[list[str]],
                         mapping: dict[str, Any], batch_id: str, source_name: str,
                         sha256: str, loaded_at: str) -> dict[str, Any]:
    idx = mapping_index(mapping)
    by_canon: dict[str, str] = {}
    extras: list[str] = []
    for h in header:
        e = idx.get(h)
        if not e:
            extras.append(h)
            continue
        canonical = str(e.get("canonical", "")).strip()
        if canonical in ("", "ignore"):
            if canonical == "ignore":
                extras.append(h)
            continue
        by_canon[canonical] = h
    pos = {h: i for i, h in enumerate(header)}

    def val(row: list[str], canon: str) -> str:
        col = by_canon.get(canon)
        if not col:
            return ""
        i = pos[col]
        v = row[i] if i < len(row) else ""
        return v.replace("\r", " ").replace("\n", " ").strip()

    filled = 0
    with path.open("w", encoding="utf-8", newline="") as f:
        w = csv.writer(f, lineterminator="\n")
        for n, row in enumerate(rows, start=1):
            extra = {c: (row[pos[c]] if pos[c] < len(row) else "") for c in extras}
            rec = {
                "batch_id": batch_id,
                "row_no": str(n),
                "source_file": source_name,
                "file_sha256": sha256,
                "loaded_at": loaded_at,
                "extra_json": json.dumps(extra, ensure_ascii=False) if extra else "",
            }
            for canon in CANONICAL_VALUES - {"ignore"}:
                if canon in rec:
                    continue
                rec[canon] = val(row, canon)
            out_row = [rec.get(c, "") for c in STAGING_COLUMNS]
            w.writerow(out_row)
            if any(rec.get(c) for c in ("supplier_request_id", "cost_total", "input_tokens")):
                filled += 1
    return {
        "rows_written": len(rows),
        "rows_with_core_fields": filled,
        "unmapped_columns_in_extra": extras,
        "canonical_mapped": sorted(by_canon),
    }


def cmd_render(args: argparse.Namespace) -> int:
    path = Path(args.file)
    mapping = load_mapping(Path(args.mapping))
    res = validate(path, mapping)
    if not res.ok:
        for e in res.errors:
            print(f"BLOCK {e}")
        print("阻断：映射未通过校验，不产出可执行 SQL / CSV。")
        return 2

    params: dict[str, Any] = {}
    if args.params:
        raw = json.loads(Path(args.params).read_text(encoding="utf-8"))
        params = {k: v for k, v in raw.items() if not k.startswith("_")}

    table = read_table(path)
    sheet_name, rows = pick_sheet(table, None)
    header = normalize_header(rows[0])
    body = [r for r in rows[1:] if any(c.strip() for c in r)]
    fp = file_fingerprint(path)
    file_block = mapping.get("file", {})

    canon: dict[str, str] = {}
    for c in mapping.get("columns", []):
        cn = str(c.get("canonical", "")).strip()
        if cn and cn != "ignore" and c.get("confirmed"):
            canon[cn] = str(c.get("source_column", "")).strip()

    batch_id = str(file_block.get("batch_id") or f"B{datetime.now().strftime('%Y%m%d%H%M%S')}")
    loaded_at = datetime.now(timezone.utc).astimezone().isoformat(timespec="seconds")

    params.update({
        "SUPPLIER_CACHE_WRITE_TOTAL_EXPR": build_cache_write_expr(canon),
        "SUPPLIER_BILLING_KEY_EXPR": build_billing_key_expr(mapping.get("billing_row_key", [])),
        "BATCH_ID": batch_id,
        "SOURCE_FILE": path.name,
        "FILE_SHA256": fp["sha256"],
        "LOADED_AT": loaded_at,
    })
    if not str(params.get("SUPPLIER_TABLE", "")).strip():
        params["SUPPLIER_TABLE"] = "sup_raw"

    unfilled = sorted(k for k, v in params.items() if isinstance(v, str) and "REPLACE_WITH" in v)
    if unfilled:
        for k in unfilled:
            print(f"BLOCK 参数未填：{k} = {params[k]}")
        print("阻断：参数文件仍是模板值，不产出可执行 SQL。")
        return 2

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    csv_path = out_dir / f"normalized_{batch_id}.csv"
    params["NORMALIZED_CSV"] = csv_path.name

    template_path = Path(__file__).resolve().parent.parent / "sql" / "06_supplier_staging.sql"
    template = template_path.read_text(encoding="utf-8")
    sql, missing = render_tokens(template, params)
    if missing:
        print(f"阻断：SQL 模板仍有未提供参数 {', '.join('<' + m + '>' for m in missing)}", file=sys.stderr)
        return 2
    sql_path = out_dir / f"staging_{batch_id}.sql"
    sql_path.write_text(sql, encoding="utf-8")

    stats = write_normalized_csv(csv_path, header, body, mapping, batch_id, path.name,
                                 fp["sha256"], loaded_at)

    load_sh = out_dir / f"load_{batch_id}.sh"
    load_sh.write_text(
        "#!/usr/bin/env bash\n"
        "# 由 tools/supplier_intake.py render 生成。凭据走环境变量，勿写入文件。\n"
        "set -euo pipefail\n"
        f"CSV=\"{csv_path.name}\"\n"
        f"LABEL=\"sup_{batch_id}\"\n"
        "COLUMNS=\"" + ",".join(STAGING_COLUMNS) + "\"\n"
        "curl --location-trusted -u \"$DORIS_USER:$DORIS_PASSWORD\" \\\n"
        "  -H \"label:${LABEL}\" -H \"format: csv\" -H \"column_separator:,\" \\\n"
        "  -H \"strict_mode: true\" -H \"max_filter_ratio: 0\" \\\n"
        "  -H \"columns:${COLUMNS}\" \\\n"
        f"  -T \"$CSV\" \"http://$DORIS_FE_HOST:8030/api/{params.get('SUPPLIER_DB', '<SUPPLIER_DB>')}/"
        f"{params.get('SUPPLIER_TABLE', 'sup_raw')}/_stream_load\"\n", encoding="utf-8")
    load_sh.chmod(0o755)

    print(f"渲染完成：{path.name}")
    print(f"  批次 {batch_id} / 行 {stats['rows_written']:,} / 核心字段有值 {stats['rows_with_core_fields']:,}")
    if stats["unmapped_columns_in_extra"]:
        print(f"  未映射列（进 extra_json，不参与计算）：{', '.join(stats['unmapped_columns_in_extra'][:10])}")
    print(f"  产出：{sql_path}")
    print(f"        {csv_path}（无表头，列序见 {', '.join(STAGING_COLUMNS[:5])} … 共 {len(STAGING_COLUMNS)} 列）")
    print(f"        {load_sh}")
    print("下一步：先执行 staging SQL 建表，再跑 load 脚本，最后用 sql/06 第 4 节核对行数与金额合计。")
    return 0


# ---------------------------------------------------------------- 台账

def cmd_register(args: argparse.Namespace) -> int:
    path = Path(args.file)
    fp = file_fingerprint(path)
    reg = Path(args.register)
    text = reg.read_text(encoding="utf-8") if reg.exists() else "# 供应商文件台账\n"
    short = fp["sha256"][:16]
    if short in text:
        print(f"BLOCK 该哈希已登记（{short}…）：先确认是补发、修正还是重复交付，不要直接重复入库。")
        return 2
    if not fp["sha256"]:
        print("BLOCK 无法计算哈希")
        return 2
    rows = int(args.rows) if args.rows else None
    if rows is None:
        table = read_table(path)
        sheet_name, data = pick_sheet(table, None)
        rows = max(len(data) - 1, 0)
    stamp = datetime.now(timezone.utc).astimezone().isoformat(timespec="minutes")
    line = (f"| {args.vendor} | {path.name} | {args.period} | {args.currency} | {rows} | `{short}` | "
            f"{stamp} |  | 字段待确认 |")
    if "| # |" in text:
        text = text.rstrip("\n") + "\n" + line + "\n"
    else:
        text = text.rstrip("\n") + "\n\n| 供应商 | 文件名 | 账期 | 币种 | 行数 | SHA256(前16) | 收到时间 | 确认人 | 本批结论 |\n" \
                              "|---|---|---|---|---:|---|---|---|---|\n" + line + "\n"
    reg.write_text(text, encoding="utf-8")
    print(f"已登记：{path.name}（{short}…，{rows} 行）→ {reg}")
    print("下一步：跑 inventory → 向使用者确认字段 → 填 mapping。")
    return 0


# ---------------------------------------------------------------- CLI

def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="供应商文件接入：盘点 / 校验 / 渲染 / 登记")
    sub = p.add_subparsers(dest="cmd", required=True)

    inv = sub.add_parser("inventory", help="字段盘点并生成确认问卷（不推断语义）")
    inv.add_argument("file")
    inv.add_argument("--sheet")
    inv.add_argument("--out-dir", default="intake")
    inv.set_defaults(func=cmd_inventory)

    val = sub.add_parser("validate-mapping", help="校验收件映射是否已全部确认")
    val.add_argument("file")
    val.add_argument("--mapping", required=True)
    val.add_argument("--no-hash-check", action="store_true")
    val.set_defaults(func=cmd_validate)

    ren = sub.add_parser("render", help="生成暂存 DDL/视图 SQL、规范化 CSV、加载脚本")
    ren.add_argument("file")
    ren.add_argument("--mapping", required=True)
    ren.add_argument("--params")
    ren.add_argument("--out-dir", default="out")
    ren.set_defaults(func=cmd_render)

    reg = sub.add_parser("register", help="登记文件台账（哈希重复即阻断）")
    reg.add_argument("file")
    reg.add_argument("--register", required=True)
    reg.add_argument("--vendor", required=True)
    reg.add_argument("--period", required=True)
    reg.add_argument("--currency", required=True)
    reg.add_argument("--rows")
    reg.set_defaults(func=cmd_register)
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
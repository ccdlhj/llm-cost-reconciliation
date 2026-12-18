#!/usr/bin/env python3
"""渲染 SQL 模板中的 <TOKEN> 占位符。

用法：
  python tools/render_sql.py check sql/03_token_comparison.sql
  python tools/render_sql.py check sql/*.sql --params config/reconciliation-params.json
  python tools/render_sql.py params sql/03_token_comparison.sql -o /tmp/params.json
  python tools/render_sql.py render sql/03_token_comparison.sql \
      --params config/reconciliation-params.json -o out/03.sql

设计约束：
- 只识别 <大写字母数字下划线> 形式的 token；SQL 里的比较运算符 < 不会被误伤。
- 渲染后仍有 token 或者参数值含 REPLACE_WITH，直接非零退出，不允许带着未确认值上线。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

TOKEN_RE = re.compile(r"<([A-Z][A-Z0-9_]*)>")
UNFILLED_MARK = "REPLACE_WITH"


def find_tokens(text: str) -> list[str]:
    return sorted(set(TOKEN_RE.findall(text)))


def load_params(path: Path | None) -> dict[str, object]:
    if path is None:
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    return {k: v for k, v in data.items() if not k.startswith("_")}


def render(text: str, params: dict[str, object]) -> tuple[str, list[str], list[str]]:
    missing: list[str] = []

    def repl(m: re.Match[str]) -> str:
        key = m.group(1)
        if key in params and params[key] not in (None, ""):
            return str(params[key])
        missing.append(key)
        return m.group(0)

    out = TOKEN_RE.sub(repl, text)
    leftover = find_tokens(out)
    unfilled = [
        k for k, v in params.items()
        if isinstance(v, str) and UNFILLED_MARK in v
    ]
    return out, sorted(set(missing) | set(leftover)), unfilled


def cmd_check(args: argparse.Namespace) -> int:
    params = load_params(args.params)
    rc = 0
    for path in args.files:
        tokens = find_tokens(path.read_text(encoding="utf-8"))
        unknown = [t for t in tokens if t not in params]
        print(f"{path}: {len(tokens)} 个占位符")
        for t in tokens:
            mark = "已提供" if t in params else "缺参数"
            print(f"  - <{t}>  {mark}")
        if unknown and args.params:
            print(f"  ! 缺少参数：{', '.join(unknown)}")
            rc = 2
    return rc


def cmd_params(args: argparse.Namespace) -> int:
    tokens = find_tokens(Path(args.template).read_text(encoding="utf-8"))
    skeleton = {t: "" for t in tokens}
    text = json.dumps(skeleton, ensure_ascii=False, indent=2)
    if args.output:
        Path(args.output).write_text(text + "\n", encoding="utf-8")
        print(f"已写出参数骨架：{args.output}（{len(tokens)} 项）")
    else:
        print(text)
    return 0


def cmd_render(args: argparse.Namespace) -> int:
    params = load_params(args.params)
    src = Path(args.template).read_text(encoding="utf-8")
    out, unresolved, unfilled = render(src, params)
    if unresolved or unfilled:
        if unresolved:
            print(f"阻断：仍有未提供占位符 {', '.join('<' + t + '>' for t in unresolved)}", file=sys.stderr)
        if unfilled:
            print(f"阻断：参数值未填完 {', '.join(unfilled)}", file=sys.stderr)
        return 2
    if args.output in (None, "-"):
        print(out)
        return 0
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output).write_text(out, encoding="utf-8")
    print(f"已渲染：{args.template} -> {args.output}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="渲染 SQL 模板占位符")
    sub = p.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("check", help="列出模板占位符，并核对参数是否齐备")
    c.add_argument("files", nargs="+", type=Path)
    c.add_argument("--params", type=Path)
    c.set_defaults(func=cmd_check)

    q = sub.add_parser("params", help="从模板生成参数骨架")
    q.add_argument("template")
    q.add_argument("-o", "--output")
    q.set_defaults(func=cmd_params)

    r = sub.add_parser("render", help="渲染单个模板")
    r.add_argument("template")
    r.add_argument("--params", type=Path, required=True)
    r.add_argument("-o", "--output")
    r.set_defaults(func=cmd_render)
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
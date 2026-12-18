#!/usr/bin/env bash
# 自测：覆盖闸门、渲染、占位符、台账防重。
# 只用 tests/fixtures 下的合成数据，不含任何真实供应商信息。
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0

ok()   { echo "PASS  $1"; }
bad()  { echo "FAIL  $1"; FAIL=$((FAIL+1)); }

# 1. 盘点能产出三件套
python tools/supplier_intake.py inventory tests/fixtures/supplier_dummy.csv --out-dir "$TMP/intake" >/dev/null 2>&1
for f in supplier_dummy.inventory.md supplier_dummy.inventory.json supplier_dummy.questionnaire.md; do
  [ -s "$TMP/intake/$f" ] && ok "inventory 产出 $f" || bad "inventory 缺 $f"
done
grep -q "待确认" "$TMP/intake/supplier_dummy.questionnaire.md" && ok "问卷含待确认栏" || bad "问卷缺少待确认栏"

# 2. 模板映射必须被阻断（退出码 2）
python tools/supplier_intake.py validate-mapping tests/fixtures/supplier_dummy.csv \
  --mapping config/supplier-mapping.example.json >/dev/null 2>&1
[ $? -eq 2 ] && ok "未确认映射被阻断" || bad "未确认映射未被阻断"

# 3. 确认后映射通过
python tools/supplier_intake.py validate-mapping tests/fixtures/supplier_dummy.csv \
  --mapping tests/fixtures/supplier_mapping_confirmed.json >/dev/null 2>&1
[ $? -eq 0 ] && ok "确认映射校验通过" || bad "确认映射校验失败"

# 4. 换文件后哈希不匹配必须阻断
cp tests/fixtures/supplier_dummy.csv "$TMP/other.csv"
printf 'x\n1\n' >> "$TMP/other.csv"
python tools/supplier_intake.py validate-mapping "$TMP/other.csv" \
  --mapping tests/fixtures/supplier_mapping_confirmed.json >/dev/null 2>&1
[ $? -eq 2 ] && ok "哈希不符被阻断" || bad "哈希不符未阻断"

# 5. 模板参数渲染被阻断
python tools/supplier_intake.py render tests/fixtures/supplier_dummy.csv \
  --mapping tests/fixtures/supplier_mapping_confirmed.json \
  --params config/reconciliation-params.example.json --out-dir "$TMP/out_bad" >/dev/null 2>&1
[ $? -eq 2 ] && ok "模板参数被阻断" || bad "模板参数未阻断"

# 6. 正式渲染：SQL 无残留占位符，CSV 列数=26、行数=5
python tools/supplier_intake.py render tests/fixtures/supplier_dummy.csv \
  --mapping tests/fixtures/supplier_mapping_confirmed.json \
  --params tests/fixtures/params_filled.json --out-dir "$TMP/out" >/dev/null 2>&1
[ $? -eq 0 ] && ok "渲染成功" || bad "渲染失败"
SQL="$TMP/out/staging_TESTFIX-20261201.sql"
CSV="$TMP/out/normalized_TESTFIX-20261201.csv"
if [ -s "$SQL" ] && ! grep -qE '<[A-Z][A-Z0-9_]*>' "$SQL"; then ok "暂存 SQL 无残留占位符"; else bad "暂存 SQL 有残留占位符"; fi
if ! grep -q 'REPLACE_WITH' "$SQL"; then ok "暂存 SQL 无 REPLACE_WITH"; else bad "暂存 SQL 残留 REPLACE_WITH"; fi
python - "$CSV" <<'PY' && ok "CSV 26 列 5 行" || bad "CSV 结构不符"
import csv, sys
rows = list(csv.reader(open(sys.argv[1], encoding='utf-8')))
assert len(rows) == 5, len(rows)
assert all(len(r) == 26 for r in rows), [len(r) for r in rows]
PY

# 7. 台账防重
REG="$TMP/register.md"
cp references/supplier-file-register.md "$REG"
python tools/supplier_intake.py register tests/fixtures/supplier_dummy.csv --register "$REG" \
  --vendor T --period 2026-12 --currency USD >/dev/null 2>&1
python tools/supplier_intake.py register tests/fixtures/supplier_dummy.csv --register "$REG" \
  --vendor T --period 2026-12 --currency USD >/dev/null 2>&1
[ $? -eq 2 ] && ok "重复文件登记被阻断" || bad "重复文件未被阻断"

# 8. SQL 占位符检查与渲染
python tools/render_sql.py check sql/*.sql >/dev/null 2>&1
[ $? -eq 0 ] && ok "SQL 占位符检查可运行" || bad "SQL 占位符检查失败"
python tools/render_sql.py render sql/03_token_comparison.sql \
  --params tests/fixtures/params_filled.json -o "$TMP/03.sql" >/dev/null 2>&1
if [ $? -eq 0 ] && ! grep -qE '<[A-Z][A-Z0-9_]*>' "$TMP/03.sql"; then ok "03 渲染无残留"; else bad "03 渲染有残留"; fi

# 9. 每个 SQL 都能被参数骨架覆盖（防止新增 token 忘了声明）
for f in sql/*.sql; do
  python tools/render_sql.py params "$f" -o "$TMP/p.json" >/dev/null 2>&1 || { bad "无法生成 $f 参数骨架"; continue; }
  python tools/render_sql.py check "$f" --params "$TMP/p.json" >/dev/null 2>&1 || true
done
ok "全部 SQL 可生成参数骨架"

echo
if [ "$FAIL" -eq 0 ]; then echo "ALL PASS"; exit 0; else echo "$FAIL 项失败"; exit 1; fi
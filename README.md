# LLM Cost Reconciliation（Doris 版）

在 **Apache Doris** 上做 LLM API 请求级费用对账：CDS（`maas.request_logs`）× New API（`ods_newapi.logs`）× 供应商账单文件。产出可复现 SQL、逐请求差额与带证据的归因报告。

供应商数据**每次是一个单独文件**，字段含义不推断——由 `tools/supplier_intake.py` 生成问卷，向使用者逐列确认后才会放行。

## 1. 安装

个人安装（所有项目可用）：

```bash
mkdir -p ~/.claude/skills
unzip llm-cost-reconciliation.zip -d ~/.claude/skills/
```

路径应为 `~/.claude/skills/llm-cost-reconciliation/SKILL.md`。

项目内安装：

```text
your-project/.claude/skills/llm-cost-reconciliation/SKILL.md
```

不显示时重启 Claude Code 或新开会话，用 `/llm-cost-reconciliation` 调用，或直接说「分析 12-01 到 12-07 的供应商费用差异」。

依赖：Python 3.9+；读 xlsx 需要 `openpyxl`（读 .xls 需要 `xlrd`）。CSV/JSON 只用标准库。

## 2. 连接 Doris

Doris 兼容 MySQL 协议，两种方式都行：

- **MCP**：按 `config/database-mcp.example.json` 配置只读 Doris MCP。启动命令以所用 MCP 实现（如 Apache Doris 社区的 `doris-mcp-server`）的官方说明为准，本包不写死。
- **客户端**：`mysql -h <FE> -P 9030 -u <readonly> -p <db>` 直接执行 `sql/` 下的文件。

权限要求：

| 用途 | 权限 |
|---|---|
| 业务表 | 只读 `SELECT` |
| scratch 库 | `CREATE/DROP/INSERT`（放中间表 `req_recon` 与供应商暂存表） |
| 生产表 | 禁止 `ALTER/DROP/UPDATE/DELETE` |

凭据只放环境变量或密钥管理：`DORIS_USER`、`DORIS_PASSWORD`、`DORIS_FE_HOST`。

## 3. 首次使用清单

1. 跑 `sql/00_session_setup.sql`：确认版本、`json_extract_*`、`TRY_CAST`、`time_zone`。
2. 跑 `sql/01_schema_inspection.sql`：`SHOW CREATE TABLE` + `DESC`，把结果写进 `references/database-schema.md`。
3. 确认 CDS 普通输入字段名与「是否已扣缓存」（`CDS_INPUT_PATH`、`CDS_INPUT_IS_NET`）。
4. 填 `config/model-cache-family.csv`（哪些模型用 Anthropic/GPT 缓存字段），`confirmed=1`。
5. 填 `config/price-card.csv`（每百万 token 单价、币种、供应商单价），`confirmed=1`。
6. 复制 `config/reconciliation-params.example.json` → `config/reconciliation-params.json`，填库名与账期。
7. 拿到供应商文件后走第 4 节流程。
8. 跑 `sql/02` 量基数，确认匹配率与一对多比例。
9. 小样本试跑（一天、一个模型）核对行数与金额，再跑全期。
10. 出报告，附 SQL 与中间表。

未完成 2–6 的确认项时，`sql/03` 之后的对账结果不可信。

## 4. 供应商文件流程

```bash
python tools/supplier_intake.py register  <file> --register references/supplier-file-register.md \
       --vendor <V> --period <YYYY-MM> --currency <CUR>
python tools/supplier_intake.py inventory <file> --out-dir intake/
# 把 intake/<stem>.questionnaire.md 发给使用者，收齐 12 个问题 + 每列语义
python tools/supplier_intake.py validate-mapping <file> --mapping config/supplier-mapping.json
python tools/supplier_intake.py render <file> --mapping config/supplier-mapping.json \
       --params config/reconciliation-params.json --out-dir out/
```

- `inventory` 只输出统计量与样例，语义栏永远「待确认」。
- `validate-mapping` 未确认即退出码 2，不产出可执行 SQL。
- `render` 产出：暂存 DDL/视图 SQL、无表头的规范化 CSV（26 列固定列序）、Stream Load 脚本。
- 加载后先对「行数 / 金额合计 / token 合计」三项，再谈差异。

详解见 `references/supplier-file-intake.md`。

## 5. 目录

```text
SKILL.md                     主流程与铁律
references/
  doris-notes.md             Doris 方言、表模型、加载、报错
  database-schema.md         字段映射与确认状态
  supplier-file-intake.md    供应商文件闸门 + 十二问 + 提问模板
  supplier-file-register.md  文件台账（哈希、行数、确认留痕）
  token-normalization.md     三源 token 归一
  cost-attribution.md        归因分类与优先级
  disconnect-and-retry.md    断连与重试
  report-template.md         报告结构
sql/
  00_session_setup.sql       会话与函数探针
  01_schema_inspection.sql   结构核对
  02_request_mapping.sql     基数与匹配率
  03_token_comparison.sql    归一 + 逐请求对比
  04_disconnect_analysis.sql 断连分组
  05_cost_reconciliation.sql 金额对账与效应分解
  06_supplier_staging.sql    供应商暂存表 + 类型化视图 + 维度表
  07_attribution_waterfall.sql 互斥归因与残差
tools/
  supplier_intake.py         盘点 / 校验 / 渲染 / 登记
  render_sql.py              SQL 占位符检查与渲染
config/
  supplier-mapping.example.json
  reconciliation-params.example.json
  model-cache-family.example.csv
  price-card.example.csv
  database-mcp.example.json
tests/
  fixtures/                  合成测试数据（非真实供应商数据）
  run_tests.sh               自测脚本
```

## 6. SQL 参数

SQL 里的 `<TOKEN>` 由工具渲染，不允许手工留空跑：

```bash
python tools/render_sql.py check sql/*.sql
python tools/render_sql.py params sql/03_token_comparison.sql -o params.json
python tools/render_sql.py render sql/03_token_comparison.sql --params config/reconciliation-params.json -o out/03.sql
```

渲染器遇到未填参数或 `REPLACE_WITH` 会阻断退出。

## 7. 安全

- 只读账号；不查 prompt/completion 正文、密钥、请求头。
- 明细导出加 `LIMIT`，单次不超过 5 万行。
- 不把凭据写进 SQL、配置、报告或 Git。
- 供应商文件含商业数据，落表后按各自的数据分级管理；台账只记哈希与统计量。

## 8. 已验证与未验证

- 已自测：文件盘点、映射阻断、渲染（含 06 暂存 SQL）、台账防重、SQL 占位符渲染（`tests/run_tests.sh`）。
- **未实机验证**：`sql/00`–`07` 未在真实 Doris 集群执行过。首次使用务必先跑 `sql/00` 的探针，确认函数与版本行为；`TRY_CAST`、`BUCKETS AUTO`、`json_extract_largeint` 需 2.0+。
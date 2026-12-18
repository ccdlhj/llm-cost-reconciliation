# Doris 方言与执行约定

本文只写 Doris（Apache Doris，MySQL 协议）下的取数与对账约定。所有 SQL 均按 Doris 2.x 语法编写；版本差异以 `sql/00_session_setup.sql` 的探针结果为准。

## 0. 版本与能力探针

```sql
SELECT VERSION();                                    -- 2.0.x / 2.1.x / 3.0.x
SHOW CREATE TABLE <CDS_DB>.request_logs;             -- 表模型、分区、分桶、列类型
DESC <CDS_DB>.request_logs;
SELECT COUNT(*) FROM information_schema.columns
 WHERE table_schema = '<CDS_DB>' AND table_name = 'request_logs';
```

需要单独确认的三个能力点（各写一条探针，结果决定后续取数写法）：

| 能力 | 探针 | 用途 |
|---|---|---|
| JSON 函数 | `SELECT json_extract_string('{"a":"b"}', '$.a');` | 取 `metadata` / `usage` / `other` 内的字段 |
| JSON 列类型 | `SELECT DATA_TYPE FROM information_schema.columns WHERE table_schema='<CDS_DB>' AND table_name='request_logs' AND column_name IN ('metadata','usage');` | `JSON` 列与 `STRING` 列都可直接传参给 JSON 函数，但返回引号行为需实测 |
| 时区 | `SET time_zone='Asia/Shanghai'; SELECT NOW();` | `NOW()`、`FROM_UNIXTIME()` 受影响；`DATETIME` 原值不受影响 |

## 1. JSON 取值

Doris 三组等价函数，本项目统一用 `json_extract_*` 显式类型版，避免隐式转换与引号污染：

```sql
json_extract_string(metadata, '$.newapi_request_id')   -- VARCHAR，无外层引号
json_extract_int(usage,    '$.cache_read_input_usage')  -- INT
json_extract_largeint(usage, '$.output_usage')          -- BIGINT，token 量大时用
json_extract_double(usage, '$.cost')                    -- 仅用于比率，不用于金额
```

要点：

- 老写法 `JSON_EXTRACT(...)` 返回**带引号的 JSON 文本**，`"abc"` 会被当成值的一部分参与 join。历史脚本里用 `replace(JSON_EXTRACT(...), '"', '')` 绕开就是这个问题。改用 `json_extract_string` 即可，不要再用 `replace` 削引号——它会连字符串内部的引号一起削掉。
- `get_json_string` / `get_json_int` 是同一实现的别名，行为一致；混用不会报错，但不要在同一套 SQL 里两种都写，便于复核。
- 字段不存在与字段为 `null`：两者通常都返回 `NULL`。要区分「未上报」和「上报为 0」，必须用 `IS NULL` 判断原始 JSON，不能靠 `COALESCE(...,0)` 抹平。
- key 不存在时 `json_extract_int` 返回 `NULL` 而不是 0 —— 这是本项目「未知 ≠ 0」原则在 SQL 层的落点。

## 2. 金额与 DECIMAL

- 金额统一 `DECIMALV3(23,12)`（与 `request_logs.cost_prec12 / actual_cost_prec12` 对齐），中间结果不截断，只在展示层 `ROUND(x, 2)`。
- 禁止 `DOUBLE/FLOAT` 参与金额加总；`SUM(DOUBLE)` 的尾差会让分项对不上账。
- 从 JSON/文件读入的金额先 `CAST(... AS DECIMALV3(23,12))`，转换失败（含空串、`N/A`、千分位逗号）在 Doris 里会报错而不是静默变 0；清洗放在 staging 层，用 `NULLIF` + 显式 `REGEXP` 校验，别在原表上硬转。
- `SUM(NULL)` 结果为 `NULL`：合计列必须 `SUM(COALESCE(x, 0))`，但「缺失行数」要单独计数，不能用 0 填充掩盖。
- 溢出报错（`Out of range` / `Decimal overflow`）通常是目标列整数位不足，不是数据错。

## 3. 时间与分区裁剪

- 时间过滤写成**字面量区间**，不要写成 `DATE(created_at) = '2026-12-01'` 或 `created_at >= (SELECT ...)`：前者让分区裁剪失效，后者在 Doris 里通常无法下推，会全表扫描。
- 推荐写法：`created_at >= '<START_TS>' AND created_at < '<END_TS>'`，半开区间，避免跨天重复计数。
- `DATE_TRUNC(created_at, 'hour')` 按小时聚合；`HOUR(created_at)` 只取小时数（跨天会混），对账按天/按小时都用 `DATE_TRUNC`。
- `DATETIME` 是「无时区」的字面值。ETL 若写入 UTC，与供应商文件的本地时间直接比会整体偏移 8 小时；这类偏移只能靠 `references/database-schema.md` 的确认结论处理，不能猜。
- 账期边界：供应商「按天出账」通常指其自有账期（如 UTC 日），跨系统对账必须以确认后的账期口径切分，并在报告里写明。

## 3.5 类型转换与视图

- `TRY_CAST(x AS T)` 转换失败返回 `NULL`，是 staging → 类型化视图的标准写法；需 Doris 2.0+。1.2 及更早版本没有，用 `CAST` + 前置 `REGEXP`: `CAST(CASE WHEN x REGEXP '^-?[0-9]+$' THEN x END AS BIGINT)`。
- `CREATE OR REPLACE VIEW` 在部分版本不可用；本项目统一 `DROP VIEW IF EXISTS` + `CREATE VIEW`，可跨版本执行。
- 视图里不要做 `COALESCE(x, 0)` 把缺失抹成 0：金额会虚增，差值会被吞。缺失就保留 `NULL`，统计时单独计「缺失行数」。

## 4. 连接与基数

- 30+ 位请求 ID 一律按字符串处理。`CAST(id AS BIGINT)` 会溢出或丢精度，`JOIN` 结果出现大量错配。两边统一 `UPPER(TRIM(x))` 后再 join（部分链路会有首尾空格或大小写差异）。
- 先量基数再 join：

```sql
SELECT COUNT(*) AS rows, COUNT(DISTINCT k) AS uniq, COUNT(*) - COUNT(DISTINCT k) AS excess FROM t;
```

- Doris 支持 `FULL OUTER JOIN`，但仅限等值条件，混合非等值条件时容易报错或走低效计划。诊断类「双侧独有」集合用左连接 + 反连接 `UNION ALL` 拼，结果更可控：

```sql
SELECT ... FROM a LEFT JOIN b ON ... WHERE b.k IS NULL
UNION ALL
SELECT ... FROM b LEFT JOIN a ON ... WHERE a.k IS NULL;
```

- `COUNT(DISTINCT a, b)` 不要用：Doris 支持有限且易踩坑，需要多列去重时用 `COUNT(DISTINCT CONCAT(a, '|', b))` 或先做子查询去重。

## 5. 表模型与暂存表

| 模型 | 语义 | 本项目用途 |
|---|---|---|
| DUPLICATE KEY | 只追加，不去重 | 原始日志、一次性快照 |
| UNIQUE KEY | 按 key 覆盖（MERGE ON WRITE） | 供应商文件暂存：`(batch_id, row_no)` 做 key，同一文件重载可幂等覆盖 |
| AGGREGATE KEY | 按 key 预聚合 | 不用于原始数据，会掩盖重复计费 |

- 暂存表所有列建成 `VARCHAR`，保留原始文本；类型转换放到视图里，转换失败能定位到具体行与列。这是「保留原值、不静默修复」的落地方式。
- 建表必须带 `DISTRIBUTED BY HASH(...) BUCKETS ...`；小文件试跑用 `PROPERTIES("replication_num" = "1")`，生产副本数按集群规范，不要照抄。
- UNIQUE KEY 表启用 `"enable_unique_key_merge_on_write" = "true"` 才能保证读到最新覆盖结果（旧版本默认关闭）。
- 幂等靠两个东西：表 key + Stream Load 的 `label`。`label` 用 `文件哈希前 32 位 + 批次`，同 label 重载会被 Doris 拒绝，避免一个文件被灌两遍。

## 6. 加载方式

| 方式 | 适用 | 注意 |
|---|---|---|
| Stream Load（HTTP） | 单文件 CSV/JSON，几十 MB 到 GB | `format: csv`、`column_separator`、`columns` 必须与表列顺序对齐；`strict_mode: true` 让坏行显式失败 |
| `INSERT INTO ... VALUES` | 小文件、人工核对 | 逐行写，量大不可用 |
| `INSERT INTO ... SELECT` | 库内搬运/视图落表 | 不涉及外部文件 |
| Broker/Routine Load | 长期通道 | 供应商是「每次单独文件」，不适用 |

Stream Load 命令模板（凭据走环境变量，不落盘）：

```bash
curl --location-trusted -u "$DORIS_USER:$DORIS_PASSWORD" \
  -H "label:sup_$(sha256sum "$FILE" | cut -c1-32)" \
  -H "format: csv" -H "column_separator:," -H "strict_mode: true" \
  -H "columns: <按暂存表列顺序>" \
  -T "$FILE" "http://$DORIS_FE_HOST:8030/api/<DB>/<TABLE>/_stream_load"
```

加载后用 `SHOW LOAD WHERE LABEL = '<label>'` 核对 `State=FINISHED`、`NumberLoadedRows` 与文件行数一致、`ErrorURL` 为空。

## 7. 只读与安全

- 对账账号只授 `SELECT`，以及本项目专用 scratch 库的 `CREATE/DROP/INSERT`（用于暂存与中间结果）。不授 `ALTER`、`DROP` 生产表权限。
- 会话级设置允许：`SET query_timeout`、`SET time_zone`、`SET exec_mem_limit`。这些不影响数据。
- 大表加 hints 控制资源：`SELECT /*+ SET_VAR(query_timeout = 1800, exec_mem_limit = 8589934592) */ ...`。
- 不查 `prompt` / `completion` 正文；`metadata` 只取需要的 key，不要整列导出。
- 查询结果导出前先 `LIMIT`；明细行数上限按单次 5 万行控制，超出走分页或落中间表。

## 8. 常见报错对照

| 报错 | 常见原因 | 处理 |
|---|---|---|
| `Unknown column 'x'` | 列名/大小写/库名不对，或 JSON 路径写成列名 | `DESC` 核对；JSON 用 `json_extract_*` |
| `Out of range` / decimal overflow | 目标列整数位不足（如 `DECIMAL(13,2)` 存 1e12） | 改 `DECIMALV3(23,12)` |
| `errCode = 2, detailMessage = ...` | 语法或函数不存在（版本差异） | 用 00 探针确认函数；老版本换 `get_json_*` |
| `Failed to parse json string` | 该列为空串/非 JSON | `WHERE LENGTH(col) > 2` 或清洗后再解析 |
| Stream Load `too many filtered rows` | `strict_mode` 下坏行超阈值 | 看 `ErrorURL` 定位行，先修文件或映射 |
| join 结果行数暴涨 | 一侧 key 重复（重试/多计费行） | 先量基数，按 `references/disconnect-and-retry.md` 去重 |
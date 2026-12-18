# 数据库结构映射（Doris）

状态标记：`已确认` / `来自历史取数，需 DESC 复核` / `待确认`。
**待确认项填不出就不许跑对应 SQL**；本文件不是猜测草稿，是确认记录。

## 环境

- 数据库引擎：Apache Doris（MySQL 协议）
- 版本：待确认（`SELECT VERSION();` 结果填这里）
- 时区：待确认（库内 `DATETIME` 存 UTC 还是 +08:00；会话 `time_zone` 设置见 `sql/00_session_setup.sql`）
- 对账币种：待确认（同一份报告只允许一种展示币种，其他币种按确认汇率换算并注明汇率日期）
- 供应商暂存库/表：待确认（默认建议 `<SUPPLIER_DB>.sup_raw`，见 `sql/06_supplier_staging.sql`）
- 供应商账期口径：待确认（Q9）

## CDS：`<CDS_DB>.request_logs`

| 项目 | 值 | 状态 |
|---|---|---|
| 表模型 / 分区键 |  | 待确认（`SHOW CREATE TABLE`） |
| 请求主键 | `request_id`（VARCHAR，30+ 位） | 来自历史取数，需 DESC 复核 |
| 时间列 | `created_at`（DATETIME） | 来自历史取数，需 DESC 复核 |
| 模型列 | `model` | 来自历史取数，需 DESC 复核 |
| 渠道列 | `channel_id` | 来自历史取数，需 DESC 复核 |
| 状态列 | `status`（历史口径 `status = 1` 视为成功终态） | 语义待确认 |
| 断连标记 | `client_disconnect`（BOOLEAN / TINYINT，TRUE=断开，NULL=未知） | 来自历史取数，需 DESC 复核 |
| 元数据列 | `metadata`（JSON/STRING） | 来自历史取数，需 DESC 复核 |
| New API 请求 ID 路径 | `metadata.newapi_request_id`（取值需 `json_extract_string`） | 来自历史取数，需 DESC 复核 |
| 用量列 | `usage`（JSON/STRING） | 来自历史取数，需 DESC 复核 |
| 普通输入路径 | `<CDS_INPUT_PATH>` | **待确认**（字段名与是否含缓存都要确认） |
| 输出路径 | `<CDS_OUTPUT_PATH>` | **待确认** |
| 缓存读取路径 | `usage.cache_read_input_usage` | 来自历史取数，需 DESC 复核 |
| Anthropic 5m 写 | `usage.ephemeral_5m_input_usage` | 来自历史取数，需 DESC 复核 |
| Anthropic 1h 写 | `usage.ephemeral_1h_input_usage` | 来自历史取数，需 DESC 复核 |
| GPT 30m 写 | `usage.cache_write_30m_input_usage` | 待确认（是否存在于当前版本） |
| GPT 12h 写 | `usage.cache_write_12h_input_usage` | 待确认 |
| 对客计费金额 | `cost`（列注释：消耗金额（折前）） | 来自字段注释，需复核 |
| 采购成本 | `actual_cost`（列注释：底层实际执行模型消耗采购成本） | 来自字段注释，需复核 |
| 高精度金额 | `cost_prec12`、`actual_cost_prec12`（`DECIMALV3(23,12)`） | 来自历史取数，需 DESC 复核 |
| 币种列 | 待确认（若库内无币种列，则全库统一币种需使用者确认） | 待确认 |

> 关键口径：**与供应商对账比的是 `actual_cost`（采购成本）；`cost` 是对客计费，用来算毛利，不参与供应商差异归因。** 两者混用会把毛利算成供应商差异。

## New API：`<NEWAPI_DB>.logs`

| 项目 | 值 | 状态 |
|---|---|---|
| 请求 ID | `request_id` | 待确认（类型/长度） |
| 上游 ID | `upstream_request_id` | 待确认（类型/长度，是否与供应商请求 ID 同源） |
| 时间列 | 待确认（`created_at`？） | 待确认 |
| 模型 / 渠道 | 待确认 | 待确认 |
| `prompt_tokens` | 含缓存读取与缓存写入的毛值 | 来自历史取数，需 DESC 复核 |
| `completion_tokens` | 输出 | 来自历史取数，需 DESC 复核 |
| `other` 列类型 | JSON 还是 STRING | 待确认（`information_schema.columns`） |
| `other.cache_tokens` | 缓存读取 | 来自历史取数，需 DESC 复核 |
| `other.cache_creation_tokens_5m` | Anthropic 5m 写 | 来自历史取数，需 DESC 复核 |
| `other.cache_creation_tokens_1h` | Anthropic 1h 写 | 来自历史取数，需 DESC 复核 |
| `other.cache_creation_tokens` | GPT 缓存写（**不含**缓存读取） | 来自历史取数，需 DESC 复核 |
| 状态列 | 待确认（取值含义） | 待确认 |
| 费用列 | 待确认（New API 侧若有 amount/quota 列，需确认是否可作金额依据） | 待确认 |

## 供应商

每次一个单独文件，无固定 schema：

- 暂存表：`<SUPPLIER_DB>.sup_raw`（固定列，缺列为 NULL）
- 规范化视图：`<SUPPLIER_DB>.v_supplier_rows_normalized`
- 字段映射：`config/supplier-mapping.json`（**由使用者逐列确认，未确认即阻断**）
- 文件台账：`references/supplier-file-register.md`
- 文件级字段说明：不在本文件维护，见台账「本批字段确认记录」

## 维度表

| 表 | 来源 | 确认要求 |
|---|---|---|
| `<CDS_DB>.dim_model_cache_family` | `config/model-cache-family.csv` | 每行 `confirmed=1` 才参与归一 |
| `<CDS_DB>.dim_price_card` | `config/price-card.csv` | 每行 `confirmed=1` 才参与价格效应计算 |

## 连接基数实测（跑完 `sql/02` 填这里）

| 指标 | 数值 | 备注 |
|---|---:|---|
| CDS 请求数 / 去重后 |  |  |
| New API 请求数 / 去重后 |  |  |
| 供应商计费行数 / 去重后 |  |  |
| CDS → New API 匹配数 / 未匹配 |  |  |
| New API → 供应商匹配数 / 未匹配 |  |  |
| 一个 CDS 请求 → 多个 New API 尝试 |  |  |
| 一个 New API 请求 → 多个上游 ID |  |  |
| 供应商独有 ID（CDS 无记录） |  |  |
| 供应商文件是否含请求 ID | 是/否 | 否 → 只能汇总级对账 |

## 已确认的语义决定

| 问题 | 结论 | 依据 | 确认人/时间 |
|---|---|---|---|
| CDS 普通输入是否已扣缓存 | 待确认 | 抽样对照 + 文档 |  |
| 哪些模型用 Anthropic 缓存字段 | 待确认 | `model-cache-family.csv` |  |
| 哪些模型用 GPT 缓存字段 | 待确认 | 同上 |  |
| 供应商账单是否含失败/取消请求 | 待确认 | 供应商 Q2 |  |
| 供应商请求 ID 是否唯一 | 待确认 | `sql/02` 2.6 |  |
| 重试是否分别计费 | 待确认 | 供应商 Q10 + `sql/02` 2.5 |  |
| 供应商金额是否含税/折扣/加价 | 待确认 | 供应商 Q6 |  |
| 供应商金额与发票是否一致 | 待确认 | 供应商 Q12 |  |
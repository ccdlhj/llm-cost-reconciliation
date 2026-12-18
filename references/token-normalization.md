# Token 归一规则（Doris 版）

目标：把三源（CDS / New API / 供应商文件）的 token 变成可比口径，并保留原值。未知就是未知，不得填 0。

## 1. CDS：`request_logs.usage`（JSON）

已知字段（历史取数，需 `DESC` 复核）：

| 字段 | 含义 | Doris 表达式 |
|---|---|---|
| `cache_read_input_usage` | 缓存读取 | `json_extract_largeint(usage, '$.cache_read_input_usage')` |
| `ephemeral_5m_input_usage` | Anthropic 5 分钟缓存写入 | `json_extract_largeint(usage, '$.ephemeral_5m_input_usage')` |
| `ephemeral_1h_input_usage` | Anthropic 1 小时缓存写入 | `json_extract_largeint(usage, '$.ephemeral_1h_input_usage')` |
| `cache_write_30m_input_usage` | GPT 30 分钟缓存写入 | `json_extract_largeint(usage, '$.cache_write_30m_input_usage')` |
| `cache_write_12h_input_usage` | GPT 12 小时缓存写入 | `json_extract_largeint(usage, '$.cache_write_12h_input_usage')` |
| 普通输入 | **字段名待确认** `<CDS_INPUT_PATH>` | `json_extract_largeint(usage, '<CDS_INPUT_PATH>')` |
| 输出 | **字段名待确认** `<CDS_OUTPUT_PATH>` | `json_extract_largeint(usage, '<CDS_OUTPUT_PATH>')` |

CDS 的 GPT 缓存写入：

```sql
CASE
  WHEN cache_write_30m IS NOT NULL OR cache_write_12h IS NOT NULL
    THEN COALESCE(cache_write_30m,0) + COALESCE(cache_write_12h,0)
  ELSE COALESCE(cw5m,0) + COALESCE(cw1h,0)      -- 仅在两个 GPT 字段都 IS NULL 时回退
END
```

判断依据是 `IS NULL`，不是 `> 0`。零和未知是两件事。

**必须先确认**：CDS 的普通输入是「已扣缓存的净值」还是「含缓存的毛值」。确认前不跑归一，`sql/03` 用 `<CDS_INPUT_IS_NET>` 强制显式选择，不允许默认。

## 2. New API：`logs.prompt_tokens` / `other`

| 字段 | 含义 | 说明 |
|---|---|---|
| `prompt_tokens` | 毛输入，含缓存读取与缓存写入 | 直接当普通输入会比 CDS 多出缓存量 |
| `completion_tokens` | 输出 | 是否含思考过程待确认 |
| `other.cache_tokens` | 缓存读取 | |
| `other.cache_creation_tokens_5m` | Anthropic 5m 写 | |
| `other.cache_creation_tokens_1h` | Anthropic 1h 写 | |
| `other.cache_creation_tokens` | GPT 缓存写，**不含**缓存读取 | 不要和 `cache_tokens` 相加去当写入 |

归一：

```sql
-- Anthropic
prompt_tokens - cache_tokens - cache_creation_tokens_5m - cache_creation_tokens_1h
-- GPT
prompt_tokens - cache_tokens - cache_creation_tokens
```

同一行**只能减一种**体系的写入字段。族由 `<CDS_DB>.dim_model_cache_family` 判定（来源 `config/model-cache-family.csv`，须 `confirmed=1`）。匹配不上 → `NULL` + `unconfirmed`，不猜。

## 3. 供应商文件

供应商 token 字段完全按 `config/supplier-mapping.json` 中使用者确认的列取，**不套用 CDS 或 New API 的字段名**。归一视图（`sql/06`）只做两件可确认的事：

1. 类型转换（失败 → `NULL` 并记 `parse_error`）。
2. 按 `<SUPPLIER_INPUT_IS_NET>` 决定是否从输入里扣缓存。

若供应商口径是「按千 token 计数」「输入含输出」这类特殊规则，只能在映射里写成已确认的换算，并在报告中注明换算公式。

## 4. 已知的三类口径陷阱

| 陷阱 | 表现 | 处理 |
|---|---|---|
| 输入双扣缓存 | CDS 普通输入已是净值，脚本又减了一次缓存 → 出现负数或输入远小于供应商 | 确认 `<CDS_INPUT_IS_NET>`；异常行打 `CDS_INPUT_NEGATIVE` |
| 输出含思考过程 | 供应商/网关输出 token 明显高于平台（曾观测到 2.8 倍中位倍率），且耗时更长 | 属口径差异，不直接判为多收费；在报告里单列「语义差异」 |
| 缓存按请求丢失 | 同一批请求在一侧记了缓存读写，另一侧全 0（流式导出常见） | 逐请求比对，定位到「仅一侧有记录」的集合，不按比例摊 |

## 5. 归一输出列（`sql/03` 与视图的契约）

- `normal_input_tokens`（净值）
- `output_tokens`
- `cache_read_tokens`
- `cache_write_5m_tokens`
- `cache_write_1h_tokens`
- `gpt_cache_write_tokens`
- `cache_family`（`anthropic` / `gpt` / `none` / `unconfirmed`）
- `parse_error`（转换失败列名，`|` 分隔）
- 原始值：`raw_input`、`prompt_tokens`、`input_tokens_raw` 等原样保留

## 6. 校验清单（不合格不进金额归因）

- `normal_input < 0`
- `cache_read + cache_write > 输入毛值`
- `cache_family = unconfirmed`
- 同一行 GPT 与 Anthropic 写字段同时非零
- `usage` / `other` 为空或整列缺失
- 供应商列整列为空但映射声明为必填

任何一项命中，该行标记后单独统计金额，**不并入主差值**。报告里给出「已归一覆盖行数 / 总行数」。
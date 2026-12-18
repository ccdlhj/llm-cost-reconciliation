-- 03_token_comparison.sql
-- 目的：CDS / New API / 供应商 三源 token 归一与逐请求对比。
-- 前置：02 已量过基数；06 已建 v_supplier_rows_normalized；dim_model_cache_family 已载入并在配置里标记 confirmed。
-- 参数：<CDS_DB> <NEWAPI_DB> <SUPPLIER_DB> <START_TS> <END_TS>
--       <CDS_INPUT_PATH> <CDS_OUTPUT_PATH>       -- usage 内普通输入/输出的 JSON 路径，DESC + 抽样确认
--       <CDS_INPUT_IS_NET>                       -- true=CDS 普通输入已扣缓存；false=含缓存（毛值）
-- 口径：未知 ≠ 0。任何无法确定缓存族的行输出 NULL 并打 family_unconfirmed 标记，不参与差值合计。

-- ============================================================
-- 3.1 CDS 侧总量
-- ============================================================
WITH cds AS (
  SELECT
    r.request_id,
    UPPER(TRIM(json_extract_string(r.metadata, '$.newapi_request_id'))) AS newapi_id,
    r.model,
    COALESCE(f.cache_family, 'unconfirmed') AS cache_family,
    json_extract_largeint(r.usage, '<CDS_INPUT_PATH>')                     AS raw_input_raw,
    json_extract_largeint(r.usage, '<CDS_OUTPUT_PATH>')                    AS output_raw,
    json_extract_largeint(r.usage, '$.cache_read_input_usage')             AS cache_read_raw,
    json_extract_largeint(r.usage, '$.ephemeral_5m_input_usage')           AS cw5m_raw,
    json_extract_largeint(r.usage, '$.ephemeral_1h_input_usage')           AS cw1h_raw,
    json_extract_largeint(r.usage, '$.cache_write_30m_input_usage')        AS gpt_cw30m_raw,
    json_extract_largeint(r.usage, '$.cache_write_12h_input_usage')        AS gpt_cw12h_raw
  FROM <CDS_DB>.request_logs r
  LEFT JOIN <CDS_DB>.dim_model_cache_family f
         ON UPPER(TRIM(r.model)) = UPPER(TRIM(f.model))
  WHERE r.created_at >= '<START_TS>' AND r.created_at < '<END_TS>'
    AND r.status = 1
),
cds_norm AS (
  SELECT
    *,
    -- GPT 缓存写入：两个 GPT 专用字段任一非 NULL 即视为 GPT 口径（NULL 与 0 不同，不能用 > 0 判断）
    CASE
      WHEN gpt_cw30m_raw IS NOT NULL OR gpt_cw12h_raw IS NOT NULL
        THEN COALESCE(gpt_cw30m_raw, 0) + COALESCE(gpt_cw12h_raw, 0)
      WHEN gpt_cw30m_raw IS NULL AND gpt_cw12h_raw IS NULL
        THEN COALESCE(cw5m_raw, 0) + COALESCE(cw1h_raw, 0)
    END AS cache_write_total,
    CASE WHEN cache_family = 'gpt' THEN 1 ELSE 0 END AS is_gpt,
    CASE WHEN cache_family = 'anthropic' THEN 1 ELSE 0 END AS is_anthropic
  FROM cds
)
SELECT
  cache_family,
  COUNT(*)                                                             AS cds_requests,
  SUM(COALESCE(raw_input_raw, 0))                                      AS raw_input_tokens,
  SUM(COALESCE(cache_read_raw, 0))                                     AS cache_read_tokens,
  SUM(COALESCE(cw5m_raw, 0))                                           AS cache_write_5m_tokens,
  SUM(COALESCE(cw1h_raw, 0))                                           AS cache_write_1h_tokens,
  SUM(COALESCE(cache_write_total, 0))                                  AS cache_write_total_tokens,
  SUM(COALESCE(output_raw, 0))                                         AS output_tokens,
  SUM(CASE WHEN raw_input_raw IS NULL THEN 1 ELSE 0 END)               AS rows_missing_input,
  SUM(CASE WHEN raw_input_raw IS NOT NULL AND cache_read_raw IS NOT NULL
            AND raw_input_raw < cache_read_raw THEN 1 ELSE 0 END)       AS rows_cache_gt_input
FROM cds_norm
GROUP BY cache_family;

-- ============================================================
-- 3.2 New API 侧总量
-- ============================================================
WITH nai AS (
  SELECT
    l.request_id,
    l.upstream_request_id,
    l.model,
    COALESCE(f.cache_family, 'unconfirmed')                    AS cache_family,
    CAST(l.prompt_tokens AS BIGINT)                            AS prompt_tokens,
    CAST(l.completion_tokens AS BIGINT)                        AS completion_tokens,
    json_extract_largeint(l.other, '$.cache_tokens')            AS cache_read_raw,
    json_extract_largeint(l.other, '$.cache_creation_tokens_5m') AS cw5m_raw,
    json_extract_largeint(l.other, '$.cache_creation_tokens_1h') AS cw1h_raw,
    json_extract_largeint(l.other, '$.cache_creation_tokens')    AS gpt_cw_raw
  FROM <NEWAPI_DB>.logs l
  LEFT JOIN <CDS_DB>.dim_model_cache_family f
         ON UPPER(TRIM(l.model)) = UPPER(TRIM(f.model))
  WHERE l.created_at >= '<START_TS>' AND l.created_at < '<END_TS>'
)
SELECT
  cache_family,
  COUNT(*)                                                       AS newapi_requests,
  SUM(COALESCE(prompt_tokens, 0))                                AS prompt_tokens_gross,
  SUM(COALESCE(cache_read_raw, 0))                               AS cache_read_tokens,
  SUM(COALESCE(cw5m_raw, 0))                                     AS cache_write_5m_tokens,
  SUM(COALESCE(cw1h_raw, 0))                                     AS cache_write_1h_tokens,
  SUM(COALESCE(gpt_cw_raw, 0))                                   AS gpt_cache_write_tokens,
  SUM(COALESCE(completion_tokens, 0))                            AS output_tokens,
  SUM(CASE WHEN cache_family = 'unconfirmed' THEN 1 ELSE 0 END)  AS rows_unconfirmed_family
FROM nai
GROUP BY cache_family;

-- ============================================================
-- 3.3 供应商侧总量（来自 06 的规范化视图）
-- ============================================================
SELECT
  cache_family,
  COUNT(*)                                    AS supplier_rows,
  SUM(COALESCE(normal_input_tokens, 0))       AS normal_input_tokens,
  SUM(COALESCE(cache_read_tokens, 0))         AS cache_read_tokens,
  SUM(COALESCE(cache_write_5m_tokens, 0))     AS cache_write_5m_tokens,
  SUM(COALESCE(cache_write_1h_tokens, 0))     AS cache_write_1h_tokens,
  SUM(COALESCE(gpt_cache_write_tokens, 0))    AS gpt_cache_write_tokens,
  SUM(COALESCE(output_tokens, 0))             AS output_tokens,
  SUM(CASE WHEN parse_error IS NOT NULL AND parse_error <> '' THEN 1 ELSE 0 END) AS rows_parse_error
FROM <SUPPLIER_DB>.v_supplier_rows_normalized
GROUP BY cache_family;

-- ============================================================
-- 3.4 请求级逐条对比（CDS 请求为基准，汇总其 New API 尝试与供应商计费行）
-- ============================================================
WITH cds AS (
  SELECT
    r.request_id                                                AS cds_request_id,
    UPPER(TRIM(json_extract_string(r.metadata, '$.newapi_request_id'))) AS newapi_id,
    r.model, r.channel_id, r.created_at,
    COALESCE(f.cache_family, 'unconfirmed')                     AS cache_family,
    json_extract_largeint(r.usage, '<CDS_INPUT_PATH>')           AS raw_input_raw,
    json_extract_largeint(r.usage, '<CDS_OUTPUT_PATH>')          AS output_raw,
    json_extract_largeint(r.usage, '$.cache_read_input_usage')   AS cache_read_raw,
    json_extract_largeint(r.usage, '$.ephemeral_5m_input_usage') AS cw5m_raw,
    json_extract_largeint(r.usage, '$.ephemeral_1h_input_usage') AS cw1h_raw,
    json_extract_largeint(r.usage, '$.cache_write_30m_input_usage') AS gpt_cw30m_raw,
    json_extract_largeint(r.usage, '$.cache_write_12h_input_usage') AS gpt_cw12h_raw,
    CAST(r.actual_cost AS DECIMALV3(23,12))                      AS cds_actual_cost,
    CAST(r.cost        AS DECIMALV3(23,12))                      AS cds_list_cost,
    r.client_disconnect, r.status
  FROM <CDS_DB>.request_logs r
  LEFT JOIN <CDS_DB>.dim_model_cache_family f
         ON UPPER(TRIM(r.model)) = UPPER(TRIM(f.model))
  WHERE r.created_at >= '<START_TS>' AND r.created_at < '<END_TS>'
    AND r.status = 1
),
cds_norm AS (
  SELECT
    *,
    CASE
      WHEN gpt_cw30m_raw IS NOT NULL OR gpt_cw12h_raw IS NOT NULL
        THEN COALESCE(gpt_cw30m_raw, 0) + COALESCE(gpt_cw12h_raw, 0)
      ELSE COALESCE(cw5m_raw, 0) + COALESCE(cw1h_raw, 0)
    END AS cache_write_total
  FROM cds
),
cds_final AS (
  SELECT
    cds_request_id, newapi_id, model, channel_id, created_at, cache_family, client_disconnect,
    COALESCE(output_raw, 0)                                     AS cds_output,
    COALESCE(cache_read_raw, 0)                                 AS cds_cache_read,
    COALESCE(cw5m_raw, 0)                                       AS cds_cw5m,
    COALESCE(cw1h_raw, 0)                                       AS cds_cw1h,
    CASE WHEN cache_family = 'gpt' THEN cache_write_total ELSE 0 END AS cds_gpt_cw,
    CASE
      WHEN '<CDS_INPUT_IS_NET>' = 'true' THEN raw_input_raw
      ELSE raw_input_raw - COALESCE(cache_read_raw, 0) - cache_write_total
    END                                                          AS cds_normal_input,
    cds_actual_cost, cds_list_cost,
    CASE WHEN raw_input_raw IS NULL THEN 'input_missing' END     AS cds_flag
  FROM cds_norm
),
nai AS (
  SELECT
    UPPER(TRIM(l.request_id))                                    AS newapi_id,
    UPPER(TRIM(l.upstream_request_id))                           AS supplier_id,
    l.model,
    COALESCE(f.cache_family, 'unconfirmed')                      AS cache_family,
    CAST(l.prompt_tokens AS BIGINT)                              AS prompt_tokens,
    CAST(l.completion_tokens AS BIGINT)                          AS completion_tokens,
    json_extract_largeint(l.other, '$.cache_tokens')              AS cache_read_raw,
    json_extract_largeint(l.other, '$.cache_creation_tokens_5m')  AS cw5m_raw,
    json_extract_largeint(l.other, '$.cache_creation_tokens_1h')  AS cw1h_raw,
    json_extract_largeint(l.other, '$.cache_creation_tokens')     AS gpt_cw_raw
  FROM <NEWAPI_DB>.logs l
  LEFT JOIN <CDS_DB>.dim_model_cache_family f
         ON UPPER(TRIM(l.model)) = UPPER(TRIM(f.model))
  WHERE l.created_at >= '<START_TS>' AND l.created_at < '<END_TS>'
),
nai_norm AS (
  SELECT
    newapi_id, supplier_id, model, cache_family, prompt_tokens, completion_tokens,
    COALESCE(cache_read_raw, 0)                                  AS n_cache_read,
    COALESCE(cw5m_raw, 0)                                        AS n_cw5m,
    COALESCE(cw1h_raw, 0)                                        AS n_cw1h,
    COALESCE(gpt_cw_raw, 0)                                      AS n_gpt_cw,
    CASE
      WHEN cache_family = 'anthropic'
        THEN prompt_tokens - COALESCE(cache_read_raw, 0) - COALESCE(cw5m_raw, 0) - COALESCE(cw1h_raw, 0)
      WHEN cache_family = 'gpt'
        THEN prompt_tokens - COALESCE(cache_read_raw, 0) - COALESCE(gpt_cw_raw, 0)
      ELSE NULL
    END                                                          AS n_normal_input
  FROM nai
),
sup AS (
  SELECT
    UPPER(TRIM(supplier_request_id))                            AS supplier_id,
    billing_row_id,
    cache_family,
    normal_input_tokens, output_tokens, cache_read_tokens,
    cache_write_5m_tokens, cache_write_1h_tokens, gpt_cache_write_tokens,
    cost_total, currency, parse_error
  FROM <SUPPLIER_DB>.v_supplier_rows_normalized
),
-- 供应商计费行去重：同一 billing_row_id 只保留一行（重复行计入 07 的重复计费）
sup_dedup AS (
  SELECT * FROM (
    SELECT s.*, ROW_NUMBER() OVER (PARTITION BY s.billing_row_id ORDER BY s.supplier_id) AS rn
    FROM sup s
    WHERE s.billing_row_id IS NOT NULL AND s.billing_row_id <> ''
  ) t WHERE rn = 1
),
-- 尝试级：CDS 请求 × New API 尝试 × 供应商计费行
attempt AS (
  SELECT
    cf.cds_request_id, cf.model, cf.channel_id, cf.created_at, cf.cache_family, cf.client_disconnect,
    cf.cds_normal_input, cf.cds_output, cf.cds_cache_read, cf.cds_cw5m, cf.cds_cw1h, cf.cds_gpt_cw,
    cf.cds_actual_cost, cf.cds_list_cost,
    nn.newapi_id, nn.supplier_id,
    nn.prompt_tokens, nn.completion_tokens, nn.n_normal_input,
    nn.n_cache_read, nn.n_cw5m, nn.n_cw1h, nn.n_gpt_cw,
    sd.billing_row_id, sd.normal_input_tokens AS s_normal_input, sd.output_tokens AS s_output,
    sd.cache_read_tokens AS s_cache_read, sd.cache_write_5m_tokens AS s_cw5m,
    sd.cache_write_1h_tokens AS s_cw1h, sd.gpt_cache_write_tokens AS s_gpt_cw,
    sd.cost_total AS s_cost, sd.currency AS s_currency, sd.parse_error AS s_parse_error
  FROM cds_final cf
  LEFT JOIN nai_norm nn ON cf.newapi_id = nn.newapi_id
  LEFT JOIN sup_dedup sd ON nn.supplier_id = sd.supplier_id
),
req AS (
  SELECT
    cds_request_id,
    MAX(model) AS model,
    MAX(channel_id) AS channel_id,
    MIN(created_at) AS created_at,
    MAX(cache_family) AS cache_family,
    MAX(client_disconnect) AS client_disconnect,
    MAX(cds_normal_input) AS cds_normal_input,
    MAX(cds_output) AS cds_output,
    MAX(cds_cache_read) AS cds_cache_read,
    MAX(cds_cw5m) AS cds_cw5m,
    MAX(cds_cw1h) AS cds_cw1h,
    MAX(cds_gpt_cw) AS cds_gpt_cw,
    MAX(cds_actual_cost) AS cds_actual_cost,
    MAX(cds_list_cost) AS cds_list_cost,
    COUNT(DISTINCT newapi_id) AS newapi_attempts,
    COUNT(DISTINCT supplier_id) AS supplier_calls,
    COUNT(billing_row_id) AS supplier_billing_rows,
    SUM(n_normal_input) AS n_normal_input,
    SUM(completion_tokens) AS n_output,
    SUM(n_cache_read) AS n_cache_read,
    SUM(n_cw5m) AS n_cw5m,
    SUM(n_cw1h) AS n_cw1h,
    SUM(n_gpt_cw) AS n_gpt_cw,
    SUM(s_normal_input) AS s_normal_input,
    SUM(s_output) AS s_output,
    SUM(s_cache_read) AS s_cache_read,
    SUM(s_cw5m) AS s_cw5m,
    SUM(s_cw1h) AS s_cw1h,
    SUM(s_gpt_cw) AS s_gpt_cw,
    SUM(s_cost) AS s_cost
  FROM attempt
  GROUP BY cds_request_id
)
SELECT
  cds_request_id, model, channel_id, created_at, cache_family, client_disconnect,
  newapi_attempts, supplier_calls, supplier_billing_rows,
  cds_normal_input, n_normal_input, s_normal_input,
  cds_normal_input - s_normal_input AS d_normal_input,
  cds_output,  n_output,  s_output,  cds_output  - s_output  AS d_output,
  cds_cache_read, n_cache_read, s_cache_read, cds_cache_read - s_cache_read AS d_cache_read,
  cds_cw5m, n_cw5m, s_cw5m, cds_cw5m - s_cw5m AS d_cw5m,
  cds_cw1h, n_cw1h, s_cw1h, cds_cw1h - s_cw1h AS d_cw1h,
  cds_gpt_cw, n_gpt_cw, s_gpt_cw, cds_gpt_cw - s_gpt_cw AS d_gpt_cw,
  CASE
    WHEN cache_family = 'unconfirmed' THEN 'FAMILY_UNCONFIRMED'
    WHEN supplier_billing_rows = 0 THEN 'SUPPLIER_ROW_MISSING'
    WHEN cds_normal_input < 0 THEN 'CDS_INPUT_NEGATIVE'
    WHEN n_normal_input < 0 THEN 'NEWAPI_INPUT_NEGATIVE'
    WHEN cds_normal_input <> s_normal_input OR cds_output <> s_output
      OR cds_cache_read <> s_cache_read THEN 'TOKEN_DIFF'
    ELSE 'OK'
  END AS token_status
FROM req
ORDER BY ABS(COALESCE(d_normal_input, 0)) + ABS(COALESCE(d_output, 0)) + ABS(COALESCE(d_cache_read, 0)) DESC
LIMIT 5000;

-- ============================================================
-- 3.5 归一化异常清单（必须先清干净再做金额归因）
-- ============================================================
WITH cds AS (
  SELECT
    request_id,
    json_extract_largeint(usage, '<CDS_INPUT_PATH>')             AS raw_input_raw,
    json_extract_largeint(usage, '$.cache_read_input_usage')     AS cache_read_raw,
    json_extract_largeint(usage, '$.ephemeral_5m_input_usage')   AS cw5m_raw,
    json_extract_largeint(usage, '$.ephemeral_1h_input_usage')   AS cw1h_raw,
    json_extract_largeint(usage, '$.cache_write_30m_input_usage') AS g30m,
    json_extract_largeint(usage, '$.cache_write_12h_input_usage') AS g12h,
    model
  FROM <CDS_DB>.request_logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>' AND status = 1
)
SELECT
  'negative_normal_input' AS issue, COUNT(*) AS requests
FROM cds
WHERE raw_input_raw IS NOT NULL
  AND raw_input_raw - COALESCE(cache_read_raw,0) - COALESCE(cw5m_raw,0) - COALESCE(cw1h_raw,0) < 0
UNION ALL
SELECT 'cache_read_gt_input', COUNT(*)
FROM cds WHERE raw_input_raw IS NOT NULL AND COALESCE(cache_read_raw,0) > raw_input_raw
UNION ALL
SELECT 'both_family_fields_populated', COUNT(*)
FROM cds
WHERE COALESCE(cw5m_raw,0) + COALESCE(cw1h_raw,0) > 0
  AND COALESCE(g30m,0) + COALESCE(g12h,0) > 0
UNION ALL
SELECT 'input_null', COUNT(*) FROM cds WHERE raw_input_raw IS NULL;
-- ============================================================
-- 3.6 落库（供 04 / 05 / 07 复用，避免三段大查询各写一遍）
-- ============================================================
-- 把 3.4 的最后一条 SELECT 整体包成 CTAS（列名沿用 3.4 的别名）：
--
-- CREATE TABLE <SCRATCH_DB>.req_recon
-- DISTRIBUTED BY HASH(cds_request_id) BUCKETS AUTO
-- PROPERTIES ("replication_num" = "1")
-- AS
-- SELECT ...（3.4 的 SELECT，从 WITH cds AS (...) 一直到 LIMIT 之前，去掉 LIMIT）
-- ;
--
-- 说明：
--  * 3.4 的 LIMIT 5000 只用于人工抽查；落库前必须去掉，否则台账不完整。
--  * 落库后 04/05/07 直接读 req_recon，不再重复计算三源 join。
--  * req_recon 是中间表，跑完报告即可 DROP，不要留在生产库里长期占用。

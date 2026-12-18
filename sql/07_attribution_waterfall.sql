-- 07_attribution_waterfall.sql
-- 目的：把差额一次性、互斥地分配到原因，并给出无法解释的残差。
-- 原则：一条请求只落一个主因（按优先级取第一个命中），金额取该请求的全额差额；
--       因此各类金额相加 = 净差额，不存在同一笔钱被重复归因。
-- 前置：03.4 落库为 <SCRATCH_DB>.req_recon；06 已建规范化视图。
-- 参数：<SCRATCH_DB> <SUPPLIER_DB> <BATCH_ID>

-- 7.1 主因分配（优先级即 CASE 顺序，调整顺序等于调整归因口径，需在报告中写明）
WITH class AS (
  SELECT
    r.*,
    COALESCE(r.cds_actual_cost, 0) - COALESCE(r.s_cost, 0) AS delta,
    CASE
      WHEN r.supplier_billing_rows = 0                                   THEN 'REQUEST_MISSING'
      WHEN r.client_disconnect = TRUE
           AND COALESCE(r.s_cost, 0) > 0
           AND COALESCE(r.cds_output, 0) = 0                             THEN 'DISCONNECT_BILLING'
      WHEN r.newapi_attempts > 1 AND COALESCE(r.s_cost, 0) > 0           THEN 'RETRY_COST'
      WHEN r.cache_family = 'unconfirmed'                                THEN 'MODEL_MAPPING_DIFF'
      WHEN COALESCE(r.cds_normal_input, -1) <> COALESCE(r.s_normal_input, -2)
        OR COALESCE(r.cds_output, -1)       <> COALESCE(r.s_output, -2)
        OR COALESCE(r.cds_cache_read, -1)   <> COALESCE(r.s_cache_read, -2)
        OR COALESCE(r.cds_cw5m, -1)         <> COALESCE(r.s_cw5m, -2)
        OR COALESCE(r.cds_cw1h, -1)         <> COALESCE(r.s_cw1h, -2)     THEN 'TOKEN_DIFF'
      WHEN COALESCE(r.cds_actual_cost, 0) <> COALESCE(r.s_cost, 0)        THEN 'PRICE_DIFF'
      ELSE 'MATCHED'
    END AS primary_cause
  FROM <SCRATCH_DB>.req_recon r
)
SELECT
  primary_cause,
  COUNT(*)                                        AS requests,
  SUM(delta)                                      AS net_delta,
  SUM(ABS(delta))                                 AS gross_abs_delta,
  MIN(delta)                                      AS min_request_delta,
  MAX(delta)                                      AS max_request_delta
FROM class
GROUP BY primary_cause
ORDER BY ABS(SUM(delta)) DESC;

-- 7.2 闭合校验：分类金额合计必须等于净差额，不等说明 CASE 有条件漏写
WITH class AS (
  SELECT
    COALESCE(r.cds_actual_cost, 0) - COALESCE(r.s_cost, 0) AS delta,
    CASE
      WHEN r.supplier_billing_rows = 0 THEN 'REQUEST_MISSING'
      WHEN r.client_disconnect = TRUE AND COALESCE(r.s_cost, 0) > 0 AND COALESCE(r.cds_output, 0) = 0 THEN 'DISCONNECT_BILLING'
      WHEN r.newapi_attempts > 1 AND COALESCE(r.s_cost, 0) > 0 THEN 'RETRY_COST'
      WHEN r.cache_family = 'unconfirmed' THEN 'MODEL_MAPPING_DIFF'
      WHEN COALESCE(r.cds_normal_input, -1) <> COALESCE(r.s_normal_input, -2)
        OR COALESCE(r.cds_output, -1)       <> COALESCE(r.s_output, -2)
        OR COALESCE(r.cds_cache_read, -1)   <> COALESCE(r.s_cache_read, -2)
        OR COALESCE(r.cds_cw5m, -1)         <> COALESCE(r.s_cw5m, -2)
        OR COALESCE(r.cds_cw1h, -1)         <> COALESCE(r.s_cw1h, -2) THEN 'TOKEN_DIFF'
      WHEN COALESCE(r.cds_actual_cost, 0) <> COALESCE(r.s_cost, 0) THEN 'PRICE_DIFF'
      ELSE 'MATCHED'
    END AS primary_cause
  FROM <SCRATCH_DB>.req_recon r
)
SELECT
  SUM(delta)                               AS total_net_delta,
  SUM(CASE WHEN primary_cause <> 'MATCHED' THEN delta ELSE 0 END) AS attributed_delta,
  SUM(delta) - SUM(CASE WHEN primary_cause <> 'MATCHED' THEN delta ELSE 0 END) AS unclassified_delta
FROM class;

-- 7.3 重复计费单独计量（会同时抬高供应商成本，不能塞进 TOKEN_DIFF）
SELECT
  COUNT(*)                                        AS duplicate_key_groups,
  SUM(row_count)                                  AS duplicate_rows_total,
  SUM(row_count - 1)                              AS excess_rows,
  SUM(excess_cost)                                AS excess_cost
FROM (
  SELECT billing_row_id, COUNT(*) AS row_count, SUM(COALESCE(cost_total, 0)) AS row_cost,
         SUM(COALESCE(cost_total, 0)) - MIN(COALESCE(cost_total, 0)) AS excess_cost
  FROM <SUPPLIER_DB>.v_supplier_rows_normalized
  WHERE batch_id = '<BATCH_ID>'
  GROUP BY billing_row_id
  HAVING COUNT(*) > 1
) t;

-- 7.4 供应商侧有、CDS 侧无的计费行（可能是漏记请求，也可能是文件包含了非本平台流量）
SELECT
  s.batch_id, s.billing_row_id, s.supplier_request_id, s.model, s.supplier_ts,
  s.normal_input_tokens, s.output_tokens, s.cost_total, s.currency
FROM <SUPPLIER_DB>.v_supplier_rows_normalized s
LEFT JOIN (
  SELECT DISTINCT UPPER(TRIM(upstream_request_id)) AS supplier_id
  FROM <NEWAPI_DB>.logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>'
) n ON UPPER(TRIM(s.supplier_request_id)) = n.supplier_id
WHERE s.batch_id = '<BATCH_ID>' AND n.supplier_id IS NULL
LIMIT 500;

-- 7.5 残差说明
-- 7.1 的互斥分配理论上没有残差（每笔差额都被归到某一类）；真正需要盯的残差是
-- 05 的 usage_effect + price_effect 与实测差额之差，以及 7.3/7.4 的未解释金额。
-- 报告里必须两者都写，不能只给一个「已解释 xx%」。
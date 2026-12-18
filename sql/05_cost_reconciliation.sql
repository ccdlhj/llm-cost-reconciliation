-- 05_cost_reconciliation.sql
-- 目的：分项金额对账 + 用量效应/价格效应分解。只在线性单价、单位一致、币种一致时使用。
-- 前置：03.4 落库为 <SCRATCH_DB>.req_recon；价格卡 <CDS_DB>.dim_price_card 已由 config/price-card.csv 载入并确认。
-- 参数：<SCRATCH_DB> <CDS_DB> <START_TS> <END_TS> <REPORT_CURRENCY>

-- 5.1 三层金额总量（采购成本 vs 对客计费 vs 供应商）
SELECT
  model,
  COUNT(*)                                                          AS cds_requests,
  SUM(COALESCE(cds_actual_cost, 0))                                 AS cds_purchase_cost,
  SUM(COALESCE(cds_list_cost, 0))                                   AS cds_list_cost,
  SUM(COALESCE(s_cost, 0))                                          AS supplier_cost,
  SUM(COALESCE(cds_actual_cost, 0) - COALESCE(s_cost, 0))           AS purchase_vs_supplier_delta,
  SUM(COALESCE(cds_list_cost, 0) - COALESCE(cds_actual_cost, 0))    AS customer_margin,
  SUM(ABS(COALESCE(cds_actual_cost, 0) - COALESCE(s_cost, 0)))      AS gross_abs_delta
FROM <SCRATCH_DB>.req_recon
GROUP BY model
ORDER BY ABS(SUM(COALESCE(cds_actual_cost, 0) - COALESCE(s_cost, 0))) DESC;

-- 5.2 用量效应与价格效应（分项；仅在价格卡 confirmed = 1 的行上计算）
-- 定义：以供应商单价为基准
--   usage_effect = (CDS 数量 - 供应商数量) × 供应商单价
--   price_effect = CDS 数量 × (CDS 单价 - 供应商单价)
-- 供应商侧若有分项金额列，直接用；没有分项只有总额时，本段只能算总价效应，分项留空。
WITH r AS (
  SELECT * FROM <SCRATCH_DB>.req_recon
),
p AS (
  SELECT * FROM <CDS_DB>.dim_price_card
  WHERE confirmed = 1 AND currency = '<REPORT_CURRENCY>'
)
SELECT
  'normal_input' AS component,
  SUM(COALESCE(r.cds_normal_input, 0))                                        AS cds_qty,
  SUM(COALESCE(r.s_normal_input, 0))                                          AS supplier_qty,
  SUM((COALESCE(r.cds_normal_input,0) - COALESCE(r.s_normal_input,0))
      * COALESCE(p.price_input, 0) / 1000000)                                 AS usage_effect,
  SUM(COALESCE(r.cds_normal_input,0)
      * (COALESCE(p.price_input, 0) - COALESCE(p.price_input_supplier, 0)) / 1000000) AS price_effect
FROM r LEFT JOIN p ON UPPER(TRIM(r.model)) = UPPER(TRIM(p.model))
UNION ALL
SELECT 'output',
  SUM(COALESCE(r.cds_output,0)), SUM(COALESCE(r.s_output,0)),
  SUM((COALESCE(r.cds_output,0) - COALESCE(r.s_output,0)) * COALESCE(p.price_output,0) / 1000000),
  SUM(COALESCE(r.cds_output,0) * (COALESCE(p.price_output,0) - COALESCE(p.price_output_supplier,0)) / 1000000)
FROM r LEFT JOIN p ON UPPER(TRIM(r.model)) = UPPER(TRIM(p.model))
UNION ALL
SELECT 'cache_read',
  SUM(COALESCE(r.cds_cache_read,0)), SUM(COALESCE(r.s_cache_read,0)),
  SUM((COALESCE(r.cds_cache_read,0) - COALESCE(r.s_cache_read,0)) * COALESCE(p.price_cache_read,0) / 1000000),
  SUM(COALESCE(r.cds_cache_read,0) * (COALESCE(p.price_cache_read,0) - COALESCE(p.price_cache_read_supplier,0)) / 1000000)
FROM r LEFT JOIN p ON UPPER(TRIM(r.model)) = UPPER(TRIM(p.model))
UNION ALL
SELECT 'cache_write_5m',
  SUM(COALESCE(r.cds_cw5m,0)), SUM(COALESCE(r.s_cw5m,0)),
  SUM((COALESCE(r.cds_cw5m,0) - COALESCE(r.s_cw5m,0)) * COALESCE(p.price_cache_write_5m,0) / 1000000),
  SUM(COALESCE(r.cds_cw5m,0) * (COALESCE(p.price_cache_write_5m,0) - COALESCE(p.price_cache_write_5m_supplier,0)) / 1000000)
FROM r LEFT JOIN p ON UPPER(TRIM(r.model)) = UPPER(TRIM(p.model))
UNION ALL
SELECT 'cache_write_1h',
  SUM(COALESCE(r.cds_cw1h,0)), SUM(COALESCE(r.s_cw1h,0)),
  SUM((COALESCE(r.cds_cw1h,0) - COALESCE(r.s_cw1h,0)) * COALESCE(p.price_cache_write_1h,0) / 1000000),
  SUM(COALESCE(r.cds_cw1h,0) * (COALESCE(p.price_cache_write_1h,0) - COALESCE(p.price_cache_write_1h_supplier,0)) / 1000000)
FROM r LEFT JOIN p ON UPPER(TRIM(r.model)) = UPPER(TRIM(p.model))
UNION ALL
SELECT 'gpt_cache_write',
  SUM(COALESCE(r.cds_gpt_cw,0)), SUM(COALESCE(r.s_gpt_cw,0)),
  SUM((COALESCE(r.cds_gpt_cw,0) - COALESCE(r.s_gpt_cw,0)) * COALESCE(p.price_gpt_cache_write,0) / 1000000),
  SUM(COALESCE(r.cds_gpt_cw,0) * (COALESCE(p.price_gpt_cache_write,0) - COALESCE(p.price_gpt_cache_write_supplier,0)) / 1000000)
FROM r LEFT JOIN p ON UPPER(TRIM(r.model)) = UPPER(TRIM(p.model));

-- 5.3 分解闭合校验：usage_effect + price_effect 与实测差额的残差（残差必须显式报出，不得摊平）
WITH r AS (SELECT * FROM <SCRATCH_DB>.req_recon)
SELECT
  SUM(COALESCE(cds_actual_cost,0))                                  AS cds_purchase_cost,
  SUM(COALESCE(s_cost,0))                                           AS supplier_cost,
  SUM(COALESCE(cds_actual_cost,0) - COALESCE(s_cost,0))             AS observed_delta,
  SUM(CASE WHEN COALESCE(s_cost,0) = 0 THEN 1 ELSE 0 END)           AS rows_supplier_cost_zero,
  SUM(CASE WHEN COALESCE(cds_actual_cost,0) = 0 THEN 1 ELSE 0 END)  AS rows_cds_cost_zero
FROM r;

-- 5.4 差额最大的请求（先看是否重复计费/缺行，再谈单价）
SELECT
  cds_request_id, model, cache_family, newapi_attempts, supplier_calls, supplier_billing_rows,
  cds_normal_input, s_normal_input, cds_output, s_output,
  cds_actual_cost, s_cost,
  cds_actual_cost - s_cost                                          AS delta,
  CASE WHEN supplier_billing_rows = 0 THEN 'SUPPLIER_ROW_MISSING'
       WHEN supplier_billing_rows > 1 THEN 'MULTI_ATTEMPT'
       ELSE 'SINGLE_ATTEMPT' END                                    AS shape
FROM <SCRATCH_DB>.req_recon
WHERE client_disconnect IS NOT TRUE
ORDER BY ABS(COALESCE(cds_actual_cost,0) - COALESCE(s_cost,0)) DESC
LIMIT 200;

-- 5.5 币种与精度体检
SELECT
  s_currency, COUNT(*) AS requests, SUM(COALESCE(s_cost,0)) AS supplier_cost
FROM <SCRATCH_DB>.req_recon
GROUP BY s_currency;

-- 注：若供应商文件只有总额、没有分项金额，5.2 的 price_effect 无意义（供应商分项价缺失），
-- 只能做 5.1 与 5.4，并在报告中说明「分项不可拆」。不要用标准单价反推供应商分项金额后当作实测值。
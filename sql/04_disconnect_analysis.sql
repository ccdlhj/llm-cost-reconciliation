-- 04_disconnect_analysis.sql
-- 目的：按 client_disconnect 分组对比 CDS 与供应商的请求数、token、成本、差值与绝对差值。
-- 前置：03.4 已落库为 <SCRATCH_DB>.req_recon（写法见 03 文件末尾）。
-- 参数：<SCRATCH_DB>
-- 语义：TRUE=客户端断开；FALSE=未标记为断开；NULL=未知（不得当 FALSE 处理）。

SELECT
  CASE
    WHEN client_disconnect = TRUE  THEN 'TRUE'
    WHEN client_disconnect = FALSE THEN 'FALSE'
    ELSE 'NULL'
  END                                                              AS disconnect_group,
  COUNT(*)                                                         AS cds_requests,
  SUM(newapi_attempts)                                             AS newapi_attempts,
  SUM(supplier_calls)                                              AS supplier_calls,
  SUM(CASE WHEN supplier_billing_rows = 0 THEN 1 ELSE 0 END)       AS requests_without_supplier_row,
  SUM(COALESCE(cds_normal_input, 0))                               AS cds_normal_input,
  SUM(COALESCE(s_normal_input, 0))                                 AS sup_normal_input,
  SUM(COALESCE(cds_output, 0))                                     AS cds_output,
  SUM(COALESCE(s_output, 0))                                       AS sup_output,
  SUM(COALESCE(cds_cache_read, 0))                                 AS cds_cache_read,
  SUM(COALESCE(s_cache_read, 0))                                   AS sup_cache_read,
  SUM(COALESCE(cds_actual_cost, 0))                                AS cds_purchase_cost,
  SUM(COALESCE(cds_list_cost, 0))                                  AS cds_list_cost,
  SUM(COALESCE(s_cost, 0))                                         AS supplier_cost,
  SUM(COALESCE(cds_actual_cost, 0) - COALESCE(s_cost, 0))          AS net_cost_delta,
  SUM(ABS(COALESCE(cds_actual_cost, 0) - COALESCE(s_cost, 0)))     AS gross_abs_cost_delta,
  ROUND(AVG(COALESCE(cds_output, 0)), 2)                           AS avg_cds_output,
  ROUND(AVG(COALESCE(cds_actual_cost, 0)), 4)                      AS avg_cds_cost
FROM <SCRATCH_DB>.req_recon
GROUP BY
  CASE
    WHEN client_disconnect = TRUE  THEN 'TRUE'
    WHEN client_disconnect = FALSE THEN 'FALSE'
    ELSE 'NULL'
  END
ORDER BY disconnect_group;

-- 4.2 断开请求里，供应商是否真的产生了计费（结论只能来自这一层，不能靠标志位推断）
SELECT
  CASE WHEN s_cost > 0 THEN 'supplier_cost_positive'
       WHEN supplier_billing_rows = 0 THEN 'no_supplier_row'
       ELSE 'supplier_cost_zero' END                 AS supplier_billing_state,
  COUNT(*)                                           AS requests,
  SUM(COALESCE(s_cost, 0))                           AS supplier_cost,
  SUM(COALESCE(s_output, 0))                         AS supplier_output_tokens,
  SUM(COALESCE(cds_output, 0))                       AS cds_output_tokens
FROM <SCRATCH_DB>.req_recon
WHERE client_disconnect = TRUE
GROUP BY
  CASE WHEN s_cost > 0 THEN 'supplier_cost_positive'
       WHEN supplier_billing_rows = 0 THEN 'no_supplier_row'
       ELSE 'supplier_cost_zero' END;

-- 4.3 断开且供应商有费用、但 CDS 无输出：疑似取消未传导（PARTIAL_OUTPUT 候选）
SELECT
  COUNT(*)                                           AS requests,
  SUM(COALESCE(s_cost, 0))                           AS supplier_cost,
  SUM(COALESCE(cds_actual_cost, 0))                  AS cds_purchase_cost,
  SUM(COALESCE(s_cost, 0) - COALESCE(cds_actual_cost, 0)) AS delta
FROM <SCRATCH_DB>.req_recon
WHERE client_disconnect = TRUE
  AND supplier_billing_rows > 0
  AND COALESCE(s_cost, 0) > 0
  AND COALESCE(cds_output, 0) = 0
  AND COALESCE(s_output, 0) > 0;
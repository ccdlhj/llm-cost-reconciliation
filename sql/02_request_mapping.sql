-- 02_request_mapping.sql
-- 目的：先量基数，再决定能不能做请求级三层 join。
-- 顺序：CDS 键唯一性 → New API 键唯一性 → 两侧匹配率 → 供应商覆盖 → 一对多分布。
-- 参数：<CDS_DB> <NEWAPI_DB> <SUPPLIER_DB> <START_TS> <END_TS>

-- 2.1 CDS 行数与键唯一性
-- request_id：CDS 请求主键（DESC 复核列名与类型）
-- status = 1：历史取数口径为成功终态，语义待复核；若含失败请求需并列统计，见 references/token-normalization.md
SELECT
  COUNT(*)                                                                    AS row_count,
  COUNT(DISTINCT request_id)                                                  AS distinct_request_id,
  COUNT(*) - COUNT(DISTINCT request_id)                                       AS duplicate_key_excess,
  SUM(CASE WHEN request_id IS NULL OR TRIM(request_id) = '' THEN 1 ELSE 0 END) AS null_or_blank_key,
  SUM(CASE WHEN json_extract_string(metadata, '$.newapi_request_id') IS NULL
            OR json_extract_string(metadata, '$.newapi_request_id') = '' THEN 1 ELSE 0 END) AS missing_newapi_id,
  SUM(CASE WHEN client_disconnect IS NULL THEN 1 ELSE 0 END)                  AS client_disconnect_null,
  SUM(CASE WHEN client_disconnect = TRUE THEN 1 ELSE 0 END)                  AS client_disconnect_true
FROM <CDS_DB>.request_logs
WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>'
  AND status = 1;

-- 2.2 New API 键唯一性（request_id 与 upstream_request_id 分开量）
SELECT
  COUNT(*)                                              AS row_count,
  COUNT(DISTINCT request_id)                            AS distinct_request_id,
  COUNT(*) - COUNT(DISTINCT request_id)                 AS duplicate_request_id_excess,
  COUNT(DISTINCT upstream_request_id)                   AS distinct_upstream_id,
  COUNT(*) - COUNT(DISTINCT upstream_request_id)        AS duplicate_upstream_id_excess,
  SUM(CASE WHEN upstream_request_id IS NULL OR TRIM(upstream_request_id) = '' THEN 1 ELSE 0 END) AS null_upstream_id
FROM <NEWAPI_DB>.logs
WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>';

-- 2.3 CDS → New API 匹配率（字符串键：统一 UPPER/TRIM，禁止转整数）
WITH cds AS (
  SELECT DISTINCT
    UPPER(TRIM(request_id))                                             AS cds_request_id,
    UPPER(TRIM(json_extract_string(metadata, '$.newapi_request_id')))   AS newapi_id
  FROM <CDS_DB>.request_logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>' AND status = 1
),
nai AS (
  SELECT DISTINCT UPPER(TRIM(request_id)) AS newapi_id
  FROM <NEWAPI_DB>.logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>'
)
SELECT
  COUNT(*)                                                        AS cds_requests,
  SUM(CASE WHEN cds.newapi_id IS NOT NULL AND nai.newapi_id IS NOT NULL THEN 1 ELSE 0 END) AS matched_to_newapi,
  SUM(CASE WHEN cds.newapi_id IS NULL THEN 1 ELSE 0 END)          AS cds_without_newapi_id,
  SUM(CASE WHEN cds.newapi_id IS NOT NULL AND nai.newapi_id IS NULL THEN 1 ELSE 0 END)     AS newapi_id_not_found
FROM cds LEFT JOIN nai ON cds.newapi_id = nai.newapi_id;

-- 2.4 一个 CDS 请求对应几个 New API 请求（重试面）
WITH cds AS (
  SELECT UPPER(TRIM(json_extract_string(metadata, '$.newapi_request_id'))) AS newapi_id
  FROM <CDS_DB>.request_logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>' AND status = 1
),
cnt AS (
  SELECT newapi_id, COUNT(*) AS cds_rows_per_newapi
  FROM cds WHERE newapi_id IS NOT NULL
  GROUP BY newapi_id
)
SELECT
  cds_rows_per_newapi,
  COUNT(*) AS newapi_id_count
FROM cnt
GROUP BY cds_rows_per_newapi
ORDER BY cds_rows_per_newapi;

-- 2.5 一个 New API 请求对应几个 upstream（供应商）请求
WITH nai AS (
  SELECT request_id, upstream_request_id
  FROM <NEWAPI_DB>.logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>'
    AND upstream_request_id IS NOT NULL AND TRIM(upstream_request_id) <> ''
),
cnt AS (
  SELECT request_id, COUNT(*) AS upstream_rows
  FROM nai GROUP BY request_id
)
SELECT upstream_rows, COUNT(*) AS newapi_request_count
FROM cnt GROUP BY upstream_rows ORDER BY upstream_rows;

-- 2.6 供应商文件覆盖（request 级对账的前提）
-- 无请求 ID 的账单文件会在这一步暴露：matched 占比极低或全为 0
WITH nai AS (
  SELECT DISTINCT UPPER(TRIM(upstream_request_id)) AS supplier_id
  FROM <NEWAPI_DB>.logs
  WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>'
    AND upstream_request_id IS NOT NULL AND TRIM(upstream_request_id) <> ''
),
sup AS (
  SELECT DISTINCT UPPER(TRIM(supplier_request_id)) AS supplier_id
  FROM <SUPPLIER_DB>.v_supplier_rows_normalized
  WHERE supplier_request_id IS NOT NULL AND TRIM(supplier_request_id) <> ''
)
SELECT
  (SELECT COUNT(*) FROM nai)                                        AS newapi_upstream_ids,
  (SELECT COUNT(*) FROM sup)                                        AS supplier_ids,
  (SELECT COUNT(*) FROM nai INNER JOIN sup ON nai.supplier_id = sup.supplier_id) AS matched_ids,
  (SELECT COUNT(*) FROM nai LEFT JOIN sup ON nai.supplier_id = sup.supplier_id
    WHERE sup.supplier_id IS NULL)                                  AS newapi_ids_missing_in_supplier,
  (SELECT COUNT(*) FROM sup LEFT JOIN nai ON nai.supplier_id = sup.supplier_id
    WHERE nai.supplier_id IS NULL)                                  AS supplier_ids_missing_in_newapi;

-- 结论写回 references/database-schema.md「连接基数实测」一节，再往下走 03。
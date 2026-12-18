-- 06_supplier_staging.sql
-- 目的：供应商「每次单独文件」的落库标准件 —— 固定列暂存表 + 受控类型视图 + 文件级完整性核对。
-- 说明：本文件由 tools/supplier_intake.py render 渲染后得到可执行版本；
--       <...> 占位符来自 config/supplier-mapping.json 与 config/reconciliation-params.json，
--       渲染时未确认项会被拒绝，因此本文件里的语义 token 不会带着猜测值上线。
-- 参数：见 config/reconciliation-params.json 与 config/supplier-mapping.json
--       （库名、批次号、文件哈希、输入是否已扣缓存、计费行主键表达式、缓存写入合计表达式）

-- ---------- 1. 暂存表（只建一次，所有供应商文件共用；列固定，缺列为 NULL） ----------
-- 所有业务列一律 VARCHAR：保留原始文本，转换失败能定位行；类型转换只在视图里做。
CREATE TABLE IF NOT EXISTS <SUPPLIER_DB>.<SUPPLIER_TABLE> (
  batch_id                  VARCHAR(64)  NOT NULL COMMENT '文件批次号：供应商+账期+哈希前缀',
  row_no                    INT          NOT NULL COMMENT '文件内行号，从 1 开始',
  source_file               VARCHAR(512) COMMENT '原始文件名',
  file_sha256               VARCHAR(64)  COMMENT '文件哈希，用于防重复交付',
  loaded_at                 VARCHAR(32)  COMMENT '加载时间',
  supplier_request_id       VARCHAR(512),
  supplier_ts               VARCHAR(64),
  model                     VARCHAR(256),
  provider                  VARCHAR(128),
  input_tokens              VARCHAR(64),
  output_tokens             VARCHAR(64),
  cache_read_tokens         VARCHAR(64),
  cache_write_5m_tokens     VARCHAR(64),
  cache_write_1h_tokens     VARCHAR(64),
  cache_write_total_tokens  VARCHAR(64),
  gpt_cache_write_tokens    VARCHAR(64),
  cost_total                VARCHAR(64),
  cost_input                VARCHAR(64),
  cost_output               VARCHAR(64),
  cost_cache_read           VARCHAR(64),
  cost_cache_write          VARCHAR(64),
  currency                  VARCHAR(16),
  status                    VARCHAR(64),
  billing_row_id            VARCHAR(512),
  invoice_id                VARCHAR(256),
  extra_json                VARCHAR(65535) COMMENT '未映射列原样保留：{"列名":"原值"}'
)
UNIQUE KEY(batch_id, row_no)
DISTRIBUTED BY HASH(batch_id) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",                      -- 生产按集群规范，勿照抄
  "enable_unique_key_merge_on_write" = "true"   -- 同一批次重载幂等覆盖
);

-- ---------- 2. 加载 ----------
-- 2.1 小文件：INSERT（行数 < 5000 时最省事；值来自渲染后的 normalized CSV，不是手抄）
-- INSERT INTO <SUPPLIER_DB>.<SUPPLIER_TABLE> (batch_id, row_no, source_file, file_sha256, loaded_at, ...)
-- VALUES ('<BATCH_ID>', 1, '<SOURCE_FILE>', '<FILE_SHA256>', '<LOADED_AT>', ...);

-- 2.2 常规：Stream Load。label 用文件哈希，天然防重灌。
-- curl --location-trusted -u "$DORIS_USER:$DORIS_PASSWORD" \
--   -H "label:sup_<BATCH_ID>" -H "format: csv" -H "column_separator:," \
--   -H "strict_mode: true" -H "max_filter_ratio: 0" \
--   -H "columns: batch_id,row_no,source_file,file_sha256,loaded_at,supplier_request_id,supplier_ts,model,provider,input_tokens,output_tokens,cache_read_tokens,cache_write_5m_tokens,cache_write_1h_tokens,cache_write_total_tokens,gpt_cache_write_tokens,cost_total,cost_input,cost_output,cost_cache_read,cost_cache_write,currency,status,billing_row_id,invoice_id,extra_json" \
--   -T "<NORMALIZED_CSV>" "http://$DORIS_FE_HOST:8030/api/<SUPPLIER_DB>/<SUPPLIER_TABLE>/_stream_load"

-- 2.3 加载后核对（三项全过才算入库成功）
-- SHOW LOAD WHERE LABEL = 'sup_<BATCH_ID>';
SELECT COUNT(*) AS loaded_rows, MIN(row_no) AS min_row_no, MAX(row_no) AS max_row_no
FROM <SUPPLIER_DB>.<SUPPLIER_TABLE>
WHERE batch_id = '<BATCH_ID>';

-- ---------- 3. 受控类型视图（唯一的类型转换入口） ----------
-- 依赖：TRY_CAST 需 Doris 2.0+（1.2 及更早版本改用 CAST + 前置 REGEXP 校验，见 references/doris-notes.md）。
-- 规则：
--  * 转换失败 → NULL，并在 parse_error 里留下列名，绝不静默变 0；
--  * 供应商输入是否已扣缓存由 <SUPPLIER_INPUT_IS_NET> 决定，这是使用者确认项，不是推断项；
--  * cache_family 通过模型映射表判定，匹配不上即 unconfirmed，不按字段是否存在猜。
DROP VIEW IF EXISTS <SUPPLIER_DB>.v_supplier_rows_normalized;
CREATE VIEW <SUPPLIER_DB>.v_supplier_rows_normalized AS
SELECT
  r.batch_id,
  r.row_no,
  r.source_file,
  r.file_sha256,
  r.supplier_request_id,
  r.supplier_ts,
  r.model,
  r.provider,
  COALESCE(f.cache_family, 'unconfirmed')                              AS cache_family,
  TRY_CAST(NULLIF(TRIM(r.input_tokens), '') AS BIGINT)                 AS input_tokens_raw,
  TRY_CAST(NULLIF(TRIM(r.output_tokens), '') AS BIGINT)                AS output_tokens,
  TRY_CAST(NULLIF(TRIM(r.cache_read_tokens), '') AS BIGINT)            AS cache_read_tokens,
  TRY_CAST(NULLIF(TRIM(r.cache_write_5m_tokens), '') AS BIGINT)        AS cache_write_5m_tokens,
  TRY_CAST(NULLIF(TRIM(r.cache_write_1h_tokens), '') AS BIGINT)        AS cache_write_1h_tokens,
  TRY_CAST(NULLIF(TRIM(r.cache_write_total_tokens), '') AS BIGINT)     AS cache_write_total_tokens,
  TRY_CAST(NULLIF(TRIM(r.gpt_cache_write_tokens), '') AS BIGINT)       AS gpt_cache_write_tokens,
  -- 归一后的普通输入
  CASE
    WHEN '<SUPPLIER_INPUT_IS_NET>' = 'true'
      THEN TRY_CAST(NULLIF(TRIM(r.input_tokens), '') AS BIGINT)
    ELSE TRY_CAST(NULLIF(TRIM(r.input_tokens), '') AS BIGINT)
         - COALESCE(TRY_CAST(NULLIF(TRIM(r.cache_read_tokens), '') AS BIGINT), 0)
         - COALESCE(TRY_CAST(NULLIF(TRIM(r.cache_write_total_tokens), '') AS BIGINT), <SUPPLIER_CACHE_WRITE_TOTAL_EXPR>)
  END                                                                  AS normal_input_tokens,
  TRY_CAST(NULLIF(TRIM(r.cost_total), '') AS DECIMALV3(23,12))         AS cost_total,
  TRY_CAST(NULLIF(TRIM(r.cost_input), '') AS DECIMALV3(23,12))         AS cost_input,
  TRY_CAST(NULLIF(TRIM(r.cost_output), '') AS DECIMALV3(23,12))        AS cost_output,
  TRY_CAST(NULLIF(TRIM(r.cost_cache_read), '') AS DECIMALV3(23,12))    AS cost_cache_read,
  TRY_CAST(NULLIF(TRIM(r.cost_cache_write), '') AS DECIMALV3(23,12))   AS cost_cache_write,
  r.currency,
  r.status,
  -- 计费行唯一键：按使用者确认的组合键表达式生成，用于重复计费识别
  <SUPPLIER_BILLING_KEY_EXPR>                                          AS billing_row_id,
  NULLIF(CONCAT_WS('|',
    CASE WHEN r.input_tokens  IS NOT NULL AND TRY_CAST(NULLIF(TRIM(r.input_tokens),'')  AS BIGINT)           IS NULL THEN 'input_tokens'  END,
    CASE WHEN r.output_tokens IS NOT NULL AND TRY_CAST(NULLIF(TRIM(r.output_tokens),'') AS BIGINT)           IS NULL THEN 'output_tokens' END,
    CASE WHEN r.cost_total    IS NOT NULL AND TRY_CAST(NULLIF(TRIM(r.cost_total),'')    AS DECIMALV3(23,12)) IS NULL THEN 'cost_total'    END
  ), '')                                                               AS parse_error
FROM <SUPPLIER_DB>.<SUPPLIER_TABLE> r
LEFT JOIN <CDS_DB>.dim_model_cache_family f
       ON UPPER(TRIM(r.model)) = UPPER(TRIM(f.model));

-- ---------- 4. 文件级完整性（先证明文件本身是全的，再谈差异） ----------
-- 4.1 行数、金额、token 合计
SELECT
  batch_id, source_file, file_sha256,
  COUNT(*)                          AS rows,
  SUM(COALESCE(cost_total, 0))      AS cost_total,
  SUM(COALESCE(normal_input_tokens, 0)) AS normal_input_tokens,
  SUM(COALESCE(output_tokens, 0))   AS output_tokens,
  SUM(COALESCE(cache_read_tokens, 0)) AS cache_read_tokens,
  SUM(CASE WHEN parse_error <> '' THEN 1 ELSE 0 END) AS rows_parse_error,
  COUNT(DISTINCT billing_row_id)    AS distinct_billing_rows
FROM <SUPPLIER_DB>.v_supplier_rows_normalized
WHERE batch_id = '<BATCH_ID>'
GROUP BY batch_id, source_file, file_sha256;

-- 4.2 与供应商自带合计/发票金额对账（结果写进供应商文件台账，不匹配即停）
-- 4.3 重复交付检测：同一哈希出现两次说明文件被重复提供，先问清楚再加载
SELECT file_sha256, COUNT(DISTINCT batch_id) AS batches, COUNT(*) AS rows
FROM <SUPPLIER_DB>.<SUPPLIER_TABLE>
GROUP BY file_sha256
HAVING COUNT(DISTINCT batch_id) > 1;

-- ---------- 5. 映射维度表 ----------
-- 5.1 模型缓存族（来源 config/model-cache-family.csv，confirmed 必须为 1）
CREATE TABLE IF NOT EXISTS <CDS_DB>.dim_model_cache_family (
  model        VARCHAR(256) NOT NULL,
  provider     VARCHAR(128),
  cache_family VARCHAR(32)  NOT NULL COMMENT 'anthropic / gpt / none',
  confirmed    TINYINT      NOT NULL COMMENT '1=使用者已确认',
  confirmed_by VARCHAR(64),
  confirmed_at VARCHAR(32)
)
UNIQUE KEY(model)
DISTRIBUTED BY HASH(model) BUCKETS AUTO
PROPERTIES ("replication_num" = "1", "enable_unique_key_merge_on_write" = "true");

-- 5.2 价格卡（来源 config/price-card.csv；金额单位一律「每 100 万 token」，币种与账单一致）
CREATE TABLE IF NOT EXISTS <CDS_DB>.dim_price_card (
  model              VARCHAR(256) NOT NULL,
  currency           VARCHAR(16)  NOT NULL,
  effective_from     VARCHAR(32),
  effective_to       VARCHAR(32),
  price_input                    DECIMALV3(23,12),
  price_output                   DECIMALV3(23,12),
  price_cache_read               DECIMALV3(23,12),
  price_cache_write_5m           DECIMALV3(23,12),
  price_cache_write_1h           DECIMALV3(23,12),
  price_gpt_cache_write          DECIMALV3(23,12),
  price_input_supplier           DECIMALV3(23,12),
  price_output_supplier          DECIMALV3(23,12),
  price_cache_read_supplier      DECIMALV3(23,12),
  price_cache_write_5m_supplier  DECIMALV3(23,12),
  price_cache_write_1h_supplier  DECIMALV3(23,12),
  price_gpt_cache_write_supplier DECIMALV3(23,12),
  confirmed          TINYINT NOT NULL,
  confirmed_by       VARCHAR(64),
  confirmed_at       VARCHAR(32)
)
UNIQUE KEY(model, currency)
DISTRIBUTED BY HASH(model) BUCKETS AUTO
PROPERTIES ("replication_num" = "1", "enable_unique_key_merge_on_write" = "true");
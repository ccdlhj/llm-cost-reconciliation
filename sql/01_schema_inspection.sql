-- 01_schema_inspection.sql
-- 目的：只读核对三张主表的真实结构，把结果写回 references/database-schema.md。
-- 铁律：DESC 之前不允许在任何 SQL 里写死列名或 JSON 路径。
-- 参数：<CDS_DB> <NEWAPI_DB> <SUPPLIER_DB>

-- ---------- CDS ----------
SHOW CREATE TABLE <CDS_DB>.request_logs;     -- 表模型、分区键、分桶、列类型、注释
DESC <CDS_DB>.request_logs;

-- 列类型与注释（注释常带业务口径，例如 cost 与 actual_cost 的区别）
SELECT column_name, data_type, column_type, is_nullable, column_comment
FROM information_schema.columns
WHERE table_schema = '<CDS_DB>' AND table_name = 'request_logs'
ORDER BY ordinal_position;

-- 分区与数据新鲜度（确认账期边界与延迟）
SELECT MAX(created_at) AS latest_created_at, MIN(created_at) AS earliest_created_at
FROM <CDS_DB>.request_logs
WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>';

-- ---------- New API ----------
SHOW CREATE TABLE <NEWAPI_DB>.logs;
DESC <NEWAPI_DB>.logs;

SELECT column_name, data_type, column_type, is_nullable, column_comment
FROM information_schema.columns
WHERE table_schema = '<NEWAPI_DB>' AND table_name = 'logs'
ORDER BY ordinal_position;

-- `other` 字段的真实形态：JSON 列，还是 VARCHAR 存 JSON 文本
SELECT data_type
FROM information_schema.columns
WHERE table_schema = '<NEWAPI_DB>' AND table_name = 'logs' AND column_name = 'other';

-- `other` 里到底有哪些 key
-- Doris 没有稳定的「JSON 键枚举」函数，也不支持 Hive 的 LATERAL VIEW JSON_EACH。
-- 正确做法：抽 50 行原文导出，用 tools/supplier_intake.py inventory --json-keys 或 jq 展开建库存。
-- 直接在库里猜 key 名是禁止项（见 references/supplier-file-intake.md）。
SELECT other
FROM <NEWAPI_DB>.logs
WHERE created_at >= '<START_TS>' AND created_at < '<END_TS>'
LIMIT 50;

-- ---------- 供应商暂存 ----------
-- 首次使用前应不存在；存在则确认列与 config/supplier-mapping.json 一致
SHOW TABLES FROM <SUPPLIER_DB>;
-- DESC <SUPPLIER_DB>.<SUPPLIER_TABLE>;

-- ---------- 模型与缓存族映射 ----------
-- dim 表由 config/model-cache-family.csv 载入，见 sql/06_supplier_staging.sql 末尾
SELECT cache_family, COUNT(*) AS models
FROM <CDS_DB>.dim_model_cache_family
GROUP BY cache_family;
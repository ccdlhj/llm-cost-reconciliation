-- 00_session_setup.sql
-- 目的：固定会话参数、确认 Doris 版本与关键函数可用性。
-- 只读：这里的 SET 仅影响当前会话，不改数据。
-- 参数：<CDS_DB> <NEWAPI_DB> <SUPPLIER_DB>

-- 1) 会话资源与时间
SET query_timeout = 1800;
SET exec_mem_limit = 8589934592;
SET time_zone = 'Asia/Shanghai';   -- 若确认库内时间为 UTC，改成 'UTC'，并同步 references/database-schema.md

-- 2) 版本
SELECT VERSION() AS doris_version, NOW() AS session_now, @@time_zone AS session_tz;

-- 3) 函数探针：三项都返回预期值才继续，否则按 references/doris-notes.md 换写法
SELECT
  json_extract_string('{"a":"b"}', '$.a')        AS json_string_probe,   -- 期望 b（无引号）
  json_extract_int('{"n":123}', '$.n')           AS json_int_probe,      -- 期望 123
  json_extract_int('{"n":null}', '$.n')          AS json_null_probe,     -- 期望 NULL
  json_extract_int('{}', '$.n')                  AS json_missing_probe;  -- 期望 NULL（缺失不等于 0）

-- 4) 目标库可见性（能看到库名 ≠ 有表级 SELECT 权限）
SHOW DATABASES;
SHOW TABLES FROM <CDS_DB>;
SHOW TABLES FROM <NEWAPI_DB>;
-- SHOW TABLES FROM <SUPPLIER_DB>;   -- 供应商暂存库名确认后再开

-- 5) 当前账号权限，确认只有 SELECT + scratch 库写权限
SHOW GRANTS;
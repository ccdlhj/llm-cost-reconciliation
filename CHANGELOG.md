# 变更说明（v1 → v2）

原包是「数据库引擎未指定」的通用 Claude Code skill：SQL 全是 `<placeholder>` 模板，供应商数据只有一行 `Table/file:`，字段表全部空白。v2 按三点重做：**库是 Doris**、**供应商每次单独文件**、**字段不猜、向使用者要**。

## 一、引擎：通用 → Doris

| 项 | v1 | v2 | 原因 |
|---|---|---|---|
| 引擎说明 | 「引擎未指定，自带 MCP 未包含」 | Doris（MySQL 协议）+ 版本/函数探针 | 用户明确全部是 Doris |
| JSON 取值 | 泛泛写「用引擎的 JSON 函数」 | `json_extract_string/int/largeint`，含 `JSON_EXTRACT` 引号污染的坑 | 避免靠 `replace(...,'"','')` 削引号 |
| 金额类型 | 未提 | `DECIMALV3(23,12)`，禁 `DOUBLE` | 分项对不上账多是浮点尾差 |
| 分区裁剪 | 未提 | 字面量半开区间，禁止函数包列 | Doris 分区裁剪规则 |
| 多表连接 | 未提 | 全外连接限制、反连接 `UNION ALL` 写法 | Doris `FULL OUTER JOIN` 限制 |
| 暂存/中间表 | 无 | `UNIQUE KEY` + MOW 幂等、`DUPLICATE/UNIQUE/AGGREGATE` 选型表 | 文件可重复加载 |
| 加载 | 无 | Stream Load（`label`=哈希防重灌）+ 行数核对 | 供应商文件入口 |
| 报错 | 无 | 8 类常见报错与处理 | 现场排错 |
| MCP 配置 | 通用占位 | Doris 只读示例 + 客户端替代路径 | 可落地 |

## 二、供应商数据：无入口 → 完整文件流程

新增：

- `references/supplier-file-intake.md`：五步流程、**十二个必答问题**、逐列四项必答、可直接发的提问模板、禁止清单、文件形态变化处理。
- `references/supplier-file-register.md`：文件台账（哈希、行数、金额核对、确认留痕），并明确「历史结论不得套用新批次」。
- `sql/06_supplier_staging.sql`：固定 26 列暂存表（全 `VARCHAR` 保留原值）+ 类型化视图（唯一转换入口）+ 文件级核对 + 维度表 DDL。
- `config/supplier-mapping.example.json`：逐列 `confirmed/confirmed_by/confirmed_at` + 12 问 `answered` + `billing_row_key`。
- `tools/supplier_intake.py`：`register / inventory / validate-mapping / render` 四个子命令。

闸门效果：字段未确认 → `validate-mapping` 退出码 2；参数未填 → `render` 退出码 2。**不存在「先按常见口径跑一版」的路径。**

## 三、SQL：模板 → 可渲染可执行

| 文件 | v1 | v2 |
|---|---|---|
| 00 | 无 | 会话设置 + 版本/JSON/时区探针 |
| 01 | `DESCRIBE` 两行 | `SHOW CREATE TABLE` + `DESC` + `information_schema` + 数据新鲜度 + `other` 键抽样（明确 Doris 无键枚举函数） |
| 02 | 占位符 | CDS/New API 键唯一性、匹配率、一对多分布、供应商覆盖，全部字符串键 `UPPER(TRIM())` |
| 03 | 注释说明 | 三源归一（含 GPT/Anthropic 分支、`IS NULL` 判定）+ 请求级对比 + 异常清单 + 落库写法 |
| 04 | 模板 | 三组对比 + 断连下供应商计费三态 + 取消未传导候选 |
| 05 | 模板 | 三层金额、用量/价格效应、闭合校验、差额 Top、币种体检 |
| 06 | 无 | 供应商暂存表 + 视图 + 加载 + 文件核对 + 维度表 |
| 07 | 无 | 互斥主因归因 + 闭合校验 + 重复计费 + 供应商独有行 |

全部 SQL 用 `<TOKEN>` 占位，`tools/render_sql.py` 渲染并阻断未填项。

## 四、口径：补上历史踩过的坑

- **`actual_cost` vs `cost`**：与供应商比采购成本，`cost` 只用于毛利。v1 只写「CDS cost」，容易混。
- **输出含思考过程**：观测过供应商/网关输出为平台 2.8 倍中位倍率，属语义差异，不能直接判多收费。
- **费用列固定倍率**：观测过「费用 = token×标准单价 × 2.00」，对账前先验证是否含加价/折扣。
- **缓存读写单侧丢失**：流式导出常见，须逐请求定位「仅一侧有记录」，不按比例摊。
- **30+ 位 ID**：必须字符串 join，`CAST AS BIGINT` 会溢出。
- **未知 ≠ 0**：`COALESCE` 抹 0 会虚增金额、吞掉差值。

## 五、维度表

- `config/model-cache-family.example.csv`：模型 → 缓存族，`confirmed=1` 才参与归一（不按字段是否存在猜族）。
- `config/price-card.example.csv`：每百万 token 单价 + 供应商单价，`confirmed=1` 才算价格效应。

## 六、自测

`tests/run_tests.sh` 覆盖：盘点产出、未确认映射阻断、确认后渲染、暂存 SQL 无残留占位符、重复文件登记阻断、SQL 渲染。

**未做**：未在真实 Doris 集群执行 SQL（本包交付环境无 Doris）。首次使用先跑 `sql/00` 探针。

## 七、兼容性

- 原 `references/` 五个文件全部保留并扩写，未删除任何既有规则（三层 join、归一、断连、归因、报告结构）。
- 目录结构不变，仍是 `SKILL.md + references/ + sql/ + config/`，新增 `tools/` 与 `tests/`。
- skill 名称不变（`llm-cost-reconciliation`），调用方式不变。
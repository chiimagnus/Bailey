# P2｜阶段审查

审查对象：[P2 实施计划](plan-p2.md)。
实时任务状态以 `todo.toml` 为准。

## 交付后独立复核

**Go**。独立核对 T1～T3 及 `cd0caac0` 的实际产品接入、固定依赖/许可、当前表查找复制和最终无覆盖发布，没有发现新阻塞项。复跑包含 23 个 XLSX 的 48 个 Host，原生 UI 覆盖切表、离屏查找、跨窗、冷恢复和导出/源替换；正式构建/签名通过。当前 XLSX 无 Quick Look 双轨，CSV 第一行规则未改。逐提交证据及本轮验证边界见 [独立复核证据](evidence-post-delivery.md)，不把先前实盘/性能证据冒称本轮重跑。下列首轮记录保留。

## 结论

- **结果**：Go
- **依据**：P2-T1～T3 均已完成。两项审查发现由 `cd0caac0` 解决，最终相关 Host 35/35、导出真机 UI 2/2，正式 Release 构建和严格验签通过。实际复杂工作簿双表查找通过，原件未改；独立的 CSV/TSV 首行语义不属本阶段，未开始。

## 任务与改动

- **P2-T1**（`f879de07`）：`ReadOnlyDocument` → `XLSXPackage` → `XLSXWorkbook`/`XLSXValue`。验证 ZIP 成员、已接受版本、工作表关系和实际范围；使用固定 CoreXLSX 模型与 XMLCoder 修复版本，只消费包内数据。[证据](evidence-p2-t1.md)
- **P2-T2**（`fb4f0ea0`）：`FileTab` 持有独立的 `XLSXDataPreview`；`XLSXDocumentView`/网格只挂当前表视口，`WorkspaceWindowModel` 路由真实活动窗口的查找。终态 XLSX 直开、无 Quick Look；PPTX 与 Word 保持原路线，CSV 只暴露两个纯样式类型。[证据](evidence-p2-t2.md)
- **P2-T3**（`9f159309`）：File 菜单 → `worksheetCSVExportRequest` → 原生保存面板 → 已绑定目录描述符的无覆盖发布；绑定接受的文件版本与工作表，保留空字段/真实坐标与现有 CSV 编辑语义。[证据](evidence-p2-t3.md)

## 发现项

## 发现 F-02

- 任务：`P2-T2`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`docs/features/file-viewer.md:50`
- 摘要：`共用 Office 文档称所有内嵌包均必须自包含，与只读 XLSX 忽略无关外链而读取内部数据冲突。`
- 风险：`用户会误以为含标准外部引用的可读取 XLSX 不受支持。`
- 预期修复：`把自包含限制归 PPTX；在 XLSX 明示必需数据部件在包内，外链不加载。`
- 验证：`真实外链 XLSX 验收/合成缓存测试及本地文档链接`
- 解决证据：`文档索引、本地链接及格式范围检查通过；含外部工作簿引用的实际 XLSX 在 macOS 27.3 两表可读；XLSX/Office 宿主 35/35。`


## 发现 F-01

- 任务：`P2-T1`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`Bailey/Editor/XLSXPackage.swift:158`
- 摘要：`共享字符串状态分支的 where 紧跟未限定的前项，Release 出现歧义告警。`
- 风险：`两个深度不同，后续维护容易把 si 当成需索引 nodes[1] 的 r；会破坏共享字符串验收。`
- 预期修复：`把需判定父节点的富文本分支写在前面，末尾保留直接 si 分支，不加冗余条件。`
- 验证：`XLSXDataTests 及优化构建警告对照`
- 解决证据：`最终 XLSX/Office 宿主 35/35，优化 Release 重新构建及严格验签通过；XLSXPackage 的 where 告警消失。仅保留 P1 已有两条图片标注告警。`


## 验证与未覆盖

- macOS 27.3（Apple Silicon）上核对三个证据页的实际命令、用例和签名。31 项相关 Host、另有 Workspace 快照、相邻 CSV 状态和原生复制定点通过；T3 Host 23/23，针对源替换与真实导出的 UI 2/2。检查 CSV 原生横滚最终与未改基线四步几何一致。
- XLSX 语义和边界核对共享/内联/富文本、日期、隐藏/空表、实际稀疏范围、错误和公式缓存；真实用户文件的双表、工作表固定选择器、两轴搜索及源 SHA 不变，有隔离的真实数据与系统投递/冷恢复证据。导出检查中间空格、空行/列、只读缓存、同名竞写、目录重定向、硬链接/符号链接、源版本变化、取消与真正发布后的文件状态。
- 不再执行 macOS 15.6 验收是用户决定，README 已注明；本机没有独立的 Excel 桌面参照，实际工作簿用包内值核对，不宣称 Excel 排版还原。VoiceOver 语音未单独开启，已有真实 AX 坐标和值证据；磁盘满不实写填满整盘，已有真实写入、同名、路径替换和取消故障，失败阶段会清理。不将已复现的 10 项旧 CSV Host 红项或已存在的图片标注警告称为本阶段全仓测试通过。
- `docs/features/file-viewer.md`、`find.md`、`xlsx-worksheet.md`、文档索引和双语 README 链接已检查；相关计划记录保持本地，未纳入代码提交。
- 正式 Release App 逻辑大小 62,382,028 字节（59.49 MiB），比同配置的 P1 基线增加 751,179 字节（0.72 MiB），主二进制增加 736,464 字节。未安装或发布。


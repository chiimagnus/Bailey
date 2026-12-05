# Office／PDF／XLSX 交付后独立复核

基线 `cb91b487`，macOS 27.3。按 `$plan-task-auditor`，先读取当前需求、todo、两阶段 plan、源码和提交，再查看各任务的原始 evidence；没有读取旧 audit 来形成结论。无 PR、推送或安装授权，不改用户文件。

## 任务和提交对应

| 任务 | 提交／依据 | 本次核对的产品链路 |
| --- | --- | --- |
| P1-T1 | 隔离探针，无产品提交；evidence-p1-t1.md | 比较系统与开源；Word 选择明确外开，不保留 DOCX 内嵌代码 |
| P1-T2 | f3fc814f | `Project.openFile/openLocalFile`、恢复路径 → `FileTab.readContent` → `ReadOnlyDocument` → `OfficeDocumentView`；版本不变复用、替换/删除/关闭退休 |
| P1-T3 | 978e8923 | `FileTab.pdfPreview` → Dock 分栏持有 `PDFPaneHost` → PDFKit；菜单查找/缩放、权限、链接、跨分栏/窗口、释放 |
| P1 阶段修复 | a8accf86 | 外开使用打开描述符核验的真实原件路径，不能丢弃校验结果重新沿别名打开 |
| P2-T1 | f879de07 | 固定 SPM 子集与许可证 → 包内关系投影 → 当前工作表；原值精度、缓存、日期、稀疏坐标、预算和取消 |
| P2-T2 | fb4f0ea0 | 原标签直接挂 `XLSXDocumentView`/原生视口网格 → 左下切表、共享查找、矩形 TSV；菜单跟随实际挂载窗口 |
| P2-T3 | 9f159309 | File 菜单 → 固定源版本/工作表 → NSSavePanel → 固定父目录描述符 → 临时文件 → RENAME_EXCL；原件和既有目标不改 |
| P2 阶段修复 | cd0caac0 | `sst/si` 命名空间校验；明确无关外链不阻止读取但不访问 |

已核对每个提交的文件清单、关键补丁和当前真实调用者，未将工具类存在等同于已接入。CSV 仅开放两个纯绘制类型；编辑/首行/排序语义未改。旧 XLSX Quick Look 路线、版式切换和 `prepareWorkbookData` 不在产品中；没有 DOCX/JSZip 渲染路线。

## 新发现 F-90

`ReadOnlyDocument.swift:98` 的 ZIP 完整性检查被限定为 workbook。将 PPTX 尾目录声明成员数加一，ZIPFoundation 会提前结束枚举，旧实现仍 decode 成功，违背坏包不得进入原生预览的当前契约。

- 定点 Red：`testEarlyEndOfArchiveEnumerationCannotAcceptPartialPresentation` 确实到达失败断言，不是构建失败。日志 `/tmp/bailey-office-post-audit-red.log`，xcresult `Test-Bailey-2026.12.05_03-20-54-+0800.xcresult`。
- 最小修复：删除 workbook 特例，所有内嵌 Office 包共用已有 ZIP/ZIP64 成员数校验，不新加解包器或恢复层。
- 定点 Green 进一步走真实 `FileTab`：损坏包为 unavailable、未创建 Quick Look、仍可显式外开，原字节不变。日志 `/tmp/bailey-office-post-audit-route.log`，1/1 通过。
- Office/PDF/XLSX 三组 Host 48/48，通过、零跳过。包含 XLSX ZIP64/注释正例、CRC/损坏/关系错误、容量临界、日期/精度、查找复制、源替换和无覆盖落盘；日志 `/tmp/bailey-office-post-audit-green.log`，xcresult `Test-Bailey-2026.12.05_03-22-19-+0800.xcresult`。

## 真机和构建收尾

- 9 项定向 UI 首轮 8/9。混合 Office 路由在点击文件树行时，日志明确出现正式 Bailey 和 Helium 的前台窗口中断，AX identity 失效，尚未触发文档解析。未改测试或加自动重试；原样单独复跑 1/1 通过，实际完成 PPTX 图文、XLSX 直开、Word 外开状态、坏文件拒绝和返回原表的断言。原失败日志 `/tmp/bailey-office-post-audit-ui.log` 保留；定点复验 `/tmp/bailey-office-post-audit-ui-recheck.log`，xcresult `Test-Bailey-UI-2026.12.05_03-28-34-+0800.xcresult`。不能把首轮写成 9/9。
- 其余真机场景实际通过：左下切表与离屏查找、跨窗口查找隔离、系统文件投递与冷恢复、保存面板取消及当前表 CSV 重开、面板打开时源替换拒绝旧导出；PDF 翻页/缩放/查找/锁定拒绝、原生链接、分栏和跨窗口状态。
- 导出的 PPTX/XLSX 窗口截图已人工核对，不是只检查容器存在。PPTX 中文、嵌图、图形和结束标记可见；XLSX 列 A/B/C、第一行数据、正确行号和左下切表器可见。附件在 `/tmp/bailey-office-post-audit-attachments/`。
- `make build`、`make build:release` 均退出 0，完成 `codesign --verify --deep --strict`，未安装/替换 App。日志 `/tmp/bailey-office-post-audit-{debug,release}.log`。Debug 无警告；Release 有图片编辑器既有的两处 Selector 警告（ImageAnnotationCanvas.swift:434/435），不在本次 feature 改动中，不冒称全 App 零警告。UI runner 也有 Xcode 主线程/DisplayManager 诊断，未把诊断隐藏为零。
- `phase-complete` 分别核对 P1/P2，均返回 PHASE COMPLETE。修复原子提交 `decb3abfd02716640082c744588a90624e9967cc`，只有生产一行和反例测试；本地 audit/evidence 不随该产品提交。

## Gate 与边界

P1、P2 本轮均 **Go**，F-90 已解决；本轮没有发现另一项具备源码或运行证据的阻塞缺陷。这不是任意 Office 文档无 bug 的保证。

只在当前 Apple Silicon、macOS 27.3、Xcode 27.2 运行；15.6 运行按明确决定不属本轮门禁，部署目标未改。旧证据中的容量探针、Word 真机外开、科研工作簿实际副本和性能数字是先前交付证据，本轮核对契约及对应源码，但不冒称重跑；未新装 Excel/Numbers 或完整 Office 引擎，也不承诺它们的版式保真。CSV/TSV 第一行规则仍暂停。没有发布、PR、推送或触碰用户文档。

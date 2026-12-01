# P2：控制大型内容成本

降低大型提交历史、编辑器、表格、Diff、查找、终端与富内容预览的实际 CPU、布局和内存成本，
并缩短多标签恢复及文件读取路径；保留原生交互和唯一内容所有权。
以下均为已定位的候选热点，不预设需要替换框架。先复现、测量和核对现有优化，再决定最小改动。

## 任务

<a id="p2-t1"></a>
### P2-T1 降低大型 Git Graph 的拓扑与行投影成本

`Bailey/Git/CommitGraphLayout.swift` 的 `init(commits:)` 为每条路径扫描 `reservations` 找重叠轨道，
并为跨行边生成轨道及行装饰；密集分支和长距离边可能显著放大时间与空间。
`RecentCommitsView.GraphDisplayCache` 已在后台准备行投影，`CommitGraphLayoutCache` 已按父子关系复用几何，
不再引入另一层缓存或重新实现异步发布。

对线性、密集分支、跨页边、Stash 和 Worktree 的真实图谱分别记录轨道分配、边展开、行投影和可见绘制的成本；
先确定主导项。若重复区间扫描是热点，利用按历史顺序推进的活跃区间／轨道索引，
只检查与当前路径相交的保留区间；保留既有轨道、颜色和确定性。若逐行生成大量边装饰是热点，
在现有 `CommitGraphLayout` 与绘制消费者之间收口表示，避免同一轨道区间重复保存，
只计算实际需要的行；保留真实父子关系及全部可见连线。不得为了理论复杂度增加无实测收益的数据结构。
沿 `GraphDisplayCache.update`、`buildRows` 和 `RecentCommitsView` 的发布及导航链删除被替代的重复计算，
仍使用同一展示快照、滚动高度和身份。不能因切换主题、焦点、字号、尺寸或 Ref 文本重建未变拓扑。

验证：`CommitGraphLayoutTests`、`GitGraphPresentationTests`、`GitGraphPaletteTests`、
`GitGraphWorktreePresentationTests`、`GitGraphSelectionTests`、`GitPanelVisibilityTests`，
必要时 `GitGraphGeometryUITests`／`GitGraphUITests`；相同真实 DAG 的节点、父边、轨道及颜色与基线逐项核对，
测 301／1,000／10,000 提交及多分支长边下的 CPU、峰值内存和可见显示延迟。
验证分页、切换、展开、折叠及旧任务取消。更新 [Graph](../../../docs/features/git-graph.md)。

<a id="p2-t2"></a>
### P2-T2 减少不可见编辑器布局驻留与连续缩放重排

`FileTab` 持有 `nativeTextStorage`、`nativeContentStorage`、`editorView`、`editorCoordinator`；
`SourceTextEditor`、`SourceEditorContainer.layout`、`NativeCodeTextView.layout` 负责挂载和原生布局。
`PaneContent.deactivate`、`FileTab.retireNativeEditor` 已区分切换与真关闭；隐藏时语法退役及关闭后的正文清空已有实现。
同时 `Project`、`WorkspaceDockView`、`PanelContentView` 管理可见内容和停放，
必须以实际可见性而非活动焦点决定布局需求，不能暂停仍可见的另一分屏。

在语法性能计划合并后重新追踪隐藏、停放、脱离、移动、重挂载和关闭路径；
先用 Allocations／heap、布局片段数量和 resize Time Profiler 验证哪些可丢弃布局或临时数据仍驻留、哪些重复重排。
只释放不再需要且能按需恢复的派生布局资源，保持同一原生编辑器、正文、保存基线、撤销、选区及滚动锚点；
保留系统必要的原生缓存，不用强制回收或重建 NSTextView 掩盖问题。
若平台实际约束不允许安全释放，记录证据，不引入第二套编辑器。缩放只处理有效几何变化，
避免离屏表面响应无关尺寸变化、未变属性重复设置与不必要的全篇排版；保持原生窗口拖动和分隔线连续响应。
与既有 `editor-syntax-performance` 的解析及着色改动保持单一所有权，不再重复实现调度器。

验证：`NativeEditorLayoutTests`、`NativeEditorCompositionTests`、`FileTabPersistenceTests`、
`NativePaneRetentionIntegrationTests`、`WindowOwnershipIntegrationTests`；完整 App 的窗口缩放、分屏、切签与关闭路径。
测 0／8／16／32 MiB、100k 行、复杂单行，1／24／200 标签的布局对象、峰值及关闭后稳定 footprint、
切换恢复与窗口缩放尾延迟。原字节、IME、Undo／Redo、查找、选区、可见分屏与阅读位置必须一致。
更新 [编辑器](../../../docs/features/editor.md)、[Dock](../../../docs/features/dock.md) 或 [架构](../../../docs/architecture.md)
中实际变化的所有权契约。

<a id="p2-t3"></a>
### P2-T3 降低超宽 CSV／TSV 的列几何与原生安装成本

`CSVTableView` 通过 `FileTab.delimitedSnapshot`、`DelimitedTablePresentation.evaluate` 生成表格投影，
`DelimitedGrid.install`、`prepareColumns`、`applyColumnMetrics`、`viewportChanged` 处理原生安装和列尺寸。
已有后台列准备、原生行复用、视口列虚拟化及单格增量更新；不能重复实现。
现行表格仍需维护完整列位置，列数很大时可能发生原生列安装、布局和横向查找开销。

先在当前 Release 测量 512／4096 列的首屏、跳转末列、缩放、连续横滚、编辑和开闭过程，
分离索引、投影、列度量、NSTableView 安装／布局和 AX 成本。历史 4096 列压力观察不能视为当前基线。
针对已证明热点，复用完整列几何中的有效度量、增量更新受影响列／行、限制原生重复安装和布局；
若原生 API 限制确实是根因，先验证最小局部改法及几何／命中等价，
不因极端输入重写整个表格，也不降低列数、行数、字段或字节容量来达标。
保留固定行号栏、真实多行字段、选区、拖列、编辑位置、查找、排序筛选与 Undo，
切换源码／并排时沿当前所有者取消无需求的准备，已接受的编辑仍写入同一正文。

验证：`DelimitedTableIndexTests`、`DelimitedTablePresentationTests`、`DelimitedGridInteractionTests`、
`FileTabPersistenceTests`、`CSVPreviewUITests`。测 512／4096 列 × 200 行、100,000 行 × 8 列，
空表、上限及超限、首末格、32 次双轴定位和滚动、连续编辑及撤销、关闭后原生对象释放；
核对末列仍可到达、真实 CSV／TSV 保存字节和筛选排序行为。更新 [CSV](../../../docs/features/csv-table.md)。

<a id="p2-t4"></a>
### P2-T4 减少大型 Git Diff 的重复中间数据和临时分配

此前 Debug App 的堆采样仍有未归因分配；目前没有足够证据将它们认定为 Diff 泄漏。`DiffTab` 持有原始／规范化比较内容、`display`、`editDecorations`、
折叠、编辑基线及 `nativeSurface`，`DiffEngine` 计算行差异，`recomputeDisplay`／`publishDisplay`／
`refreshEditDecorations` 将结果送到 `DiffNativeSurface` 与 `DiffTextView`。
现有长行后台字形准备和取消、增量折叠及唯一正文须保留；语法着色由已有独立计划负责。

在其合并后用真实 Worktree、Staged、历史 Diff 追踪分配来源、同一内容是否重复拆行／构建装饰／复制文本、
并排和 Unified 转换是否保留已无消费者的投影，以及频繁编辑时是否产生重叠的大型任务快照。
只合并相同版本与语义的数据，复用现有不可变源与索引，及时释放独占临时缓冲和过期产物；
原始文件字节、Git clean filter 后的比较内容及不同提交端不可错误合并。保留精确差异、跨行折叠、
编码、LFS、实时编辑与保存冲突语义。没有可归因的峰值改善则不变更数据表示。

验证：`DiffEngineTests`、`DiffGlyphWorkTests`、`DiffLongLineLayoutTests`、`DiffFoldLiveMutationTests`、
`NativeDiffTabTests`、`GitChangesUITests`。真实 1,000／24,000／100,000 行、850 KiB 病态单行、
密集小改动、重复行、完全不同文本、二进制和现行容量边界；测算法、首屏、编辑、切换和关闭的分配量及内存峰值。
验证双栏／Unified、保存原字节、基线变化及旧任务取消；更新 [Diff](../../../docs/features/diff.md) 或
[Diff 来源](../../../docs/features/diff-content.md) 中实际变化的契约。

<a id="p2-t5"></a>
### P2-T5 约束内容查找与替换的全文扫描和任务积压

`EditorFind.swift` 的 `TextFind.documentChanged` 在查找浮层展示时调用 `refresh`；
`refresh` 先取消旧任务并取 `target.string` 快照，再在非主 actor 调用 `matches` 全范围扫描。
现有压缩匹配索引、视口高亮、取消和范围映射必须保留。连续输入在 32 MiB 文档上可能重复构造全文快照、
正则和匹配索引，取消并不自动证明旧工作已退出；先测实际保留量和同时在途任务数。

复用当前文档版本及查找所有者，减少无效快照、重复编译和过期计算；
对于可证明局部修复等价的普通匹配，再考虑增量更新索引；
跨行、前后文、零宽、Unicode 及任意正则不得套用不正确的局部假设。
保持范围编辑、匹配数、导航、当前匹配、替换和可见标记精确，不人为限制匹配数量。
同一版本、选项与查询的结果复用须以真实用户语义为前提；不同查询仍及时完成。
Markdown、CSV、HTML 与 Diff 的各自查找入口只在共享根因时修改，不新增通用搜索框架。

验证 `TextFindTests`、`FindWidgetUITests`、`NativeDiffTabTests`、`SwiftMarkdownSelectionTests`、
`DelimitedGridInteractionTests`、`HTMLFilePreviewTests`；普通及密集匹配、零宽正则、病态表达式、
32 MiB、编辑与连续查找、替换、IME、撤销、关闭及模式切换。
比较准确命中与原字节，测输入至匹配完成、CPU、任务积压和峰值内存。
更新 [查找](../../../docs/features/find.md)。

<a id="p2-t6"></a>
### P2-T6 降低终端非可见表面与标签切换缩略图的开销

`TerminalHostView` 与 `TerminalParkingContainerView.mount` 已保留隐藏 Ghostty 表面和 Shell，
并设置不可见，使后端释放不必要的 drawable pool；这项已有优化不重复实施。
`TabSwitcherView` 中 `refreshTerminalPreviews` 每次打开切换器，为当前项目所有终端逐个在主 actor 调用
`TerminalHistorySerializer.previewText`；虽然每次让出执行权且只取尾部，但原生导出和同步读取仍可能阻塞。
`TerminalHostView.updateNSView` 也会调用 `activateSurfaceAfterLayout`，须确认无关重绘是否真的重复激活。

在独立 GUI 内测空闲、持续 CLI 输出、TUI、滚动及窗口缩放，分别记录 1／10／50 个终端的
主线程、CPU／GPU、IOSurface、后台唤醒及 Ctrl-Tab 首屏和完成时间。
仅优化实际重复的激活、几何、绘制和预览导出；优先按可见缩略图需求生产，
后台解析复用现有历史处理，关闭切换器真正停止未开始或已可取消的任务。
不要取消隐藏终端的 PTY 读取、命令完成、通知或 SSH 状态，不丢输出或强制降低可见终端刷新率；
保留所有原生终端身份、Shell PID、滚动、查找与 TUI 行为。
P1-T5 负责持久化历史，本任务负责交互预览和表面。

验证 `NativePaneRetentionIntegrationTests`、`NativeContentIdentityIntegrationTests`、
`DockFocusIntegrationTests`、`WorkspaceDockUITests`、`WorkspaceRetentionUITests`；
覆盖本机／SSH、长 scrollback、ANSI、持续输出、休眠恢复、前后台、多分屏、移动、切换器取消、
关闭、键盘和鼠标。实际检查进程、事件、缩略图、输入和可见渲染，不能仅测空闲内存。
更新 [终端](../../../docs/features/terminal.md) 与 [Dock](../../../docs/features/dock.md)。

<a id="p2-t7"></a>
### P2-T7 降低大量会话恢复的启动竞争与浏览器驻留成本

`WorkspaceApplication.register` 调用 `WorkspaceWindowModel.restore`，
逐个项目遍历 `Project.restoreTab`／`makeContent`。
后台文件及 Diff 已按需读正文；终端构造 `TerminalSession` 同时创建原生表面及启动环境，
`BrowserTab.init(initialURL:)` 则立即创建 WKWebView 并导航。
大量恢复项目会同时触发 Shell、WebKit、网络与 Favicon 工作。
已加载网页按现有契约由原标签持有，真正关闭时 `retireContent` 停止加载、解除观察并卸载页面。

先在 1／10／50 个终端、1／10／50 个浏览器标签、混合多窗口和 200 标签恢复中，
测进程创建、启动至窗口可交互、可见标签完成、全部恢复完成、网络及峰值 footprint。
检查恢复阶段是否能在保持已承诺的 Shell／网页恢复行为下优先完成可见内容并约束并行启动；
未经产品行为确认不得将本应自动运行的 Shell 或网页永久延迟到首次点击。
仅从未创建的恢复对象允许按需实例化，且必须符合已有恢复契约；
已创建的终端或浏览器不得为省内存而销毁重建，保留用户正在运行的进程、页面表单、滚动与历史。
网页后台脚本、WebKit 进程池及 GPU 由系统管理，不采用私有 API、强制休眠或主动杀 WebKit 进程。
检查同源 favicon 缓存、重复请求及旧导航取消，现有上限及安全边界保持。
只有证明驻留源于 Bailey 的持有或工作时才改变实现；区分网页本身与 App 的开销。

验证 `SessionStoreTests`、`NativePaneRetentionIntegrationTests`、`NativeContentIdentityIntegrationTests`、
`WorkspaceWindowsUITests`、`WorkspaceRetentionUITests`、`WorkspaceSmokeUITests`；
恢复前后台标签、离线／失败页面、表单与重定向、启动取消、关闭、重开及实际原生身份，
使用本地可控网页和合成终端任务，不将真实账户内容作为夹具。
更新 [会话恢复](../../../docs/features/session-restore.md)、[浏览器](../../../docs/features/browser.md)
或 [终端](../../../docs/features/terminal.md) 中实际变化的契约。

<a id="p2-t8"></a>
### P2-T8 减少 Markdown 与 HTML 实时预览的重复解析和重排

`FileTab.refreshMarkdown(for:)` 已按请求共享 Markdown 解析，带消费者身份、取消与 150 ms 编辑合并；
`MarkdownFilePreview` 的阅读和目录共同消费同一文档。
`MarkdownPreview` 另负责阅读行投影、正文选择、同步滚动及富内容布局；
`HTMLFilePreview` 按文本／资源版本更新，`HTMLPreview.display` 以 120 ms 合并编辑、转换文档字节并加载静态 WebKit。
不再添加解析缓存层或单独的 Markdown 引擎；语法颜色归 editor-syntax-performance，
现有 Markdown、HTML Feature Plan 的未完成行为不在本任务重新实现。

以真实复杂 GitHub README、公式密集科研 Markdown、多级引用、嵌套 HTML、Mermaid、在线图片和大型单行 HTML
定位解析、文档投影、富内容排版、资源请求、WebKit 导航及绘制的分别耗时。
当文本／主题／资源身份未变时复用已验证的派生结果，避免滚动、选区、焦点或字号变化造成无关全文解析和网络重读；
不同渲染所需的布局仍按实际视口更新。仅在可证明语义和源码坐标正确时增量更新结构，
快速编辑只处理当前版本，及时释放无消费者的 AST、布局或 WebKit 导航。
保持静态 HTML 的资源安全约束、源码定位、实时并排、公式与 Mermaid 的真实显示、错误恢复；
不通过缩短正文、禁止富内容或延长延迟换取性能。

验证 `SwiftMarkdownNativeTests`、`SwiftMarkdownLayoutTests`、`SwiftMarkdownMathPerformanceTests`、
`SwiftMarkdownSelectionTests`、`MarkdownNavigationTests`、`MarkdownResourceScopeTests`、
`HTMLFilePreviewTests`、`MarkdownPreviewUITests`、`HTMLFilePreviewUITests`、`MarkdownScrollPrecisionUITests`。
覆盖长文档、快速局部编辑、全文替换、嵌套与畸形输入、在线资源失败、主题、字号、缩放、同步滚动、
隐藏后恢复及关闭；核对像素／真实内容、源码位置与请求次数，分别记录首屏、稳定、CPU 和峰值。
更新 [Markdown](../../../docs/features/markdown-preview.md) 与 [HTML](../../../docs/features/html-preview.md)。

<a id="p2-t9"></a>
### P2-T9 降低图像、SVG、GIF 与音视频预览的解码和驻留成本

`RasterPreview` 使用 ImageIO 缩略图及原图区域解码；`SVGFilePreview` 按视口发起可取消绘图；
`GIFPlayback` 已拥有逐帧播放任务和暂停；`NativeMedia.open` 已按源身份复用媒体，
`FileTab` 持有播放器、图形视口及预览生命周期。Markdown 资源另经 `PreviewResource` 和
`MarkdownPicture` 读取及解码。上述能力已经存在，不重复建设缩略图、区域解码或生命周期系统。

以大尺寸图片、复杂 SVG、高分辨率 GIF、长音视频和 Markdown 多图片混合为夹具，
测源字节、解码后像素、图形中间缓冲、IOSurface、任务和 AVKit 关联进程分别占用。
确定同一有效资源是否在缩放、拖动、重挂载、并排和富内容显示中重复读取、解析、解码或合成；
仅在保持工作区、文件版本、权限、颜色空间、像素尺度和动画时间的前提下复用已有结果。
取消过期视口和关闭后的任务，释放不再需要的图片区域、帧、标注滤镜中间产物及临时媒体文件。
已接受编辑、原像素、HDR、矢量缩放、活动播放和用户设置不得被静默降级；
不强制暂停应继续播放的音视频，不盲目增设全局图片缓存或将源矢量变成低清 PNG。

验证 `RasterRegionDecoderTests`、`PreviewScrollViewTests`、`ImageAnnotationTests`、
`SVGArtworkTests`、`NativeMediaFileTests`、`NativeAudioTimingTests`、
`RasterFilePreviewUITests`、`SVGFilePreviewUITests`、`ImageAnnotationUITests`、`NativeMediaFileUITests`。
按现行容量、设备实际像素和原有格式范围验证大文件／动画／透明及色彩、连续缩放、播放／暂停、切换、导出和关闭；
分别核对真实渲染、文件字节、媒体时序与关联进程／暂存清理。
更新 [图片](../../../docs/features/image-preview.md)、[标注](../../../docs/features/image-annotations.md)、
[SVG](../../../docs/features/svg-preview.md) 与 [媒体](../../../docs/features/media-playback.md) 中实际变化的职责。

<a id="p2-t10"></a>
### P2-T10 减少文件打开、重载与解码的重复 IO 和整份缓冲

沿 `FileTab`、`DiffTab` 的加载／重载和 `WorkspaceBackend` 进入
`LocalWorkspaceBackend.read/readPrefix`、`SSHWorkspaceBackend.read/readPrefix` 以及
`TextFileEncoding.decode`。文本编码识别已支持 UTF-8、BOM、显式声明和旧编码推断，
不能将编码正确性当作性能负担删掉。现有文件／Diff 的取消、保存版本检查和原文保护同样不能重复实现。

以真实本机／授权远端文件追踪 stat、探测、读取、解码、原生正文安装和显示，
确定预览／源码切换、连续选择、同一文件变化通知或重挂载是否触发可消除的重复 IO、字节复制和中间全文。
分别测普通 UTF-8、UTF-16、旧编码、二进制、空、容量边界、文件替换及异常文件；
如果可用已读取的完整字节或可靠文件版本，则复用现有快照，避免同一版本重复探测或转换。
共享仅限相同后端身份与版本，禁止跨机器、跨保存基线或通过路径相同推断内容相同。
远端断开、文件变化、错误恢复及显式重新打开仍按既有契约核验。
不绕过版本检查、保存冲突、安全资源读取或编码往返；不引入另一份可写正文。
P2-T4 负责 Diff 差异中间数据；语法计划负责着色，不重复优化这两条链。

验证 `FileTabPersistenceTests`、`NativePaneRetentionIntegrationTests`、`SSHFileTreeLiveTests`、
`NativeDiffTabTests`、`FilePreviewWorkspaceUITests`；测 0／64 KiB／1／8／16／32 MiB、
病态长行、远端慢响应、读写竞争、错误编码、NUL、改名删除与冲突。
保持实际打开、重载、保存原字节、选区、Undo 及取消正确，
比较读取次数、字节、解码 CPU、首屏和峰值内存。
更新 [文件查看](../../../docs/features/file-viewer.md) 与 [编辑器](../../../docs/features/editor.md)。

## 阶段验收

每项先在语法重构完成后的基线上复现对应热点，按 [P1 的测量和隔离要求](plan-p1.md#阶段验收)
执行受影响宿主测试、必要 App GUI 及 Release 对照，阶段内核对现有性能预算。
除各任务专属条件外，覆盖所有适用的空／小／中／大／超限、Unicode／特殊路径、本机及获授权 SSH、
干净／脏／只读／失败／冲突、首次／热开／连续切换／关闭／重载、并发任务和乱序结果；
主题、字号、折行、窗口大小、分屏及焦点组合按实际功能遍历。对原生改动以像素、真实命中、
原始文件字节、实际滚动与输入及对象所有权为断言，不以状态字段代替。
记录 CPU、主线程、完成延迟、峰值与稳定内存；减少重复执行和分配必须有相同工作量的证据，
不能仅因缓存丢弃或推迟渲染而产生表面改善。未复现热点／无有效收益时保留实现并记录结论。

# P1-T3 首开准备

基线 `3b0d6498`。内置查询只有缓存负责读取、继承合并和编译；同语言、同种类共享一个结果。
文件读取／宽度准备不需要等待查询，接受正文后只把本次 UTF-16 坐标索引交给当前原生视图；已就绪的直接接手，
未就绪的异步交付。正文不等待语法。失效的索引会取消，仍活跃的其他文件可以继续使用共享查询。没有磁盘缓存或提前解析树。

## 实测

M1 Pro、macOS 27.3，Release 宿主、每次启动新进程使 Swift 查询缓存为空。用同一测试，
真实本地文件和 FileViewer／TextKit 2；关闭换行，源文件 472,563 B（CRLF、中文、组合字符和 emoji）。
“热”是同进程另一份相同字节的新文件。每格一次，毫秒；从宿主挂载动作开始，不含 App 启动，
也不是冷磁盘缓存。正文可用含读取、解码和几何；查询、挂载和正确颜色按首次观察记时。

| 工况 | 正文可用，改前 → 改后 | 查询可用 | 原生视图挂载 | 首次正确 TextKit 属性 |
| --- | ---: | ---: | ---: | ---: |
| 首次冷 Swift | 153.20 → 156.31 | 264.89 → 160.49 | 153.20 → 156.31 | 264.89 → 191.38 |
| 同语言热打开 | 57.21 → 61.74 | 1.32 → 9.61 | 57.21 → 61.74 | 111.19 → 118.43 |

诊断版只提前查询时，冷属性为 186.12 ms；总是异步交接索引时为 217.60 ms。
同一格式的 9 对热打开将实际新文件与预读控制交替测试。直接交接前，原生挂载到解析协调器
中位 5.77 ms；已就绪直接交接后，9 次均在同一观测点，比首次观察快不等于耗时为零。
真实打开到正确属性中位 122.24 → 116.23 ms，预读控制 112.99 → 112.52 ms，
协调器到属性约 55 ms。可以确认交接的额外调度，不将全部冷样本差异归给它，也不声称比旧版本热打开更快。

这次只在非前台宿主观察渲染属性，没有复测窗口彩色像素；
P1-T1 记录的属性到像素等待未解决。未测每种语言的首次窗口或 APFS 冷盘。
根树提前解析仍归 P2-T1。

同一私有夹具及原始记录在 `.build/editor-syntax-performance/P1-T3/`，不另维护测试运行器。
夹具 SHA-256 `2d7c5aeeb410dffe63cb1c07de4e3a6388b8dba7c7ed12d1d2d65abf366e9796`。
将 `cold-probe.swift` 临时放到 `BaileyTests/Editor/SyntaxColdSourcePreparationProbeTests.swift`，
用 `make test CONFIGURATION=Release VERSION_FLAGS=SWIFT_ENABLE_BATCH_MODE=NO ONLY_TESTING=BaileyTests/SyntaxColdSourcePreparationProbeTests/testMountedRealFileViewerSeparatesLoadQueryAndFirstAttribute`；
每组只选这一条，可选 `SOURCE_PACKAGES` 指向现有锁定缓存。改前和最终 XCResult 均为 1/0/0；
热配对使用同目录的 `warm-probe.swift` 及 `testRepeatedWarmPreparationAndMountedCoordinatorTiming`。

## 所有权验收

定点 Release 17/0/0（含临时热探针）。三名同语言 TypeScript 调用复用一个对象，
同时请求独立的 TSX；未请求的 Python 未被预热。取消的调用不发布结果，
无人等待时固定任务仍可结算。缺失 Swift 注入不重试，固定 grammar 的错误查询返回空。
单独 Release 1/0/0：同一轮打开两份 Rust 和一份 Go，三个 FileTab 的读取分别挂起时，
两种查询已经就绪。Rust 共用一个查询，Go 独立；按不同顺序放行读取，每份文件保有自己的原生文档、
原始字节和一次性语法输入，不接收其他文件的结果。同字节刷新不生成第二份准备。
只预览不提交源码索引，真实失败读和 PNG 伪装成 Swift 都不交付。隐藏时改名、同字节重载、当前可编辑正文、关闭后迟到结果、
真实 Markdown 嵌入、阅读代码块与 Git Diff 均有定点控制。
另用真实 Markdown 根 query 先匹配标题标记再取固定注入，验证两阶段可独立完成；
不据此宣称录到了根颜色与嵌入颜色两个可见帧。

独立非前台 FileViewer 生命周期验收 1/0/0：离屏释放协调器，再显示复用原生滚动视图、
恢复原滚动位置；真正退役清空旧编辑器。同一路径写入新字节后重新打开，
使用新编辑器和文档、复用同一个 Swift query，磁盘与可见正文保持一致。

# P1 — 基线、真实解析吞吐与首开准备

**交付结果：** 量化从打开到正确首屏颜色的关键路径，优先消除实际 parser 输入成本和冷语言准备等待；源文件读取、解析准备、首帧渲染不再无谓串行。

依据 [idea.md](idea.md) 和 [research.md](research.md)。以 docs/testing-performance.md、docs/dependencies.md、AGENTS.md 为约束。已知候选热点不是预先证明的因果；先测再改，避免为假设增加永久框架。

<a id="p1-t1"></a>
## P1-T1 建立首帧着色与解析吞吐的真实性能基准

### 实现入口

- FileTab.reloadFromDiskIfClean（Bailey/Editor/FileViewerView.swift）、SourceTextEditor.makeScrollView、NativeCodeTextView 的显示周期、SyntaxHighlightCoordinator、TreeSitterClient、Highlighter 和 TextKit 属性提交。
- 复用 BaileyTests/Editor/NativeSyntaxHighlightingTests.swift、HighlightQueryCacheTests.swift、TextCoordinateIndexTests.swift、NativeEditorLayoutTests.swift，以及 BaileyUITests/Editor/EditorHighlightingUITests.swift。历史 insertText 计时仅保留为一项，不替代实际语法完成计时。

### 交付

记录同一操作的时间点：点击/文件请求、读取与解码、语言资源读取/合并、TSQuery 编译、文本快照/坐标准备、parse 开始结束、实际视口建立、query/predicate/injection 开始结束、属性提交、实际文字与正确颜色出现的显示帧。只增加必要测量入口，采用现有原生测试及 signpost/Instruments；不在正式 Release 开启测试设施，不建立第二套测试运行器。

真实像素以确定字体、主题和已知 capture 的样本校验，在真实可见窗口记录首帧和下一帧；
在现有隔离测试环境可取得屏幕捕获权限时，用 ScreenCaptureKit 的目标 Dev 窗口、
complete frame、displayTime 和单调时钟对齐点击及真实帧，先用受控颜色变化校准采样能力。
不得录制用户正式窗口、改系统权限或在产品引入录屏依赖。
如果采集无法分辨相邻显示帧、样本漏帧或可见窗口受遮挡，记录不确定区间/缺口，
该样本不能证明同帧达标。普通 XCTest 截图仍用于稳定颜色，不作为首帧时钟。
测试必须能识别“先黑白、后补色”。单纯收到回调、语法树有 root、enumerateRenderingAttributes 或 UI test 的等待结束不算完成帧。区分文件 IO 与计算，控制显示刷新率、窗口尺寸、视口起点，保持测量工具的开销可解释。

普通真实样本及 256 KiB、1/8/16/32 MiB、100,000 行，区分代码结构/捕获密度与行数；全部已有 grammar 使用可复现的代表样本；Swift、Markdown/嵌入语言、HTML、TSX、C/C++/Rust 等高频与复杂样本重点增加。覆盖文本无高亮对照、已准备语言、真实冷语言、独立冷进程、打开新文件、关闭/重开、切换已打开文件、恢复中部/尾部位置、wrap 开关、缩放及主题。

常用热场景至少 30 次，P95 目标的冷场景也尽量 30 个独立样本；不足时仅报告样本数、中位数和最大值，不伪造 P95。记录 HEAD、工作区是否有变化、硬件、OS、编译模式、系统负载、刷新率、实际样本大小、CPU/RSS/峰值内存、parser read 回调次数及分配、query 数量/捕获量、队列峰值、UI 主线程最长连续占用。记录初始 baseline 及每任务同条件 A/B 数据。

外部对照：若本机已有 Zed/Helix/VS Code，使用同样公开文件和各自真实启动/打开方式，记录版本、语法机制、首次颜色和输入帧，不要求它们采用相同语言引擎或把结果混作 parser MB/s；未安装不擅自安装。Tree-sitter 核心对照用锁定 grammar/runtime、相同输入和同等完整解析结果，独立于编辑器 UI。

### 额外实验：从 Zed 反推性能瓶颈

以同一个锁定 grammar、同一份可复验文件和同一份编辑序列，建立以下逐项去耦的 A/B 对照。
每次只改变一项，缓存状态按真实冷/热分组。既记录工作量也记录时间，避免只调优一项路径。

| 对照 | 关键观测 |
| --- | --- |
| 原生纯文本 / 同文件完整高亮 | TextKit 固有成本、真实增加的着色成本 |
| C parser 连续 UTF-16 / 现有 Swift reader / 候选快照 reader | 解码、编码、回调、分配、复制、parse 及峰值 |
| 全量冷 parse / 旧树增量 / 合并 N 次 edits 后增量 | 节点结构、changed ranges、读字节、延迟和 CPU |
| 创建 parser/cursor / 当前任务独占复用 | 创建、reset、setLanguage、included ranges、查询成本和高水位；只有创建成本证实为热点才进一步比较共享复用 |
| 纯 cursor 匹配 / 加谓词 / 加捕获归并 / 加 native 属性与像素 | 每一层耗时，匹配和属性数量，是否引发重复布局 |
| 冷 query / 缓存命中 / query 与读取并行准备 | 首次资源、编译、等待、启动竞争与峰值 |
| 根语法 / 注入匹配 / 子语法 / 实际组合着色 | 各片段数量、重复计算、失效传播、首屏最终完成 |

禁止使用 parser 仅返回非 nil 或 root.length 作为正确性指标。
以独立完整连续输入解析作为第一层 oracle，逐节点核对类型、named/extra/error/missing、起止字节与点、
字段及子节点；第二层核对含谓词、directive、重叠优先级与嵌入的规范化 captures；
第三层核对原生实际颜色和保存字节。
独立 oracle 不能调用被优化的 reader、增量调度或缓存。
同一语法规则下所有可比较输出应相同；对于原来即存在的错误需单独建 Red 并修复，不能以旧错误为标准。
DiffSyntaxOracle 与 production 共用 Query/Predicate resolver，不能作为所有语义的独立 oracle：
在可合法复用的上游 grammar corpus/highlight 测试与人工显式期望中建立额外参照，
包含同一个 capture 起点不同优先级、metadata、多段注入、负例及错误恢复；
不把首次从待测实现生成的结果直接保存为 golden。
记录 grammar、query、fixture 字节 SHA-256、来源及许可，使用现有 Host Tests 组织，
不全量复制所有外部仓库或安装另一套测试系统。
逐 grammar 执行实际能取得且与版本相符的上游 corpus/highlight 用例，
不能取得的列明；不匹配版本的 corpus 不作为现有 grammar 必须通过的硬标准。
用测试内负对照证明 oracle 能发现截断读、错位 capture、错误 precedence、缺失子语言及延后颜色，
不能让一个有颜色的错误画面、被截断的树或双方共有缺陷通过。

P2 将旧逐编辑队列及多次回调协议收口；P1 先确定稳定快照输入和锁定 API 的最小实现。
若现有 wrapper 能满足输入、增量和取消契约即复用；缺失的公开 C API 按 P1-T2 处理。
不另建两套完整后端来做 A/B，也不保留兼容 feature flag；
基线保留旧实现的测量与独立 oracle 即可。


基线输出 CPU 时间和墙钟时间、原始分位样本、MiB/s、每次编辑的输入读取和复制字节数、native 工作量，
以及显示真实颜色的帧，而非单凭模型数据就绪。
冷启动测量区分 App 冷进程、语言冷 query、热语言新文件、同文件热返回；
磁盘页缓存无法安全控制时如实记录，不通过 purge 或清理用户系统来伪造冷态。
同一运行中使用单调时钟；实际刷新时间以显示采样校准，不以 XCTest screenshot 调用耗时当作帧呈现时间。
完整测试范围见 [P3 覆盖核销矩阵](plan-p3.md#覆盖核销矩阵)，P1 完成前核销与基线、reader、资源准备相关的每项。

### 验收

测量能稳定区分 query 冷编译、真正 parse、主线程谓词、注入语法与 TextKit 绘制，并能复现用户肉眼见到的延迟或诚实证明未复现。保存可复验命令和原始数据至任务证据；不先设想最佳结果。保持现有测试与正常原生行为。已测范围及尚未核销条件见 [P1‑T1 实测证据](evidence-p1-t1.md)。

<a id="p1-t2"></a>
## P1-T2 缩短 Tree-sitter 真实解析与文本输入路径

### 根因验证

当前 SwiftTreeSitter 0.25.0 的 Parser.readFunction 默认 2,048 字节，逐块 String.Index 转换、重新编码、分配/复制；对长文档和 Unicode 的实际成本需要拆开测量。对锁定 Tree-sitter 0.25.10 与现有 Vendor/BaileyGrammars、TSX，以相同文本和语法对比：

1. 现有 reader；
2. 首次全量 parse 采用连续 UTF-16 输入；
3. 可供增量解析和谓词读取的同版本稳定缓冲/分块 reader。

测转换、分配、parse、changed ranges 的独立耗时及内存，不以略过全文、谓词或把 UTF-16 当 UTF-8 提速；评估首次与增量采用同一稳定输入方案是否更合适。

### 实施

选择 Zed 式稳定快照输入与资源复用中实测有效的部分，而非对现有固定 chunk 反复调参。
若固定 2,048 byte 的 reader 导致读取截断/分配热点，应在负责 byte 输入的最小公共层解决，
不在 Swift、Markdown 或某个调用点加特殊分支。
不依赖 Swift Character、规范等价 String 比较或可变 NSTextStorage 跨线程读取；按精确 UTF-16 code units 验证。
在全部 21 个 grammar 上执行至少一次真实完整解析与编辑 oracle，并对每个 grammar 的外部 scanner、
错误恢复及非连续读取行为做实际适用测试。

解析资源与树分离，优先沿现有文档/后台任务复用 Parser；独立 QueryCursor 仅在实测创建成本显著时复用。
不预建全局池；已测创建/初始化热点不足以证明共享池有净收益时保留简单独占资源。
复用前确保 native 工作完成，按锁定 API reset 取消状态、language、included ranges 及 query 范围/上下文。
Parser.internalParser 是 private；禁止通过 Mirror、unsafeBitCast 或私有指针访问 C 对象。
若确需 C progress/cursor 选项，在已有包内维护最小、固定且可复现的公开适配，
或者以公开 C API 替换相应调用（一个实现），不修改 .build checkout、不引入第二 runtime。
核对 SwiftTreeSitter/TreeSitter 实际 product、模块访问与 Swift 6 隔离；
P2 直接消费相同能力，不再另写 reader/取消桥。

选择证据支持的最简单输入方案，接入当前 SyntaxHighlightCoordinator/TreeSitterClient、
DiffSyntaxSource 及注入 fragment 共享的实际 parser 输入能力；
不建立平行生产 reader，移除已替代的直接 Parser.readFunction/parse(string) 调用和重复编码桥。
初次 parse 与增量 parse 可使用同一稳定输入，保留准确文本所有者；
TextCoordinateIndex 的变更与精确 edit 在 P1-T4 收口。
仅 profiler 证实具体 grammar/scanner 为主瓶颈时验证针对性依赖变更，不升级全套 grammar。
同步 docs/dependencies.md、语法文档和测试；保留实际来源许可证。

保留完整语法上下文、精确的 TSInputEdit 和树版本；不可通过返回不完整数据中止而将错误树当成功。每个输入指针仅在其有效所有者与 C 调用生命周期内使用。非 ASCII 和跨 chunk 读取必须按 C API 的实际请求返回正确连续字节，不因 Swift 字符边界而漏读或混淆 byte/point/range；独立核对 UTF-16LE、行尾、emoji、组合字符、长行、非连续 offset、编辑插入/删除替换及 Undo。

### 验收

同版 fresh parse 与增量 parse 的结构、完整捕获和原生颜色一致；稳定快照与原文保存一致。达到 idea.md 普通解析目标，或明确提交瓶颈数据及 No-Go；主要已证实的输入热点中位数至少改善 20%（如果其不是热点，记录结论而不保留无收益改造）。大型文件测完整解析吞吐及峰值内存。其他语言不出现可重复退化，所有原有正确性测试继续通过。
实测输入偏移、候选取舍与范围见 [P1‑T2 实测证据](evidence-p1-t2.md)。

<a id="p1-t3"></a>
## P1-T3 消除重复语法准备并缩短首开关键路径

### 实施

- 把固定资源读取、继承合并和编译统一归 HighlightQueryCache，按 language/kind 懒加载；
  从 SyntaxHighlighting.configuration(for:) 删除 highlightsData/injectionsData 的重复获取与配置 Data 字段，
  同步迁移 DiffSyntaxHighlighter.context、MarkdownCodeText.highlight、injectedHighlightsQuery 及测试。
  缓存命中不先读资源；固定失败不重复编译，共享等待者取消不影响其他真实需求。
  不保留 query(for:kind:data:) 的生产兼容入口；资源缺失/编译失败通过独立 fixture 或既有编译入口验证，
  不为测试向生产缓存增加任意 Data 注入接口或故障开关。
- 从 FileViewerView 实际 source 分支/打开源码意图启动准备，沿 SourceTextEditor 现有 native owner 交接。
  FileTab.loadIfNeeded/refreshWhenSelected、waitForText、restore 和 preview-only 不等于源码需求。
  对首次 source 请求，把按语言的资源准备与文件读取并行；
  在 reloadFromDiskIfClean 通过内容/目标验收并取得合法快照后，
  与 NativeMeasuredLineWidths.prepareAsync 重叠必要的稳定输入准备。
  P1-T3 只完成资源与输入的准备和真实消费；首开 root parse 的提前启动及树所有权交接
  明确归 P2-T1 与调度重构一并完成，不临时新增 prepared-tree cache、兼容 API 或第二 parser。
- reload.matches 同内容不启动新树；retireNativeEditor 只退役旧代，不能清理接受新快照的工作。
  校验实际源码需求、文档代次与语言；既有 reload/路径/可见性检查在其归属处统一，
  不新增一套文件或窗口版本管理。预览模式变化、读入后未显示、重命名、dirty/关闭和同字节刷新均验收。
- 不主动预热、序列化 TSQuery 指针或新增磁盘缓存。
  本任务立即删除 Diff 与阅读块重复资源读取及旧缓存 API；
  仍服务实际 Diff 着色的 syntaxContextTask 随 P3-T2 两侧语言和显示需求迁移删除，
  不为阶段过渡增加兼容层。

### 验收

补测：同语言同时首次打开多个文件、不同语言同时首次打开、一个等待者取消/全部取消、编译失败、
运行中改名、根语法先就绪而注入语法晚到、先完成加载后布局阻塞及其反序、隐藏项目恢复、
文件读入但未显示、文件类型误判、保存/重载期间请求失效。证明只有实际需求触发预备；
语言资源缓存的有限键集合与真实 query 数一致，初始化/预热不能抢占用户活动文件或终端/Git。
测试多个相同 grammar 文件反复挂载并核对资源读取、编译、parse 次数，拒绝重复计算。
验证缺失/错误语法资源的既有失败语义，不引入每次绘制重试。

冷启动、首次冷语言、热语言、新文件、关闭重开、恢复原视口、重新加载与改名/语言切换均实测。
证明按需读取、语言准备与稳定输入准备的重叠；已准备结果真实被挂载消费，
缓存命中无重复资源读取或编译，IO 失败与关闭不留下独占准备工作。
首帧收益按真实数据报告；P2-T1 的 root parse 交接及 P2/P3 查询、绘制、嵌入语法尚未实施的目标不冒充达标。
已测范围与限制见 [P1‑T3 实测证据](evidence-p1-t3.md)。

<a id="p1-t4"></a>
## P1-T4 收口真实编辑增量与语法坐标索引

### 根因

NativeCodeTextView.processStorageEdit 已从 pendingCharacterReplacement 取得经过核实的精确编辑，
却仍向 syntaxCoordinator 传整个 previousRange/replacement。
长行中的一次字符变化可能放大为整个段落的语法编辑；TextCoordinateIndex.replace 在行数变化时重建前缀树，
init 也扫描全文。与 NativeTextLineIndex 的原生段落索引共同产生重复遍历及大行数内存成本。
这些是实际代码路径；实际性能占比由 P1-T1 与本任务对照确定。

### 实施与决策

- 从原生 edit notification 已验真的 precise/range/inserted 获取同一真实替换描述，
  将准确的 oldEndPoint、newEndPoint、byte range 和新快照传到语法层；
  在无法证明精确替换的 IME、批量编辑、Undo/Redo 或直接 NSTextStorage 操作时，
  按现有真实通知覆盖的范围正确处理，不在 parser 端用猜测 diff 或失配坐标兜底。
  语法、保存/Find 仍各有真实消费职责；修正同源 edit，不修改其独立产品行为。
- processStorageEdit 当前先截取整个 edited 段落，再验证 precise；优先让真实精确范围的验证和消费避开无必要全文/段落复制。
  查明 attributedSubstring、storage.string 桥接与坐标/布局索引在主线程的成本。
  使用真实 1/8/32 MiB 长行，以及同字节量密集短行，测逻辑一次字符编辑产生的 TSInputEdit 大小、
  快照复制量、索引变更、TS changed ranges、查询及 native 像素延迟。
  验证没有确实需要全文重建时不扩大编辑；若原生报告不完整，先修复元数据真实前提。
- 优先复用 NativeTextLineIndex(.gitLF) 与 NativeCodeTextView.nativeLineIndexForGitLF()
  已有能力：原生段落与 LF 等价时用同一索引取得编辑前后的 point；
  裸 CR、FF、Unicode 分隔符造成语义差异时才有必要维护 LF 索引。
  不长期保留 NativeTextLineIndex 值副本造成每次 edit 数组 COW；
  比较现有 Fenwick 的结构性重建成本和单字符/换行增量的实际分配。
  若行密度/结构性编辑实测证实必须改，修改现有共用前缀计算的最小所有者，
  不再造第三份坐标树。仍区分 UTF-16 byte-column、Git-LF 与 TextKit 原生段落。
- 旧 processStorageEdit 异常通知分支 resetDocumentIndex 后直接 return、没有同步语法失效。
  用真实原生通知检查是否可达；若可达，在同一编辑边界退役不可信派生状态并重建当前实际正文，
  不默默跳过；若不可达且被新准确契约覆盖，删除冗余分支。禁止常态全文 fallback。
  首开大索引沿现有准备路径，不为所有文件都创建额外准备工作。
- 优化后只保留一条经过验证的 edit/坐标路径，保留确有独立语义的原生段落计数；
  不新增一份可写正文或永久全文副本，不将行数上限伪装成性能优化。

### 验收

以 TextCoordinateIndexTests.testHundredThousandLineStructuralNewlineEditCostsAndCoordinates、
testSeededEditsMatchDirectScanAndFreshParser、NativeSyntaxHighlightingTests 的多光标/Unicode/IME/Undo，
以及 NativeEditorLayoutTests 的真实长行模式为起点。
逐级短行/全 LF（1/10/100 万行、资源允许的百万级与原始 32 MiB 极值）；
首/中/尾插字符、插入/删除 LF、CRLF 拆分合并、裸 CR/FF/Unicode 段分隔符、
粘贴/全删、合并通知、多光标、外部替换与退役，两个索引分别与独立全量坐标 oracle 比较。
相同文本中正确字符级 TSInputEdit 的 byte/point 与精确替换一致，普通输入和局部解析达到 idea.md 预算。
密集行/长行给出前后 CPU、分配与实际峰值；单次普通局部变化不触发无必要全文索引重建，
既保留原生布局、命中、语法上下文，也不牺牲保存字节。
不能因大文件测试只用 100,000 个固定长度的普通行而漏掉极端行密度。

执行相关 Host Tests（Debug/Release），复验首开、长行、实际编辑与原生颜色。
同步 docs/features/syntax-highlighting.md、editor.md 及 testing-performance.md 的实际变化。
已测编辑范围、性能与限制见 [P1‑T4 实测证据](evidence-p1-t4.md)。

## 阶段回归

按 P3 覆盖归属逐任务执行实际相关测试与 Release 性能测量；每个有代码改动的任务在提交前运行 make build，
涉及依赖/发布构建时同时 make build:release；必要的 GUI 走隔离 Dev，保持 Makefile 锁。
P1 Gate 核对基线、输入与坐标正确性、已实现的冷/热准备效果；
首开 root parse 交接及视觉目标由 P2/P3 相应任务验收，P1 不把它们记为通过。
每任务完成时即删除被替代路径并更新实际归属文档、复验及原子提交。最终全量构建/验收见 P3。

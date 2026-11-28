# 研究依据与技术取舍

研究对象：现有 Bailey 原生编辑器的完整语法链路，而不是孤立比较编辑器宣传中的速度。本文记录源码证据和可迁移设计；不是同机跑分报告，所有待量化因果均由 P1-T1/P1-T2 验证。

## 十个证据方向

### 1. 首帧关键路径

- 本地：Bailey/Editor/FileViewerView.swift 的 FileTab.loadIfNeeded、reloadFromDiskIfClean 负责异步读取/解码、宽度预处理、版本验收和安装正文。
- 本地：Bailey/Editor/SourceTextEditor.swift 的 makeScrollView 恢复原生位置，设置语法配置；NativeCodeTextView.swift 的 install/resumeSyntaxHighlighting 在显示周期建立协调器。
- [Zed buffer.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/buffer.rs)：语法快照与文本缓冲关联，不以绘制作为语法准备的唯一触发。
- 取舍：将已请求的可见源文件之语言准备和解析尽量提前，利用读取/宽度计算时间，不等待 UI 挂载才串行启动。不能预解析未请求的恢复标签或图片等内容。

### 2. 冷语言准备

- 本地：SyntaxHighlighting.swift 的 configuration(for:) 每次读取及合并 highlightsData、injectionsData；SyntaxHighlightConfiguration.swift 的 HighlightQueryCache 已共享编译任务和结果。
- 协调器中的历史注释记录 Swift 首次查询编译约 190 ms；并非本次新测值。语法 C 文件本来已编译，不能混淆 grammar 编译和 TSQuery 构建。
- Zed buffer.rs 的版本化语法快照及 reparse 实现见下方源码对照。
- 取舍：复用现有查询缓存，将资源读取、继承合并和编译一次完成；由真实源码/阅读消费者按需启动。
  冷、热结果分开，不保存进程间指针或提前做全量语言工作。

### 3. 真正的解析吞吐

- 本地锁定 SwiftTreeSitter 0.25.0，提交 08ef81eb8620617b55b08868126707ad72bf754f。Parser.readFunction 默认 2,048 字节分块；String+Data.swift 将偏移转换为 String.Index 并重新编码；Input.swift 每次回调分配和复制。
- [Tree-sitter 0.25.10 C API](https://github.com/tree-sitter/tree-sitter/blob/da6fe9beb4f7f67beb75914ca8e0d48ae48d6406/lib/include/tree_sitter/api.h) 支持 TSInput、旧树增量解析、带 progress callback 的 parse/query options；本地锁定头文件已核实。
- [Tree-sitter Rust 绑定](https://github.com/tree-sitter/tree-sitter/blob/master/lib/binding_rust/lib.rs) 同样要求旧树先应用与新文本匹配的编辑，读取回调直接按位置提供数据。
- 取舍：实验对比现有 reader、连续 UTF-16 输入与稳定快照直接提供分块；独立测转换/分配/解析，不预设更换 parser 或 grammar。明确 UTF-16LE、代理对、组合字符和非连续读取边界；任何借用指针须在调用生命周期内有效。

### 4. 低延迟调度与取消

- 本地：Vendor/Neon/Sources/TreeSitterClient/TreeSitterClient.swift 的 processEditAsync 将每次编辑放入串行队列，保留 read handler 与版本；旧结果被过滤，但旧原生工作仍可能占用资源。
- [Zed buffer.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/buffer.rs) 当前源码：普通运行 sync_parse_timeout 为 1 ms，测试为 10 ms；实际分支在允许时尝试限时同步 reparse，失败再转后台，已有 reparse 时不重复建立解析任务。参阅 reparse 和 syntax snapshot。读取的 blob：ff49ade0827a1560a3f8e450ae1c8bf90d07e7e9。
- [Neovim languagetree.lua](https://github.com/neovim/neovim/blob/master/runtime/lua/vim/treesitter/languagetree.lua)：3 ms 分时预算，按有效范围与解析状态管理后续工作。读取的 blob：bf456648e12ef087eca3e905e1f838c89604b4d0。
- 取舍：学习有界等待和合并，不直接复制时间常量；保留全部有序 TSInputEdit，解析最新快照，允许真正中止过期工作。中止后若输入改变，按 C API reset/重建正确状态。

### 5. 视口优先

- 本地：Vendor/Neon/Sources/Neon/Highlighter.swift 的 requestLengthLimit 为 1,024 个 UTF-16 单元，nextNeededTokenRange 从带上下余量的范围取候选，可能先请求完全离屏的内容；后续请求再次 dispatch 到主线程。
- [Helix editor.rs](https://github.com/helix-editor/helix/blob/master/helix-term/src/ui/editor.rs) 的 doc_syntax_highlighter 以文档文本、实际视口行范围换算 byte range 进行语法高亮。读取的 blob：1de41d6b0ba13e632cad017e4e40cfee8ca24489。
- [Zed buffer.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/buffer.rs) 将高亮缓存分为至多 50 行的块并设置字节预算。
- 取舍：在正确全文语法树上优先当前可见范围，邻近预取后置；按密度与时间确定批量大小，而非机械固定 50 行或 1,024 单元。不能将视口文本独立解析。

### 6. 查询与谓词

- 本地：TreeSitterClient.executeQuery 将 cursor 匹配收集到 Array 后返回主线程；Predicate.Context 借助协调器的 textContentManager.attributedString 读取文本并执行谓词。
- 本地：Bailey/Git/DiffSyntaxHighlighter.swift 的 DiffSyntaxSource 已在 actor 内从同一文本快照解析、限定查询范围并求值。
- [Tree-sitter C API](https://github.com/tree-sitter/tree-sitter/blob/da6fe9beb4f7f67beb75914ca8e0d48ae48d6406/lib/include/tree_sitter/api.h) 对 tree copy/线程安全及 query cursor 所有权有明确约束。
- 取舍：共享已有快照/谓词实践，后台产出轻量、可安全跨线程的 token runs；需要跨线程的树必须使用合法副本，每次查询独享 cursor。保留捕获先后、主题映射和跨边界语义，拒绝过期结果。

### 7. 减少绘制数据与主线程工作

- 本地：SyntaxHighlightTextInterface 逐捕获转换 NSTextRange、清除并添加 rendering attribute；这是语义与 UI 之间的重要成本候选。
- [VS Code 语法高亮优化](https://code.visualstudio.com/blogs/2017/02/08/syntax-highlighting-optimizations)：紧凑 token 表示、避免重复 scope 处理。该文针对历史 TextMate 着色器，不代表 VS Code 默认使用 Tree-sitter。
- [CodeMirror highlight.ts](https://github.com/codemirror/language/blob/main/src/highlight.ts) 缓存标记并基于语法树更新装饰，blob：a1b2c679353dea41b5a7355f74f6429aff567672；[language.ts](https://github.com/codemirror/language/blob/main/src/language.ts) 有限时 ensureSyntaxTree 和 idle worker，blob：146cfa576ecd08f5d6b7b8dcae8ad55c1a11055d。它使用 Lezer，借鉴的是调度与数据表示，而非 parser 实现。
- 取舍：归一化不改变优先级的颜色区间，减少对象与重复属性更新；以真实像素验证，而不只检查模型已完成。保持原生布局及输入，不套用 Web/GPU 编辑器架构。

### 8. 嵌入语言与 Markdown

- 本地：SyntaxHighlightCoordinator.setInjectionTokenProvider 先后等待 root/injection query，按片段处理注入；willChangeContent 清除注入任务，可能使无关片段失去复用机会。配置含 Swift/Markdown/HTML/PHP/Rust 等现有语法；Markdown inline 并非当前独立支持的 grammar。
- [Zed syntax_map.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/syntax_map.rs)：interpolate、reparse_with_ranges、分层与组合注入范围。blob：70f2cfcdc2ec3d8d2ec48e94910fd4486cef786f。
- [Neovim highlighter.lua](https://github.com/neovim/neovim/blob/master/runtime/lua/vim/treesitter/highlighter.lua) 将可见范围提交给 language tree，异步结束触发 redraw；blob：676a564400d1dbd4bc5c824f7f646dc6ee17ed3b。[SwiftTreeSitterLayer](https://github.com/tree-sitter/swift-tree-sitter/blob/main/Sources/SwiftTreeSitterLayer/LanguageLayer.swift) 可应用子层编辑与 includedRanges，blob：2e81a231de227133ff64df278bfa9cceb10bca9a。
- 取舍：优先已有 root/child 工作链，精确更新当前可见、失效的片段；仅在证据说明需要时考虑 includedRanges/增量子树，不能盲目全量引入 layer 架构。

### 9. 复用、退役与共享消费者

- 本地：NativeCodeTextView.suspendSyntaxHighlighting 隐藏时释放协调器，历史 cc940382 旨在减少树驻留；未变化正文可保留原生颜色。
- 本地：DiffSyntaxSource 每侧拥有独立树与来源文本，5 MiB 缓存上限；MarkdownPreview.swift 的 MarkdownCodeText.highlight 使用共享 query、新建 DiffSyntaxSource，并限制单代码块 1 MiB。
- [Tree-sitter 增量解析 API](https://github.com/tree-sitter/tree-sitter/blob/da6fe9beb4f7f67beb75914ca8e0d48ae48d6406/lib/include/tree_sitter/api.h) 允许同一文档复用旧树，但不能将不同文档的语法状态直接共享。
- 取舍：共享编译查询、纯捕获/区间计算；保持文档独占树及隐藏后释放的已验证策略。
  不以新增隐藏树缓存解决切换延迟，先消除实际首开、重新可见后的重复工作。

### 10. 正确性与验证

- 本地：NativeSyntaxHighlightingTests 已有真实原生编辑、IME/Undo/UTF-16 等测试；testFourSizeRealFileTabHighlightedInputAndParserBudget 测 insertText 调用而非最终着色时间。2026-11-26 历史 .build/long-session-allocation/syntax-green.log 有 27 项通过、100,000 行 wrap 中间输入 P95 约 1.54 ms，不能当作本计划的首帧或解析基线。
- 本地：docs/testing-performance.md 明确冷/热、真实样本、输入预算和 native 性能验收；历史 editor-rendering-performance 研究记录过替换编辑器导致 RTL/IME 问题。
- [VS Code syntax highlighting guide](https://code.visualstudio.com/api/language-extensions/syntax-highlight-guide) 将语法 token 与可能较晚到达的 semantic token 区分，不能把不同层级、不同启动条件的结果混作同一指标。
- 取舍：原生像素/真实刷新周期、可独立复验的解析基准、同版全量捕获 oracle、内存回收与原文保存同时通过。竞争编辑器源码可证明设计，不能证明 Bailey 已达到其速度。

## Zed 优先：从源代码核对可迁移的整体机制

以下补充于当前调研，按实际执行流而不是宣传文档选型。分支链接可能变化，blob SHA 记录本次读取内容身份。

| Zed 源码 | 已核对机制 | Bailey 的选择 |
| --- | --- | --- |
| [buffer.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/buffer.rs) 1853–1969，blob ff49ade0827a1560a3f8e450ae1c8bf90d07e7e9 | 对文本 edits 插值至前景语法树，冻结语法/文本快照；若已有 reparse 则不重复启动，后台结束后核对文本、grammar、registry 变化再解析 | 一个文档一个串行所有权；仅保留活动任务与最新需求，保存准确的 edit 日志；不可把插值后的旧树冒充最新完成树 |
| 同文件 1892–1918 | 实际代码对允许阻塞的调用尝试 reparse_with_timeout，普通预算 1 ms，未完成转后台；不是整个编辑器的 1 ms 保证 | 保持 Bailey 后台解析，不复活主线程同步解析阈值。缩短输入准备、排队、取消及交付开销 |
| [syntax_map.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/syntax_map.rs) 193–210、424、577、635、856、1614–1659，blob 70f2cfcdc2ec3d8d2ec48e94910fd4486cef786f | 语法层持有语言、树和 included ranges；按 edits 插值、计算变化区域；以 Rope chunk 读取 bytes，设置语言、included ranges，使用 progress callback | 保持 UTF-16 与现有 NSTextStorage 唯一正文；以稳定缓冲的等价语义减少复制，精确编辑与片段失效；不移植 Rope/CRDT |
| [language.rs](https://github.com/zed-industries/zed/blob/main/crates/language/src/language.rs)，blob a7c72b4be02d7c008e3f5dc791f3102716e5234a | with_parser 从池取 Parser，执行前 reset 并清空 included ranges，再执行调用；避免取消后续跑上一文档 | 优先使用当前文档独占 parser；复用前核对 reset 与 included ranges，实测创建成本，不预建全局池 |
| syntax_map.rs 的 QueryCursorHandle::drop | 回收 cursor，重置 byte/point/containing ranges、max start depth；查询状态不跨请求泄漏 | 查询 cursor 可复用但必须独占租用、完全重置；以锁定 0.25.10 真实可用 API 为准，不调用 Zed 新版本才具备的 API |
| buffer.rs 152–180、4131–4220 | 每块最多 50 行、字节上限为 4 × MAX_BYTES_TO_QUERY；按需求取得块，flatten capture stack、合并相邻同类颜色；超出块预算走非缓存查询；版本变化可清空缓存 | 独立于主题的紧凑语义 runs，优先当前 viewport；按真实变化与版本判定重用，避免巨大长行和无限块缓存。Zed 当前源码也有整版清空路径，不能把它描述成所有缓存均精确增量 |
| syntax_map.rs 的 SyntaxSnapshot::drop | 明确深树释放可能慢，后台承担释放成本 | 释放树/游标/输入缓冲也属于性能链，测退役主线程耗时、实际 native 工作终止和对象释放 |

### 核心设计决策与反证

- **文档和解析资源分离。** Parser 是执行工具，Tree 是文档语法状态。优先验证同一文档的旧树可增量复用、不同文档的 parser/cursor 可安全复用。若创建成本无显著贡献或复用提高峰值内存，选择现有独占模式，不能为对齐 Zed 增加无用池。
- **唯一版本链。** 当前协调器的 highlightRevision 与 Neon 的 version、validSet、pendingSet、outstandingEdits 以及 FileTab 的 reloadGeneration 职责分散。需要收口同一正文版本的 parse/query/颜色交付契约，而不是新增一层版本号遮盖乱序。保留各层确有不同语义的生命周期身份。
- **输入不是复制后的全文字符串队列。** 锁定 wrapper 的 Input.swift 每次回调分配和复制，String+Data.swift 对固定字节区间尝试转换 String.Index；需要验证代理对、组合字形和 CRLF 断点，尤其任意 offset 的读取，不能把单个 fixture 通过当作所有边界都已正确。比较连续缓冲、稳定分块和已有 String reader 在真实 grammar 下的字节吞吐、分配量与内存，不先引入可编辑 Rope。
- **查询缓存不是第二个解析器。** 一个真实语法结果支撑当前所需范围的语义 runs；只有确有重复查询收益才缓存块。重用由实际版本、有效范围、grammar/query 和注入依赖保证。只增加缓存而继续完整重复查询/清色不算重构。
- **优先真实最终结果。** Zed 可用插值树保持界面连续，但 Bailey 的最终正确颜色仍必须来自当前完整解析及谓词结果。暂时保留明确未变化的颜色与宣告过时颜色有效是不同事情。没有正确上下文的独立分行解析、随机猜色、全量同步 parse 均不进入生产。

### 已确认的覆盖范围与环境约束

当前 Vendor/BaileyGrammars/Package.swift 列出 20 种 grammar，另有独立 TSX。
TextFileEncoding.choices 列出 UTF-8、UTF-8 BOM、UTF-16 LE/BE BOM、GBK、GB18030、
Shift-JIS、Windows-1252、ISO-8859-1，另外有声明编码/远端 Windows code page。
源码上限为原始 32 MiB（含 BOM），DiffViewerView.maxBytes 为 5 MiB，
DiffSyntaxSource 5 MiB 缓存以 UTF-8 字节计，MarkdownCodeText 单块高亮为 UTF-8 1 MiB；
三种上限含义不同，不使用同一条件替代。

本次复核 HEAD 9ec44ddf，已有其他编辑器/查找业务文件的未提交改动，
当前 MacBookPro18,3、macOS 27.3、32 GiB 内存、约 15 GiB 可用磁盘。
正式 Bailey 正在运行；没有发现 /Applications 下的 Zed/VS Code/CodeEdit 或 PATH 中的 Helix/Neovim。
这不是所有磁盘位置的安装扫描，不擅自安装或改动用户系统。
现有最低部署目标为 Apple Silicon macOS 15.6；CI 使用 xcode-27。
最低系统实机、其他 Apple Silicon 芯片、显示器、授权 SSH 和外部编辑器的实测不能仅靠本机代替。
本地功能计划更新不构建正式 App，也不影响其他工作区改动。

## 第二轮逆向核查：解析之外的实际失效点

| 源码事实 | 为什么不能只调 Tree-sitter 参数 |
| --- | --- |
| NativeCodeTextView.processStorageEdit 已验证 CharacterReplacement 精确范围，但调用 syntaxCoordinator.willChangeContent/didChangeContent 仍传 previousRange 与整个 edited 段落；精确范围传给 FileTab 和 Find | 一次输入在长段落、超长行或 TextKit 合并通知中可能扩大为大量 TSInputEdit；需要先统一真实变更描述，不在 parser 端猜 diff |
| TextCoordinateIndex.init / replace / rebuildPrefixTree；NativeTextLineIndex 的相似 Fenwick 前缀数组 | 初始语法索引按全文扫描，增删行数会整表重建；两种索引的断行语义不同，不能直接合并成一个错误的行表。32 MiB 全 LF 文本有约 3,355 万行，两份 Int 数组仅理论元素体积约 512 MiB，尚不含 native 索引、树、容器及分配余量。真实峰值与耗时待测 |
| Vendor/Neon Highlighter 的默认 no-op provider 返回空成功；receivedSet 会合并 token 范围；setInjectionTokenProvider 将 injection 查询失败/缺少子 query/取消任务的空结果继续交付为成功 | 未准备、失败、取消与真实无捕获不能混同；重新 invalidate 并不能证明旧请求生命周期完整，更不能把查询覆盖范围等同于跨范围 capture |
| SwiftTreeSitter 0.25.0 QueryDefinitions.swift 的 QueryMatch.injection 只取第一个 contentCapture 和 language，NamedRange 不携带 combined/include-children 元数据；injectedCaptureTask 解析完整 fragment 并做全范围 highlights，未递归处理其注入 | PHP 声明 combined、Rust 声明 include-children 不等于实现了它们；Markdown→HTML→JS/CSS 等分层行为也需要独立核对。不能以现有输出作为唯一正确性 oracle |
| Tree-sitter 0.25.10 parser.c 的 ts_parser__check_progress 按操作计数检查回调，external scanner 通过 C 函数直接调用；query.c 亦周期检查；api.h 提供 did_exceed_match_limit | 取消是协作式，不是精确的硬时间上限；必须区分 cursor 正常耗尽、取消与 match limit 丢弃，并测长 scanner、谓词和析构；切勿使用低匹配上限静默减少语法颜色 |
| DiffSyntaxOracle 使用生产 query/context、同一 Swift resolver；EditorHighlightingUITests 等待元素后取两张截图，比较变化像素数 | 可作为现有回归，不足以证明独立语义、每个期望捕获正确或第一帧着色延迟。需要独立期望及经过校准的显示帧测量 |

### 依赖取舍：不受 Neon 现有 API 绑架

当前 Vendor/Neon 只有 12 个被跟踪文件（含 README、LICENSE、Package.swift），
生产的 Neon/TreeSitterClient 直接 import 主要位于 SourceTextEditor、SyntaxHighlightConfiguration，
另有 NativeSyntaxHighlightingTests 对其接口的测试。它不是原生编辑器或 grammar 本身。
实际调用链确认必须替换旧的逐编辑队列与多次 callback 发布协议；
P2-T1/T2 在现有文档语法所有权内直接收口，不以旧 Neon API 为架构目标。
保留已验证的精确编辑、范围语义和正确性契约；是否保留部分 Neon 源码只看真正剩余的生产用途，
不用整份 vendor 重写来证明优化，不留下第二套可选生产后端。
实际删除依赖时同步检查 Xcode package product、Rearrange 等传递依赖实际使用、测试和许可归属。
不改写第三方生成代码，不在 .build/SourcePackages/checkouts 中留下本机专属补丁。

### 语法资源与帧测量的外部依据

- Zed 与 Bailey 的实际 Swift grammar、query、Tree-sitter runtime 版本不能假定完全相同。
  先记录两者实际 grammar 及查询来源/提交/ABI，分别做同 grammar/runtime 的内核对照和实际产品对照；
  若无法确认 Bailey 历史生成文件的精确上游 revision，用文件哈希、ABI 和现有来源记录标识，不猜版本。
- [Apple SCStreamFrameInfo.displayTime](https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo/displaytime)
  表示 WindowServer 显示帧的时刻；[帧状态](https://developer.apple.com/documentation/screencapturekit/scframestatus)
  区分 complete、idle、blank 等，[minimumFrameInterval](https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration/minimumframeinterval)
  只限制更新频率，不保证每个显示刷新周期都送达。
  已授权情况下可以对隔离 Dev 窗口使用 ScreenCaptureKit 的完整帧和 displayTime，
  校验采集帧率/漏帧和实际窗口身份；若无法逐帧观测，报告区间与采样限制，不冒称同帧。
  这不证明物理面板的光子响应时间；无需为测量给产品新增录屏能力。

## 执行前源码审查：2026-11-29

基准 HEAD 为 9ec44ddffd491b5ecc37fbb27108e582928302e7；读取的工作树包含并行 Find/Markdown/Diff 编辑，
不将其当作本计划的修改。未读取或复用既有 audit 文件的结论。
仓库仅根 AGENTS.md；同时核对全局 AGENTS、architecture、standards、development、
testing、testing-environment、testing-performance、dependencies 及 editor、syntax-highlighting、
file-viewer、file-saving、find、diff、diff-content、markdown-preview 的现行契约。
依赖定位先使用 CodeGraph；Vendor/Neon 未被索引，按实际源码全文补读 9 个 Swift 运行文件及包清单。
其它与主链无关的代码不要求无边界通读；计划范围内的直接消费者与调用链必须核对。

| 新核对的实际路径 | 问题 / 决定 |
| --- | --- |
| Project.openFile/restoreTab → FileViewerView.onAppear → FileTab.loadIfNeeded/refreshWhenSelected/reloadFromDiskIfClean → installNativeDocument → SourceTextEditor.makeScrollView | 文件读取也服务 preview-only、导航等待和离屏追加，不能把 hasReadDemand 当作源码可见需求；reload.matches 同字节必须保留旧文档；retireNativeEditor 清理旧世代，预备语法结果不能被这个清理误删或重建 |
| NativeCodeTextView.install/resume/suspendSyntaxHighlighting + viewWillMove/viewDidMoveToWindow/viewDidHide/viewDidUnhide | 首次 makeScrollView 尚未入窗也会 install 并启动解析；已有挂载与隐藏语义应收口，不加新的全局 visibility 真源；隐藏或退役释放工作是 cc940382 的明确历史决策 |
| SourceTextEditor.Coordinator.candidate(at:request:) | 生产中还有 Markdown 链接引用定义通过 syntax.tsClient.currentTree() 获取树，不能删除旧 client 后只保留高亮；用同一当前语法结果完成必要查询，保留现有 Markdown AST/literal 路径与点击契约 |
| SourceTextEditor.Coordinator.attach 的 clip observer + RestorableScrollView，DiffCodePaneView.handleScrolled/setScrollOffset/layout | updateViewportRange 只由 Files 的 scroll observer 调用；Diff 的 live/historical 源码没有该通知，布局、首次恢复、尺寸变化也不等于 clip 通知。以共享 NativeCodeTextView 实际布局/视口更新为入口，Diff 专用折叠布局回传真实非连续范围 |
| NativeCodeTextView.processStorageEdit + nativeLineIndexForGitLF；NativeTextLineIndex.BreakMode；DiffTextView.resetLiveGitLineIndex | 已有 Git-LF 复用证明 native 与 LF 一致时不必再扫描；有裸 CR/Unicode 分隔符才独立 LF 语义。不能持有长期值快照导致每次 Fenwick 数组 COW；旧点必须在索引变更前取得。原有异常通知分支 resetDocumentIndex 后直接 return，没有语法失效，须验证真实可达性并在该边界处理，不加常态全文兜底 |
| TreeSitterClient.processEdit / processEditSync / processEditAsync / currentTree / executeQuery | 唯一生产构造传 synchronousLengthThreshold:0，正常非空编辑走后台；同步阈值/默认 transformer/.zero 回退与 semaphore 使状态割裂。旧回调丢弃不清理新旧 pending；新路径直接替代队列和多次回调协议，而非外套 Task |
| HighlightQueryCache.query(for:kind:data:) + SyntaxHighlighting.configuration/highlightsData/injectionsData + DiffSyntaxHighlighter.context + MarkdownCodeText.highlight | 所有调用者命中缓存前已读取/合并 Data；配置长期持有 query 原始字节。固定内置资源应由现有 cache 按 language/kind 唯一取得、编译和保存；生产无需调用者提供同一 key 的可变 Data，也无需新增磁盘缓存 |
| Highlighter.nextNeededTokenRange / handleTokens + TextSystemInterface.apply + TokenApplication / TextTarget | 可见优先选择错误；默认空成功、可选扩大 range、多次/零次完成协议、全量清色及逐 token 提交互相叠加。收口到明确目标范围与一次当前结果，删未消费的协议/便捷 API、旧 valid/pending 与重试路径 |
| Project.makeContent.restoreTab → DiffTab.init/syntaxContextTask/reload → recomputeDisplay/expandRun | 恢复 DiffTab 即启动 query 任务及读取，包括没有离线着色需求的历史原文。语言任务绑定 init path，旧侧 origPath/实际 resolvedWorktreePath 可不同。移除构造期语法副作用，真实显示需求按接受的各侧源语法准备 |
| DiffTab.captureVisibleSyntax → DiffSyntaxHighlighter.visibleRanges / DiffSyntaxSource.captures → DiffDisplay → DiffNativeSurface.apply → DiffCodePaneView.setReviewDocument | visibleRanges 指折叠投影全部展示源行，不等于屏幕可见；着色后重新 publishDisplay 新 id，构造新 attributed 文档、全长比较属性。保持现有折叠与投影；从真实 pane/row 范围查询，单独提交颜色，不能重新安装相同正文/装饰 |
| Project.retire(.diff) → DiffTab.retireNativeSurface / DiffNativeSurface.retireNativeDocument | 真关闭时只退役原生 surface、更新 targetGeneration；syntaxContextTask/displayTask/editTask/reloadTask 的取消主要在 deinit。需要在真正 close 终止独占语法/派生工作及缓存，不能依赖 SwiftUI 延迟释放 DiffTab；原保存否决先行 |
| MarkdownCodeText.Request / mappedText / .task(id:) / highlight | Request 合成 Equatable/Hashable 使用 String 规范等价；源码变化可能字节不同却同 identity。每次 task 先清色、新建 DiffSyntaxSource、主 actor 批量构造 attributed string；语法缓存不能归 Diff 模块，保留真实块 owner/源位置，避免重新解析同版、过期发布及重新排版 |
| 锁定 Parser.swift、Input.swift、Query.swift 与 C API | Parser.internalParser 私有，不能在 App extension 取得指针实现 C progress；确需 API 时用依赖自身的受控补丁或直接公开 C API 统一封装，不能在 checkout 私改或 unsafeBitCast。Query cursor 的部分结果与 match limit 也须可辨 |

历史决策从 git commit 正文读取，不使用审计结果作为现行验收：
cc940382（20 编辑器语法活跃分配 67.8→2.1 MiB，隐藏树释放）；
a03bf886（唯一原生正文、精确替换）；c9d7413f（native/Git LF 复用，Diff 5 MiB）；
114ed712（测宽前移）；d1e6cb94（32 MiB 按编码字节，拒绝超限写入）；
9840afc1（注入 await 不强持有编辑器）；8ce6d0da（删除 Diff 全文测试专用生产入口）；
504c8091/d93ccc0e（折叠缓存与按字节同一性）；551c573e（先显示几何再补色、可编辑侧不重复 offline）；
55bdab43（Markdown 源码导航依赖真实语法及目标身份）。
这些是不可随意推翻的行为约束；历史测试数字仅作对照，不能冒充当前测试。

### 简化决定

- 删除无实际生产需求的全局 Parser/QueryCursor 池、隐藏树缓存、主动全语言预热方案。
  只保留 P1 的实测对照，不把试验路线写成默认生产状态。
- 不引入多层状态机、CRDT、第二文本缓冲、独立测试 harness、运行时兼容开关；
  使用现有文档所有权、现有 query cache、已有 native LF 索引及现有 XCTest。
- 删除旧接口时按真实引用迁移 SourceTextEditor 的引用定义查询及测试，
  不为 tests 保留可变 tokenProvider、requestLengthLimit、旧 client 全文入口。
  第三方许可证按实际复用的源代码和资源保留，不按是否仍链接 Neon 一刀切。
- 不把真实数据保护当冗余围栏：版本/文档身份、取消、字节和编码验证、已失效 TextKit 生命周期、
  UI 线程约束、关闭保存保护均是现有实际契约；删除重复检查应先证明由唯一 owner 保证同一不变量。

## 尚需证伪

本次没有重新构建或运行性能基准，也没有得到各编辑器在本机、同文件、同启动条件下的比较数据。公开仓库源文件读取与本地锁定依赖检查提供了实现证据；macOS 直连 raw GitHub 遇到 DNS/连接问题。以上十个方向是已检查材料的主题归纳，不冒充已经完成逐轮三路全文搜索的定量调研。各外部工程取其设计思路，不复制实现或依赖其未来版本。P1 先定位实际占比，再决定实现幅度；如需对比未安装软件，先取得授权。

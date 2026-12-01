# P2 — 最新版本优先、视口查询与原生首帧

**交付结果：** 快速输入不积累过期 parse；真正可见的文本先查询、先提交正确颜色，滚动和切换没有可感知的补色等待。

P1 的输入/资源准备、基线及 P1-T4 精确 edit 是前提。
以 Zed 的文档快照和增量语法为参考，详见 [research.md](research.md)。
直接替换现有逐编辑队列和多次回调契约，保留全文正确解析及 TextKit 2，不另外套一层调度框架。
同一任务完成迁移、旧入口删除、测试与文档，不留兼容后端。

职责边界（是对现有所有者的收口，不要求新增这些类型）：

| 责任 | 真源及生命周期 |
| --- | --- |
| 正文、Undo、保存 | FileTab/实际 Diff 文档及其原生 NSTextStorage，唯一可写 |
| 语法工作输入 | 同一正文版本的不可变快照和有序编辑；后台只读 |
| 解析结果 | 该文档、grammar 和版本的 Tree 与必要子树；不能跨目标混用 |
| 调度 | 现有 coordinator/client 的统一业务所有权：活动 parse、最新需求、有界查询/子语法工作 |
| 着色 | 当前视口所需的紧凑 capture runs 与 native 临时属性；布局由 TextKit 2 负责 |

一个新版本进入时，旧版 pending/valid、缓存、任务和坐标的处理必须由同一真实编辑序列派生。
查清当前 highlightRevision/version/validSet/pendingSet/outstandingEdits/reloadGeneration 的责任，
删除被替代的重复状态和回调路径，不另外维护一套相互对照的版本机制。
不同生命周期身份（文档、重载、视口）只在确有独立语义时保留。

<a id="p2-t1"></a>
## P2-T1 合并连续编辑并真正取消过期解析

### 根因

Vendor/Neon/Sources/TreeSitterClient/TreeSitterClient.swift 的 processEditAsync 与 outstandingEdits 保留每次编辑的工作和快照，过期结果检查只能阻止错误显示，不能节省已经排队的原生解析。必须解决工作本身而不仅是回调。

### 实施

- 以现有 SyntaxHighlightCoordinator 的文档展示所有权为入口，
  收口 TreeSitterClient 的 parser/tree、活动工作与最新版本需求。
  同一文档至多一个 root parse 在途，后继需求合并为最新目标；只留必需的准确 edit 序列，
  不逐编辑保留 ReadBlock/全文 String。解析前将旧树按序对齐最新文本版本；
  只有 edit 链确实不能合法衔接才从当前完整快照重建。
  P1-T3 的首开输入、语言准备与真实源需求在此接到同一 parser owner；
  在真实 source 请求已接受对应快照时提前启动 root parse，与后续布局准备重叠；
  挂载消费同一 owner 的结果或在途任务，不另建缓存或重新 parse。
  文本可用不等待颜色，隐藏/关闭或接受不同代次时终止实际工作。
- 从旧树到新树计算 changed ranges；同长度编辑、谓词变化、注入和高亮失效仍需显式覆盖实际编辑范围。保留 Neon 中已正确的坐标变换，不能只取 Tree-sitter 结构变化。
- 使用 P1-T2 稳定输入与锁定运行库的公开可续跑检查点。macOS 实测 4 ms 检查预算能及时结束可在原生检查点取消的过期工作，不必另 vendoring；现有 C 回调与超时共用检查点，超长单一 token 可能两者都不中断。Task.cancel 不等于立即停止 native；取消后输入变化必须 reset，不能发布中断或过期树。正常非空编辑始终后台，不设拒绝健康解析的总时限。
  TreeSitterClient 的同步分支、synchronousLengthThreshold/synchronousContentLengthThreshold、
  nullable transformer 与坐标 .zero 回退、逐编辑 outstandingEdits/queue/semaphore 及逐完成变换范围
  随新契约一起删除，保留确有必要的精确 TSInputEdit 与失效变换。
  不可通过 DispatchQueue/OperationQueue/Task 多层包装维持旧同步/异步 API。
- 标签隐藏/关闭、重载、改名/语言改变、切换项目/远端连接、进程退出通过现有生命周期统一终止相关所有权。过期完成/错误不得清除新 pending 或触发重复请求。
- 对照 Zed 的 interpolate + reparse，优先复用上一棵有效树；
  不预建一份前台插值树或额外版本时钟。只有当前完整 parse 成功可发布新语法；
  过渡期间保留已证明未变的现有颜色，不用不完整树向用户交付结果。
- 连续输入下取消策略不能无限饿死当前可见文档。比较让有限在途增量完成并追最新、对昂贵陈旧任务提前取消；调度由可见需求、最新版本和真实预算驱动，不采用固定延迟 debounce 掩盖问题。停止输入后必须自然收敛，无需用户滚动或再次输入触发。
- 多可见文档沿已有 Swift 并发能力并行；不可见文档无 root 工作。
  不另建全局线程池或优先级状态机；用真实多分屏、压力样本证明既有工作不会淹没执行器，
  若确有必要才在共享工作入口限制并发。
- 退役包括 C tree/cursor 和输入缓冲真正析构的成本；深树释放不能在 UI 阻塞，不能借后台释放无界堆积。
- Markdown 源码导航已由 `FileTab.sourceNavigation()` 的现行源码索引负责，不依赖高亮树。
  不把导航重新绑定到解析队列；回归引用定义、脚注排除、字面路径、目标身份、焦点及安全链接边界。
  将测试用 tsClient.currentTree、locationTransformer 改为真实当前语法快照/结果的断言；
  P2-T2 移除 requestLengthLimit 时同步迁移对应测试，不为旧测试保留生产兼容 API。
  若本任务替代 TreeSitterClient 但仍消费 Neon 的高亮接口，删除已无调用的 client 与转发扩展；
  P2-T2 对仍在使用的高亮路径直接收口，禁止同一入口存在新旧两套。

### 验收

用连续快速键入、粘贴、跨行编辑、IME marked text、Undo/Redo、文件重新加载，及在故意昂贵的解析/查询期间切换标签复现真实旧工作。记录活动、排队、取消、原生计算结束、快照峰值、最新版本变成完整正确颜色的时刻。不得只断言 cancellation flag；证明 native 工作退出或不再占有资源。对照 fresh parse 验证全部编辑后的树、捕获、颜色与字节。普通局部 parse 目标 P95 ≤8 ms，输入预算保持不退化；大型文本队列和内存有界，持续输入停止后迅速追上最新版。

实测方法、结果与边界见 [P2-T1 证据](evidence-p2-t1.md)。

<a id="p2-t2"></a>
## P2-T2 将视口查询和谓词移出主线程并优先可见内容

### 根因

Highlighter.nextNeededTokenRange 的 1,024 单元固定请求与带离屏余量的候选可能制造多次往返；TreeSitterClient.executeQuery 后台匹配但在主线程执行 Predicate.Context 与 attributedString 读取。两者共同影响首屏和滚动颜色。

### 实施

- 将实际视口通知放在 NativeCodeTextView 的现有布局/显示生命周期，而不是 Files 独有的
  SourceTextEditor.Coordinator.attach clip observer。核对实际 TextKit 布局完成的时序；
  DiffCodePaneView.handleScrolled/setScrollOffset/layout 经过同一入口，
  首次恢复、尺寸/折行/字体变化、远跳与折叠后的非连续 source range 均更新。
  折叠范围不能用包含大量不可见正文的 viewportRange 包络冒充实际可见。
  有效视口尚未建立时不查询文首；只请求可见失效区域，必要邻近预取后置。
  删除旧 Files 专用语法通知和 Highlighter 固定 span/lookahead 逻辑，
  不新增另一套 clip observer 或强制额外 layoutViewport 调用。
- 从 P1 的同版本稳定文本快照在工作线程完成 query cursor、谓词文本读取和捕获计算；不跨线程访问 AppKit/text storage。采用合法 tree copy 及每次独立 cursor，保持现有不可变 Query 缓存。使用 DiffSyntaxSource 已证明的限定范围/谓词设计，避免增加重复的工具层。
- 保留树的全文上下文。查询返回可能跨可见范围的 capture，要按正确区间、现有优先级和谓词处理后裁剪可提交部分；跨行字符串、注释、嵌套与边界捕获不能因只看视口而消失。
- 学习 Zed 的 flattened runs 与分块结果；先一次查询实际所需范围，使用有界 runs 和现有有效颜色。
  只有冷查询/相邻滚动/远跳的实际重复查询成本证明有净收益时才保留小型当前文档块缓存；
  不先扫描全文建块表，不枚举大量固定 16/32/50/100 行参数调优。
  长行与跨区间捕获保持全文上下文；块有效性由当前文本和语法依赖决定，不增设多级缓存。
  主题从同一语义映射，不重新 parse 未变正文；隐藏仍释放独占树。
- 将“查询请求覆盖范围”与“返回 capture 的范围”明确分开。
  跨区间 capture 必须保留完整谓词/优先级上下文，最终只提交实际验证的目标范围；
  Highlighter.handleTokens 中把 token ranges 并入 validSet 的行为不得导致离屏未经查询的范围被误标有效。
  从初始化无 provider、root/query/child 尚未就绪、取消、失败/超限到成功无捕获，
  每种状态按真实结果区分；只为当前有效需求重调度，不用默认空成功或不断 invalidate 掩盖缺失。
  查询游标取消与正常耗尽、match-limit 超限必须可辨；
  核对 ts_query_cursor_did_exceed_match_limit 和 progress callback 的锁定 API，
  不以不完整 Array/NamedRange 列表标记区块最终有效。
  取消不等于必然即时停止；长外部 scanner/regex、深树释放等按实测 native 终止行为评估。
- 返回紧凑且可跨线程的必要区间/颜色语义数据；主线程只检查真实版本、请求归属及应用渲染，不遍历整篇正文。validSet/pendingSet 只记录实际已完成的范围，取消、错误、未就绪子语言不得冒充成功；迟到结果不覆盖最新版本。
- 单次查询完成由实际调用 owner 负责；删除 TokenProvider 的 0 次/多次回调契约、
  默认空成功、TokenApplication.range/array-literal、TextTarget 无调用分支及旧 pendingSet 扩张机制，
  失效/失败只清理自己的实际工作，不需要全局重试、永久 pending 或双版本互相校验。
  保留真正必要的结果身份检查和错误语义；未就绪/取消/失败与合法无捕获不同。
  若旧 Highlighter 已无生产调用，删除其实现与 TextSystemInterface 旧桥，
  同时核对 Vendor/Neon/Package.swift、project.pbxproj、Package.resolved、Rearrange 引用；
  如整个包已无用途当场移除 package product 与无用运行文件，不等 P3 最终任务。
  保留真实来源的许可证（包括仍使用的颜色资源或派生代码）。
- 本任务迁移当前根/嵌入请求到唯一新查询链，必须保持已有注入结果；
  P3-T1 只优化实际子语法层，不为旧接口留第二份 provider。

### 验收

真实文件首屏、恢复中部/尾部、快速远跳、上下/水平滚动、超长行、改视口、缩放、双窗及后台返回；断言第一批有效查询对应可见内容、查询次数和跨主线程切换减少、首屏 query+predicate P95 目标 ≤8 ms。全部谓词、重叠捕获、跨行区域与 fresh/full query oracle 一致。查询取消与视口失效后无永久无色区；大文件不可为视口查询构建完整高亮 runs。

实测方法、结果与底层适配见 [P2-T2 证据](evidence-p2-t2.md)。

<a id="p2-t3"></a>
## P2-T3 更新变更颜色区间并让首帧同步绘制

### 实施

- 以 P1 记录的 SyntaxHighlightTextInterface、Neon.TextSystemInterface/Highlighter 旧提交成本为对照，
  在 P2-T2 已迁移的实际 native 提交链应用紧凑颜色 runs 与必要差异更新。
  根据实测减少工作，同时保持捕获先后和主题一致，不恢复已删除的旧桥来比较。
- 归并同色相邻区间和消除完全重复操作不得改变嵌套 capture/注入 precedence；不替换 attributed storage、不破坏默认颜色、选择、查找和 Diff 背景。原生属性提交限定在主线程及实际需要区间，超过帧预算可有界分片，但可见区域优先且不反复清除正确旧色；新版本不能展示已知错误色为完成。
- 将 P1 首开准备结果与真实首帧布局协调；只使用可立即取得的就绪结果，避免为等待颜色而阻塞文字、输入或文件读取。目标为同一/下一显示刷新周期的正确颜色，而非延长无色或故意隐藏正文。
- 对 NativeCodeTextView.hide/resume/retire，未变化正文保留有效 native 颜色；
  语言变更、隐藏中实际编辑、已失效结果和新原生文档必须准确清理。
  保持 cc940382 的隐藏树释放策略，不新增隐藏语法树缓存。
  收口 syntaxSuspended/syntaxNeedsRepaint/syntaxLanguage/configuration 的重复判断与重入路径，
  以实际原生文档、真实显示需求及当前语言为真源；不将无窗的初始构建误认退役。
- 删除被新提交路径取代的重复清色、重复申请与无用状态，保持真实原生绘制。
  对 TextKit 2 的 add/removeRenderingAttribute、rendering attribute validator/布局失效等原生 API
  仅在实测可减少重复转换/绘制且不覆盖其他属性时选择；确认目标实际 SDK/部署可用。
  主题、查找、选区、Diff/IME 装饰和实际 glyph 均须保持，不以整篇富文本重新赋值替代临时颜色。

### 验收

像素 oracle 检查冷/热首开、切换、滚动、修改主题、文件改名、IME 和快速编辑。普通热文件至少 95% 同帧或下一实际刷新周期完整着色；冷文件与解析/查询预算按 idea.md 报告。分别报告点击到文字、点击到正确颜色、色差时间和长尾，不能用回调计时冒充。主线程绘制与输入不超项目预算；确保大文件/长行不导致长时间卡死，关闭后所有者、worker 与树可回收。

原生前景、实际首屏和阶段覆盖限制见 [P2-T3 证据](evidence-p2-t3.md)。

## 阶段回归

先覆盖 [P3 覆盖核销矩阵](plan-p3.md#覆盖核销矩阵) 中与本阶段相关的全部可执行输入、编辑、
视口、并发、失败和资源组合。对同一真实编辑序列，分别将工作阻塞在 reader、parse、query、predicate、
原生提交前，验证编辑/切换/退役后无旧结果、无挂起 pending、无丢失 edit，且 native 工作有界退出。
测试控制只用于制造确定时序，不将 mock 回调成功当成真实 parser 或像素结果。

复用 NativeSyntaxHighlightingTests、HighlightQueryCacheTests、TextCoordinateIndexTests、
NativeEditorLayoutTests、NativeEditorCompositionTests、FileTabPersistenceTests、
NativePaneRetentionIntegrationTests、NativeContentIdentityIntegrationTests、TextFindTests、
NativeDiffTabTests、NativeGitHistoryFileTests、MarkdownNavigationTests、SwiftMarkdownNativeTests，
以及必要的 EditorHighlightingUITests、EditorNavigationUITests 和 FindWidgetUITests。
使用现有 Makefile 按真实方法运行，代码任务提交前 make build，依赖变化加 make build:release。
P2 Gate 要求真实普通源文件、编辑/查询/首屏对应预算及非注入场景完整通过；
P3 专属注入/离线 Diff/阅读代码块的最终提速另验，既有行为仍须无退化。
每任务同步清理实际已替换生产路径和测试旧依赖，更新 syntax-highlighting/editor/diff/
dependencies/testing-performance 等实际归属，不复制规则。

# P3 — 嵌入语法、共享着色与整体验收

**交付结果：** Swift、Markdown、HTML 等语言与所有现有源码类型在实际 App 中达到既定速度；Git Diff、阅读预览代码块共用正确且高效的语法能力，无长期内存或行为退化。

<a id="p3-t1"></a>
## P3-T1 让 Markdown、HTML 等嵌入语法按视口增量更新

### 根因

SyntaxHighlightCoordinator.setInjectionTokenProvider 需等待 root/injection query，遍历片段并逐个等待 injectedCaptureTask；willChangeContent 清理注入任务，根失效可能覆盖全部文档。大量围栏和跨语言片段会产生重复解析与排队。

### 实施

- 根语法查询准备与嵌入查询准备共享 P1 缓存；若可立即得到根语法，先提供已正确的根范围，不等待离屏子语言，但不得把未完成的嵌入区标成最终有效。真实可见子范围优先，后台结果按根与子版本统一提交。
- 根据根语法树中的真实注入范围计算交集，避免为当前首屏处理远处围栏；子语言必要的完整语法上下文仍须保留。适度并行独立可见片段且严格有界，避免一次产生数百任务；已失效片段按 P2 取消。
- 借鉴 Zed 的 syntax layer，根/子语法均归当前文档快照。
  以已有注入匹配的真实内容、语言、源范围与必要 included ranges 表达语义，
  对独立普通围栏保留最简单片段处理；不引入通用 SyntaxMap、CRDT 或 language registry。
  只有实际 bundled query 的合法跨片段语义要求组合范围时才保留对应结构。
- 复用同版本与证据证明未变的片段，必须验证内容、语言、范围及根语义；不能仅靠 NamedRange、文件路径或长度判断一致。若实际收益支持，维护合法的子树编辑及 includedRanges；若小片段重新 parse 更快则保留简单方案。取消无效注入任务并淘汰缓存，不全局保留全部片段或引入第二套 highlighter。
- 锁定 wrapper 的 QueryMatch.injection 只保留首个 contentCapture 与语言，未传递 combined/include-children；
  当前 injectedCaptureTask 也只做子语法 highlights，未递归解析该片段自己的注入。
  先为 bundled queries 实际声明的 PHP combined、Rust include-children、Markdown HTML/YAML、
  HTML script/style 等建立独立语义 Red，区分当前已支持行为和声明未实现的缺口。
  如果缺口使同一文件的高亮上下文错误，修复共享的注入匹配/分层表示与原坐标映射，
  而非增加 PHP、Rust、Markdown 的语言特例。
  递归仅覆盖现有已知 grammar 和可达语法范围；防止同语言同范围/非推进的递归，
  不为达成测试硬编码任意深度后静默丢失合法颜色，采用测得的有界任务与资源管理。
- 对围栏语言变更、开闭、删除、移动、部分解析失败、未知语言及上述已声明注入，保持原支持范围、precedence、主题和源位置。无关编辑不使全部注入反复重算；必要的结构变化仍可失效更大范围。
- 取消/子语法无结果不标完整有效；同一语法层的有效范围与缓存一起管理。
  删除旧 injectedFragments: [NamedRange: Task] 的重复全文 fragment/cache、
  pendingInjectionQueries 与 provider 重安装的重复发布路径（若 P2 已替代，直接改新归属）。
  不再保留每次编辑全量清空和 invalidate(.all) 作为常态；结构确实整体改变才按实际范围失效。
- 不增加未支持的独立 markdown_inline grammar，不混同源码 Markdown 语法着色与 CommonMark/GFM 阅读渲染；
  不为现有 grammar 未声明的任意递归语法扩展建架构。

### 验收

真实复杂 README（徽章、链接、列表、表格、嵌套与多语言围栏）、长 Markdown 中远距离代码块、HTML 等；同长度编辑、围栏前插入、语言改变、取消/重新打开、两个文档并行及快速滚动。以现有完整捕获实现或 fresh parse oracle 检查每个可见片段与根颜色。报告根和子语法分别的 parse/query 时间、首屏完整颜色与片段复用/失效计数；验证普通 Markdown 首帧目标，不允许用根颜色冒充已完成全部可见嵌入着色。大型复杂文档在 UI 预算内渐进完成。

<a id="p3-t2"></a>
## P3-T2 收口 Git Diff 与 Markdown 代码块共享着色链

### 实施

- DiffViewerView 的 originalSyntax/modifiedSyntax 两侧保留各自完整源上下文，
  按实际 old path/origPath 与 new/resolvedWorktreePath 选 grammar，不把混合 Diff 正文交给 parser。
  当前 init 的单一 syntaxContextTask 绑定 path 并用于所有侧；
  改为接受真实侧内容和显示需求时获取共享语言资源，删除初始化/restore 的无需求语法工作及永久 Task。
  历史原文走共享 NativeCodeTextView，可编辑侧仍不做重复 modified offline parse；
  canonical Review 与原始 worktree 不同源时保持其独立语法状态。
  DiffNativeSurface.loadSourceText 的 paneHasSyntaxPlugin 一次性标志改由共享原生当前 grammar 身份表达，
  不保留只在首次挂载安装的旧路径。
- DiffSyntaxHighlighter.visibleRanges 当前枚举折叠后全部投影行，不是屏幕范围。
  从 DiffNativeSurface 实际显示 pane、DiffCodePaneView/DiffRowGeometry 的真实 viewport
  将已显示的行、ghost/删行与 sourceRange 映射到对应侧的请求，分栏/统一与折叠均保持各自坐标；
  不把隐藏上下文、占位行、补齐的末尾 LF 当原文。
  共享 P1/P2 核心查询及 P3-T1 已支持嵌入语义；只查当前真实需要的源范围，
  避免每次展开都重查所有已展示行。区分 5 MiB 原始文件读取上限和解码后 UTF-8 5 MiB 缓存条件；
  同一可见源复用有效树，隐藏/关闭时按真实生命周期释放，不新增隐藏树缓存。
- DiffTab.recomputeDisplay/expandRun 先发布几何再发布带颜色的新 DiffDisplay id，
  DiffNativeSurface.apply → DiffCodePaneView.setReviewDocument 因 id 变化构造新富文本并逐段比较全文。
  将颜色更新从正文/折叠/装饰变化分离，在现有原生 surface 对实际变更范围更新颜色；
  不重置 selection、scroll、find、ghost、行号或 Undo，不在主线程构造另一份全文富文本。
  真实文本/投影变化仍按现有合并更新，不删除已验证的原生保留机制。
  主题重映射不能覆盖红绿差异、词级 emphasis、查找或现有临时颜色。
- Project.retire(.diff) 调用 DiffTab.retireNativeSurface 时同步失效并取消该 tab 独占的
  reload/display/edit/syntax 派生工作、释放旧树及颜色数据，不能仅依赖 deinit。
  真关闭与暂时卸载区别保留；保存保护完成后才 retire。
  恢复的隐藏 Diff、历史源码、快速切换布局和两侧不同路径/grammar 均验收。
- MarkdownPreview.MarkdownCodeText.Request 不能以 String 规范等价合并不同原文。
  复用实际块 identity 与准确文本/语言，不为此新建全局 hash cache；
  原有 .task(id:) 只消费当前 request，未变化不清色或重 parse。
  将 highlight 中 new DiffSyntaxSource + DiffHighlightContext/颜色转换改为直接消费共享的纯语法能力，
  移除 Markdown → Git Diff 的语法依赖。保留 AttributedString、源 glyph mapping、选区、复制、既有 1 MiB 单块限制，
  不为着色改写 Markdown AST、整页布局或扩展新语言。
- 同任务删除被共享核心取代的 DiffSyntaxSource 独立 parse/query 实现、
  重复 captures/颜色区间归并、旧离线 context/缓存字段及只用于旧逻辑的测试接口。
  Diff 专属源行映射、ghost 与 review 富文本投影仍有真实业务职责，保留实际调用部分。
  同步 syntax-highlighting、diff、markdown-preview、dependencies、testing-performance 的实际契约；
  不把删除推迟到 P3-T3。

### 验收

实际 staged/unstaged/untracked、历史 Diff、两侧相同与不同文件/语言、分栏、行内变化、编辑、重载、快速切换、空内容、二进制/超限和多窗隔离；实际 Markdown 代码围栏不同语言及前后位置变化。正确高亮、红绿差异、选区、查找、滚动、Undo/Redo、原文件保存与已有上限均无退化。相同完整语法工作不无谓重复，性能及内存前后对比；任何确有不同的捕获语义须保留并解释。

<a id="p3-t3"></a>
## P3-T3 完成真实交互、跨语言及长会话验收

### 覆盖核销矩阵

以下为各阶段共用的可执行条件全集，并非仅 P3 最后补测试。
任务修复当下必须核销直接及共享入口的相关组；P3 对整体重新运行。
以当前源码中的真实功能、支持范围及既有测试为准，发现新入口、限制或组合必须补入。
不要把所有压力场景重复放进 GUI：纯 parser/坐标、真实文件/SSH、原生组件走宿主，
只有无法由宿主证明的完整 App 点击、焦点、窗口、系统事件及实际首屏体验使用独立 Bailey Dev E2E。

#### A · 全部语法及语义分支

从 Vendor/BaileyGrammars/Package.swift 和 SyntaxHighlighting.language(for:) 枚举 20 个内置 grammar
及独立 TSX，自动检查枚举与测试覆盖集合一致；不硬编码一个可能悄悄遗漏后续支持语言的抽样。
每种 grammar 均有真实可解析样本、人工边界、增量编辑、完整 parse oracle、query/谓词和原生着色；
语言特性不是仅测试单个关键字。下列为当前样本必须覆盖的内容：

| 语法 | 重点真实构造及错误恢复 |
| --- | --- |
| Swift | 大型 SwiftUI result builder、泛型/协议、宏、属性、条件编译、嵌套注释、raw/multiline string、插值、正则、未闭合结构 |
| Markdown | 标题/列表/引用/表格/徽章/链接/复杂 README、HTML、YAML front matter、语言围栏、缩进/未闭合围栏 |
| Bash | here-doc/引号、变量、命令替换、复合控制流、未闭合 heredoc |
| C / C++（分别测） | 宏/预处理、注释、字符串、模板、raw string，C++ 查询继承 C |
| C# | attribute、泛型、插值/raw string、预处理 |
| CSS | selector、变量、嵌套、函数、media、字符串/注释 |
| Go | raw string、泛型、注释、复合类型 |
| HTML | 属性/转义、script/style、跨行/不闭合 tag |
| Java | 泛型、annotation、text block、注释 |
| JavaScript / JSX | template literal、regex、JSX、import、继承查询、条件与嵌套 |
| TypeScript | 类型、泛型、接口、template，JS 基础查询继承 |
| TSX | JSX 与类型参数歧义、属性/组件、嵌套、错误闭合 |
| JSON | 深层对象/数组、转义、数字、无效输入；JSONC/JSON5 仍按现有 grammar 行为 |
| PHP | PHP/HTML 交错、字符串、跨片段 combined injection |
| Python | 缩进、decorator、f-string、三引号、未完成缩进/字符串 |
| Ruby | heredoc、block、插值、regex、未完成结构 |
| Rust | 生命周期、宏/宏规则、raw string、嵌套注释、include-children 注入 |
| SQL | 字符串、引用标识符、注释、嵌套查询、已有语法边界 |
| TOML | dotted key、table/array、多行字符串、非法定义 |
| YAML | indentation、block scalar、anchor/alias、多文档、错误缩进 |

同时遍历全部扩展名映射、大小写、已支持 extensionless 文件名（如 Gemfile/.zshrc）、
全部受支持的围栏别名、未知语法及空语言名。不同文件扩展名指向同语法时共享 query，
跨语法不得错用。真实查询文件中的 #match?/#eq?/#is-not?/#set! 及元数据 capture、
继承/JSX 叠加、相同起点不同长度/重叠 capture、不同 precedence 均有针对性断言。
不假设 JSON5、Markdown inline 或任何 grammar 原本没有支持的语义，未支持的现有行为不得伪报正确；
发现已有语义缺陷则单列复现与影响，不能为性能测试降低正确性。

#### B · 文本输入、字节和坐标

- 原始字节：UTF-8、UTF-8 BOM、UTF-16 LE/BE BOM、GBK、GB18030、Shift-JIS、
  Windows-1252、ISO-8859-1、Python coding 声明及真实 Windows 远端 ANSI code page；
  合法与非法字节、声明冲突、无效 BOM、空文件、真实 NUL 与非文本内容。
  逐编码验证合法文本打开、手动重开/保存转换、不可编码拒绝、原字节往返。
- UTF-16 内部位置：ASCII、CJK、日文/韩文、RTL（阿拉伯/希伯来）、代理对、
  emoji ZWJ/flag/变体选择器、组合字符及 NFC/NFD 同字不同 code units；
  LF、CRLF、裸 CR、FF、U+2028、U+2029、混合行尾、末尾无换行、仅换行。
  坐标 oracle 分别使用原生 UTF-16 code units 和 Tree-sitter LF byte-column，
  不用 Swift Character 计数或规范等价比较替代。
- Reader：0/1/2 个 code units、起点/终点/EOF、非连续与反向 offset、跨 chunk、
  当前 2,048 byte 的前一/恰好/后一字节及候选 chunk 的同类边界；
  在边界前后放置代理对、组合字形、CRLF、跨行语法以及重复读取。以独立完整连续 UTF-16 bytes 验证输入，
  非 EOF 不得错误返回空。取消后继续同文档与改文档 reset 分开验证。
- 编辑真值：插入/删除/替换、同长度语义变更、增删换行、跨行/跨块/跨注入、首/中/尾/全选替换、
  删除至空再恢复、多光标原子编辑、批量查找替换、粘贴、Undo/Redo；
  现有随机测试扩至跨边界、嵌入与多次未完成解析，每个可提交版本核对 edit/range 与完整 oracle。

#### C · 文件及语法容量

- 源码 0/1/短文件、64 KiB、256 KiB、1/8/16/32 MiB；每个边界前一字节/恰好/后一字节。
  32 MiB 以真实原始编码字节（含 BOM）为准，验证合法上限与超限拒绝、UTF-16 内存膨胀、
  保存后实际字节。行数独立覆盖 1/382/1,000/10,000/100,000 行及安全可行的更大行数。
- Diff 5 MiB 文本读取限制、DiffSyntaxSource 的 UTF-8 5 MiB 缓存限制分别验证；
  MarkdownCodeText 单围栏 UTF-8 1 MiB 上限前/等于/后。
  编码改变后同样大小的真实来源与 UTF-8 缓存大小可能不同，不混为一个上限。
- 行密度独立于文件大小：单行 32 MiB（不含容量之外内容）、全 LF、连续空行、每行一字符、
  混合极短/极长行；1/10/100 万行及逐级更多至资源允许的 32 MiB 边界。
  记录语法索引与原生索引的空间斜率、初始构建、插删换行、布局与真实 parser 成本，
  用于 P1-T4；拒绝仅以固定长度 100,000 行代表所有极端。
- 等字节数不同结构：超长单行（含 minified JS/JSON、长注释/字符串、宽 SVG 源码路由）、
  大量短行/空行、长 Unicode/RTL、密集 tokens、稀疏 tokens、巨大 identifier、深层嵌套、
  大量错误节点/不完整源码、重复/歧义语法、正则谓词压力、scanner 恢复压力。
  对异常深度、解析时间或内存逐级升压，真实 native 调用必须可终止或明确报告无法满足；
  不因 OOM 破坏用户环境，不静默跳过合法输入。
- 嵌入数量 0/1/10/100/500/1,000 或资源允许最大；单片段短小/大/跨视口、
  多片段同语言/不同语言/未知语言、连续相邻/嵌套、多语法级联、根查询缺失/子查询失败、
  PHP 组合与 Rust include-children。按当前实际语义对照，不擅自扩大支持语言。
  验证首屏之外的大围栏不阻塞首屏，仍完整保留必要上下文。

#### D · 真实冷/热与性能阶段

- 独立冷进程、冷 grammar/query（含失败）、热 query 冷树、热语法新文件、已有文件重挂载、
  恢复已保存中部/末尾位置、关闭后重开、相同路径内容变化、相同文件多可见窗口。
- P1-T1 的 reader/完整 parse/增量/谓词/颜色区间/实际帧逐层对照，所有 grammar 独立统计；
  同设备同版本/字体/窗口/电源状态对比。记录真实 cache 状态及准备工作，不把预热样本称冷态。
- 普通文件每个主要实际语言/路径的关键性能场景至少 30 热样本；
  冷条件尽可能 30 独立样本，否则只报中位/最大并明确 P95 未验证。
  每组报告 P50/P95/max、输入字节、parse MiB/s、CPU/实际耗时、颜色与文本帧差、失败及取消。
  新着色尚未稳定、timeout、丢帧与无效结果必须计入，不允许只统计成功样本。

#### E · 视口、原生布局及交互

- 首屏文首/中部/文末/空文档、短与高窗口、极窄/宽面板、多个 Dock 分屏；
  wrap 开关及 LongLineDisplayWidth 全部四个值 compact/standard/expanded/showAll
  （Diff 分栏中 showAll 转 expanded 的现有规则）、横向滚动、缩放、字体变化、浅/深主题、系统跟随主题、
  不同显示缩放与可用刷新率（例如实际 60/120 Hz）、选中/未选中及窗口失焦。
- 慢速逐行/快速惯性滚动、滚轮/触控板实际适用操作、垂直/水平组合、滚动条拖动、
  键盘 PageUp/PageDown/Home/End、查找跳转、Markdown 标题/引用定义链接、字面路径、首次挂载待定位与恢复。
  验证 SourceTextEditor 的真实导航消费者使用当前语法结果，脚注/外链/无效目标保持现有行为；
  历史原文和可编辑 Diff 实际滚动/折叠后的非连续源范围更新着色。
  重用现有至少 17 次交错远跳并追加快速来回、视口尚未建立时改尺寸与反向跳；
  检查真实可见范围、屏幕像素、光标/选择、行号、点击命中与原生布局身份。
- 连续键盘输入（模拟真实低/高输入频率）、中文拼音组词与候选、取消/确认/替换已有选区、
  组合中快速切换、Undo/Redo、保存/自动保存；原生选区、查找标记、Diff 装饰不被语法颜色破坏。
  复用 docs/testing-environment.md 的 TIS/真实键盘流程，恢复原输入源；
  宿主合成 marked text 不代替完整 App 拼音输入。

#### F · 并发、调度与取消

- 同文档活动 parse 中单次/连续/突发 10/100/1,000 次编辑，
  以及 query、predicate、根/子注入、native 提交、释放过程中发生下一编辑；
  同长度编辑与更早插入、回到原字节、Undo/Redo、整文档替换均分别制造。
- 旧成功/失败先到或后到、query compile 未完成、所有者消失、多个等待者一个取消/全部取消、
  语法资源失败与缓存命中、工作完成前视口再次改变；确定时序的 host fixture
  必须证明实际运行至相应阶段，不靠任意 sleep 猜测。
- 同语言与不同语言多文档、两个可见分屏同时工作、活动文档与隐藏文档的退役工作、
  标签高速切换、窗口/项目关闭、相同路径不同文档身份、同项目多个窗口，
  以及持续输入与滚动、Git/终端活动同时发生。
- 针对状态与 oracle 的负对照：真实无捕获的合法区间、空文本、query 尚未安装、
  query 编译失败/匹配上限、已返回部分捕获后取消、子语言等待/失败、同 capture 跨多个块；
  保证未查询范围永不因跨界 token 或空 success 误标为 valid。
  精确触发同长度语义更改、重复插删换行、相同字符但不同 UTF-16 规范形式及旧树范围平移。
- Native cancellation 在 parse、query、外部 scanner、嵌入与深树析构中分别测：
  从取消请求到真正 C 调用结束、所有权释放、下一有效请求开始的时间；
  不把 Task.cancel 或回调丢弃当作成功。若复用 Parser/QueryCursor，
  用不同 language/range/异常终止/后继请求和并行租用证明无污染、无 use-after-free。
  验证正常工作不饿死、未变化正确范围不闪烁、停止后无额外触发也能收敛，
  记录积压任务/快照字节的高水位、主线程等待和工作量随负载增长的曲线。

#### G · 所有入口、身份、失败与恢复

- Files 单击、搜索/命令跳转、原生文件投递及现有可达打开路径；
  Markdown Source/Preview/Split、HTML 源码与预览、SVG/表格等源码入口、
  Git Diff staged/unstaged/untracked/history 与编辑/只读侧。
  不支持 grammar 的路由仍纯文本，不为预览专用内容暗中启动无需求解析。
- 新建/现存文件、隐藏/恢复、Detach/Reattach、换布局、窗口退出/重开、项目切换、
  文件改名（同/不同 grammar）、移入移出、删除、外部替换、切换编码、二进制转换、超限、
  权限/读取失败、保存冲突与取消关闭、脏稿保持。核对真实内容/目标路径/磁盘字节，
  不只断言调度取消。已打开原生文档不因颜色刷新被换掉。
- 本机与当前实际支持且获授权的 SSH 目标（复用现有真实夹具，含 Windows/MSYS2 和适用的 POSIX 后端）；
  同名本机/远端、不同机器同路径、路径 Unicode/空格、外部修改与断线/重连、目标变化、
  延迟/乱序读取、保存回执失败恢复；区分 IO 延迟与解析。禁止依赖用户 SSH master、
  真实项目或未经授权的远端验收；模拟后端只能证明状态与故障路径，不能冒充真实 SSH。
- 查询资源缺失/编译失败、解析失败、取消、合法错误树、超限、原生视图暂不可用；
  恢复既有纯文本/保留草稿行为，不能把未完成或错误颜色标记有效，也不重复重试淹没队列。
  如果在 C 层观察到崩溃、死锁或不可取消的异常，记录可复现 grammar/字节/栈，
  修复根因或单独审议隔离决策；不要在未测证据下预建子进程。

#### H · 长会话、内存、系统负载

- 1/10/50/100 标签，再复用 docs/testing-performance.md 既有 20 项目/200 源码编辑器/
  100,000 项 Git 变更/10,020 commits、500 次切换的可选长会话 fixture；
  独立覆盖同一文件反复开闭、各 grammar 轮换、同语言多文件、多可见窗口和长时间保持打开。
  分开测纯语法负载与原生布局/终端/Git 联合负载，不能以历史绿色代替本版。
- 同一长会话在 1/5/15/30/60 分钟记录检查点，条件允许时继续更长安全时间；
  反复快滚动/编辑/切换/关闭，空闲后重启负载，观察时间越长是否变慢。
  记录 RSS、phys_footprint、活跃 heap、空闲页、parser/tree/cursor/snapshot/任务数、
  待处理字节、CPU/唤醒、缓存命中率和每轮关闭后稳定占用。
  暂停后不继续后台语法工作，释放工作也有界，不将缓存高命中当作无泄漏。
- 资源压力：安全范围内的多任务 CPU、低磁盘可用空间、内存压力/缓存回收、
  电池/接电及系统热状态、窗口隐藏/最小化、系统睡眠唤醒（仅能安全安排时）。
  不在用户工作环境主动耗尽资源、切换电源/系统设置或终止其它任务；
  不能执行的物理条件单列补验。关闭全部项目后验证语法独占资源实质退役，
  不仅看 RSS 或 weak view 析构。
- 复用既有测试根目录、锁和隔离配置；临时资料及日志只清理本次所有物。
  磁盘/内存容量不足时分批复用夹具、限制并发，保留尚未覆盖的组合与原因，
  不能通过降低产品容量、隐藏大文件或清理其它任务构建产物完成。

#### I · 环境与构建

- Apple Silicon、最低 macOS 15.6 与当前受支持系统/SDK（当前本机 27.3），
  可获得的其他 Apple Silicon 性能级别/内存容量、默认/非默认设置、英语/中文界面。
  Debug 用正确性与诊断，Release 用正式性能；真实 Apple Development 签名 GUI，
  CI 的 adhoc 宿主/UI 仅证明其实际执行的层次。
- 当前本机仅证明当前硬件与系统；最低系统/其他设备无法取得时列出 Gate 影响，
  不能用部署目标编译冒充运行通过。不新增 Intel、Linux、iOS 或 VoiceOver 专项验收。
- 遵循现有 CI 与 Makefile，Bailey Dev 独立 Bundle ID、测试 UUID/设置、临时文件、SSH 隔离，
  单一用户 Dev 操作和 GUI 焦点互斥。不得为了完整矩阵干预正式 Bailey。
  已有竞争编辑器可以实测同一文件首帧；未安装只使用上游源码与 Tree-sitter 等价基准，
  不将其他编辑器设计值当成本机成绩。

#### J · 交叉组合及独立正确性 Gate

先覆盖 A–I 每个适用取值、边界及真实入口，再对可承受的有限组合完整遍历。
组合过大时通过现有 XCTest 参数循环/固定 seed 生成两两及更高阶组合，
并强制下列高后果交互，不用 pairwise 替代某个维度未测：

- 每种 grammar × 完整/增量 × 真实可见区 × 非 ASCII/行尾/边界 × fresh-tree/capture oracle；
  常用语言 × 冷/热 × wrap 两态 × 文首/中/末 × 浅/深。
- 原始编码 × 32 MiB 原字节边界 × 重新打开/保存 × Unicode 坐标与跨 chunk；
  Diff/围栏各自上限 × 未闭合语法 × 最后可见范围。
- 快速 Unicode/IME/多光标编辑 × 解析中取消 × 视口远跳 × 旧/新回调乱序 × Undo/保存。
- Markdown/HTML/PHP/Rust × 片段/语言改变 × 更早插入 × root/child query 就绪乱序 × 快速滚动；
  确保跨语法片段的颜色和 cache 失效正确。
- 多项目/多窗 × 同路径不同机器 × 外部刷新/断线 × 标签关闭/重开 × 脏稿与资源释放。
- 大文件/长行/高密度捕获 × 多标签切换 × 并发 Git/终端 × 长会话 × 实际帧和内存；
  在可行安全资源范围内扩大组合，而非主动只做一个样本。

正确性三层证据：独立连续输入 fresh parse 对比全部节点及坐标；完整 query/谓词/注入与颜色区间 oracle
（含独立人工/上游期望及负对照，不只比较两条共用 resolver 的路径）；
真实原生可见像素、交互、原文保存。单独 root 长度、状态字段、调用完成、mock 或截图“有颜色”均不够。
每个优化任务先有对应真实 Red 或可量化热点证据，再 Green，删除旧实现后复验。
测试日志按当前任务/阶段记录实际运行的条件、组合数、成功/失败/跳过、版本、命令、原始指标，
未完成项逐一说明原因、已尝试、替代证据、影响、补验及 Gate；不建第二状态表。
全部已知可安全执行的适用场景未核销或普通性能/语义门槛未达成，不得给无保留 Go。

### 任务与覆盖归属

A–J 是所有阶段共用的覆盖条件，不允许把本阶段应完成的测试转移到最终阶段。
各任务核销以下组中的受影响条件，按实际调用链补齐其他组；
需要测量的正常/异常/边界样本在所属任务前就建立，不等到最后才发现测试无法执行。

| 任务 | 必须直接核销的覆盖组与结果 |
| --- | --- |
| P1-T1 | A–J 的基线条件识别，A/B/C/D 独立 oracle 和校准；E/G/I 的实际 UI、入口与环境基线 |
| P1-T2 | A/B/C/D/F/H：同语法同输入吞吐、read/cancel/reset、scanner 与工作资源所有权 |
| P1-T3 | A/D/E/F/G/H/I：真实首开、资源/输入准备、冷 query、多消费者及退役 |
| P1-T4 | A/B/C/D/E/F/G/H：精确 edit、行密度与坐标、真实布局/保存、容量和内存增长 |
| P2-T1 | A/B/C/D/E/F/G/H/J：首开 root 交接、最新版本、Markdown 导航、native 取消、真实停止与收敛 |
| P2-T2 | A/B/C/D/E/F/H/J：限定查询、谓词/优先级、分块覆盖与缓存正确性 |
| P2-T3 | A/D/E/F/G/H/I/J：原生帧、颜色属性、重挂载及切换，无闪烁或布局退化 |
| P3-T1 | A–H/J：根/子语法、声明语义、跨块/嵌套、真实颜色与生命周期 |
| P3-T2 | A–H/J：Diff、Markdown 代码块共享核心与各自原生表现、保存 |
| P3-T3 | A–J：复验全部适用条件、组合和完整门槛 |

### 运行与验收

使用现有 Makefile；至少执行：

- `make test:NativeSyntaxHighlightingTests,HighlightQueryCacheTests,TextCoordinateIndexTests,NativeEditorLayoutTests,NativeEditorCompositionTests,FileTabPersistenceTests CONFIGURATION=Release`
- `make test:NativeDiffTabTests,NativeGitHistoryFileTests,SwiftMarkdownNativeTests,SwiftMarkdownLayoutTests,MarkdownNavigationTests,NativePaneRetentionIntegrationTests,NativeContentIdentityIntegrationTests,TextFindTests`
- `BAILEY_WORKSPACE_LONG_SESSION=1 TEST_RUNNER_BAILEY_WORKSPACE_LONG_SESSION=1 make test ONLY_TESTING=BaileyTests/GitPanelVisibilityTests/testTwentyProjectsWithTwoHundredMountedSourceEditorsAndRepeatedResourceRelease`
  （现有 docs/testing-performance.md 入口，确认 fixture 中本次语法实际激活）。
- `make test:ui ONLY_TESTING="BaileyUITests/EditorHighlightingUITests BaileyUITests/EditorNavigationUITests BaileyUITests/MarkdownPreviewUITests BaileyUITests/FindWidgetUITests BaileyUITests/WorkspaceGitUITests BaileyUITests/WorkspaceRetentionUITests"`
  （在隔离图形会话；各任务选择真正受影响的用例，最终全量复验）。
- 最终完整验收：`make test`、`make test:ui`（独占图形环境）、`make build`、`make build:ui`、`make build:release`。
  遵循 AGENTS 与 docs/development.md，核对严格签名；通过实现验证后按规范本地整包安装，
  不退出、启动或重启现有 Bailey；若用户明确跳过或环境保护条件不能满足，单列安装缺口。
  本次计划审查不安装，不使用真实用户工作区做测试。

每项独立检查运行退出、用例数、失败、跳过与条件，实际未具备的系统/SSH/设备条件列为待验，不以日志片段冒充通过。遵循 docs/testing-performance.md 与现有测试约定。

提交最终 before/after 真实指标：解析吞吐、文本准备、query/predicate、嵌入、TextKit 主线程、首帧颜色与点击到颜色、输入/滚动、长会话内存；按语言、文件级别和冷/热分组。idea.md 普通性能和正确性门槛均须达成才可 Go；异常大文件报告可用性与有界行为。若主要瓶颈来自 grammar、依赖或系统布局且不能在本范围达成，给出真实证据和剩余问题，不擅自降级或重写编辑器。

P3-T3 只复验整体及修复本轮真实新发现，不接管前面任务的旧代码清理。
按各任务已更新的长期文档归属核查最终一致性；最终阶段审计由现有 plan-task-auditor 流程进行。

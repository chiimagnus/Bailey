# P3｜GitHub 文件语义完整性与源码链接导航

让 Markdown 预览正确呈现 GitHub 仓库文件的静态内容（含在线图片），原生源码可 ⌘点击链接和路径，
预览可查找。保留同一个 FileTab、TextKit 文本缓冲、Undo、保存及 Dock。

## 根因与方案

| 实际缺口 | 负责修复的位置 |
| --- | --- |
| 行内 HTML 在绘制／复制时重新匹配标签；块 HTML 另经 SwiftSoup，单行音视频用 paragraph.format() 再解析 | MarkdownDocument 的 AST 投影与 MarkdownHTML 的静态语义；渲染、复制只消费同一结果 |
| HTML 解析要求顶层元素命中白名单，注释单独成块会回退原文；超过深度返回空数组，可能静默丢失子树 | MarkdownHTML.parse/render，区分有意隐藏、有效静态内容与无法解析／超限 |
| Markdown 与 HTML 图片各有加载任务；PreviewResource.relativePath 拒绝网络地址，picture 按后缀判断 SVG；混排拆分丢失外层链接 | T2 统一 MarkdownResourceImage／MarkdownPicture，区分在线图片与授权文件读取 |
| Mermaid 仅按 colorScheme 启动任务，脚注及锚点投影丢失原文信息 | T3 图表请求身份、真实锚点和阅读顺序 |
| GFM 扩展自动链接未启用；脚注仅取首段；标题锚点只覆盖顶层 heading，HTML 锚点无入口 | 锁定 swift-markdown 0.9.0／swift-cmark 0.9.0 的实际 API、MarkdownDocument、MarkdownFootnotes 与目标定位 |
| SourceTextEditor 无导航；预览和大纲分别解析；链接打开只检查 key window／项目，异步后使用当前 activeGroupID | FileTab 的语义快照，原生源码命中及 Project.openMarkdownLink 的显式来源、目标与动作 |
| Markdown 预览未接入共享 Find；canFind 的源码回退可能把未接入的 companion 判成源码 | WorkspaceWindowModel.focusedPreviewFile、showFind/canFind、FindWidget、TextFindMatchIndex 与原生阅读器 |

保留 swift-markdown＋SwiftUI／TextKit、现有 SwiftSoup 源区间、原生阅读选区、媒体坐标和阅读锚点。
不恢复 Textual、MarkdownView 或 Markdown WebKit；不增加第二个可写正文、全局 LinkManager、HTML/CSS/JS 引擎或通用 DOM。

以 [GFM 规范](https://github.github.com/gfm/)、
[GitHub 基础语法](https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax)、
[折叠结构](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/organizing-information-with-collapsed-sections)、
[GitHub Markup](https://github.com/github/markup) 为基准。
GFM、GitHub 静态过滤和站内服务是不同层次；官方 Markup 也不包含完整站点净化器。
先用已公开或合成的 .md 文件确认候选标签及属性实际效果；不上传私有资料，不照抄旧净化器列表。
Markdown 预览自动加载明确引用的 HTTP(S) 图片（含 GitHub raw 和在线徽章）；其它链接仍需主动点击，
不自动访问网页、媒体或 SVG 内部外链。MDX 不执行，Issue／PR 服务、跨仓库／分支文件导航、地图及 STL 交互不在本阶段；
这些与 GitHub 网站的差异明确降级，不宣称完全复刻 GitHub.com。
不为尚无需求的地图、3D、脚本或样式引擎新增依赖。

各任务从实际入口独立交付，替换即删除旧代码与旧测试预期，按
[最小实现审查](../../../docs/testing.md#完成标准) 复验。任务内完成清理，不留兼容分支、转发壳或末尾清理任务。
授权、真实文件身份、资源预算和数据完整性只保留负责实际风险的最小判断。

## 任务

<a id="p3-t1"></a>
### P3-T1 统一原生 HTML 语义、格式与原文映射

**位置：** MarkdownDocument.parse/project/projectInline、MarkdownHTML.parse/render/groupedForPresentation、
MarkdownNativeText.make/linkedText/attributed、MarkdownHTMLContent.inlineText/styledText、MarkdownSelectionText.visible，
以及 Vendor/SwiftSoup 的 TextNode.originalTextSegments 与既有 MarkdownHTMLByteMapping。

- Swift-markdown 仍负责原始 AST。HTMLBlock 从原 rawHTML 与源区间进入 SwiftSoup；
  InlineHTML 在投影时按实际标签和原 Markdown 子节点归组，纯 HTML 岛复用 SwiftSoup，
  混合强调／链接／代码时保留原 AST 和原始坐标。先用跨 AST 子节点、跨行、嵌套列表及表格的实际输入
  验证归组方法和 SwiftSoup 源区间，不重新格式化 Markdown 或将整个文档转 HTML。
  SwiftSoup 的 Node/Token.sourceRange 是内部字段，TextNode.originalTextSegments 已公开；
  若确需元素原始范围，最小公开现有范围并维护 Vendor 补丁，不另写 tokenizer。
  同时为 Link/Image、HTML href/src 保留实际原始语法范围，供 T4 使用。
  MarkdownDocument.project 的 node.format() 与 MarkdownHTML 未知元素的 outerHtml() 回退可能改写字面内容；
  有原始范围时直接使用原始片段，不把重新序列化的字符串当原文。
- 统一已核实的静态语义：sub/sup、ins、br、注释、pre/code、现有 strong/em/s/del/kbd/a/span 等；
  检查 GitHub 实际允许的 u/strike/tt/samp/var/abbr/mark/small/ruby/rt/rp/cite/q/dfn/time/wbr
  等候选格式及属性，逐项确认后映射到原生可见语义。
  文本折叠普通 HTML 空白，但保留 pre 原有空格／换行；对 CRLF、实体、转义、注释、未知／MDX 标签、
  无效闭合、重复属性、script/style/iframe/事件属性分别处理，不能执行或混入普通可见复制。
  不支持的静态格式可保留可见子内容并提示；MDX 和源码示例不被当作未知网页吞掉。
- 修复 MarkdownHTML.parse 的顶层白名单 guard：解析成功但有意不可见（例如注释）返回空节点，
  不是 .rawHTML；只在无法安全表达／解析失败／超限时保留明确可读的源码退化。
  删除随 MarkdownInlineHTML.scan 消失的单标签 8192 字节／匹配栈限制，不迁移为新白名单。
  HTMLBlock 的 256 KiB 与深度 32 按实际解析、递归及内存成本核定；
  有底层等价约束或迭代投影覆盖时删除重复上限，到达必要限制时不静默丢弃子树。
  源码链接和媒体的范围至少有准确原始 token，实体、上下标等显示变换沿已有区间映射，
  不用原文字符串搜索或伪造等长坐标；区分真正的可见字形与用于复制的合成分隔符。
- 渲染、标题可见文字、语义复制和实际链接标记共享格式与源区间；保留 SwiftUI 原生 Text、
  MarkdownSourceGlyph、链接拖选、真实 UTF-16 回源，所有段落／标题／引用／列表／表格入口一起接入。
  文本样式采用同一现有主题来源，不另造 HTML 样式表。初始设计不引入新 DOM 或全量扁平缓存。
- **同任务清理**：迁移后删除 MarkdownInlineHTML.scan、ActiveHTML、validLink 的伪造标签再解析、
  MarkdownSelectionText 的第二次标签识别，替换 paragraph.format() 音视频特判。
  删除 MarkdownHTML.supported 与 render 分支重复的顶层白名单预筛；
  合并两套 inline 格式和链接候选解释中确实重复的部分，最终打开权限仍归实际动作入口；
  MarkdownNativeText.attributed 仍被生产代码使用，不误删。
  未出现真实失败时不增加标签修复重试、兼容解析器或第二套选择。
- **验收 M01**：SwiftMarkdownNativeTests、SwiftMarkdownSelectionTests、SwiftMarkdownLayoutTests、
  MarkdownInlineHTMLUITests。复现注释回退／深度丢失及同一标签跨容器的不一致；
  验证实际文字、格式、可见复制、命中、基础 AX、真实源码范围及无脚本／隐式非图片网络请求。

<a id="p3-t2"></a>
### P3-T2 完整静态结构、图片链接与富内容混排

**位置：** MarkdownHTML.render/groupedForPresentation、MarkdownHTMLContent、
MarkdownMixedParagraph、MarkdownResourceImage、MarkdownPicture、MarkdownHTMLImage、MarkdownNativeImage、
MarkdownMediaView、PreviewResource.relativePath/read/resolvedFile 与 Project.openMarkdownLink。

- 补齐 GitHub 实际支持的 details/summary、picture/source/img、链接包裹图片、
  HTML 标题、列表、表格、caption、thead/tbody/tfoot、align、rowspan/colspan、dl/dt/dd、figure/figcaption 等。
  对照真实语义后实现必要的原生结构，不猜测百分比／CSS 或支持任意属性；
  table span 先复用 SwiftUI Grid 的实际能力，不能表达时才在现有表格内补最小布局，
  不预建通用 HTML 排版器。图片尺寸、列表编号、表头、空格、嵌套和 alt 均保留。
  details 使用真正的 summary 内容及源范围而非 summary.text()；
  按 GitHub 空行规则保留其中 Markdown AST，不再把整个容器当 HTML 纯文本。
  展开状态归现有阅读器；修复 MarkdownPreview.onChange(revision) 无条件清空展开状态，
  对未受编辑影响且能证明身份的 disclosure 保留状态，不能证明则按原生初始状态恢复，
  不建立持久详情历史或 ID 数据库。
- **资源路径在本任务接通**：现有 PreviewResource.read(URL) 与 resolvedFile(URL) 都使用 relativePath，
  当前拒绝以 / 开头及带 query 的地址。GitHub 文件链接和图片的 / 路径以实际仓库根为准；
  只在当前文档确有根引用时经其 backend 的 GitCommandExecution.run([rev-parse, --show-toplevel], in: ...)
  确认根并在本次文件有效目标内共享结果，不能用 customDirectory 或 Git 面板状态猜测。
  根解析与后续资源访问不扩大 FileTab.previewResource 授权的目录；
  复用 DockTabGroupView.resourceDirectory(for:) 和 Project.openMarkdownLink 的 workspaceIdentity 边界；
  Finder 文件不借用 SSH 根，分支／跨仓库网络引用不解释为本机路径。
  不在普通相对引用／每次 Hover 时执行 Git。Markdown URL 路径解码一次，fragment、query 独立，
  M05 检查 lexical 归一化与 symlink/..、授权与实际读取间替换路径的语义；
  可复现的授权失效在 PreviewResource 或实际 backend IO 归属修复，不在每个图片／链接入口添加重复 guard。
  本机保留 fd 实际路径／regularFileStat 校验；远端不能用仅检查 realpath 成功代替实际读取身份。
  raw=true 等已核实的本地静态引用不成为文件名。
  独立 HTML 的 read(path:) 与 CSS 相对语义保持不变；T4 源码导航复用同一解析及权限边界。
- **单一图片链**：MarkdownHTMLImage 当前 file 分支与 MarkdownResourceImage 重复维护 picture/loaded、
  .task 和 resource.picture；HTML img 与 picture 直接复用 MarkdownResourceImage，
  内联 SVG 仍走 SVGArtwork 的既有处理，不为此新增通用资产加载器。
  picture 只按当前有效明暗条件选 source 或 img fallback，尊重当前 App 主题，
  不预取所有候选；原始 sourceRange 从 T1 贯通实际图像边界和 AX。
  统一加载／成功／失败呈现，失败显示 alt／原因和主动重试或查看原地址入口。
  已有外层链接的图片即使失败，主点击仍走外层目标；独立图片保留原生查看及缩放，
  在线图复用 ImageInspector，不要求先保存或打开浏览器。不嵌套 Button，查看图片本身与外层链接动作分开。
  当前 MarkdownPicture 只存 poster，MarkdownNativeImage 的 inspector 把 poster 尺寸当作原像素；
  大栅格查看复用 RasterPreview 的真实 pixelSize 和 ImageInspector.loadOriginal 按需详情，
  详情必须来自已显示版本，不能在放大时混入同 URL 的新内容。SVG 放大复用现有 SVGPreviewScrollView 的矢量绘制，
  不再将缩略位图冒充原图，不另建图形视口或临时 FileTab。原始字节／矢量仅在实际需要时持有，关闭即释放。
- **在线图片（本任务完整交付）**：Markdown image、HTML img 和 picture 的有效候选共用上述图片链。
  打开阅读面即按现有懒布局加载实际出现的图，源码、大纲、折叠正文及未选候选不触发下载。
  相对／仓库根文件仍由 PreviewResource 授权读取；HTTP(S) 图片在 picture 加载边界使用 Foundation URLSession，
  不扩大通用 PreviewResource.read/resolvedFile、独立 HTML 或音视频的网络读取权限。
  使用标准 GET、系统代理、TLS／ATS、重定向和超时；不放宽全局 ATS、不绕过证书校验。
  复用 URLSessionConfiguration.ephemeral 会话，关闭 Cookie／凭据存储，不携带 Browser 会话、Authorization、Referer 或文档正文；
  初始及重定向地址不接受 URL userinfo。
  图片服务器会收到图片 URL 和网络地址；自动预览无需逐张确认，不新增设置页或代理服务。
  HTTP 状态、重定向目的协议及真实接收字节在网络边界核验，流式读取受现有图片输入预算限制，
  包括无／错误 Content-Length、分块传输，不能完整无界下载后才检查。
  复用 MarkdownPicture／RasterPreview、SVGArtwork，按实际可识别内容判断栅格／SVG 而非后缀或 MIME；
  GitHub raw、shields.io 无扩展名 SVG、查询参数和重定向后的正常图均可显示。
  SVG 使用既有净化及较小 SVG 输入预算，不执行脚本或下载内部外链；HTTP 仅在系统允许时加载。
  使用 URLSession 的标准 HTTP 缓存语义，不建独立持久缓存；同一挂载的有效请求不因无关编辑、尺寸、
  未改变候选的主题或焦点变化而重启。FileViewerView 的窗口 didBecomeKeyNotification 会自动递增 previewAssetRevision，
  保留本地资产刷新，不把窗口激活当成强制重新下载在线图；明确重试／资源重新验证走原加载入口。
  Request 不能只看 url/refresh/path：本地资源需同时体现授权目录和目标／连接身份，
  在线图仅以实际 URL、候选与阅读面生命周期决定请求；同一有效请求不发布上一地址的图片。
  折叠／切换阅读面／关闭／实际目标变化取消不再需要的传输及解码。
  复验 ViewThatFits 等混排分支不会重复请求同一图片；仅证实多处同源并发浪费时合并在途请求，
  不预建全局 ImageManager、统一资源协议或多级缓存。
- MarkdownMixedParagraph.segments 将 image/math 单独提取时保留外层 link 及相关格式；
  ViewThatFits 目前在宽度不足时把整段转为 VStack。先用一个长段落包含短图、
  行内公式和链接的真实窄窗夹具确认原生换行、baseline、点击与源码坐标。
  优先利用现有 Text 布局及最小的富内容行布局，只有复现确实需要时才替换整段双布局，
  不为了混排另做文字排版／选择／滚动引擎。
- 核对资源任务按真正变化的 source、当前目标身份与 refresh 更新；资源替换、重复 URL、
  主题及后端变化不能发布旧图。MarkdownMediaView 的播放、暂存与退役沿现有授权链，
  对同 URL 更换内容／断线／重挂载的实际失败再修复，不引入全页媒体缓存或自动重试。
  MarkdownHTML 按后缀选择 media kind，MarkdownMediaView 的 video 声明可能与 NativeMedia.open 的实际 kind 不一致；
  以实际类型及现有播放器能力呈现，删除重复类型推断，失败则回退或选择实际可播放的候选。
- **同任务清理**：删除 MarkdownHTMLImage.file 的重复加载任务与状态、丢失 link 的拆分逻辑、
  被替代的 HStack/VStack 双布局（仅在新布局实际覆盖全部入口时）、按后缀决定图片解码的旧分支、
  图片专属的外网拒绝／仅浏览器查看行为、重复媒体类型推断和无效请求刷新；
  保留通用文件资源拒绝网络读取、SVG 净化、实际图片／GIF 预算及媒体主动加载。
  现有 Markdown/HTML 表格只共享确实同义的视图代码，不重写 GFM AST 或强行统一结构。
- **验收 M02/M05/M06**：SwiftMarkdownNativeTests、SwiftMarkdownLayoutTests、SwiftMarkdownSelectionTests、
  MarkdownResourceScopeTests、HTMLFilePreviewTests、SVGArtworkTests、NativeMediaFileTests、MarkdownPreviewUITests、
  MarkdownSelectionBoundaryUITests；复用 HTMLFilePreviewTests 的回环 HTTP fixture 及 BarkPushServiceTests 的 URLProtocol 测试方式，
  验证实际响应、取消、请求次数及解码像素；保留 testRelativeImagesCannotFetchOutsideProject 对通用文件读取的网络拒绝断言。
  本任务完成根路径及在线图片入口，核对点击、回源、表格、展开和原文，不留到 T4 才通过。

<a id="p3-t3"></a>
### P3-T3 GitHub 文档锚点、脚注及其余语义兼容

**位置：** MarkdownDocument.parse/headingOutline/MarkdownBlockIndex、MarkdownFootnotes、
MarkdownMath、MarkdownMermaid、MarkdownPreview 的 fragment 与实际坐标导航。
swift-markdown／swift-cmark 采用 Vendor 中的固定上游版本与本地源码坐标修正，来源见 docs/dependencies.md；其他依赖以 Package.resolved 为准。

- **解析器边界**：锁定 swift-markdown 0.9.0 的 CommonMarkConverter.parseString
  仅 attach table/strikethrough/tasklist，没有 autolink；ParseOptions 没有该开关。
  先用 GFM 自动链接全部规范例核对裸 www/http(s)/邮件、尾部标点、转义、代码、
  已有链接和源范围，不把缺失归咎于渲染器。优先已安装解析器／公开能力；
  如确需改依赖，仅在隔离副本试验最小 autolink 扩展接入，验证 Link AST 和原 UTF-16 区间、
  原有 GFM 及构建，再比较与在现有 prose 投影中补齐缺失语义的成本；
  选一个最小正确实现。禁止改 .build 缓存当作正式修复、双 parser 或仅用 URL 正则冒充 GFM。
  底层 swift-cmark 已定义 CMARK_OPT_FOOTNOTES，但 Swift converter 未支持脚注节点，
  直接开启可能触发 Unknown cmark node fatalError；本阶段默认收敛现有 MarkdownFootnotes，
  不为开启一个 flag 改造整套 Swift AST；原生块树及全文引用表通过同一解析器的最小入口借用，
  引用展开预算按文档共享，保护遍次不重复消耗，正文及可达脚注按实际引用顺序处理。
- **锚点**：heading slug 从实际可见文字生成，核对 GitHub 空白、Unicode、emoji、标点、
  内联格式、重复及冲突后缀规则；保留现有线性分配策略。
  支持已核实的 HTML <a name="..."></a> 自定义锚点，与标题编号分开；
  不能因为 id 属性能被 HTML parser 读到就假定 GitHub 允许它。
  目标是当前快照里的原文区间／真实结构位置；同页、跨文件、嵌套标题及折叠 details
  都能揭示实际祖先并定位；自定义锚点不进入大纲。MarkdownBlockIndex.block(atUTF16Offset:)
  是就近阅读定位，不能用它的近邻回退当作精确命中或不存在锚点的成功。
  所有导航、复制标题链接、脚注与大纲使用同一目标解释，不添加第二套可写锚点状态。
  MarkdownPreview 的同页 openURL 当前绕过 MarkdownFilePreview.openLink 的版本检查；
  本任务即让旧快照只能显示，不能执行同页跳转或展开，复用现有 request 判定。
- **脚注**：现有 MarkdownFootnotes 的 ignoredLines、ASCII 名称 regex、连续缩进行以及
  parse 中仅取首个 Paragraph 会漏掉多段定义及部分原文；按 GitHub 实际规则处理完整定义
  和引用，复用 MarkdownOriginalCoordinates/MarkdownSourceRewrite 与原 AST 投影。
  保留定义内部的段落、列表、代码、公式和链接及每个引用的真实位置；
  脚注往返定位不能再依赖伪造 URL 字符串（#bailey-note: / #bailey-return: 可与真实锚点碰撞）。
  优先现有内部语义目标而非新增自定义 URL scheme／全局注册表；不支持或未定义保留实际文字。
  既有 MarkdownMath 的 TeX 保护规则继续使用，脚注中同样采用真实源映射，不以临时拼接文本猜位置。
  脚注按引用顺序附在正文后，源区间不一定按阅读顺序单调；MarkdownReaderCoordinates 的单一 NSRange
  与 MarkdownSelectionText.copy 的源区间相交目前可能选入不在实际拖动范围中的正文。
  用真实逆序脚注拖选确认后，在阅读选区的唯一所有者区分阅读顺序与原文区间，
  复用已有字形及语义节点；只在确需跨非单调片段时扩展现有选区表达，不为它另建选区引擎。
  MarkdownMath.protect 目前遇到字面内部 token 前缀会跳过全篇保护；复现合法字面前缀与公式共存，
  每次投影选择与原文字面不冲突的占位标识，保留同一源重写映射，删除全篇前缀拒绝。核对 GitHub math 围栏、混排及现有 TeX 边界，
  正确支持的语法复用当前 SwiftUIMath，不追加第二种公式渲染器。
- **其他 GFM**：核对全部适用规范例和 GitHub 文件语义，包括 table span 语义差异、
  软硬换行、列表、checkbox、Alerts、链接与转义；已由 swift-markdown 正确处理的部分不再实现。
  锁定版本启用了 CMARK_OPT_TABLE_SPANS；GitHub 管道表格不解释这个非标准扩展。
  保留空单元格及原列，恢复解析器清除的字面 ^ 和精确源范围；合并单元格只在静态 HTML 表格中支持。
  GitHub 文档确认 GeoJSON、TopoJSON、ASCII STL 也可渲染
  （[图表说明](https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/creating-diagrams)），
  本阶段不加入地图／3D 引擎，保留代码显示并明确限制。
- **Mermaid 实际根因与简化**：已安装 MermaidKit 的 MermaidDiagram 有 30 种图型；
  MermaidRenderer.renderImage 经原生 parser、布局、CoreGraphics/ImageIO 输出图像，
  不是 WebKit 或 Mermaid.js；Flowchart parser 忽略 click，Gantt parser 也将 click 当非任务指令。
  当前 MarkdownMermaidView.task(id: colorScheme) 缺少 source，
  同位置围栏被修改时会保留旧图；以实际图源＋当前有效主题为请求身份，
  取消旧结果并保留真实阅读锚点，错误时使用已有源码回退，避免新旧图同时显示。
  Mermaid 的报错行号当前来自去掉 Front Matter 的 AST；用投影后真实 Block.line／sourceRange，
  复验 BOM、CRLF、脚注重写和嵌套图表，不在视图层另加行号偏移猜测。
  图表主题由 MarkdownReaderColors/Theme 派生，删除固定 GitHub 明暗 RGB 及自定义备用调色板；
  图型按锁定依赖真实支持全集验证，未支持的语法明确回退，不因旧限制误拒已支持图型。
  MermaidKit 2.10.2 的 parser 已限制 maxTextSize=50000（字符）及 flowchart maxEdges=500；
  DiagramRenderer.paddedCanvas 对原始和扩展几何均限制每轴小于 4000 pt，之后增加边距；
  NSCache 的 64 MiB costLimit 是成本提示，不是硬内存上限，AppKit NSImage 可能延迟绘制。
  原生渲染不执行 click/link/links，删除按首词拒绝的旧围栏，以实际无回调／网络副作用和合法图像验收。
  Bailey 的 16 KiB、160 行、1024 字节行长不等于底层字符／布局预算；默认收敛至依赖约束，
  仅在真实长行／密集布局／取消测量证明依赖之前仍有独立风险时保留相应最小上限。
  不把终端专用 maxRasterDimension 当作 Mac 预览输出限制，不新建第三套缓存或预算。
- **同任务清理**：删除被替代的顶层 heading-only fragment 查找、脚注首段／首引用硬编码及 attributed 中依据伪造 URL 的编号样式、
  重复解析或手写坐标、字面 math token 全篇拒绝、Mermaid 首词拦截及经验证冗余的行长／容量上限、旧主题路径。
  不删除仍服务于编辑位置的 MarkdownBlockIndex、实际 AST 保护或安全上限。
- **验收 M03/M06/M08**：SwiftMarkdownNativeTests、SwiftMarkdownMathPerformanceTests、
  SwiftMarkdownSelectionTests、SwiftMarkdownLayoutTests、MarkdownPreviewUITests、MarkdownMathUITests；
  对照实际 GitHub 文件语义与规范，先复现自动链接、脚注、重复锚点及图表源变化。
  Mermaid 使用依赖全部实际图型夹具，包含合法 link 指令／普通词、旧容量前后、依赖边界、
  无效源、取消及当前所有可选 App 主题；核对实际图形、源区间、剪贴板和无执行／外部请求。

<a id="p3-t4"></a>
### P3-T4 源码 ⌘点击、文件路径识别与统一导航

**位置：** FileTab.nativeStorageDidChange/installNativeDocument/retireContent/targetGeneration、
MarkdownDocument.parse、MarkdownFilePreview、MarkdownOutlineView、SourceTextEditor.Coordinator、
FocusReportingTextView、NativeCodeTextView、Project.openMarkdownLink/openFile、DockTabGroupView、
PreviewResource 与 T2/T3 的路径和锚点结果。

- **一次语义请求，多处使用**：把 MarkdownFilePreview 的 parsed/failed/task 与 MarkdownOutlineView
  独立 parse 迁入 FileTab，按现有 textPreviewRequestID 持有一份不可变语义结果及在途任务，
  preview/source/outline 消费该结果；派生 MarkdownBlockIndex 和 headingOutline 不再分别维护版本。
  一个请求内部保留 math／footnote 确有必要的条件解析遍次，不误写成「每版本只执行一次 cmark」。
  已打开预览按现有 150 ms 合并输入；只看源码且从不导航时不因每次键入强制建立富内容快照。
  预览、大纲和实际源码导航按需请求同一结果，优先在 ⌘ 导航意图出现时准备，
  冷 ⌘点击可等待当前请求完成，期间保留此次真实命中及身份；失效则取消，不能打开上版链接。
  不在每次鼠标移动、滚动或着色中重新解析，不因主题或资源 refresh 重做 AST。
  普通编辑可继续显示同一 fileContentRevision 的最后有效预览，但旧图不能提交导航、查找或源码定位。
  FileTab 目标变更、替换正文、扩展名变化和 retireContent 取消任务、释放快照及过期定位；
  重挂载复用有效结果；最后一个语义消费者退出后按 FileTab 生命周期释放不再需要的快照／任务，
  不为纯源码标签长驻整份富内容 AST，不持久化 AST，不新建通用缓存或 Manager。
- **识别真实来源**：Link/Image 的 AST destination 与准确原始 range（含完整／折叠／快捷引用）是主真源；
  T1 HTML 的 href/src 及 T3 自动链接沿同一投影。swift-markdown 不公开引用定义节点，
  已有 TreeSitterMarkdown grammar 的 link_reference_definition/link_destination 可提供定义范围，
  先确认原生语法服务的真实命中或在当前源位置按需查询现有语法，
  不从 syntax color 反推目标、不为定义再建长期 parser/cache，不把定义中的转义当字面路径。
  Markdown 语法之外仅按鼠标所在行／token 识别明确的 http(s)、相对路径、带引号／反引号的路径、
  bare POSIX 绝对路径、file: URL 和文件名；普通单词、公式、围栏内字面 Markdown 不当作文档语法。
  代码中明确路径可以主动打开，但不重新解释代码。含空格、括号、Unicode、% 字面量与 URL 编码区分。
  :line[:column] 先尝试真实完整路径，仅在不存在且数字后缀有效时尝试去后缀；
  行列按目标实际文本范围解析，复用 NativeTextLineIndex.offset(atLine:) 和 TextKit；
  外部行列从 1 开始，内部物理行为 0 基，列按源文本 UTF-16 坐标，不落入代理对内部；
  不接受 0／负数／溢出、不将越界位置截到无关内容后宣称成功。
- **原生交互**：在 FocusReportingTextView／现有 SourceTextEditor.Coordinator 接入 Markdown 源码动作；
  NativeCodeTextView 是 Source/Diff 共用底座，只复用真实 TextKit 2 坐标接口。
  通过 characterIndex(for:) 与实际字形/行矩形核实命中，而非最近插入点；
  转换窗口坐标、滚动、折行及被截断的长行，空白／gutter／滚动条无命中。
  ⌘ 按住才显示手形及主题链接提示，松开、离开、失焦、源区间变化立即恢复。
  对语法明确的候选显示可操作提示；本机／SSH 文件存在性在实际打开时由后端确认，
  不在 hover 逐词 stat；失败明确提示，不把高亮颜色当授权结果。
  使用原生修饰键、tracking area、mouse down/up 与真实拖动判定，
  普通点击、多击、⌘拖选、Shift 选择、IME、右键及 Undo 保持原生输入，
  仅成功识别的 ⌘单击执行一次动作。可通过源码上下文菜单、键盘及 AX 触发同一动作。
  回调随 SourceTextEditor make/update/dismantle 和 retireObsoleteDocument 绑定／解除；
  不用全局 NSEvent monitor、透明覆盖层、修改正文 .link 属性或第二套语法着色。
- **统一导航**：改现有 Project.openMarkdownLink 与预览回调为同一真实文件动作入口，
  明确来源是源码还是预览、来源 DockItem/组及文件版本。Dock 的 canFocusGroup／focusGroup
  与当前 tab 归属负责发起许可，不允许后台窗或旧 companion 发起动作。
  捕获来源组、项目、文件版本、backend／机器及连接身份；异步授权后再次核对一次真实当前目标，
  不在多层重复相同 isCurrent()，也不以 key window 代替真实 Dock 目标。
  原有 request 变化、目录、连接及 FileTab membership 检查是实际不同的边界，
  复用 fileContentRevision/targetGeneration 与已有 SSHHostWorkspaces.connectionRevision，
  不新增平行 generation；动作取消后不再打开目标。
  新文件／Browser 从已确认的来源组打开，复用既有标签时选择其真实所在组而不移动标签；
  既有标签身份仍按 path+workspace，newBrowserTab 复用当前真实选中组的既有入口；
  用户后来切换标签／组／窗口，旧动作不抢焦点、不从事后 activeGroupID 取组。
  http(s) 明确点击走既有 Browser；GFM 邮件链接仅通过明确的 mailto 原生交接，不自动发信，
  不将其它任意 scheme 交给系统或执行脚本。
- **目标与路径**：同页锚点直接在当前源／阅读视图定位，避免走文件 IO；
  跨文件锚点及行列请求等待目标 FileTab 的实际内容版本就绪，通过既有 pendingMarkdownSource／
  pendingMarkdownFragment 和 locateMarkdownSource 的真实源码定位路径交付；
  已挂载编辑器立即按当前目标版本消费定位，未挂载时才由 pending 在挂载后消费；
  显式定位走 locateMarkdownSource，不受自动双向滚动开关限制。
  SourceTextEditor.makeNSView 当前在设置 restoreOnFirstLayout 前清空 pending，回调只 min(offset,length)，
  若其间编辑／更换目标会把过期位置截到新正文。真实首次布局、实际聚焦及消费时核对目标版本和身份，
  不把截断当成功；复用这一待定位机制支持普通文本行列，避免新增 Markdown 专属与通用定位双轨。
  必要时使用 Project.setFilePreviewMode／现有 Dock companion 显示对应面，
  不直接用 setFilePreview(true) 绕过并排状态，不因链接打开强制拆并排。
  T2 已统一仓库根／相对 Markdown URL；裸绝对路径／file: 是显式文件系统语义，
  不把 Markdown /assets 解释为 Mac 根路径，也不把裸 /Users/... 解释为 GitHub repo 根。
  不展开远端 tilde 到本机，不回退同名本机文件，不跟随越权 symlink。
  保留 PreviewResource 的实际授权及现有 backend confined read/checkConfinedFile；
  只允许真实文件，明确目录引用在当前阶段不创建文件标签；
  如需导航目录，使用已有 Files 目录入口而非另建树浏览器（现有 revealFile 只支持文件，
  不能把目录支持写成已具备；本阶段非目标）。未授权范围使用既有显式打开入口而非自动授权扩大。
  普通链接导航不主动保存草稿；沿现有失焦／切换自动保存设置，不承诺取消合法自动保存。
- **同任务清理**：删除 MarkdownFilePreview 与 MarkdownOutlineView 分别 parse 的旧任务和被共享结果替换的
  markdownOutlineRequest/markdownSourceIndex/markdownHeadingOutline 镜像存储；
  现有 collapsedHeadings/阅读及源码偏移保留真实归属。删除被统一动作取代的 preview-only 分支和
  只按项目／key window 判定的旧 isCurrent 入口；在执行边界保留必要身份检查，
  迁移仅测试硬编码「回调恰好两次」的断言，验证真实在途失效。
  不复刻 TerminalSession.existingFileURL 的本机 cwd／FileManager、不要新建 LinkManager。
- **验收 M04/M05/M06**：MarkdownResourceScopeTests（实际 SSH、Finder 同名隔离、旧目标编辑）、
  NativeEditorLayoutTests（现有 wrapped/unwrapped hit 与真实长行）、NativeEditorCompositionTests、
  NativeSyntaxHighlightingTests、TextCoordinateIndexTests、FileTabPersistenceTests、
  WindowOwnershipIntegrationTests、NativePaneRetentionIntegrationTests、MarkdownScrollPrecisionUITests；
  真实 App E2E 验证 ⌘点击、修饰键光标、Drag、目标文件／行列／锚点／Browser 可见、并排及跨窗。
  对同文档 preview/source/outline 计数共享请求，检查冷源码与未导航编辑成本、原生对象及草稿；
  不能只断言回调或 URL，验证实际目标归属、文件字节和读写路径。

<a id="p3-t5"></a>
### P3-T5 原生预览查找、命中定位与菜单焦点

**位置：** WorkspaceWindowModel.focusedPreviewFile/showFind/canFind、FindWidget、EditorFind.swift 的 TextFindMatchIndex、
MarkdownFilePreview、MarkdownPreview、MarkdownSelectionText、MarkdownReaderCoordinates 与 MarkdownGlyphHit。

- 接入当前[共享查找浮层](../../../docs/features/find.md)：唯一系统 `⌘F`，
  主动选区填入查询、Enter／Shift+Enter 或按钮导航、Esc 关闭。源码继续使用 TextKit 的共享查找实现；
  先按 focusedPreviewFile 判定实际 Dock 表面（含 .filePreview companion），再判断是否有可用查找后端；
  showFind/canFind 不允许未就绪／不支持的阅读面进入 file.textFind。Markdown 只读，不显示替换；
  CSV／HTML／终端／Diff 保留各自后端，SVG 等仍不支持。不新增主菜单、快捷键监听或全局搜索服务。
  复用 FindWidget 的宽度、选区填入规则（有效非空单行、少于 524288 UTF-16 码元）、重复打开与焦点恢复；
  默认字面查找，不另外增加正则、整词、选区范围或替换功能。
  Markdown 阅读器持有查询、结果、在途请求和字形坐标，不复用依赖 NativeCodeTextView 的 TextFind 状态。
  未挂载／仍解析中只允许准备状态或禁用；关闭阅读面取消对应查找，仅在当前有效 Dock／窗口恢复原生焦点。
- 复用 T1–T3 的真实可见内容和 MarkdownSelectionText.visible 语义遍历，
  构造当前查询所需的有界文字段与实际映射；搜索全部已展开文档而非只搜 viewport。
  复用已有 TextFindMatchIndex 有序压缩位置索引与 TextFindOptions 字面匹配能力；
  索引使用阅读顺序的单调 UTF-16 位置，映射原文时允许非单调脚注及长度变换。
  同一逻辑段匹配复用纯匹配逻辑，必要时最小提取 TextFind.matches 的无视图部分；
  不逐命中分配对象、另建压缩索引、为全文复制／屏外布局建立缓存或抽象通用查找框架。
  匹配可跨同一逻辑文字段的格式、链接、实体、软换行；不跨无关块、格或图像，
  不匹配隐藏 YAML、标签、折叠正文、已加载图片 alt／渲染公式的 TeX 或不可见标记。
  可见失败回退文字及实际 caption／代码／脚注可查找；生成的编号、分隔符或替代文字
  若没有真实字形及坐标，不作为可精确高亮的命中。明确不做 OCR。
  现有 MarkdownSelectionText.Piece 的 nil source 间隙推断只服务复制，
  不能拿它或整页剪贴板字符串反推搜索源区间。
  只有真实可见的合成文字（如实体、脚注编号）沿 T1–T3 的原文映射／实际字形定位，
  保持显示坐标和原文范围的区别；不为搜索另做全文渲染或屏外测量。
- 用当前文档版本、实际查询及 visibleBlockIndices/details 展开状态关联结果；
  本地／在线图像、图表／公式实际失败回退时才将其可见文字纳入查询，恢复成功则移除；
  未布局或未加载的附件不猜测成失败文本，不为搜索触发额外 IO／全篇布局。
  复用资源视图的真实状态变化通知影响到的查询结果，不创建全篇资源状态镜像。
  复用现有 reader 的懒 row 定位、scroll(to:) 和 glyph hits 高亮；导航只枚举当前可见范围所需的命中，
  不将压缩索引展开为整页 NSRange 数组。
  查找所有命中数、当前结果、前后环绕与无匹配；显示当前命中及可见范围其他匹配。
  不将查找选区写进 MarkdownReaderCoordinates.selectedRange 或源码 caret；
  共享现有 Canvas 的真实字形绘制，避免第二套选区或覆盖层抢事件。
  查询取消、编辑、展开、关闭和移动时清理过期结果，普通主题/滚动只重绘，不重新扫描；
  若主题选择改变 picture 候选或真实失败文字，则只因实际可见语义改变更新结果。
  空查询立即清除，不缓存整篇搜索文本直到标签关闭；首次打开/查询实际需要才准备，
  大文档使用后台查找并测内存，不能主线程先创建全篇副本再交后台。
- **同任务清理**：沿用 focusedPreviewFile 的实际 Dock 表面判定，删除阅读面误回落到源码的分支；
  只由窗口打开查找，补齐 Markdown 阅读器；
  导航、关闭归阅读器，不恢复旧窗口命令转发，不新增分发表、协议或替换许可的平行状态。
  搜索与复制复用真实语义遍历，删除被替换的重复抽取代码，
  不能为精简删除复制用的附件语义、选区或原有 HTML/CSV Find。
- **验收 M07/M06/M08**：SwiftMarkdownSelectionTests、SwiftMarkdownLayoutTests、
  TextFindTests、WindowOwnershipIntegrationTests、HTMLFilePreviewTests.testFindMenuTargetsReadOnlyHTMLPreviewRatherThanItsSource
  的现有宿主验证方式，以及 FindWidgetUITests／MarkdownPreviewUITests／MarkdownSelectionBoundaryUITests。
  先复现单预览／companion 缺少专属查找以及源码回退；修复后确保并排不落回源码；检查匹配数、实际屏内高亮、真实第一响应者、
  下一处和上一处、重复 `⌘F` 采集主动选区、折叠与展开、无匹配、IME 查询、实时编辑和双窗。
  回归全部真实可达 Find 路由，保存字节、Undo 和原生编辑状态不变。

## 阶段验收

以当前 [R01–R11](../../../docs/testing.md#文件预览共用验收)、
[开发验收规范](../../../docs/testing.md#根因与回归覆盖) 和 [性能规范](../../../docs/testing-performance.md) 为准。
下列为 P3 变更的专项条件；各任务按 M 编号完成受影响入口，不重复验证未变化的共享底层实现，
也不以既有审计抵销本轮变更验收。实际变更的限制测边界前／等于／后，删除旧限制后验证旧边界与更大合法输入。

### M01 静态 HTML 与原文投影（T1）

- 对经核实的每种标签／属性分别验证单独、连续、嵌套、跨 AST 子节点、行内与块级；
  在标题、段落、列表、引用、表格、链接内组合强调、上下标、下划线、实体、软硬换行、pre/code。
  覆盖普通／混合大小写、单双引号／无引号属性、属性顺序／重复／缺失、空标签、注释、错配与未闭合标签、
  合法隐式闭合及错误 HTML 修复后的真实源范围；检查 HTMLBlock 与 InlineHTML 交界、Markdown 空行和 MDX 字面表达式。
- Unicode 文本覆盖中文、日本语、RTL 与双向混排、组合音调、非 BMP、ZWJ、变体选择符、实体多码点、
  NBSP、tab、CR/LF/CRLF 混合及 U+2028/U+2029；重复文字、实体和转义必须逐字对应真实 UTF-16，
  不按归一化后字符串或最近偏移猜测。空白、隐藏注释、无字形节点与合成分隔符不产生虚假的选择／点击。
- 实测旧 InlineHTML 单标签 8192 字节、HTMLBlock 256 KiB、递归投影深度 32 的各侧；
  大量同层／深层节点、空子树、成对及不成对标签、超过预算后仍有尾部普通正文。
  对 script/style、iframe、事件属性、表单、外部 URL、未知／MDX 标签分别验证静态可见语义，
  不执行、不访问非图片外链、不无声丢弃合法邻接内容；用隔离回环请求探针观察实际网络副作用，不只断言 parser 返回 nil。
- 判据：公开规范及明确对照样例的可见文字、格式、行距、真实原文区间、选择、剪贴板和 AX 一致；
  复制前后源缓冲与磁盘原字节不变。深层解析失败须在负责投影的路径有可读退化，不能吞掉子树。

### M02 富内容、静态布局及资源生命周期（T2）

- HTML details：无／空／带格式 summary、初始 open／closed、嵌套多层、两个相同标题、
  关闭子项后切父项、插入／删除前文、Undo/Redo、改变 open 属性、换主题、资产 refresh、模式切换与重挂载。
  核对实际展开内容、阅读坐标、隐藏正文不被复制或查找；非同一结构不能继承旧 disclosure 状态。
  picture：source 顺序、暗亮匹配／不匹配／无效 media、无 source、img fallback、空／缺失 alt、
  有效／损坏／越权候选，换同明暗主题、改图源及取消在途加载。带链接图片的成功／失败占位均可打开外层目标。
- 原生布局：已支持的表格跨度、列对齐、空格／缺格、caption、嵌套列表／表格、宽表横向滚动及长单元格；
  0/1/多行多列、极宽与长表；有／无显式尺寸的横竖图、HTML width/height 的 1 和 4096 两端，
  0、负值、溢出、非法单位以及已核实的百分比属性；同段多个图片、公式、链接与普通字形的换行、baseline、
  嵌套格式和拖选。检查水平滚动条、边缘裁切及实际点击区域，缩放不得放大错误的低分辨率替代物。
- 图片及 GIF：按 [共享图片契约](../../../docs/features/image-preview.md) 验证新的 Markdown／HTML／在线入口，
  覆盖实际支持类型、错误后缀／无后缀、方向／比例／色彩、损坏和伪造图；不重写共享解码专项。
  验证 MarkdownPicture 的 16 MiB 输入、RasterPreview 的 32,000,000 原像素、2048 poster／1024 GIF 帧、
  GIF 帧数与累计 8,000,000 像素预算各侧，超限保留完整首帧；真实播放、后台暂停及取消。
  大图查看核对原像素，而非将缩略图放大；原图详情和动画资源随实际查看生命周期释放。
- 在线图片：真实回环 HTTP fixture 覆盖 Markdown／img／picture、链接图片、无扩展名 SVG 徽章、查询参数、
  重定向、HTTP 状态失败、非图片响应、错误 MIME、无／错误 Content-Length、分块超限、超时、断线、取消及重试；
  另用公开 HTTPS 图和 GitHub raw／徽章验证实际网络路径，不上传用户文档或凭据。
  检查真实 GET、Cookie／Authorization／Referer 缺失、未请求脚本／SVG 内部外链；
  纯源码、折叠、未选候选和仅查找不下载；重复布局、换主题／尺寸、无关编辑和关闭不造成重复或迟到发布。
  核对下载字节、图像像素、失败占位、重试恢复、原生查看和外层链接目标，不要求绕过 ATS 或证书失败。
- SVG：复用 [SVGArtwork 净化与矢量契约](../../../docs/features/svg-preview.md) 及 SVGArtworkTests。
  本地／内联／在线入口核对实际图像、原比例、矢量查看、引用／脚本／内嵌栅格及输入预算的一致性；
  不因入口不同绕开共享净化，不在 Markdown 测试重复实现 SVG 专项。
- 媒体：audio/video controls 与缺失 controls、src/source 的选择顺序、无效和不可读候选、大小写；
  NativeMedia.candidate 当前 mp4/mov/m4v、mp3/m4a/aac/wav/aif/aiff/caf/flac，
  用可实际解码的媒体覆盖支持组合；错误类型、损坏容器／轨道、DRM、外部引用媒体、64 MiB 暂存边界。
  明确区分原生可解码与文件后缀，不自动播放；真实加载、暂停、定位、背景切换、关闭、断线、
  同 URL 替换及暂存回收，检查真实 AVPlayerItem、实际帧／样本及暂存目录，而非只检查按钮。
  既有设备播放验收按共享 R09/R11 归属，只有本次改变的嵌入路径复验相应实际结果。
- 判据：正确可见的静态内容和实际动作，所有成功／失败／取消路径均回收资源；
  只发生实际选中图片所需 HTTP(S) 请求及正常重定向，无错误目标或重复绘制；
  资产尺寸变化后真实阅读位置和源字节不变。

### M03 GFM、元数据、公式、脚注与锚点（T3；投影相关回归 T1）

- 遍历全部适用 CommonMark/GFM 规范例；重点区分 table span 扩展与标准 GFM，
  任务清单、五类 Alerts、列表缩进／编号／空项／紧松列表、六级 ATX/Setext、围栏长度及语言、
  引用式完整／折叠／快捷链接、引用定义前置／后置／重名、多行目的地、链接与图片嵌套、
  裸 www/http(s)/邮件、尾部标点与括号、代码及转义。对 HTML ordered start 的现有 ±1,000,000
  边界和整数溢出也验证真实编号，不因标签格式重构产生算术崩溃。
- Front Matter：保留既有 YAML 专项；本次验证 BOM、换行、合法／错误／超限 metadata 与 Markdown 源重写组合，
  核对元数据菜单、首末正文及后续标题／脚注／公式／链接的原始坐标，无磁盘改写。
- 脚注：首次／重复／相邻引用、重名、Unicode／大小写、空／无定义／未引用定义、列表／引用嵌套、
  空行后续段、4 空格／tab／代码缩进、表格／HTML／公式及真实链接在定义内。
  定义放在首／中／末，读者末尾重排、重复引用往返、跨折叠章节及 details；
  验证选区实际显示顺序与源区间非单调的情况，不能把不在拖选中的正文夹带进剪贴板。
  自定义锚点与内部脚注编号冲突、重复标题后缀碰撞、空标题、标点、Unicode 规范形／大小写、
  编码 fragment、同页空 fragment／不存在目标；确认实际可见的唯一目标，折叠只揭示真实祖先。
- 公式：单／双美元、块 math 围栏、行内与 display、货币、空／未闭合／转义、TeX 上下标／括号／矩阵、
  字面内部 math token 前缀与真实公式共存、Unicode、连续公式、畸形和超长表达式；
  现有 MarkdownMath 的 8 KiB 候选扫描距离和 16 KiB display 源码预算各侧，
  含大量未闭合美元、长转义串、交错 Markdown 分隔符、链接、图片、HTML 和脚注。
  判断实际 typeset／可读失败与精确源范围，不吞合法邻接文本或让字面占位符禁用全篇数学。
- Mermaid：依赖的全部 30 种当前图型，实际有代表性的每种语法变体、空／未知／错误源、Front Matter、
  换行和中文、图片查看／错误回退、同位置源码编辑和同明暗模式换主题；16 KiB/160 行/1024 字节行长
  旧边界、依赖 50,000 字符／flowchart 500 边及 paddedCanvas 原始／扩展几何 4000 pt 边界、极长标签和稠密图；真实静态 click/link/links
  及含这些词的合法文本。检查图像非空、关键像素和源行号、无脚本执行／外部请求及峰值内存；
  不用缓存命中冒充新图，未知扩展保留原文。
- 判据：规范例、独立公开文件对照及可见字形／源区间同时正确；实际片段、折叠往返、剪贴板、
  图形及公式像素均能对应当前源版本，不用 AST 类型相等代替阅读结果。

### M04 原生源码命中与交互（T4）

- 源码／预览／并排，链接标签、目的地、引用定义、图片、HTML 属性、裸文件名与文件路径，
  同行多个候选与重复标签、行首／中／末、跨行／跨视口、图文混排、长 URL、
  左右滚动到不同位置；普通字符、标记、空白、gutter、滚动条、被裁切／遮挡的内容及最近插入点不误命中。
  全部 8192/12288/24576/showAll 长行设置 × 折行开关，原生视口不同宽度、字体／字号、
  中文／emoji/ZWJ／组合字符／RTL、软折行与 CRLF。路径行列定位还要覆盖非 Markdown 文本目标，
  文首／末行／空行及实际折行，不能把显示行当物理文件行。
- ⌘ 按下／释放时鼠标静止或移动、进入／离开、失焦、拖动、修饰键混合、左／右键、双／多击、
  Shift 选择、⌘拖选、键盘／AX 上下文动作、只读／编辑；IME 有 marked text、确认／取消候选期间，
  不抢占 NSTextView 编辑手势或 Undo。检查真实按键与原生 pointer 变化，不以内部 callback 作为成功。
  光标提示只表示明确候选，确认存在及授权在真实打开动作完成。
- 判据：点击到实际目标文件／锚点／行列／Browser；仅一次副作用，保留普通文本原生行为、
  输入法、已选文本、实际焦点、Undo 和源字节。复用 MarkdownScrollPrecisionUITests
  与 NativeEditorLayoutTests 的真实 glyph／scroll／TextKit 验证。

### M05 路径、编码与授权（T2 路径资源；T4 导航）

- 本机仓库、子目录、嵌套仓库、Git worktree、非仓库、Finder 外部文件、获授权 Windows Tailscale SSH；
  仓库根等于、位于或超出授权目录，路径同名不同机器，目录改名与连接更换。
  相对／仓库根／裸绝对／file:／http(s)／mailto／同页及跨文件 fragment，引用式和行列后缀；
  文件名真实含冒号数字、空格／单引号／括号／换行／tab、%/#/? 字面与编码、非法百分号、
  Unicode 规范形、大小写、255 字节路径分量、盘符／反斜杠／UNC、显式 tilde。
  分清原生裸路径和 Markdown URL：只解码一次，不把远端路径交给本机，不支持的路径语义明确拒绝。
- 真实目录、空文件、常规文件、目标不存在／无权限／悬空链接／循环链接／FIFO/socket、
  symlink 指向范围内外及 symlink/.. 实际语义，根路径相似前缀、混合转义和绝对路径逃逸；
  授权后、读／打开前替换路径或连接，真实读时增长／截短／权限改变及 SSH 超时、断线／重连。
  LocalWorkspaceBackend.readSync 已按打开的 fd 确认路径及类型；
  远端 PreviewResource.remoteResource 打开描述符后验证实际路径及文件身份，再从同一描述符读取；
  resolvedFile 验证后 Project.openFile 仍会独立打开路径，需核对实际 FileTab 的读入边界；
  检查授权与实际读取／新 FileTab 打开间替换目标的最终结果，不能用路径字符串检查代替打开对象身份。
  有可达跨边界时修共享授权／实际 IO 所有者，而不是在每个 HTML 标签、预览按钮加相同 guard。
  用受控隔离夹具的不同内容标记证明没有读取外部字节；保留真实后端身份和非协作文件系统的已知边界。
- 以 TextFileEncoding.choices 的九种真实编码（UTF-8、UTF-8 BOM、UTF-16 LE/BE BOM、
  GBK、GB18030、Shift-JIS、Windows-1252、ISO-8859-1）分别构造可往返的合法文本，验证 CR/LF/CRLF、
  混合行尾、无末换行、解码失败、编码声明矛盾、不可表示的编辑以及 NFC/NFD 差异。
  不要求 GBK 等编码表示不支持的字符；分别验证其拒绝和保留草稿。
  路径引用与实际 glyph、源 UTF-16、磁盘字节分开核对。行列测试 0/负数／溢出／越界／省略列，
  文首／末行与空行，只有真实存在的目标能定位。
- 判据：真正的目标机器、路径、可见位置及 Dock 正确，未经授权的文件内容不读、不写；
  在线图片仅走明确图片引用的网络读取边界，不能替代文件权限。
  失败不回退本机、不用无关位置冒充成功，普通导航遵守既有自动保存设置；
  预览、查找和纯浏览不写盘，实际编辑保存必须精确往返。

### M06 文件、窗口、版本与竞态（各任务；共享快照及导航由 T4）

- 冷源文未导航、首个 ⌘点击、热预览、源文打开大纲、并排同时请求、反复重挂载、
  无文本／加载失败／恢复；合并输入、撤销／重做、修改或删除命中链接、重复点击相同／不同链接、
  旧快照同页跳转、旧大纲选择、图片／公式／Mermaid 及查找结果晚到。
  对解析开始、每个真正异步 IO 的挂起、结果即将发布、首次布局还未发生的时间点分别插入变化，
  用现有可控制的宿主任务及 fixture 建立顺序，不用随意 sleep 代替前提。
- 目标已打开／未打开／正在加载、源码／预览／并排、同路径异项目／异机器、目标尚未挂载、
  源或目标编辑、重新编码、外部保存／重命名／删除、dirty／clean／readOnly、
  文件恢复或变成非 Markdown；点击后切 tab、切组、移动 companion、切项目、切窗口、关闭任意一侧、
  关闭源／目标／项目／窗口与会话恢复，连接中断后新连接、A→B→A 与乱序旧结果。
  显式跳转复验滚动同步开／关；查找浮层持焦点时仍作用真实阅读侧。
- 保存共享验证：自动保存开启／关闭、等待／在途／失败、同大小同 mtime 外部写入、编码更换、
  冲突比较／显式覆盖／取消、撤销回原字节、关闭保护、另一个标签并发写入。
  复用 FileTabPersistenceTests 的真实磁盘比较；只新增本次语义／导航／查找会触发的交叉场景。
- 判据：一次共享语义请求对应有效版本，普通源码编辑不新增富内容解析；
  同一原生文本对象及 Undo 不变，失效结果不发布、不夺焦、不打开错误文件。
  统计每个实际解析／资源加载／动作提交次数及关闭后保留对象、任务、临时文件、播放器，
  不把任务 cancellation flag 当作实际资源释放。

### M07 预览查找、复制与焦点（T5）

- 空／无／单／多／密集命中、大小写、组合 Unicode 与等价规范形、实体、ZWJ、中文／RTL、长查询、
  重叠匹配、同一段跨格式／链接／软换行、跨无关段／表格单元格／图像的负例、
  多段脚注及前置定义导致的阅读顺序、代码高亮、实际可见 caption 与回退文字。
  查找不匹配隐藏 YAML/注释/标签、折叠内容、不可见 alt／TeX／Mermaid 源码及无字形的复制分隔符；
  本地／在线图片、图表／公式从 loading 到成功或失败、资产 refresh 与折叠状态变化后也更新真正可见内容，
  不因纯主题／滚动重新扫描整个文档。屏外内容按可读语义检索，不为搜索主动下载或布局所有资源。
- 当前第一／中／末个匹配、连续下一处／上一处及环绕、屏内和屏外高亮，
  大量结果（压缩索引完整计数、随机定位及跨块非单调原文）、查询清空、Escape、
  主动选区填入查询（重复打开、单行边界）、普通复制／选区拖动／⌘A/⌘C、查找输入框中文 IME；
  选区和搜索高亮共存，命中位置不写入 source caret。
  源码／预览／companion、不同 Dock 与双窗、冷解析、查找中编辑／撤销／换主题／折叠／关闭、
  终端／Diff／CSV／HTML／SVG／图片／媒体／Browser 的查找入口与各内容实际支持的局部操作。
- 判据：匹配计数与阅读顺序来自独立可见文本预期，真实匹配字形在屏内；
  实际操作 `⌘F`（包括重复打开和主动选区）、查询输入、前后导航、关闭及可写表面的替换展开。
  只读表面不显示替换，查找框与阅读器／源码间不串操作，关闭查找不误清普通选择。
  不用复制生成的替代文本冒充屏幕匹配，源正文、撤销栈与磁盘字节不因查询而改变。

### M08 实际运行环境与规模（各任务的受影响路径）

- 当前实际 macOS／SDK／Apple Silicon，保持 15.6 部署目标；Debug 与优化构建、签名及 Dev 隔离；
  当前可选主题、系统跟随、明暗切换与同明暗换主题；中英文界面、RTL 内容、字号、折行和滚动同步。
  单／双窗与 Dock、窄窗至超宽、连续改变尺寸及当前实际显示倍率；鼠标、触控板、键盘及基础 AX 动作。
  不另设 VoiceOver 专项、无关硬件认证或系统设置全排列；必要环境不可执行时按现行规范记录。
- 空／1／500／5000／20000 行及块、100000 条短标题／链接／脚注等密集边界，
  单一巨段／极长单行、深嵌套、超宽与长表、重复标题后缀、实体／引用／未闭合分隔符、
  富内容组合的 32 MiB 文件边界（包括实际编码后字节数）；不能以全相同短段落代替富文档。
  用合法小输入复现极端展开或几何开销，在隔离环境逐级扩大规模；不把耗尽宿主内存作为测试手段。
- 10/100 次冷／热打开、模式与窗口切换、关闭／重新打开、连续编辑／滚动／查找／图像加载与取消；
  持续实际工作会话，记录空闲、首帧、峰值、关闭后稳定 RSS/footprint 与 retained 对象，
  对比变更前后相同夹具的解析次数、主线程最长占用、真实可读首帧、输入／跳转／滚动延迟、
  中位数、P95 和最差值；热操作至少 30 次，记录原始数据、设备及构建配置，
  不以平均值或一次峰值掩盖回归；没有证据不增加缓存、并发队列或刷新定时器。

### 组合与根因验收

使用 Bailey README、合法可读 SKILL.md、科研 Markdown 的隔离副本，以及一组共享的高密度主文档和相互链接文件，
包含正常／失败资源、非 Markdown 目标、真实 Git 仓库和授权 SSH。小规范例用于定位缺陷；完整主文档用于证明交付。
利用现有 XCTest fixture、参数循环和已锁定规范样例，优先在宿主层遍历有限组合；
覆盖全部已识别且适用的条件与极值；有限可承受的组合逐一执行，组合过大时系统扩展两两、多因素及已知失效条件。
不对无关环境、格式、主题和设备做机械笛卡尔积。
下列组合验证跨任务根因，不另建重复测试矩阵：

| 组合 | 实际需证明的最终结果 |
| --- | --- |
| M01×M02×M03×M07 | HTML／Markdown、脚注、实体、公式、图片与折叠混排；显示／精确回源／拖选／复制／查找一致 |
| M01×M03×M05×M06 | 九种编码与行尾、Front Matter、多次重写、编辑／撤销及保存冲突；原始字节与实际位置准确 |
| M02×M05×M06×M08 | 同 URL 换资源、在线图片取消／重试、symlink、权限变化、实际 SSH 断线重连、窄窗与主题；无越权／过期图片／媒体泄漏 |
| M03×M04×M05×M06 | 相同链接从源码及预览打开，跨锚点、跨普通代码文件行列、异机同名及目标尚未挂载；真实目标与焦点正确 |
| M04×M06×M07×M08 | 超长折行、Unicode/IME、⌘点击、拖选、双窗、查找浮层及实时编辑；原生输入与命中不串扰 |
| M02×M03×M07×M08 | 长富文档，图片／公式失败后恢复、Mermaid 原地更新与主题变化、展开／折叠、查询及连续滚动；计数、可见像素和锚点同步 |
| M05×M06×R06/R10 | 本机 Finder 文件在 SSH 项目、远端连接代次变化、保存冲突／关闭保护；同名本机文件及未保存草稿均未被错误操作 |
| M01–M08×R08/R09/R11 | 受影响的入口从真实 FileTab/Dock/原生视图到最终像素、目标和磁盘；100 次循环及长会话无持久泄漏 |

每项缺陷先用真实前提证明 Red（例如旧图确已加载、当前焦点确在 companion、远端通道确已失效、
原始源区间确非单调），随后在失效不变量的所有者修复并验证 Green，再删除旧实现与已证冗余的判断。
沿同一根因的所有实际入口补回归；不加任意等待、刷新整个 View、重试、吞错、限制正常输入或放宽断言来造绿。
新增测试以当前需求为准，不测试假想状态或为测试引入生产框架。
仅在能证明底层能力覆盖同一风险时删除上层保护；保留授权、真实文件身份、资源边界和数据完整性。
P3 各任务完成前均复查自身实现及清理，不能将本应完成的接入或失败留给最后验收。

### 执行及核销

宿主以现有测试类和 Makefile 执行定点 Red/Green/Refactor，再运行相关类；
例如 `make test:SwiftMarkdownNativeTests,SwiftMarkdownSelectionTests,SwiftMarkdownLayoutTests`。
实际资源专项按 M02/M05 补跑 SVGArtworkTests、NativeMediaFileTests、HTMLFilePreviewTests、
MarkdownResourceScopeTests、FileTabPersistenceTests；完整 App 独有的交互复用现有
MarkdownPreviewUITests、MarkdownInlineHTMLUITests、MarkdownMathUITests、
MarkdownSelectionBoundaryUITests 和 MarkdownScrollPrecisionUITests，
通过 `make test:ui ONLY_TESTING=BaileyUITests/MarkdownPreviewUITests` 等选中真实方法执行。
每任务核对 `make build`；涉及依赖或发布路径时另按规范运行 `make build:release`，
GUI 前使用 `make build:dev` 或现有 `make build:ui`；阶段整合 `make test`，不为每项重复全量。
仅宿主不可替代的真实操作进入 GUI，不能借此缩减逻辑、实际文件或原生组件测试覆盖。

按 [共享验收环境](../../../docs/testing.md#文件预览共用验收) 隔离 Dev、远端与图形会话。
执行时按当前授权和实际环境安排必要 GUI／宿主测试，不因历史审计或过去暂停状态跳过。
每项实际执行必须确认测试确被发现、真实前提、完整退出状态及最终像素／剪贴板／源区间／磁盘字节、
窗口身份和任务释放。阶段审计按上述 M/R 的实际取值与组合核销，不新增第二份永久测试清单；
每个不可执行条件明确原因、实际尝试、替代证据、影响、补验方法及 Gate 限制。
仍缺必要证据不得宣称全部通过或无保留 Go，不以旧 audit 抵销本轮验收。
每任务同步 docs/features/markdown-preview.md；T2 在线图片交付时同步文件预览资源边界，
T5 同步 docs/features/find.md；只有共享契约变化才修改所属文档。
未实现能力不提前写入现行产品说明。

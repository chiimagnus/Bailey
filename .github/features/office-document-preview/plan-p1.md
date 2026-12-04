# P1：在原文件标签里读 PPTX、XLSX 和 PDF

P1 保留当时的 Quick Look 平台探针与交付证据；最终 XLSX 行为由 P2 接替，不保留 XLSX 的系统版式。只有 PPTX 继续使用 Quick Look。

交付本机只读查看；Word 第一版仅走显式的「用默认应用打开」。
复用系统和合格开源组件，文件身份、打开位置、更新与关闭仍由 Bailey 管理。
严格按 P1-T1 → P1-T2 → P1-T3 执行，前一任务验收闭合后再进入下一任务。
PDF 使用系统 PDFKit；技术选型独立不代表可以跳过前置任务。

## 现状与接入边界

Files／搜索／系统打开经 `Project.openFile` 创建 `FileTab`；
恢复经 `restoreTabs` → `makeContent` 重建标签，最终都在 `loadIfNeeded` → `readContent` 加载。
共同缺口不是渲染器少一个入口，而是 `FileTab` 没有以文件身份和版本为准的只读文档内容分支：
Office／PDF 都落入栅格／文本识别和通用失败提示。共用读取、接受版本、活动归属和退休，
不共用渲染器，也不让视图自行重开文件。
`FilePreviewKind` 只代表有源码面的文本预览，不应为了新格式把它扩成任意文件渲染器。
继续保留 24266b9a 的浏览槽、076cec6c 的活动文档菜单与 38cc3cc0 的外部文件通知语义。

`FileTab.Content` 和后台 `LoadedContent` 是 Sendable。
后台返回已验证的字节／版本等值，不能塞入 `NSView` 或把一个可变解析器跨 actor 共享。
原生预览表面及其任务归同一个文件标签；SwiftUI 挂载只接线，不再建立另一份文件身份。
现有 `reloadFromDiskIfClean` 会给非媒体结果安装空文本存储，`matches` 只认识旧内容类别；
新增分支要同时接入接受版本、重载、相等判断和释放，不能仅补一个 View switch。
已有 `writeCurrentText` 的文本类型保护、真实脏稿／保存保护继续保留，不为“清理”删除有效边界。
当前未发现可直接恢复的旧 Office／PDF 实现，不做无关模块清理。

## 选型：看实际内容，不看支持扩展名的宣传

| 候选 | 已核对的能力边界 | 决定 |
| --- | --- | --- |
| [Quick Look UI](https://developer.apple.com/documentation/quicklookui) | 系统支持 Office，`QLPreviewView` 可内嵌；加载异步，公开接口不保证全部工作表、错误分类或文档保真 | Office 无额外依赖的基线，必须用实际画面证明完整内容。 |
| [DocReader 固定源码](https://github.com/germanhl36/DocReader/tree/d9d1c88534a05aa5c84d20c08e593482ee03db15) | PPT 模型仅有文本框，渲染强制深色底／白色 Helvetica；Word 模型仅有段落／表格；旧格式没有内容提供实现，会导出占位页。解包累积全量 Data，部分 XML 错误被忽略 | 当前版本不能承担第一阶段完整查看，不再强制执行它的渲染探针或为它补齐一个 Office 引擎。只参考代码；若换版本，先证明这些缺口确实消失。 |
| [docx-preview 0.4.1](https://github.com/VolodymyrBaydalka/docxjs/tree/c533f383069008d4a1e05c6171ef8777fd078385) | 可保留原生公式、表格和图片；真实 Word 绘图样本丢失数段形状文字，连续分页也不等同 Word | 不接入。Quick Look 的 Word 基线又会漏原生公式；两者都不是可靠 Word 内嵌路线。 |
| [SwiftDocX](https://github.com/Techopolis/SwiftDocX)、[Mammoth](https://github.com/mwilliamson/mammoth.js) | Word 内容结构或语义 HTML，不是完整分页显示引擎 | 解析参考，不用“读取段落成功”替代版式验收。 |
| [AnyView](https://github.com/ZhenchongLi/AnyView)、[DeckCraft](https://github.com/storytold/deckcraft)、[LibreOffice](https://help.libreoffice.org/latest/en-US/text/shared/guide/start_parameters.html) | 可参考原生文件查看组合、PPTX 导入／渲染和本地转换 | 不抄整套应用、不默认增加 Rust 引擎、服务器或要求用户安装 LibreOffice。 |
| [PDFKit](https://developer.apple.com/documentation/pdfkit) | macOS 原生 `PDFDocument(data:)` 与 `PDFView`，有页导航、缩放、选择、复制与文字查找 API | PDF 首选，无需第三方包；SwiftUI 外壳只在此桥接原生表面。 |

开源组件按固定提交、许可证、传递依赖与实际调用链审查；SPM 是集成方式，不是完整性或安全证明。
加入依赖前先过同样本和边界验证，再比较 Release 体积、打开耗时、峰值占用和关闭释放；
不提前承诺统一引擎，不增加“失败后依次尝试所有引擎”的重试链。
[P1-T1 证据](evidence-p1-t1.md)保存实际探针及源码依据。按首版取舍，不装完整 Office 引擎、
不捆绑 DOCX 渲染器；Word 打开动作只交付原件给默认应用。PPTX／XLSX 仍需通过各自的内嵌门禁。

## 任务

<a id="p1-t1"></a>
### P1-T1：用同一组文档比较系统和开源预览

先在临时目录确认 Office 候选的真实源码能力；已被源码证明不合格的候选直接记录原因，
不为了凑对照编译运行。对剩余候选做最小预览探针，不改 Bailey 产品。
使用无隐私、可重分发并能被实际 Office／iWork 正常打开的样本，
Word 至少三页（中英文正文、跨页表格、原生 Office Math 公式、内嵌图和最后一页标记），
PPT 至少三张（文本、图片、形状和末张标记），Excel 有单表、多表及末行／末列数据。
Word 的样本用于记录拒绝内嵌的依据，不再以完整 Word 渲染验收外开路线；T2 验证实际交付原件。
PPTX／XLSX 以实际内容与参考应用或可核对的文件结构／预期值比较，缺少参考应用时说明限制，
不安装额外应用替代设备条件。样本自行生成或取自授权公开资料，不使用用户的真实文档。
上游自制 ZIP／OLE 与“PDF 非空”测试只作边界夹具，不作真实保真对照。

在 macOS 27 上比较实际阅读、末尾内容、滚动／缩放／选择、外部保存、同名替换、
切换／跨窗挂载、失败界面和关闭释放。运行验收仅覆盖 macOS 27，
不要求补测 15.6；部署目标及 API 可用性仍按工程设置核对，不把编译成功当作旧系统运行证明。
检查无害的外链／本地越界引用、断网、坏包／错误 XML、密码锁定、假后缀和压缩展开量，
确认组件不会自动读其它文件、联网或执行主动内容；只用本地回环计数与临时标记取证。
不因依赖一个未知系统缓存／后台扩展而冒称可限制其内部解包内存；
记录 Bailey 可控制的输入预算和实测进程资源，不能满足要求则不接入。

[Zigzag 的公开记录](https://github.com/ZigaoWang/zigzag/issues/652)显示其内嵌 Quick Look 曾在打开普通 PPTX 时卡住主线程；
这是待验证风险，不是 Bailey 已复现的问题，也不采用其修复中的私有 API／KVC。
在独立的最小窗口进程内，以正常图文 PPTX 和损坏 PPTX 测 macOS 27，
涵盖初开／重开、加载中切换／关闭、首张与末张实际内容；另有外部期限并只停止自己启动的探针。
同时量首屏时间和窗口仍能接收操作，不能用主线程上的计时器或 `Task.cancel()` 证明卡死后可恢复。
如果公开 API 无法保证该格式的内嵌交互，先禁用这个不可靠入口、明确外开或试合格的其他方案，
而不是在阻塞后才期待应用内 fallback；不据此承诺其它系统的运行行为。

源码筛选、基本样本对照和一次复核形成选型结果即可停止探索，不无限扫描新库。
内嵌方案漏普通内容、只有缩略图／占位页或越权读取，均不合格。
Word 已决定外开，不再要求同类渲染器反复选型。若其余格式基线有实质缺口，
只比较上表中直接相关的候选，不把不合格格式写成已内嵌，也不擅自改为云服务／完整 Office 引擎。

<a id="p1-t2"></a>
### P1-T2：让 Office 进入现有只读文件链

在 `Bailey/Editor/FileViewerView.swift` 的 `FileTab.Content`／`readContent` 与 `FileViewerView` 建立共用只读文档链；
P1-T1 对应格式通过后才接入 PPTX／XLSX 原生版式浏览，可滚动阅读、切换工作表。
不承诺 Quick Look 正文可选择、复制或单独缩放；工作表精确选区与复制由 P2 的数据面提供。
保留 Word 的显式外开，不创建 Word 页面渲染器；在本任务去掉已提前试写的 DOCX WebKit 路径、
捆绑脚本／对应许可文件、失效的内嵌测试及文档，不留下双轨。
若仅 XLSX 版式未通过但共用的已验证文件链可独立验收，P2 可单独交付只读数据面。
六种后缀大小写不敏感，只作为候选；ZIP／OLE 魔数不能替代有效格式检查，
伪装后缀的合法文本保留既有回退，不发生无上限二次读取。
SSH 在构造本机 URL 或转移字节前拒绝，不误拦 SSH 项目中明确打开的 Mac 文件。

复用本机 backend 的普通文件、有界读取与原版本校验。
给 Quick Look 的只读快照必须是有效自包含包：预先核验包内 XML／关系与完整 CRC；
无权限、加密、坏主部件／子部件、外部资源或不能确认安全的主动内容说明限制并显式外开。
不以默认图标、等待计时器或不透明 displayState 猜测是否已读到正文。
`LocalWorkspaceBackend.revalidatePreviewFile` 会关闭描述符；校验 URL 后让第三方重开原路径，
并不能保证它读取的是同一个文件。支持 Data 的候选直接消费已验证字节；
只接收 URL 的组件必要时用唯一的私有快照，内容来自同次有界读取，不把工作区路径交给异步重开。
`openingReadDirectory` 的首次授权仍作用到真正的读取，快照按目标／版本管理，
失败、替换、关闭时清理，不把快照路径交给用户的外部编辑器。

沿用 `watchLocalContent` → `requestContentRefresh` → `reloadFromDiskIfClean`；
一起核对 `targetGeneration`、`matches`、`loadIfNeeded`、`updatePath`、
`invalidateDeletedFile`、`retireContent` 与 deinit，清掉被本任务替代的局部分支。
同版本重绘／重挂载不重新解析，换版本才刷新；跨格式改名、删除／重建、取消与晚到结果不串目标。
可见但不活动的分栏仍更新；后台未消费标签不渲染。
Quick Look 跨窗留用时关闭自动随宿主窗销毁，只在真正退休时调用 `close()`；
如需重建，同版本只恢复公开 `displayState` 支持的状态，不检查私有视图。
旧挂载的拆除和旧渲染结果不能关闭新挂载；临时快照按实际使用期保留与清理。
其它实现按其实际契约取消和释放；只允许同一已授权文件的短暂重载失败带明确提示保留旧版，
权限撤回、删除、退役或真实目标变化不能继续显示旧正文。

预览不进入文本存储、编码选择、保存或源码预览切换，原生视图的焦点回调接入 `onFocused`／`canFocus`。
没有读取成功也可从有效本机文件目标执行「用默认应用打开」：
文件标签右键提供入口，失败页可提供同一动作，不另占一整行工具栏。
显式动作重新核对所属窗口、标签与路径，交付原文件，不默认把 Bailey 自己递归打开。
无处理程序、目标消失、权限不足分别报告真实结果。
Finder「打开方式」若需要文档声明，在 `Bailey/Resources/Info.plist` 声明具体类型为 Viewer，
核对发布版／Dev 处理程序排名；不改用户默认关联。
同步 `docs/features/file-viewer.md`、实际变化的 `docs/features/windows.md` 与 README、
本地化和依赖／许可证，不提前声明未验收的格式。

<a id="p1-t3"></a>
### P1-T3：在原标签阅读全文 PDF

复用 P1 的文件身份和预览生命周期，新增 PDF 内容分支及一个小的 PDFKit 表面。
在 P1-T2 验收闭合后开始；不另建路由、快照或文件观察器。内容识别按真实 PDF 解码结果，不只看后缀。
`PDFDocument` 消费 backend 已验证的 Data；主 actor 下每个已用分栏至多复用一个 `PDFView`，而不是每个文件常驻一个。
IO／可分离准备明确离开主线程，未证明可跨 actor 的对象不加 unchecked Sendable 来迁就编译。
独立测 `PDFDocument` 初始化和第一次真实绘制；即使读盘在后台，也不能把框架同步排版或绘制当作可取消。

提供连续滚动、上一页／下一页、缩放与适合宽度，保留同版本的页位置和比例。
接入 `WorkspaceWindowModel.showFind`／`canFind`，以 PDF 原生异步查找与共享浮层查真实文字；
macOS 没有 iOS 的 `UIFindInteraction`，不能只给视图加快捷键。
查找通知与文档版本和查询相绑定；连续改词、同文档重复查询、清空、切窗、外部替换和关闭不得发布旧命中。
切项目／标签／窗口后，查找、复制、缩放只作用于当前活动 PDF。
扫描页无文字时正常显示图片；Bailey 的查找只查原有文字，不另外运行 OCR。系统 PDFKit 自己的页面分析由框架调度。
遵守 `allowsCopying` 等文档权限；菜单、快捷键、右键和辅助功能路径都不能绕过；
查找只定位，不另外暴露受限原文。锁定文件显示限制和外开，不做密码恢复。
已有标注和表单可以显示，但不提供编辑、删除、填写或写回；用公开控件契约约束可编辑 widget，
不遍历私有子视图。验证点击／Tab／上下文菜单不会改表单或进入标注写入。

页内链接由 PDFKit 导航；[PDFViewDelegate](https://developer.apple.com/documentation/pdfkit/pdfviewdelegate)
的 URL／remote GoTo 回调只负责其公开覆盖的动作，不是所有 PDF 行为的总拦截器。
仅明确点击的 HTTP(S) 可按现有网页打开偏好交付。文件 Launch、远程跳转、附件、表单提交、打印及主动脚本不由预览触发；
对 PDFKit 自动处理且不能通过公开 API 约束的动作，不以“已接管 delegate”当作证明，
先使用不带该交互的只读表面或明确外开，相关边界未核销不得启用。
解码失败、零页／损坏、锁定和拒绝读取不能冒充空白成功。
同步 PDF 的文件查看、查找及系统打开文档，不提高 macOS 最低版本，不复活未知旧渲染器。

## 阶段验收

基于 [R01–R11](../../../docs/testing.md#文件预览共用验收) 核销以下适用条件。
宿主负责真实字节、后端身份、路由／生命周期、损坏／容量与最小原生组件；
完整 App UI 只覆盖不能由宿主证明的系统菜单、原生焦点、跨窗、Finder 投递和重启，
不为每个坏包重复启动整套 App。

- 文件：真实 PPTX／XLSX 显示实际图文／单元格；Word 与不内嵌的旧格式验证外开交付真实原件，不渲染；
  PDF 包含文字／扫描／混合、多页、
  中英文与缺字体、旋转／横竖混页、标注／表单、密码锁定与禁止复制、损坏／截断。
  PDF 单独验证页内／外链、本地与网络主动动作不自动执行；快速改词、跨页命中、越页末回环、
  大 PDF 切换响应及换版本后页码越界。用预期内容与实际页面／单元格核对，不以容器存在、页数、PDF 魔数或调用次数证明阅读成功。
- 身份：Files 单击／双击、⌘P、⌘O、Finder 服务／打开方式、Markdown／HTML 文件链接、
  同路径重复打开与会话恢复；SSH 项目中的本机文件不被误读到远端。
- 时序：后台恢复零渲染、两可见分栏、非 key window、重挂载／跨窗、先关原窗、真关标签；
  加载中关闭／改名／目录移动／换格式，外部原位写／原子替换／同大小同时间改写，
  旧查询或旧版本晚到不覆盖新目标。已接受脏文本不能被外部二进制覆盖。
- 失败：不可读、被删除／重建、只读卷、文件在读取时变化、授权内／越界符号链接、
  同名本机／SSH、断线／重连、无默认处理程序或默认指向 Bailey；
  外开只交付复制夹具的真实原文件，不修改系统默认关联。
- 容量：输入预算前／等于／超限、压缩包大小与实际展开量、巨页／多页／大表、
  快速连续开关后解析对象、快照、观察器和原生表面释放。
  当前签名 Dev、macOS 27、亮暗、窄／宽窗格、1×／2× 和键鼠／触控板的
  适用尺寸、缩放、布局和命中条件均需核对；无障碍抽查界面控件名称、焦点和文档可访问内容，
  不可测设备逐项记原因、影响、替代证据和补验。
- 共用回归：CSV、HTML、图片、媒体、文本保存和真实脏稿保护；
  新内容不能启用隐藏文本的保存／编码／替换，菜单不借用另一个窗口。
  每份只读源文件验收前后 SHA-256 一致，无旁车或用户目录残留。

新增 `BaileyTests/Files/OfficeDocumentPreviewTests.swift`、
`PDFDocumentPreviewTests.swift` 与 `BaileyUITests/Editor/OfficeDocumentPreviewUITests.swift`、
`PDFDocumentPreviewUITests.swift`，按真实发现和断言归属补进现有测试 target。
先用原生测试枚举确认选中方法数，再顺序执行对应
`make test ONLY_TESTING=BaileyTests/OfficeDocumentPreviewTests`、
`make test ONLY_TESTING=BaileyTests/PDFDocumentPreviewTests` 与必要的 `make test:ui ONLY_TESTING=...`，
以及按仓库要求的构建、验签和受影响回归；不并行争用同一 Dev／图形会话。
Office 候选不合格只阻塞对应格式与后续依赖，不把 PDF 假报完成；
关键渲染、原件不写和授权边界未证明时阶段不能 Go。

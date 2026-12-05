# 当前 Mac 的预览探针

环境：macOS 27.3 (26C5035r)，Apple Silicon，Xcode-beta 的 Swift 6.4.2；
探针以 arm64/macOS 15.6 目标编译，后续 PDF 探针启用 Swift 6 完整并发与 warnings-as-errors。
按最新范围，目前只在 macOS 27 上运行验收；最低部署目标仍为 15.6，不据此承诺其运行行为。
15.6 真机运行不再是本轮门禁。
样本为无隐私的临时生成文档或公开参考夹具；需前台的对照只在桌面空闲时做。

## 已观察到的结果

- Quick Look：三张图文 PPTX 可滚到末张，末张图片、形状、中文和结束标记均实际截图核对。
  三表 XLSX 可点到第三表，第三表 E16 的结束标记在画面中正确显示。
- Quick Look 的 DOCX 可以读到第三段、图片和普通表格文字，但省掉表格内的原生 Office Math。
  因而不能把它作为本轮 Word 的完整渲染方案。
- docx-preview 0.4.1 + JSZip 3.x 在本地非持久 WKWebView 中（禁 altChunk，CSP 禁网络和文件资源）
  形成三页、三图、三表和三个 MathML。公开 WK 快照已核对第一张图和表格内的 σ = F/A。
  200 行未插入分页标记的中文表格、末行和公式也能到达；不等于 Word 分页一致。
  尚未核销完整 App 焦点、滚动和异常／容量组合，不宣称已集成。
- Quick Look 在独立进程读取正常／损坏 PPTX，定时主线程心跳和显式 close 返回。
  回环 HTTP 服务在打开外链 DOCX／PPTX 前后各有一次成功控制请求，两次预览期间请求数均为零。
  临时的外置品红 PNG 引用在 DOCX 和 PPTX 中均未绘制，正文仍显示；证据只证明没有绘制，
  不证明没有读取。文件 atime 普通读取的正对照没有可靠更新，不能用它证明没有越界读取。
  不把回环网络的零请求夸大为对框架所有外部动作、所有版本或解包内存上界的保证。
- PDFKit：从 Data 后台独占构造 PDFDocument，再以 sending 交给主 actor；未使用 unchecked Sendable。
  小型三页样本解码约 31 ms，随后设入原生表面约 4 ms；末页已绘制，原生查找得到三处匹配。
  无复制权限的样本、锁定样本与损坏样本分别识别；尚未用完整 App 验证复制和动作边界。
  无表单修改权限时，给 widget 设置 isReadOnly 会被 PDFKit 拒绝；接入时不能无条件写这个属性。

## 加载期间的生命周期（27.3）

独立 accessory 进程只打开非 key 窗口，不激活应用或使用全局输入。
正常 PPTX 在设入后 0／10／50／200 ms 关闭；同样四个延时再做
正常 → 损坏 PPTX → XLSX → 正常切换；另在 10／100 ms 跨窗挂载并关闭原窗。
十种情形重复五轮，全部公开赋值和 close 调用返回，外部期限 60 秒，进程实际 17.77 秒、退出 0。
主线程 20 ms 心跳最大间隔 98 ms；本进程峰值 footprint 77,415,408 字节、RSS 136,347,648 字节，
不包含系统 Quick Look 服务，也不是完整 App 的性能结果。
五十个 QLPreviewView 中 49 个在末次关闭后一秒已释放，一份仍被保留。
再各做一轮五十次、末次关闭后等五秒的对照：直接 close 和先清 previewItem 再 close 均只保留索引 0，
没有随五十次开关累计，且保留对象不是窗口当前 responder；尚不能归因于产品泄漏，不添加无效清空绕行。
快速取消期间框架出现非致命 NSMapGet NULL 诊断，原日志保留，不宣称零残留或零警告。
这些测试证明当前系统没有在这些加载／关闭情形中阻塞，不证明快速切换的末帧画面正确。

后一轮使用五个独立、始终非 key 的窗口实例，逐张检查了公开窗口截图。五例进程均退出 0，
截图均成功，约 7.47–7.51 秒结束（含探针为截图保留的七秒），不是首屏耗时：

- 初次赋值后 10 ms／2 s 分别切到同名、不同 URL／字节的 PPTX，新首张的图像、形状文字
  UPDATED-FINAL-ONLY 与新标记 REPLACED-LAST-IDENTITY 可见，无原版本标记。
- 初次赋值后 10 ms 从 PPTX 切到 XLSX，第一表单元格、尾标 LAST-CELL-FIRST 和三表标签可见。
- 从原窗将同一 QLPreviewView 挂载到另一窗并关闭原窗，原 PPTX 的图像和 SLIDE-1-END 仍可见。
- 关闭原 QLPreviewView 后用新视图打开同名新版本，新 PPTX 首张的两个标记实际可见。

结果归档为 visual-switch-results.json 和 visual-switch-*.{log,png}。
此处切换两个 URL 模拟两个独立私有快照，未测试同一路径原子替换或 Bailey 文件观察链，
也不等同于完整 App 的焦点、选区和滚动位置恢复。存在系统日志诊断，不宣称无警告。

## 单表、中等规模与首屏实际画面

在同一系统生成无隐私样本，重开确认文件结构、工作表／幻灯片数和最后标记，再用独立、非 key 的 Quick Look 窗口。
三份正常样本和一份坏 XML 样本均退出 0，源文件 SHA-256 不变。以下是从启动进程到截图返回的实测上界，
不是框架精确渲染耗时、分位数或所有文档的保证。

| 样本 | 实际首帧 | 截图返回上界 |
| --- | --- | --- |
| 单表 XLSX，A1／H15 | 两处起止标记均可见，中间空格仍为空 | 1.470 s |
| 30 张图文 PPTX，1024×768 内嵌图片 | 首张中文、嵌图、形状及页尾标记可见 | 1.337 s |
| XLSX 三表，每表 500×40，合计 60,000 格 | 首屏真实内容和三个工作表标签可见 | 2.037 s |

较大 PPTX／XLSX 的宿主 RSS 采样最大 169,584／82,672 KiB，未计系统 Quick Look 服务，
也不是进程整个生命周期的峰值。30 张幻灯片和 60,000 格超出小夹具规模，但不是上线的容量上限，
未以首屏结果替代末张、末表大范围滚动和各预算极值。
`t1-capacity/manifest.json` 与 `render-results.json` 保存样本、捕获及退出证据。

## 真机 PowerPoint 对照与原生输入

正式 Microsoft PowerPoint 打开独立副本 Bailey-T1-PowerPoint-Reference.pptx，
首末张均有中文、彩色内嵌图、形状与结束标记。进入第三张后画面和系统无障碍状态同时显示
第 3 张、SHAPE-3、SLIDE-3-END；未选中时的首轮点击不计为成功。关闭的仅为该副本窗口，SHA-256 不变。
Excel／Numbers 未安装；对照准备时使用 openpyxl 读回单元格地址和预期值，不写成正式 Excel 通过。

独立 Quick Look 实际获得键盘焦点，真实指针事件使图文 PPTX 从首张滚到第 30 张，
AX 与视觉均有 CAPACITY-SLIDE-30-END。XLSX 实际点击第三表并横纵滚动，画面在
第 500 行、第 40 列 AN500 显示 CAPACITY-XLSX-03-END。未用调用次数、滚动条值或页数替代内容。
PPTX 正文的鼠标拖选及 ⌘= 后截图逐字节一致；XLSX 拖选、双击、⌘= 后
只见窗口最下缘一像素变化，没有正文选区或缩放变化。当前只承诺浏览，不把预览宣传为可复制／缩放的编辑器。
未覆盖正在使用的系统剪贴板，不以键盘事件送达推断复制成功。真实触控板捏合未验收。
截图、AX 树、键鼠及前后台收尾证据保存在 t1-foreground/；样本哈希验证仍一致。

首轮临时前台探针关闭后发生 SIGABRT。两份 macOS 崩溃栈均显示：
windowWillClose 中同步 terminate 重入同一通知，再次 close 触发 Quick Look 断言。
这是探针自己的重入路径，不能归因于 Bailey 产品。改为先断开窗口通知、关闭一次预览，
让本次窗口关闭完成后再退出。重新对加载真实内容的 PPTX 和 XLSX 各做一次明确窗口关闭，
捕获与 close 动作均成功；两者 close 恰一次、完整进程退出 0、原件哈希不变。
见 t1-foreground/close-fixed-results.json。

## 文件级加密与表级编辑保护不等价

Apache POI 固定提交的 protected_passtika.xlsx 是 OLE 中带 EncryptionInfo 和 EncryptedPackage 的真正加密文档，
Quick Look 画出密码输入框而不是工作簿正文。未输入任何密码、未修改原件，窗口始终非 key 并退出 0。
首版只读预览不启用这种输入面；不能把加密文档按普通 XLSX 交给 Quick Look 再称其已打开。

同提交的 sheetProtection_allLocked.xlsx 是普通 ZIP，首张有编辑保护、三张表没有值。
第一次抓图因窗口捕获回执变化失败，第二次重新取得窗口后确认是无密码提示的空表与三个标签。
再对已通过的单表副本加工作表编辑保护，确认 A1／H15 的两条标记仍显示，原件哈希不变，进程非 key、退出 0。
因此表级只读限制不是文件加密，不能误拦可读取内容。来源和结果存于 t1-capacity/locked-*.json。

## DOCX 主动内容边界（隔离候选）

Swift 6、完整并发和 warnings-as-errors 编译的 async WKNavigationDelegate 实际取消 HTTP 链接和 location 两次导航；
CSP 阻止 fetch 与图片请求，原三页正文仍在 about:blank 中，窗口始终非 key。
回环服务器前后控制请求均成功，只有这两次控制到达，没有文档请求。
`docx-safety-network-2.json` 与 `docx-safety-probe-2.log` 保存结果。
首轮探针因 evaluateJavaScript 直接返回 Promise 报 unsupported type，未执行完整步骤，不能算通过。

此前提前开始的产品 WK delegate 存在 nearly-matches 警告，不能把它当成已生效的导航拦截；
这里只验证正确公开签名可用，产品修复留待 T1 门禁之后。
JSZip 发行包还含 pako、lie、readable-stream、setimmediate 等代码，后续接入需补齐实际 bundle 的许可审查。

## 旧格式基线

临时参考文件来自 Apache POI 固定提交 2915fbea02307270f9137d678ffaa79343f97f18，
原 LICENSE／NOTICE 和三个文件哈希保存在 legacy-reference；不使用用户文档，不加入产品资源。
SampleDoc.doc、SampleShow.ppt、Simple.xls 是真实 OLE 文档，元数据分别标识 Microsoft Word、PowerPoint、Excel。
三者在独立 Quick Look 窗口打开、截图并关闭均退出 0，始终非 key：
DOC 正文可读，但显式两页被压成一页，分页字符变成方框；
PPT 首张有真实标题、副标题和绿色斜体文字；XLS 显示 replaceMe 单元格及三个表标签。
这只作为尽力显示的边界，不代表完整旧格式支持；暂不采用它们作为完整内嵌阅读方案。

## 普通 Word 绘图复核：docx-preview 不合格

对 Apache POI 同一固定提交中的 drawing.docx、shapes-with-text.docx 做离线 WK 复核，
文件来源、SHA-256 与正文预期保存在 legacy-reference/modern-drawing-selected.json。
两个独立探针均退出 0，窗口始终非 key，使用公开 takeSnapshot 实际核对；
首轮探针异步 API 名写错，编译失败后按 SDK 修正，失败本身不计为运行通过。

drawing.docx 能产生长正文、15 图和 12 表；但 shapes-with-text.docx 整个 DOM 仅剩 Floating text box。
原文件包含方框、椭圆及组合形状中的另外四段文字，实际 WK 快照全部缺失，
原生 Quick Look 同文件至少能显示椭圆、三角、箭头和星形，虽然其方框文字和布局也不完整。
因此这不是文件没有普通图形，不能以最初三页自制样本通过就认为 Word 全面合格。

docx-preview 0.4.1 的 npm gitHead 为 c533f383069008d4a1e05c6171ef8777fd078385；
临时固定源码的 parseGraphic 只接受 pic，parseVmlElement 不支持 group，
AlternateContent 选择 VML fallback；不为补这个样本自行发展 Word 图形排版引擎。
按计划“漏普通图形即不合格”，本候选不能承担本轮完整 Word 内嵌查看。
首版 Word 只由用户显式交给系统默认应用，不内嵌、不安装完整引擎。
T2 再清除提前试写的 DOCX 渲染，并验证外开收到实际原件；不把 Office 渲染能力归到 Bailey。

只补查两个具备真实公式、图形模型的候选。LibreOffice 固定提交 371c564844d3e98e8ed65bde0d39424129362074
包含 [OMML 导入](https://github.com/LibreOffice/core/blob/371c564844d3e98e8ed65bde0d39424129362074/starmath/source/ooxmlimport.cxx)
和 [Word 形状导入](https://github.com/LibreOffice/core/blob/371c564844d3e98e8ed65bde0d39424129362074/sw/source/writerfilter/dmapper/GraphicImport.cxx)，
但 [LibreOfficeKit 的公开初始化契约](https://github.com/LibreOffice/core/blob/371c564844d3e98e8ed65bde0d39424129362074/include/LibreOfficeKit/LibreOfficeKitInit.h)
在 macOS 仍依赖完整 Office 运行库与资源。ONLYOFFICE 固定 SDK 提交 9d2138866d929be32f1d107e8b5bfae36156e097
有[形状文本模型](https://github.com/ONLYOFFICE/sdkjs/blob/9d2138866d929be32f1d107e8b5bfae36156e097/common/Drawings/Format/Shape.js#L1238-L1241)。
[官方 SDK](https://github.com/ONLYOFFICE/sdkjs/tree/9d2138866d929be32f1d107e8b5bfae36156e097) 是 Office 产品的一部分，
格式转换另由 core 负责；固定 core ed63e94de814ff1d4ea28cddfaba6939bc9df9ed 的
[Word OMML 转换源码](https://github.com/ONLYOFFICE/core/blob/ed63e94de814ff1d4ea28cddfaba6939bc9df9ed/OOXML/DocxFormat/Math/oMath.cpp#L61-L138)
有 oMath 和分数等节点处理，两者均采用 AGPL。
不安装、不接入完整引擎，也不因源码存在这些模块就宣称同样本保真已通过。

## 损坏 XML 的 PPTX

另外生成有效 ZIP／CRC、但 presentation.xml 或第二张 slide XML 错误的两份 PPTX，
区别于此前的截断 ZIP。两个非 key 独立窗口的 1 秒心跳及八秒 close 均返回，进程退出 0。
主 XML 损坏时实际画面为文件图标；第二张 XML 损坏时两秒、五秒均仍在转圈，
不把占位图／容器存在当作正文成功，也不从计时器返回推断已经正确分类加载失败。
截图、捕获状态与日志为 malformed-*-xml.pptx.*，外部有界进程结果为 malformed-xml-results.json。
只读解包复核确认各仅一个坏 XML 部件，两个包 CRC 均正常；普通原版、同名更新版及 XLSX 所有 XML 均可解析。
Apple [QLPreviewView 文档](https://developer.apple.com/documentation/quicklookui/qlpreviewview) 和本机公开 SDK
均未提供内嵌预览成功／失败的回调；previewItem 赋值只是异步启动，
[displayState](https://developer.apple.com/documentation/quicklookui/qlpreviewview/displaystate) 是不透明的显示状态，
不是可当作加载完成或错误分类的信号。不能以轮询 displayState 或框架私有视图区分内容和占位图。

## 历史检查点：顺序与门禁

此前在 T1 未闭合时提前实现了 T2、做了 PDF 探针，顺序不符合最新要求。
当时保留全部改动和原始证据、不回滚或假报完成，T2、T3 分别阻塞于前置任务。
后续按实际门禁闭合，见 [T2 验收](evidence-p1-t2.md)、[T3 验收](evidence-p1-t3.md) 和 [P1 阶段审查](audit-p1.md)。
macOS 15.6 不再作为运行验收门禁；README 与测试规范已独立更新为仅测试 macOS 27。

## 初始探针范围及交接

临时探针与日志在 /tmp/bailey-office-probe.wCGfRWaC，截图分别为 pptx-scrolled.png、
xlsx-tab-third.png、docxjs-snapshot.png；受控网络结果为 controlled-network.json。
完整图形会话与其它 Word 工作冲突时停止抢焦点，采用组件快照，不把组件结果冒称 App E2E。
经最新授权，已实际使用正式 PowerPoint 和独立 Quick Look 前台窗口，不以用户普通使用 Mac 阻塞。
最终不以新的 DOCX 内嵌候选为门禁；首版明确外开。
PPTX／XLSX 选用公开 Quick Look 作为只读版式浏览的条件是仅接受经过有界核验的自包含包，
不要让组件的占位图、转圈或锁定输入面作为 Bailey 的错误处理。
对十份现有夹具核对：正常包 XML 和 CRC 通过；坏主文件和坏第二页各有明确不同损坏部件；
加密电子表格不是 ZIP；外置图片样本在三张的关系文件中明确有 External image 记录。
输入证据保存在 t1-foreground/package-inventory.json；不作为任意 OOXML 语义或 Quick Look 沙盒安全的承诺。
产品的不改原件、键盘交接、验证预算和权限拒绝由 [T2](evidence-p1-t2.md) 核验。
Bailey 文件观察链和 PDF 复制／表单／主动动作不属于这些隔离探针，产品验收见 [T3](evidence-p1-t3.md)。

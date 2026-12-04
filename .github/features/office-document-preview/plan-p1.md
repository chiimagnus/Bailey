# P1：在文件标签里读 Office 文档

交付本机 Office 只读预览。渲染优先复用系统或开源实现；文件身份、打开位置、重载和关闭仍由 Bailey 管理。

## 方案与依据

Files、搜索和系统打开经 `Project.openFile` 创建 `FileTab`；会话恢复经 `restoreTabs`／`makeContent`
直接重建标签，最终共享同一个 `FileTab` 加载入口，不经过 `openFile`。
真正缺的是 `FileTab.readContent` 的 Office 分流：媒体已在文本解码前处理，
Office 目前没有独立内容类型，最终落入栅格／文本识别和通用失败提示。
把 Office 加在同一个内容分流，而不是为 Files 或 Finder 单独加特例。
`FilePreviewKind` 是可切换的**文本**预览，不承载没有源码面的 Office。
沿用 24266b9a 的浏览标签语义和 38cc3cc0 的外部刷新链，不复制 Dock 或文件观察器。

[Apple Quick Look UI](https://developer.apple.com/documentation/quicklookui) 将 Office 列为可预览类型；
[QLPreviewView](https://developer.apple.com/documentation/quicklookui/qlpreviewview) 是可内嵌的 AppKit 视图，
当前 SDK 声明 macOS 10.6 起可用，装载异步。
头文件还提供 `refreshPreviewItem()`、不透明的 `displayState` 和显式 `close()`。
这些是 API 契约，不是对文档完整性、错误回调或多工作表切换的保证。
如果选用 Quick Look，外层保留 SwiftUI，只有系统预览在一个桥接边界内使用 AppKit。

### 不把解析器当成渲染器

| 候选 | 可复用什么 | 怎么选 |
| --- | --- | --- |
| [Quick Look UI](https://developer.apple.com/documentation/quicklookui) | 系统内嵌版式与交互 | 无额外依赖的基线；按格式和系统实测，不预设胜出。 |
| [DocReader](https://github.com/germanhl36/DocReader) | SwiftPM，MIT；声明六种格式，公开页数、页尺寸和按页生成 PDF 数据的 API | 首选开源实测候选。先核对固定版本及 ZIPFoundation／OLEKit 的传递依赖，确认真实版式与异常文件行为。若胜出，PDF 只作为 Office 标签内部呈现方式，不新增通用 PDF 支持。 |
| [SwiftDocX](https://github.com/Techopolis/SwiftDocX)、[Mammoth](https://github.com/mwilliamson/mammoth.js) | Word 段落、样式、表格等语义读取 | 可参考结构解析；不是分页版式候选，不为它们增加 JavaScript 运行时。 |
| [DeckCraft](https://github.com/storytold/deckcraft)、[LibreOffice](https://help.libreoffice.org/latest/en-US/text/shared/guide/start_parameters.html) | PPTX 导入与幻灯片渲染参考；跨格式本地转换对照 | 用于比对疑难样本和上游实现，不默认打包 Rust 引擎或要求用户安装 LibreOffice。 |

如需引入 Swift Package，先在临时项目确认 macOS 15.6 目标、Apple Silicon、Swift 6、许可证和传递依赖，
并比较签名 Release 产物大小、打开耗时、峰值内存及关标签后的释放。
普通文件与异常文件都必须有相同的本地范围和只读保证；不把库能生成 PDF 当成可以安全接入。

## 任务

<a id="p1-t1"></a>
### P1-T1：用同一组文档比较系统和开源预览

在临时目录分别做最小 SwiftUI／`QLPreviewView` 与 DocReader 探针，不改 Bailey 生产代码。
用真实 Office／iWork 生成、无隐私的三种现代格式：Word 至少三页，PPT 至少三张，
Excel 至少一份单表、一份多表。每段末尾放不同标记；对照 Finder Quick Look 和参考应用。
记录 15.6 与当前 macOS 上的滚动、选择、页／幻灯片末尾、最后一表、失败表现、
外部原位写和同名原子替换、窗口间移动与关闭，至少当前 Mac 无 Office 依赖地走完。真机需要 Apple Silicon、隔离签名 Dev 和图形会话；
15.6 若暂无设备，记录具体缺项及影响，不用 SDK 声明代替实测。
一并抽查三种实际老格式与无效文件；不是把新文件改后缀。
使用无害夹具检查自动外部引用：回环 HTTP 请求计数、允许目录外的本地标记、
无网络接入时照样预览自带资源。区分自动加载和用户显式外开；生产方案不得新增访问权限。
确认平台失败界面能否和 Bailey 外开入口共存，不从私有视图树推断成功。
重点比较 Word 跨页表格和内嵌图、PPT 字体替代与图片／形状位置、Excel 末尾数据；
按同一文件比较末页／末张、首屏与滚动、错误、资源范围和应用体积。
优先选择能覆盖三种现代格式的单一路线；确需按格式分流时，只为有实证缺口的格式替换渲染，
不静默叠加失败重试链。某格式只有图标或缩略图、正文不完整、或越出访问范围，就不算通过。
若两条路线都不能完成最低要求，记录缺口并停在选型，不默认引入完整 Office 引擎、云转换或窗口自动化。

<a id="p1-t2"></a>
### P1-T2：让 Office 进入现有只读文件链

在 `Bailey/Editor/FileViewerView.swift` 的 `FileTab.Content` / `readContent` 增加只读内容分支，
由 `FileViewerView` 展示 P1-T1 已验证的预览。检查 `Project.openFile`、
`sourceLanguageForPresentation`、`writeCurrentContent`、文件右键／File 菜单。
`Bailey/Resources/Info.plist` 目前没有 Office 文档声明；显式 Finder 服务、应用内 ⌘O 与
Finder「打开方式」分开验收。如需声明 Office 类型，设为 Viewer，核对发布版与 Dev 的处理程序排名，
不能改变现有系统默认应用。恢复不加入新持久化格式。
识别六种明确后缀（大小写不敏感）；后缀只选择候选，不代表内容有效。
本机复用已获授权的有界字节验证类型：普通 ZIP 或 OLE 容器不能单凭魔数判成 Office，
同时验证合法纯文本的既有回退；失败不进入未受限的二次读取。
不进入 `TextFileEncoding`、保存、编码转换、编辑命令或预览切换；
SSH 在任何本机 URL 构造前退出，不把远端文件复制到 Mac，也不误拦普通文本的现有路径。
只把经过本机后端验证的普通文件交给预览实现；复用 `LocalWorkspaceBackend.revalidatePreviewFile` 的
路径／描述符校验。该方法要求目录范围，并在读取后关闭描述符；直接把验证过的 URL
交给另一个按路径读取的组件，不等于复用了同一次文件校验。
文件已有 `openingReadDirectory` 时保留约束；若选定的预览实现按 URL 重开无法保持必要约束，
不得把原路径交给它。若必须使用私有临时副本，须从同一验证过的描述符有界复制，
明确限制及代次清理；否则对该入口不可预览，不静默扩大读取范围。
不重写媒体路由，也不把完整 XLSX 数据解析提前到 P1。

`watchLocalContent` → `requestContentRefresh` → `reloadFromDiskIfClean` 沿用原路径校验和请求代次。
同时补齐 `matches`、`updatePath`、`invalidateDeletedFile` 与 `retireContent`：现在跨类型重分流与
删除后的表面撤销有媒体专属分支，新增 Office 时收敛共同生命周期，不平行复制一套文件状态机。
外部更新检查可以发生在重挂载时，但同版本不能重新解析、重建表面或丢掉查看位置。
目标失效时禁用外开和 P2 数据动作；旧像素若暂留，必须明确标记不是当前文件。
不因 SwiftUI 重绘、重新挂载或焦点变化重载相同文档；同名替换应显示新版本，迟到结果不得覆盖新目标。
选 Quick Look 时，验证系统缓存和跨窗重挂载；跨窗留用时关闭自动随宿主窗口销毁，
实际关闭或换格式时由同一拥有者调用 `close()`。
选开源渲染时，在主线程外准备，按页呈现和限制缓存；只采用已验证的取消、版本校验与释放路径。
对已确认无法预览的可读本机文件，由同一标签提供「用默认应用打开」；
加载期间和渲染组件自行显示失败时也不能丢掉该入口。
按显式动作重新核对文件目标并交给 `NSWorkspace`，没有处理程序、权限不足或文件消失时报实际结果，
不改变 Finder 关联；不能将 Bailey 自己作为兜底递归打开。
同步 `docs/features/file-viewer.md`、必要的 README 支持清单及现有本地化表；若引包，固定版本并同步依赖与许可。
完成标准是本节下的真实终态，不只是 `previewItem` 被赋值。

## 阶段验收

沿用 [R01–R11](../../../docs/testing.md#文件预览共用验收)。
在已有 `FileTabPersistenceTests`、`NativeMediaFileTests` 的夹具层验证路由与刷新契约；
新增实际 Office 分流测试，断言无需解码文本、不会保存、不会把 SSH 名称交给本机。
用 `FilePreviewWorkspaceUITests` 同类的隔离入口加 Office 专项 UI：
真实打开读到末页／末张／可见单元格、外开到实际接收的测试处理程序、
外部保存不用切标签就看到新标记、切换和关标签不串内容。分别核对恢复、临时／常驻标签、
Files 和 Finder／⌘O（按应用自身实际入口取证）；将不能可靠读取的系统 AX 内容用实际画面验收，
不得只断言容器存在。开源实现同样查用户看到的内容，而非只断言 PDF 数据非空。使用复制夹具或临时处理程序，不修改用户默认关联。
对照现有 CSV、HTML、图片、媒体与只读／脏文本路径，检查预览不会触发写回或改变菜单焦点。

覆盖普通／损坏／密码保护／假后缀、Unicode 路径、大小边界及符号链接（允许路径和越界目标），
把重点交叉用例合在真实路径里：

- 尚未显示的恢复标签不启动渲染；首次显示、移到另一分栏／窗口、关闭原窗口、关闭目标标签分别核对所有权。
- 加载时重命名目录或换后缀（Office ↔ 文本／媒体）、外部保存或同名替换，同时切标签／关窗；
  超限、被删或权限撤销后不继续显示成当前有效内容，文件恢复后新版本可以打开。
- 同一 SSH 项目同时有同路径的远端文件和经 Finder 打开的 Mac 文件；断线、重连和恢复均不串目标。
  预览路径、外开目标及默认处理程序（无处理程序／Bailey 自己／其它应用）分别核对。
- 文件体积上限前、等于上限、超限，以及小压缩包的大展开量，用隔离夹具检查拒绝行为和资源释放。
  库的内存增长若无法控制就不接入；核对源文件 SHA-256 前后一致及实际打开、切换与峰值占用。

执行时顺序跑 `make test ONLY_TESTING=BaileyTests/OfficeDocumentPreviewTests`、
`make test:ui ONLY_TESTING=BaileyUITests/OfficeDocumentPreviewUITests`（对应本阶段新增套件），
并按仓库要求跑构建和受影响回归；不与其它 Bailey 测试争用图形会话。
按实际签名和测试环境说明 15.6、当前系统、外开处理程序及权限覆盖。
无法验证系统渲染、范围或写入保护属于交付阻塞；未覆盖的旧格式／次要环境逐项记原因、影响、替代证据和补验方式。

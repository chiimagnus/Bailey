# P1｜阶段审查

审查对象：[P1 实施计划](plan-p1.md)。
实时任务状态以 `todo.toml` 为准。

## 交付后独立复核

**Go**。先独立逐任务/提交/真实入口核对，再参考原始任务 evidence，没有用既有 audit 形成判断。新发现 F-90 已经 Red→Green 并由 `decb3abf` 解决。Office/PDF/XLSX Host 48/48；9 个真机场景均取得通过结果，首轮前台中断的 1 项原样复验通过；正式 Debug/Release 构建及严格验签通过。逐提交映射、首轮失败、实际截图和未测边界见 [独立复核证据](evidence-post-delivery.md)。下列首轮结论和历史发现保留原记录。

## 结论

- **结果**：Go
- **依据**：P1 三任务已闭合，两个 finding 已解决。外开交付修正 `a8accf86` 实际通过 Red→Green、42 个宿主、两项真机复验和正式 Debug／Release 严格验签。测试范围仅 macOS 27；未安装或发布。

## 任务与改动

- **P1-T1**：[隔离选型](evidence-p1-t1.md)，同一真实夹具比较系统和开源。PPTX／XLSX 走公开 Quick Look；Word 的公式或普通图形缺失，按确认后的范围外开，不混入附加引擎。
- **P1-T2**：`f3fc814f`，[Office 验收](evidence-p1-t2.md)。`ReadOnlyDocument.decode` 先验证实际包结构、CRC、容量、内部关系和子部件；`FileTab` 复用接受、只读与外部版本生命周期；`OfficeDocumentPreview` 持有唯一私有快照。Word 显式外开实际原件，实验 JS 与资源已移除。
- **P1-T3**：`978e8923`，[PDF 验收](evidence-p1-t3.md)。`PDFPreviewPolicy` 在挂载前查实际字节；文件保管解码、查找及状态，现有 Dock 各分栏懒复用一个原生表面。已测页面、缩放、查找、复制限制、表单只读、动作限制及退役。

## 发现项

## 发现 F-90

- 任务：`P1-T2`
- 严重级别：`Medium`
- 状态：`Resolved`
- 位置：`Bailey/Editor/ReadOnlyDocument.swift:98`
- 摘要：`PPTX 未核对 ZIP 成员总数，中心目录提前结束仍被当作已验证包`
- 风险：`损坏的 Office 包被交给 Quick Look，违反坏包不得进入原生预览的契约；独立定点 Red 已到达实际失败断言`
- 预期修复：`删除 workbook 特例，让所有内嵌 Office ZIP 共用现有完整性校验`
- 验证：`make test ONLY_TESTING=BaileyTests/OfficeDocumentPreviewTests/testEarlyEndOfArchiveEnumerationCannotAcceptPartialPresentation；再跑 Office/PDF/XLSX 定向 Host 与相关原生 UI 验收`
- 解决证据：`独立新反例先在生产 decode 路径断言失败；删除 workbook 特例后 Office/PDF/XLSX Host 48/48 和真实 FileTab 定点 1/1 通过，损坏包未挂载 Quick Look、字节不变。原生 UI 首轮8/9，另1项被正式 Bailey/Helium前台窗口中断，原样定点重跑1/1通过。日志与逐提交映射见 evidence-post-delivery.md。`


## 发现 F-02

- 任务：`P1-T1`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`.github/features/office-document-preview/evidence-p1-t1.md`
- 摘要：`历史等待段落看起来像当前 P1 仍未开始`
- 风险：`读者会把历史顺序更正误读为当前任务阻塞，和 todo.toml 矛盾`
- 预期修复：`保留历史事实，将历史区段明确标注，并补最终证据链接`
- 验证：`核对 T1/T2/T3 完成状态及相对证据链接。`
- 解决证据：`实际三个本地证据链接均存在；保留旧阶段顺序记录，标为历史；phase-complete 实际通过。`


## 发现 F-01

- 任务：`P1-T2`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/FileViewerView.swift:1143`
- 摘要：`外开验证了来源，但实际交出未绑定验证结果的原路径`
- 风险：`受限本地别名变化后，预览接受并核对的目标和交给默认应用的文件可能不再是同一个目标`
- 预期修复：`从现有已打开描述符的可读文件检查获得物理 URL；核对当前窗口、标签和代次后只交付该 URL`
- 验证：`临时工作区断言外开 URL 是已验证的真实原件；失效/越界不调用打开；Word 真机保留原件哈希。`
- 解决证据：`修正 a8accf8632084f5503c194ff2c8c850d291668c9；Host 42/42、UI 2/2；正式 Debug/Release 严格验签，LaunchServices 解析到原默认 Word；回执和第一轮 Red 见验证段。`


## 验证与未覆盖

- R01/R08/R09：macOS 27.3 真机，Dev 真实 UI 5/5、LaunchServices 及两窗补验 2/2；真实 Dock 分栏、跨窗、键盘/点击、原生 AX 正文和按钮、状态交接与关闭后解绑。正式 Debug/Release 构建及严格验签已通过；未替换安装或发布。
- R02/R03/R04/R10：Files 真实打开、原生应用投递、Word 点按钮后实际打开测试原件；远程隔离、假后缀、截断／损坏、密码、复制权限、主动动作及图形内容按各格式隔离验证。PDF 的本地/网页链接和同一浏览器偏好真实生效。⌘P／恢复和项目链接复用统一文件入口，不为每种格式复制同一公共测试；F-01 针对原件交付。
- R05/R07/R11：正向末页／末表验证、包预算与异常部件、180 页查找、高频取消／切换、锁定替换、测试文件哈希、真实 2× 画面与物理占用对照。PDF 重复开关后旧文档无应用层绑定、一个分栏至多一视图，关窗后确认系统弱引用释放；不宣称系统缓存清零。
- R06：系统表单只读及文件字节不变；共用外部替换、脏稿、CSV 草稿、图片类型以及加载时关闭保持已验收行为。T2 扩大运行的独立媒体失败已在同机干净基线实证重现，既非 Office/PDF 回归，也不扩到无关媒体修复。正式 Release 既有 Selector 警告同理。
- 未做 15.6 的运行与兼容推断（用户明确仅验证 macOS 27，部署目标不改）；同机未安装 Excel 作为独立对照，已用三工作表及末格真实像素验证，不声称 Excel 版式逐像素等同。没有独立 1× 显示器、真实触控板捏合及完整 VoiceOver 人工走查；以原生默认构件、2× 真机像素、宽窄/暗色宿主、实际 AX 与键鼠补证，有相应设备/操作者可再补，不宣称已跑。Office/PDF 不提供远程查看，不为本地首版增加一个 SSH 端环境。
- 两版 README、文件查看、窗口、设置、浏览器、依赖与本地化已随改动同步；本地 plan、todo、audit、证据不混入产品提交。未把 Quick Look 无公开错误回调说成所有正常压缩包都能渲染。F-01 修正的回执另记以下。

F-01 的定向 Red 在旧逻辑返回原别名的断言上失败（`Test-Bailey-2026.12.05_01-00-45-+0800.xcresult`）。修正后原件路径采用打开并核验过的文件描述符；不再沿原别名再次寻址。通过宿主 42/42（`Test-Bailey-2026.12.05_01-03-44-+0800.xcresult`）：路径真实绑定原件，越过工作区和已不活动目标被拒，夹具字节未变；真机 Office／PDF 临近入口再过 2/2（`Test-Bailey-UI-2026.12.05_01-04-29-+0800.xcresult`）。通过原始 URL 与物理 URL 查询同一个实际默认接收方 `com.microsoft.Word`，与 [T2 之前已验证的 Word 实际打开](evidence-p1-t2.md#已观察的真实结果) 一致；这次未重复启动正式 Word。该修正不是外部应用打开后的文件锁定或路径事务。最终 Release 的逻辑文件合计 61,630,849 B，Debug 与 Release 均严格验签；Dev 声明 PDF Viewer 的 None 排名，正式构建为 Alternate，最低部署目标仍为 15.6。两条旧 Selector 编译提示仍来自未改的图片模块。


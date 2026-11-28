# P3｜阶段审查

审查对象：[P3 实施计划](plan-p3.md)。
实时任务状态以 `todo.toml` 为准。

## 结论

- **结果**：No-Go（17/17 实施任务完成；阶段最终条件补验尚未结束）
- **依据**：P3 五项单任务均完成，F01–F12 全部核销。实际关联 Host、32 MiB 富文档、真实系统拼音、28 项最终 GUI、36 组真实编码/行尾、18 项真实本机条件回归及 APFS 空间耗尽恢复均通过，正式 Debug/Release 严格验签通过。阶段仍须按实际证据核销剩余授权 SSH、长工作区压力及交叉条件，不以任务板完成冒充整体验收。

## 任务与改动

- **P3-T1 统一原生 HTML 语义、格式与原文映射**：f5b77038；MarkdownHTML.normalizeWhitespace/render、MarkdownPhysicalLineProjection、MarkdownOriginalCoordinates、MarkdownCodeSourceMapping、cmark add_line；共享静态语义与原始字节，移除大小写保留解析模式及旧规范缓存依赖。M01 Go。
- **P3-T2 完整静态结构、图片链接与富内容混排**：e0ecd0c9、60cb94d1；显式媒体退役回收、原生物理行映射保留字面 SVG。M02、M05/M06 资源与生命周期部分 Go。
- **P3-T3 GitHub 文档锚点、脚注及其余语义兼容**：a1e35c6a；隐藏／字面 HTML 脚注可达性按真实原生投影决定。此前已完成 GFM 规范、锚点、Mermaid、数学与引用上下文，详见 todo.toml。M03 单任务 Go。
- **P3-T4 源码 ⌘点击、文件路径识别与统一导航**：0919a4fa、c8574913、333aa01b、55bdab43；共享 FileTab 语义、原生 TextKit 字形与统一 Project 导航、真实授权读入、目标任务及首次编辑器挂载顺序；定向回归通过。完整交叉矩阵待阶段审查。
- **P3-T5 原生预览查找、命中定位与菜单焦点**：83109b10、69b9397d、6b06e13e、ac8023f2、9ea0dcfe、d81e6ccc、df293dc0、cb4ae0cf、d43a4ff4、ca7bdd83、2b0a096a；阅读面共享查找与压缩索引、独立原生焦点、失败文本与挂载解耦、嵌套节点实际原文归属及公式布局身份统一。实际在线候选切换、真实容量、关联 Host、系统拼音和最终 GUI 通过；单任务完成（d11eda90），阶段剩余组合单独核销。

## 发现项

## 发现 F-20

- 任务：`P3-T1`
- 严重级别：`Medium`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTMLView.swift:232–242（4d2b0f94）`
- 摘要：`有效的 HTML ins 包住段落时下划线消失，del 包住 ins 又丢失外层删除线。`
- 风险：`同一 HTML 静态格式在线内生效但跨段写法错误；浅深色真实像素各有 3 个 Red，装饰阳性和精确原文选择正常。`
- 预期修复：`在原 SwiftUI 块渲染内，只应用当前样式对应的原生 modifier，避免不相关 false 清空继承状态；保留解析、选择和其他块语义。`
- 验证：`宿主像素 Red：.build/markdown-audit-block-format-red.log。原封不动重跑两项 Host 测试，核对普通/段内对照、单层/双向嵌套、浅深色、选择、原生 mark/链接；再用关联 HTML 语义/布局矩阵和严格验签构建。`
- 解决证据：`8b25afcc；原用例/断言不变，Mac 原生 Host 浅深色下划线及删除线 6 Red→Green，2/2（含 mark/链接对照）；.build/markdown-audit-block-format-{red,green,formal}.log 记录像素及源码选择、正式 Debug 严格验签。最终关联 Host 192/192 与隔离 Bailey Dev GUI 4/4（混排、标题导航、折叠及并排查找，不将 GUI 冒称额外像素验收）均无跳过；.build/markdown-audit-deep-final-{host,ui}.log。未安装、未推送；不替代 P3 阶段证据。`


## 发现 F-19

- 任务：`P3-T5`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownPreview.swift:39–49,212–225,253–267,409–483 (6a8359a3)`
- 摘要：`查找关闭、空查询或暂不可用时，每次阅读器 body 仍过滤并复制已知失败资源字典；这些键的变更反复唤醒任务仅清空空结果。`
- 风险：`大文档的阅读、折叠、资源报告和实时修订会额外执行无消费者的请求构建及状态写入。实际查找原本已跳过，尚无延迟测量。`
- 预期修复：`只有已打开且非空查询的当前快照生成查找键；保留失败资源在关闭时的真实收集、作用域、空查询的可见控件、关闭前查询及结果异步身份。由非空进入空键时仅清该查找拥有的结果和等待揭示。`
- 验证：`原生宿主验证空→匹配→空、关闭时已知且滚出视口的资源回退、重开保留查询、两窗及真实资源恢复；Bailey Dev 实机验证读者查找随并排键入与撤销 2→3→2、源码焦点和原文件字节。`
- 解决证据：`4d2b0f94；.build/markdown-audit-inactive-find-v2-host.log 4/4（真实失败资源在关闭时挂载并移出视口、空词及重开、两窗、图片恢复、在线主题候选）；对应 host-edit.log 1/1（真实挂载并排编辑与撤销）；对应 ui.log 2/2（真实焦点、选区和并排 Find 2→3→Undo→2、原文件字节不变）；对应 formal.log 正式 Debug 及严格验签通过。仅证实移除不必要的请求构建和空键唤醒，未量化延迟。`


## 发现 F-18

- 任务：`P3-T1`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTML.swift:39; Bailey/Editor/MarkdownDocument.swift:568（4eba72e9）`
- 摘要：`空行跨块 HTML 下，opaque Markdown 包装额外存一次整块原文范围。`
- 风险：`导航、原生视图和语义复制全部忽略这个范围，脚注仅原样转发；平白做坐标转换并维持第二份无消费者的字段。`
- 预期修复：`删除包装层的范围负载与计算，保留不透明标记源映射、原生子块和真实字形／链接／资源范围。`
- 验证：`现有 Host 四项覆盖六类跨空行容器/中文精确范围、引用列表折叠、三种行尾脚注归属、展开链接字形；隔离 Dev GUI 验证嵌套折叠内真实 Markdown 标题和返回链接。对应选择器见 .build/markdown-audit-opaque-range-selectors.txt。`
- 解决证据：`6a8359a3；4/4 Host（六类跨空行容器及中文实际选区、引用／列表折叠、三种行尾脚注归属、真实挂载链接），.build/markdown-audit-opaque-range-host.log；1/1 实机 Bailey Dev GUI testCustomFragmentRevealsNestedDisclosureAndExactHeading，打开两个折叠祖先并定位标题、点击返回、原字节相同，.build/markdown-audit-opaque-range-ui.log（xcresult 02-44-53）；正式 Debug 及严格验签通过，.build/markdown-audit-opaque-range-formal.log。提交仅五生产文件，未推送或安装。`


## 发现 F-17

- 任务：`P3-T1`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTMLView.swift:73–282（3135bfe8）`
- 摘要：`HTML 原生视图先递归判定 isInline 再递归执行 nativeInline；标题投影失败后重复判定的真分支不可能到达。`
- 风险：`展示层把同一行内可投影性当成两次决策；嵌套文字和格式重复遍历，标题、单元格和定义又维护重复的展示分支。`
- 预期修复：`渲染直接消费一次 nativeInline 及既有块型回退；合并定义、表格标题和单元格完全相同的选择，保留各自布局、链接和指针，选择及分组仍只分类。`
- 验证：`git diff --check；通过仓库 Makefile 定向宿主验证真实字形、链接、合并单元格布局与选择，再以隔离 Bailey Dev 验证标题列表导航和表格、折叠、图片；不以静态证明代替实际测试。`
- 解决证据：`4eba72e9（HTMLView blob 08053ca7）；.build/markdown-audit-deep-joint-host.log 的原生字形、链接、合并单元格、HTML 选区均通过，联合 Host 189/190（另一 Find 用例单例 A/B 通过）；.build/markdown-audit-deep-joint-ui-13.log 的相邻行内、标题／列表导航、表格／折叠、授权图片四项真实 Bailey Dev UI 全通过；.build/markdown-audit-deep-joint-formal.log 的 Debug 构建及严格验签通过。git diff --check 通过，未安装或推送。`


## 发现 F-16

- 任务：`P3-T4`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownNavigation.swift、NativeCodeTextView.swift、SourceTextEditor.swift`
- 摘要：`文件名引号被误当作分隔符并可命中错误文件；无扩展名文档链接的行列后缀被误当作 URL scheme`
- 风险：`明确导航可能打开同名错误目标，或不定位 README、Makefile 等文件；极端单行扫描不能占住主线程`
- 预期修复：`统一字面 token 边界及已支持的无扩展名规则；复用物理行索引，后台解析不可变行文本，用当前文档版本校验结果`
- 验证：`对照实现前原生宿主双重 Red，实际文件和源码／阅读入口，六种换行、等长修改、取消与 32 MiB 长行；复验正式 Debug 和 Dev 签名`
- 解决证据：`7c9c347c；.build/markdown-audit-navigation-final-red.log 复现两类故障；.build/markdown-audit-integrated-host.log 165 项通过，另 1 条真实 README 夹具用例在 .build/markdown-audit-integrated-readmes-host.log 补跑通过（6 仓库原始 README），共 166/166。实际 32 MiB 富文档、34 帧 GIF、Dev 严格验签和退出状态通过；.build/markdown-audit-integrated-debug.log 正式 Debug 严格验签。32 MiB 密集引号隔离探针主线程冻结中位 13.17ms，后台解析约 182ms。北京时间 11 月 29 日 00:00，真实 Dev UI 6/6 通过，包括源码⌘点击与右键、精确定位、行内 HTML、真实 GitHub 徽章；见 .build/markdown-audit-integrated-ui.log 和 .build/markdown-audit-results-7c9c347c/。本项核销不等于完整 M/R 组合或物理触控板已通过。`


## 发现 F-15

- 任务：`P3-T4`
- 严重级别：`Low`
- 状态：`Resolved`
- 位置：`Bailey/Editor/PreviewResource.swift:resolvedFile（审计基线 e867845c）`
- 摘要：`生产导航切换到 resolvedNavigation 后，旧文件定位入口仅被三处测试调用`
- 风险：`资源与导航验收绕开真正生产入口，重复保留定位契约`
- 预期修复：`删除旧入口，让原有测试直接使用阅读器导航，保留原始路径、字节和 SSH 同代次断言`
- 验证：`隔离 Mac MarkdownResourceScopeTests 全组，明确启用真实 Windows Tailscale SSH`
- 解决证据：`18dfe85c；MarkdownResourceScopeTests 15/15，真实 Windows SSH 2/2、出口码 0 且 Dev 严格验签通过，见 .build/markdown-audit-routed-resource-host-retry.log。`


## 发现 F-14

- 任务：`P3-T4`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownNavigation.swift:documentURL; MarkdownHTML.reference`
- 摘要：`真实 README GUI 路径中已有 %20 与未编码 Unicode 并存时 Foundation 自动将 %20 重编码为 %2520`
- 风险：`已有空格编码与中文文件名/片段组合无法打开真实文件，或误打开同名百分号路径`
- 预期修复：`共享文档 URL 入口一次编码合法百分号转义及其余字符；HTML 与 Markdown 共用同一语义，保留后端范围校验`
- 验证：`.build/p3-expanded-badge-ui.log 实际 GUI 红；URL 编码组合和真实文件身份回归、原 README 徽章点击到重复标题`
- 解决证据：`969a7dba；真实错误文件身份红测，编码及 Markdown/HTML 导航宿主测试 6/6 通过；真实 GitHub 徽章 GUI 1/1 通过，打开正确文档与重复标题锚点，源文件字节不变。日志 .build/p3-expanded-url-encoding-green.log 与 .build/p3-expanded-badge-ui-final.log。`


## 发现 F-13

- 任务：`P3-T5`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/SVGArtwork.swift:178-266; Vendor/SwiftDraw/SwiftDraw/Sources/LayerTree/LayerTree.Builder.Layer.swift:266`
- 摘要：`真实 Shields.io 徽章中的 data:image/svg+xml 品牌矢量图标及 a 容器内容被共享 SVG 净化器删除`
- 风险：`GitHub README 的语言/社交徽章视觉信息缺失；独立 SVG 与 Markdown 同根因`
- 预期修复：`将链接容器转换为无动作分组；自包含嵌入 SVG 独立净化、共享展开预算并原生矢量绘制，不加载外链、不改写原文件`
- 验证：`.build/p3-expanded-readme-host-red.log：Swift 11.16%/Stars 20.43% 像素差异；实际徽章、独立矢量、重复引用/非法/跨 ID 预算及图文混排回归`
- 解决证据：`cd16d78d；6 项宿主全过，10 实际徽章参考像素、真实公网 Swift 图标、独立矢量/缩放、递归节点/深度/位图预算及六份 README 原字节；.build/p3-expanded-badge-security-host-retry.log。真实 UI 另暴露混合 URL 编码问题，单独跟踪。`


## 发现 F-12

- 任务：`P3-T2`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`BaileyTests/Remote/RemoteCommandsTests.swift:256; Bailey/Editor/PreviewResource.swift:134`
- 摘要：`macOS Shell 测试夹具无法执行真实远端 /proc 文件描述符权限校验`
- 风险：`全仓验收失败，仓库根资源共享测试未覆盖实际 Windows 后端`
- 预期修复：`在支持远端文件描述符语义的授权 Windows SSH 上验证原有根路径及计数不变量；本机实际仓库验证资源代次，不替换生产权限检查`
- 验证：`全仓余项红；实际 Windows SSH 仓库根查询计数、原字节、物理路径；本机 Git 根代次`
- 解决证据：`5b4a21e0；真实 Windows SSH 仓库根代次、共享查询、原始字节及物理路径通过；本机范围/代次与真实 SSH 资源范围 15/15、远程命令 33/33；.build/p3-t5-horizontal-related-final.log`


## 发现 F-11

- 任务：`P3-T5`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownPreview.swift:637,1181; MarkdownHTMLView.swift; MarkdownMermaid.swift`
- 摘要：`真实宽 GFM 表格查找命中未移动横向视口；阅读器只对外层纵轴定位，字形覆盖层未继承内部裁剪边界`
- 风险：`表格、代码和 HTML 等横向溢出结构的命中无法真正可见，选区可能越过实际裁剪`
- 预期修复：`共用实际 Text.Layout 字形归属与原生横向视口，按内外层裁剪绘制并只在主动查找导航时横向揭示`
- 验证：`testFindRevealsActualGlyphsInsideHorizontalReaderViewports；像素、源码不变、既有选择及链接回归；.build/p3-t5-horizontal-and-root-red.log`
- 解决证据：`2b0a096a；六种横向定位及完整匹配像素 Red→Green，手动滚动、窗口重排、匹配状态及原字节通过；.build/p3-t5-horizontal-and-root-red.log、p3-t5-horizontal-word-{red,green}.log、p3-t5-horizontal-manual-recheck.log`


## 发现 F-10

- 任务：`P3-T5`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownFormulaView.swift:59-91`
- 摘要：`公式布局仅观察布尔尺寸结果，源码变化单独清空状态，等值布局不会重新发布且存在更新顺序竞争`
- 风险：`实时编辑后公式回退、恢复及查找状态丢失，错误公式可能消失`
- 预期修复：`将公式源码和实际布局结果绑定为同一状态身份，删除独立清空路径`
- 验证：`同一挂载公式连续有效/无效源码切换，混排全文编辑恢复与查找`
- 解决证据：`df293dc0；同一挂载公式反复有效/无效切换、混合文档实际 Mermaid/公式恢复与查找，定向 3/3 Host；.build/p3-t5-formula-revision-{recheck,green}.log`


## 发现 F-09

- 任务：`P3-T5`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownDocument.swift:742; MarkdownSelectionText.swift:210; MarkdownPreview.swift:1571`
- 摘要：`Mermaid 与原文 HTML 回退不持有原文坐标，查找依赖顶层块特判，嵌套后可见文本失去命中`
- 风险：`引用、列表、Details 与脚注内失败内容无法搜索或正确定位`
- 预期修复：`原生节点保留实际原文范围，统一递归投影及实际字形渲染，删除顶层特判`
- 验证：`testFindUsesOriginalRangesForFallbacksInsideContainers；实际渲染与恢复；原文范围和阅读顺序回归`
- 解决证据：`d81e6ccc；嵌套 Mermaid/rawHTML 共 10 断言 Red 转 Green，3/3 Host；.build/p3-t5-nested-fallback-{red,green}.log`


## 发现 F-08

- 任务：`P3-T5`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownPreview.swift`、原生图片/公式/Mermaid
- 摘要：`当前 LazyVStack 挂载的回退偏好替换全文失败状态；滚出视口即丢失已知命中`
- 风险：`滚动改变计数与当前序号、重扫全文、环绕失效`
- 预期修复：`按实际资源报告保留稀疏失败文字，成功/重试和有效资源代次变化移除；不主动加载屏外资源`
- 验证：`testFindKeepsMountedFailureMatchesWhileNavigatingAcrossLongDocument；实际图片失败/恢复及实时编辑`
- 解决证据：`9ea0dcfe；500段落跨屏 Red 转 Green，3/3定向 Host；.build/p3-t5-scroll-fallback{,-green}.log`

## 发现 F-07

- 任务：`P3-T3`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownFootnotes.swift`
- 摘要：`脚注候选在原生 HTML 投影之前计数，隐藏和字面岛的引用会污染编号及可达图`
- 风险：`幽灵定义、错误回链和编号；不可达定义提前消耗全文链接展开预算`
- 预期修复：`原生投影保留带精确源范围的候选，按实际可交互正文发现可达定义，最终统一编号；仅解析一次可达定义，移除 protected token 计数入口`
- 验证：`隐藏 HTML/SVG Red 6处；实际链接/折叠/定义内隐藏候选3行尾；6000引用、全文引用预算、Host/GUI`
- 解决证据：`a1e35c6a；6 Red 转 Green、165/166 Host、条件 GIF 与新增归属矩阵2/2、6000引用0.389秒、GUI4/4、Debug严格验签；.build/p3-t3-{hidden-footnote-red,visible-footnotes-host,visible-footnotes-final,visible-footnotes-ui,reaudit-build}.log`


## 发现 F-06

- 任务：`P3-T2`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTML.swift`
- 摘要：`行内 SVG 从合成 HTML 片段取回占位文本而非源 XML，跨行容器会污染原文`
- 风险：`文字、像素、辅助功能标题和源码定位错误；后续内嵌字面内容重复解析`
- 预期修复：`复用 cmark 已有物理行映射，以完整标签范围恢复原始 XML；标准 HTML 和字面 SVG 各用实际语义`
- 验证：`27 组行内 SVG、9 组独立块、1 组重写后 SVG 的实际渲染及源码位置；Retina GUI 和完整回归`
- 解决证据：`60cb94d1；37 组 SVG、250 宿主与13补充实测（273/273科研SVG）、GUI4/4、Debug/Release严格验签；.build/p3-t2-reaudit-{host,fixtures,ui,build,release}.log`


## 发现 F-05

- 任务：`P3-T2`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownMedia.swift`
- 摘要：`已接受媒体的暂存目录仅依赖析构回收，原生旧视图保留对象时关闭仍残留文件`
- 风险：`重复打开关闭造成磁盘资源长期残留；组合等待也会把独立播放器自然播放结束误判为串扰`
- 预期修复：`在实际播放退役时取消任务和定位、移除媒体项并回收暂存`
- 验证：`NativePaneRetentionIntegrationTests/testEmbeddedAndFileMediaOwnIndependentPlayersAndStagingLifetimes；SwiftMarkdownNativeTests/testMediaFallbackUsesActualDecodedKindAndReleasesStaging`
- 解决证据：`e0ecd0c9；.build/p3-t2-media-red.log 的2处暂存残留；.build/p3-t2-media-green.log 2/2通过`


## 发现 F-04

- 任务：`P3-T1`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTML.swift`
- 摘要：`HTML 按 preserveCase 解析，DOM 栈的结构判断与原始大小写冲突；代码和 pre 的部分 tab 同样失去源定位`
- 风险：`格式或链接跨结束标签，列表和表格的兄弟节点归属错乱，代码与多行 HTML 复制失真`
- 预期修复：`采用标准 HTML 大小写规则，SVG 消费完整原始 XML；共用物理行逆投影，cmark 记录实际消费的结束行`
- 验证：`SwiftMarkdownNativeTests/testHTMLTagCaseDoesNotChangeStaticTreeOrSVGBytes; SwiftMarkdownSelectionTests/testCodeAndPreformattedHTMLRetainPartialTabSourceRanges`
- 解决证据：`f5b77038；.build/p3-t1-reaudit-red.log、p3-t1-case-tab-red.log、p3-t1-case-tab-green.log；最终相关 Host 195 通过、4 条件跳过，预算/回环网络 2/2，真实 GUI 6/6，Debug/Release 严格验签通过。`


## 发现 F-03

- 任务：`P3-T1`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownDocument.swift:1147`
- 摘要：`HTML 字节映射假定 cmark 投影每行是原文完全相同的后缀，未处理容器部分消费 tab 后生成的空格`
- 风险：`25 种标签 x 3 种行尾共 600 次部分复制失败；影响 HTML 实际字形、链接、媒体、锚点与后续源码导航`
- 预期修复：`在共享物理行映射处按 cmark add_line 的真实规则逆映射原始 tab 和未改写后缀；核对代码块同类路径`
- 验证：`SwiftMarkdownSelectionTests/testStaticHTMLFormattingAcrossContainersAndPhysicalLineEndings`
- 解决证据：`f5b77038；.build/p3-t1-reaudit-red.log、p3-t1-case-tab-red.log、p3-t1-case-tab-green.log；最终相关 Host 195 通过、4 条件跳过，预算/回环网络 2/2，真实 GUI 6/6，Debug/Release 严格验签通过。`


## 发现 F-02

- 任务：`P3-T1`
- 严重级别：`Medium`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTML.swift:390`
- 摘要：`HTML a 节点过滤 mailto，普通 Markdown Link 及 Project 已支持 mailto`
- 风险：`同一可见邮件链接因语法不同失去导航能力`
- 预期修复：`共用可导航 URL 语义，实际打开权限仍由 Project 负责`
- 验证：`SwiftMarkdownNativeTests/testHTMLMailLinksKeepTheSameNativeActionAsMarkdown`
- 解决证据：`f5b77038；.build/p3-t1-reaudit-red.log、p3-t1-case-tab-red.log、p3-t1-case-tab-green.log；最终相关 Host 195 通过、4 条件跳过，预算/回环网络 2/2，真实 GUI 6/6，Debug/Release 严格验签通过。`


## 发现 F-01

- 任务：`P3-T1`
- 严重级别：`Medium`
- 状态：`Resolved`
- 位置：`Bailey/Editor/MarkdownHTML.swift:461`
- 摘要：`HTML 折叠空白在下一可见子节点才输出，跨 link/format 边界时错误继承后一个节点的属性`
- 风险：`链接手形区域、实际属性及源码命中不一致`
- 预期修复：`折叠保持空白所属的原始语义节点和来源，统一处理嵌套及边界`
- 验证：`SwiftMarkdownNativeTests/testHTMLWhitespaceKeepsOriginalFormattingAndLinkOwnership`
- 解决证据：`f5b77038；.build/p3-t1-reaudit-red.log、p3-t1-case-tab-red.log、p3-t1-case-tab-green.log；最终相关 Host 195 通过、4 条件跳过，预算/回环网络 2/2，真实 GUI 6/6，Debug/Release 严格验签通过。`


## 验证与未覆盖

- T1：相关宿主 SwiftMarkdownNativeTests、SwiftMarkdownSelectionTests、SwiftMarkdownLayoutTests、SwiftMarkdownMathPerformanceTests、HTMLFilePreviewTests、MarkdownResourceScopeTests 199 项（195 pass、4 条件跳过）；专项 HTMLProjectionBudget、MountedMarkdown 网络探针 2/2；实际 GUI 6/6；make build 和 make build:release 均成功且严格验签。日志 .build/p3-t1-full-host.log、p3-t1-budget-network.log、p3-t1-gui.log、p3-t1-build.log、p3-t1-release.log。
- M01：25 种格式标签 × 7 容器 × 3 行尾（525 文档），混合大小写、重复属性、Unicode、实体和真实 UTF-16 区间；链接/空白归属与实际字形；部分消费 tab 与多行 pre/代码；256 KiB ±1、深度 31/32/33/64、2048 同层节点、超限可读退化；真实回环仅允许图片 GET，正文原字节与 dirty 状态不变。原有异常/MDX/隐藏、选区、主题像素、规范测试同轮通过。
- 4 项条件跳过不计通过：真实 HTTPS、独立 HTML 真实样本、Windows SSH 授权资源、真实 GIF；均属 T2 环境边界，进入 T2 补验。最终跨任务组合、全仓回归、设备条件仍待阶段审查。
- 同步 docs/features/markdown-preview.md 和 Vendor/swift-cmark/README.md；GFM 11 规范样例随锁定依赖保存并保留 CC-BY-SA 4.0 许可。


- T2：262 项相关 Host（250 pass、12 条件跳过）；其中 11 项在真实环境补验，另加两项真实生命周期验收，13/13 pass。蓝牙专项已获用户放行。273/273 科研 SVG 像素及视口、100次七格式切换、Windows SSH、HTTPS、HTML、GIF、真实媒体与字幕通过。GUI 4/4，Debug/Release 严格验签，Release 58M。日志 `.build/p3-t2-reaudit-{host,fixtures,ui,build,release}.log`。M01 四项环境条件随本轮补验通过。
- SVG 的行内合法范围遵循 CommonMark 实际段落边界，不人为合并跨块中断的 HTML；37 组源 XML、标题、像素与原文位置专项通过。

- T3 复审：隐藏/字面HTML 6 Red 转 Green，165/166 Host；条件GIF与新增链接/折叠/隐藏定义三种行尾矩阵补验2/2；6000引用0.389秒，GUI 4/4，Debug严格验签。日志 `.build/p3-t3-visible-footnotes-{host,final,ui}.log`、`.build/p3-t3-hidden-footnote-red.log`、`.build/p3-t3-reaudit-build.log`。

- T4：314/314 扩展 Host、10/10 专项 Host、4/4 首次挂载 Host；真实 GUI 首轮 5/6（首次编辑器出现而定位尚未完成），以目标 FileTab 的定位状态约束首次挂载后定向 4/4 复测通过。原项目文档及脚注导航两项已通过。最终 Debug 严格验签，Release 58M 严格验签在该首次挂载修复前。最终 Release、M04/M05/M06 的未逐项验证组合以及阶段完整回归尚待核销；不宣称穷尽全部环境。日志 `.build/p3-t4-{full-host,final-host,final-ui,first-mount-host,first-mount-ui,first-mount-build,final-release}.log`。

- T5 本轮：实际资源恢复/编辑/Undo/折叠 Host 51/51、真实 GUI 2/2、双窗原生 marked text 与路由/规模 Host 5/5；F-08 Red 转 Green，定向 Host 3/3；最终扩展 Host 195项（194 pass、1真实GIF条件跳过、0 failure）。10万命中索引209384字节、查找0.571秒，4000命中30次P95 22.75ms；上述索引字节不代表进程总内存。实体输入法键盘、在线资源与主题候选的查找组合及最终 Release/全仓验收仍待核销。

- T5 本轮补验：F-09（嵌套 Mermaid/rawHTML 原文归属，10 断言 Red 转 Green）与 F-10（同一公式实际布局等值更新，Red 转 Green）已解决；定向 3/3、3/3 Host。实际回环 HTTP 404/200、主题候选变化、固定 URL 不相关刷新、请求次数及查找命中同验通过。提交 d81e6ccc、df293dc0、cb4ae0cf；.build/p3-t5-nested-fallback-{red,green}.log、.build/p3-t5-formula-revision-{recheck,green}.log。真实系统拼音、真实容量和最终全仓/Release 尚未完成。

- 容量与构建：d43a4ff4 新增真实 1/8/32 MiB 文件边界专项，1/1 通过（.build/p3-t5-capacity-host.log）。32 MiB、18964块、16857命中，Debug 读取+解析27.254秒、查找481.268ms、峰值RSS679.813MiB，源字节不变、最后阅读消费者释放快照。正式 Debug/Release 构建及严格验签均通过，Release 58M；.build/p3-stage-{debug,release}.log。正式运行App未替换。
- 最新真实 Find GUI 7/7：Markdown、源码、CSV、Git Diff、终端、选区及中文控件，.build/p3-stage-find-ui.log。实体系统拼音仍未核销：XCUITest 字符键无法确认候选提交，原生键码路径因 runner 无事件发送权限跳过；外部授权工具的子进程 socket 路径过长，跨进程协调也因隔离文件访问失败，均未取得真实提交中文的证据。诊断代码已撤回，原生 marked-text/双窗宿主证据仍有效；日志 .build/p3-t5-pinyin-*.log。需在实际授权且可稳定驱动 Dev 的图形会话手工或自动补验，不修改系统权限。
- 全仓单次运行经675通过、5条件跳过、0失败后，为优先本任务专项而主动终止（非通过，.build/p3-stage-all-host.log，143中断）。跳过2个真实JPEG夹具、2个授权SSH用例、1个20项目压力开关；未运行部分不能算已验收。独立正式构建与该全仓部分并行，因此不采用重叠时段作独立性能基准。

- 最终关联Host首轮245项，1个混排用例因错误假设所有资源同时挂载而未收敛（2断言/异常）。ca7bdd83改用各资源真实标题导航及当前修订报告，仍验证全部命中、原文范围、真实恢复、再次失败、原字节；定向连续3轮9/9，最终关联Host 241通过/4条件跳过/0失败。日志 .build/p3-stage-related-host{,-final}.log、.build/p3-t5-mounted-recheck-{1,2,3}.log。

- 优化版真实容量补验：Release 1/1，1/8/32 MiB分别读取+解析0.665/4.990/18.143秒、查找12.392/98.658/393.594ms；独立宿主峰值RSS126.969/237.563/638.344MiB。源字节及最后消费者快照释放均通过，首次解析仍为主要性能瓶颈。日志 .build/p3-t5-capacity-release-host.log。
- 最终关联Host 241通过/4条件跳过的全部4项在当前提交以真实公网、完整HTML样本、授权Windows SSH、真实GIF补验4/4通过，合计245项均通过；.build/p3-stage-related-real-fixtures.log。最终真实Find GUI7/7及正式Debug/Release严格验签通过；实体系统拼音候选确认及全仓未运行部分和阶段剩余组合仍未核销，P3-T5 in_progress、阶段 No-Go。

- F-11/F-12 最新回归：2b0a096a 六种横向原生视口定位、完整匹配真实像素、手动滚动和重排；5b4a21e0 真实 Windows SSH 仓库根及代次测试。最新关联 Host 159/159（公网、HTML、Windows SSH 和 32 MiB 真实容量条件均启用），日志 `.build/p3-stage-horizontal-latest-host.log`。全仓余项首轮 722通过、43条件跳过、1旧夹具失败；该失败已在真实 Windows SSH 上替换并验证。最终全仓条件补验及阶段组合仍未核销。
- 真实拼音：早先 `.build/p3-t5-pinyin-exact-window-ui.log` 的候选提交由用户人工完成，不能计入无人自动化。后续 XCTest 与键码投递产生拉丁文本，未通过。沿 e3c99a14 历史独立 Dev 流程，复用 TIS 输入源选择与恢复机制，核对实际 Find 焦点后切换系统简体拼音、原生 HID 键码发送 zhongwen、真实 AX 组词为 zhong wen、空格提交中文、计数 1 of 2、原始 UTF-8 不变，全自动通过。原输入源恢复，独立 Dev 退出；未修改正式 App。原历史临时脚本已清理，现行成功辅助源码及证据保留于 `.build/p3-pinyin-{select-source,native-keyboard}.swift`、`.build/p3-pinyin-standalone-{06,07,08}.json`、`.build/p3-pinyin-standalone-verification.log`。未通过的 XCTest 诊断代码撤回，不新增永久测试框架。

- 2026-11-28 续验：18 项此前条件跳过的本机真实样本全部通过（.build/p3-stage-local-conditional-final.log），含 273/273 科研 SVG 实际像素及适配、100次栅格/100次SVG/300次标注、120秒GIF、真实七格式100次切换及媒体字幕、JPEG容量和损坏恢复。新增 1d215e47 复用综合 Markdown 样本，实际 GUI 1/1，49个命中、首尾环绕、details 表格折叠/展开后的计数及真实SVG链接均正确，源文件与链接目标字节不变（.build/p3-stage-comprehensive-find-ui.log）。

- 阶段最终 GUI：28/28、零失败零跳过，完整命令退出 0（.build/p3-stage-final-gui.log），含 FindWidget、Markdown 精确滚动/选择、CSV、折叠 Git Diff、终端留存。正式 Debug 与 Release 两条完整命令均成功，Release 精简 58M 并重新严格验签（.build/p3-stage-final-{debug,release}.log）；未替换或重启正式 App。
- M01×M03×M05×M06：d11eda90 新增实际 FileTab、九种磁盘编码×四种行尾、无末换行、Front Matter/脚注/实体的原文范围及查找、TextKit Undo/Redo、真实外部冲突比较和原字节恢复；36/36 组合，宿主 1/1，26.407 秒、退出 0（.build/p3-stage-encoding-matrix.log）。
- R10 空间耗尽：69edcf9b 将 Markdown 纳入现有正文/旁车/导出故障回归。首次独立 256 MiB HFS+ 镜像失败在释放空间后仍不支持条件交换，符合 docs/features/file-saving.md 的明确拒绝覆盖契约；不引入不安全降级。实际 APFS 256 MiB 独立镜像验证 ENOSPC、原文件/草稿/导出保护和释放空间后重试全部通过（宿主 1/1，.build/p3-stage-enospc-apfs.log；HFS+ 失败证据 .build/p3-stage-enospc.log）。两轮测试自有镜像均已卸载及清理，未操作既有镜像或系统盘。

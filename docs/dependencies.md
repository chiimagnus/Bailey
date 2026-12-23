# 依赖与资源维护

维护第三方依赖、必要本地补丁及生成资源；版本或资源来源改变时更新。
构建见 [development.md](development.md)，来源和许可证见 [第三方来源与许可证](#第三方来源与许可证)。

## 依赖与本地补丁

依赖声明在 Xcode 工程与本地包清单，解析版本以 [Package.resolved](../Bailey.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved)。
不要在别处维护第二份完整版本清单；升级依赖或重新生成资源时同步核对必要契约与许可证索引，
保留原有许可证、版权和署名，不翻译、覆盖或删减许可证原文。

### Space Emoji

空间选择器离线使用 [Unicode Emoji 17.0](https://unicode.org/Public/17.0.0/emoji/emoji-test.txt)
的完整键盘条目和 [CLDR 48](https://github.com/unicode-org/cldr/tree/release-48/common)
的中文注释（`annotations/zh.xml` 与 `annotationsDerived/zh.xml`）。
用 [生成脚本](../scripts/generate-space-emoji-catalog.py) 读取上述三个文件并生成
[检索表](../Bailey/Resources/Emoji/SpaceEmojiCatalog.tsv)，随 App 分发
[Unicode 许可证](../Bailey/Resources/Emoji/UNICODE-LICENSE.txt)。
更新时复查完整条目数、组合字符及中英文搜索；显示使用系统 Emoji 字形，不联网请求图像。

### Ghostty

Xcode 固定使用 [libghostty-spm](https://github.com/Lakr233/libghostty-spm) 的上游发行包；
版本见锁文件，Swift 源码及 XCFramework 校验和随上游清单。
仓库不再维护 Ghostty submodule、本地二进制包装包或下载脚本。

首次解析须能访问 GitHub 发布资源；仅为 Shell 设置的代理不一定作用于 Xcode 的二进制下载。
升级时检查 Swift API、XCFramework 版本和 SHA-256，并验证初始化、输入、重挂载及主题传播。

系统原生文本与 Diff 控件不依赖旧 STTextView；行为及验收见[文本编辑器](features/editor.md)和[Diff](features/diff.md)。

### Markdown 原生预览

[本地 swift-markdown](../Vendor/swift-markdown/README.md) 保留 Apple 的固定 AST 实现，仅负责解析 Markdown；
阅读 UI 由 Bailey 自己的 SwiftUI 组件渲染，不使用 Textual、MarkdownView 或 WebKit。
[本地 swift-cmark](../Vendor/swift-cmark/README.md) 以同一包身份提供锁定解析库，
修正容器缩进、隐藏引用定义及跨行行内语法的原文字节位置；行内 SVG 按需读取同一次解析的物理行前缀及展开制表符，不在 Swift 层猜测列偏移。
脚注直接读取同一解析器完成的块树，并在原生全文引用表及展开预算下按引用顺序投影正文和各定义。
升级时核对上游修复、`parser.h`／`node.h`／`references.h` 契约，并复验源定位、脚注、选择及 Debug／Release 构建。
代码围栏复用现有 Tree-sitter 高亮；公式使用公开的 SwiftUIMath Canvas 排版 API，不使用私有 SPI。
Release 字体精简遵循[构建入口](development.md#构建与运行)。
资源范围见[文件查看](features/file-viewer.md#预览资源权限)，Markdown 富内容见[阅读预览](features/markdown-preview.md)。
### SVG 与栅格解码

SVG 共用 [本地 SwiftDraw](../Vendor/SwiftDraw/README.md)；版本、许可证及小数倍率图案补丁见对应包。
[Vendor/RasterRegions](../Vendor/RasterRegions/README.md) 固定 libpng 和 LibTIFF 的源码与许可，
仅负责版本化栅格数据的原像素区域提取。Xcode 通过本地 SwiftPM 包编译，压缩依赖仅为 SDK zlib，
不依赖 Homebrew 或额外安装；更新依赖时同时执行原像素专项、Debug／Release 构建及验签。

### Office 只读预览

PowerPoint 版式使用系统 Quick Look，只读取由本机后端确认的私有快照。
固定 [ZIPFoundation 0.9.21](https://github.com/weichsel/ZIPFoundation/tree/e7048f0569f0ba37df26f8357f560b9d25e9a284)
负责 ZIP 成员读取，Bailey 校验实际展开量、CRC、包内 XML 和关系；不传入外部资源或主动内容。
XLSX 数据读取复用 [CoreXLSX 数据解码子集](../Vendor/CoreXLSXData/README.md)及 XMLCoder。
它只解码已校验的包内数据成员，不使用上游 ZIP 和默认部件路径。
Word 使用固定版本的 [docxjs 与 JSZip](../Bailey/Resources/WordPreview/WORD-PREVIEW-SOURCE.md)，
只在禁止联网的非持久 WebKit 视图渲染已验证的本机文档。相关资源随 App 分发，不请求 CDN。
PDF 使用系统 Core Graphics 检查文档边界，并用 PDFKit 阅读和搜索，不引入第三方 PDF 依赖。

### Markdown HTML 源码映射

行内与块 HTML 复用 [本地 SwiftSoup](../Vendor/SwiftSoup/README.md) 的分词和节点原文区间；
补丁只负责保留并公开文字、实体及未修改节点的字节位置，不替换 HTML 解析规则。

### Neon

[Vendor/Neon](../Vendor/Neon/README.md) 只保留仍使用的 `TreeSitterClient` 根解析产品与
原始 BSD 许可。旧 Highlighter／TextSystemInterface、固定长度预取和多次回调不再进入运行路径。
编辑失效由实际编辑范围及新旧树变化决定；根解析取消不使用伪造 EOF 或整篇总时限，
遇到原生没有检查点的巨型 token 仍可能在后台延迟结束。

视口请求从当前真实 TextKit 2 字形行取得，各片段保留全文查询和谓词上下文；
结果只提交当前已验证的范围。文件正文、独立树副本和游标都由同一接受版本提供，
不在后台访问 AppKit，也不以取消、match-limit 或未就绪的子查询冒充空成功。
查询完成、前台属性及实际着色分别验证，不能仅以树正确代替屏幕。

[Vendor/SwiftTreeSitter](../Vendor/SwiftTreeSitter/README.md) 用锁定的 0.25.0 Swift 模块
暴露查询游标的原生取消、超限及 included-ranges 拒绝状态，并保留 bundled query 的注入范围和属性；
项目、语法资源和根解析共用一份模块以及[单一 C Tree-sitter 包](../Vendor/tree-sitter/README.md)。
Swift 桥不另带 C、grammar 或整个上游 Layer。根解析、Diff 和嵌入仍使用同一按精确 UTF-16 码元读取的
`utf16SnapshotReader`；锁定 wrapper 仍为 C 回调复制每块，没有第二套 parser。
升级时复验读取偏移、代理对、增量、取消、匹配顺序、谓词及真实视口。
`SyntaxBoundedQueryTests` 验证合法耗尽、超限与取消；`SyntaxViewportQueryTests` 检查原生恢复及可见覆盖。
源码与 App 内的 BSD 许可保持一致。

### 语法解析与 Diff

`Vendor/BaileyGrammars` 从
[`STTextView-Plugin-Neon` 的固定提交](https://github.com/krzyzanowskim/STTextView-Plugin-Neon/tree/5a30db4ce7908a5414e7b499e2379bdc49991cd1)
独立保留 Bailey 实际使用的 20 种 Tree-sitter parser，以及 25 份实际读取的
高亮／JSX／嵌入语言查询；不再打包旧插件未使用的 tags、locals 等查询。
保留原许可，不含 STTextView／插件运行时。独立 `Vendor/TreeSitterTSX` 负责 TSX；
不能用普通 TypeScript grammar 代替，因为它不解析 JSX。
`HighlightQueryCache` 按语言和查询种类统一读取、合并并编译内置资源。语法查询沿用
JavaScript／JSX 与 TypeScript、C 与 C++ 的继承合并，以及 Markdown、HTML、PHP 和 Rust 已声明的嵌入语言。

Neon 的默认配色是原生资源目录
[`NeonThemes.xcassets`](../Bailey/Resources/NeonThemes.xcassets)，不再通过插件资源 bundle 定位；
编辑器、Diff 和阅读围栏使用同一查询与嵌入语言实现，各自在原生视图交付前景，
不改变正文字符或 Undo。资源迁移须核对亮／暗外观、保存、快速编辑、
重命名选语法与真实 Diff 着色。

此前对 `STTextView-Plugin-TreeSitter` 的 2026-10-16 对照表明，它当时不能保留
TypeScript／JSX 基础着色及增量视口查询，因此仍使用 Neon 解析核心。
该结论只涉及高亮引擎，不代表重新引入 STTextView 文本控件。
Diff 共享系统 NSTextView/TextKit 2；不使用 WebKit 或另一个文本渲染器。
详见 [Diff 功能契约](features/diff.md)。

## 生成资源

应用图标由 Xcode 自带的 Icon Composer 维护，
源文件位于 [`Bailey/Resources/AppIcon.icon`](../Bailey/Resources/AppIcon.icon)；
浅色、深色和单色外观在同一文件中配置，由 Xcode 编译，无需手动生成 PNG。

文件图标、各变体的链接箭头主色与 Swift 查询表
由 [generate-material-file-icons.ts](../scripts/generate-material-file-icons.ts) 一起生成。
仅打包最终查询表引用的图标及其浅色变体，App 不在运行时取色。
按脚本指定的 Material Icon Theme 版本和提交准备上游源码，在 macOS 用 Bun 和 Xcode 工具链执行：

```sh
bun scripts/generate-material-file-icons.ts /path/to/vscode-material-icon-theme
```

脚本校验版本；生成前另核对上游提交。
输出为 `Bailey/Resources/MaterialFileIcons/` 和 `Bailey/Editor/MaterialFileIcon.swift`，均入库，
禁止手改；普通构建不会重新生成或下载图标。

更新资源后检查明暗主题、常见扩展名与未知文件图标，保留生成的许可证和来源声明。
字体位于 `Bailey/Resources/Fonts/`，更换时保留相应许可。

## 第三方来源与许可证

以下索引列出仓库现有的第三方来源与许可，不替代许可证原文，也不代表完整的依赖许可审计。

| 组件 | 来源与许可证 |
| --- | --- |
| VS Code 折叠范围语义 | [MIT 与署名](../Bailey/Resources/Licenses/LICENSE-vscode-folding-source.txt) · [固定参考源码](https://github.com/microsoft/vscode/tree/9ae533a5ef3a6d11228aa7534e09f21b9373c917/src/vs/editor/contrib/folding/browser) |
| STTextView 原生行号索引 | [原许可证与署名](../Bailey/Resources/Licenses/LICENSE-sttextview-source.txt) |
| Tree-sitter C 运行库 | [来源与固定版本](../Vendor/tree-sitter/README.md) · [MIT](../Bailey/Resources/Licenses/LICENSE-tree-sitter.txt) · [Unicode](../Bailey/Resources/Licenses/LICENSE-tree-sitter-unicode.txt) |
| Tree-sitter 语法资源 | [来源与固定版本](../Vendor/BaileyGrammars/README.md) · [MIT](../Vendor/BaileyGrammars/LICENSE) |
| Neon 根解析 | [来源与本地补丁](../Vendor/Neon/README.md) · [BSD](../Vendor/Neon/LICENSE) · [App 内许可证](../Bailey/Resources/Licenses/LICENSE-neon.txt) |
| SwiftTreeSitter | [来源与游标适配](../Vendor/SwiftTreeSitter/README.md) · [BSD](../Vendor/SwiftTreeSitter/LICENSE) · [App 内许可证](../Bailey/Resources/Licenses/LICENSE-swifttreesitter.txt) |
| Material Icon Theme | [来源与固定提交](../Bailey/Resources/MaterialFileIcons/NOTICE-material-icon-theme.txt) · [许可证原文](../Bailey/Resources/MaterialFileIcons/LICENSE-material-icon-theme.txt) |
| JetBrains Mono | [OFL](../Bailey/Resources/Fonts/OFL.txt) |
| Nerd Fonts | [许可证原文](../Bailey/Resources/Fonts/LICENSE-nerd-fonts.txt) |
| ZIPFoundation | [源码](https://github.com/weichsel/ZIPFoundation) · [MIT](../Bailey/Resources/Licenses/LICENSE-zipfoundation.txt) |
| Word 读取器 | [固定来源与完整性](../Bailey/Resources/WordPreview/WORD-PREVIEW-SOURCE.md) · [docxjs](../Bailey/Resources/Licenses/LICENSE-word-docxjs.txt) · [JSZip](../Bailey/Resources/Licenses/LICENSE-word-jszip.txt) · [分发依赖](../Bailey/Resources/Licenses/LICENSE-word-jszip-dependencies.txt) |
| CoreXLSX 数据解码 | [固定源码与本地补丁](../Vendor/CoreXLSXData/README.md) · [Apache 2.0](../Bailey/Resources/Licenses/LICENSE-corexlsx.txt) |
| XMLCoder | [源码](https://github.com/CoreOffice/XMLCoder) · [MIT](../Bailey/Resources/Licenses/LICENSE-xmlcoder.txt) |
| Ghostty / Swift packages | [Package.resolved](../Bailey.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved) · 许可证随上游源码维护 |
| Tree-sitter TSX | [来源与固定提交](#语法解析与-diff) |
| swift-markdown | [固定源码与本地入口](../Vendor/swift-markdown/README.md) · [Apache-2.0](../Bailey/Resources/Licenses/LICENSE-swift-markdown.txt) |
| swift-cmark (cmark-gfm) | [固定源码与本地修正](../Vendor/swift-cmark/README.md) · [许可证原文](../Bailey/Resources/Licenses/LICENSE-swift-cmark.txt) |
| SwiftSoup | [来源与本地补丁](../Vendor/SwiftSoup/README.md) · [MIT](../Bailey/Resources/Licenses/LICENSE-swiftsoup.txt) |
| Yams | [源码](https://github.com/jpsim/Yams) · [MIT](../Bailey/Resources/Licenses/LICENSE-yams.txt) |
| SwiftDraw | [来源与本地补丁](../Vendor/SwiftDraw/README.md) · [zlib](../Bailey/Resources/Licenses/LICENSE-swiftdraw.txt) |
| MermaidKit | [源码](https://github.com/2389-research/MermaidKit) · [MIT](../Bailey/Resources/Licenses/LICENSE-mermaidkit.txt) |
| RasterRegions（libpng／LibTIFF；LZW 代码源自加州大学伯克利分校） | [来源与固定版本](../Vendor/RasterRegions/README.md) · [libpng](../Bailey/Resources/Licenses/LICENSE-libpng.txt) · [LibTIFF](../Bailey/Resources/Licenses/LICENSE-libtiff.txt) |
| SwiftUIMath | [源码](https://github.com/gonzalezreal/swiftui-math) · [MIT](../Bailey/Resources/Licenses/LICENSE-swiftui-math.txt) |

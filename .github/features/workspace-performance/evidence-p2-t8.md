# P2-T8 Markdown / HTML 真实预览归因

基线 840e951c。读取 Markdown FileTab / MarkdownSnapshot、阅读／目录、folding、find、实际字形同步，
以及 HTMLFilePreview / 静态 WebKit Scheme、现有资源回调与 #153（3da0d56f）的资源过滤和 P2-T7 的独立网页恢复。
Markdown 共享解析和 150ms 输入合并已存在；HTML 不主动执行脚本，120ms 输入合并、主导航隔离与资源指纹依旧必要。

Markdown 主阅读视图调用 renderRows，一次遍历全部可见块并确定天然段落合并；正文、折叠标题是唯一结构输入。
重投影不应由焦点、外观、读者坐标、重排触发，其余 Cocoa/SwiftUI 几何、真实字形/富内容绘制仍需随实际视口变化。
以真实 FileTab 读写生命周期、原生 NSHostingView 以及实际文档范围验证；分别标记 parse、首次结构、32 次布局/同步/折叠和 release。

HTML 目前在稳态中仅为实际引用资源重查，same-revision 不重新转码和导航；处理已真实改变资源的导航，
原来的编码字节在 WebKit 消费时释放，不能为避免偶发重编码而额外永久保留整个 HTML Data。
用 8MiB 单行、末尾可见文字、本地 CSS、无关文件、真实 CSS 更新和同一 WKWebView 证明路径；
如无重复读或重排不再加缓存／改源码。

旧代码的 27k 块定向 Release 探针已编译和签名（05:41–05:45 的同一独立 Dev），
但 Xcode 完成构建后不启动 XCTest host，精确终止 own xcodebuild 前没有任何 Test Case。
不把这个构建当运行或性能比较，保留 .build/workspace-p2t8/markdown-old.log 及 xcode-host-launch.sample.txt。
这与上一任务实际 UI 的明确系统自动化认证错误不是同一条可证实错误，不擅自归为业务问题。
随后使用普通 Debug host 尝试实际行为、HTML 与源坐标回归。

从实际生产文件（旧 Git tree 与候选）抽取原样的 renderRows、canMergeParagraph、visibleBlockIndices 和 footnoteSectionStart，
在 Mac 用 swiftc -O 运行结构级独立对比。2 个文档版本，27,002 块，130 次结构比对（多级折叠、嵌套非根标题、
嵌入、页尾注释、文本投影更换）行序完全相同；稳定态重问 128 次只有 1 次新结构投影。
结构基准约 14.85→0.13 ms，总 128 次；此结果只代表这些函数及合成结构，不是 SwiftUI 或应用时延证据。

候选及六个真实定向场景在 Dev Debug 中编译和签名。05:50:54 启动精确托管测试进程后，
testmanagerd 收到连接并记录 “requested transport for IDE”；进程采样明确停在
XCTestDriver._prepareTestConfigurationAndIDESession / XCTFuture，持续 3 分钟未进入任何用例。
已结束且仅结束本次 xcodebuild 和它的临时 Bailey Dev 进程；不再重试。没有实际 Markdown 首屏/增量 App 结果、
没有实际 8MiB HTML 导航/CSS 请求结果，也没有用户界面截图，不将独立结构比对冒充端到端。
临时源码全部还原，保留稳定候选与可再运行的探针。HTML 生产未改，安全/重载逻辑未弱化。

## 后续独立签名 Dev 组件回归

未使用系统外部输入，用实际 FileTab、物理磁盘项目、AppKit NSWindow/SwiftUI native Markdown 与静态 WKWebView。
350 标题含科学公式/引用和中文，首次宿主约 0.206s；20 次窗口宽度与同步 offset 日志内共 1 次 parse，
实际改动草稿后共 2 次，按最后文档更新标题；拆卸后解析数据由 FileTab 归还，原始文件字节相等。
8,388,730 字节单行 HTML 的末尾文字和真实相对 CSS 首次约 155ms；
20 次尺寸/相同请求及一次无关文件通知 0 次主导航；
改变真正引用 CSS 后真实 WKWebView 颜色更新，仍是同一原生 View，HTML 原字节不变。
两轮同类型签名宿主通过，日志见 P2-T7 native-http-*。该结果不计作旧 Markdown 首屏对照、完整 E2E 或实际在线资源验收。

## 真实 Dev 复验

`Test-Bailey-UI-2026.12.02_10-09-21-+0800.xcresult`，Xcode 原生枚举精确 4 项，实际 4/4、退出 0。
覆盖 20,000 行多语言／公式／引用／表格／嵌入 HTML／有无本地图像的实时预览，快速改动只保留最后版本；
折叠标题经前置编辑、Undo 与重挂载仍定位正确；删除真实 SVG 附件后不保留原 AX 元素；
单一 180 行段落在真实滚轮交互中与原生源码双向同步。
这四项是实际 GUI 结果，不外推为在线图片、WebKit E2E 或旧／新 Release 首屏指标。

## 同配置真实 Markdown Release 宿主对照

旧版只以 `840e951c` 的投影实现替换当前 `MarkdownPreview`，其他产品代码、夹具、构建配置和采样方法不变。
真实文件 Markdown 含 9,000 标题、公式、Unicode、引用和 27,000 块，经 FileTab、同一 SwiftUI/AppKit 原生挂载。
32 次改变窗口宽度、同步源码位置、浅深主题和折叠；实际核验解析一次、文档实例不变、关闭释放以及磁盘字节不变。

| 同一受控样本 | 旧投影 | 候选 |
| --- | ---: | ---: |
| 首次原生挂载可用 | 2.084 s | 2.026 s |
| 32 次操作结束 | 2.065 s | 1.770 s |
| 热操作的整份阅读行投影 | 56 次／140.39 ms | 2 次／6.01 ms |
| 热操作宿主 CPU 时间 | 1907 ms | 1602 ms |
| 宿主 RSS 峰值 | 316.56 MB | 315.00 MB |

两轮均正式 Release 实际 1/1、退出 0：`Test-Bailey-2026.12.02_11-08-19-+0800.xcresult` 与
`Test-Bailey-2026.12.02_11-11-51-+0800.xcresult`。诊断注入已还原，不在任何产品提交。
每边一次能力对照，不把首挂载的约 58 ms 或峰值约 1.6 MB 变化当成可反复测得的改善；
该数据不是全 App 首屏绘制、GPU、WebKit 进程或设备的证明。

补充真实资源限额：`Test-Bailey-2026.12.02_11-07-40-+0800.xcresult` 的选定 3/3 确认
16 份原始 2 MiB SVG 经真实 WebKit 解码，第 17 张被拒绝；越界/外网隔离、改动与替换检查通过。
旧的额度夹具把所有素材硬链接到同一 inode，实际失败为磁盘名重验证，而非限额。独立文件夹具 `863078a5`
不改变任何产品逻辑、安全检查或额度。原始科研报告及五份公开 README 的可见区间由 `19a8aa34` 独立校正，原字节核对不变。

`Test-Bailey-UI-2026.12.02_11-16-31-+0800.xcresult`，实际隔离 Dev 5/5、退出 0。
HTML 并排从真实原生编辑器输入草稿，静态 WebKit 更新画面又不执行脚本或保存；原文件字节不变。
另外四条通过真实综合 Markdown 查找/折叠/链接、顶部 YAML、数学与 Mermaid 的实时编辑、GitHub README 的本地徽章真链接。
HTML 只用于验收的剪贴板只读方法已还原，原生 App 代码无诊断改动。

`Test-Bailey-2026.12.02_11-23-35-+0800.xcresult`，实际 Release 公共 HTTPS 1/1、退出 0：
通过系统网络读取固定公开 PNG 及 SVG 徽章，真实 PNG 288×288、SVG 172×40，颜色及下载 SVG 内 Swift 标志的实际像素成立。
另有回环真实 transport 的只允许图片、404/超限、安全重定向不转发凭证、取消与重开实际通过。
静态 HTML 仍不得提交外部请求；Markdown 的真实图片验收不改变此边界。

此前硬链接的既有生产缺陷独立收口，不计入 Markdown 性能收益。
真实桩将同一目录内 16 个硬链接并发打开，旧版 `changedExternally`；Darwin 的 `F_GETPATH` 会给同一 FD 返回另一别名。
`fff8bdb8` 在保留两次描述符范围检查的前提下，只在别名分歧时再核对原请求在同一根、同一文件实体及同一版本。
`Test-Bailey-2026.12.02_11-31-00-+0800.xcresult` 定向 7/7，含名下缓存重用、减少额度后拒绝、原子替换、
越界软链、外部图片隔离与原始 SVG 总额；没有改变共享原媒体、通用读版本或 HTML 额度。

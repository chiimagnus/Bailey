# SwiftDraw

来源：[SwiftDraw](https://github.com/swhitty/SwiftDraw/tree/ad1eb8c20177afbbb8b00e0f706f84c64aa672cc)。
保留库编译所需的 `DOM/Sources`、`SwiftDraw/Sources` 及 [zlib 许可证](LICENSE.txt)，
不导入 CLI 目标、示例或测试资源。
`Package.swift` 为 Bailey 的 macOS 本地包入口。

## Bailey 补丁

位图绘制在当前倍率绘制矢量图案单元，按连续坐标重复取样，再通过填充或描边轮廓合成。
不用按整数像素移动图案单元来遮掩半透明接缝，也不缓存整个 SVG 的位图。
保留非位图上下文的上游绘制行为。
升级时用 Bailey 的 `SVGArtworkTests` 核对小数倍率、图案相位、透明度、描边和实际图形像素。

自包含 SVG 图像使用独立的 DOM 和矢量层树，按外层 image 的位置、尺寸和 preserveAspectRatio 放置并裁剪。
Bailey 入口负责净化及共享展开预算；不通过外链或位图代替图标。

静态 CSS 使用原有 CSS 解析器和选择器匹配器筛除不允许的声明及 at-rule，并返回匹配到的同文档绘制资源引用及标记实例，供 Bailey 的展开预算统一核算。无需维护另一套 CSS 语法或级联规则。静态元素能力清单由 DOM 提供；解析和绘制过程通过文档局部诊断报告省略。

内嵌字体由 Core Graphics 原生解析，删除了已无调用者的 WOFF/WOFF2/TTF 自行解码实现。SVG 1.1 的水平轮廓字形通过 OpenType/CFF 转交同一 CoreText 排版和绘制链路。

# swift-cmark 本地核心

源自 [swift-cmark 0.9.0（08ddb528）](https://github.com/swiftlang/swift-cmark/tree/08ddb528923cc1a6527e02b7a1aee9e516ca749a)。
保留同一包身份及两个解析库，原始许可见 [COPYING](COPYING)；不引入第二个 Markdown 解析器。

本地按解析器实际消费的行记录原始字节列，修正容器、惰性续行、隐藏引用定义及跨行行内语法的原文坐标；记录立即闭合的多行块实际消费的结束行。
`test/autolink-spec.txt` 保留锁定版本的 11 个 GFM 扩展自动链接规范样例（CC-BY-SA 4.0），回归不依赖旧 SwiftPM checkout。
反斜杠硬换行遵循上游
[f1e8a5a2](https://github.com/swiftlang/swift-cmark/commit/f1e8a5a2d917d134ce93a0e1e503ef91a8ec6471)
的源坐标修正；与普通换行共用坐标推进。独立完成块树及引用表的入口供 Swift Markdown 同步借用全文引用上下文；原生行映射同时保留物理前缀与部分制表符展开，供字面 XML 提取。
依赖升级时核对上游是否已包含这些修复。
维护及回归入口见 [依赖说明](../../docs/dependencies.md#markdown-原生预览)。

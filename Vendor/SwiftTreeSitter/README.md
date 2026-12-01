# SwiftTreeSitter 本地桥

Swift 模块基于 [SwiftTreeSitter 0.25.0](https://github.com/tree-sitter/swift-tree-sitter/tree/08ef81eb8620617b55b08868126707ad72bf754f)（`08ef81eb8620617b55b08868126707ad72bf754f`）。保留 [BSD-3-Clause](LICENSE)，App 也分发同一许可。只保留本项目使用的 Swift 模块；不复制 C 运行库、grammar、Layer 或测试样本。SwiftPM 共用[单一 C Tree-sitter 包](../tree-sitter/README.md)。

本地适配为 `QueryCursor` 提供现有原生 progress／match-limit 状态的入口。旧上游游标不能区分完整耗尽、丢弃匹配与取消。选项和回调只在一个同步游标的完整使用期间借用；不会交付部分结果。

注入匹配保留实际语言、模式、完整内容区间及 valueless `#set!` 属性；
默认排除子节点内容；显式 `include-unnamed-children` 保留语法标点而不带入父层结构前缀，调用方仍按父层裁剪。`Parser.setIncludedRanges` 传播 C 的拒绝结果，不静默沿用上一组范围。
升级与测试见 [依赖维护](../../docs/dependencies.md#语法解析与-diff)。

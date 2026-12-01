# SwiftTreeSitter 本地桥

核心 Swift 文件逐字节来自 [SwiftTreeSitter 0.25.0](https://github.com/tree-sitter/swift-tree-sitter/tree/08ef81eb8620617b55b08868126707ad72bf754f)（`08ef81eb8620617b55b08868126707ad72bf754f`）。保留 [BSD-3-Clause](LICENSE)，App 也分发同一许可。只保留本项目使用的 Swift 模块；不复制 C 运行库、grammar、Layer 或测试样本。SwiftPM 仍解析同一 C Tree-sitter 版本。

本地 diff 只为 `QueryCursor` 提供现有原生 progress／match-limit 状态的入口。旧上游游标不能区分完整耗尽、丢弃匹配与取消。选项和回调只在一个同步游标的完整使用期间借用；不会交付部分结果。升级与测试见 [依赖维护](../../docs/dependencies.md#语法解析与-diff)。

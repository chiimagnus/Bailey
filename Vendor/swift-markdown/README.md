# swift-markdown 本地核心

源自 [swift-markdown 0.9.0（25cb61d3）](https://github.com/swiftlang/swift-markdown/tree/25cb61d3482054b09ae76ca4f281b1bfe7fe5a43)，原始许可见 [LICENSE.txt](LICENSE.txt)。
保留原有 Markdown 库及 CAtomic，明确依赖同目录的 [swift-cmark](../swift-cmark/README.md)，不保留远端同名依赖覆盖。

增加从已完成块解析的文档借用引用表的解析入口，并可按需交付同一次解析的物理行映射；正文与拆出的脚注直接共用原生引用定义，
无需拼接临时定义、伪造链接目标或另建标签匹配器。AST 与转换规则保持上游实现。类型路径用类型身份比较，转换错误只携带已格式化的消息，不跨任务传递可变 AST。
维护及验收见 [依赖说明](../../docs/dependencies.md#markdown-原生预览)。

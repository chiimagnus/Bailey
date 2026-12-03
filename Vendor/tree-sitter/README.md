# Tree-sitter C 运行库

基础版本：[v0.25.10](https://github.com/tree-sitter/tree-sitter/tree/da6fe9beb4f7f67beb75914ca8e0d48ae48d6406)
（`da6fe9beb4f7f67beb75914ca8e0d48ae48d6406`）。只保留原 SwiftPM 清单、C 源码及公开头文件。
`SwiftTreeSitter` 与 `TreeSitterClient` 依赖这一个 `tree-sitter` 包，既有 grammar 与 query 资源独立维护。

原 [MIT](LICENSE) 与 [Unicode 许可](lib/src/unicode/LICENSE) 随源码保留，并使用 App 的现有许可证资源分发。
本地查询分析改动见 [#6112](https://github.com/tree-sitter/tree-sitter/issues/6112)：
Andrea Cappuccio 的 [MIT 候选](https://github.com/hood/tree-sitter/commit/2bd6698f4e7d12718ecfc38a6de382ca59f6431d)
适配到 0.25.10。构造期复用解析表转移与子图边，保留原有验证和匹配顺序；构造结束释放临时数据，
不改变语言、查询、游标接口或文档缓存。Wasm 扫描器将储存在指针槽中的 32 位地址显式转回 `uint32_t`，原生扫描路径不变。

更新时按固定提交刷新同一组上游路径。官方版本包含等价改动时，核对 ABI、错误偏移、保证位、
有序捕获与原生视口后即可恢复唯一官方包，并删除此本地副本；不要并行保留两份运行库。

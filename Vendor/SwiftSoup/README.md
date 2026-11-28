# SwiftSoup

保留 [SwiftSoup 2.14.4](https://github.com/scinfu/SwiftSoup/tree/8397a860c6955924b584c50c5265c6aac0970015)
的库目标与原始许可证。本地补丁在分词器合并实体和普通文字时保留原始 UTF-8 区间，
并通过 `TextNode.originalTextSegments()` 与 `Node.originalSourceBytes()` 提供文字、实体及未修改节点的原始 token／元素区间；`requireComplete` 区分已闭合元素与仅有起始 token 的元素。
`Element.originalOpeningTagBytes()` 与 `originalClosingTagBytes()` 保留解析器实际消耗的起止 token 区间，
用于跟踪折叠身份和引用引号的回源。标题组出栈也经相同的闭合 token 记录路径，避免丢失标题原文区间。

升级时核对 SwiftSoup 是否已公开等价区间；有则移除本地副本。验证重复 HTML 文本、实体、非 ASCII
字符及嵌套 Markdown 容器中的回源定位和部分复制。

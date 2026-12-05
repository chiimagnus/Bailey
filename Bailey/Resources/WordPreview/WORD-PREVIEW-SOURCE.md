# Word 阅读资源

本目录只在 Bailey 的非持久 WKWebView 中运行，不安装 Office 或浏览器运行时。

- docxjs fork：`loadfix/docxjs`，固定提交 `e04c420dcc11829e5fe71139e585515bcb0901e1`。
  原文件：https://github.com/loadfix/docxjs/blob/e04c420dcc11829e5fe71139e585515bcb0901e1/dist/docx-preview.js
  对应源码：https://github.com/loadfix/docxjs/tree/e04c420dcc11829e5fe71139e585515bcb0901e1/src
  Apache-2.0。对固定源码应用 [Bailey 补丁](../../../scripts/word-docx-preview.patch)，
  使两种 OOXML 都按声明的关系读取部件，并统一分组绘图的尺寸、文字和图片坐标；
  按 BOM 识别 UTF-8／UTF-16 XML，二进制资源仍按原字节读取。
  以文档的明确分页与分节边界组织页面，不推测 Word 的自动分页。
  按 DrawingML 的绘图尺寸呈现普通和扩展图表的 SVG 表面。
  根据分节设置继承同类型的页眉页脚，并区分首页、奇偶页和显式空白。
  已保存的页边界和总页数吻合时，页眉页脚才按该节显示普通十进制页码；其他字段沿用缓存。
  不直接编辑生成文件。
- JSZip 3.10.2：npm 发行包中的 `dist/jszip.min.js`，使用 MIT 许可选项。
  保留 JSZip 及实际发行 bundle 所含依赖的许可，不从 CDN 加载。
- `word-reader.js` 是 Bailey 的阅读装配：接受已验证的文档字节，等待实际图片解码并报告特定缺失，
  不执行宏或 altChunk，不打开外部程序。

- `word-docx-preview.js`: SHA-256 `e74054281786b79a0cd9b2a5ac07294e187aef145afbb27b033e89790c99201c`, 520,196 bytes.
- `word-jszip.min.js`: SHA-256 `7f839b2d4688b845c105ebf5d2f9803075f91ea0fe72bdaac176c3a04dd3d2c1`, 97,781 bytes.

许可见 `Resources/Licenses/LICENSE-word-*`。
在隔离的上游 checkout 中运行 `git apply /path/to/Bailey/scripts/word-docx-preview.patch`；
安装构建依赖后执行上游 `npm run build`，仅复制 `dist/docx-preview.js`。
当前复现使用 Rollup 4.70.0、TypeScript 5.9.3、@rollup/plugin-typescript 12.3.1、tslib 2.9.1。
核对 SHA-256，验证两种 OOXML、OMML、内嵌图、DrawingML／VML、外部资源隔离和退役。

运行依赖及其发行版本：

- setimmediate 1.0.5: MIT
- readable-stream 2.3.8: MIT
- util-deprecate 1.0.2: MIT
- string_decoder 1.1.1: MIT
- safe-buffer 5.1.2: MIT
- process-nextick-args 2.0.1: MIT
- isarray 1.0.0: MIT
- inherits 2.0.4: ISC
- core-util-is 1.0.3: MIT
- pako 1.0.11: (MIT AND Zlib)
- lie 3.3.0: MIT
- immediate 3.0.6: MIT

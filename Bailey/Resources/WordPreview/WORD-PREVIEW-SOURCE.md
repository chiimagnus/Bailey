# Word 阅读资源

本目录只在 Bailey 的非持久 WKWebView 中运行，不安装 Office 或浏览器运行时。

- docxjs fork：`loadfix/docxjs`，固定提交 `e04c420dcc11829e5fe71139e585515bcb0901e1`。
  原文件：https://github.com/loadfix/docxjs/blob/e04c420dcc11829e5fe71139e585515bcb0901e1/dist/docx-preview.js
  对应源码：https://github.com/loadfix/docxjs/tree/e04c420dcc11829e5fe71139e585515bcb0901e1/src
  Apache-2.0，保留原 UMD 文件，不改生成文件。该提交的 `.min.js` / `.mjs` 仍是较早产物，不能替换当前 UMD。
- JSZip 3.10.2：npm 发行包中的 `dist/jszip.min.js`，使用 MIT 许可选项。
  保留 JSZip 及实际发行 bundle 所含依赖的许可，不从 CDN 加载。
- `word-reader.js` 是 Bailey 的阅读装配：接受已验证的文档字节，等待实际图片解码并报告特定缺失，
  不执行宏或 altChunk，不打开外部程序。

- `word-docx-preview.js`: SHA-256 `bfbb1a6fb79c8b80b6c8040bf4493bbb7bdfc51b9ec8515f7d70d938061a0675`, 515,800 bytes.
- `word-jszip.min.js`: SHA-256 `7f839b2d4688b845c105ebf5d2f9803075f91ea0fe72bdaac176c3a04dd3d2c1`, 97,781 bytes.

许可见 `Resources/Licenses/LICENSE-word-*`。
更新时从固定上游的源码/发行资源重新取样、核对 SHA-256，重新验证 OMML、图片、
DrawingML、VML、外链、损坏输入和退役；不要修改生成 JS 来补单个样本。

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

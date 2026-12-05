# CoreXLSX 数据解码子集

来源：[CoreOffice/CoreXLSX 固定提交 1391f3832ea2eeee5186ea8abb81ea49ed0609cc](https://github.com/CoreOffice/CoreXLSX/tree/1391f3832ea2eeee5186ea8abb81ea49ed0609cc)。
保留上游版权和 [Apache 2.0 许可](LICENSE.md)。XMLCoder 固定于工程锁文件；使用包含[线性构建 XML 节点修复](https://github.com/CoreOffice/XMLCoder/commit/ced9c53)的版本，不沿用 CoreXLSX 的旧下限。

本地仅编译单元格、工作表行、合并区域和共享字符串的原模型解码：
- 删除不使用的 ZIP、规范路径猜测、格式渲染、旧 API 别名及查询；输入只能是调用方已校验的成员字节。
- 内联字符串复用已有富文本片段；单元格引用保持可选，由 Bailey 验证显式位置。
  行号已知时，省略的列引用遵循 [Office 的前一格加一规则](https://learn.microsoft.com/en-us/openspecs/office_standards/ms-oi29500/2fd4e47f-0965-4c60-95bd-cff980b6c325)。
- 只读取公式存在性及缓存值，不解释字体、公式属性或样式树。

更新时核对原始数值、富文本和显式空串，复跑 Bailey 的 XLSX 数据及 Office 只读预览测试。

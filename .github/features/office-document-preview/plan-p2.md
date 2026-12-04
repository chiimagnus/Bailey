# P2：把 XLSX 变成可查找、复制和导出的只读表格

在同一个 XLSX 标签中提供「查看数据」，可返回 P1 的版式预览。
保持 Word、PPT 和旧版 Excel 的 P1 行为不变，不把 Excel 数据伪装成可写 CSV 文档。

## 方案与依据

[SpreadsheetML 工作簿](https://learn.microsoft.com/en-us/office/open-xml/spreadsheet/structure-of-a-spreadsheetml-document)、
[共享字符串](https://learn.microsoft.com/en-us/office/open-xml/spreadsheet/working-with-the-shared-string-table)
和[公式缓存](https://learn.microsoft.com/en-us/office/open-xml/spreadsheet/working-with-formulas)
分别描述关系、文本和值。系统快速查看不是单元格数据 API，应从文件建立一个只读投影。
当前 `CSVTableView.surface` 将 `NativeDelimitedGrid` 绑定到 `FileTab.DelimitedSnapshot` 和编辑事务，
还把第一行当作表头。可共用视口和选区的一小部分行为，但不能把 XLSX 先转成 CSV 再塞进编辑器：
这样会丢失工作表身份、稀疏坐标及区分缺失结果的语义。

## 任务

<a id="p2-t1"></a>
### P2-T1：按工作表身份读取原始值，不猜测数据

在 `Bailey/Editor/` 增加一个职责明确的 XLSX 只读读层，
复用 P1 的文件目标授权及版本身份，由 `FileTab` 启动和取消请求。
先核对 `docs/dependencies.md`、Xcode 工程和 `Package.resolved`；P1 若已引入 ZIPFoundation，
复用同一依赖，不并存两套解包。用 [CoreXLSX](https://github.com/CoreOffice/CoreXLSX) 的工作表关系、
共享字符串与单元格模型作参考。它的 [`parseEntry` 源码](https://github.com/CoreOffice/CoreXLSX/blob/main/Sources/CoreXLSX/XLSXFile.swift)
会把解压块累积为完整 `Data` 再解码，`bufferSize` 不是总量上限，不能按原样作为默认解析入口。
首选评估 [ZIPFoundation](https://github.com/weichsel/ZIPFoundation) 的按成员分块 API：
实际产出字节计数、取消、校验与 XML 外部实体关闭必须能从使用入口验证，
Bailey 只补当前需要的工作簿关系与单元格投影，不手写 ZIP 解压，不用系统命令全量解包。
若固定版本的 CoreXLSX 能以同等边界工作且简化实现，可选它；不为迁就某个包放宽上限。
不依赖 Office 或后台转换服务。只在用户进入「查看数据」后读工作表清单，
按工作簿关系读取选中的普通工作表，不按文件名猜顺序或全量展开。
不把外部关系当成文件路径；不抽取到工作区；拒绝越界成员、歧义成员、坏引用与超限文件。
在阶段执行时以夹具量化压缩总量、实际解压量、字符串及有效格数上限，
把值和理由记入最终功能契约。目录尺寸声明不能替代实际计数。
稀疏按有效坐标存储，不按最后一格的坐标铺满矩形。

支持共享／内联字符串、数字、布尔、空值、错误和已缓存的公式结果。保持数值精度，
以有效样式识别日期／时间，覆盖 1900／1904 体系及非日期数值；
无法可靠解释的格式明确退回原值，不静默改单位或四舍五入。
区分空白、空字符串、零、错误及公式无结果。隐藏表不自动显示或导出；
图表工作表不是普通数据表，不冒充空表。合并范围只保留有值的锚点，不把值填满合并区域。
验收读出的定位和值与 Excel／Numbers 中可比较的参考值一致。

<a id="p2-t2"></a>
### P2-T2：在原标签切表、搜索和复制

在 `FileViewerView` 的 Office 表面接入只读数据视图。工作表选择和请求归该 `FileTab`，
不复用 `DelimitedSnapshot`、CSV 草稿或文本输入；优先复用能从原生 grid 独立出来的窄职责，
以不改变 CSV 的编辑／选择／横滚为条件，不造公共表格框架。
可见范围渲染，显示真实行列坐标和第一行数据；后台读取／查找只发布当前文件版本和工作表的结果。
`⌘F` 只查当前表的显示值，可跳至离屏匹配；不提供替换。
鼠标／键盘可选择矩形并 `⌘C`，复制仅包含该矩形，保留空单元格、换行和制表符的边界。
切换工作表、原文件重载或关闭后，旧查找与旧选区不能作用到新表。
无结果与解析失败不是空表。受限文件保留 P1 已支持的预览与外开；
不会为了等待新工作表而让旧选区仍可执行。

<a id="p2-t3"></a>
### P2-T3：显式导出当前工作表，保持工作簿不变

从只读数据视图走原生保存对话框。核对
`Bailey/Editor/DelimitedTableMutation.swift` 中可独立复用的字段序列化能力；
只复用不依赖原文／编辑事务的编码，不为导出构造 CSV 编辑器。
按已用坐标范围输出 UTF-8 CSV，无额外表头，正确引用分隔符、引号与换行。
表中间的空行／列不得压缩；只在右下角有值的稀疏表，先按输出行列与字节预算判断，
超限在创建目标前说明原因。复制矩形同样限制展开量，不对整表预生成字符串。
导出结果与当前表内容一致并注明仅包含值、不含公式；无缓存公式在导出前明确告知会输出空字段。
对字符串型公式样式前缀提供明确风险提示，不把工作簿公式写成可执行表达式，
也不静默修改原文本。最终规则同时覆盖复制和导出，并用可往返夹具验证。
导出前固定当前文件版本和工作表，取消或失效时不写，容量超限拒绝而不静默截断。
先复用 `LocalWorkspaceBackend.writeNewFile` 的无覆盖写入：首版只另存为新 CSV，
已有目标就换名，不加覆盖流程。拒绝同路径、符号／硬链接及在对话框之后被创建的同名目标。
不复用图像专属的导出模型。失败清理未提交输出，校验工作簿原字节。
同步 `docs/features/file-viewer.md`、必要的 Office 数据功能页与 `docs/README.md` 索引；
README 只声明已经验收的能力。

## 阶段验收

在 `BaileyTests/Files/` 新建 `XLSXDataTests`，覆盖多工作表与关系顺序、
空／隐藏表、Unicode 与富文本、日期基线、长数字、合并范围、稀疏最后列、
共享字符串坏索引、坏路径／重复成员、外链、加密、真实解压边界、错版本和内存释放。
压缩边界至少各有临界前／临界点／超限样本；组合大表、换表和关闭，
并检查缓存没有留下不可见的大工作表。用原始 XML 作公式缓存状态的判据，
不要用会重算的 Office 对照结果判断「缺失」；另测公式缓存为零、布尔、文本及错误时的显示和 CSV。
增加 Office 数据 UI 场景：读到第二张表实际内容，找到离屏单元格，
复制到隔离剪贴板或测试目标，导出后重开 CSV 核对字段和坐标；
在改表／关闭／外部替换与查找或导出同时发生时，确认旧选区、旧服务结果不能发布。
覆盖导出取消、同名竞争、权限拒绝、磁盘写入失败、符号／硬链接与无缓存公式；
核对原始 SHA-256、目标未覆盖、没有残留临时文件，并验证修复条件后可重试。
同一签名 Dev 环境复核 `CSVPreviewUITests` 的查找、原位编辑与最终保存，不因共享视口改行为。

按 `make test ONLY_TESTING=BaileyTests/XLSXDataTests`、
`make test:ui ONLY_TESTING=BaileyUITests/OfficeDocumentPreviewUITests` 顺序执行，
配合构建、相关宿主回归与最小／当前系统验收。夹具无外部依赖，必要的外链试验限本地。
可能导致值错误、原件变动或无提示截断的情况未核销则不能验收；
缺系统、权限或对照应用时逐项注明影响和补验办法。

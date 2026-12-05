# P1-T2：Office 文件链验收

环境：本机 macOS 27.3，单独的 Bailey Dev，全部使用可重分发的生成夹具。没有安装替代 Office 应用、接触真实用户文档、改默认关联或替换已安装的 Bailey。

## 根因与边界

没有共享的只读文档内容类型：原打开链会把 Office 交给图像或文本识别，而原文档的授权、版本、跨窗生命周期在 FileTab。修正是在 FileTab 接受已验证字节后选择表面；Quick Look 仅访问唯一私有快照，外开则仅响应明确操作并交付重新核验的原路径。Word 首版明确外开；删除试写的网页轮子、两个脚本及其许可。PDF 与工作表结构化体验尚未进入本任务。

Quick Look 公开接口不能报告渲染失败。测试先证实正确 CRC 但损坏的幻灯片子部件及外部图片能误进原生预览；进一步证实语法合法、根类型错误的幻灯片也会误进。现在验证真实包格式、CRC 和实际展开预算、主件与幻灯片／工作表的 XML 类型、有效内部关系，并把已识别的密码包、外部／主动内容和损坏文档落在显式外开。不声称实现 Office XML 完整 schema、Quick Look 内部沙箱或 15.6 真实运行验证。

## 已观察的真实结果

- 独立 App UIXCTest 初轮 1/1：LaunchServices 把测试 PPTX 交给已有测试实例，见首张中文、图片、形状；第二个原文件标签见 XLSX 末格真实字符，Word 页只有默认应用动作、无前一页缓存，回到 PPTX 仍见原实际内容。三个输入哈希不变。首次结果：`Test-Bailey-UI-2026.12.04_23-24-29-+0800.xcresult`。原生末页及第三工作表的真实点击／滚动见 T1；没有假称原生正文可选或单独缩放。
- 单独手动验收 Word 外开：从 Bailey Dev 点页面上的实际按钮，已经运行的 Word 打开唯一名称测试原件。关闭仅探针所有的 Word 文档窗口及测试开发版，Word 进程继续运行；源文件 SHA-256 未改。见临时证据 `t2-external-click.json`、`t2-external-word-owned.json`、`t2-external-word-close.json`。
- 最后一轮真实 UI 在子部件类型修复之后通过 1/1（18.996 秒，`Test-Bailey-UI-2026.12.04_23-32-54-+0800.xcresult`）。Office Host 11/11；相邻文件持久化 103 通过／3 跳过、Markdown 资源范围 13 通过／2 跳过。
- 扩大回归时，既有音视频用例 `testCollapsedCompanionBecomesThePrimaryMediaConsumerInTheSameGroup` 两次报预期 1 次打开调用、实际 2 次。同机以未包含 Office 的干净 0938b416 副本运行同一测试，复现相同失败和同一断言（`Test-Bailey-2026.12.04_23-36-45-+0800.xcresult`）。这是已实证的基线问题，没有更改无关媒体代码。
- 正式 Debug／Release 构建及 `codesign --verify --deep --strict` 都通过。Release 保留了既有 `ImageAnnotationCanvas.swift:434–435` Selector 警告，未改这段；UI XCTest 的系统投递区间有一条主线程诊断，实际投递、页面到达和回切均通过。未进行 15.6 运行、Excel 参考 App 或真实触控板捏合的对照。
- Release 产品 61,528,645 B（约 58.68 MiB），已移除 218,619 B 的两项 Word 脚本和许可资源；较同次先前 Word 内嵌原型整包少 218,645 B。ZIPFoundation 是静态 Swift package；其许可证仍在，未额外打包 Office 引擎。比已安装版本多约 253 KiB 的数值仅供观察，不能视作依赖的受控开销。

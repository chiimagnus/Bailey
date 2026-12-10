# 参与 Bailey 开发

先查看已有 [Issues](https://github.com/chiimagnus/Bailey/issues) 和
[Pull Requests](https://github.com/chiimagnus/Bailey/pulls)。非平凡功能先在 Issue 中确认需求与范围，
再写实现；已有维护者明确授权的工作和纯文档修正说明对应背景即可，不重复创建同义需求。

## Issue 与标签

使用 Bug / Feature 模板分别自动添加 `bug` / `enhancement`；
文档任务使用 `documentation`，性能相关问题额外标记 `performance`。
同一 Issue 确实兼有缺陷修复和功能扩展时，可以同时标记两种类型。

`Open` / `Closed` 表示是否结案。只有实际开始开发时才添加 `in-progress`，明确暂缓时使用 `on-hold`；
两者不并存，恢复或结案后移除。默认不设优先级、模块标签或 GitHub Projects，
避免与 Issue 重复维护进度。

## 不可破坏的约束

[AGENTS.md](AGENTS.md#不可破坏的约束) 同时适用于人工贡献者和 AI。
保存用户数据、机器身份、后台进程与原生视图生命周期，优先于让代码看起来更整齐。

新界面应与已有共享组件一致，见 [docs/ui.md](docs/ui.md)；新增依赖、抽象和缓存必须解决当前真实问题。
性能和内存改动需要测量，不以“应该更快”作为结果。

## 开始开发

环境、本地构建、签名和安装见 [docs/development.md](docs/development.md)，
结构见 [docs/architecture.md](docs/architecture.md)。
[docs 索引](docs/README.md)列出每个功能的文档及更新时机。

当前只开发 macOS。
职责重构前按 [模块化与依赖](docs/architecture.md#模块化与依赖) 查清旧／新唯一所有者、
减少的反向依赖及被删除的重复规则；
不能以增加 Manager、Coordinator、Protocol、搬文件或改名代替真实重构。
焦点相关改动还须明确展开、选中、悬停、展示、激活、实际输入的独立状态与显式动作语义，
不模仿别的 IDE 顺手改变 Bailey 的交互。

测试配置、实例隔离与 GUI 焦点要求见[测试环境](docs/testing-environment.md#隔离环境)。

## 提交之前

完成标准只有一份：[docs/testing.md](docs/testing.md#完成标准)。
新增和现有 UI 测试都优先复用或扩展 `BaileyTests` 宿主验证，
只有宿主无法证明的用户路径才保留 `BaileyUITests` UI E2E；
本地迭代只运行受影响的测试，阶段验收再运行要求的全量回归。
**必须尽可能覆盖受影响功能的全部适用环境、条件、异常与极端组合**，无法执行的场景逐项说明原因、
影响与补验；不能只凭几个测试或构建通过收尾。纯文档按该页检查；
缺陷修复保留根因、Red→Green 和最终结果证据。

凡被本次修改弄错的文档都在同一提交修正；页面移动或删除同步更新索引和引用。
任务进度、停止决定、失败证据及长期教训按[文档维护规则](docs/README.md#文档维护)归档，
不在 PR 里建立第二套进度记录。

提交前从头到尾阅读自己的 diff，检查无关文件和敏感数据。逻辑独立的改动分别提交，中文标题说明结果，
正文写清改了什么、为什么、实际验证和未测项。

## Pull Request

按 [PR 模板](.github/PULL_REQUEST_TEMPLATE.md) 先用常用语言说明原问题、实际变化与用户收益，再补必要的技术原因和实际验证。
只有存在相关 Issue 时才关联；全部验收后用 `Closes #编号`，部分交付或尚需补验用 `Refs #编号`。
PR 不再触发远端自动测试，提交者须按 [CI 测试](docs/testing.md#ci-测试) 自行核对证据。

有实际影响时再补充架构、权限、兼容和风险；视觉改动提供同尺寸、同动作的对照，
性能或内存改动提供可比较的前后测量和适用的泄漏检查。关键场景未测或没有对照就如实标明，不留空模板。

## 代码风格

[docs/standards.md](docs/standards.md) 维护命名、Swift、并发、注释和简化规则；
功能页的 `Invariants` 维护局部不可破坏行为。看似特殊的实现先查原因，再修改。

非预期行为不能随清理改变；确实需要改变时在需求和 PR 中明确。
不要为了满足文档模板批量重命名、调整样式或新增配置。

## 报告问题

Bug 提供 Bailey 版本或提交、macOS 与设备、复现步骤、预期和实际结果；SSH 问题补充远端系统与 shell。
截图、录屏和日志先移除私人路径、凭据、终端内容与会话信息。

Feature 说明希望完成什么、解决哪个使用问题。
安全漏洞不要放到公开 Issue，按 [SECURITY.md](SECURITY.md) 私下联系。

## 许可证与署名

项目许可证为 [GPLv3](LICENSE)，项目来源见根 README；第三方许可见[依赖维护](docs/dependencies.md#第三方来源与许可证)。
保留已有版权、许可证和署名；仓库没有另设贡献者或反馈授权协议。

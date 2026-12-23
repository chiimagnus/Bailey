# P1｜一个 Dock 标签显示 Files 与 Git

在原生 Bailey 中交付可组合、折叠、拆出和恢复的 Files／Git 标签。完成后，即使没有编辑器或终端成员，用户也能从既有菜单和快捷键使用完整的工具组合；不提前暴露尚不能安全关闭的工作内容组合。

## 方案

目前 [DockGroup／DockNode](../../../Bailey/Workspace/DockWorkspaceModel.swift) 以 `DockGroup.selected` 决定一个组中唯一呈现的 `DockItem`；`move` 的正文中央落点和标签栏都移入该组列表，并不会同时挂载。[`DockTabGroupView.content`](../../../Bailey/UI/WorkspaceDockView.swift) 同样只呈现该项。仅在 SwiftUI 里并排放两个工具，会让工具查找、还原快照和命令路由仍把另一个当成隐藏或未打开。

在既有 `DockNode` 的外层组内增加一种**有稳定身份的组合条目**，成员使用既有工具／内容身份。成员结构、顺序和方向比例由当前 Dock 布局提供，内部只做线性正文布局，不生成第二套 `DockNode`、Dock 组、标签栏或拖放路由。外层条目选中、成员可见、命令目标和原生第一响应者分别计算。纯工具的位置信息仍归 `DockWindowLayout`，项目只保存必要的项目级展示差异；不复制 Files/Git 状态。后续若要改变窗口与项目的所有权，先核对 [P2 的边界](plan-p2.md#方案)，不能用一个窗口布局把 A 项目内容拼给 B 项目。

继续复用现有工具渲染、原生菜单和焦点适配：[`WorkspaceWindowModel.showPanel`](../../../Bailey/Workspace/WorkspaceWindowModel.swift) 是工具快捷键和命令面板汇聚点；`registeredToolResponder(in:)` 和 `ownsActiveResponder` 约束真实输入。当前 [Files 视图](../../../Bailey/UI/Panels/ProjectsPanelView.swift)、[面板装配](../../../Bailey/UI/Panels/ToolPanelView.swift)、[`GitPanel`](../../../Bailey/Git/GitPanel.swift) 直接通过外层 selected 判定各自是否活跃，需要改为同一条成员可见／激活判断，不能在各处各写一套条件。

## 任务

<a id="p1-t1"></a>
### P1-T1 通过菜单组合 Files／Git，接通关闭、焦点与恢复

1. 在 [DockWorkspaceModel.swift](../../../Bailey/Workspace/DockWorkspaceModel.swift) 提供组合事务：校验同项目／同窗口、成员存在且唯一，使用目标位置保留外层组；仅移除真正变空的来源组。落盘前完成组合、拆出、末成员还原和显式关闭；普通选择及多选依然针对外层。可用工具列表、工具定位、纯工具侧区判定、空组落点不再把「是否直接列于 items」等同于「是否存在」。
2. 在 [WorkspaceDockView.swift](../../../Bailey/UI/WorkspaceDockView.swift) 通过右键交付上下嵌入、折叠和拆出；左右入口随 T2 一起接通。沿现有内容装配呈现一个顶栏及两块内容。保留成员原生视图身份，收起不卸载工具或重复启动 Git 刷新；窗口空间切换入口使用实际可见的 Files 几何。空工作区按现有规则仅提供可用工具，不为了展示无项目组合创建虚假项目。
3. 在 [WorkspaceWindowModel.swift](../../../Bailey/Workspace/WorkspaceWindowModel.swift)、[Project.swift](../../../Bailey/Workspace/Project.swift) 接入工具快捷键和原生关闭路径，统一解析外层关闭目标与成员内容目标。显式工具命令先确保现有成员可见，再申请当前 key window 的原生输入；点击／收起按 [需求](idea.md#快捷键与焦点) 执行。命令面板、SSH 选择器、Sheet 或另一个窗口持有输入时，不复活旧树；交接请求重核项目、成员、可见性及请求归属。Git 内部输入目标仍由 Git 自己恢复。
4. 复用 [SessionSnapshot](../../../Bailey/Workspace/SessionStore.swift)、`DockSavedGroup` 及窗口的快照读写；持久保存结构、成员和用户方向，不存临时隐藏或第一响应者。无效布局按现有恢复规则处理，不读写或迁移原文件。接入同时修正文档：[Dock](../../../docs/features/dock.md)、[架构](../../../docs/architecture.md#原生表面与生命周期)、[会话恢复](../../../docs/features/session-restore.md)，明确「内部内容排列」不是另一套分屏。

先以 `DockWorkspaceTests`、`DockFocusIntegrationTests`、`SessionStoreTests` 建立可失败的验收：首次组合、显示与命令身份、关闭和拆出、原生输入交接、序列化后恢复。结束前在隔离 App 定点验证 Git 快捷键、系统菜单及有焦点／无焦点的折叠路径。未接通的工具种类不能出现在嵌入选单。

<a id="p1-t2"></a>
### P1-T2 接通显式拖入、分隔线和窄窗回退

在 [WorkspaceDockView.swift](../../../Bailey/UI/WorkspaceDockView.swift) 的 `DockTabDragCoordinator.update/finish` 中通过显式命中标区发出嵌入意图，由 T1 同一事务提交。当前中间正文按普通标签合并命中，不能让鼠标进入正文就静默改变旧动作；嵌入标区仅在合法拖动期间出现，不覆盖常驻内容，也不改变现有四边分屏落点、标签插入索引或外部文件投递。未命中、项目／窗口变化、Escape、尺寸变更和重复投放沿用现有取消校验。首版不将多选自动转为一组，可先按原拖放移动，再明确嵌入单项。

加入左右嵌入和组合内方向切换。组合内部共用一份计算后的几何供呈现、命中和键盘／无障碍。参考现有分隔线的命中和拖动机制，但大小变化只作用于该组合的内容比例。保存请求方向及比例；当有效宽度不足以容纳所有展开项时，临时竖排，恢复宽度时沿用原横向比例，不写入一次临时方向。宽度判断基于实际字体、控件命中区和可用内容宽度，不照搬 HTML 的固定像素。打开、收起、移动分隔线及取消拖动不重新获取正文焦点；水平恢复入口占用现有标签栏，不加正文控件。

将新的拖放判据、尺寸边界及保存触发覆盖到 `DockWorkspaceTests`；同任务更新 [Dock 文档](../../../docs/features/dock.md#布局与标签) 与 [UI 交互](../../../docs/ui.md#标签焦点与输入)。只对宿主无法证明的真实鼠标标区、键盘分隔线和窗口窄宽切换做隔离 App 定点验收；必要时扩充 `WorkspaceDockUITests`，不另建 UI 套件。

## 阶段验收

| 条件 | 可观察的结果与检查位置 |
| --- | --- |
| 水平、垂直；源／目标顺序互换；同栏和相邻分屏；目标旁有其他正常标签或空组 | 组合只有一个外层标签，原普通标签不丢；工具始终各一个。拆出一个与拆散组合分别恢复原成员。宿主测布局与身份；App 看标题、无障碍和拖动命中。 |
| 窄宽临界内外、连续调整尺寸、拖动分隔线时收起、分别折叠两项、阻止最后一项折叠 | 内部无重叠和空白死区；恢复可操作，比例在往返后相同；应用最小窗、普通／全屏、两种主题、中英文本和放大面板字号时仍有完整命中。 |
| 拖动提交、取消、目标消失、多选、跨项目／窗口、普通正文和四边、外部文件拖入 | 只有有标记且有效的落点嵌入一次；其他现有操作不被劫持、不移除源内容、不激活后台窗口。 |
| 两成员的键鼠切换、配置改键／禁用、收起当前／后台工具、其它 Dock 组、前后台窗口、原生菜单与右键、覆盖态恢复 | 检查实际 `NSWindow.firstResponder` 及接收事件的树，不能只断言组合选中。另测 Git Changes、Graph、提交输入、行内重命名、命令面板与 SSH 选择器，展开不抢焦点。 |
| 新窗口、同窗多个项目及项目切换、完整重启、工具或快照记录无效、缺失 Git 仓库、无项目及项目后端变化 | 原窗口布局与有效成员恢复，焦点不跨窗，各工具读取当前项目数据；无效目标拒绝或按现有规则回退；文件和 Git 浏览出的临时项不替换组合。 |

从定点宿主测试开始，按改动追加 `make test:DockWorkspaceTests,DockFocusIntegrationTests,SessionStoreTests,WindowOwnershipIntegrationTests`。使用 [隔离验收环境](../../../docs/testing-environment.md#隔离环境) 检查真实界面与系统快捷键；以临时 Git 仓库和空目录验证正常、失败和恢复。按项目规则核对 Apple Silicon 当前验收系统与 macOS 15.6 部署编译，记录当前系统和 SDK，不能把部署目标编译当运行证据。真实 SSH 只用已授权隔离夹具；未授权时用宿主的受控后端验证路由并记录缺口。阶段提交前完成 [最小实现审查](../../../docs/testing.md#完成标准)，按正式验收范围执行 `make build`、`make test`，记录实际退出状态与逐项未覆盖边界。

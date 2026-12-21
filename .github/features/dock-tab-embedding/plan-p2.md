# P2｜组合工作内容，按一个标签切换和安全关闭

完成 [P1](plan-p1.md) 后，把同项目的普通文本编辑器和终端接入相同组合；验证三项及以上同时展示、折叠、拆出、工作标签导航与悬挂草稿保护。不为范围外的浏览器、Diff 或专用预览增加兼容入口。

## 方案

当前 [Project.focusedTab](../../../Bailey/Workspace/Project.swift) 取外层 selected 的内容 ID；`shiftPanel`／[主菜单数字位置](../../../Bailey/App/BaileyApp.swift) 使用 `dock.tabOrder`；[`TabSwitcherController.cycle`](../../../Bailey/UI/Panes/TabSwitcherView.swift) 则使用 `tabsByRecency` 中的每个 `PaneTab`。不能只改一个列表，也不能把组合的最近子成员 UUID 当作组合身份。沿 P1 外层条目提供同一份可选工作标签投影和成员定位：顺序、位置及 MRU 以外层身份去重；现有内容级最近顺序只用于真正需要内容的调用，不复制一份 MRU 状态。

窗口仍只持有分屏、工具位置及必要的外层结构；`Project` 持有当前项目工作成员及其组合排列／选择差异，`PaneTab` 保持唯一内容所有者。混合组合引用窗口的已有工具位置，而不是把工具或另一个项目的 `PaneTab` 再放一份到窗口布局。仅工作成员的组合也只在所属项目存在。另一个项目不存在对应成员时呈现该窗有效工具或其普通 Dock 内容，不空指、不拆掉其他项目的内容。

当前 [Project.closeBatch](../../../Bailey/Workspace/Project.swift) 逐个处理脏标签，允许先同意的标签在后续取消之前已关闭；这不符合组合「一项关闭、取消时整组还在」的验收。复用原生 `WorkspaceDialogs`、保存和关闭逻辑，把「允许关闭」与「移除内容」明确分开。普通多标签批量关闭沿用现有语义；只对一整个组合先做不销毁成员的保存决策，全部通过后一次提交结构变化并退役成员。保存成功可能已经写入，取消不回滚磁盘；不能在保存失败时关掉一部分组合或终止 Shell。

## 任务

<a id="p2-t1"></a>
### P2-T1 接入编辑器和终端的组合、导航、关闭和恢复

1. 沿 [DockWorkspaceModel.swift](../../../Bailey/Workspace/DockWorkspaceModel.swift)、[Project.swift](../../../Bailey/Workspace/Project.swift) 与 [WorkspaceDockView.swift](../../../Bailey/UI/WorkspaceDockView.swift) 的同一事务扩展合法成员。用原项目 `PaneTab` 渲染 `PanelContentView`，按成员稳定身份移动、停放和重挂原生表面，保持 Shell、编辑器、撤销、草稿与滚动。添加第三项、拆出任一项、移走末项都不能复制内容。已打开文件再打开时定位现有成员；Files／Git 浏览仍用现有临时槽，只在有效目标展示，不能覆盖整组或夺走工具焦点。未能安全挂载的内容类型在菜单和拖放两端都拒绝。
2. 把 [BaileyApp.swift](../../../Bailey/App/BaileyApp.swift) 的前后、位置与菜单入口、[TabSwitcherView.swift](../../../Bailey/UI/Panes/TabSwitcherView.swift) 的预览和提交、`Project.shiftPanel` 接到同一个外层候选与选择。含工作成员的组合只出现一次，标题与未保存标记可识别；回到组合恢复最近仍可输入的成员，跨成员切换不生出第二个卡片。保留 MRU 手势冻结、取消与迟到预览失效，按成员渲染卡片时不能让隐藏或已拆出的内容接走按键。内容级保存、查找、编辑器和终端指令都根据当前可见有效成员分发。
3. 让 `WorkspaceWindowModel.closeActivePanelOrWindow`、`closePanel` 和 Dock 右键关闭继续走同一实际关闭链。关闭对象是外层组合作为一个条目，不是当前成员；`关闭其他` 不隐式关闭含工具的组合，显式选中关闭才关闭整组。保存前结束本次原生输入或处理失败；允许关闭的成员按批次保留，待全部决策通过才移除和退役。跨 `await` 复核窗口、项目、组合版本与成员身份，若新增未保存编辑则重新检查，不使用过期的丢弃许可。禁止越权回退到本机、跨窗写入、销毁仍在运行的终端来掩盖失败。
4. 更新 `DockSavedGroup`、[SessionStore.swift](../../../Bailey/Workspace/SessionStore.swift) 和 `makeWindowSnapshot/restore` 的项目级引用处理。工作成员通过保存列表中的真实条目解析，不把运行时身份或后台项目引用写入窗口布局。恢复时过滤不再有效的成员，保留其余组合或还原单项，验证两窗独立、已有快照拒绝边界和正常重启行为。同步 [Dock](../../../docs/features/dock.md)、[会话恢复](../../../docs/features/session-restore.md)、[关闭与恢复](../../../docs/features/windows.md)；旧普通标签仍按原行为。

先为 P1 之上的新增行为补 Red：三成员只产生一个外层候选、导航回到真实成员、拆出不换原生对象，以及「第一项接受关闭、第二项取消或写入失败」仍保留整个组合。用 `NativePaneRetentionIntegrationTests`、`DockWorkspaceTests`、`DockFocusIntegrationTests`、`SessionStoreTests`、`WindowOwnershipIntegrationTests` 验证后才开放工作成员的菜单／拖放入口。

## 阶段验收

在 [P1 的可用环境](plan-p1.md#阶段验收) 上追加如下组合；优先真实临时文件、独立终端及可控后端。测试成功需断言原生对象、会话与磁盘的最终结果，而不是只查标志位。

| 条件 | 最终结果 |
| --- | --- |
| 纯工具、仅工作与混合组合；两项、三项及更多；第一／中间／末项拆出；全展开、部分收起 | 标签数、成员身份、展开边界、选中、选区、正文和无障碍目标准确。撤销、草稿、终端会话保持原状，非支持内容仍走正常 Dock 路径。 |
| 前后、数字位置、自定义快捷键、MRU 预览确认／取消、活动项目或布局临时变化 | 相同外层身份在工作候选中只出现一次；纯工具不列出；确认只进当前窗口可见成员，取消不动输入、顺序和内容。另测左右／上下间切换和正文视图重新挂载。 |
| 干净、单个或多个脏编辑器、正在保存、输入法未提交、原生输入拒绝、选择保存／丢弃／取消、保存失败或提示期间再次变脏、后台成员或另窗冒出 | 独立文件写入按既有合法后端和内容身份发生；同一组合不部分关闭，终端只有在全部接受后才结束。显式右键、系统 `⌘W`、悬停关闭和取消选择临时上下文各自走正确目标。原普通批量关闭与项目／窗口关闭保护不退化。 |
| 运行中的 Shell、同路径跨后端、本地与受控 SSH 错误／断开、两项目两窗口、包含失效文件引用的快照及实际重启 | 内容和连接不串用，远端写不落本地；恢复保留有效成员及比例，无效成员不会换到错文件或接走已失效焦点。终端重启按现有契约恢复新 Shell／历史，而非复活旧进程。 |

按 [Makefile 入口](../../../docs/testing.md#本地运行) 执行对应宿主类和正式 `make test`／`make build`；在隔离 App 定点验证真实编辑器键入、活动终端、原生关闭提示与重启。实测前不改用户目录、不使用未授权 SSH 主机或正式 App 快照。安全可行条件全部执行；任何缺口逐项记录原因、替代证据与是否阻塞验收。

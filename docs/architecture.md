# 架构

本页负责 Bailey 的分层、装配、状态所有权和目录边界。所有者、依赖方向或文件归属改变时同步更新；
功能内部契约见[功能文档](README.md#功能文档)，编码约定见 [standards.md](standards.md)。

## 平台范围

当前开发与验收只面向 Apple Silicon、macOS 15.6 及以后版本，先保证桌面工作区的正确性、
交互与可维护性。iOS、iPadOS 与 visionOS 暂缓；重新启动需明确产品目标、执行后端和验收环境，
不因历史讨论自动纳入当前重构。

保留 SwiftUI `App`／`Scene`／`WindowGroup` 与 AppKit、TextKit、Ghostty、WebKit 的现有分工。
`NSWindow` 和原生输入桥接不是需要消灭的架构缺陷；只收拢职责，不为未开发的平台增加协议、条件编译、
窗口包装、依赖或备用实现。

## 分层

Bailey 自有 SwiftUI 状态采用 **MVVM + Observation**。
分层是职责，不是强制把全仓拆成 `Models/`、`Views/`、`ViewModels/` 三个目录。

| 层次 | 拥有什么 | 不应承担什么 |
| --- | --- | --- |
| Model | 领域值、身份、不变量与纯转换 | SwiftUI/AppKit/Combine、界面操作或文件与网络 IO |
| ViewModel | 可观察展示状态、用户动作、业务编排与异步任务 | 构建 View、弹原生对话框或直接执行底层 IO |
| View | 布局、显示、绑定、焦点、临时输入与交互转发 | 业务规则、Git 命令或文件与网络访问 |
| Service / Backend | 文件、Git、SSH、持久化及系统副作用 | 复制展示状态、决定无关窗口的交互 |

依赖通常为 `View → ViewModel → Service → Model`，各层可以读取纯 Model。环境事实由拥有者传入；
耗时效果通过后端执行。`WorkspaceBackend` 是本机与 SSH 的真实多实现边界，
协议用于这种实际替换或测试边界，不为每个具体类型制造接口。
本机 Git、工作区与 SSH 客户端命令复用一个非阻塞进程管道所有者，
在同一 `poll` 循环写 stdin、读取 stdout/stderr，并于直接子进程退出后收完已缓冲字节；
进程已退出时，`poll` 暂无就绪事件仍须非阻塞排空输出，不能将退出码 0 和空输出误判为有效结果。
不等待后代进程关闭继承的管道，也不另起 stdin 写入线程。
输出预算、超时、取消由同一所有者执行并回收到真正的子进程，
不得只用展示代次丢弃旧结果。
子进程在 stdin 写完前退出时必须报告未完成输入；取消或超时只终止本次子进程，不结束用户终端或共享 SSH master。
取消某条 SSH 命令不代表共享连接断线。

## 模块化与依赖

模块是有明确职责、状态所有者和协作入口的业务边界，
**不是 Manager、Coordinator、Protocol、文件或 Swift Package 的数量**。
MVVM 只描述层次，不能替代领域依赖约束。以下是改动必须守住的方向，**不是声称现有代码已经达成**。

- **领域内聚**：Files、Git、Editor、Terminal、Browser 与 Remote 各自维护内部规则和效果。
  跨领域只传完成当前动作所需的身份、数据或回调，不依赖对方的私有控件结构。
- **装配与调用分开**：App／窗口入口创建并连接协作者；业务动作通过明确入口调用所属领域。
  协调者可以转发动作、组织保存和关闭流程，但不吸收目录导航、文本编辑、Git 命令或具体控件识别规则。
- **生命周期分开**：应用级负责跨窗口注册、外部请求路由、整体恢复和退出协调；
  窗口级负责停靠布局、Space 分组、项目集合和活动工作区；标签工作区负责标签与组内排列；内容负责文档、网页或会话。
  应用级可汇集各窗口结果，但不建立第二份可写项目或内容状态。
- **规则只有一个所有者**：在拥有失效不变量的最小公共位置维护规则。
  跨组件明确传递“浏览、展开、打开、激活、聚焦、恢复”等必要意图，不能让下游根据 selected、
  hover 或窗口标题猜测。列表游标、目录展开、文档选区等局部状态不为集中管理而上收。
- **原生细节留在呈现边界**：控件适配可以处理 AppKit 响应者、field editor、挂载及可见性；
  工作区策略只使用其报告的身份、能力和结果，不逐个识别控件类或依赖屏幕几何猜测业务归属。
  拖放命中和原生输入协议确需的几何保留在原职责内。
- **依赖按需暴露**：优先现有类型、方法、值和闭包；只在真实多实现或替换边界使用协议。
  不要以模块化为由新增服务定位器、全局事件总线、万能上下文、镜像状态或一层层只转发的 Manager。

拆分前后必须说清：**原状态真源 → 新的唯一所有者 → 被删除的反向依赖／重复决策 → 最终用户结果**。
如果只是拆 extension、搬目录、换名字或新增一层只转发的协议／协调者，却没有减少依赖和状态重复，
就不是职责重构。Zed 的 GPUI、Entity 和多 Crate 是另一套运行时实现；
Bailey 复用 SwiftUI Observation、AppKit、现有 Dock/Tab 与后端，不机械移植。

## 唯一所有者

| 生命周期 | 当前所有者 | 必须保持的边界 |
| --- | --- | --- |
| 应用 | `BaileyApp`、`BaileyApplicationDelegate.workspace: WorkspaceApplication` | 唯一注册已存在的窗口、协调 Finder 路由、快照认领、保存与退出；不复制项目状态 |
| 窗口 | `WindowRootView` 的 `WorkspaceWindowModel` | 每窗独立拥有布局、项目与动作、原生宿主；菜单不能操作后台窗口 |
| Git 面板展示 | `ContentView` 持有 `GitStatusModel` | 跟随当前项目与机器身份，不因一次失败丢弃有效展示 |
| 标签工作区 | `TabWorkspace`（窗口自有或项目） | 持有标签、组内排列和选择；有无项目均走同一 Dock 交互 |
| 项目范围 | `Project` | 持有固定目录、连接身份、文件树和 Git 折叠；不会为了窗口标签而创建 |
| 标签内容 | `PaneTab` 及其 `TerminalSession`、`FileTab`、`DiffTab`、`BrowserTab` | 每个标签只有一份内容，原生对象随内容生存 |
| 设置与主题 | `AppSettings`、`Theme` | 应用级共享状态是唯一来源；[设置页面](features/settings.md#设置界面)按职责装配，不再缓存另一份偏好 |
| 长期隧道 | `TunnelManager` | 独立于某个终端或浏览器标签 |

表中类型是当前实现，不是永久名称。
应用与窗口分别拥有真实生命周期，不再由单窗类型的可变静态状态充当全局注册表；
命名随真实职责调整，不另建并行状态容器。

**现状：** `WorkspaceApplication` 由 delegate 持有，负责窗口登记、Finder 队列、恢复认领、
合并快照保存、通知与 SSH 会话定位及应用退出。
`WorkspaceWindowModel` 保留单窗布局、项目、选择、焦点与原生宿主。
`DockWindowLayout` 持有该窗口唯一的分屏树和 Files／Git 工具位置。
窗口和项目的 `TabWorkspace` 各自拥有普通标签和组内排列，包括各自的设置和插件中心。
`PaneTab` 持有内容及其展示状态，不复制应用偏好。
创建 SwiftUI View 的中间对象不会登记或提前认领窗口。
窗口附着、首窗请求和外部队列的执行边界见[窗口入口](features/windows.md)；
恢复快照由[会话恢复](features/session-restore.md)维护。

**领域接入：** Project 的 Files 同步只接收调用者提供的当前目标许可，
GitStatusModel 接收选中的 Project 和项目仍有效的检查；窗口在 `syncGitStatus` 接入点提供事实，
异步请求仍由 Git 的代次和 `PanelContext.Identity` 校验。
命令完成只通知独立 Git 观察节点，不重算工作区根或终端停车清单。
Files／Git 不再持有完整窗口模型，也不复制项目选择。

## 入口与数据流

`BaileyApp` 声明主 `WindowGroup`；App delegate 提前持有应用所有者。
`WindowRootView` 用 `@State` 持有单窗模型，在实际进入场景或附着原生窗口时向应用登记；
`ContentView` 接收该模型，
菜单仍通过 `.focusedSceneValue(\.baileyManager, manager)`／`@FocusedValue` 定位前台窗口。

用户动作先表达**必要的目标与意图**，由对应所有者执行业务操作、窗口交接或局部输入；
不是把可观察状态变化当作操作命令。领域动作经所属 Model／ViewModel 到达本机或 SSH 后端。
异步结果回写前再次核对项目、机器、连接、路径与请求代次；失败留在原目标，不回退到本机同名路径。
最终文件字节、Git index/HEAD、原生视图内容或真实第一响应者才是结果，不以事件派发替代。

## 焦点协调边界

展开、选中、悬停、展示、激活与真实焦点是不同的状态，只能由明确的动作联动。
`WorkspaceWindowModel` 协调跨组件的输入交接、取消与恢复，不持有一份活动组、列表游标或编辑器选区。
组件负责挂载、申请或报告原生焦点；不设全局焦点管理器，也不保留被替代的决策路径。

| 事实或意图 | 唯一真源／归属 | 不能误认为 |
| --- | --- | --- |
| 目录／图谱展开 | Files／Git 对应数据或局部展示状态 | 行选中或键盘焦点 |
| 行选择、游标与悬停 | 各列表独立 Selection、Focus；Hover 为视图短暂状态 | 已打开文件、当前命令目标 |
| 每组正在展示的外层标签 | `DockGroup.selected` | 活动组或输入目标 |
| 多选与范围锚点 | `DockWorkspaceModel` 按组维护；单项由展示项派生 | 最近工作标签或恢复布局 |
| 当前活动组与成员 | `DockWorkspaceModel.activeGroupID`／`activeMember` | 组内所有可见内容、当前第一响应者 |
| 最近工作标签 | `TabWorkspace.selectedTabID` | 当前命令目标 |
| 浏览／打开／激活意图 | 用户动作及显式调用参数 | 仅凭选中或展示变化自动推导出的行为 |
| 当前接收键盘 | 前台 key window 的 `firstResponder` 与原生控件实际输入反馈 | 后台窗口残留的 responder、`TabWorkspace.focusedContent` 或视觉描边 |

`TabWorkspace.focusedContent` 从活动成员解析命令目标。标签栏和工作标签命令共用 `DockWorkspaceModel.select`，
但保留动作意图：普通点击已活动的组合与数字键直达工作成员不是同一个动作。
Files 跟随活动文件更新游标与选区时，核对项目和机器，不交接原生输入。

**正文命中。** 普通分组和叠放共用每窗一个点击入口，以绘制所用的分屏及叠放几何命中按下位置。
AppKit 先处理原生事件，再确认窗口、项目和成员仍有效后交付；不等控件可能消耗的松键，也不靠下一次按键补认。
窗口开始实时缩放时撤销待交付点击。不能用可能覆盖整窗的 `visibleRect` 让各组自行认领同一次按下。

**自动聚焦。** 原生宿主经 `DockInputScope` 按当前窗口、项目、分组及活动成员核对许可。
只有前台键窗口的有效可见控件能接收自动请求；挂载、延迟执行或恢复时重新核对。
Files／Git 的原生树挂载后向窗口登记弱引用，不能遍历整窗或靠位置猜出该恢复哪棵树。
判断已有响应者是否属于已知区域时，共享 field editor 以实际输入控件为准，
但不把 field editor 本身作为稳定恢复目标。命中用可见范围与控件边界的交集，
不把整窗宿主或已停车的终端当成正文。

**临时输入。** 查找、行内编辑、浏览器地址栏与网页、Git Changes／Graph 的局部焦点仍由各组件处理。
设置和插件中心走普通标签的展示和正文命中；Sheet 和 Popover 沿用系统生命周期。
命令面板声明接管后，底层即使在搜索框就绪前也不能抢回。
只恢复仍有效的目标；关闭、隐藏、停车、切项目或更新的交接使旧请求失效。
已发出请求不等于已取得焦点，不用轮询取代挂载和归属检查，也不删除必要的 AppKit 生命周期检查。

目标只携带必要的窗口、项目、组和内容身份；工具不强造标签 ID，不用全局路径或裸 `NSView` 代替业务归属。
系统菜单的路径动作弱持有项目和文件，执行时确认其仍属当前目标。
用户操作见 [Dock](features/dock.md)；临时输入的具体恢复见[命令面板](features/command-palette.md)
与[查找](features/find.md)。

## 原生表面与生命周期

SwiftUI 负责外层布局，Ghostty 负责终端，Apple NSTextView/TextKit 2 负责文件和 Diff。
浏览器和隔离的 HTML 文件预览共用 WebKit 页面挂载与输入桥接；
编辑器内的网页由 `FileTab` 持有，在主动切换后执行脚本，不继承普通浏览器的网络或数据存储权限。
Markdown 的不可变语义结果同样由 `FileTab` 按实际消费者持有，见[阅读预览](features/markdown-preview.md#源码定位与滚动同步)。
标签内容拥有相应原生对象；
切换项目、停靠、重挂载只移动它们，不重建 Shell、WebView、编辑器或撤销栈。

`DockNode` 是外层布局真源。组合条目以稳定 ID 归属现有 Dock 组；其成员排列属于正文，
不再创建一套 Dock 树或内部标签栏。外层标签展示、成员可见与原生输入分别判断。
窗口关闭、项目关闭和应用退出都要先处理未保存内容；视图的临时消失不能成为结束后台任务的理由。
真关闭后由 `Project.terminateAll` 退役标签内容并清空项目状态；临时重挂载不执行退役。
原生关闭通知与快照分别见[窗口入口](features/windows.md)、[会话恢复](features/session-restore.md)；
正文清理与失败保护见[原生编辑器](features/editor.md#文档退役)、[文件保存](features/file-saving.md)。

## Observation 与事件

可观察 ViewModel 使用 `@Observable`。由 View 拥有生命周期的对象用 `@State`，
需要双向绑定时用 `@Bindable`，只读则直接传入对象；局部输入和动画仍使用局部状态。
协作者和不应触发重绘的缓存按实际依赖使用 `@ObservationIgnored`。

**属性观察不是事件总线。** 设置变化、文件自动保存和窗口快照使用当前语义触发，
不恢复旧 `objectWillChange` 发布级联。`TunnelManager.$tunnels/$states` 仍供原生 `NSTableView` 刷新，
WebKit 的 KVO 仍承担平台桥接；这些必要事件不应为了“全部 Observation”被删除。

新增 `NSHostingView` 或窗口时核对依赖注入和事件订阅的建立、取消。
编译成功不能证明注入站点、变化传播和原生效果正确。

## 目录

| 目录 | 负责内容 |
| --- | --- |
| `Bailey/App/` | App、设置、主题与应用入口 |
| `Bailey/Workspace/` | 项目、标签、窗口、布局和工作区后端 |
| `Bailey/Files/`、`Editor/`、`Git/`、`Terminal/`、`Browser/`、`Remote/` | 各业务领域的状态、效果及界面 |
| `Bailey/UI/` | 窗口布局、面板外壳和共享交互组件 |
| `Bailey/Shared/` | 跨功能共享表达，包括 Files/Git 共用树 |
| `Bailey/Resources/` | 本地化、字体、图标与应用资源 |
| `BaileyTests/` | 按领域组织的宿主 XCTest：逻辑、真实 IO 与原生组件 |
| `BaileyUITests/` | 独立完整 App UI Test：真实菜单、键鼠、跨窗与用户结果 |
| `scripts/`、`shell-integration/` | 资源生成和 Shell 集成 |
| `Vendor/` | 确实需要随仓库维护的第三方源码 |

领域内按真实复杂度细分职责；小功能保持扁平。
不为目录整齐拆 Xcode target、增加内部 SwiftPM 包或搬迁无关文件。
测试目录的实际规则见 [testing.md](testing.md#测试目录与入口)。

只有明确的独立复用、依赖隔离或有测量支持的构建收益，才另行评估编译模块。
当前职责重构沿用既有 Xcode 工程和 XCTest 目标，不预建跨平台包。

## 重构规则

沿**真实入口 → 状态真源 → 明确动作意图 → 目标所有者 → 原生或数据最终副作用**逐段迁移。
每段独立完成接入、回归、文档同步及旧策略删除；不能先新建全局焦点协调器、长期并行新旧实现，
或把所有组件堆在一个不可独立验收的任务。新增类型／状态／协议必须指出它取代了什么、减少了哪条依赖、
为什么现有结构不够；没有证据就不引入。

纯架构重构不得改变 UI/UX。同一环境下对照布局、样式、动效、文案、点击、拖拽、键盘、焦点、
滚动及无障碍；原有交互缺陷另案处理。验证方法见 [testing.md](testing.md)，视觉约束见 [ui.md](ui.md)。

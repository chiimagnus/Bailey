# P3：整合与长会话验收

将前两阶段的局部收益落实到真实长期工作区，定位剩余无关更新和生命周期热点，
证明性能改善没有以其他模块退化为代价。P3-T2 在 P1、P2 及 P3-T1 核销后执行。

## 任务

<a id="p3-t1"></a>
### P3-T1 消除实测的无关 SwiftUI 更新和后台工作

从 `Bailey/UI/ContentView.swift`、`WorkspaceDockView.swift`、`Bailey/Workspace/WorkspaceWindowModel.swift`、
`Project.swift`、`DockWorkspaceModel.swift` 出发，沿 Observation 的实际依赖与原生挂载路径定位
输入、选区、hover、焦点、状态栏刷新、文件事件或窗口 resize 引起的无关 View body、布局与后台任务。
检查 Files／Git 的共享行、命令菜单、标签和窗口级状态，结合 Time Profiler、SwiftUI Instruments 与必要的计数，
区别 SwiftUI 重算、AppKit 排版、Git/SSH IO 和系统服务，不按代码行数判断性能。

只收窄已证实的错误观察范围、复用未变的派生状态或合并重复事件；短 UI 变更保持同步，
耗时任务由真实所有者取消并保证结果身份。保留现有项目／窗口／标签状态真源、原生菜单、拖动、
基础无障碍和可见分屏，不增加全局观察器、镜像状态、通用线程池或事件总线。
若观测到系统 XPC 服务（例如 `SetStoreUpdateService`）重复连接，只有能追到 Bailey 自有触发链且证实
造成可观 CPU、唤醒或延迟时才修复应用侧根因；不停止 Apple 服务、不增添无关私有权限，不将系统日志当作性能缺陷。

验证：按实际修改入口选用 `DockWorkspaceTests`、`DockFocusIntegrationTests`、`WindowOwnershipIntegrationTests`、
`FileTreeTests`、`GitPanelVisibilityTests` 和 `WorkspaceDockUITests`／`WorkspaceWindowsUITests`；
对同一真实操作记录重算／布局／查询次数与主线程耗时，确认无视觉变化、菜单和焦点行为不变。
仅在所有权／更新规则实际改变时更新 [架构](../../../docs/architecture.md)、[UI](../../../docs/ui.md) 和相关功能页。

<a id="p3-t2"></a>
### P3-T2 完成长会话、资源释放和完整 Release 前后对照

沿 `WorkspaceApplication` → `WorkspaceWindowModel` → `Project` → `PaneTab` 的关闭与切换路径，
结合 `FileTab.retireNativeEditor`、`DiffTab.retireContent`、Git 非活动仓库缓存、Files 目录缓存、
WebKit、Ghostty、媒体和各类预览所有者，确认独占任务、原生对象及临时文件实际释放。
现有 Git 非活动缓存为四个仓库、五万条记录，离开仓库保留最多两页历史；Files 折叠目录已有预算，
不要重新实现缓存限额或无条件清空有用缓存。关闭终端仅结束其明确会话；共享 SSH master 与隧道不能因普通取消被结束。

在既有压力用例基础上进行完整 App 长会话。复用 `GitPanelVisibilityTests` 的 20 个项目／200 编辑器／
100,000 项资源变更／10,020 提交、500 次操作用例及 `NativePaneRetentionIntegrationTests` 的七种格式开闭、
大文件关闭和原生资源释放用例。用独立 GUI 配置和临时项目复验完整工作流；
记录冷启动、加载、切换、编辑、缩放、滚动、全部关闭后的时间与资源，重复多轮而非仅执行一次峰值测量。
在前台静置、后台静置、持续终端输出、SSH 稳态、文件事件风暴和多标签恢复下，
分别记录 60 秒稳定 CPU 时间、唤醒及 IO、5 分钟稳态趋势；冷启动至少 5 次，
普通热操作至少 30 次。把实际帧间隔、交互延迟、工作完成、任务收敛和关闭后内存分开记录。
同时观察正常终端任务、内置浏览器、Markdown／HTML／SVG／图片／GIF／CSV／音视频预览的混合场景，
区分 App 主进程、系统关联进程和用户 CLI 自身消耗。保留正常的可见工作及用户会话。

以 `footprint`／`vmmap`／`heap`／Allocations 追踪实际保留对象、分配器空闲页／碎片、IOSurface、
框架可回收内存；用 CPU 时间、唤醒、任务及子进程数判断持续无效工作。
此前 Debug 短会话约 213 MiB、空闲 CPU 0–0.1%、普通 malloc 碎片率约 15%，
与此前长会话约 502 MiB、约 78% 碎片率的采样负载不同，不能作为直接前后对照或硬阈值。
非对象堆分配也不能直接等同泄漏。先定位可重复增长或峰值来源，只修改有明确所有权与因果证据的路径；
不调用强制内存回收、不反复重启 App 来制造较低数字。

验收时使用同一版本配置的基线与候选 Release，区分两阶段本计划收益与已合并的语法优化；
分别报告冷、热、稳态、关闭后及多轮趋势；逐项汇总 P1、P2 的真实用户路径与模块基准，
CPU／IO／峰值内存至少有已定位热点的可复现改善，
无关路径无显著退化，独占资源不再无界积累。若新增发现超出本计划改动范围，按真实收益决定是否调整所属任务，
不新造常驻诊断系统。结果存入本 Feature 的阶段证据，长期测量方法变化同步 [性能与内存](../../../docs/testing-performance.md)。

## 阶段验收

复用 P1／P2 的正确性、性能与隔离判据；基线、候选的构建版本、设备、OS、字体、窗口布局和夹具保持一致。
除任务中指定的压力用例外，覆盖默认与非默认设置、当前和最低支持的 macOS（可获得环境）、
单／多窗口、单／多项目、1／24／200 标签、短／长会话、前后台、反复关闭／重开及恢复；
本机和获授权远端、连接中断及重连、只读和保存冲突、活动终端及预览混合使用。
逐项核对最大可行组合；不占用其他代理正在执行的 Dev GUI 或共享测试锁，不关闭用户已有会话。

使用现有 Makefile：受影响宿主 `make test CONFIGURATION=Release ONLY_TESTING="..."`，
必要完整 App `make test:ui ONLY_TESTING="..."`（替换为实际 XCTest selector），
完整 `make test CONFIGURATION=Release` 与 `make build:release`；仓库规定的其它构建、签名和测试一并完成。
长会话宿主使用现有 `BAILEY_WORKSPACE_LONG_SESSION=1 TEST_RUNNER_BAILEY_WORKSPACE_LONG_SESSION=1 make test`
及 `BaileyTests/GitPanelVisibilityTests/testTwentyProjectsWithTwoHundredMountedSourceEditorsAndRepeatedResourceRelease` 选择器，
完整 GUI 仍另测，不用宿主内存或一次 `leaks` 替代。
核对实际退出码、失败和跳过；不可获得的 OS／远端／硬件条件逐项记录阻塞、替代证据、影响及补验办法，
必要条件未核销不得给出无保留 Go。成功后按仓库规则安装经验证的 App；不擅自终止用户任务。

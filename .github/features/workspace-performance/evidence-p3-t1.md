# P3-T1 与交互无关的 SwiftUI 更新

基线 ff971b1a。沿真实 ContentView → WorkspaceDockView／DockWorkspaceModel、停放原生 Ghostty Surface、
Project.panelRefreshKey、WindowModel.syncGitStatus 及 GitStatusModel 的当前项目检查追踪。
此前 616df364 已保证已停放的 surface 不重绑；78a8c5a2 已收窄 Dock 几何字段，不重复改。

使用独立签名 Dev、临时 HOME、无持久化 WorkspaceApplication、禁止使用外部鼠标/键盘和 XCTest 自动化，
直接挂载真正的 AppKit NSHostingView/ContentView 和生产回调。两项目、202 标签，其中两个真实终端。
没有采集用户窗口、偏好或进程。诊断仅在 .build/workspace-p3t1，提交不含诊断或入口。

旧观察把 Project.commandCompletionSequence 读在整个窗口根，
30 次现有 terminal-to-project 回调令 ContentView 30 次重算，终端停车列表 30 次无关投影（Debug 约 4.48ms），
但真正停放容器仅发生一次重复 mount，未重启终端、未把视图重算当成重新建终端。30 次直接改 viewport 无此路径，
不把命令完成的失配误归因于窗口拉宽。

只把 Git 同步原有触发移到独立零尺寸 SwiftUI 叶节点，不加后台任务、缓存、镜像状态。
候选 Debug：同样 30 次回调实际触发 30 次 Git 同步，窗口根和停车投影均为 0；
切文件、回终端和两次换项目真实 Native View 上重新附着都符合预期，初次 Git 同步正常。
此测试是实际原生组件和信号交接，不等于外部用户点击或完整原生 UIXCTest。

## 同配置签名 Release

两版实际跑出完全相同的 2 项目/202 标签、原生实体检查和流程。Git 同步 30→30；
命令完成期间工作区根 30→0、停车列表 30→0、原生 mount 1→0。该投影合计 2.111ms→未执行。
窗尺寸变化 30 次，两版均没有触发这三个计数。选文件/回终端、两个项目互换时两版仍重新附着原来的终端视图，
项目切换 Git 同步都是 2，不影响有用的更新。初始 Git 同步两版均 1 次。
两版额外直接向隔离 PTY 发送的非前台命令都未产生文件或完成信号；不声称真正前台 shell 键鼠或速度已验。
真实终端交互另见 P2-T6 和下列复验。

## 真实 Dev 与 Instruments

`Test-Bailey-UI-2026.12.02_10-28-37-+0800.xcresult`，实际 3/3、退出 0：
30 次真实 Dock 切换均更新 Files 的唯一选中行并保持两份磁盘原字节；真正 PTY 两次执行，跨文件与查找仍为同一个 Shell PID；
实际两个窗口中系统 Panel 菜单只处理当前键窗。两条输入隔离微调单独提交 `fee251f9`。
Dock 计时中位 3.103s、P95 3.429s 包含 XCTest 的操作合成、等待空闲和 AX 查询，不作为 App 自身耗时或前后差。

对真实 PTY 场景的唯一隔离 Dev PID 单独记录 12 秒 SwiftUI Instruments，
导出 323 条 SwiftUI 视图体更新类型记录和 25,141 个 Time Profile 采样记录。
此 trace 混合启动、键入、切换等事件，不作为单一命令完成的旧／新对照；
该因果计数沿用上述同配置两版的原生组件对照。未对其他 App 进程取样或改变系统设置。

`Test-Bailey-2026.12.02_10-36-32-+0800.xcresult` 的本任务子集独立核对：
DockFocus 5/5、DockWorkspace 46/46、WindowOwnership 2/2，合计 53/53。
同结果包的预览验收存在另外三项失败，不把整包写成通过；这些路径单独归因和复验。

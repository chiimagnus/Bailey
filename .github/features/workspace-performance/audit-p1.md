# P1｜阶段审查

审查对象：[P1 实施计划](plan-p1.md)。
实时任务状态以 `todo.toml` 为准。

## 结论

- **结果**：No-Go（完整阶段的跨环境矩阵）；本轮 P1-T6 的实机门槛通过。
- **依据**：六项实现、单项宿主与必要原生 App 已核对。P1-T6 补完真实 Windows/Msys2 双 PTY、失联恢复及监听所有权；Darwin loopback 保留。未执行同时跨多机器、整机断网、前后台 GUI 或其他设备的所有组合。

## 任务与改动

- **P1-T1 合并 Git 完整刷新中的重复状态扫描**：`c4a4c152`，`GitStatusModel` 合并状态与忽略查询保留逐行真实状态，相关文档、回归和真实 Git 数据对照见 [证据](evidence-p1-t1.md)。
- **P1-T2 让 Command Palette 搜索结果与选区共享同一快照**：`8aa5e58b`，`CommandPaletteView` 只在查询/索引身份变化时后台排名，键鼠执行同一已显示快照；[真实键盘与输入证据](evidence-p1-t2.md)。
- **P1-T3 降低 Files 文件事件与树投影的重复工作**：`e2c7c0fd`，`FileTreeModel` 合并 FSEvents 路径并离开主 actor 规划刷新；[真实文件和两条 App 入口](evidence-p1-t3.md)。
- **P1-T4 收敛 Git 刷新的附加查询与其他 Worktree 扫描**：`23d56473`，`GitStatusModel` 仅从其它 Worktree 查询移除未消费的 upstream 统计；[真实多 worktree 和 Diff](evidence-p1-t4.md)。
- **P1-T5 让窗口快照与终端历史只在有效变化时写入**：`feeaf5e9`，`WorkspaceApplication`、`SessionStore` 和原生终端导出移除重复写入并保护退出；[磁盘、恢复及终版真实 UI](evidence-p1-t5.md)。
- **P1-T6 降低 SSH 多会话的重复探测与网络往返**：`864c2fe4`，`TerminalSession` 和 `RemoteConnection` 保留各自 socket 并去掉重复本地 probe；[受控、Darwin 与 Windows 真实 SSH](evidence-p1-t6.md)。

## 发现项

## 发现 F-02

- 任务：`P1-T5`
- 严重级别：`Medium`
- 状态：`Resolved`
- 位置：`BaileyTests/Workspace/WindowOwnershipIntegrationTests.swift:1659`
- 摘要：`大规模合并宿主回归中的旧关闭窗口测试没有生产持久化所有权，且读取磁盘前未等待写入完成。`
- 风险：`测试没有经过实际保存入口，错误地将缺失快照归咎于新 Graph 或数据关闭顺序。`
- 预期修复：`使用专有持久化 owner，等待同一发布步骤与异步清理，保留原生窗口、文件字节与磁盘快照断言。`
- 验证：`官方 Release 定向执行原用例，确认窗口 A 关闭后真实磁盘只含窗口 B，清理后再恢复测试存储。`
- 解决证据：`独立提交 6e5ba87ddd0a63bf4b6972de8f823c71435beb55；.build/workspace-p1-crosslane-window-green.log 官方 Release 实际 1/1，真实关闭 A 后 B 的磁盘快照和编辑器持续存在。`


## 发现 F-01

- 任务：`P1-T6`
- 严重级别：`High`
- 状态：`Resolved`
- 位置：`Bailey/Remote/RemoteCommands.swift:119`
- 摘要：`真实 MSYS 交互 SSH 的 cwd、跨机 RTT、实际断网与重连未测；专用别名应待独占窗口。`
- 风险：`不能证明目标系统的 shell 发现和失联体验，不得以本机模拟或 Darwin loopback 宣告实网。`
- 预期修复：`只在显式获准 Unix/Windows 主机用独立 master 和临时项目复验；同时保留已通过的本机用例，独立本机优化不依赖该环境。`
- 验证：`以明确配置的 BAILEY_P4_TEST_SSH_HOST 执行计划目标与实际多终端操作；要记录 cwd、样本远端 RTT、断线与清理。`
- 解决证据：`598874e5 真实 Windows/MSYS 双 PTY，Release Test-Bailey-2026.12.02_16-37-05-+0800（5/5），及 Release 16-35-00（4/4）；两条 cwd、专属进程不应答后恢复及清理。未模拟整个网络或其他主机。`


## 验证与未覆盖

- 各任务证据页保留实测命令、结果包、专项签名及被条件跳过项；最终合并宿主回归另追加实际报告。
- 本机真正覆盖文件事件、Git 文件及多工作树、命令面板原生键盘、窗关闭与真实回放、权限失败和写盘恢复、SSH 真实 loopback。
- 实际 MSYS 两个交互终端各自自动 cwd、自有进程暂停后的两次超时和恢复已验；Darwin loopback 实际鉴权与读写已验。
  两系统分别验证。没有通过关闭真实网络/设置，或并发连接其它主机来放行完整阶段。
- 无独立 JSON 堆采样；P1-T5 证据分开报实际文件字节、主 actor 构造与总恢复时间，不将其换算成堆分配。
- 功能文档随对应提交同步。保留 Git、FileTree、SSH 后端行为，不重建内容所有者和独立缓存层。


### 收口组合验证

去掉临时测量代码后的 P1/P2 本机 Release 组合实际发现 394 项、通过 384、条件跳过 9、失败 1。
失败已确认是老测试的持久化 owner 与完成时机契约错误，不是生产保存失效；
同配置真实双窗用例定向 1/1，通过后以 `6e5ba87d` 独立提交测试修正。
保留原组合报告，并不将其改称单次零失败。

- 组合测试证据：`Test-Bailey-2026.12.02_02-16-40-+0800.xcresult`。
- 原生关闭 A 后，B 窗口与原 NSTextView 仍存在，等待原子发布并从持久存储确认只有 B 的项目，
  两个真实原始文件未变化。实际 App 由唯一 delegate owner 接收原生关闭；普通退出等待全部在途提交。
- 九条跳过：三条跨卷夹具未挂载，一条真实 Windows Project Index 未提供授权主机；
  四个按环境启用的容量／活动基准已分别在 P1-T1/T3/T4/T5 证据中实际测量；
  二十项目、二百真实编辑器的长会话属于计划 P3，不能借此组合报告冒充通过。

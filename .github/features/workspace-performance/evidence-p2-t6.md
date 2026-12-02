# P2-T6：真实可见的终端缩略图

基线 6466b602。Dock 的 TerminalParkingContainerView 已关闭隐藏 Ghostty drawable pool，
仍附着真实表面、进程、PTY 和命令事件。从 616df364 开始不重复停车；不删除这一能力。
既有 Ctrl-Tab 菜单、Control 释放、Escape、窗口／项目退出以及本机／远端 Shell 身份不由缩略图改变。

TabSwitcherController 原来在每个手势开始遍历整个项目的 TerminalSession，不核对 LazyVGrid 当前视口。
尽管每项有 Task.yield，Ghostty 的同步终端屏幕导出、校验、文件读取和 ANSI 整理全在主 actor。
旧卡片接受整个文本字典，已全局捕获的字符串跨手势保留。先量 1、10、50 个本机真实 Shell
（一个 500 行真实历史，ANSI 实际输出，独立 HOME，未接触用户 App 或剪贴板），再只改变确有代价的路径。
比较源文件和实际空闲、首卡、完成、CPU、GPU 与图形变动；不将 app 级内核图形台账误报为单一 IOSurface 实测。
Xcode macOS SDK 声明 onScrollTargetVisibilityChange 自 15.0，低于本项目最低 15.6。
libghostty-spm 同值 setDisplayVisible 仍转发 occlusion，但非真切换时不会触发 drawable pool 恢复；
未量到用户可见重复成本前不另动 TerminalHostView。

## Release 基线（真实 Ghostty 原生宿主）

Test-Bailey-2026.12.02_04-53-50-+0800.xcresult，性能测试 1 项通过；新行为测试按预期 Red，
原因仅有视口外会话意外已读取、Escape 后旧文本仍保留、下次打开又取了视口外会话。
旧版真实 ANSI 文本和 TUI 布局内容依旧匹配，不能以缓存释放掩盖终端画面破坏。

| 已打开真实 Shell | 捕获次数 | 主线程导出、读取与清洗合计 | 第一张内容 | 最后一张内容 | App CPU 此段 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 2.80ms | 19.93ms | 19.93ms | 35.24ms |
| 10 | 10 | 6.86ms | 30.10ms | 53.85ms | 63.56ms |
| 50 | 50 | 25.29ms | 45.78ms | 166.51ms | 176.46ms |

CPU 包含同一固定 160ms 静默确认窗；开关 Chrome、First/Last 和采样窗口分开。
50 时 physical footprint 254.38→258.58MB，本进程图形台账 1.02MB；
其 CPU/唤醒包含 WebKit 与 Shell 更新交接，GPU 计数增量 0，不等同实际应用场景 GPU 全部成本。
版本间 Release 环境一致，不把实验单次耗时当作 p95 或系统上限。

## 候选与匹配对照

视口 ID 来自实际原生滚动内容，LazyVGrid 预生成的卡片不算。只让一个请求进入 Ghostty 导出；
后台沿已打开的描述符读最多 128KiB，ANSI 和行裁剪规则保持。取消清空暂存文本和剩余需求，
迟到结果不可写回；下一次手势从当时的屏幕重新读取。没有额外缓存层或修改 Ghostty 隐藏渲染策略。

Test-Bailey-2026.12.02_04-57-32-+0800.xcresult 实际 Release 2/2，包括旧 Red 的完整可见性、
滚到窗口外卡、原生替换屏 TUI 文本、ANSI 去除、Escape、重新打开读新输出和同一个真实 PTY/PID。

| 已打开真实 Shell | 实际捕获 | 主 actor 合计 | 第一张内容 | 最后可见内容 | App CPU 此段 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 1 | 0.81ms | 14.34ms | 14.34ms | 28.99ms |
| 10 | 10 | 5.06ms | 33.21ms | 65.51ms | 77.47ms |
| 50 | 11 | 4.92ms | 39.12ms | 80.50ms | 91.81ms |

50 张的主线程证据最明显，最后一张从旧版全部 166.51ms 降至当前实际可见的 80.50ms；
10 张全可见时本次 App CPU 约 +14ms，最后可见内容约 +12ms，保留此小样本负担。
50 Shell 的原生界面壳首屏近似不变（32.63→34.00ms）。候选测量窗 footprint 增量约 4.41 MB，
旧版增量 4.19 MB；本进程两次图形台账各 1.02MB。基线在同次套件已有一个失败测试报告，不用绝对峰值作跨版本收益结论；
没有直接取得实机完全前台 GPU/IOSurface 独立时间，parked 场景不是全 App 显示成本。

最终无插桩宿主 16/16（0 跳过）：真实 ANSI/TUI、项目切换作废、可访问卡片的真实按压、
会话停车/重挂载/输入/查找同一表面、可访问滚动和真实本机 Git 交互排序 PTY。该批也包含既有源码和 Markdown
输入法组合宿主测试（2/2）。结果 Test-Bailey-2026.12.02_04-59-13-+0800.xcresult。

真实 Dev 三条路径验收：持续终端标题更新时的原生菜单；系统 Panel 菜单打开预览、Escape 保持原标签、
点击卡后同一个实际 Shell 接收输入、物理 Ctrl-Tab 释放选择返回；末窗关闭、复开与 Quit 历史、原 ANSI
和替换屏持续保护。宽批次的旧历史测试在复开后实际把 ASCII 命令发送成中文句点及弯引号；
新压测最初使用 XCTest 无效的空 modifier 合成组合，因此先不算通过。
将此测试的固定 ASCII 入参收口到既有会自动恢复输入源的 helper，所有历史字节、进程和替换屏断言保持，
另用现有系统入口实际点击／物理按键。原产品 6466b602 和候选各 2/2，对照 result
Test-Bailey-UI-2026.12.02_05-04-29-+0800.xcresult 与 Test-Bailey-UI-2026.12.02_05-06-09-+0800.xcresult。
该既有测试修复单独提交 7897320a，不是产品输入或持久化变更。

另用临时公钥和仅绑定 127.0.0.1 的真实 Darwin sshd，经过实际认证、主机密钥检查和自有 master，
在 Ghostty PTY 中读取远端 SSH 终端 ANSI 文本，取消后实际可继续向同一个远端 Shell PID 发命令。
签名 Dev 宿主 1/1，Test-Bailey-2026.12.02_05-07-40-+0800.xcresult。
没有对真实独立远端、实际系统睡眠或实网断线/恢复宣称通过，不切换用户网络、睡眠或安全设置；
这些仍属阶段环境门槛。正式 Debug 构建与严格深验签通过，未安装。

实际 Dev 独立窗口截图（仅测试窗）验收：终端文本真实可见，原文件仍为当前标签，卡片高亮与视口稳定；最终用例 1/1（Test-Bailey-UI-2026.12.02_05-08-10-+0800.xcresult）。提交 b50ac718。

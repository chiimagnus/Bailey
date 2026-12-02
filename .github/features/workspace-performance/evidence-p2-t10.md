# P2-T10 文件读取与解码

基线 1edf3e23。沿 FileTab.reloadFromDiskIfClean、FileTab.readContent、Diff 的独立原字节/内容拥有者、
LocalWorkspaceBackend 与 SSHWorkspaceBackend 的 read/readPrefix、TextFileEncoding 的 BOM/声明/推断，
以及 #146 的真实性与保存事务查看。P2-T4 的 Diff 重复中间数据不再另做。

现有相同内容比较已有正确不动 NSTextStorage/Undo，问题是判断之前仍重新完成大正文转码、消耗 UTF-16/旧编码临时缓冲。
仅在同 FileTab 目标代次（包含改名/换连接）、同编码覆盖方式的上一个读取结果有稳定解码器，
且本次仍读取的完整字节长度及 SHA-256 对得上时，无须再探测图像或重新解码，也不延长关闭后的旧正文寿命：
在途读只捕获短版本标识，不捕获已接受长 String。真实的文件替换、同长度变化、重开选编码、写入确认、MBCS 动态代码页仍执行原逻辑。
未减少真实磁盘/远端读取次数，也不以 mtime 或路径假定安全版本；不同内容/错误仍保留原保存冲突和输入保护。

## 证据

实际 Mac Swift 中使用项目 TextFileEncoding 和 WorkspaceFileVersion，重复给定相同已读字节 8 次；
0、64 KiB、1/8/16/32 MiB 的 UTF‑8、UTF‑16 BOM、Windows-1252 文件样本均保持正文/编码。
项目完全相同 fingerprint 下解码次数 8→0（首开与确实改动不跑该快路径）。这不是实际磁盘传输或完整 App 首屏测量。

| 32 MiB，8 次重复 | 扫描+解码旧→新 | 模块进程采样峰值旧→新 |
| --- | ---: | ---: |
| UTF-8 | 138→115ms | 98.59→66.34 MiB |
| UTF-16 BOM | 721→115ms | 130.05→97.97 MiB |
| Windows-1252 | 1244→114ms | 234.69→162.42 MiB |

同时验证模拟机器 936→1252 而原字节完全相同时确实重新查两次、结果改变；
显式编码不查机器、同长度末尾不同字节产生不同指纹。该结果不冒充真实 Windows/SSH 网络；
真实 Mac 上构建/深度严格签名通过。FS 生命周期、关闭、透明字节、只读/安全和各异常组合仍以实际 XCTest 为准。

定向最终宿主（FileTabPersistence 语义、编码、读写及 NativeDiff）已编译签名。
测试进程 06:08:46 实际连接 testmanagerd，仍停在 XCTestDriver._prepareTestConfigurationAndIDESession；
0 条实际用例，只结束这次自己的进程。不将源码提取测量替代 App、安全竞态或实网证据。

## 后续独立签名 Dev 本机真实文件

实际 LocalWorkspaceBackend 与 FileTab、同一真实原生 NSTextStorage。1,048,582 字节本机 UTF-8 文档：
干净重载仍读文件但保持 native 身份和 reloadRevision；同长度原子替换末字节时正确更新；
显式改为 Windows-1252 可以在同原字节不同解释，文档保持 clean，磁盘字节确实没被预览或重载改写。
两轮独立签名 Dev 原生组件通过，见 P2-T7 native-http-*。外部 Windows 和 XCTest 竞态矩阵不从该结果外推。

## 七格式真实 Dev 验收

`Test-Bailey-UI-2026.12.02_10-16-07-+0800.xcresult`，Xcode 枚举精确 1 项，实际 1/1，688.516 秒、退出 0。
两个实际窗口打开用户综合样本的 Markdown、CSV、SVG、HTML、GIF、原生音频和视频；
13 轮共 117 次真实切换中核对同名 CSV/HTML 的所有者、原生布局和 AVKit 暂停位置。
最后实际进入 HTML 并排、正常 ⌘Q、重新打开两个窗口、完成关闭，并逐个核对测试原文件未变；
七份综合来源样本 SHA-256 复查无变。夹具只在隔离 Dev 用 Launch Services 投递第二份临时项目，剪贴板只读，
单独提交 `87519d54`。这次包含同窗和跨窗的本机实际初开/重开，不代替 SSH、不同编码竞态或断线恢复。

同配置 Release 的受影响宿主：FileTabPersistence 12/12、NativeDiff 3/3。
包括真实编码目录、同长度同 mtime 磁盘变化与保留草稿、改名重载取消、显式重新编码、断线模拟和同字节动态代码页；
基于实际临时文件及受控远端后端。组合 `Test-Bailey-2026.12.02_10-36-32-+0800.xcresult` 另有不属于本任务的失败；
记录本任务 15/15，不外推真实 Windows 实网。

已找到仓库记录的专用 Windows 测试别名 windows-tailscale。当前有独立传输，应在独占空档才执行；
已静态核验真实 32 MiB+1、原字节往返及 CSV 读写冲突方法。FileTabPersistenceTests 的名字带 Windows MBCS，
但内部用 fixture，不能算实际代码页观测。


## 专用 Windows 文件与重连实测

Test-Bailey-2026.12.02_16-37-05-+0800：真 Windows/macOS Release Host 组 5/5，零失败或跳过，退出 0。
84ab5970 通过真实 Windows ANSI 设定生成 CP936 字节；相同内容重载不换 revision，
真实关闭旧 SSH 通道期间保留只读正文，从新通道安装同长度新内容，保存后逐字节匹配 Windows 编码并重开。
同时真实 Git staged／worktree Diff 保持 CP936；真实 32 MiB Unicode 源文件读、改、写和重开，
32 MiB + 1 与 NUL 正确拒绝。真实 CSV 保持同长度／mtime 的外部变动拒绝旧保存，
磁盘再次变动及旧通道确认均不覆盖，复验新通道确认后仅写入已复核正文，Mac 同名哨兵不变。
独立回读确认测试根清理；未改用户文件，也没有把测试关闭的自建连接说成整机实际断网。

前后性能数字仍是已有解码配对，不把这组当前版实测冒充减少网络字节、Windows 首帧、
普通 GUI、不同机器代码页动态切换或其它硬件的性能改进。未发现须改生产代码的问题。

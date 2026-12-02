# P1-T6 开工前证据：交互 SSH 健康探测

P1-T5 最后一次原生 GUI 复验未完成；本页只记录独立的本地控制协议测量及设计，不宣布 P1-T6 开工或通过。

## 真实调用链

- `BaileySSHPassthrough` 拒绝接管已有用户控制 master，桥接为每个跟随的真实交互终端分配独立 socket；
  `TerminalSession` 只监视绑定到自身的连接，不能按 host 合批、共用 cwd 或把一个终端的失败传给另一个。
- 固定 SSH 项目 shell 直接使用 `/usr/bin/ssh -tt ... command`；和文件侧可共用 OpenSSH 的
  `%C` master，但不走交互 helper 监视链；Files 事件、Git 和隧道不是本次重复探测。
- 初次连接检查和之后的真实远端探测用途不同。当前每次健康轮询为同一 socket 额外启动
  `ssh -O check`，随后实际打开远端命令通道；OpenSSH 本就会在第二个客户端请求会话前做自身的 master alive 对话。
  这证实独立重复的**本地子进程**，不能说独立检查是一次网络往返。
- 一条候选路径：保留首连检查，健康轮询直接打开绑定 socket 的新通道，
  保留仅使用已认证 socket 与禁止备用拨号的约束，不改变正常巡检周期、两次失败门槛、超时、
  短暂无 shell、替换与断线的语义；不在此次改变其他远端命令的检查行为。

依据：[OpenSSH mux.c](https://raw.githubusercontent.com/openssh/openssh-portable/master/mux.c) 中
`mux_client_request_session` 调用 `mux_client_request_alive`；
[公开 mux 协议](https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.mux)。
Mac 上的本地系统客户端版本 OpenSSH_10.5p1。

## 受控实际客户端，非真实远端

本机创建受控 UNIX 测试 socket，打开实际系统客户端，统计接收的请求与子进程 CPU。
同配置、每档热测 30 轮，每控制 socket 返回不同的路径，核对终端标签与返回字节。
源/日志存于当前 worktree `.build/workspace-p1t6-mux-fixture.py` 与 `.build/workspace-p1t6-mux-fixture.log`。

| 独立 socket | 客户端启动／本地 alive | 打开会话 | 子进程 CPU (ms) | 每轮 P50／P95 (ms) |
|---:|---:|---:|---:|---:|
| 1 | 60 → 30 | 30 → 30 | 333.327 → 162.459 | 19.966／28.789 → 9.465／13.422 |
| 4 | 240 → 120 | 120 → 120 | 1262.883 → 598.147 | 26.605／46.380 → 13.598／16.621 |
| 20 | 1200 → 600 | 600 → 600 | 5929.166 → 2964.537 | 87.317／100.804 → 45.334／48.494 |

正常空输出成功；通道打开后失去退出应答失败；socket 缺失或为普通文件都失败，
也未连到测试独立的本机 TCP 监听端口。未启动真实 sshd、连接个人环境、改设置或建立新的实际远程连接。
未测真实 UNIX／Windows 的网络、混合主机、cwd、重连与实际 UI；目前环境没有明确授权的主机参数。

## 未修改产品前的宿主基线

8 个计划列出的 XCTest 类通过：54 项实际通过、14 项仅因明确授权的 SSH 参数缺失跳过、
0 失败（`Test-Bailey-2026.12.02_01-29-27-+0800.xcresult`，全日志
`.build/workspace-p1t6-headless-baseline.log`）。跳过明细：远端 Git 刷新 1、Git 工作树 2、
Files 真实 SSH 6、Windows 事件 5。没有跑真实 SSH、替换登录认证或改产品代码；P1-T6 状态仍待开始。

## 真调用链 Red（修复暂存，等待 P1-T5）

直接运行 `TerminalSession` 对两个同主机、不同 socket 的受控交互 SSH 监视器。
两个结果各自获得正确 cwd，空回复保持目录，首次失败不切离线、第二次失败求证，
同 socket 恢复和对端隔离仍正确。唯一两项 Red 均为实测启动顺序
`["check", "check", "cwd"]`，比应有初次握手＋一次真实命令多一个 check。
记录：`Test-Bailey-2026.12.02_01-36-51-+0800.xcresult`。
候选草稿已可逆备份；按照最新指示退回纯 P1-T5 源码，Green 被暂停，尚无结果。

## 最终实现与边界

正式改动 `864c2fe4`，与 Swift 6.4.2 的测试夹具批编译推断修复 `87524c51` 分开提交。
普通 Make 未改编译参数：定向 Debug 与 Release 的两终端回归分别通过，受影响宿主 94 项中
80 实际通过、14 条仅需专用实网主机的条件跳过，零失败；`make build` 和严格验签通过。
结果分别为 `Test-Bailey-2026.12.02_01-45-23-+0800.xcresult`、
`Test-Bailey-2026.12.02_01-45-51-+0800.xcresult`、
`Test-Bailey-2026.12.02_01-46-36-+0800.xcresult`。

真实本机 SSH 传输验证：在当前 Mac 上作为普通用户启动绑定 127.0.0.1 的临时系统 sshd，
仅接受新生成的测试公钥并严格验证临时主机密钥；授权文件存私有目录以满足原样的
OpenSSH StrictModes，不更改系统配置。两条实际复用通道返回各自目录；撤销专用 master 后，
相同参数不能另启认证连接。随后用同一真实已认证控制通道跑 Bailey 宿主
`testP1T6OwnedRealMacLoopback`：真实 TerminalSession 监视器连接后，Darwin 无匹配 Shell 的成功回包
保持健康；正常 SSH 后端实际发送、写入和读取 Unicode 路径的 5 个二进制字节，与磁盘相同。
1/1 通过，`Test-Bailey-2026.12.02_01-55-40-+0800.xcresult`。
临时 XCTest patch、复验脚本和日志只保留在 `.build/workspace-p1t6-loopback-app.*`；
服务、master、密钥和测试目录均回收，没有使用用户连接、启动用户 App 或安装服务。

Darwin 真实 TCP/公钥/复用不是另一台 Linux 或 Windows 主机；
目前没有可安全使用的独立远端授权，现有本机容器 socket 也未监听。
因此 MSYS/Linux 实际交互 Shell 的 cwd、跨主机 RTT/断网和真实网络下前后台仍待验，
旧的 Linux/MSYS Shell 发现脚本未改。不要以可安全完成的本机证据宣布完整实网门槛通过。


## 待补真实系统路径的边界

Darwin 上已实际启动、认证并关闭测试自有的 Unix sshd；两条实际 mux 会话分别返回经远端 cwd 命令确定的不同目录，
实际 TerminalSession 也已触发健康探测，对 Darwin 不存在 /proc 的成功空结果维持连接。
这不是实测两个远端交互式窗口同时返回 cwd，也未实测第二个独立目标或 WAN 断开后的恢复；
终端 tag 隔离、两个失败门槛、恢复及旧绑定隔离由生产回归和受控客户端覆盖。
计划要求 Unix／获授权 Windows，并不额外要求 Linux。仓库测试文档已核实存在专用的 windows-tailscale 别名；
尚未运行该路径，在另有传输占用期间不连接、不测量，不调整任何系统设置或用户会话。待专用窗口确认后串行验证。


## 专用 Windows/Msys2 实机验收

两个选择性 Release 宿主组分别 4/4、5/5，均零失败、零跳过、退出 0。
结果包为 Test-Bailey-2026.12.02_16-35-00-+0800、Test-Bailey-2026.12.02_16-37-05-+0800。
原有三条实际 Windows 文件事件监听验证登记、取消和各自进程归属。
598874e5 补足实际 Bailey TerminalSession：两条独立认证的 Windows/MSYS PTY，各自读取带空格及中文的真实 cwd；
一端 cd 不覆盖另一端。只暂停一条测试自建 SSH 进程，实际远端通道持续不应答，两次失败才标离线，
另一端始终在线。恢复原进程后同一 socket 恢复；退出原 shell 后清理绑定，再独立握手并读取新目录。
同时回读确认临时根与 Mac 控制 socket 目录已移除，无安装或系统设置改动。

独立 on-wire 探针的两个当前版 cwd 调用分别约 0.70 和 0.85 秒，含 Mac 启动及 Windows shell 开销，
不是纯网络 RTT，也不是前后对照。前后 1／4／20 组仍仅为上文受控样本，确认少一次本地 ssh 子进程，不谎称少一次远端往返。
Darwin loopback 与专用 Windows 两环境分别验证；没有整机断网、其它/同时多主机、独立前后台 GUI。
初次 TCP 超时，随后同一路由严格校验成功；未改配置，也未将网络可达性波动当作 Bailey 产品缺陷。

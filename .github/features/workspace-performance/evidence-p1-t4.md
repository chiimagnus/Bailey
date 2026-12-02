# P1-T4 查询与 Worktree 扫描验收记录

## 源码边界

以合并 #156 后的 `b0d0274a` 及 P1-T1 的 `c4a4c152` 为起点。
终端操作结束、手动刷新、重新激活、未知或丢失事件均需要核验当前状态；已知 stage/unstage
已使用 indexOnly；历史翻页已使用 historyOnly。
完整读取需验证 refs（含别名、标签类型）、远端（含没有跟踪引用的 remote）、历史、stash、
worktree locations、忽略集与其它工作树实际状态；当前工作树只做 T1 的一次合并 status。
用当前工作树文件事件跳过其它工作树或 Git 元数据不安全：共同 refs、全局
`core.excludesFile`、配置 include、shallow/grafts 等可能在监听目录范围外变化。
不引入缓存有效期，也不基于路径缺少事件推定某个读取已成功。

其它工作树状态用于 Graph 展示的仅是工作树路径、分支、HEAD 与文件变化；
其分支必须核验、其 changes 必须真实读取，但计算分支与其 upstream 之间的可达提交数没有消费者。
当前工作树仍真实发布 ahead / behind，不能一并减掉。
命令数保留等价（每一有效 checkout 一次）；SSH 仍沿用既有批处理，不新增网络往返。

## 同机 Git 命令隔离实验

Apple Git 2.54.0，环境与 Bailey 同为 GIT_OPTIONAL_LOCKS=0、GIT_TERMINAL_PROMPT=0、LC_ALL=C。
每个真实 checkout 含 1,024 个跟踪文件，半数含带换行/Unicode 的未跟踪文件。
普通负载共享 HEAD；极端真实仓库使用 fast-import 生成两条从同一点出发、各 12,000 个提交、
互不共享的跟踪历史。三种候选以轮转顺序测试，2 次预热 + 30 次计量。
逐 checkout 的 porcelain v2 NUL 字节在删除 branch.ab 记录后严格相同；
分歧仓库从真实的 `+12000 -12000` 变为 Git 的 `+? -?`。
以下都是其它工作树扫描本身（不是 GUI 或完整 Git 刷新）：

| 其它工作树 | P50／P95／max ms（原→仅省略可达性） | 子进程 CPU P50 ms | stdout bytes |
| --- | --- | --- | --- |
| 3，普通 | 97.653／100.472／100.693 → 98.391／102.733／105.379 | 91.317→91.502 | 263→263 |
| 19，普通 | 655.816／940.616／1113.002 → 654.852／1003.817／1264.410 | 606.785→605.648 | 1,608→1,608 |
| 3，上游大幅分歧 | 332.623／342.346／346.116 → 96.635／106.198／106.720 | 324.038→89.721 | 431→407 |
| 19，上游大幅分歧 | 2109.091／2203.942／2228.541 → 628.315／674.436／677.647 | 2060.332→584.298 | 2,672→2,520 |

同机三路并行在普通场景虽然更快（19 个其它 worktree 655.816→273.156ms），
但子进程 CPU 606.785→723.829ms（+19.3%；3 个时 +35.6%）；分歧场景也比省略无用计算后的串行更费 CPU。
因此没有以提高总 CPU 换延迟，也不把普通场景的波动称作改善。
stdout 为进入 Bailey 的命令结果字节，非实测磁盘物理读量。
日志 `.build/workspace-p1t4-cli-before-candidate.log`，退出 0。

## 原生 XCTest

首次 Release `make test` 只进入 `-enumerate-tests` 的 Xcode/testmanagerd 握手；
超过三分钟没有测试方法、进程 CPU 或日志，采样和系统日志确认未进入被测代码，由本任务精确停止；
这不是 XCTest 失败或权限拒绝。另用有时限的正常入口复查。

第二次标准清点用有时限的同一路径复查，同时排除空闲睡眠影响，仍三分钟不进入任何方法。
诊断仅在原 Make 配方上临时设 `SELECTED_TESTS_PREFLIGHT=:`，不修改 Makefile，
保留同一个 Dev 锁、实际传入的两个完整 selector，以及结果逐方法校验。正式测试启动并进入真实代码。
Red：`testLinkedWorktreeStatusOmitsUnusedReachabilityButKeepsCurrentCountsAndRows` 的唯一失败
是其它工作树的命令未省略无用的可达性计算（0 而非 1）；真实当前领先／落后、
带换行中文路径、同一文件 staged／unstaged、Graph 节点与资格均无失败。

## 完整 Release 状态模型前后对照

同一已测实际入口，1／4／20 个真实 checkout、每个 1,024 个跟踪文件，夹具建立不计时；
各组 2 次预热、30 次有效样本，混合无变化和当前工作树内容更新。
每次核对真实其它工作树行、NUL 路径、当前变更、历史及核心资格和错误清空。
以下是状态模型从 refresh 到详情可用的时间，不是 App 画面帧。

| 工作树场景 | 完整 P50／P95／max ms（原→新） | Git 子进程 CPU P50 ms | 核心 P50 ms | 附属扫描 P50 ms |
| --- | --- | --- | --- | --- |
| 1，普通 | 180.681／187.747／191.017 → 188.222／201.701／207.382 | 158.106→163.602 | 75.5→79.5 | 0.085→0.095 |
| 4，上游分歧 | 606.027／644.164／663.470 → 404.774／443.241／444.988 | 575.398→368.706 | 77→83 | 343.211→122.772 |
| 20，普通 | 955.145／1009.625／1022.621 → 967.387／1036.589／1045.238 | 874.891→898.776 | 81→85 | 745.769→760.575 |
| 20，上游分歧 | 2479.736／2534.994／2554.236 → 1049.066／1095.415／1220.980 | 2410.617→979.412 | 81→82.5 | 2208.937→770.954 |

20 个分歧端到端 P50 改善 57.7%，子进程 CPU P50 改善 59.4%，尾部同向。
命令数仍分别为 8／11／27／27，附属输出字节分别 0／424→400／1698→1698／2762→2610；
其余命令仍读取经验证的数据。原样单工作树控制也慢约 4%，普通 20 工作树完整 P50 波动 1.3%；
独立交错对照确认普通文件范围、字节和 CPU 不变，不宣称普通场景提速。
真实远端机尚无授权入口；宿主中的远端 shell 分支使用本机真实 Git 经远端后端夹具，不代表网络往返。
Release Green 两个方法全部通过（含原来唯一 Red 变绿），`** TEST SUCCEEDED **`。
基线日志 `.build/workspace-p1t4-release-before-diag.log`；
候选日志 `.build/workspace-p1t4-release-after.log`；
结果 `Test-Bailey-2026.12.02_00-04-36-+0800.xcresult`、`Test-Bailey-2026.12.02_00-13-19-+0800.xcresult`；
命令归因在 `.build/workspace-p1t4-{before,after}-table.txt`。生产代码中的计时探针已彻底移除。

## 最终无探针回归

Debug 宿主四类 `GitStatusModelTests`、`GitPanelVisibilityTests`、
`GitGraphWorktreePresentationTests`、`GitRemoteRefreshIntegrationTests` 共 104 项，
100 通过、4 条条件跳过、0 失败。两条 Release 压测都有各自已通过的独立运行；
另未启用 P3 长会话压力及未授权实机 SSH。保留真实 commit/checkout/stash、引用/忽略、
外部原生 watcher、缺失／过期其它工作树和写入资格的测试。
日志 `.build/workspace-p1t4-host-final.log`、结果 `Test-Bailey-2026.12.02_00-18-23-+0800.xcresult`。
首轮 App UI 未进入界面，因为测试夹具要求的 Git 不在已卸载的 CLT 目录且未获
DEVELOPER_DIR；复测仅给本次既有 Make 调用及测试运行器传入 `xcode-select -p` 的实际路径。

使用真实 Git 的第二轮，`testCleanSharedHEADWorktreesKeepDistinctThreeLevelNativeMenus` 通过。
`testOtherWorktreeStagedAndWorkingFilesPreserveDistinctDiffBaselines` 实际打开了两个原生 Diff，提交／暂存／工作区
正文、Graph 选区、目标 HEAD／状态和读取后原数据都无失败，但全局 AX 的两个“复制路径不存在”断言失败。
将唯一 T4 生产改动临时撤回到 `e2c7c0fd` 的同一文件后完全复现，两个断言的行号和失败相同。
全局 `app.menuItems` 会同时匹配 File 系统菜单；该根因已有 `a92eacd0`、`c8d2da6b` 记录。
当前真实 Worktree 文件行仍以 EmptyView 表示无上下文菜单，故保留真实右击，
只校验该行的 `bailey.tree.file` 原生菜单不存在，不用全局同名项误判，不触碰剪贴板或产品逻辑。
旧用例在候选、基线的证据分别为 `.build/workspace-p1t4-ui-retry.log` 与 `.build/workspace-p1t4-ui-old.log`。

- 原生菜单验收校准：旧模型 1/1，候选 2/2；保留 Diff 原字节和无用户剪贴板动作。结果 `Test-Bailey-UI-2026.12.02_00-30-40-+0800.xcresult`、`Test-Bailey-UI-2026.12.02_00-31-27-+0800.xcresult`。
- `make build`、严格验签、`git diff --check` 均通过。原子提交：测试 `c232fed8ec258c36b51df99a2e58e786347537bb`，产品 `23d5647378c38c956a7d996b608a78ef83c52e2a`。

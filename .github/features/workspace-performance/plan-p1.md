# P1：消除重复工作

减少 Git、文件事件、搜索、持久化与 SSH 的重复工作，
保留原有用户行为，并以真实 IO、计算和交互成本证明收益。

## 方案与依据

规划基线为 `main@701980a7`，macOS 27.3、Apple Silicon。运行中的正式 App 是 Debug 构建，
此前采样不能作为 Release 验收基线。Git 后台采样实际出现 `GitStatusModel.runGitStatus`、
`GitCommandExecution.run` 和 `LocalWorkspaceBackend.runSync` 的调用链。

完整刷新由 `Bailey/Git/GitStatusModel.swift` 的 `refresh(kind:)` 进入 `runGitStatus`：
先读取 `status --porcelain=v2 --branch -z --untracked-files=all`，发布核心状态，
随后完整详情再次执行 `status --porcelain=v2 -z --untracked-files=normal --ignored=matching`。
`parseStatus` 已支持 `!` 忽略记录；合并查询是有证据的候选方案，不是已实现的能力。

2026-12-01 使用原生 Git、`GIT_OPTIONAL_LOCKS=0`、`LC_ALL=C`，同机交替热测 30 次：

| 样本 | 原两次查询 P50／P95／max（ms） | 合并查询 P50／P95／max（ms） | 子进程 CPU P50 |
| --- | --- | --- | --- |
| Bailey 仓库 | 55.34 / 57.93 / 59.26 | 28.13 / 29.66 / 30.21 | 未测 |
| 9,000 文件临时仓库 | 48.94 / 59.37 / 72.46 | 25.38 / 36.32 / 37.64 | 40.93 → 21.66 ms |

候选命令在第一条增加 `--ignored=matching`；两个样本中核心记录和忽略路径集合相同，
临时夹具另包含反向忽略规则、重命名及换行文件名。`git ls-files --others --ignored --exclude-standard --directory -z`
曾返回额外的父目录，不能作为等价替代。此结果仅证明查询候选收益；核心首屏、失败恢复和 SSH 批处理仍须验证。

`Bailey/UI/CommandPaletteView.swift` 的 `filtered` 在 `results`、`move(_:)`、`runSelected()` 中重复求值，
`matchingFiles` 在主 actor 遍历 `projectFiles`，即使只移动选区也重新评分。
现有 `ProjectFileIndex` 已负责后台索引，FuzzyMatch 已复用 prepared query 和 scoring buffer；
应消除重复评分而不是替换搜索算法或增加另一个文件监听器。

## 任务

<a id="p1-t1"></a>
### P1-T1 合并 Git 完整刷新中的重复状态扫描

在 `GitStatusModel.runGitStatus`、`prefetchedSnapshotCommands`、`parseStatus` 和结果发布路径实现一次读取、两类结果，
只在完整刷新考虑合并，保留 `.indexOnly`、`.historyOnly` 的现有查询范围。
先用真实 Git 夹具证明 `--untracked-files=all --ignored=matching` 与旧两条查询等价，并分别测核心可用和全部详情完成时间。
验证成功后共享解析结果，核心仍优先发布，忽略装饰独立更新；删除被替代的成功路径二次扫描及远端批处理项。

合并读取不能让原本可成功的核心因忽略信息错误、输出预算或额外耗时被长期阻塞。
仅针对确实发生的合并查询失败核对现有核心恢复契约，在原预算内恢复原核心读取与错误资格；
取消、超时、切换目标不启动无效重试。若合并不能满足核心延迟、语义或失败边界，则保留分阶段读取，
用实测选择可消除的工作，不将合并设为无条件目标。远端独立验证批处理键、缺帧、预算及往返；本机收益不能外推。
不根据文件事件路径盲目跳过 Git 元数据、ignore 或工作树变化，不改变轮询与刷新触发规则。

验证：`GitStatusModelTests`、`GitExecutionTests`、`GitPanelVisibilityTests`、`GitRemoteRefreshIntegrationTests`、
`SSHGitRecoveryLiveTests`；新增回归断言真实 Changes、Graph、Files 忽略装饰、实际 Git 结果和命令数量，
核对原路径确实执行两次、成功候选只扫描一次。记录总 CPU、子进程数、输出字节、核心及详情 P50／P95／max。
同任务更新 [Git 契约](../../../docs/features/git.md) 和适用测试文档。

<a id="p1-t2"></a>
### P1-T2 让 Command Palette 搜索结果与选区共享同一快照

沿 `CommandPaletteView.filtered` → `matchingFiles`／`fileScore` → `results`、`move`、`runSelected` 收口。
对大文件索引评分使用不可变的查询和索引快照，在明确非主 actor 的可取消计算中完成，
只交回最多 50 条文件结果所需的值；命令动作及 UI 状态仍由原拥有者在主 actor 处理。
保留 basename 优先、相对路径回退、`localizedStandardCompare` 同分顺序、三个分组和可见行着色。
利用现有 `FileIndexKey`、项目及连接身份；查询、索引或目标改变才触发新评分，快速输入取消过期生产者，
选择、悬停、滚动、主题和无关重绘复用已发布结果。Return 与鼠标只执行当前实际展示且仍有效的结果，
不能在新查询等待时误执行上一查询；保持空查询的命令、会话及原生焦点恢复。
删除 `move`、`runSelected` 和 `results` 各自重新扫描文件索引的路径，不建第二个搜索索引或永久结果缓存。

验证：在 `ProjectFileIndexTests`、现有 `NativeContentIdentityIntegrationTests` 及现有完整 App 命令面板入口
扩展宿主和必要 GUI 回归。先记录评分调用数与键盘延迟；对相同索引和关键词连续 30 次方向键移动、
确认前的重绘和鼠标移动，不再产生全索引评分；确认真实打开正确项目／机器的文件或会话。
与原排序逐项比对（含重复名称、目录限定、Unicode、大小写及同分），记录输入到当前结果显示的尾延迟、
CPU 和主线程最长占用，取消后不得残留积压任务或完整旧索引。更新 [命令面板](../../../docs/features/command-palette.md)。

<a id="p1-t3"></a>
### P1-T3 降低 Files 文件事件与树投影的重复工作

`FileTreeModel.configureLocalFileWatcher` 将事件送到主 actor；`queueLocalFileEvents` 以 100 ms 合批，
`refreshForLocalEvents` 在主 actor 遍历原始事件、物理路径与符号链接映射，并为子树事件扫描已读目录。
树投影本身已在后台执行，有路径索引、128 个目录／8192 条源项的折叠缓存及按需监听。
大量重复事件、构建输出、链接别名和深目录是实际的放大因素，不能把整次重建都归咎于 SwiftUI。

先在 1k／10k／100k 文件、6002 可见行和连续创建／删除／改名的临时目录中，
测事件数、主 actor 分类耗时、目录读取数、投影／发布次数和待处理事件的峰值。
如果分类成本或重复 IO 显著，合并等价的路径及标志，保留所有 loss/root/symlink 语义；
将大批纯数据分类移到明确非主 actor 的边界，按当前树身份应用最小变更集合。
监听不能丢结构变化、未展开目录的索引失效、共享 Git 元数据或根链接替换。
避免为每个事件重算可见性、物理映射和全体目录；只在现有缓存及树版本对应时复用。
不新增第二套 watcher、不屏蔽整个忽略目录或把内容写入当作结构变化。
同时核对 Files、Git、Command Palette 的相同事件是否导致可消除的重复读取，但不合并不同语义的消费者。

验证 `FileTreeTests`、`ProjectFileIndexTests`、`SSHFileTreeLiveTests`、`WorkspaceFilesUITests`：
真实磁盘和树行一致，普通文件写入不触发无关结构扫描；覆盖 FSEvents 丢失、根移动、链接、忽略、权限、
批量操作和切换／关闭，保持 Focus、Selection、拖放及命令面板索引正确。
更新 [Files](../../../docs/features/files.md) 的实际刷新契约。

<a id="p1-t4"></a>
### P1-T4 收敛 Git 刷新的附加查询与其他 Worktree 扫描

`GitStatusModel.runGitStatus` 的 full 路径除了 P1-T1 的状态扫描，还查询 Ref、远端、历史、Stash、
numstat、未跟踪行数及工作树；`loadOtherWorktrees` 对每个非当前且非 prunable 的 Worktree
执行完整 porcelain 状态读取，本机逐个执行，远端已有批处理。
即使状态未变，文件事件与重新激活也进入完整刷新；`configureLocalWatcher` 监听共享元数据及所有工作树。
这些是源码事实，不代表所有查询都多余。现有 indexOnly/historyOnly、预算和分阶段发布必须复用。

P1-T1 后按真实触发来源统计各命令的耗时、CPU、读取字节和次数，验证连续编辑、命令完成、
状态未变及多个 Worktree 的实际开销。对能证明输入未变化的派生计算或重复查询复用结果，
对仍需读的详情保留一致性和错误资格；若多个消费者有重叠刷新，在现有生产任务所有者合并，
不做全局轮询、无依据的 freshness TTL 或将全部 Worktree 变更延迟到展开。
仅在具有可靠失效条件及实测收益时缩小刷新范围，丢事件、手动刷新、重连和未知变化仍完整核验。
未跟踪统计保持现有读取预算，不能把截断值当精确值。

验证 `GitStatusModelTests`、`GitPanelVisibilityTests`、`GitGraphWorktreePresentationTests`、
`GitRemoteRefreshIntegrationTests`；1／4／20 个真实 Worktree、连续文件改动、
外部 commit/checkout/stash、Ref 与 ignore 变化、分支重写、共享 HEAD、其他工作树缺失或失效；
核对底栏行数、全部 Graph/Changes 数据及写资格，分别测核心和详情。
更新 [Git](../../../docs/features/git.md)。

<a id="p1-t5"></a>
### P1-T5 让窗口快照与终端历史只在有效变化时写入

`WorkspaceApplication.requestSave` 已合并 500 ms 的窗口事件，但 `saveAll` 每次遍历所有窗口，
`WorkspaceWindowModel.makeWindowSnapshot` 为每个已有历史的终端重新生成 UUID，
`SessionStore.save` 和 `TerminalHistoryStore.save` 分别在主 actor 编码全量 JSON，
后者原子重写整个历史 sidecar。普通布局／网址／路径变化即使未改变终端历史也触发上述工作。
启动时 `WorkspaceApplication.init(loadSavedState:)` 同步读取、解码布局和全部历史；退出时
`TerminalHistorySerializer.capture` 在主 actor 导出、读取、清洗全文后才截取最后 500 行。

先以 1／10／50 个窗口和 1／24／200 个标签（含终端历史）测保存次数、写入字节、
JSON 分配、主线程阻塞、恢复与退出时间。保持当前持久化格式，优先让历史键在所属快照有效期内稳定，
相同内容不重复编码／写盘；只在确实需要保存、删除或更新时提交 sidecar。
稳定键、布局和历史的发布顺序必须兼顾中途崩溃、旧快照、未认领窗口和最后窗口关闭；
不能因去重留下悬挂引用或重放其他终端的历史。沿当前应用所有者收口可发送快照的编码／IO，
离开主 actor 且保证最后一次保存与退出／重启顺序；不建通用持久化队列或为性能另造格式。
原生终端导出必须遵守线程契约，能在后台执行的历史读入和清洗与 UI 分离，
按实际后端输出确定能否只处理必要尾部，不能丢跨行 ANSI 状态、历史内容或备用屏幕判断。

验证 `SessionStoreTests`、`NativeContentIdentityIntegrationTests`、`WindowOwnershipIntegrationTests`、
`WorkspaceRetentionUITests`；无变化、布局／导航变化、历史变化、删除、恢复一半时保存、并发请求、退出／取消退出、
损坏／缺失／权限失败及写入中断；核对实际落盘 JSON 与重启恢复的终端历史和布局。
证明不变历史的写入次数和字节显著减少。更新 [会话恢复](../../../docs/features/session-restore.md)。

<a id="p1-t6"></a>
### P1-T6 降低 SSH 多会话的重复探测与网络往返

`TerminalSession.watchRemoteConnection` 每秒检查进程／socket，每两秒以
`probeRemoteWorkingDirectory` 调用 `RemoteConnection.livenessBackend.remoteWorkingDirectory(terminalTag:)`；
各会话单独探测。健康探测不能简单使用本地 `ssh -O check` 替代远端回包。
`SSHHostWorkspaces` 已管理固定主机后端和连接代次；`SSHWorkspaceFileEvents` 已有事件通道与失败回退，
Git 可见远端面板仍有 5 秒刷新。多个监视链是否重复访问同一连接，需要按实际 socket 和有效通道确认。

先用真实可授权连接及受控 runner 统计 1／4／20 个会话、同 host 不同通道和多个 host 的
子进程、SSH 往返、空闲唤醒、cwd 更新与断线检测延迟。
若同一已验证连接确有可共享探测，优先复用现有连接所有者和同一批远端响应，
批量返回各会话 terminalTag 对应的 cwd，不能将一个终端的目录套给另一个。
保持 socket／进程退出、两次失败判定、连接身份、重新绑定、活动 shell 和文件面板的各自语义；
取消一个订阅者不能关闭仍被其他会话使用的 master。已存在的 Files 事件订阅、SSH 压缩、批处理不重复建设。
没有同一安全共享边界时，优化探测本身或保留独立实现；不靠延长周期隐瞒响应退化。

验证 `RemoteLifetimeTests`、`RemoteCommandsTests`、`SSHHostConfigurationTests`、
`SSHWindowsFileEventsTests`、`SSHFileTreeLiveTests`、`GitWorkspaceSSHTests`、
`GitRemoteRefreshIntegrationTests`、`TunnelStoreTests`。
覆盖 Unix／获授权 Windows、同机多终端不同目录、连接握手、断网、socket 消失、超时、重连、
退出和后台／前台；核对真实远端读写、cwd、失败状态与进程释放，不改变共享隧道和用户任务。
更新 [SSH](../../../docs/features/ssh.md) 与 [终端](../../../docs/features/terminal.md) 的变化。

## 阶段验收

遵循 [性能与内存](../../../docs/testing-performance.md) 及 [测试](../../../docs/testing.md)。
各任务分别执行 Red→Green→Refactor、受影响宿主测试和必要完整 App 入口，热测至少 30 次。
第一项实现前保留未经本计划修改的 Release 基线；每项按相同数据、系统和配置对照。
阶段运行 `make test CONFIGURATION=Release` 的受影响测试及仓库要求的完整测试／构建，
签名、测试选择和命令退出码均核实；使用独立 Dev 配置和构建路径，不干扰另一工作树或正在使用的 App。

- Git：空／未出生／干净／有变更／冲突／detached HEAD；暂存删除和同路径未跟踪、rename/copy、
  二进制、Unicode／特殊路径、嵌套忽略与否定、不同 ignore 来源、子模块、符号链接、共享 Worktree、
  SHA-1／SHA-256、历史分页／Stash／Ref 变化、仓库外目录、权限、超时、部分失败、切换与取消；
  真实 1k／10k／100k 文件及忽略目录、持续文件事件、App 激活／后台／面板隐藏、并发写入与刷新。
  本机与获授权 SSH 后端分别测真实命令和往返；无可用远端逐项记为未验而非通过。
- Palette：空、短、宽泛、无匹配、长词、中文及 IME、多字节文件名、远端上限及超限、
  本机 1k／10k／100k、远端 10k、首次索引与缓存更新、增删改名、Git ignore/index 变化、断线／重连、
  快速输入／删除／Escape、方向键／Return／鼠标／滚动、切项目／窗口／关闭、浅深主题及焦点交接。
  无关重绘不重复评分，真正输入产生新结果，旧快照不能打开错误文件。
- 同机同配置对照分别记录冷／热与正常／极端情况；确定已量化热点是否达到需求目标，
  不用平均值遮蔽最慢操作，不牺牲功能或核心首屏。未达到目标则依据证据调整方案或记录无收益原因。

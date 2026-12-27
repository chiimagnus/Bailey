# 性能与内存验收

维护测量方法、目标、容量样本和资源释放证据。测试执行入口与完成标准见 [testing.md](testing.md)。

## 测试执行效率

优化测试本身与优化产品性能是不同任务。先按墙钟耗时定位瓶颈，再消除重复工作：

| 成本 | 优先消除的重复工作 |
| --- | --- |
| 构建与启动 | 增量构建、匹配产物复用、去掉重复枚举；见[执行选项](testing.md#执行选项) |
| 夹具 IO | 独立临时数据、批量生成真实对象和只读状态复用；见[夹具](testing-environment.md#git-与文件夹具) |
| 验证算法 | 一次投影／扫描，复用不变的独立预期结果，仍核对每条边、每个坐标或完整字节 |
| 等待与调度 | 受控业务时钟、独立用例并行；保留真实事件观察窗口和串行性能基线 |

同批对照记录提交、机器／工具链、Debug 或 Release、冷／热构建、覆盖率、工作进程数及完整命令。
前后比较同一批实际方法及通过／失败／跳过状态，新增用例单列；
调整验证算法时用独立参考结果证明等价或增强覆盖。
用 `time -p make test ...` 记录端到端墙钟时间，区分构建、夹具、实际操作及断言。
`.xcresult` 的方法耗时之和仅用于定位热点，并行时不等于墙钟时间。
局部算法或选择性测试的倍数不能代表完整套件；只报告实际同批对照及仍未测的范围。

## 性能与内存测量

先测共享热点，再减少主线程工作、重复 IO、计算和无关进程。
骨架屏出现或数据读完不等于真实显示与输入可用。

| 用户路径 | 分开记录 |
| --- | --- |
| 打开编辑器 | 文本可见、可输入、高亮稳定 |
| 按键输入 | 文本／光标响应、高亮追上、主线程最长占用 |
| Git | 状态可用、详情完成、进程数、读取量、SSH 往返 |
| Diff | 数据读取、差异计算、TextKit 首屏、滚动与编辑 |
| 多标签和空闲 | 冷开、重复切换、峰值内存、关闭后稳定内存、CPU 与唤醒 |
| 空间切换 | 选中状态更新时间、目标编辑器挂载时间，以及实际操作可用性 |

比较冷启动内存时，用同尺寸的独立 Release 窗口和相同夹具，分别测空窗、单终端及逐项增加内容后的稳定占用。
独立窗口使用 `make build:dev CONFIGURATION=Release`；该入口关闭并在成品中核查覆盖率插桩。
只看到 Release 优化级别或签名不能证明没有插桩；不得拿 Debug 安装包或覆盖率测试产物作同组对照。
重复冷启动，并在每次启动稳定后取多次样本。分开记录主进程、Shell 和确认归属的 WebKit 进程的物理占用，
RSS 只作诊断；不要把不同布局或活动状态的样本当成回归证据。
另测多项目长会话及关闭后的稳定占用。空窗或单终端的结果不能代替已打开文件、Git 和 Diff 的日常工作区。
多终端分别测「恢复后只显示首个」和「逐个确认实际绘制后回到首个」；另记整窗遮挡前后的 IOSurface 和稳定占用。
比较终端 CPU 时使用一致的分批输出，核对所有行与 Shell PID；不可见窗口、可见窗口和文件树连续滚动分开报。
文件树滚动分别核对可见行连续覆盖、原生输入推进和画面间隔；挂载更新次数或 XCTest 操作用时不能代替帧间隔。
比较 Debug 与 Release 时沿用相同目录、窗口尺寸、滚动方向和输入节奏，分别报告结果。

编辑器性能验收目标（不是已达成结果）：普通输入 P95 不超过 16 ms，
10 万行极端输入 P95 不超过 32 ms；折叠 Diff 热视口几何在 Debug 下 P95 不超过 32 ms。
滚动帧与主线程连续占用的目标为 16.7 ms。
本机真实 Git 的 1,000／24,000 行 Staged、Unstaged 至少各做 30 次热样本，
独立测冷启动、语法颜色稳定时间、原生首帧，不把模型就绪时间当作实际绘制时间。
多标签测试要记录 RSS／retained heap 峰值、关闭后的稳定占用，
不保留看不到的富文本布局，也不以缓存命中取代内存释放证据。
解析器冷启动先完成独立预热；关闭标签时直接检查所有者及其 Tree-sitter 树对象已释放，
并记录持有期间与关闭后的进程堆变化用于诊断。共享 XCTest 进程的全局堆还包含其它
异步测试活动，不能用全局分配差值推断某个已析构的语法树仍存活。
原生文件标签跨 0／8／16／32 MiB 测试应检查完整保存后重开字节，再检查关闭释放。
完整 App 的近 32 MiB 复验以键盘编辑、保存、撤销、再次保存、关闭和重开验证结果，
测试进程分块生成与验证 SHA-256，不从无障碍接口读取全文。对照 App 及其子进程的物理内存，
并区分打开、输入、写入和关闭阶段；XCTest 动作耗时包含界面同步，不能当作纯写入时间。

```sh
BAILEY_LARGE_EDITOR_BENCHMARK=1 TEST_RUNNER_BAILEY_LARGE_EDITOR_BENCHMARK=1 make test:ui CONFIGURATION=Release \
  ONLY_TESTING=BaileyUITests/EditorNavigationUITests/testMaximumPlainTextPreservesNativeInputSaveUndoAndReopen
```

要区分普通删除与恢复已保存正文的成本，用同一份接近 32 MiB 的 Unicode 源码做配对测量。
首尾各 30 对，交替顺序；两组都插入再删除同一个字符，只有一组保留等长的首字母修改。
`FILETAB_DELETE` 只计原生删除同步耗时，不含插入、状态断言、恢复夹具或上屏。

```sh
BAILEY_LARGE_EDITOR_BENCHMARK=1 TEST_RUNNER_BAILEY_LARGE_EDITOR_BENCHMARK=1 make test CONFIGURATION=Release TEST_WORKERS=1 \
  ONLY_TESTING=BaileyTests/NativeFileTabTests/testThirtyTwoMiBFileTabActuallyEditsAndPublishesExactLocalBytes
```

大文件标签关闭后 RSS 不回落时，先核查真实文件／TextKit 所有者、旧 `NSTextStorage` 的正文长度，
再用 `vmmap` 区分 `Malloc Large/Small (empty)` 驻留页与实际物理占用，
用 `heap` 区分活跃分配与分配器碎片；不能把空闲驻留页当成仍存活的完整正文，
也不能仅凭 `leaks` 为零就忽略仍可达对象。
原生 ImageIO／Core Image 的可回收驻留页也可能显著抬高 RSS；
重复图片会话同时记录 `TASK_VM_INFO.phys_footprint`、峰值 RSS 和关闭后的弱引用，
区分进程实际记账内存与框架的可回收驻留页，不能仅凭任一指标认定没有泄漏。

在同一机器、配置和公开／合成样本上前后比较，记录提交、系统、硬件、屏幕、字体、布局与缓存。
Debug 与优化构建分开，冷开和热操作分开；按实际改动选择小／中／接近上限文件、长行、密集高亮、大变更、
多标签和本机／SSH，包含受影响的空内容、Unicode、二进制和超限边界。
用 `make test:TextFindTests CONFIGURATION=Release TEST_WORKERS=1`（替换为受影响的宿主测试类）测量优化后的 App。
仅隔离宿主构建启用 `ENABLE_TESTABILITY=YES`；测试驱动保持普通编译，App 保持 Release 优化与整模块编译。
正式 Release 不启用测试接口；宿主性能测量不能替代独立 App 的 GUI 内存验收。

Git 完整刷新对照使用临时 1k／10k／100k 文件工作树，分别记录核心可用与详情发布。
每组丢弃两次预热、记录 30 个样本，逐次核对变更、历史资格和忽略路径；这是状态模型测量，不是界面首帧。

```sh
BAILEY_GIT_REFRESH_BENCHMARK=1 TEST_RUNNER_BAILEY_GIT_REFRESH_BENCHMARK=1 make test CONFIGURATION=Release \
  ONLY_TESTING=BaileyTests/GitStatusModelTests/testReleaseStatusRefreshPhasesOnLargeWorktrees
```

关联工作树对照在 1／4／20 个真实 checkout 上混合执行无变化刷新与当前文件改动后的完整刷新，
核对实际 Graph 工作树行和核心资格；另用本地和上游各含 12,000 个独有提交的分歧历史覆盖可达性开销。
该用例报告状态模型端到端时间和 Git 子进程 CPU，不等同于 GUI 帧或磁盘读取字节。

```sh
BAILEY_GIT_WORKTREES_BENCHMARK=1 TEST_RUNNER_BAILEY_GIT_WORKTREES_BENCHMARK=1 make test CONFIGURATION=Release \
  ONLY_TESTING=BaileyTests/GitStatusModelTests/testReleaseLocalRefreshWithManyActualWorktrees
```

会话快照对照用 1／10／50 个窗口和共计 1／24／200 个终端，检查两份实际存储、稳定的历史键、
写盘次数和字节，以及恢复准备与退出最后一次保存。不读取个人终端历史；使用专用临时 HOME 开启测试历史。

```sh
home="$(mktemp -d "$PWD/.build/bailey-persistence-bench-XXXXXXXX")"
mkdir -p "$home/.config/bailey-dev"
printf 'terminal.restore-history = true\n' > "$home/.config/bailey-dev/config.toml"
BAILEY_SESSION_PERSISTENCE_BENCHMARK=1 TEST_RUNNER_BAILEY_SESSION_PERSISTENCE_BENCHMARK=1 \
  TEST_RUNNER_HOME="$home" TEST_RUNNER_CFFIXED_USER_HOME="$home" TEST_RUNNER_ZDOTDIR="$home" \
  make test CONFIGURATION=Release \
  ONLY_TESTING=BaileyTests/SessionStoreTests/testReleasePersistenceAtWorkspaceCapacity
```

空间切换由 `NativeContentIdentityIntegrationTests/testSpaceSwitchMountCostWithOpenProjects`
在同窗两个空间各打开 8 或 100 个真实本机文本标签。每档两次预热后交替 30 次，分别记录选择调用和目标原生编辑器挂载，
核对标签栏与编辑器对象的复用。挂载时间不等于屏幕首帧或动画帧率；
切换空间后的项目、编辑器和 Files 选中由完整 App UI 用例核对。

热操作至少重复 30 次，记录样本数、中位数、p95 与最差值；少量冷启动只报中位数和最差值。
代码编辑性能要分别测裸原生视图与真实加载 Tree-sitter 着色的文件，
不得拿前者的输入延迟代替后者；同步核对正文原字节及解析后的语法树。
长行分别记录原生通知范围、实际字符范围、输入返回与树就绪；树就绪不是正确颜色的显示帧。
Diff 比较真实视口和源范围，分别计两侧、折叠展开、删除占位及离屏释放；保留原字节和颜色正确性。
`DiffFoldLiveMutationTests` 核对增量行类型索引、装饰投影及混合换行符变化后的 Git-LF 坐标一致性；`NativeDiffTabTests` 对十万行 TXT／Swift 首、中、末各 30 次真实输入，以及包含折叠与删除行的结构编辑，分别断言 P95 不超过 32 ms。
每次输入和撤销均比较全文 UTF-8 字节；字节核对与原生输入分别计时。
原始 5 MiB 读取边界与解码后 5 MiB 解析树保留预算分别测，不以整篇投影查询替代滚动。
密集短行把索引更新与原生编辑计时分开，进程累计峰值不能冒充单次编辑的分配量。
`NativeEditorLayoutTests` 用真实原生文本校验同宽行缩短、失去最后一个最宽行、折叠与换行；100,000 行同宽文件的重复输入对照
用 `TEST_RUNNER_BAILEY_LINE_WIDTH_BENCHMARK=1` 单独运行，仅记录行坐标及测宽更新的 CPU，不代替界面输入延迟。
用 Instruments Time Profiler 查 CPU，卡顿但 CPU 不高时查等待；
涉及并发调度时核对实际 actor／线程执行和任务拥塞，必要时使用 Swift Concurrency 仪器。
用 Allocations 检查视图与缓冲生命周期。对照主线程最长连续占用、热输入尾延迟、
后台任务数／待处理字节及关闭后资源回落；异步返回快不代表用户操作已真正完成。
确需阶段对齐时才增加轻量 signpost，不先搭埋点框架。

## 容量与长会话

Files 容量由 `FileTreeTests` 在真实 1k／10k／100k 本机文件目录中挂载原生 `FileTreePanel`，
核对末项滚动、固定视口、非选中焦点与无意外打开，并分别记录创建、同步、挂载、滚动及宿主峰值 RSS；
原生高对比浅／深外观的行背景与 Focus 边框也在该宿主类以位图验证。
目录游标核对同批读取顺序、草稿、折叠路径及 Git Changes 共享投影；平铺根目录验证直接沿用行时的排序、符号链接和原值隔离。
重复刷新保留选择且不重建未变行的索引，改名后核对新旧路径定位。
这些是单次原生组件基线，不代替完整 App 的长期 Instruments 内存和帧间隔测量。
本机事件压力样本另对比 1k／10k／100k 普通写入通知与 6,002 可见行的真实改名。
每档采 30 次热样本，核对目录读取数、实际行和索引发布；合成批次不代表 FSEvents 的实测交付量。

```sh
BAILEY_FILES_EVENT_BENCHMARK=1 TEST_RUNNER_BAILEY_FILES_EVENT_BENCHMARK=1 make test CONFIGURATION=Release \
  ONLY_TESTING=BaileyTests/FileTreeTests/testReleaseLocalFileEventBurstsAtScale
```

目录交互另覆盖 6,002 行 Files 热展开／折叠与重新同步、5,701 项 Git Changes 的折叠与缓存仓库切换、
4,000 文件与多提交混合历史的原生视口、精确滚动高度、焦点移动时的偏移及滚动宿主身份，
6,000 项远端目录选择器的连续导航。
多项目压力验收先生成全部独立 Git 仓库，再挂载 Files／Git 面板及真实源码编辑器；
夹具 IO 不计入 UI 测量，手动同步布局／绘制在独立 autorelease pool 内执行，
宿主结束时先解除窗口内容绑定再关闭窗口。
双仓库各 24 个标签与 3,000 项变更，
四仓库各 30 个标签、10,000 项暂存／未暂存变更与 301 个提交；每组分别执行展开／折叠切换及历史展开，
核对可见原生编辑器、文档身份和磁盘字节；展开／折叠以原生 Graph 高度及身份为准，关闭后核验正文清空、
原生视图退役和全部 FileTab 所有者释放。
可选长会话用例扩至 20 个实际仓库、200 个真实源码编辑器、100,000 项资源文件变更及 10,020 个提交。
先核对每个编辑器的当前原文树、真实可见区完整着色和独立 Swift 颜色锚；
切走后确认旧语法所有者释放，原生 worker 不可再读。
逐仓库加载实际变更和全部历史，重复切换、展开和折叠共 500 次。
随后保持同一会话，定时切换、远滚、输入和撤销，逐次核对原文与磁盘字节；
在 1／5／15／30／60 分钟及请求终点记录实际时间、RSS、物理占用、活跃堆、CPU 和唤醒。
关闭所有项目后确认视图、文档和语法退出，另采样回落。

```sh
BAILEY_WORKSPACE_LONG_SESSION=60 TEST_RUNNER_BAILEY_WORKSPACE_LONG_SESSION=60 make test CONFIGURATION=Release \
  ONLY_TESTING=BaileyTests/GitPanelVisibilityTests/testTwentyProjectsWithTwoHundredMountedSourceEditorsAndRepeatedResourceRelease
```

参数为固定 500 次操作后的活跃分钟数（1–60），不含夹具生成、预备操作或关闭后的稳定观察；
完整 60 分钟要求执行器能容纳额外时间，短资格试验不能算通过该检查点。
该用例在原生宿主内执行，不替代完整 App GUI 的长期内存和帧间隔测量。
Git Changes 另以 2,001 项真实变更核对树／列表、暂存与未暂存同路径、跨区游标、窄／宽面板与字号组合的原生滚动定位。

CSV 容量回归由 `DelimitedTablePresentationTests`、`DelimitedGridInteractionTests` 等核对实际实现的行与单元格，
不以 NSTableView 行复用推定列虚拟化。512／4096 列 × 200 行、十万行 × 8 列检查首屏、32 次双轴定位、
各适用轴 32 次连续滚动及窄宽切换，逐格核对可见值和选区，记录物理内存、RSS 和操作耗时。
列数缩小／恢复、字号变化后检查末列及表头几何，宿主核对末格编辑、拖动插入线、取消与过期投影。
原生表格仍需维护所有列，列虚拟化不消除几何遍历开销。
`DelimitedTableIndexTests` 核对逗号、分号、Tab、引号内换行、超长记录和真实歧义；
`CSVPreviewUITests` 验证极宽真实文件的表头识别、单列跨列拖动、保存及 Undo／Redo 原字节。

### 编辑器与原生资源

编辑器回归必须覆盖下列实际结果，不能只检查状态字段：

- **性能与坐标**：`NativeEditorLayoutTests`、`TextCoordinateCorrectnessTests` 与 `TextCoordinateIndexTests` 覆盖 382／1,000／10,000／100,000 行，
  折行两态、文首／中／末各 30 次编辑，以及至少 17 次交错远跳；
  检查滚动条、长行横滚、Unicode 命中及撤销后的真实字节；行索引另核对大段粘贴、删除跨块和 Git LF 快照隔离。
  行号栏核对连续更新、切换真实字体、位数边界和折叠留槽，保持精确宽度。
  `SourceFoldingTests` 核对大量同层单行节点后的折叠边界，以及编辑或切换语法后旧任务不会发布，涵盖 CRLF、单独 CR 和 Unicode。
- **十万行真实工作区闭环**：
  `NativePaneRetentionIntegrationTests` 在真实原生工作区验证十万行的首／中／末定位、编辑、
  Undo／Redo、保存和关闭后的对象释放；
  `EditorNavigationUITests` 保留完整 App 的远距键盘导航与 ⌘S 接线，不再重复创建十万行 GUI 夹具。
  Release 性能仍须独立测量首次可见时间、内存、CPU、滚动缓存与关闭后的 heap；
  `leaks` 不能证明仍可达的 FileTab 已释放。
- **窗口生命周期**：直接关闭已关联工作区的原生 `NSWindow`，验证关闭通知同步注销窗口与项目、
  清理文件所有权，而不依赖 SwiftUI `.onDisappear`；重复清理不得覆盖最后窗口快照。
  保存／恢复回归还须覆盖窗口关闭和重新打开，避免只修内存而破坏快照语义。
- **原生资源生命周期**：验证 Dock 重挂载复用编辑器；
  关闭文件或项目后，标签所有权解除、滚动容器不再持有旧文档、旧语法解析停止，
  窗口销毁后原生视图和文件可释放。覆盖旧 `NSScrollView` 仍被外部持有、外部重载、
  内容转为二进制和反复关闭等条件。AppKit／SwiftUI 可能延迟释放 `NSView`，
  不能用单次短时间内未析构判定泄漏，也不能用 XCTest 对象释放代替长期内存回落。
  独立 Release 仍须提供打开／关闭／重开后的 heap、Allocations 与真实 GUI 证据。
保留已有增量高亮、懒加载、刷新合并、视图复用及 SSH 批量操作。
优化不能牺牲编辑内容、超时反馈、机器身份、Unicode 坐标、撤销和无障碍。
测量日志可能包含用户数据，分享前脱敏，不默认入库。

没有测量就不宣称提速。历史数据是带环境的观测，不是永久预算；当前没有统一内存硬阈值。
实验和失败证据留在对应 Feature 资料，长期文档只提炼会影响后续行动的约束。

### 编辑器语法基线

`BaileyTests/SyntaxParserBaselineTests` 用同一 Tree-sitter runtime 和 grammar 比较输入与增量；
`BaileyTests/SyntaxNativeBaselineTests` 分开验证真实后台视口查询、谓词、嵌入 token、TextKit 属性及离屏绘制。
使用 Release 宿主测试；语法容量组需在 shell 和 XCTest runner 都设置 `BAILEY_SYNTAX_BASELINE=1`。

```sh
BAILEY_SYNTAX_BASELINE=1 TEST_RUNNER_BAILEY_SYNTAX_BASELINE=1 make test CONFIGURATION=Release TEST_WORKERS=1 \
  ONLY_TESTING="BaileyTests/SyntaxParserBaselineTests BaileyTests/SyntaxNativeBaselineTests"
```

工作区组合测试共享进程查询缓存。验证选中文件后、编辑器挂载前的冷查询时，
单独运行 `HighlightQueryCacheTests/testDirectSourceOpenStartsQueryBeforeMountWithoutSeedingPreviewOrRestoredFiles`，
并确认日志记录 `swift_initial=cold`。组合内的暖读只证明原查询复用。

回调次数和复制字节只衡量输入桥。属性和离屏字形都不等于有色首帧；
实际帧须用授权的独占 Dev 窗口，先校准纯文本与预期 token，再用完整帧显示时间报告观察区间。
只获目标窗口流不等于证明整块屏幕无遮挡。

### 图片长会话

图片长会话通过 `BAILEY_IMAGE_LONG_SESSION=1` 与 `BAILEY_IMAGE_ACCEPTANCE_ROOT` 启用真实样本的字节上限、100 次开闭和 90＋30 秒 GIF 播放／暂停重挂载，记录首次像素、CPU 和分组 RSS；图片标注另对真实 6000×4000 底图执行 300 次滤镜、开闭与退役，记录 RSS、physical footprint 及各所有者释放。

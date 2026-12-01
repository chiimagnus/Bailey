# P2-T3 着色差分与首屏证据

## 根因与改动

旧流程先把正确颜色交给 TextKit 临时渲染属性，窗口画面却晚约一秒。
M1 Pro、macOS 27.3、同一真实窗口，Bailey 与标准 NSTextView 均可复现；
控件挂载前已有正确属性则可在首个捕获的字形帧着色。
旧 Debug Swift 文件处理→字形 57–67 ms，→正确色 1057–1065 ms，临时属性写入后仍延迟 722–731 ms。
新热标签接到真实视口查询仅约 0.207 ms，首字形到正确色仍约 1 s；旧保留文本 0 ms，旧单键编辑约 298 ms。
锁定特征和阶段时钟，并未证明某个具体私有 AppKit 计时器。

| 已排除的临时方案 | 可见结果 |
| --- | --- |
| 局部 needsDisplay 或仅失效布局 | 背景或视口已更新，原字形仍晚约 720–732 ms |
| TextKit validator、显示段落专用替换 | 空或延迟回调，不会及时刷新实际可见字形 |
| 文件打开时提前猜测视口着色 | 原生首次 WillLayout 尚未建立准确源码范围；不猜测、不阻塞文字 |
| 每次普通重选按 textColor 重设底色 | 原生 getter 可能读第一个 token，而不是底色；真正属性迅速显示后又被整篇设色擦除 |

收据相对于被 Git 忽略的 `.build/editor-syntax-performance/P2-T3/attribution`：
旧单路径 `run.RZ3ssaXH`、`run.6RsPcvJt`、`run.l3Dqzkmz`、`run.UOldex9Y`；
无 AX 干扰与标准控件对照 `candidate/frozen-run.kPbSCIVj`、`visible-control/run.MtJBJWlb`；
旧真打开和按键 `warm-gate/run.wz3aFwxY`；
其他诊断 `native-projection/modes.result`、`visible-projection/run.SxQgFZgO`、
`public-storage-control/run.bKs0p4zs`、`base-palette-owner/{run.ZDVmPDKu,typing-control.result,pieces}`。

当前只从现有源码所有者的真实视口产生一组着色差分。普通段落提交实际 NSTextStorage 前景；
已投影的长段与 Diff 保持各自原生临时属性，同用差分、优先级和单一原生编辑器，不引入第二份颜色缓存。
编辑、退出原生布局或改变投影时，在旧坐标仍可用时退役旧前景；底色只因真正调色变化更新。
仅删真 foreground，保留背景、关注范围、标记、Undo 与字节。
恢复样本中删除 65,537 个码元可把尾部旧临时色移至首位；修复以原生 TextKit 范围退役旧色并保留背景。
旧方案单个 32 MiB 结构连接会重复扫边缘；复用同一次原生段落信息后，
基线／初版／修复的三轮 Release AppKit 中位数为 259.055／338.673／251.113 ms；
未见明显峰值 RSS 增加，实际 Debug Bailey 约 253.4 ms、从中产生 8,192 码元的原生块。
17,680 个 Foundation CRLF／Unicode／EOF 范围与独立预期一致。是极端连接，不是普通按键绝对预算。
收据 `atomic-crossing/single-a-b`、`native-range-retest-dir`。

冷查询归进程唯一共享，直接从 Files／Finder 新选源码就开始固定查询，早于接受正文约 28–31 ms；
不让预览、恢复后台标签或普通读取提前创建颜色工作，更不等待查询才显示文字。
发行关闭覆盖统计：完全同一 Swift grammar/query 的七组 C 对照，`ts_query_new` 覆盖开／关中位数 110.531／83.457 ms；
查询文件读取不超过 0.109 ms。Release Dev 收据校验 App／runtime／grammar 无 LLVM profile/coverage sections，
未改应用默认构建设置。实际 19 个合格的单 token Swift 小样本：
固定编译 84.684／88.008／91.177 ms、可见查询提交→返回 0.241／0.313／0.412 ms、
前景事务 0.146／0.162／0.178 ms（最小／中位／最大）。
收据 `early-source-open/query-coverage.result`、`release-parity/run.XtITVr5T`；
后者独立 Swift 20 个固定单 token 试验（3 个诊断不并入）：保留一次外部系统窗口干扰，
首 token 经验 P95 70.636–80.794 ms，不作为完整首屏证据。

## 真实首屏：只接受原生窗口像素

同一签名 coverage-free Release Dev、同一个采集器，捕获 `AXTextArea ∩ AXScrollArea ∩ 自有窗`（实际 446.5×539 pt）。
每种语言两种生成短源码形态分别用同字节纯文、空白、独立稳定语法源图像确定应着色区域。
窗口身份及几何、真实有效帧、相邻空白帧、每个 source tile 都验证；不读桌面像素或系统候选窗口。
下表为 DisplayTime 的原生窗口完整采样，不是物理面板扫描，也不是整个语言／文件体量分布。

| 样本 | 第一次实际全视口精确命中 | 附加的预声明「连续三帧逐位相同」 |
| --- | --- | --- |
| 冷：8 Swift、6 Go、6 Markdown，20/20 均资格有效 | 从接受正文起经验 P95 73.524–82.413 ms，最大上界 87.357 ms | 18/20 上界 ≤100，1 确认超时、1 不确定；P95 99.117–107.483 ms，未证实 ≤100 |
| 热：三种语言各 7 个真正新标签 | 21/21 首帧或紧邻帧（12 同／9 下一），最大字形→整页颜色 9.314 ms | 15/21（10 同／5 下一／6 晚），未达 95% |

两个严格冷长尾均已分别在 82.413／87.357 ms 出现过真正全视口精确色。其后的异样帧，
独立首 token 原始颜色的最大通道偏差为 2/255；其他格仅保留摘要和 ink/chroma 证据，不推断全页该阈值。
冷后续 2,256／1,720／1,730 个合格帧未发现任何预先确定的格重现纯文摘要。
热保留全格 sampled RGB：Swift 230 帧／8,011 个有强色差的格，Go 244／12,626，Markdown 241／3,040；
没有格恢复成同几何纯文字，最大通道偏差分别 9／11／9。独立稳定对照本身也有 9／11／9；
此前预声明的 2/255 全格容差因此拒收，而不是放宽或替代严格评分。
完整首屏的首次精确数据来自原始样本读回，不替换连续逐位诊断、不删长尾，不再重复冷数据以改分数。

单语首个完整冷帧上界中位／最大：Swift 78.285／87.357 ms，Go 37.803／46.744 ms，
Markdown 34.556／36.747 ms。这是各 6–8 例，不报告单语 P95。
热各 7 例，同／下一帧：Swift 2／5、Go 4／3、Markdown 6／1。
下表分别报告 XCTest 发起真实 Files 点击到字形、到全色、两者差（中位／最大，ms）；
绝对时间含 XCTest 调度与 AX 等待，不当作应用收到点击后的绝对处理时间。

| 路径 | 到字形 | 到全色 | 字形→全色 |
| --- | ---: | ---: | ---: |
| 冷 Swift | 605.566／637.963 | 652.583／685.793 | 47.088／61.274 |
| 冷 Go | 611.475／623.503 | 620.426／636.986 | 9.079／20.524 |
| 冷 Markdown | 577.919／601.583 | 586.933／610.791 | 9.254／9.493 |
| 热 Swift | 651.651／667.792 | 660.808／669.661 | 8.558／9.314 |
| 热 Go | 651.970／665.148 | 660.427／673.521 | 0／9.239 |
| 热 Markdown | 651.825／677.960 | 651.879／677.960 | 0／8.593 |

原始凭证在 `whole-pane/{build.ZxgTDSTn,cohort-cold.ZL7jVgnS,cohort-warm.r7f6cuFu}`；
保留声明、每次实际测试／窗口、`first-exact-analysis.result`、严格 `matrix.result` 与 `after-first-audit.result`。
所验生产补丁 SHA-256 `6f9e7e783d670426b0f453fa6fbf92a2497d429fa66f491d11812756f4a4d746`；
签名 Release App 可执行 SHA-256 `e2191bcaeb7a51675798edf453092f361295dd79ac6ef0a3eeefa6c98cc501df`。
两次构建只用于测试，未安装或运行正式版。

### 原生宿主与交互

签名 Debug 宿主 117／0／0：原生源码图层、不可见标签释放、临时与正文色跨边界、Diff donor、输入组合、保存和语法缓存。真实输入边界样本 33,554,431 bytes 与十万行源码按原件只读，测试副本的载入、修改、关闭重开通过，原件 SHA-256 未变。收据 `attribution/final-host/run.LQ75FZlD/host.xcresult`。

P1 持久观测改为核对实际 NSTextStorage 的前景，不再错误等待已替换的临时属性；不改变原有原生 glyph raster 计时或把它当成可见屏幕。旧观测 0／2、修复后 2／0，含纯文本负对照、实际 Swift 关键字与 Markdown 注入语言。原 P1 历史测量仍保留。
收据 `attribution/final-host/oracle-current.012TVWKQ`、`oracle-corrected.0k2JmxbA`。

传统真 UI：纯文与 Swift 像素差异代码未改字节；同一源视口实际浅→深→滚动→浅，独立同字节纯文控制零语法色。浅色截图有抗锯齿，按独立原样本的前景／底色一致混合核验，不用任意接近 RGB 判定。独立 Go/纯文对照的相同几何 228 个有效像素，真实 Files 行改名 Swift→Go 后 228/228 匹配，原路径删除，三份原始字节均精确。此处验证稳定像素，不计入帧时延门限。
收据：`attribution/remaining-visual/run.vOkeE24B`（其中既有真 UI 测试通过；附带初期诊断不通过），`run.ovd4y3AP`（主题／滚动核对通过；旧 Go 单点色阈诊断保留），以及 `attribution/rename-only/run.pQ0z4Jv2`（1／0／0）。

### 真实连续输入

隔离签名 Dev 的真实操作使用已启用的 Apple 拼音及物理按键码，不粘贴 Unicode。
四次连续原生编辑后，最后 Backspace＋c 操作到正确窗口色的观察区间 25.057–34.225 ms；
依据 413 个同一关键字的独立原色色像素，非普通输入 P95。原生拼音在真实引号视口中
显示 9 个组词变更格与确认后 5 个变更格；不捕获系统候选浮窗。
组合和确认期间磁盘不变；一次当前编辑器 Undo／Redo 正确，显式保存精确 UTF‑8；
本次实际输入源还原经过退出后独立读取验证。收据 `whole-pane/input.Q8nT9bvx`。
切回没变更的保留源码和一次普通按键此前也有窗口首帧证据：`product-gate/run.XOMbkaam`。

## 代表性真文件：P2-T3 尚未过门

已提交的前景差分改善保留；上面的短夹具通过不能外推。58,273 B 的真实 Swift 源码，5 次暖打开全部晚于紧邻帧，字形到整页正确色 16.876–24.709 ms（实际帧间隔中位 8.923 ms）；前两帧 268 个强色格仍是纯文。独立近 64 KiB 的 3 种语言 Host 已核验实际字节、逐视口配色和同步输入/布局，不能代替显示像素。滚动小样本也不能报告 P95。

| 未采用的实验 | 真实结果 |
| --- | --- |
| 只提前交接解析／真实视口，或只提前采用现有暖查询 | 58 KiB 暖首屏各 0/5；两者联合，查询已在主循环首轮绘制前完成，但整色仍晚 19.626 ms。真实滚动必须等 TextKit 新排版，clip 原点改变时仍提供旧视口。 |
| 在 Source 容器 `viewWillDraw` 消费单次现成色 | 同帧信号与外观改变共现，严格两次对照不合（正式 1/3、2/5，不据事后选择通过）。真实 AppKit 证实：只提交前景可暂时消掉当前行背景，哪怕正文、选区、基础主题及 `viewportRange` 没有变；下一次原生布局才恢复其行盒。没有采用。 |

尚未证明无等待的原生首布局合并：新文档在首次布局前并没有权威可见范围；将未就绪内容隐藏、猜测范围、缓存旧行盒或在绘制中强制重排均不采用。公开临时着色/validator 已单独否证；只在存在可靠、不会重建布局的真实 native 表面入口时再测。独立等价归并在六份实际文件的 Release 配对中逐 run 一致；Swift 两份各两轮（每方法 n=30）前景归并 P95 2.420–2.770 ms → 0.623–0.708 ms。其余接近微秒级，其中稀疏 C 约 +0.7 µs。此非实际像素门槛。仍需具有代表性的严格全 pane 暖首开、实际滚动/编辑和冷近 64 KiB 证据，P2 不因此核销。

原始证据在 `attribution/representative`（Git 忽略）：基线 `representative-warm-swift.U6dK0KCQ`；阶段 `representative-warm-swift.{HGQHOQ25,2Qmju1k3}`；失败对照 `representative-warm-swift.{IhPfns3j,ZsnML6hb}`；原生背景/调色 `backdrop-host.p6eoSdUS`；六实物 `host.RPWEo5MV`；归并 A/B `foreground-paired.8OgAL76s`。

## 阶段回归与边界

- `5deb99a9` 定点集成 Host：497 通过、0 失败、4 跳过（3 个未配置授权的 Windows SSH、1 个可选 JPEG 长会话）。含坐标、文件持久化、七格式百次切换与关闭、内容归属、查找、Git 历史与 Diff、Markdown 跳转；同源码原生导航／查找 UI 5/0/0。原始凭证 `attribution/final-p2-{nine.5r2uPxLR,navigation-find.WDjh2Xv3}`。
- `5ddc22af` Debug 独立五阶段回归 1/0/0：同一真实编辑、Undo／Redo、切换、保存、关闭与重开，在 reader、native parser、cursor 循环、谓词读取和提交前分别暂停，核对旧结果、树退役和同一文件字节。游标停点不代表所有长 C 调用实例。收据 `attribution/stage-blocked/build.UItp6no6`。
- 六实物原生离屏 Release：每文件 30 次输入，P95 0.862–1.243 ms（同步调用，不等于事件到屏幕；单次最慢 20.139 ms）；三近 64 KiB 文件各 30 次真实范围变化，AppKit 布局 P95 3.008–3.574 ms，89/90 次需新查；另一路 5 ms 间隔观察 native 前景，非显示像素。不要用这些数据替代代表性滚动帧矩阵。
- `033a5988` 就地裁剪只改前景范围归并；独立定点 Native Host 8/0/0，标准 `make build` 与签名验证通过。收据 `attribution/representative/range-only-native.lf3fgK6f`。
- `033a5988` 的无探针、同构建参数 Release A/B：同一 58,273 B Swift 文件各 5 次暖开，首次字形或紧邻实际刷新完成整色均 0/5。字形到全色基线中位 18.029 ms（17.231–27.174），优化后 19.333 ms（16.220–27.029）；帧间隔中位 8.799／8.966 ms。两臂独立同字节对照各 561 格无差异，稳定色相同；每次首次字形和首次完整色的 2,684 个当前行底色像素均逐位正确。证明保持画面，不把 CPU 归并改善当整窗同步通过。收据 `attribution/representative/resolver-matched.qYqcWXvs/strict-paired-result.txt`。
- 本阶段未 Go：上面的真文件门槛仍未通过。没有改动阈值，没有开启 P3。

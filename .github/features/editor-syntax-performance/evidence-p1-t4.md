# P1-T4 原生增量和坐标

基线 `bdeb9ea3`，M1 Pro／macOS 27.3。实际使用 SourceContentStorage、NSTextView 插入和 Tree-sitter，
不是直接修改字符串冒充原生编辑。

## 证据与决定

属性修复前后分别观察 NSTextStorage。1 MiB 长行首的真实单字编辑是 `{4,1}`，
修复属性后范围扩大到整段。相隔两个长度不变的修改合并到一次通知时，修复前是 `{12,32}`，
最后一次单编辑意图只有 `{43,1}`。用原文重放确认前者包含两处字符；混属性编辑保守涵盖其范围，
直接全删报告新范围 `{0,0}`、delta −46。由此使用真正聚合的字符范围，只有精确匹配时才记录已知旧字节。
正常输入、IME、Undo/Redo、多选、批次和全删未出现无法验证的 Native 范围；不假称异常 guard 已命中。
若 Native 范围或旧坐标确实不可信，沿现有退役入口重建当前语法，不能留旧树或猜增量。

正常 LF／CRLF 查原生行索引（旧终点先读，新点在索引更新后读）；只在行语义不同的文件准备独立 LF 索引。
移除独立的 `TextCoordinateIndex` 和对应普通文件扫描，不跨编辑保存原生数组副本。
新增 LF 逻辑仍是共享实现；一百万行原本每个普通文档冗余的两组 Int 至少约 16 MiB 元素存储。
未把这一逻辑体量误作实际分配追踪。Tree-sitter 仍要不可变快照，32 MiB 词元的重解析不一定局部。

## 同夹具结果

Release，1/8/32 MiB 单注释长行与同字节的 32 B 密集短行，各首、中、尾真实替换一个字符；
独立进程运行同 SHA 夹具，观察 NSTextStorage 只取元数据，不额外复制段落。
原生返回、树就绪、进程 CPU 和累计峰值分别记录。一次候选遇到 10 核机器负载 34.53，只用于正确性，
不纳入速度对照。最终对照退出时 1 分钟负载 4.81／10 核，CPU 约 72% 空闲；每位置一次，非 p95。

| 单长行 | 首部原生返回 | 中部原生返回 | 尾部原生返回 |
| --- | ---: | ---: | ---: |
| 1 MiB | 45.10 → 25.75 ms | 10.64 → 3.73 ms | 4.39 → 2.03 ms |
| 8 MiB | 180.14 → 66.13 ms | 68.35 → 12.32 ms | 20.76 → 1.95 ms |
| 32 MiB | 726.36 → 262.47 ms | 263.46 → 42.45 ms | 74.79 → 2.18 ms |

32 MiB 长行首部原来将 33,554,432 码元（64 MiB 的语法旧范围）交给解析，真实替换仅 1 码元。
语法输入现在使用真实范围；AppKit 修复属性后的通知仍可能很宽。32 MiB 首／中／尾的进程 CPU
分别为 1239／746／556 → 747／527／487 ms；尾部原生返回后，真实树仍需约 484 ms。
百万行固定短行原生返回约 0.32–0.43 ms，峰值 RSS 为整轮 570.8 → 506.0 MiB，不能归为单本文件或单次分配。
极端长词元仍有明显耗时，未达到普遍的同帧目标。

结构微基准单独按原生/LF、首中尾配对插删（每条件 n=14）。
10k、100k、1M 行最慢 p95 分别 0.039、0.277、3.549 ms，只含索引更新，不含 NSTextStorage 和解析。
证明这组负载没有理由再造一套树；不能推断同规模的任意系统输入都在帧预算内。

最终产品标准 `make build` Debug 构建和签名通过，未安装；Release 容量对照 1/0/0、
结构索引 1/0/0，主实现的定点 Release 26/0/0、最终候选的定点 Debug 29/0/0。
原生混合终止符、IME、多选、真实长行排版、旧输入取消、原字节、Diff 与 21 种 grammar 的结构均核对。

当前不核销可见颜色的时间点、单次 malloc 追踪、所有真实语言的像素表现或排队世代取消；
P1-T1 的属性到像素延迟仍留 P2/P3 对应任务。

原始数据、独立 XCResult 摘要和短命探针在 `.build/editor-syntax-performance/P1-T4/`。
容量对照的 `native-matched-probe.swift` SHA-256
`bcdb270e868e289dcf57384746eea42d94c4f52e1b060313a40ba88b4d8cc7dc`。
临时放到 `BaileyTests/Editor/SyntaxNativeEditProbeTests.swift`，
用 `make test CONFIGURATION=Release VERSION_FLAGS=SWIFT_ENABLE_BATCH_MODE=NO ONLY_TESTING=BaileyTests/SyntaxNativeEditProbeTests/testNativeEditNotificationAndParserAtRealByteCapacities`；
各版本单独选择此方法，可用现有 `SOURCE_PACKAGES` 固定依赖。

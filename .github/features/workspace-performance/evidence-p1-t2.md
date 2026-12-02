# P1-T2：命令面板文件评分与可见选择

产品基线 `c4a4c15262693ad0e4aaad5f5e16b1c8a1768d70`，仍在同一专用 Mac worktree。
`results`、`move`、`runSelected` 分别读旧 `filtered`；每次重读都同步遍历整个文件索引。
旧路径不是重复建索引，而是对同一个索引重复做相同查询。

## 改动前实测

macOS 27.3、Apple Silicon，同一 Release Bailey Dev、官方 `make test:ui`。
临时项目下有 10,000 个文件，键入同一搜索词后连续按 ↓ 30 次并按 Return。
超轻量临时探针只针对该隔离夹具的固定查询，按实际排名调用记录线程、请求时钟和候选数，不留在交付产品。
真实 UI 用例 1/1 通过（19.378 秒），Return 实际打开第 31 个文件，磁盘原字节一致。

- 30 次方向键期间完整评分 60 次，全部在主线程，共扫描 600,000 项，耗时约 617 ms。
- 单次评分中位数约 10 ms；整次共 63 次（首次、方向键、确认）。
- 驱动侧按键 P50／P95／max 为 159.931／181.999／263.357 ms；含 XCTest 事件发送和就绪开销，
  不是 App 内部可见选区更新／绘制帧延迟。驱动查询到预期行首现 1465.037 ms。
- `.build/workspace-p1t2-ui-before.log`、`.build/workspace-p1t2-ranks-before.log`；
  XCTest 结果 `.build/DerivedData-Dev/Logs/Test/Test-Bailey-UI-2026.12.01_23-12-20-+0800.xcresult`。

## 候选的真实输入回归

首轮候选只在后台评分一次，30 次方向键未重扫，但完整 UI 测试因 Return 未打开文件而失败。
XCTest 保存的 App 无障碍树显示目标附近的结果实际已滚入，搜索仍聚焦，确认没有让面板打开目标。
原生 TextField 可在 SwiftUI 更新后继续持有最先安装的提交闭包。
以已呈现的结果快照作为键盘读取源，而不是把某次 SwiftUI body 的数组捕获进提交闭包；
鼠标继续在真实行直接执行，所有入口校验查询所属项目和文件索引身份。
保留原生 `onSubmit`，没有截获输入法 Return；需同一完整 UI 路径重新通过才可接受性能收益。
原失败日志 `.build/workspace-p1t2-ui-after.log`，对应排名日志 `.build/workspace-p1t2-ranks-after.log`。

## 修正后的 Release 实际路径

原样重跑 10,000 文件／同一查询／30 次 ↓／Return，官方 Dev UI 1/1 成功（19.137 秒，Make 退出 0）。
实际打开第 31 个文件，未修改文本；同一采样窗口比较：

| 观察 | 基线 | 候选 |
| --- | --- | --- |
| 完整排名总次数／主线程次数 | 63／63 | 1／0 |
| 方向键期间完整排名 | 60 | 0 |
| 全部排名累计应用侧耗时 | 648 ms | 10 ms |
| 按键驱动 P50／P95／max | 159.931／181.999／263.357 ms | 143.555／163.738／168.194 ms |
| 查询开始到首行存在（驱动侧） | 1465.037 ms | 1497.128 ms |

驱动侧延迟包括 XCTest 本身，不能外推为实际帧时长。
已删除临时探针；确认实际键盘路径后才接受减量。
日志 `.build/workspace-p1t2-ui-after-fix.log`、`.build/workspace-p1t2-ranks-after-fix.log`；
XCTest 结果 `.build/DerivedData-Dev/Logs/Test/Test-Bailey-UI-2026.12.01_23-22-17-+0800.xcresult`。

## 最终状态

以当前窗口的项目 UUID 加固了已呈现动作的身份，避免两个项目中同名命令仍携带旧项目；
无探针的最终实现重新执行：

- 宿主 29 发现／28 通过／1 实网条件跳过，覆盖排名大小写、同名的自然排序、basename 优先、
  路径匹配、Unicode、取消、受控远端边界和原生滚动／焦点。
- 隔离 Dev 真 UI 4/4：10k 文件 30 次方向键后准确打开、改查询后不执行旧结果、磁盘与 Git
  变更实时刷新及鼠标打开、首次聚焦与 Escape，及 Close Panel 的活动区域路由。
- `make build` 返回 0，严格签名检查通过；未安装正式 App。
  日志 `.build/workspace-p1t2-host-scoped.log`、`.build/workspace-p1t2-ui-scoped.log`、
  `.build/workspace-p1t2-build-scoped.log`。
- 未设置已授权的 Windows／SSH 测试目标；本机性能不外推到实网。完成记录提交 `8aa5e58b`，
  本地待办和测量证据未加入提交。

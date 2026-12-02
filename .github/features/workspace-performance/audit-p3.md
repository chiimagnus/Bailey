# P3｜阶段审查

审查对象：[P3 实施计划](plan-p3.md)；当前计划状态见 [todo.toml](todo.toml)。
**结论：No-Go。** 本机行为通过；Graph 尾延迟与阶段级环境要求未核销，不标绿。

- P3-T1：eec62b43 将 Git 命令完成的观察从工作区根隔离到 Git 自己的叶节点；真实签名 Dev 的 AppKit/SwiftUI 对照保留 Git 同步、项目/标签切换和实际原生终端视图。窗口根/停车投影 30→0。见 [证据](evidence-p3-t1.md)。
- 事件范围：独立 viewport 两版不触发这条事件，不将旧拉宽问题重新归因于此。真实 Dev 3/3：30 次切换、实际 PTY/同一 Shell 及跨窗菜单；另有 12 秒隔离 PID 的 SwiftUI／Time Profile 记录。仍区分真实 UI 与前述同配置组件计数，不凭单 trace 外推比较。
- P3-T2：本轮一次 20 项目 Release 宿主 A/B 各 1/1，200 编辑器均释放；关闭后物理记账 336→290 MiB，但峰值 RSS 上升且 Graph 展开显示 P95 119→160 ms。详见 [本机配对及未验范围](evidence-p3-t2-preflight.md)。不宣称性能全面通过，不扩跑完整 GUI 或远端。
- 未添加常驻诊断、状态镜像或全局观察器；未停止任何系统进程、未安装或替换本地 App。

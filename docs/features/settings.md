# 设置与配置文件

本页维护普通偏好、配置文件和即时应用。新增设置或改变读写方式、默认值、传播路径时更新；
窗口快照见 [session-restore.md](session-restore.md)。

## Invariants

- **`AppSettings.shared` 是唯一生效的应用偏好来源。** View 不另存一份全局设置，
  原生表面由所属窗口应用变更。
- **配置不是工作区备份。** `~/.config/bailey/config.toml` 保存偏好，
  不承载项目快照或未保存文本。
- **写入不能破坏手工配置。** 保存偏好使用原子写入；失败保留原文件。
- **正式版与开发版隔离。** 正式 Debug／Release 共用 `chiimagnus.bailey`；
  测试采用 `chiimagnus.bailey.dev`，不读取或覆盖正式配置、语言、历史和 Bark 钥匙串。

## 设置界面

`⌘,` 和命令面板都打开同一个设置窗口。左侧按功能分为 General、Text Editor、Terminal、Browser、
File Manager、Git Manager、Shortcuts、Spaces，以及连接设置（端口转发、手机通知）。侧栏使用 SwiftUI `List`，右侧使用系统 `Form`；设置的选中态、背景与控件使用 macOS 样式和强调色，不随 Ghostty 主题改变。
设置窗口固定为 640 pt 宽，可拖动边缘调整高度。用标题栏箭头或 `⌘[`、`⌘]` 在本次 App 会话访问过的分类之间后退和前进；
后退后改选其他分类会清除原本可前进的记录。

General 设置 System／Light／Dark 外观、明暗 Ghostty 主题和「界面 → 字号」。
Text Editor 设置下表的编辑器、表格和阅读字号。折行作用于源码及支持可变行高的 Diff 文本表面，不改变富内容预览排版；分栏对齐限制见[Diff 布局](diff.md#折叠与滚动)。
Terminal 设置终端字号、等宽字体家族、光标、Option 和历史。
系统字体家族仅在首次展示 Terminal 字体选择器时枚举，其他页面和 App 启动不预载该列表。

### 字号与内容缩放

| 设置 | 作用范围 | 配置键 | 默认 |
| --- | --- | --- | ---: |
| 界面 → 字号 | Dock、项目、文件与 Git 面板、命令面板、标签与空间切换器、SSH 状态标题、自有悬停提示及工作区错误／只读提示 | `panel.font-size` | 17 pt |
| 终端字号 | Terminal | `font-size` | 17 pt |
| 编辑器字号 | 所有源码与 Git Diff | `editor.font-size` | 17 pt |
| 表格字号 | CSV／TSV 和 XLSX／XLTX 工作表 | `table.font-size` | 17 pt |
| 阅读字号 | Markdown 预览 | `reader.font-size` | 17 pt |

五组字号的范围均为 8–32 pt。源码与终端继续共用等宽字体家族，字号独立。
五组默认均为 17 pt。每组独立保存，调整界面字号不改变内容渲染器的字号或页面缩放。
界面字号继续使用原有 `panel.font-size` 配置键；Dock 等紧凑控件的比例以默认字号为基准，最低保留 75% 的尺寸。
Alert、Sheet、Popover 和右键菜单不参与此缩放，沿用 macOS 标准字号及控件尺寸。
Window 菜单默认以 `⌘+`、`⌘-`、`⌘0` 按当前活动组的实际内容放大、缩小或恢复该组默认值，
不因并排预览指向同一文件而误调源码。HTML／Browser 使用当前 WebView 的页面缩放；
图片／SVG 使用现有图形视口缩放，恢复适应窗口；音视频保留系统控件，无字号命令。
调整立即作用于同类内容，不重建终端、编辑器或预览文档。
Git Manager 提供树／列表布局及自部署托管域名映射。
File Manager 配置 Files 树和快速打开共用的排除规则。
「空间」用工具栏开关启用。有多个工作窗口时，先选择要管理的窗口；项目数只在总览显示，
详情直接列出项目。详情与侧栏分类共用前进／后退，不另设「保存／取消」。
创建、切换和项目操作见[空间](windows.md#space)。
Browser 默认开启「用系统默认浏览器打开网页链接」，适用于 Markdown、HTML 预览和 PDF；关闭后在 Bailey 内打开。
配置键为 `browser.open-web-links-in-default-browser`，缺省为 `true`，更改立即生效。文件链接和文内锚点仍在 Bailey 内导航；
显式新建浏览器、在浏览器运行 HTML，以及已打开网页内部的导航不受影响。

## 菜单快捷键配置

在「设置 → 快捷键」点击键帽或「添加快捷键」，按下并松开组合键。
自定义组合由 Command（⌘）、Control（⌃）、Option（⌥）、Shift（⇧）中任意一个或多个修饰键，
加字母、数字、标点或 F1–F20 等受支持的按键组成。
录制采用当前键盘布局的逻辑键而非物理键位；⌘ 组合遵循 macOS 的命令键布局。
按 Esc 或离开录制位置可取消；组合键不可用、冲突或保存失败时，原绑定保持不变。
点击每行末尾的回转箭头可恢复该命令的默认快捷键；没有自定义记录时按钮不可用。
左右面板显隐、显示／隐藏被排除的文件、添加 SSH 文件或项目、项目标签页、关闭项目、新建浏览器标签页、停止加载及在默认浏览器中打开均默认未绑定，恢复默认即解除绑定。
侧区不存在时菜单不注册对应快捷键。
右键命令行可移除快捷键。

不含 ⌘ 的自定义组合只在文件树、Git 变更树或标签栏接收键盘输入时生效，与当前有没有选中文件无关；
也可在包含该命令的右键菜单内使用。
编辑器、网页、终端、文本框和对话框保留自己的按键。
保存、查找、清空终端、聚焦地址栏、重载网页、停止加载及在默认浏览器中打开等依赖内容焦点的命令仍需 ⌘。

在工具栏的搜索框输入命令名称、缩写、分区标题（如「文件管理器」或「Git」）或显示的按键。
也可点击键盘图标，按下并松开组合键，精确匹配当前生效的快捷键。
结果按类别分组，文字与按键可一起缩小结果。点击显示的组合键可清除按键条件，保留文字。
按 Esc 或离开「快捷键」设置可结束录入。搜索不会执行命令，也不会修改绑定。

快捷键设置按实际功能划分为工作区、空间、项目、标签页、布局、文件管理器、编辑器、Git、终端、浏览器和窗口，
不照搬系统菜单结构；空间、项目和标签页的数字直达分别放在各自分区。
所有分区使用同一份快捷键偏好。
同一命令的主菜单、右键菜单和提示共享生效值，但操作对象仍由各入口决定。
例如快捷键设置中的「提交更改」（Commit Changes，默认 ⌘Return）与系统菜单和 Git 面板的提交动作共享绑定，各入口仍使用原有的焦点和可用条件。

`config.toml` 缺省使用默认；例如 `shortcuts.show-files = "control+command+u"` 更换组合，
`shortcuts.show-git = false` 仅解除按键。无效或冲突的覆盖回退默认；
设置会提示不支持的修饰键组合和冲突。读取时保留原条目，不重写配置文件。
手工重复覆盖会一起回到各自默认；
若回退的默认又撞上另一条覆盖，该覆盖也回退，确保每个有效组合只有一个应用命令。
解绑停用该命令的按键。录制某个命令时，按 ⌫ 或 ⌦ 即可解绑，不等于恢复默认。
未被系统或控件保留、且符合当前命令规则的组合可以重用。若原组合已被另一项使用，
单项恢复会提示冲突，不替它解绑。

系统与原生控件的编辑、导航、确认和复制图层（⌘D）等按键保留。
新建文件、新建文件夹、打开文件、在访达中显示、保存、查找、设置，以及「编辑」菜单的原位[替代动作](file-operations.md#菜单与剪贴板)，都使用固定按键，不在设置列表显示；这些命令以前保存的覆盖不生效。
默认的 Control＋数字标签页直达位不受自定义规则影响，仍可搜索、解绑和恢复。
空间、项目和标签页的数字直达位由[工作区菜单](windows.md#系统菜单)管理。
「关闭标签页」（⌘W）和「关闭其他标签页」（⌥⌘W）保留原生固定键，不可改绑；
macOS 仍可能响应该组合，Bailey 不拦截它。不能检测 macOS 或第三方配置的任意全局热键。

## Git 设置与托管平台

提交与仓库网页链接见 [Git 托管平台](git-graph.md#托管平台与-git-remotes)。
自部署实例只需在「Self-hosted Git Providers」每行填写 `host=provider`，
例如 `git.company.cn=gitlab`、`code.example.org=gitea`。
配置键为 `git.host-providers = ["git.company.cn=gitlab"]`，
默认空数组。离开输入框后整组校验并保存；自动支持的平台无须配置。

## 文件管理器排除规则

Settings → File Manager 每行输入一条规则，离开输入框后整组生效。
无效规则或写盘失败会显示错误，保留此前的有效规则。
「恢复默认排除规则」隐藏任意层级的 `.git`、`.svn`、`.hg`、`.jj`、`.DS_Store` 和 `Thumbs.db`；
不会默认隐藏 `node_modules` 或构建目录。

`config.toml` 中省略 `files.exclude` 使用默认规则，显式列表替换默认规则，`files.exclude = []` 关闭全部配置排除。
例如 `files.exclude = ["**/.git", "build", "!build/docs"]`。
详情见 [文件可见性](files.md#文件可见性)。

## 设置传播

Git 检出提交的“总是接受”写入 `git.always-accept-checkout`，默认关闭，仅略过游离 HEAD 确认。
Tag 推送前的“以后总是继续”写入 `git.always-proceed-push-tag`，默认关闭，
仅略过远端分支包含关系的启发式警告，不绕过 Git 真实推送权限和错误。
两项偏好独立，重置设置均恢复关闭。

终端字体、配色、光标和 Option-as-Alt 变化即时作用于现有原生表面，不重建 Shell。
只有 `AppSettings.shared` 会将外观和配色同步到整个 App；
独立的 `AppSettings(configURL:)` 可以解析/保存临时配置，却不会改动应用窗口和全局主题。
语言偏好仍写入创建实例时指定的 `UserDefaults`，临时用例须显式使用独立 suite。
主题与控件规范见 [ui.md](../ui.md)。

窗口布局归各自窗口，见 [自由停靠](dock.md#布局与标签)。
旧版工作区布局键和 `toolbar.visibility` 不再生效；窗口布局仍由快照恢复。
`workspace.spaces-enabled` 只保存全局启用开关，省略时默认为关闭。

字体加粗使用 `terminal.font-thicken`；Git 文件树／列表使用 `git.view-mode`，默认 `tree`。
语言和 Diff 布局偏好另存 UserDefaults，不写入 TOML。

语言更改将在下次打开 Bailey 时生效。选择语言后，正常退出（⌘Q）再打开应用即可；
设置不主动重启 App。会话恢复与保存边界见[窗口恢复](session-restore.md)，
语言跟随和回退规则见 [ui.md](../ui.md#本地化)。

## 隔离与关联数据

正式版使用 `~/.config/bailey/`，普通 Bailey Dev 使用 `~/.config/bailey-dev/`；
语言按 Bundle ID 分域，终端历史与 Bark 钥匙串服务也独立。
`--isolated-ui-test` 隔离每轮窗口快照与终端历史，并跳过保存的隧道；
独立 UI 启动器另以临时主目录隔离 TOML。语言等 UserDefaults 和钥匙串不因临时主目录而自动隔离，
完整边界见 [testing.md](../testing-environment.md#隔离环境)。

隧道规则独立存储在 `tunnels.toml`，不并入普通配置；其生命周期见 [tunnels.md](tunnels.md)。

手机通知与凭据见[通知](notifications.md#手机通知设置)。

## 验证

`AppSettingsTests` 使用临时配置检查默认值、往返、无效类型、旧键清理及写入失败。
`WorkspaceRetentionUITests` 在隔离 Bailey Dev 中通过 ⌘, 切换外观，
核对临时 TOML 写入与重启后界面选项；终端的主题传播仍须验证同一 Shell 进程与原生显示，
不由配置文件变化推断。

实现入口：[AppSettings.swift](../../Bailey/App/AppSettings.swift)。
统一验收见 [testing.md](../testing.md)。

# Bailey

**简体中文** · [English](README.en.md)

Bailey 是一款采用 VS Code 式布局的 macOS 原生开发工作区，注重快速响应和低内存占用。

如果你喜欢 Zed 的性能，却更偏爱 VS Code 的 Git Graph 和 Diff，Bailey 提供了这样的选择：
在 Git Graph 面板中直观地查看分支与提交关系、展开提交查看变更文件，并直接打开 Diff。

Bailey 不内置 AI 功能，可以搭配你常用的命令行或桌面 AI 编程工具使用。

## 截图

<p>
  <img src="docs/assets/screenshot-1.png" alt="screenshot-1" width="49%">
  <img src="docs/assets/screenshot-2.png" alt="screenshot-2" width="49%">
</p>

## 功能

- **Git 变更审查**：查看未暂存、已暂存及历史提交的差异，支持统一视图和并排视图。
  直接在 Diff 中编辑工作区文件、暂存和提交。
- **Git 历史与管理**：通过可视化 Git Graph 浏览提交关系，管理分支、标签、Stash 和 Worktree。
- **原生终端**：基于 Ghostty，运行你已有的 Shell 和 AI 命令行工具，支持多个终端会话。
- **自由布局**：拖动标签[分屏或上下叠放](docs/features/dock.md#标签页嵌入)，每个窗口独立布局。
  可开启[空间](docs/features/windows.md#space)，在同一窗口内分组切换项目。
- **设置**：按 ⌘, 在当前工作区打开或切回[设置标签页](docs/features/settings.md#设置界面)。
- **插件中心**：从「Bailey」菜单中的「设置…」下方打开，在[可停靠的标签页](docs/features/dock.md#插件中心)中浏览内置扩展。
- **文件查看与编辑**：原生源码编辑与语法高亮、CSV 和 TSV 表格编辑、
  Markdown、HTML、SVG、图片、Word、PowerPoint 和 PDF 预览，以及本地音视频播放；可查看 XLSX 工作表并导出为 CSV。
- **远程开发与浏览器**：通过 SSH 浏览和编辑远端项目文件、查看 Git；
  使用内置浏览器查看网页和开发服务。

## 安装

[下载 Bailey](https://github.com/chiimagnus/Bailey/releases/latest)，解压后拖入「应用程序」。
适用于 Apple Silicon Mac，工程最低部署目标为 macOS 15.6。目前仅在 macOS 27 上测试。

若 macOS 阻止首次打开，确认下载来源可信后，可在「系统设置 → 隐私与安全性」中选择「仍要打开」。
也可以在终端运行以下命令后重新打开 Bailey：

```sh
xattr -dr com.apple.quarantine /Applications/Bailey.app
```

## 更多

- [功能与开发文档](docs/README.md) · [本地构建](docs/development.md)
- [参与开发](CONTRIBUTING.md) · [报告问题](https://github.com/chiimagnus/Bailey/issues) ·
  [安全报告](SECURITY.md)

## 许可证与致谢

Bailey fork 自 [benjaminv/kero](https://github.com/benjaminv/kero)，最初源于
[egoist/kero](https://github.com/egoist/kero)，现独立维护。

Bailey 采用 [GPLv3](LICENSE)。感谢 Kero 原作者及后续贡献者，保留其版权与署名。

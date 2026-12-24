# Bailey

[简体中文](README.md) · **English**

Bailey is a native macOS development workspace with a VS Code-style layout, designed for
responsiveness and low memory usage.

If you like Zed's performance but prefer VS Code's Git Graph and diff views, Bailey offers
that workflow: visualize branches and commit relationships, expand commits to see changed files,
and open their diffs directly from the Git Graph panel.

Bailey has no built-in AI and works alongside your preferred AI coding tools, whether CLI or desktop apps.

## Screenshots

<p>
  <img src="docs/assets/screenshot-1.png" alt="screenshot-1" width="49%">
  <img src="docs/assets/screenshot-2.png" alt="screenshot-2" width="49%">
</p>

## Features

- **Git diff review:** Inspect unstaged, staged, and committed changes in unified or side-by-side
  diffs. Edit working tree changes directly, stage files, and commit.
- **Git history and management:** Explore commit history in a visual Git graph and manage
  branches, tags, stashes, and worktrees.
- **Native terminal:** Run your existing shell and AI command-line tools in multiple
  Ghostty-powered terminal sessions.
- **Flexible layout:** Drag tabs to split the workspace or [stack panels vertically](docs/features/dock.md#标签页嵌入).
  Each window keeps its own layout.
  Enable [Spaces](docs/features/windows.md#space) to group projects within a window.
- **Settings:** Press ⌘, to open or return to the [Settings tab](docs/features/settings.md#设置界面) in the current workspace.
- **Plugin Center:** Open it below Settings in the Bailey menu to browse built-in extensions in a
  [dockable tab](docs/features/dock.md#插件中心).
- **File viewing and editing:** Native source editing and syntax highlighting, CSV and TSV
  table editing, previews for Markdown, HTML, SVG, images, Word, PowerPoint, and PDF, plus local audio and video playback.
  View XLSX worksheets and export them as CSV.
- **Remote development and browser:** Browse and edit remote project files and inspect Git
  over SSH. Open web pages and development servers in the built-in browser.

## Install

[Download Bailey](https://github.com/chiimagnus/Bailey/releases/latest), unzip it, and drag it into Applications.
For Apple Silicon Macs, with a minimum deployment target of macOS 15.6.
Currently tested on macOS 27 only.

If macOS blocks the first launch and you trust the download source, select Open Anyway in
System Settings → Privacy & Security, or run the following command and reopen Bailey:

```sh
xattr -dr com.apple.quarantine /Applications/Bailey.app
```

## More

- [Features and developer docs](docs/README.md) · [Build from source](docs/development.md)
- [Contributing](CONTRIBUTING.md) · [Report a bug](https://github.com/chiimagnus/Bailey/issues) ·
  [Security](SECURITY.md)

## License and acknowledgments

Bailey is an independently maintained fork of [benjaminv/kero](https://github.com/benjaminv/kero),
originally based on [egoist/kero](https://github.com/egoist/kero).

Bailey is licensed under [GPLv3](LICENSE). Thanks to Kero's original authors and subsequent
contributors; their copyright and attribution notices are preserved.

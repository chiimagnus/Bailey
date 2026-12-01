# Bailey

[简体中文](README.md) · **English**

**A native macOS workspace for the AI coding era.**

I like the workflow of VS Code and want the responsiveness and low memory usage of Zed.
I prefer to choose my own AI coding tools, whether they run in a terminal or a desktop app,
without needing AI built into the editor. So I built Bailey: a native workspace with
freely rearrangeable panels and tabs for browsing files, reviewing Git diffs, and exploring commit history.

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
- **Flexible layout:** Drag panels and tabs into splits, switch between projects, and work in
  multiple windows with independent layouts.
- **File viewing and editing:** Native source editing and syntax highlighting, CSV and TSV
  table editing, previews for Markdown, HTML, SVG, and images, plus local audio and video playback.
- **Remote development and browser:** Browse and edit remote project files and inspect Git
  over SSH. Open web pages and development servers in the built-in browser.

## Install

[Download Bailey](https://github.com/chiimagnus/Bailey/releases/latest), unzip it, and drag it into Applications.
Requires an Apple Silicon Mac running macOS 15.6 or later.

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

import AppKit
import GhosttyTerminal
import GhosttyTheme

/// Starts Ghostty, configures its renderer and forwards session events.
extension BaileyTerminalView {
    // MARK: - Lifecycle

    func start(launch: TerminalLaunch) {
        launchCommand = launch.commandLine
        launchInput = launch.initialInput
        let controller = TerminalController(
            configSource: .none,
            theme: Self.ghosttyTheme(),
            terminalConfiguration: Self.terminalConfiguration(command: launch.commandLine, initialInput: launch.initialInput)
        )
        ghosttyController = controller
        delegate = self
        configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launch.workingDirectory,
            envVars: launch.environment
        )
        self.controller = controller
        applyAppearance()
    }

    /// Reconfigures libghostty in place when appearance, font, or terminal
    /// input settings change. Ghostty also uses these values for OSC 10/11
    /// queries, so reported defaults always match the visible theme.
    func applyAppearance() {
        guard let ghosttyController else { return }
        _ = ghosttyController.setTerminalConfiguration(
            Self.terminalConfiguration(command: launchCommand, initialInput: launchInput)
        )
        _ = ghosttyController.setTheme(Self.ghosttyTheme())
        let isDark = NSApp.effectiveAppearance.bestMatch(
            from: [.darkAqua, .aqua]
        ) == .darkAqua
        ghosttyController.setColorScheme(isDark ? .dark : .light)
    }

    /// Releases the surface. The view itself stays in the layout so teardown
    /// never pulls a pane out from under SwiftUI mid-frame.
    func detach() {
        controller = nil
        ghosttyController = nil
    }

    // MARK: - Configuration

    private static func terminalConfiguration(command: String, initialInput: String?) -> TerminalConfiguration {
        let settings = AppSettings.shared
        let family = settings.fontFamily.isEmpty
            ? TerminalFont.bundledFamily : settings.fontFamily
        return TerminalConfiguration { builder in
            builder.withFontFamily(family)
            // Prefer PingFang for Chinese glyphs, as Kaku does, before
            // the bundled Nerd symbols and the system color emoji font.
            // Repeated font-family entries form Ghostty's fallback list.
            builder.withFontFamily("PingFang SC")
            builder.withFontFamily("Symbols Nerd Font Mono")
            builder.withFontFamily("Apple Color Emoji")
            builder.withFontSize(Float(settings.fontSize))
            // Always set explicitly: the wrapper's ConfigSource.none base
            // config injects the package default `font-thicken = true`, and
            // only a later entry in the rendered config overrides it.
            builder.withFontThicken(settings.fontThicken)
            builder.withCursorStyle(settings.cursorShape.ghosttyValue)
            builder.withCursorStyleBlink(settings.cursorBlinking)
            // Bailey's insets around the grid live inside ghostty as
            // window-padding so that window-padding-color=extend can flood
            // them with the nearest cell's background — full-screen TUIs
            // fill the surface while text keeps its breathing room (the
            // host adds a 2pt pane-background frame around the surface, so
            // the fill stops just short of the pane edges; these values plus
            // that frame put the text at least 12pt from the sides and 10pt
            // from the top/bottom). Balance splits sub-cell remainder across
            // both edges instead of leaving what looks like a reserved strip
            // below the final row. Git context is cached per terminal root so
            // tab selection no longer resizes through an intermediate toolbar
            // state and makes that balanced origin move twice.
            builder.withWindowPaddingX(10)
            builder.withWindowPaddingY(8)
            builder.withCustom("window-padding-balance", "true")
            builder.withCustom("window-padding-color", "extend")
            // Bailey owns the app-level command map. Leaving Ghostty's defaults
            // installed makes its performKeyEquivalent intercept shortcuts
            // such as Cmd-T, Cmd-N, Cmd-K, and project/tab navigation
            // before SwiftUI's command menu can handle them.
            builder.withCustom("keybind", "clear")
            // Reinstall only terminal-local editing and scrolling bindings.
            // These preserve the native macOS shell experience without
            // reclaiming any shortcut owned by Bailey's command menus.
            for keybind in [
                "alt+left=esc:b",
                "alt+right=esc:f",
                "shift+enter=text:\\x0a",
                "super+enter=text:\\x0a",
                "super+left=text:\\x01",
                "super+right=text:\\x05",
                "super+backspace=text:\\x15",
                "super+home=scroll_to_top",
                "super+end=scroll_to_bottom",
                "super+page_up=scroll_page_up",
                "super+page_down=scroll_page_down",
            ] {
                builder.withCustom("keybind", keybind)
            }
            builder.withCustom("command", "shell:\(command)")
            if let initialInput {
                let bytes = initialInput.utf8.map { String(format: "\\x%02x", $0) }.joined()
                builder.withCustom("input", "raw:" + bytes)
            }
            builder.withCustom("term", "xterm-256color")
            builder.withCustom("shell-integration", "none")
            // The previous backend retained 500 rows. Ghostty budgets bytes
            // instead, so use a small per-surface cap with enough room for at
            // least that many normally sized rows while keeping synchronous
            // history exports bounded.
            builder.withCustom("scrollback-limit", "4194304")
            // Keep macOS text composition available by default so input
            // sources such as Polish Pro can produce Option-key characters.
            // Users who rely on terminal Meta bindings can opt back in.
            builder.withCustom(
                "macos-option-as-alt",
                settings.macosOptionAsAlt ? "true" : "false"
            )
            builder.withCustom("scrollbar", "never")
            // Terminal-program clipboard access via OSC 52, matching the
            // Ghostty app defaults: reads prompt the user per request
            // (TerminalSession presents the confirmation sheet), writes
            // are allowed so OSC 52 copy from remote tmux/vim works, and
            // paste protection warns before pastes that look like they
            // could execute commands. Never `allow` reads without a
            // prompt — that lets any program whose output reaches the
            // terminal, including a remote SSH host, silently exfiltrate
            // the macOS clipboard through the PTY. Set explicitly so the
            // wrapper's base config can never drift them. Cmd-C/Cmd-V are
            // host-initiated and stay prompt-free (unless an unsafe paste
            // trips protection).
            builder.withCustom("clipboard-read", "ask")
            builder.withCustom("clipboard-write", "allow")
            builder.withCustom("clipboard-paste-protection", "true")
        }
    }

    private static func ghosttyTheme() -> GhosttyTerminal.TerminalTheme {
        GhosttyTerminal.TerminalTheme(
            light: Theme.terminal(dark: false).toTerminalConfiguration(),
            dark: Theme.terminal(dark: true).toTerminalConfiguration()
        )
    }
}

// MARK: - libghostty surface callbacks

extension BaileyTerminalView: TerminalSurfaceTitleDelegate {
    func terminalDidChangeTitle(_ title: String) {
        ownerSession?.terminalDidChangeTitle(title)
    }
}

extension BaileyTerminalView: TerminalSurfacePwdDelegate {
    func terminalDidChangeWorkingDirectory(_ path: String) {
        ownerSession?.terminalDidChangeWorkingDirectory(path)
    }
}

extension BaileyTerminalView: TerminalSurfaceBellDelegate {
    func terminalDidRingBell() {
        ownerSession?.terminalDidRingBell()
    }
}

extension BaileyTerminalView: TerminalSurfaceCloseDelegate {
    func terminalDidClose(processAlive: Bool) {
        ownerSession?.terminalDidClose(processAlive: processAlive)
    }
}

extension BaileyTerminalView: TerminalSurfaceDesktopNotificationDelegate {
    func terminalDidRequestDesktopNotification(title: String, body: String) {
        ownerSession?.terminalDidRequestDesktopNotification(title: title, body: body)
    }
}

extension BaileyTerminalView: TerminalSurfaceProgressReportDelegate {
    /// OSC 9;4 draws this surface's own progress bar, so it never has to
    /// travel out to the session and back.
    func terminalDidReportProgress(state: TerminalProgressState, percent: Int?) {
        applyProgressReport(state: state, percent: percent)
    }
}

extension BaileyTerminalView: TerminalSurfaceCommandFinishedDelegate {
    func terminalDidFinishCommand(exitCode: Int?, durationNanos: UInt64) {
        ownerSession?.terminalDidFinishCommand()
    }
}

extension BaileyTerminalView: TerminalSurfaceOpenURLDelegate {
    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        // A history export borrows this callback as its synchronous return
        // channel for a file path; that one is not a URL to open.
        if consumeHistoryExportURL(url, kind: kind) { return }
        ownerSession?.terminalDidRequestOpenURL(url)
    }
}

extension BaileyTerminalView: TerminalSurfaceHoverLinkDelegate {
    func terminalDidUpdateHoverLink(_ url: String?) {
        hoveredLink = url
        guard let linkHoverStatus else { return }
        // Ghostty already identifies the actual link; use the existing session
        // classifier rather than scanning terminal text or assuming a local path.
        let target = url.flatMap { ownerSession?.terminalLinkTarget(for: $0) }
        let destination: String? = switch target {
        case .file(let url): url.path
        case .url(let url): url.absoluteString
        case nil: nil
        }
        linkHoverStatus.report(destination, from: self)
    }
}

extension BaileyTerminalView: TerminalSurfaceScrollbarDelegate {
    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        let position = TerminalScrollPosition(
            totalRows: scrollbar.total,
            viewportRows: scrollbar.len,
            topRow: scrollbar.offset
        )
        if lastScroll != position { linkHoverStatus?.clear(from: self) }
        lastScroll = position
        ownerSession?.terminalDidScroll(position)
    }
}

extension BaileyTerminalView: TerminalSurfaceSearchDelegate {
    func terminalDidStartSearch(needle: String) {
        ownerSession?.find.started(needle: needle)
    }

    func terminalDidEndSearch() {
        ownerSession?.find.ended()
    }

    func terminalDidUpdateSearchTotal(_ total: Int?) {
        ownerSession?.find.update(total: total)
    }

    func terminalDidUpdateSearchSelected(_ selected: Int?) {
        ownerSession?.find.update(selected: selected)
    }
}

extension BaileyTerminalView: TerminalSurfaceClipboardConfirmationDelegate {
    func terminalDidRequestClipboardConfirmation(
        _ request: TerminalClipboardConfirmationRequest
    ) {
        guard let ownerSession else { request.deny(); return }
        let kind: TerminalClipboardRequest.Kind
        switch request.kind {
        case .unsafePaste: kind = .unsafePaste
        case .osc52Read: kind = .programRead
        }
        ownerSession.terminalDidRequestClipboardConfirmation(
            TerminalClipboardRequest(kind: kind, contents: request.contents) { approved in
                if approved {
                    request.approve()
                } else {
                    request.deny()
                }
            }
        )
    }
}

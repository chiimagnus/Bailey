import AppKit
import GhosttyTerminal

/// Bailey's libghostty backend: Ghostty's Metal-backed terminal surface plus
/// Bailey's pane focus, context menu, effective application focus, and
/// Finder/file-tree drop behavior.
///
/// Owns the Ghostty controller and forwards its callbacks to the owning session.
final class BaileyTerminalView: AppTerminalView {
    weak var ownerSession: TerminalSession?

    /// Fired whenever direct interaction makes this pane the active one.
    var onBecomeFirstResponder: (() -> Void)?
    var onNewBrowserTab: ((String?) -> Void)?
    var onNewFileTab: ((String) -> Void)?

    /// Held strongly for the surface's lifetime; ``detach()`` drops it.
    var ghosttyController: TerminalController?
    /// The `/bin/sh -c …` line this surface launched, kept so a live
    /// re-configure can restate it rather than start a second shell.
    var launchCommand = ""
    var launchInput: String?
    /// Latest scroll report, so a scrollbar drag can be mapped back onto a row.
    var lastScroll: TerminalScrollPosition?
    /// Ghostty reports the recognized link under the pointer as hover state.
    /// The Command-right-click menu uses it to seed a new browser.
    var hoveredLink: String?
    weak var linkHoverStatus: LinkHoverStatus?

    private let progressBar = BaileyTerminalProgressBarView(frame: .zero)
    private var isCapturingHistoryExport = false
    private var capturedHistoryExportPath: String?
    private var isSurfaceVisible = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The attached host grants drawing after layout. Start occluded so a
        // cold surface does not draw frames just to compact them immediately.
        super.setSurfaceVisible(isSurfaceVisible)
        installProgressBar()
        registerForDraggedTypes([.fileURL])
    }

    /// Starts the emulator immediately; Ghostty spawns the shell once the
    /// view is attached to a window, which `TerminalHostView` guarantees.
    convenience init(launch: TerminalLaunch) {
        self.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        start(launch: launch)
    }

    override func setSurfaceVisible(_ visible: Bool) {
        if !visible { linkHoverStatus?.clear(from: self) }
        // Ghostty queues rendering even for a repeated occlusion value.
        guard isSurfaceVisible != visible else { return }
        isSurfaceVisible = visible
        super.setSurfaceVisible(visible)
    }

    func clearScreen() {
        performBindingAction("clear_screen")
        // Ask the foreground shell to repaint its prompt at the top.
        performBindingAction("text:\\x0c")
    }

    func scroll(toFraction fraction: Double) {
        guard let lastScroll else { return }
        scrollToRow(UInt(clamping: lastScroll.row(atDragFraction: fraction)))
    }

    func exportScreenFile() -> String? {
        captureHistoryExportPath(action: "write_screen_file:open,vt")
    }

    func exportScrollbackFile() -> String? {
        captureHistoryExportPath(action: "write_scrollback_file:open,vt")
    }

    override func layout() {
        super.layout()
        let height: CGFloat = 2
        progressBar.frame = CGRect(
            x: 0, y: bounds.height - height,
            width: bounds.width, height: height
        )
    }

    private func installProgressBar() {
        progressBar.isHidden = true
        addSubview(progressBar)
    }

    /// Mirrors Bailey's OSC 9;4 indicator: a two-point bar
    /// at the top of the terminal, with error/pause colors and a 15-second
    /// stale-report timeout.
    func applyProgressReport(state: TerminalProgressState, percent: Int?) {
        progressBar.applyReport(state: state, percent: percent)
    }

    /// Uses Ghostty's `open` export action as a synchronous host callback. The
    /// delegate consumes that one URL into this slot instead of opening it.
    private func captureHistoryExportPath(action: String) -> String? {
        guard !isCapturingHistoryExport else { return nil }
        isCapturingHistoryExport = true
        capturedHistoryExportPath = nil
        defer {
            isCapturingHistoryExport = false
            capturedHistoryExportPath = nil
        }
        guard performBindingAction(action) else { return nil }
        return capturedHistoryExportPath
    }

    func consumeHistoryExportURL(_ url: String, kind: TerminalOpenURLKind) -> Bool {
        guard isCapturingHistoryExport else { return false }
        guard case .text = kind else { return false }
        capturedHistoryExportPath = url
        return true
    }

    /// The terminal is effectively focused only while Bailey itself is active,
    /// its window is key, and this exact surface owns the first responder.
    var hasEffectiveTerminalFocus: Bool {
        NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self
    }

    override func isAccessibilityElement() -> Bool { isSurfaceVisible }

    override func isAccessibilityEnabled() -> Bool { isSurfaceVisible }

    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }

    override func accessibilityRoleDescription() -> String? {
        NSAccessibility.Role.description(for: self)
    }

    override func accessibilityLabel() -> String? {
        String(localized: "Terminal", table: "Terminal")
    }

    override func accessibilityHelp() -> String? {
        String(localized: "Type to enter terminal text.", table: "Terminal")
    }

    override func accessibilityValue() -> Any? { "" }

    override func setAccessibilityValue(_ value: Any?) {
        insertAccessibilityText(value)
    }

    override func accessibilityNumberOfCharacters() -> Int { 0 }

    override func accessibilitySelectedText() -> String? { "" }

    override func setAccessibilitySelectedText(_ text: String?) {
        insertAccessibilityText(text)
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        NSRange(location: 0, length: 0)
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: 0)
    }

    override func isAccessibilityFocused() -> Bool {
        hasEffectiveTerminalFocus
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        if !focused, window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        } else if focused, isSurfaceVisible {
            window?.makeFirstResponder(self)
        }
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(setAccessibilityValue(_:))
            || selector == #selector(setAccessibilitySelectedText(_:)) {
            // Keep the setter discoverable while Bailey is inactive, but never
            // advertise a parked or otherwise unfocused terminal as writable.
            return isSurfaceVisible && window?.firstResponder === self
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    /// A terminal is append-at-cursor rather than a document whose value can
    /// be replaced. Both editable AX insertion routes therefore feed the PTY,
    /// but only while this exact surface is the live text destination.
    private func insertAccessibilityText(_ value: Any?) {
        guard isSurfaceVisible, hasEffectiveTerminalFocus else { return }
        let text = (value as? String) ?? (value as? NSAttributedString)?.string ?? ""
        guard !text.isEmpty else { return }
        paste(text: text)
    }

    override func paste(_ sender: Any?) {
        pasteTerminalClipboard(from: .general)
    }

    @discardableResult
    func pasteTerminalClipboard(from pasteboard: NSPasteboard) -> Bool {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return pasteWithProtection(text: urls.map { Self.shellToken(for: $0.path) }.joined(separator: " "))
        }
        if let text = pasteboard.string(forType: .string) {
            return !text.isEmpty && pasteWithProtection(text: text)
        }
        // Image-capable terminal programs fetch their pasteboard payload on Ctrl-V.
        guard pasteboard.canReadObject(forClasses: [NSImage.self], options: nil) else { return false }
        return sendKey(TerminalKeyPress(.v, modifiers: .ctrl))
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onBecomeFirstResponder?() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { linkHoverStatus?.clear(from: self) }
        // This view is long-lived and reparented as tabs move. Resign while
        // the old window still owns us so Ghostty receives FocusOut and draws
        // an inactive cursor instead of retaining stale focus state.
        if newWindow == nil, let window, window.firstResponder === self {
            window.makeFirstResponder(nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseDown(with event: NSEvent) {
        focusForInteraction()
        super.mouseDown(with: event)
    }

    private func focusForInteraction() {
        if window?.firstResponder === self {
            onBecomeFirstResponder?()
        } else {
            window?.makeFirstResponder(self)
        }
    }

    // MARK: - Context menu

    /// Bailey consistently reserves right-click for its terminal/pane menu. This
    /// matches Bailey's existing UI, including focusing before Paste.
    override func rightMouseDown(with event: NSEvent) {
        focusForInteraction()
        NSMenu.popUpContextMenu(
            contextMenu(linkTarget: linkTarget(for: event)),
            with: event,
            for: self
        )
    }

    override func rightMouseUp(with event: NSEvent) {}

    override func menu(for event: NSEvent) -> NSMenu? {
        focusForInteraction()
        return contextMenu(linkTarget: linkTarget(for: event))
    }

    private func linkTarget(for event: NSEvent) -> TerminalLinkTarget? {
        guard event.modifierFlags.contains(.command), let hoveredLink else { return nil }
        return ownerSession?.terminalLinkTarget(for: hoveredLink)
    }

    func contextMenu(linkTarget: TerminalLinkTarget?) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(contextItem(String(localized: "Copy", table: "Terminal"), #selector(copy(_:))))
        menu.addItem(contextItem(String(localized: "Paste", table: "Terminal"), #selector(NSText.paste(_:))))
        menu.addItem(.separator())
        menu.addItem(contextItem(String(localized: "Select All", table: "Terminal"), #selector(selectAll(_:))))
        if let linkTarget {
            menu.addItem(.separator())
            switch linkTarget {
            case .url(let url):
                let item = contextItem(String(localized: "New Browser Tab", table: "Terminal"),
                                       #selector(newBrowserTab(_:)))
                item.representedObject = url.absoluteString
                menu.addItem(item)
            case .file(let url):
                let item = contextItem(String(localized: "New File Tab", table: "Terminal"),
                                       #selector(newFileTab(_:)))
                item.representedObject = url
                menu.addItem(item)
            }
        }
        return menu
    }

    private func contextItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func newBrowserTab(_ sender: NSMenuItem) {
        onNewBrowserTab?(sender.representedObject as? String)
    }

    @objc private func newFileTab(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL,
              case .file(let current)? = ownerSession?.terminalLinkTarget(for: url.absoluteString),
              current == url else { return }
        onNewFileTab?(current.path)
    }

    // MARK: - File drops

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileDropText(sender) == nil ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileDropText(sender) == nil ? [] : .copy
    }

    /// Only local terminals paste Finder paths, and never send Return.
    /// Reject entire batches with control bytes: shell quoting does not stop
    /// Ghostty from interpreting CR/LF/ESC as terminal input events.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let text = fileDropText(sender) else { return false }
        focusForInteraction()
        return paste(text: text)
    }

    private func fileDropText(_ sender: NSDraggingInfo) -> String? {
        guard ownerSession?.acceptsLocalFileDrop == true,
              let urls = fileURLs(sender) else { return nil }
        return Self.fileDropText(for: urls)
    }

    static func fileDropText(for urls: [URL]) -> String? {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return nil }
        let paths = urls.map(\.path)
        guard paths.allSatisfy({ path in
            !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }) else { return nil }
        return paths.map(shellToken).joined(separator: " ") + " "
    }

    private func fileURLs(_ sender: NSDraggingInfo) -> [URL]? {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
    }

    private static func shellToken(for path: String) -> String {
        let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-/")
        if !path.isEmpty, path.allSatisfy({ safe.contains($0) }) {
            return path
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Layer-backed progress indicator used for OSC 9;4 reports. It deliberately
/// ignores hit testing so terminal selection and clicks pass through it.
final class BaileyTerminalProgressBarView: NSView {
    private let trackLayer = CALayer()
    private let barLayer = CALayer()
    private let indeterminateAnimationKey = "baileyTerminalProgressIndeterminate"

    private var state: TerminalProgressState = .remove
    private var progress: Int?
    private var lastProgressValue: Int?
    private var reportTimer: Timer?

    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        layer?.masksToBounds = true
        trackLayer.isHidden = true
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(barLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        reportTimer?.invalidate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        updateForCurrentState(animated: false)
    }

    func applyReport(state: TerminalProgressState, percent: Int?) {
        if case .remove = state {
            clearReport()
            return
        }

        let resolved: Int?
        switch state {
        case .remove:
            resolved = nil
        case .set:
            resolved = percent ?? 0
        case .error:
            resolved = percent ?? lastProgressValue
        case .indeterminate:
            resolved = nil
        case .pause:
            resolved = percent ?? lastProgressValue ?? 100
        }
        let clamped = resolved.map { min(max($0, 0), 100) }
        if let clamped {
            lastProgressValue = clamped
        }

        let displayProgress: Int?
        if case .indeterminate = state {
            displayProgress = nil
        } else {
            displayProgress = clamped
        }
        apply(state: state, progress: displayProgress)
        reportTimer?.invalidate()
        reportTimer = Timer.scheduledTimer(
            withTimeInterval: 15, repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearReport() }
        }
    }

    private func clearReport() {
        reportTimer?.invalidate()
        reportTimer = nil
        lastProgressValue = nil
        apply(state: .remove, progress: nil)
    }

    private func apply(state: TerminalProgressState, progress: Int?) {
        self.state = state
        self.progress = progress

        if case .remove = state {
            isHidden = true
            stopIndeterminateAnimation()
            return
        }

        isHidden = false
        let color: NSColor
        switch state {
        case .error:
            color = .systemRed
        case .pause:
            color = .systemOrange
        default:
            color = .controlAccentColor
        }
        barLayer.backgroundColor = color.cgColor
        trackLayer.backgroundColor = color.withAlphaComponent(0.3).cgColor
        updateForCurrentState(animated: true)
    }

    private func updateForCurrentState(animated: Bool) {
        guard !isHidden else { return }
        trackLayer.frame = bounds
        if let progress {
            updateDeterminate(progress: progress, animated: animated)
        } else {
            updateIndeterminate()
        }
    }

    private func updateDeterminate(progress: Int, animated: Bool) {
        trackLayer.isHidden = true
        stopIndeterminateAnimation()
        let width = bounds.width * CGFloat(progress) / 100
        let target = CGRect(x: 0, y: 0, width: width, height: bounds.height)

        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setAnimationTimingFunction(
                CAMediaTimingFunction(name: .easeInEaseOut)
            )
        } else {
            CATransaction.setDisableActions(true)
        }
        barLayer.frame = target
        CATransaction.commit()
    }

    private func updateIndeterminate() {
        trackLayer.isHidden = false
        let width = bounds.width * 0.25
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        barLayer.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()

        guard width > 0, bounds.width > width else {
            stopIndeterminateAnimation()
            return
        }

        stopIndeterminateAnimation()
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = width / 2
        animation.toValue = bounds.width - width / 2
        animation.duration = 1.2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        barLayer.add(animation, forKey: indeterminateAnimationKey)
    }

    private func stopIndeterminateAnimation() {
        barLayer.removeAnimation(forKey: indeterminateAnimationKey)
    }
}

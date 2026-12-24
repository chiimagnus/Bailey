import AppKit
import SwiftUI

struct ShortcutSettingsEntry: Identifiable {
    let command: ShortcutCommand
    let binding: ShortcutBinding?
    let hasOverride: Bool
    var issue: ShortcutBindingError?

    var id: ShortcutCommand { command }
    var category: ShortcutCommand.Category { command.category }
    var family: ShortcutCommand.PositionFamily? { command.positionFamily }
    var title: LocalizedStringResource { command.title }
    var keycaps: [String]? {
        binding.map { family == nil ? $0.keycaps : Array($0.keycaps.dropLast()) + ["1–9"] }
    }
    var hasScopedShortcut: Bool { binding.map(command.usesScopedShortcut) == true }

    func matches(_ query: String) -> Bool {
        if ShortcutCommandSearch.matches(query, title: String(localized: title),
                                         identifier: command.configurationKey, shortcut: keycaps?.joined(),
                                         sectionTitle: String(localized: category.title)) { return true }
        guard family != nil, let binding else { return false }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return "123456789".contains { binding.replacingKey($0).displayText.localizedStandardContains(text) }
    }

    func matches(_ stroke: ShortcutBinding) -> Bool {
        guard let binding else { return false }
        if family != nil {
            guard "123456789".contains(stroke.key) else { return false }
            return binding.replacingKey(stroke.key).matches(stroke)
        }
        return binding.matches(stroke)
    }

    static func entries(in settings: AppSettings) -> [Self] {
        ShortcutCommand.allCases.filter(\.isSettingsEntry).map { command in
            Self(command: command, binding: settings.shortcutBinding(for: command),
                 hasOverride: settings.hasShortcutOverride(for: command),
                 issue: settings.shortcutIssue(for: command))
        }
    }
}

struct ShortcutSettingsSections: View {
    let settings: AppSettings
    let search: ShortcutSettingsSearch
    let isActive: Bool
    @State private var recording: Recording?
    @State private var issue: Issue?

    private struct Recording {
        let command: ShortcutCommand
        var preview: [String] = []
    }

    private struct Issue {
        let command: ShortcutCommand
        let message: LocalizedStringResource
    }

    var body: some View {
        let entries = ShortcutSettingsEntry.entries(in: settings).filter(search.includes)
        if entries.isEmpty {
            Section {
                Text("No Matching Shortcuts", tableName: "Settings")
                    .foregroundStyle(.secondary)
            }
        } else {
            ForEach(ShortcutCommand.Category.allCases) { category in
                let group = entries.filter { $0.category == category }
                if !group.isEmpty {
                    Section {
                        ForEach(group) { entry in row(entry) }
                    } header: {
                        Text(category.title)
                    }
                }
            }
        }
    }

    private func row(_ entry: ShortcutSettingsEntry) -> some View {
        let isRecording = recording?.command == entry.command
        let prompt = entry.family == nil
            ? String(localized: "Press Shortcut", table: "Settings")
            : String(localized: "Press Modifiers", table: "Settings")
        let recorded = isRecording ? recording?.preview ?? [] : []
        let preview = entry.family != nil && !recorded.isEmpty ? recorded + ["1–9"] : recorded
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(entry.title)
                Spacer()
                Button {
                    issue = nil
                    if recording?.command != entry.command {
                        recording = Recording(command: entry.command)
                    }
                } label: {
                    if isRecording && preview.isEmpty {
                        Text(verbatim: prompt)
                            .fontWeight(.medium)
                            .foregroundStyle(Color.accentColor)
                    } else if let keycaps = isRecording ? preview : entry.keycaps {
                        HStack(spacing: 2) {
                            ForEach(keycaps.indices, id: \.self) { index in
                                ConfirmationKeycap(text: keycaps[index])
                            }
                        }
                        .foregroundStyle(isRecording ? Color.accentColor : Color.primary)
                        .contentShape(.rect)
                    } else {
                        Text("Add Hotkey", tableName: "Settings")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(entry.title))
                .accessibilityValue(isRecording ? (preview.isEmpty ? prompt : preview.joined()) :
                    entry.keycaps?.joined() ?? String(localized: "Unassigned", table: "Settings"))
                .accessibilityIdentifier("bailey.settings.shortcuts.\(entry.command.configurationKey)")
                .tooltip(!isRecording && entry.hasScopedShortcut
                         ? String(localized: "Works in a focused tree, the tab bar, or a relevant context menu.", table: "Settings")
                         : "")
                .background {
                    if isRecording && isActive {
                        ShortcutKeyboardCapture(modifierOnly: entry.family != nil) { input in
                            capture(input, for: entry.command)
                        }
                    }
                }
                restoreButton(for: entry)
            }
            if let message = message(for: entry) {
                Text(message)
                    .panelFont(size: 12)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("bailey.settings.shortcuts.issue")
            }
        }
        .contentShape(.rect)
        .contextMenu {
            if entry.binding != nil {
                Button(String(localized: "Remove Shortcut", table: "Settings")) {
                    update(entry.command) { try settings.setShortcut(nil, for: entry.command) }
                }
            }
        }
        .onDisappear {
            if recording?.command == entry.command { recording = nil }
        }
        .onChange(of: isActive) { _, active in
            if !active, recording?.command == entry.command { recording = nil }
        }
    }

    private func restoreButton(for entry: ShortcutSettingsEntry) -> some View {
        let name = String(localized: entry.title)
        return Button {
            recording = nil
            update(entry.command) { try settings.resetShortcut(for: entry.command) }
        } label: {
            Image(systemName: "arrow.uturn.backward")
                .panelFont(size: 12)
                .foregroundStyle(entry.hasOverride ? .secondary : .tertiary)
                .frame(width: 20, height: 20)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!entry.hasOverride)
        .tooltip(entry.hasOverride ? String(localized: "Restore Default Shortcut", table: "Settings") : "")
        .accessibilityLabel(Text("Restore the default shortcut for \(name)", tableName: "Settings"))
        .accessibilityIdentifier("bailey.settings.shortcuts.restore.\(entry.command.configurationKey)")
    }

    static func conflictMessage(for owner: ShortcutCommand, usingDefault: Bool) -> LocalizedStringResource {
        let name = String(localized: owner.title)
        if usingDefault {
            return LocalizedStringResource("Conflicts with \(name); using the default shortcut.", table: "Settings")
        }
        return LocalizedStringResource("Already used by \(name)", table: "Settings")
    }

    private func message(for entry: ShortcutSettingsEntry) -> LocalizedStringResource? {
        if let issue, issue.command == entry.command { return issue.message }
        switch entry.issue {
        case .unsupportedModifiers:
            return LocalizedStringResource("Unsupported modifiers; using the default shortcut.", table: "Settings")
        case .unsupported:
            return LocalizedStringResource("Invalid shortcut; using the default.", table: "Settings")
        case .reserved:
            return LocalizedStringResource("Reserved shortcut; using the default.", table: "Settings")
        case .conflict(let owner):
            return Self.conflictMessage(for: owner, usingDefault: true)
        case nil:
            return nil
        }
    }

    private func capture(_ input: ShortcutCaptureInput, for command: ShortcutCommand) -> Bool {
        guard recording?.command == command else { return true }
        switch input {
        case .preview(let keys):
            recording?.preview = keys
            return false
        case .cancel:
            recording = nil
            issue = nil
            return true
        case .captureUnavailable:
            recording = nil
            issue = Issue(command: command, message: LocalizedStringResource(
                "Couldn’t start recording the shortcut.", table: "Settings"
            ))
            return true
        case .unsupported:
            return update(command) { throw ShortcutBindingError.unsupported }
        case .binding(let binding):
            return update(command) {
                try settings.setShortcut(binding.clearsShortcutWhenRecording ? nil : binding, for: command)
            }
        }
    }

    @discardableResult
    private func update(_ command: ShortcutCommand, change: () throws -> Void) -> Bool {
        do {
            try change()
            issue = nil
            recording = nil
            return true
        } catch ShortcutBindingError.conflict(let owner) {
            issue = Issue(command: command, message: Self.conflictMessage(for: owner, usingDefault: false))
        } catch ShortcutBindingError.reserved {
            issue = Issue(command: command, message: LocalizedStringResource(
                "This shortcut is already used by macOS or a built-in action.", table: "Settings"
            ))
        } catch ShortcutBindingError.unsupported {
            issue = Issue(command: command, message: LocalizedStringResource(
                "This key cannot be used as a shortcut.", table: "Settings"
            ))
        } catch ShortcutBindingError.unsupportedModifiers {
            let message: LocalizedStringResource
            if command.positionFamily != nil {
                message = LocalizedStringResource("Use at least one modifier key.", table: "Settings")
            } else if command.allowsNonCommandShortcut {
                message = LocalizedStringResource("Use at least one modifier or a function key.", table: "Settings")
            } else {
                message = LocalizedStringResource("Use Command and a supported key. You can add other modifiers.", table: "Settings")
            }
            issue = Issue(command: command, message: message)
        } catch {
            let detail = error.localizedDescription
            issue = Issue(command: command, message: LocalizedStringResource(
                "Couldn’t save the shortcut: \(detail)", table: "Settings"
            ))
        }
        return false
    }
}

enum ShortcutCaptureInput: Equatable {
    case cancel, captureUnavailable, unsupported
    case binding(ShortcutBinding)
    case preview([String])
}

extension ShortcutBinding {
    var clearsShortcutWhenRecording: Bool {
        modifiers.isEmpty && (key == KeyEquivalent.delete.character || key == KeyEquivalent.deleteForward.character)
    }
}

/// Commit on key-up, so holding a captured shortcut cannot repeat into the menu.
struct ShortcutCaptureStroke {
    let modifierOnly: Bool
    private var pressed: Set<UInt16> = []
    private var pending: ShortcutCaptureInput?
    private var modifierBits: UInt = 0
    private(set) var previewKeycaps: [String] = []

    init(modifierOnly: Bool = false, heldFlags: NSEvent.ModifierFlags = []) {
        self.modifierOnly = modifierOnly
        previewKeycaps = ShortcutBinding.modifierKeycaps(for: heldFlags)
        if modifierOnly, !previewKeycaps.isEmpty {
            modifierBits = ShortcutBinding.modifierIdentityBits(for: heldFlags)
            pending = .binding(Self.modifierBinding(heldFlags))
        }
    }

    private static func modifierBinding(_ flags: NSEvent.ModifierFlags) -> ShortcutBinding {
        ShortcutBinding(key: "1", modifiers: ShortcutBinding.eventModifiers(flags), eventFlags: flags)
    }

    mutating func receive(_ event: NSEvent) -> ShortcutCaptureInput? {
        if modifierOnly { return receiveModifiers(event) }
        switch event.type {
        case .flagsChanged:
            if pending == nil { previewKeycaps = ShortcutBinding.modifierKeycaps(for: event.modifierFlags) }
        case .keyDown:
            pressed.insert(event.keyCode)
            if !event.isARepeat {
                let input = Self.input(for: event)
                if pending == nil || input == .cancel {
                    pending = input
                    if case .binding(let binding) = input { previewKeycaps = binding.keycaps }
                    else { previewKeycaps = ShortcutBinding.modifierKeycaps(for: event.modifierFlags) }
                }
            }
        case .keyUp:
            if pressed.remove(event.keyCode) != nil, pressed.isEmpty {
                defer {
                    pending = nil
                    previewKeycaps = ShortcutBinding.modifierKeycaps(for: event.modifierFlags)
                }
                return pending
            }
        default: break
        }
        return nil
    }

    // A number family keeps the modifier chord regardless of any ordinary key
    // pressed with it. Wait for all keys to release before restoring menu dispatch.
    private mutating func receiveModifiers(_ event: NSEvent) -> ShortcutCaptureInput? {
        let bits = ShortcutBinding.modifierIdentityBits(for: event.modifierFlags)
        defer { modifierBits = bits }
        switch event.type {
        case .flagsChanged, .keyDown:
            if event.type == .keyDown {
                pressed.insert(event.keyCode)
                if !event.isARepeat, bits == 0 {
                    let input = Self.input(for: event)
                    if input == .cancel { pending = .cancel }
                    else if case .binding(let binding) = input, binding.clearsShortcutWhenRecording {
                        pending = input
                    }
                }
            }
            if bits != 0, bits & ~modifierBits != 0 || pending == nil,
               pending != .cancel {
                let binding = Self.modifierBinding(event.modifierFlags)
                pending = .binding(binding)
                previewKeycaps = Array(binding.keycaps.dropLast())
            }
        case .keyUp:
            guard pressed.remove(event.keyCode) != nil else { return nil }
        default: return nil
        }
        guard bits == 0, pressed.isEmpty, event.type != .keyDown else { return nil }
        defer {
            pending = nil
            previewKeycaps = []
        }
        return pending
    }

    static func input(for event: NSEvent) -> ShortcutCaptureInput {
        guard event.type == .keyDown else { return .unsupported }
        let modifiers = ShortcutBinding.eventModifiers(event.modifierFlags)
        let physical = ShortcutBinding.physicalKey(event.keyCode)
        let characters = event.charactersIgnoringModifiers ?? ""
        let reported: Character? = characters.count == 1 ? characters.first : nil

        // Fn-transformed navigation can report another real special key.
        if let physical, ShortcutBinding.isNamedSpecialKey(physical) {
            let key = reported.flatMap { ShortcutBinding.isNamedSpecialKey($0) ? $0 : nil } ?? physical
            if key == KeyEquivalent.escape.character, modifiers.isEmpty { return .cancel }
            return .binding(ShortcutBinding(key: key, modifiers: modifiers, eventFlags: event.modifierFlags))
        }

        if let physical, reported == nil, characters.isEmpty,
           event.characters?.isEmpty != false, !event.modifierFlags.contains(.function) {
            return .binding(ShortcutBinding(key: physical, modifiers: modifiers, eventFlags: event.modifierFlags))
        }

        guard let reported, let produced = event.characters, produced.count <= 1 else { return .unsupported }
        var key = switch reported {
        case "\u{7f}": KeyEquivalent.delete.character
        case "\u{19}": KeyEquivalent.tab.character
        default: reported
        }
        let isSpecial = ShortcutBinding.isNamedSpecialKey(key)
        if event.modifierFlags.contains(.function), !isSpecial || key.isASCII { return .unsupported }
        if key == KeyEquivalent.escape.character, modifiers.isEmpty { return .cancel }

        if !isSpecial {
            if produced.isEmpty || !key.isASCII {
                let layoutModifiers = event.modifierFlags.intersection([.shift, .capsLock])
                guard (!produced.isEmpty || modifiers.contains(.option)),
                      event.characters(byApplyingModifiers: layoutModifiers) == characters else {
                    return .unsupported
                }
            }
            if modifiers.contains(.shift) || modifiers.contains(.command) {
                let menuModifiers: NSEvent.ModifierFlags = modifiers.contains(.command) ? .command : []
                guard let base = event.characters(byApplyingModifiers: menuModifiers), base.count == 1,
                      let baseKey = base.first else { return .unsupported }
                key = baseKey
            }
            guard key.isLetter || key.isNumber || key.isPunctuation || key.isSymbol
                    || key == KeyEquivalent.space.character else { return .unsupported }
        }
        return .binding(ShortcutBinding(key: key, modifiers: modifiers, eventFlags: event.modifierFlags))
    }
}

/// A recorder intercepts local menu equivalents while its Settings panel is active.
struct ShortcutKeyboardCapture: NSViewRepresentable {
    var modifierOnly = false
    var onInput: (ShortcutCaptureInput) -> Bool

    func makeNSView(context: Context) -> CaptureView {
        CaptureView(modifierOnly: modifierOnly, onInput: onInput)
    }

    func updateNSView(_ view: CaptureView, context: Context) { view.onInput = onInput }

    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.stop() }

    final class CaptureView: NSView {
        var onInput: (ShortcutCaptureInput) -> Bool
        private static weak var activeCapture: CaptureView?

        static func isCapturing(in window: NSWindow?) -> Bool {
            activeCapture?.monitor != nil && activeCapture?.window === window
        }
        private var monitor: Any?
        private var windowObserver: NSObjectProtocol?
        private var awaitingStart = false
        private var stroke: ShortcutCaptureStroke

        init(modifierOnly: Bool, onInput: @escaping (ShortcutCaptureInput) -> Bool) {
            self.stroke = ShortcutCaptureStroke(modifierOnly: modifierOnly)
            self.onInput = onInput
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            awaitingStart = true
            // Finish mounting the recorder before accepting the next event.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.awaitingStart else { return }
                self.awaitingStart = false
                self.start(in: window)
            }
        }

        private func start(in window: NSWindow) {
            guard window.isKeyWindow else {
                _ = onInput(.captureUnavailable)
                return
            }
            if let previous = Self.activeCapture, previous !== self { previous.cancel() }
            let monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak self] event in
                guard let self else { return event }
                return self.filter(event)
            }
            guard let monitor else {
                stop()
                _ = onInput(.captureUnavailable)
                return
            }
            self.monitor = monitor
            Self.activeCapture = self
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
            stroke = ShortcutCaptureStroke(modifierOnly: stroke.modifierOnly, heldFlags: NSEvent.modifierFlags)
            if onInput(.preview(stroke.previewKeycaps)) { stop() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { stop() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func filter(_ event: NSEvent) -> NSEvent? {
            guard let window, window.isKeyWindow, Self.activeCapture === self,
                  event.window == nil || event.window === window else { return event }
            switch event.type {
            case .keyDown, .keyUp, .flagsChanged:
                let before = stroke.previewKeycaps
                let input = stroke.receive(event)
                if before != stroke.previewKeycaps, onInput(.preview(stroke.previewKeycaps)) {
                    stop()
                } else if let input, onInput(input) { stop() }
                // Flags changes also reach AppKit so its native modifier state stays current.
                return event.type == .flagsChanged ? event : nil
            default:
                cancel()
                return event
            }
        }

        private func cancel() {
            stop()
            _ = onInput(.cancel)
        }

        func stop() {
            awaitingStart = false
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
            windowObserver = nil
            stroke = ShortcutCaptureStroke(modifierOnly: stroke.modifierOnly)
            if Self.activeCapture === self { Self.activeCapture = nil }
        }
    }
}

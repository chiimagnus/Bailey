import AppKit
import SwiftUI

struct ShortcutSettingsEntry: Identifiable {
    let command: ShortcutCommand
    let binding: ShortcutBinding?
    let hasOverride: Bool
    var issue: ShortcutBindingError?
    var positionBindings: [ShortcutBinding?] = []

    var id: ShortcutCommand { command }
    var category: ShortcutCommand.Category { command.category }
    var family: ShortcutCommand.PositionFamily? { command.positionFamily }
    var title: LocalizedStringResource { Self.title(for: command) }

    static func title(for command: ShortcutCommand) -> LocalizedStringResource {
        command.positionFamily?.title ?? command.title
    }
    var keycaps: [String]? {
        binding.map { family == nil ? $0.keycaps : Array($0.keycaps.dropLast()) + ["1–9"] }
    }
    var isMixed: Bool { binding == nil && positionBindings.contains { $0 != nil } }
    var hasBinding: Bool { binding != nil || isMixed }
    var hasScopedShortcut: Bool {
        if let family, !positionBindings.isEmpty {
            return zip(family.commands, positionBindings).contains { member, value in
                value.map(member.usesScopedShortcut) == true
            }
        }
        return binding.map(command.usesScopedShortcut) == true
    }

    func matches(_ query: String) -> Bool {
        if ShortcutCommandSearch.matches(query, title: String(localized: title),
                                         identifier: command.configurationKey, shortcut: keycaps?.joined(),
                                         sectionTitle: String(localized: category.title)) { return true }
        guard let family else { return false }
        return zip(family.commands, positionBindings).contains { member, value in
            ShortcutCommandSearch.matches(query, title: String(localized: member.title),
                                          identifier: member.rawValue, shortcut: value?.displayText)
        }
    }

    func matches(_ stroke: ShortcutBinding) -> Bool {
        (positionBindings.isEmpty ? [binding] : positionBindings).contains { $0?.matches(stroke) == true }
    }

    static func entries(in settings: AppSettings) -> [Self] {
        ShortcutCommand.allCases.filter(\.isSettingsEntry).map { command in
            let members = command.positionFamily?.commands ?? [command]
            let bindings = members.map { settings.shortcutBinding(for: $0) }
            let first = bindings[0]
            let uniform = command.positionFamily == nil || zip(members, bindings).allSatisfy { member, value in
                value == first?.replacingKey(Character(member.positionLabel))
            }
            return Self(command: command, binding: uniform ? first : nil,
                        hasOverride: members.contains(where: settings.hasShortcutOverride),
                        issue: members.compactMap(settings.shortcutIssue).first,
                        positionBindings: command.positionFamily == nil ? [] : bindings)
        }
    }
}

struct ShortcutSettingsSections: View {
    let settings: AppSettings
    let search: ShortcutSettingsSearch
    @State private var recording: Recording?
    @State private var issue: Issue?

    private struct Recording {
        let command: ShortcutCommand
        var hasFocus = false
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
        let hasFocus = isRecording && recording?.hasFocus == true
        let prompt = entry.family == nil
            ? String(localized: "Press Shortcut", table: "Settings")
            : String(localized: "Press Modifiers", table: "Settings")
        let mixed = String(localized: "Mixed Shortcuts", table: "Settings")
        let recorded = hasFocus ? recording?.preview ?? [] : []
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
                    if hasFocus && preview.isEmpty {
                        Text(verbatim: prompt)
                            .fontWeight(.medium)
                            .foregroundStyle(Color.accentColor)
                    } else if let keycaps = hasFocus ? preview : entry.keycaps {
                        HStack(spacing: 2) {
                            ForEach(keycaps.indices, id: \.self) { index in
                                ConfirmationKeycap(text: keycaps[index])
                            }
                        }
                        .foregroundStyle(hasFocus ? Color.accentColor : Color.primary)
                        .contentShape(.rect)
                    } else if entry.isMixed {
                        Text(verbatim: mixed)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Add Hotkey", tableName: "Settings")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(entry.title))
                .accessibilityValue(hasFocus ? (preview.isEmpty ? prompt : preview.joined()) :
                    entry.keycaps?.joined() ?? (entry.isMixed ? mixed : String(localized: "Unassigned", table: "Settings")))
                .accessibilityIdentifier("bailey.settings.shortcuts.\(entry.command.configurationKey)")
                .tooltip(!isRecording && entry.hasScopedShortcut
                         ? String(localized: "Works in a focused tree, the tab bar, or a relevant context menu.", table: "Settings")
                         : "")
                .background {
                    if isRecording {
                        ShortcutKeyboardCapture(modifierOnly: entry.family != nil) { input in
                            capture(input, for: entry.command)
                        }
                    }
                }
                restoreButton(for: entry)
            }
            if let message = message(for: entry) {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("bailey.settings.shortcuts.issue")
            }
        }
        .contentShape(.rect)
        .contextMenu {
            if entry.hasBinding {
                Button(String(localized: "Remove Shortcut", table: "Settings")) {
                    update(entry.command) { try settings.setShortcut(nil, for: entry.command) }
                }
            }
        }
        .onDisappear {
            if recording?.command == entry.command { recording = nil }
        }
    }

    private func restoreButton(for entry: ShortcutSettingsEntry) -> some View {
        let name = String(localized: entry.title)
        return Button {
            recording = nil
            update(entry.command) { try settings.resetShortcut(for: entry.command) }
        } label: {
            Image(systemName: "arrow.uturn.backward")
                .font(.callout)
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
        let name = String(localized: ShortcutSettingsEntry.title(for: owner))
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
        case .focusAcquired:
            recording?.hasFocus = true
            return false
        case .preview(let keys):
            recording?.preview = keys
            return false
        case .cancel:
            recording = nil
            issue = nil
            return true
        case .focusUnavailable:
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
        } catch ShortcutBindingError.unsupportedModifiers, ShortcutBindingError.unsupported {
            let message: LocalizedStringResource
            if command.positionFamily != nil {
                message = LocalizedStringResource("Use at least one modifier key.", table: "Settings")
            } else if command.allowsNonCommandShortcut {
                message = LocalizedStringResource("Use at least one modifier and a supported key.", table: "Settings")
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
    case cancel, focusAcquired, focusUnavailable, unsupported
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

    init(modifierOnly: Bool = false) { self.modifierOnly = modifierOnly }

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
                let binding = ShortcutBinding(key: "1", modifiers: ShortcutBinding.eventModifiers(event.modifierFlags),
                                              eventFlags: event.modifierFlags)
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
        let modifiers = ShortcutBinding.eventModifiers(event.modifierFlags)
        guard let characters = event.charactersIgnoringModifiers, characters.count == 1,
              let reportedKey = characters.first,
              let produced = event.characters, produced.count <= 1 else { return .unsupported }

        // AppKit reports backspace as DEL and Shift-Tab as Backtab.
        var key = switch reportedKey {
        case "\u{7f}": KeyEquivalent.delete.character
        case "\u{19}": KeyEquivalent.tab.character
        default: reportedKey
        }
        let isSpecial = ShortcutBinding.isNamedSpecialKey(key)
        // AppKit also applies this flag to genuine navigation and F-keys; it is not a shortcut modifier.
        if event.modifierFlags.contains(.function), !isSpecial || key.isASCII { return .unsupported }
        if key == KeyEquivalent.escape.character, modifiers.isEmpty { return .cancel }

        if !isSpecial {
            if produced.isEmpty || !key.isASCII {
                // A real layout key can have an empty Option/dead-key translation. Do not turn
                // an unattached composition into a shortcut: verify its direct layout character.
                let layoutModifiers = event.modifierFlags.intersection([.shift, .capsLock])
                guard (!produced.isEmpty || modifiers.contains(.option)),
                      event.characters(byApplyingModifiers: layoutModifiers) == characters else {
                    return .unsupported
                }
            }
            if modifiers.contains(.shift) || modifiers.contains(.command) {
                // AppKit's Command layer may translate differently from text (e.g. an IME's brackets).
                // Remove Shift here; it remains explicit on the native menu equivalent.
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

/// A recorder must intercept menu equivalents before normal focus dispatch. The
/// app-local monitor only exists while this one Settings responder owns focus.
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
        private weak var previousResponder: NSResponder?
        private var monitor: Any?
        private var windowObserver: NSObjectProtocol?
        private var awaitingFocus = false
        private var stroke: ShortcutCaptureStroke

        init(modifierOnly: Bool = false, onInput: @escaping (ShortcutCaptureInput) -> Bool) {
            self.stroke = ShortcutCaptureStroke(modifierOnly: modifierOnly)
            self.onInput = onInput
            super.init(frame: .zero)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            awaitingFocus = true
            // SwiftUI must finish the button's native focus transaction first.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, self.awaitingFocus else { return }
                self.awaitingFocus = false
                self.start(in: window)
            }
        }

        private func start(in window: NSWindow) {
            previousResponder = window.firstResponder
            guard window.isKeyWindow, window.makeFirstResponder(self), window.firstResponder === self else {
                _ = onInput(.focusUnavailable)
                return
            }
            let monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak self] event in
                guard let self else { return event }
                return self.filter(event)
            }
            guard let monitor else {
                stop()
                _ = onInput(.focusUnavailable)
                return
            }
            self.monitor = monitor
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
            if onInput(.focusAcquired) { stop() }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { stop() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned, monitor != nil {
                stop(restoreFocus: false)
                _ = onInput(.cancel)
            }
            return resigned
        }

        private func filter(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.isKeyWindow,
                  window.firstResponder === self else { return event }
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

        func stop(restoreFocus: Bool = true) {
            awaitingFocus = false
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
            windowObserver = nil
            stroke = ShortcutCaptureStroke(modifierOnly: stroke.modifierOnly)
            if restoreFocus, let window, window.firstResponder === self {
                _ = window.makeFirstResponder(previousResponder)
            }
            previousResponder = nil
        }
    }
}

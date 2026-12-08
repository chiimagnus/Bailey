import AppKit
import SwiftUI

struct ShortcutSettingsFilter {
    var query = ""
    var keyQuery: ShortcutBinding?
    var categories: Set<ShortcutCommand.Category> = []

    var hasSelectedCategories: Bool { !categories.isEmpty }

    func includes(_ entry: ShortcutSettingsEntry) -> Bool {
        (categories.isEmpty || categories.contains(entry.category))
            && (keyQuery == nil || entry.binding == keyQuery)
            && (query.isEmpty || entry.matches(query))
    }
}

struct ShortcutSettingsEntry: Identifiable {
    let command: ShortcutCommand
    let binding: ShortcutBinding?
    let hasOverride: Bool
    var conflict: ShortcutCommand?
    var overrideHasUnsupportedModifiers = false

    var id: ShortcutCommand { command }
    var category: ShortcutCommand.Category { command.category }
    var hasScopedShortcut: Bool { binding.map(command.usesScopedShortcut) == true }

    func matches(_ query: String) -> Bool {
        ShortcutCommandSearch.matches(query, title: String(localized: command.title),
                                      identifier: command.rawValue, shortcut: binding?.displayText)
    }

    static func entries(in settings: AppSettings) -> [Self] {
        ShortcutCommand.allCases.map {
            Self(command: $0, binding: settings.shortcutBinding(for: $0),
                 hasOverride: settings.hasShortcutOverride(for: $0), conflict: settings.shortcutConflict(for: $0),
                 overrideHasUnsupportedModifiers: settings.shortcutOverrideHasUnsupportedModifiers(for: $0))
        }
    }
}

struct ShortcutSettingsToolbar: ToolbarContent {
    @Binding var filter: ShortcutSettingsFilter
    @Binding var keySearchCapture: ShortcutKeySearchCapture
    @State private var showsFilters = false

    var body: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            ShortcutKeySearchButton(query: $filter.keyQuery, capture: $keySearchCapture)
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItem(placement: .primaryAction) {
            Button { showsFilters.toggle() } label: {
                Image(systemName: filter.hasSelectedCategories
                      ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(filter.hasSelectedCategories ? Color.white : Color.primary, Color.accentColor)
                    .scaleEffect(filter.hasSelectedCategories ? 1.85 : 1)
            }
            .accessibilityLabel(Text("Filters", tableName: "Settings"))
            .accessibilityIdentifier("bailey.settings.shortcuts.filters")
            .popover(isPresented: $showsFilters, arrowEdge: .bottom) {
                ShortcutFilterPopover(selectedCategories: $filter.categories)
            }
        }
    }
}

private struct ShortcutFilterPopover: View {
    @Binding var selectedCategories: Set<ShortcutCommand.Category>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Categories", tableName: "Settings")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(ShortcutCommand.Category.allCases) { category in
                Toggle(isOn: selection(for: category)) {
                    HStack {
                        Label { Text(category.title) } icon: { Image(systemName: category.symbol) }
                        Spacer()
                        Text(ShortcutCommand.allCases.count { $0.category == category }.formatted())
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("bailey.settings.shortcuts.filter.\(category.rawValue)")
            }
        }
        .padding(12)
        .frame(width: 254)
    }

    private func selection(for category: ShortcutCommand.Category) -> Binding<Bool> {
        Binding(get: { selectedCategories.contains(category) }, set: { isSelected in
            if isSelected {
                selectedCategories.insert(category)
            } else {
                selectedCategories.remove(category)
            }
        })
    }
}

struct ShortcutSettingsSections: View {
    let settings: AppSettings
    let filter: ShortcutSettingsFilter
    @State private var recording: Recording?
    @State private var issue: Issue?

    private struct Recording {
        let command: ShortcutCommand
        var hasFocus = false
    }

    private struct Issue {
        let command: ShortcutCommand
        let message: LocalizedStringResource
    }

    var body: some View {
        let entries = ShortcutSettingsEntry.entries(in: settings).filter(filter.includes)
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
        let prompt = String(localized: "Press Shortcut", table: "Settings")
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(entry.command.title)
                Spacer()
                Button {
                    issue = nil
                    if recording?.command != entry.command {
                        recording = Recording(command: entry.command)
                    }
                } label: {
                    if hasFocus {
                        Text(verbatim: prompt)
                            .fontWeight(.medium)
                            .foregroundStyle(Color.accentColor)
                    } else if let binding = entry.binding {
                        let keycaps = binding.keyboardShortcut.keycaps
                        HStack(spacing: 2) {
                            ForEach(keycaps.indices, id: \.self) { index in
                                ConfirmationKeycap(text: keycaps[index])
                            }
                        }
                        .contentShape(.rect)
                    } else {
                        Text("Add Hotkey", tableName: "Settings")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(entry.command.title))
                .accessibilityValue(hasFocus ? prompt :
                    entry.binding?.displayText ?? String(localized: "Unassigned", table: "Settings"))
                .accessibilityIdentifier("bailey.settings.shortcuts.\(entry.command.rawValue)")
                .tooltip(!isRecording && entry.hasScopedShortcut
                         ? String(localized: "Works in a focused tree, the tab bar, or a relevant context menu.", table: "Settings")
                         : "")
                .background {
                    if isRecording {
                        ShortcutKeyboardCapture { input in capture(input, for: entry.command) }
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
            if entry.binding != nil {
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
        let name = String(localized: entry.command.title)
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
        .accessibilityIdentifier("bailey.settings.shortcuts.restore.\(entry.command.rawValue)")
    }

    private func message(for entry: ShortcutSettingsEntry) -> LocalizedStringResource? {
        if let issue, issue.command == entry.command { return issue.message }
        if entry.overrideHasUnsupportedModifiers {
            return LocalizedStringResource("Unsupported modifiers; using the default shortcut.", table: "Settings")
        }
        guard let conflict = entry.conflict else { return nil }
        let name = String(localized: conflict.title)
        return LocalizedStringResource("Conflicts with \(name); using the default shortcut.", table: "Settings")
    }

    private func capture(_ input: ShortcutCaptureInput, for command: ShortcutCommand) -> Bool {
        guard recording?.command == command else { return true }
        switch input {
        case .focusAcquired:
            recording?.hasFocus = true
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
            return update(command) { try settings.setShortcut(binding, for: command) }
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
            let name = String(localized: owner.title)
            issue = Issue(command: command, message: LocalizedStringResource(
                "Already used by \(name)", table: "Settings"
            ))
        } catch ShortcutBindingError.reserved {
            issue = Issue(command: command, message: LocalizedStringResource(
                "This shortcut is already used by macOS or a built-in action.", table: "Settings"
            ))
        } catch ShortcutBindingError.unsupportedModifiers, ShortcutBindingError.unsupported {
            let message = command.allowsNonCommandShortcut
                ? LocalizedStringResource("Use at least one modifier and a supported key.", table: "Settings")
                : LocalizedStringResource("Use Command and a supported key. You can add other modifiers.", table: "Settings")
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
}

/// Commit on key-up, so holding a captured shortcut cannot repeat into the menu.
struct ShortcutCaptureStroke {
    private var pressed: Set<UInt16> = []
    private var pending: ShortcutCaptureInput?

    mutating func receive(_ event: NSEvent) -> ShortcutCaptureInput? {
        switch event.type {
        case .keyDown:
            pressed.insert(event.keyCode)
            if !event.isARepeat {
                let input = Self.input(for: event)
                if pending == nil || input == .cancel { pending = input }
            }
        case .keyUp:
            if pressed.remove(event.keyCode) != nil, pressed.isEmpty {
                defer { pending = nil }
                return pending
            }
        default: break
        }
        return nil
    }

    private static func input(for event: NSEvent) -> ShortcutCaptureInput {
        var modifiers: EventModifiers = []
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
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
        return .binding(ShortcutBinding(key: key, modifiers: modifiers))
    }
}

/// A recorder must intercept menu equivalents before normal focus dispatch. The
/// app-local monitor only exists while this one Settings responder owns focus.
struct ShortcutKeyboardCapture: NSViewRepresentable {
    var onInput: (ShortcutCaptureInput) -> Bool

    func makeNSView(context: Context) -> CaptureView { CaptureView(onInput: onInput) }

    func updateNSView(_ view: CaptureView, context: Context) { view.onInput = onInput }

    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.stop() }

    final class CaptureView: NSView {
        var onInput: (ShortcutCaptureInput) -> Bool
        private weak var previousResponder: NSResponder?
        private var monitor: Any?
        private var windowObserver: NSObjectProtocol?
        private var awaitingFocus = false
        private var stroke = ShortcutCaptureStroke()

        init(onInput: @escaping (ShortcutCaptureInput) -> Bool) {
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
                matching: [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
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
            case .keyDown, .keyUp:
                if let input = stroke.receive(event), onInput(input) { stop() }
                return nil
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
            stroke = ShortcutCaptureStroke()
            if restoreFocus, let window, window.firstResponder === self {
                _ = window.makeFirstResponder(previousResponder)
            }
            previousResponder = nil
        }
    }
}

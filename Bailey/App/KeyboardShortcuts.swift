import SwiftUI

/// A command's identity describes its effect, not the menu or focus which provides its target.
enum ShortcutCommand: String, CaseIterable {
    case newFile = "new-file"
    case newFolder = "new-folder"
    case openFile = "open-file"
    case saveFile = "save-file"
    case find = "find"
    case showFiles = "show-files"
    case settings = "settings"
    case commandPalette = "command-palette"
    case restoreClosedItem = "restore-closed-item"
    case nextSpace = "next-space"
    case previousSpace = "previous-space"
    case addProjects = "add-projects"
    case nextProject = "next-project"
    case previousProject = "previous-project"
    case nextTab = "next-tab"
    case previousTab = "previous-tab"
    case showGit = "show-git"
    case stageAll = "stage-all"
    case diffLayout = "diff-layout"
    case newTerminal = "new-terminal"
    case clearTerminal = "clear-terminal"
    case focusAddressBar = "focus-address-bar"
    case reloadPage = "reload-page"
    case newWindow = "new-window"
    case zoomIn = "zoom-in"
    case zoomOut = "zoom-out"
    case resetZoom = "reset-zoom"

    enum Category: String, CaseIterable, Identifiable {
        case workspace, files, git, terminal, browser, window

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .workspace: LocalizedStringResource("Workspace", table: "Settings")
            case .files: LocalizedStringResource("File Manager", table: "Sidebar")
            case .git: LocalizedStringResource("Git", table: "Settings")
            case .terminal: LocalizedStringResource("Terminal", table: "Terminal")
            case .browser: LocalizedStringResource("Browser", table: "Browser")
            case .window: LocalizedStringResource("Window", table: "Interface")
            }
        }

        var symbol: String {
            switch self {
            case .workspace: "square.stack"
            case .files: "folder"
            case .git: "arrow.triangle.branch"
            case .terminal: "terminal"
            case .browser: "globe"
            case .window: "macwindow"
            }
        }
    }

    var category: Category {
        switch self {
        case .settings, .commandPalette, .restoreClosedItem, .nextSpace, .previousSpace, .addProjects, .nextProject, .previousProject, .nextTab, .previousTab: .workspace
        case .newFile, .newFolder, .openFile, .saveFile, .find, .showFiles: .files
        case .showGit, .stageAll, .diffLayout: .git
        case .newTerminal, .clearTerminal: .terminal
        case .focusAddressBar, .reloadPage: .browser
        case .newWindow, .zoomIn, .zoomOut, .resetZoom: .window
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .newFile: LocalizedStringResource("New File…", table: "Sidebar")
        case .newFolder: LocalizedStringResource("New Folder…", table: "Sidebar")
        case .openFile: LocalizedStringResource("Open File…", table: "Interface")
        case .saveFile: LocalizedStringResource("Save", table: "Interface")
        case .find: LocalizedStringResource("Find…", table: "Interface")
        case .showFiles: LocalizedStringResource("File Manager", table: "Sidebar")
        case .settings: LocalizedStringResource("Settings…", table: "Interface")
        case .commandPalette: LocalizedStringResource("Command Palette…", table: "Interface")
        case .restoreClosedItem: LocalizedStringResource("Reopen Closed Item", table: "Interface")
        case .nextSpace: LocalizedStringResource("Next Space", table: "Interface")
        case .previousSpace: LocalizedStringResource("Previous Space", table: "Interface")
        case .addProjects: LocalizedStringResource("Add Projects…", table: "Interface")
        case .nextProject: LocalizedStringResource("Next Project", table: "Interface")
        case .previousProject: LocalizedStringResource("Previous Project", table: "Interface")
        case .nextTab: LocalizedStringResource("Next Tab", table: "Interface")
        case .previousTab: LocalizedStringResource("Previous Tab", table: "Interface")
        case .showGit: LocalizedStringResource("Git Manager", table: "Sidebar")
        case .stageAll: LocalizedStringResource("Stage All Changes", table: "Sidebar")
        case .diffLayout: LocalizedStringResource("Diff Layout", table: "Git")
        case .newTerminal: LocalizedStringResource("New Terminal", table: "Interface")
        case .clearTerminal: LocalizedStringResource("Clear Terminal", table: "Interface")
        case .focusAddressBar: LocalizedStringResource("Focus Address Bar", table: "Interface")
        case .reloadPage: LocalizedStringResource("Reload Page", table: "Interface")
        case .newWindow: LocalizedStringResource("New Window", table: "Interface")
        case .zoomIn: LocalizedStringResource("Zoom In", table: "Interface")
        case .zoomOut: LocalizedStringResource("Zoom Out", table: "Interface")
        case .resetZoom: LocalizedStringResource("Reset Zoom", table: "Interface")
        }
    }

    var defaultBinding: ShortcutBinding {
        switch self {
        case .newFile: ShortcutBinding(key: "n", modifiers: .command)
        case .newFolder: ShortcutBinding(key: "n", modifiers: [.command, .option])
        case .openFile: ShortcutBinding(key: "o", modifiers: .command)
        case .saveFile: ShortcutBinding(key: "s", modifiers: .command)
        case .find: ShortcutBinding(key: "f", modifiers: .command)
        case .showFiles: ShortcutBinding(key: "e", modifiers: [.command, .shift])
        case .settings: ShortcutBinding(key: ",", modifiers: .command)
        case .commandPalette: ShortcutBinding(key: "p", modifiers: .command)
        case .restoreClosedItem: ShortcutBinding(key: "t", modifiers: [.command, .shift])
        case .nextSpace: ShortcutBinding(key: KeyEquivalent.rightArrow.character, modifiers: [.command, .option])
        case .previousSpace: ShortcutBinding(key: KeyEquivalent.leftArrow.character, modifiers: [.command, .option])
        case .addProjects: ShortcutBinding(key: "a", modifiers: [.command, .shift])
        case .nextProject: ShortcutBinding(key: "]", modifiers: [.command, .option])
        case .previousProject: ShortcutBinding(key: "[", modifiers: [.command, .option])
        case .nextTab: ShortcutBinding(key: "]", modifiers: [.command, .shift])
        case .previousTab: ShortcutBinding(key: "[", modifiers: [.command, .shift])
        case .showGit: ShortcutBinding(key: "g", modifiers: [.command, .shift])
        case .stageAll: ShortcutBinding(key: "y", modifiers: [.command, .shift])
        case .diffLayout: ShortcutBinding(key: "u", modifiers: [.command, .option])
        case .newTerminal: ShortcutBinding(key: "t", modifiers: .command)
        case .clearTerminal: ShortcutBinding(key: "k", modifiers: .command)
        case .focusAddressBar: ShortcutBinding(key: "l", modifiers: .command)
        case .reloadPage: ShortcutBinding(key: "r", modifiers: .command)
        case .newWindow: ShortcutBinding(key: "n", modifiers: [.command, .shift])
        case .zoomIn: ShortcutBinding(key: "+", modifiers: .command)
        case .zoomOut: ShortcutBinding(key: "-", modifiers: .command)
        case .resetZoom: ShortcutBinding(key: "0", modifiers: .command)
        }
    }

    func supports(_ binding: ShortcutBinding) -> Bool {
        if binding == defaultBinding { return true }
        // While other menus still have fixed bindings, use the audited free
        // letter range, except Look Up (D), Full Screen (F), and Lock Screen (Q).
        return binding.modifiers == [.control, .command]
            && binding.key.isASCII && ("a"..."z").contains(binding.key)
            && !"dfq".contains(binding.key)
    }
}

enum ShortcutBindingError: Error, Equatable {
    case unsupported
    case conflict(ShortcutCommand)
}

/// Stores a logical key and semantic modifiers, not a physical key code or a translated key name.
struct ShortcutBinding: Equatable {
    let key: Character
    let modifiers: EventModifiers

    init(key: Character, modifiers: EventModifiers) {
        let lowercase = key.lowercased()
        self.key = lowercase.count == 1 ? (lowercase.first ?? key) : key
        self.modifiers = modifiers
    }

    init?(configValue: String) {
        var tokens = configValue.lowercased().split(separator: "+", omittingEmptySubsequences: false)
        guard let logicalKey = tokens.popLast() else { return nil }
        let key: Character
        switch logicalKey {
        case "left": key = KeyEquivalent.leftArrow.character
        case "right": key = KeyEquivalent.rightArrow.character
        case "plus": key = "+"
        default:
            guard logicalKey.count == 1, let character = logicalKey.first else { return nil }
            key = character
        }
        var modifiers: EventModifiers = []
        for token in tokens {
            guard let flag = Self.modifierNames.first(where: { $0.name == token })?.flag,
                  !modifiers.contains(flag) else { return nil }
            modifiers.insert(flag)
        }
        self.init(key: key, modifiers: modifiers)
    }

    var configValue: String {
        let logicalKey = switch key {
        case KeyEquivalent.leftArrow.character: "left"
        case KeyEquivalent.rightArrow.character: "right"
        case "+": "plus"
        default: String(key)
        }
        return (Self.modifierNames.compactMap { modifiers.contains($0.flag) ? String($0.name) : nil }
            + [logicalKey]).joined(separator: "+")
    }

    var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(key), modifiers: modifiers, localization: .custom)
    }

    var displayText: String { keyboardShortcut.keycaps.joined() }

    private static let modifierNames: [(flag: EventModifiers, name: Substring)] = [
        (.control, "control"), (.option, "option"), (.shift, "shift"), (.command, "command"),
    ]
}

extension KeyboardShortcut {
    /// Each component may be displayed as its own keycap or joined as plain hint text.
    var keycaps: [String] {
        let modifierOrder: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"),
                                                          (.shift, "⇧"), (.command, "⌘")]
        let keycap = switch key.character {
        case KeyEquivalent.leftArrow.character: "←"
        case KeyEquivalent.rightArrow.character: "→"
        case KeyEquivalent.upArrow.character: "↑"
        case KeyEquivalent.downArrow.character: "↓"
        case KeyEquivalent.return.character: "↩"
        case KeyEquivalent.escape.character: "⎋"
        case KeyEquivalent.tab.character: "⇥"
        case KeyEquivalent.delete.character: "⌫"
        case KeyEquivalent.deleteForward.character: "⌦"
        case KeyEquivalent.space.character: "␣"
        default: String(key.character).uppercased()
        }
        return modifierOrder.compactMap { modifiers.contains($0.0) ? $0.1 : nil } + [keycap]
    }
}

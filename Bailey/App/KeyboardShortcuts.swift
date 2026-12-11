import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import SwiftUI

/// A command's identity describes its effect, not the menu or focus which provides its target.
enum ShortcutCommand: String, CaseIterable {
    case newFile = "new-file"
    case newFolder = "new-folder"
    case openFile = "open-file"
    case copyAbsolutePath = "copy-absolute-path"
    case copyRelativePath = "copy-relative-path"
    case revealInFinder = "reveal-in-finder"
    case moveFilesHere = "move-files-here"
    case deselect = "deselect"
    case saveFile = "save-file"
    case find = "find"
    case showFiles = "show-files"
    case toggleExcludedFiles = "toggle-excluded-files"
    case showProjects = "show-projects"
    case toggleLeftPanels = "toggle-left-panels"
    case toggleRightPanels = "toggle-right-panels"
    case settings = "settings"
    case commandPalette = "command-palette"
    case restoreClosedItem = "restore-closed-item"
    case nextSpace = "next-space"
    case previousSpace = "previous-space"
    case addProjects = "add-projects"
    case addSSHItems = "add-ssh-items"
    case closeProject = "close-project"
    case nextProject = "next-project"
    case previousProject = "previous-project"
    case nextTab = "next-tab"
    case previousTab = "previous-tab"
    case togglePreview = "toggle-preview"
    case sideBySidePreview = "side-by-side-preview"
    case showGit = "show-git"
    case commit = "commit"
    case stageAll = "stage-all"
    case diffLayout = "diff-layout"
    case newTerminal = "new-terminal"
    case clearTerminal = "clear-terminal"
    case newBrowserTab = "new-browser-tab"
    case focusAddressBar = "focus-address-bar"
    case reloadPage = "reload-page"
    case stopLoading = "stop-loading"
    case openInDefaultBrowser = "open-in-default-browser"
    case newWindow = "new-window"
    case zoomIn = "zoom-in"
    case zoomOut = "zoom-out"
    case resetZoom = "reset-zoom"

    case spacePosition1 = "space-position-1"
    case spacePosition2 = "space-position-2"
    case spacePosition3 = "space-position-3"
    case spacePosition4 = "space-position-4"
    case spacePosition5 = "space-position-5"
    case spacePosition6 = "space-position-6"
    case spacePosition7 = "space-position-7"
    case spacePosition8 = "space-position-8"
    case spacePosition9 = "space-position-9"
    case projectPosition1 = "project-position-1"
    case projectPosition2 = "project-position-2"
    case projectPosition3 = "project-position-3"
    case projectPosition4 = "project-position-4"
    case projectPosition5 = "project-position-5"
    case projectPosition6 = "project-position-6"
    case projectPosition7 = "project-position-7"
    case projectPosition8 = "project-position-8"
    case projectPosition9 = "project-position-9"
    case tabPosition1 = "tab-position-1"
    case tabPosition2 = "tab-position-2"
    case tabPosition3 = "tab-position-3"
    case tabPosition4 = "tab-position-4"
    case tabPosition5 = "tab-position-5"
    case tabPosition6 = "tab-position-6"
    case tabPosition7 = "tab-position-7"
    case tabPosition8 = "tab-position-8"
    case tabPosition9 = "tab-position-9"

    enum PositionFamily: String, CaseIterable {
        case space, project, tab

        var commands: [ShortcutCommand] { (0..<9).compactMap { command(at: $0) } }
        var configKey: String { "\(rawValue)-positions" }

        var title: LocalizedStringResource {
            switch self {
            case .space: LocalizedStringResource("Switch to Spaces 1–9", table: "Settings")
            case .project: LocalizedStringResource("Switch to Projects 1–9", table: "Settings")
            case .tab: LocalizedStringResource("Switch to Tabs 1–9", table: "Settings")
            }
        }

        /// Menu indexes are zero-based. Position commands never capture item identity.
        func command(at index: Int) -> ShortcutCommand? {
            guard (0..<9).contains(index) else { return nil }
            return ShortcutCommand(rawValue: "\(rawValue)-position-\(index + 1)")
        }
    }

    var positionLabel: String { String(rawValue.suffix(1)) }

    var positionFamily: PositionFamily? {
        PositionFamily.allCases.first { rawValue.hasPrefix("\($0.rawValue)-position-") }
    }

    var configurationKey: String { positionFamily?.configKey ?? rawValue }

    var isSettingsEntry: Bool {
        isCustomizable && (positionFamily.map { $0.command(at: 0) == self } ?? true)
    }

    enum Category: String, CaseIterable, Identifiable {
        case workspace, space, project, tabs, layout, files, editor, git, terminal, browser, window

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .workspace: LocalizedStringResource("Workspace", table: "Settings")
            case .space: LocalizedStringResource("Space", table: "Interface")
            case .project: LocalizedStringResource("Project", table: "Interface")
            case .tabs: LocalizedStringResource("Tabs", table: "Settings")
            case .layout: LocalizedStringResource("Layout", table: "Settings")
            case .files: LocalizedStringResource("File Manager", table: "Sidebar")
            case .editor: LocalizedStringResource("Editor", table: "Settings")
            case .git: LocalizedStringResource("Git", table: "Settings")
            case .terminal: LocalizedStringResource("Terminal", table: "Terminal")
            case .browser: LocalizedStringResource("Browser", table: "Browser")
            case .window: LocalizedStringResource("Window", table: "Interface")
            }
        }
    }

    var isCustomizable: Bool {
        switch self {
        case .copyAbsolutePath, .copyRelativePath, .moveFilesHere, .deselect,
             .newFile, .newFolder, .openFile, .revealInFinder, .saveFile, .find, .settings: false
        default: true
        }
    }

    var defaultShortcut: KeyboardShortcut? { defaultBinding?.keyboardShortcut }

    var category: Category {
        switch self {
        case .settings, .commandPalette, .find: .workspace
        case .nextSpace, .previousSpace, .spacePosition1, .spacePosition2, .spacePosition3,
             .spacePosition4, .spacePosition5, .spacePosition6,
             .spacePosition7, .spacePosition8, .spacePosition9: .space
        case .showProjects, .addProjects, .addSSHItems, .closeProject, .nextProject, .previousProject,
             .projectPosition1, .projectPosition2, .projectPosition3,
             .projectPosition4, .projectPosition5, .projectPosition6,
             .projectPosition7, .projectPosition8, .projectPosition9: .project
        case .restoreClosedItem, .nextTab, .previousTab, .tabPosition1, .tabPosition2, .tabPosition3,
             .tabPosition4, .tabPosition5, .tabPosition6,
             .tabPosition7, .tabPosition8, .tabPosition9: .tabs
        case .toggleLeftPanels, .toggleRightPanels: .layout
        case .newFile, .newFolder, .openFile, .showFiles,
             .copyAbsolutePath, .copyRelativePath, .revealInFinder, .moveFilesHere, .deselect,
             .toggleExcludedFiles: .files
        case .saveFile, .togglePreview, .sideBySidePreview: .editor
        case .showGit, .stageAll, .diffLayout, .commit: .git
        case .newTerminal, .clearTerminal: .terminal
        case .newBrowserTab, .focusAddressBar, .reloadPage, .stopLoading, .openInDefaultBrowser: .browser
        case .newWindow, .zoomIn, .zoomOut, .resetZoom: .window
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .spacePosition1, .spacePosition2, .spacePosition3,
             .spacePosition4, .spacePosition5, .spacePosition6,
             .spacePosition7, .spacePosition8, .spacePosition9:
            PositionFamily.space.title
        case .projectPosition1, .projectPosition2, .projectPosition3,
             .projectPosition4, .projectPosition5, .projectPosition6,
             .projectPosition7, .projectPosition8, .projectPosition9:
            PositionFamily.project.title
        case .tabPosition1, .tabPosition2, .tabPosition3,
             .tabPosition4, .tabPosition5, .tabPosition6,
             .tabPosition7, .tabPosition8, .tabPosition9:
            PositionFamily.tab.title
        case .newFile: LocalizedStringResource("New File…", table: "Sidebar")
        case .newFolder: LocalizedStringResource("New Folder…", table: "Sidebar")
        case .openFile: LocalizedStringResource("Open File…", table: "Interface")
        case .copyAbsolutePath: LocalizedStringResource("Copy Path", table: "Sidebar")
        case .copyRelativePath: LocalizedStringResource("Copy Relative Path", table: "Sidebar")
        case .revealInFinder: LocalizedStringResource("Reveal in Finder", table: "Sidebar")
        case .moveFilesHere: LocalizedStringResource("Move Here", table: "Sidebar")
        case .deselect: LocalizedStringResource("Deselect", table: "Sidebar")
        case .saveFile: LocalizedStringResource("Save", table: "Interface")
        case .find: LocalizedStringResource("Find…", table: "Interface")
        case .showFiles: LocalizedStringResource("File Manager", table: "Sidebar")
        case .toggleExcludedFiles: LocalizedStringResource("Show Excluded Files", table: "Sidebar")
        case .showProjects: LocalizedStringResource("Projects Tab", table: "Interface")
        case .toggleLeftPanels: LocalizedStringResource("Toggle Left Panels", table: "Interface")
        case .toggleRightPanels: LocalizedStringResource("Toggle Right Panels", table: "Interface")
        case .settings: LocalizedStringResource("Settings…", table: "Interface")
        case .commandPalette: LocalizedStringResource("Command Palette…", table: "Interface")
        case .restoreClosedItem: LocalizedStringResource("Reopen Closed Item", table: "Interface")
        case .nextSpace: LocalizedStringResource("Next Space", table: "Interface")
        case .previousSpace: LocalizedStringResource("Previous Space", table: "Interface")
        case .addProjects: LocalizedStringResource("Add Projects…", table: "Interface")
        case .addSSHItems: LocalizedStringResource("Add SSH Files or Projects…", table: "Interface")
        case .closeProject: LocalizedStringResource("Close Project", table: "Sidebar")
        case .nextProject: LocalizedStringResource("Next Project", table: "Interface")
        case .previousProject: LocalizedStringResource("Previous Project", table: "Interface")
        case .nextTab: LocalizedStringResource("Next Tab", table: "Interface")
        case .previousTab: LocalizedStringResource("Previous Tab", table: "Interface")
        case .togglePreview: LocalizedStringResource("Toggle Preview", table: "Editor")
        case .sideBySidePreview: LocalizedStringResource("Show Side by Side", table: "Editor")
        case .commit: LocalizedStringResource("Commit Changes", table: "Settings")
        case .showGit: LocalizedStringResource("Git Manager", table: "Sidebar")
        case .stageAll: LocalizedStringResource("Stage All Changes", table: "Sidebar")
        case .diffLayout: LocalizedStringResource("Diff Layout", table: "Git")
        case .newTerminal: LocalizedStringResource("New Terminal", table: "Interface")
        case .clearTerminal: LocalizedStringResource("Clear Terminal", table: "Interface")
        case .newBrowserTab: LocalizedStringResource("New Browser Tab", table: "Interface")
        case .stopLoading: LocalizedStringResource("Stop Loading", table: "Interface")
        case .openInDefaultBrowser: LocalizedStringResource("Open in Default Browser", table: "Interface")
        case .focusAddressBar: LocalizedStringResource("Focus Address Bar", table: "Interface")
        case .reloadPage: LocalizedStringResource("Reload Page", table: "Interface")
        case .newWindow: LocalizedStringResource("New Window", table: "Interface")
        case .zoomIn: LocalizedStringResource("Zoom In", table: "Interface")
        case .zoomOut: LocalizedStringResource("Zoom Out", table: "Interface")
        case .resetZoom: LocalizedStringResource("Reset Zoom", table: "Interface")
        }
    }

    var defaultBinding: ShortcutBinding? {
        switch self {
        case .spacePosition1, .spacePosition2, .spacePosition3,
             .spacePosition4, .spacePosition5, .spacePosition6,
             .spacePosition7, .spacePosition8, .spacePosition9:
            ShortcutBinding(key: Character(positionLabel), modifiers: .control)
        case .projectPosition1, .projectPosition2, .projectPosition3,
             .projectPosition4, .projectPosition5, .projectPosition6,
             .projectPosition7, .projectPosition8, .projectPosition9:
            ShortcutBinding(key: Character(positionLabel), modifiers: [.option, .command])
        case .tabPosition1, .tabPosition2, .tabPosition3,
             .tabPosition4, .tabPosition5, .tabPosition6,
             .tabPosition7, .tabPosition8, .tabPosition9:
            ShortcutBinding(key: Character(positionLabel), modifiers: .command)
        case .newFile: ShortcutBinding(key: "n", modifiers: .command)
        case .newFolder: ShortcutBinding(key: "n", modifiers: [.command, .option])
        case .openFile: ShortcutBinding(key: "o", modifiers: .command)
        case .copyAbsolutePath: ShortcutBinding(key: "c", modifiers: [.command, .option])
        case .copyRelativePath: ShortcutBinding(key: "c", modifiers: [.command, .option, .shift])
        case .revealInFinder: ShortcutBinding(key: "r", modifiers: [.command, .option])
        case .moveFilesHere: ShortcutBinding(key: "v", modifiers: [.command, .option])
        case .deselect: ShortcutBinding(key: "a", modifiers: [.command, .option])
        case .saveFile: ShortcutBinding(key: "s", modifiers: .command)
        case .find: ShortcutBinding(key: "f", modifiers: .command)
        case .showFiles: ShortcutBinding(key: "e", modifiers: [.command, .shift])
        case .toggleLeftPanels, .toggleRightPanels, .toggleExcludedFiles, .showProjects,
             .nextSpace, .previousSpace, .addSSHItems, .closeProject, .newBrowserTab, .stopLoading, .openInDefaultBrowser: nil
        case .settings: ShortcutBinding(key: ",", modifiers: .command)
        case .commandPalette: ShortcutBinding(key: "p", modifiers: .command)
        case .restoreClosedItem: ShortcutBinding(key: "t", modifiers: [.command, .shift])
        case .addProjects: ShortcutBinding(key: "a", modifiers: [.command, .shift])
        case .nextProject: ShortcutBinding(key: "]", modifiers: [.command, .option])
        case .previousProject: ShortcutBinding(key: "[", modifiers: [.command, .option])
        case .nextTab: ShortcutBinding(key: "]", modifiers: .command)
        case .previousTab: ShortcutBinding(key: "[", modifiers: .command)
        case .togglePreview: ShortcutBinding(key: "v", modifiers: [.command, .shift])
        case .sideBySidePreview: ShortcutBinding(key: "v", modifiers: [.command, .shift, .option])
        case .commit: ShortcutBinding(key: KeyEquivalent.return.character, modifiers: .command)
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

    // These operations need a focused document, terminal or web view, not a tree menu.
    var allowsNonCommandShortcut: Bool {
        switch self {
        case .saveFile, .find, .clearTerminal, .focusAddressBar, .reloadPage, .stopLoading, .openInDefaultBrowser: false
        default: true
        }
    }

    func usesScopedShortcut(_ binding: ShortcutBinding) -> Bool {
        !binding.modifiers.contains(.command) && !binding.hasSameChord(as: defaultBinding)
    }

    func hasUnsupportedModifiers(_ binding: ShortcutBinding) -> Bool {
        (binding.modifiers.isEmpty && !binding.isFunctionKey)
            || (!allowsNonCommandShortcut && !binding.modifiers.contains(.command))
    }

    func validate(_ binding: ShortcutBinding) throws {
        if hasUnsupportedModifiers(binding) { throw ShortcutBindingError.unsupportedModifiers }
        if binding.hasSameChord(as: defaultBinding) { return }
        if binding.isReserved { throw ShortcutBindingError.reserved }
        guard binding.isSupportedCustomKey else { throw ShortcutBindingError.unsupported }
    }
}

extension DockSide {
    var shortcutCommand: ShortcutCommand {
        self == .left ? .toggleLeftPanels : .toggleRightPanels
    }

    func toggleTitle(collapsed: Bool) -> String {
        switch (self, collapsed) {
        case (.left, true): String(localized: "Show Left Panels", table: "Interface")
        case (.left, false): String(localized: "Hide Left Panels", table: "Interface")
        case (.right, true): String(localized: "Show Right Panels", table: "Interface")
        case (.right, false): String(localized: "Hide Right Panels", table: "Interface")
        }
    }
}

extension AppSettings {
    func positionShortcut(_ family: ShortcutCommand.PositionFamily, at index: Int,
                          allowingScopedOverrides: Bool = false) -> KeyboardShortcut? {
        family.command(at: index).flatMap { shortcut(for: $0, allowingScopedOverrides: allowingScopedOverrides) }
    }

    /// A nil alternate shortcut still inherits the primary key from SwiftUI.
    /// Keep the original single menu row only while both bindings are stock.
    var usesDefaultPreviewAlternate: Bool {
        shortcutBinding(for: .togglePreview) == ShortcutCommand.togglePreview.defaultBinding
            && shortcutBinding(for: .sideBySidePreview) == ShortcutCommand.sideBySidePreview.defaultBinding
    }
}

enum ShortcutBindingError: Error, Equatable {
    case unsupportedModifiers
    case unsupported
    case reserved
    case conflict(ShortcutCommand)
}

/// Resolved together so falling back to an original binding cannot leave two active owners.
struct ShortcutPreferences {
    let overrides: [String: TOML.Value]
    let bindings: [ShortcutCommand: ShortcutBinding]
    let issues: [String: ShortcutBindingError]
    let sidedBindings: [ShortcutCommand: ShortcutBinding]

    init(overrides: [String: TOML.Value]) {
        let commands = ShortcutCommand.allCases.filter(\.isSettingsEntry)
        let keys = Set(commands.map(\.configurationKey))
        let stored = overrides.filter { keys.contains($0.key) }
        self.overrides = stored

        var effective = Dictionary(uniqueKeysWithValues: ShortcutCommand.allCases.compactMap { command in
            command.defaultBinding.map { (command, $0) }
        })
        var requested = Set<ShortcutCommand>()
        var rejected: [String: ShortcutBindingError] = [:]

        for command in commands {
            guard let raw = stored[command.configurationKey] else { continue }
            let family = command.positionFamily
            let members = family?.commands ?? [command]
            if raw.bool == false {
                for member in members { effective.removeValue(forKey: member) }
                continue
            }
            do {
                guard let text = raw.string,
                      let binding = ShortcutBinding(configValue: family == nil ? text : "\(text)+1") else {
                    throw ShortcutBindingError.unsupported
                }
                let proposed = try members.map { member in
                    let value = family == nil ? binding : binding.replacingKey(Character(member.positionLabel))
                    try member.validate(value)
                    return (member, value)
                }
                for (member, binding) in proposed where binding != member.defaultBinding {
                    effective[member] = binding
                    requested.insert(member)
                }
            } catch {
                rejected[command.configurationKey] = error as? ShortcutBindingError ?? .unsupported
            }
        }

        while !requested.isEmpty {
            let active = ShortcutCommand.allCases.compactMap { command in
                effective[command].map { (command: command, binding: $0) }
            }
            // Resolve overlapping activation sets, not just equal spellings.
            // Collect the entire round before falling back so duplicates are symmetric.
            let collisions = active.compactMap { member -> (ShortcutCommand, ShortcutCommand)? in
                guard requested.contains(member.command) else { return nil }
                var firstOwner: ShortcutCommand?
                for other in active where other.command != member.command && other.binding.overlaps(member.binding) {
                    if !requested.contains(other.command) { return (member.command, other.command) }
                    firstOwner = firstOwner ?? other.command
                }
                return firstOwner.map { (member.command, $0) }
            }
            if collisions.isEmpty { break }
            for (command, owner) in collisions where requested.contains(command) {
                rejected[command.configurationKey] = .conflict(owner)
                for member in command.positionFamily?.commands ?? [command] {
                    effective[member] = member.defaultBinding
                    requested.remove(member)
                }
            }
        }

        bindings = effective
        issues = rejected
        sidedBindings = effective.filter { $0.value.hasSideRestrictions }
    }

    func setting(_ binding: ShortcutBinding?, for command: ShortcutCommand) throws -> Self {
        guard command.isCustomizable else { throw ShortcutBindingError.reserved }
        let family = command.positionFamily
        let members = family?.commands ?? [command]
        let normalized = family == nil ? binding : binding?.replacingKey(Character(command.positionLabel))
        if let normalized {
            for member in members {
                let proposed = family == nil ? normalized : normalized.replacingKey(Character(member.positionLabel))
                if let owner = ShortcutCommand.allCases.first(where: {
                    !members.contains($0) && bindings[$0]?.overlaps(proposed) == true
                }), !member.hasUnsupportedModifiers(proposed) {
                    throw ShortcutBindingError.conflict(owner)
                }
                try member.validate(proposed)
            }
        }
        var modified = overrides
        if normalized == command.defaultBinding {
            modified.removeValue(forKey: command.configurationKey)
        } else {
            modified[command.configurationKey] = normalized.map {
                .string(family == nil ? $0.configValue : $0.modifierConfigValue)
            } ?? .bool(false)
        }
        let candidate = Self(overrides: modified)
        if let issue = candidate.issues[command.configurationKey] { throw issue }
        if let displaced = ShortcutCommand.allCases.first(where: {
            let key = $0.configurationKey
            guard $0.isSettingsEntry, key != command.configurationKey,
                  case .conflict = candidate.issues[key] else { return false }
            if case .conflict = issues[key] { return false }
            return true
        }) {
            throw ShortcutBindingError.conflict(displaced)
        }
        return candidate
    }
}

/// Stores a logical key and semantic modifiers, not a physical key code or a translated key name.
struct ShortcutBinding: Equatable {
    let key: Character
    let modifiers: SwiftUI.EventModifiers
    // Neither side specified means either side (including both pressed).
    private let leftModifiers: SwiftUI.EventModifiers
    private let rightModifiers: SwiftUI.EventModifiers

    init(key: Character, modifiers: SwiftUI.EventModifiers,
         left: SwiftUI.EventModifiers = [], right: SwiftUI.EventModifiers = []) {
        let normalized = String(key).precomposedStringWithCanonicalMapping
        let lowercase = normalized.lowercased().precomposedStringWithCanonicalMapping
        self.key = (lowercase.unicodeScalars.count == 1 ? lowercase : normalized).first ?? key
        self.modifiers = modifiers
        leftModifiers = left.intersection(modifiers).subtracting(right)
        rightModifiers = right.intersection(modifiers).subtracting(left)
    }

    init(key: Character, modifiers: SwiftUI.EventModifiers, eventFlags: NSEvent.ModifierFlags) {
        let sides = Self.modifierSides(eventFlags, modifiers: modifiers)
        self.init(key: key, modifiers: modifiers, left: sides.left, right: sides.right)
    }

    static func eventModifiers(_ flags: NSEvent.ModifierFlags) -> SwiftUI.EventModifiers {
        modifierNames.reduce(into: SwiftUI.EventModifiers()) { result, modifier in
            if flags.contains(modifier.eventFlag) { result.insert(modifier.flag) }
        }
    }

    private static func modifierSides(_ flags: NSEvent.ModifierFlags, modifiers: SwiftUI.EventModifiers)
        -> (left: SwiftUI.EventModifiers, right: SwiftUI.EventModifiers) {
        var left: SwiftUI.EventModifiers = []
        var right: SwiftUI.EventModifiers = []
        for modifier in modifierNames where modifiers.contains(modifier.flag) {
            let hasLeft = flags.rawValue & modifier.leftMask != 0
            let hasRight = flags.rawValue & modifier.rightMask != 0
            if hasLeft && !hasRight { left.insert(modifier.flag) }
            if hasRight && !hasLeft { right.insert(modifier.flag) }
        }
        return (left, right)
    }

    static func modifierIdentityBits(for flags: NSEvent.ModifierFlags) -> UInt {
        modifierNames.reduce(UInt(0)) { bits, modifier in
            guard flags.contains(modifier.eventFlag) else { return bits }
            return bits | (flags.rawValue & (modifier.eventFlag.rawValue | modifier.leftMask | modifier.rightMask))
        }
    }

    static func modifierKeycaps(for flags: NSEvent.ModifierFlags) -> [String] {
        let modifiers = eventModifiers(flags)
        let sides = modifierSides(flags, modifiers: modifiers)
        return modifierKeycaps(modifiers, left: sides.left, right: sides.right)
    }

    private static func modifierKeycaps(_ modifiers: SwiftUI.EventModifiers,
                                       left: SwiftUI.EventModifiers, right: SwiftUI.EventModifiers) -> [String] {
        modifierNames.compactMap { modifier in
            guard modifiers.contains(modifier.flag) else { return nil }
            let prefix = left.contains(modifier.flag) ? "L" : right.contains(modifier.flag) ? "R" : ""
            return prefix + modifier.symbol
        }
    }

    init?(configValue: String) {
        var tokens = configValue.split(separator: "+", omittingEmptySubsequences: false)
        guard let logicalKey = tokens.popLast() else { return nil }
        let key: Character
        let name = logicalKey.lowercased()
        if let namedKey = Self.namedKeys.first(where: { $0.config == name }) {
            key = namedKey.key
        } else {
            guard logicalKey.count == 1, let character = logicalKey.first else { return nil }
            key = character
        }
        var modifiers: SwiftUI.EventModifiers = []
        var left: SwiftUI.EventModifiers = []
        var right: SwiftUI.EventModifiers = []
        for token in tokens {
            let name = token.lowercased()
            if let modifier = Self.modifierNames.first(where: { $0.name == name }) {
                guard !modifiers.contains(modifier.flag) else { return nil }
                modifiers.insert(modifier.flag)
            } else if let modifier = Self.modifierNames.first(where: { "left-" + $0.name == name }) {
                guard !left.contains(modifier.flag),
                      !modifiers.contains(modifier.flag) || right.contains(modifier.flag) else { return nil }
                modifiers.insert(modifier.flag)
                left.insert(modifier.flag)
            } else if let modifier = Self.modifierNames.first(where: { "right-" + $0.name == name }) {
                guard !right.contains(modifier.flag),
                      !modifiers.contains(modifier.flag) || left.contains(modifier.flag) else { return nil }
                modifiers.insert(modifier.flag)
                right.insert(modifier.flag)
            } else { return nil }
        }
        self.init(key: key, modifiers: modifiers, left: left, right: right)
    }

    var hasSideRestrictions: Bool { !leftModifiers.isEmpty || !rightModifiers.isEmpty }

    func hasSameChord(as other: Self?) -> Bool {
        guard let other else { return false }
        return key == other.key && modifiers == other.modifiers
    }

    // Printable keypad operators can also be produced by Shift on a main-row key.
    private var shiftedOperator: (key: Character, modifiers: SwiftUI.EventModifiers)? {
        switch key {
        case "+": ("=", modifiers.union(.shift))
        case "*": ("8", modifiers.union(.shift))
        case "=", "8": modifiers.contains(.shift) ? (key, modifiers) : nil
        default: nil
        }
    }

    /// An unspecified side overlaps either side, but opposing qualified sides do not overlap.
    func overlaps(_ other: Self) -> Bool {
        guard leftModifiers.isDisjoint(with: other.rightModifiers),
              rightModifiers.isDisjoint(with: other.leftModifiers) else { return false }
        if hasSameChord(as: other) { return true }
        guard let alias = shiftedOperator, let otherAlias = other.shiftedOperator else { return false }
        return alias.key == otherAlias.key && alias.modifiers == otherAlias.modifiers
    }

    /// For a real stroke, absent device-specific bits must never invent a side.
    func matches(_ stroke: Self, event: NSEvent? = nil) -> Bool {
        guard leftModifiers.isSubset(of: stroke.leftModifiers),
              rightModifiers.isSubset(of: stroke.rightModifiers) else { return false }
        if hasSameChord(as: stroke) { return true }
        guard key == "+" || key == "*", let alias = shiftedOperator,
              stroke.key == alias.key, stroke.modifiers == alias.modifiers else { return false }
        guard let event else { return true }
        let flags: NSEvent.ModifierFlags = modifiers.contains(.command) ? [.command, .shift] : .shift
        return event.characters(byApplyingModifiers: flags) == String(key)
    }

    func replacingKey(_ key: Character) -> Self {
        Self(key: key, modifiers: modifiers, left: leftModifiers, right: rightModifiers)
    }

    var modifierConfigValue: String {
        Self.modifierNames.compactMap { modifier -> String? in
            guard modifiers.contains(modifier.flag) else { return nil }
            let prefix = leftModifiers.contains(modifier.flag) ? "left-"
                : rightModifiers.contains(modifier.flag) ? "right-" : ""
            return prefix + modifier.name
        }.joined(separator: "+")
    }

    var configValue: String {
        let logicalKey = Self.namedKeys.first(where: { $0.key == key })?.config ?? String(key)
        return modifiers.isEmpty ? logicalKey : modifierConfigValue + "+" + logicalKey
    }

    fileprivate var isSupportedCustomKey: Bool {
        let recognized: SwiftUI.EventModifiers = [.control, .option, .shift, .command]
        guard modifiers.subtracting(recognized).isEmpty else { return false }
        if Self.namedKeys.contains(where: { $0.key == key }) { return true }
        if !key.isASCII {
            return key.unicodeScalars.count == 1 && (key.isLetter || key.isNumber || key.isPunctuation || key.isSymbol)
        }
        if key.isLetter || key.isNumber { return true }
        // Canonical unshifted ASCII punctuation. The recorder retains Shift
        // explicitly instead of storing the symbol produced by Shift.
        return ",.-=[]/;\\'`*".contains(key)
    }

    fileprivate var isReserved: Bool {
        let navigation = [
            KeyEquivalent.leftArrow, .rightArrow, .upArrow, .downArrow,
            .home, .end, .pageUp, .pageDown, .delete, .deleteForward,
        ]
        if navigation.contains(where: { $0.character == key }) {
            // Native text, tree and Ghostty navigation/editing; stronger chords
            // are not automatically owned by a navigation key.
            if !modifiers.contains(.command) { return true }
            if modifiers == .command || modifiers == [.command, .shift] { return true }
            if modifiers == [.command, .option] {
                return key != KeyEquivalent.leftArrow.character && key != KeyEquivalent.rightArrow.character
            }
            return false
        }
        if key == KeyEquivalent.space.character {
            return !modifiers.contains(.command) || modifiers == .command
                || modifiers == [.command, .control] || modifiers == [.command, .option]
                || modifiers == [.command, .shift]
        }
        if key == KeyEquivalent.return.character || key == "\u{3}" {
            return !modifiers.contains(.command) || modifiers == .command
        }
        if key == KeyEquivalent.tab.character {
            return !modifiers.contains(.command) || modifiers == .command
                || modifiers == [.command, .shift]
        }
        if key == KeyEquivalent.escape.character {
            return !modifiers.contains(.command) || modifiers == .command
                || modifiers == [.command, .option] || modifiers == [.command, .option, .shift]
        }

        switch modifiers {
        case .command:
            // Edit, image duplication, native find/spelling, window lifetime,
            // Settings history and Help. No rich-text formatting menu in Bailey.
            return "acdeghmqvwxz.;[]`?".contains(key)
        case [.option, .command]:
            // Native app/window variants, including the Close Other Tabs alternate.
            return "hmqw".contains(key)
        case [.shift, .command]:
            // System capture, Help, native edit/lifetime and preview alternatives.
            return "3456#$%^/qvwz`?".contains(key)
        case [.shift, .option, .command]:
            return "qv".contains(key)
        case [.control, .command]:
            return "dfq".contains(key)
        default:
            return false
        }
    }

    var isFunctionKey: Bool { Self.functionKeys.contains { $0.key == key } }

    var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(key), modifiers: modifiers, localization: .custom)
    }

    var nativeShortcut: KeyboardShortcut? { hasSideRestrictions ? nil : keyboardShortcut }

    var keycaps: [String] {
        let uppercase = String(key).uppercased()
        let keycap = Self.namedKeycap(for: key) ?? (uppercase.count == 1 ? uppercase : String(key))
        return Self.modifierKeycaps(modifiers, left: leftModifiers, right: rightModifiers) + [keycap]
    }

    var displayText: String { keycaps.joined() }

    static func isNamedSpecialKey(_ key: Character) -> Bool {
        key != "+" && key != KeyEquivalent.space.character && namedKeys.contains { $0.key == key }
    }

    private static func namedKeycap(for key: Character) -> String? {
        namedKeys.first { $0.key == key }?.keycap
    }

    private typealias NamedKey = (key: Character, config: String, keycap: String, code: Int)

    private static let functionKeys: [NamedKey] = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ].enumerated().map { index, code in
        let number = index + 1
        return (Character(UnicodeScalar(NSF1FunctionKey + index)!), "f\(number)", "F\(number)", code)
    }

    private static let namedKeys: [NamedKey] = [
        ("+", "plus", "+", kVK_ANSI_KeypadPlus),
        (KeyEquivalent.space.character, "space", "␣", kVK_Space),
        (KeyEquivalent.return.character, "return", "↩", kVK_Return),
        ("\u{3}", "keypad-enter", "⌤", kVK_ANSI_KeypadEnter),
        (KeyEquivalent.tab.character, "tab", "⇥", kVK_Tab),
        (KeyEquivalent.escape.character, "escape", "⎋", kVK_Escape),
        (KeyEquivalent.delete.character, "delete", "⌫", kVK_Delete),
        (KeyEquivalent.deleteForward.character, "delete-forward", "⌦", kVK_ForwardDelete),
        (KeyEquivalent.leftArrow.character, "left", "←", kVK_LeftArrow),
        (KeyEquivalent.rightArrow.character, "right", "→", kVK_RightArrow),
        (KeyEquivalent.upArrow.character, "up", "↑", kVK_UpArrow),
        (KeyEquivalent.downArrow.character, "down", "↓", kVK_DownArrow),
        (KeyEquivalent.home.character, "home", "↖", kVK_Home),
        (KeyEquivalent.end.character, "end", "↘", kVK_End),
        (KeyEquivalent.pageUp.character, "page-up", "⇞", kVK_PageUp),
        (KeyEquivalent.pageDown.character, "page-down", "⇟", kVK_PageDown),
        (Character(UnicodeScalar(NSHelpFunctionKey)!), "help", "Help", kVK_Help),
        (Character(UnicodeScalar(NSClearLineFunctionKey)!), "keypad-clear", "Clear", kVK_ANSI_KeypadClear),
    ] + functionKeys

    // Printable keys otherwise follow the active keyboard layout.
    static func physicalKey(_ code: UInt16) -> Character? {
        switch Int(code) {
        case kVK_ANSI_KeypadMultiply: "*"
        case kVK_ANSI_KeypadMinus: "-"
        case kVK_ANSI_KeypadDivide: "/"
        case kVK_ANSI_KeypadEquals: "="
        default: namedKeys.first { $0.code == Int(code) }?.key
        }
    }

    private static let modifierNames: [(flag: SwiftUI.EventModifiers, name: String, eventFlag: NSEvent.ModifierFlags,
                                        symbol: String, leftMask: UInt, rightMask: UInt)] = [
        (.control, "control", .control, "⌃", UInt(NX_DEVICELCTLKEYMASK), UInt(NX_DEVICERCTLKEYMASK)),
        (.option, "option", .option, "⌥", UInt(NX_DEVICELALTKEYMASK), UInt(NX_DEVICERALTKEYMASK)),
        (.shift, "shift", .shift, "⇧", UInt(NX_DEVICELSHIFTKEYMASK), UInt(NX_DEVICERSHIFTKEYMASK)),
        (.command, "command", .command, "⌘", UInt(NX_DEVICELCMDKEYMASK), UInt(NX_DEVICERCMDKEYMASK)),
    ]
}

extension KeyboardShortcut {
    /// Each component may be displayed as its own keycap or joined as plain hint text.
    var keycaps: [String] {
        ShortcutBinding(key: key.character, modifiers: modifiers).keycaps
    }
}

import AppKit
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
            LocalizedStringResource("Switch to Space \(positionLabel)", table: "Interface")
        case .projectPosition1, .projectPosition2, .projectPosition3,
             .projectPosition4, .projectPosition5, .projectPosition6,
             .projectPosition7, .projectPosition8, .projectPosition9:
            LocalizedStringResource("Switch to Project \(positionLabel)", table: "Interface")
        case .tabPosition1, .tabPosition2, .tabPosition3,
             .tabPosition4, .tabPosition5, .tabPosition6,
             .tabPosition7, .tabPosition8, .tabPosition9:
            LocalizedStringResource("Switch to Tab \(positionLabel)", table: "Interface")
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
        binding.withoutSides != defaultBinding && !binding.modifiers.contains(.command)
    }

    func hasUnsupportedModifiers(_ binding: ShortcutBinding) -> Bool {
        binding.withoutSides != defaultBinding && (binding.modifiers.isEmpty
            || (!allowsNonCommandShortcut && !binding.modifiers.contains(.command)))
    }

    func validate(_ binding: ShortcutBinding) throws {
        if binding.withoutSides == defaultBinding { return }
        if hasUnsupportedModifiers(binding) { throw ShortcutBindingError.unsupportedModifiers }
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
    let issues: [ShortcutCommand: ShortcutBindingError]
    let sidedBindings: [ShortcutCommand: ShortcutBinding]

    init(overrides: [String: TOML.Value]) {
        let stored = overrides.filter { ShortcutCommand(rawValue: $0.key)?.isCustomizable != false }
        self.overrides = stored
        func configuredFamily(_ command: ShortcutCommand) -> ShortcutCommand.PositionFamily? {
            command.positionFamily.flatMap { stored[$0.configKey] != nil ? $0 : nil }
        }

        var effective: [ShortcutCommand: ShortcutBinding] = [:]
        var requested = Set<ShortcutCommand>()
        var rejected: [ShortcutCommand: ShortcutBindingError] = [:]

        for command in ShortcutCommand.allCases {
            let family = configuredFamily(command)
            if let family, family.command(at: 0) != command { continue }
            let members = family?.commands ?? [command]
            let raw = stored[family?.configKey ?? command.rawValue]
            if raw?.bool == false { continue }
            for member in members { effective[member] = member.defaultBinding }
            guard let raw else { continue }
            do {
                guard let text = raw.string else { throw ShortcutBindingError.unsupported }
                let proposed = try members.map { member in
                    let value = family == nil ? text : "\(text)+\(member.positionLabel)"
                    guard let binding = ShortcutBinding(configValue: value) else {
                        throw ShortcutBindingError.unsupported
                    }
                    try member.validate(binding)
                    return (member, binding)
                }
                for (member, binding) in proposed where binding != member.defaultBinding {
                    effective[member] = binding
                    requested.insert(member)
                }
            } catch {
                for member in members { rejected[member] = error as? ShortcutBindingError ?? .unsupported }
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
                let others = active.filter {
                    $0.command != member.command && $0.binding.overlaps(member.binding)
                }
                guard let owner = others.first(where: { !requested.contains($0.command) }) ?? others.first
                else { return nil }
                return (member.command, owner.command)
            }
            if collisions.isEmpty { break }
            for (command, owner) in collisions where requested.contains(command) {
                for member in configuredFamily(command)?.commands ?? [command] {
                    rejected[member] = .conflict(owner)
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
        // Editing a family explicitly replaces its former individual overrides.
        for member in members { modified.removeValue(forKey: member.rawValue) }
        if normalized == command.defaultBinding {
            modified.removeValue(forKey: command.configurationKey)
        } else {
            modified[command.configurationKey] = normalized.map {
                .string(family == nil ? $0.configValue : $0.modifierConfigValue)
            } ?? .bool(false)
        }
        let candidate = Self(overrides: modified)
        if let issue = members.compactMap({ candidate.issues[$0] }).first { throw issue }
        if let displaced = ShortcutCommand.allCases.first(where: {
            guard !members.contains($0), case .conflict = candidate.issues[$0] else { return false }
            if case .conflict = issues[$0] { return false }
            return true
        }) {
            throw ShortcutBindingError.conflict(displaced)
        }
        return candidate
    }
}

/// Stores a logical key and semantic modifiers, not a physical key code or a translated key name.
struct ShortcutBinding: Hashable {
    let key: Character
    let modifiers: EventModifiers
    // Neither side specified means either side (including both pressed).
    private let leftModifiers: EventModifiers
    private let rightModifiers: EventModifiers

    init(key: Character, modifiers: EventModifiers,
         left: EventModifiers = [], right: EventModifiers = []) {
        let normalized = String(key).precomposedStringWithCanonicalMapping
        let lowercase = normalized.lowercased().precomposedStringWithCanonicalMapping
        self.key = (lowercase.unicodeScalars.count == 1 ? lowercase : normalized).first ?? key
        self.modifiers = modifiers
        leftModifiers = left.intersection(modifiers).subtracting(right)
        rightModifiers = right.intersection(modifiers).subtracting(left)
    }

    init(key: Character, modifiers: EventModifiers, eventFlags: NSEvent.ModifierFlags) {
        let sides = Self.modifierSides(eventFlags, modifiers: modifiers)
        self.init(key: key, modifiers: modifiers, left: sides.left, right: sides.right)
    }

    static func eventModifiers(_ flags: NSEvent.ModifierFlags) -> EventModifiers {
        modifierNames.reduce(into: EventModifiers()) { result, modifier in
            if flags.contains(modifier.eventFlag) { result.insert(modifier.flag) }
        }
    }

    private static func modifierSides(_ flags: NSEvent.ModifierFlags, modifiers: EventModifiers)
        -> (left: EventModifiers, right: EventModifiers) {
        var left: EventModifiers = []
        var right: EventModifiers = []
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

    private static func modifierKeycaps(_ modifiers: EventModifiers,
                                       left: EventModifiers, right: EventModifiers) -> [String] {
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
        var modifiers: EventModifiers = []
        var left: EventModifiers = []
        var right: EventModifiers = []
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

    var withoutSides: Self { Self(key: key, modifiers: modifiers) }

    // A native plus equivalent can also consume Shift-Equal on layouts where
    // that chord produces "+". Reserve the shared activation across layouts
    // without rewriting the stored logical key or losing sided modifiers.
    private var activationPatterns: [Self] {
        guard key == "+" else { return [self] }
        return [self, Self(key: "=", modifiers: modifiers.union(.shift),
                           left: leftModifiers, right: rightModifiers)]
    }

    /// An unspecified side overlaps either side, but opposing qualified sides do not overlap.
    func overlaps(_ other: Self) -> Bool {
        activationPatterns.contains { lhs in
            other.activationPatterns.contains { rhs in
                lhs.key == rhs.key && lhs.modifiers == rhs.modifiers
                    && lhs.leftModifiers.isDisjoint(with: rhs.rightModifiers)
                    && lhs.rightModifiers.isDisjoint(with: rhs.leftModifiers)
            }
        }
    }

    /// For a real stroke, absent device-specific bits must never invent a side.
    func matches(_ stroke: Self, event: NSEvent? = nil) -> Bool {
        activationPatterns.contains { pattern in
            guard pattern.key == stroke.key, pattern.modifiers == stroke.modifiers,
                  pattern.leftModifiers.isSubset(of: stroke.leftModifiers),
                  pattern.rightModifiers.isSubset(of: stroke.rightModifiers) else { return false }
            // The real event must produce plus in its current layout; a
            // potential overlap alone is not enough to dispatch a sided action.
            if pattern.key != key, let event {
                let flags: NSEvent.ModifierFlags = modifiers.contains(.command) ? [.command, .shift] : .shift
                return event.characters(byApplyingModifiers: flags) == "+"
            }
            return true
        }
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

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(modifiers.rawValue)
        hasher.combine(leftModifiers.rawValue)
        hasher.combine(rightModifiers.rawValue)
    }

    fileprivate var isSupportedCustomKey: Bool {
        let recognized: EventModifiers = [.control, .option, .shift, .command]
        guard modifiers.subtracting(recognized).isEmpty else { return false }
        if Self.namedKeys.contains(where: { $0.key == key }) { return true }
        if !key.isASCII {
            return key.unicodeScalars.count == 1 && (key.isLetter || key.isNumber || key.isPunctuation || key.isSymbol)
        }
        if key.isLetter || key.isNumber { return true }
        // Canonical unshifted ASCII punctuation. The recorder retains Shift
        // explicitly instead of storing the symbol produced by Shift.
        return ",.-=[]/;\\'`".contains(key)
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

    var isFunctionKey: Bool { Self.functionKeys.contains { $0.key == key } }

    static func isNamedSpecialKey(_ key: Character) -> Bool {
        key != "+" && key != KeyEquivalent.space.character && namedKeys.contains { $0.key == key }
    }

    fileprivate static func namedKeycap(for key: Character) -> String? {
        namedKeys.first { $0.key == key }?.keycap
    }

    private typealias NamedKey = (key: Character, config: String, keycap: String)

    private static let functionKeys: [NamedKey] = (NSF1FunctionKey...NSF20FunctionKey).compactMap { value in
        guard let scalar = UnicodeScalar(value) else { return nil }
        let number = value - NSF1FunctionKey + 1
        return (Character(scalar), "f\(number)", "F\(number)")
    }

    private static let namedKeys: [NamedKey] = [
        ("+", "plus", "+"),
        (KeyEquivalent.space.character, "space", "␣"),
        (KeyEquivalent.return.character, "return", "↩"),
        ("\u{3}", "keypad-enter", "⌤"),
        (KeyEquivalent.tab.character, "tab", "⇥"),
        (KeyEquivalent.escape.character, "escape", "⎋"),
        (KeyEquivalent.delete.character, "delete", "⌫"),
        (KeyEquivalent.deleteForward.character, "delete-forward", "⌦"),
        (KeyEquivalent.leftArrow.character, "left", "←"),
        (KeyEquivalent.rightArrow.character, "right", "→"),
        (KeyEquivalent.upArrow.character, "up", "↑"),
        (KeyEquivalent.downArrow.character, "down", "↓"),
        (KeyEquivalent.home.character, "home", "↖"),
        (KeyEquivalent.end.character, "end", "↘"),
        (KeyEquivalent.pageUp.character, "page-up", "⇞"),
        (KeyEquivalent.pageDown.character, "page-down", "⇟"),
    ] + functionKeys

    private static let modifierNames: [(flag: EventModifiers, name: String, eventFlag: NSEvent.ModifierFlags,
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

import AppKit
import Observation
import Foundation
import SwiftUI

/// The app-specific language macOS should use when Bailey next launches.
///
/// `AppleLanguages` is stored in Bailey's own defaults domain, matching the
/// per-app language preference managed by System Settings. Removing it returns
/// control to the user's system language order.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    var id: String { rawValue }

    /// Language names are autonyms so the picker stays usable even when the
    /// current app language is unfamiliar to the user.
    var title: String {
        switch self {
        case .system:
            String(
                localized: "System Default", table: "Settings",
                comment: "Language choice that follows the macOS setting."
            )
        case .english:
            "English"
        case .simplifiedChinese:
            "简体中文"
        }
    }

    static func saved(in defaults: UserDefaults, domainName: String) -> AppLanguage {
        guard
            let domain = defaults.persistentDomain(
                forName: domainName
            ),
            let identifiers = domain["AppleLanguages"] as? [String],
            let identifier = identifiers.first
        else {
            return .system
        }

        return from(identifier: identifier) ?? .system
    }

    private static func from(identifier: String) -> AppLanguage? {
        let normalized = identifier.replacingOccurrences(of: "_", with: "-")
        if normalized == "zh-Hans"
            || normalized.hasPrefix("zh-Hans-")
            || normalized.hasPrefix("zh-CN")
            || normalized.hasPrefix("zh-SG") {
            return .simplifiedChinese
        }
        if normalized == "en" || normalized.hasPrefix("en-") {
            return .english
        }
        return nil
    }

    func persist(in defaults: UserDefaults) {
        switch self {
        case .system:
            defaults.removeObject(forKey: "AppleLanguages")
        case .english, .simplifiedChinese:
            defaults.set([rawValue], forKey: "AppleLanguages")
        }
    }
}

/// File presentation for working-tree changes and commit history in Git; not Files.
nonisolated enum GitViewMode: String, CaseIterable, Identifiable, Sendable {
    case tree
    case list

    var id: String { rawValue }
}

enum ProjectCollapseScope: String, CaseIterable, Identifiable {
    case none
    case previous
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: String(localized: "Do Not Collapse", table: "Settings")
        case .previous: String(localized: "Previous Project Only", table: "Settings")
        case .all: String(localized: "All Other Projects", table: "Settings")
        }
    }
}

/// Shared viewport wrapping policy for source text and Git comparisons.
nonisolated enum EditorWrapMode: String, CaseIterable, Identifiable, Sendable {
    case documents
    case all
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .documents: String(localized: "Documents Only", table: "Settings")
        case .all: String(localized: "All Text Files", table: "Settings")
        case .off: String(localized: "Off", table: "Settings")
        }
    }

    func wraps(path: String) -> Bool {
        switch self {
        case .all: return true
        case .off: return false
        case .documents:
            let name = (path as NSString).lastPathComponent.lowercased()
            switch (name as NSString).pathExtension {
            case "md", "markdown", "mdown", "mkd", "mdx", "txt", "text", "rst", "adoc", "asciidoc":
                return true
            case "":
                return ["readme", "license", "licence", "copying", "changelog", "authors",
                        "contributing", "notice", "news", "install", "thanks"].contains(name)
            default:
                return false
            }
        }
    }
}

/// The five user-adjustable text sizes. Each role is a single persisted preference.
enum FontSizeRole: CaseIterable {
    case panel, terminal, editor, table, reader

    var defaultSize: Double { 17 }

    var range: ClosedRange<Double> { 8...32 }

    var configKey: String {
        switch self {
        case .panel: "panel.font-size"
        case .terminal: "font-size"
        case .editor: "editor.font-size"
        case .table: "table.font-size"
        case .reader: "reader.font-size"
        }
    }

    var keyPath: ReferenceWritableKeyPath<AppSettings, Double> {
        switch self {
        case .panel: \AppSettings.panelFontSize
        case .terminal: \AppSettings.fontSize
        case .editor: \AppSettings.editorFontSize
        case .table: \AppSettings.tableFontSize
        case .reader: \AppSettings.readerFontSize
        }
    }

    func validated(_ value: Double?) -> Double {
        guard let value, range.contains(value) else { return defaultSize }
        return value
    }
}

enum ContentZoomAction {
    case increase, decrease, reset

    func fontSize(_ current: Double, role: FontSizeRole) -> Double {
        switch self {
        case .increase: min(role.range.upperBound, current + 1)
        case .decrease: max(role.range.lowerBound, current - 1)
        case .reset: role.defaultSize
        }
    }

    func pageZoom(_ current: CGFloat) -> CGFloat {
        switch self {
        case .increase: min(3, current * 1.2)
        case .decrease: max(0.5, current / 1.2)
        case .reset: 1
        }
    }
}

/// User-configurable settings, persisted to `~/.config/bailey/config.toml`.
/// Views observe this directly; `WorkspaceWindowModel` re-themes live sessions on
/// any change.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings(controlsApplicationAppearance: true)

    let settingsURL: URL
    private let languageDefaults: UserDefaults
    private let controlsApplicationAppearance: Bool

    static let defaultFilesExclude = FilesExcludeGlob.defaults.patterns

    /// The language this process launched with, kept separate from the pending
    /// selection so Settings can explain when a language change is pending.
    let activeLanguage: AppLanguage

    var language: AppLanguage {
        didSet { language.persist(in: languageDefaults) }
    }

    var languageChangePending: Bool {
        language != activeLanguage
    }

    /// Light/dark appearance override; `system` follows macOS.
    var theme: AppTheme {
        didSet {
            if controlsApplicationAppearance { applyAppearance() }
            save()
        }
    }

    private(set) var appIcon: AppIconChoice

    func selectAppIcon(_ icon: AppIconChoice) throws {
        guard appIcon != icon else { return }
        try persist(exclude: filesExclude, appIcon: icon)
        appIcon = icon
        if controlsApplicationAppearance { applyAppIcon() }
    }

    /// Color theme names, one per appearance; the terminal, window chrome,
    /// and editor all derive from them. `Theme` keeps the resolved
    /// definitions (bailey built-ins plus the ghostty catalog).
    var themeDark: String {
        didSet {
            if controlsApplicationAppearance { reloadThemeSelection() }
            save()
        }
    }

    var themeLight: String {
        didSet {
            if controlsApplicationAppearance { reloadThemeSelection() }
            save()
        }
    }

    /// Shared monospace family for the terminal, source editor, and Git Diff.
    /// Empty string selects the bundled JetBrains Mono.
    var fontFamily: String {
        didSet { save() }
    }

    var fontSize: Double {
        didSet { save() }
    }

    /// Base text size for the IDE, including the Dock and project/tool panels.
    var panelFontSize: Double {
        didSet { save() }
    }

    /// Preserve the default chrome geometry and usable native click targets at small sizes.
    var interfaceChromeScale: CGFloat { max(0.75, CGFloat(panelFontSize / FontSizeRole.panel.defaultSize)) }

    private var lightPreviews: Set<PreviewAppearanceKind> { didSet { save() } }

    subscript(keepLight kind: PreviewAppearanceKind) -> Bool {
        get { lightPreviews.contains(kind) }
        set {
            if newValue == lightPreviews.contains(kind) { return }
            if newValue { lightPreviews.insert(kind) } else { lightPreviews.remove(kind) }
        }
    }

    var editorFontSize: Double { didSet { save() } }
    var tableFontSize: Double { didSet { save() } }
    var readerFontSize: Double { didSet { save() } }

    func fontSize(for role: FontSizeRole) -> Double { self[keyPath: role.keyPath] }

    func setFontSize(_ size: Double, for role: FontSizeRole) {
        let size = role.validated(size)
        if self[keyPath: role.keyPath] != size { self[keyPath: role.keyPath] = size }
    }

    func adjustFontSize(_ role: FontSizeRole, action: ContentZoomAction) {
        setFontSize(action.fontSize(fontSize(for: role), role: role), for: role)
    }

    var showTabCloseOnHover: Bool { didSet { save() } }

    var spacesEnabled: Bool {
        didSet { if spacesEnabled != oldValue { save() } }
    }

    var openWebLinksInDefaultBrowser: Bool {
        didSet { save() }
    }

    var gitViewMode: GitViewMode {
        didSet { save() }
    }

    var gitSmartScroll: Bool { didSet { save() } }

    private(set) var gitHostingRules: [String]

    var gitHostProviders: [String: GitHostedRemoteURL.Provider] {
        (try? GitHostedRemoteURL.validateHostProviders(gitHostingRules)) ?? [:]
    }

    func applyGitHostingRules(_ rules: [String]) throws {
        _ = try GitHostedRemoteURL.validateHostProviders(rules)
        try persist(exclude: filesExclude, hostingRules: rules)
        gitHostingRules = rules
    }

    /// Render terminal glyphs with slightly heavier strokes, like classic
    /// macOS font smoothing. Each backend maps this to its own rasterizer.
    /// Persisted as `terminal.font-thicken`; off by default so Bailey's text
    /// matches a stock Ghostty install.
    var fontThicken: Bool {
        didSet { save() }
    }

    var cursorShape: TerminalCursorShape {
        didSet { save() }
    }

    var cursorBlinking: Bool {
        didSet { save() }
    }

    /// Send Option-key chords to terminal programs as Alt/Meta instead of
    /// letting the active macOS input source produce text. Off by default so
    /// layouts such as Polish Pro can type their Option-composed characters.
    var macosOptionAsAlt: Bool {
        didSet { save() }
    }

    /// Viewport wrapping defaults to prose documents; source and Diff share this policy.
    var editorWrapMode: EditorWrapMode {
        didSet { save() }
    }

    /// Maximum rendered width of unwrapped editor and Diff lines; a separate
    /// setting from word wrapping, which always exposes the entire text.
    var longLineDisplayWidth: LongLineDisplayWidth {
        didSet { save() }
    }

    /// Restore each terminal's previous scrollback (as static, styled text)
    /// when the app relaunches, above the freshly started shell. Off by
    /// default: opt-in, and it writes captured output to disk.
    var restoreTerminalHistory: Bool {
        didSet { save() }
    }

    private static let shortcutPrefix = "shortcuts."
    private var shortcutPreferences: ShortcutPreferences

    func hasShortcutOverride(for command: ShortcutCommand) -> Bool {
        shortcutPreferences.overrides[command.configurationKey] != nil
    }

    func shortcutBinding(for command: ShortcutCommand) -> ShortcutBinding? {
        shortcutPreferences.bindings[command]
    }

    func shortcut(for command: ShortcutCommand, allowingScopedOverrides: Bool = false) -> KeyboardShortcut? {
        guard let binding = shortcutBinding(for: command),
              allowingScopedOverrides || !command.usesScopedShortcut(binding) else { return nil }
        return binding.nativeShortcut
    }

    func sidedShortcut(matching event: NSEvent) -> (ShortcutCommand, ShortcutBinding)? {
        guard !shortcutPreferences.sidedBindings.isEmpty, event.type == .keyDown,
              case .binding(let stroke) = ShortcutCaptureStroke.input(for: event) else { return nil }
        return shortcutPreferences.sidedBindings.first { $0.value.matches(stroke, event: event) }
            .map { ($0.key, $0.value) }
    }

    func shortcutIssue(for command: ShortcutCommand) -> ShortcutBindingError? {
        shortcutPreferences.issues[command.configurationKey]
    }

    func setShortcut(_ binding: ShortcutBinding?, for command: ShortcutCommand) throws {
        try applyShortcutPreferences(shortcutPreferences.setting(binding, for: command))
    }

    func resetShortcut(for command: ShortcutCommand) throws {
        try setShortcut(command.defaultBinding, for: command)
    }

    private func applyShortcutPreferences(_ candidate: ShortcutPreferences) throws {
        guard shortcutPreferences.overrides != candidate.overrides else { return }
        try persist(exclude: filesExclude, shortcutOverrides: candidate.overrides)
        shortcutPreferences = candidate
    }

    var filesProjectCollapseScope: ProjectCollapseScope { didSet { save() } }
    var filesAutoExpandSelectedProject: Bool { didSet { save() } }
    var filesToggleCurrentProjectOnRepeat: Bool { didSet { save() } }

    private(set) var fileExclusions: FilesExcludeGlob
    var filesExclude: [String] { fileExclusions.patterns }

    /// Apply one validated Files rule set only after its configuration is on disk.
    func applyFilesExclude(_ patterns: [String]) throws {
        let rules = try FilesExcludeGlob(patterns)
        try persist(exclude: patterns)
        fileExclusions = rules
    }

    init(configURL: URL = AppIdentity.configURL(),
         languageDefaults: UserDefaults = .standard,
         languageDomain: String = AppIdentity.bundleIdentifier,
         controlsApplicationAppearance: Bool = false) {
        settingsURL = configURL
        self.languageDefaults = languageDefaults
        self.controlsApplicationAppearance = controlsApplicationAppearance
        let savedLanguage = AppLanguage.saved(in: languageDefaults, domainName: languageDomain)
        activeLanguage = savedLanguage
        language = savedLanguage

        let existing = TOML.parse(at: settingsURL)
        let toml = existing ?? [:]
        let shortcuts: [String: TOML.Value] = Dictionary(uniqueKeysWithValues: toml.compactMap { key, value in
            guard key.hasPrefix(Self.shortcutPrefix) else { return nil }
            return (String(key.dropFirst(Self.shortcutPrefix.count)), value)
        })
        shortcutPreferences = ShortcutPreferences(overrides: shortcuts)
        theme = toml["theme"]?.string.flatMap(AppTheme.init(rawValue:)) ?? .system
        appIcon = AppIconChoice.configured(in: toml)
        themeDark = Self.knownTheme(
            toml["theme-dark"]?.string,
            dark: true,
            fallback: Theme.defaultDarkThemeName
        )
        themeLight = Self.knownTheme(
            toml["theme-light"]?.string,
            dark: false,
            fallback: Theme.defaultLightThemeName
        )
        fontFamily = toml["font-family"]?.string ?? ""
        fontSize = FontSizeRole.terminal.validated(toml[FontSizeRole.terminal.configKey]?.double)
        panelFontSize = FontSizeRole.panel.validated(toml[FontSizeRole.panel.configKey]?.double)
        editorFontSize = FontSizeRole.editor.validated(toml[FontSizeRole.editor.configKey]?.double)
        tableFontSize = FontSizeRole.table.validated(toml[FontSizeRole.table.configKey]?.double)
        readerFontSize = FontSizeRole.reader.validated(toml[FontSizeRole.reader.configKey]?.double)
        lightPreviews = Set(PreviewAppearanceKind.allCases.filter {
            toml[$0.configurationKey]?.bool == true
        })
        showTabCloseOnHover = toml["workspace.show-tab-close-on-hover"]?.bool ?? false
        spacesEnabled = toml["workspace.spaces-enabled"]?.bool ?? false
        openWebLinksInDefaultBrowser = toml["browser.open-web-links-in-default-browser"]?.bool ?? true
        gitViewMode = GitViewMode(rawValue: toml["git.view-mode"]?.string ?? "") ?? .tree
        gitSmartScroll = toml["git.smart-scroll"]?.bool ?? true
        if let rules = toml["git.host-providers"]?.strings,
           (try? GitHostedRemoteURL.validateHostProviders(rules)) != nil {
            gitHostingRules = rules
        } else {
            gitHostingRules = []
        }
        fontThicken = toml["terminal.font-thicken"]?.bool ?? false
        cursorShape = TerminalCursorShape(
            rawValue: toml["terminal.cursor-shape"]?.string ?? ""
        ) ?? .block
        cursorBlinking = toml["terminal.cursor-blinking"]?.bool ?? true
        macosOptionAsAlt = toml["terminal.macos-option-as-alt"]?.bool ?? false
        editorWrapMode = EditorWrapMode(rawValue: toml["editor.wrap-mode"]?.string ?? "") ?? .documents
        longLineDisplayWidth = LongLineDisplayWidth(
            rawValue: toml["editor.long-line-width"]?.double.flatMap { number in
                guard number.isFinite, number >= Double(Int.min), number < Double(Int.max) else {
                    return nil
                }
                return Int(exactly: number)
            } ?? LongLineDisplayWidth.standard.rawValue
        ) ?? .standard
        restoreTerminalHistory = toml["terminal.restore-history"]?.bool ?? false
        filesProjectCollapseScope = ProjectCollapseScope(
            rawValue: toml["files.project-collapse-scope"]?.string ?? ""
        ) ?? .previous
        filesAutoExpandSelectedProject = toml["files.auto-expand-selected-project"]?.bool ?? true
        filesToggleCurrentProjectOnRepeat = toml["files.toggle-current-project-on-repeat"]?.bool ?? true
        fileExclusions = toml["files.exclude"]?.strings.flatMap { try? FilesExcludeGlob($0) }
            ?? .defaults
        if controlsApplicationAppearance {
            applyAppearance()
            reloadThemeSelection()
        }
        if existing == nil { save() }
    }

    /// Pushes the active application's names into the shared Theme palette.
    /// Loading an independent configuration does not alter running windows.
    private func reloadThemeSelection() {
        Theme.reloadSelection(light: themeLight, dark: themeDark)
    }

    /// Resolve a saved name against the currently selectable theme catalog.
    private static func knownTheme(
        _ name: String?, dark: Bool, fallback: String
    ) -> String {
        guard let name, Theme.isCommonTheme(named: name, dark: dark) else {
            return fallback
        }
        return name
    }

    /// Overrides the active app's appearance; initial startup also reapplies
    /// this from the application delegate once NSApp is available.
    func applyAppearance() {
        NSApp?.appearance = theme.nsAppearance
    }

    /// Update the live tile and ask the system-owned tile to read the same
    /// persisted preference, including when Bailey subsequently quits.
    func applyAppIcon() {
        NSApp?.applicationIconImage = appIcon.overrideImage(in: .main)
        if controlsApplicationAppearance, !BaileyInstanceMode.isIsolated {
            DistributedNotificationCenter.default().postNotificationName(
                AppIconChoice.notificationName(for: AppIdentity.bundleIdentifier),
                object: nil, userInfo: nil, deliverImmediately: true)
        }
    }

    private func save() {
        do { try persist(exclude: filesExclude) }
        catch { NSLog("bailey: failed to write \(settingsURL.path): \(error)") }
    }

    private static let configurationReferenceStart = "# Bailey configuration reference\n"
    private static let configurationReferenceEnd = "# End Bailey configuration reference\n\n"

    /// Add or refresh the generated reference without changing existing assignments
    /// or handwritten notes. Loading preferences alone does not rewrite the file.
    func documentConfigurationFile() throws {
        let reference = configurationContents(exclude: filesExclude).reference
        let bytes: Data
        do {
            bytes = try Data(contentsOf: settingsURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            try persist(exclude: filesExclude)
            return
        }
        guard let source = String(data: bytes, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let body: Substring
        if source.hasPrefix(Self.configurationReferenceStart),
           let end = source.range(of: Self.configurationReferenceEnd) {
            body = source[end.upperBound...]
        } else {
            body = source[...]
        }
        let documented = Data((reference + body).utf8)
        if documented != bytes {
            try documented.write(to: settingsURL, options: .atomic)
        }
    }

    /// The same key definitions produce both the editable examples and saved values.
    private func configurationContents(
        exclude: [String], hostingRules: [String]? = nil,
        shortcutOverrides: [String: TOML.Value]? = nil, appIcon: AppIconChoice? = nil
    ) -> (reference: String, values: String) {
        var guide = [
            Self.configurationReferenceStart.dropLast().description,
            "# The commented examples show defaults; active assignments follow the reference.",
            "# Edit an existing assignment, or add one if absent. Do not duplicate keys.",
            "# Save, then reopen Bailey to apply manual edits.",
        ]
        var lines: [String] = []
        func section(_ title: String) {
            guide.append(contentsOf: ["#", "# " + title])
        }
        func setting(_ key: String, _ value: String, _ defaultValue: String,
                     _ description: String, alwaysWrite: Bool = false) {
            let example = "\(key) = \(defaultValue)"
            if example.contains("\n") {
                guide.append("# " + description)
                guide.append(contentsOf: example.components(separatedBy: "\n").map { "# " + $0 })
            } else {
                guide.append("# \(example)  # \(description)")
            }
            if alwaysWrite || value != defaultValue { lines.append("\(key) = \(value)") }
        }

        section("Appearance and typography")
        setting("theme", TOML.quote(theme.rawValue), TOML.quote(AppTheme.system.rawValue),
                "Appearance: system, light, dark.")
        setting(AppIconChoice.configurationKey, TOML.quote((appIcon ?? self.appIcon).rawValue), TOML.quote(AppIconChoice.standard.rawValue),
                "Dock icon: default, wax-seal.")
        setting("theme-dark", TOML.quote(themeDark), TOML.quote(Theme.defaultDarkThemeName),
                "Dark palette name from Settings > General.")
        setting("theme-light", TOML.quote(themeLight), TOML.quote(Theme.defaultLightThemeName),
                "Light palette name from Settings > General.")
        for kind in PreviewAppearanceKind.allCases {
            setting(kind.configurationKey, String(self[keepLight: kind]), "false",
                    "Use a white reading background for \(kind.rawValue) previews.")
        }
        setting("font-family", TOML.quote(fontFamily), TOML.quote(""),
                "Shared monospace font; empty uses bundled JetBrains Mono.")
        for role in FontSizeRole.allCases {
            let purpose: String = switch role {
            case .panel: "Interface"
            case .terminal: "Terminal"
            case .editor: "Source editor and Git Diff"
            case .table: "Table"
            case .reader: "Markdown reading"
            }
            setting(role.configKey, TOML.number(fontSize(for: role)), TOML.number(role.defaultSize),
                    "\(purpose) font size in pt (\(TOML.number(role.range.lowerBound))–\(TOML.number(role.range.upperBound))).",
                    alwaysWrite: true)
        }

        section("Workspace and browser")
        setting("workspace.show-tab-close-on-hover", String(showTabCloseOnHover), "false",
                "Replace the leading tab icon with a close button while hovered.")
        setting("workspace.spaces-enabled", String(spacesEnabled), "false", "Group projects into spaces.")
        setting("browser.open-web-links-in-default-browser", String(openWebLinksInDefaultBrowser), "true",
                "False opens document web links in Bailey.")

        section("Git")
        setting("git.view-mode", TOML.quote(gitViewMode.rawValue), TOML.quote(GitViewMode.tree.rawValue),
                "Changes and commit files: tree or list.")
        setting("git.smart-scroll", String(gitSmartScroll), "true",
                "Temporarily expand the Git region being scrolled.")
        guide.append("# Self-hosted Git hosts: use host=provider, e.g. git.example.com=gitlab.")
        guide.append("# Providers: " + GitHostedRemoteURL.Provider.allCases.filter { $0 != .generic }
            .map(\.rawValue).joined(separator: ", ") + ".")
        setting("git.host-providers", TOML.list(hostingRules ?? gitHostingRules), "[]",
                "Empty uses automatic host detection.")

        section("Terminal")
        setting("terminal.font-thicken", String(fontThicken), "false", "Render heavier glyph strokes.")
        setting("terminal.cursor-shape", TOML.quote(cursorShape.rawValue), TOML.quote(TerminalCursorShape.block.rawValue),
                "block, bar, underline.")
        setting("terminal.cursor-blinking", String(cursorBlinking), "true", "Blink the cursor.")
        setting("terminal.macos-option-as-alt", String(macosOptionAsAlt), "false", "Send Option as Alt/Meta.")
        setting("terminal.restore-history", String(restoreTerminalHistory), "false",
                "Save scrollback to disk and restore it on launch.")

        section("Editor")
        setting("editor.wrap-mode", TOML.quote(editorWrapMode.rawValue), TOML.quote(EditorWrapMode.documents.rawValue),
                "Viewport wrapping for source and Diff: documents, all, off.")
        setting("editor.long-line-width", String(longLineDisplayWidth.rawValue),
                String(LongLineDisplayWidth.standard.rawValue),
                "Unwrapped width in pt: 8192, 12288, 24576, or -1 (show all).")

        section("File Manager")
        setting("files.project-collapse-scope", TOML.quote(filesProjectCollapseScope.rawValue), TOML.quote(ProjectCollapseScope.previous.rawValue),
                "Collapse no projects (none), the previous project (previous), or all other projects (all).")
        setting("files.auto-expand-selected-project", String(filesAutoExpandSelectedProject), "true",
                "Automatically expand the selected project root.")
        setting("files.toggle-current-project-on-repeat", String(filesToggleCurrentProjectOnRepeat), "true",
                "Toggle the current project root when its position shortcut is used again.")
        guide.append("# A list replaces defaults; [] disables configured exclusions. Does not modify .gitignore.")
        guide.append("# Root-relative globs: * within a path component, ** across levels, ! for exceptions.")
        guide.append("# Example: \"**/build_*\", \"!**/build_docs\".")
        setting("files.exclude", TOML.list(exclude), TOML.list(Self.defaultFilesExclude),
                "Hide matching paths in Files and Quick Open.")

        section("Keyboard shortcuts")
        guide.append("# Use a key with command, control, option and/or shift; false unbinds.")
        guide.append("# Prefix a modifier with left- or right- for one side; unqualified accepts either side.")
        guide.append("# Example: left-command+b; holding both Command keys during recording stores command+b.")
        guide.append("# Non-command overrides apply only in supported tree/tab scopes; some commands require command.")
        guide.append("# Reserved or conflicting bindings fall back to defaults. Fixed shortcuts are not configurable.")
        let shortcuts = shortcutOverrides ?? shortcutPreferences.overrides
        guide.append("# The three -positions settings apply their modifiers to every digit 1–9.")
        for command in ShortcutCommand.allCases where command.isSettingsEntry {
            let value = command.defaultBinding.map {
                TOML.quote(command.positionFamily == nil ? $0.configValue : $0.modifierConfigValue)
            } ?? "false"
            guide.append("# \(Self.shortcutPrefix)\(command.configurationKey) = \(value)")
        }
        for key in shortcuts.keys.sorted() {
            if let value = shortcuts[key] {
                lines.append("\(Self.shortcutPrefix)\(key) = \(value.encoded)")
            }
        }
        return (guide.joined(separator: "\n") + "\n" + Self.configurationReferenceEnd,
                lines.joined(separator: "\n") + "\n")
    }

    private func persist(
        exclude: [String], hostingRules: [String]? = nil,
        shortcutOverrides: [String: TOML.Value]? = nil, appIcon: AppIconChoice? = nil
    ) throws {
        let document = configurationContents(exclude: exclude, hostingRules: hostingRules,
                                             shortcutOverrides: shortcutOverrides, appIcon: appIcon)
        try FileManager.default.createDirectory(
            at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (document.reference + document.values)
            .write(to: settingsURL, atomically: true, encoding: .utf8)
    }

}

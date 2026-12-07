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

    nonisolated static let configURL = AppIdentity.configDirectory
        .appendingPathComponent("config.toml")
    private let settingsURL: URL
    private let languageDefaults: UserDefaults
    private let controlsApplicationAppearance: Bool

    static let defaultFilesExclude = FilesExcludeGlob.defaults.patterns

    /// The language this process launched with, kept separate from the pending
    /// selection so Settings can explain when a relaunch is required.
    let activeLanguage: AppLanguage

    var language: AppLanguage {
        didSet { language.persist(in: languageDefaults) }
    }

    var languageRequiresRelaunch: Bool {
        language != activeLanguage
    }

    /// Light/dark appearance override; `system` follows macOS.
    var theme: AppTheme {
        didSet {
            if controlsApplicationAppearance { applyAppearance() }
            save()
        }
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

    /// Terminal font family name; empty string means the bundled default
    /// (JetBrains Mono).
    var fontFamily: String {
        didSet { save() }
    }

    var fontSize: Double {
        didSet { save() }
    }

    /// Base text size for project and tool panels. Each panel preserves its relative
    /// hierarchy for section labels, content, metadata, and controls.
    var panelFontSize: Double {
        didSet { save() }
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

    var spacesEnabled: Bool {
        didSet { if spacesEnabled != oldValue { save() } }
    }

    var openWebLinksInDefaultBrowser: Bool {
        didSet { save() }
    }

    var gitViewMode: GitViewMode {
        didSet { save() }
    }

    private(set) var gitHostingRules: [String]

    var gitHostProviders: [String: GitHostedRemoteURL.Provider] {
        (try? GitHostedRemoteURL.validateHostProviders(gitHostingRules)) ?? [:]
    }

    func applyGitHostingRules(_ rules: [String]) throws {
        _ = try GitHostedRemoteURL.validateHostProviders(rules)
        try persist(exclude: filesExclude, hostingRules: rules)
        gitHostingRules = rules
    }

    var gitAlwaysAcceptCheckout: Bool {
        didSet { save() }
    }

    var gitAlwaysProceedPushTag: Bool {
        didSet { save() }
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

    /// Soft-wrap file editor lines to the viewport width. Off by default so
    /// long lines scroll horizontally.
    var wrapLines: Bool {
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
    // The same parsed values are used for validation, activation and serialization.
    // Keep unrecognized entries so an unrelated preference edit cannot discard them.
    private var shortcutOverrides: [String: TOML.Value]
    var hasShortcutOverrides: Bool {
        ShortcutCommand.allCases.contains(where: hasShortcutOverride(for:))
    }

    func hasShortcutOverride(for command: ShortcutCommand) -> Bool {
        shortcutOverrides[command.rawValue] != nil
    }

    func shortcutBinding(for command: ShortcutCommand) -> ShortcutBinding? {
        if shortcutOverrides[command.rawValue]?.bool == false { return nil }
        guard let binding = configuredShortcut(for: command),
              conflictingCommand(for: binding, excluding: command) == nil else {
            return command.defaultBinding
        }
        return binding
    }

    func shortcut(for command: ShortcutCommand) -> KeyboardShortcut? {
        guard let binding = shortcutBinding(for: command) else { return nil }
        if binding == command.defaultBinding {
            return KeyboardShortcut(KeyEquivalent(binding.key), modifiers: binding.modifiers)
        }
        return binding.keyboardShortcut
    }

    func shortcutConflict(for command: ShortcutCommand) -> ShortcutCommand? {
        guard let binding = configuredShortcut(for: command) else { return nil }
        return conflictingCommand(for: binding, excluding: command)
    }

    func setShortcut(_ binding: ShortcutBinding?, for command: ShortcutCommand) throws {
        if let binding {
            if let other = conflictingCommand(for: binding, excluding: command) {
                throw ShortcutBindingError.conflict(other)
            }
            guard command.supports(binding) else { throw ShortcutBindingError.unsupported }
        }
        var overrides = shortcutOverrides
        if binding == command.defaultBinding {
            overrides.removeValue(forKey: command.rawValue)
        } else {
            overrides[command.rawValue] = binding.map { .string($0.configValue) } ?? .bool(false)
        }
        try applyShortcutOverrides(overrides)
    }

    func resetShortcut(for command: ShortcutCommand) throws {
        try setShortcut(command.defaultBinding, for: command)
    }

    private func configuredShortcut(for command: ShortcutCommand) -> ShortcutBinding? {
        guard let raw = shortcutOverrides[command.rawValue]?.string,
              let binding = ShortcutBinding(configValue: raw),
              command.supports(binding) else { return nil }
        return binding
    }

    private func conflictingCommand(for binding: ShortcutBinding, excluding command: ShortcutCommand) -> ShortcutCommand? {
        ShortcutCommand.allCases.first { other in
            other != command && shortcutOverrides[other.rawValue]?.bool != false
                && (configuredShortcut(for: other) ?? other.defaultBinding) == binding
        }
    }

    private func applyShortcutOverrides(_ overrides: [String: TOML.Value]) throws {
        guard shortcutOverrides != overrides else { return }
        try persist(exclude: filesExclude, shortcutOverrides: overrides)
        shortcutOverrides = overrides
    }

    private(set) var fileExclusions: FilesExcludeGlob
    var filesExclude: [String] { fileExclusions.patterns }

    /// Apply one validated Files rule set only after its configuration is on disk.
    func applyFilesExclude(_ patterns: [String]) throws {
        let rules = try FilesExcludeGlob(patterns)
        try persist(exclude: patterns)
        fileExclusions = rules
    }

    init(configURL: URL = AppSettings.configURL,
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
        shortcutOverrides = Dictionary(uniqueKeysWithValues: toml.compactMap { key, value in
            guard key.hasPrefix(Self.shortcutPrefix) else { return nil }
            return (String(key.dropFirst(Self.shortcutPrefix.count)), value)
        })
        theme = toml["theme"]?.string.flatMap(AppTheme.init(rawValue:)) ?? .system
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
        spacesEnabled = toml["workspace.spaces-enabled"]?.bool ?? false
        openWebLinksInDefaultBrowser = toml["browser.open-web-links-in-default-browser"]?.bool ?? true
        gitViewMode = GitViewMode(rawValue: toml["git.view-mode"]?.string ?? "") ?? .tree
        if let rules = toml["git.host-providers"]?.strings,
           (try? GitHostedRemoteURL.validateHostProviders(rules)) != nil {
            gitHostingRules = rules
        } else {
            gitHostingRules = []
        }
        gitAlwaysAcceptCheckout = toml["git.always-accept-checkout"]?.bool ?? false
        gitAlwaysProceedPushTag = toml["git.always-proceed-push-tag"]?.bool ?? false
        fontThicken = toml["terminal.font-thicken"]?.bool ?? false
        cursorShape = TerminalCursorShape(
            rawValue: toml["terminal.cursor-shape"]?.string ?? ""
        ) ?? .block
        cursorBlinking = toml["terminal.cursor-blinking"]?.bool ?? true
        macosOptionAsAlt = toml["terminal.macos-option-as-alt"]?.bool ?? false
        wrapLines = toml["editor.wrap-lines"]?.bool ?? false
        longLineDisplayWidth = LongLineDisplayWidth(
            rawValue: toml["editor.long-line-width"]?.double.flatMap { number in
                guard number.isFinite, number >= Double(Int.min), number < Double(Int.max) else {
                    return nil
                }
                return Int(exactly: number)
            } ?? LongLineDisplayWidth.standard.rawValue
        ) ?? .standard
        restoreTerminalHistory = toml["terminal.restore-history"]?.bool ?? false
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

    func resetFont() {
        fontFamily = ""
        for role in FontSizeRole.allCases { setFontSize(role.defaultSize, for: role) }
        fontThicken = false
    }

    func resetToDefaults() {
        resetFont()
        language = .system
        theme = .system
        themeDark = Theme.defaultDarkThemeName
        themeLight = Theme.defaultLightThemeName
        spacesEnabled = false
        openWebLinksInDefaultBrowser = true
        gitViewMode = .tree
        gitHostingRules = []
        gitAlwaysAcceptCheckout = false
        gitAlwaysProceedPushTag = false
        cursorShape = .block
        cursorBlinking = true
        macosOptionAsAlt = false
        wrapLines = false
        longLineDisplayWidth = .standard
        restoreTerminalHistory = false
        do {
            try applyShortcutOverrides(shortcutOverrides.filter { ShortcutCommand(rawValue: $0.key) == nil })
        } catch { NSLog("bailey: failed to reset shortcuts: \(error)") }
        do { try applyFilesExclude(Self.defaultFilesExclude) }
        catch { NSLog("bailey: failed to reset Files exclusions: \(error)") }
    }

    private func save() {
        do { try persist(exclude: filesExclude) }
        catch { NSLog("bailey: failed to write \(settingsURL.path): \(error)") }
    }

    private func persist(
        exclude: [String], hostingRules: [String]? = nil,
        shortcutOverrides: [String: TOML.Value]? = nil
    ) throws {
        var lines: [String] = []
        if theme != .system {
            lines.append("theme = \(TOML.quote(theme.rawValue))")
        }
        // Top-level like `theme`: the color theme drives the whole window,
        // not just the terminal.
        if themeDark != Theme.defaultDarkThemeName {
            lines.append("theme-dark = \(TOML.quote(themeDark))")
        }
        if themeLight != Theme.defaultLightThemeName {
            lines.append("theme-light = \(TOML.quote(themeLight))")
        }
        if !fontFamily.isEmpty {
            lines.append("font-family = \(TOML.quote(fontFamily))")
        }
        for role in FontSizeRole.allCases {
            lines.append("\(role.configKey) = \(TOML.number(fontSize(for: role)))")
        }
        if spacesEnabled {
            lines.append("workspace.spaces-enabled = true")
        }
        if !openWebLinksInDefaultBrowser {
            lines.append("browser.open-web-links-in-default-browser = false")
        }
        if gitViewMode != .tree {
            lines.append("git.view-mode = \(TOML.quote(gitViewMode.rawValue))")
        }
        let rules = hostingRules ?? gitHostingRules
        if !rules.isEmpty { lines.append("git.host-providers = \(TOML.list(rules))") }
        if gitAlwaysAcceptCheckout {
            lines.append("git.always-accept-checkout = true")
        }
        if gitAlwaysProceedPushTag {
            lines.append("git.always-proceed-push-tag = true")
        }
        if fontThicken {
            lines.append("terminal.font-thicken = true")
        }
        if cursorShape != .block {
            lines.append("terminal.cursor-shape = \(TOML.quote(cursorShape.rawValue))")
        }
        if !cursorBlinking {
            lines.append("terminal.cursor-blinking = false")
        }
        if macosOptionAsAlt {
            lines.append("terminal.macos-option-as-alt = true")
        }
        if wrapLines {
            lines.append("editor.wrap-lines = true")
        }
        if longLineDisplayWidth != .standard {
            lines.append("editor.long-line-width = \(longLineDisplayWidth.rawValue)")
        }
        if restoreTerminalHistory {
            lines.append("terminal.restore-history = true")
        }
        if exclude != Self.defaultFilesExclude {
            lines.append("files.exclude = \(TOML.list(exclude))")
        }
        let shortcuts = shortcutOverrides ?? self.shortcutOverrides
        for key in shortcuts.keys.sorted() {
            if let value = shortcuts[key] {
                lines.append("\(Self.shortcutPrefix)\(key) = \(value.encoded)")
            }
        }
        let dir = settingsURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n")
            .write(to: settingsURL, atomically: true, encoding: .utf8)
    }

}

/// TOML subset used by Bailey: dotted keys, tables, primitive values,
/// one-line arrays and comments.
enum TOML {
    enum Value: Equatable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case array([Value])

        var encoded: String {
            switch self {
            case .string(let value): TOML.quote(value)
            case .number(let value): TOML.number(value)
            case .bool(let value): String(value)
            case .array(let values): "[" + values.map(\.encoded).joined(separator: ", ") + "]"
            }
        }

        var string: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        var double: Double? {
            if case .number(let n) = self { return n }
            return nil
        }

        var bool: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }

        var strings: [String]? {
            guard case .array(let values) = self else { return nil }
            let strings = values.compactMap(\.string)
            return strings.count == values.count ? strings : nil
        }
    }

    static func parse(at url: URL) -> [String: Value]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        var table = ""
        var result: [String: Value] = [:]
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("["), line.hasSuffix("]") {
                table = String(line.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let rawValue = line[line.index(after: eq)...]
                .trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, let value = parseValue(rawValue) else { continue }
            result[table.isEmpty ? key : "\(table).\(key)"] = value
        }
        return result
    }

    static func parseValue(_ raw: String) -> Value? {
        if raw.hasPrefix("[") {
            var values: [Value] = []
            var token = ""
            var depth = 0
            var quoted = false
            var escaped = false
            var closed = false
            for ch in raw {
                if closed {
                    if ch == "#" { break }
                    guard ch.isWhitespace else { return nil }
                    continue
                }
                if quoted {
                    token.append(ch)
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == "\"" { quoted = false }
                    continue
                }
                switch ch {
                case "\"": quoted = true; token.append(ch)
                case "[":
                    depth += 1
                    if depth > 1 { token.append(ch) }
                case "]":
                    depth -= 1
                    guard depth >= 0 else { return nil }
                    if depth == 0 {
                        let value = token.trimmingCharacters(in: .whitespaces)
                        if !value.isEmpty {
                            guard let item = parseValue(value) else { return nil }
                            values.append(item)
                        }
                        closed = true
                    } else { token.append(ch) }
                case "," where depth == 1:
                    let value = token.trimmingCharacters(in: .whitespaces)
                    guard !value.isEmpty, let item = parseValue(value) else { return nil }
                    values.append(item)
                    token = ""
                default: token.append(ch)
                }
            }
            return closed && !quoted && depth == 0 ? .array(values) : nil
        }
        if raw.hasPrefix("\"") {
            var out = ""
            var escaped = false
            for ch in raw.dropFirst() {
                if escaped {
                    switch ch {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    default: out.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    return .string(out)
                } else {
                    out.append(ch)
                }
            }
            return nil
        }
        // Unquoted: strip a trailing comment, then try bool/number.
        let bare = (raw.split(separator: "#", maxSplits: 1,
                              omittingEmptySubsequences: false).first ?? "")
            .trimmingCharacters(in: .whitespaces)
        switch bare {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return Double(bare).map(Value.number)
        }
    }

    static func list(_ values: [String]) -> String {
        "[" + values.map(quote).joined(separator: ", ") + "]"
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\"", "\\": out.append("\\\(ch)")
            case "\n": out.append("\\n")
            case "\t": out.append("\\t")
            default: out.append(ch)
            }
        }
        return out + "\""
    }

    static func number(_ n: Double) -> String {
        n == n.rounded() && abs(n) < 1e15
            ? String(Int(n)) : String(n)
    }
}

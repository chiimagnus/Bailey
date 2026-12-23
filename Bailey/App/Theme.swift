import AppKit
import Observation
import GhosttyTheme
import os

/// The user's light/dark preference. Applied by overriding `NSApp.appearance`,
/// which drives every window, the dynamic colors below, and — through
/// `NSApp.effectiveAppearance` — the terminal theme.
enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return String(localized: "System", table: "Settings", comment: "Appearance that follows the macOS setting.")
        case .light: return String(localized: "Light", table: "Settings", comment: "Light app appearance.")
        case .dark: return String(localized: "Dark", table: "Settings", comment: "Dark app appearance.")
        }
    }

    /// `nil` hands the appearance back to macOS.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// Tracked by SwiftUI views which resolve colors from the static Theme palette.
@MainActor
@Observable
final class ThemeChanges {
    private(set) var revision = 0

    func notifyChange() { revision += 1 }
}

/// App colors, sourced from the ghostty themes the user selected in Settings
/// (one per appearance; GitHub Dark/Light Default out of the box). Terminal
/// sessions consume the definitions directly via `terminal(dark:)`; the
/// `NSColor` properties derive window chrome from the same palette and adapt
/// to the system appearance.
enum Theme {
    nonisolated static let defaultDarkThemeName = defaultDarkDefinition.name
    nonisolated static let defaultLightThemeName = defaultLightDefinition.name

    @MainActor static let changes = ThemeChanges()

    /// Use the catalog's existing definitions without initializing every palette.
    nonisolated static let defaultDarkDefinition = GhosttyThemeDefinition.gitHub_Dark_Default
    nonisolated static let defaultLightDefinition = GhosttyThemeDefinition.gitHub_Light_Default

    /// The default comes first; the other choices retain catalog order.
    nonisolated static let commonDarkThemes: [GhosttyThemeDefinition] = [
        defaultDarkDefinition,
        .adwaita_Dark,
        .afterglow,
        .atom_One_Dark,
        .ayu,
        .ayu_Mirage,
        .catppuccin_Frappe,
        .catppuccin_Macchiato,
        .catppuccin_Mocha,
        .darkPlus,
        .dracula,
        .everforest_Dark_Hard,
        .flexoki_Dark,
        .gitHub_Dark,
        .gitHub_Dark_Dimmed,
        .gruvbox_Dark,
        .gruvbox_Material,
        .iTerm2_Solarized_Dark,
        .kanagawa_Dragon,
        .kanagawa_Wave,
        .material_Dark,
        .monokai_Pro,
        .night_Owl,
        .nord,
        .nvim_Dark,
        .rose_Pine,
        .rose_Pine_Moon,
        .tokyoNight,
        .tokyoNight_Storm,
        .vesper,
    ]
    nonisolated static let commonLightThemes: [GhosttyThemeDefinition] = [
        defaultLightDefinition,
        .adwaita,
        .alabaster,
        .apple_System_Colors_Light,
        .atom_One_Light,
        .ayu_Light,
        .bluloco_Light,
        .catppuccin_Latte,
        .dawnfox,
        .dayfox,
        .everforest_Light_Med,
        .flexoki_Light,
        .gitHub,
        .gitHub_Light_High_Contrast,
        .gitLab_Light,
        .gruvbox_Light,
        .gruvbox_Material_Light,
        .iceberg_Light,
        .iTerm2_Solarized_Light,
        .kanagawa_Lotus,
        .light_Owl,
        .material,
        .modus_Operandi,
        .monokai_Pro_Light,
        .nord_Light,
        .nvim_Light,
        .one_Half_Light,
        .rose_Pine_Dawn,
        .tokyoNight_Day,
        .tomorrow,
    ]

    nonisolated static func isCommonTheme(named name: String, dark: Bool) -> Bool {
        if name == defaultDarkThemeName { return dark }
        if name == defaultLightThemeName { return !dark }
        let themes = dark ? commonDarkThemes : commonLightThemes
        return themes.contains { $0.name == name }
    }

    /// The selected definitions, mirrored out of `AppSettings` because the
    /// dynamic color providers below may resolve outside the main actor.
    private nonisolated static let selection = OSAllocatedUnfairLock(
        initialState: (light: defaultLightDefinition, dark: defaultDarkDefinition)
    )

    /// A bailey built-in or catalog theme by name.
    nonisolated static func definition(named name: String) -> GhosttyThemeDefinition? {
        if name == defaultLightThemeName { return defaultLightDefinition }
        if name == defaultDarkThemeName { return defaultDarkDefinition }
        return commonDarkThemes.first { $0.name == name }
            ?? commonLightThemes.first { $0.name == name }
            ?? GhosttyThemeCatalog.theme(named: name)
    }

    /// Re-resolves the selected themes by name. Called by `AppSettings` on
    /// startup and whenever either terminal theme setting changes; unknown
    /// names keep the defaults.
    @MainActor
    static func reloadSelection(light: String, dark: String) {
        let resolved = (
            light: definition(named: light) ?? defaultLightDefinition,
            dark: definition(named: dark) ?? defaultDarkDefinition
        )
        selection.withLock { $0 = resolved }
        changes.notifyChange()
    }

    /// The selected ghostty theme for one appearance.
    nonisolated static func terminal(dark: Bool) -> GhosttyThemeDefinition {
        selection.withLock { dark ? $0.dark : $0.light }
    }

    static var background: NSColor { dynamic { $0.backgroundNSColor } }
    static var accent: NSColor { dynamic { $0.accentNSColor } }

    /// Hairline separators, derived from the theme's own palette so they
    /// stay visible even when a slot holds a theme that fights the
    /// appearance (say, a light background forced into the dark slot). The
    /// built-in Defaults keep the translucent label hairline the app shipped
    /// with — it reads correctly over their material sidebar.
    static var divider: NSColor {
        dynamic { theme in
            theme.isBaileyDefault
                ? NSColor.labelColor.withAlphaComponent(0.06)
                : theme.surfaceNSColor(elevation: 0.08)
        }
    }

    /// A fresh dynamic color per access: cached instances keep resolving the
    /// theme they were created under, so views re-rendered after a selection
    /// change would repaint with stale colors.
    private nonisolated static func dynamic(
        _ resolve: @escaping @Sendable (GhosttyThemeDefinition) -> NSColor
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return resolve(terminal(dark: isDark))
        }
    }
}

/// UI-facing colors for a ghostty theme definition. The definition stores
/// terminal colors as hex strings; window chrome derives its palette here.
/// Nonisolated so the dynamic color providers can resolve on any thread.
nonisolated extension GhosttyThemeDefinition {
    /// Whether this is one of the default palettes used by material and divider rules.
    var isBaileyDefault: Bool {
        name == Theme.defaultDarkThemeName || name == Theme.defaultLightThemeName
    }

    var backgroundNSColor: NSColor { Self.nsColor(background) }
    var foregroundNSColor: NSColor { Self.nsColor(foreground) }
    var selectionBackgroundNSColor: NSColor {
        selectionNSColor(selectionBackground, fallback: foregroundNSColor)
    }
    var selectionForegroundNSColor: NSColor {
        selectionNSColor(selectionForeground, fallback: backgroundNSColor)
    }

    private func selectionNSColor(_ value: String?, fallback: NSColor) -> NSColor {
        switch value?.lowercased() {
        case "cell-background": backgroundNSColor
        case "cell-foreground": foregroundNSColor
        case let value?: Self.nsColor(value)
        case nil: fallback
        }
    }
    func paletteNSColor(_ index: Int) -> NSColor? {
        palette[index].map(Self.nsColor)
    }

    /// Accent for selection highlights, focus rings, and active icons: ANSI
    /// blue reads as a theme's "link" color, with the cursor color, then the
    /// foreground, as fallbacks for palettes that don't define one.
    var accentNSColor: NSColor {
        (palette[4] ?? cursorColor).map(Self.nsColor) ?? foregroundNSColor
    }

    /// `background` blended toward `foreground`; used for the editor's line
    /// highlight and gutter shades.
    func surfaceNSColor(elevation: CGFloat) -> NSColor {
        backgroundNSColor.blended(withFraction: elevation, of: foregroundNSColor)
            ?? backgroundNSColor
    }

    private static func nsColor(_ hex: String) -> NSColor {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = Int(digits, radix: 16) else {
            return .magenta // Unmistakable flag for a malformed catalog entry.
        }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xff) / 255.0,
            green: CGFloat((value >> 8) & 0xff) / 255.0,
            blue: CGFloat(value & 0xff) / 255.0,
            alpha: 1
        )
    }
}

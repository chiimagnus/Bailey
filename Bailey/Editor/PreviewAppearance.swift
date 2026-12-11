import AppKit
import GhosttyTheme
import SwiftUI

enum PreviewAppearanceKind: String, CaseIterable, Hashable {
    case markdown, table, image, pdf, word

    var configurationKey: String { "preview.\(rawValue).keep-light" }

    var title: String {
        switch self {
        case .markdown: String(localized: "Markdown Preview", table: "Settings")
        case .table: String(localized: "Tables", table: "Settings")
        case .image: String(localized: "Image Preview", table: "Settings")
        case .pdf: String(localized: "PDF Preview", table: "Settings")
        case .word: String(localized: "Word Preview", table: "Settings")
        }
    }

    var icon: String {
        switch self {
        case .markdown: "doc.richtext"
        case .table: "tablecells"
        case .image: "photo"
        case .pdf: "doc.text"
        case .word: "doc.richtext"
        }
    }
}

/// One appearance boundary for file previews, independent of window chrome and source editors.
struct PreviewAppearance: ViewModifier {
    let kind: PreviewAppearanceKind
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.previewWorkspaceColorScheme) private var workspaceColorScheme

    func body(content: Content) -> some View {
        let keepLight = AppSettings.shared[keepLight: kind]
        let workspace = workspaceColorScheme ?? colorScheme
        content
            .environment(\.previewWorkspaceColorScheme, workspace)
            .environment(\.colorScheme, keepLight ? .light : workspace)
            .environment(\.previewKeepsLight, keepLight)
            .background(keepLight ? Color.white : Color.clear)
    }

    static func palette(dark: Bool, kind: PreviewAppearanceKind) -> GhosttyThemeDefinition {
        let _ = Theme.changes.revision
        return AppSettings.shared[keepLight: kind] ? Theme.defaultLightDefinition : Theme.terminal(dark: dark)
    }

    static func apply(to view: NSView, keepLight: Bool) {
        let appearance = keepLight ? NSAppearance(named: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                                                  ? .accessibilityHighContrastAqua : .aqua) : nil
        if view.appearance?.name != appearance?.name { view.appearance = appearance }
    }
}

private struct PreviewKeepsLightKey: EnvironmentKey {
    static let defaultValue = false
}

private struct PreviewWorkspaceColorSchemeKey: EnvironmentKey {
    static let defaultValue: ColorScheme? = nil
}

extension EnvironmentValues {
    fileprivate var previewWorkspaceColorScheme: ColorScheme? {
        get { self[PreviewWorkspaceColorSchemeKey.self] }
        set { self[PreviewWorkspaceColorSchemeKey.self] = newValue }
    }

    var previewKeepsLight: Bool {
        get { self[PreviewKeepsLightKey.self] }
        set { self[PreviewKeepsLightKey.self] = newValue }
    }
}

extension View {
    func previewAppearance(_ kind: PreviewAppearanceKind) -> some View { modifier(PreviewAppearance(kind: kind)) }
}

import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var dockMetrics = DockMetrics.standard
}

struct DockSidebarDetail<Sidebar: View, Detail: View>: View {
    @Environment(\.dockMetrics) private var metrics
    @Environment(\.colorScheme) private var colorScheme
    let fontSize: Double
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        let _ = Theme.changes.revision
        let palette = Theme.terminal(dark: colorScheme == .dark)
        GeometryReader { geometry in
            HStack(spacing: 0) {
                sidebar()
                    .listStyle(.sidebar)
                    .scrollContentBackground(.hidden)
                    .frame(width: min(195 * metrics.scale, geometry.size.width * 0.32))
                Rectangle().fill(Color(nsColor: Theme.divider)).frame(width: 1)
                detail()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(Color(nsColor: palette.foregroundNSColor))
        .tint(Color(nsColor: palette.accentNSColor))
        .environment(\.font, .system(size: CGFloat(fontSize)))
        .environment(\.panelFontScale, PanelTypography.scale(for: fontSize))
    }
}

struct DockSidebarRow: View {
    @Environment(\.dockMetrics) private var metrics
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: 7 * metrics.scale) {
            Image(systemName: icon)
                .symbolRenderingMode(.monochrome)
                .imageScale(.medium)
                .frame(width: 18 * metrics.scale)
                .accessibilityHidden(true)
            Text(title)
                .panelFont(size: PanelTypography.layoutReferenceSize)
                .lineLimit(1)
        }
    }
}

extension View {
    func neutralMenuPicker() -> some View {
        pickerStyle(.menu)
            .tint(Color(nsColor: .labelColor))
    }
}

struct ContentMenuLabel: View {
    let title: String
    let icon: NSImage
    let isSelected: Bool

    var body: some View {
        var text = AttributedString(title)
        if isSelected { text.foregroundColor = Color(nsColor: .controlAccentColor) }
        let image = isSelected && icon.isTemplate
            ? icon.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor])) ?? icon : icon
        return Label {
            Text(text)
        } icon: {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        }
        .labelStyle(.titleAndIcon)
    }
}

struct MoveProjectToSpaceMenu: View {
    let destinations: [WorkspaceWindowModel.Space]
    let move: (UUID) -> Void

    var body: some View {
        if !destinations.isEmpty {
            Menu(String(localized: "Move to Space", table: "Sidebar")) {
                ForEach(destinations) { space in
                    Button {
                        move(space.id)
                    } label: {
                        ContentMenuLabel(title: space.displayName, icon: NSImage.spaceIcon(space), isSelected: false)
                    }
                }
            }
        }
    }
}

extension View {
    /// A surface for controls and notices that actually float over workspace content.
    func workspaceFloatingSurface(cornerRadius: CGFloat = 8, drawsShadow: Bool = true) -> some View {
        background {
            let shape = RoundedRectangle(cornerRadius: cornerRadius)
            shape.fill(.regularMaterial)
                .shadow(color: drawsShadow ? .black.opacity(0.22) : .clear, radius: 5, y: 2)
                .overlay { shape.strokeBorder(Color.primary.opacity(0.08)) }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Tab chrome observes the current content without becoming its owner.
struct PaneTabItem: View {
    weak var tab: PaneTab?
    let isDisplayed: Bool
    var isBrowsing = false
    var isSelected = false
    var isKeyboardFocused = false
    let isPaneFocused: Bool
    let isContextTarget: Bool
    var mountsTooltip = true
    var close: (() -> Void)? = nil
    var closeTitle = ""
    let select: () -> Void
    var body: some View {
        if let tab {
            tabChrome(tab.content)
        }
    }

    @ViewBuilder
    private func tabChrome(_ content: PaneContent) -> some View {
        switch content {
        case .session(let session):
            TabItemChrome(
                systemImage: "terminal", title: session.title,
                isDisplayed: isDisplayed, isSelected: isSelected,
                isKeyboardFocused: isKeyboardFocused, isPaneFocused: isPaneFocused,
                isContextTarget: isContextTarget, close: close, closeTitle: closeTitle,
                accessibilityID: "bailey.tab.terminal", select: select
            )
        case .file(let file):
            TabItemChrome(
                systemImage: "doc.text", fileIconPath: file.path,
                title: file.name,
                isDisplayed: isDisplayed, isSelected: isSelected,
                isKeyboardFocused: isKeyboardFocused, isPaneFocused: isPaneFocused,
                isContextTarget: isContextTarget, isDirty: file.isDirty, isBrowsing: isBrowsing,
                close: close, closeTitle: closeTitle, accessibilityID: "bailey.tab.file",
                accessibilityValue: file.path, select: select
            )
            .tooltip(.path(file.path), edge: .below, showsHover: mountsTooltip)
        case .browser(let browser):
            TabItemChrome(
                systemImage: "globe", browserIcon: browser,
                title: browser.title,
                isDisplayed: isDisplayed, isSelected: isSelected,
                isKeyboardFocused: isKeyboardFocused, isPaneFocused: isPaneFocused,
                isContextTarget: isContextTarget, close: close, closeTitle: closeTitle,
                accessibilityID: "bailey.tab.browser", select: select
            )
            .tooltip(browser.urlString, edge: .below, showsHover: mountsTooltip)
        case .diff(let diff):
            TabItemChrome(
                systemImage: "plus.forwardslash.minus", fileIconPath: diff.path,
                title: diff.title,
                isDisplayed: isDisplayed, isSelected: isSelected,
                isKeyboardFocused: isKeyboardFocused, isPaneFocused: isPaneFocused,
                isContextTarget: isContextTarget, isDirty: diff.isDirty, isBrowsing: isBrowsing,
                close: close, closeTitle: closeTitle, accessibilityID: "bailey.tab.diff", select: select
            )
            .tooltip(.path(diff.path), edge: .below, showsHover: mountsTooltip)
        case .settings, .plugins:
            if let kind = content.builtinKind {
                TabItemChrome(
                    systemImage: kind.symbol, title: kind.title,
                    isDisplayed: isDisplayed, isSelected: isSelected,
                    isKeyboardFocused: isKeyboardFocused, isPaneFocused: isPaneFocused,
                    isContextTarget: isContextTarget, close: close, closeTitle: closeTitle,
                    accessibilityID: "bailey.dock.\(kind.rawValue)", select: select
                )
            }
        }
    }
}

struct TabItemChrome: View {
    private static let iconWidth: CGFloat = 14
    static func minimumWidth(for metrics: DockMetrics) -> CGFloat {
        iconWidth * metrics.scale + 2 * metrics.itemSpacing
    }
    @Environment(\.dockMetrics) private var metrics
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    let systemImage: String
    weak var browserIcon: BrowserTab? = nil
    var fileIconPath: String? = nil
    let title: String
    let isDisplayed: Bool
    var isSelected = false
    var isKeyboardFocused = false
    let isPaneFocused: Bool
    let isContextTarget: Bool
    var isDirty = false
    var isBrowsing = false
    var close: (() -> Void)? = nil
    var closeTitle = ""
    var accessibilityID = "bailey.tab"
    var accessibilityValue = ""
    let select: () -> Void

    @State private var isHovering = false

    var body: some View {
        let _ = themeChanges.revision
        let showsClose = AppSettings.shared.showTabCloseOnHover && isHovering && close != nil && !isContextTarget
        Button(action: select) {
            HStack(spacing: 5 * metrics.scale) {
                Group {
                    if let browserIcon {
                        BrowserFaviconView(browser: browserIcon, size: 11 * metrics.scale)
                            .font(.system(size: 9 * metrics.scale, weight: .medium))
                            .foregroundStyle(
                                isDisplayed && isPaneFocused
                                    ? AnyShapeStyle(Color(nsColor: Theme.accent))
                                    : (isDisplayed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                            )
                            .opacity(isDisplayed ? 1 : 0.78)
                    } else if let fileIconPath {
                        MaterialFileIconView(
                            path: fileIconPath,
                            size: 12 * metrics.scale,
                            opacity: isDisplayed && isPaneFocused ? 1 : 0.82
                        )
                    } else {
                        Image(systemName: systemImage)
                            .font(.system(size: 9 * metrics.scale, weight: .medium))
                            .foregroundStyle(
                                isDisplayed && isPaneFocused
                                    ? AnyShapeStyle(Color(nsColor: Theme.accent))
                                    : (isDisplayed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                            )
                    }
                }
                .frame(width: Self.iconWidth * metrics.scale, height: Self.iconWidth * metrics.scale)
                .opacity(showsClose ? 0 : 1)
                Text(verbatim: title)
                    .font(.system(size: 11.5 * metrics.scale))
                    .italic(isBrowsing)
                    .foregroundStyle((isDisplayed || isSelected) && isPaneFocused ? .primary : .secondary)
                    .lineLimit(1)
                if isDirty {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 5 * metrics.scale, height: 5 * metrics.scale)
                }
            }
            .padding(.horizontal, metrics.itemSpacing)
            .frame(height: metrics.itemHeight)
            .contentShape(RoundedRectangle(cornerRadius: 6 * metrics.scale))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(accessibilityID)
        .accessibilityValue(Text(verbatim: accessibilityValue))
        .accessibilityAddTraits(isDisplayed || isSelected ? .isSelected : [])
        // Cap tab width so a long title truncates instead of stretching the
        // tab; short titles still shrink to fit (maxWidth is an upper bound).
        .frame(maxWidth: 220 * metrics.scale)
        .background {
            RoundedRectangle(cornerRadius: 6 * metrics.scale).fill(background)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 6 * metrics.scale)
                .strokeBorder(isContextTarget || isKeyboardFocused
                    ? Color(nsColor: Theme.terminal(dark: colorScheme == .dark).accentNSColor).opacity(0.65)
                    : .clear, lineWidth: 1)
                .allowsHitTesting(false)
        }
        // The close control is a sibling overlay, not a nested button or
        // a gesture on the selection button. Both use the original icon slot.
        .overlay(alignment: .leading) {
            if showsClose, let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9 * metrics.scale, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: Self.iconWidth * metrics.scale + 2 * metrics.itemSpacing,
                               height: metrics.itemHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: closeTitle))
                .accessibilityIdentifier("bailey.tab.close")
            }
        }
        .onHover { isHovering = $0 }
    }

    private var background: Color {
        let theme = Theme.terminal(dark: colorScheme == .dark)
        let accent = Color(nsColor: theme.accentNSColor)
        let foreground = Color(nsColor: theme.foregroundNSColor)
        if isContextTarget { return .clear }
        if isDisplayed {
            return isPaneFocused ? accent.opacity(colorScheme == .dark ? 0.36 : 0.42)
                : foreground.opacity(0.14)
        }
        if isSelected {
            return isPaneFocused ? accent.opacity(0.18) : foreground.opacity(0.08)
        }
        return isHovering ? foreground.opacity(0.05) : .clear
    }
}

struct ChromeIconButton: View {
    let systemImage: String
    let tooltip: String
    var fontSize: CGFloat = 12
    var fontWeight: Font.Weight = .medium
    @Environment(\.dockMetrics) private var metrics
    var tooltipEdge: TooltipEdge = .below
    var tooltipAlignment: HorizontalAlignment = .trailing
    var shortcut: ShortcutBinding? = nil
    let action: () -> Void

    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: fontSize * metrics.scale, weight: fontWeight))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: metrics.itemHeight, height: metrics.itemHeight)
                .background {
                    RoundedRectangle(cornerRadius: 6 * metrics.scale)
                        .fill(isHovering ? Color.primary.opacity(0.08) : .clear)
                }
                .contentShape(RoundedRectangle(cornerRadius: 6 * metrics.scale))
        }
        .buttonStyle(.plain)
        .pointerStyle(isEnabled ? .link : .default)
        .onHover { isHovering = $0 }
        .tooltip(tooltip, edge: tooltipEdge, alignment: tooltipAlignment, shortcut: shortcut)
    }
}

/// File and Diff notices share typography; recovery locations must never be truncated.
struct WorkspaceErrorBanner: View {
    let message: String
    var compare: (() -> Void)? = nil
    var isReadOnly = false
    /// A review sheet uses its own standard typography rather than workspace zoom.
    var scale: CGFloat? = nil

    var body: some View {
        let scale = scale ?? AppSettings.shared.interfaceChromeScale
        HStack(alignment: .firstTextBaseline, spacing: 6 * scale) {
            Image(systemName: isReadOnly ? "lock.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 10 * scale))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4 * scale) {
                if isReadOnly {
                    Text(message)
                        .font(.system(size: 11 * scale))
                        .lineLimit(1)
                } else {
                    Text(message)
                        .font(.system(size: 11 * scale))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let compare {
                    Button(String(localized: "Compare with Disk…", table: "Workspace"), action: compare)
                        .font(.system(size: 11 * scale))
                        .controlSize(.small)
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("bailey.saveConflict.compare")
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color(red: 0.82, green: 0.60, blue: 0.13))
        .padding(.horizontal, 12 * scale)
        .padding(.vertical, 5 * scale)
        .background(Color.primary.opacity(0.04))
        .tooltip(isReadOnly ? message : "")
    }
}

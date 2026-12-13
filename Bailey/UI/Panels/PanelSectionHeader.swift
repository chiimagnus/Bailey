import SwiftUI

struct PanelSectionHeader: View {
    struct MenuAction: Identifiable {
        var id: String { title }
        let title: String
        var disabled = false
        let perform: () -> Void
    }
    let title: String
    let count: Int
    @Binding var isCollapsed: Bool
    let actions: [PanelInlineActions.Action]
    var actionsDisabled = false
    var isViewportHeader = false
    /// When set, a small "?" after the title opens this in a popover.
    var helpText: String?
    var menuActions: [MenuAction] = []
    var lineCounts: GitStatusModel.LineCounts? = nil
    var lineCountsIdentifier = ""

    @FocusState private var isTitleFocused: Bool
    @State private var isHovering = false
    @State private var isShowingHelp = false
    @Environment(\.panelFontScale) private var fontScale

    private static let bottomPadding: CGFloat = 3
    private static func rowHeight(_ scale: CGFloat) -> CGFloat { 16 * max(1, scale) }
    static func viewportHeight(_ scale: CGFloat) -> CGFloat { rowHeight(scale) + 2 * bottomPadding }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                isCollapsed.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .panelFont(size: 7, weight: .semibold)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    Text(title)
                        .panelFont(size: 9.5, weight: .medium)
                        .lineLimit(1)
                }
                .foregroundStyle(Color.secondary.opacity(0.7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .focused($isTitleFocused)
            .accessibilityLabel(title)
            .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")

            if let helpText {
                Button {
                    isShowingHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                        .panelFont(size: 9)
                        .foregroundStyle(.secondary)
                        .frame(width: 14 * max(1, fontScale), height: 14 * max(1, fontScale))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .accessibilityLabel(String(localized: "About \(title)", table: "Sidebar"))
                .popover(isPresented: $isShowingHelp, arrowEdge: .bottom) {
                    Text(helpText)
                        .systemPresentationTypography()
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 230, alignment: .leading)
                        .padding(12)
                }
            }

            if count > 0 {
                Text(String(localized: "\(count)", table: "Sidebar"))
                    .panelFont(size: 9, weight: .medium)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                    .fixedSize()
                    .accessibilityIdentifier(lineCountsIdentifier.isEmpty ? "" : lineCountsIdentifier + ".files")
            }

            Spacer(minLength: 0)
            PanelInlineActions(
                actions: actions, revealed: isHovering || isTitleFocused,
                disabled: actionsDisabled, placement: .header
            )

            if let lineCounts {
                GitLineCountLabels(insertions: lineCounts.insertions, deletions: lineCounts.deletions,
                                   spacing: 4 * fontScale, identifier: lineCountsIdentifier)
                    .panelFont(size: 9)
                    .fixedSize()
                    .layoutPriority(1)
            }
        }
        // Fixed height so the taller hover buttons don't grow the header.
        .frame(height: Self.rowHeight(fontScale))
        .padding(.horizontal, 8)
        .padding(.top, isViewportHeader ? Self.bottomPadding : 8)
        .padding(.bottom, Self.bottomPadding)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            ForEach(actions) { action in
                Button(action.help, action: action.perform)
                    .keyboardShortcut(action.shortcut?.nativeShortcut)
                    .disabled(actionsDisabled)
            }
            if !actions.isEmpty, !menuActions.isEmpty { Divider() }
            ForEach(menuActions) { action in
                Button(action.title, action: action.perform)
                    .disabled(actionsDisabled || action.disabled)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "\(title), \(count) items", table: "Sidebar"))
        .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
        .accessibilityActions {
            PanelInlineActions.accessibilityButtons(actions, disabled: actionsDisabled)
        }
    }
}

struct PanelInlineActions: View {
    struct Action: Identifiable {
        var id: String { systemImage }
        let systemImage: String
        let help: String
        var shortcut: ShortcutBinding? = nil
        let isLoading: Bool
        let perform: () -> Void
    }

    enum Placement { case header, treeRow }

    let actions: [Action]
    let revealed: Bool
    let disabled: Bool
    let placement: Placement

    @FocusState private var focusedAction: String?
    @Environment(\.panelFontScale) private var fontScale
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        // Focus may move from the row or header into one of its own controls.
        let visible = revealed || focusedAction != nil
        let shown = visible && (placement == .header || !disabled) ? actions : actions.filter(\.isLoading)
        if !shown.isEmpty {
            HStack(spacing: placement == .header ? 4 : 0) {
                ForEach(shown) { action in
                    Button(action: action.perform) {
                        Group {
                            if action.isLoading {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.7)
                            } else {
                                Image(systemName: action.systemImage)
                                    .panelFont(size: 9, weight: placement == .header ? .medium : .semibold)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 16 * max(1, fontScale),
                               height: placement == .header ? 16 * max(1, fontScale) : TreeRowStyle.rowHeight(fontScale))
                        .padding(.horizontal, placement == .header ? 0 : 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled || action.isLoading)
                    .pointerStyle(isEnabled && !disabled && !action.isLoading ? .link : .default)
                    .focused($focusedAction, equals: action.id)
                    .opacity(disabled && !action.isLoading ? 0.3 : 1)
                    .tooltip(action.help, shortcut: disabled || action.isLoading ? nil : action.shortcut)
                    .accessibilityLabel(action.isLoading
                        ? String(localized: "\(action.help), in progress", table: "Sidebar") : action.help)
                }
            }
        }
    }

    @ViewBuilder
    static func accessibilityButtons(_ actions: [Action], disabled: Bool) -> some View {
        if !disabled {
            ForEach(actions) { action in
                if !action.isLoading {
                    Button(action.help, action: action.perform)
                }
            }
        }
    }
}

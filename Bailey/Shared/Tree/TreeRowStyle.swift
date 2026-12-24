import AppKit
import GhosttyTheme
import SwiftUI

enum TreeEditAction {
    case cut, copy, paste, moveTo, delete, selectAll, deselectAll
}

enum TreeDisclosure {
    static func targets<ID: Hashable>(at target: ID, in selection: Set<ID>) -> Set<ID> {
        selection.contains(target) ? selection : [target]
    }

    static func keyboardBatch<ID: Hashable>(
        _ keyCode: UInt16, cursor: ID?, selection: Set<ID>
    ) -> (expanded: Bool, targets: Set<ID>)? {
        guard keyCode == 123 || keyCode == 124, let cursor,
              selection.count > 1, selection.contains(cursor) else { return nil }
        return (keyCode == 124, selection)
    }
}

struct TreeDisclosureMenu: View {
    let states: [Bool]
    var singleTitles: (expand: String, collapse: String)? = nil
    let perform: (Bool) -> Void

    var body: some View {
        if states.contains(false) {
            Button(states.count > 1 ? String(localized: "Expand Selected", table: "Sidebar")
                   : singleTitles?.expand ?? String(localized: "Expand", table: "Sidebar")) { perform(true) }
        }
        if states.contains(true) {
            Button(states.count > 1 ? String(localized: "Collapse Selected", table: "Sidebar")
                   : singleTitles?.collapse ?? String(localized: "Collapse", table: "Sidebar")) { perform(false) }
        }
    }
}

/// Only pointer input in this tree's window may modify a click selection.
/// AX presses and unrelated keyboard events must not inherit stale modifiers.
@MainActor
enum TreePointerSelection {
    static func modifiers(event: NSEvent?, window: NSWindow?) -> NSEvent.ModifierFlags {
        guard let event, let window, event.windowNumber == window.windowNumber,
              event.type == .leftMouseDown || event.type == .leftMouseUp else { return [] }
        return event.modifierFlags.intersection([.command, .shift])
    }
}

/// Per-tree native keyboard focus. Does not intercept mouse input or own row selection.
@MainActor
final class TreeKeyboardOwner {
    weak var view: TreeKeyboardView?

    func focus() {
        guard let view, let window = view.window else { return }
        window.makeFirstResponder(view)
    }

    func ownsKeyboard(in window: NSWindow) -> Bool {
        guard let view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
        return window.firstResponder === view
    }
}

final class TreeKeyboardView: NSView, NSMenuItemValidation {
    var onKeyDown: (NSEvent) -> Bool = { _ in false }
    var onEditCommand: ((TreeEditAction) -> Void)?
    var canEditCommand: ((TreeEditAction) -> Bool)?
    var onFocusChanged: (Bool) -> Void = { _ in }
    var onAttachedToWindow: () -> Void = {}

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onAttachedToWindow() }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChanged(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged(false) }
        return resigned
    }

    @IBAction func cut(_ sender: Any?) { performEdit(.cut) }
    @IBAction func copy(_ sender: Any?) { performEdit(.copy) }
    @IBAction func paste(_ sender: Any?) { performEdit(.paste) }
    @IBAction func moveTo(_ sender: Any?) { performEdit(.moveTo) }
    @IBAction func delete(_ sender: Any?) { performEdit(.delete) }
    @IBAction override func selectAll(_ sender: Any?) { performEdit(.selectAll) }
    @IBAction func deselectAll(_ sender: Any?) { performEdit(.deselectAll) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let action: TreeEditAction?
        switch menuItem.action {
        case #selector(cut(_:)): action = .cut
        case #selector(copy(_:)): action = .copy
        case #selector(paste(_:)): action = .paste
        case #selector(moveTo(_:)): action = .moveTo
        case #selector(delete(_:)): action = .delete
        case #selector(selectAll(_:)): action = .selectAll
        case #selector(deselectAll(_:)): action = .deselectAll
        default: return true
        }
        guard let action else { return false }
        return window?.firstResponder === self && canEditCommand?(action) == true
    }

    private func performEdit(_ action: TreeEditAction) {
        guard window?.firstResponder === self, canEditCommand?(action) == true else { return }
        onEditCommand?(action)
    }

    override func keyDown(with event: NSEvent) {
        if !onKeyDown(event) { super.keyDown(with: event) }
    }
}

struct TreeKeyboardHost: NSViewRepresentable {
    let owner: TreeKeyboardOwner
    let onKeyDown: (NSEvent) -> Bool
    let onFocusChanged: (Bool) -> Void
    let onAttachedToWindow: () -> Void
    var onEditCommand: ((TreeEditAction) -> Void)? = nil
    var canEditCommand: ((TreeEditAction) -> Bool)? = nil

    func makeNSView(context: Context) -> TreeKeyboardView {
        let view = TreeKeyboardView()
        owner.view = view
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: TreeKeyboardView, context: Context) {
        // 旧宿主可能晚于新宿主收到更新；只有 makeNSView 可以登记键盘所有权。
        view.onKeyDown = onKeyDown
        view.onEditCommand = onEditCommand
        view.canEditCommand = canEditCommand
        view.onFocusChanged = onFocusChanged
        view.onAttachedToWindow = onAttachedToWindow
    }

    static func dismantleNSView(_ view: TreeKeyboardView, coordinator: ()) {
        view.onKeyDown = { _ in false }
        view.onEditCommand = nil
        view.canEditCommand = nil
        view.onFocusChanged = { _ in }
        view.onAttachedToWindow = {}
    }
}

/// Receive a secondary click without taking primary clicks or drags from a SwiftUI row.
struct ContextMenuClickTarget: NSViewRepresentable {
    let onContextClick: () -> Void
    var onMenuClosed: (() -> Void)?
    var isExpectedMenu: ((NSMenu) -> Bool)?
    var onMiddleClick: (() -> Void)?
    private var makeOwnedMenu: (() -> NSMenu)?

    init(onContextClick: @escaping () -> Void, onMenuClosed: (() -> Void)? = nil,
         isExpectedMenu: ((NSMenu) -> Bool)? = nil,
         onMiddleClick: (() -> Void)? = nil) {
        self.onContextClick = onContextClick
        self.onMenuClosed = onMenuClosed
        self.isExpectedMenu = isExpectedMenu
        self.onMiddleClick = onMiddleClick
    }

    init<MenuContent: View>(
        onContextClick: @escaping () -> Void, onMenuClosed: @escaping () -> Void,
        onMiddleClick: (() -> Void)? = nil, accessibilityID: String? = nil,
        @ViewBuilder menuContent: @escaping () -> MenuContent
    ) {
        self.init(onContextClick: onContextClick, onMenuClosed: onMenuClosed, onMiddleClick: onMiddleClick)
        makeOwnedMenu = {
            let menu = NSHostingMenu(rootView: menuContent())
            if let accessibilityID { menu.setAccessibilityIdentifier(accessibilityID) }
            return menu
        }
    }

    func makeNSView(context: Context) -> ContextMenuClickView {
        ContextMenuClickView()
    }

    func updateNSView(_ view: ContextMenuClickView, context: Context) {
        view.onContextClick = onContextClick
        view.onMenuClosed = onMenuClosed
        view.isExpectedMenu = isExpectedMenu
        view.onMiddleClick = onMiddleClick
        view.makeOwnedMenu = makeOwnedMenu
    }

    static func dismantleNSView(_ view: ContextMenuClickView, coordinator: ()) {
        view.stopObservingMenu()
        view.onContextClick = nil
        view.onMenuClosed = nil
        view.isExpectedMenu = nil
        view.onMiddleClick = nil
        view.makeOwnedMenu = nil
    }
}

final class ContextMenuClickView: NSView {
    var onContextClick: (() -> Void)?
    var onMenuClosed: (() -> Void)?
    var isExpectedMenu: ((NSMenu) -> Bool)?
    var onMiddleClick: (() -> Void)?
    var makeOwnedMenu: (() -> NSMenu)?
    private weak var contextMouseEvent: NSEvent?
    private var tracking: (menu: NSMenu, close: (() -> Void)?)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent else { return nil }
        if event.type == .otherMouseDown {
            return onMiddleClick != nil && event.buttonNumber == 2 ? super.hitTest(point) : nil
        }
        guard event.type == .rightMouseDown
                  || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        else { return nil }
        let hit = super.hitTest(point)
        if hit != nil, makeOwnedMenu == nil { prepareContextClick(event) }
        return hit
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { onMiddleClick?() }
    }

    private func prepareContextClick(_ event: NSEvent) {
        guard contextMouseEvent !== event else { return }
        contextMouseEvent = event
        stopObservingMenu()
        if onMenuClosed != nil, makeOwnedMenu == nil {
            NotificationCenter.default.addObserver(
                self, selector: #selector(menuDidBeginTracking(_:)),
                name: NSMenu.didBeginTrackingNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(menuDidEndTracking(_:)),
                name: NSMenu.didEndTrackingNotification, object: nil
            )
        }
        onContextClick?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let makeOwnedMenu else {
            prepareContextClick(event)
            return super.menu(for: event)
        }
        if contextMouseEvent === event, let tracking { return tracking.menu }
        let close = onMenuClosed
        prepareContextClick(event)
        // Resolve SwiftUI menu contents after setting the exact clicked target.
        // AppKit presents this instance; no menu-item shortcuts identify it.
        let menu = makeOwnedMenu()
        menu.update()
        guard !menu.items.isEmpty else { close?(); return nil }
        tracking = (menu, close)
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuDidEndTracking(_:)),
            name: NSMenu.didEndTrackingNotification, object: menu
        )
        return menu
    }

    @objc private func menuDidBeginTracking(_ notification: Notification) {
        guard tracking == nil, let menu = notification.object as? NSMenu,
              isExpectedMenu?(menu) ?? true else { return }
        if let window, let key = NSApp.keyWindow, window !== key { return }
        tracking = (menu, onMenuClosed)
    }

    @objc private func menuDidEndTracking(_ notification: Notification) {
        guard let tracking, tracking.menu === notification.object as? NSMenu else { return }
        stopObservingMenu()
        tracking.close?()
    }

    func stopObservingMenu() {
        NotificationCenter.default.removeObserver(
            self, name: NSMenu.didBeginTrackingNotification, object: nil
        )
        NotificationCenter.default.removeObserver(
            self, name: NSMenu.didEndTrackingNotification, object: nil
        )
        tracking = nil
    }
}

/// One visual rule for selection, displayed content, keyboard cursor and menu target.
struct RowHighlightStyle: ViewModifier {
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    var isSelected = false
    var listActive = false
    var displayed = false
    var focusRing = false
    var contextRing = false
    var hovering = false
    var isDropTarget = false
    var cornerRadius: CGFloat = 4

    func body(content: Content) -> some View {
        let _ = themeChanges.revision
        let theme = Theme.terminal(dark: colorScheme == .dark)
        let accent = Color(nsColor: theme.accentNSColor)
        let foreground = Color(nsColor: theme.foregroundNSColor)
        let fill: Color = if isDropTarget {
            accent.opacity(colorScheme == .dark ? 0.28 : 0.23)
        } else if contextRing {
            .clear
        } else if isSelected {
            listActive
                ? accent.opacity(colorScheme == .dark ? 0.36 : 0.42)
                : foreground.opacity(0.14)
        } else if displayed {
            foreground.opacity(0.09)
        } else if hovering && !focusRing {
            foreground.opacity(0.05)
        } else {
            .clear
        }
        return content
            .background(RoundedRectangle(cornerRadius: cornerRadius).fill(fill))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(isDropTarget ? accent :
                                  (focusRing || contextRing ? accent.opacity(0.65) : .clear),
                                  lineWidth: isDropTarget ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
    }
}

/// One file-tree layout for Files, working-tree changes and commit history.
enum TreeRowStyle {
    static let indent: CGFloat = 18
    static let outerInset: CGFloat = 6
    static let contentInset: CGFloat = 6
    static let leadingInset: CGFloat = outerInset + contentInset
    static let iconSize: CGFloat = 14
    static let iconSpacing: CGFloat = 6
    static let fontSize: CGFloat = 11.5
    static let fileAccessibilityID = "bailey.tree.file"
    static let folderAccessibilityID = "bailey.tree.folder"

    static func compactComponentAccessibilityID(_ index: Int) -> String {
        "\(folderAccessibilityID).component.\(index)"
    }

    static func rowHeight(_ scale: CGFloat) -> CGFloat {
        max(22, ceil(22 * scale))
    }

    enum FolderKind: CaseIterable {
        case local, remote

        func symbol(expanded: Bool) -> String {
            switch self {
            case .local: expanded ? "folder" : "folder.fill"
            case .remote: "globe"
            }
        }
    }

}

struct TreeRowLayout: ViewModifier {
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let height: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
            .frame(height: height)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// The one row surface shared by Files, working-tree Git and committed Git.
/// Callers apply the supplied layout to interactive rows so hover and hit areas agree.
struct TreeRowSurface<Content: View>: View {
    let depth: Int
    let scale: CGFloat
    var displayed = false
    var isSelected = false
    var listActive = false
    var focusRing = false
    var contextRing = false
    var isDropTarget = false
    var hoverEnabled = true
    var leadingInset = TreeRowStyle.contentInset
    var trailingInset = TreeRowStyle.contentInset
    var outerInset = TreeRowStyle.outerInset
    var showsGuides = true
    var height: CGFloat? = nil
    private let content: (Bool, TreeRowLayout) -> Content

    @State private var isHovering = false

    init(
        depth: Int,
        scale: CGFloat,
        displayed: Bool = false,
        isSelected: Bool = false,
        listActive: Bool = false,
        focusRing: Bool = false,
        contextRing: Bool = false,
        isDropTarget: Bool = false,
        hoverEnabled: Bool = true,
        leadingInset: CGFloat = TreeRowStyle.contentInset,
        trailingInset: CGFloat = TreeRowStyle.contentInset,
        outerInset: CGFloat = TreeRowStyle.outerInset,
        showsGuides: Bool = true,
        height: CGFloat? = nil,
        @ViewBuilder content: @escaping (Bool, TreeRowLayout) -> Content
    ) {
        self.depth = depth
        self.scale = scale
        self.displayed = displayed
        self.isSelected = isSelected
        self.listActive = listActive
        self.focusRing = focusRing
        self.contextRing = contextRing
        self.isDropTarget = isDropTarget
        self.hoverEnabled = hoverEnabled
        self.leadingInset = leadingInset
        self.trailingInset = trailingInset
        self.outerInset = outerInset
        self.showsGuides = showsGuides
        self.height = height
        self.content = content
    }

    var body: some View {
        content(isHovering, TreeRowLayout(
            leadingInset: leadingInset + CGFloat(depth) * TreeRowStyle.indent * scale,
            trailingInset: trailingInset,
            height: height ?? TreeRowStyle.rowHeight(scale)
        ))
            .contentShape(RoundedRectangle(cornerRadius: 4))
            .modifier(RowHighlightStyle(
                isSelected: isSelected, listActive: listActive, displayed: displayed,
                focusRing: focusRing, contextRing: contextRing,
                hovering: hoverEnabled && isHovering, isDropTarget: isDropTarget
            ))
            .onHover { if hoverEnabled { isHovering = $0 } }
            .padding(.horizontal, outerInset)
            .background {
                if showsGuides {
                    TreeGuideBackground(depth: depth, leadingInset: outerInset + leadingInset, scale: scale)
                }
            }
    }
}

/// Shared icon and symlink treatment for Files, both Git trees and inline editing.
struct TreeRowIcon: View {
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    let row: TreeDisplayModel.Row
    var path: String? = nil
    let scale: CGFloat
    var folderKind: TreeRowStyle.FolderKind = .local

    @ViewBuilder
    var body: some View {
        let linked = row.isSymlink || row.compactPrefix.contains(where: \.isSymlink)
        if row.isDirectory {
            let _ = themeChanges.revision
            let color = Color(nsColor: Theme.terminal(dark: colorScheme == .dark).accentNSColor).opacity(0.8)
            let folder = Image(systemName: folderKind.symbol(expanded: row.isExpanded))
                .font(.system(size: 11 * scale))
                .foregroundStyle(color)
                .frame(width: TreeRowStyle.iconSize * scale, height: TreeRowStyle.iconSize * scale)
            icon(folder, aliasColor: linked ? color : nil)
        } else {
            let variant = MaterialFileIcon.variant(forPath: path ?? row.path, light: colorScheme == .light)
            icon(MaterialFileIconView.glyph(variant: variant, size: TreeRowStyle.iconSize * scale),
                 aliasColor: linked ? MaterialFileIcon.color(variant: variant) : nil)
                .opacity(row.status == .deleted ? 0.6 : 1)
        }
    }

    @ViewBuilder
    private func icon(_ base: some View, aliasColor: Color?) -> some View {
        if let aliasColor {
            let side = 5.5 * scale
            let offset = CGSize(width: 0.95 * scale, height: -1.25 * scale)
            base
                .mask {
                    let size = TreeRowStyle.iconSize * scale
                    let gapSize = 4.9 * scale
                    let gap = CGRect(x: side / 2 + offset.width - gapSize / 2,
                                     y: size - side / 2 + offset.height - gapSize / 2,
                                     width: gapSize, height: gapSize)
                    // 仅裁剪图标，间隙直接显示行背景。
                    Path { path in
                        path.addRect(CGRect(x: 0, y: 0, width: size, height: size))
                        path.addRoundedRect(in: gap, cornerSize: CGSize(width: 0.8 * scale, height: 0.8 * scale))
                    }
                    .fill(.white, style: FillStyle(eoFill: true))
                }
                .overlay(alignment: .bottomLeading) {
                    Image(systemName: "arrowshape.turn.up.right.fill")
                        .font(.system(size: 3.85 * scale, weight: .semibold))
                        .rotationEffect(.degrees(-40))
                        .foregroundStyle(aliasColor)
                        .frame(width: side, height: side)
                        .offset(offset)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            base.accessibilityHidden(true)
        }
    }
}

/// Draw across the entire SwiftUI row, including scaled typography and inline editing.
/// A zero-spacing LazyVStack makes the full-height rectangles touch exactly.
struct TreeGuideBackground: View {
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    let depth: Int
    var leadingInset = TreeRowStyle.leadingInset
    let scale: CGFloat

    var body: some View {
        let _ = themeChanges.revision
        let guideColor = Color(nsColor: Theme.terminal(dark: colorScheme == .dark).foregroundNSColor)
        Canvas { context, size in
            guard depth > 0 else { return }
            for level in 0..<depth {
                let x = leadingInset + TreeRowStyle.iconSize * scale / 2
                    + CGFloat(level) * TreeRowStyle.indent * scale
                let line = Path(CGRect(x: x - 0.5, y: 0, width: 1, height: size.height))
                context.fill(line, with: .color(guideColor.opacity(0.18)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension TreeDisplayModel.Status {
    func color(theme: GhosttyThemeDefinition) -> Color {
        let foreground = Color(nsColor: theme.foregroundNSColor)
        return switch self {
        case .modified: Color(nsColor: theme.paletteNSColor(3) ?? theme.accentNSColor)
        case .added, .untracked: Color(nsColor: theme.paletteNSColor(2) ?? theme.accentNSColor)
        case .deleted: Color(nsColor: theme.paletteNSColor(1) ?? theme.accentNSColor)
        case .renamed, .copied: Color(nsColor: theme.paletteNSColor(4) ?? theme.accentNSColor)
        case .conflict: Color(nsColor: theme.paletteNSColor(5) ?? theme.accentNSColor)
        case .ignored: foreground.opacity(0.35)
        case .changed: foreground.opacity(0.65)
        }
    }
}

struct TreeCompactSegment<MenuContent: View>: View {
    let component: TreeDisplayModel.Row.CompactComponent
    let index: Int
    var highlighted = false
    var isContextTarget = false
    var isDropTarget = false
    var nativeClickOwner = false
    let onClick: () -> Void
    let onContextClick: () -> Void
    let onMenuClosed: () -> Void
    @ViewBuilder var menuContent: () -> MenuContent
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let accent = Color(nsColor: Theme.terminal(dark: colorScheme == .dark).accentNSColor)
        Text(component.name).underline(highlighted)
        .padding(.horizontal, 2)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 3)
            .fill(isDropTarget ? accent.opacity(0.3)
                  : hovering && !isContextTarget ? Color.primary.opacity(0.05) : .clear))
        .overlay {
            RoundedRectangle(cornerRadius: 3)
                .strokeBorder(isDropTarget ? accent : .clear, lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .onHover { hovering = $0 }
        .highPriorityGesture(TapGesture().onEnded { onClick() },
                             including: nativeClickOwner ? .none : .all)
        .overlay {
            ContextMenuClickTarget(onContextClick: onContextClick,
                                   onMenuClosed: onMenuClosed,
                                   accessibilityID: TreeRowStyle.compactComponentAccessibilityID(index),
                                   menuContent: menuContent)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(component.accessibilityLabel)
        .accessibilityValue(component.path)
        .accessibilityIdentifier(TreeRowStyle.compactComponentAccessibilityID(index))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default) { onClick() }
    }
}

struct TreeRowLabel: View {
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    let row: TreeDisplayModel.Row
    let iconPath: String
    let scale: CGFloat
    var folderKind: TreeRowStyle.FolderKind = .local
    var directory: String? = nil
    var compactSegment: ((TreeDisplayModel.Row.CompactComponent, Int) -> AnyView)? = nil

    var body: some View {
        let _ = themeChanges.revision
        let theme = Theme.terminal(dark: colorScheme == .dark)
        let text = Color(nsColor: theme.foregroundNSColor)
        HStack(spacing: TreeRowStyle.iconSpacing * scale) {
            TreeRowIcon(row: row, path: iconPath, scale: scale, folderKind: folderKind)
            ViewThatFits(in: .horizontal) {
                labels(theme: theme, text: text)
                    .fixedSize(horizontal: true, vertical: false)
                ScrollView(.horizontal) {
                    labels(theme: theme, text: text)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
    }

    private func labels(theme: GhosttyThemeDefinition, text: Color) -> some View {
        HStack(spacing: 6) {
            Group {
                if let compactSegment, !row.compactPrefix.isEmpty {
                    HStack(spacing: 0) {
                        ForEach(Array(row.compactComponents.enumerated()), id: \.element.path) { entry in
                            if entry.offset > 0 { Text(" / ") }
                            compactSegment(entry.element, entry.offset)
                        }
                    }
                } else {
                    Text(row.displayName)
                }
            }
            .font(.system(size: TreeRowStyle.fontSize * scale))
            .foregroundStyle(row.status?.color(theme: theme)
                ?? text.opacity(row.name.hasPrefix(".") ? 0.35 : 0.65))
            .strikethrough(!row.isDirectory && row.status == .deleted)
            .fixedSize(horizontal: true, vertical: false)
            if let directory, !directory.isEmpty {
                Text(directory)
                    .font(.system(size: 10 * scale))
                    .foregroundStyle(text.opacity(0.45))
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

struct TreeFolderRow<Accessory: View>: View {
    let row: TreeDisplayModel.Row
    let scale: CGFloat
    var nativeClickOwner = false
    var leadingInset = TreeRowStyle.contentInset
    var focusRing = false
    var contextRing = false
    var isDropTarget = false
    var isSelected = false
    var listActive = false
    var compactSegment: ((TreeDisplayModel.Row.CompactComponent, Int) -> AnyView)? = nil
    let toggle: () -> Void
    @ViewBuilder var accessory: (Bool) -> Accessory

    var body: some View {
        TreeRowSurface(depth: row.depth, scale: scale,
                       isSelected: isSelected, listActive: listActive, focusRing: focusRing,
                       contextRing: contextRing, isDropTarget: isDropTarget,
                       leadingInset: leadingInset) { hovering, layout in
            HStack(spacing: 0) {
                TreeRowLabel(row: row, iconPath: row.path, scale: scale,
                             compactSegment: compactSegment)
                    .modifier(layout)
                    .onTapGesture { if !nativeClickOwner { toggle() } }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(row.accessibilityLabel)
                    .accessibilityHint(Text(verbatim: row.path))
                    .accessibilityIdentifier(TreeRowStyle.folderAccessibilityID)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityAction(.default) { toggle() }
                    .accessibilityValue(row.isExpanded
                        ? String(localized: "Expanded", table: "Sidebar")
                        : String(localized: "Collapsed", table: "Sidebar"))
                accessory(hovering || focusRing)
            }
        }
    }
}

extension TreeFolderRow where Accessory == EmptyView {
    init(row: TreeDisplayModel.Row, scale: CGFloat,
         nativeClickOwner: Bool = false,
         leadingInset: CGFloat = TreeRowStyle.contentInset,
         focusRing: Bool = false, contextRing: Bool = false,
         isDropTarget: Bool = false, isSelected: Bool = false,
         listActive: Bool = false,
         compactSegment: ((TreeDisplayModel.Row.CompactComponent, Int) -> AnyView)? = nil,
         toggle: @escaping () -> Void) {
        self.init(row: row, scale: scale, nativeClickOwner: nativeClickOwner,
                  leadingInset: leadingInset, focusRing: focusRing, contextRing: contextRing,
                  isDropTarget: isDropTarget, isSelected: isSelected,
                  listActive: listActive, compactSegment: compactSegment,
                  toggle: toggle) { _ in EmptyView() }
    }
}

struct TreeFileRow<Accessory: View>: View {
    let row: TreeDisplayModel.Row
    let scale: CGFloat
    var nativeClickOwner = false
    var iconPath: String? = nil
    var directory: String? = nil
    var displayed = false
    var isSelected = false
    var listActive = false
    var focusRing = false
    var contextRing = false
    var isDropTarget = false
    var leadingInset = TreeRowStyle.contentInset
    var accessibilityHint = ""
    var accessibilityID = TreeRowStyle.fileAccessibilityID
    let open: () -> Void
    var activate: (() -> Void)? = nil
    @ViewBuilder var accessory: (Bool) -> Accessory

    var body: some View {
        TreeRowSurface(depth: row.depth, scale: scale, displayed: displayed,
                       isSelected: isSelected, listActive: listActive, focusRing: focusRing,
                       contextRing: contextRing, isDropTarget: isDropTarget,
                       leadingInset: leadingInset) { hovering, layout in
            HStack(spacing: 0) {
                TreeRowLabel(row: row, iconPath: iconPath ?? row.path, scale: scale,
                             directory: directory)
                    .modifier(layout)
                    .onTapGesture { if !nativeClickOwner { open() } }
                    .simultaneousGesture(TapGesture(count: 2).onEnded {
                        if !nativeClickOwner { activate?() }
                    })
                    .accessibilityRepresentation {
                        Button(row.accessibilityLabel + ", " + row.path, action: open)
                            .accessibilityIdentifier(accessibilityID)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityHint(accessibilityHint)
                    }
                accessory(hovering || focusRing)
            }
        }
    }
}

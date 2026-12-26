import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The same partition is used to lay out panes and to locate a drop.
struct DockLayout {
    struct Pane: Identifiable {
        let group: DockGroup
        let frame: CGRect
        let isVisible: Bool
        var id: UUID { group.id }
    }

    struct Divider: Identifiable {
        let split: DockSplit
        let frame: CGRect
        let available: CGFloat
        var id: UUID { split.id }
    }

    private(set) var allPanes: [Pane] = []
    private(set) var dividers: [Divider] = []
    var panes: [Pane] { allPanes.filter(\.isVisible) }

    init(_ node: DockNode, in bounds: CGRect, resizing: (id: UUID, fraction: Double)? = nil,
         hiddenGroupIDs: Set<UUID> = []) {
        append(node, in: bounds, original: bounds, resizing: resizing, hidden: hiddenGroupIDs)
    }

    private static func partition(_ bounds: CGRect, horizontal: Bool, firstLength: CGFloat)
        -> (first: CGRect, divider: CGRect, second: CGRect) {
        let edge: CGRectEdge = horizontal ? .minXEdge : .minYEdge
        let (first, remainder) = bounds.divided(atDistance: firstLength, from: edge)
        let (divider, second) = remainder.divided(atDistance: 1, from: edge)
        return (first, divider, second)
    }

    private mutating func append(_ node: DockNode, in bounds: CGRect, original: CGRect,
                                 resizing: (id: UUID, fraction: Double)?, hidden: Set<UUID>) {
        switch node {
        case .group(let group):
            let isVisible = !hidden.contains(group.id)
            allPanes.append(Pane(group: group, frame: isVisible ? bounds : original, isVisible: isVisible))
        case .split(let split):
            let horizontal = split.axis == .horizontal
            let available = max(0, (horizontal ? bounds.width : bounds.height) - 1)
            let originalAvailable = max(0, (horizontal ? original.width : original.height) - 1)
            let fraction = resizing.flatMap { $0.id == split.id ? $0.fraction : nil } ?? split.fraction
            let originalLength = originalAvailable * fraction
            let full = Self.partition(original, horizontal: horizontal, firstLength: originalLength)
            if !hidden.isEmpty {
                let firstHidden = split.first.groups.allSatisfy { hidden.contains($0.id) }
                let secondHidden = split.second.groups.allSatisfy { hidden.contains($0.id) }
                if firstHidden || secondHidden {
                    append(split.first, in: firstHidden ? full.first : bounds, original: full.first, resizing: resizing, hidden: hidden)
                    append(split.second, in: secondHidden ? full.second : bounds, original: full.second, resizing: resizing, hidden: hidden)
                    return
                }
            }
            // Give reclaimed width to work content, not the opposite tool side.
            // A preserved tool width is still driven by its original split ratio.
            let widthChanged = horizontal && available != originalAvailable
            let preservesFirst = widthChanged && split.first.isToolRegion && !split.second.isToolRegion
            let preservesSecond = widthChanged && split.second.isToolRegion && !split.first.isToolRegion
            let length = preservesFirst ? min(available, originalLength)
                : preservesSecond ? max(0, available - (originalAvailable - originalLength)) : available * fraction
            let visible = bounds == original ? full : Self.partition(bounds, horizontal: horizontal, firstLength: length)
            append(split.first, in: visible.first, original: full.first, resizing: resizing, hidden: hidden)
            dividers.append(Divider(split: split, frame: visible.divider,
                                    available: preservesFirst || preservesSecond ? originalAvailable : available))
            append(split.second, in: visible.second, original: full.second, resizing: resizing, hidden: hidden)
        }
    }
}

struct DockCompositionLayout {
    struct Member: Identifiable {
        let id: DockItem
        let header: CGRect
        let body: CGRect
        let collapsed: Bool
    }

    struct Divider: Identifiable {
        let id: Int
        let frame: CGRect
        let resizable: Bool
    }

    let members: [Member]
    let dividers: [Divider]
    let available: CGFloat
    let fraction: Double
    let fractionRange: ClosedRange<Double>

    init(_ composition: DockComposition, in bounds: CGRect, metrics: DockMetrics,
         preview: Double? = nil, collapsed: Set<DockItem>) {
        let items = composition.members
        let shown = items.filter { !collapsed.contains($0) }
        let titleHeights = items.map { item in
            !collapsed.contains(item) && composition.isTitleHidden(item) ? 0 : metrics.headerHeight
        }
        available = max(0, bounds.height - titleHeights.reduce(0, +) - CGFloat(max(0, items.count - 1)))
        if available <= 0 || shown.count < 2 {
            fractionRange = 0.5...0.5
        } else {
            let minimum = min(1 / Double(shown.count), max(0.1, Double(metrics.itemHeight * 2 / available)))
            fractionRange = minimum...max(minimum, 1 - minimum * Double(shown.count - 1))
        }
        fraction = Self.clamped(preview ?? composition.fraction, to: fractionRange)

        let allowsResize = items.count == 2 && shown.count == 2 && fractionRange.lowerBound < fractionRange.upperBound
        var remainder = bounds
        var entries: [Member] = []
        var boundaries: [Divider] = []
        for (index, item) in items.enumerated() {
            let folded = collapsed.contains(item)
            let header = min(titleHeights[index], remainder.height)
            let share: Double
            if folded { share = 0 }
            else if shown.count == 1 { share = 1 }
            else if item == shown.first { share = fraction }
            else { share = (1 - fraction) / Double(shown.count - 1) }
            let height = min(header + available * CGFloat(share), remainder.height)
            let (section, rest) = remainder.divided(atDistance: height, from: .minYEdge)
            let (heading, body) = section.divided(atDistance: header, from: .minYEdge)
            entries.append(Member(id: item, header: heading, body: body, collapsed: folded))
            if index < items.count - 1 {
                let (divider, next) = rest.divided(atDistance: min(1, rest.height), from: .minYEdge)
                boundaries.append(Divider(id: index, frame: divider, resizable: allowsResize))
                remainder = next
            }
        }
        members = entries
        dividers = boundaries
    }

    func fraction(from start: Double, after verticalOffset: CGFloat) -> Double {
        let original = Self.clamped(start, to: fractionRange)
        guard available > 0 else { return original }
        return Self.clamped(original + Double(verticalOffset / available), to: fractionRange)
    }

    func hitFrame(for divider: Divider) -> CGRect {
        divider.frame.insetBy(dx: 0, dy: -3)
    }

    private static func clamped(_ value: Double, to range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Window-wide docking gesture. Edge splits, ordinary tab moves and the
/// explicit embedding targets all share this single hit-tested destination.
@MainActor
@Observable
final class DockTabDragCoordinator {
    struct Source {
        let item: DockItem
        let items: [DockItem]
        let sourceGroupID: UUID
        let sourceLayout: DockNode
        let hiddenGroupIDs: Set<UUID>
    }

    struct EmbeddingTarget: Equatable {
        let target: DockItem
        let frame: CGRect

        static func inBody(_ body: CGRect, target: DockItem, headerHeight: CGFloat) -> Self? {
            // Keep the single stack target clear of the ordinary edge splits.
            let width = min(3 * headerHeight, 0.56 * body.width)
            let height = min(1.2 * headerHeight, 0.56 * body.height)
            guard width >= headerHeight, height >= headerHeight * 0.7 else { return nil }
            return Self(target: target, frame: CGRect(
                x: body.midX - width / 2, y: body.midY - height / 2, width: width, height: height
            ))
        }
    }

    struct Position {
        let source: Source
        var item: DockItem { source.item }
        var items: [DockItem] { source.items }
        let location: CGPoint
        let destination: UUID?
        let destinationFrame: CGRect?
        let edge: DockEdge?
        let index: Int?
        let embeddingTarget: EmbeddingTarget?
        var embedding: EmbeddingTarget? { embeddingTarget.flatMap { $0.frame.contains(location) ? $0 : nil } }
    }

    private(set) var position: Position?
    @ObservationIgnored private var source: Source?
    @ObservationIgnored private weak var sourceDock: DockWorkspaceModel?
    @ObservationIgnored private var rootFrame = CGRect.zero
    @ObservationIgnored private var headerHeight = DockMetrics.standard.headerHeight
    @ObservationIgnored private var tabs: [UUID: [DockItem: CGRect]] = [:]
    @ObservationIgnored private weak var frameOwner: DockWorkspaceModel?
    @ObservationIgnored private var escapeMonitor: Any?

    isolated deinit {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    func cancel(_ item: DockItem? = nil) {
        if let item, source?.item != item { return }
        guard source != nil || position != nil || escapeMonitor != nil else { return }
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        // Ending a gesture does not invalidate the visible tab geometry.
        if position != nil { position = nil }
        source = nil
        sourceDock = nil
        NSCursor.arrow.set()
    }

    func setRootFrame(_ frame: CGRect) {
        guard rootFrame != frame else { return }
        cancel()
        rootFrame = frame
    }

    func setHeaderHeight(_ height: CGFloat) {
        guard headerHeight != height else { return }
        cancel()
        headerHeight = height
    }

    func useTabFrames(for dock: DockWorkspaceModel?) {
        if frameOwner !== dock { tabs.removeAll(); frameOwner = dock }
    }

    func setTabFrame(_ frame: CGRect?, for item: DockItem, in group: UUID, dock: DockWorkspaceModel) {
        useTabFrames(for: dock)
        guard tabs[group]?[item] != frame else { return }
        if let frame {
            tabs[group, default: [:]][item] = frame
        } else {
            tabs[group]?[item] = nil
            if tabs[group]?.isEmpty == true { tabs[group] = nil }
        }
        if let position, let dock = sourceDock {
            update(position.item, at: position.location, dock: dock)
        }
    }

    func begin(_ item: DockItem, dock: DockWorkspaceModel) {
        cancel()
        let current = dock.root
        let hidden = dock.hiddenGroupIDs(in: current)
        guard let group = current.group(containing: item), !hidden.contains(group.id) else { return }
        sourceDock = dock
        source = Source(item: item, items: dock.commandTargets(for: item), sourceGroupID: group.id,
                        sourceLayout: current.mappingGroups { $0.selected = nil }, hiddenGroupIDs: hidden)
        let window = NSApp.keyWindow
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard event.window === window, window?.isKeyWindow == true,
                  event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            else { return event }
            self?.cancel()
            return nil
        }
    }

    func insertionX(in group: DockGroup) -> CGFloat? {
        guard let position, position.destination == group.id, position.edge == nil, position.embedding == nil,
              let frame = position.destinationFrame,
              position.location.y >= frame.minY, position.location.y < frame.minY + headerHeight,
              let index = position.index, !group.items.isEmpty else { return nil }
        if index < group.items.count, let bounds = tabs[group.id]?[group.items[index]] {
            return bounds.minX
        }
        // The adjacent tab can be outside the lazy strip's mounted range.
        if index > 0, let bounds = tabs[group.id]?[group.items[index - 1]] {
            return bounds.maxX
        }
        return nil
    }

    func update(_ item: DockItem, at location: CGPoint, dock: DockWorkspaceModel) {
        guard let source, sourceDock === dock, source.item == item else { cancel(); return }
        let current = dock.root
        guard source.sourceLayout == current.mappingGroups({ $0.selected = nil }) else { cancel(); return }
        let hidden = dock.hiddenGroupIDs(in: current)
        guard hidden == source.hiddenGroupIDs else { cancel(); return }
        let hit = DockLayout(current, in: rootFrame, hiddenGroupIDs: hidden).panes.first { $0.frame.contains(location) }
        if let previous = position, hit?.id == previous.destination,
           let marker = previous.embeddingTarget, marker.frame.contains(location),
           hit?.group.selected != marker.target { cancel(); return }
        var edge: DockEdge?
        var insertIndex: Int?
        var embeddingTarget: EmbeddingTarget?
        if let hit {
            let target = hit.group
            let frame = hit.frame
            edge = DockDropHitTest.edge(at: location, in: frame, headerHeight: headerHeight)
            if source.items.count == 1, let selected = target.selected, dock.canCompose(item, with: selected) {
                let body = frame.divided(atDistance: headerHeight, from: .minYEdge).remainder
                embeddingTarget = EmbeddingTarget.inBody(body, target: selected, headerHeight: headerHeight)
            }
            if edge == nil {
                if location.y < frame.minY + headerHeight {
                    let mounted = tabs[target.id] ?? [:]
                    insertIndex = target.items.firstIndex { tab in
                        mounted[tab].map { location.x < $0.midX } ?? false
                    } ?? target.items.lastIndex { mounted[$0] != nil }.map { $0 + 1 }
                        ?? target.items.count
                } else {
                    insertIndex = target.items.count
                }
            }
        }
        position = Position(
            source: source, location: location,
            destination: hit?.id, destinationFrame: hit?.frame, edge: edge, index: insertIndex,
            embeddingTarget: embeddingTarget
        )
    }

    /// Only releasing in the shown stack target uses the composition path.
    @discardableResult
    func finish(project: TabWorkspace, at release: CGPoint? = nil) -> Bool {
        defer { cancel() }
        guard sourceDock === project.dock, let source else { return false }
        let preview = position
        if let release { update(source.item, at: release, dock: project.dock) }
        guard let position, let destination = position.destination else { return false }
        let current = project.dock.root
        guard current.mappingGroups({ $0.selected = nil }) == position.source.sourceLayout else { return false }
        let hidden = project.dock.hiddenGroupIDs(in: current)
        guard hidden == position.source.hiddenGroupIDs, !hidden.contains(destination) else { return false }
        if let embedding = position.embedding, preview?.destination == destination,
           preview?.embeddingTarget == embedding {
            guard current.group(id: destination)?.selected == embedding.target else { return false }
            return project.dock.compose(position.item, with: embedding.target)
        }
        project.movePanels(
            position.item, into: destination,
            edge: position.edge, index: position.index, items: position.items,
            sourceGroupID: position.source.sourceGroupID
        )
        return false
    }
}

struct WorkspaceDockView: View {
    @Environment(\.dockMetrics) private var metrics
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    @State private var dragging = DockTabDragCoordinator()

    var body: some View {
        GeometryReader { rootGeometry in
            let project = manager.activeTabWorkspace
            let layout = project.dock.root
            DockTreeView(
                node: layout, project: project, manager: manager,
                git: git, dragging: dragging
            )
            .frame(width: rootGeometry.size.width, height: rootGeometry.size.height)
            .background {
                let _ = themeChanges.revision
                Color(nsColor: Theme.terminal(dark: colorScheme == .dark).backgroundNSColor)
            }
            .onDisappear { manager.attachedWindow?.isMovable = true }
            .overlay(alignment: .topLeading) {
                if let position = dragging.position, position.destination != nil {
                    let origin = rootGeometry.frame(in: .global).origin
                    HStack(spacing: 6 * metrics.scale) {
                        Image(systemName: position.item.symbol)
                        Text(position.item.label(project: project))
                            .lineLimit(1)
                        if position.items.count > 1 { Text(verbatim: "+\(position.items.count - 1)") }
                    }
                    .font(.system(size: 11.5 * metrics.scale, weight: .medium))
                    .padding(.horizontal, 11 * metrics.scale)
                    .frame(height: 27 * metrics.scale)
                    .foregroundStyle(Color.primary)
                    .background(
                        RoundedRectangle(cornerRadius: 6 * metrics.scale)
                            .fill(Color(nsColor: Theme.background))
                            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 6 * metrics.scale)
                        .strokeBorder(Color(nsColor: Theme.accent).opacity(0.5), lineWidth: 1))
                    .offset(
                        x: position.location.x - origin.x + 14,
                        y: position.location.y - origin.y + 14
                    )
                    .allowsHitTesting(false)
                }
            }
        }
        .onChange(of: manager.activeTabWorkspace.id) {
            dragging.cancel()
            dragging.useTabFrames(for: manager.activeTabWorkspace.dock)
        }
        .onChange(of: manager.activeTabWorkspace.dock.hiddenGroupIDs) { dragging.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if (notification.object as? NSWindow) === manager.attachedWindow {
                dragging.cancel()
                manager.cancelDockToolFocusRequest()
            }
        }
        .onChange(of: metrics.headerHeight, initial: true) { _, height in dragging.setHeaderHeight(height) }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
            dragging.setRootFrame($0)
        }
    }
}

extension DockItem {
    var symbol: String {
        switch self {
        case .files: "folder"
        case .git: "arrow.triangle.branch"
        case .workspaceBlank: "rectangle"
        case .tab: "terminal"
        case .filePreview: "doc.richtext"
        case .composition: "rectangle.split.1x2"
        }
    }

    var accessibilityName: String {
        switch self {
        case .files: "files"
        case .git: "git"
        case .workspaceBlank: "blank"
        case .filePreview: "markdown-preview"
        case .tab: "tab"
        case .composition: "composition"
        }
    }

    func label(project: TabWorkspace?, composition fallback: DockComposition? = nil) -> String {
        switch self {
        case .files: String(localized: "File Manager", table: "Sidebar")
        case .git: String(localized: "Git Manager", table: "Sidebar")
        case .workspaceBlank: String(localized: "Blank Tab", table: "Interface")
        case .tab(let id): project?.tabs.first { $0.id == id }?.displayTitle ?? String(localized: "Tab", table: "Workspace")
        case .filePreview: String(localized: "Preview", table: "Editor")
        case .composition(let id):
            if let composition = project?.dock.group(containing: self)?.composition(id: id) ?? fallback {
                composition.members.map { item in
                    switch item {
                    case .files: String(localized: "Files", table: "Sidebar")
                    case .git: "Git"
                    default: item.label(project: project)
                    }
                }.joined(separator: " · ")
            } else {
                String(localized: "Panel Group", table: "Sidebar")
            }
        }
    }
}

/// A group keeps its SwiftUI identity when a neighboring split is inserted
/// or collapsed. Only its rectangle changes.
private struct DockTreeView: View {
    @Environment(\.dockMetrics) private var metrics
    private let themeChanges = Theme.changes
    let node: DockNode
    let project: TabWorkspace
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let dragging: DockTabDragCoordinator
    @GestureState private var resizing: (id: UUID, fraction: Double)?
    private typealias CompositionResize = (id: UUID, fraction: Double)
    @GestureState private var resizingComposition: CompositionResize?
    @State private var hoveredTool: DockItem?

    private struct CompositionPlacement {
        let composition: DockComposition
        let frame: CGRect
        let layout: DockCompositionLayout
    }

    private struct CompositionDividerIdentity: Hashable {
        let compositionID: UUID
        let pane: CGRect
    }

    private struct CompositionDividerInput: View {
        let composition: DockComposition
        let layout: DockCompositionLayout
        let hit: CGRect
        let preview: GestureState<CompositionResize?>
        let commit: (Double) -> Void
        let step: (Bool) -> Void
        @State private var keyboard = TreeKeyboardOwner()
        @State private var keyboardFocused = false

        var body: some View {
            Rectangle()
                .fill(.clear)
                .frame(width: hit.width, height: hit.height)
                .contentShape(Rectangle())
                .pointerStyle(.rowResize)
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating(preview) { value, state, _ in
                        state = (composition.id,
                                 layout.fraction(from: composition.fraction, after: value.translation.height))
                    }
                    .onEnded { value in
                        commit(layout.fraction(from: composition.fraction, after: value.translation.height))
                    }
                    .exclusively(before: TapGesture().onEnded { _ in focusDivider() }))
                .background {
                    TreeKeyboardHost(owner: keyboard, onKeyDown: handleKey,
                                     onFocusChanged: { keyboardFocused = $0 }, onAttachedToWindow: {
                        keyboard.view?.setAccessibilityElement(false)
                        keyboard.view?.setAccessibilityIdentifier("bailey.dock.composition.divider.keyboard")
                    })
                }
                .overlay {
                    if keyboardFocused {
                        Rectangle().fill(Color.accentColor)
                            .frame(height: 2)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityElement()
                .accessibilityLabel(String(localized: "Panel Divider", table: "Sidebar"))
                .accessibilityValue(layout.fraction.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityAction(.default) { focusDivider() }
                .accessibilityAdjustableAction { step($0 == .increment) }
                .accessibilityIdentifier("bailey.dock.composition.divider")
        }

        private func focusDivider() {
            keyboard.focus()
        }

        private func handleKey(_ event: NSEvent) -> Bool {
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
                return false
            }
            if event.keyCode == 126 {
                step(false)
            } else if event.keyCode == 125 {
                step(true)
            } else { return false }
            return true
        }
    }

    private struct ToolPlacement: Identifiable {
        let id: DockItem
        let groupID: UUID
        let frame: CGRect
        let isVisible: Bool
    }

    var body: some View {
        let _ = themeChanges.revision
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let hidden = project.dock.hiddenGroupIDs(in: node)
            let layout = DockLayout(node, in: bounds, resizing: resizing, hiddenGroupIDs: hidden)
            let visiblePanes = layout.panes
            let leftGroups = node.sideGroups(.left)
            let rightGroups = node.sideGroups(.right)
            let spacing = metrics.itemSpacing
            let buttonSlot = metrics.itemHeight + spacing
            let nativeReserve = manager.isFullScreen ? 0 : WindowChromeAccessor.leadingReserve
            let showsContentNavigation = AppSettings.shared.showContentNavigation
            let leftReserve = nativeReserve + (leftGroups.isEmpty ? 0 : buttonSlot)
                + (showsContentNavigation ? 2 * buttonSlot : 0)
            let rightReserve = rightGroups.isEmpty ? 0 : buttonSlot
            let compositions = compositionPlacements(in: visiblePanes, dock: project.dock)
            let tools = toolPlacements(in: layout, dock: project.dock, compositions: compositions)
            let hostedTabs = actuallyDisplayedTabs(in: visiblePanes, compositions: compositions)
            ZStack(alignment: .topLeading) {
                // Keep folded tool views mounted, outside the visible partition,
                // so their native tree, scroll and local editing state survive.
                ForEach(layout.allPanes) { pane in
                    let visible = pane.isVisible
                    let frame = visible ? pane.frame : pane.frame.offsetBy(dx: -pane.frame.maxX - 1, dy: 0)
                    // Window-edge controls may cross a narrow split. Reserve their actual span, not a pane ID.
                    let top = visible && frame.minY == bounds.minY
                    let leading = min(frame.width, spacing + (top ? max(0, leftReserve - frame.minX) : 0))
                    let trailing = min(frame.width - leading, spacing + (top ? max(0, frame.maxX - bounds.maxX + rightReserve) : 0))
                    DockTabGroupView(
                        group: pane.group, project: project, manager: manager,
                        git: git, dragging: dragging, leadingInset: leading, trailingInset: trailing,
                        isToolBodyHovered: tools.contains { $0.id == hoveredTool && $0.isVisible && $0.groupID == pane.id },
                        compositionLayout: compositions[pane.id]?.layout,
                        showsWorkBody: visible && frame.width > 0 && frame.height > metrics.headerHeight
                    )
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .disabled(!visible)
                    .accessibilityHidden(!visible)
                }
                ForEach(tools) { tool in
                    RetainedDockToolSurface(isVisible: tool.isVisible) {
                        toolSurface(tool)
                    }
                        .frame(width: tool.frame.width, height: tool.frame.height)
                        .background(DockPanelFocusScope(manager: manager, item: tool.id, groupID: tool.groupID))
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering && tool.isVisible { hoveredTool = tool.id }
                            else if hoveredTool == tool.id { hoveredTool = nil }
                        }
                        .position(x: tool.frame.midX, y: tool.frame.midY)
                        .opacity(tool.isVisible ? 1 : 0)
                        .disabled(!tool.isVisible)
                        .allowsHitTesting(tool.isVisible)
                        .accessibilityHidden(!tool.isVisible)
                }
                ForEach(visiblePanes) { pane in
                    if let placement = compositions[pane.id] {
                        ForEach(placement.layout.dividers) { boundary in
                            compositionDivider(boundary, in: placement, groupID: pane.id, project: project)
                        }
                    }
                }
                ForEach(layout.dividers) { entry in
                    divider(entry)
                        .frame(width: entry.frame.width, height: entry.frame.height)
                        .position(x: entry.frame.midX, y: entry.frame.midY)
                }
                if let drag = dragging.position,
                   let pane = visiblePanes.first(where: { $0.id == drag.destination }) {
                    if drag.embedding == nil, dragging.insertionX(in: pane.group) == nil {
                        let body = pane.frame.divided(atDistance: metrics.headerHeight, from: .minYEdge).remainder
                        dropPreview(in: body, edge: drag.edge)
                    }
                    if let marker = drag.embeddingTarget {
                        let origin = geometry.frame(in: .global).origin
                        embeddingMarker(marker, active: drag.embedding != nil)
                            .position(x: marker.frame.midX - origin.x, y: marker.frame.midY - origin.y)
                    }
                }
                if AppSettings.shared.spacesEnabled {
                    let filesFrame = tools.first { $0.id == .files && $0.isVisible }?.frame
                    if let frame = filesFrame {
                        SpaceSwitcher(manager: manager, availableWidth: max(0, frame.width - 2 * SpaceSwitcher.sideInset))
                            .position(x: frame.midX, y: frame.maxY - SpaceSwitcher.bottomInset - SpaceSwitcher.height / 2)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .background(DockPressReader { point, window in
                preparePress(at: point, in: window, panes: visiblePanes, compositions: compositions)
            })
            .overlay(alignment: .topLeading) {
                DockTerminalParking(manager: manager, hostedTabs: hostedTabs)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // The controls and native titlebar reserve belong to the window, not a movable pane.
            .overlay(alignment: .topLeading) {
                if nativeReserve > 0 {
                    WindowDragArea().frame(width: min(nativeReserve, bounds.width), height: metrics.headerHeight)
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: spacing) {
                    if !leftGroups.isEmpty {
                        sideButton(.left, project: project, collapsed: !leftGroups.isDisjoint(with: hidden))
                    }
                    if showsContentNavigation {
                        ForEach(DockHistoryDirection.allCases, id: \.self) { direction in
                            historyButton(direction)
                        }
                    }
                }
                .padding(.leading, nativeReserve + spacing)
                .padding(.top, spacing)
            }
            .overlay(alignment: .topTrailing) {
                if !rightGroups.isEmpty {
                    sideButton(.right, project: project, collapsed: !rightGroups.isDisjoint(with: hidden))
                        .padding(.trailing, spacing)
                        .padding(.top, spacing)
                }
            }
        }
    }

    private func preparePress(at point: CGPoint, in window: NSWindow, panes: [DockLayout.Pane],
                              compositions: [UUID: CompositionPlacement]) -> (() -> Void)? {
        guard manager.activeTabWorkspace === project, manager.attachedWindow === window,
              !manager.workspaceInputCovered, window.attachedSheet == nil else { return nil }
        manager.cancelDockToolFocusRequest()
        project.dock.clearContextTarget()
        guard dragging.position == nil, resizing == nil,
              let pane = panes.first(where: { $0.frame.contains(point) }),
              point.y >= pane.frame.minY + metrics.headerHeight,
              let selected = pane.group.selected else { return nil }
        let item: DockItem
        if let placement = compositions[pane.id] {
            let local = CGPoint(x: point.x - placement.frame.minX, y: point.y - placement.frame.minY)
            let layout = placement.layout
            guard resizingComposition?.id != placement.composition.id,
                  !layout.dividers.contains(where: { $0.resizable && layout.hitFrame(for: $0).contains(local) }),
                  let member = layout.members.first(where: { $0.body.contains(local) }) else { return nil }
            item = member.id
        } else {
            item = selected
        }
        return { [weak manager, weak project = project, weak window, weak dragging, groupID = pane.id] in
            guard let manager, let project, let window, let dragging, dragging.position == nil else { return }
            manager.activateDockBody(item, in: groupID, project: project, window: window, fromPress: true)
        }
    }

    private func compositionPlacements(in panes: [DockLayout.Pane], dock: DockWorkspaceModel) -> [UUID: CompositionPlacement] {
        Dictionary(uniqueKeysWithValues: panes.compactMap { pane in
            guard let id = pane.group.selected?.compositionID, let composition = pane.group.composition(id: id)
            else { return nil }
            let frame = pane.frame.divided(atDistance: metrics.headerHeight, from: .minYEdge).remainder
            let bounds = CGRect(origin: .zero, size: frame.size)
            let collapsed = Set(composition.members.filter { dock.isMemberCollapsed($0, in: id) })
            let preview = resizingComposition.flatMap { $0.id == id ? $0.fraction : nil }
            let geometry = DockCompositionLayout(composition, in: bounds, metrics: metrics,
                                                 preview: preview, collapsed: collapsed)
            return (pane.id, CompositionPlacement(composition: composition, frame: frame, layout: geometry))
        })
    }

    private func actuallyDisplayedTabs(in panes: [DockLayout.Pane],
                                       compositions: [UUID: CompositionPlacement]) -> Set<UUID> {
        var hosted: Set<UUID> = []
        for pane in panes where pane.frame.width > 0 && pane.frame.height > metrics.headerHeight {
            if let id = pane.group.selected?.tabID { hosted.insert(id) }
            if let members = compositions[pane.id]?.layout.members {
                hosted.formUnion(members.compactMap { member in
                    !member.collapsed && !member.body.isEmpty ? member.id.tabID : nil
                })
            }
        }
        return hosted
    }

    private func toolPlacements(in layout: DockLayout, dock: DockWorkspaceModel,
                                compositions: [UUID: CompositionPlacement]) -> [ToolPlacement] {
        DockItem.windowTools.compactMap { item in
            guard let pane = layout.allPanes.first(where: { $0.group.contains(item) }) else { return nil }
            let body = pane.frame.divided(atDistance: metrics.headerHeight, from: .minYEdge).remainder
            let displayed = pane.isVisible && dock.isMemberDisplayed(item, in: pane.group)
            var frame = body
            if let geometry = compositions[pane.id],
               let member = geometry.layout.members.first(where: { $0.id == item }), !member.collapsed {
                frame = member.body.offsetBy(dx: body.minX, dy: body.minY)
            }
            let visible = displayed && !frame.isEmpty
            if !visible { frame = frame.offsetBy(dx: -frame.maxX - 1, dy: 0) }
            return ToolPlacement(id: item, groupID: pane.id, frame: frame, isVisible: visible)
        }
    }

    @ViewBuilder
    private func toolSurface(_ tool: ToolPlacement) -> some View {
        switch tool.id {
        case .files:
            ProjectFilesPanel(manager: manager, git: git)
        case .git:
            Group {
                if manager.selectedProject != nil {
                    ToolPanelView(manager: manager, git: git, isVisible: tool.isVisible)
                } else {
                    Color.clear
                }
            }
            .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(
                manager: manager,
                destination: (workspaceID: project.id, groupID: tool.groupID)
            ))
        default: EmptyView()
        }
    }

    private func embeddingMarker(_ marker: DockTabDragCoordinator.EmbeddingTarget, active: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5 * metrics.scale)
        return ViewThatFits(in: .horizontal) {
            Label(String(localized: "Stack Panels", table: "Sidebar"), systemImage: "rectangle.split.1x2").fixedSize()
            Image(systemName: "rectangle.split.1x2")
        }
        .font(.system(size: 11 * metrics.scale, weight: .medium))
        .foregroundStyle(active ? Color(nsColor: Theme.accent) : .primary)
        .frame(width: marker.frame.width, height: marker.frame.height)
        .background(shape.fill(Color(nsColor: Theme.background)))
        .overlay(shape.strokeBorder(Color(nsColor: Theme.accent).opacity(active ? 1 : 0.55),
                                    style: StrokeStyle(lineWidth: active ? 2 : 1, dash: active ? [] : [4, 3])))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func dropPreview(in bounds: CGRect, edge: DockEdge?) -> some View {
        let width = (edge == .left || edge == .right) ? bounds.width / 2 : bounds.width
        let height = (edge == .top || edge == .bottom) ? bounds.height / 2 : bounds.height
        let shape = RoundedRectangle(cornerRadius: 5)
        return shape.fill(Color(nsColor: Theme.accent).opacity(0.17))
            .overlay(shape.strokeBorder(Color(nsColor: Theme.accent).opacity(0.68), lineWidth: 1))
            .frame(width: max(0, width - 2), height: max(0, height - 2))
            .position(
                x: (edge == .right ? bounds.maxX - width / 2 : bounds.minX + width / 2),
                y: (edge == .bottom ? bounds.maxY - height / 2 : bounds.minY + height / 2)
            )
            .allowsHitTesting(false)
    }

    private func sideButton(_ side: DockSide, project: TabWorkspace, collapsed: Bool) -> some View {
        let title = side.toggleTitle(collapsed: collapsed)
        return ChromeIconButton(systemImage: "sidebar.\(side.rawValue)", tooltip: title,
                                shortcut: AppSettings.shared.shortcutBinding(for: side.shortcutCommand)) {
            guard manager.activeTabWorkspace === project else { return }
            manager.toggleDockSide(side)
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("bailey.dock.sidebar.\(side.rawValue)")
        .onHover { manager.attachedWindow?.isMovable = !$0 }
        .onDisappear { manager.attachedWindow?.isMovable = true }
    }

    private func historyButton(_ direction: DockHistoryDirection) -> some View {
        let command = direction.command
        let title = String(localized: command.title)
        let enabled = manager.canNavigateContent(direction)
        return ChromeIconButton(systemImage: direction == .back ? "chevron.left" : "chevron.right",
                                tooltip: title, fontSize: 10, fontWeight: .semibold,
                                shortcut: AppSettings.shared.shortcutBinding(for: command)) {
            guard manager.attachedWindow?.isKeyWindow == true else { return }
            manager.navigateContent(direction)
        }
        .disabled(!enabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier("bailey.dock.history.\(direction.rawValue)")
        .overlay {
            if enabled {
                ContextMenuClickTarget(onContextClick: {}, onMenuClosed: {}) {
                    let entries = manager.contentHistoryEntries(direction)
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        Button(action: entry.navigate) { Text(verbatim: entry.title) }
                    }
                }
            }
        }
        .onHover { manager.attachedWindow?.isMovable = !$0 }
        .onDisappear { manager.attachedWindow?.isMovable = true }
    }

    @ViewBuilder
    private func compositionDivider(_ divider: DockCompositionLayout.Divider, in placement: CompositionPlacement,
                                    groupID: UUID, project: TabWorkspace) -> some View {
        let layout = placement.layout
        let origin = placement.frame.origin
        Rectangle()
            .fill(Color(nsColor: Theme.divider))
            .frame(width: divider.frame.width, height: divider.frame.height)
            .position(x: divider.frame.midX + origin.x, y: divider.frame.midY + origin.y)
            .allowsHitTesting(false)
        if divider.resizable {
            let hit = layout.hitFrame(for: divider)
            let identity = CompositionDividerIdentity(compositionID: placement.composition.id, pane: placement.frame)
            CompositionDividerInput(composition: placement.composition, layout: layout, hit: hit,
                                    preview: $resizingComposition, commit: { fraction in
                updateCompositionFraction(placement: placement, groupID: groupID, project: project) {
                    $0 == placement.composition ? fraction : nil
                }
            }, step: { increase in
                stepCompositionDivider(increase: increase, placement: placement, groupID: groupID, project: project)
            })
            .position(x: hit.midX + origin.x, y: hit.midY + origin.y)
            .id(identity)
        }
    }

    private func stepCompositionDivider(increase: Bool, placement: CompositionPlacement,
                                        groupID: UUID, project: TabWorkspace) {
        let range = placement.layout.fractionRange
        let step = increase ? 0.05 : -0.05
        func clamp(_ value: Double) -> Double { min(max(value, range.lowerBound), range.upperBound) }
        updateCompositionFraction(placement: placement, groupID: groupID, project: project) {
            clamp(clamp($0.fraction) + step)
        }
    }

    private func updateCompositionFraction(placement: CompositionPlacement, groupID: UUID, project: TabWorkspace,
                                           propose: (DockComposition) -> Double?) {
        let dock = project.dock
        let root = dock.root
        guard manager.activeTabWorkspace === project, !manager.workspaceInputCovered,
              manager.attachedWindow?.attachedSheet == nil,
              let group = root.group(id: groupID),
              !dock.hiddenGroupIDs(in: root).contains(groupID),
              group.selected == placement.composition.item,
              let current = group.composition(id: placement.composition.id),
              current.members == placement.composition.members,
              !current.members.contains(where: { dock.isMemberCollapsed($0, in: current.id) }),
              let fraction = propose(current) else { return }
        _ = dock.setCompositionFraction(fraction, for: current.id)
    }

    private func divider(_ entry: DockLayout.Divider) -> some View {
        let split = entry.split
        let available = entry.available
        let horizontal = split.axis == .horizontal
        func fraction(_ translation: CGSize) -> Double {
            guard available > 0 else { return split.fraction }
            let delta = horizontal ? translation.width : translation.height
            let minimumLength: CGFloat = horizontal ? 150 : 90
            let minimum = min(0.48, max(0.1, Double(minimumLength / available)))
            return min(max(split.fraction + Double(delta / available), minimum), 1 - minimum)
        }
        return Rectangle()
            .fill(Color(nsColor: Theme.divider))
            .overlay {
                Rectangle()
                    .fill(.clear)
                    .frame(width: horizontal ? 7 : nil, height: horizontal ? nil : 7)
                    .contentShape(Rectangle())
                    .pointerStyle(horizontal ? .columnResize : .rowResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($resizing) { value, state, _ in
                            state = (split.id, fraction(value.translation))
                        }
                        .onEnded { value in
                            manager.resizeDock(split.id, to: fraction(value.translation))
                        })
            }
            .accessibilityIdentifier("bailey.dock.divider")
            .onHover { manager.attachedWindow?.isMovable = !$0 }
    }
}

/// A tool has one native host as it moves between its own tab and a
/// composition. Do not create its content or start its work before first display.
private struct RetainedDockToolSurface<Content: View>: View {
    let isVisible: Bool
    @ViewBuilder let content: () -> Content
    @State private var hasMounted = false

    var body: some View {
        if isVisible || hasMounted {
            content().onAppear { hasMounted = true }
        }
    }
}

private func openSettingsFileMenuItem(manager: WorkspaceWindowModel, isCurrent: @escaping () -> Bool) -> some View {
    Button(String(localized: "Open Settings File", table: "Settings")) {
        guard isCurrent() else { return }
        manager.openSettingsFile()
    }
}

/// A terminal is mounted in its rendered Dock body or in this parking host, never both.
private struct DockTerminalParking: View {
    let manager: WorkspaceWindowModel
    let hostedTabs: Set<UUID>

    var body: some View {
        TerminalParkingView(sessions: manager.tabWorkspaces.flatMap { project in
            project.tabs.compactMap { tab in
                guard !hostedTabs.contains(tab.id), case .session(let session) = tab.content else { return nil }
                return session
            }
        })
    }
}

struct DockTabGroupView: View {
    @Environment(\.dockMetrics) private var metrics
    private let themeChanges = Theme.changes
    let group: DockGroup
    let project: TabWorkspace
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let dragging: DockTabDragCoordinator
    var leadingInset = DockMetrics.standard.itemSpacing
    var trailingInset = DockMetrics.standard.itemSpacing
    var isToolBodyHovered = false
    var compositionLayout: DockCompositionLayout?
    var showsWorkBody = true
    @State private var showsNewTabPicker = false
    @FocusState private var newTabPickerFocus: Bool
    @State private var isGroupHovered = false
    @State private var hoveredStartAction: ShortcutCommand?
    @FocusState private var focusedHeaderAction: HeaderAction?
    @State private var tabKeyboard = TreeKeyboardOwner()
    @State private var tabCursor: DockItem?
    @State private var tabKeyboardFocused = false
    @State private var tabStripContentWidth: CGFloat = 0
    @State private var mountedTabItems: Set<DockItem> = []
    @State private var dragGestureItem: DockItem?
    @State private var markdownOutlineTab: UUID?
    @State private var pdfPaneHost = PDFPaneHost()
    @GestureState private var isTabDragging = false
    @Environment(\.controlActiveState) private var controlActiveState

    private enum HeaderAction: Hashable { case newTab, diffLayout }
    private nonisolated struct TabFrame: Equatable, Sendable {
        let projectID: UUID
        let frame: CGRect?
    }

    private var active: DockItem? { group.selected }

    private var showsHeaderActions: Bool {
        showsNewTabPicker
            || (isProjectActive && (isFocused || isGroupHovered || isToolBodyHovered
                || tabKeyboardFocused || focusedHeaderAction != nil))
    }
    // Appearance follows reactive window and Dock state; commands revalidate
    // their current target, while DockInputScope grants native input separately.
    private var isProjectActive: Bool {
        controlActiveState == .key && manager.activeTabWorkspace === project
            && !manager.isCommandPaletteVisible && !manager.isSSHFolderPickerVisible
    }

    private var isFocused: Bool {
        isProjectActive && project.dock.activeGroupID == group.id
    }

    private var inputScope: DockInputScope {
        DockInputScope(manager: manager, workspaceID: project.id, groupID: group.id)
    }

    private var displayedComposition: DockComposition? {
        guard case .composition(let id)? = active else { return nil }
        return group.composition(id: id)
    }

    var body: some View {
        let _ = themeChanges.revision
        VStack(spacing: 0) {
            header
                .frame(height: metrics.headerHeight)
                .onDrop(of: [UTType.fileURL.identifier], delegate: finderDrop)
                .overlay {
                    GeometryReader { geometry in
                        if let x = dragging.insertionX(in: group) {
                            Capsule()
                                .fill(Color(nsColor: Theme.accent))
                                .frame(width: 2, height: 19 * metrics.scale)
                                .shadow(color: Color(nsColor: Theme.accent).opacity(0.6), radius: 3)
                                .position(x: x - geometry.frame(in: .global).minX, y: metrics.headerHeight / 2)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .zIndex(1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DockGroupFocusReader(
            wantsFocus: isFocused && displayedComposition == nil
                && (active?.contentTabID == nil || displayedBuiltinTab != nil),
            canFocus: { inputScope.allowsGroupKeyboard() && dragging.position == nil && !tabKeyboardFocused }
        ).id(project.id))
        .contentShape(Rectangle())
        .onHover { isGroupHovered = $0 }
        .onChange(of: project.id) {
            showsNewTabPicker = false
            focusedHeaderAction = nil
            markdownOutlineTab = nil
            dragGestureItem = nil
            tabCursor = tabKeyboardFocused ? active : nil
        }
    }

    private var header: some View {
        GeometryReader { geometry in
            let spacing = metrics.itemSpacing
            let buttonSlot = metrics.itemHeight + spacing
            let available = max(0, geometry.size.width - leadingInset - trailingInset)
            let minimumTabWidth = TabItemChrome.minimumWidth(for: metrics)
            let toolBudget = max(0, available - minimumTabWidth - spacing)
            let comparison = displayedComparison
            let settingsControls = displayedBuiltinTab.flatMap { tab -> SettingsDockControls? in
                guard case .settings(let presentation) = tab.content else { return nil }
                let item = DockItem.tab(tab.id)
                return SettingsDockControls(presentation: presentation, metrics: metrics,
                                            isActive: manager.activeSettingsPresentation === presentation,
                                            availableWidth: toolBudget) {
                    activateTool(item)
                }
            }
            let pluginControls = displayedBuiltinTab.flatMap { tab -> PluginDockControls? in
                guard case .plugins(let presentation) = tab.content else { return nil }
                let item = DockItem.tab(tab.id)
                return PluginDockControls(presentation: presentation, metrics: metrics, availableWidth: toolBudget,
                                          isActive: !manager.workspaceInputCovered
                                              && project.dock.isMemberActive(item, in: group.id)) {
                    activateTool(item)
                }
            }
            let browserControls = displayedBrowser.map { tabID, browser in
                let item = DockItem.tab(tabID)
                let scope = inputScope
                let widthAfterTabs = available - tabStripContentWidth - buttonSlot - spacing
                return BrowserDockControls(
                    browser: browser, metrics: metrics,
                    availableWidth: min(toolBudget, available * 0.6, max(metrics.itemHeight, widthAfterTabs)),
                    isActive: project.dock.isMemberActive(item, in: group.id) && !manager.workspaceInputCovered,
                    canFocus: { scope.allowsKeyboard(for: item) },
                    activate: { activateTool(item) }
                )
            }
            let toolWidth = browserControls?.width ?? settingsControls?.width ?? pluginControls?.width ?? 0
            let toolSlot = toolWidth > 0 ? toolWidth + spacing : 0
            let capacity = max(0, Int((available - minimumTabWidth - toolSlot) / buttonSlot))
            // A narrow pane gives the scrollable tab first claim on the available width.
            let fitsAdd = capacity >= 1
            let fitsDiff = comparison != nil && capacity >= 2
            let actionsWidth = CGFloat((fitsAdd ? 1 : 0) + (fitsDiff ? 1 : 0)) * buttonSlot
            let maxTabWidth = available - actionsWidth - toolSlot
            let tabWidth = tabStripContentWidth == 0 ? maxTabWidth : min(tabStripContentWidth, maxTabWidth)
            HStack(spacing: 0) {
                tabStrip(maxWidth: tabWidth)
                WindowDragArea()
                    .frame(maxWidth: .infinity)
                    .frame(height: metrics.headerHeight)
                if fitsDiff, let (tabID, diff) = comparison {
                    headerAction(.diffLayout) { diffLayoutButton(diff, tabID: tabID) }
                        .padding(.leading, spacing)
                }
                if fitsAdd {
                    headerAction(.newTab) { headerNewTabButton }
                        .padding(.leading, spacing)
                }
                if browserControls != nil || toolWidth > 0 {
                    Group {
                        if let browserControls {
                            browserControls
                                .id(browserControls.browser.id)
                                .onHover { manager.attachedWindow?.isMovable = !$0 }
                                .onDisappear { manager.attachedWindow?.isMovable = true }
                        } else if let pluginControls { pluginControls }
                        else if let settingsControls { settingsControls }
                    }
                    .padding(.leading, toolWidth > 0 ? spacing : 0)
                }
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
            .frame(height: geometry.size.height)
        }
    }

    private func activateTool(_ item: DockItem) -> Bool {
        guard let window = manager.attachedWindow else { return false }
        return manager.activateDockBody(item, in: group.id, project: project, window: window)
    }

    private func headerAction<Content: View>(_ action: HeaderAction, @ViewBuilder content: () -> Content) -> some View {
        Group {
            if showsHeaderActions {
                content()
                    .focused($focusedHeaderAction, equals: action)
                    .onHover { manager.attachedWindow?.isMovable = !$0 }
            } else {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: metrics.itemHeight, height: metrics.itemHeight)
    }

    private var displayedHeaderTab: PaneTab? {
        let member = active?.compositionID != nil && project.dock.activeGroupID == group.id
            ? project.dock.activeMember : active
        guard let id = member?.tabID else { return nil }
        return project.tabs.first { $0.id == id }
    }

    private var displayedComparison: (UUID, DiffTab)? {
        guard let tab = displayedHeaderTab, case .diff(let diff) = tab.content, diff.canChangeLayout else { return nil }
        return (tab.id, diff)
    }

    private var displayedBrowser: (UUID, BrowserTab)? {
        guard let tab = displayedHeaderTab, case .browser(let browser) = tab.content,
              showsWorkBody, showsContent(.tab(tab.id)), !browser.isRetired else { return nil }
        return (tab.id, browser)
    }

    private var displayedBuiltinTab: PaneTab? {
        guard showsWorkBody, let tab = displayedHeaderTab, tab.content.builtinKind != nil,
              showsContent(.tab(tab.id)) else { return nil }
        return tab
    }

    private func diffLayoutButton(_ diff: DiffTab, tabID: UUID) -> some View {
        let style = diff.preferences.diffStyle
        return ChromeIconButton(
            systemImage: style.otherLayout.icon,
            tooltip: style.switchTitle,
            fontSize: 10, fontWeight: .semibold,
            shortcut: AppSettings.shared.shortcutBinding(for: .diffLayout)
        ) {
            guard let window = manager.attachedWindow, window.isVisible, window.attachedSheet == nil,
                  manager.activeTabWorkspace === project, !manager.isCommandPaletteVisible,
                  !manager.isSSHFolderPickerVisible,
                  showsContent(.tab(tabID)),
                  let tab = project.tabs.first(where: { $0.id == tabID }),
                  case .diff(let current) = tab.content, current.canChangeLayout else { return }
            current.setDiffStyle(current.preferences.diffStyle.otherLayout)
        }
        .accessibilityLabel(style.switchTitle)
        .accessibilityValue(style.title)
        .accessibilityIdentifier("bailey.diff.layout")
    }

    private var headerNewTabButton: some View {
        ChromeIconButton(
            systemImage: "plus",
            tooltip: String(localized: "New Tab", table: "Interface"),
            fontSize: 10, fontWeight: .semibold
        ) { showsNewTabPicker.toggle() }
        .accessibilityLabel(String(localized: "New Tab", table: "Interface"))
        .accessibilityIdentifier("bailey.dock.newTab")
        .popover(isPresented: $showsNewTabPicker, arrowEdge: .bottom) {
            newTabPicker
        }
    }

    private var destination: (workspaceID: UUID, groupID: UUID) { (project.id, group.id) }

    private var canUseNewTabPicker: Bool { manager.acceptsDockDestination(destination) }

    private var newTabPicker: some View {
        VStack(spacing: 2) {
            newTabChoice(String(localized: "Open File…", table: "Interface"),
                         symbol: "doc", command: .openFile) {
                manager.chooseFiles(inGroup: destination)
            }
            if manager.selectedProject != nil {
                newItemButton(isDirectory: false)
                newItemButton(isDirectory: true)
            }
            newTabChoice(String(localized: "New Terminal", table: "Interface"),
                         symbol: "terminal", command: .newTerminal) {
                manager.newSession(inGroup: group.id)
            }
            newTabChoice(String(localized: "New Browser Tab", table: "Interface"),
                         symbol: "globe", command: .newBrowserTab) {
                manager.newBrowserTab(inGroup: group.id)
            }
            let tools = manager.dockLayout.availableTools
            if !tools.isEmpty { Divider() }
            ForEach(tools, id: \.self) { item in
                newTabChoice(item.label(project: project), symbol: item.symbol) {
                    guard manager.dockLayout.availableTools.contains(item) else { return }
                    project.dock.place(item, in: group.id)
                }
            }
        }
        .font(.body)
        .padding(6)
        .frame(minWidth: 170)
        .fixedSize(horizontal: true, vertical: false)
        .background {
            Color.clear
                .focusable()
                .focusEffectDisabled()
                .focused($newTabPickerFocus)
        }
        .defaultFocus($newTabPickerFocus, true)
        .onExitCommand { showsNewTabPicker = false }
    }

    private func newTabChoice(_ title: String, symbol: String, command: ShortcutCommand? = nil,
                              action: @escaping () -> Void) -> some View {
        Button {
            showsNewTabPicker = false
            guard canUseNewTabPicker else { return }
            action()
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer(minLength: 0)
                if let command, let binding = AppSettings.shared.shortcutBinding(for: command) {
                    Text(verbatim: binding.displayText).foregroundStyle(.secondary)
                }
            }
            .padding(7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }

    private func newItemButton(isDirectory: Bool) -> some View {
        newTabChoice(
            isDirectory ? String(localized: "New Folder…", table: "Sidebar")
                : String(localized: "New File…", table: "Sidebar"),
            symbol: isDirectory ? "folder.badge.plus" : "doc.badge.plus",
            command: isDirectory ? .newFolder : .newFile
        ) {
            Task {
                guard canUseNewTabPicker else { return }
                if isDirectory { await manager.newFolder() }
                else { await manager.newFile() }
            }
        }
    }

    private struct TabReference {
        weak var tab: PaneTab?
    }

    private func tabStrip(maxWidth: CGFloat) -> some View {
        // SwiftUI can retain its last ForEach and button closures after removal.
        // The project's array, not a captured strip lookup, owns the tabs.
        let tabsByID = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, TabReference(tab: $0)) })
        let selectedItems = Set(project.dock.selection(in: group.id))
        let closeOtherItems = group.items.filter(group.isCloseOtherTarget)
        let unselectedCloseOthers = closeOtherItems.filter { !selectedItems.contains($0) }.count
        let draggedItems = Set(dragging.position?.items ?? [])
        return ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: metrics.itemSpacing) {
                    ForEach(group.items, id: \.self) { item in
                        let mounted = mountedTabItems.contains(item)
                        let selected = selectedItems.contains(item)
                        let isDirty = item.compositionID.flatMap(group.composition(id:))?.members.contains {
                            guard let id = $0.tabID else { return false }
                            return tabsByID[id]?.tab?.content.isDirty == true
                        } ?? false
                        tab(item, paneTab: item.tabID.flatMap { tabsByID[$0]?.tab },
                            isSelected: selected, isMounted: mounted, groupHasDraft: isDirty,
                            closesSelection: selected && selectedItems.count > 1,
                            hasOtherWorkTabs: selected ? unselectedCloseOthers > 0
                                : closeOtherItems.contains { $0 != item })
                            .onHover { manager.attachedWindow?.isMovable = !$0 }
                            .opacity(draggedItems.contains(item) ? 0.6 : 1)
                            .background {
                                if mounted {
                                    Color.clear
                                        .onGeometryChange(for: TabFrame.self, of: { [projectID = project.id] geometry in
                                            let viewport = geometry.bounds(of: .scrollView(axis: .horizontal))
                                            let visible = viewport.map { CGRect(origin: .zero, size: geometry.size).intersection($0) }
                                            let origin = geometry.frame(in: .global).origin
                                            return TabFrame(projectID: projectID, frame: visible.flatMap {
                                                $0.isEmpty ? nil : $0.offsetBy(dx: origin.x, dy: origin.y)
                                            })
                                        }) { measured in
                                            guard measured.projectID == project.id,
                                                  manager.activeTabWorkspace === project,
                                                  project.dock.group(containing: item)?.id == group.id else { return }
                                            dragging.setTabFrame(measured.frame, for: item, in: group.id, dock: project.dock)
                                        }
                                        .onDisappear {
                                            if manager.activeTabWorkspace === project {
                                                dragging.setTabFrame(nil, for: item, in: group.id, dock: project.dock)
                                            }
                                        }
                                }
                            }
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                                    .updating($isTabDragging) { _, active, _ in active = true }
                                    .onChanged { value in
                                        guard manager.activeTabWorkspace === project else { return }
                                        if dragGestureItem != item {
                                            dragGestureItem = item
                                            dragging.begin(item, dock: project.dock)
                                        }
                                        dragging.update(item, at: value.location, dock: project.dock)
                                        if dragging.position != nil { NSCursor.closedHand.set() }
                                    }
                                    .onEnded { value in
                                        if manager.activeTabWorkspace === project, dragGestureItem == item {
                                            let previous = project.dock.activeMember
                                            if dragging.finish(project: project, at: value.location),
                                               project.dock.activeMember != previous {
                                                manager.requestDockToolFocus(in: project)
                                            }
                                        }
                                        dragGestureItem = nil
                                    },
                                including: mounted || dragGestureItem == item ? .all : .none
                            )
                            .id(item)
                    }
                }
                .scrollTargetLayout()
                .frame(height: metrics.itemHeight)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    tabStripContentWidth = $0
                }
            }
            // Use actual laid-out tab widths, not estimates from a lazy stack.
            // The same strip can reveal any item, but offscreen items do not
            // instantiate AppKit context menus or register drag hit targets.
            .onScrollTargetVisibilityChange(idType: DockItem.self, threshold: 0.001) { visible in
                let items = Set(visible)
                if items != mountedTabItems { mountedTabItems = items }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(width: maxWidth, alignment: .leading)
            .clipped()
            .background(TreeKeyboardHost(
                owner: tabKeyboard, onKeyDown: handleTabKey,
                onFocusChanged: { focused in
                    tabKeyboardFocused = focused
                    if focused, tabCursor.map({ !group.items.contains($0) }) ?? true { tabCursor = active }
                }, onAttachedToWindow: { tabKeyboard.view?.setAccessibilityIdentifier("bailey.dock.tabstrip") }
            )
            .focusedValue(\.baileyPathActions, focusedTabPathActions)
            .focusedValue(\.baileyShortcutKeyboardOwner, tabKeyboardFocused && isFocused ? tabKeyboard : nil))
            .onChange(of: group.selected, initial: true) { _, selected in
                if let selected { scrollProxy.scrollTo(selected) }
            }
            .onChange(of: tabCursor) { _, cursor in
                if let cursor { scrollProxy.scrollTo(cursor) }
            }
            .onChange(of: group.items) { _, items in
                if tabCursor.map({ !items.contains($0) }) ?? false { tabCursor = active }
            }
            .onChange(of: isTabDragging) { _, active in
                if !active {
                    if let item = dragGestureItem { dragging.cancel(item) }
                    dragGestureItem = nil
                }
            }
        }
    }

    private func tab(_ item: DockItem, paneTab: PaneTab?, isSelected: Bool, isMounted: Bool,
                     groupHasDraft: Bool, closesSelection: Bool, hasOtherWorkTabs: Bool) -> some View {
        let paneID = paneTab?.id
        return Group {
            if let paneTab, let paneID {
                PaneTabItem(
                    tab: paneTab, isDisplayed: active == item, isBrowsing: group.browsingTabID == paneID,
                    isSelected: isSelected,
                    isKeyboardFocused: tabKeyboardFocused && tabCursor == item, isPaneFocused: isFocused,
                    isContextTarget: project.dock.contextTarget == item, mountsTooltip: isMounted,
                    close: canClose(item) ? { close(item) } : nil,
                    closeTitle: Self.tabCloseTitle(closesSelection: closesSelection),
                    select: {
                        let modifiers = NSEvent.modifierFlags
                        if group.browsingTabID == paneID,
                           modifiers.intersection([.command, .shift, .control, .option]).isEmpty,
                           let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount == 2 {
                            project.keepBrowsingTab(paneID)
                        }
                        select(item, extending: selectionChange(modifiers))
                    }
                )
            } else {
                TabItemChrome(
                    systemImage: item.symbol, title: item.label(project: project),
                    isDisplayed: active == item,
                    isSelected: isSelected,
                    isKeyboardFocused: tabKeyboardFocused && tabCursor == item, isPaneFocused: isFocused,
                    isContextTarget: project.dock.contextTarget == item, isDirty: groupHasDraft,
                    close: canClose(item) ? { close(item) } : nil,
                    closeTitle: Self.tabCloseTitle(closesSelection: closesSelection),
                    accessibilityID: item.isWorkspaceBlank ? "bailey.tab.blank" : "bailey.dock.\(item.accessibilityName)",
                    select: { select(item, extending: selectionChange(NSEvent.modifierFlags)) }
                )
            }
        }
        .overlay {
            if isMounted {
                Group {
                    if item == .files || item == .git || item.compositionID != nil {
                        ContextMenuClickTarget(
                            onContextClick: { project.dock.selectForContextMenu(item) },
                            onMenuClosed: { finishTabContextMenu(for: item) },
                            onMiddleClick: { manager.closePanel(item, in: project) },
                            accessibilityID: "bailey.dock.context.\(item.accessibilityName)"
                        ) {
                            compositionMenu(for: item)
                            if group.isWorkItem(item) {
                                toolTabCloseButton(item, closesSelection: closesSelection)
                                    .modifierKeyAlternate(.option) { closeOtherTabsButton(keeping: item, hasOthers: hasOtherWorkTabs) }
                            } else {
                                toolTabCloseButton(item, closesSelection: closesSelection)
                            }
                        }
                    } else {
                        ContextMenuClickTarget(
                            onContextClick: { project.dock.selectForContextMenu(item) },
                            onMenuClosed: { finishTabContextMenu(for: item) },
                            isExpectedMenu: { isMenuForTab($0, item: item) },
                            onMiddleClick: { manager.closePanel(item, in: project) }
                        )
                        .contextMenu {
                            if let paneID, let current = project.tabs.first(where: { $0.id == paneID }) {
                                projectTabMenu(current, closesSelection: closesSelection,
                                               hasOtherWorkTabs: hasOtherWorkTabs)
                            } else {
                                toolTabCloseButton(item, closesSelection: closesSelection)
                            }
                        }
                    }
                }
                .popover(isPresented: Binding(
                    get: { paneID != nil && markdownOutlineTab == paneID },
                    set: { presented in
                        if !presented, paneID == markdownOutlineTab { markdownOutlineTab = nil }
                    }
                ), arrowEdge: .bottom) {
                    if let id = paneID, let tab = currentMenuTab(id), case .file(let file) = tab.content {
                        let mode = project.filePreviewMode(for: tab)
                        let usesSource = mode == .source || (mode == .sideBySide
                            && project.dock.activeMember != .filePreview(id))
                        MarkdownOutlineView(file: file, usesSource: usesSource,
                            availableSize: manager.attachedWindow?.contentLayoutRect.size) { heading in
                            guard let current = currentMenuTab(id), case .file(let file) = current.content else { return }
                            file.pendingMarkdownFragment = .snapshot(heading.anchor)
                            if project.filePreviewMode(for: current) == .source {
                                project.setFilePreviewMode(.preview, for: current)
                            }
                            markdownOutlineTab = nil
                        } onDismiss: {
                            markdownOutlineTab = nil
                        }
                        .id(file.id)
                    }
                }
                .modifier(FileHistoryAnchor(anchor: item.tabID.map(FileHistoryRequest.Anchor.tab)))
                .onDisappear {
                    if let id = paneID, markdownOutlineTab == id { markdownOutlineTab = nil }
                }
            }
        }
    }

    private func finishTabContextMenu(for item: DockItem) {
        guard project.dock.contextTarget == item else { return }
        project.dock.clearContextTarget()
    }

    private var focusedTabPathActions: FocusedPathActions? {
        guard tabKeyboardFocused, isFocused,
              case .tab(let id)? = tabCursor ?? active,
              let tab = project.tabs.first(where: { $0.id == id }) else { return nil }
        return contentPathActions(for: tab)
    }

    private func contentPathActions(for tab: PaneTab, isValid: (() -> Bool)? = nil) -> FocusedPathActions? {
        switch tab.content {
        case .file(let file):
            return FocusedPathActions.file(file, in: project, isValid: isValid ?? inputScope.allowsGroupKeyboard)
        case .diff(let diff) where diff.source == .worktree || diff.source == .staged:
            let id = tab.id
            return .worktree(in: project) {
                guard inputScope.allowsGroupKeyboard(), let path = diffMenuPath(id: id) else { return [] }
                return [path]
            }
        default:
            return nil
        }
    }

    private func diffMenuPath(id: UUID) -> String? {
        guard case .diff(let diff)? = currentMenuTab(id)?.content,
              diff.workspaceIdentity == project.workspaceIdentity else { return nil }
        return diff.changesMenuFilePath
    }

    private func openDiffMenuFile(id: UUID) {
        guard case .diff(let diff)? = currentMenuTab(id)?.content,
              diff.workspaceIdentity == project.workspaceIdentity,
              !diff.isRetired, diff.readOnlyReason == nil else { return }

        if let path = diffMenuPath(id: id) {
            project.openFile(path, inGroup: group.id)
            return
        }
        performHistoricalDiffFileAction(.open, id: id)
    }

    private func performHistoricalDiffFileAction(
        _ action: HistoricalWorkingFileAction, id: UUID
    ) {
        guard let project = project as? Project,
              case .diff(let diff)? = currentMenuTab(id)?.content,
              let revision = diff.historicalMenuRevision else { return }
        action.perform(root: diff.repoRoot, path: diff.path, revision: revision, project: project,
                       manager: manager, groupID: group.id) {
            guard case .diff(let current)? = currentMenuTab(id)?.content, current === diff else { return false }
            return diff.workspaceIdentity == project.workspaceIdentity && !diff.isRetired
                && diff.readOnlyReason == nil && diff.historicalMenuRevision == revision
        }
    }

    private func isMenuForTab(_ menu: NSMenu, item: DockItem) -> Bool {
        guard menu !== NSApp.mainMenu, menu.supermenu == nil,
              isValidMenuTarget(item), project.dock.contextTarget == item else { return false }
        let title = closeTitle(for: item)
        let alternate = String(localized: "Close Other Tabs", table: "Interface")
        return menu.items.contains { $0.title == title || (item.tabID != nil && $0.title == alternate) }
    }

    private func selectionChange(_ modifiers: NSEvent.ModifierFlags) -> DockWorkspaceModel.SelectionChange {
        if modifiers.contains(.shift) { return .range }
        if modifiers.contains(.command) { return .toggle }
        return .replace
    }

    private func select(_ item: DockItem, extending change: DockWorkspaceModel.SelectionChange = .replace) {
        guard manager.activeTabWorkspace === project else { return }
        tabCursor = item
        manager.selectPanel(item, extending: change)
    }

    private func handleTabKey(_ event: NSEvent) -> Bool {
        guard manager.activeTabWorkspace === project,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let current = project.dock.root.group(id: group.id), !current.items.isEmpty else { return false }
        let cursor = tabCursor.flatMap { current.items.contains($0) ? $0 : nil } ?? current.selected
        let index = cursor.flatMap { current.items.firstIndex(of: $0) } ?? 0
        switch event.keyCode {
        case 123: tabCursor = current.items[max(0, index - 1)]
        case 124: tabCursor = current.items[min(current.items.count - 1, index + 1)]
        case 115: tabCursor = current.items.first
        case 119: tabCursor = current.items.last
        case 36, 49:
            if let cursor { select(cursor) }
        default: return false
        }
        return true
    }

    private func closeTitle(for item: DockItem) -> String {
        Self.tabCloseTitle(closesSelection: project.dock.commandTargets(for: item).count > 1)
    }

    private static func tabCloseTitle(closesSelection: Bool) -> String {
        closesSelection ? String(localized: "Close Selected Tabs", table: "Interface")
            : String(localized: "Close Tab", table: "Interface")
    }

    private func isValidMenuTarget(_ item: DockItem) -> Bool {
        manager.activeTabWorkspace === project && project.dock.root.group(id: group.id)?.items.contains(item) == true
            && manager.attachedWindow?.isKeyWindow == true
    }

    private func currentMenuTab(_ id: UUID) -> PaneTab? {
        guard isValidMenuTarget(.tab(id)) else { return nil }
        return project.tabs.first { $0.id == id }
    }

    private func focusedFileMenuTab(_ id: UUID) -> PaneTab? {
        guard manager.activeTabWorkspace === project,
              let tab = manager.focusedFileMenuTab, tab.id == id,
              project.dock.group(containing: .tab(id))?.id == group.id else { return nil }
        return tab
    }

    private func openHTML(_ tabID: UUID, saveFirst: Bool) {
        guard case .file(let file)? = currentMenuTab(tabID)?.content else { return }
        Task { @MainActor in
            do {
                try await project.openHTMLInBrowser(file, saveFirst: saveFirst) {
                    currentMenuTab(tabID)?.content.id == file.id
                }
            } catch is CancellationError {
                return
            } catch {
                guard currentMenuTab(tabID)?.content.id == file.id,
                      let window = manager.attachedWindow else { return }
                manager.dialogs.inform(
                    String(localized: "Could not open the saved HTML.", table: "Editor"),
                    error.localizedDescription,
                    isCurrent: { manager.attachedWindow === window && currentMenuTab(tabID)?.content.id == file.id }
                )
            }
        }
    }

    private func close(_ item: DockItem) {
        guard project.dock.group(containing: item)?.id == group.id else { return }
        manager.closePanel(item, in: project)
    }

    private func toolTabCloseButton(_ item: DockItem, closesSelection: Bool) -> some View {
        Button(Self.tabCloseTitle(closesSelection: closesSelection)) {
            guard isValidMenuTarget(item) else { return }
            close(item)
        }
        .keyboardShortcut("w", modifiers: .command)
        .disabled(!canClose(item))
    }

    private func canClose(_ item: DockItem) -> Bool {
        guard !project.isClosingPanels else { return false }
        guard item.isWorkspaceBlank else { return true }
        let hidden = project.dock.hiddenGroupIDs
        return project.dock.root.groups.contains { $0.id != group.id && !hidden.contains($0.id) }
    }

    @ViewBuilder
    private func compositionMenu(for item: DockItem) -> some View {
        if let id = item.compositionID, let composition = group.composition(id: id) {
            if let settingsItem = settingsItem(in: composition) {
                openSettingsFileMenuItem(manager: manager) {
                    isValidMenuTarget(item) && project.dock.composition(containing: settingsItem)?.id == id
                }
                Divider()
            }
            let titles = composition.members.map { $0.label(project: project) }
            let repeated = Dictionary(grouping: titles, by: { $0 })
            Menu(String(localized: "Panel Title Rows", table: "Sidebar")) {
                ForEach(Array(composition.members.enumerated()), id: \.element) { index, member in
                    let title = titles[index]
                    Toggle(isOn: Binding(get: { !composition.isTitleHidden(member) }, set: { shown in
                        guard isValidMenuTarget(item), !project.isClosingPanels else { return }
                        project.dock.setMemberTitleHidden(!shown, for: member, in: id)
                    })) {
                        Text(verbatim: repeated[title, default: []].count > 1 ? "\(index + 1). \(title)" : title)
                    }
                }
            }
            .disabled(project.isClosingPanels)
            ForEach(composition.members, id: \.self) { member in
                detachButton(member, from: id)
            }
            Button(String(localized: "Disband Panel Group", table: "Sidebar")) {
                guard isValidMenuTarget(item) else { return }
                _ = project.dock.disband(id)
            }
            Divider()
        }
    }

    private func settingsItem(in composition: DockComposition) -> DockItem? {
        guard let tab = project.builtinTab(.settings), composition.members.contains(.tab(tab.id)) else { return nil }
        return .tab(tab.id)
    }

    private func detachButton(_ member: DockItem, from compositionID: UUID) -> some View {
        let title = member.label(project: project)
        return Button(String(localized: "Detach \(title)", table: "Sidebar")) {
            guard isValidMenuTarget(.composition(compositionID)) else { return }
            _ = project.dock.detach(member, from: compositionID)
        }
    }

    private func compositionChrome(_ composition: DockComposition, layout: DockCompositionLayout) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(layout.members.filter { !$0.header.isEmpty }) { section in
                let title = section.id.label(project: project)
                let builtin = section.id.tabID.flatMap { id in project.tabs.first { $0.id == id }?.content.builtinKind }
                Button {
                    guard isValidMenuTarget(.composition(composition.id)) else { return }
                    _ = manager.setDockMemberCollapsed(section.id, in: composition.id,
                                                      collapsed: !section.collapsed, project: project)
                } label: {
                    HStack(spacing: metrics.itemSpacing) {
                        Image(systemName: section.collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8 * metrics.scale, weight: .semibold))
                        Label(title, systemImage: builtin?.symbol ?? section.id.symbol)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 11.5 * metrics.scale, weight: .medium))
                    .foregroundStyle(project.dock.isMemberActive(section.id) ? Color.primary : .secondary)
                    .padding(.horizontal, 10 * metrics.scale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .accessibilityLabel(title)
                .accessibilityValue(section.collapsed
                    ? String(localized: "Collapsed", table: "Sidebar")
                    : String(localized: "Expanded", table: "Sidebar"))
                .accessibilityIdentifier("bailey.dock.composition.member.\(builtin?.rawValue ?? section.id.accessibilityName)")
                .contextMenu {
                    if builtin == .settings {
                        openSettingsFileMenuItem(manager: manager) {
                            isValidMenuTarget(composition.item)
                                && project.dock.composition(containing: section.id)?.id == composition.id
                        }
                        Divider()
                    }
                    detachButton(section.id, from: composition.id)
                }
                .frame(width: section.header.width, height: section.header.height)
                .position(x: section.header.midX, y: section.header.midY)
            }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
}

    @ViewBuilder
    private var content: some View {
        switch active {
        case .files, .git:
            Color.clear
        case .composition(let id):
            if let composition = group.composition(id: id), let compositionLayout {
                ZStack(alignment: .topLeading) {
                    compositionChrome(composition, layout: compositionLayout)
                    ForEach(compositionLayout.members) { member in
                        if let tabID = member.id.contentTabID, !member.collapsed, !member.body.isEmpty {
                            DockMemberViewport { viewport in
                                panelContent(member.id, tabID: tabID, viewport: viewport)
                            }
                            .frame(width: member.body.width, height: member.body.height)
                            .background(DockPanelFocusScope(manager: manager, item: member.id, groupID: group.id))
                            .clipped()
                            .position(x: member.body.midX, y: member.body.midY)
                        }
                    }
                }
                .clipped()
            }
        case .tab(let id):
            if showsWorkBody {
                panelContent(.tab(id), tabID: id)
                    .background {
                        if displayedBuiltinTab?.id == id {
                            DockPanelFocusScope(manager: manager, item: .tab(id), groupID: group.id)
                        }
                    }
            }
        case .workspaceBlank(let id):
            if showsWorkBody {
                startPage(for: .workspaceBlank(id))
                    .contentShape(Rectangle())
                    .onDrop(of: [UTType.fileURL.identifier], delegate: finderDrop)
            }
        case .filePreview(let id): panelContent(.filePreview(id), tabID: id)
        case nil:
            EmptyView()
        }
    }

    private func startPage(for item: DockItem) -> some View {
        let currentProject = project as? Project
        let space = currentProject == nil && AppSettings.shared.spacesEnabled ? manager.selectedSpace : nil
        let host = currentProject?.sshHost
        let context = host.map { "SSH · \($0)" }
            ?? currentProject.map { ($0.customDirectory as NSString).abbreviatingWithTildeInPath }
            ?? space?.displayName
            ?? String(localized: "Workspace", table: "Interface")
        let symbol = host != nil ? "desktopcomputer" : (currentProject != nil ? "folder" : "square.3.layers.3d")
        let spaceShortcut = manager.spaces.firstIndex(where: { $0.id == space?.id })
            .flatMap(ShortcutCommand.PositionFamily.space.command(at:))
            .flatMap(AppSettings.shared.shortcutBinding(for:))
        let projectShortcut = manager.displayedProjects.firstIndex(where: { $0.id == currentProject?.id })
            .flatMap(ShortcutCommand.PositionFamily.project.command(at:))
            .flatMap(AppSettings.shared.shortcutBinding(for:))
        let scale = metrics.scale
        func action(_ command: ShortcutCommand, _ symbol: String, _ id: String, title: String? = nil,
                    run: @escaping () -> Void) -> some View {
            let title = title ?? String(localized: command.title)
            let shortcut = AppSettings.shared.shortcutBinding(for: command)
            return Button {
                guard let window = manager.attachedWindow,
                      manager.activateDockBody(item, in: group.id, project: project, window: window) else { return }
                run()
            } label: {
                HStack {
                    Label(title, systemImage: symbol)
                    Spacer(minLength: 0)
                    if let shortcut {
                        shortcutKeycaps(shortcut).layoutPriority(-1)
                    }
                }
                .padding(.horizontal, 8 * scale)
                .padding(.vertical, 11 * scale)
                .background(Color.primary.opacity(hoveredStartAction == command ? 0.06 : 0),
                            in: .rect(cornerRadius: 7 * scale))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerStyle(.link)
            .onHover { hovering in
                if hovering || hoveredStartAction == command { hoveredStartAction = hovering ? command : nil }
            }
            .accessibilityValue(Text(verbatim: shortcut?.displayText ?? ""))
            .accessibilityIdentifier(id)
        }
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7 * scale) {
                    if let space {
                        SpaceGlyph(icon: space.icon, size: 12 * scale).accessibilityHidden(true)
                    } else {
                        Image(systemName: symbol).accessibilityHidden(true)
                    }
                    Text(verbatim: context)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("bailey.blankTab.context")
                        .accessibilityValue(Text(verbatim: spaceShortcut?.displayText ?? ""))
                    if let spaceShortcut {
                        Spacer(minLength: 8 * scale)
                        shortcutKeycaps(spaceShortcut)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.system(size: 12 * scale))
                .foregroundStyle(.secondary)
                .padding(.bottom, 13 * scale)
                HStack(alignment: .top, spacing: 8 * scale) {
                    Text(currentProject?.name ?? String(localized: "Start New Work", table: "Interface"))
                        .font(.system(size: 29 * scale, weight: .semibold))
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("bailey.blankTab.title")
                        .accessibilityValue(Text(verbatim: projectShortcut?.displayText ?? ""))
                    if let projectShortcut {
                        Spacer(minLength: 8 * scale)
                        shortcutKeycaps(projectShortcut)
                            .padding(.top, 4 * scale)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if currentProject == nil {
                    action(.addProjects, "folder", "bailey.blankTab.addProject", run: manager.chooseFolders)
                }
                action(.newTerminal, "terminal", "bailey.blankTab.newTerminal") { manager.newSession(inGroup: group.id) }
                if currentProject != nil {
                    action(.openFile, "doc", "bailey.blankTab.openFile") { manager.chooseFiles(inGroup: destination) }
                }
                action(.newBrowserTab, "globe", "bailey.blankTab.openBrowser",
                       title: String(localized: "Open Browser", table: "Interface")) {
                    manager.newBrowserTab(inGroup: group.id)
                }
            }
            .font(.system(size: 13 * scale))
            .frame(maxWidth: 340 * scale, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func shortcutKeycaps(_ shortcut: ShortcutBinding) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(shortcut.keycaps.enumerated()), id: \.offset) { _, key in
                ConfirmationKeycap(text: key)
            }
        }
    }

    private var finderDrop: FinderWindowDrop {
        FinderWindowDrop(manager: manager, destination: destination)
    }

    private func showsContent(_ item: DockItem) -> Bool {
        inputScope.shows(item)
    }

    @ViewBuilder
    private func panelContent(_ origin: DockItem, tabID id: UUID, viewport: PDFPaneHost? = nil) -> some View {
        if let tab = project.tabs.first(where: { $0.id == id }) {
            if case .settings(let presentation) = tab.content {
                SettingsView(manager: manager, presentation: presentation, isVisible: showsContent(origin))
                    .id(id)
            } else if case .plugins(let presentation) = tab.content {
                PluginCenterView(presentation: presentation, copyText: manager.application.copyText)
                    .id(id)
            } else if origin == .filePreview(id), case .file(let file) = tab.content, file.previewKind == nil {
                Color.clear.onAppear {
                    guard manager.activeTabWorkspace === project, file.previewKind == nil else { return }
                    project.dock.setFilePreview(of: id, visible: false)
                }
            } else {
                let scope = inputScope
                let canFocus = { scope.allowsKeyboard(for: origin) }
                PanelContentView(
                        tab: tab,
                        isFocused: isFocused && project.dock.isMemberActive(origin),
                        canFocus: canFocus,
                        isDisplayed: { scope.shows(origin) },
                        tabShortcut: { scope.tabShortcut(for: $0, from: origin) },
                        onFocused: { scope.reportFocus(of: origin) },
                        onNewBrowserTab: {
                            guard manager.activeTabWorkspace === project, showsContent(origin) else { return }
                            manager.newBrowserTab(initialURL: $0)
                        },
                        onNewFileTab: {
                            guard manager.activeTabWorkspace === project, showsContent(origin) else { return }
                            project.openLocalFile($0, inGroup: group.id)
                        },
                        presentationWindow: { scope.window },
                        resourceDirectory: resourceDirectory(for: tab),
                        rendersOnlyPreview: origin == .filePreview(id),
                        pdfPaneHost: viewport ?? pdfPaneHost,
                        onMarkdownLink: { file, url in
                            guard let project = scope.workspace else { return false }
                            return await project.openMarkdownLink(url, from: file, origin: origin, in: scope.groupID,
                                                                  isCurrent: scope.allowsWorkspaceKeyboard)
                        },
                        onPDFLink: { file, url in
                            guard let project = scope.workspace, canFocus(), origin == .tab(id),
                                  let tab = project.tabs.first(where: { $0.id == id }),
                                  case .file(let current) = tab.content, current === file else { return }
                            _ = project.openWebLink(url)
                        },
                        onRevealFileSource: {
                            guard manager.activeTabWorkspace === project,
                                  project.tabs.contains(where: { $0.id == id }) else { return }
                            project.selectTab(id)
                        },
                        onFileHistory: { [weak project, weak manager] file in
                            guard let project = project as? Project, let manager, origin == .tab(id), showsContent(origin),
                                  let current = project.tabs.first(where: { $0.id == id }),
                                  case .file(let live) = current.content, live === file,
                                  file.workspaceIdentity == project.workspaceIdentity else { return }
                            manager.showFileHistory(path: file.path, in: project, target: project.panelContext.identity,
                                                    tabID: id)
                        },
                        onDiffHunk: hunkAction(for: tab),
                        onExternalFilesDropped: { FinderWindowDrop.receive(
                            $0, preferred: manager,
                            destination: (workspaceID: project.id, groupID: group.id)
                        ) }
                    )
                .focusedValue(\.baileyPathActions, contentPathActions(for: tab, isValid: canFocus))
                .id(tab.id)
            }
        }
    }

    private func hunkAction(for tab: PaneTab) -> ((GitDiffHunk.Request) -> Void)? {
        guard case .diff(let diff) = tab.content, !git.isBusy,
              matchesHunkTarget(git.actionTarget(), diff: diff, panel: project.panelContext.identity)
        else { return nil }
        let id = tab.id
        return { requestDiffHunk($0, tabID: id) }
    }

    private func matchesHunkTarget(_ target: GitStatusModel.ActionTarget, diff: DiffTab,
                                   panel: PanelContext.Identity) -> Bool {
        project.matchesPanelTarget(panel) && git.matchesPanelTarget(panel) && git.isCurrent(target)
            && target.repository == diff.repoRoot && target.scope == (diff.workspaceIdentity ?? "local")
    }

    private func requestDiffHunk(_ request: GitDiffHunk.Request, tabID: UUID) {
        guard let tab = project.tabs.first(where: { $0.id == tabID }),
              case .diff(let diff) = tab.content, let window = manager.attachedWindow,
              window.isKeyWindow, window.attachedSheet == nil else { return }
        let target = git.actionTarget()
        let panelIdentity = project.panelContext.identity
        let visible: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.activeTabWorkspace === project
                && showsContent(.tab(tabID))
        }
        let current: @MainActor () -> Bool = {
            visible() && matchesHunkTarget(target, diff: diff, panel: panelIdentity)
                && diff.matchesHunkRequest(request)
        }
        guard !git.isBusy, current() else { return }
        let absolute = (diff.repoRoot as NSString).appendingPathComponent(request.path)
        Task { @MainActor in
            let success: Bool
            if request.action == .restore {
                success = await diff.restoreHunk(request, isCurrent: {
                    current() && inputScope.allowsWorkspaceKeyboard() && !git.isBusy
                })
                if !success, visible() { diff.reload() }
            } else {
                success = await withCheckedContinuation { continuation in
                    git.performHunk(request, target: target, isCurrentTarget: current,
                                    completion: { continuation.resume(returning: $0) })
                }
                manager.application.reloadAfterGitAction(
                    repository: diff.repoRoot, scope: target.scope, affectedPaths: [absolute], indexOnly: true
                )
            }
            guard !success, visible() else { return }
            let message = (request.action == .restore ? nil : git.lastError) ?? String(localized:
                "These changes no longer match the file. Review the refreshed diff and try again.", table: "Git")
            manager.dialogs.inform(
                request.action.title, message,
                acknowledgement: String(localized: "Close", table: "Sidebar"), isCurrent: visible
            )
        }
    }

    private func resourceDirectory(for tab: PaneTab) -> String? {
        guard case .file(let file) = tab.content,
              file.workspaceIdentity == project.workspaceIdentity else { return nil }
        return project.projectRoot
    }

    @ViewBuilder
    private func projectTabMenu(_ tab: PaneTab, closesSelection: Bool, hasOtherWorkTabs: Bool) -> some View {
        let settings = AppSettings.shared
        let tabID = tab.id
        let previewToggle = project.filePreviewToggle(for: tab)
        let hasActiveDocument = previewToggle != nil && isProjectActive && project.focusedTab?.id == tabID
        if case .settings = tab.content {
            openSettingsFileMenuItem(manager: manager) { currentMenuTab(tabID) != nil }
            Divider()
        }
        if case .diff(let diff) = tab.content, diff.workspaceIdentity == project.workspaceIdentity,
           !diff.isRetired, diff.readOnlyReason == nil,
           diff.changesMenuFilePath != nil || diff.historicalMenuRevision != nil {
            Button(String(localized: "Open File", table: "Sidebar")) {
                openDiffMenuFile(id: tabID)
            }
        }
        if case .file(let file) = tab.content {
            if file.offersExternalDocumentFallback {
                Button(String(localized: "Open in Another Application", table: "Editor")) {
                    guard case .file(let current)? = currentMenuTab(tabID)?.content else { return }
                    Task { @MainActor in
                        do {
                            try await current.openDocumentExternally {
                                currentMenuTab(tabID)?.content.id == current.id
                            }
                        } catch is CancellationError {
                            return
                        } catch {
                            guard currentMenuTab(tabID)?.content.id == current.id else { return }
                            WorkspaceNativeDialogs.showError(error, in: manager.attachedWindow)
                        }
                    }
                }
            }
            if file.canPreviewFile, file.previewKind == .html {
                if file.workspaceIdentity != nil {
                    Text("Remote HTML cannot run in the local browser.", tableName: "Editor")
                } else {
                    Button(file.isDirty ? String(localized: "Open Saved HTML in Browser", table: "Editor")
                           : String(localized: "Open HTML in Browser", table: "Editor")) {
                        openHTML(tabID, saveFirst: false)
                    }
                    .disabled(!file.canRunLocalHTML || file.isSaving)
                    if file.isDirty {
                        Button(String(localized: "Save and Open HTML in Browser", table: "Editor")) {
                            openHTML(tabID, saveFirst: true)
                        }
                        .disabled(!file.canRunLocalHTML || file.isSaving)
                    }
                }
            }
        }
        if let project = project as? Project,
           case .file(let file) = tab.content, file.workspaceIdentity == project.workspaceIdentity {
            Button(String(localized: "Show File History", table: "Git")) {
                guard case .file(let current)? = currentMenuTab(tabID)?.content,
                      current.workspaceIdentity == project.workspaceIdentity else { return }
                manager.showFileHistory(path: current.path, in: project, target: project.panelContext.identity,
                                        tabID: tabID)
            }
        }
        if let previewToggle {
            let toggle = Button(previewToggle.title) {
                guard isProjectActive, let current = currentMenuTab(tabID), project.focusedTab === current else { return }
                project.toggleFilePreview(for: current)
            }
            .keyboardShortcut(settings.shortcut(for: .togglePreview, allowingScopedOverrides: true))
            .disabled(!hasActiveDocument || !previewToggle.canToggle)
            if case .file = tab.content {
                let sideBySide = Button(FilePreviewMode.sideBySide.title) {
                    guard let current = focusedFileMenuTab(tabID) else { return }
                    project.showFilePreviewSideBySide(for: current)
                }
                .keyboardShortcut(settings.shortcut(for: .sideBySidePreview, allowingScopedOverrides: true))
                .disabled(!hasActiveDocument || !previewToggle.canShowSideBySide)
                if settings.usesDefaultPreviewAlternate {
                    toggle.modifierKeyAlternate(.option) { sideBySide }
                } else {
                    toggle
                    sideBySide
                }
            } else {
                toggle
            }
        }
        if case .file(let file) = tab.content {
            if file.previewKind == .markdown {
                Button(String(localized: "Outline…", table: "Editor")) {
                    guard case .file(let current)? = focusedFileMenuTab(tabID)?.content,
                          current.canPreviewMarkdown else { return }
                    markdownOutlineTab = tabID
                }
                .disabled(!hasActiveDocument || !file.canPreviewMarkdown)
                Divider()
            } else if previewToggle != nil {
                Divider()
            }
            if let project = project as? Project {
                Button(String(localized: "Reveal in File Manager", table: "Interface")) {
                    guard currentMenuTab(tabID) != nil else { return }
                    manager.revealFileInFileManager(tabID: tabID, in: project)
                }
            }
            if file.workspaceIdentity == nil {
                Button(String(localized: "Reveal in Finder", table: "Interface")) {
                    guard case .file(let current)? = currentMenuTab(tabID)?.content,
                          current.workspaceIdentity == nil else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: current.path)])
                }
                .keyboardShortcut(AppSettings.shared.shortcut(for: .revealInFinder))
            }
            let actions = FocusedPathActions.file(file, in: project) { currentMenuTab(tabID) != nil }
            actions.copyPathMenu()
            Divider()
        }
        if case .diff(let diff) = tab.content, diff.workspaceIdentity == project.workspaceIdentity,
           !diff.isRetired, diff.readOnlyReason == nil {
            if diff.changesMenuFilePath != nil {
                let actions = FocusedPathActions.worktree(in: project) {
                    diffMenuPath(id: tabID).map { [$0] } ?? []
                }
                if let project = project as? Project {
                    Button(String(localized: "Reveal in File Manager", table: "Interface")) {
                        guard let path = diffMenuPath(id: tabID) else { return }
                        guard case .diff(let current)? = currentMenuTab(tabID)?.content else { return }
                        manager.revealFileInFileManager(path: path, workspace: current.workspaceIdentity, in: project) {
                            diffMenuPath(id: tabID) == path
                        }
                    }
                }
                if diff.workspaceIdentity == nil {
                    Button(String(localized: "Reveal in Finder", table: "Interface")) {
                        actions.revealInFinder()
                    }
                    .keyboardShortcut(AppSettings.shared.shortcut(for: .revealInFinder))
                }
                actions.copyPathMenu()
                Divider()
            } else if diff.historicalMenuRevision != nil {
                HistoricalWorkingFileAction.pathMenu(isLocal: diff.workspaceIdentity == nil) {
                    performHistoricalDiffFileAction($0, id: tabID)
                }
                Divider()
            } else if previewToggle != nil {
                Divider()
            }
        } else if case .diff = tab.content, previewToggle != nil {
            Divider()
        }
        if case .browser(let browser) = tab.content, !browser.urlString.isEmpty {
            Button(String(localized: "Open in Default Browser", table: "Interface")) {
                if let current = currentMenuTab(tabID),
                   case .browser(let currentBrowser) = current.content {
                    currentBrowser.openInDefaultBrowser()
                }
            }
            .disabled(browser.shareURL == nil)
            Button(String(localized: "Copy Address", table: "Interface")) {
                guard case .browser(let current)? = currentMenuTab(tabID)?.content else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(current.urlString, forType: .string)
            }
            Divider()
        }
        let closeTitle = Self.tabCloseTitle(closesSelection: closesSelection)
        Button(closeTitle) {
            guard currentMenuTab(tabID) != nil else { return }
            close(.tab(tabID))
        }
        .keyboardShortcut("w", modifiers: .command)
        .disabled(project.isClosingPanels || tab.content.isClosing)
        .modifierKeyAlternate(.option) {
            closeOtherTabsButton(keeping: .tab(tabID), hasOthers: hasOtherWorkTabs)
        }
    }

    private func closeOtherTabsButton(keeping item: DockItem, hasOthers: Bool) -> some View {
        Button(String(localized: "Close Other Tabs", table: "Interface")) {
            guard isValidMenuTarget(item) else { return }
            manager.closeOtherPanels(keeping: item, in: project)
        }
        .disabled(project.isClosingPanels || !hasOthers)
    }

}

private struct DockPressReader: NSViewRepresentable {
    let preparePress: (CGPoint, NSWindow) -> (() -> Void)?

    func makeNSView(context: Context) -> DockPressView { DockPressView(frame: .zero) }

    func updateNSView(_ view: DockPressView, context: Context) {
        view.preparePress = preparePress
    }

    static func dismantleNSView(_ view: DockPressView, coordinator: ()) {
        view.stopMonitoring()
        view.preparePress = nil
    }
}

final class DockPressView: NSView {
    var preparePress: ((CGPoint, NSWindow) -> (() -> Void)?)?
    private var monitor: Any?
    private var pendingPress: (() -> Void)?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            self.pendingPress = nil
            guard event.type == .leftMouseDown, !event.modifierFlags.contains(.control),
                  !self.isHiddenOrHasHiddenAncestor else { return event }
            let location = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(location), let press = self.preparePress?(location, window) else { return event }
            self.pendingPress = press
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let press = self.pendingPress else { return }
                    self.pendingPress = nil
                    guard self.window?.inLiveResize == false else { return }
                    press()
                }
            }
            return event
        }
    }

    override func viewWillStartLiveResize() {
        pendingPress = nil
        super.viewWillStartLiveResize()
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pendingPress = nil
    }

    isolated deinit { stopMonitoring() }
}

private struct DockGroupFocusReader: NSViewRepresentable {
    let wantsFocus: Bool
    let canFocus: () -> Bool

    func makeNSView(context: Context) -> DockGroupFocusView { DockGroupFocusView(frame: .zero) }

    func updateNSView(_ view: DockGroupFocusView, context: Context) {
        view.canFocus = canFocus
        let needsFocus = wantsFocus && !view.wantsFocus
        view.wantsFocus = wantsFocus
        if needsFocus { view.requestFocusAfterClick() }
    }

    static func dismantleNSView(_ view: DockGroupFocusView, coordinator: ()) {
        view.canFocus = nil
    }
}

/// Separate PDF views belong to simultaneously displayed rectangles, not the group tab bar.
private struct DockMemberViewport<Content: View>: View {
    @State private var pdfHost = PDFPaneHost()
    @ViewBuilder let content: (PDFPaneHost) -> Content

    var body: some View { content(pdfHost) }
}

private struct DockPanelFocusScope: NSViewRepresentable {
    let manager: WorkspaceWindowModel
    let item: DockItem
    let groupID: UUID

    func makeNSView(context: Context) -> ScopeView { ScopeView() }

    func updateNSView(_ view: ScopeView, context: Context) {
        view.manager = manager
        view.item = item
        view.groupID = groupID
        view.register()
    }

    final class ScopeView: NSView {
        weak var manager: WorkspaceWindowModel?
        var item: DockItem?
        var groupID: UUID?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            register()
        }

        func register() {
            guard let item, let groupID, let window, manager?.attachedWindow === window else { return }
            manager?.registerDockFocusScope(self, for: item, groupID: groupID)
        }
    }
}

final class DockGroupFocusView: NSView {
    var wantsFocus = false
    var canFocus: (() -> Bool)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if wantsFocus { requestFocusAfterClick() }
    }

    func requestFocusAfterClick() {
        // Allow the clicked native control to become first responder before
        // empty space in a tool pane can release the previous editor.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsFocus else { return }
            self.focusIfNeeded()
        }
    }

    private func focusIfNeeded() {
        guard canFocus?() == true, let window,
              !containsResponder(window.firstResponder) else { return }
        window.makeFirstResponder(self)
    }

    func containsResponder(_ responder: NSResponder?) -> Bool {
        Self.containsResponder(responder, in: self)
    }

    static func containsResponder(_ responder: NSResponder?, in scope: NSView) -> Bool {
        guard var view = responder as? NSView, view.window === scope.window else { return false }
        // The window's hosting root spans every Dock group, so its midpoint
        // cannot establish ownership of a particular group.
        if view === scope.window?.contentView { return false }
        if let editor = view as? NSTextView, editor.isFieldEditor,
           let control = editor.delegate as? NSView { view = control }
        var ancestor: NSView? = view
        while let current = ancestor {
            if current is TerminalParkingContainerView { return false }
            ancestor = current.superview
        }
        let visible = view.visibleRect.intersection(view.bounds)
        guard !view.isHiddenOrHasHiddenAncestor, !visible.isEmpty else { return false }
        return scope.bounds.contains(scope.convert(NSPoint(x: visible.midX, y: visible.midY), from: view))
    }
}

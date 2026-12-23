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

    var emptyProjectPaneID: UUID? {
        let candidates = panes.filter { $0.group.selected != .plugins }
        return (candidates.first { $0.group.items.isEmpty }
            ?? candidates.first { !$0.group.contains(.files) }
            ?? candidates.first)?.id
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

private struct DockCompositionLayout {
    struct Member: Identifiable {
        var id: DockItem
        var header: CGRect
        var body: CGRect
        var collapsed: Bool
    }

    let members: [Member]
    let dividers: [CGRect]

    init(_ composition: DockComposition, in bounds: CGRect, headerHeight: CGFloat,
         isCollapsed: (DockItem) -> Bool) {
        let horizontal = composition.axis == .horizontal
        let shown = composition.members.filter { !isCollapsed($0) }
        let positioned = horizontal ? shown : composition.members
        let reserves = horizontal ? 0 : CGFloat(positioned.count) * headerHeight
        let separatorLength = CGFloat(max(0, positioned.count - 1))
        let available = max(0, (horizontal ? bounds.width : bounds.height) - reserves - separatorLength)
        let fraction = CGFloat(composition.fraction)
        let edge: CGRectEdge = horizontal ? .minXEdge : .minYEdge
        var remainder = bounds
        var entries: [Member] = []
        var separators: [CGRect] = []
        for (index, item) in positioned.enumerated() {
            let collapsed = isCollapsed(item)
            let share: CGFloat
            if collapsed { share = 0 }
            else if shown.count <= 1 { share = 1 }
            else if item == shown.first { share = fraction }
            else { share = (1 - fraction) / CGFloat(shown.count - 1) }
            let length = horizontal ? available * share : headerHeight + available * share
            let (section, rest) = remainder.divided(atDistance: length, from: edge)
            let (heading, body) = section.divided(atDistance: headerHeight, from: .minYEdge)
            entries.append(Member(id: item, header: heading, body: body, collapsed: collapsed))
            if index < positioned.count - 1 {
                let (divider, next) = rest.divided(atDistance: 1, from: edge)
                separators.append(divider)
                remainder = next
            }
        }
        members = entries
        dividers = separators
    }
}

/// Window-wide docking gesture. One hit-tested destination and one preview:
/// the pointer's proximity to a pane edge determines the split, while the
/// title strip and the interior merge into the existing tab group.
@MainActor
@Observable
final class DockTabDragCoordinator {
    struct Source {
        let item: DockItem
        let items: [DockItem]
        let sourceGroupID: UUID
        let sourceLayout: DockNode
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
        guard let group = current.group(containing: item), !dock.hiddenGroupIDs(in: current).contains(group.id) else { return }
        sourceDock = dock
        source = Source(item: item, items: dock.commandTargets(for: item),
                        sourceGroupID: group.id, sourceLayout: current.mappingGroups { $0.selected = nil })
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
        guard let position, position.destination == group.id, position.edge == nil,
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
        guard !hidden.contains(source.sourceGroupID) else { cancel(); return }
        let hit = DockLayout(current, in: rootFrame, hiddenGroupIDs: hidden).panes.first { $0.frame.contains(location) }
        var edge: DockEdge?
        var insertIndex: Int?
        if let hit {
            let target = hit.group
            let frame = hit.frame
            edge = DockDropHitTest.edge(at: location, in: frame, headerHeight: headerHeight)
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
            destination: hit?.id, destinationFrame: hit?.frame, edge: edge, index: insertIndex
        )
    }

    func finish(project: Project) {
        defer { cancel() }
        guard let position, sourceDock === project.dock, let destination = position.destination else { return }
        let current = project.dock.root
        guard current.mappingGroups({ $0.selected = nil }) == position.source.sourceLayout else { return }
        let hidden = project.dock.hiddenGroupIDs(in: current)
        guard !hidden.contains(destination), !hidden.contains(position.source.sourceGroupID) else { return }
        project.movePanels(
            position.item, into: destination,
            edge: position.edge, index: position.index, items: position.items,
            sourceGroupID: position.source.sourceGroupID
        )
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
            let project = manager.selectedProject
            let layout = project?.dock.root ?? manager.dockLayout.root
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
                if let project, let position = dragging.position, position.destination != nil {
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
        .onChange(of: manager.selectedProjectID) {
            dragging.cancel()
            dragging.useTabFrames(for: manager.selectedProject?.dock)
        }
        .onChange(of: manager.selectedProject?.dock.hiddenGroupIDs) { dragging.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if (notification.object as? NSWindow) === manager.attachedWindow {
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
        case .plugins: "puzzlepiece.extension"
        case .tab: "terminal"
        case .filePreview: "doc.richtext"
        case .composition: "rectangle.split.1x2"
        }
    }

    var accessibilityName: String {
        switch self {
        case .files: "files"
        case .git: "git"
        case .plugins: "plugins"
        case .filePreview: "markdown-preview"
        case .tab: "tab"
        case .composition: "composition"
        }
    }

    func label(project: Project?, composition fallback: DockComposition? = nil) -> String {
        switch self {
        case .files: String(localized: "File Manager", table: "Sidebar")
        case .git: String(localized: "Git Manager", table: "Sidebar")
        case .plugins: String(localized: "Plugin Center", table: "Interface")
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
    let project: Project?
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let dragging: DockTabDragCoordinator
    @GestureState private var resizing: (id: UUID, fraction: Double)?
    @State private var hoveredTool: DockItem?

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
            let hidden = project?.dock.hiddenGroupIDs(in: node) ?? []
            let layout = DockLayout(node, in: bounds, resizing: resizing, hiddenGroupIDs: hidden)
            let visiblePanes = layout.panes
            let leftGroups = project == nil ? [] : node.sideGroups(.left)
            let rightGroups = project == nil ? [] : node.sideGroups(.right)
            let spacing = metrics.itemSpacing
            let buttonSlot = metrics.itemHeight + spacing
            let nativeReserve = manager.isFullScreen ? 0 : WindowChromeAccessor.leadingReserve
            let leftReserve = nativeReserve + (leftGroups.isEmpty ? 0 : buttonSlot)
            let rightReserve = rightGroups.isEmpty ? 0 : buttonSlot
            let tools = project.map { toolPlacements(in: layout, dock: $0.dock) } ?? []
            ZStack(alignment: .topLeading) {
                let emptyBodyID = project?.tabs.isEmpty != false ? layout.emptyProjectPaneID : nil
                // Keep folded tool views mounted, outside the visible partition,
                // so their native tree, scroll and local editing state survive.
                ForEach(layout.allPanes) { pane in
                    let visible = pane.isVisible
                    let frame = visible ? pane.frame : pane.frame.offsetBy(dx: -pane.frame.maxX - 1, dy: 0)
                    // Window-edge controls may cross a narrow split. Reserve their actual span, not a pane ID.
                    let top = visible && frame.minY == bounds.minY
                    let leading = min(frame.width, spacing + (top ? max(0, leftReserve - frame.minX) : 0))
                    let trailing = min(frame.width - leading, spacing + (top ? max(0, frame.maxX - bounds.maxX + rightReserve) : 0))
                    Group {
                        if let project {
                            DockTabGroupView(
                                group: pane.group, project: project, manager: manager,
                                git: git, dragging: dragging, leadingInset: leading, trailingInset: trailing,
                                showsProjectIdentity: pane.id == emptyBodyID,
                                isToolBodyHovered: tools.contains { $0.id == hoveredTool && $0.isVisible && $0.groupID == pane.id }
                            )
                        } else {
                            EmptyDockGroup(
                                group: pane.group, manager: manager,
                                leadingInset: leading, trailingInset: trailing,
                                showsAddProject: pane.id == emptyBodyID
                            )
                        }
                    }
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
                    .opacity(visible ? 1 : 0)
                    .allowsHitTesting(visible)
                    .disabled(!visible)
                    .accessibilityHidden(!visible)
                }
                if let project {
                    ForEach(tools) { tool in
                        RetainedDockToolSurface(isVisible: tool.isVisible) {
                            toolSurface(tool, project: project)
                        }
                            .frame(width: tool.frame.width, height: tool.frame.height)
                            .background(DockToolFocusScope(manager: manager, item: tool.id))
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
                }
                ForEach(layout.dividers) { entry in
                    divider(entry)
                        .frame(width: entry.frame.width, height: entry.frame.height)
                        .position(x: entry.frame.midX, y: entry.frame.midY)
                }
                if let drag = dragging.position,
                   let pane = visiblePanes.first(where: { $0.id == drag.destination }),
                   dragging.insertionX(in: pane.group) == nil {
                    let body = pane.frame.divided(atDistance: metrics.headerHeight, from: .minYEdge).remainder
                    dropPreview(in: body, edge: drag.edge)
                }
                if AppSettings.shared.spacesEnabled {
                    let filesFrame = project == nil
                        ? visiblePanes.first { $0.group.contains(.files) }?.frame
                        : tools.first { $0.id == .files && $0.isVisible }?.frame
                    if let frame = filesFrame {
                        SpaceSwitcher(manager: manager, availableWidth: max(0, frame.width - 2 * SpaceSwitcher.sideInset))
                            .position(x: frame.midX, y: frame.maxY - SpaceSwitcher.bottomInset - SpaceSwitcher.height / 2)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // The controls and native titlebar reserve belong to the window, not a movable pane.
            .overlay(alignment: .topLeading) {
                if nativeReserve > 0 {
                    WindowDragArea().frame(width: min(nativeReserve, bounds.width), height: metrics.headerHeight)
                }
            }
            .overlay(alignment: .topLeading) {
                if !leftGroups.isEmpty, let project {
                    sideButton(.left, project: project, collapsed: !leftGroups.isDisjoint(with: hidden))
                        .padding(.leading, nativeReserve + spacing)
                        .padding(.top, spacing)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !rightGroups.isEmpty, let project {
                    sideButton(.right, project: project, collapsed: !rightGroups.isDisjoint(with: hidden))
                        .padding(.trailing, spacing)
                        .padding(.top, spacing)
                }
            }
        }
    }

    private func toolPlacements(in layout: DockLayout, dock: DockWorkspaceModel) -> [ToolPlacement] {
        [DockItem.files, .git].compactMap { item in
            guard let pane = layout.allPanes.first(where: { $0.group.contains(item) }) else { return nil }
            let outer = pane.group.outerItem(containing: item)
            let body = pane.frame.divided(atDistance: metrics.headerHeight, from: .minYEdge).remainder
            let visible = pane.isVisible && dock.isMemberDisplayed(item, in: pane.group)
            var frame = body
            if case .composition(let id)? = outer, let composition = pane.group.composition(id: id) {
                let compositionLayout = DockCompositionLayout(composition, in: body, headerHeight: metrics.headerHeight) {
                    dock.isMemberCollapsed($0, in: id)
                }
                if let member = compositionLayout.members.first(where: { $0.id == item }), !member.collapsed {
                    frame = member.body
                }
            }
            if !visible { frame = frame.offsetBy(dx: -frame.maxX - 1, dy: 0) }
            return ToolPlacement(id: item, groupID: pane.id, frame: frame, isVisible: visible)
        }
    }

    @ViewBuilder
    private func toolSurface(_ tool: ToolPlacement, project: Project) -> some View {
        if tool.id == .files {
            ProjectFilesPanel(manager: manager, git: git)
        } else {
            ToolPanelView(manager: manager, git: git, isVisible: tool.isVisible)
                .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(
                    manager: manager,
                    destination: (projectID: project.id, groupID: tool.groupID)
                ))
        }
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

    private func sideButton(_ side: DockSide, project: Project, collapsed: Bool) -> some View {
        let title = side.toggleTitle(collapsed: collapsed)
        return ChromeIconButton(systemImage: "sidebar.\(side.rawValue)", tooltip: title,
                                shortcut: AppSettings.shared.shortcutBinding(for: side.shortcutCommand)) {
            guard manager.selectedProject === project else { return }
            manager.toggleDockSide(side)
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("bailey.dock.sidebar.\(side.rawValue)")
        .onHover { manager.attachedWindow?.isMovable = !$0 }
        .onDisappear { manager.attachedWindow?.isMovable = true }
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

/// Unbound tool slots retain the real window geometry without making a fake Project.
private struct EmptyDockGroup: View {
    @Environment(\.dockMetrics) private var metrics
    let group: DockGroup
    let manager: WorkspaceWindowModel
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let showsAddProject: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: metrics.itemSpacing) {
                ForEach(group.items, id: \.self) { item in
                    if item == .plugins || (item == .files && group.items.contains(.plugins)) {
                        HStack(spacing: 0) {
                            Button {
                                manager.selectEmptyWorkspaceTool(item)
                            } label: {
                                tabLabel(item, selected: group.selected == item)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("bailey.dock.\(item.accessibilityName)")
                            if item == .plugins {
                                ChromeIconButton(
                                    systemImage: "xmark",
                                    tooltip: String(localized: "Close Tab", table: "Interface"),
                                    fontSize: 10, fontWeight: .semibold,
                                    action: manager.closeEmptyWorkspacePluginCenter
                                )
                                .accessibilityLabel(String(localized: "Close Tab", table: "Interface"))
                            }
                        }
                        .layoutPriority(1)
                    } else {
                            tabLabel(item, selected: group.outerItem(containing: .files) == item)
                            .layoutPriority(1)
                    }
                }
                WindowDragArea().frame(maxWidth: .infinity)
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
            .frame(height: metrics.headerHeight)
            let hasFilesPanel = group.contains(.files)
            ZStack {
                if group.selected == .plugins { PluginCenterView(copyText: manager.application.copyText) }
                else if hasFilesPanel { ProjectFilesPanel(manager: manager, git: manager.git) }
                else { Color.clear }
                if showsAddProject {
                    WorkspaceEmptyState(
                        subject: .workspace(AppSettings.shared.spacesEnabled ? manager.selectedSpace : nil)
                    ) {
                        Button(String(localized: "Add Projects…", table: "Interface"), action: manager.chooseFolders)
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("bailey.emptyState.addFolder")
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(manager: manager))
    }

    private func tabLabel(_ item: DockItem, selected: Bool) -> some View {
        Label(item.label(project: nil, composition: {
            if case .composition(let id) = item { return group.composition(id: id) }
            return nil
        }()), systemImage: item.symbol)
            .font(.system(size: 11.5 * metrics.scale))
            .lineLimit(1)
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, metrics.itemSpacing)
            .frame(height: metrics.itemHeight)
            .background(selected ? Color.secondary.opacity(0.14) : .clear,
                        in: RoundedRectangle(cornerRadius: 6 * metrics.scale))
    }
}

private struct WorkspaceEmptyState<Action: View>: View {
    enum Subject {
        case workspace(WorkspaceWindowModel.Space?)
        case project(name: String, isRemote: Bool)

        var title: String {
            switch self {
            case .workspace(let space): space?.displayName ?? String(localized: "No open projects", table: "Interface")
            case .project(let name, _): name
            }
        }

        var hint: String {
            switch self {
            case .workspace: String(localized: "Drop a folder here to add it as a project.", table: "Interface")
            case .project: String(localized: "Drag a Tab Here or Open a New Tab", table: "Interface")
            }
        }
    }

    let subject: Subject
    @ViewBuilder let action: () -> Action

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 14) {
                VStack(spacing: 7) {
                    Group {
                        if case .workspace(let space?) = subject {
                            SpaceGlyph(icon: space.icon, size: 27)
                        } else {
                            let kind: TreeRowStyle.FolderKind = {
                                if case .project(_, true) = subject { return .remote }
                                return .local
                            }()
                            Image(systemName: kind.symbol(expanded: true))
                                .font(.system(size: 27, weight: .light))
                        }
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                    .padding(.bottom, 4)

                    Text(subject.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("bailey.emptyState.title")
                    Text(subject.hint)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                action()
            }
            .frame(maxWidth: 280)
            .fixedSize(horizontal: false, vertical: true)
            action()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DockTabGroupView: View {
    @Environment(\.dockMetrics) private var metrics
    private let themeChanges = Theme.changes
    let group: DockGroup
    let project: Project
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let dragging: DockTabDragCoordinator
    var leadingInset = DockMetrics.standard.itemSpacing
    var trailingInset = DockMetrics.standard.itemSpacing
    var showsProjectIdentity = false
    var isToolBodyHovered = false
    @State private var showingNewTabPicker = false
    @FocusState private var newTabPickerFocus: Bool
    @State private var isGroupHovered = false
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
        showingNewTabPicker
            || (isProjectActive && (isFocused || isGroupHovered || isToolBodyHovered
                || tabKeyboardFocused || focusedHeaderAction != nil))
    }
    // Appearance follows reactive window and Dock state; commands revalidate
    // their current target, while canFocusGroup grants native input separately.
    private var isProjectActive: Bool {
        controlActiveState == .key && manager.selectedProject === project
            && !manager.isCommandPaletteVisible && !manager.isSSHFolderPickerVisible
    }

    private var isFocused: Bool {
        isProjectActive && project.dock.activeGroupID == group.id
    }

    private var canFocusProject: () -> Bool {
        { [weak manager, weak project] in
            guard let manager, let project else { return false }
            return manager.selectedProject === project
                && manager.attachedWindow?.isKeyWindow == true && NSApp.isActive
                && !manager.workspaceInputCovered && manager.attachedWindow?.attachedSheet == nil
        }
    }

    private var canFocusGroup: () -> Bool {
        { [weak project, groupID = group.id, canFocusProject] in
            canFocusProject() && project?.dock.activeGroupID == groupID
        }
    }

    private var displayedComposition: DockComposition? {
        guard case .composition(let id)? = active else { return nil }
        return group.composition(id: id)
    }

    private var compositionBodyClick: ((CGPoint, CGSize) -> Void)? {
        guard let composition = displayedComposition else { return nil }
        return { point, size in
            guard manager.selectedProject === project, !manager.workspaceInputCovered,
                  manager.attachedWindow?.attachedSheet == nil,
                  !project.dock.hiddenGroupIDs.contains(group.id),
                  !tabKeyboardFocused, dragging.position == nil else { return }
            let layout = compositionLayout(composition, in: CGRect(origin: .zero, size: size))
            if let member = layout.members.first(where: { $0.body.contains(point) && !$0.collapsed }) {
                manager.activateDockToolFromBodyClick(member.id, in: project)
            }
        }
    }

    private func focusGroup() {
        guard manager.selectedProject === project, !manager.workspaceInputCovered,
              manager.attachedWindow?.attachedSheet == nil,
              !project.dock.hiddenGroupIDs.contains(group.id) else { return }
        project.dock.activate(group.id)
        if case .tab(let id)? = project.dock.root.group(id: group.id)?.selected,
           project.selectedTabID != id {
            project.selectTab(id, extending: .preserve)
        }
    }

    var body: some View {
        let _ = themeChanges.revision
        VStack(spacing: 0) {
            header
                .frame(height: metrics.headerHeight)
                .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(
                    manager: manager,
                    destination: (projectID: project.id, groupID: group.id)
                ))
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
            groupID: group.id, headerHeight: metrics.headerHeight,
            isActive: isFocused,
            focusesEmptySpace: active?.tabID == nil && displayedComposition == nil,
            canFocus: { canFocusGroup() && dragging.position == nil && !tabKeyboardFocused },
            onFocused: { if dragging.position == nil && !tabKeyboardFocused { focusGroup() } },
            onPrimaryClick: {
                manager.cancelDockToolFocusRequest()
                if !manager.workspaceInputCovered { project.dock.clearContextTarget() }
            },
            onBodyClick: compositionBodyClick
        ).id(project.id))
        .contentShape(Rectangle())
        .onHover { isGroupHovered = $0 }
        .onChange(of: project.id) {
            showingNewTabPicker = false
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
            let minimumTabWidth = group.items.isEmpty ? 0 : TabItemChrome.minimumWidth(for: metrics)
            let comparison = displayedComparison
            // A narrow pane gives the scrollable tab first claim on the available width.
            let fitsAdd = available >= minimumTabWidth + buttonSlot
            let fitsDiff = comparison != nil && available >= minimumTabWidth + 2 * buttonSlot
            let actionsWidth = (fitsAdd ? buttonSlot : 0) + (fitsDiff ? buttonSlot : 0)
            let maxTabWidth = available - actionsWidth
            let tabWidth = group.items.isEmpty ? 0
                : tabStripContentWidth == 0 ? maxTabWidth : min(tabStripContentWidth, maxTabWidth)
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
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, trailingInset)
            .frame(height: geometry.size.height)
        }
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
        guard case .tab(let id)? = active else { return nil }
        return project.tabs.first { $0.id == id }
    }

    private var displayedComparison: (UUID, DiffTab)? {
        guard let tab = displayedHeaderTab, case .diff(let diff) = tab.content, diff.canChangeLayout else { return nil }
        return (tab.id, diff)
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
                  manager.selectedProject === project, !manager.isCommandPaletteVisible,
                  !manager.isSSHFolderPickerVisible,
                  project.dock.root.group(id: group.id)?.selected == .tab(tabID),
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
        ) { showingNewTabPicker.toggle() }
        .accessibilityLabel(String(localized: "New Tab", table: "Interface"))
        .accessibilityIdentifier("bailey.dock.newTab")
        .popover(isPresented: $showingNewTabPicker, arrowEdge: .bottom) {
            newTabPicker { showingNewTabPicker = false }
        }
    }

    private var canUseNewTabPicker: Bool {
        manager.acceptsDockDestination((projectID: project.id, groupID: group.id))
            && !project.dock.hiddenGroupIDs.contains(group.id)
    }

    private func newTabPicker(dismiss: @escaping () -> Void) -> some View {
        VStack(spacing: 2) {
            newTabChoice(String(localized: "Open File…", table: "Interface"),
                         symbol: "doc", command: .openFile, dismiss: dismiss) {
                manager.chooseFiles(inGroup: (projectID: project.id, groupID: group.id))
            }
            newItemButton(isDirectory: false, dismiss: dismiss)
            newItemButton(isDirectory: true, dismiss: dismiss)
            newTabChoice(String(localized: "New Terminal", table: "Interface"),
                         symbol: "terminal", command: .newTerminal, dismiss: dismiss) {
                project.newSession(inGroup: group.id)
            }
            let tools = manager.dockLayout.availableTools
            if !tools.isEmpty { Divider() }
            ForEach(tools, id: \.self) { item in
                newTabChoice(item.label(project: project), symbol: item.symbol, dismiss: dismiss) {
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
        .onExitCommand(perform: dismiss)
    }

    private func newTabChoice(_ title: String, symbol: String, command: ShortcutCommand? = nil,
                              dismiss: @escaping () -> Void, action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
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

    private func newItemButton(isDirectory: Bool, dismiss: @escaping () -> Void) -> some View {
        newTabChoice(
            isDirectory ? String(localized: "New Folder…", table: "Sidebar")
                : String(localized: "New File…", table: "Sidebar"),
            symbol: isDirectory ? "folder.badge.plus" : "doc.badge.plus",
            command: isDirectory ? .newFolder : .newFile, dismiss: dismiss
        ) {
            Task {
                guard canUseNewTabPicker else { return }
                if isDirectory { await manager.newFolder() }
                else { await manager.newFile() }
            }
        }
    }

    private var emptyNewTabButton: some View {
        DockEmptyNewTabButton { dismiss in newTabPicker(dismiss: dismiss) }
    }

    private struct TabReference {
        weak var tab: PaneTab?
    }

    private func tabStrip(maxWidth: CGFloat) -> some View {
        // SwiftUI can retain its last ForEach and button closures after removal.
        // The project's array, not a captured strip lookup, owns the tabs.
        let tabsByID = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, TabReference(tab: $0)) })
        let selectedItems = Set(project.dock.selection(in: group.id))
        let workTabs = group.items.filter { $0.tabID != nil }.count
        let unselectedWorkTabs = group.items.filter { $0.tabID != nil && !selectedItems.contains($0) }.count
        let draggedItems = Set(dragging.position?.items ?? [])
        return ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: metrics.itemSpacing) {
                    ForEach(group.items, id: \.self) { item in
                        let mounted = mountedTabItems.contains(item)
                        let selected = selectedItems.contains(item)
                        tab(item, paneTab: item.tabID.flatMap { tabsByID[$0]?.tab },
                            isSelected: selected, isMounted: mounted,
                            closesSelection: selected && selectedItems.count > 1,
                            hasOtherWorkTabs: selected ? unselectedWorkTabs > 0 : workTabs > 1)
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
                                                  manager.selectedProject === project,
                                                  project.dock.group(containing: item)?.id == group.id else { return }
                                            dragging.setTabFrame(measured.frame, for: item, in: group.id, dock: project.dock)
                                        }
                                        .onDisappear {
                                            if manager.selectedProject === project {
                                                dragging.setTabFrame(nil, for: item, in: group.id, dock: project.dock)
                                            }
                                        }
                                }
                            }
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                                    .updating($isTabDragging) { _, active, _ in active = true }
                                    .onChanged { value in
                                        guard manager.selectedProject === project else { return }
                                        if dragGestureItem != item {
                                            dragGestureItem = item
                                            dragging.begin(item, dock: project.dock)
                                        }
                                        dragging.update(item, at: value.location, dock: project.dock)
                                        if dragging.position != nil { NSCursor.closedHand.set() }
                                    }
                                    .onEnded { value in
                                        if manager.selectedProject === project, dragGestureItem == item {
                                            dragging.update(item, at: value.location, dock: project.dock)
                                            dragging.finish(project: project)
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
                     closesSelection: Bool, hasOtherWorkTabs: Bool) -> some View {
        let paneID = paneTab?.id
        return Group {
            if let paneTab, let paneID {
                PaneTabItem(
                    tab: paneTab, isDisplayed: active == item, isBrowsing: group.browsingTabID == paneID,
                    isSelected: isSelected,
                    isKeyboardFocused: tabKeyboardFocused && tabCursor == item, isPaneFocused: isFocused,
                    isContextTarget: project.dock.contextTarget == item, mountsTooltip: isMounted,
                    close: project.isClosingPanels ? nil : { close(item) },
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
                    isContextTarget: project.dock.contextTarget == item,
                    close: project.isClosingPanels ? nil : { close(item) },
                    closeTitle: Self.tabCloseTitle(closesSelection: closesSelection),
                    accessibilityID: "bailey.dock.\(item.accessibilityName)",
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
                            toolTabCloseButton(item, closesSelection: closesSelection)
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
                            && project.dock.activeGroup?.selected != .filePreview(id))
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

    private func contentPathActions(for tab: PaneTab) -> FocusedPathActions? {
        switch tab.content {
        case .file(let file):
            return FocusedPathActions.file(file, in: project, isValid: canFocusGroup)
        case .diff(let diff) where diff.source == .worktree || diff.source == .staged:
            let id = tab.id
            return .worktree(in: project) {
                guard canFocusGroup(), let path = diffMenuPath(id: id) else { return [] }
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
        guard case .diff(let diff)? = currentMenuTab(id)?.content,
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
        guard manager.selectedProject === project else { return }
        tabCursor = item
        if case .tab(let id) = item { project.selectTab(id, extending: change) }
        else {
            let wasActive = project.dock.activeGroup?.id == group.id
                && project.dock.activeGroup?.selected == item
            project.dock.select(item, extending: change, preferred: project.tabsByRecency.map { .tab($0.id) })
            if case .composition = item, !wasActive, project.dock.activeGroup?.selected == item {
                manager.requestDockToolFocus(in: project)
            }
        }
    }

    private func handleTabKey(_ event: NSEvent) -> Bool {
        guard manager.selectedProject === project,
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
        manager.selectedProject === project && project.dock.root.group(id: group.id)?.items.contains(item) == true
            && manager.attachedWindow?.isKeyWindow == true
    }

    private func currentMenuTab(_ id: UUID) -> PaneTab? {
        guard isValidMenuTarget(.tab(id)) else { return nil }
        return project.tabs.first { $0.id == id }
    }

    private func focusedFileMenuTab(_ id: UUID) -> PaneTab? {
        guard manager.selectedProject === project,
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
        .disabled(project.isClosingPanels)
    }

    @ViewBuilder
    private func compositionMenu(for item: DockItem) -> some View {
        if case .composition(let id) = item, let composition = group.composition(id: id) {
            ForEach(composition.members, id: \.self) { member in
                detachButton(member, from: id)
            }
            Button(String(localized: "Disband Panel Group", table: "Sidebar")) {
                guard isValidMenuTarget(item) else { return }
                _ = project.dock.disband(id)
            }
            Divider()
        } else if item == .files || item == .git {
            let partner: DockItem = item == .files ? .git : .files
            if project.dock.canCompose(item, with: partner) {
                let title = partner.label(project: project)
                Button(String(localized: "Embed Vertically with \(title)", table: "Sidebar")) {
                    guard isValidMenuTarget(item) else { return }
                    let previousMember = project.dock.activeMember
                    if project.dock.compose(item, with: partner, axis: .vertical),
                       project.dock.activeMember != previousMember {
                        manager.requestDockToolFocus(in: project)
                    }
                }
                Divider()
            }
        }
    }

    private func detachButton(_ member: DockItem, from compositionID: UUID) -> some View {
        let title = member.label(project: project)
        return Button(String(localized: "Detach \(title)", table: "Sidebar")) {
            guard isValidMenuTarget(.composition(compositionID)) else { return }
            _ = project.dock.detach(member, from: compositionID)
        }
    }

    private func compositionLayout(_ composition: DockComposition, in bounds: CGRect) -> DockCompositionLayout {
        DockCompositionLayout(composition, in: bounds, headerHeight: metrics.headerHeight) {
            project.dock.isMemberCollapsed($0, in: composition.id)
        }
    }

    private func compositionChrome(_ composition: DockComposition) -> some View {
        GeometryReader { geometry in
            let layout = compositionLayout(composition, in: CGRect(origin: .zero, size: geometry.size))
            ZStack(alignment: .topLeading) {
                ForEach(layout.members) { section in
                    let title = section.id.label(project: project)
                    Button {
                        guard isValidMenuTarget(.composition(composition.id)) else { return }
                        _ = manager.setDockMemberCollapsed(section.id, in: composition.id,
                                                          collapsed: !section.collapsed, project: project)
                    } label: {
                        HStack(spacing: metrics.itemSpacing) {
                            Image(systemName: section.collapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 8 * metrics.scale, weight: .semibold))
                            Label(title, systemImage: section.id.symbol)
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
                    .accessibilityIdentifier("bailey.dock.composition.member.\(section.id.accessibilityName)")
                    .contextMenu { detachButton(section.id, from: composition.id) }
                    .frame(width: section.header.width, height: section.header.height)
                    .position(x: section.header.midX, y: section.header.midY)
                }
                ForEach(layout.dividers.indices, id: \.self) { index in
                    let frame = layout.dividers[index]
                    Rectangle()
                        .fill(Color(nsColor: Theme.divider))
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch active {
        case .files, .git:
            Color.clear
        case .composition(let id):
            if let composition = group.composition(id: id) { compositionChrome(composition) }
        case .plugins:
            PluginCenterView(copyText: manager.application.copyText)
        case .tab(let id), .filePreview(let id):
            if let tab = project.tabs.first(where: { $0.id == id }) {
                let origin: DockItem = active == .filePreview(id) ? .filePreview(id) : .tab(id)
                PanelContentView(
                    tab: tab,
                    isFocused: isFocused,
                    canFocus: canFocusGroup,
                    onFocused: focusGroup,
                    onNewBrowserTab: {
                        guard manager.selectedProject === project else { return }
                        manager.newBrowserTab(initialURL: $0)
                    },
                    onNewFileTab: {
                        guard manager.selectedProject === project,
                              project.dock.root.group(id: group.id)?.selected == .tab(id)
                        else { return }
                        project.openLocalFile($0, inGroup: group.id)
                    },
                    presentationWindow: { [weak manager] in manager?.attachedWindow },
                    resourceDirectory: resourceDirectory(for: tab),
                    rendersOnlyPreview: active == .filePreview(id),
                    pdfPaneHost: pdfPaneHost,
                    onMarkdownLink: { [weak project, canFocusProject, groupID = group.id] file, url in
                        guard let project else { return false }
                        return await project.openMarkdownLink(url, from: file, origin: origin, in: groupID,
                                                       isCurrent: canFocusProject)
                    },
                    onPDFLink: { [weak project, canFocusGroup, groupID = group.id] file, url in
                        guard let project, canFocusGroup(),
                              project.dock.root.group(id: groupID)?.selected == .tab(id),
                              let tab = project.tabs.first(where: { $0.id == id }),
                              case .file(let current) = tab.content, current === file else { return }
                        _ = project.openWebLink(url)
                    },
                    onRevealFileSource: {
                        guard manager.selectedProject === project,
                              project.tabs.contains(where: { $0.id == id }) else { return }
                        project.dock.select(.tab(id))
                    },
                    onFileHistory: { [weak project, weak manager, groupID = group.id] file in
                        guard let project, let manager,
                              project.dock.root.group(id: groupID)?.selected == .tab(id),
                              let current = project.tabs.first(where: { $0.id == id }),
                              case .file(let live) = current.content, live === file,
                              file.workspaceIdentity == project.workspaceIdentity else { return }
                        manager.showFileHistory(path: file.path, in: project, target: project.panelContext.identity,
                                                tabID: id)
                    },
                    onDiffHunk: hunkAction(for: tab),
                    onExternalFilesDropped: { FinderWindowDrop.receive(
                        $0, preferred: manager,
                        destination: (projectID: project.id, groupID: group.id)
                    ) }
                )
                .focusedValue(\.baileyPathActions, contentPathActions(for: tab))
                .id(tab.id)
            }
        case nil:
            emptyGroup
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
            manager.attachedWindow === window && manager.selectedProject === project
                && project.dock.root.group(id: group.id)?.selected == .tab(tabID)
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
                    current() && canFocusProject() && !git.isBusy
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

    private var emptyGroup: some View {
        Group {
            if showsProjectIdentity {
                WorkspaceEmptyState(subject: .project(name: project.name, isRemote: project.sshHost != nil)) {
                    emptyNewTabButton
                }
            } else {
                VStack(spacing: 10) {
                    Text(String(localized: "Drag a Tab Here or Open a New Tab", table: "Interface"))
                        .foregroundStyle(.secondary)
                    emptyNewTabButton
                }
                .font(.system(size: 12 * metrics.scale))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(
            manager: manager,
            destination: (projectID: project.id, groupID: group.id)
        ))
    }

    private func resourceDirectory(for tab: PaneTab) -> String? {
        guard case .file(let file) = tab.content,
              file.workspaceIdentity == project.workspaceIdentity else { return nil }
        return project.customDirectory
    }

    @ViewBuilder
    private func projectTabMenu(_ tab: PaneTab, closesSelection: Bool, hasOtherWorkTabs: Bool) -> some View {
        let settings = AppSettings.shared
        let tabID = tab.id
        let previewToggle = project.filePreviewToggle(for: tab)
        let hasActiveDocument = previewToggle != nil && isProjectActive && project.focusedTab?.id == tabID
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
        if case .file(let file) = tab.content, file.workspaceIdentity == project.workspaceIdentity {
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
            Button(String(localized: "Reveal in File Manager", table: "Interface")) {
                guard currentMenuTab(tabID) != nil else { return }
                manager.revealFileInFileManager(tabID: tabID, in: project)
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
                Button(String(localized: "Reveal in File Manager", table: "Interface")) {
                    guard let path = diffMenuPath(id: tabID) else { return }
                    guard case .diff(let current)? = currentMenuTab(tabID)?.content else { return }
                    manager.revealFileInFileManager(path: path, workspace: current.workspaceIdentity, in: project) {
                        diffMenuPath(id: tabID) == path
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
            Button(String(localized: "Close Other Tabs", table: "Interface")) {
                guard currentMenuTab(tabID) != nil else { return }
                project.closeOthers(.tab(tabID))
            }
            .disabled(project.isClosingPanels || !hasOtherWorkTabs)
        }
    }

}

/// Each empty-state layout owns its actual anchor's presentation.
private struct DockEmptyNewTabButton<Picker: View>: View {
    @State private var isPresented = false
    @ViewBuilder let picker: (@escaping () -> Void) -> Picker

    var body: some View {
        Button(String(localized: "New Tab", table: "Interface")) { isPresented = true }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("bailey.emptyState.newTab")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                picker { isPresented = false }
            }
    }
}

private struct DockGroupFocusReader: NSViewRepresentable {
    let groupID: UUID
    let headerHeight: CGFloat
    let isActive: Bool
    let focusesEmptySpace: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let onPrimaryClick: () -> Void
    let onBodyClick: ((CGPoint, CGSize) -> Void)?

    func makeNSView(context: Context) -> DockGroupFocusView {
        DockGroupFocusView(groupID: groupID)
    }

    func updateNSView(_ view: DockGroupFocusView, context: Context) {
        view.headerHeight = headerHeight
        view.canFocus = canFocus
        view.onFocused = onFocused
        view.onPrimaryClick = onPrimaryClick
        view.onBodyClick = onBodyClick
        let becameActive = isActive && !view.isActive
        view.isActive = isActive
        view.focusesEmptySpace = focusesEmptySpace
        if becameActive && focusesEmptySpace { view.requestFocusAfterClick() }
    }

    static func dismantleNSView(_ view: DockGroupFocusView, coordinator: ()) {
        view.stopMonitoring()
        view.onFocused = nil
        view.onPrimaryClick = nil
        view.onBodyClick = nil
        view.canFocus = nil
    }
}

private struct DockToolFocusScope: NSViewRepresentable {
    let manager: WorkspaceWindowModel
    let item: DockItem

    func makeNSView(context: Context) -> ScopeView { ScopeView() }

    func updateNSView(_ view: ScopeView, context: Context) {
        view.manager = manager
        view.item = item
        view.register()
    }

    final class ScopeView: NSView {
        weak var manager: WorkspaceWindowModel?
        var item: DockItem?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            register()
        }

        func register() {
            guard let item, let window, manager?.attachedWindow === window else { return }
            manager?.registerDockToolFocusScope(self, for: item)
        }
    }
}

final class DockGroupFocusView: NSView {
    let groupID: UUID
    var headerHeight = DockMetrics.standard.headerHeight
    var isActive = false
    var focusesEmptySpace = true
    var canFocus: (() -> Bool)?
    var onFocused: (() -> Void)?
    var onPrimaryClick: (() -> Void)?
    var onBodyClick: ((CGPoint, CGSize) -> Void)?
    private var monitor: Any?
    private var leftMousePressedHere = false

    init(groupID: UUID) {
        self.groupID = groupID
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocused?() }
        return became
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopMonitoring()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, let window = self.window, event.window === window,
                  !self.isHiddenOrHasHiddenAncestor else { return event }
            if event.type == .rightMouseDown ||
               (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
                self.leftMousePressedHere = false
            } else if event.type == .leftMouseDown {
                self.leftMousePressedHere = self.bounds.contains(
                    self.convert(event.locationInWindow, from: nil))
            } else if event.type == .keyDown {
                if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                   self.containsResponder(window.firstResponder) { self.onFocused?() }
            } else {
                if event.type == .leftMouseUp {
                    let pressedHere = self.leftMousePressedHere
                    self.leftMousePressedHere = false
                    guard pressedHere else { return event }
                }
                if self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                    self.onPrimaryClick?()
                    let location = self.convert(event.locationInWindow, from: nil)
                    guard location.y < self.bounds.maxY - self.headerHeight else { return event }
                    if let onBodyClick = self.onBodyClick {
                        let bodyHeight = self.bounds.height - self.headerHeight
                        let point = CGPoint(x: location.x - self.bounds.minX,
                                            y: self.bounds.maxY - location.y - self.headerHeight)
                        onBodyClick(point, CGSize(width: self.bounds.width, height: bodyHeight))
                    } else {
                        self.onFocused?()
                        if self.focusesEmptySpace { self.requestFocusAfterClick() }
                    }
                }
            }
            return event
        }
        if isActive && focusesEmptySpace { requestFocusAfterClick() }
    }

    override func viewWillStartLiveResize() {
        // AppKit owns this press through mouse-up; it was not a Dock click.
        leftMousePressedHere = false
        super.viewWillStartLiveResize()
    }

    func stopMonitoring() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        leftMousePressedHere = false
    }

    func requestFocusAfterClick() {
        // Allow the clicked native control to become first responder before
        // empty space in a tool pane can release the previous editor.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, self.focusesEmptySpace else { return }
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

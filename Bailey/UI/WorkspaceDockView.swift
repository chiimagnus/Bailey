import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The same partition is used to lay out panes and to locate a drop.
struct DockLayout {
    struct Pane: Identifiable {
        let group: DockGroup
        let frame: CGRect
        var id: UUID { group.id }
    }

    struct Divider: Identifiable {
        let split: DockSplit
        let frame: CGRect
        let available: CGFloat
        var id: UUID { split.id }
    }

    private(set) var panes: [Pane] = []
    private(set) var dividers: [Divider] = []

    init(_ node: DockNode, in bounds: CGRect, resizing: (id: UUID, fraction: Double)? = nil,
         hiddenGroupIDs: Set<UUID> = []) {
        append(node, in: bounds, original: bounds, resizing: resizing, hidden: hiddenGroupIDs)
    }

    var emptyProjectPaneID: UUID? {
        (panes.first { $0.group.items.isEmpty }
            ?? panes.first { !$0.group.items.contains(.projects) }
            ?? panes.first)?.id
    }

    private static func partition(_ bounds: CGRect, horizontal: Bool, firstLength: CGFloat)
        -> (first: CGRect, divider: CGRect, second: CGRect) {
        if horizontal {
            let first = CGRect(x: bounds.minX, y: bounds.minY, width: firstLength, height: bounds.height)
            let divider = CGRect(x: first.maxX, y: bounds.minY, width: 1, height: bounds.height)
            let second = CGRect(x: divider.maxX, y: bounds.minY, width: max(0, bounds.maxX - divider.maxX), height: bounds.height)
            return (first, divider, second)
        }
        let first = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: firstLength)
        let divider = CGRect(x: bounds.minX, y: first.maxY, width: bounds.width, height: 1)
        let second = CGRect(x: bounds.minX, y: divider.maxY, width: bounds.width, height: max(0, bounds.maxY - divider.maxY))
        return (first, divider, second)
    }

    private mutating func append(_ node: DockNode, in bounds: CGRect, original: CGRect,
                                 resizing: (id: UUID, fraction: Double)?, hidden: Set<UUID>) {
        switch node {
        case .group(let group):
            if !hidden.contains(group.id) { panes.append(Pane(group: group, frame: bounds)) }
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
                    if !firstHidden { append(split.first, in: bounds, original: full.first, resizing: resizing, hidden: hidden) }
                    if !secondHidden { append(split.second, in: bounds, original: full.second, resizing: resizing, hidden: hidden) }
                    return
                }
            }
            // Give reclaimed width to work content, not the opposite tool side.
            // A preserved tool width is still driven by its original split ratio.
            let preservesFirst = horizontal && !hidden.isEmpty && split.first.isToolRegion && !split.second.isToolRegion
            let preservesSecond = horizontal && !hidden.isEmpty && split.second.isToolRegion && !split.first.isToolRegion
            let length = preservesFirst ? min(available, originalLength)
                : preservesSecond ? max(0, available - (originalAvailable - originalLength)) : available * fraction
            let visible = hidden.isEmpty ? full : Self.partition(bounds, horizontal: horizontal, firstLength: length)
            append(split.first, in: visible.first, original: full.first, resizing: resizing, hidden: hidden)
            dividers.append(Divider(split: split, frame: visible.divider,
                                    available: preservesFirst || preservesSecond ? originalAvailable : available))
            append(split.second, in: visible.second, original: full.second, resizing: resizing, hidden: hidden)
        }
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
        guard let group = current.group(containing: item), !dock.hiddenGroupIDs.contains(group.id) else { return }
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
              position.location.y >= frame.minY, position.location.y < frame.minY + DockMetrics.headerHeight,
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
        let hidden = dock.hiddenGroupIDs
        guard !hidden.contains(source.sourceGroupID) else { cancel(); return }
        let hit = DockLayout(current, in: rootFrame, hiddenGroupIDs: hidden).panes.first { $0.frame.contains(location) }
        var edge: DockEdge?
        var insertIndex: Int?
        if let hit {
            let target = hit.group
            let frame = hit.frame
            edge = DockDropHitTest.edge(at: location, in: frame)
            if edge == nil {
                if location.y < frame.minY + DockMetrics.headerHeight {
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
        guard let position, sourceDock === project.dock, project.dock.root.mappingGroups({ $0.selected = nil }) == position.source.sourceLayout,
              let destination = position.destination,
              !project.dock.hiddenGroupIDs.contains(destination),
              !project.dock.hiddenGroupIDs.contains(position.source.sourceGroupID) else { return }
        project.movePanels(
            position.item, into: destination,
            edge: position.edge, index: position.index, items: position.items,
            sourceGroupID: position.source.sourceGroupID
        )
    }
}

struct WorkspaceDockView: View {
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
                    HStack(spacing: 6) {
                        Image(systemName: position.item.symbol)
                        Text(position.item.label(project: project))
                            .lineLimit(1)
                        if position.items.count > 1 { Text(verbatim: "+\(position.items.count - 1)") }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 11)
                    .frame(height: 27)
                    .foregroundStyle(Color.primary)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: Theme.background))
                            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 6)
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
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
            dragging.setRootFrame($0)
        }
    }
}

extension DockItem {
    var symbol: String {
        switch self {
        case .projects: "square.grid.2x2"
        case .files: "folder"
        case .git: "arrow.triangle.branch"
        case .tab: "terminal"
        case .filePreview: "doc.richtext"
        }
    }

    var accessibilityName: String {
        switch self {
        case .projects: "projects"
        case .files: "files"
        case .git: "git"
        case .filePreview: "markdown-preview"
        case .tab: "tab"
        }
    }

    func label(project: Project?) -> String {
        switch self {
        case .projects: String(localized: "Projects", table: "Interface")
        case .files: String(localized: "File Manager", table: "Sidebar")
        case .git: String(localized: "Git Manager", table: "Sidebar")
        case .tab(let id): project?.tabs.first { $0.id == id }?.displayTitle ?? String(localized: "Tab", table: "Workspace")
        case .filePreview: String(localized: "Preview", table: "Editor")
        }
    }
}

/// A group keeps its SwiftUI identity when a neighboring split is inserted
/// or collapsed. Only its rectangle changes.
private struct DockTreeView: View {
    private let themeChanges = Theme.changes
    let node: DockNode
    let project: Project?
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let dragging: DockTabDragCoordinator
    @GestureState private var resizing: (id: UUID, fraction: Double)?

    var body: some View {
        let _ = themeChanges.revision
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let hidden = project?.dock.hiddenGroupIDs ?? []
            let fullLayout = DockLayout(node, in: bounds, resizing: resizing)
            let layout = hidden.isEmpty ? fullLayout : DockLayout(node, in: bounds, resizing: resizing, hiddenGroupIDs: hidden)
            let frames = Dictionary(uniqueKeysWithValues: layout.panes.map { ($0.id, $0.frame) })
            let topRight = layout.panes.filter { $0.frame.minY == bounds.minY }.max { $0.frame.maxX < $1.frame.maxX }?.id
            let hasLeftSide = project != nil && !node.sideGroups(.left).isEmpty
            let hasRightSide = project != nil && !node.sideGroups(.right).isEmpty
            ZStack(alignment: .topLeading) {
                let emptyBodyID = project == nil ? layout.emptyProjectPaneID : nil
                // Keep folded tool views mounted, outside the visible partition,
                // so their native tree, scroll and local editing state survive.
                ForEach(fullLayout.panes) { pane in
                    let visible = frames[pane.id] != nil
                    let frame = frames[pane.id] ?? CGRect(x: -pane.frame.width - 1, y: pane.frame.minY,
                                                          width: pane.frame.width, height: pane.frame.height)
                    Group {
                        if let project {
                            DockTabGroupView(
                                group: pane.group, project: project, manager: manager,
                                git: git, dragging: dragging, isTopLeft: pane.id == layout.panes.first?.id,
                                showsLeftSideButton: hasLeftSide && pane.id == layout.panes.first?.id,
                                showsRightSideButton: hasRightSide && pane.id == topRight
                            )
                        } else {
                            EmptyDockGroup(
                                group: pane.group, manager: manager,
                                isTopLeft: pane.id == layout.panes.first?.id,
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
                ForEach(layout.dividers) { entry in
                    divider(entry)
                        .frame(width: entry.frame.width, height: entry.frame.height)
                        .position(x: entry.frame.midX, y: entry.frame.midY)
                }
                if AppSettings.shared.spacesEnabled,
                   let pane = layout.panes.first(where: {
                       project == nil ? $0.group.items.contains(.projects) : $0.group.selected == .projects
                   }) {
                    SpaceSwitcher(manager: manager, availableWidth: max(0, pane.frame.width - 2 * SpaceSwitcher.sideInset))
                        .position(x: pane.frame.midX, y: pane.frame.maxY - SpaceSwitcher.bottomInset - SpaceSwitcher.height / 2)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // The controls belong to the window edge, not a pane that may
            // move away. Their slots are reserved within the existing headers.
            .overlay(alignment: .topLeading) {
                if hasLeftSide, let project {
                    sideButton(.left, project: project)
                        .padding(.leading, (manager.isFullScreen ? 0 : WindowChromeAccessor.leadingReserve) + 4)
                        .padding(.top, (DockMetrics.headerHeight - 22) / 2)
                }
            }
            .overlay(alignment: .topTrailing) {
                if hasRightSide, let project {
                    sideButton(.right, project: project)
                        .padding(.trailing, 8)
                        .padding(.top, (DockMetrics.headerHeight - 22) / 2)
                }
            }
        }
    }

    private func sideButton(_ side: DockSide, project: Project) -> some View {
        let groups = project.dock.root.sideGroups(side)
        let collapsed = !groups.isDisjoint(with: project.dock.hiddenGroupIDs)
        let title = switch (side, collapsed) {
        case (.left, true): String(localized: "Show Left Panels", table: "Interface")
        case (.left, false): String(localized: "Hide Left Panels", table: "Interface")
        case (.right, true): String(localized: "Show Right Panels", table: "Interface")
        case (.right, false): String(localized: "Hide Right Panels", table: "Interface")
        }
        return ChromeIconButton(systemImage: "sidebar.\(side.rawValue)", tooltip: title, iconSize: 14) {
            guard manager.selectedProject === project else { return }
            if !collapsed, let active = project.dock.activeGroupID, groups.contains(active),
               let window = manager.attachedWindow, !window.makeFirstResponder(nil) { return }
            dragging.cancel()
            project.dock.toggleSide(side)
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

/// Unbound tool slots retain the real window geometry without making a fake Project.
private struct EmptyDockGroup: View {
    let group: DockGroup
    let manager: WorkspaceWindowModel
    let isTopLeft: Bool
    let showsAddProject: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                if isTopLeft && !manager.isFullScreen {
                    WindowDragArea().frame(width: WindowChromeAccessor.leadingReserve)
                }
                ForEach(group.items, id: \.self) { item in
                    Label(item.label(project: nil), systemImage: item.symbol)
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                        .foregroundStyle(item == .projects ? .primary : .secondary)
                        .padding(4)
                        .background(item == .projects ? Color.secondary.opacity(0.14) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .layoutPriority(1)
                }
                WindowDragArea().frame(maxWidth: .infinity)
            }
            .frame(height: DockMetrics.headerHeight)
            let hasProjectsPanel = group.items.contains(.projects)
            ZStack {
                if hasProjectsPanel { ProjectsPanelView(manager: manager) }
                else { Color.clear }
                if showsAddProject {
                    WorkspaceEmptyState(
                        space: AppSettings.shared.spacesEnabled ? manager.selectedSpace : nil,
                        addProject: manager.chooseFolders
                    )
                }
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(manager: manager))
    }
}

private struct WorkspaceEmptyState: View {
    let space: WorkspaceWindowModel.Space?
    let addProject: () -> Void

    private var addButton: some View {
        Button(String(localized: "Add Projects…", table: "Interface"), action: addProject)
            .buttonStyle(.bordered)
            .accessibilityIdentifier("bailey.emptyState.addFolder")
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 14) {
                VStack(spacing: 7) {
                    Group {
                        if let space {
                            SpaceGlyph(icon: space.icon, size: 27)
                        } else {
                            Image(systemName: "folder")
                                .font(.system(size: 27, weight: .light))
                        }
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                    .padding(.bottom, 4)

                    Text(space?.displayName ?? String(localized: "No open projects", table: "Interface"))
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("bailey.emptyState.title")
                    Text("Drop a folder here to add it as a project.", tableName: "Interface")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                addButton
            }
            .frame(maxWidth: 280)
            .fixedSize(horizontal: false, vertical: true)
            addButton
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct DockTabGroupView: View {
    private let themeChanges = Theme.changes
    let group: DockGroup
    let project: Project
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let dragging: DockTabDragCoordinator
    var isTopLeft = false
    var showsLeftSideButton = false
    var showsRightSideButton = false
    @State private var showingPanelPicker = false
    @FocusState private var panelPickerFocus: Bool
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

    private enum HeaderAction: Hashable { case addPanel, diffLayout }

    private nonisolated struct TabFrame: Equatable, Sendable {
        let projectID: UUID
        let frame: CGRect?
    }

    private var active: DockItem? { group.selected }

    private var showsHeaderActions: Bool {
        showingPanelPicker
            || (isProjectActive && (isFocused || isGroupHovered || tabKeyboardFocused || focusedHeaderAction != nil))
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
                && !manager.isCommandPaletteVisible && !manager.isSSHFolderPickerVisible
                && manager.attachedWindow?.attachedSheet == nil
        }
    }

    private var canFocusGroup: () -> Bool {
        { [weak project, groupID = group.id, canFocusProject] in
            canFocusProject() && project?.dock.activeGroupID == groupID
        }
    }

    private func focusGroup() {
        guard manager.selectedProject === project, !manager.isCommandPaletteVisible,
              !manager.isSSHFolderPickerVisible, manager.attachedWindow?.attachedSheet == nil,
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
                .frame(height: DockMetrics.headerHeight)
                .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(
                    manager: manager,
                    destination: (projectID: project.id, groupID: group.id)
                ))
                .overlay {
                    GeometryReader { geometry in
                        if let x = dragging.insertionX(in: group) {
                            Capsule()
                                .fill(Color(nsColor: Theme.accent))
                                .frame(width: 2, height: 19)
                                .shadow(color: Color(nsColor: Theme.accent).opacity(0.6), radius: 3)
                                .position(x: x - geometry.frame(in: .global).minX, y: DockMetrics.headerHeight / 2)
                                .allowsHitTesting(false)
                        }
                    }
                }
                .zIndex(1)
            ZStack {
                content
                dropPreview
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DockGroupFocusReader(
            groupID: group.id,
            isActive: isFocused,
            focusesEmptySpace: active?.tabID == nil,
            canFocus: { canFocusGroup() && dragging.position == nil && !tabKeyboardFocused },
            onFocused: { if dragging.position == nil && !tabKeyboardFocused { focusGroup() } },
            onPrimaryClick: { project.dock.clearContextTarget() }
        ).id(project.id))
        .contentShape(Rectangle())
        .onHover { isGroupHovered = $0 }
        .onChange(of: project.id) {
            showingPanelPicker = false
            focusedHeaderAction = nil
            markdownOutlineTab = nil
            dragGestureItem = nil
            tabCursor = tabKeyboardFocused ? active : nil
        }
    }

    private var header: some View {
        GeometryReader { geometry in
            let comparison = displayedComparison
            let layoutButtonWidth: CGFloat = comparison == nil ? 0 : 26
            let sideButtonWidth: CGFloat = (showsLeftSideButton ? 26 : 0) + (showsRightSideButton ? 26 : 0)
            let reserve = WindowChromeAccessor.leadingReserve
            let dragWidth = isTopLeft && !manager.isFullScreen
                ? (showsLeftSideButton ? reserve : min(reserve, max(0, geometry.size.width - 124 - layoutButtonWidth))) : 0
            let leadingPadding: CGFloat = showsLeftSideButton && manager.isFullScreen ? 4 : 0
            HStack(spacing: 4) {
                if dragWidth > 0 { WindowDragArea().frame(width: dragWidth) }
                if showsLeftSideButton { Color.clear.frame(width: 22, height: 22).allowsHitTesting(false) }
                tabStrip(maxWidth: max(0, geometry.size.width - dragWidth - leadingPadding - 44 - layoutButtonWidth - sideButtonWidth))
                if let (tabID, diff) = comparison {
                    headerAction(.diffLayout) { diffLayoutButton(diff, tabID: tabID) }
                }
                headerAction(.addPanel) { panelAddButton }
                WindowDragArea().frame(minWidth: 0, maxWidth: .infinity)
                if showsRightSideButton { Color.clear.frame(width: 22, height: 22).allowsHitTesting(false) }
            }
            .padding(.leading, leadingPadding)
            .padding(.trailing, 8)
            .frame(height: geometry.size.height)
        }
    }

    private func headerAction<Content: View>(_ action: HeaderAction, @ViewBuilder content: () -> Content) -> some View {
        let visible = showsHeaderActions
        return content()
            .focused($focusedHeaderAction, equals: action)
            .onHover { manager.attachedWindow?.isMovable = !$0 }
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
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
            font: .system(size: 10, weight: .semibold),
            iconSize: 14,
            shortcut: AppSettings.shared.shortcut(for: .diffLayout)
        ) {
            guard let window = manager.attachedWindow, window.isVisible, window.attachedSheet == nil,
                  manager.selectedProject === project, !manager.isCommandPaletteVisible,
                  !manager.isSSHFolderPickerVisible,
                  project.dock.root.group(id: group.id)?.selected == .tab(tabID),
                  let tab = project.tabs.first(where: { $0.id == tabID }),
                  case .diff(let current) = tab.content, current === diff, diff.canChangeLayout else { return }
            diff.setDiffStyle(diff.preferences.diffStyle.otherLayout)
        }
        .accessibilityLabel(style.switchTitle)
        .accessibilityValue(style.title)
        .accessibilityIdentifier("bailey.diff.layout")
    }

    private var panelAddButton: some View {
        ChromeIconButton(
            systemImage: "plus",
            tooltip: String(localized: "Add Tab", table: "Interface"),
            font: .system(size: 10, weight: .semibold),
            iconSize: 14
        ) { showingPanelPicker.toggle() }
        .accessibilityLabel(String(localized: "Add Tab", table: "Interface"))
        .accessibilityIdentifier("bailey.dock.addPanel")
        .popover(isPresented: $showingPanelPicker, arrowEdge: .bottom) {
            VStack(spacing: 2) {
                openFileButton
                newItemButton(isDirectory: false)
                newItemButton(isDirectory: true)
                Button {
                    showingPanelPicker = false
                    project.newSession(inGroup: group.id)
                } label: {
                    HStack {
                        Label(String(localized: "New Terminal", table: "Interface"), systemImage: "terminal")
                        Spacer(minLength: 0)
                        if let binding = AppSettings.shared.shortcutBinding(for: .newTerminal) {
                            Text(verbatim: binding.displayText).foregroundStyle(.secondary)
                        }
                    }
                    .padding(7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                let tools = manager.dockLayout.availableTools
                if !tools.isEmpty { Divider() }
                ForEach(tools, id: \.self) { item in
                    Button {
                        showingPanelPicker = false
                        project.dock.place(item, in: group.id)
                    } label: {
                        HStack {
                            Label(item.label(project: project), systemImage: item.symbol)
                            Spacer(minLength: 0)
                        }
                        .padding(7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                }
            }
            .padding(6)
            .frame(width: 170)
            .background {
                Color.clear
                    .focusable()
                    .focusEffectDisabled()
                    .focused($panelPickerFocus)
            }
            .defaultFocus($panelPickerFocus, true)
            .onExitCommand { showingPanelPicker = false }
        }
    }

    private var openFileButton: some View {
        Button {
            showingPanelPicker = false
            manager.chooseFiles(inGroup: (projectID: project.id, groupID: group.id))
        } label: {
            HStack {
                Label(String(localized: "Open File…", table: "Interface"), systemImage: "doc")
                Spacer(minLength: 0)
                if let binding = AppSettings.shared.shortcutBinding(for: .openFile) {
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
        Button {
            showingPanelPicker = false
            Task {
                guard manager.selectedProjectID == project.id else { return }
                if isDirectory { await manager.newFolder() }
                else { await manager.newFile() }
            }
        } label: {
            HStack {
                Label(
                    isDirectory ? String(localized: "New Folder…", table: "Sidebar")
                        : String(localized: "New File…", table: "Sidebar"),
                    systemImage: isDirectory ? "folder.badge.plus" : "doc.badge.plus"
                )
                Spacer(minLength: 0)
                if let binding = AppSettings.shared.shortcutBinding(for: isDirectory ? .newFolder : .newFile) {
                    Text(verbatim: binding.displayText).foregroundStyle(.secondary)
                }
            }
            .padding(7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
    }

    private func tabStrip(maxWidth: CGFloat) -> some View {
        let tabsByID = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, $0) })
        let selectedItems = Set(project.dock.selection(in: group.id))
        let workTabs = group.items.filter { $0.tabID != nil }.count
        let unselectedWorkTabs = group.items.filter { $0.tabID != nil && !selectedItems.contains($0) }.count
        let draggedItems = Set(dragging.position?.items ?? [])
        return ScrollViewReader { scrollProxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(group.items, id: \.self) { item in
                        let mounted = mountedTabItems.contains(item)
                        let selected = selectedItems.contains(item)
                        tab(item, paneTab: item.tabID.flatMap { tabsByID[$0] },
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
                .padding(.leading, 4)
                .padding(.trailing, 2)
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
            .overlay(alignment: .trailing) {
                if tabStripContentWidth > 0 && tabStripContentWidth < maxWidth {
                    WindowDragArea().frame(width: maxWidth - tabStripContentWidth, height: DockMetrics.headerHeight)
                }
            }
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
        Group {
            if let paneTab {
                PaneTabItem(
                    tab: paneTab, isDisplayed: active == item, isBrowsing: group.browsingTabID == paneTab.id,
                    isSelected: isSelected,
                    isKeyboardFocused: tabKeyboardFocused && tabCursor == item, isPaneFocused: isFocused,
                    isContextTarget: project.dock.contextTarget == item, mountsTooltip: isMounted,
                    select: {
                        let modifiers = NSEvent.modifierFlags
                        if group.browsingTabID == paneTab.id,
                           modifiers.intersection([.command, .shift, .control, .option]).isEmpty,
                           let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount == 2 {
                            project.keepBrowsingTab(paneTab.id)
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
                    select: { select(item, extending: selectionChange(NSEvent.modifierFlags)) }
                )
                .accessibilityIdentifier("bailey.dock.\(item.accessibilityName)")
            }
        }
        .overlay {
            if isMounted {
                ContextMenuClickTarget(
                    onContextClick: { project.dock.selectForContextMenu(item) },
                    onMenuClosed: { finishTabContextMenu(for: item) },
                    isExpectedMenu: { isMenuForTab($0, item: item) },
                    onMiddleClick: { manager.closePanel(item, in: project) }
                )
                .contextMenu {
                    if let paneTab {
                        projectTabMenu(paneTab, closesSelection: closesSelection, hasOtherWorkTabs: hasOtherWorkTabs)
                    } else {
                        Button(Self.tabCloseTitle(closesSelection: closesSelection)) {
                            guard isValidMenuTarget(item) else { return }
                            close(item)
                        }
                        .keyboardShortcut("w", modifiers: .command)
                        .disabled(project.isClosingPanels)
                    }
                }
                .popover(isPresented: Binding(
                    get: { paneTab.map { markdownOutlineTab == $0.id } ?? false },
                    set: { presented in
                        if !presented, paneTab?.id == markdownOutlineTab { markdownOutlineTab = nil }
                    }
                ), arrowEdge: .bottom) {
                    if let id = paneTab?.id, let tab = currentMenuTab(id), case .file(let file) = tab.content {
                        let mode = project.filePreviewMode(for: tab)
                        let usesSource = mode == .source || (mode == .sideBySide
                            && project.dock.activeGroup?.selected != .filePreview(id))
                        MarkdownOutlineView(file: file, usesSource: usesSource,
                            availableSize: manager.attachedWindow?.contentLayoutRect.size) { heading in
                            guard let current = currentMenuTab(id) else { return }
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
                    if let id = paneTab?.id, markdownOutlineTab == id { markdownOutlineTab = nil }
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
            return .worktree(in: project) {
                guard canFocusGroup(), let path = diffMenuPath(id: tab.id, diff: diff) else { return [] }
                return [path]
            }
        default:
            return nil
        }
    }

    private func diffMenuPath(id: UUID, diff: DiffTab) -> String? {
        guard case .diff(let current)? = currentMenuTab(id)?.content,
              current === diff, diff.workspaceIdentity == project.workspaceIdentity else { return nil }
        return diff.changesMenuFilePath
    }

    private func openDiffMenuFile(id: UUID, diff: DiffTab) {
        guard case .diff(let current)? = currentMenuTab(id)?.content, current === diff,
              diff.workspaceIdentity == project.workspaceIdentity,
              !diff.isRetired, diff.readOnlyReason == nil else { return }

        if let path = diffMenuPath(id: id, diff: diff) {
            project.openFile(path, inGroup: group.id)
            return
        }
        performHistoricalDiffFileAction(.open, id: id, diff: diff)
    }

    private func performHistoricalDiffFileAction(
        _ action: HistoricalWorkingFileAction, id: UUID, diff: DiffTab
    ) {
        guard let revision = diff.historicalMenuRevision else { return }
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
        else { project.dock.select(item, extending: change, preferred: project.tabsByRecency.map { .tab($0.id) }) }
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
        manager.selectedProject === project && project.dock.group(containing: item)?.id == group.id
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

    @ViewBuilder
    private var content: some View {
        switch active {
        case .projects:
            ProjectsPanelView(manager: manager)
            .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
                FinderWindowDrop.receive(providers, preferred: manager)
            }
        case .files:
            ToolPanelView(manager: manager, git: git, panel: .files)
        case .git:
            ToolPanelView(manager: manager, git: git, panel: .git)
                .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(
                    manager: manager,
                    destination: (projectID: project.id, groupID: group.id)
                ))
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
                              project.dock.root.group(id: group.id)?.selected == .tab(tab.id)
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
                              project.tabs.contains(where: { $0 === tab }) else { return }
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
        return { requestDiffHunk($0, tab: tab) }
    }

    private func matchesHunkTarget(_ target: GitStatusModel.ActionTarget, diff: DiffTab,
                                   panel: PanelContext.Identity) -> Bool {
        project.matchesPanelTarget(panel) && git.matchesPanelTarget(panel) && git.isCurrent(target)
            && target.repository == diff.repoRoot && target.scope == (diff.workspaceIdentity ?? "local")
    }

    private func requestDiffHunk(_ request: GitDiffHunk.Request, tab: PaneTab) {
        guard case .diff(let diff) = tab.content, let window = manager.attachedWindow,
              window.isKeyWindow, window.attachedSheet == nil else { return }
        let target = git.actionTarget()
        let panelIdentity = project.panelContext.identity
        let visible: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.dock.root.group(id: group.id)?.selected == .tab(tab.id)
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
        VStack(spacing: 10) {
            Text(String(localized: "Drag a Tab Here or Add a Tab", table: "Interface"))
                .foregroundStyle(.secondary)
            Button(String(localized: "Add Tab", table: "Interface")) {
                showingPanelPicker = true
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                openDiffMenuFile(id: tabID, diff: diff)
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
                guard case .file(let current)? = currentMenuTab(tabID)?.content, current === file,
                      file.workspaceIdentity == project.workspaceIdentity else { return }
                manager.showFileHistory(path: file.path, in: project, target: project.panelContext.identity,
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
                    diffMenuPath(id: tabID, diff: diff).map { [$0] } ?? []
                }
                Button(String(localized: "Reveal in File Manager", table: "Interface")) {
                    guard let path = diffMenuPath(id: tabID, diff: diff) else { return }
                    manager.revealFileInFileManager(path: path, workspace: diff.workspaceIdentity, in: project) {
                        diffMenuPath(id: tabID, diff: diff) == path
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
                    performHistoricalDiffFileAction($0, id: tabID, diff: diff)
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

    @ViewBuilder
    private var dropPreview: some View {
        if let drag = dragging.position, drag.destination == group.id,
           dragging.insertionX(in: group) == nil {
            GeometryReader { geometry in
                let size = geometry.size
                let previewWidth = (drag.edge == .left || drag.edge == .right)
                    ? size.width * 0.5 : size.width
                let previewHeight = (drag.edge == .top || drag.edge == .bottom)
                    ? size.height * 0.5 : size.height
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color(nsColor: Theme.accent).opacity(0.17))
                    .overlay(RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color(nsColor: Theme.accent).opacity(0.68), lineWidth: 1))
                    .frame(width: previewWidth, height: previewHeight)
                    .offset(
                        x: drag.edge == .right ? size.width - previewWidth : 0,
                        y: drag.edge == .bottom ? size.height - previewHeight : 0
                    )
                    .padding(1)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct DockGroupFocusReader: NSViewRepresentable {
    let groupID: UUID
    let isActive: Bool
    let focusesEmptySpace: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let onPrimaryClick: () -> Void

    func makeNSView(context: Context) -> DockGroupFocusView {
        DockGroupFocusView(groupID: groupID)
    }

    func updateNSView(_ view: DockGroupFocusView, context: Context) {
        view.canFocus = canFocus
        view.onFocused = onFocused
        view.onPrimaryClick = onPrimaryClick
        let becameActive = isActive && !view.isActive
        view.isActive = isActive
        view.focusesEmptySpace = focusesEmptySpace
        if becameActive && focusesEmptySpace { view.requestFocusAfterClick() }
    }

    static func dismantleNSView(_ view: DockGroupFocusView, coordinator: ()) {
        view.stopMonitoring()
        view.onFocused = nil
        view.onPrimaryClick = nil
        view.canFocus = nil
    }
}

final class DockGroupFocusView: NSView {
    let groupID: UUID
    var isActive = false
    var focusesEmptySpace = true
    var canFocus: (() -> Bool)?
    var onFocused: (() -> Void)?
    var onPrimaryClick: (() -> Void)?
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
                    guard location.y < self.bounds.maxY - DockMetrics.headerHeight else { return event }
                    self.onFocused?()
                    if self.focusesEmptySpace { self.requestFocusAfterClick() }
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
        guard var view = responder as? NSView, view.window === window else { return false }
        // The window's hosting root spans every Dock group, so its midpoint
        // cannot establish ownership of a particular group.
        if view === window?.contentView { return false }
        if let editor = view as? NSTextView, editor.isFieldEditor,
           let control = editor.delegate as? NSView { view = control }
        var ancestor: NSView? = view
        while let current = ancestor {
            if current is TerminalParkingContainerView { return false }
            ancestor = current.superview
        }
        let visible = view.visibleRect.intersection(view.bounds)
        guard !view.isHiddenOrHasHiddenAncestor, !visible.isEmpty else { return false }
        return bounds.contains(convert(NSPoint(x: visible.midX, y: visible.midY), from: view))
    }
}

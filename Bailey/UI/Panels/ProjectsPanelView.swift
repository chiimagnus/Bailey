import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The cursor identifies a project and whether its root or a real file row owns
/// the keyboard. The file model retains the actual path and its selection.
struct ProjectFilesCursor: Equatable {
    let projectID: UUID
    let isRoot: Bool

    static func root(_ project: Project) -> Self { .init(projectID: project.id, isRoot: true) }
    static func file(_ project: Project) -> Self { .init(projectID: project.id, isRoot: false) }

    /// Traverse the visible outline without materializing all file rows or
    /// treating project roots as filesystem mutation targets.
    func moving(by delta: Int, in projects: [Project], extending: Bool = false) -> Self {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return self }
        let project = projects[index]
        let tree = project.fileTree
        let counts = projects.map { 1 + ($0.filesRootExpanded == true ? $0.fileTree.navigationCount : 0) }
        let row = !isRoot && project.filesRootExpanded == true
            ? tree.selectedPath.flatMap { tree.navigationIndex(of: $0) }.map { $0 + 1 } ?? 0 : 0
        if extending {
            // File selections stay within one project. Project roots cannot
            // join a batch that can be renamed, moved or deleted on disk.
            guard row > 0 else { return self }
            tree.moveSelection(by: delta, extending: true)
            return self
        }
        let position = counts.prefix(index).reduce(0, +) + row
        var destination = max(0, min(counts.reduce(0, +) - 1, position + delta))
        for (offset, count) in counts.enumerated() {
            if destination >= count { destination -= count; continue }
            let target = projects[offset]
            if destination == 0 {
                target.fileTree.focusRoot()
                return .root(target)
            }
            if let item = target.fileTree.navigationItem(at: destination - 1) {
                target.fileTree.focus(item)
                return .file(target)
            }
            return .root(target)
        }
        return self
    }
}

/// Project selection is distinct from the active workspace and from file mutation targets.
struct ProjectRootSelection {
    private(set) var ids: Set<UUID> = []
    private var anchor: UUID?

    mutating func select(_ id: UUID, in order: [UUID], extending: Bool = false, toggling: Bool = false) {
        guard let end = order.firstIndex(of: id) else { return }
        if extending {
            let start = anchor.flatMap { order.firstIndex(of: $0) } ?? end
            var lower = start
            var upper = start
            while lower > 0 && ids.contains(order[lower - 1]) { lower -= 1 }
            while upper + 1 < order.count && ids.contains(order[upper + 1]) { upper += 1 }
            ids.subtract(order[lower...upper])
            ids.formUnion(order[min(start, end)...max(start, end)])
            anchor = order[start]
        } else if toggling {
            if !ids.insert(id).inserted { ids.remove(id) }
            anchor = id
        } else {
            ids = [id]
            anchor = id
        }
    }

    mutating func extendKeyboard(from current: UUID, to next: UUID) {
        guard current != next else { return }
        if ids.contains(next) { ids.remove(current) }
        else { ids.insert(next) }
    }

    mutating func selectAll(in order: [UUID]) {
        ids = Set(order)
        anchor = nil
    }

    mutating func clear() {
        ids.removeAll()
        anchor = nil
    }

    mutating func retain(_ valid: Set<UUID>) {
        ids.formIntersection(valid)
        if let anchor, !valid.contains(anchor) { self.anchor = nil }
    }

    func contextIDs(for id: UUID) -> Set<UUID> { ids.contains(id) ? ids : [id] }
}

/// One scroll viewport and one keyboard responder for roots and all descendants.
struct ProjectFilesPanel: View {
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    private let settings = AppSettings.shared
    private let themeChanges = Theme.changes
    @State private var reorder = RowReorder()
    @State private var contextProjectID: UUID?
    @State private var keyboardOwner = TreeKeyboardOwner()
    @State private var keyboardFocused = false
    @State private var cursor: ProjectFilesCursor?
    @State private var rootSelection = ProjectRootSelection()
    @Environment(\.controlActiveState) private var controlActiveState

    private struct ActiveLocation: Equatable {
        let projectID: UUID
        let path: String?
    }

    private let contentTopPadding: CGFloat = 4
    private var rowHeight: CGFloat {
        TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: settings.panelFontSize)))
    }

    private var isListActive: Bool {
        manager.selectedProject?.dock.isMemberActive(.files) == true
            && manager.attachedWindow?.isKeyWindow == true && NSApp.isActive
            && controlActiveState == .key && !manager.workspaceInputCovered
            && manager.attachedWindow?.attachedSheet == nil
    }

    private var cursorProject: Project? {
        cursor.flatMap { cursor in manager.displayedProjects.first { $0.id == cursor.projectID } }
    }

    private var cursorOnRoot: Bool {
        guard let project = cursorProject else { return true }
        return cursor?.isRoot != false || project.filesRootExpanded != true || project.fileTree.selectedItem == nil
    }

    var body: some View {
        let _ = themeChanges.revision
        let displayedProjects = manager.displayedProjects
        let ids = displayedProjects.map(\.id)
        let previewOffsets = reorder.previewOffsets(ids)
        let listActive = isListActive
        let destinations = settings.spacesEnabled
            ? manager.spaces.filter { $0.id != manager.selectedSpaceID } : []
        let sectionOffsets = displayedProjects.reduce(into: [0]) { offsets, project in
            offsets.append(offsets.last! + displayedRowCount(in: project))
        }
        let rowsHeight = contentTopPadding + CGFloat(sectionOffsets.last ?? 0) * rowHeight
        let bottomClearance = settings.spacesEnabled ? SpaceSwitcher.clearance : 0
        let endClearance = rowHeight + bottomClearance
        let activeLocation = manager.selectedProject.map {
            ActiveLocation(projectID: $0.id, path: $0.fileTree.selectedPath)
        }
        GeometryReader { geometry in
            FileTreeViewport(minimumContentHeight: rowsHeight + endClearance, rowHeight: rowHeight,
                             topPadding: contentTopPadding, bottomClearance: bottomClearance) { viewport in
                VStack(spacing: 0) {
                    // Keep exact section extents; only the prepared viewport rows are mounted.
                    VStack(spacing: 0) {
                        ForEach(Array(displayedProjects.enumerated()), id: \.element.id) { index, project in
                            let previewOffset = previewOffsets[project.id, default: 0]
                            VStack(spacing: 0) {
                                SidebarProjectRow(
                                    project: project, manager: manager, git: git,
                                    shortcutHint: ShortcutCommand.PositionFamily.project.command(at: index).flatMap { settings.shortcutBinding(for: $0) }?.displayText,
                                    isSelected: rootSelection.ids.contains(project.id),
                                    isCurrent: project.id == manager.selectedProjectID,
                                    listActive: listActive,
                                    focusRing: keyboardFocused && listActive && cursorProject === project && cursorOnRoot,
                                    isContextTarget: contextProjectID == project.id,
                                    onContextClick: { contextProjectID = project.id },
                                    onMenuClosed: {
                                        if contextProjectID == project.id { contextProjectID = nil }
                                    },
                                    select: { toggleRoot(project) },
                                    menuContent: {
                                        ProjectRootMenu(manager: manager,
                                            projects: displayedProjects.filter { rootSelection.contextIDs(for: project.id).contains($0.id) },
                                            spaceDestinations: destinations)
                                    },
                                    drag: RowReorderDrag(reorder: $reorder, id: project.id, enabled: ids.count > 1,
                                        ids: { manager.displayedProjects.map(\.id) },
                                        move: { manager.moveDisplayedProject(project.id, to: $0) }
                                    ),
                                    fontSize: settings.panelFontSize
                                )
                                if project.filesRootExpanded == true {
                                    let shift = Int((previewOffset / rowHeight).rounded())
                                    let start = sectionOffsets[index] + 1 + shift
                                    let end = sectionOffsets[index + 1] + shift
                                    let range = viewport.renderedRows.clamped(to: start..<end)
                                    ProjectFilesRows(manager: manager, project: project, git: git,
                                        renderedRows: (range.lowerBound - start)..<(range.upperBound - start),
                                        keyboardFocus: FileTreeKeyboardFocus(owner: keyboardOwner,
                                            isFocused: keyboardFocused && listActive && cursorProject === project && !cursorOnRoot,
                                            focus: { focusFile(project) }))
                                }
                            }
                            .reorderRowLayout(project.id, slot: index, previewOffset: previewOffset, reorder: $reorder)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, contentTopPadding)
                    // A vertical ScrollView proposes unbounded content height.
                    // The blank surface owns the viewport remainder and the
                    // scrollable end clearance, rather than relying on Spacer.
                    Color.clear
                        .frame(height: max(endClearance, geometry.size.height - rowsHeight))
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onDrop(of: [UTType.fileURL.identifier], delegate: FinderWindowDrop(manager: manager))
                        .overlay {
                            ContextMenuClickTarget(onContextClick: {}, onMenuClosed: {},
                                accessibilityID: "bailey.files.blank.menu") {
                                ProjectFilesMenu(manager: manager)
                            }
                        }
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .background {
                    TreeKeyboardHost(owner: keyboardOwner,
                        onKeyDown: { handleKey($0, page: max(1, Int(viewport.height / rowHeight))) },
                        onFocusChanged: { focused in
                            keyboardFocused = focused
                            if focused, let project = manager.selectedProject {
                                manager.activateDockTool(.files, in: project)
                            }
                        },
                        onAttachedToWindow: { focusExplorer() },
                        onEditCommand: performEdit, canEditCommand: canPerformEdit)
                    .focusedValue(\.baileyPathActions, focusedPathActions)
                    .focusedValue(\.baileyShortcutKeyboardOwner, keyboardFocused && listActive ? keyboardOwner : nil)
                }
                .onChange(of: activeLocation, initial: true) { previous, location in
                    guard let location, let project = manager.selectedProject,
                          project.id == location.projectID else { return }
                    // Project identity matters even when neither tree has a file cursor.
                    // Revealing the new location must not depend on taking keyboard focus.
                    let projectChanged = previous == location || previous?.projectID != location.projectID
                    if let path = location.path,
                       ProjectFilesTarget(manager: manager, project: project, git: git).isCurrent {
                        if !projectChanged && keyboardFocused && listActive && cursorProject === project && !cursorOnRoot { return }
                        if reveal(project, path: path, in: viewport) { return }
                    }
                    if projectChanged { reveal(project, path: nil, in: viewport) }
                }
                .onChange(of: manager.selectedProject?.fileTree.visibleDraftPath) { _, path in
                    if let project = manager.selectedProject, let path,
                       ProjectFilesTarget(manager: manager, project: project, git: git).isCurrent {
                        reveal(project, path: path, in: viewport, anchor: .top)
                    }
                }
                .onChange(of: cursor) { _, _ in
                    if keyboardFocused { scrollToCursor(viewport) }
                }
                .onChange(of: cursorProject?.fileTree.selectedPath) { _, _ in
                    if keyboardFocused && !cursorOnRoot { scrollToCursor(viewport) }
                }
                .onChange(of: keyboardFocused) { _, focused in
                    if focused { scrollToCursor(viewport) }
                }
            }
        }
        .environment(\.panelFontScale, CGFloat(PanelTypography.scale(for: settings.panelFontSize)))
        .environment(\.font, .system(size: CGFloat(settings.panelFontSize)))
        .accessibilityIdentifier("bailey.files.projects")
        .onAppear {
            if let id = manager.selectedProjectID {
                rootSelection.select(id, in: ids)
            }
            focusExplorer()
        }
        .onChange(of: listActive) { _, active in
            if active, manager.selectedProject?.dock.composition(containing: .files) == nil {
                focusExplorer()
            }
        }
        .onChange(of: manager.dockToolFocusRequest, initial: true) { _, request in
            guard let request, request.item == .files, request.projectID == manager.selectedProject?.id else { return }
            focusExplorer()
        }
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { _ in
            guard let project = manager.selectedProject, manager.hasDockToolFocusRequest(.files, in: project)
            else { return }
            focusExplorer()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if (notification.object as? NSWindow) === keyboardOwner.view?.window { focusExplorer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: manager.selectedProjectID) { _, id in
            contextProjectID = nil
            let needsRestore = cursor?.projectID != id
            if needsRestore { restoreCursor() }
            if let id, needsRestore || (cursorOnRoot && !rootSelection.ids.contains(id)) {
                rootSelection.select(id, in: manager.displayedProjects.map(\.id))
            } else if id == nil || !cursorOnRoot {
                rootSelection.clear()
            }
            registerResponder()
            if isListActive { focusExplorer() }
        }
        .onChange(of: ids) { _, ids in
            let valid = Set(ids)
            rootSelection.retain(valid)
            if let cursor, !valid.contains(cursor.projectID) { restoreCursor() }
            if let contextProjectID, !valid.contains(contextProjectID) { self.contextProjectID = nil }
            if let source = reorder.source, !valid.contains(source) { reorder.cancel(source) }
            reorder.frames = reorder.frames.filter { valid.contains($0.key) }
        }
        .onDisappear { reorder.cancel() }
    }

    private func includesDraft(in project: Project) -> Bool {
        project.fileTree.visibleDraftPath != nil
            && ProjectFilesTarget(manager: manager, project: project, git: git).isCurrent
    }

    private func displayedRowCount(in project: Project) -> Int {
        1 + (project.filesRootExpanded == true
             ? project.fileTree.displayRowCount(includingDraft: includesDraft(in: project)) : 0)
    }

    @discardableResult
    private func reveal(_ project: Project, path: String?, in viewport: FileTreeViewportContext,
                        anchor: UnitPoint? = nil) -> Bool {
        let height = rowHeight
        var index = 0
        for candidate in manager.displayedProjects {
            if candidate === project {
                if let path {
                    guard candidate.filesRootExpanded == true,
                          let row = candidate.fileTree.displayRowIndex(of: path, includingDraft: includesDraft(in: candidate)) else { return false }
                    index += row + 1
                }
                viewport.reveal(contentTopPadding + CGFloat(index) * height, height, anchor)
                return true
            }
            index += displayedRowCount(in: candidate)
        }
        return false
    }

    private func scrollToCursor(_ viewport: FileTreeViewportContext) {
        guard let project = cursorProject else { return }
        reveal(project, path: cursorOnRoot ? nil : project.fileTree.selectedPath, in: viewport)
    }

    private func registerResponder() {
        if let project = manager.selectedProject, let view = keyboardOwner.view {
            manager.registerTreeResponder(view, for: .files, in: project)
        }
    }

    private func restoreCursor() {
        guard let project = manager.selectedProject ?? manager.displayedProjects.first else { cursor = nil; return }
        if project.filesRootExpanded == true, project.fileTree.selectedItem != nil { cursor = .file(project) }
        else { cursor = .root(project) }
    }

    private func focusExplorer() {
        registerResponder()
        guard let project = manager.selectedProject, let view = keyboardOwner.view, let window = view.window,
              manager.canFocusDockTool(.files, in: project, window: window),
              !view.visibleRect.isEmpty else { return }
        let requested = manager.hasDockToolFocusRequest(.files, in: project)
        if !requested, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor { return }
        if cursorProject == nil || (!keyboardFocused && cursorProject !== manager.selectedProject) { restoreCursor() }
        if requested { manager.fulfillDockToolFocus(view, for: .files, in: project) }
        else { keyboardOwner.focus() }
    }

    private func focusFile(_ project: Project) {
        guard manager.displayedProjects.contains(where: { $0 === project }) else { return }
        contextProjectID = nil
        rootSelection.clear()
        cursor = .file(project)
        manager.activateDockTool(.files, in: project)
        focusExplorer()
    }

    private func focusRoot(_ project: Project) {
        project.fileTree.focusRoot()
        cursor = .root(project)
    }

    private func toggleRoot(_ project: Project) {
        contextProjectID = nil
        manager.activateDockTool(.files, in: project)
        let modifiers = TreePointerSelection.modifiers(event: NSApp.currentEvent, window: keyboardOwner.view?.window)
        let ids = manager.displayedProjects.map(\.id)
        let extending = modifiers.contains(.shift)
        let toggling = modifiers.contains(.command) && !extending
        clearFileSelections()
        rootSelection.select(project.id, in: ids, extending: extending, toggling: toggling)
        if extending || toggling {
            focusRoot(project)
            if isListActive { keyboardOwner.focus() }
            return
        }
        let expanded = project.filesRootExpanded != true
        focusRoot(project)
        if manager.selectedProject !== project {
            manager.selectProject(id: project.id)
            manager.showPanel(.files)
        }
        project.filesRootExpanded = expanded
        registerResponder()
        if isListActive { keyboardOwner.focus() }
    }

    private func keyboardActions(for project: Project) -> FileTreeKeyboardActions {
        ProjectFilesTarget(manager: manager, project: project, git: git).keyboardActions
    }

    private func clearFileSelections() {
        for project in manager.displayedProjects where !project.fileTree.selectedPaths.isEmpty {
            project.fileTree.clearExplicitSelection()
        }
    }

    private var focusedPathActions: FocusedPathActions? {
        guard let project = cursorProject else { return nil }
        if cursorOnRoot {
            let targets = manager.displayedProjects.filter { rootSelection.contextIDs(for: project.id).contains($0.id) }
            return ProjectRootMenu.pathActions(for: targets, in: manager, isValid: {
                keyboardFocused && isListActive && cursorOnRoot && cursorProject === project
            })
        }
        return keyboardActions(for: project).pathActions(when: { keyboardFocused && isListActive && cursorProject === project && !cursorOnRoot })
    }

    private func canPerformEdit(_ action: TreeEditAction) -> Bool {
        guard isListActive, let project = cursorProject else { return false }
        if cursorOnRoot {
            switch action {
            case .selectAll: return !manager.displayedProjects.isEmpty
            case .deselectAll: return !rootSelection.ids.isEmpty
            default: return false
            }
        }
        return keyboardActions(for: project).canPerformEdit(action)
    }

    private func performEdit(_ action: TreeEditAction) {
        guard isListActive, let project = cursorProject else { return }
        if cursorOnRoot {
            switch action {
            case .selectAll:
                clearFileSelections()
                rootSelection.selectAll(in: manager.displayedProjects.map(\.id))
            case .deselectAll: rootSelection.clear()
            default: break
            }
            return
        }
        rootSelection.clear()
        keyboardActions(for: project).performEdit(action)
    }

    private func handleKey(_ event: NSEvent, page: Int) -> Bool {
        guard keyboardOwner.view?.window?.firstResponder === keyboardOwner.view,
              isListActive, let project = cursorProject ?? manager.selectedProject,
              project.fileTree.renamingPath == nil, project.fileTree.draft == nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty || modifiers == [.shift] else { return false }
        let position = cursorOnRoot ? ProjectFilesCursor.root(project) : .file(project)
        let projects = manager.displayedProjects
        var count: Int { projects.reduce(0) { $0 + 1 + ($1.filesRootExpanded == true ? $1.fileTree.navigationCount : 0) } }
        let delta: Int? = switch event.keyCode {
        case 125: 1
        case 126: -1
        case 115 where modifiers.isEmpty: -count
        case 119 where modifiers.isEmpty: count
        case 116 where modifiers.isEmpty: -page
        case 121 where modifiers.isEmpty: page
        default: nil
        }
        if let delta {
            if position.isRoot, modifiers.contains(.shift),
               let index = projects.firstIndex(where: { $0 === project }) {
                let next = max(0, min(projects.count - 1, index + delta))
                if next != index {
                    clearFileSelections()
                    rootSelection.extendKeyboard(from: project.id, to: projects[next].id)
                    focusRoot(projects[next])
                }
                return true
            }
            cursor = position.moving(by: delta, in: projects, extending: modifiers.contains(.shift))
            return true
        }
        if !position.isRoot {
            if modifiers.isEmpty, [36, 49, 76, 53].contains(event.keyCode) { rootSelection.clear() }
            return keyboardActions(for: project).handleKey(event, focusParentRoot: { focusRoot(project) })
        }
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 124:
            if project.filesRootExpanded != true { project.filesRootExpanded = true }
            else if let first = project.fileTree.navigationItem(at: 0) {
                project.fileTree.focus(first)
                cursor = .file(project)
            }
        case 123: project.filesRootExpanded = false
        case 36, 49, 76: toggleRoot(project)
        case 53:
            rootSelection.clear()
            project.fileTree.clearExplicitSelection()
        default: return false
        }
        return true
    }
}

/// The window owns the switcher; project changes do not remount it.
struct SpaceSwitcher: View {
    private static var scale: CGFloat { AppSettings.shared.interfaceChromeScale }
    static var height: CGFloat { 24 * scale }
    static var bottomInset: CGFloat { 4 * scale }
    static var sideInset: CGFloat { 6 * scale }
    static var clearance: CGFloat { height + 2 * bottomInset }
    private static var itemWidth: CGFloat { 28 * scale }

    let manager: WorkspaceWindowModel
    let availableWidth: CGFloat
    @Environment(\.openWindow) private var openWindow
    @State private var scrollPosition = ScrollPosition()

    var body: some View {
        let spaces = manager.spaces
        let selection = manager.selectedSpaceID
        let contentWidth = Self.itemWidth * CGFloat(spaces.count)
        let width = min(contentWidth, availableWidth)
        Group {
            if contentWidth > width, width > 0 {
                let index = spaces.firstIndex { $0.id == selection } ?? 0
                let target = (CGFloat(index) + 0.5) * Self.itemWidth - width / 2
                ScrollView(.horizontal) { buttons(spaces, selection: selection) }
                    .scrollIndicators(.hidden)
                    .scrollPosition($scrollPosition)
                    .onChange(of: [target, width, contentWidth], initial: true) {
                        scrollPosition.scrollTo(x: min(max(0, target), contentWidth - width))
                    }
            } else if width > 0 {
                buttons(spaces, selection: selection)
            }
        }
        .frame(width: width, height: Self.height)
        .workspaceFloatingSurface(cornerRadius: 7 * Self.scale)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Space", table: "Interface"))
        .accessibilityIdentifier("bailey.projects.spacePicker")
        .contextMenu {
            Button {
                afterExplorerMenu(in: manager) {
                    guard AppSettings.shared.spacesEnabled,
                          let target = manager.addSpaceForSettings() else { return }
                    showSpaceSettings(target)
                }
            } label: {
                Label(String(localized: "New Space…", table: "Sidebar"), systemImage: "square.stack.badge.plus")
            }
            Button(String(localized: "Edit Space…", table: "Sidebar")) {
                afterExplorerMenu(in: manager) {
                    guard AppSettings.shared.spacesEnabled else { return }
                    showSpaceSettings(.init(window: manager.settingsIdentity, space: selection))
                }
            }
        }
    }

    private func showSpaceSettings(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        manager.application.pendingSpaceSettings = target
        openWindow(id: SettingsView.windowID)
    }

    private func buttons(_ spaces: [WorkspaceWindowModel.Space], selection: UUID) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(spaces.enumerated()), id: \.element.id) { index, space in
                let selected = space.id == selection
                Button { manager.selectSpace(space.id) } label: {
                    SpaceGlyph(icon: space.icon, size: 14 * Self.scale)
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(width: Self.itemWidth, height: 20 * Self.scale)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 5 * Self.scale)
                                    .fill(Color.primary.opacity(0.12))
                            }
                        }
                        .frame(width: Self.itemWidth, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .tooltip(space.displayName, alignment: .center,
                         shortcut: ShortcutCommand.PositionFamily.space.command(at: index).flatMap { AppSettings.shared.shortcutBinding(for: $0) })
                .accessibilityLabel(space.displayName)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("bailey.projects.space")
            }
        }
    }
}

private struct ProjectFilesMenu: View {
    let manager: WorkspaceWindowModel

    var body: some View {
        Button {
            afterExplorerMenu(in: manager) { manager.chooseFolders() }
        } label: {
            Label(String(localized: "Add Projects…", table: "Sidebar"), systemImage: "folder.badge.plus")
        }
        .keyboardShortcut(AppSettings.shared.shortcut(for: .addProjects))
        Button {
            afterExplorerMenu(in: manager) { manager.chooseSSHItems() }
        } label: {
            Label(String(localized: "Add SSH Files or Projects…", table: "Sidebar"), systemImage: "network")
        }
        .keyboardShortcut(AppSettings.shared.shortcut(for: .addSSHItems, allowingScopedOverrides: true))
    }
}

@MainActor
private func afterExplorerMenu(in manager: WorkspaceWindowModel, _ action: @escaping @MainActor () -> Void) {
    guard let window = manager.attachedWindow else { return }
    let space = manager.selectedSpaceID
    // Attach native sheets only after AppKit has left menu tracking.
    DispatchQueue.main.async { [weak manager, weak window] in
        guard let manager, let window, manager.attachedWindow === window,
              window.isKeyWindow, window.attachedSheet == nil, !manager.isClosed,
              manager.selectedSpaceID == space else { return }
        action()
    }
}

private struct ProjectRootMenu: View {
    let manager: WorkspaceWindowModel
    let projects: [Project]
    let spaceDestinations: [WorkspaceWindowModel.Space]

    static func pathActions(for projects: [Project], in manager: WorkspaceWindowModel,
                            isValid: @escaping () -> Bool = { true }) -> FocusedPathActions {
        let contexts = projects.map(\.panelContext)
        let revisions = contexts.map(\.connectionRevision)
        func valid() -> Bool {
            !manager.isClosed && isValid() && projects.indices.allSatisfy { index in
                let project = projects[index]
                let context = contexts[index]
                return manager.displayedProjects.contains { $0 === project }
                    && project.matchesPanelTarget(context.identity)
                    && context.connectionRevision == revisions[index]
            }
        }
        return FocusedPathActions(paths: { absolute in
            guard valid() else { return [] }
            if absolute { return contexts.map(\.cwd) }
            return contexts.count == 1 ? ["."] : []
        }, revealablePaths: {
            guard valid(), contexts.allSatisfy({ !$0.isRemote }) else { return [] }
            return contexts.map(\.cwd)
        })
    }

    var body: some View {
        let settings = AppSettings.shared
        let paths = Self.pathActions(for: projects, in: manager)
        if let project = projects.count == 1 ? projects.first : nil {
            let newFile = manager.newItemAction(isDirectory: false, in: project,
                directory: project.customDirectory, activatesProject: true)
            let newFolder = manager.newItemAction(isDirectory: true, in: project,
                directory: project.customDirectory, activatesProject: true)
            Button(String(localized: "New File…", table: "Sidebar")) {
                Task { await newFile() }
            }
            .keyboardShortcut(settings.shortcut(for: .newFile, allowingScopedOverrides: true))
            Button(String(localized: "New Folder…", table: "Sidebar")) {
                Task { await newFolder() }
            }
            .keyboardShortcut(settings.shortcut(for: .newFolder, allowingScopedOverrides: true))
        }
        if !paths.revealablePaths().isEmpty {
            Button(String(localized: "Reveal in Finder", table: "Sidebar")) {
                paths.revealInFinder()
            }
            .keyboardShortcut(settings.shortcut(for: .revealInFinder, allowingScopedOverrides: true))
        }
        paths.copyPathMenu(multiple: projects.count > 1)
        Divider()
        if !spaceDestinations.isEmpty {
            MoveProjectToSpaceMenu(destinations: spaceDestinations) { destination in
                for project in projects { manager.moveProject(project.id, toSpace: destination) }
            }
            Divider()
        }
        Button(projects.count > 1
               ? String(localized: "Close Projects", table: "Sidebar")
               : String(localized: "Close Project", table: "Sidebar")) {
            manager.closeProjects(projects)
        }
        .keyboardShortcut(settings.shortcut(for: .closeProject, allowingScopedOverrides: true))
    }
}

private struct SidebarProjectRow<MenuContent: View>: View {
    let project: Project
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let shortcutHint: String?
    let isSelected: Bool
    let isCurrent: Bool
    let listActive: Bool
    let focusRing: Bool
    let isContextTarget: Bool
    let onContextClick: () -> Void
    let onMenuClosed: () -> Void
    let select: () -> Void
    @ViewBuilder let menuContent: () -> MenuContent
    let drag: RowReorderDrag
    let fontSize: Double

    @State private var isRootDropTarget = false

    var body: some View {
        TreeRowSurface(depth: 0, scale: panelFontScale,
            displayed: isCurrent, isSelected: isSelected, listActive: listActive,
            focusRing: focusRing, contextRing: isContextTarget, isDropTarget: isRootDropTarget) { _, layout in
            HStack(spacing: 3) {
                Button {
                    project.filesRootExpanded = project.filesRootExpanded != true
                } label: {
                    Image(systemName: project.filesRootExpanded == true ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10 * panelFontScale, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16 * panelFontScale, height: TreeRowStyle.rowHeight(panelFontScale))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(project.filesRootExpanded == true ? Text("Collapse") : Text("Expand"))
                .accessibilityIdentifier("bailey.project.disclosure")
                HStack(spacing: TreeRowStyle.iconSpacing * panelFontScale) {
                    TreeRowLabel(row: TreeDisplayModel.Row(name: project.name, path: project.customDirectory,
                        isDirectory: true, isExpanded: project.filesRootExpanded == true),
                        iconPath: project.customDirectory, scale: panelFontScale,
                        folderKind: project.sshHost == nil ? .local : .remote)
                    if let shortcutHint {
                        Text(verbatim: shortcutHint)
                            .font(.system(size: 10 * panelFontScale))
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: select)
                .accessibilityRepresentation {
                    Button([project.name, project.sshHost.map { "SSH · " + $0 }, shortcutHint].compactMap { $0 }.joined(separator: ", "), action: select)
                        .accessibilityIdentifier("bailey.project.row")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityValue(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
                        .accessibilityHint(project.filesRootExpanded == true ? Text("Collapse") : Text("Expand"))
                 }
                .tooltip(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
            }
            .modifier(layout)
        }
        .modifier(drag)
        .opacity(drag.opacity)
        .background {
            let target = ProjectFilesTarget(manager: manager, project: project, git: git)
            let context = target.context
            FileTreeNativeDragSurface(
                directory: context.cwd,
                isCurrent: { target.isCurrentRoot },
                allowsFinder: !context.isRemote,
                receiveInternal: { record, directory, copy in
                    manager.receiveFileTreeDrop(record, into: directory, copy: copy,
                        in: project, target: context.identity, onChange: { git.refresh() })
                },
                importFinder: { providers, directory in
                    ProjectFilesRows.importFinder(providers, directory: directory,
                        manager: manager, project: project, context: context, git: git)
                },
                onDragOperationChanged: { isRootDropTarget = $0 != [] }
            )
        }
        .overlay {
            ContextMenuClickTarget(onContextClick: onContextClick,
                onMenuClosed: onMenuClosed, accessibilityID: "bailey.project.row",
                menuContent: menuContent)
        }
    }

    private var panelFontScale: Double {
        PanelTypography.scale(for: fontSize)
    }
}

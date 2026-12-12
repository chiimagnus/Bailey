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

/// One scroll viewport and one keyboard responder for roots and all descendants.
struct ProjectFilesPanel: View {
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    private let settings = AppSettings.shared
    private let themeChanges = Theme.changes
    @State private var reorder = ProjectRowReorder()
    @State private var contextProjectID: UUID?
    @State private var keyboardOwner = TreeKeyboardOwner()
    @State private var keyboardFocused = false
    @State private var cursor: ProjectFilesCursor?
    @Environment(\.controlActiveState) private var controlActiveState

    private var isListActive: Bool {
        guard let project = manager.selectedProject,
              let group = project.dock.group(containing: .files) else { return false }
        return project.dock.activeGroupID == group.id && group.selected == .files
            && !project.dock.hiddenGroupIDs.contains(group.id)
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
        let preview = reorder.preview(displayedProjects)
        let listActive = isListActive
        let destinations = settings.spacesEnabled
            ? manager.spaces.filter { $0.id != manager.selectedSpaceID } : []
        GeometryReader { geometry in
            FileTreeViewport { viewport in
                VStack(spacing: 0) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(displayedProjects.enumerated()), id: \.element.id) { index, project in
                            VStack(spacing: 0) {
                                SidebarProjectRow(
                                    project: project, manager: manager, git: git,
                                    shortcutHint: ShortcutCommand.PositionFamily.project.command(at: index).flatMap { settings.shortcutBinding(for: $0) }?.displayText,
                                    isSelected: project.id == manager.selectedProjectID,
                                    listActive: listActive,
                                    focusRing: keyboardFocused && listActive && cursorProject === project && cursorOnRoot,
                                    isContextTarget: contextProjectID == project.id,
                                    onContextClick: { contextProjectID = project.id },
                                    onMenuClosed: {
                                        if contextProjectID == project.id { contextProjectID = nil }
                                    },
                                    select: { toggleRoot(project, activate: true) },
                                    close: { manager.close(project) },
                                    toggle: { toggleRoot(project, activate: false) },
                                    spaceDestinations: destinations,
                                    moveToSpace: { manager.moveProject(project.id, toSpace: $0) },
                                    panelActions: { ProjectFilesMenu(manager: manager) },
                                    drag: ProjectRowDrag(reorder: $reorder, id: project.id, enabled: ids.count > 1,
                                        ids: { manager.displayedProjects.map(\.id) },
                                        move: { manager.moveDisplayedProject(project.id, to: $0) }
                                    ),
                                    fontSize: settings.panelFontSize
                                )
                                .id(project.id)
                                if project.filesRootExpanded == true {
                                    ProjectFilesRows(manager: manager, project: project, git: git, viewport: viewport,
                                        keyboardFocus: FileTreeKeyboardFocus(owner: keyboardOwner,
                                            isFocused: keyboardFocused && listActive && cursorProject === project && !cursorOnRoot,
                                            focus: { focusFile(project) }))
                                }
                            }
                            .projectRowLayout(project.id, slot: index, preview: preview, reorder: $reorder)
                        }
                    }
                    Spacer(minLength: 0)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .contextMenu { ProjectFilesMenu(manager: manager) }
                        .onDrop(of: [UTType.fileURL.identifier], isTargeted: nil) { providers in
                            FinderWindowDrop.receive(providers, preferred: manager)
                        }
                }
                .padding(.horizontal, 4)
                .padding(.top, 4)
                .padding(.bottom, settings.spacesEnabled ? SpaceSwitcher.clearance : 0)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
                .background {
                    TreeKeyboardHost(owner: keyboardOwner,
                        onKeyDown: { handleKey($0, page: max(1, Int(viewport.height / TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: settings.panelFontSize)))))) },
                        onFocusChanged: { keyboardFocused = $0 },
                        onAttachedToWindow: focusExplorer,
                        onEditCommand: performEdit, canEditCommand: canPerformEdit)
                    .focusedValue(\.baileyPathActions, focusedPathActions)
                    .focusedValue(\.baileyShortcutKeyboardOwner, keyboardFocused && listActive ? keyboardOwner : nil)
                }
                .onChange(of: cursor) { _, _ in
                    if keyboardFocused { scrollToCursor(viewport, geometry: geometry) }
                }
                .onChange(of: cursorProject?.fileTree.selectedPath) { _, _ in
                    if keyboardFocused && !cursorOnRoot { scrollToCursor(viewport, geometry: geometry) }
                }
                .onChange(of: keyboardFocused) { _, focused in
                    if focused { scrollToCursor(viewport, geometry: geometry) }
                }
            }
        }
        .environment(\.panelFontScale, CGFloat(PanelTypography.scale(for: settings.panelFontSize)))
        .environment(\.font, .system(size: CGFloat(settings.panelFontSize)))
        .accessibilityIdentifier("bailey.files.projects")
        .onAppear { focusExplorer() }
        .onChange(of: listActive) { _, active in
            if active { focusExplorer() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            if (notification.object as? NSWindow) === keyboardOwner.view?.window { focusExplorer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: manager.selectedProjectID) { _, id in
            contextProjectID = nil
            if cursor?.projectID != id { restoreCursor() }
            registerResponder()
            if isListActive { focusExplorer() }
        }
        .onChange(of: ids) { _, ids in
            let valid = Set(ids)
            if let cursor, !valid.contains(cursor.projectID) { restoreCursor() }
            if let contextProjectID, !valid.contains(contextProjectID) { self.contextProjectID = nil }
            if let source = reorder.source, !valid.contains(source) { reorder.cancel(source) }
            reorder.frames = reorder.frames.filter { valid.contains($0.key) }
        }
        .onDisappear { reorder.cancel() }
    }

    private func scrollToCursor(_ viewport: FileTreeViewportContext, geometry: GeometryProxy) {
        guard let project = cursorProject else { return }
        if !cursorOnRoot, let path = project.fileTree.selectedPath {
            viewport.proxy.scrollTo(FileTreeRowID(model: ObjectIdentifier(project.fileTree), path: path))
        } else {
            let lowerEdge = geometry.frame(in: .global).maxY - SpaceSwitcher.clearance
            let needsClearance = settings.spacesEnabled
                && (reorder.frames[project.id].map { $0.top + TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: settings.panelFontSize))) } ?? .infinity) > lowerEdge
            viewport.proxy.scrollTo(project.id, anchor: needsClearance ? .center : nil)
        }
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
        guard isListActive, let window = keyboardOwner.view?.window, window.isKeyWindow else { return }
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor { return }
        if cursorProject == nil || (!keyboardFocused && cursorProject !== manager.selectedProject) { restoreCursor() }
        keyboardOwner.focus()
    }

    private func focusFile(_ project: Project) {
        guard manager.displayedProjects.contains(where: { $0 === project }) else { return }
        contextProjectID = nil
        cursor = .file(project)
        focusExplorer()
    }

    private func focusRoot(_ project: Project) {
        project.fileTree.focusRoot()
        cursor = .root(project)
    }

    private func toggleRoot(_ project: Project, activate: Bool) {
        contextProjectID = nil
        let modifiers = TreePointerSelection.modifiers(event: NSApp.currentEvent, window: keyboardOwner.view?.window)
        if modifiers.contains(.command) || modifiers.contains(.shift) {
            focusRoot(project)
            if isListActive { keyboardOwner.focus() }
            return
        }
        project.filesRootExpanded = project.filesRootExpanded != true
        focusRoot(project)
        if activate, manager.selectedProject !== project {
            manager.selectProject(id: project.id)
            manager.showPanel(.files)
        }
        registerResponder()
        if isListActive { keyboardOwner.focus() }
    }

    private func keyboardActions(for project: Project) -> FileTreeKeyboardActions {
        ProjectFilesTarget(manager: manager, project: project, git: git).keyboardActions
    }

    private var focusedPathActions: FocusedPathActions? {
        guard let project = cursorProject, !cursorOnRoot else { return nil }
        return keyboardActions(for: project).pathActions(when: { keyboardFocused && isListActive && cursorProject === project && !cursorOnRoot })
    }

    private func canPerformEdit(_ action: TreeEditAction) -> Bool {
        guard isListActive, let project = cursorProject, !cursorOnRoot else { return false }
        return keyboardActions(for: project).canPerformEdit(action)
    }

    private func performEdit(_ action: TreeEditAction) {
        guard isListActive, let project = cursorProject, !cursorOnRoot else { return }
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
        let count = projects.reduce(0) { $0 + 1 + ($1.filesRootExpanded == true ? $1.fileTree.navigationCount : 0) }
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
            cursor = position.moving(by: delta, in: projects, extending: modifiers.contains(.shift))
            return true
        }
        if !position.isRoot {
            return keyboardActions(for: project).handleKey(event, page: page, focusParentRoot: { focusRoot(project) })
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
        case 36, 49, 76: toggleRoot(project, activate: true)
        case 53: project.fileTree.clearExplicitSelection()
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
    static var clearance: CGFloat { height + bottomInset }
    private static var itemWidth: CGFloat { 28 * scale }

    let manager: WorkspaceWindowModel
    let availableWidth: CGFloat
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
        .contextMenu { ProjectFilesMenu(manager: manager, spaceID: manager.selectedSpaceID) }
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
    var spaceID: UUID? = nil
    @Environment(\.openWindow) private var openWindow

    @ViewBuilder
    var body: some View {
        if let spaceID {
            Button(String(localized: "Edit Space…", table: "Sidebar")) {
                afterMenu {
                    showSpaceSettings(.init(window: manager.settingsIdentity, space: spaceID))
                }
            }
            Divider()
        }
        if AppSettings.shared.spacesEnabled {
            Button {
                afterMenu {
                    guard AppSettings.shared.spacesEnabled else { return }
                    if let target = manager.addSpaceForSettings() { showSpaceSettings(target) }
                }
            } label: {
                Label(String(localized: "New Space…", table: "Sidebar"), systemImage: "square.stack.badge.plus")
            }
        }
        Button {
            afterMenu { manager.chooseFolders() }
        } label: {
            Label(String(localized: "Add Projects…", table: "Sidebar"), systemImage: "folder.badge.plus")
        }
        .keyboardShortcut(AppSettings.shared.shortcut(for: .addProjects))
        Button {
            afterMenu { manager.chooseSSHItems() }
        } label: {
            Label(String(localized: "Add SSH Files or Projects…", table: "Sidebar"), systemImage: "network")
        }
        .keyboardShortcut(AppSettings.shared.shortcut(for: .addSSHItems, allowingScopedOverrides: true))
    }

    private func showSpaceSettings(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        manager.application.pendingSpaceSettings = target
        openWindow(id: SettingsView.windowID)
    }

    private func afterMenu(_ action: @escaping @MainActor () -> Void) {
        guard let window = manager.attachedWindow else { return }
        // Attach native sheets only after AppKit has left menu tracking.
        DispatchQueue.main.async { [weak manager, weak window] in
            guard let manager, let window, manager.attachedWindow === window,
                  window.isKeyWindow, window.attachedSheet == nil, !manager.isClosed else { return }
            action()
        }
    }
}

private struct SidebarProjectRow<PanelActions: View>: View {
    let project: Project
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    let shortcutHint: String?
    let isSelected: Bool
    let listActive: Bool
    let focusRing: Bool
    let isContextTarget: Bool
    let onContextClick: () -> Void
    let onMenuClosed: () -> Void
    let select: () -> Void
    let close: () -> Void
    let toggle: () -> Void
    let spaceDestinations: [WorkspaceWindowModel.Space]
    let moveToSpace: (UUID) -> Void
    @ViewBuilder let panelActions: () -> PanelActions
    let drag: ProjectRowDrag
    let fontSize: Double

    @State private var isRootDropTarget = false
    @State private var remoteConnected: Bool?

    var body: some View {
        TreeRowSurface(depth: 0, scale: panelFontScale,
            isSelected: isSelected, listActive: listActive, focusRing: focusRing,
            contextRing: isContextTarget, isDropTarget: isRootDropTarget,
            leadingInset: 2, trailingInset: 2, outerInset: 0) { _, layout in
            HStack(spacing: 3) {
                Button(action: toggle) {
                    Image(systemName: project.filesRootExpanded == true ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10 * panelFontScale, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16 * panelFontScale, height: TreeRowStyle.rowHeight(panelFontScale))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(project.filesRootExpanded == true ? Text("Collapse") : Text("Expand"))
                .accessibilityIdentifier("bailey.project.disclosure")
                Button(action: select) {
                    rowContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("bailey.project.row")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityValue(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
                .accessibilityHint(project.filesRootExpanded == true ? Text("Collapse") : Text("Expand"))
                .help(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
            }
            .modifier(layout)
        }
        .modifier(drag)
        .onAppear { updateConnectionState() }
        .onReceive(NotificationCenter.default.publisher(for: SSHHostWorkspaces.connectionChanged)) { notification in
            if let host = project.sshHost, notification.object as? String == host { updateConnectionState() }
        }
        .background {
            let context = project.panelContext
            FileTreeNativeDragSurface(
                directory: context.cwd,
                isCurrent: {
                    !manager.isClosed && manager.selectedProject === project
                        && project.fileTree.syncedTarget(for: project.panelContext) == context.identity
                        && project.panelContext.connectionRevision == context.connectionRevision
                },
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
        .background {
            ContextMenuClickTarget(
                onContextClick: onContextClick,
                onMenuClosed: onMenuClosed
            )
        }
        .contextMenu {
            panelActions()
            Divider()
            if !spaceDestinations.isEmpty {
                MoveProjectToSpaceMenu(destinations: spaceDestinations, move: moveToSpace)
                Divider()
            }
            Button(String(localized: "Close Project", table: "Sidebar")) {
                close()
            }
            .keyboardShortcut(AppSettings.shared.shortcut(for: .closeProject, allowingScopedOverrides: true))
        }
    }

    private var rowContent: some View {
        HStack(spacing: 8) {
            Image(systemName: project.sshHost == nil ? "folder" : (remoteConnected == false ? "network.slash" : "network"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(remoteConnected == false ? .orange : (isSelected ? Color(nsColor: Theme.accent) : .secondary))
                .frame(width: max(14, fontSize))

            Text(project.name)
                .font(.system(size: projectTitleFontSize, weight: .medium))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)

            Spacer(minLength: 0)

            if let shortcutHint {
                Text(verbatim: shortcutHint)
                    .font(.system(size: supportingFontSize))
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
        }
        .padding(.trailing, 6)
    }

    private func updateConnectionState() {
        remoteConnected = project.sshHost.flatMap { SSHHostWorkspaces.connectionState(for: $0) }
    }

    private var supportingFontSize: Double {
        10 * panelFontScale
    }

    /// Match the file-tree label's designed 11.5 pt size while following the
    /// shared panel font-size setting.
    private var projectTitleFontSize: Double {
        11.5 * panelFontScale
    }

    private var panelFontScale: Double {
        PanelTypography.scale(for: fontSize)
    }
}

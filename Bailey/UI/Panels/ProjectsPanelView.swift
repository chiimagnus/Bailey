import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The window's single explorer, with one expandable root per project in the current Space.
struct ProjectFilesPanel: View {
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    private let settings = AppSettings.shared
    private let themeChanges = Theme.changes
    @State private var reorder = ProjectRowReorder()
    @State private var contextProjectID: UUID?
    @State private var keyboardOwner = TreeKeyboardOwner()
    @State private var keyboardFocused = false
    @State private var cursorProjectID: UUID?
    @Environment(\.controlActiveState) private var controlActiveState

    private var isListActive: Bool {
        guard let project = manager.selectedProject,
              let group = project.dock.group(containing: .files) else { return false }
        return project.filesRootExpanded != true && project.dock.activeGroupID == group.id && group.selected == .files
            && manager.attachedWindow?.isKeyWindow == true && NSApp.isActive
            && controlActiveState == .key && !manager.isCommandPaletteVisible
            && !manager.isSSHFolderPickerVisible
            && manager.attachedWindow?.attachedSheet == nil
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
                                    listActive: project.dock.activeGroup?.selected == .files && manager.selectedProject === project && controlActiveState == .key,
                                    focusRing: keyboardFocused && listActive
                                        && cursorProjectID == project.id,
                                    isContextTarget: contextProjectID == project.id,
                                    onContextClick: { contextProjectID = project.id },
                                    onMenuClosed: {
                                        if contextProjectID == project.id { contextProjectID = nil }
                                    },
                                    select: {
                                        contextProjectID = nil
                                        cursorProjectID = project.id
                                        manager.selectProject(id: project.id)
                                        if project.filesRootExpanded != true { keyboardOwner.focus() }
                                    },
                                    close: { manager.close(project) },
                                    toggle: { project.filesRootExpanded = !(project.filesRootExpanded ?? false) },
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
                                    ProjectFilesRows(manager: manager, project: project, git: git, viewport: viewport)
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
                .onChange(of: cursorProjectID) { _, id in
                    guard keyboardFocused, let id else { return }
                    let lowerEdge = geometry.frame(in: .global).maxY - SpaceSwitcher.clearance
                    let needsClearance = settings.spacesEnabled
                        && (reorder.frames[id]?.bounds.maxY ?? .infinity) > lowerEdge
                    viewport.proxy.scrollTo(id, anchor: needsClearance ? .center : nil)
                }
            }
        }
        .background {
            TreeKeyboardHost(
                owner: keyboardOwner, onKeyDown: handleProjectKey,
                onFocusChanged: { keyboardFocused = $0 },
                onAttachedToWindow: focusProjectList
            )
        }
        .environment(\.panelFontScale, CGFloat(PanelTypography.scale(for: settings.panelFontSize)))
        .environment(\.font, .system(size: CGFloat(settings.panelFontSize)))
        .accessibilityIdentifier("bailey.files.projects")
        .onAppear { focusProjectList() }
        .onChange(of: listActive) { _, active in
            if active { focusProjectList() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: manager.selectedProjectID) { _, id in
            contextProjectID = nil
            if keyboardFocused { cursorProjectID = id }
        }
        .onChange(of: ids) { _, ids in
            let valid = Set(ids)
            if let cursorProjectID, !valid.contains(cursorProjectID) {
                self.cursorProjectID = manager.selectedProjectID.flatMap {
                    valid.contains($0) ? $0 : nil
                } ?? ids.first
            }
            if let contextProjectID, !valid.contains(contextProjectID) {
                self.contextProjectID = nil
            }
            if let source = reorder.source, !valid.contains(source) { reorder.cancel(source) }
            reorder.frames = reorder.frames.filter { valid.contains($0.key) }
        }
        .onDisappear { reorder.cancel() }
    }

    private func focusProjectList() {
        guard isListActive else { return }
        if cursorProjectID == nil { cursorProjectID = manager.selectedProjectID }
        keyboardOwner.focus()
    }

    private func handleProjectKey(_ event: NSEvent) -> Bool {
        guard keyboardOwner.view?.window?.firstResponder === keyboardOwner.view,
              isListActive, !manager.displayedProjects.isEmpty,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return false }
        let projects = manager.displayedProjects
        let index = cursorProjectID.flatMap { id in projects.firstIndex { $0.id == id } }
            ?? projects.firstIndex { $0.id == manager.selectedProjectID } ?? 0
        switch event.keyCode {
        case 125, 126: // Down / Up
            let offset = event.keyCode == 125 ? 1 : -1
            cursorProjectID = projects[max(0, min(projects.count - 1, index + offset))].id
        case 124: // Right Arrow
            projects[index].filesRootExpanded = true
        case 36, 49, 76: // Return / Space
            let targetID = projects[index].id
            cursorProjectID = targetID
            manager.selectProject(id: targetID)
        case 53: break // Escape leaves the keyboard cursor in place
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

    @State private var isHovering = false
    @State private var isRootDropTarget = false
    @State private var remoteConnected: Bool?

    var body: some View {
        HStack(spacing: 3) {
            Button(action: toggle) {
                Image(systemName: project.filesRootExpanded == true ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10 * panelFontScale, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(project.filesRootExpanded == true ? Text("Collapse") : Text("Expand"))
            .accessibilityIdentifier("bailey.project.disclosure")
            Button(action: select) {
                rowContent
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bailey.project.row")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityValue(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
            .help(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
        }
        .modifier(drag)
        .modifier(RowHighlightStyle(
            isSelected: isSelected, listActive: listActive,
            focusRing: focusRing, contextRing: isContextTarget,
            hovering: isHovering, cornerRadius: 6
        ))
        .onHover { isHovering = $0 }
        .onAppear { updateConnectionState() }
        .onReceive(NotificationCenter.default.publisher(for: SSHHostWorkspaces.connectionChanged)) { notification in
            if let host = project.sshHost, notification.object as? String == host { updateConnectionState() }
        }
        .background {
            if isRootDropTarget {
                RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.24))
            }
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

            // Keep the hint's width when the close button replaces it on hover.
            ZStack(alignment: .trailing) {
                if let shortcutHint {
                    Text(verbatim: shortcutHint)
                        .font(.system(size: supportingFontSize))
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                        .opacity(isHovering ? 0 : 1)
                        .accessibilityHidden(isHovering)
                }
                if isHovering {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                }
            }
            .frame(minWidth: 24, minHeight: 16, alignment: .trailing)
        }
        .padding(.trailing, 6)
        .frame(minHeight: 24 * panelFontScale)
        .contentShape(RoundedRectangle(cornerRadius: 6))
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

import AppKit
import SwiftUI

/// Movable project-list panel; its workspace tab is the normal dock tab.
struct ProjectsPanelView: View {
    let manager: WorkspaceWindowModel
    private let settings = AppSettings.shared
    private let themeChanges = Theme.changes
    @State private var draggedProjectID: UUID?
    @State private var contextProjectID: UUID?
    @State private var projectFrames: [UUID: CGRect] = [:]
    @State private var keyboardOwner = TreeKeyboardOwner()
    @State private var keyboardFocused = false
    @State private var cursorProjectID: UUID?
    @Environment(\.controlActiveState) private var controlActiveState

    private var isListActive: Bool {
        guard let project = manager.selectedProject,
              let group = project.dock.group(containing: .projects) else { return false }
        return project.dock.activeGroupID == group.id && group.selected == .projects
            && manager.attachedWindow?.isKeyWindow == true && NSApp.isActive
            && controlActiveState == .key && !manager.isCommandPaletteVisible
            && !manager.isSSHFolderPickerVisible
            && manager.attachedWindow?.attachedSheet == nil
    }

    var body: some View {
        let _ = themeChanges.revision
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(manager.displayedProjects.enumerated()), id: \.element.id) { index, project in
                            SidebarProjectRow(
                                project: project,
                                index: index,
                                isSelected: project.id == manager.selectedProjectID,
                                listActive: isListActive,
                                focusRing: keyboardFocused && isListActive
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
                                    keyboardOwner.focus()
                                },
                                close: { manager.close(project) },
                                spaceDestinations: settings.spacesEnabled
                                    ? manager.spaces.filter { $0.id != manager.selectedSpaceID } : [],
                                moveToSpace: { manager.moveProject(project.id, toSpace: $0) },
                                panelActions: { ProjectsPanelMenu(manager: manager) },
                                isDragging: draggedProjectID == project.id,
                                onDrag: { updateProjectDrag(source: project.id, location: $0) },
                                onDragEnded: endProjectDrag,
                                fontSize: settings.panelFontSize
                            )
                            .id(project.id)
                            .background {
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: ProjectFramePreferenceKey.self,
                                        value: [project.id: proxy.frame(in: .global)]
                                    )
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .padding(.bottom, settings.spacesEnabled ? SpaceSwitcher.clearance : 0)
                    .frame(maxWidth: .infinity, minHeight: viewport.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .contextMenu { ProjectsPanelMenu(manager: manager) }
                }
                .onChange(of: cursorProjectID) { _, id in
                    guard keyboardFocused, let id else { return }
                    let lowerEdge = viewport.frame(in: .global).maxY - SpaceSwitcher.clearance
                    let needsClearance = settings.spacesEnabled
                        && (projectFrames[id]?.maxY ?? .infinity) > lowerEdge
                    proxy.scrollTo(id, anchor: needsClearance ? .center : nil)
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
        .accessibilityIdentifier("bailey.space.panel.list")
        .onAppear { focusProjectList() }
        .onChange(of: isListActive) { _, active in
            if active { focusProjectList() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onPreferenceChange(ProjectFramePreferenceKey.self) { projectFrames = $0 }
        .onChange(of: manager.selectedProjectID) { _, id in
            contextProjectID = nil
            if keyboardFocused { cursorProjectID = id }
        }
        .onChange(of: manager.displayedProjects.map(\.id)) { _, ids in
            let valid = Set(ids)
            if let cursorProjectID, !valid.contains(cursorProjectID) {
                self.cursorProjectID = manager.selectedProjectID.flatMap {
                    valid.contains($0) ? $0 : nil
                } ?? ids.first
            }
            if let contextProjectID, !valid.contains(contextProjectID) {
                self.contextProjectID = nil
            }
            if let draggedProjectID, !valid.contains(draggedProjectID) {
                endProjectDrag()
            }
            projectFrames = projectFrames.filter { valid.contains($0.key) }
        }
        .onDisappear {
            if draggedProjectID != nil { endProjectDrag() }
        }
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
        case 36, 49, 76: // Return / Space
            let targetID = projects[index].id
            cursorProjectID = targetID
            manager.selectProject(id: targetID)
        case 53: break // Escape leaves the keyboard cursor in place
        default: return false
        }
        return true
    }

    private func updateProjectDrag(source: UUID, location: CGPoint) {
        guard manager.displayedProjects.contains(where: { $0.id == source }) else {
            endProjectDrag()
            return
        }
        draggedProjectID = source
        NSCursor.closedHand.set()
        guard let target = projectFrames.first(where: {
            $0.key != source && $0.value.contains(location)
        })?.key else { return }
        withAnimation(.easeInOut(duration: 0.12)) {
            manager.moveDisplayedProject(source, to: target)
        }
    }

    private func endProjectDrag() {
        draggedProjectID = nil
        NSCursor.arrow.set()
    }
}

/// The window owns the switcher; project changes do not remount it.
struct SpaceSwitcher: View {
    static let height: CGFloat = 24
    static let bottomInset: CGFloat = 4
    static let sideInset: CGFloat = 6
    static let clearance = height + bottomInset
    private static let itemWidth: CGFloat = 28

    let manager: WorkspaceWindowModel
    let availableWidth: CGFloat
    @State private var scrollPosition = ScrollPosition()
    @State private var hoveredSpaceID: UUID?

    var body: some View {
        let spaces = manager.spaces
        let selection = manager.selectedSpaceID
        let hoveredIndex = spaces.firstIndex { $0.id == hoveredSpaceID }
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
        .workspaceFloatingSurface(cornerRadius: 7)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Space", table: "Interface"))
        .accessibilityIdentifier("bailey.projects.spacePicker")
        .contextMenu { ProjectsPanelMenu(manager: manager, spaceID: manager.selectedSpaceID) }
        .tooltip(forHoveredText: hoveredIndex.map { spaces[$0].displayName },
                 shortcut: hoveredIndex.flatMap(WorkspaceWindowModel.Space.directShortcut(at:)))
    }

    private func buttons(_ spaces: [WorkspaceWindowModel.Space], selection: UUID) -> some View {
        HStack(spacing: 0) {
            ForEach(spaces) { space in
                let selected = space.id == selection
                Button { manager.selectSpace(space.id) } label: {
                    SpaceGlyph(icon: space.icon)
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(width: Self.itemWidth, height: 20)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Color.primary.opacity(0.12))
                            }
                        }
                        .frame(width: Self.itemWidth, height: Self.height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        hoveredSpaceID = space.id
                    } else if hoveredSpaceID == space.id {
                        hoveredSpaceID = nil
                    }
                }
                .accessibilityLabel(space.displayName)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("bailey.projects.space")
            }
        }
    }
}

private struct ProjectsPanelMenu: View {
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
            if manager.canRemoveSpace(spaceID) {
                Button(role: .destructive) {
                    manager.removeSpace(spaceID)
                } label: {
                    Text(String(localized: "Remove Empty Space", table: "Sidebar"))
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
        .keyboardShortcut("a", modifiers: [.command, .shift])
        Button {
            afterMenu { manager.chooseSSHItems() }
        } label: {
            Label(String(localized: "Add SSH Files or Projects…", table: "Sidebar"), systemImage: "network")
        }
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

private struct ProjectFramePreferenceKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

private struct SidebarProjectRow<PanelActions: View>: View {
    let project: Project
    let index: Int
    let isSelected: Bool
    let listActive: Bool
    let focusRing: Bool
    let isContextTarget: Bool
    let onContextClick: () -> Void
    let onMenuClosed: () -> Void
    let select: () -> Void
    let close: () -> Void
    let spaceDestinations: [WorkspaceWindowModel.Space]
    let moveToSpace: (UUID) -> Void
    @ViewBuilder let panelActions: () -> PanelActions
    let isDragging: Bool
    let onDrag: (CGPoint) -> Void
    let onDragEnded: () -> Void
    let fontSize: Double

    @State private var isHovering = false

    var body: some View {
        Button(action: select) {
            rowContent
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("bailey.project.row")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .highPriorityGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { onDrag($0.location) }
                .onEnded { _ in onDragEnded() }
        )
        .opacity(isDragging ? 0.65 : 1)
        .modifier(RowHighlightStyle(
            isSelected: isSelected, listActive: listActive,
            focusRing: focusRing, contextRing: isContextTarget,
            hovering: isHovering, cornerRadius: 6
        ))
        .onHover { isHovering = $0 }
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
                Menu(String(localized: "Move to Space", table: "Sidebar")) {
                    ForEach(spaceDestinations) { space in
                        Button(space.displayName) { moveToSpace(space.id) }
                    }
                }
                Divider()
            }
            Button(String(localized: "Close Project", table: "Sidebar")) {
                close()
            }
        }
    }

    private var rowContent: some View {
        HStack(spacing: 8) {
            Image(systemName: project.sshHost == nil ? "folder" : "network")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isSelected ? Color(nsColor: Theme.accent) : .secondary)
                .frame(width: max(14, fontSize))

            VStack(alignment: .leading, spacing: 1) {
                Text(project.name)
                    .font(.system(size: projectTitleFontSize))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                subtitle
            }

            Spacer(minLength: 0)

            // Fixed trailing slot: close and the ⌘1–9 hint share the same
            // width so hover does not reflow the row.
            ZStack(alignment: .trailing) {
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
                } else if index < 9 {
                    Text(verbatim: "⌘\(index + 1)")
                        .font(.system(size: supportingFontSize))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: 24, height: 16, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var subtitle: some View {
        if let host = project.sshHost {
            Text(String(localized: "SSH · \(host)", table: "Sidebar"))
                .font(.system(size: supportingFontSize))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        } else {
            Text(project.customDirectory)
                .font(.system(size: supportingFontSize))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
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

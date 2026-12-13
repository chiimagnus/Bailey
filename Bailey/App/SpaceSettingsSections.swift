import AppKit
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

/// Views of the window-owned model, not a second set of Space preferences.
struct SettingsSpaceSections: View {
    let application: WorkspaceApplication
    let detail: WorkspaceApplication.SpaceSettingsTarget?
    let openSpace: (WorkspaceApplication.SpaceSettingsTarget) -> Void
    let isDeletingSpace: Bool
    let restoreShortcut: ShortcutBinding?
    let deleteSpace: (WorkspaceApplication.SpaceSettingsTarget) -> Void
    let openSSHProject: (WorkspaceApplication.SpaceSettingsTarget) -> Void
    @State private var windows: [WorkspaceWindowModel] = []
    @State private var selectedWindow: UUID?
    @State private var reorder = ProjectRowReorder()

    private var owner: WorkspaceWindowModel? {
        windows.first { $0.settingsIdentity == (detail?.window ?? selectedWindow) }
    }

    var body: some View {
        Group {
            if let owner {
                Group {
                    if let detail {
                        if let space = owner.space(withID: detail.space) {
                            spaceDetails(space, in: owner)
                        } else { unavailableSpace }
                    } else {
                        spaceList(in: owner)
                    }
                }
                .focusedSceneValue(\.baileySettingsReopenOwner, owner)
            } else if detail != nil {
                unavailableSpace
            } else {
                Section {
                    Text(String(localized: "Open a workspace window to see its spaces.", table: "Settings"))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { refreshWindows() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshWindows()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            refreshWindows(excluding: note.object as? NSWindow)
        }
        .onChange(of: detail, initial: true) { previous, target in
            if let target { selectedWindow = target.window }
            if previous != target { reorder.cancel() }
        }
    }

    private var unavailableSpace: some View {
        Section {
            Text(String(localized: "This space is no longer available.", table: "Settings"))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func spaceList(in owner: WorkspaceWindowModel) -> some View {
        if windows.count > 1 {
            Section {
                Picker(String(localized: "Workspace Window", table: "Settings"), selection: $selectedWindow) {
                    ForEach(Array(windows.enumerated()), id: \.offset) { index, window in
                        Text(String(localized: "Window \(index + 1) · \(window.windowTitle)", table: "Settings"))
                            .tag(Optional(window.settingsIdentity))
                    }
                }
                .accessibilityIdentifier("bailey.settings.spaceWindow")
            }
        }
        Section {
            ForEach(owner.spaces) { space in
                let target = WorkspaceApplication.SpaceSettingsTarget(window: owner.settingsIdentity, space: space.id)
                SpaceReorderRow(
                    item: .init(window: owner.settingsIdentity, id: space.id),
                    name: space.displayName, canReorder: owner.spaces.count > 1,
                    moveFrom: { owner.moveSpace($0, to: space.id) },
                    moveBy: { offset in
                        guard let index = owner.spaces.firstIndex(where: { $0.id == space.id }),
                              owner.spaces.indices.contains(index + offset) else { return }
                        owner.moveSpace(space.id, to: owner.spaces[index + offset].id)
                    }
                ) {
                    Button {
                        openSpace(target)
                    } label: {
                        HStack(spacing: 10) {
                            SpaceIconSwatch(icon: space.icon)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(space.displayName).lineLimit(1)
                                Text(projectCount(owner.projects(inSpace: space.id).count))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bailey.settings.spaceRow")
                }

            }
            Button {
                if let target = owner.addSpaceForSettings() { openSpace(target) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .frame(width: 32, height: 32)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        .padding(.leading, SpaceReorderRow<Text>.leadingInset)
                        .accessibilityHidden(true)
                    Text(String(localized: "Add Space", table: "Settings"))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bailey.settings.addSpace")
        } footer: {
            Text(String(localized: "Drag spaces to reorder them.", table: "Settings"))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func spaceDetails(_ space: WorkspaceWindowModel.Space, in owner: WorkspaceWindowModel) -> some View {
        let projects = owner.projects(inSpace: space.id)
        let previewOffsets = reorder.previewOffsets(projects)
        Section {
            SpaceIdentityRow(owner: owner, space: space)
                .id(detail)
        }
        Section(String(localized: "Projects", table: "Settings")) {
            ForEach(Array(projects.enumerated()), id: \.element.id) { slot, project in
                SpaceProjectSettingsRow(owner: owner, space: space.id, project: project,
                                        canReorder: projects.count > 1) { enabled in
                    ProjectRowDrag(reorder: $reorder, id: project.id, enabled: enabled,
                        ids: { owner.projects(inSpace: space.id).map(\.id) },
                        move: { owner.moveProject(project.id, to: $0, inSpace: space.id) }
                    )
                }
                .projectRowLayout(project.id, slot: slot, previewOffset: previewOffsets[project.id, default: 0], reorder: $reorder)
            }
            Menu {
                Button(String(localized: "Add Local Folder…", table: "Settings")) {
                    addLocalProject(to: .init(window: owner.settingsIdentity, space: space.id))
                }
                Button(String(localized: "Add SSH Project…", table: "Settings")) {
                    openSSHProject(.init(window: owner.settingsIdentity, space: space.id))
                }
            } label: {
                Label(String(localized: "Add Project", table: "Settings"), systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("bailey.settings.spaceAddProject")
        }
        if owner.canRemoveSpace(space.id) {
            Section {
                LabeledContent {
                    Button(role: .destructive) {
                        deleteSpace(.init(window: owner.settingsIdentity, space: space.id))
                    } label: {
                        Text(String(localized: "Delete…", table: "Settings"))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDeletingSpace)
                    .accessibilityIdentifier("bailey.settings.deleteSpace")
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "Delete Space", table: "Settings"))
                        spaceRestorationNote
                    }
                }
            }
        }
    }

    private var spaceRestorationNote: some View {
        let consequence = String(localized: "Closes its projects.", table: "Settings")
        let description = if let restoreShortcut {
            String(localized: "Closes its projects. Press \(restoreShortcut.displayText) to restore the space.", table: "Settings")
        } else { consequence }

        return ViewThatFits(in: .horizontal) {
            if let restoreShortcut {
                HStack(spacing: 3) {
                    Text(verbatim: consequence)
                    let keys = restoreShortcut.keycaps
                    ForEach(keys.indices, id: \.self) { index in
                        ConfirmationKeycap(text: keys[index])
                    }
                    Text("brings it back.", tableName: "Settings")
                }
            }
            Text(verbatim: description)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
        .accessibilityIdentifier("bailey.settings.spaceRestorationNote")
    }

    private func addLocalProject(to target: WorkspaceApplication.SpaceSettingsTarget) {
        guard let settingsWindow = NSApp.keyWindow else { return }
        DispatchQueue.main.async { [weak settingsWindow] in
            guard let settingsWindow, settingsWindow.isVisible,
                  settingsWindow.attachedSheet == nil, application.spaceOwner(for: target) != nil else { return }
            WorkspaceNativeDialogs.chooseFolders(in: settingsWindow) { urls in
                application.spaceOwner(for: target)?.addLocalFolders(urls, toSpace: target.space)
            }
        }
    }

    private func projectCount(_ count: Int) -> String {
        if count == 0 { return String(localized: "No projects", table: "Settings") }
        if count == 1 { return String(localized: "1 project", table: "Settings") }
        return String(localized: "\(count) projects", table: "Settings")
    }

    private func refreshWindows(excluding closingWindow: NSWindow? = nil) {
        let current = application.workspaceWindowsForSettings(excluding: closingWindow)
        windows = current
        guard !current.contains(where: { $0.settingsIdentity == selectedWindow }) else { return }
        let front = NSApp.orderedWindows.lazy.compactMap { candidate in
            current.first { $0.attachedWindow === candidate }
        }.first ?? current.first
        selectedWindow = front?.settingsIdentity
    }
}


private struct SpaceProjectSettingsRow: View {
    let owner: WorkspaceWindowModel
    let space: UUID
    let project: Project
    let canReorder: Bool
    let drag: (Bool) -> ProjectRowDrag
    @State private var renaming = false
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            SpaceReorderGrip(name: project.name, canReorder: canReorder, moveBy: move)
            Image(systemName: project.sshHost == nil ? "folder" : "network")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Group {
                if renaming {
                    TextField(String(localized: "Project Name", table: "Settings"), text: $name,
                              prompt: Text(project.defaultName))
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($nameFocused)
                        .onAppear { nameFocused = true }
                        .onSubmit { finishRename() }
                        .onExitCommand { renaming = false }
                        .accessibilityIdentifier("bailey.settings.projectName")
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name).lineLimit(1)
                        Text(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(project.name)
                    .accessibilityValue(project.customDirectory)
                    .accessibilityIdentifier("bailey.settings.spaceProject")
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .modifier(drag(canReorder && !renaming))
        .contextMenu {
            Button(String(localized: "Rename Project…", table: "Settings")) {
                name = project.customName ?? project.name
                renaming = true
            }
            if owner.spaces.count > 1 {
                MoveProjectToSpaceMenu(destinations: owner.spaces.filter { $0.id != space }) {
                    owner.moveProject(project.id, toSpace: $0)
                }
            }
            Divider()
            Button(String(localized: "Remove Project", table: "Settings"), role: .destructive) {
                owner.close(project)
            }
        }
        .onChange(of: nameFocused) { _, focused in if !focused { finishRename() } }
        .onDisappear(perform: finishRename)
        .background(SettingsWindowEvent(name: NSWindow.willCloseNotification, action: finishRename))
    }

    private func finishRename() {
        guard renaming else { return }
        renaming = false
        guard !owner.isClosed, owner.projects(inSpace: space).contains(where: { $0 === project }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        project.customName = trimmed.isEmpty || trimmed == project.defaultName ? nil : trimmed
    }

    private func move(_ offset: Int) {
        let siblings = owner.projects(inSpace: space)
        guard let index = siblings.firstIndex(where: { $0 === project }),
              siblings.indices.contains(index + offset) else { return }
        owner.moveProject(project.id, to: siblings[index + offset].id, inSpace: space)
    }
}

private struct SpaceIdentityRow: View {
    let owner: WorkspaceWindowModel
    let space: WorkspaceWindowModel.Space
    @FocusState private var nameFocused: Bool
    @State private var name = ""

    var body: some View {
        HStack(spacing: 12) {
            SpaceIconButton(icon: Binding(get: { space.icon }, set: { owner.updateSpace(space.id, icon: $0) }))
            TextField(String(localized: "Space Name", table: "Sidebar"), text: $name,
                      prompt: Text(space.displayName))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($nameFocused)
                .accessibilityIdentifier("bailey.projects.space.name")
                .onSubmit { commitName(); nameFocused = false }
        }
        .padding(.vertical, 4)
        .onChange(of: space.name, initial: true) { _, saved in
            if !nameFocused { name = saved }
        }
        .onChange(of: nameFocused) { _, focused in
            if !focused { commitName() }
        }
        .onDisappear(perform: commitName)
        .background(SettingsWindowEvent(name: NSWindow.willCloseNotification, action: commitName))
    }

    private func commitName() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { owner.updateSpace(space.id, name: trimmed) }
        name = owner.space(withID: space.id)?.name ?? space.name
    }
}

nonisolated struct SpaceReorderItem: Codable, Transferable {
    let window: UUID
    let id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "chiimagnus.bailey.settings-order", conformingTo: .data))
            .visibility(.ownProcess)
    }

    func sourceID(from items: [Self]) -> UUID? {
        guard items.count == 1, let source = items.first, source.window == window,
              source.id != id else { return nil }
        return source.id
    }
}

private struct SpaceReorderRow<Content: View>: View {
    static var leadingInset: CGFloat { SpaceReorderGrip.width + 8 }

    let item: SpaceReorderItem
    let name: String
    let canReorder: Bool
    let moveFrom: (UUID) -> Bool
    let moveBy: (Int) -> Void
    @ViewBuilder let content: () -> Content
    @State private var isDropTarget = false

    var body: some View {
        HStack(spacing: 8) {
            let grip = SpaceReorderGrip(name: name, canReorder: canReorder, moveBy: moveBy)
            if canReorder {
                grip.draggable(item) { Text(name).padding(6) }
            } else {
                grip
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isDropTarget && canReorder {
                RoundedRectangle(cornerRadius: 6).fill(.tint.opacity(0.12))
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: SpaceReorderItem.self) { items, _ in
            guard canReorder, let source = item.sourceID(from: items) else { return false }
            return moveFrom(source)
        } isTargeted: { isDropTarget = $0 }
    }

}

private struct SpaceReorderGrip: View {
    static let width: CGFloat = 28

    let name: String
    let canReorder: Bool
    let moveBy: (Int) -> Void

    var body: some View {
        if canReorder {
            dots
                .pointerStyle(.grabIdle)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("bailey.settings.spaceGrip")
                .accessibilityLabel(String(localized: "Reorder \(name)", table: "Settings"))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .decrement: moveBy(-1)
                    case .increment: moveBy(1)
                    @unknown default: break
                    }
                }
        } else {
            dots.accessibilityHidden(true)
        }
    }

    private var dots: some View {
        Canvas { context, size in
            for x in [-2.0, 2.0] {
                for y in [-4.0, 0, 4] {
                    let dot = CGRect(x: size.width / 2 + x - 1, y: size.height / 2 + y - 1, width: 2, height: 2)
                    context.fill(Path(ellipseIn: dot), with: .foreground)
                }
            }
        }
        .foregroundStyle(.tertiary)
        .frame(width: Self.width, height: 36)
        .contentShape(Rectangle())
    }
}

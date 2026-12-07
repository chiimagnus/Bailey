import AppKit
import Observation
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
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(manager.activeSpaceProjects.enumerated()), id: \.element.id) { index, project in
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
                                spaceDestinations: manager.spaces.filter { $0.id != manager.selectedSpaceID },
                                moveToSpace: { manager.moveProject(project.id, toSpace: $0) },
                                panelActions: { panelActions },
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
                }
                .onChange(of: cursorProjectID) { _, id in
                    if keyboardFocused, let id { proxy.scrollTo(id) }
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
            .contextMenu { panelActions }
            .onAppear { focusProjectList() }
            .onChange(of: isListActive) { _, active in
                if active { focusProjectList() }
            }

            spaceSwitcher
                .padding(.horizontal, 6)
                .frame(height: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onPreferenceChange(ProjectFramePreferenceKey.self) { projectFrames = $0 }
        .onChange(of: manager.selectedProjectID) { _, id in
            contextProjectID = nil
            if keyboardFocused { cursorProjectID = id }
        }
        .onChange(of: manager.activeSpaceProjects.map(\.id)) { _, ids in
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

    private var spaceSwitcher: some View {
        GeometryReader { proxy in
            if CGFloat(manager.spaces.count * 26 - 4) <= proxy.size.width {
                spaceButtons.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView(.horizontal) { spaceButtons }
                        .scrollIndicators(.hidden)
                        .accessibilityIdentifier("bailey.projects.spaces")
                        .onChange(of: manager.selectedSpaceID, initial: true) { _, selected in
                            scroll.scrollTo(selected, anchor: .center)
                        }
                }
            }
        }
    }

    private var spaceButtons: some View {
        HStack(spacing: 4) {
        ForEach(manager.spaces) { space in
            let current = space.id == manager.selectedSpaceID
            Button {
                manager.selectSpace(space.id)
            } label: {
                SpaceGlyph(space: space)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(current ? .primary : .secondary)
                    .frame(width: 22, height: 20)
                    .background(current ? Color.primary.opacity(0.075) : .clear,
                                in: RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(space.displayName)
            .accessibilityLabel(space.displayName)
            .accessibilityValue(space.iconLabel)
            .accessibilityIdentifier("bailey.projects.space")
            .accessibilityAddTraits(current ? .isSelected : [])
            .contextMenu {
                Button(String(localized: "Edit Space…", table: "Sidebar")) {
                    afterMenu { editSpace(space) }
                }
                Divider()
                panelActions
                if manager.canRemoveSpace(space.id) {
                    Divider()
                    Button(role: .destructive) {
                        manager.removeSpace(space.id)
                    } label: {
                        Text(String(localized: "Remove Empty Space", table: "Sidebar"))
                    }
                }
            }
            .id(space.id)
        }
        }
    }

    @ViewBuilder
    private var panelActions: some View {
        Button {
            afterMenu { editSpace(nil) }
        } label: {
            Label(String(localized: "New Space…", table: "Sidebar"), systemImage: "square.stack.badge.plus")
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

    private func afterMenu(_ action: @escaping @MainActor () -> Void) {
        guard let window = manager.attachedWindow else { return }
        // Attach native sheets only after AppKit has left menu tracking.
        DispatchQueue.main.async { [weak manager, weak window] in
            guard let manager, let window, manager.attachedWindow === window,
                  window.isKeyWindow, window.attachedSheet == nil, !manager.isClosed else { return }
            action()
        }
    }

    private func editSpace(_ space: WorkspaceWindowModel.Space?) {
        guard let window = manager.attachedWindow, window.isKeyWindow,
              window.attachedSheet == nil else { return }
        let editor = SpaceEditorDialog(space: space)
        editor.alert.beginSheetModal(for: window) { [weak manager, weak window] response in
            guard response == .alertFirstButtonReturn, let manager, let window,
                  manager.attachedWindow === window, !manager.isClosed,
                  let icon = editor.resolvedIcon else { return }
            if let space {
                manager.updateSpace(space.id, name: editor.name.stringValue, icon: icon)
            } else {
                manager.addSpace(named: editor.name.stringValue, icon: icon)
            }
        }
    }

    private func focusProjectList() {
        guard isListActive else { return }
        if cursorProjectID == nil { cursorProjectID = manager.selectedProjectID }
        keyboardOwner.focus()
    }

    private func handleProjectKey(_ event: NSEvent) -> Bool {
        guard keyboardOwner.view?.window?.firstResponder === keyboardOwner.view,
              isListActive, !manager.activeSpaceProjects.isEmpty,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return false }
        let projects = manager.activeSpaceProjects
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
        guard manager.activeSpaceProjects.contains(where: { $0.id == source }) else {
            endProjectDrag()
            return
        }
        draggedProjectID = source
        NSCursor.closedHand.set()
        guard let target = projectFrames.first(where: {
            $0.key != source && $0.value.contains(location)
        })?.key else { return }
        withAnimation(.easeInOut(duration: 0.12)) {
            manager.moveProject(source, to: target)
        }
    }

    private func endProjectDrag() {
        draggedProjectID = nil
        NSCursor.arrow.set()
    }
}

/// Both controls edit one draft, committed only after confirming the sheet.
@MainActor @Observable
private final class SpaceIconDraft {
    var input: String { didSet { onChange?() } }
    @ObservationIgnored var onChange: (() -> Void)?

    init(icon: String) {
        input = icon == WorkspaceWindowModel.Space.defaultIcon ? "" : icon
    }

    var resolvedIcon: String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? WorkspaceWindowModel.Space.defaultIcon
            : WorkspaceWindowModel.Space.validatedIcon(text)
    }
}

private struct SpaceEmojiPicker: View {
    @Bindable var draft: SpaceIconDraft
    @State private var query = ""
    private let columns = Array(repeating: GridItem(.fixed(30), spacing: 4), count: 8)

    var body: some View {
        let matches = SpaceEmojiCatalog.matching(query)
        VStack(alignment: .leading, spacing: 7) {
            TextField(String(localized: "Search Emoji", table: "Sidebar"), text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("bailey.projects.space.emojiSearch")
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 3) {
                        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            tile(
                                WorkspaceWindowModel.Space.defaultIcon,
                                label: String(localized: "Default Icon", table: "Sidebar"),
                                isDefault: true
                            )
                        }
                        ForEach(matches) { entry in
                            tile(entry.glyph, label: entry.name)
                        }
                    }
                    .id("emojiGridTop")
                }
                .frame(height: 190)
                .accessibilityIdentifier("bailey.projects.space.iconGrid")
                .onChange(of: query) { scroll.scrollTo("emojiGridTop", anchor: .top) }
                .overlay {
                    if matches.isEmpty && !query.isEmpty {
                        Text(String(localized: "No matching Emoji", table: "Sidebar"))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            TextField(String(localized: "Or paste an emoji", table: "Sidebar"), text: $draft.input)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(String(localized: "Custom Emoji", table: "Sidebar"))
                .accessibilityIdentifier("bailey.projects.space.emoji")
        }
        .frame(width: 288)
    }

    private func tile(_ value: String, label: String, isDefault: Bool = false) -> some View {
        let selected = draft.resolvedIcon == value
        return Button {
            draft.input = isDefault ? "" : value
        } label: {
            Group {
                if isDefault { Image(systemName: value).font(.system(size: 15)) }
                else { Text(verbatim: value).font(.system(size: 18)) }
            }
            .frame(width: 30, height: 30)
            .background(selected ? Color.accentColor.opacity(0.17) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("bailey.projects.space.icon." + value)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private final class SpaceEditorDialog: NSObject, NSTextFieldDelegate {
    let alert = NSAlert()
    let name: NSTextField
    private let draft: SpaceIconDraft
    private let preservesDefaultName: Bool

    var resolvedIcon: String? { draft.resolvedIcon }

    init(space: WorkspaceWindowModel.Space?) {
        name = NSTextField(string: space?.name ?? "")
        draft = SpaceIconDraft(icon: space?.icon ?? WorkspaceWindowModel.Space.defaultIcon)
        preservesDefaultName = space?.name.isEmpty == true
        super.init()

        alert.messageText = space == nil
            ? String(localized: "New Space…", table: "Sidebar")
            : String(localized: "Edit Space…", table: "Sidebar")
        let nameLabel = String(localized: "Space Name", table: "Sidebar")
        name.setAccessibilityLabel(nameLabel)
        name.setAccessibilityIdentifier("bailey.projects.space.name")
        name.placeholderString = preservesDefaultName ? space?.displayName : nameLabel
        name.delegate = self

        let nameRow = NSStackView(views: [NSTextField(labelWithString: nameLabel), name])
        nameRow.alignment = .firstBaseline
        nameRow.spacing = 10
        let heading = NSTextField(labelWithString: String(localized: "Space Icon", table: "Sidebar"))
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        heading.textColor = .secondaryLabelColor

        let picker = NSHostingView(rootView: SpaceEmojiPicker(draft: draft))
        let body = NSStackView(views: [nameRow, heading, picker])
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 7
        nameRow.widthAnchor.constraint(equalTo: picker.widthAnchor).isActive = true
        body.setCustomSpacing(12, after: nameRow)
        body.frame = NSRect(origin: .zero, size: body.fittingSize)
        alert.accessoryView = body
        alert.window.initialFirstResponder = name
        alert.addButton(withTitle: String(localized: "Save Space", table: "Sidebar"))
        alert.addButton(withTitle: String(localized: "Cancel", table: "Sidebar"))
        draft.onChange = { [weak self] in self?.validate() }
        validate()
    }

    func controlTextDidChange(_ notification: Notification) {
        validate()
    }

    private func validate() {
        let hasName = !name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.buttons.first?.isEnabled = (preservesDefaultName || hasName) && resolvedIcon != nil
    }
}

struct SpaceGlyph: View {
    let space: WorkspaceWindowModel.Space

    var body: some View {
        if let symbol = space.systemIcon {
            Image(systemName: symbol.rawValue)
        } else {
            Text(verbatim: space.icon)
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

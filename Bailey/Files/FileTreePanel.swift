import AppKit
import SwiftUI

enum FileTreeCommand {
    case history(String)
    case copy([String], cut: Bool)
    case paste(into: String, move: Bool = false)
    case delete([String])
    case drop([String], into: String, copy: Bool)
}

@MainActor
enum FileTreeClipboard {
    struct Record: Codable, Equatable {
        let token: UUID
        let project: UUID
        let identity: String
        let root: String
        let connectionRevision: UInt64?
        let paths: [String]
        let cut: Bool
    }

    static let type = NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")

    @discardableResult
    static func write(
        _ record: Record, local: Bool = false, to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard !record.paths.isEmpty, let data = try? JSONEncoder().encode(record) else { return false }
        if local {
            return writeLocalFiles(record.paths, privateData: data, to: pasteboard)
        }
        pasteboard.declareTypes([type, .string], owner: nil)
        guard pasteboard.setData(data, forType: type) else { return false }
        return pasteboard.setString(record.paths.joined(separator: "\n"), forType: .string)
    }

    @discardableResult
    static func writeLocalFiles(
        _ paths: [String], privateData: Data? = nil,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard !paths.isEmpty else { return false }
        let items = paths.enumerated().map { index, path in
            let item = NSPasteboardItem()
            item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
            if index == 0 {
                if let privateData { item.setData(privateData, forType: type) }
                item.setString(paths.joined(separator: "\n"), forType: .string)
            }
            return item
        }
        pasteboard.clearContents()
        return pasteboard.writeObjects(items)
    }

    static func localURLs(from pasteboard: NSPasteboard = .general) -> [URL] {
        (pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []).filter { $0.isFileURL && ($0.host == nil || $0.host == "localhost") }
    }

    static func canReadFiles(from pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.availableType(from: [.fileURL]) != nil
    }

    static func read(from pasteboard: NSPasteboard = .general) -> Record? {
        guard let data = pasteboard.data(forType: type) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }
}

@MainActor
enum FileTreeDrag {
    static let type = "com.chiimagnus.bailey.files.internal-drag"

    struct Record {
        let source: FileTreeClipboard.Record
        let window: String
        let nonce: UUID
    }
}

struct FileTreeViewportContext {
    let height: CGFloat
    let renderedRows: Range<Int>
    let reveal: (CGFloat, CGFloat, UnitPoint?) -> Void
}

/// Fixed row extents let the explorer scroll to a coordinate without asking
/// SwiftUI to resolve the identities of every intervening offscreen row.
struct FileTreeViewport<Content: View>: View {
    let minimumContentHeight: CGFloat
    let rowHeight: CGFloat
    let topPadding: CGFloat
    let bottomClearance: CGFloat
    @ViewBuilder let content: (FileTreeViewportContext) -> Content
    @State private var position = ScrollPosition()
    @State private var height: CGFloat = 0
    @State private var renderedRows = 0..<32
    @State private var measurement = Measurement()

    private struct Geometry: Equatable {
        var visibleRect: CGRect = .zero
        var contentHeight: CGFloat = 0
        var visibleRows = 0..<0
        var rowsPerPage = 0
    }

    private struct Reveal {
        let top: CGFloat
        let height: CGFloat
        let anchor: UnitPoint?
        let minimumContentHeight: CGFloat
    }

    private final class Measurement {
        var geometry = Geometry()
        var pending: Reveal?
    }

    var body: some View {
        ScrollView(.vertical) {
            content(FileTreeViewportContext(height: height, renderedRows: renderedRows, reveal: reveal))
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: Geometry.self, of: {
            let rect = $0.visibleRect
            let start = max(0, Int(floor((rect.minY - topPadding) / rowHeight)))
            let end = max(start, Int(ceil((rect.maxY - topPadding) / rowHeight)))
            return Geometry(visibleRect: rect, contentHeight: $0.contentSize.height,
                            visibleRows: start..<end, rowsPerPage: Int(ceil(rect.height / rowHeight)))
        }) { _, geometry in
            measurement.geometry = geometry
            if height != geometry.visibleRect.height { height = geometry.visibleRect.height }
            prepareRows(for: geometry)
            if let request = measurement.pending,
               request.minimumContentHeight == minimumContentHeight,
               isLaidOut(for: request) {
                measurement.pending = nil
                apply(request)
            }
        }
        .onChange(of: minimumContentHeight) { _, minimum in
            if measurement.pending?.minimumContentHeight != minimum { measurement.pending = nil }
        }
    }

    private func prepareRows(for geometry: Geometry) {
        let visible = geometry.visibleRows
        let buffer = max(4, (geometry.rowsPerPage + 1) / 2)
        let refillMargin = buffer - max(2, buffer / 4)
        let maximumPreparedRows = geometry.rowsPerPage + 2 * buffer + 1
        guard renderedRows.lowerBound > max(0, visible.lowerBound - refillMargin)
            || renderedRows.upperBound < visible.upperBound + refillMargin
            || renderedRows.count > maximumPreparedRows else { return }
        renderedRows = max(0, visible.lowerBound - buffer)..<(visible.upperBound + buffer)
    }

    private func isLaidOut(for request: Reveal) -> Bool {
        let geometry = measurement.geometry
        return geometry.visibleRect.height > 0 &&
            abs(geometry.contentHeight - max(geometry.visibleRect.height, request.minimumContentHeight)) < 1
    }

    private func reveal(_ top: CGFloat, _ rowHeight: CGFloat, _ anchor: UnitPoint?) {
        let request = Reveal(top: top, height: rowHeight, anchor: anchor, minimumContentHeight: minimumContentHeight)
        // A font or outline change and its reveal may be published together.
        // Do not clamp the new coordinate against the previous layout.
        guard isLaidOut(for: request) else {
            measurement.pending = request
            return
        }
        measurement.pending = nil
        apply(request)
    }

    private func apply(_ request: Reveal) {
        let rect = measurement.geometry.visibleRect
        let visibleHeight = max(min(rect.height, request.height), rect.height - bottomClearance)
        let destination: CGFloat
        if let anchor = request.anchor {
            destination = request.top - (visibleHeight - request.height) * anchor.y
        } else if request.top < rect.minY {
            destination = request.top
        } else if request.top + request.height > rect.minY + visibleHeight {
            destination = request.top + request.height - visibleHeight
        } else {
            return
        }
        position.scrollTo(y: max(0, destination))
    }
}

/// All descendant rows use the explorer's native keyboard owner and viewport.
struct FileTreeKeyboardFocus {
    let owner: TreeKeyboardOwner
    let isFocused: Bool
    let focus: () -> Void
}

struct FileTreePanel: View {
    let model: FileTreeModel
    let git: GitStatusModel?
    let sshHost: String?
    let openFile: (String, DocumentOpenIntent) -> Void
    let canFocusKeyboard: () -> Bool
    let renameFile: (FileTreeModel.Item, String) async -> String?
    let onCommand: (FileTreeCommand) -> Void
    let refreshGitStatus: () -> Void
    let isCurrentTarget: () -> Bool
    let canPasteFiles: () -> Bool
    let canImportFromFinder: Bool
    let importFromFinder: ([NSItemProvider], String) -> Bool
    let beginDrag: (FileTreeModel.Item) -> FileTreeDrag.Record?
    let endDrag: (UUID) -> Void
    let receiveInternalDrop: (FileTreeDrag.Record, String, Bool) -> Bool
    let activateTarget: () -> Bool
    let isAvailableTarget: () -> Bool
    let keyboardFocus: FileTreeKeyboardFocus
    let renderedRows: Range<Int>
    @State private var dropTargetDirectory: String?
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.panelFontScale) private var fontScale

    private struct PositionedRow: Identifiable {
        let index: Int
        let item: FileTreeModel.Item
        var id: FileTreeModel.Item.ID { item.id }
    }

    private func mountedRows(count: Int, current: Bool) -> [PositionedRow] {
        var indices = Array(renderedRows.clamped(to: 0..<count))
        // Editing owns its native field even when the user scrolls it out of view.
        if current, let path = model.renamingPath ?? model.visibleDraftPath,
           let index = model.displayRowIndex(of: path, includingDraft: true),
           !indices.contains(index) {
            indices.append(index)
            indices.sort()
        }
        return indices.map { index in
            PositionedRow(index: index, item: model.displayRow(at: index, includingDraft: current))
        }
    }

    var body: some View {
        let current = isCurrentTarget()
        let count = model.displayRowCount(includingDraft: current)
        let rowHeight = TreeRowStyle.rowHeight(fontScale)
        // Explicit coordinates prevent lazy-stack anchor corrections from
        // shifting another project's viewport after a long jump.
        ZStack(alignment: .topLeading) {
            ForEach(mountedRows(count: count, current: current)) { row in
                let item = row.item
                FileTreeRow(
                    model: model, git: git, item: item,
                    dropTargetDirectory: $dropTargetDirectory,
                    sshHost: sshHost, openFile: openFile,
                    listFocused: keyboardFocus.isFocused && controlActiveState == .key,
                    focusKeyboard: keyboardFocus.focus,
                    pointerSelectionModifiers: {
                        TreePointerSelection.modifiers(event: NSApp.currentEvent,
                            window: keyboardFocus.owner.view?.window)
                    },
                    renameFile: renameFile, onCommand: onCommand,
                    refreshGitStatus: refreshGitStatus, isCurrentTarget: isCurrentTarget,
                    canPasteFiles: canPasteFiles,
                    beginDrag: beginDrag, endDrag: endDrag,
                    canImportFromFinder: canImportFromFinder,
                    importFromFinder: importFromFinder,
                    receiveInternalDrop: receiveInternalDrop,
                    activateTarget: activateTarget, isAvailableTarget: isAvailableTarget
                )
                .frame(height: rowHeight, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .offset(y: CGFloat(row.index) * rowHeight)
            }
        }
        .frame(height: CGFloat(count) * rowHeight, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .id(model.rootPath)
        .onChange(of: model.settings.filesExclude) { _, _ in
            Task { await model.refreshVisibility() }
        }
        .onChange(of: model.rootPath) { _, _ in dropTargetDirectory = nil }
        .onChange(of: isCurrentTarget()) { _, current in
            if !current { dropTargetDirectory = nil }
        }
        .onChange(of: model.renamingPath == nil && model.draft == nil && model.visibleDraftPath == nil) { _, ready in
            if ready { DispatchQueue.main.async {
                if canFocusKeyboard(), isCurrentTarget() { keyboardFocus.focus() }
            } }
        }

    }
}

/// Shared navigation and native edit semantics for a real file row. Project
/// roots are handled separately from filesystem operations by the explorer.
struct FileTreeKeyboardActions {
    let model: FileTreeModel
    let sshHost: String?
    let isAvailable: () -> Bool
    let isCurrent: () -> Bool
    let activateTarget: () -> Bool
    let openFile: (String, DocumentOpenIntent) -> Void
    let canPasteFiles: () -> Bool
    let onCommand: (FileTreeCommand) -> Void

    var canNavigate: Bool { isAvailable() && model.renamingPath == nil && model.draft == nil }
    private var canEdit: Bool { isCurrent() && model.renamingPath == nil && model.draft == nil }

    func pathActions(when focused: @escaping () -> Bool) -> FocusedPathActions {
        FocusedPathActions(paths: { absolute in
            guard focused(), canEdit else { return [] }
            let paths = model.selectedOperationPaths
            return absolute ? paths : FocusedPathActions.relativePaths(paths, in: model.rootPath)
        }, revealablePaths: {
            guard sshHost == nil, focused(), canEdit else { return [] }
            return model.selectedOperationPaths
        })
    }

    func canPerformEdit(_ action: TreeEditAction) -> Bool {
        guard canEdit else { return false }
        switch action {
        case .cut, .copy, .delete: return !model.selectedOperationPaths.isEmpty
        case .paste: return canPasteFiles()
        case .moveTo: return sshHost == nil && canPasteFiles()
        case .selectAll: return model.navigationCount > 0
        case .deselectAll: return !model.selectedPaths.isEmpty
        }
    }

    func performEdit(_ action: TreeEditAction) {
        guard canPerformEdit(action) else { return }
        switch action {
        case .cut: onCommand(.copy(model.selectedOperationPaths, cut: true))
        case .copy: onCommand(.copy(model.selectedOperationPaths, cut: false))
        case .paste, .moveTo:
            onCommand(.paste(into: model.selectedDirectoryPath ?? model.rootPath, move: action == .moveTo))
        case .delete: onCommand(.delete(model.selectedOperationPaths))
        case .selectAll: model.selectAllVisible()
        case .deselectAll: model.clearExplicitSelection()
        }
    }

    func handleKey(_ event: NSEvent, focusParentRoot: () -> Void) -> Bool {
        guard canNavigate,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        if let batch = TreeDisclosure.keyboardBatch(event.keyCode, cursor: model.selectedPath,
                                                    selection: model.selectedPaths) {
            let paths = Set(model.disclosureDirectories(in: batch.targets).map(\.path))
            if !paths.isEmpty {
                Task {
                    guard canNavigate else { return }
                    await model.setExpanded(batch.expanded, paths: paths)
                }
                return true
            }
        }
        switch event.keyCode {
        case 117: performEdit(.delete)
        case 124:
            guard let row = model.selectedItem, row.isDirectory else { return false }
            if !model.isExpanded(row) {
                Task {
                    guard canNavigate else { return }
                    await model.setExpanded(true, paths: [row.path])
                }
            } else if let child = model.nextVisibleChild(of: row) { model.focus(child) }
        case 123:
            guard let row = model.selectedItem else { return false }
            if row.isDirectory, model.isExpanded(row) {
                Task {
                    guard canNavigate else { return }
                    await model.setExpanded(false, paths: [row.path])
                }
            } else if let parent = model.visibleParent(of: row) {
                model.focus(parent)
            } else { focusParentRoot() }
        case 36, 76, 49:
            guard let row = model.selectedItem else { return false }
            if row.isDirectory { Task { await model.toggle(row) } }
            else if activateTarget() {
                if event.keyCode == 49 { model.select(row) }
                openFile(row.path, event.keyCode == 49 ? .browse : .keep)
            }
        case 53: model.clearExplicitSelection()
        default: return false
        }
        return true
    }
}

private struct FileTreeRow: View {
    private let themeChanges = Theme.changes
    let model: FileTreeModel
    let git: GitStatusModel?
    let item: FileTreeModel.Item
    @Binding var dropTargetDirectory: String?
    let sshHost: String?
    let openFile: (String, DocumentOpenIntent) -> Void
    let listFocused: Bool
    let focusKeyboard: () -> Void
    let pointerSelectionModifiers: () -> NSEvent.ModifierFlags
    let renameFile: (FileTreeModel.Item, String) async -> String?
    let onCommand: (FileTreeCommand) -> Void
    let refreshGitStatus: () -> Void
    let isCurrentTarget: () -> Bool
    let canPasteFiles: () -> Bool
    let beginDrag: (FileTreeModel.Item) -> FileTreeDrag.Record?
    let endDrag: (UUID) -> Void
    let canImportFromFinder: Bool
    let importFromFinder: ([NSItemProvider], String) -> Bool
    let receiveInternalDrop: (FileTreeDrag.Record, String, Bool) -> Bool

    let activateTarget: () -> Bool
    let isAvailableTarget: () -> Bool

    @State private var editingName = ""
    @FocusState private var fieldFocused: Bool
    @Environment(\.panelFontScale) private var fontScale

    private var isRenaming: Bool { model.renamingPath == item.path }
    private var contextMenuPath: String? { model.contextMenuTargetPath }
    private var hasContextRing: Bool {
        guard let contextMenuPath else { return false }
        return contextMenuPath == item.path
            || item.compactComponents.contains { $0.path == contextMenuPath }
    }
    private var hasKeyboardCursor: Bool {
        model.contextMenuTargetPath == nil && model.selectedPath == item.path && listFocused
    }

    private var isSelected: Bool { model.selectedPaths.contains(item.path) }

    private func isDropTarget(_ path: String) -> Bool {
        dropTargetDirectory == path
    }

    private func selectForClick(componentPath: String? = nil) -> Bool {
        let modifiers = pointerSelectionModifiers()
        let extending = modifiers.contains(.shift)
        let toggling = modifiers.contains(.command) && !extending
        model.select(item, extending: extending, toggling: toggling, componentPath: componentPath)
        focusKeyboard()
        return extending || toggling
    }

    private var gitDecoration: GitStatusModel.FileDecoration? {
        git?.fileDecoration(for: item.path, isDirectory: item.isDirectory)
    }

    private var displayRow: TreeDisplayModel.Row {
        var row = item
        row.depth += 1
        row.status = gitDecoration
        return row
    }

    /// Remote project paths must never be interpreted as Mac file URLs.
    private var isRemote: Bool { sshHost != nil }

    var body: some View {
        let _ = themeChanges.revision
        if item.isDraft {
            // Draft editing keeps its existing subtle fill independently of keyboard focus.
            TreeRowSurface(depth: item.depth + 1, scale: fontScale, hoverEnabled: false) { _, layout in
                draftRow
                    .modifier(layout)
                    .background(RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.05)))
            }
        } else if isRenaming && isCurrentTarget() {
            TreeRowSurface(
                depth: item.depth + 1, scale: fontScale,
                isSelected: isSelected, listActive: listFocused,
                contextRing: hasContextRing
            ) { _, layout in
                renameRow
                    .modifier(layout)
            }
            .overlay {
                ContextMenuClickTarget(onContextClick: { selectForContextMenu(item) },
                                       onMenuClosed: { model.dismissContextMenu(target: item.path) },
                                       menuContent: { rowMenu(for: item) })
            }
        } else if item.isDirectory && !item.compactPrefix.isEmpty {
            semanticRow
                .background {
                    ContextMenuClickTarget(onContextClick: { selectForContextMenu(item) },
                                           onMenuClosed: { model.dismissContextMenu(target: item.path) },
                                           accessibilityID: TreeRowStyle.folderAccessibilityID,
                                           menuContent: { rowMenu(for: item) })
                }
        } else {
            // Local drags retain public fileURL for Finder; SSH drags publish only
            // the process-private Files type, never a Mac path for a remote file.
            semanticRow
                .overlay {
                    ContextMenuClickTarget(onContextClick: { selectForContextMenu(item) },
                                           onMenuClosed: { model.dismissContextMenu(target: item.path) },
                                           onMiddleClick: item.isDirectory ? nil : {
                                               guard activateTarget() else { return }
                                               model.select(item)
                                               openFile(item.path, .keep)
                                           },
                                           accessibilityID: item.isDirectory
                                            ? TreeRowStyle.folderAccessibilityID : TreeRowStyle.fileAccessibilityID,
                                           menuContent: { rowMenu(for: item) })
                        .modifier(FileHistoryAnchor(anchor: item.isDirectory ? nil : .fileRow(item.path)))
                }
                .overlay {
                    nativeDragSurface(for: item, into: item.isDirectory
                        ? item.path : (item.path as NSString).deletingLastPathComponent) { event in
                        guard activateTarget() else { return }
                        if item.isDirectory {
                            if selectForClick() { return }
                            Task { await model.toggle(item) }
                        } else if !selectForClick() {
                            openFile(item.path, event.clickCount == 2 ? .keep : .browse)
                        }
                    }
                }
        }
    }

    private func nativeDragSurface(
        for target: FileTreeModel.Item, into directory: String,
        onClick: @escaping (NSEvent) -> Void
    ) -> some View {
        FileTreeNativeDragSurface(
            onClick: onClick,
            beginDrag: { activateTarget() ? beginDrag(target) : nil },
            endDrag: endDrag, directory: directory,
            isCurrent: isCurrentTarget, allowsFinder: canImportFromFinder,
            receiveInternal: receiveInternalDrop, importFinder: importFromFinder,
            onDragOperationChanged: { operation in
                if operation != [] {
                    dropTargetDirectory = directory
                } else if dropTargetDirectory == directory {
                    dropTargetDirectory = nil
                }
            }
        )
    }

    private func selectForContextMenu(_ target: FileTreeModel.Item) {
        guard isAvailableTarget() else { return }
        model.selectForContextMenu(item, componentPath: target.path == item.path ? nil : target.path)
    }

    @ViewBuilder
    private func rowMenu(for target: FileTreeModel.Item) -> some View {
        let settings = AppSettings.shared
        let selection = target.path == item.path
            ? model.contextSelection(for: item) : [target.path]
        let multiple = selection.count > 1
        let single = selection.count == 1
        let directory = model.operationDirectory(for: target)
        let disclosurePaths = target.path == item.path ? Set(selection) : [item.path]
        let folders = model.disclosureDirectories(in: disclosurePaths)
        TreeDisclosureMenu(states: folders.map(model.isExpanded)) { expanded in
            Task {
                guard isAvailableTarget(), model.renamingPath == nil, model.draft == nil,
                      model.visibleItem(at: item.path) != nil else { return }
                await model.setExpanded(expanded, paths: Set(folders.map(\.path)))
            }
        }
        if !isRemote && single {
            Button(String(localized: "Open in Default App", table: "Sidebar")) {
                guard isAvailableTarget() else { return }
                NSWorkspace.shared.open(URL(fileURLWithPath: target.path))
            }
        }
        if single && !target.isDirectory {
            Button(String(localized: "Show File History", table: "Git")) {
                guard activateTarget() else { return }
                onCommand(.history(target.path))
            }
        }
        if single {
            let newFileTitle = String(localized: "New File…", table: "Sidebar")
            Button(newFileTitle) {
                Task {
                    guard activateTarget() else { return }
                    await model.beginNewFile(in: directory)
                }
            }
            .keyboardShortcut(settings.shortcut(for: .newFile, allowingScopedOverrides: true))

            let newFolderTitle = String(localized: "New Folder…", table: "Sidebar")
            Button(newFolderTitle) {
                Task {
                    guard activateTarget() else { return }
                    await model.beginNewFolder(in: directory)
                }
            }
            .keyboardShortcut(settings.shortcut(for: .newFolder, allowingScopedOverrides: true))
        }
        if !isRemote {
            Button(String(localized: "Reveal in Finder", table: "Sidebar")) {
                guard isAvailableTarget() else { return }
                NSWorkspace.shared.activateFileViewerSelecting(
                    selection.map { URL(fileURLWithPath: $0) }
                )
            }
            .keyboardShortcut(settings.shortcut(for: .revealInFinder, allowingScopedOverrides: true))
        }
        if !isRemote || single {
            Divider()
        }
        let cutTitle = String(localized: "Cut", table: "Sidebar")
        Button(cutTitle) {
            if activateTarget() { onCommand(.copy(selection, cut: true)) }
        }
        .keyboardShortcut("x", modifiers: .command)

        let relativePaths = FocusedPathActions.relativePaths(selection, in: model.rootPath)
        let copyPath: (Bool) -> Void = { absolute in
            guard isAvailableTarget() else { return }
            let paths = absolute ? selection : relativePaths
            guard !paths.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        }
        Button(String(localized: "Copy", table: "Sidebar")) {
            if activateTarget() { onCommand(.copy(selection, cut: false)) }
        }
        .keyboardShortcut("c", modifiers: .command)
        .modifierKeyAlternate(.option) {
            FocusedPathActions.copyPathButton(absolute: true, multiple: multiple, perform: copyPath)
        }
        .modifierKeyAlternate([.option, .shift]) {
            FocusedPathActions.copyPathButton(
                absolute: false, multiple: multiple, canCopy: !relativePaths.isEmpty, perform: copyPath
            )
        }

        if single {
            let allowed = canPasteFiles()
            let performPaste: (Bool) -> Void = { move in
                guard canPasteFiles() else { return }
                onCommand(.paste(into: directory, move: move))
            }
            let paste = Button(String(localized: "Paste", table: "Sidebar")) {
                performPaste(false)
            }
            .keyboardShortcut("v", modifiers: .command)
            .disabled(!allowed)
            if isRemote {
                paste
            } else {
                paste.modifierKeyAlternate(.option) {
                    Button(String(localized: "Move Here", table: "Sidebar")) {
                        performPaste(true)
                    }
                    .keyboardShortcut(ShortcutCommand.moveFilesHere.defaultShortcut)
                    .disabled(!allowed)
                }
            }
        }
        Divider()
        if !multiple {
            Button(String(localized: "Rename", table: "Sidebar")) {
                guard activateTarget() else { return }
                model.beginRename(target)
            }
        }
        let deleteTitle = isRemote ? String(localized: "Delete…", table: "Sidebar")
            : String(localized: "Move to Trash", table: "Sidebar")
        Button(deleteTitle, role: .destructive) {
            if activateTarget() { onCommand(.delete(selection)) }
        }
        .keyboardShortcut(.delete, modifiers: [])
    }

    /// Commits an inline rename and, when the file actually moved, tells the
    /// app to follow it in any open tabs. Guarded by `isRenaming` so the
    /// commit-on-blur that fires right after Enter/Escape is a no-op.
    private func commitRename() {
        guard isCurrentTarget() else { return }
        guard isRenaming else { return }
        let newName = editingName
        Task {
            guard isCurrentTarget() else { return }
            if await renameFile(item, newName) != nil { refreshGitStatus() }
        }
    }

    /// Commits the inline new-file/folder input, opening a newly created file.
    /// Guarded so the commit-on-blur after Enter/Escape is a no-op.
    private func commitDraft() {
        guard item.isDraft, model.draft != nil else { return }
        let name = editingName
        Task {
            guard isCurrentTarget() else { return }
            if let created = await model.commitDraft(name: name, isCurrentTarget: isCurrentTarget) {
                if isCurrentTarget() { openFile(created, .keep) }
            }
            refreshGitStatus()
        }
    }

    private func compactSegmentView(_ component: TreeDisplayModel.Row.CompactComponent, index: Int) -> AnyView {
        let target = item.item(for: component)
        return AnyView(
            TreeCompactSegment(component: component, index: index,
                highlighted: hasKeyboardCursor && (model.selectedCompactPath ?? item.path) == component.path,
                isContextTarget: contextMenuPath == component.path,
                isDropTarget: isDropTarget(component.path), nativeClickOwner: true,
                onClick: {
                    guard activateTarget() else { return }
                    if selectForClick(componentPath: component.path) { return }
                    Task {
                        guard isCurrentTarget() else { return }
                        await model.toggle(item)
                    }
                },
                onContextClick: { selectForContextMenu(target) },
                onMenuClosed: { model.dismissContextMenu(target: target.path) },
                menuContent: { rowMenu(for: target) })
                .overlay {
                    nativeDragSurface(for: target, into: component.path) { _ in
                        guard activateTarget() else { return }
                        if selectForClick(componentPath: component.path) { return }
                        Task { await model.toggle(item) }
                    }
                }

        )
    }

    @ViewBuilder
    private var semanticRow: some View {
        if item.isDirectory {
            TreeFolderRow(row: displayRow, scale: fontScale, nativeClickOwner: true,
                          focusRing: hasKeyboardCursor, contextRing: hasContextRing,
                          isDropTarget: item.compactPrefix.isEmpty && isDropTarget(item.path),
                          isSelected: isSelected,
                          listActive: listFocused,
                          compactSegment: { component, index in compactSegmentView(component, index: index) }) {
                guard activateTarget() else { return }
                if selectForClick() { return }
                Task {
                    guard isCurrentTarget() else { return }
                    await model.toggle(item)
                }
            }
        } else {
            TreeFileRow(
                row: displayRow, scale: fontScale, nativeClickOwner: true,
                isSelected: isSelected,
                listActive: listFocused,
                focusRing: hasKeyboardCursor, contextRing: hasContextRing,
                isDropTarget: isDropTarget(item.path),
                open: {
                    guard activateTarget() else { return }
                    if !selectForClick() { openFile(item.path, .browse) }
                },
                activate: {
                    let modifiers = pointerSelectionModifiers()
                    guard activateTarget(), !modifiers.contains(.command),
                          !modifiers.contains(.shift) else { return }
                    openFile(item.path, .keep)
                }
            ) { _ in EmptyView() }
        }
    }

    private var renameRow: some View {
        HStack(spacing: TreeRowStyle.iconSpacing * fontScale) {
            TreeRowIcon(row: item, scale: fontScale)
            if !item.compactPrefix.isEmpty {
                Text(item.compactPrefix.map(\.name).joined(separator: " / ") + " /")
                    .panelFont(size: TreeRowStyle.fontSize)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            nameField(String(localized: "Name", table: "Sidebar"))
                .onSubmit { commitRename() }
                .onKeyPress(.escape) { model.cancelRename(); return .handled }
                .onChange(of: fieldFocused) {
                    // Commit on blur (Finder-style); unchanged names no-op.
                    if !fieldFocused { commitRename() }
                }
        }
        .onAppear {
            editingName = item.name
            focusField()
        }
    }

    private var draftRow: some View {
        HStack(spacing: TreeRowStyle.iconSpacing * fontScale) {
            TreeRowIcon(row: item, scale: fontScale)
            nameField(item.isDirectory
                ? String(localized: "Folder name", table: "Sidebar")
                : String(localized: "File name", table: "Sidebar"))
                .onSubmit { commitDraft() }
                .onKeyPress(.escape) {
                    Task { await model.cancelDraft() }
                    return .handled
                }
                .onChange(of: fieldFocused) {
                    // Blur commits a typed name, cancels an empty one (VS Code).
                    if !fieldFocused { commitDraft() }
                }
        }
        .onAppear {
            editingName = ""
            focusField()
        }
    }

    private func nameField(_ placeholder: String) -> some View {
        TextField(placeholder, text: $editingName)
            .textFieldStyle(.plain)
            .panelFont(size: 11.5)
            .foregroundStyle(.primary)
            .focused($fieldFocused)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(nsColor: Theme.background))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .strokeBorder(Color(nsColor: Theme.accent).opacity(0.7), lineWidth: 1)
            )
    }

    /// Grab focus on the next runloop tick — a context menu is still
    /// dismissing when the input row appears, and a synchronous focus can be
    /// stolen back as it tears down.
    private func focusField() {
        DispatchQueue.main.async { if isCurrentTarget() { fieldFocused = true } }
    }
}

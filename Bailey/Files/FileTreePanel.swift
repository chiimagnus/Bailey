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
    let proxy: ScrollViewProxy
    let height: CGFloat
}

/// A single vertical viewport can host any number of project trees.
struct FileTreeViewport<Content: View>: View {
    @ViewBuilder let content: (FileTreeViewportContext) -> Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                content(FileTreeViewportContext(proxy: proxy, height: height))
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.height }) { _, value in
                height = value
            }
        }
    }
}

struct FileTreeRowID: Hashable {
    let model: ObjectIdentifier
    let path: String
}

/// The production explorer supplies its single native keyboard owner. A standalone
/// file tree uses the same actions with its own viewport and native responder.
struct FileTreeKeyboardFocus {
    let owner: TreeKeyboardOwner
    let isFocused: Bool
    let focus: () -> Void
}

struct FileTreePanel: View {
    let model: FileTreeModel
    let git: GitStatusModel?
    let sshHost: String?
    let currentFilePath: String?
    let openFile: (String, DocumentOpenIntent) -> Void
    var isActive = true
    var canFocusKeyboard: () -> Bool = { true }
    var onKeyboardAttached: (TreeKeyboardView) -> Void = { _ in }
    let renameFile: (FileTreeModel.Item, String) async -> String?
    let onCommand: (FileTreeCommand) -> Void
    let refreshGitStatus: () -> Void
    let isCurrentTarget: () -> Bool
    let canPasteFiles: () -> Bool
    let canImportFromFinder: Bool
    let importFromFinder: ([NSItemProvider], String) -> Bool
    var beginDrag: (FileTreeModel.Item) -> FileTreeDrag.Record? = { _ in nil }
    var endDrag: (UUID) -> Void = { _ in }
    var receiveInternalDrop: (FileTreeDrag.Record, String, Bool) -> Bool = { _, _, _ in false }
    var viewport: FileTreeViewportContext? = nil
    var rootDepth = 0
    var activateTarget: (() -> Bool)? = nil
    var isAvailableTarget: (() -> Bool)? = nil
    var keyboardFocus: FileTreeKeyboardFocus? = nil
    @State private var dropTargetDirectory: String?

    var body: some View {
        Group {
            if let viewport {
                rows(in: viewport)
            } else {
                FileTreeViewport { rows(in: $0) }
            }
        }
        .onChange(of: model.settings.filesExclude) { _, _ in
            Task { await model.refreshVisibility() }
        }
        .onChange(of: model.rootPath) { _, _ in dropTargetDirectory = nil }
        .onChange(of: isCurrentTarget()) { _, current in
            if !current { dropTargetDirectory = nil }
        }
    }

    private func rows(in viewport: FileTreeViewportContext) -> some View {
        FileTreeScrollView(
            model: model, git: git, dropTargetDirectory: $dropTargetDirectory,
            sshHost: sshHost, currentFilePath: currentFilePath,
            openFile: openFile, isActive: isActive,
            canFocusKeyboard: canFocusKeyboard,
            onKeyboardAttached: onKeyboardAttached, renameFile: renameFile,
            onCommand: onCommand, refreshGitStatus: refreshGitStatus,
            isCurrentTarget: isCurrentTarget,
            canPasteFiles: canPasteFiles,
            canImportFromFinder: canImportFromFinder,
            importFromFinder: importFromFinder,
            beginDrag: beginDrag, endDrag: endDrag,
            receiveInternalDrop: receiveInternalDrop,
            viewport: viewport, rootDepth: rootDepth,
            activateTarget: activateTarget ?? isCurrentTarget,
            isAvailableTarget: isAvailableTarget ?? isCurrentTarget,
            keyboardFocus: keyboardFocus
        )
    }
}

/// The same SwiftUI rows, 22 pt layout and hierarchy lines as the Git tree.
/// The tree stays viewport-sized; only long names scroll horizontally.
private struct FileTreeScrollView: View {
    let model: FileTreeModel
    let git: GitStatusModel?
    @Binding var dropTargetDirectory: String?
    let sshHost: String?
    let currentFilePath: String?
    let openFile: (String, DocumentOpenIntent) -> Void
    let isActive: Bool
    let canFocusKeyboard: () -> Bool
    let onKeyboardAttached: (TreeKeyboardView) -> Void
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
    let viewport: FileTreeViewportContext
    let rootDepth: Int
    let activateTarget: () -> Bool
    let isAvailableTarget: () -> Bool
    let keyboardFocus: FileTreeKeyboardFocus?
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.panelFontScale) private var fontScale
    @State private var keyboardOwner = TreeKeyboardOwner()
    @State private var keyboardFocused = false
    @State private var waitingForFirstRow = false

    var body: some View {
        let proxy = viewport.proxy
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(model.items) { item in
                FileTreeRow(
                    model: model, git: git, item: item,
                    dropTargetDirectory: $dropTargetDirectory,
                    sshHost: sshHost,
                    openFile: openFile,
                    listFocused: (keyboardFocus?.isFocused ?? (keyboardFocused && isActive)) && controlActiveState == .key,
                    focusKeyboard: {
                        if let keyboardFocus { keyboardFocus.focus() }
                        else if canFocusKeyboard() { keyboardOwner.focus() }
                    },
                    pointerSelectionModifiers: {
                        TreePointerSelection.modifiers(event: NSApp.currentEvent,
                            window: (keyboardFocus?.owner ?? keyboardOwner).view?.window)
                    },
                    renameFile: renameFile, onCommand: onCommand,
                    refreshGitStatus: refreshGitStatus, isCurrentTarget: isCurrentTarget,
                    canPasteFiles: canPasteFiles,
                    beginDrag: beginDrag, endDrag: endDrag,
                    canImportFromFinder: canImportFromFinder,
                    importFromFinder: importFromFinder,
                    receiveInternalDrop: receiveInternalDrop,
                    rootDepth: rootDepth, activateTarget: activateTarget, isAvailableTarget: isAvailableTarget
                )
                .id(FileTreeRowID(model: ObjectIdentifier(model), path: item.path))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background {
            if keyboardFocus == nil {
                TreeKeyboardHost(owner: keyboardOwner, onKeyDown: handleKey,
                                 onFocusChanged: { keyboardFocused = $0 },
                                 onAttachedToWindow: focusSelectedRow,
                                 onEditCommand: performEdit,
                                 canEditCommand: canPerformEdit)
                    .focusedValue(\.baileyPathActions, focusedPathActions)
                    .focusedValue(\.baileyShortcutKeyboardOwner, keyboardFocused && isActive ? keyboardOwner : nil)
            }
        }
        .onAppear { if isActive { focusSelectedRow() } }
        .onChange(of: isActive) { _, active in
            if active { focusSelectedRow() }
            else { waitingForFirstRow = false }
        }
        .onChange(of: isCurrentTarget()) { _, current in
            if current { focusSelectedRow() }
        }
        .onChange(of: canFocusKeyboard()) { _, available in
            if available { focusSelectedRow() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
            notification in
            if (notification.object as? NSWindow) === keyboardOwner.view?.window, isActive {
                focusSelectedRow()
            }
        }
        .onChange(of: model.items.first(where: { !$0.isDraft })?.path) { _, _ in
            if waitingForFirstRow { focusSelectedRow() }
        }
        .onChange(of: model.rootPath) { _, _ in keyboardFocused = false }
        .onChange(of: model.renamingPath == nil && model.draft == nil) { _, ready in
            if ready { DispatchQueue.main.async {
                if let keyboardFocus {
                    if canFocusKeyboard(), isCurrentTarget() { keyboardFocus.focus() }
                } else { focusSelectedRow() }
            } }
        }
        .onChange(of: keyboardFocused) { _, focused in
            if focused, let path = model.selectedPath { proxy.scrollTo(FileTreeRowID(model: ObjectIdentifier(model), path: path)) }
        }
        .onChange(of: model.selectedPath) { _, path in
            if isCurrentTarget(), keyboardFocus?.isFocused != true, let path { proxy.scrollTo(FileTreeRowID(model: ObjectIdentifier(model), path: path)) }
        }
        .onChange(of: model.visibleDraftPath) { _, path in
            if isCurrentTarget(), let path { proxy.scrollTo(FileTreeRowID(model: ObjectIdentifier(model), path: path), anchor: .top) }
        }
        .id(model.rootPath)
    }

    private func focusSelectedRow() {
        guard keyboardFocus == nil else { return }
        if let tree = keyboardOwner.view { onKeyboardAttached(tree) }
        guard isActive, canFocusKeyboard(), isCurrentTarget(),
              model.renamingPath == nil, model.draft == nil else { return }
        if model.selectedItem == nil {
            let current = currentFilePath.flatMap { model.visibleItem(at: $0) }
            let item = current ?? model.items.first { !$0.isDraft }
            if let item {
                if current != nil { model.select(item) }
                else { model.focus(item) }
            }
            waitingForFirstRow = item == nil
        } else {
            waitingForFirstRow = false
        }
        guard let window = keyboardOwner.view?.window,
              window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil else { return }
        // A visible command palette or another native text field owns its input.
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor { return }
        keyboardOwner.focus()
    }

    private var keyboardActions: FileTreeKeyboardActions {
        FileTreeKeyboardActions(model: model, sshHost: sshHost,
            isAvailable: { isActive && canFocusKeyboard() && isCurrentTarget() },
            isCurrent: { isActive && canFocusKeyboard() && isCurrentTarget() },
            activateTarget: isCurrentTarget, openFile: openFile,
            canPasteFiles: canPasteFiles, onCommand: onCommand)
    }

    private var focusedPathActions: FocusedPathActions {
        keyboardActions.pathActions(when: { keyboardFocused })
    }

    private func canPerformEdit(_ action: TreeEditAction) -> Bool {
        keyboardActions.canPerformEdit(action)
    }

    private func performEdit(_ action: TreeEditAction) { keyboardActions.performEdit(action) }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard keyboardOwner.view?.window?.firstResponder === keyboardOwner.view else { return false }
        return keyboardActions.handleKey(event, page: max(1, Int(viewport.height / TreeRowStyle.rowHeight(fontScale))))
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

    func handleKey(_ event: NSEvent, page: Int, focusParentRoot: (() -> Void)? = nil) -> Bool {
        guard canNavigate else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers.isEmpty, event.keyCode == 117 {
            performEdit(.delete)
            return true
        }
        guard modifiers.isEmpty || modifiers == [.shift] else { return false }
        switch event.keyCode {
        case 125: model.moveSelection(by: 1, extending: modifiers.contains(.shift))
        case 126: model.moveSelection(by: -1, extending: modifiers.contains(.shift))
        case 115 where modifiers.isEmpty: model.moveSelection(by: -model.navigationCount)
        case 119 where modifiers.isEmpty: model.moveSelection(by: model.navigationCount)
        case 116 where modifiers.isEmpty: model.moveSelection(by: -page)
        case 121 where modifiers.isEmpty: model.moveSelection(by: page)
        case 124 where modifiers.isEmpty:
            guard let row = model.selectedItem, row.isDirectory else { return false }
            if !model.isExpanded(row) { Task { await model.toggle(row) } }
            else if let child = model.nextVisibleChild(of: row) { model.focus(child) }
        case 123 where modifiers.isEmpty:
            guard let row = model.selectedItem else { return false }
            if row.isDirectory, model.isExpanded(row) {
                Task { await model.toggle(row) }
            } else if let parent = model.items
                .filter({ $0.isDirectory && row.path.hasPrefix($0.path + "/") })
                .max(by: { $0.path.count < $1.path.count }) {
                model.focus(parent)
            } else { focusParentRoot?() }
        case 36 where modifiers.isEmpty, 76 where modifiers.isEmpty, 49 where modifiers.isEmpty:
            guard let row = model.selectedItem else { return false }
            if row.isDirectory { Task { await model.toggle(row) } }
            else if activateTarget() {
                if event.keyCode == 49 { model.select(row) }
                openFile(row.path, event.keyCode == 49 ? .browse : .keep)
            }
        case 53 where modifiers.isEmpty: model.clearExplicitSelection()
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

    let rootDepth: Int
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
        row.depth += rootDepth
        row.status = gitDecoration
        return row
    }

    /// Remote project paths must never be interpreted as Mac file URLs.
    private var isRemote: Bool { sshHost != nil }

    var body: some View {
        let _ = themeChanges.revision
        if item.isDraft && !isCurrentTarget() {
            EmptyView()
        } else if item.isDraft {
            // Draft editing keeps its existing subtle fill independently of keyboard focus.
            TreeRowSurface(depth: item.depth + rootDepth, scale: fontScale, hoverEnabled: false) { _, layout in
                draftRow
                    .modifier(layout)
                    .background(RoundedRectangle(cornerRadius: 4)
                        .fill(Color.primary.opacity(0.05)))
            }
        } else if isRenaming && isCurrentTarget() {
            TreeRowSurface(
                depth: item.depth + rootDepth, scale: fontScale,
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

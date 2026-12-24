import CoreServices
import Darwin
import Foundation
import Observation

/// Flattened, lazily-expanded view of a directory tree.
@MainActor
@Observable
final class FileTreeModel {
    typealias Item = TreeDisplayModel.Row

    let settings: AppSettings
    private(set) var showExcluded = false
    @ObservationIgnored private var displayedFiles: Set<String> = []
    @ObservationIgnored private var manuallyRevealedFile: String?
    @ObservationIgnored private var interactionRevision: UInt64 = 0

    init(settings: AppSettings = .shared) {
        self.settings = settings
    }

    func setShowExcluded(_ visible: Bool) async {
        guard visible != showExcluded else { return }
        interactionRevision &+= 1
        showExcluded = visible
        if !visible { manuallyRevealedFile = nil }
        await rebuild()
    }

    private func replaceDisplayedFiles(_ paths: Set<String>) {
        guard displayedFiles != paths else { return }
        if !paths.subtracting(displayedFiles).isEmpty { manuallyRevealedFile = nil }
        displayedFiles = paths
    }

    func updateDisplayedFiles(_ paths: Set<String>, in context: PanelContext) async {
        guard syncedTarget(for: context) != nil, displayedFiles != paths else { return }
        let previous = visibility
        replaceDisplayedFiles(paths)
        if previous != visibility { await rebuild() }
    }

    func refreshVisibility() async {
        interactionRevision &+= 1
        await rebuild()
    }

    /// Expand the current tree to an existing file without touching its editor.
    /// Automatic selection may use the displayed-editor exception, but never creates one.
    func revealFile(
        _ path: String, automatically: Bool = false,
        displayed: (paths: Set<String>, context: PanelContext)? = nil,
        isCurrentTarget: () -> Bool = { true }
    ) async -> Bool {
        let root = rootPath
        let scope = workspaceScope
        let epoch = treeEpoch
        let backend = self.backend
        guard let parts = Self.relativeFileComponents(path, in: root), isCurrentTarget() else { return false }
        if !automatically { interactionRevision &+= 1 }
        let requestRevision = interactionRevision
        func stillCurrent() -> Bool {
            epoch == treeEpoch && root == rootPath && scope == workspaceScope
                && interactionRevision == requestRevision && isCurrentTarget()
        }
        if let displayed {
            await updateDisplayedFiles(displayed.paths, in: displayed.context)
        }
        guard stillCurrent(),
              !automatically || showExcluded || displayedFiles.contains(path)
                  || Self.isVisible(path, in: root, excluding: settings.fileExclusions,
                                    directory: false, ignoreCase: scope == "local")
        else { return false }
        guard let physicalRoot = try? await Self.physicalDirectory(root, backend: backend, local: scope == "local"),
              await Self.isRevealableFile(path, in: physicalRoot, backend: backend, local: scope == "local"),
              stillCurrent() else { return false }

        var ancestor = root
        var expansionChanged = false
        for segment in parts.dropLast() {
            ancestor = (ancestor as NSString).appendingPathComponent(String(segment))
            if expanded.insert(ancestor).inserted { expansionChanged = true }
        }
        let oldVisibility = visibility
        if !automatically {
            manuallyRevealedFile = Self.isVisible(path, in: root, excluding: settings.fileExclusions,
                                                  directory: false, ignoreCase: scope == "local") ? nil : path
        }
        if expansionChanged || oldVisibility != visibility || visibleItem(at: path) == nil {
            await rebuild(awaitQueuedResult: true)
        } else {
            await awaitPendingRebuild()
        }
        guard stillCurrent() else { return false }
        if visibleItem(at: path) == nil {
            // The last displayed parent may have been cached before this file
            // was created by another process. Refresh only that directory.
            cachedDirectories.removeValue(
                forKey: (path as NSString).deletingLastPathComponent
            )
            await rebuild(awaitQueuedResult: true)
        }
        guard stillCurrent(), let item = visibleItem(at: path), !item.isDirectory else { return false }
        select(item)
        return true
    }

    nonisolated private static func relativeFileComponents(_ path: String, in root: String) -> [Substring]? {
        guard !root.isEmpty, path == LocalPathScope.lexicalPath(path), path != root,
              LocalPathScope.contains(path, in: root) else { return nil }
        let relative = path.dropFirst(root.count + (root.hasSuffix("/") ? 0 : 1))
        let parts = relative.split(separator: "/")
        return parts.isEmpty || parts.count > 32 ? nil : parts
    }

    /// A pending inline "new file/folder": an input row shown inside
    /// `parentDir` until the user names it (Enter) or cancels (Escape/blur).
    nonisolated struct Draft: Equatable, Sendable {
        let parentDir: String
        let isDirectory: Bool
    }

    private(set) var rootPath = ""
    /// Windows native watchers do not follow directory symlinks into another tree.
    var hasVisibleDirectorySymlinks: Bool { !visibleDirectorySymlinks.isEmpty }
    private var visibleDirectorySymlinks: Set<String> = []
    private var presentation = VisibleRows([])
    var items: [Item] { presentation.rows }
    /// The caller indexes within displayRowCount, including when a draft is hidden.
    func displayRow(at index: Int, includingDraft: Bool) -> Item {
        includingDraft ? presentation.rows[index] : presentation.navigationRow(at: index)
    }

    func displayRowIndex(of path: String, includingDraft: Bool) -> Int? {
        if includingDraft {
            if path == visibleDraftPath { return presentation.draftIndex }
            return presentation.positions[path]
        }
        return presentation.navigationIndex(of: path)
    }

    func displayRowCount(includingDraft: Bool) -> Int {
        includingDraft ? presentation.rows.count : navigationCount
    }
    var visibleDraftPath: String? { presentation.draftIndex.map { presentation.rows[$0].path } }
    @ObservationIgnored private var orderedSelectionCache: [String]?
    private(set) var contentRevision: UInt64 = 0
    /// Files' keyboard focus row, independent of Selection and the displayed FileTab.
    private(set) var selectedPath: String?
    private(set) var selectedCompactPath: String?
    private(set) var selectedPaths: Set<String> = [] {
        didSet { orderedSelectionCache = nil }
    }
    private(set) var contextMenuTargetPath: String?
    @ObservationIgnored private var selectionAnchorPath: String?
    @ObservationIgnored private var activeDrag: (nonce: UUID, paths: [String])?
    var hasActiveDrag: Bool { activeDrag != nil }
    /// Path of the row currently being renamed inline, if any.
    private(set) var renamingPath: String?
    /// The pending new-file/folder input row, if any.
    private(set) var draft: Draft?
    private var expanded: Set<String> = []
    @ObservationIgnored private var workspaceScope = "local"
    private var panelIdentity: PanelContext.Identity?
    private var connectionRevision: UInt64 = 0
    /// A project can follow different checkouts; each retains its own outline.
    private struct Root: Hashable {
        let scope: String
        let path: String
    }
    @ObservationIgnored private var expandedByRoot: [Root: Set<String>] = [:]

    /// The workspace this tree reads. Replaced on every `sync`, so the tree
    /// follows its session between the local disk and a remote machine.
    @ObservationIgnored private var backend: WorkspaceBackend = LocalWorkspaceBackend.shared
    /// Listings live only for the current root and channel. A refresh batches
    /// previously visible directories; expanding an already seen one uses the cache.
    private nonisolated struct Visibility: Equatable, Sendable {
        let rules: FilesExcludeGlob
        let revealAll: Bool
        let ignoreCase: Bool
        let revealedFiles: Set<String>
    }

    private var visibility: Visibility {
        let rules = settings.fileExclusions
        let local = workspaceScope == "local"
        var paths = displayedFiles
        if let manuallyRevealedFile { paths.insert(manuallyRevealedFile) }
        let revealedFiles: Set<String> = showExcluded ? [] : paths.filter {
            Self.relativeFileComponents($0, in: rootPath) != nil
                && !Self.isVisible($0, in: rootPath, excluding: rules, directory: false, ignoreCase: local)
        }
        return Visibility(rules: rules, revealAll: showExcluded, ignoreCase: local, revealedFiles: revealedFiles)
    }

    private nonisolated struct RevealedEntry: Hashable, Sendable {
        let name: String
        let isDirectory: Bool
    }

    private nonisolated struct DirectoryVisibility: Equatable, Sendable {
        let rules: FilesExcludeGlob
        let revealAll: Bool
        let ignoreCase: Bool
        // One directory's cache should not depend on editors in other branches.
        let revealedChildren: Set<RevealedEntry>
    }

    private nonisolated struct DirectoryListing: Sendable {
        // Cold compact chains only retain their single-directory shape.
        // File contents are enumerated again when a cold directory is opened.
        var entries: [WorkspaceEntry]?
        var children: [Item]
        let visibility: DirectoryVisibility
        var lastUsed: UInt64

        init(entries: [WorkspaceEntry], directory: String, root: String,
             visibility: DirectoryVisibility, lastUsed: UInt64, previous: Self? = nil) {
            self.entries = entries
            self.visibility = visibility
            self.lastUsed = lastUsed
            let prefix = directory.hasSuffix("/") ? directory : directory + "/"
            let relative = directory == root ? "" : String(directory.dropFirst(
                root.count + (root.hasSuffix("/") ? 0 : 1))) + "/"
            let isVisible: (String, Bool) -> Bool = visibility.revealAll ? { _, _ in true } :
                visibility.rules.visibilityForChildren(of: relative, ignoreCase: visibility.ignoreCase)
            func child(for entry: WorkspaceEntry) -> Item? {
                // An otherwise hidden parent can be present only as a route to an exception.
                guard isVisible(entry.name, entry.isDirectory)
                    || visibility.revealedChildren.contains(.init(name: entry.name, isDirectory: entry.isDirectory))
                else { return nil }
                return Item(name: entry.name, path: prefix + entry.name,
                            isDirectory: entry.isDirectory, isSymlink: entry.isSymlink)
            }
            if let previous, previous.visibility == visibility,
               let children = Self.updatedChildren(from: previous, entries: entries, prefix: prefix, child: child(for:)) {
                self.children = children
                return
            }
            var children: [Item] = []
            children.reserveCapacity(entries.count)
            for entry in entries {
                if let item = child(for: entry) { children.append(item) }
            }
            TreeDisplayModel.sortChildren(&children)
            self.children = children
        }

        private static func updatedChildren(
            from previous: Self, entries: [WorkspaceEntry], prefix: String, child: (WorkspaceEntry) -> Item?
        ) -> [Item]? {
            guard let old = previous.entries, let first = previous.children.first else { return nil }
            // Cache keys use Swift String equality; preserve the exact path spelling.
            guard first.path.utf8.count == prefix.utf8.count + first.name.utf8.count,
                  first.path.utf8.starts(with: prefix.utf8),
                  first.path.utf8.suffix(first.name.utf8.count).elementsEqual(first.name.utf8) else { return nil }
            let added = entries.count > old.count
            let (shorter, longer) = added ? (old, entries) : (entries, old)
            guard longer.count - shorter.count == 1 else { return nil }
            func sameEntry(_ a: WorkspaceEntry, _ b: WorkspaceEntry) -> Bool {
                a.isDirectory == b.isDirectory && a.isSymlink == b.isSymlink
                    && a.name.utf8.elementsEqual(b.name.utf8)
            }
            var changed = 0
            while changed < shorter.count, sameEntry(shorter[changed], longer[changed]) { changed += 1 }
            for index in changed..<shorter.count where !sameEntry(shorter[index], longer[index + 1]) { return nil }

            var children = previous.children
            // Reuse only a strict order under the current comparator. Equal sort keys
            // still need the stable sort over the freshly read directory order.
            for index in children.indices.dropFirst()
            where TreeDisplayModel.compareChildren(children[index - 1], children[index]) != .orderedAscending {
                return nil
            }
            guard let item = child(longer[changed]) else { return children }
            var lower = 0
            var upper = children.count
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                if TreeDisplayModel.compareChildren(children[mid], item) == .orderedAscending {
                    lower = mid + 1
                } else {
                    upper = mid
                }
            }
            let equivalent = lower < children.count
                && TreeDisplayModel.compareChildren(children[lower], item) == .orderedSame
            if added {
                guard !equivalent else { return nil }
                children.insert(item, at: lower)
            } else {
                guard equivalent, children[lower].isDirectory == item.isDirectory,
                      children[lower].isSymlink == item.isSymlink,
                      children[lower].path.utf8.elementsEqual(item.path.utf8) else { return nil }
                children.remove(at: lower)
            }
            return children
        }

        var singleDirectoryChild: Item? {
            guard children.count == 1, let child = children.first, child.isDirectory else { return nil }
            return child
        }

        mutating func discardEntries() {
            entries = nil
            if singleDirectoryChild == nil {
                children = []
            }
        }
    }

    private nonisolated static let warmDirectoryLimit = 128
    private nonisolated static let warmEntryBudget = 8_192
    @ObservationIgnored private var cacheAccessTick: UInt64 = 0
    @ObservationIgnored private var cachedDirectories: [String: DirectoryListing] = [:]
    @ObservationIgnored private var projectionTask: Task<Projection?, Never>?
    @ObservationIgnored private var treeEpoch: UInt64 = 0
    @ObservationIgnored private var rebuildGeneration: UInt64 = 0
    @ObservationIgnored private var isRebuilding = false
    @ObservationIgnored private var rebuildPending = false
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var rebuildWaiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var changedDirectoriesPending: Set<String> = []
    @ObservationIgnored private var localFileEventMembers: Set<UUID> = []
    private var localFileEventsEnabled: Bool { !localFileEventMembers.isEmpty }
    @ObservationIgnored private var localIndexGitDirectory: String?
    @ObservationIgnored private var localFileWatcher: GitFileEventWatcher?
    @ObservationIgnored private var localWatcherRoot = ""
    @ObservationIgnored private var localWatchMappings: [String: String] = [:]
    @ObservationIgnored private var localWatchedRootSymlinkPath: String?
    @ObservationIgnored private var localWatcherGitDirectory: String?
    @ObservationIgnored private var localWatcherGitDirectories: [String] = []
    @ObservationIgnored private var localWatcherToken: UInt64 = 0
    @ObservationIgnored private var pendingLocalEvents: [String: FSEventStreamEventFlags] = [:]
    @ObservationIgnored private var localEventRefreshTask: Task<Void, Never>?

    /// The hosting window presents native operation errors even when Files is hidden.
    @ObservationIgnored var onError: ((_ title: String, _ detail: String) -> Void)?

    func isExpanded(_ item: Item) -> Bool {
        expanded.contains(item.path)
    }

    func visibleItem(at path: String) -> Item? {
        let visible = presentation
        return visible.positions[path].map { visible.rows[$0] }
    }

    var selectedItem: Item? { selectedPath.flatMap { visibleItem(at: $0) } }

    // The explorer combines roots with each model's indexed visible rows; no
    // flattened copy of a large directory is needed for keyboard navigation.
    var navigationCount: Int { presentation.navigationCount }
    func navigationIndex(of path: String) -> Int? { presentation.navigationIndex(of: path) }
    func navigationItem(at index: Int) -> Item? {
        guard index >= 0, index < navigationCount else { return nil }
        return presentation.navigationRow(at: index)
    }

    /// The project root is a navigation target, never a removable file row.
    func focusRoot() {
        interactionRevision &+= 1
        selectedPath = nil
        selectedCompactPath = nil
        selectionAnchorPath = nil
        contextMenuTargetPath = nil
        activeDrag = nil
    }

    private var orderedSelectedPaths: [String] {
        // Read both observable inputs even on a cache hit.
        let selection = selectedPaths
        let visible = presentation
        if let orderedSelectionCache { return orderedSelectionCache }
        let paths: [String]
        if selection.count > visible.rows.count / 4 {
            paths = visible.rows.lazy.filter { !$0.isDraft && selection.contains($0.path) }.map(\.path)
        } else {
            paths = selection.compactMap { visible.positions[$0] }.sorted().map { visible.rows[$0].path }
        }
        orderedSelectionCache = paths
        return paths
    }

    private func publish(_ visible: VisibleRows) {
        orderedSelectionCache = nil
        presentation = visible
    }

    var selectedDirectoryPath: String? {
        guard let item = selectedItem else { return nil }
        if item.isDirectory, let selectedCompactPath { return selectedCompactPath }
        return operationDirectory(for: item)
    }

    func operationDirectory(for item: Item) -> String {
        item.isDirectory ? item.path : (item.path as NSString).deletingLastPathComponent
    }

    var selectedOperationPaths: [String] {
        let paths = orderedSelectedPaths
        if paths.count > 1 { return paths }
        if let selectedPath, !selectedPaths.contains(selectedPath),
           visibleItem(at: selectedPath) != nil {
            return [selectedCompactPath ?? selectedPath]
        }
        guard !paths.isEmpty else { return [] }
        if paths.count == 1, paths.first == selectedPath, let selectedCompactPath {
            return [selectedCompactPath]
        }
        return paths
    }

    func select(
        _ item: Item, extending: Bool = false, toggling: Bool = false,
        componentPath: String? = nil
    ) {
        guard !item.isDraft, visibleItem(at: item.path) != nil,
              componentPath == nil || item.compactComponents.contains(where: { $0.path == componentPath })
        else { return }
        interactionRevision &+= 1
        selectedCompactPath = extending || toggling ? nil : componentPath
        if extending {
            selectRange(to: item.path)
        } else if toggling {
            if !selectedPaths.insert(item.path).inserted {
                selectedPaths.remove(item.path)
            }
            selectionAnchorPath = item.path
        } else {
            selectedPaths = [item.path]
            selectionAnchorPath = item.path
        }
        selectedPath = item.path
        contextMenuTargetPath = nil
        activeDrag = nil
    }

    func focus(_ item: Item) {
        guard !item.isDraft, visibleItem(at: item.path) != nil
        else { return }
        interactionRevision &+= 1
        selectedPath = item.path
        selectedCompactPath = nil
        selectionAnchorPath = item.path
        contextMenuTargetPath = nil
        activeDrag = nil
    }

    func selectForContextMenu(_ item: Item, componentPath: String? = nil) {
        guard !item.isDraft, visibleItem(at: item.path) != nil,
              componentPath == nil || item.compactComponents.contains(where: { $0.path == componentPath })
        else { return }
        interactionRevision &+= 1
        contextMenuTargetPath = componentPath ?? item.path
        activeDrag = nil
    }

    func dismissContextMenu(target: String) {
        if contextMenuTargetPath == target {
            interactionRevision &+= 1
            contextMenuTargetPath = nil
        }
    }

    @discardableResult
    func moveSelection(by delta: Int, extending: Bool = false) -> Item? {
        let projection = presentation
        let count = projection.navigationCount
        guard count > 0 else { clearSelection(); return nil }
        let current = selectedPath.flatMap { projection.navigationIndex(of: $0) }
        let start = current ?? (delta >= 0 ? -1 : count)
        let next = max(0, min(count - 1, start + delta))
        let row = projection.navigationRow(at: next)
        interactionRevision &+= 1
        if extending {
            if current != next {
                if selectedPaths.contains(row.path) {
                    if let current { selectedPaths.remove(projection.navigationRow(at: current).path) }
                } else {
                    selectedPaths.insert(row.path)
                }
            }
        } else {
            selectionAnchorPath = row.path
        }
        selectedPath = row.path
        selectedCompactPath = nil
        contextMenuTargetPath = nil
        activeDrag = nil
        return row
    }

    private func selectRange(to path: String) {
        let projection = presentation
        guard let end = projection.navigationIndex(of: path) else { return }
        let anchor = selectionAnchorPath ?? selectedPath ?? path
        let start = projection.navigationIndex(of: anchor) ?? end
        func rowPath(at index: Int) -> String { projection.navigationRow(at: index).path }
        var lower = start
        var upper = start
        while lower > 0 && selectedPaths.contains(rowPath(at: lower - 1)) { lower -= 1 }
        while upper + 1 < projection.navigationCount && selectedPaths.contains(rowPath(at: upper + 1)) { upper += 1 }
        selectedPaths.subtract((lower...upper).lazy.map { rowPath(at: $0) })
        selectedPaths.formUnion((min(start, end)...max(start, end)).lazy.map { rowPath(at: $0) })
        selectionAnchorPath = rowPath(at: start)
    }

    func clearExplicitSelection() {
        interactionRevision &+= 1
        selectedPaths.removeAll()
        selectionAnchorPath = nil
        contextMenuTargetPath = nil
        activeDrag = nil
    }

    func selectAllVisible() {
        let visible = presentation.rows.compactMap { $0.isDraft ? nil : $0.path }
        interactionRevision &+= 1
        selectedPaths = Set(visible)
        orderedSelectionCache = visible
        if let selectedPath {
            if !selectedPaths.contains(selectedPath) { self.selectedPath = visible.first }
        } else {
            selectedPath = visible.first
        }
        selectionAnchorPath = nil
        selectedCompactPath = nil
        contextMenuTargetPath = nil
        activeDrag = nil
    }

    func contextSelection(for item: Item) -> [String] {
        guard !item.isDraft else { return [] }
        if selectedPaths.contains(item.path) {
            return orderedSelectedPaths
        }
        return [item.path]
    }

    func beginDrag(for item: Item) -> (nonce: UUID, paths: [String])? {
        guard let displayed = rowContaining(path: item.path) else { return nil }
        let paths = displayed.path == item.path ? contextSelection(for: displayed) : [item.path]
        let record = (nonce: UUID(), paths: paths)
        interactionRevision &+= 1
        activeDrag = record
        return record
    }

    func cancelDrag(nonce: UUID) {
        if activeDrag?.nonce == nonce {
            interactionRevision &+= 1
            activeDrag = nil
        }
    }

    func consumeDrag(nonce: UUID, paths: [String]) -> Bool {
        guard let activeDrag, activeDrag.nonce == nonce, activeDrag.paths == paths,
              paths.allSatisfy({ rowContaining(path: $0) != nil })
        else { return false }
        interactionRevision &+= 1
        self.activeDrag = nil
        return true
    }

    func clearSelection() {
        interactionRevision &+= 1
        selectedPath = nil
        selectedCompactPath = nil
        selectedPaths.removeAll()
        contextMenuTargetPath = nil
        selectionAnchorPath = nil
        activeDrag = nil
    }

    private func rowContaining(path: String) -> Item? {
        visibleItem(at: path) ?? items.first {
            !$0.isDraft && $0.isDirectory && !$0.compactPrefix.isEmpty
                && $0.compactComponents.contains { $0.path == path }
        }
    }

    /// A compact directory row is indexed by its terminal path. Walk only
    /// the ancestors of the visible item rather than scanning the whole tree.
    func visibleParent(of item: Item) -> Item? {
        var path = item.path[...]
        while let separator = path.lastIndex(of: "/") {
            path = path[..<separator]
            guard path.count >= rootPath.count, path != rootPath else { return nil }
            if let parent = visibleItem(at: String(path)), parent.isDirectory { return parent }
        }
        return nil
    }

    func nextVisibleChild(of item: Item) -> Item? {
        let visible = presentation
        guard item.isDirectory, let index = visible.positions[item.path],
              index + 1 < visible.rows.count else { return nil }
        let next = visible.rows[index + 1]
        return !next.isDraft && next.path.hasPrefix(item.path + "/") ? next : nil
    }

    /// Visible Files and an open Cmd+P share one on-demand FSEvents stream.
    func setLocalFileEventsEnabled(_ enabled: Bool, member: UUID) {
        let wasEnabled = localFileEventsEnabled
        if enabled { localFileEventMembers.insert(member) }
        else { localFileEventMembers.remove(member) }
        guard wasEnabled != localFileEventsEnabled else { return }
        if localFileEventsEnabled { configureLocalFileWatcher() }
        else { stopLocalFileWatcher() }
    }

    func setLocalFileIndexGitDirectory(_ directory: String?) {
        guard localIndexGitDirectory != directory else { return }
        localIndexGitDirectory = directory
        configureLocalFileWatcher()
    }

    static func watchedRootSymlinkPath(_ root: String) -> String? {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: root)) != nil else {
            return nil
        }
        let parent = LocalPathScope.physicalPath((root as NSString).deletingLastPathComponent)
        // FSEvents is recursive: monitoring '/' for /tmp or /var would subscribe
        // to the entire filesystem. Those top-level aliases reconcile on activation.
        guard parent != "/" else { return nil }
        return (parent as NSString).appendingPathComponent((root as NSString).lastPathComponent)
    }

    private func stopLocalFileWatcher() {
        localWatcherToken &+= 1
        localEventRefreshTask?.cancel()
        localEventRefreshTask = nil
        pendingLocalEvents.removeAll()
        localFileWatcher = nil
        localWatcherRoot = ""
        localWatchMappings.removeAll()
        localWatchedRootSymlinkPath = nil
        localWatcherGitDirectory = nil
        localWatcherGitDirectories.removeAll()
    }

    private func configureLocalFileWatcher() {
        guard localFileEventsEnabled, workspaceScope == "local", !rootPath.isEmpty else {
            if localFileWatcher != nil { stopLocalFileWatcher() }
            return
        }
        let root = rootPath
        let physicalRoot = LocalPathScope.physicalPath(root)
        var mappings = [root: physicalRoot]
        for path in visibleDirectorySymlinks {
            mappings[path] = LocalPathScope.physicalPath(path)
        }
        let gitDirectory = localIndexGitDirectory
        let linkPath = Self.watchedRootSymlinkPath(root)
        guard localFileWatcher == nil || localWatcherRoot != root || localWatchMappings != mappings
                || localWatcherGitDirectory != gitDirectory
                || localWatchedRootSymlinkPath != linkPath else { return }
        let replacedWatcher = localFileWatcher != nil
        stopLocalFileWatcher()
        var extraPaths = Array(mappings.values)
        if let linkPath {
            extraPaths.append((linkPath as NSString).deletingLastPathComponent)
        }
        let watchPaths = GitFileEventWatcher.paths(
            root: physicalRoot, gitDirectory: gitDirectory, worktrees: extraPaths
        )
        let token = localWatcherToken
        localFileWatcher = GitFileEventWatcher(paths: watchPaths, onEvents: { [weak self] events in
            let batch = Self.coalesceLocalEvents(events)
            Task { @MainActor [weak self] in
                guard let self, self.localWatcherToken == token,
                      self.localFileEventsEnabled, self.rootPath == root,
                      self.workspaceScope == "local" else { return }
                self.queueLocalFileEvents(batch)
            }
        })
        if localFileWatcher != nil {
            localWatcherRoot = root
            localWatchMappings = mappings
            localWatchedRootSymlinkPath = linkPath
            localWatcherGitDirectory = gitDirectory
            localWatcherGitDirectories = gitDirectory.map(GitFileEventWatcher.gitMetadataDirectories) ?? []
            if replacedWatcher {
                // FSEvents uses SinceNow: the old and new streams cannot
                // cover the short resubscription gap without a fresh read.
                Task { @MainActor [weak self] in
                    guard let self, self.localWatcherToken == token,
                          self.localFileEventsEnabled, self.rootPath == root else { return }
                    await self.reconcileLocalFileEvents()
                }
            }
        }
    }

    private func reconcileLocalFileEvents() async {
        let epoch = treeEpoch
        let revision = contentRevision
        await rebuild(refresh: true)
        if treeEpoch == epoch, contentRevision == revision { contentRevision &+= 1 }
    }

    private nonisolated static func coalesceLocalEvents(
        _ events: [GitFileEventWatcher.Event]
    ) -> [String: FSEventStreamEventFlags] {
        var paths: [String: FSEventStreamEventFlags] = [:]
        for event in events {
            paths[event.path, default: 0] |= event.flags
        }
        return paths
    }

    private func queueLocalFileEvents(_ batch: [String: FSEventStreamEventFlags]) {
        pendingLocalEvents.merge(batch) { $0 | $1 }
        if localEventRefreshTask == nil {
            scheduleLocalEventRefresh(after: .milliseconds(100))
        }
    }

    private func scheduleLocalEventRefresh(after delay: Duration) {
        let token = localWatcherToken
        localEventRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard let self, self.localWatcherToken == token else { return }
            let events = self.pendingLocalEvents
            self.pendingLocalEvents.removeAll()
            await self.applyLocalEvents(events)
            guard self.localWatcherToken == token else { return }
            self.localEventRefreshTask = nil
            if !self.pendingLocalEvents.isEmpty {
                self.scheduleLocalEventRefresh(after: .zero)
            }
        }
    }

    // Inject the same raw event shape without requiring a live FSEvents stream.
    func refreshForLocalEvents(_ events: [GitFileEventWatcher.Event]) async {
        let epoch = treeEpoch
        let token = localWatcherToken
        let batch = await Self.prepareLocalEvents(events)
        guard epoch == treeEpoch, token == localWatcherToken else { return }
        await applyLocalEvents(batch)
    }

    @concurrent private static func prepareLocalEvents(
        _ events: [GitFileEventWatcher.Event]
    ) async -> [String: FSEventStreamEventFlags] {
        coalesceLocalEvents(events)
    }

    private nonisolated struct LocalEventSnapshot: Equatable, Sendable {
        let root: String
        let mappings: [String: String]
        let rootLink: String?
        let gitDirectories: [String]
        let loaded: Set<String>
        let exclude: FilesExcludeGlob
        let showExcluded: Bool
        let revealedFiles: Set<String>
    }

    private nonisolated enum LocalEventPlan: Sendable {
        case reconcile
        case refresh(directories: Set<String>, indexInvalidated: Bool)
    }

    private var localEventSnapshot: LocalEventSnapshot {
        LocalEventSnapshot(
            root: rootPath, mappings: localWatchMappings, rootLink: localWatchedRootSymlinkPath,
            gitDirectories: localWatcherGitDirectories, loaded: Set(cachedDirectories.keys),
            exclude: settings.fileExclusions, showExcluded: showExcluded, revealedFiles: visibility.revealedFiles
        )
    }

    /// The batch decides what to re-read; it must never apply event paths as rows.
    private func applyLocalEvents(_ events: [String: FSEventStreamEventFlags]) async {
        guard workspaceScope == "local", !rootPath.isEmpty, !events.isEmpty else { return }
        let epoch = treeEpoch
        let token = localWatcherToken
        var snapshot = localEventSnapshot
        while !Task.isCancelled {
            guard let plan = await Self.planLocalEvents(events, snapshot: snapshot),
                  epoch == treeEpoch, token == localWatcherToken, !Task.isCancelled else { return }
            let current = localEventSnapshot
            // A directory expanded while planning can enter the cache before the batch applies.
            if current != snapshot {
                snapshot = current
                continue
            }
            switch plan {
            case .reconcile:
                await reconcileLocalFileEvents()
            case .refresh(let directories, let indexInvalidated):
                let revision = contentRevision
                if !directories.isEmpty { await rebuild(changed: directories) }
                if indexInvalidated, epoch == treeEpoch, token == localWatcherToken,
                   contentRevision == revision, !Task.isCancelled {
                    contentRevision &+= 1
                }
            }
            return
        }
    }

    @concurrent private static func planLocalEvents(
        _ events: [String: FSEventStreamEventFlags], snapshot: LocalEventSnapshot
    ) async -> LocalEventPlan? {
        let root = snapshot.root
        let rescanAll = FSEventStreamEventFlags(
            kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped
                | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        )
        if events.values.contains(where: { $0 & rescanAll != 0 }) { return .reconcile }
        let subtree = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        if let link = snapshot.rootLink {
            let parent = (link as NSString).deletingLastPathComponent
            if events[link] != nil
                || ((events[parent, default: 0] & subtree) != 0
                    && LocalPathScope.physicalPath(root) != snapshot.mappings[root]) {
                return .reconcile
            }
        }
        let structural = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed
        ) | subtree
        let directoryEntry = structural | FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsSymlink
        )
        let loaded = snapshot.loaded
        let mappings = snapshot.mappings.isEmpty ? [root: LocalPathScope.physicalPath(root)] : snapshot.mappings
        let metadataRoots = [root + "/.git"] + snapshot.gitDirectories
        var directories: Set<String> = []
        var unseenStructuralChange = false
        for (reported, flags) in events {
            guard !Task.isCancelled else { return nil }
            // Preserve the raw event spelling for deleted paths and physical aliases.
            if flags & subtree != 0 || (!snapshot.gitDirectories.isEmpty
                && affectsFileIndex(reported, root: root, gitDirectories: snapshot.gitDirectories)) {
                unseenStructuralChange = true
            }
            var aliases = mappings.compactMap { logical, physical -> String? in
                guard LocalPathScope.contains(reported, in: physical) else { return nil }
                let relative = String(reported.dropFirst(physical.count))
                return logical == "/" ? reported : logical + relative
            }
            if aliases.isEmpty, LocalPathScope.contains(reported, in: root) { aliases = [reported] }
            for path in aliases {
                if affectsFileIndex(path, root: root, gitDirectories: snapshot.gitDirectories) {
                    unseenStructuralChange = true
                }
                // Content-only edits do not invalidate directory entries.
                guard flags & directoryEntry != 0 else { continue }
                if !snapshot.showExcluded,
                   metadataRoots.contains(where: { LocalPathScope.contains(path, in: $0) }),
                   !isVisible(path, in: root, excluding: snapshot.exclude, directory: false),
                   !snapshot.revealedFiles.contains(where: { LocalPathScope.contains($0, in: path) }) {
                    continue
                }
                if path == root {
                    directories.formUnion(loaded)
                    directories.insert(root)
                    continue
                }
                let parent = (path as NSString).deletingLastPathComponent
                if loaded.contains(parent) { directories.insert(parent) }
                if loaded.contains(path) { directories.insert(path) }
                if flags & subtree != 0 {
                    directories.formUnion(loaded.filter { LocalPathScope.contains($0, in: path) })
                }
                if !unseenStructuralChange, flags & structural != 0 {
                    // Cmd+P indexes directories beyond the loaded/visible frontier.
                    let unread = !loaded.contains(parent) && !loaded.contains(path)
                    unseenStructuralChange = unread
                        || (!snapshot.showExcluded && !isVisible(parent, in: root, excluding: snapshot.exclude))
                }
            }
        }
        return .refresh(directories: directories, indexInvalidated: unseenStructuralChange)
    }

    private nonisolated static func affectsFileIndex(
        _ path: String, root: String, gitDirectories: [String]
    ) -> Bool {
        if path == root + "/.git" || (path.hasSuffix("/.gitignore") && LocalPathScope.contains(path, in: root)) {
            return true
        }
        let directories = gitDirectories.isEmpty ? [root + "/.git"] : gitDirectories
        // FSEvents can report an ancestor of a linked worktree's external index.
        if directories.contains(where: { LocalPathScope.contains($0, in: path) }) { return true }
        for directory in directories where LocalPathScope.contains(path, in: directory) {
            let relative = String(path.dropFirst(directory.count + 1))
            if ["index", "HEAD", "packed-refs", "config", "commondir", "info/exclude"].contains(relative)
                || relative.hasPrefix("refs/") && !relative.hasSuffix(".lock") {
                return true
            }
        }
        return false
    }

    func syncedTarget(for context: PanelContext) -> PanelContext.Identity? {
        guard !rootPath.isEmpty, workspaceScope == context.scope,
              panelIdentity == context.identity,
              connectionRevision == context.connectionRevision,
              (backend as AnyObject) === (context.backend as AnyObject)
        else { return nil }
        return context.identity
    }

    func matchesIndexTarget(root: String, context: PanelContext) -> Bool {
        rootPath == root && syncedTarget(for: context) != nil
    }

    /// Switches the visible root without discarding expansion state from the
    /// previously visited directory. Data is still reread on every refresh.
    @discardableResult
    func sync(
        root: String, backend: WorkspaceBackend, scope: String = "local",
        panelIdentity: PanelContext.Identity? = nil, connectionRevision: UInt64 = 0,
        displayedFiles: Set<String>? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        let scopeChanged = root != rootPath || workspaceScope != scope
        let backendChanged = (self.backend as AnyObject) !== (backend as AnyObject)
        let identityChanged = self.panelIdentity != panelIdentity
        let revisionChanged = self.connectionRevision != connectionRevision
        let channelChanged = backendChanged || identityChanged || revisionChanged
        // A pinned SSH connection can be replaced without changing the tree's
        // machine or root. Keep the last trustworthy rows while the new channel
        // attempts its first read; a failed read is not proof of deletion.
        let sameRemoteRootReconnected = !scopeChanged && !backendChanged && !identityChanged
            && revisionChanged && panelIdentity != nil && scope.hasPrefix("ssh:")
        if scopeChanged || channelChanged {
            stopLocalFileWatcher()
            if scopeChanged { localIndexGitDirectory = nil }
            treeEpoch &+= 1
            cancelRebuild()
            cachedDirectories.removeAll()
        }
        self.backend = backend
        self.panelIdentity = panelIdentity
        self.connectionRevision = connectionRevision
        if scopeChanged {
            if !rootPath.isEmpty {
                let previous = Root(scope: workspaceScope, path: rootPath)
                expandedByRoot[previous] = expanded
            }
            let current = Root(scope: scope, path: root)
            expanded = expandedByRoot[current] ?? []
            workspaceScope = scope
            rootPath = root
        }
        if scopeChanged || channelChanged {
            contextMenuTargetPath = nil
            activeDrag = nil
            self.displayedFiles = []
            manuallyRevealedFile = nil
            if !sameRemoteRootReconnected {
                publish(VisibleRows([]))
                visibleDirectorySymlinks = []
                showExcluded = false
                clearSelection()
            }
            // Inline editing and old rows cannot cross a replaced connection.
            renamingPath = nil
            draft = nil
        }
        if let displayedFiles { replaceDisplayedFiles(displayedFiles) }
        configureLocalFileWatcher() // Subscribe before reading the new root.
        return await rebuild(refresh: true, awaitQueuedResult: true)
    }

    func toggle(_ item: Item) async {
        guard item.isDirectory else { return }
        await setExpanded(!isExpanded(item), paths: [item.path])
    }

    func disclosureDirectories(in paths: Set<String>) -> [Item] {
        paths.compactMap { path in
            guard let item = visibleItem(at: path), item.isDirectory else { return nil }
            return item
        }
    }

    func setExpanded(_ opening: Bool, paths: Set<String>) async {
        let changed = paths.filter { path in
            visibleItem(at: path)?.isDirectory == true && expanded.contains(path) != opening
        }
        guard !changed.isEmpty else { return }
        interactionRevision &+= 1
        if opening { expanded.formUnion(changed) }
        else { expanded.subtract(changed) }
        var visible = presentation
        for path in changed {
            if let index = visible.positions[path] { visible.rows[index].isExpanded = opening }
        }
        presentation = visible
        await rebuild()
    }

    /// Transfer local file URLs only into this tree's authorized workspace.
    /// The disk operation and source-identity checks live in LocalWorkspaceBackend.
    func importFromFinder(
        _ sources: [URL], into directory: String, move: Bool = false,
        expectedIdentities: [String: LocalFileIdentity]? = nil,
        isCurrentTarget: () -> Bool
    ) async -> LocalFileTransferResult? {
        let root = rootPath
        let scope = workspaceScope
        let epoch = treeEpoch
        let requested = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.path
        let targetRoot = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
        guard !sources.isEmpty, !root.isEmpty, scope == "local",
              backend is LocalWorkspaceBackend, isCurrentTarget()
        else { return nil }
        // A visible symlink may resolve outside the project. Reject both
        // lexical escapes and resolved escapes, and tell the user why this
        // otherwise accepted Finder drop did not create any files.
        let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let resolvedTarget = URL(fileURLWithPath: requested).resolvingSymlinksInPath().path
        guard LocalPathScope.contains(requested, in: targetRoot),
              LocalPathScope.contains(resolvedTarget, in: resolvedRoot) else {
            presentError(
                String(localized: "Couldn’t import some files or folders.", table: "Workspace"),
                String(localized: "Target folder is outside this project: \(directory)", table: "Workspace")
            )
            return nil
        }
        // Copy through the validated physical directory, not a symlink that can be retargeted.
        let result = await LocalWorkspaceBackend.shared.transferLocalFiles(
            sources, into: resolvedTarget, move: move, authorizedRoot: resolvedRoot,
            expectedIdentities: expectedIdentities
        )
        if epoch == treeEpoch, scope == workspaceScope, root == rootPath, isCurrentTarget() {
            for moved in result.moved {
                if LocalPathScope.contains(moved.source, in: root) {
                    remapPaths(from: moved.source, to: moved.destination)
                }
                invalidateDirectory(containing: moved.source)
            }
            await rebuild(refresh: true)
            if !result.failures.isEmpty {
                presentError(
                    String(localized: "Couldn’t import some files or folders.", table: "Workspace"),
                    result.failures.joined(separator: "\n")
                )
            }
        }
        return result
    }

    enum FileOperation {
        case copy, move, delete
    }

    struct FileBatchResult {
        var succeeded: [(source: String, destination: String?)] = []
        var copiedWithoutRemoval: [(source: String, destination: String, retainedAt: String)] = []
        var failures: [String] = []
    }

    private var canMutateCurrentFiles: Bool {
        !workspaceScope.hasPrefix("ssh:") || cachedDirectories[rootPath] != nil
    }

    /// One source entry per operation; parent selections absorb descendants.
    func performFileOperation(
        _ action: FileOperation, paths: [String], into directory: String?,
        isCurrentTarget: () -> Bool = { true }
    ) async -> FileBatchResult {
        let root = rootPath
        let scope = workspaceScope
        let epoch = treeEpoch
        let backend = self.backend
        guard !root.isEmpty, isCurrentTarget() else { return FileBatchResult() }
        guard canMutateCurrentFiles else {
            let reason = String(localized:
                "Remote file list has not been verified after reconnecting.", table: "Workspace")
            presentError(
                String(localized: "Couldn’t complete file operation.", table: "Workspace"), reason
            )
            return FileBatchResult(failures: [reason])
        }
        let sourcePaths = Array(Set(ImageAnnotationSidecar.coalescedSelection(paths))).sorted {
            $0.count == $1.count ? $0 < $1 : $0.count < $1.count
        }.reduce(into: [String]()) { accepted, path in
            guard !accepted.contains(where: { LocalPathScope.contains(path, in: $0) }) else { return }
            accepted.append(path)
        }

        var result = FileBatchResult()
        guard let rootPath = LocalPathScope.lexicalPath(root) else {
            return FileBatchResult(failures: [String(localized: "Couldn’t complete file operation.", table: "Workspace")])
        }
        let targetPath = directory.flatMap(LocalPathScope.lexicalPath)
        let physicalRoot: String
        do {
            physicalRoot = try await Self.physicalDirectory(
                root, backend: backend, scope: scope
            )
        } catch {
            result.failures = sourcePaths.map { "\($0): \(error.localizedDescription)" }
            if root == self.rootPath, scope == workspaceScope, epoch == treeEpoch,
               isCurrentTarget() {
                presentError(String(localized: "Couldn’t complete file operation.", table: "Workspace"),
                             result.failures.joined(separator: "\n"))
            }
            return result
        }
        var resolvedParents: [String: String] = [:]
        var physicalTarget: String?
        if action == .copy || action == .move {
            guard let targetPath, LocalPathScope.contains(targetPath, in: rootPath) else {
                result.failures = sourcePaths.map {
                    String(localized: "Destination is outside the current project: \($0)", table: "Workspace")
                }
                if root == self.rootPath, scope == workspaceScope, epoch == treeEpoch,
                   isCurrentTarget() {
                    presentError(String(localized: "Couldn’t complete file operation.", table: "Workspace"),
                                 result.failures.joined(separator: "\n"))
                }
                return result
            }
            do {
                let resolvedTarget = try await Self.physicalDirectory(
                    targetPath, backend: backend, scope: scope
                )
                guard LocalPathScope.contains(resolvedTarget, in: physicalRoot) else {
                    throw NSError(
                        domain: "Bailey.Files", code: 3,
                        userInfo: [NSLocalizedDescriptionKey:
                            String(localized: "Destination folder is outside this project.", table: "Workspace")]
                    )
                }
                physicalTarget = resolvedTarget
            } catch {
                result.failures = sourcePaths.map { "\($0): \(error.localizedDescription)" }
                if root == self.rootPath && scope == workspaceScope, epoch == treeEpoch,
                   isCurrentTarget() {
                    presentError(String(localized: "Couldn’t complete file operation.", table: "Workspace"),
                                 result.failures.joined(separator: "\n"))
                }
                return result
            }
        }

        for source in sourcePaths {
            guard isCurrentTarget(), root == self.rootPath, scope == workspaceScope,
                  epoch == treeEpoch else { break }
            let normalized = LocalPathScope.lexicalPath(source)
            guard normalized == source,
                  source != rootPath, LocalPathScope.contains(source, in: rootPath) else {
                result.failures.append(
                    String(localized: "Source is outside the current project: \(source)", table: "Workspace")
                )
                continue
            }
            let sourceParent = (source as NSString).deletingLastPathComponent
            let resolvedParent: String
            do {
                if let cached = resolvedParents[sourceParent] {
                    resolvedParent = cached
                } else {
                    resolvedParent = try await Self.physicalDirectory(
                        sourceParent, backend: backend, scope: scope
                    )
                    resolvedParents[sourceParent] = resolvedParent
                }
                guard LocalPathScope.contains(resolvedParent, in: physicalRoot) else {
                    throw NSError(
                        domain: "Bailey.Files", code: 4,
                        userInfo: [NSLocalizedDescriptionKey:
                            String(localized: "Source folder is outside this project.", table: "Workspace")]
                    )
                }
            } catch {
                result.failures.append("\(source): \(error.localizedDescription)")
                continue
            }
            guard isCurrentTarget(), root == self.rootPath, scope == workspaceScope,
                  epoch == treeEpoch else { break }
            // Pin IO to the verified physical parent. A directory symlink may
            // change targets while a backend call is awaiting execution.
            let physicalSource = (resolvedParent as NSString)
                .appendingPathComponent((source as NSString).lastPathComponent)
            let destination = targetPath.map {
                ($0 as NSString).appendingPathComponent((source as NSString).lastPathComponent)
            }
            let physicalDestination = physicalTarget.map {
                ($0 as NSString).appendingPathComponent((source as NSString).lastPathComponent)
            }
            do {
                var completedDestination = destination
                var includesAnnotation = false
                if scope == "local", backend is LocalWorkspaceBackend,
                   action == .copy || action == .move {
                    guard let physicalTarget, let targetPath else { continue }
                    guard let expectedIdentity = LocalFileIdentity.read(physicalSource) else {
                        throw WorkspaceError.notFound
                    }
                    let outcome = try await LocalWorkspaceBackend.shared.transferLocalFile(
                        from: physicalSource, into: physicalTarget, move: action == .move,
                        expectedIdentity: expectedIdentity, authorizedRoot: physicalRoot
                    )
                    switch outcome {
                    case .copied(let path), .moved(let path):
                        completedDestination = (targetPath as NSString)
                            .appendingPathComponent((path as NSString).lastPathComponent)
                    case .copiedPair(let path), .movedPair(let path):
                        includesAnnotation = true
                        completedDestination = (targetPath as NSString)
                            .appendingPathComponent((path as NSString).lastPathComponent)
                    case .copiedWithoutRemoval(let path, let retainedAt):
                        let copy = (targetPath as NSString)
                            .appendingPathComponent((path as NSString).lastPathComponent)
                        result.copiedWithoutRemoval.append((source, copy, retainedAt))
                        result.failures.append(
                            "\(source): Copied to \(copy), but retained at \(retainedAt)."
                        )
                        continue
                    case .unchanged: continue
                    }
                } else {
                    let pair = try await ImageAnnotationSidecar.pair(at: physicalSource, backend: backend)
                    if pair == nil, let physicalDestination, physicalDestination != physicalSource {
                        try await ImageAnnotationSidecar.requireUnpaired(physicalDestination, backend: backend)
                    }
                    guard isCurrentTarget(), root == self.rootPath, scope == workspaceScope,
                          epoch == treeEpoch else { break }
                    switch action {
                    case .copy:
                        guard let physicalDestination else { continue }
                        if physicalSource == physicalDestination || source == targetPath {
                            let sourceType = try await backend.stat(path: physicalSource)
                            guard sourceType?.isDirectory != true else {
                                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
                            }
                            let name = try await Self.copyWithUniqueName(
                                source: physicalSource, into: resolvedParent, backend: backend, pair: pair
                            )
                            completedDestination = (sourceParent as NSString).appendingPathComponent(name)
                        } else if let pair {
                            try await pair.copy(to: physicalDestination, backend: backend)
                        } else {
                            try await backend.copy(from: physicalSource, to: physicalDestination)
                        }
                    case .move:
                        guard let physicalDestination, physicalDestination != physicalSource else { continue }
                        if let pair { try await pair.move(to: physicalDestination, backend: backend) }
                        else { try await backend.rename(from: physicalSource, to: physicalDestination) }
                    case .delete:
                        if let pair { try await pair.remove(backend: backend) }
                        else { try await backend.delete(paths: [physicalSource]) }
                    }
                    includesAnnotation = pair != nil
                }
                result.succeeded.append((
                    source: source, destination: action == .delete ? nil : completedDestination
                ))
                if includesAnnotation {
                    result.succeeded.append((source: ImageAnnotationSidecar.path(for: source),
                        destination: action == .delete ? nil : completedDestination.map { ImageAnnotationSidecar.path(for: $0) }))
                }
            } catch {
                result.failures.append("\(source): \(error.localizedDescription)")
                if root == self.rootPath, scope == workspaceScope, epoch == treeEpoch {
                    invalidateDirectory(containing: source)
                    if let destination { invalidateDirectory(containing: destination) }
                }
            }
        }

        if root == self.rootPath, scope == workspaceScope, epoch == treeEpoch,
           isCurrentTarget() {
            for entry in result.succeeded {
                if action == .move, let destination = entry.destination {
                    remapPaths(from: entry.source, to: destination)
                } else if action == .delete {
                    expanded = expanded.filter {
                        !LocalPathScope.contains($0, in: entry.source)
                    }
                }
                invalidateDirectory(containing: entry.source)
                if let destination = entry.destination { invalidateDirectory(containing: destination) }
            }
            for entry in result.copiedWithoutRemoval {
                invalidateDirectory(containing: entry.destination)
            }
            if !result.succeeded.isEmpty || !result.copiedWithoutRemoval.isEmpty || !result.failures.isEmpty {
                await rebuild(refresh: true)
            }
            if !result.failures.isEmpty {
                presentError(String(localized: "Couldn’t complete file operation.", table: "Workspace"),
                             result.failures.joined(separator: "\n"))
            }
        }
        return result
    }

    private static func copyWithUniqueName(
        source: String, into parent: String, backend: WorkspaceBackend, pair: ImageAnnotationSidecar.Pair?
    ) async throws -> String {
        let original = (source as NSString).lastPathComponent
        let fileExtension = (original as NSString).pathExtension
        let stem = fileExtension.isEmpty ? original : String(original.dropLast(fileExtension.count + 1))
        for number in 1...100 {
            let suffix = number == 1 ? " copy" : " copy \(number)"
            let name = stem + suffix + (fileExtension.isEmpty ? "" : "." + fileExtension)
            let candidate = (parent as NSString).appendingPathComponent(name)
            if let pair {
                if try await ImageAnnotationSidecar.entryExists(candidate, backend: backend) { continue }
                if try await ImageAnnotationSidecar.entryExists(ImageAnnotationSidecar.path(for: candidate), backend: backend) { continue }
                try await pair.copy(to: candidate, backend: backend)
                return name
            }
            do {
                try await ImageAnnotationSidecar.requireUnpaired(candidate, backend: backend)
                try await backend.copy(from: source, to: candidate)
                return name
            } catch {
                let existing = try? await backend.stat(path: candidate)
                let link = try? await backend.readSymlinkDestination(path: candidate)
                if existing == nil && link == nil { throw error }
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private static func physicalDirectory(
        _ path: String, backend: WorkspaceBackend, scope: String
    ) async throws -> String {
        try await physicalDirectory(path, backend: backend, local: scope == "local")
    }

    @concurrent private static func physicalDirectory(
        _ path: String, backend: WorkspaceBackend, local: Bool
    ) async throws -> String {
        if local {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        let result = try await backend.run(
            argv: ["pwd", "-P"], cwd: path, env: nil, stdin: nil, timeout: 25
        )
        guard let resolved = parsedPhysicalPath(result) else { throw WorkspaceError.notFound }
        return resolved
    }

    nonisolated private static func parsedPhysicalPath(_ result: WorkspaceRunResult) -> String? {
        guard result.status == 0, result.stdout.count <= 16_384, result.stdout.last == 10,
              let resolved = String(data: result.stdout.dropLast(), encoding: .utf8),
              resolved == LocalPathScope.lexicalPath(resolved) else { return nil }
        return resolved
    }

    @concurrent private static func isRevealableFile(
        _ path: String, in physicalRoot: String, backend: WorkspaceBackend, local: Bool
    ) async -> Bool {
        do {
            let physicalParent = try await physicalDirectory(
                (path as NSString).deletingLastPathComponent, backend: backend, local: local
            )
            guard LocalPathScope.contains(physicalParent, in: physicalRoot),
                  let stat = try await backend.stat(path: path) else { return false }
            guard stat.isSymlink else { return stat.isRegular }
            // SSH stat follows leaf symlinks; still verify the target's actual root.
            guard !stat.isDirectory else { return false }
            if !local {
                guard stat.isRegular else { return false }
                let result = try await backend.run(argv: ["realpath", "--", path], cwd: nil,
                                                   env: nil, stdin: nil, timeout: 25)
                return parsedPhysicalPath(result).map { LocalPathScope.contains($0, in: physicalRoot) } == true
            }
            // The exception is for the link's own Files row, not a second row for its target.
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard LocalPathScope.contains(resolved, in: physicalRoot) else { return false }
            return try await backend.stat(path: resolved)?.isRegular == true
        } catch { return false }
    }

    @concurrent private static func revealedChildren(
        for targets: Set<String>, root: String, backend: WorkspaceBackend, local: Bool
    ) async -> [String: Set<RevealedEntry>] {
        guard !targets.isEmpty,
              let physicalRoot = try? await physicalDirectory(root, backend: backend, local: local)
        else { return [:] }
        var children: [String: Set<RevealedEntry>] = [:]
        for path in targets {
            guard !Task.isCancelled, let parts = relativeFileComponents(path, in: root),
                  await isRevealableFile(path, in: physicalRoot, backend: backend, local: local)
            else { continue }
            var parent = root
            for (index, component) in parts.enumerated() {
                let name = String(component)
                children[parent, default: []].insert(.init(name: name, isDirectory: index != parts.count - 1))
                parent = (parent as NSString).appendingPathComponent(name)
            }
        }
        return children
    }

    // MARK: - Rename

    func beginRename(_ item: Item) {
        renamingPath = item.path
        if visibleItem(at: item.path) == nil {
            Task { await rebuild() }
        }
    }

    func cancelRename() {
        renamingPath = nil
        Task { await rebuild() }
    }

    /// Renames `item` in place. No-ops on an empty or unchanged name; shows an
    /// alert if the name collides or the filesystem move fails. Returns the new
    /// absolute path when the file actually moved, so callers can follow it
    /// (e.g. re-point open tabs).
    @discardableResult
    func rename(_ item: Item, to newName: String, didMoveAnnotation: ((String, String) -> Void)? = nil) async -> String? {
        let backend = self.backend
        let scope = workspaceScope
        let root = rootPath
        let epoch = treeEpoch
        renamingPath = nil
        guard !newName.isEmpty, newName != item.name else { return nil }
        guard canMutateCurrentFiles else {
            presentError(
                String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"),
                String(localized: "Remote file list has not been verified after reconnecting.",
                       table: "Workspace")
            )
            return nil
        }
        guard !newName.contains("/"), !newName.contains("\0"),
              newName != ".", newName != ".." else {
            presentError(
                String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"),
                String(localized: "A name can’t contain “/” or be “.” or “..”.", table: "Workspace")
            )
            return nil
        }
        let dir = (item.path as NSString).deletingLastPathComponent
        let dest = (dir as NSString).appendingPathComponent(newName)
        let physicalParent: String
        do {
            let physicalRoot = try await Self.physicalDirectory(root, backend: backend, scope: scope)
            physicalParent = try await Self.physicalDirectory(dir, backend: backend, scope: scope)
            guard scope == workspaceScope, root == rootPath, epoch == treeEpoch else {
                return nil
            }
            guard LocalPathScope.contains(physicalParent, in: physicalRoot) else {
                presentError(
                    String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"),
                    String(localized: "Source folder is outside this project.", table: "Workspace")
                )
                return nil
            }
        } catch {
            if scope == workspaceScope, root == rootPath, epoch == treeEpoch {
                presentError(
                    String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"),
                    error.localizedDescription
                )
            }
            return nil
        }
        guard scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return nil }
        let physicalSource = (physicalParent as NSString).appendingPathComponent(item.name)
        let physicalDest = (physicalParent as NSString).appendingPathComponent(newName)
        // A case-only rename ("foo"→"Foo") maps to the same file on a
        // case-insensitive volume, so don't treat that as a collision.
        let caseOnlyChange = newName.lowercased() == item.name.lowercased()
        let exists: WorkspaceStat?
        do {
            exists = try await backend.stat(path: physicalDest)
        } catch {
            if scope == workspaceScope, root == rootPath, epoch == treeEpoch {
                presentError(String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"), error.localizedDescription)
            }
            return nil
        }
        guard scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return nil }
        guard caseOnlyChange || exists == nil else {
            presentError(
                String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"),
                String(localized: "An item named “\(newName)” already exists here.", table: "Workspace")
            )
            return nil
        }
        var includesAnnotation = false
        do {
            let pair = try await ImageAnnotationSidecar.pair(at: physicalSource, backend: backend)
            if pair == nil { try await ImageAnnotationSidecar.requireUnpaired(physicalDest, backend: backend) }
            guard scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return nil }
            if let pair {
                try await pair.move(to: physicalDest, backend: backend)
                includesAnnotation = true
                didMoveAnnotation?(ImageAnnotationSidecar.path(for: item.path), ImageAnnotationSidecar.path(for: dest))
            } else {
                try await backend.rename(from: physicalSource, to: physicalDest)
            }
        } catch {
            if scope == workspaceScope, root == rootPath, epoch == treeEpoch {
                presentError(String(localized: "Couldn’t rename to “\(newName)”.", table: "Workspace"), error.localizedDescription)
                invalidateDirectory(containing: item.path)
                await rebuild()
            }
            return nil
        }
        // The disk mutation succeeded; only the old tree's visual state is stale.
        guard scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return dest }
        remapPaths(from: item.path, to: dest)
        if includesAnnotation {
            remapPaths(from: ImageAnnotationSidecar.path(for: item.path), to: ImageAnnotationSidecar.path(for: dest))
        }
        invalidateDirectory(containing: item.path)
        await rebuild()
        return dest
    }

    private func remapPaths(from oldPath: String, to newPath: String) {
        func moved(_ path: String) -> String {
            guard LocalPathScope.contains(path, in: oldPath) else { return path }
            return newPath + String(path.dropFirst(oldPath.count))
        }
        expanded = Set(expanded.map(moved))
        selectedPath = selectedPath.map(moved)
        selectedCompactPath = selectedCompactPath.map(moved)
        selectedPaths = Set(selectedPaths.map(moved))
        selectionAnchorPath = selectionAnchorPath.map(moved)
    }

    // MARK: - Create (inline draft)

    /// Opens an inline input row for a new file inside `directory`.
    func beginNewFile(in directory: String) async {
        await startDraft(in: directory, isDirectory: false)
    }

    /// Opens an inline input row for a new folder inside `directory`.
    func beginNewFolder(in directory: String) async {
        await startDraft(in: directory, isDirectory: true)
    }

    private func startDraft(in directory: String, isDirectory: Bool) async {
        renamingPath = nil
        draft = Draft(parentDir: directory, isDirectory: isDirectory)
        // Reveal the folder's contents so the input row is visible.
        expanded.insert(directory)
        await rebuild()
    }

    func cancelDraft() async {
        guard draft != nil else { return }
        draft = nil
        await rebuild()
    }

    /// Commits the pending draft, creating the file or folder. An empty name
    /// cancels (matching VS Code). Returns the new file's path — for files
    /// only — so the caller can open it.
    @discardableResult
    func commitDraft(name: String, isCurrentTarget: () -> Bool = { true }) async -> String? {
        guard isCurrentTarget(), let draft else { return nil }
        guard canMutateCurrentFiles else {
            presentError(
                String(localized: "Couldn’t complete file operation.", table: "Workspace"),
                String(localized: "Remote file list has not been verified after reconnecting.", table: "Workspace")
            )
            return nil
        }
        let backend = self.backend
        let scope = workspaceScope
        let root = rootPath
        let epoch = treeEpoch
        self.draft = nil
        guard !name.isEmpty else { await rebuild(); return nil }
        guard !name.contains("/"), !name.contains("\0"),
              name != ".", name != ".." else {
            presentError(
                String(localized: "Couldn’t create “\(name)”.", table: "Workspace"),
                String(localized: "A name can’t contain “/” or be “.” or “..”.", table: "Workspace")
            )
            await rebuild()
            return nil
        }
        let dest = (draft.parentDir as NSString).appendingPathComponent(name)
        let physicalDest: String
        do {
            let physicalRoot = try await Self.physicalDirectory(root, backend: backend, scope: scope)
            let physicalParent = try await Self.physicalDirectory(
                draft.parentDir, backend: backend, scope: scope
            )
            guard isCurrentTarget(), scope == workspaceScope,
                  root == rootPath, epoch == treeEpoch else { return nil }
            guard LocalPathScope.contains(physicalParent, in: physicalRoot) else {
                presentError(
                    String(localized: "Couldn’t create “\(name)”.", table: "Workspace"),
                    String(localized: "Target folder is outside this project.", table: "Workspace")
                )
                await rebuild()
                return nil
            }
            physicalDest = (physicalParent as NSString).appendingPathComponent(name)
        } catch {
            guard isCurrentTarget(), scope == workspaceScope,
                  root == rootPath, epoch == treeEpoch else { return nil }
            presentError(String(localized: "Couldn’t create “\(name)”.", table: "Workspace"),
                         error.localizedDescription)
            await rebuild()
            return nil
        }
        let exists: WorkspaceStat?
        do {
            exists = try await backend.stat(path: physicalDest)
        } catch {
            guard isCurrentTarget(), scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return nil }
            presentError(String(localized: "Couldn’t create “\(name)”.", table: "Workspace"), error.localizedDescription)
            await rebuild()
            return nil
        }
        guard isCurrentTarget(), scope == workspaceScope, root == rootPath,
              epoch == treeEpoch else { return nil }
        guard exists == nil else {
            presentError(
                String(localized: "Couldn’t create “\(name)”.", table: "Workspace"),
                String(localized: "An item named “\(name)” already exists here.", table: "Workspace")
            )
            await rebuild()
            return nil
        }
        var createdFile: String?
        if draft.isDirectory {
            do {
                try await backend.createDirectory(path: physicalDest)
            } catch {
                guard isCurrentTarget(), scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return nil }
                presentError(String(localized: "Couldn’t create the folder.", table: "Workspace"), error.localizedDescription)
            }
        } else {
            do {
                try await backend.createFile(path: physicalDest)
                createdFile = dest
            } catch {
                guard isCurrentTarget(), scope == workspaceScope, root == rootPath, epoch == treeEpoch else { return nil }
                presentError(String(localized: "Couldn’t create the file.", table: "Workspace"), error.localizedDescription)
            }
        }
        if isCurrentTarget(), scope == workspaceScope, root == rootPath,
           epoch == treeEpoch {
            invalidateDirectory(containing: dest)
            await rebuild()
            return createdFile
        }
        return nil
    }

    private func presentError(_ messageText: String, _ informativeText: String) {
        onError?(messageText, informativeText)
    }

    private func invalidateDirectory(containing path: String) {
        treeEpoch &+= 1
        cachedDirectories.removeValue(forKey: (path as NSString).deletingLastPathComponent)
    }

    // A cancelled caller may still be waiting for a non-cooperative backend.
    // A new request must not queue behind it, even when returning to the
    // same project. The generation rejects the old result.
    private func cancelRebuild() {
        rebuildGeneration &+= 1
        projectionTask?.cancel()
        projectionTask = nil
        isRebuilding = false
        rebuildPending = false
        refreshPending = false
        changedDirectoriesPending.removeAll()
        let waiters = rebuildWaiters
        rebuildWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: false) }
    }

    private func awaitPendingRebuild() async {
        guard isRebuilding else { return }
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            rebuildWaiters.append(continuation)
        }
    }

    @discardableResult
    private func rebuild(
        refresh: Bool = false, changed: Set<String> = [], awaitQueuedResult: Bool = false
    ) async -> Bool {
        guard !rootPath.isEmpty, !Task.isCancelled else { return false }
        if projectionTask?.isCancelled == true {
            cancelRebuild()
            // The cancelled read may have consumed pending file events.
            refreshPending = true
        }
        if refresh { refreshPending = true }
        changedDirectoriesPending.formUnion(changed)
        if isRebuilding {
            rebuildPending = true
            guard awaitQueuedResult else { return false }
            let waitingGeneration = rebuildGeneration
            let completed = await withCheckedContinuation {
                (continuation: CheckedContinuation<Bool, Never>) in
                rebuildWaiters.append(continuation)
            }
            return waitingGeneration == rebuildGeneration && completed
        }
        isRebuilding = true
        let generation = rebuildGeneration
        var readFailed = false
        repeat {
            rebuildPending = false
            let needsRefresh = refreshPending
            refreshPending = false
            let changedDirectories = changedDirectoriesPending
            changedDirectoriesPending.removeAll()
            let path = rootPath
            let epoch = treeEpoch
            let visibility = self.visibility
            let expanded = self.expanded
            let draft = self.draft
            let renaming = renamingPath
            let directories = cachedDirectories
            let backend = self.backend
            let previousRows = items
            cacheAccessTick &+= 1
            let accessTick = cacheAccessTick
            let task = Task(priority: .userInitiated) {
                await Self.project(
                    root: path, backend: backend, directories: directories,
                    expanded: expanded, draft: draft, renaming: renaming, visibility: visibility,
                    refresh: needsRefresh, changed: changedDirectories, previousRows: previousRows,
                    accessTick: accessTick
                )
            }
            projectionTask = task
            let projected = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard generation == rebuildGeneration else { return false }
            projectionTask = nil
            guard !Task.isCancelled, let projected else {
                cancelRebuild()
                refreshPending = true
                return false
            }
            readFailed = readFailed || projected.readFailed
            guard epoch == treeEpoch else {
                rebuildPending = true
                continue
            }
            cachedDirectories = projected.directories
            if projected.contentChanged { contentRevision &+= 1 }
            if visibility != self.visibility
                || expanded != self.expanded || draft != self.draft || renaming != renamingPath {
                rebuildPending = true
            }
            if !rebuildPending, projected.rootReadable {
                let visible = projected.visible ?? presentation
                let rows = visible.rows
                let positions = visible.positions
                if let contextMenuTargetPath,
                   positions[contextMenuTargetPath] == nil,
                   !rows.contains(where: {
                       !$0.compactPrefix.isEmpty
                           && $0.compactComponents.contains { $0.path == contextMenuTargetPath }
                   }) {
                    self.contextMenuTargetPath = nil
                }
                if let selectedPath, positions[selectedPath] == nil {
                    let visibleAncestor = rows
                        .filter { $0.isDirectory && selectedPath.hasPrefix($0.path + "/") }
                        .max(by: { $0.path.count < $1.path.count })
                    let compactedChild = rows.first {
                        $0.isDirectory && !$0.compactPrefix.isEmpty
                            && $0.path.hasPrefix(selectedPath + "/")
                    }
                    self.selectedPath = (visibleAncestor ?? compactedChild)?.path
                }
                let selection = selectedPaths.filter { positions[$0] != nil }
                if selection != selectedPaths { selectedPaths = selection }
                if let selectedCompactPath,
                   selectedPath.flatMap({ positions[$0] }).map({
                       rows[$0].compactComponents.contains { $0.path == selectedCompactPath }
                   }) != true {
                    self.selectedCompactPath = nil
                }
                if let anchor = selectionAnchorPath, positions[anchor] == nil {
                    selectionAnchorPath = self.selectedPath
                }
                if let updated = projected.visible { publish(updated) }
                if visibleDirectorySymlinks != projected.visibleSymlinks {
                    visibleDirectorySymlinks = projected.visibleSymlinks
                }
            }
        } while rebuildPending && generation == rebuildGeneration
        if generation == rebuildGeneration {
            isRebuilding = false
            configureLocalFileWatcher()
            let waiters = rebuildWaiters
            rebuildWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: !readFailed) }
        }
        return generation == rebuildGeneration && !readFailed
    }

    // A single published value owns the rows and their derived lookup index.
    private nonisolated struct VisibleRows: Sendable {
        var rows: [Item]
        let positions: [String: Int]
        let draftIndex: Int?

        init(_ rows: [Item]) {
            self.rows = rows
            var positions: [String: Int] = [:]
            positions.reserveCapacity(rows.count)
            var draftIndex: Int?
            for (index, row) in rows.enumerated() {
                if row.isDraft { draftIndex = index }
                else { positions[row.path] = index }
            }
            self.positions = positions
            self.draftIndex = draftIndex
        }

        var navigationCount: Int { rows.count - (draftIndex == nil ? 0 : 1) }

        func navigationRow(at index: Int) -> Item {
            rows[index + (draftIndex.map { $0 <= index } == true ? 1 : 0)]
        }

        func navigationIndex(of path: String) -> Int? {
            guard let index = positions[path] else { return nil }
            return draftIndex.map { $0 < index } == true ? index - 1 : index
        }
    }

    private nonisolated struct Projection: Sendable {
        let directories: [String: DirectoryListing]
        /// Only changed rows need a new selection and path lookup index.
        let visible: VisibleRows?
        let visibleSymlinks: Set<String>
        let rootReadable: Bool
        let readFailed: Bool
        let contentChanged: Bool
    }

    @concurrent private static func project(
        root: String, backend: WorkspaceBackend, directories: [String: DirectoryListing],
        expanded: Set<String>, draft: Draft?, renaming: String?, visibility: Visibility,
        refresh: Bool, changed: Set<String>, previousRows: [Item], accessTick: UInt64
    ) async -> Projection? {
        var directories = directories
        var queried: Set<String> = []
        var readFailed = false
        var contentChanged = false
        let temporaryChildren = await revealedChildren(
            for: visibility.revealedFiles, root: root, backend: backend, local: visibility.ignoreCase
        )
        guard !Task.isCancelled else { return nil }
        func filter(in directory: String) -> DirectoryVisibility {
            DirectoryVisibility(rules: visibility.rules, revealAll: visibility.revealAll,
                                ignoreCase: visibility.ignoreCase, revealedChildren: temporaryChildren[directory] ?? [])
        }

        if refresh || !changed.isEmpty {
            let warmPaths = directories.compactMap { $0.value.entries != nil ? $0.key : nil }
            let candidates = refresh
                ? Set(warmPaths).union(requiredDirectories(root: root, rows: previousRows))
                : changed
            let paths = candidates.filter {
                visibility.revealAll || temporaryChildren[$0] != nil
                    || isVisible($0, in: root, excluding: visibility.rules, ignoreCase: visibility.ignoreCase)
            }.sorted()
            queried.formUnion(paths)
            let fresh = await backend.list(directories: paths)
            guard !Task.isCancelled else { return nil }
            readFailed = fresh.count != paths.count
            for (directory, entries) in fresh {
                if directories[directory]?.entries != entries {
                    contentChanged = true
                    let previous = directories[directory]
                    directories[directory] = DirectoryListing(
                        entries: entries, directory: directory, root: root, visibility: filter(in: directory),
                        lastUsed: previous?.lastUsed ?? accessTick, previous: previous
                    )
                }
            }
        }

        let known = Set(directories.keys)
        var traversal = TreeDisplayModel.Traversal(
            root: root, directoryDepthLimit: 32,
            inspectDirectory: { expanded.contains($0) || known.contains($0) },
            foldDirectory: { $0 != renaming }
        ) { expanded.contains($0) }
        func needsListing(_ path: String) -> Bool {
            guard !queried.contains(path) else { return false }
            guard let listing = directories[path] else { return true }
            let current = filter(in: path)
            if let entries = listing.entries {
                // A newly visible, physically verified file can postdate a warm listing.
                let added = current.revealedChildren.subtracting(listing.visibility.revealedChildren)
                return added.contains { child in
                    !entries.contains { $0.name == child.name && $0.isDirectory == child.isDirectory }
                }
            }
            return path == root || expanded.contains(path) || listing.visibility != current
                || draft?.parentDir == path || renaming == path
        }
        while let directory = traversal.nextDirectory() {
            guard !Task.isCancelled else { return nil }
            if needsListing(directory) {
                let missing = ([directory] + traversal.pendingDirectories).filter(needsListing)
                queried.formUnion(missing)
                let fresh = await backend.list(directories: missing)
                guard !Task.isCancelled else { return nil }
                readFailed = readFailed || fresh.count != missing.count
                for (path, entries) in fresh {
                    directories[path] = DirectoryListing(
                        entries: entries, directory: path, root: root, visibility: filter(in: path),
                        lastUsed: accessTick
                    )
                }
            }
            let directoryVisibility = filter(in: directory)
            if let cached = directories[directory], cached.visibility != directoryVisibility,
               let entries = cached.entries {
                directories[directory] = DirectoryListing(
                    entries: entries, directory: directory, root: root, visibility: directoryVisibility,
                    lastUsed: cached.lastUsed
                )
            }
            if expanded.contains(directory) || directory == root {
                directories[directory]?.lastUsed = accessTick
            }
            var children = directories[directory]?.children
            if let draft, draft.parentDir == directory {
                children?.insert(Item(
                    name: "", path: directory + "/\u{1}draft",
                    isDirectory: draft.isDirectory, isDraft: true
                ), at: 0)
            }
            traversal.receive(children)
        }
        let rows = traversal.rows
        let visible = traversal.rootReadable && rows != previousRows ? VisibleRows(rows) : nil
        // The same visible links (including compacted ancestors) decide
        // watcher coverage and presentation. None of this re-reads a path.
        var visibleSymlinks: Set<String> = []
        for row in rows where row.isDirectory {
            if row.isSymlink { visibleSymlinks.insert(row.path) }
            for component in row.compactPrefix where component.isSymlink {
                visibleSymlinks.insert(component.path)
            }
        }
        if traversal.rootReadable {
            trimDirectoryCache(&directories, keeping: requiredDirectories(root: root, rows: rows))
        }
        return Projection(
            directories: directories, visible: visible, visibleSymlinks: visibleSymlinks,
            rootReadable: traversal.rootReadable, readFailed: readFailed,
            contentChanged: contentChanged
        )
    }

    nonisolated private static func requiredDirectories(root: String, rows: [Item]) -> Set<String> {
        var required: Set<String> = [root]
        for row in rows where row.isDirectory && !row.isDraft {
            if !row.compactPrefix.isEmpty {
                required.formUnion(row.compactPrefix.map(\.path))
            }
            if row.isExpanded { required.insert(row.path) }
        }
        return required
    }

    nonisolated private static func trimDirectoryCache(
        _ directories: inout [String: DirectoryListing], keeping required: Set<String>
    ) {
        // Only listings that produce visible children are unbounded. Other
        // directories share a bounded warm cache, ordered by actual use.
        let warm = directories.filter { !required.contains($0.key) && $0.value.entries != nil }
            .sorted { lhs, rhs in
                lhs.value.lastUsed != rhs.value.lastUsed
                    ? lhs.value.lastUsed > rhs.value.lastUsed : lhs.key < rhs.key
            }
        var remainingEntries = warmEntryBudget
        var remainingDirectories = warmDirectoryLimit
        for (path, listing) in warm {
            let count = listing.entries?.count ?? 0
            if count <= remainingEntries && remainingDirectories > 0 {
                remainingEntries -= count
                remainingDirectories -= 1
            } else {
                directories[path]?.discardEntries()
            }
        }

        // Preserve the known compact names without keeping all the files
        // behind a folded row. Unrelated cold directory keys can disappear.
        var compactPaths = required
        for (path, listing) in directories {
            if let child = listing.singleDirectoryChild, directories[child.path] != nil {
                compactPaths.insert(path)
                compactPaths.insert(child.path)
            }
        }
        directories = directories.filter { $0.value.entries != nil || compactPaths.contains($0.key) }
    }

    nonisolated private static func isVisible(
        _ path: String, in root: String, excluding rules: FilesExcludeGlob,
        directory: Bool = true, ignoreCase: Bool = true
    ) -> Bool {
        guard LocalPathScope.contains(path, in: root) else { return false }
        guard path != root else { return true }
        let relative = String(path.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1))
        return rules.isVisible(relative, directory: directory, ignoreCase: ignoreCase)
    }

}

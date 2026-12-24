import AppKit
import Darwin
import Foundation

/// Application-owned window registry, Finder routing and session persistence.
/// A window owns projects and native content; the application only coordinates them.
@MainActor
final class WorkspaceApplication {
    private var windows: [WorkspaceWindowModel] = []
    lazy var gitOperations = GitStatusModel.RunningOperations { [weak self] scope, owner in
        for window in self?.windows ?? [] {
            window.git.anotherWindowFinishedGitOperation(in: scope, owner: owner)
        }
    }
    /// A process-local capability for Files clipboard and internal drag payloads.
    let fileTransferToken = UUID()
    private struct FileClipboardIntent {
        let record: FileTreeClipboard.Record
        let version: Int
        let local: Bool
        let sourceIdentities: [String: LocalFileIdentity]
    }
    private var fileClipboardIntents: [NSPasteboard.Name: FileClipboardIntent] = [:]

    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func rememberFileClipboard(
        _ record: FileTreeClipboard.Record, local: Bool, pasteboard: NSPasteboard
    ) {
        var identities: [String: LocalFileIdentity] = [:]
        if local && record.cut {
            for path in record.paths {
                guard let identity = LocalFileIdentity.read(path) else {
                    fileClipboardIntents.removeValue(forKey: pasteboard.name)
                    return
                }
                identities[path] = identity
            }
        }
        fileClipboardIntents[pasteboard.name] = FileClipboardIntent(
            record: record, version: pasteboard.changeCount,
            local: local, sourceIdentities: identities
        )
    }

    func trustedFileClipboard(
        _ record: FileTreeClipboard.Record, pasteboard: NSPasteboard
    ) -> Bool {
        guard let intent = fileClipboardIntents[pasteboard.name],
              intent.version == pasteboard.changeCount, intent.record == record,
              let project = windows.flatMap(\.projects).first(where: { $0.id == record.project }),
              project.fileTree.rootPath == record.root else { return false }
        let identity = project.panelContext.identity
        guard String(reflecting: identity) == record.identity,
              intent.local == (identity.workspace == nil)
        else { return false }
        let revision = identity.workspace.flatMap { workspace in
            workspace.hasPrefix("ssh:")
                ? SSHHostWorkspaces.connectionRevision(for: String(workspace.dropFirst(4))) : nil
        }
        guard record.connectionRevision == revision else { return false }
        return intent.sourceIdentities.allSatisfy { path, original in
            LocalFileIdentity.read(path) == original
        }
    }

    private var pendingDirectories: [String] = []
    private var pendingSettings = false
    private struct PendingExternalOpen {
        let urls: [URL]
        let preferred: WorkspaceWindowModel?
        let originalProjectID: UUID?
        let originalSpaceID: UUID?
        let destination: (projectID: UUID, groupID: UUID)?
        let openContainingFolderIfNeeded: Bool
        let completion: (Bool) -> Void
    }
    private var pendingExternalFiles: [PendingExternalOpen] = []
    private var pendingRestores: [SessionSnapshot] = []
    private var pendingHistories: [String: String] = [:]
    private var loadingRestoration: Task<SessionStore.State, Never>?
    private var windowOpener: (() -> Void)?
    private var hasActivatedApp = false
    private var didAttachAnyWindow = false
    private var isOpeningWindow = false
    private var didReopenWindows = false
    private var pendingSave: Task<Void, Never>?
    private let sessionStore: SessionStore?
    private var saveSequence: UInt64 = 0
    private var latestWrite: Task<Bool, Never>?
    private(set) var isQuitting = false

    enum Persistence {
        case transient, new, restore
    }

    /// Only the real application (and tests that explicitly exercise its
    /// store) may publish session snapshots. Short-lived owners are in-memory.
    init(persistence: Persistence = .transient) {
        switch persistence {
        case .transient:
            sessionStore = nil
        case .new:
            sessionStore = SessionStore()
        case .restore:
            let store = SessionStore()
            sessionStore = store
            loadingRestoration = Task(priority: .userInitiated) { await store.loadWorkspace() }
        }
        if BaileyInstanceMode.isIsolated,
           let path = ProcessInfo.processInfo.environment["BAILEY_UI_TEST_PROJECT"],
           URL(fileURLWithPath: path).standardizedFileURL.pathComponents.contains(
               where: { $0.hasPrefix("Bailey-UITest-") }
           ) {
            pendingDirectories = [path]
        }
    }

    func finishLoadingRestoration() async {
        guard let task = loadingRestoration else { return }
        let saved = await task.value
        guard loadingRestoration != nil else { return }
        pendingRestores = saved.windows
        pendingHistories = saved.histories
        loadingRestoration = nil
    }

    func connectServices() {
        BaileySSHService.shared.application = self
        TerminalNotificationService.shared.application = self
    }

    /// Register once when the real SwiftUI scene appears or an NSWindow
    /// actually attaches. View struct evaluation never consumes a snapshot.
    func register(_ manager: WorkspaceWindowModel) {
        guard !isQuitting, loadingRestoration == nil,
              !windows.contains(where: { $0 === manager }),
              !manager.isClosed
        else { return }
        windows.append(manager)
        if !pendingRestores.isEmpty {
            _ = manager.restore(from: pendingRestores.removeFirst(), histories: pendingHistories)
        }
        if pendingRestores.isEmpty { pendingHistories = [:] }
        let directories = takePendingDirectories()
        manager.addLocalFolders(directories.map { URL(fileURLWithPath: $0, isDirectory: true) })
        manager.finishRegistration(hasNewDirectories: !directories.isEmpty)
        deliverPendingExternalFiles()
    }

    var windowCount: Int { windows.count }

    struct SpaceSettingsTarget: Hashable {
        let window: UUID
        let space: UUID
    }

    func showSettings(in manager: WorkspaceWindowModel?) {
        guard !isQuitting else { return }
        if let manager {
            guard containsWindow(manager), manager.attachedWindow?.attachedSheet == nil else { return }
            manager.showPanel(.settings)
        } else if windows.isEmpty, NSApp.keyWindow == nil {
            pendingSettings = true
            requestWindowForPendingItems()
        }
    }

    /// Retain window creation order for the Spaces picker.
    func workspaceWindowsForSettings(excluding closingWindow: NSWindow? = nil) -> [WorkspaceWindowModel] {
        windows.filter { owner in
            guard let attached = owner.attachedWindow else { return false }
            return !owner.isClosed && attached !== closingWindow
        }
    }

    func spaceOwner(for target: SpaceSettingsTarget) -> WorkspaceWindowModel? {
        workspaceWindowsForSettings().first {
            $0.settingsIdentity == target.window && $0.space(withID: target.space) != nil
        }
    }

    func containsWindow(_ window: WorkspaceWindowModel) -> Bool {
        windows.contains { $0 === window }
    }

    func owner(of window: NSWindow) -> WorkspaceWindowModel? {
        windows.first { !$0.isClosed && $0.attachedWindow === window }
    }

    func didAttach(_ manager: WorkspaceWindowModel) {
        guard containsWindow(manager), manager.attachedWindow != nil else { return }
        didAttachAnyWindow = true
        isOpeningWindow = false
        if pendingSettings {
            pendingSettings = false
            manager.showPanel(.settings)
        }
        let directories = takePendingDirectories()
        manager.addLocalFolders(directories.map { URL(fileURLWithPath: $0, isDirectory: true) })
        if !directories.isEmpty { manager.attachedWindow?.makeKeyAndOrderFront(nil) }
        deliverPendingExternalFiles()
    }

    func requestSave(from manager: WorkspaceWindowModel) {
        guard !isQuitting, containsWindow(manager) else { return }
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self, !Task.isCancelled, !self.isQuitting,
                  self.containsWindow(manager) else { return }
            self.pendingSave = nil
            self.saveAll()
        }
    }

    var hasUnsavedEditors: Bool {
        windows.contains { $0.hasUnsavedEditorsInWindow }
    }

    func saveBeforeTermination() async -> Bool {
        if isQuitting { return await finishPendingSnapshotWrite() }
        for window in windows {
            guard await window.saveBeforeWindowClose() else { return false }
        }
        guard !hasUnsavedEditors else { return false }
        isQuitting = true
        if await flushSessionSnapshot() { return true }
        isQuitting = false
        return false
    }

    @discardableResult
    func flushSessionSnapshot() async -> Bool {
        pendingSave?.cancel()
        pendingSave = nil
        await TerminalSession.capturePersistedHistory(of: windows.flatMap(\.projects).flatMap(\.sessions))
        saveAll()
        return await finishPendingSnapshotWrite()
    }

    @discardableResult
    func finishPendingSnapshotWrite() async -> Bool {
        repeat {
            let sequence = saveSequence
            let saved = await latestWrite?.value ?? true
            if sequence == saveSequence { return saved }
        } while true
    }

    func windowClosed(_ manager: WorkspaceWindowModel) {
        let abandoned = pendingExternalFiles.filter { $0.preferred === manager }
        pendingExternalFiles.removeAll { $0.preferred === manager }
        for request in abandoned { request.completion(false) }
        guard !isQuitting, containsWindow(manager) else { return }
        pendingSave?.cancel()
        pendingSave = nil
        windows.removeAll { $0 === manager }
        if windows.isEmpty {
            let snapshot = manager.makeWindowSnapshot()
            pendingRestores.insert(snapshot.snapshot, at: 0)
            pendingHistories.merge(snapshot.histories) { _, new in new }
            enqueueSnapshotWrite(windows: pendingRestores, histories: pendingHistories)
        } else {
            saveAll()
        }
        // A removed, not-yet-attached window may have held the only copy of
        // a file that a surviving Finder receiver is waiting to reuse.
        deliverPendingExternalFiles()
    }

    private func saveAll() {
        guard !windows.isEmpty else { return }
        var snapshots: [SessionSnapshot] = []
        var histories = pendingHistories
        for manager in windows {
            let snapshot = manager.makeWindowSnapshot()
            snapshots.append(snapshot.snapshot)
            histories.merge(snapshot.histories) { _, new in new }
        }
        enqueueSnapshotWrite(windows: snapshots + pendingRestores, histories: histories)
    }

    private func enqueueSnapshotWrite(windows: [SessionSnapshot], histories: [String: String]) {
        guard let sessionStore else { return }
        saveSequence &+= 1
        let transaction = SessionStore.State(windows: windows, histories: histories)
        let sequence = saveSequence
        latestWrite = Task(priority: .utility) { await sessionStore.write(transaction, sequence: sequence) }
    }

    private func fileLocation(_ content: PaneContent) -> (path: String, workspace: String?)? {
        switch content {
        case .file(let file): return (file.path, file.workspaceIdentity)
        case .diff(let diff) where diff.source == .worktree:
            return ((diff.repoRoot as NSString).appendingPathComponent(diff.path), diff.workspaceIdentity)
        case .session, .browser, .diff: return nil
        }
    }

    private func matchesFile(_ candidate: String, inside source: String, workspace: String?) -> Bool {
        if workspace == nil {
            let resolvedSource = LocalPathScope.resolvedPath(source)
            let resolvedCandidate = LocalPathScope.resolvedPath(candidate)
            return LocalPathScope.contains(candidate, in: source)
                || LocalPathScope.contains(resolvedCandidate, in: resolvedSource)
        }
        return LocalPathScope.contains(candidate, in: source)
    }

    /// Only editable resources in the actual Git repository can be saved or reloaded.
    private func gitContents(
        repository: String, scope: String, affectedPaths: [String]? = nil
    ) -> [PaneContent] {
        let workspace = scope == "local" ? nil : scope
        return windows.flatMap(\.projects).flatMap(\.tabs).compactMap { tab in
            switch tab.content {
            case .file(let file):
                guard file.workspaceIdentity == workspace,
                      matchesFile(file.path, inside: repository, workspace: workspace)
                else { return nil }
            case .diff(let diff):
                guard diff.workspaceIdentity == workspace,
                      diff.repoRoot == repository,
                      diff.source == .worktree || diff.source == .staged else { return nil }
            case .session, .browser:
                return nil
            }
            if let affectedPaths {
                let path: String?
                if case .diff(let diff) = tab.content, diff.source == .staged {
                    path = (diff.repoRoot as NSString).appendingPathComponent(diff.path)
                } else {
                    path = fileLocation(tab.content)?.path
                }
                guard let path, affectedPaths.contains(where: {
                    matchesFile(path, inside: $0, workspace: workspace)
                }) else { return nil }
            }
            return tab.content
        }
    }

    private func ensureDistinctDirtyFiles(_ affected: [PaneContent], workspace: String?) throws {
        var dirtyPaths = Set<String>()
        for content in affected where content.isDirty {
            guard let location = fileLocation(content) else { continue }
            let path = workspace == nil
                ? LocalPathScope.resolvedPath(location.path)
                : location.path
            guard dirtyPaths.insert(path).inserted else {
                throw NSError(domain: "Bailey.Files", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: String(
                        localized: "Two open editors have unsaved changes to the same file.",
                        table: "Workspace")
                ])
            }
        }
    }

    /// Save every registered editor affected by a Git worktree mutation.
    func saveBeforeGitAction(
        repository: String, scope: String, isCurrent: () -> Bool
    ) async -> Bool {
        let contents = gitContents(repository: repository, scope: scope)
        do {
            try ensureDistinctDirtyFiles(contents, workspace: scope == "local" ? nil : scope)
        } catch {
            return false
        }
        for content in contents {
            guard isCurrent() else { return false }
            await content.save()
            guard isCurrent(), !content.hasUnresolvedSave else { return false }
        }
        return isCurrent() && canRunGitAction(repository: repository, scope: scope)
    }

    func canRunGitAction(
        repository: String, scope: String, affectedPaths: [String]? = nil
    ) -> Bool {
        gitContents(repository: repository, scope: scope, affectedPaths: affectedPaths)
            .allSatisfy { !$0.hasUnresolvedSave }
    }

    func reloadAfterGitAction(
        repository: String, scope: String, affectedPaths: [String]? = nil, indexOnly: Bool = false
    ) {
        var invalidatedDiffs = Set<UUID>()
        for content in gitContents(repository: repository, scope: scope, affectedPaths: affectedPaths) {
            switch content {
            case .file(let file) where !indexOnly: file.reloadFromDiskIfClean()
            case .diff(let diff):
                let revision = diff.versionPreviewRevision
                diff.reloadAfterWorkspaceChange()
                if diff.versionPreviewRevision != revision { invalidatedDiffs.insert(diff.id) }
            default: break
            }
        }
        // Renderers can refer to assets outside the changed document itself.
        // Mutable Git snapshots also depend on HEAD and the index.
        let workspace = scope == "local" ? nil : scope
        let paths = affectedPaths ?? [repository]
        for project in windows.flatMap(\.projects) {
            for tab in project.tabs {
                let files: [FileTab]
                switch tab.content {
                case .file(let file): files = [file]
                case .diff(let diff) where diff.workspaceIdentity == workspace && diff.readOnlyReason == nil:
                    if diff.repoRoot == repository, !invalidatedDiffs.contains(diff.id) {
                        diff.invalidateVersionAssetSnapshots()
                    }
                    files = diff.presentedVersionFiles
                default: continue
                }
                guard !indexOnly else { continue }
                let root = project.workspaceIdentity == workspace ? project.customDirectory : nil
                for file in files where file.workspaceIdentity == workspace {
                    guard let directory = file.mountedPreviewAssetDirectory(in: root),
                          paths.contains(where: {
                              matchesFile($0, inside: directory, workspace: workspace)
                                  || matchesFile(directory, inside: $0, workspace: workspace)
                          }) else { continue }
                    file.refreshPreviewAssets()
                }
            }
        }
    }

    /// Coordinate file and editable worktree diff tabs across registered windows.
    func withProtectedFiles<Result>(
        paths: [String], workspace: String?,
        didSave: (@MainActor (String) -> Void)? = nil,
        operation: @MainActor () async throws -> Result
    ) async throws -> Result {
        let protectedPaths = paths.filter { path in
            guard workspace == nil, let source = LocalFileIdentity.read(path) else { return true }
            return source.mode & UInt16(S_IFMT) != UInt16(S_IFLNK)
        }
        var seen: Set<UUID> = []
        let affected = windows.flatMap(\.projects).flatMap(\.tabs).compactMap { tab -> PaneContent? in
            let content = tab.content
            guard let location = fileLocation(content), location.workspace == workspace,
                  protectedPaths.contains(where: {
                      matchesFile(location.path, inside: $0, workspace: workspace)
                  }),
                  seen.insert(content.id).inserted else { return nil }
            return content
        }.sorted { $0.id.uuidString < $1.id.uuidString }

        try ensureDistinctDirtyFiles(affected, workspace: workspace)

        var held: [PaneContent] = []
        for content in affected {
            let hadUnsavedChanges = content.isDirty
            let originalPath = fileLocation(content)?.path
            let ready: Bool
            switch content {
            case .file(let file): ready = await file.beginFileMutation()
            case .diff(let diff): ready = await diff.beginFileMutation()
            case .session, .browser: continue
            }
            guard ready else {
                held.forEach { releaseFileMutation($0) }
                throw NSError(
                    domain: "Bailey.Files", code: 1,
                    userInfo: [NSLocalizedDescriptionKey:
                        String(localized: "Could not save the open file before changing it.", table: "Workspace")]
                )
            }
            held.append(content)
            if hadUnsavedChanges, let originalPath { didSave?(originalPath) }
        }
        defer { held.forEach { releaseFileMutation($0) } }
        return try await operation()
    }

    private func releaseFileMutation(_ content: PaneContent) {
        switch content {
        case .file(let file): file.endFileMutation()
        case .diff(let diff): diff.endFileMutation()
        case .session, .browser: break
        }
    }

    /// Use the existing registered window owners, not a second path registry.
    func fileRenamed(from oldPath: String, to newPath: String, workspace: String?) {
        for window in windows {
            for project in window.projects {
                for tab in project.tabs {
                    guard case .diff(let diff) = tab.content,
                          diff.workspaceIdentity == workspace,
                          let location = fileLocation(tab.content),
                          matchesFile(location.path, inside: oldPath, workspace: workspace)
                    else { continue }
                    diff.invalidateMovedFile()
                }
                project.updateFilePaths(from: oldPath, to: newPath, workspace: workspace)
            }
        }
    }

    /// Refresh already-owned local file trees affected by moves in another project or window.
    func refreshLocalFileTrees(affectedPaths: [String], excluding destination: FileTreeModel?) async {
        var refreshed = Set<ObjectIdentifier>()
        for project in windows.flatMap(\.projects) {
            let tree = project.fileTree
            guard tree !== destination, refreshed.insert(ObjectIdentifier(tree)).inserted else { continue }
            let context = project.panelContext
            guard context.scope == "local",
                  tree.rootPath == context.cwd,
                  affectedPaths.contains(where: { matchesFile($0, inside: tree.rootPath, workspace: nil) })
            else { continue }
            _ = await tree.sync(
                root: context.cwd, backend: context.backend, scope: context.scope,
                panelIdentity: context.identity, connectionRevision: context.connectionRevision
            )
        }
    }

    /// Clean tabs close; an edit made during deletion remains visible but read-only.
    func filesDeleted(paths: [String], workspace: String?) {
        for window in windows {
            for project in window.projects {
                let targets = project.tabs.filter { tab in
                    guard let location = fileLocation(tab.content), location.workspace == workspace
                    else { return false }
                    return paths.contains { matchesFile(location.path, inside: $0, workspace: workspace) }
                }
                for tab in targets {
                    switch tab.content {
                    case .file(let file): file.invalidateDeletedFile()
                    case .diff(let diff): diff.invalidateMovedFile()
                    case .session, .browser: continue
                    }
                    if !tab.content.isDirty { project.close(tab) }
                }
            }
        }
    }

    /// A worktree is protected by any live project or content on its machine.
    func isWorktreeInUse(path: String, scope: String) -> Bool {
        func contains(_ candidate: String) -> Bool {
            let root = scope == "local"
                ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : path
            let value = scope == "local"
                ? URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path : candidate
            return LocalPathScope.contains(value, in: root)
        }
        return windows.contains { manager in
            manager.projects.contains { project in
                if project.panelContext.scope == scope {
                    if contains(project.customDirectory) { return true }
                    if project.sessions.contains(where: { contains($0.currentDirectoryPath) }) {
                        return true
                    }
                }
                return project.tabs.contains { tab in
                    switch tab.content {
                    case .file(let file):
                        return (file.workspaceIdentity ?? "local") == scope && contains(file.path)
                    case .diff(let diff):
                        return (diff.workspaceIdentity ?? "local") == scope && contains(diff.repoRoot)
                    case .session, .browser: return false
                    }
                }
            }
        }
    }

    func session(id: UUID) -> TerminalSession? {
        windows.lazy.flatMap(\.projects).flatMap(\.sessions).first { $0.id == id }
    }

    private func location(forSession id: UUID) -> (
        window: WorkspaceWindowModel, project: Project, session: TerminalSession
    )? {
        for window in windows {
            for project in window.projects {
                if let session = project.sessions.first(where: { $0.id == id }) {
                    return (window, project, session)
                }
            }
        }
        return nil
    }

    func projectName(forSession id: UUID) -> String? {
        location(forSession: id)?.project.name
    }

    func revealSession(id: UUID) {
        NSApp.activate()
        if let location = location(forSession: id) {
            location.window.revealSession(location.session)
            location.window.attachedWindow?.makeKeyAndOrderFront(nil)
        } else {
            windows.first(where: { $0.attachedWindow != nil })?
                .attachedWindow?.makeKeyAndOrderFront(nil)
        }
    }

    private func takePendingDirectories() -> [String] {
        let directories = pendingDirectories
        pendingDirectories = []
        return directories
    }

    func openDirectories(_ directories: [String]) {
        guard !directories.isEmpty else { return }
        let manager = windows.first { $0.attachedWindow != nil && $0.attachedWindow === NSApp.keyWindow }
            ?? windows.first { $0.attachedWindow != nil && $0.attachedWindow === NSApp.mainWindow }
            ?? windows.last { $0.attachedWindow != nil }
        guard let manager else {
            pendingDirectories.append(contentsOf: directories)
            requestWindowForPendingItems()
            return
        }
        manager.addLocalFolders(
            directories.map { URL(fileURLWithPath: $0, isDirectory: true) }
        )
        manager.attachedWindow?.makeKeyAndOrderFront(nil)
    }

    func openExternalFiles(
        _ urls: [URL], preferred: WorkspaceWindowModel? = nil,
        destination: (projectID: UUID, groupID: UUID)? = nil,
        openContainingFolderIfNeeded: Bool = false,
        completion: @escaping (Bool) -> Void = { _ in }
    ) {
        guard !urls.isEmpty else { completion(false); return }
        guard preferred == nil || (
            preferred?.attachedWindow != nil && preferred?.application === self
        ) else {
            completion(false)
            return
        }
        pendingExternalFiles.append(.init(
            urls: urls, preferred: preferred, originalProjectID: preferred?.selectedProjectID,
            originalSpaceID: preferred?.selectedSpaceID, destination: destination,
            openContainingFolderIfNeeded: openContainingFolderIfNeeded, completion: completion
        ))
        deliverPendingExternalFiles()
        requestWindowForPendingItems()
    }

    private func deliverPendingExternalFiles() {
        guard !pendingExternalFiles.isEmpty, pendingRestores.isEmpty,
              windows.contains(where: { $0.attachedWindow != nil })
        else { return }

        let requests = pendingExternalFiles
        pendingExternalFiles = []
        for request in requests {
            let targetUnchanged = request.preferred == nil || (
                request.preferred?.selectedProjectID == request.originalProjectID
                    && request.preferred?.selectedSpaceID == request.originalSpaceID
            )
            guard targetUnchanged,
                  request.destination.map({ request.preferred?.acceptsDockDestination($0) == true }) ?? true else {
                request.completion(false)
                continue
            }
            let requestedPaths = Set(request.urls.filter(\.isFileURL).map {
                Self.resolvedLocalPath($0.standardizedFileURL.path)
            })
            let awaitingOwner = windows.contains { manager in
                manager.attachedWindow == nil && manager.projects.contains { project in
                    project.tabs.contains { tab in
                        guard case .file(let file) = tab.content,
                              file.workspaceIdentity == nil else { return false }
                        return requestedPaths.contains(Self.resolvedLocalPath(file.path))
                    }
                }
            }
            if awaitingOwner {
                pendingExternalFiles.append(request)
                continue
            }
            let defaultManager = request.preferred
                ?? windows.first { $0.attachedWindow != nil && $0.attachedWindow === NSApp.keyWindow }
                ?? windows.first { $0.attachedWindow != nil && $0.attachedWindow === NSApp.mainWindow }
                ?? windows.last { $0.attachedWindow != nil }
            guard let defaultManager, defaultManager.attachedWindow != nil else {
                request.completion(false)
                continue
            }
            var groups: [(manager: WorkspaceWindowModel, urls: [URL], lastIndex: Int)] = []
            for (index, url) in request.urls.enumerated() {
                let resolved = url.isFileURL
                    ? Self.resolvedLocalPath(url.standardizedFileURL.path) : nil
                let alreadyOpen = resolved.flatMap { path in
                    windows.first { manager in
                        manager.projects.contains { project in
                            project.tabs.contains { tab in
                                guard case .file(let file) = tab.content,
                                      file.workspaceIdentity == nil else { return false }
                                return Self.resolvedLocalPath(file.path) == path
                            }
                        }
                    }
                }
                let target = alreadyOpen ?? defaultManager
                if let position = groups.firstIndex(where: { $0.manager === target }) {
                    groups[position].urls.append(url)
                    groups[position].lastIndex = index
                } else {
                    groups.append((manager: target, urls: [url], lastIndex: index))
                }
            }
            groups.sort { $0.lastIndex < $1.lastIndex }
            var handled = false
            var lastReceiver: WorkspaceWindowModel?
            for group in groups {
                let groupDestination = group.manager === request.preferred ? request.destination : nil
                let rejected = group.manager.openExternalLocalItems(
                    group.urls, destination: groupDestination,
                    openContainingFolderIfNeeded: request.openContainingFolderIfNeeded
                )
                handled = handled || rejected.count < group.urls.count
                if let owner = group.manager.attachedWindow, !rejected.isEmpty {
                    let message = group.manager.selectedProject == nil
                        ? String(localized: "Add a project folder before opening files.", table: "Interface")
                        : String(localized: "Some files or folders could not be opened in Bailey.", table: "Interface")
                    let details = rejected.map(\.lastPathComponent).joined(separator: "\n")
                    let error = NSError(domain: "Bailey.Finder", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: message,
                        NSLocalizedRecoverySuggestionErrorKey: details,
                    ])
                    WorkspaceNativeDialogs.showError(error, in: owner)
                }
                if rejected.count < group.urls.count { lastReceiver = group.manager }
            }
            if handled {
                NSApp.activate()
                lastReceiver?.attachedWindow?.makeKeyAndOrderFront(nil)
            }
            request.completion(handled)
        }
    }

    private static func resolvedLocalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func applicationBecameActive() {
        hasActivatedApp = true
        requestInitialWindowIfNeeded()
    }

    var registeredWindowOpener: (() -> Void)? { windowOpener }

    func registerWindowOpener(_ open: @escaping () -> Void) {
        windowOpener = open
        deliverPendingExternalFiles()
        requestInitialWindowIfNeeded()
        requestWindowForPendingItems()
    }

    private func requestInitialWindowIfNeeded() {
        // SwiftUI builds Commands before activation, when openWindow may not yet create a scene.
        guard BaileyInstanceMode.isIsolated, hasActivatedApp,
              windows.isEmpty, !didAttachAnyWindow, !isOpeningWindow,
              let windowOpener else { return }
        isOpeningWindow = true
        windowOpener()
    }

    /// Ordinary launches leave the initial window to SwiftUI. After every
    /// window closes, pending items may request a new scene through
    /// this application's own opener, never through a global NSApp window.
    private func requestWindowForPendingItems() {
        guard didAttachAnyWindow || pendingSettings,
              pendingSettings || !pendingDirectories.isEmpty || !pendingExternalFiles.isEmpty,
              windows.isEmpty,
              !isOpeningWindow
        else { return }
        isOpeningWindow = true
        if let windowOpener {
            windowOpener()
        } else {
            isOpeningWindow = false
        }
    }

    func openRestoredWindows(_ open: @escaping () -> Void) {
        registerWindowOpener(open)
        guard !didReopenWindows else { return }
        didReopenWindows = true
        DispatchQueue.main.async {
            for _ in 0..<self.pendingRestores.count { open() }
        }
    }
}

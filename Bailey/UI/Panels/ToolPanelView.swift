import AppKit
import Combine
import SwiftUI

/// Coalesces refreshes for one panel target; a different target must not wait
/// for an older SSH request to finish.
@MainActor
final class PanelSyncQueue {
    private struct Target: Equatable {
        let identity: PanelContext.Identity?
        let connectionRevision: UInt64
    }

    private var isRunning = false
    private var target: Target?
    private var generation: UInt = 0
    private var pendingBody: (() async -> Void)?
    private var activeTask: Task<Void, Never>?

    func run(
        for identity: PanelContext.Identity?, connectionRevision: UInt64 = 0,
        _ body: @escaping () async -> Void
    ) {
        let target = Target(identity: identity, connectionRevision: connectionRevision)
        if isRunning && self.target == target {
            pendingBody = body
            return
        }
        cancel()
        let currentGeneration = generation
        self.target = target
        isRunning = true
        pendingBody = nil
        activeTask = Task { @MainActor in
            var currentBody = body
            while !Task.isCancelled, currentGeneration == generation {
                await currentBody()
                guard !Task.isCancelled, currentGeneration == generation else { return }
                guard let next = pendingBody else {
                    isRunning = false
                    activeTask = nil
                    return
                }
                pendingBody = nil
                currentBody = next
            }
        }
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        pendingBody = nil
        isRunning = false
        target = nil
    }
}


/// The native heading owns its intrinsic height; SwiftUI proposes its width.
struct RemotePaneHeaderHost: NSViewRepresentable {
    let state: RemotePaneHeaderState
    let directory: String?
    let fontScale: CGFloat

    func makeNSView(context: Context) -> RemotePaneHeaderView {
        let view = RemotePaneHeaderView(frame: .zero)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: RemotePaneHeaderView, context: Context) {
        view.fontScale = fontScale
        if view.state != state { view.apply(state: state) }
        view.workingDirectory = directory
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: RemotePaneHeaderView, context: Context) -> CGSize? {
        let size = nsView.fittingSize
        return CGSize(width: proposal.width ?? size.width, height: size.height)
    }
}

/// Git continues to follow the active project; file trees have their own project owners.
struct ToolPanelView: View {
    let manager: WorkspaceWindowModel
    let git: GitStatusModel
    private let settings = AppSettings.shared
    @State private var applicationIsActive = NSApp.isActive

    private var panelFontScale: CGFloat {
        CGFloat(PanelTypography.scale(for: settings.panelFontSize))
    }

    @State private var remoteHeaderState = RemotePaneHeaderState.local

    private var currentRemoteHeaderState: RemotePaneHeaderState {
        guard let host = manager.selectedProject?.sshHost else { return .local }
        switch SSHHostWorkspaces.connectionState(for: host) {
        case .some(true): return .connected(destination: host)
        case .some(false): return .disconnected(destination: host)
        case .none: return .connecting(destination: host)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if remoteHeaderState != .local {
                RemotePaneHeaderHost(state: remoteHeaderState,
                    directory: manager.selectedProject?.customDirectory, fontScale: panelFontScale)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            GitPanel(
                model: git,
                manager: manager,
                project: manager.selectedProject,
                sshHost: manager.selectedProject?.sshHost,
                openFile: { manager.openFile($0) },
                openDiff: { entry, staged in
                    manager.openDiff(
                        repoRoot: git.repoRoot,
                        path: entry.path,
                        staged: staged,
                        untracked: entry.isUntracked,
                        origPath: entry.origPath,
                        activating: false, intent: .browse
                    )
                },
                openCommitDiff: { commit, file in
                    manager.openCommitDiff(
                        repoRoot: git.repoRoot,
                        path: file.path,
                        commitHash: file.fromStashUntracked
                            ? (commit.stash?.untrackedFilesHash ?? commit.hash) : commit.hash,
                        parentHash: file.fromStashUntracked ? nil : commit.parentHashes.first,
                        status: file.fromStashUntracked ? "A" : file.status,
                        origPath: file.originalPath,
                        activating: false, intent: .browse
                    )
                }
            )
            .id(manager.selectedProject?.panelContext.identity)
            .id(manager.selectedProject?.panelContext.connectionRevision)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { remoteHeaderState = currentRemoteHeaderState }
        .onChange(of: manager.selectedProject?.panelContext.identity) { _, _ in
            remoteHeaderState = currentRemoteHeaderState
        }
        .onReceive(NotificationCenter.default.publisher(for: SSHHostWorkspaces.connectionChanged)) { _ in
            remoteHeaderState = currentRemoteHeaderState
        }
        .task(id: RefreshKey(active: applicationIsActive, scope: git.currentScope)) {
            if applicationIsActive { await git.runRemoteRefreshLoop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            applicationIsActive = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            applicationIsActive = false
        }
        .environment(\.panelFontScale, panelFontScale)
        .environment(\.font, .system(size: CGFloat(settings.panelFontSize)))
    }

    private struct RefreshKey: Hashable {
        let active: Bool
        let scope: String
    }
}

/// The same captured project and connection govern pointer and keyboard actions.
struct ProjectFilesTarget {
    let manager: WorkspaceWindowModel
    let project: Project
    let git: GitStatusModel
    let context: PanelContext

    init(manager: WorkspaceWindowModel, project: Project, git: GitStatusModel) {
        self.manager = manager
        self.project = project
        self.git = git
        context = project.panelContext
    }

    var isPresented: Bool {
        guard !manager.isClosed, project.filesRootExpanded == true,
              manager.displayedProjects.contains(where: { $0 === project }),
              let dock = manager.selectedProject?.dock,
              let group = dock.group(containing: .files) else { return false }
        return group.selected == .files && !dock.hiddenGroupIDs.contains(group.id)
    }

    var isAvailable: Bool {
        isPresented && project.fileTree.syncedTarget(for: project.panelContext) == context.identity
            && project.panelContext.connectionRevision == context.connectionRevision
    }

    var isCurrent: Bool { manager.selectedProject === project && isAvailable }

    func activate() -> Bool {
        guard isAvailable else { return false }
        if manager.selectedProject !== project {
            manager.selectProject(id: project.id)
            manager.showPanel(.files)
        }
        return isCurrent
    }

    func openFile(_ path: String, intent: DocumentOpenIntent) {
        guard isCurrent else { return }
        switch intent {
        case .browse: project.browseFile(path)
        case .keep: project.openFile(path)
        }
    }

    func command(_ command: FileTreeCommand) {
        guard isCurrent else { return }
        manager.performFileTreeCommand(command, in: project, target: context.identity, onChange: { git.refresh() })
    }

    func canPasteFiles() -> Bool {
        isCurrent && manager.canPasteFileTree(in: project, target: context.identity)
    }

    var keyboardActions: FileTreeKeyboardActions {
        FileTreeKeyboardActions(model: project.fileTree, sshHost: project.sshHost,
            isAvailable: { isAvailable }, isCurrent: { isCurrent },
            activateTarget: activate, openFile: openFile,
            canPasteFiles: canPasteFiles, onCommand: command)
    }
}

/// Each expanded root owns its original tree and refresh lifecycle.
struct ProjectFilesRows: View {
    let manager: WorkspaceWindowModel
    let project: Project
    let git: GitStatusModel
    let viewport: FileTreeViewportContext
    let keyboardFocus: FileTreeKeyboardFocus

    @State private var applicationIsActive = NSApp.isActive
    @State private var syncQueue = PanelSyncQueue()
    @State private var watcherID = UUID()
    private var target: ProjectFilesTarget { .init(manager: manager, project: project, git: git) }
    private var isPresented: Bool { target.isPresented }
    private var openFilePath: String? {
        guard target.isAvailable, case .file(let file)? = project.selectedTab?.content,
              file.workspaceIdentity == target.context.identity.workspace else { return nil }
        return file.path
    }

    var body: some View {
        let target = target
        FileTreePanel(
            model: project.fileTree,
            git: manager.selectedProject === project && git.matchesPanelTarget(project.panelContext.identity) ? git : nil,
            sshHost: project.sshHost,
            currentFilePath: openFilePath,
            openFile: target.openFile,
            isActive: manager.selectedProject === project && project.dock.activeGroup?.selected == .files,
            canFocusKeyboard: {
                guard manager.selectedProject === project, !manager.isCommandPaletteVisible,
                      let files = project.dock.group(containing: .files) else { return false }
                return project.dock.activeGroupID == files.id && files.selected == .files
            },
            renameFile: { item, newName in
                guard target.isCurrent else { return nil }
                return await manager.renameFile(item, to: newName, in: project, target: target.context.identity)
            },
            onCommand: target.command,
            refreshGitStatus: { git.refresh() },
            isCurrentTarget: { target.isCurrent },
            canPasteFiles: target.canPasteFiles,
            canImportFromFinder: !target.context.isRemote && project.workspaceBackend is LocalWorkspaceBackend,
            importFromFinder: { providers, directory in
                Self.importFinder(providers, directory: directory,
                    manager: manager, project: project, context: target.context, git: git)
            },
            beginDrag: { item in
                guard target.isCurrent else { return nil }
                return manager.beginFileTreeDrag(for: item, in: project, target: target.context.identity)
            },
            endDrag: { project.fileTree.cancelDrag(nonce: $0) },
            receiveInternalDrop: { record, directory, copy in
                guard target.isCurrent else { return false }
                return manager.receiveFileTreeDrop(record, into: directory, copy: copy,
                    in: project, target: target.context.identity, onChange: { git.refresh() })
            },
            viewport: viewport, rootDepth: 1,
            activateTarget: target.activate,
            isAvailableTarget: { target.isAvailable },
            keyboardFocus: keyboardFocus
        )
        .onChange(of: isPresented, initial: true) { _, visible in
            if visible { updateWatchers(); sync() }
            else { syncQueue.cancel(); stopWatchers() }
        }
        .onDisappear { syncQueue.cancel(); stopWatchers() }
        .onChange(of: project.panelRefreshKey(includingCommands: true)) { _, _ in
            updateWatchers()
            sync()
        }
        .onChange(of: project.fileTree.rootPath) { _, _ in updateWatchers() }
        .onChange(of: project.displayedFilePaths) { _, displayed in
            let context = project.panelContext
            Task {
                guard isPresented, project.displayedFilePaths == displayed else { return }
                await project.fileTree.updateDisplayedFiles(displayed, in: context)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            applicationIsActive = true
            updateWatchers()
            sync()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            applicationIsActive = false
            stopWatchers()
        }
        .onReceive(NotificationCenter.default.publisher(for: SSHHostWorkspaces.connectionChanged)) { notification in
            guard let host = notification.object as? String,
                  project.panelContext.identity.workspace == "ssh:" + host else { return }
            updateWatchers()
            sync()
        }
        .task(id: applicationIsActive) {
            guard applicationIsActive, project.panelContext.isRemote else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard applicationIsActive, isPresented, !Task.isCancelled else { return }
                if !project.remoteFileEvents.healthy || project.fileTree.hasVisibleDirectorySymlinks {
                    sync()
                }
            }
        }
    }

    /// Finder providers may finish after another project becomes active.
    static func importFinder(_ providers: [NSItemProvider], directory: String,
                             manager: WorkspaceWindowModel, project: Project,
                             context: PanelContext, git: GitStatusModel) -> Bool {
        func isCurrent(_ owner: WorkspaceWindowModel) -> Bool {
            !owner.isClosed && owner.selectedProject === project && !context.isRemote
                && project.fileTree.syncedTarget(for: project.panelContext) == context.identity
                && project.panelContext.connectionRevision == context.connectionRevision
        }
        guard isCurrent(manager) else { return false }
        return FinderWindowDrop.receive(providers, preferred: manager) { urls, owner in
            guard isCurrent(owner) else { return }
            Task { @MainActor in
                let result = await project.fileTree.importFromFinder(urls, into: directory,
                    isCurrentTarget: { owner.attachedWindow != nil && isCurrent(owner) })
                if result?.copied.isEmpty == false { git.refresh() }
            }
        }
    }

    private func stopWatchers() {
        project.fileTree.setLocalFileEventsEnabled(false, member: watcherID)
        project.remoteFileEvents.unsubscribe(id: watcherID)
    }

    private func updateWatchers() {
        guard applicationIsActive, isPresented else { stopWatchers(); return }
        let context = project.panelContext
        project.fileTree.setLocalFileEventsEnabled(!context.isRemote, member: watcherID)
        if let host = project.sshHost, !project.fileTree.rootPath.isEmpty {
            project.remoteFileEvents.subscribe(id: watcherID, project: project, host: host,
                                               root: project.fileTree.rootPath, context: context)
        } else {
            project.remoteFileEvents.unsubscribe(id: watcherID)
        }
    }

    private func sync() {
        guard isPresented else { return }
        let context = project.panelContext
        syncQueue.run(for: context.identity, connectionRevision: context.connectionRevision) {
            let wasSynced = project.fileTree.syncedTarget(for: context) != nil
            let synced = await project.syncFiles(isCurrent: {
                isPresented && project.matchesPanelTarget(context.identity)
                    && project.panelContext.connectionRevision == context.connectionRevision
            })
            if !wasSynced, synced != nil, manager.selectedProject === project {
                manager.autoRevealActiveFile(in: project)
            }
        }
    }
}

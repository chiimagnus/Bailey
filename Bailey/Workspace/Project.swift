import AppKit
import Combine
import Foundation
import Observation

/// A project groups tabs and appears as one row in the left sidebar. Each tab
/// holds one terminal, file, browser, or diff; see
/// `PaneTab`. A project can have zero terminal sessions or tabs; closing the last
/// tab leaves the project open — only the explicit "Close Project" action (see
/// `WorkspaceWindowModel.close(_:)`) removes it from the manager.
@MainActor
@Observable
final class Project: nonisolated Identifiable {
    nonisolated let id = UUID()

    struct ClosedTab {
        let projectID: UUID
        let snapshot: SessionSnapshot.ProjectSnapshot.TabSnapshot
        let groupID: UUID?
        let indexInGroup: Int?
    }

    /// The directory selected when adding a project. Never follows a terminal.
    var customDirectory: String {
        didSet { if customDirectory != oldValue { onSnapshotChange?() } }
    }
    private var storedCustomName: String?
    var customName: String? {
        get { storedCustomName }
        set {
            let name = Self.normalizedName(newValue)
            guard name != storedCustomName else { return }
            storedCustomName = name
            onSnapshotChange?()
        }
    }

    /// Selected SSH host, if this sidebar root is remote.
    let sshHost: String?
    /// An explicitly added SSH file is anchored to its parent directory.
    var pinnedFile: String? {
        didSet { if pinnedFile != oldValue { onSnapshotChange?() } }
    }
    /// File browser state belongs to the project, not a transient tool tab.
    let fileTree = FileTreeModel()
    /// nil until the project is first selected or its root is explicitly opened.
    var filesRootExpanded: Bool?
    /// Manual Git section disclosure survives panel remounts while this project is open.
    var gitCollapsedSections: Set<GitStatusModel.ChangeSection> = []
    var gitChangesCollapsed = false
    var gitGraphCollapsed = false
    @ObservationIgnored let remoteFileEvents = SSHWorkspaceFileEvents()
    let dock: DockWorkspaceModel
    private var storedTabs: [PaneTab] = []
    var tabs: [PaneTab] {
        get { storedTabs }
        set { setTabs(newValue) }
    }

    private func setTabs(_ updated: [PaneTab], browsing: DockWorkspaceModel.BrowsingPlacement? = nil,
                         makeBlank: DockWorkspaceModel.BlankTabFactory? = nil) {
        storedTabs = updated
        dock.syncTabs(updated.map(\.id), near: selectedTabID, browsing: browsing, makeBlank: makeBlank)
        onSnapshotChange?()
    }
    private(set) var selectedTabID: UUID? {
        didSet {
            guard selectedTabID != oldValue else { return }
            if let selectedTabID {
                recentTabIDs.removeAll { $0 == selectedTabID }
                recentTabIDs.insert(selectedTabID, at: 0)
            }
        }
    }

    /// Tab IDs newest-used first. Kept here rather than in the switcher
    /// because every way of reaching a tab — strip click, menu selection,
    /// opening a file — counts as a use.
    @ObservationIgnored private var recentTabIDs: [UUID] = []
    @ObservationIgnored private var hostConnectionObservation: AnyCancellable?

    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    @ObservationIgnored var onPresentationWindow: (() -> NSWindow?)?
    @ObservationIgnored var onClosedTab: ((ClosedTab) -> Void)?
    private(set) var isClosingPanels = false
    @ObservationIgnored private var pendingExitedSessions: Set<UUID> = []
    init(customDirectory: String, sshHost: String? = nil, pinnedFile: String? = nil,
         customName: String? = nil, layout: DockWindowLayout) {
        self.customDirectory = customDirectory
        storedCustomName = Self.normalizedName(customName)
        self.sshHost = sshHost
        self.pinnedFile = pinnedFile
        dock = DockWorkspaceModel(layout: layout)
        dock.onSnapshotChange = { [weak self] in self?.onSnapshotChange?() }
        dock.projectBlankIDs = { [weak self] in
            guard let self else { return [] }
            return Set(storedTabs.lazy.filter { $0.content.isBlank }.map(\.id))
        }
        dock.onSupersededProjectBlanks = { [weak self] ids in self?.discardBlankTabs(ids) }
        dock.onDeactivate = { [weak self] item in
            guard let id = item.contentTabID else { return }
            self?.tabs.first { $0.id == id }?.content.deactivate()
        }
        hostConnectionObservation = NotificationCenter.default
            .publisher(for: SSHHostWorkspaces.connectionChanged)
            .sink { [weak self] notification in
                guard let self, let host = notification.object as? String, self.sshHost == host else { return }
                self.rebindRemoteTabs()
            }
    }

    var name: String { customName ?? defaultName }

    var defaultName: String {
        let path = pinnedFile ?? customDirectory
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private static func normalizedName(_ name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    /// Every terminal session across the project's independent tabs.
    var sessions: [TerminalSession] {
        tabs.compactMap { if case .session(let session) = $0.content { return session }; return nil }
    }

    private(set) var commandCompletionSequence: UInt64 = 0

    struct PanelRefreshKey: Equatable {
        let identity: PanelContext.Identity
        let commands: UInt64
    }

    var panelRefreshKey: PanelRefreshKey {
        PanelRefreshKey(identity: panelContext.identity, commands: commandCompletionSequence)
    }

    var selectedTab: PaneTab? {
        tabs.first { $0.id == selectedTabID }
    }

    func selectTab(_ id: UUID, activating: Bool = true,
                   extending change: DockWorkspaceModel.SelectionChange = .replace) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        dock.select(.tab(id), activating: activating, extending: change,
                    preferred: tabsByRecency.map { .tab($0.id) })
        if case .tab(let displayed)? = dock.group(containing: .tab(id))?.selected {
            selectedTabID = displayed
        } else if activating, dock.activeMember == .tab(id) {
            selectedTabID = id
        }
    }

    @discardableResult
    func movePanels(_ item: DockItem, into destinationID: UUID, edge: DockEdge? = nil,
                    index: Int? = nil, items: [DockItem]? = nil, sourceGroupID: UUID? = nil) -> Bool {
        guard dock.move(item, into: destinationID, edge: edge, index: index,
                        items: items, sourceGroupID: sourceGroupID) else { return false }
        if item.tabID != nil, let displayed = dock.activeGroup?.selected?.tabID { selectedTabID = displayed }
        return true
    }

    /// Tabs by recency of use, selected first. Tabs not yet selected this
    /// session trail in strip order, so the sequence covers every tab even
    /// before any switching has happened.
    var tabsByRecency: [PaneTab] {
        let tabsByID = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var ordered: [PaneTab] = []
        ordered.reserveCapacity(tabs.count)
        func add(_ tab: PaneTab) {
            guard seen.insert(tab.id).inserted else { return }
            ordered.append(tab)
        }
        if let selectedTab { add(selectedTab) }
        for id in recentTabIDs {
            guard let tab = tabsByID[id] else { continue }
            add(tab)
        }
        tabs.forEach(add)
        return ordered
    }

    /// Commands may prefer the displayed tab, then use this project's existing recency.
    func recentTabTarget<T>(preferring preferred: PaneTab? = nil,
                            matching match: (PaneTab) -> T?) -> T? {
        if let preferred, let target = match(preferred) { return target }
        for tab in tabsByRecency where tab !== preferred {
            if let target = match(tab) { return target }
        }
        return nil
    }

    var focusedTab: PaneTab? {
        guard let id = dock.activeMember?.contentTabID else { return nil }
        return tabs.first { $0.id == id }
    }

    var focusedContent: PaneContent? { focusedTab?.content }

    func filePreviewMode(for tab: PaneTab) -> FilePreviewMode {
        if dock.group(containing: .filePreview(tab.id)) != nil { return .sideBySide }
        if case .file(let file) = tab.content, file.showsFilePreview { return .preview }
        return .source
    }

    func filePreviewToggle(for tab: PaneTab) -> (
        mode: FilePreviewMode, title: String, canToggle: Bool, canShowSideBySide: Bool
    )? {
        if case .diff(let diff) = tab.content {
            guard !diff.isRetired, diff.workspaceIdentity == workspaceIdentity,
                  diff.supportsVersionPreview else { return nil }
            let mode: FilePreviewMode = diff.showsVersionPreview ? .source : .preview
            return (mode, mode.title, true, false)
        }
        guard case .file(let file) = tab.content, let kind = file.previewKind else { return nil }
        let current = filePreviewMode(for: tab)
        let mode: FilePreviewMode = current == .source ? .preview : .source
        let available = file.canChangePreviewFromMenu
        return (mode, mode.title(for: kind), available, available && current != .sideBySide)
    }

    func toggleFilePreview(for tab: PaneTab) {
        guard let toggle = filePreviewToggle(for: tab), toggle.canToggle else { return }
        setFilePreviewMode(toggle.mode, for: tab)
    }

    func showFilePreviewSideBySide(for tab: PaneTab) {
        guard filePreviewToggle(for: tab)?.canShowSideBySide == true else { return }
        setFilePreviewMode(.sideBySide, for: tab)
    }

    func setFilePreviewMode(_ mode: FilePreviewMode, for tab: PaneTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        if case .diff(let diff) = tab.content {
            guard mode != .sideBySide, diff.supportsVersionPreview else { return }
            if mode == .preview, !diff.showsVersionPreview {
                guard !tab.content.hasUncommittedInput else { return }
                diff.autoSaveOnFocusLoss()
            }
            diff.showsVersionPreview = mode == .preview
            return
        }
        guard case .file(let file) = tab.content, file.setFilePreview(mode == .preview) else { return }
        if mode == .sideBySide { keepBrowsingTab(tab.id) }
        dock.setFilePreview(of: tab.id, visible: mode == .sideBySide)
    }

    // MARK: - Project directory

    var workspaceIdentity: String? { sshHost.map { "ssh:" + $0 } }

    var workspaceBackend: WorkspaceBackend {
        guard let sshHost else { return LocalWorkspaceBackend.shared }
        return SSHHostWorkspaces.backend(for: sshHost)
    }

    var panelContext: PanelContext {
        PanelContext(
            identity: .init(project: id, workspace: workspaceIdentity, directory: customDirectory),
            backend: workspaceBackend
        )
    }

    func matchesPanelTarget(_ identity: PanelContext.Identity) -> Bool {
        panelContext.identity == identity
    }

    /// Displayed worktree files, independent of the active group's keyboard focus.
    var displayedFilePaths: Set<String> {
        let displayedIDs = dock.displayedContentTabIDs
        return Set(tabs.compactMap { tab in
            guard displayedIDs.contains(tab.id), case .file(let file) = tab.content,
                  file.workspaceIdentity == workspaceIdentity else { return nil }
            return file.path
        })
    }

    /// Synchronize this project's fixed Files root under the caller's presentation lease.
    func syncFiles(isCurrent: () -> Bool) async -> PanelContext.Identity? {
        guard isCurrent() else { return nil }
        let context = panelContext
        let revision = context.connectionRevision
        guard await fileTree.sync(
            root: context.cwd, backend: context.backend, scope: context.scope,
            panelIdentity: context.identity, connectionRevision: revision, displayedFiles: displayedFilePaths
        ) else { return nil }
        guard isCurrent(), matchesPanelTarget(context.identity),
              context.connectionRevision == revision else { return nil }
        return context.identity
    }


    // MARK: - Sessions

    /// New sessions start at the fixed project directory unless an explicit
    /// directory is supplied for this session.
    @discardableResult
    func newSession(
        directory: String? = nil,
        launchCommand: String? = nil,
        initialInput: String? = nil,
        inGroup groupID: UUID? = nil
    ) -> TerminalSession {
        let session = makeSession(directory: directory, launchCommand: launchCommand, initialInput: initialInput)
        let tab = makeTab(content: .session(session))
        insertNextToSelected(tab, inGroup: groupID)
        selectTab(tab.id)
        return session
    }

    /// Builds a session wired for exit + change observation, without placing
    /// it in a tab. `restoredHistory` seeds the
    /// scrollback when reopening a saved session.
    private func makeSession(
        directory: String? = nil,
        restoredHistory: (key: String, content: String)? = nil,
        launchCommand: String? = nil,
        initialInput: String? = nil
    ) -> TerminalSession {
        let launchDirectory = directory ?? customDirectory
        let remoteDirectory = sshHost == nil ? nil : launchDirectory
        let remoteCommand: String? = if let sshHost, let remoteDirectory {
            Self.remoteTerminalCommand(host: sshHost, directory: remoteDirectory)
        } else { nil }
        let session = TerminalSession(
            initialDirectory: sshHost == nil ? launchDirectory : nil,
            restoredHistory: restoredHistory,
            launchCommand: launchCommand ?? remoteCommand,
            initialInput: initialInput,
            remoteLaunchDirectory: remoteDirectory
        )
        session.onExited = { [weak self] session in
            // Already dead — just drop its pane, no second terminate.
            self?.closeContent(.session(session), terminate: false)
        }
        return session
    }

    @discardableResult
    func newInteractiveGitSession(
        repository: String, arguments: [String], context: PanelContext
    ) throws -> TerminalSession {
        let command = "cd " + Self.shellQuoted(repository) + " && git "
            + arguments.map(Self.shellQuoted).joined(separator: " ")
        if context.isRemote {
            guard let host = sshHost, context.scope == "ssh:" + host,
                  let executable = Bundle.main.executableURL
            else { throw RemoteConnectionError.notConnected }
            let helper = executable.deletingLastPathComponent().appendingPathComponent("ssh").path
            let launch = Self.shellQuoted(helper)
                + " -tt -o BatchMode=yes -o StrictHostKeyChecking=yes -o ControlMaster=no -o ControlPath=none"
                + " -- " + Self.shellQuoted(host)
                + "; exitStatus=$?; printf '\\nSSH session ended (status %s). Press Enter to close this terminal.\\n' \"$exitStatus\"; read -r answer; exit \"$exitStatus\""
            let pathBytes = (repository + "/.").utf8.map {
                "\\0" + String(repeating: "0", count: 3 - String($0, radix: 8).count) + String($0, radix: 8)
            }.joined()
            let input = "cd \"$(printf '%b' " + Self.shellQuoted(pathBytes) + ")\" && git "
                + arguments.map(Self.shellQuoted).joined(separator: " ") + "\r"
            return newSession(directory: repository, launchCommand: launch, initialInput: input)
        }
        let shell = LocalWorkspaceBackend.loginShell
        let script = command + "; exec " + Self.shellQuoted(shell) + " -il"
        let launch = "exec " + Self.shellQuoted(shell) + " -ilc " + Self.shellQuoted(script)
        return newSession(directory: repository, launchCommand: launch)
    }

    static func remoteTerminalCommand(host: String, directory: String) -> String {
        // Windows OpenSSH's MSYS2 zsh wrapper forwards single quotes literally;
        // its .exe login shell resets cwd to HOME.
        let remote = "cd " + RemoteCommands.doubleQuote(directory)
            + " && case \"$SHELL\" in *.exe) exec zsh -i ;; "
            + "*) exec \"${SHELL:-/bin/sh}\" -i ;; esac"
        let options = SSHMultiplexing.options.map(Self.shellQuoted).joined(separator: " ")
        return "exec /usr/bin/ssh -tt -o BatchMode=yes "
            + "-o StrictHostKeyChecking=yes " + options + " -- "
            + Self.shellQuoted(host) + " " + Self.shellQuoted(remote)
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Remote tabs

    /// Only an explicitly added SSH project's host can rebind its files.
    func connectedWorkspace(for identity: String) -> WorkspaceBackend? {
        guard let sshHost, identity == "ssh:" + sshHost,
              SSHHostWorkspaces.connectionState(for: sshHost) != false else { return nil }
        return SSHHostWorkspaces.backend(for: sshHost)
    }

    func rebindRemoteTabs() {
        for content in tabs.map(\.content) {
            switch content {
            case .file(let file): file.reevaluateWorkspace(in: self)
            case .diff(let diff): diff.reevaluateWorkspace(in: self)
            case .blank, .session, .browser: break
            }
        }
    }

    func terminateAll() {
        for tab in tabs { retire(tab) }
        for session in sessions { session.terminate() }
        tabs.removeAll()
        selectedTabID = nil
        recentTabIDs.removeAll()
    }

    // MARK: - Files

    /// Opens `path` as a new file tab, reusing an existing tab for the
    /// same path. `editorState` seeds scroll/cursor state when restoring.
    func openFile(_ path: String, editorState: EditorState? = nil,
                  inGroup groupID: UUID? = nil, activating: Bool = true) {
        openFile(path, backend: workspaceBackend, workspace: workspaceIdentity,
                 editorState: editorState, inGroup: groupID, activating: activating, directSourceOpen: true)
    }

    /// A Files browsing action changes the displayed document without moving
    /// the keyboard away from the tree when both panes remain visible.
    func browseFile(_ path: String) {
        openFile(path, backend: workspaceBackend, workspace: workspaceIdentity,
                 activating: false, directSourceOpen: true, intent: .browse)
    }

    /// Finder opens a Mac document regardless of the project's terminal machine.
    func openLocalFile(_ path: String, inGroup groupID: UUID? = nil) {
        openFile(path, backend: LocalWorkspaceBackend.shared, workspace: nil, inGroup: groupID,
                 directSourceOpen: true)
    }

    @discardableResult
    func openWebLink(_ url: URL, settings: AppSettings = .shared,
                     openInSystemBrowser: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return false }
        if settings.openWebLinksInDefaultBrowser { return openInSystemBrowser(url) }
        newBrowserTab(initialURL: url.absoluteString, initialFocus: .webContent)
        return true
    }

    func openMarkdownLink(_ action: MarkdownNavigation, from file: FileTab, origin: DockItem, in sourceGroup: UUID,
                          isCurrent: @escaping () -> Bool, settings: AppSettings = .shared,
                          openInSystemBrowser: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async -> Bool {
        guard let tabID = origin.contentTabID,
              let sourceTab = tabs.first(where: { $0.id == tabID }) else { return false }
        let validPresentation: () -> Bool
        switch sourceTab.content {
        case .file(let ownedFile):
            guard ownedFile === file, file.canPreviewFile,
                  file.previewKind == .markdown || file.previewKind == .html else { return false }
            let mode = filePreviewMode(for: sourceTab)
            if file.previewKind == .html, mode == .source { return false }
            validPresentation = { [weak self] in self?.filePreviewMode(for: sourceTab) == mode }
        case .diff(let diff):
            guard diff.ownsVersionFile(file), diff.showsVersionPreview || action.fromSource else { return false }
            let preview = diff.showsVersionPreview
            let generation = diff.versionPreviewRevision
            validPresentation = { [weak diff, weak file] in
                guard let diff, let file else { return false }
                return diff.versionPreviewRevision == generation && diff.showsVersionPreview == preview && diff.ownsVersionFile(file)
            }
        default: return false
        }
        let directory = customDirectory
        let sourceWorkspace = file.workspaceIdentity
        let request = file.textPreviewRequestID
        let connection = sourceWorkspace == nil ? 0 : panelContext.connectionRevision

        let sourceIsCurrent = { [weak self, weak file] in
            guard let self, let file else { return false }
            return isCurrent() && file.textPreviewRequestID == request && self.customDirectory == directory
                && (sourceWorkspace == nil || (sourceWorkspace == self.workspaceIdentity
                    && self.panelContext.connectionRevision == connection))
                && self.tabs.contains(where: { $0.id == tabID })
        }
        func originIsCurrent() -> Bool {
            !Task.isCancelled && sourceIsCurrent()
                && dock.activeGroupID == sourceGroup && dock.isMemberActive(origin) && dock.isMemberVisible(origin)
                && validPresentation()
        }
        // A Finder file in an SSH project stays on the Mac, even for paths
        // spelled identically on both machines.
        let resource = file.previewResource(in: sourceWorkspace == workspaceIdentity ? directory : nil)
        return await navigateMarkdown(action, resource: resource, workspace: sourceWorkspace,
                                      in: sourceGroup, sourceIsCurrent: sourceIsCurrent,
                                      originIsCurrent: originIsCurrent,
                                      locateInSource: { offset in file.locateMarkdownSource(offset) },
                                      sourceNavigation: { await file.sourceNavigation() },
                                      settings: settings, openInSystemBrowser: openInSystemBrowser)
    }

    private func navigateMarkdown(
        _ action: MarkdownNavigation, resource: PreviewResource, workspace sourceWorkspace: String?,
        in sourceGroup: UUID, sourceIsCurrent: @escaping () -> Bool, originIsCurrent: () -> Bool,
        locateInSource: (Int) -> Bool, sourceNavigation: () async -> MarkdownNavigationIndex?,
        settings: AppSettings, openInSystemBrowser: (URL) -> Bool
    ) async -> Bool {
        guard originIsCurrent() else { return false }
        let url = action.url
        if let url, let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "http", "https":
                return openWebLink(url, settings: settings, openInSystemBrowser: openInSystemBrowser)
            case "mailto": return NSWorkspace.shared.open(url)
            case "file" where action.fromSource: break
            default: return false
            }
        }
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let fragment = components?.fragment.flatMap { $0.isEmpty ? nil : $0 }
        // A same-document source fragment has no filesystem dependency.
        if action.fromSource, url?.scheme == nil, components?.path.isEmpty == true,
           let fragment {
            let index = await sourceNavigation()
            guard originIsCurrent(), let offset = index?.anchorTarget(fragment)?.sourceOffset else { return false }
            return locateInSource(offset)
        }
        if resource.isPinnedVersion {
            return await openLinkedGitVersion(action, resource: resource, workspace: sourceWorkspace,
                                              fragment: fragment, in: sourceGroup, isCurrent: originIsCurrent)
        }
        do {
            let resolved = try await resource.resolvedNavigation(action)
            guard originIsCurrent() else { return false }
            let surface = linkSurface(action, path: resolved.path, location: resolved.location, fragment: fragment)
            let tab = openFile(resolved.path, backend: resource.backend, workspace: sourceWorkspace,
                               inGroup: sourceGroup, openingReadDirectory: resource.directory, surface: surface)
            guard case .file(let destination) = tab.content else { return false }
            guard case .source = surface else { return true }
            // The intended new target may live in another existing group.
            // Verify the new actual selected surface, not the old active group.
            let destinationGroup = dock.activeGroupID
            let destinationID = tab.id
            return await destination.resolveMarkdownLocation(resolved.location, fragment: fragment) { [weak self, weak destination] in
                guard let self, let destination else { return false }
                return sourceIsCurrent()
                    && self.tabs.contains(where: { $0.id == destinationID }) && destination.path == resolved.path
                    && self.dock.activeGroupID == destinationGroup
                    && self.dock.isMemberActive(.tab(destinationID))
                    && self.dock.isMemberVisible(.tab(destinationID))
                    && !destination.showsFilePreview
            }
        } catch {
            return false
        }
    }

    private func linkSurface(_ action: MarkdownNavigation, path: String, location: MarkdownFileLocation?,
                             fragment: String?) -> FileOpenSurface {
        if location != nil { return .source }
        if case .htmlPath(_, let fragment) = action, FilePreviewKind(path: path) == .html {
            return .htmlPreview(fragment: fragment)
        }
        if MarkdownDocument.supports(path) {
            if !action.fromSource { return .markdownPreview(fragment: fragment) }
            if fragment != nil { return .source }
        }
        return .current
    }

    private func openLinkedGitVersion(
        _ action: MarkdownNavigation, resource: PreviewResource, workspace: String?, fragment: String?,
        in group: UUID, isCurrent: () -> Bool
    ) async -> Bool {
        do {
            let target = try await resource.linkedVersion(action, limit: FileTab.versionPreviewLimit(for:))
            guard isCurrent(), let root = target.resource.directory, let versionID = target.resource.versionID,
                  let label = target.resource.versionLabel else { return false }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            let path = String(target.resource.path.dropFirst(prefix.count))
            let source = DiffTab.Source.snapshot(id: versionID, label: label)
            let existing = findDiffTab(repoRoot: root, path: path, source: source, workspace: workspace)
            let file: FileTab
            if let existing, case .diff(let diff) = existing.content,
               case .file(let accepted)? = diff.presentedVersionPreview(before: false) {
                file = accepted
            } else {
                let resource = target.resource
                file = try await FileTab.versionPreview(resource: resource, workspaceIdentity: workspace,
                    encoding: nil, data: target.data, version: target.version,
                    read: { limit in try await resource.read(path: resource.path, maxBytes: limit) })
            }
            guard isCurrent() else {
                if existing == nil { file.retireContent() }
                return false
            }
            let surface = linkSurface(action, path: path, location: target.location, fragment: fragment)
            var sourceOffset: Int?
            if case .source = surface {
                if let location = target.location {
                    sourceOffset = await location.offset(in: file.text)
                } else if let fragment {
                    sourceOffset = await file.sourceNavigation()?.anchorTarget(fragment)?.sourceOffset
                }
                guard sourceOffset != nil, isCurrent() else {
                    if existing == nil { file.retireContent() }
                    return false
                }
            }
            let tab: PaneTab
            let diff: DiffTab
            if let existing, case .diff(let accepted) = existing.content {
                tab = existing
                diff = accepted
            } else {
                diff = DiffTab(repoRoot: root, path: path, source: source, untracked: false, origPath: nil,
                               backend: resource.backend, workspaceIdentity: workspace, linkedVersion: file)
                tab = makeTab(content: .diff(diff))
                // Normal HTML/source links keep the ordinary default for text.
                if file.canPreviewFile, file.previewKind == .html || file.previewKind == .markdown {
                    diff.showsVersionPreview = false
                }
            }
            switch surface {
            case .current: break
            case .source:
                diff.showsVersionPreview = false
                diff.pendingLinkedSourceOffset = sourceOffset
            case .markdownPreview(let fragment):
                diff.showsVersionPreview = true
                file.pendingMarkdownFragment = fragment.map(FileTab.MarkdownFragment.link)
            case .htmlPreview(let fragment):
                diff.showsVersionPreview = true
                if let fragment { file.revealHTMLFragment(fragment) }
            }
            presentDocument(tab, existing: existing != nil, inGroup: group, intent: .keep, activating: true)
            diff.nativeSurface?.needsLayout = true
            return true
        } catch { return false }
    }

    private enum FileOpenSurface {
        case current
        case source
        case markdownPreview(fragment: String?)
        case htmlPreview(fragment: String?)
    }

    @discardableResult
    private func openFile(
        _ path: String, backend: WorkspaceBackend, workspace: String?,
        editorState: EditorState? = nil, inGroup groupID: UUID? = nil,
        activating: Bool = true, openingReadDirectory: String? = nil, directSourceOpen: Bool = false,
        intent: DocumentOpenIntent = .keep, surface: FileOpenSurface = .current
    ) -> PaneTab {
        let existing = findFileTab(path: path, workspace: workspace)
        let tab: PaneTab
        if let existing {
            tab = existing
            if activating, selectedTabID == tab.id, let workspace {
                SSHHostWorkspaces.retryConnection(for: workspace, path: path)
            }
        } else {
            let file = FileTab(
                path: path, backend: backend, workspaceIdentity: workspace, openingReadDirectory: openingReadDirectory
            )
            // A new Markdown file inherits the most recently used ordinary
            // Markdown surface in this project. Never change an existing tab
            // or copy a split, and keep explicit link/source requests stronger.
            if file.previewKind == .markdown, case .current = surface {
                let target = groupID.flatMap { dock.root.group(id: $0)?.selected } ?? dock.activeGroup?.selected
                let preferred = target?.contentTabID.flatMap { id in tabs.first { $0.id == id } }
                let preview = recentTabTarget(preferring: preferred) { previous -> Bool? in
                    guard case .file(let document) = previous.content,
                          document.previewKind == .markdown else { return nil }
                    if target == .filePreview(previous.id) { return true }
                    if target == .tab(previous.id) { return document.showsFilePreview }
                    return document.showsFilePreview || dock.isMemberVisible(.filePreview(previous.id))
                } ?? false
                file.setFilePreview(preview)
            }
            // Direct Files/Finder opens can prepare their editor before mount.
            if directSourceOpen, let language = file.sourceLanguageForPresentation(previewOnly: false) {
                HighlightQueryCache.shared.prepare(language)
            }
            if let editorState { file.editorState = editorState }
            tab = makeTab(content: .file(file))
        }

        let companion = DockItem.filePreview(tab.id)
        var selectedCompanion: DockItem?
        if case .file(let file) = tab.content {
            switch surface {
            case .current: break
            case .source:
                if file.showsFilePreview { file.setFilePreview(false) }
            case .htmlPreview(let fragment):
                if dock.group(containing: companion) != nil { selectedCompanion = companion }
                if selectedCompanion != nil || file.showsFilePreview || file.setFilePreview(true) {
                    if let fragment { file.revealHTMLFragment(fragment) }
                }
            case .markdownPreview(let fragment):
                // An existing split keeps both surfaces and its layout. A
                // fresh tab is configured before the Dock can present it.
                if dock.group(containing: companion) != nil { selectedCompanion = companion }
                if selectedCompanion != nil || file.showsFilePreview || file.setFilePreview(true) {
                    file.pendingMarkdownFragment = fragment.map(FileTab.MarkdownFragment.link)
                }
            }
        }
        presentDocument(tab, existing: existing != nil, inGroup: groupID, intent: intent, activating: activating,
                        selectingCompanion: selectedCompanion)
        return tab
    }

    private func presentDocument(
        _ tab: PaneTab, existing: Bool = false, inGroup groupID: UUID? = nil,
        intent: DocumentOpenIntent, activating: Bool, selectingCompanion: DockItem? = nil
    ) {
        let tool: DockItem = if case .diff = tab.content { .git } else { .files }
        if existing {
            if intent == .keep { keepBrowsingTab(tab.id) }
            else if !activating, let source = dock.group(containing: tool), let group = dock.group(containing: .tab(tab.id)),
                    source.id == group.id, source.composition(containing: tool) != nil,
                    dock.isMemberVisible(tool) {
                // Single-click browsing never hides the surface which initiated it.
                return
            }
        } else if intent == .browse,
                  let (destination, showsDocument) = dock.browsingDestination(near: selectedTabID, keeping: tool) {
            installBrowsingTab(tab, in: destination, showsDocument: showsDocument)
            if !showsDocument { return }
        } else {
            insertNextToSelected(tab, inGroup: groupID)
        }
        if let selectingCompanion {
            dock.select(selectingCompanion, activating: activating)
            if let group = dock.group(containing: selectingCompanion),
               dock.isMemberDisplayed(selectingCompanion, in: group) {
                selectedTabID = tab.id
            }
        } else {
            selectTab(tab.id, activating: activating)
        }
    }

    private func installBrowsingTab(_ tab: PaneTab, in group: DockGroup, showsDocument: Bool) {
        var updated = tabs
        let previous = group.browsingTabID.flatMap { id in updated.firstIndex { $0.id == id } }
        var replacing: UUID?
        if let previous {
            let old = updated[previous]
            // A pending save or native input keeps the old document instead
            // of retiring it through a browse action.
            if !isClosingPanels, old.content.canReplaceBrowsingTab {
                replacing = old.id
                retire(old)
                recentTabIDs.removeAll { $0 == old.id }
                updated[previous] = tab
            } else {
                old.content.setBrowsingEditHandler(nil)
            }
        }
        if replacing == nil {
            let index = selectedTabID.flatMap { id in updated.firstIndex { $0.id == id } }
            updated.insert(tab, at: index.map { $0 + 1 } ?? updated.endIndex)
        }
        trackBrowsingEdits(for: tab)
        setTabs(updated, browsing: .init(id: tab.id, groupID: group.id, replacing: replacing, showsDocument: showsDocument))
    }

    func keepBrowsingTab(_ id: UUID) {
        tabs.first { $0.id == id }?.content.setBrowsingEditHandler(nil)
        dock.keepBrowsingTab(id)
    }

    @discardableResult
    private func trackBrowsingEdits(for tab: PaneTab) -> Bool {
        let id = tab.id
        return tab.content.setBrowsingEditHandler { [weak self] in self?.keepBrowsingTab(id) }
    }

    func restoreDock(_ groups: [DockSavedGroup]) {
        let ids = tabs.map(\.id)
        dock.restore(groups, tabIDs: ids)
        if let id = selectedTabID, let group = dock.group(containing: .tab(id)),
           group.composition(containing: .tab(id))?.item == group.selected {
            dock.selectMember(.tab(id))
        }
        for group in dock.root.groups {
            guard let id = group.browsingTabID else { continue }
            if let tab = tabs.first(where: { $0.id == id }), trackBrowsingEdits(for: tab) { continue }
            dock.keepBrowsingTab(id)
        }
    }

    private func findFileTab(path: String, workspace: String?) -> PaneTab? {
        tabs.first {
            guard case .file(let file) = $0.content else { return false }
            return file.path == path && file.workspaceIdentity == workspace
        }
    }

    func ignoreGitPaths(
        _ paths: [String], isDirectory: Bool, repository: String,
        context: PanelContext, isCurrent: () -> Bool
    ) async throws {
        let patterns = try GitStatusModel.ignorePatterns(paths, isDirectory: isDirectory)
        let path = repository + "/.gitignore"
        guard isCurrent() else { throw CancellationError() }
        let existing = try await context.backend.stat(path: path)
        guard isCurrent() else { throw CancellationError() }
        if existing == nil {
            do {
                try await context.backend.createFile(path: path)
            } catch {
                guard try await context.backend.stat(path: path) != nil else { throw error }
            }
        }
        guard isCurrent() else { throw CancellationError() }
        openFile(path)
        guard let tab = findFileTab(path: path, workspace: workspaceIdentity),
              case .file(let file) = tab.content else { throw WorkspaceError.notFound }
        try await file.waitForTextBeforeAppending()
        guard isCurrent(), file.path == path, file.nativeDocument != nil else { throw CancellationError() }
        let (newline, separator) = file.lineEndingForAppend()
        file.appendText(separator + patterns.joined(separator: newline) + newline)
        await file.save()
        guard isCurrent() else { throw CancellationError() }
        guard !file.isDirty, file.saveError == nil else {
            throw NSError(domain: "Bailey.Editor", code: 2, userInfo: [NSLocalizedDescriptionKey:
                file.saveError ?? String(localized: "Edits could not be saved.", table: "Editor")])
        }
    }

    /// Called only by an explicit HTML file action in the owning window.
    @discardableResult
    func openHTMLInBrowser(_ file: FileTab, saveFirst: Bool, isCurrent: () -> Bool) async throws -> BrowserTab {
        guard isCurrent(), file.canRunLocalHTML,
              tabs.contains(where: { $0.content.id == file.id }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let request = file.textPreviewRequestID
        if saveFirst {
            await file.save()
            guard !file.isDirty, file.saveError == nil else {
                throw NSError(domain: "Bailey.Editor", code: 2, userInfo: [NSLocalizedDescriptionKey:
                    file.saveError ?? String(localized: "Edits could not be saved.", table: "Editor")])
            }
        }
        guard isCurrent(), request == file.textPreviewRequestID,
              tabs.contains(where: { $0.content.id == file.id }) else { throw CancellationError() }
        let url = try await file.savedHTMLForBrowser(request: request)
        guard !Task.isCancelled, isCurrent(), request == file.textPreviewRequestID,
              tabs.contains(where: { $0.content.id == file.id }) else { throw CancellationError() }
        return try file.openSavedHTMLWithoutAutoSave {
            newBrowserTab(initialURL: url.absoluteString, initialFocus: .webContent)
        }
    }

    // MARK: - Browser

    /// Opens a native browser as a new tab beside the current selection.
    @discardableResult
    func newBrowserTab(
        initialURL: String? = nil,
        initialFocus: BrowserTab.InitialFocus = .addressBar
    ) -> BrowserTab {
        let browser = BrowserTab(initialURL: initialURL, initialFocus: initialFocus)
        let tab = makeTab(content: .browser(browser))
        insertNextToSelected(tab)
        selectTab(tab.id)
        return browser
    }

    // MARK: - File paths

    /// Update only paths belonging to the affected machine. A second local
    /// window may have opened the same file through a different root symlink.
    func updateFilePaths(from oldPath: String, to newPath: String, workspace: String?) {
        let realOld = workspace == nil ? LocalPathScope.resolvedPath(oldPath) : nil
        let realNew = workspace == nil ? LocalPathScope.resolvedPath(newPath) : nil

        func moved(_ path: String) -> String? {
            if LocalPathScope.contains(path, in: oldPath) {
                return newPath + String(path.dropFirst(oldPath.count))
            }
            guard let realOld, let realNew else { return nil }
            let realPath = LocalPathScope.resolvedPath(path)
            guard LocalPathScope.contains(realPath, in: realOld) else { return nil }
            return realNew + String(realPath.dropFirst(realOld.count))
        }

        for tab in tabs {
            guard case .file(let file) = tab.content,
                  file.workspaceIdentity == workspace,
                  let destination = moved(file.path) else { continue }
            let previousKind = file.previewKind
            file.updatePath(destination)
            if file.previewKind != previousKind {
                dock.setFilePreview(of: tab.id, visible: false)
            }
        }
        guard workspaceIdentity == workspace else { return }
        if let pinnedFile, let updated = moved(pinnedFile) {
            self.pinnedFile = updated
        }
        if let updated = moved(customDirectory) {
            self.customDirectory = updated
        }
    }

    // MARK: - Diffs

    /// Opens a git diff as a new tab, reusing (and reloading) an existing tab
    /// for the same file and stage side.
    func openDiff(
        repoRoot: String, path: String, staged: Bool, untracked: Bool, origPath: String?,
        activating: Bool = true, intent: DocumentOpenIntent = .keep
    ) {
        if let tab = findDiffTab(
            repoRoot: repoRoot, path: path, source: staged ? .staged : .worktree,
            workspace: workspaceIdentity
        ),
           case .diff(let diff) = tab.content {
            let changed = diff.untracked != untracked || diff.origPath != origPath
            diff.untracked = untracked
            diff.origPath = origPath
            if changed {
                diff.reload()
            } else {
                diff.refreshWhenSelected(preservePendingDisplay: true)
            }
            presentDocument(tab, existing: true, intent: intent, activating: activating)
            return
        }
        let diff = DiffTab(
            repoRoot: repoRoot, path: path, source: staged ? .staged : .worktree,
            untracked: untracked, origPath: origPath,
            backend: workspaceBackend, workspaceIdentity: workspaceIdentity
        )
        presentDocument(makeTab(content: .diff(diff)), intent: intent, activating: activating)
    }

    /// Opens one file as it changed in a historical commit, comparing the
    /// commit's first parent with the selected commit.
    func openCommitDiff(
        repoRoot: String,
        path: String,
        commitHash: String,
        parentHash: String?,
        status: Character,
        origPath: String?,
        activating: Bool = true, intent: DocumentOpenIntent = .keep
    ) {
        openHistoricalDiff(repoRoot: repoRoot, path: path,
            source: .commit(hash: commitHash, parent: parentHash, status: String(status)),
            origPath: origPath, activating: activating, intent: intent)
    }

    func openHistoricalDiff(
        repoRoot: String, path: String, source: DiffTab.Source, origPath: String?,
        activating: Bool = true, intent: DocumentOpenIntent = .keep
    ) {
        if let tab = findDiffTab(repoRoot: repoRoot, path: path,
                                 source: source, workspace: workspaceIdentity),
           case .diff(let diff) = tab.content {
            let changed = diff.origPath != origPath
            diff.origPath = origPath
            if changed || (!diff.isLoading && (source.isLive || diff.error != nil || !diff.hasLoadedContent)) {
                diff.reload()
            }
            presentDocument(tab, existing: true, intent: intent, activating: activating)
            return
        }
        let diff = DiffTab(repoRoot: repoRoot, path: path, source: source,
                           untracked: false, origPath: origPath,
                           backend: workspaceBackend, workspaceIdentity: workspaceIdentity)
        presentDocument(makeTab(content: .diff(diff)), intent: intent, activating: activating)
    }

    private func findDiffTab(
        repoRoot: String, path: String, source: DiffTab.Source, workspace: String?
    ) -> PaneTab? {
        tabs.first {
            guard case .diff(let diff) = $0.content else { return false }
            return diff.repoRoot == repoRoot && diff.path == path
                && diff.source == source && diff.workspaceIdentity == workspace
        }
    }

    // MARK: - Closing

    private var closeSheetWindow: NSWindow? { onPresentationWindow?() }

    /// Closes one tab's content. Dirty edits require confirmation; an exited
    /// shell is removed without terminating it again.
    func closeContent(_ content: PaneContent, terminate: Bool = true) {
        closeContent(content, terminate: terminate, rememberingClose: false)
    }

    private func closeContent(_ content: PaneContent, terminate: Bool = true, rememberingClose: Bool) {
        if isClosingPanels {
            if !terminate, case .session = content { pendingExitedSessions.insert(content.id) }
            return
        }
        guard !content.isClosing else { return }
        switch content {
        case .session:
            removeTabWithContent(content.id, rememberingClose: rememberingClose, terminateSession: terminate)
        case .file, .diff:
            guard content.hasUnresolvedSave else {
                removeTabWithContent(content.id, rememberingClose: rememberingClose)
                return
            }
            // Closing is a focus transition, but it must not let a late
            // background save defeat an explicit Don't Save choice.
            let hadPendingSave = content.isSaving
            content.suspendAutoSaveForClose(true)
            let window = closeSheetWindow
            Task { @MainActor in
                _ = await saveBeforeClosing(content, in: window,
                                            hadPendingSave: hadPendingSave, rememberingClose: rememberingClose)
            }
        case .blank, .browser:
            removeTabWithContent(content.id, rememberingClose: rememberingClose)
        }
    }

    func close(_ tab: PaneTab) {
        closeContent(tab.content)
    }

    /// Keep the target selection and only close other work tabs in its group.
    func otherTabCloseTargets(keeping item: DockItem) -> [DockItem] {
        guard !isClosingPanels, dock.group(containing: item)?.isWorkItem(item) == true else { return [] }
        return dock.commandTargets(for: item, scope: .otherTabs)
    }

    private enum CloseConsent {
        case clean
        case discard(PaneContent.DraftRevision?)
        case cancelled

        func permits(_ content: PaneContent) -> Bool {
            guard !content.isSaving, !content.hasUncommittedInput else { return false }
            switch self {
            case .clean: return !content.hasUnresolvedSave
            case .discard(let edit):
                return edit != nil && content.draftRevision == edit
            case .cancelled: return false
            }
        }
    }

    /// Resolve a normal Save / Don't Save / Cancel sheet without closing anything.
    private func closeConsent(
        _ content: PaneContent, in window: NSWindow?, hadPendingSave: Bool = false,
        editRevision: () -> PaneContent.DraftRevision? = { nil }, isCurrent: @escaping () -> Bool
    ) async -> CloseConsent {
        let wasSaving = hadPendingSave || content.isSaving
        guard isCurrent() else { return .cancelled }
        await content.save()
        guard isCurrent() else { return .cancelled }
        // An encoding-only save can fail although the document is clean.
        if wasSaving && content.hasSaveError && !content.isDirty { return .cancelled }
        guard content.hasUnresolvedSave else { return .clean }
        let revision = editRevision()
        let response = await WorkspaceDialogs.owner(of: window)?.confirmClose(content.title, isCurrent: isCurrent) ?? .cancel
        guard isCurrent() else { return .cancelled }
        switch response {
        case .save:
            await content.save()
            return isCurrent() && !content.hasUnresolvedSave ? .clean : .cancelled
        case .discard: return .discard(revision)
        case .cancel: return .cancelled
        }
    }

    /// Ordinary tabs keep their established behavior: accept and close one at a time.
    @discardableResult
    private func saveBeforeClosing(
        _ content: PaneContent, in window: NSWindow?, hadPendingSave: Bool = false, rememberingClose: Bool
    ) async -> Bool {
        let decision = await closeConsent(content, in: window, hadPendingSave: hadPendingSave) { [weak self] in
            guard let self, self.closeSheetWindow === window else { return false }
            return self.tabs.contains { $0.content.id == content.id }
        }
        if case .cancelled = decision {
            content.suspendAutoSaveForClose(false)
            return true
        }
        removeTabWithContent(content.id, rememberingClose: rememberingClose)
        return false
    }

    private func finishPanelClose() {
        isClosingPanels = false
        let exited = pendingExitedSessions
        pendingExitedSessions.removeAll()
        for id in exited { removeTabWithContent(id, rememberingClose: false) }
    }

    private struct CompositionCloseTarget {
        let groupID: UUID
        let composition: DockComposition
        let tabs: [PaneTab]
    }

    private enum PanelCloseTarget {
        case ordinary(DockItem)
        case composition(CompositionCloseTarget)
    }

    private func closeWorkComposition(_ target: CompositionCloseTarget, in window: NSWindow?,
                                      isCurrent: @escaping () -> Bool) async -> Bool {
        let composition = target.composition
        let owned = Set(composition.members.compactMap(\.tabID))
        let targets = target.tabs.filter { owned.contains($0.id) }
        let companions = target.tabs.filter { !owned.contains($0.id) }
        guard !isClosingPanels, !target.tabs.contains(where: { $0.content.isClosing }) else { return false }
        func ownsTransaction() -> Bool {
            guard isCurrent(), let group = dock.group(containing: composition.item), group.id == target.groupID,
                  group.composition(id: composition.id) == composition else { return false }
            return target.tabs.allSatisfy { target in tabs.contains { $0 === target } }
        }
        guard ownsTransaction() else { return false }
        dock.clearContextTarget()
        isClosingPanels = true
        targets.forEach { $0.content.suspendAutoSaveForClose(true) }
        defer {
            targets.forEach { $0.content.suspendAutoSaveForClose(false) }
            finishPanelClose()
        }

        var approvals: [UUID: CloseConsent] = [:]
        while true {
            guard ownsTransaction(), companions.allSatisfy({
                if case .file(let file) = $0.content { return file.finishDelimitedInput() }
                return true
            }) else { return false }
            guard let target = targets.first(where: { approvals[$0.id]?.permits($0.content) != true }) else { break }
            let content = target.content
            // Native input may not be in the saved buffer yet, even when the file is clean.
            guard await content.prepareInputForClose(), ownsTransaction() else { return false }
            if !content.hasUnresolvedSave {
                approvals[target.id] = .clean
                continue
            }
            let approval = await closeConsent(content, in: window, editRevision: { content.draftRevision },
                                               isCurrent: ownsTransaction)
            guard ownsTransaction(), !content.hasUncommittedInput else { return false }
            if case .cancelled = approval { return false }
            approvals[target.id] = approval
        }
        guard ownsTransaction() else { return false }
        let closed = targets.compactMap { tab in
            tabSnapshot(tab).map { ClosedTab(projectID: self.id, snapshot: $0, groupID: target.groupID, indexInGroup: nil) }
        }
        let removed = Set(targets.map(\.id))
        let selectedIndex = tabs.firstIndex { $0.id == selectedTabID }
        storedTabs.removeAll { removed.contains($0.id) }
        recentTabIDs.removeAll(where: removed.contains)
        if let selectedTabID, removed.contains(selectedTabID) {
            self.selectedTabID = storedTabs.isEmpty ? nil : storedTabs[min(selectedIndex ?? 0, storedTabs.count - 1)].id
        }
        // Both authoritative collections are final before we notify or tear down native objects.
        dock.removeWorkComposition(composition, in: target.groupID, makeBlank: makeBlankTab)
        for tab in targets {
            retire(tab)
            if case .session(let session) = tab.content { session.terminate() }
        }
        closed.forEach { onClosedTab?($0) }
        return true
    }

    /// Handles dirty tabs in order, closing each accepted tab immediately.
    /// Clean tabs close after the prompts; Cancel stops the remaining prompts
    /// without rolling back tabs already closed by Save or Don't Save.
    private func closeBatch(_ targets: [PaneContent], completion: @escaping (Bool) -> Void) {
        dock.clearContextTarget()
        guard !isClosingPanels, !targets.contains(where: \.isClosing) else { return }
        guard !targets.contains(where: \.hasProvisionalTextInput) else { completion(false); return }
        let dirtyContents = targets.filter(\.hasUnresolvedSave)
        let pendingSaves = Set(dirtyContents.filter(\.isSaving).map(\.id))
        let cleanContents = targets.filter { !$0.hasUnresolvedSave }

        guard !dirtyContents.isEmpty else {
            cleanContents.forEach { closeContent($0, rememberingClose: true) }
            completion(true)
            return
        }

        let window = closeSheetWindow
        isClosingPanels = true
        dirtyContents.forEach { $0.suspendAutoSaveForClose(true) }
        Task { @MainActor in
            defer { finishPanelClose() }
            for content in dirtyContents {
                // Save on close first; only failures need the native prompt.
                if await saveBeforeClosing(content, in: window,
                                           hadPendingSave: pendingSaves.contains(content.id), rememberingClose: true) {
                    dirtyContents.forEach { $0.suspendAutoSaveForClose(false) }
                    completion(false)
                    return
                }
            }
            while let content = cleanContents.first(where: { content in
                content.hasUnresolvedSave && tabs.contains { $0.content.id == content.id }
            }) {
                content.suspendAutoSaveForClose(true)
                if await saveBeforeClosing(content, in: window, rememberingClose: true) {
                    completion(false)
                    return
                }
            }
            for content in cleanContents {
                removeTabWithContent(content.id, rememberingClose: true, terminateSession: true)
            }
            completion(true)
        }
    }

    func closePanels(_ items: [DockItem], isCurrent: @escaping () -> Bool) {
        guard !items.isEmpty, isCurrent(), !isClosingPanels else { return }
        let node = dock.root
        let window = closeSheetWindow
        var requested: [PanelCloseTarget] = []
        for item in items {
            if let id = item.compositionID, let group = node.group(containing: item),
               let composition = group.composition(id: id), composition.hasProjectMembers {
                // Prompt in owner order; a companion never adds a second owner.
                var seen = Set<UUID>()
                let members = (composition.members.compactMap(\.tabID) + composition.members.compactMap(\.contentTabID))
                    .filter { seen.insert($0).inserted }
                let owners = members.compactMap { id in tabs.first { $0.id == id } }
                guard owners.count == members.count else { return }
                requested.append(.composition(.init(groupID: group.id, composition: composition, tabs: owners)))
            } else {
                requested.append(.ordinary(item))
            }
        }
        // The user chose these owners now, not whichever members a queued task may find later.
        closePanelTargets(requested, in: window) { [weak self] in
            guard let self else { return false }
            return self.closeSheetWindow === window && isCurrent()
        }
    }

    private func closePanelTargets(_ targets: [PanelCloseTarget], in window: NSWindow?,
                                   isCurrent: @escaping () -> Bool) {
        guard !targets.isEmpty, !isClosingPanels, isCurrent() else { return }
        var ordinary: [DockItem] = []
        for (index, target) in targets.enumerated() {
            if case .ordinary(let item) = target { ordinary.append(item); continue }
            guard case .composition(let group) = target else { return }
            let closeGroup: (Bool) -> Void = { [weak self] accepted in
                guard accepted, let self else { return }
                Task { @MainActor in
                    guard await self.closeWorkComposition(group, in: window, isCurrent: isCurrent) else { return }
                    self.closePanelTargets(Array(targets.dropFirst(index + 1)), in: window, isCurrent: isCurrent)
                }
            }
            if ordinary.isEmpty { closeGroup(true) }
            else { closeOrdinaryPanels(ordinary, isCurrent: isCurrent, completion: closeGroup) }
            return
        }
        closeOrdinaryPanels(ordinary, isCurrent: isCurrent)
    }

    private func closeOrdinaryPanels(_ items: [DockItem], isCurrent: @escaping () -> Bool,
                                     completion: ((Bool) -> Void)? = nil) {
        let contents = items.compactMap { item -> PaneContent? in
            guard case .tab(let id) = item else { return nil }
            return tabs.first { $0.id == id }?.content
        }
        closeBatch(contents) { [weak self] accepted in
            guard accepted, let self, isCurrent() else { completion?(false); return }
            let layoutItems = items.filter { item in
                guard item.tabID == nil else { return false }
                // Closing only a companion must not discard an active native input session.
                if case .filePreview(let id) = item,
                   let tab = self.tabs.first(where: { $0.id == id }),
                   case .file(let file) = tab.content,
                   !file.finishDelimitedInput() { return false }
                return true
            }
            self.dock.closeLayoutItems(Set(layoutItems), makeBlank: self.makeBlankTab)
            completion?(true)
        }
    }

    // MARK: - Panel selection

    func selectPanel(_ item: DockItem) {
        switch item {
        case .tab(let id): selectTab(id)
        case .files, .git, .plugins, .workspaceBlank, .filePreview: dock.selectMember(item)
        case .composition:
            if let entry = dock.workEntries.first(where: { $0.id == item }) { selectWorkPanel(entry) }
            else { dock.select(item) }
        }
    }

    @discardableResult
    func activateVisibleDockBody(_ item: DockItem?, in groupID: UUID) -> Bool {
        guard let group = dock.root.group(id: groupID), !dock.hiddenGroupIDs.contains(groupID) else { return false }
        if let item {
            guard dock.isMemberDisplayed(item, in: group) else { return false }
        } else if group.selected != nil {
            return false
        }
        dock.activate(groupID, selecting: item)
        if let tabID = item?.tabID { selectedTabID = tabID }
        return true
    }

    func selectNextPanel() { shiftPanel(by: 1) }

    func selectPreviousPanel() { shiftPanel(by: -1) }

    private func shiftPanel(by offset: Int) {
        let entries = dock.workEntries
        guard let first = entries.first, let last = entries.last else { return }
        let current = dock.activeWorkItem.flatMap { active in entries.firstIndex { $0.id == active } }
        let target = current.map { entries[($0 + offset + entries.count) % entries.count] } ?? (offset > 0 ? first : last)
        if target.id != dock.activeWorkItem || target.id.tabID != nil { selectWorkPanel(target) }
    }

    private func selectWorkPanel(_ entry: DockWorkEntry) {
        if let id = entry.id.tabID { selectTab(id); return }
        let available = entry.displayedWhenSelected.isEmpty ? entry.tabIDs : entry.displayedWhenSelected
        if let member = tabsByRecency.first(where: { available.contains($0.id) }) { selectTab(member.id) }
    }

    /// Freeze outer identities and use content recency only to choose their ordering and previews.
    func recentWorkPreviews(entries: [DockWorkEntry]) -> [(item: DockItem, previewID: UUID?)] {
        let ranks = Dictionary(uniqueKeysWithValues: tabsByRecency.enumerated().map { ($0.element.id, $0.offset) })
        return entries.enumerated().map { pair in
            let entry = pair.element
            let rank = entry.tabIDs.compactMap { ranks[$0] }.min() ?? Int.max
            let preview = entry.displayedWhenSelected.min { (ranks[$0] ?? Int.max) < (ranks[$1] ?? Int.max) }
            return (index: pair.offset, rank: rank, item: entry.id, previewID: preview)
        }.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.map { ($0.item, $0.previewID) }
    }

    // MARK: - Layout mutation plumbing

    private func makeTab(content: PaneContent) -> PaneTab {
        register(PaneTab(content: content))
    }

    /// Wires semantic persistence changes for fresh and restored tabs.
    @discardableResult
    func register(_ tab: PaneTab) -> PaneTab {
        let notify: () -> Void = { [weak self] in self?.onSnapshotChange?() }
        switch tab.content {
        case .blank: break
        case .session(let session):
            session.onSnapshotChange = notify
            session.onCommandFinished = { [weak self] in self?.commandCompletionSequence &+= 1 }
        case .browser(let browser): browser.onSnapshotChange = notify
        case .file(let file): file.onSnapshotChange = notify
        case .diff(let diff): diff.onSnapshotChange = notify
        }
        return tab
    }

    /// Captures where to reload this tab, not its live resources or unsaved buffers.
    func tabSnapshot(_ tab: PaneTab) -> SessionSnapshot.ProjectSnapshot.TabSnapshot? {
        typealias Snapshot = SessionSnapshot.ProjectSnapshot
        let content: Snapshot.ContentSnapshot
        let localFile: Bool
        switch tab.content {
        case .blank:
            content = .blank
            localFile = false
        case .session(let session):
            content = .session(workingDirectory: session.currentDirectoryPath)
            localFile = false
        case .file(let file):
            // Only the original project's SSH identity can reopen a remote path.
            guard file.workspaceIdentity == nil || file.workspaceIdentity == workspaceIdentity else { return nil }
            content = .file(path: file.path, editorState: file.editorState)
            localFile = file.workspaceIdentity == nil
        case .browser(let browser):
            content = .browser(url: browser.snapshotURL)
            localFile = false
        case .diff(let diff):
            // A linked Index/Tree scope holds an accepted in-memory snapshot;
            // never restore it as a moving revision or a writable file.
            if case .snapshot = diff.source { return nil }
            guard diff.workspaceIdentity == workspaceIdentity else { return nil }
            content = .diff(repoRoot: diff.repoRoot, path: diff.path, source: diff.source,
                            untracked: diff.untracked, origPath: diff.origPath)
            localFile = false
        }
        return Snapshot.TabSnapshot(content: content, localFile: localFile)
    }

    func reopenClosedTab(_ closed: ClosedTab) -> Bool {
        guard closed.projectID == id, !isClosingPanels else { return false }
        let snapshot = closed.snapshot
        let existing: PaneTab?
        switch snapshot.content {
        case .file(let path, _):
            existing = findFileTab(path: path, workspace: snapshot.localFile ? nil : workspaceIdentity)
        case .diff(let repoRoot, let path, let source, _, _):
            existing = findDiffTab(repoRoot: repoRoot, path: path, source: source, workspace: workspaceIdentity)
        case .blank, .browser, .session:
            existing = nil
        }

        if let existing {
            keepBrowsingTab(existing.id)
            selectTab(existing.id)
            return true
        }

        let tab = makeTab(content: makeContent(from: snapshot.content, localFile: snapshot.localFile,
                                               restoredHistory: nil))
        insertNextToSelected(tab, inGroup: closed.groupID)
        let item = DockItem.tab(tab.id)
        if let groupID = closed.groupID, let index = closed.indexInGroup,
           dock.group(containing: item)?.id == groupID {
            _ = dock.move(item, into: groupID, index: index, items: [item])
        }
        selectTab(tab.id)
        return tabs.contains { $0 === tab }
    }

    /// Restored models enter the project's Dock together. Transient selection
    /// of each reconstructed tab would rebuild every earlier tab's layout.
    @discardableResult
    func restoreTabs(
        from snapshots: [SessionSnapshot.ProjectSnapshot.TabSnapshot],
        histories: [String: String] = [:],
        dockLayout: (groups: [DockSavedGroup], selectedTabIndex: Int?)? = nil
    ) -> [PaneTab] {
        let restored = snapshots.map { snapshot in
            makeTab(content: makeContent(
                from: snapshot.content,
                localFile: snapshot.localFile,
                restoredHistory: snapshot.historyKey.flatMap { key in
                    histories[key].map { (key: key, content: $0) }
                },
                deferDiffRead: true
            ))
        }
        if let dockLayout {
            storedTabs.append(contentsOf: restored)
            let selection = dockLayout.selectedTabIndex.flatMap { restored.indices.contains($0) ? restored[$0] : nil }
            selectedTabID = (selection ?? restored.last)?.id
            restoreDock(dockLayout.groups)
        } else if !restored.isEmpty {
            tabs.append(contentsOf: restored)
        }
        return restored
    }

    private func makeContent(
        from snap: SessionSnapshot.ProjectSnapshot.ContentSnapshot,
        localFile: Bool,
        restoredHistory: (key: String, content: String)?,
        deferDiffRead: Bool = false
    ) -> PaneContent {
        switch snap {
        case .blank: return .blank(UUID())
        case .session(let workingDirectory):
            return .session(makeSession(directory: workingDirectory, restoredHistory: restoredHistory))
        case .file(let path, let editorState):
            let file = FileTab(
                path: path,
                backend: localFile ? LocalWorkspaceBackend.shared : workspaceBackend,
                workspaceIdentity: localFile ? nil : workspaceIdentity
            )
            if let editorState { file.editorState = editorState }
            return .file(file)
        case .browser(let url):
            return .browser(BrowserTab(initialURL: url, initialFocus: .none, deferNativeCreation: true))
        case .diff(let repoRoot, let path, let source, let untracked, let origPath):
            return .diff(DiffTab(
                repoRoot: repoRoot, path: path, source: source,
                untracked: untracked, origPath: origPath,
                backend: workspaceBackend, workspaceIdentity: workspaceIdentity,
                deferInitialRead: deferDiffRead
            ))
        }
    }

    /// Inserts a newly created tab immediately after the current selection so
    /// new tabs open next to the current one instead of at the end of the
    /// strip. Appends when there's no selection — the first tab, or while
    /// restoring, where selection tracks the last tab added.
    private func insertNextToSelected(_ tab: PaneTab, inGroup groupID: UUID? = nil) {
        if let groupID { _ = dock.place(.tab(tab.id), in: groupID) }
        if let selectedTabID,
           let index = tabs.firstIndex(where: { $0.id == selectedTabID }) {
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
    }

    private func removeTabWithContent(
        _ contentID: UUID, rememberingClose: Bool, terminateSession: Bool = false
    ) {
        guard let index = tabs.firstIndex(where: { $0.content.id == contentID }) else { return }
        let tab = tabs[index]
        let tabID = tab.id
        let item = DockItem.tab(tabID)
        let group = rememberingClose ? dock.group(containing: item) : nil
        let closed: ClosedTab?
        if rememberingClose, let snapshot = tabSnapshot(tab) {
            closed = ClosedTab(projectID: id, snapshot: snapshot, groupID: group?.id,
                               indexInGroup: group?.items.firstIndex(of: item))
        } else {
            closed = nil
        }
        if terminateSession, case .session(let session) = tab.content { session.terminate() }
        retire(tab)
        recentTabIDs.removeAll { $0 == tabID }
        var remaining = tabs
        remaining.remove(at: index)
        if selectedTabID == tabID {
            let neighbor = min(index, remaining.count - 1)
            selectedTabID = neighbor >= 0 ? remaining[neighbor].id : nil
        }
        let makeReplacement: DockWorkspaceModel.BlankTabFactory?
        if rememberingClose, !tab.content.isBlank { makeReplacement = { [self] in makeBlankTab(in: $0) } }
        else { makeReplacement = nil }
        setTabs(remaining, makeBlank: makeReplacement)
        if let closed { onClosedTab?(closed) }
        // Emptying the project does not close it — the project row stays in the
        // sidebar until the user explicitly closes it.
    }

    private func makeBlankTab(in groupID: UUID) -> DockItem {
        let blank = makeTab(content: .blank(UUID()))
        storedTabs.append(blank)
        if dock.activeGroupID == groupID { selectedTabID = blank.id }
        return .tab(blank.id)
    }

    private func discardBlankTabs(_ ids: Set<UUID>) {
        storedTabs.removeAll { ids.contains($0.id) }
        recentTabIDs.removeAll(where: ids.contains)
        if let selectedTabID, ids.contains(selectedTabID) {
            self.selectedTabID = recentTabIDs.first ?? storedTabs.first?.id
        }
    }

    private func retire(_ tab: PaneTab) {
        tab.content.setBrowsingEditHandler(nil)
        switch tab.content {
        case .blank: break
        case .session(let session):
            session.onSnapshotChange = nil
            session.onCommandFinished = nil
        case .browser(let browser):
            browser.onSnapshotChange = nil
            browser.retireContent()
        case .file(let file):
            file.onSnapshotChange = nil
            file.retireContent()
        case .diff(let diff):
            diff.onSnapshotChange = nil
            diff.retireContent()
        }
    }
}

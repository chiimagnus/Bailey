import AppKit
import Combine
import Darwin
import Foundation
import Observation
import SwiftUI
import WebKit

/// Tools can be docked in any group.
enum ToolPanel {
    case files
    case git

    var dockItem: DockItem { self == .files ? .files : .git }
}

enum DockHistoryDirection: String, CaseIterable {
    case back, forward

    var command: ShortcutCommand { self == .back ? .navigateBack : .navigateForward }
}

struct DockHistoryEntry {
    let title: String
    let navigate: @MainActor () -> Void
}

@MainActor
protocol DockHistoryNavigating: AnyObject {
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }
    func goBack()
    func goForward()
    func historyEntries(_ direction: DockHistoryDirection) -> [DockHistoryEntry]
}

@MainActor
struct DockInputScope {
    private weak var manager: WorkspaceWindowModel?
    private let workspaceID: UUID
    let groupID: UUID

    init(manager: WorkspaceWindowModel, workspaceID: UUID, groupID: UUID) {
        self.manager = manager
        self.workspaceID = workspaceID
        self.groupID = groupID
    }

    var workspace: TabWorkspace? {
        guard let workspace = manager?.activeTabWorkspace, workspace.id == workspaceID else { return nil }
        return workspace
    }

    var window: NSWindow? { workspace == nil ? nil : manager?.attachedWindow }

    private var keyboardWorkspace: TabWorkspace? {
        guard let manager, let window = manager.attachedWindow, manager.acceptsDockKeyboard(in: window)
        else { return nil }
        return workspace
    }

    func allowsWorkspaceKeyboard() -> Bool { keyboardWorkspace != nil }

    func allowsGroupKeyboard() -> Bool { keyboardWorkspace?.dock.activeGroupID == groupID }

    func allowsKeyboard(for item: DockItem) -> Bool {
        keyboardWorkspace?.dock.isMemberActive(item, in: groupID) == true
    }

    func tabShortcut(for event: NSEvent, from item: DockItem) -> ShortcutBinding? {
        guard allowsKeyboard(for: item), let manager else { return nil }
        return manager.tabShortcut(for: event)
    }

    func shows(_ item: DockItem) -> Bool {
        workspace?.dock.isMemberVisible(item, in: groupID) == true
    }

    func reportFocus(of item: DockItem) {
        guard NSApp.isActive, let manager, let workspace, let window = manager.attachedWindow else { return }
        manager.activateDockBody(item, in: groupID, project: workspace, window: window)
    }
}

/// Owns the window's project collection, current selection and action routing.
@MainActor
@Observable
final class WorkspaceWindowModel {
    var fileHistoryRequest: FileHistoryRequest?
    let dockLayout: DockWindowLayout
    let windowTabs: TabWorkspace
    let settingsIdentity = UUID()
    struct Space: Identifiable {
        let id: UUID
        var name: String
        var selectedProjectID: UUID? = nil
        var icon = Self.defaultIcon

        static let defaultIcon = "square.stack"

        static func validatedIcon(_ value: String) -> String? {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if Symbol(rawValue: value) != nil { return value }
            if value.count != 1 { return SpaceEmojiCatalog.glyphs.contains(value) ? value : nil }
            let scalars = value.unicodeScalars
            let presented = scalars.contains { $0.properties.isEmojiPresentation }
                || (scalars.contains { $0.value == 0xFE0F } && scalars.contains { $0.properties.isEmoji })
            return presented || SpaceEmojiCatalog.glyphs.contains(value) ? value : nil
        }

        enum Symbol: String, CaseIterable {
            case stack = "square.stack"
            case code = "chevron.left.forwardslash.chevron.right"
            case book = "book"
            case research = "flask"
            case music = "music.note"
            case web = "globe"
            case folder = "folder"
            case design = "paintbrush"
            case terminal = "terminal"
            case archive = "archivebox"

            var title: String {
                switch self {
                case .stack: String(localized: "Stack", table: "Sidebar")
                case .code: String(localized: "Code", table: "Sidebar")
                case .book: String(localized: "Book", table: "Sidebar")
                case .research: String(localized: "Lab", table: "Sidebar")
                case .music: String(localized: "Music", table: "Sidebar")
                case .web: String(localized: "Web", table: "Sidebar")
                case .folder: String(localized: "Folder", table: "Sidebar")
                case .design: String(localized: "Design", table: "Sidebar")
                case .terminal: String(localized: "Terminal", table: "Sidebar")
                case .archive: String(localized: "Archive", table: "Sidebar")
                }
            }
        }

        enum Dog: String, CaseIterable {
            case face = "🐶"
            case dog = "🐕"
            case guide = "🦮"
            case service = "🐕‍🦺"
            case poodle = "🐩"

            var name: String {
                switch self {
                case .face: String(localized: "Dog Face", table: "Sidebar")
                case .dog: String(localized: "Dog", table: "Sidebar")
                case .guide: String(localized: "Guide Dog", table: "Sidebar")
                case .service: String(localized: "Service Dog", table: "Sidebar")
                case .poodle: String(localized: "Poodle", table: "Sidebar")
                }
            }
        }

        var systemIcon: Symbol? { Symbol(rawValue: icon) }

        var displayName: String {
            guard name.isEmpty else { return name }
            return Dog(rawValue: icon)?.name ?? String(localized: "Default Space", table: "Sidebar")
        }
    }

    private let defaultSpaceID: UUID
    private(set) var spaces: [Space]
    private var spaceDraft: Space?
    private(set) var selectedSpaceID: UUID
    // Unassigned projects belong to the default Space. This is window-owned
    // organization; Project continues to own its live tabs and native views.
    private var projectSpaces: [UUID: UUID] = [:]

    var activeSpaceProjects: [Project] { projects(inSpace: selectedSpaceID) }
    var displayedProjects: [Project] {
        displayedProjects(spacesEnabled: AppSettings.shared.spacesEnabled)
    }

    func displayedProjects(spacesEnabled: Bool) -> [Project] {
        spacesEnabled ? activeSpaceProjects : projects
    }

    func projects(inSpace id: UUID) -> [Project] {
        projects.filter { spaceID(for: $0.id) == id }
    }

    private func spaceID(for projectID: UUID) -> UUID {
        projectSpaces[projectID] ?? defaultSpaceID
    }

    var projects: [Project] = [] {
        didSet {
            for project in oldValue where !projects.contains(where: { $0 === project }) {
                projectSpaces.removeValue(forKey: project.id)
                project.onSnapshotChange = nil
                project.onClosedTab = nil
                project.onPresentationWindow = nil
                project.fileTree.onError = nil
                project.dock.onActiveItemChange = nil
                project.dock.clearContextTarget()
            }
            for project in projects where !oldValue.contains(where: { $0 === project }) {
                bind(project)
            }
            tabSwitcher.reconcile()
            requestSave()
        }
    }
    var selectedProjectID: UUID? {
        didSet {
            if let selectedProjectID, projects.contains(where: { $0.id == selectedProjectID }) {
                selectedSpaceID = spaceID(for: selectedProjectID)
                if let space = spaces.firstIndex(where: { $0.id == selectedSpaceID }),
                   spaces[space].selectedProjectID != selectedProjectID {
                    spaces[space].selectedProjectID = selectedProjectID
                }
            }
            guard selectedProjectID != oldValue else { return }
            cancelDockToolFocusRequest()
            if fileHistoryRequest != nil { fileHistoryRequest = nil }
            tabSwitcher.cancel()
            let previous = oldValue.flatMap { id in projects.first { $0.id == id } }
            let project = selectedProject
            let settings = AppSettings.shared
            if let previous, let project,
               !settings.spacesEnabled || spaceID(for: previous.id) == spaceID(for: project.id) {
                switch settings.filesProjectCollapseScope {
                case .none: break
                case .previous: previous.filesRootExpanded = false
                case .all:
                    for other in displayedProjects where other !== project {
                        other.filesRootExpanded = false
                    }
                }
                if settings.filesAutoExpandSelectedProject { project.filesRootExpanded = true }
            }
            let outgoing: TabWorkspace? = oldValue == nil ? windowTabs : previous
            outgoing?.dock.clearContextTarget()
            outgoing?.tabs.forEach { $0.content.deactivate() }
            if let project {
                if project.filesRootExpanded == nil { project.filesRootExpanded = settings.filesAutoExpandSelectedProject }
            }
            activeTabWorkspace.dock.clearContextTarget()
            activeTabWorkspace.dock.reconcileLayout()
            filesTreeResponder = nil
            gitTreeResponder = nil
            requestSave()
        }
    }
    private struct ClosedProject {
        let previousID: UUID
        var spaceID: UUID
        let position: Int
        let wasSelected: Bool
        let snapshot: SessionSnapshot.ProjectSnapshot
        let histories: [String: String]
    }

    private struct ClosedSpace {
        let space: Space
        let position: Int
        let wasSelected: Bool
        let projects: [ClosedProject]
    }

    private enum ClosedWorkspaceItem {
        case tab(TabWorkspace.ClosedTab)
        case project(ClosedProject)
        case space(ClosedSpace)
    }

    private var recentlyClosed: [ClosedWorkspaceItem] = []

    private func rememberClosed(_ item: ClosedWorkspaceItem) {
        recentlyClosed.append(item)
        if recentlyClosed.count > 40 { recentlyClosed.removeFirst(recentlyClosed.count - 40) }
    }

    private var canRouteReopen: Bool {
        !isClosed && attachedWindow?.attachedSheet == nil
            && !isCommandPaletteVisible && !isSSHFolderPickerVisible
    }

    private var lastReopenIndex: Int? {
        recentlyClosed.lastIndex { item in
            switch item {
            case .tab(let closed): tabWorkspace(id: closed.workspaceID) != nil
            case .project(let closed): spaces.contains { $0.id == closed.spaceID }
            case .space: true
            }
        }
    }

    private func isReadyToReopen(_ item: ClosedWorkspaceItem) -> Bool {
        if case .tab(let closed) = item {
            return tabWorkspace(id: closed.workspaceID)?.isClosingPanels == false
        }
        return true
    }

    var canReopenLastClosed: Bool {
        guard canRouteReopen, let index = lastReopenIndex else { return false }
        return isReadyToReopen(recentlyClosed[index])
    }

    var reopenMenuTitle: String {
        let item = lastReopenIndex.map { recentlyClosed[$0] }
        return switch item {
        case .project:
            String(localized: "Reopen Closed Project", table: "Interface")
        case .space:
            String(localized: "Restore Deleted Space", table: "Interface")
        default:
            String(localized: "Reopen Closed Tab", table: "Interface")
        }
    }

    @discardableResult
    func reopenLastClosed() -> Bool {
        guard canRouteReopen else { return false }
        while let index = lastReopenIndex {
            let record = recentlyClosed[index]
            guard isReadyToReopen(record) else { return false }
            recentlyClosed.removeSubrange(index...)
            switch record {
            case .tab(let closed):
                if let workspace = tabWorkspace(id: closed.workspaceID),
                   workspace.reopenClosedTab(closed) {
                    activateTabWorkspace(workspace)
                    return true
                }
            case .project(let closed):
                if let project = reopenProject(closed) {
                    if closed.wasSelected, selectedSpaceID == closed.spaceID,
                       spaceID(for: project.id) == closed.spaceID {
                        selectProject(id: project.id)
                    }
                    return true
                }
            case .space(let closed):
                reopenSpace(closed)
                return true
            }
        }
        return false
    }

    private func closedProject(_ project: Project) -> ClosedProject? {
        guard let index = projects.firstIndex(where: { $0 === project }) else { return nil }
        var histories: [String: String] = [:]
        let snapshot = makeProjectSnapshot(project, histories: &histories)
        return ClosedProject(previousID: project.id, spaceID: spaceID(for: project.id),
                             position: index, wasSelected: selectedProjectID == project.id,
                             snapshot: snapshot, histories: histories)
    }

    private func reopenProject(_ closed: ClosedProject) -> Project? {
        guard spaces.contains(where: { $0.id == closed.spaceID }) else { return nil }
        let saved = closed.snapshot
        let project: Project
        if let existing = projects.first(where: {
            $0.sshHost == saved.sshHost && $0.customDirectory == saved.customDirectory
                && $0.pinnedFile == saved.pinnedFile
        }) {
            // Do not create duplicate roots, overwrite current tabs, or move a project since re-added elsewhere.
            project = existing
        } else {
            guard let restored = restoreProject(from: saved, histories: closed.histories) else { return nil }
            project = restored
            if closed.spaceID != defaultSpaceID { projectSpaces[project.id] = closed.spaceID }
            projects.insert(project, at: min(closed.position, projects.count))
        }
        for index in recentlyClosed.indices {
            guard case .tab(let old) = recentlyClosed[index], old.workspaceID == closed.previousID else { continue }
            recentlyClosed[index] = .tab(.init(workspaceID: project.id, snapshot: old.snapshot,
                                               groupID: old.groupID, indexInGroup: old.indexInGroup))
        }
        return project
    }

    private func reopenSpace(_ closed: ClosedSpace) {
        // Use a fresh runtime ID so a previous folder picker or SSH request cannot
        // mistake the recovered Space for its original, already removed target.
        var space = Space(id: UUID(), name: closed.space.name, icon: closed.space.icon)
        spaces.insert(space, at: min(closed.position, spaces.count))
        for saved in closed.projects {
            var target = saved
            target.spaceID = space.id
            if let project = reopenProject(target), saved.previousID == closed.space.selectedProjectID,
               spaceID(for: project.id) == space.id {
                space.selectedProjectID = project.id
            }
        }
        if let index = spaces.firstIndex(where: { $0.id == space.id }) { spaces[index] = space }
        for index in recentlyClosed.indices {
            guard case .project(var project) = recentlyClosed[index], project.spaceID == closed.space.id else {
                continue
            }
            project.spaceID = space.id
            recentlyClosed[index] = .project(project)
        }
        if closed.wasSelected, selectedSpaceID == defaultSpaceID { selectSpace(space.id) }
        else { requestSave() }
    }

    private(set) var isCommandPaletteVisible = false
    private(set) var isSSHFolderPickerVisible = false
    let tabSwitcher = TabSwitcherController()
    var workspaceInputCovered: Bool {
        isCommandPaletteVisible || isSSHFolderPickerVisible || tabSwitcher.isPresented
    }
    var canSwitchRecentTabs: Bool {
        !isClosed && !isCommandPaletteVisible && !isSSHFolderPickerVisible
            && dialogs.sheet == nil && dialogs.notice == nil && attachedWindow?.attachedSheet == nil
            && activeTabWorkspace.dock.workEntries.count > 1 && activeTabWorkspace.selectedTabID != nil
    }

    private var savesSpaces: Bool {
        spaces.count > 1 || !spaces[0].name.isEmpty || spaces[0].icon != Space.Dog.face.rawValue
    }

    @ObservationIgnored private var isInitialized = false
    @ObservationIgnored private var windowCloseObservation: AnyCancellable?
    @ObservationIgnored private var fullScreenObservation: AnyCancellable?
    private(set) var isFullScreen = false
    @ObservationIgnored private var didCloseWindow = false
    /// The stable terminal/editor responder displaced by the command palette's
    /// search field. AppKit field editors are deliberately excluded because a
    /// SwiftUI TextField can reuse the same responder for the palette itself.
    @ObservationIgnored private weak var commandPalettePreviousResponder: NSResponder?
    @ObservationIgnored private weak var commandPaletteWindow: NSWindow?
    @ObservationIgnored private var commandPaletteContentID: UUID?
    @ObservationIgnored private weak var sshPickerPreviousResponder: NSResponder?
    @ObservationIgnored private weak var sshPickerWindow: NSWindow?
    @ObservationIgnored private var sshPickerContentID: UUID?
    @ObservationIgnored private var sshPickerSpaceID: UUID?
    @ObservationIgnored private weak var filesTreeResponder: TreeKeyboardView?
    @ObservationIgnored private weak var gitTreeResponder: TreeKeyboardView?
    @ObservationIgnored private weak var filesFocusScope: NSView?
    @ObservationIgnored private weak var gitFocusScope: NSView?
    @ObservationIgnored private weak var activeDockBodyScope: NSView?
    @ObservationIgnored private var activeDockBodyLocation: (workspaceID: UUID, groupID: UUID, item: DockItem)?
    @ObservationIgnored private weak var dockToolFocusOrigin: NSResponder?
    struct DockToolFocusRequest: Equatable {
        let id = UUID()
        let workspaceID: UUID
        let item: DockItem
    }
    private(set) var dockToolFocusRequest: DockToolFocusRequest?
    @ObservationIgnored private var openingFilesAfterExplicitReveal = false
    /// Window hosting this manager, once SwiftUI has attached its content.
    /// Finder service requests use it to target the active Bailey window.
    @ObservationIgnored private weak var window: NSWindow?
    var attachedWindow: NSWindow? { window }

    var hasUnsavedEditorsInWindow: Bool {
        tabWorkspaces.contains { project in
            project.tabs.contains { $0.content.hasUnresolvedSave || $0.content.hasUncommittedInput }
        }
    }

    /// Both a single window close and full app termination must wait for the
    /// same real file writes before native views and shells are torn down.
    func saveBeforeWindowClose() async -> Bool {
        for project in tabWorkspaces {
            for tab in project.tabs where tab.content.hasUnresolvedSave || tab.content.hasUncommittedInput {
                guard await tab.content.prepareInputForClose() else { return false }
                await tab.content.save()
                guard !tab.content.hasUnresolvedSave, !tab.content.hasUncommittedInput else { return false }
            }
        }
        // Recheck all tabs: another save may have changed a clean buffer or failed.
        return !hasUnsavedEditorsInWindow
    }

    @ObservationIgnored private var browserRestoration: Task<Void, Never>?

    let dialogs = WorkspaceDialogs()
    let application: WorkspaceApplication
    let git: GitStatusModel

    /// Constructing a SwiftUI State value must not register or consume a saved window.
    init(application: WorkspaceApplication) {
        self.application = application
        let defaultSpaceID = UUID()
        self.defaultSpaceID = defaultSpaceID
        spaces = [Space(id: defaultSpaceID, name: "", icon: Space.Dog.face.rawValue)]
        selectedSpaceID = defaultSpaceID
        git = GitStatusModel(operations: application.gitOperations)
        dockLayout = DockWindowLayout()
        windowTabs = TabWorkspace(layout: dockLayout)
        bindTabWorkspace(windowTabs)
        git.onWorktreeFolderSnapshotChange = { [weak self] in self?.requestSave() }
    }

    var isClosed: Bool { didCloseWindow }

    func finishRegistration(hasNewDirectories: Bool) {
        isInitialized = true
        if hasNewDirectories { requestSave() }
    }

    func resizeDock(_ splitID: UUID, to fraction: Double) {
        if dockLayout.resize(splitID, to: fraction) { requestSave() }
    }

    /// The application owns the coalesced timer and all registered windows.
    func requestSave() {
        guard isInitialized else { return }
        application.requestSave(from: self)
    }

    var windowTitle: String {
        let visible = displayedProjects
        return visible.isEmpty ? AppIdentity.displayName : visible.map(\.name).joined(separator: " · ")
    }

    var selectedSpace: Space? { spaces.first { $0.id == selectedSpaceID } }

    var selectedProject: Project? {
        projects.first { $0.id == selectedProjectID }
    }

    var activeTabWorkspace: TabWorkspace { selectedProject ?? windowTabs }
    var tabWorkspaces: [TabWorkspace] { [windowTabs] + projects }

    private func tabWorkspace(id: UUID) -> TabWorkspace? {
        if windowTabs.id == id { return windowTabs }
        return projects.first { $0.id == id }
    }

    func showWindowTabs() {
        guard !isClosed else { return }
        selectedProjectID = nil
    }

    private func activateTabWorkspace(_ workspace: TabWorkspace) {
        if workspace === windowTabs { showWindowTabs() }
        else { selectProject(id: workspace.id) }
    }

    /// The window supplies the current selection check without passing its
    /// entire model into the Git domain or retaining it across async work.
    func syncGitStatus(_ model: GitStatusModel) {
        model.syncSelectedProject(project: selectedProject) { [weak self] project in
            guard let self, !self.isClosed else { return false }
            return self.selectedProject === project
        }
    }

    /// The File menu targets the selected project's tree, even when Files is not visible.
    func toggleExcludedFiles() {
        guard let project = selectedProject else { return }
        let context = project.panelContext
        let revision = context.connectionRevision
        Task { [weak self, weak project] in
            guard let self, let project else { return }
            let isCurrent = {
                !self.isClosed && self.selectedProject === project
                    && project.matchesPanelTarget(context.identity)
                    && project.panelContext.connectionRevision == revision
            }
            guard isCurrent() else { return }
            if project.fileTree.syncedTarget(for: context) == nil {
                guard await project.syncFiles(isCurrent: isCurrent) != nil else { return }
            }
            guard isCurrent() else { return }
            await project.fileTree.setShowExcluded(!project.fileTree.showExcluded)
        }
    }

    func switchGitBranch(
        to name: String, expectedOID: String, in project: Project, model: GitStatusModel
    ) {
        performGitWorktreeAction(in: project, model: model) { prepare, isCurrent, completion in
            model.switchBranch(to: name, expectedOID: expectedOID, prepare: prepare,
                               isCurrentTarget: isCurrent, completion: completion)
        }
    }

    func pullGitUpstream(in project: Project, model: GitStatusModel) {
        performGitWorktreeAction(in: project, model: model) { prepare, isCurrent, completion in
            model.pull(prepare: prepare, isCurrentTarget: isCurrent, completion: completion)
        }
    }

    /// Operations that may change the worktree share the same editor transaction.
    private func performGitWorktreeAction(
        in project: Project, model: GitStatusModel,
        _ action: (
            @escaping @MainActor () async -> Bool,
            @escaping @MainActor () -> Bool,
            @escaping @MainActor (Bool) -> Void
        ) -> Void
    ) {
        guard let window = attachedWindow, selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !model.isBusy else { return }
        let target = model.actionTarget()
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.attachedWindow === window && self.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity) && model.isCurrent(target)
        }
        action({
                await self.application.saveBeforeGitAction(
                    repository: target.repository, scope: target.scope, isCurrent: isCurrent)
            }, {
                isCurrent() && self.application.canRunGitAction(
                    repository: target.repository, scope: target.scope)
            }, { success in
                if success {
                    self.application.reloadAfterGitAction(
                        repository: target.repository, scope: target.scope)
                }
            })
    }

    // MARK: - Projects

    /// Only an explicitly selected folder creates or selects a local project.
    /// A scoped addition never reveals a project in a different Space.
    func addLocalFolders(_ urls: [URL], toSpace destination: UUID? = nil) {
        let destinationSpace = destination ?? selectedSpaceID
        guard !isClosed, space(withID: destinationSpace) != nil else { return }
        for url in urls {
            guard url.isFileURL, url.host == nil || url.host == "localhost" else { continue }
            let root = url.standardizedFileURL.path
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root, isDirectory: &directory),
                  directory.boolValue,
                  FileManager.default.isReadableFile(atPath: root),
                  FileManager.default.isExecutableFile(atPath: root),
                  !NSWorkspace.shared.isFilePackage(atPath: root) else { continue }
            if let existing = projects.first(where: {
                $0.sshHost == nil && $0.customDirectory == root
            }) {
                if destination == nil || (
                    spaceID(for: existing.id) == destinationSpace && selectedSpaceID == destinationSpace
                ) {
                    selectedProjectID = existing.id
                }
                continue
            }
            let project = Project(customDirectory: root, layout: dockLayout)
            let select = destination == nil || selectedSpaceID == destinationSpace
            insert(project, in: destinationSpace, select: select)
        }
    }

    func acceptsDockDestination(_ destination: (workspaceID: UUID, groupID: UUID)) -> Bool {
        guard !isClosed else { return false }
        let workspace = activeTabWorkspace
        let groups = workspace.dock.root
        return workspace.id == destination.workspaceID && groups.group(id: destination.groupID) != nil
            && !workspace.dock.hiddenGroupIDs(in: groups).contains(destination.groupID)
    }

    /// Finder and the Open File picker reuse a Mac buffer in this window;
    /// new files belong to the active tab workspace, never to their parent folder.
    @discardableResult
    func openExternalLocalItems(
        _ urls: [URL], destination: (workspaceID: UUID, groupID: UUID)? = nil
    ) -> [URL] {
        guard !isClosed else { return urls }
        if let destination, !acceptsDockDestination(destination) { return urls }
        typealias Item = (url: URL, path: String, resolved: String, isDirectory: Bool)
        var items: [Item] = []
        var rejected: [URL] = []
        for url in urls {
            guard url.isFileURL, url.host == nil || url.host == "localhost" else {
                rejected.append(url)
                continue
            }
            let path = url.standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                  !NSWorkspace.shared.isFilePackage(atPath: path)
            else {
                rejected.append(url)
                continue
            }
            if isDirectory.boolValue &&
                (!FileManager.default.isReadableFile(atPath: path)
                 || !FileManager.default.isExecutableFile(atPath: path)) {
                rejected.append(url)
                continue
            }
            items.append((
                url: url, path: path, resolved: Self.resolvedLocalPath(path),
                isDirectory: isDirectory.boolValue
            ))
        }

        let originalWorkspace = activeTabWorkspace
        let addedFolders = items.filter(\.isDirectory).map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        let scopesFolders = destination != nil || items.contains { !$0.isDirectory }
        addLocalFolders(addedFolders, toSpace: scopesFolders ? selectedSpaceID : nil)
        let target = if originalWorkspace === windowTabs, destination == nil, !addedFolders.isEmpty {
            activeTabWorkspace
        } else {
            originalWorkspace
        }

        for item in items where !item.isDirectory {
            if let (owner, file) = localFileOwner(matching: { $0 == item.resolved }) {
                activateTabWorkspace(owner)
                owner.openLocalFile(file.path)
                continue
            }

            let fileType = (try? FileManager.default.attributesOfItem(atPath: item.resolved))?[.type]
                as? FileAttributeType
            guard fileType == .typeRegular, FileManager.default.isReadableFile(atPath: item.path) else {
                rejected.append(item.url)
                continue
            }
            activateTabWorkspace(target)
            target.openLocalFile(item.path, inGroup: destination?.groupID)
        }
        return rejected
    }

    func localFileOwner(matching matches: (String) -> Bool) -> (TabWorkspace, FileTab)? {
        for workspace in tabWorkspaces {
            for tab in workspace.tabs {
                guard case .file(let file) = tab.content, file.workspaceIdentity == nil,
                      matches(Self.resolvedLocalPath(file.path)) else { continue }
                return (workspace, file)
            }
        }
        return nil
    }

    private static func resolvedLocalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func chooseFolders() {
        guard let receivingWindow = window else { return }
        let space = selectedSpaceID
        WorkspaceNativeDialogs.chooseFolders(in: receivingWindow) { [weak self, weak receivingWindow] urls in
            guard let self, let receivingWindow, self.window === receivingWindow,
                  self.selectedSpaceID == space else { return }
            self.addLocalFolders(urls)
        }
    }

    func chooseFiles(inGroup destination: (workspaceID: UUID, groupID: UUID)? = nil) {
        guard let receivingWindow = window else { return }
        let originalWorkspace = activeTabWorkspace
        let originalSpace = selectedSpaceID
        if let destination, !acceptsDockDestination(destination) { return }
        WorkspaceNativeDialogs.chooseFiles(in: receivingWindow) { [weak self, weak receivingWindow, weak originalWorkspace] urls in
            guard let self, let receivingWindow, self.window === receivingWindow,
                  let originalWorkspace, self.activeTabWorkspace === originalWorkspace,
                  self.selectedSpaceID == originalSpace else { return }
            application.openExternalFiles(urls, preferred: self, destination: destination)
        }
    }

    /// The SSH picker and Git worktree menu add one remote item per action.
    func addSSHItem(
        host: String, path: String, toSpace destination: UUID? = nil,
        isCurrentTarget: @MainActor () -> Bool
    ) async throws {
        let initialSpace = selectedSpaceID
        let initialProject = selectedProjectID
        let destinationSpace = destination ?? initialSpace
        guard !isClosed, space(withID: destinationSpace) != nil,
              destination == nil || isCurrentTarget() else { return }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SSHHostWorkspaces.validHost(host) else {
            throw SSHItemError.invalidHost
        }
        let path = SSHHostWorkspaces.normalizedPath(path)
        guard path.hasPrefix("/") else { throw SSHItemError.invalidPath }
        let backend = SSHHostWorkspaces.backend(for: host)
        guard let stat = try await backend.stat(path: path),
              stat.isDirectory || stat.isRegular
        else { throw SSHItemError.notFound(path) }
        guard isCurrentTarget(), !isClosed, space(withID: destinationSpace) != nil,
              destination != nil || selectedSpaceID == destinationSpace else { return }
        let root = stat.isDirectory ? path : (path as NSString).deletingLastPathComponent
        let file = stat.isDirectory ? nil : path
        let select = destination == nil || (
            initialSpace == destinationSpace && selectedSpaceID == destinationSpace
                && selectedProjectID == initialProject
        )
        if let existing = projects.first(where: {
            $0.sshHost == host && $0.customDirectory == root
                && $0.pinnedFile == file
        }) {
            if select && (destination == nil || spaceID(for: existing.id) == destinationSpace) {
                selectedProjectID = existing.id
            }
            return
        }
        let project = Project(customDirectory: root, sshHost: host, pinnedFile: file, layout: dockLayout)
        if let file { project.openFile(file) }
        insert(project, in: destinationSpace, select: select)
    }

    private enum SSHItemError: LocalizedError {
        case invalidHost
        case invalidPath
        case notFound(String)

        var errorDescription: String? {
            switch self {
            case .invalidHost: String(localized: "Enter an SSH host from ~/.ssh/config.", table: "Terminal")
            case .invalidPath: String(localized: "Enter an absolute remote directory or file path.", table: "Terminal")
            case .notFound(let path): String(localized: "Remote file or folder not found: \(path)", table: "Terminal")
            }
        }
    }

    func chooseSSHItems() {
        guard let window, !isClosed, !isSSHFolderPickerVisible else { return }
        cancelDockToolFocusRequest()
        sshPickerWindow = window
        sshPickerSpaceID = selectedSpaceID
        sshPickerContentID = activeTabWorkspace.focusedContent?.id
        if NSApp.isActive, window.isKeyWindow,
           let responder = window.firstResponder,
           isStableWorkspaceResponder(responder), ownsActiveResponder(responder) {
            sshPickerPreviousResponder = responder
        } else if commandPaletteWindow === window,
                  let responder = commandPalettePreviousResponder,
                  ownsActiveResponder(responder) {
            // A palette command can open this picker before the palette disappears.
            sshPickerPreviousResponder = responder
        } else {
            sshPickerPreviousResponder = nil
        }
        tabSwitcher.cancel()
        isSSHFolderPickerVisible = true
    }

    func dismissSSHFolderPicker() {
        isSSHFolderPickerVisible = false
    }

    /// The overlay calls this after its input has left the responder chain.
    func restoreFocusAfterSSHFolderPicker() {
        let window = sshPickerWindow
        let responder = sshPickerPreviousResponder
        let contentID = sshPickerContentID
        sshPickerWindow = nil
        sshPickerPreviousResponder = nil
        sshPickerContentID = nil
        sshPickerSpaceID = nil
        restoreDisplacedWorkspaceFocus(in: window, responder: responder, contentID: contentID)
    }

    func addSSHFolderFromPicker(host: String, path: String) {
        guard isSSHFolderPickerVisible, let receivingWindow = window else { return }
        let space = sshPickerSpaceID
        isSSHFolderPickerVisible = false
        guard selectedSpaceID == space else { return }
        Task { [weak self, weak receivingWindow] in
            guard let self, let receivingWindow else { return }
            let isCurrent: @MainActor () -> Bool = { [weak self, weak receivingWindow] in
                guard let self, let receivingWindow else { return false }
                return !self.isClosed && self.window === receivingWindow && self.selectedSpaceID == space
            }
            do {
                try await self.addSSHItem(
                    host: host, path: path, isCurrentTarget: isCurrent
                )
            } catch {
                if isCurrent() {
                    WorkspaceNativeDialogs.showError(error, in: receivingWindow)
                }
            }
        }
    }

    private func insert(_ project: Project, in space: UUID, select: Bool) {
        if let draft = spaceDraft, draft.id == space { commitSpaceDraft(draft) }
        if space != defaultSpaceID { projectSpaces[project.id] = space }
        if let selectedProjectID, spaceID(for: selectedProjectID) == space,
           let index = projects.firstIndex(where: { $0.id == selectedProjectID }) {
            projects.insert(project, at: index + 1)
        } else {
            projects.append(project)
        }
        if select { selectedProjectID = project.id }
    }

    /// Called as soon as SwiftUI gives this manager an AppKit window. A
    /// launch-time Finder request may have been queued before that happened.
    func attach(to window: NSWindow) {
        guard !didCloseWindow else { return }
        application.register(self)
        if self.window !== window {
            // Keep native geometry and our workspace state, not a full-size window screenshot.
            window.disableSnapshotRestoration()
            windowCloseObservation = NotificationCenter.default
                .publisher(for: NSWindow.willCloseNotification, object: window)
                .sink { [weak self] _ in self?.windowClosed() }
            fullScreenObservation = Publishers.Merge(
                NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification, object: window),
                NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification, object: window)
            ).sink { [weak self, weak window] _ in
                guard let window else { return }
                self?.isFullScreen = window.styleMask.contains(.fullScreen)
            }
        }
        self.window = window
        isFullScreen = window.styleMask.contains(.fullScreen)
        dialogs.attach(to: window)
        application.didAttach(self)
    }

    private func bind(_ project: Project) {
        bindTabWorkspace(project)
        project.fileTree.onError = { [weak self, weak project] title, detail in
            guard let self, let project, !self.isClosed,
                  self.projects.contains(where: { $0 === project }),
                  let window = self.attachedWindow, window.isVisible else { return }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            self.dialogs.inform(title, detail, isCurrent: { [weak self, weak project, weak window] in
                guard let self, let project, let window, self.attachedWindow === window else { return false }
                return self.projects.contains { $0 === project }
            })
        }
    }

    private func bindTabWorkspace(_ workspace: TabWorkspace) {
        workspace.settingsSpaceName = { [weak application] target in
            application?.spaceOwner(for: target)?.space(withID: target.space)?.displayName
        }
        workspace.onSnapshotChange = { [weak self] in
            self?.tabSwitcher.reconcile()
            self?.requestSave()
        }
        workspace.onClosedTab = { [weak self] tab in
            guard let self, !self.isClosed else { return }
            self.rememberClosed(.tab(tab))
        }
        workspace.onPresentationWindow = { [weak self] in self?.attachedWindow }
        workspace.dock.onActiveItemChange = { [weak self, weak workspace] previous, current in
            guard let self, let workspace else { return }
            if let request = self.dockToolFocusRequest,
               request.workspaceID == workspace.id, request.item != current {
                self.cancelDockToolFocusRequest()
            }
            self.tabSwitcher.reconcile()
            guard !self.openingFilesAfterExplicitReveal, let project = workspace as? Project else { return }
            self.autoRevealActiveFile(in: project, previous: previous)
        }
    }

    /// A changed active editor selects its matching Files row without changing input focus.
    func autoRevealActiveFile(in project: Project, previous: DockItem? = nil) {
        guard !isClosed, selectedProject === project,
              project.dock.isMemberVisible(.files) else { return }
        let context = project.panelContext
        guard project.fileTree.syncedTarget(for: context) != nil,
              project.fileTree.renamingPath == nil, project.fileTree.draft == nil
        else { return }
        let file: FileTab
        let returningToFiles: UUID?
        if case .file(let active)? = project.focusedContent {
            file = active
            returningToFiles = nil
        } else if project.dock.isMemberActive(.files),
                  let id = previous?.contentTabID,
                  case .file(let active)? = project.tabs.first(where: { $0.id == id })?.content {
            file = active
            returningToFiles = id
        } else { return }
        guard file.workspaceIdentity == context.identity.workspace else { return }
        let path = file.path
        let revision = context.connectionRevision
        Task { [weak self, weak project] in
            guard let self, let project else { return }
            _ = await project.fileTree.revealFile(
                path, automatically: true, displayed: (project.displayedFilePaths, context)
            ) {
                guard !self.isClosed, self.selectedProject === project, file.path == path,
                      project.dock.isMemberVisible(.files) else { return false }
                let current = project.panelContext
                guard current.identity == context.identity,
                      current.connectionRevision == revision,
                      project.fileTree.syncedTarget(for: current) != nil,
                      project.fileTree.renamingPath == nil, project.fileTree.draft == nil
                else { return false }
                if let returningToFiles {
                    return project.dock.isMemberActive(.files)
                        && project.selectedTabID == returningToFiles
                }
                guard case .file(let active)? = project.focusedContent else { return false }
                return active === file
            }
        }
    }

    func autoSaveEditedTabs() {
        for workspace in tabWorkspaces {
            for tab in workspace.tabs { tab.content.autoSaveOnFocusLoss() }
        }
    }

    func windowResignedKey() {
        activeTabWorkspace.dock.clearContextTarget()
        autoSaveEditedTabs()
    }

    private func canStartProjectRemoval(_ project: Project) -> Bool {
        !isClosed && projects.contains { $0 === project } && !project.isClosingPanels
            && !project.tabs.contains { $0.content.isClosing }
    }

    private func editsNeedingSave(in projects: [TabWorkspace]) -> [PaneContent] {
        projects.flatMap { $0.tabs.map(\.content).filter(\.hasUnresolvedSave) }
    }

    private func saveBeforeRemovingProjects(
        _ targets: [Project], edits: [PaneContent], isCurrent: () -> Bool
    ) async -> Bool {
        defer { edits.forEach { $0.suspendAutoSaveForClose(false) } }
        for content in edits {
            guard isCurrent() else { return false }
            await content.save()
            guard !content.hasUnresolvedSave else { return false }
        }
        // A newer draft in any tab, including one skipped before an awaited save, must survive.
        return isCurrent() && editsNeedingSave(in: targets).isEmpty
    }

    func close(_ project: Project) { closeProjects([project]) }

    func closeProjects(_ targets: [Project]) {
        guard !targets.isEmpty, targets.allSatisfy(canStartProjectRemoval) else { return }
        let edits = editsNeedingSave(in: targets)
        func finish(_ owner: WorkspaceWindowModel) {
            for project in targets {
                if let closed = owner.closedProject(project) { owner.rememberClosed(.project(closed)) }
            }
            owner.removeProjects(targets)
        }
        guard !edits.isEmpty else { finish(self); return }
        edits.forEach { $0.suspendAutoSaveForClose(true) }
        Task { [weak self] in
            guard let self else {
                edits.forEach { $0.suspendAutoSaveForClose(false) }
                return
            }
            guard await saveBeforeRemovingProjects(targets, edits: edits, isCurrent: {
                !self.isClosed && targets.allSatisfy { target in self.projects.contains { $0 === target } }
            }), targets.allSatisfy(canStartProjectRemoval), editsNeedingSave(in: targets).isEmpty else { return }
            finish(self)
        }
    }

    private func removeProjects(_ targets: [Project]) {
        guard !targets.isEmpty else { return }
        let removed = Set(targets.map(\.id))
        let visible = displayedProjects
        let previousIndex = visible.firstIndex { $0.id == selectedProjectID }
        projects.removeAll { removed.contains($0.id) }
        for project in targets { project.terminateAll() }
        if let selectedProjectID, removed.contains(selectedProjectID) {
            if let previousIndex {
                self.selectedProjectID = visible.dropFirst(previousIndex + 1).first { !removed.contains($0.id) }?.id
                    ?? visible.prefix(previousIndex).last { !removed.contains($0.id) }?.id
            } else {
                self.selectedProjectID = visible.first { !removed.contains($0.id) }?.id
            }
        }
        for index in spaces.indices {
            if let selection = spaces[index].selectedProjectID, removed.contains(selection) {
                spaces[index].selectedProjectID = nil
            }
        }
    }

    func selectAdjacentSpace(backward: Bool, spacesEnabled: Bool = AppSettings.shared.spacesEnabled) {
        guard spacesEnabled, spaces.count > 1,
              let current = spaces.firstIndex(where: { $0.id == selectedSpaceID }) else { return }
        let step = backward ? -1 : 1
        selectSpace(spaces[(current + step + spaces.count) % spaces.count].id)
    }

    func selectSpace(_ id: UUID) {
        guard id != selectedSpaceID, let space = spaces.first(where: { $0.id == id }) else { return }
        selectedSpaceID = id
        let visible = activeSpaceProjects
        selectedProjectID = visible.first { $0.id == space.selectedProjectID }?.id ?? visible.first?.id
        requestSave()
    }

    func addSpaceForSettings() -> WorkspaceApplication.SpaceSettingsTarget? {
        guard !isClosed else { return nil }
        if let spaceDraft { return .init(window: settingsIdentity, space: spaceDraft.id) }
        let dogs = Space.Dog.allCases
        let dog = dogs.first { dog in
            !spaces.contains { $0.icon == dog.rawValue || $0.displayName == dog.name }
        } ?? dogs[spaces.count % dogs.count]
        let draft = Space(id: UUID(), name: dog.name, icon: dog.rawValue)
        spaceDraft = draft
        return .init(window: settingsIdentity, space: draft.id)
    }

    /// Settings can edit the provisional Space; navigation and snapshots see only committed spaces.
    func space(withID id: UUID) -> Space? {
        if spaceDraft?.id == id { return spaceDraft }
        return spaces.first { $0.id == id }
    }

    @discardableResult
    func discardSpaceDraft(_ id: UUID) -> Bool {
        guard spaceDraft?.id == id else { return false }
        spaceDraft = nil
        application.forgetSpaceSettings(.init(window: settingsIdentity, space: id))
        return true
    }

    private func commitSpaceDraft(_ edited: Space) {
        spaceDraft = nil
        spaces.append(edited)
    }

    func updateSpace(_ id: UUID, name: String? = nil, icon: String? = nil) {
        guard !isClosed, let current = space(withID: id) else { return }
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? current.name
        let checkedIcon = icon == nil ? current.icon : icon.flatMap(Space.validatedIcon)
        guard !name.isEmpty || current.name.isEmpty, let icon = checkedIcon,
              current.name != name || current.icon != icon else { return }
        var edited = current
        edited.name = name
        edited.icon = icon
        if let index = spaces.firstIndex(where: { $0.id == id }) { spaces[index] = edited }
        else { commitSpaceDraft(edited) }
        requestSave()
    }

    @discardableResult
    func moveSpace(_ id: UUID, to targetID: UUID) -> Bool {
        guard !isClosed, id != targetID, let source = spaces.firstIndex(where: { $0.id == id }),
              let target = spaces.firstIndex(where: { $0.id == targetID }) else { return false }
        let space = spaces.remove(at: source)
        spaces.insert(space, at: target)
        requestSave()
        return true
    }

    func canRemoveSpace(_ id: UUID) -> Bool {
        !isClosed && id != defaultSpaceID && spaces.contains { $0.id == id }
    }

    /// Close the entire captured group only after all of its projects can be removed.
    /// Project removal does not remove directories or files on disk.
    @discardableResult
    func removeSpace(_ id: UUID) async -> Bool {
        guard canRemoveSpace(id) else { return false }
        let targets = projects(inSpace: id)
        guard targets.allSatisfy({ canStartProjectRemoval($0) }) else { return false }
        let targetIDs = Set(targets.map(\.id))
        func hasSameTargets() -> Bool {
            canRemoveSpace(id) && Set(projects(inSpace: id).map(\.id)) == targetIDs
        }
        let edits = editsNeedingSave(in: targets)
        if !edits.isEmpty {
            edits.forEach { $0.suspendAutoSaveForClose(true) }
            guard await saveBeforeRemovingProjects(targets, edits: edits, isCurrent: hasSameTargets) else {
                return false
            }
        }
        guard hasSameTargets(), targets.allSatisfy({ canStartProjectRemoval($0) }),
              editsNeedingSave(in: targets).isEmpty else { return false }
        if let index = spaces.firstIndex(where: { $0.id == id }) {
            rememberClosed(.space(ClosedSpace(space: spaces[index], position: index,
                                              wasSelected: selectedSpaceID == id,
                                              projects: projects(inSpace: id).compactMap { closedProject($0) })))
        }
        if selectedSpaceID == id { selectSpace(defaultSpaceID) }
        removeProjects(targets)
        spaces.removeAll { $0.id == id }
        application.forgetSpaceSettings(.init(window: settingsIdentity, space: id))
        requestSave()
        return true
    }

    func moveProject(_ projectID: UUID, toSpace destination: UUID) {
        guard projects.contains(where: { $0.id == projectID }),
              spaces.contains(where: { $0.id == destination }),
              spaceID(for: projectID) != destination else { return }
        projectSpaces[projectID] = destination
        if selectedProjectID == projectID {
            // Explicitly moving the current project follows it, not a different repository.
            selectedSpaceID = destination
            if let index = spaces.firstIndex(where: { $0.id == destination }) {
                spaces[index].selectedProjectID = projectID
            }
        }
        requestSave()
    }

    /// Moves a dragged project across `targetID`: after it when moving down,
    /// or before it when moving up. Selection continues to follow its project ID.
    @discardableResult
    func moveProject(_ draggedID: UUID, to targetID: UUID, inSpace space: UUID? = nil) -> Bool {
        let space = space ?? selectedSpaceID
        guard !isClosed, draggedID != targetID, spaces.contains(where: { $0.id == space }) else { return false }
        let slots = projects.indices.filter { spaceID(for: projects[$0].id) == space }
        let ordered = slots.map { projects[$0] }
        guard let target = ordered.firstIndex(where: { $0.id == targetID }),
              let reordered = Self.projectsMoving(draggedID, to: target, in: ordered) else { return false }

        var updated = projects
        for (index, item) in zip(slots, reordered) { updated[index] = item }
        projects = updated
        return true
    }

    func moveDisplayedProject(_ source: UUID, to target: UUID) {
        if AppSettings.shared.spacesEnabled {
            moveProject(source, to: target)
        } else if !isClosed, let slot = projects.firstIndex(where: { $0.id == target }),
                  let reordered = Self.projectsMoving(source, to: slot, in: projects) {
            projects = reordered
        }
    }

    static func projectsMoving(_ source: UUID, to slot: Int, in projects: [Project]) -> [Project]? {
        guard projects.indices.contains(slot),
              let index = projects.firstIndex(where: { $0.id == source }), index != slot else { return nil }
        var reordered = projects
        let moved = reordered.remove(at: index)
        reordered.insert(moved, at: slot)
        return reordered
    }

    func selectProject(id: UUID) {
        guard projects.contains(where: { $0.id == id }) else { return }
        selectedProjectID = id
    }

    func activateProjectSelection(id: UUID) {
        guard let project = displayedProjects.first(where: { $0.id == id }) else { return }
        if selectedProjectID == id {
            if AppSettings.shared.filesToggleCurrentProjectOnRepeat {
                project.filesRootExpanded = project.filesRootExpanded != true
            }
        } else {
            selectProject(id: id)
        }
    }

    func selectNextProject(inActiveSpace: Bool = true) {
        shiftProjectSelection(by: 1, inActiveSpace: inActiveSpace)
    }

    func selectPreviousProject(inActiveSpace: Bool = true) {
        shiftProjectSelection(by: -1, inActiveSpace: inActiveSpace)
    }

    private func shiftProjectSelection(by offset: Int, inActiveSpace: Bool) {
        let projects = inActiveSpace ? activeSpaceProjects : self.projects
        guard !projects.isEmpty,
              let current = projects.firstIndex(where: { $0.id == selectedProjectID })
        else { return }
        let next = (current + offset + projects.count) % projects.count
        selectedProjectID = projects[next].id
    }

    // MARK: - Sessions

    func newSession(inGroup groupID: UUID? = nil) {
        guard !isClosed else { return }
        activeTabWorkspace.newSession(inGroup: groupID)
    }

    func newBrowserTab(initialURL: String? = nil, inGroup groupID: UUID? = nil) {
        guard !isClosed else { return }
        activeTabWorkspace.newBrowserTab(
            initialURL: initialURL,
            initialFocus: initialURL == nil ? .addressBar : .webContent,
            inGroup: groupID
        )
    }

    /// Brings `session` to the foreground: selects its project and tab, then
    /// activates it. Backs the command palette's session switcher; a no-op
    /// if the session is no longer open anywhere.
    func revealSession(_ session: TerminalSession) {
        for workspace in tabWorkspaces {
            for tab in workspace.tabs {
                guard tab.content.id == session.id else { continue }
                activateTabWorkspace(workspace)
                workspace.selectTab(tab.id)
                return
            }
        }
    }

    /// Clears the terminal in the focused pane. No-op while another content
    /// kind is focused, so ⌘K never wipes an off-screen terminal.
    func clearActiveTerminal() {
        if case .session(let session)? = activeTabWorkspace.focusedContent {
            session.clear()
        }
    }

    /// Whether ⌘K has a terminal on screen to act on right now.
    var canClearActiveTerminal: Bool {
        if case .session? = activeTabWorkspace.focusedContent { return true }
        return false
    }

    /// Prefer the displayed Diff, then the current project's most recently used Diff.
    /// A File menu command must remain available while another pane has focus.
    var diffLayoutTarget: DiffTab? {
        guard let project = selectedProject else { return nil }
        let preferred = project.dock.isMemberActive(.git) ? project.selectedTab : project.focusedTab
        return project.recentTabTarget(preferring: preferred) { tab in
            guard case .diff(let diff) = tab.content,
                  diff.workspaceIdentity == project.workspaceIdentity,
                  diff.canChangeLayout else { return nil }
            return diff
        }
    }

    func toggleDiffLayout() {
        guard let diff = diffLayoutTarget else { return }
        diff.setDiffStyle(diff.preferences.diffStyle.otherLayout)
    }

    /// Find follows the active Dock item even while its widget owns keyboard focus.
    func showFind() {
        guard canFind else { return }
        if let focusedDelimitedTable {
            focusedDelimitedTable.presentFind()
            return
        }
        if let focusedHTMLPreview {
            focusedHTMLPreview.presentFind()
            return
        }
        if let focusedMarkdownFind {
            focusedMarkdownFind.present()
            return
        }
        if let focusedXLSX {
            focusedXLSX.setFindActive(true)
            focusedXLSX.presentFind()
            return
        }
        if let focusedPDF {
            focusedPDF.presentFind()
            return
        }
        switch activeTabWorkspace.focusedContent {
        case .session(let session): session.find.present()
        case .diff(let diff) where !diff.showsVersionPreview: diff.nativeSurface?.presentFind()
        case .file, .diff: focusedRenderedFile?.textFind.present()
        case .browser, .settings, .plugins, .none: break
        }
    }

    /// Find uses the active pane's text, terminal or read-only preview surface.
    var canFind: Bool {
        guard !isClosed, !isCommandPaletteVisible, attachedWindow?.attachedSheet == nil else { return false }
        if focusedXLSX != nil || focusedPDF != nil { return true }
        if focusedPreviewFile != nil {
            return focusedDelimitedTable != nil || focusedHTMLPreview != nil || focusedMarkdownFind != nil
        }
        switch activeTabWorkspace.focusedContent {
        case .session: return true
        case .diff(let diff) where !diff.showsVersionPreview: return diff.canPresentNativeContent
        case .file, .diff:
            guard let file = focusedRenderedFile, case .text = file.content else { return false }
            return activeTabWorkspace.dock.activeMember?.tabID != nil
        case .browser, .settings, .plugins, .none: return false
        }
    }

    private var focusedRenderedFile: FileTab? {
        switch activeTabWorkspace.focusedContent {
        case .file(let file): return file
        case .diff(let diff) where diff.showsVersionPreview: return diff.focusedVersionFile
        default: return nil
        }
    }

    private var focusedXLSX: XLSXDataPreview? {
        guard !isClosed, !isCommandPaletteVisible, !isSSHFolderPickerVisible,
              let window = attachedWindow, window.isKeyWindow, window.attachedSheet == nil,
              let file = focusedRenderedFile,
              let data = file.xlsxDataPreview, data.sheet != nil, let grid = data.grid,
              grid.window === window, grid.available else { return nil }
        return data
    }

    var showsWorksheetCSVExport: Bool {
        guard case .file(let file)? = activeTabWorkspace.focusedContent else { return false }
        return file.xlsxDataPreview != nil
    }

    var canExportWorksheetCSV: Bool { focusedXLSX?.isExportingCSV == false }

    func exportWorksheetCSV() {
        guard let data = focusedXLSX, let window = attachedWindow,
              case .file(let file)? = activeTabWorkspace.focusedContent else { return }
        data.runCSVExport { [weak self, weak file, weak data, weak window] in
            guard let self, let file, let data, let window else { return }
            @MainActor func ownsSelection() -> Bool {
                guard self.attachedWindow === window, case .file(let active)? = self.activeTabWorkspace.focusedContent else {
                    return false
                }
                return file === active && file.xlsxDataPreview === data
            }
            do {
                let request = try await file.worksheetCSVExportRequest(for: data)
                guard ownsSelection(), window.attachedSheet == nil,
                      let destination = try await request.chooseDestination(in: window),
                      ownsSelection(), request.isCurrent() else { return }
                let source = request.source
                try await LocalWorkspaceBackend.shared.writeNewFile(to: destination, data: request.csv.bytes) {
                    try LocalWorkspaceBackend.validateExportSource(source)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, ownsSelection() { XLSXCSVExportRequest.showError(error, in: window) }
            }
        }
    }

    private var focusedPDF: PDFDocumentPreview? {
        guard !isClosed, !isCommandPaletteVisible, !isSSHFolderPickerVisible,
              let window = attachedWindow, window.isKeyWindow, window.attachedSheet == nil,
              let file = focusedRenderedFile,
              let preview = file.pdfPreview, preview.pageCount > 0, let view = preview.view,
              view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        return preview
    }

    private var focusedPreviewFile: FileTab? {
        if case .diff(let diff)? = activeTabWorkspace.focusedContent, diff.showsVersionPreview {
            guard let file = diff.focusedVersionFile, file.canPreviewFile else { return nil }
            return file
        }
        let project = activeTabWorkspace
        guard let tab = project.focusedTab,
              case .file(let file) = tab.content, file.canPreviewFile,
              let item = project.dock.activeMember,
              item == .filePreview(tab.id) || (item == .tab(tab.id) && file.showsFilePreview) else { return nil }
        return file
    }

    private var focusedDelimitedTable: DelimitedTableControls? {
        guard let file = focusedPreviewFile, file.previewKind == .delimited else { return nil }
        return file.delimitedTable
    }

    private var focusedHTMLPreview: HTMLPreview? {
        guard let file = focusedPreviewFile, file.previewKind == .html,
              let preview = file.htmlPreview, !preview.failed else { return nil }
        return preview
    }

    private var focusedMarkdownFind: MarkdownReaderFind? {
        guard let file = focusedPreviewFile, file.previewKind == .markdown,
              file.currentMarkdownSnapshot != nil, let find = file.markdownFind,
              let window = attachedWindow, find.window === window else { return nil }
        return find
    }

    var focusedFontRole: FontSizeRole? {
        let project = activeTabWorkspace
        guard !isClosed, !isCommandPaletteVisible, attachedWindow?.attachedSheet == nil,
              let item = project.dock.activeMember else { return nil }
        switch item {
        case .files, .git: return .panel
        case .composition, .workspaceBlank: return nil
        case .tab, .filePreview:
            switch project.focusedContent {
            case .session: return .terminal
            case .diff(let diff) where !diff.showsVersionPreview: return .editor
            case .file, .diff:
                if focusedXLSX != nil { return .table }
                if let preview = focusedPreviewFile {
                    switch preview.previewKind {
                    case .delimited: return .table
                    case .markdown: return .reader
                    case .html, .svg, .none: return nil
                    }
                }
                if let file = focusedRenderedFile, case .text = file.content { return .editor }
                return nil
            case .plugins: return .panel
            case .settings, .browser, .none: return nil
            }
        }
    }

    private var focusedZoomWebView: WKWebView? {
        guard !isClosed, !isCommandPaletteVisible, attachedWindow?.attachedSheet == nil else { return nil }
        if let preview = focusedHTMLPreview { return preview.webView }
        return selectedBrowser?.webView
    }

    private var focusedGraphicZoomView: PreviewScrollView? {
        guard !isClosed, !isCommandPaletteVisible, attachedWindow?.attachedSheet == nil,
              let file = focusedRenderedFile,
              let view = file.graphicViewport, let window = attachedWindow,
              view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        if case .image = file.content { return view }
        return focusedPreviewFile?.previewKind == .svg ? view : nil
    }

    private var focusedAnnotationZoomView: ImageAnnotationViewport? {
        guard !isClosed, !isCommandPaletteVisible, let window = attachedWindow, window.attachedSheet == nil,
              case .file(let file)? = activeTabWorkspace.focusedContent,
              let view = file.annotationViewport, view.canControl(in: window) else { return nil }
        return view
    }

    var canZoomContent: Bool {
        focusedFontRole != nil || focusedPDF != nil || focusedZoomWebView != nil
            || focusedGraphicZoomView != nil || focusedAnnotationZoomView != nil
    }

    func zoomContent(_ action: ContentZoomAction, settings: AppSettings = .shared) {
        if let role = focusedFontRole {
            settings.adjustFontSize(role, action: action)
        } else if let focusedPDF {
            focusedPDF.zoom(action)
        } else if let webView = focusedZoomWebView {
            webView.pageZoom = action.pageZoom(webView.pageZoom)
        } else if let view = focusedAnnotationZoomView {
            view.zoom(action)
        } else if let view = focusedGraphicZoomView {
            switch action {
            case .increase: view.zoomIn()
            case .decrease: view.zoomOut()
            case .reset: view.fit()
            }
        }
    }

    func closeActivePanelOrWindow() {
        let workspace = activeTabWorkspace
        if let item = workspace.dock.activeGroup?.selected {
            closePanel(item, in: workspace)
            return
        }
        attachedWindow?.performClose(nil)
    }

    var canCloseOtherPanels: Bool {
        let workspace = activeTabWorkspace
        guard let item = workspace.dock.activeGroup?.selected else { return false }
        return !workspace.otherTabCloseTargets(keeping: item).isEmpty
    }

    func closeOtherPanels() {
        let workspace = activeTabWorkspace
        guard let item = workspace.dock.activeGroup?.selected else { return }
        closeOtherPanels(keeping: item, in: workspace)
    }

    func closeOtherPanels(keeping item: DockItem, in workspace: TabWorkspace) {
        guard activeTabWorkspace === workspace else { return }
        closePanels(workspace.otherTabCloseTargets(keeping: item), in: workspace)
    }

    func closePanel(_ item: DockItem, in workspace: TabWorkspace) {
        guard activeTabWorkspace === workspace,
              workspace.dock.group(containing: item)?.items.contains(item) == true else { return }
        closePanels(workspace.dock.commandTargets(for: item), in: workspace)
    }

    private func closePanels(_ targets: [DockItem], in workspace: TabWorkspace) {
        workspace.closePanels(targets) { [weak self, weak workspace] in
            guard let self, let workspace else { return false }
            return !self.isClosed && self.activeTabWorkspace === workspace
        }
    }

    var canSelectAdjacentPanel: Bool { activeTabWorkspace.dock.adjacentTab(backward: false) != nil }

    func tabShortcut(for event: NSEvent, settings: AppSettings = .shared) -> ShortcutBinding? {
        guard let stroke = ShortcutBinding.keyDown(event) else { return nil }
        let dock = activeTabWorkspace.dock
        for command in [ShortcutCommand.previousTab, .nextTab] {
            if let shortcut = settings.shortcutBinding(for: command), !command.usesScopedShortcut(shortcut),
               shortcut.matches(stroke), dock.adjacentTab(backward: command == .previousTab) != nil {
                return shortcut
            }
        }
        for (index, entry) in dock.workEntries.prefix(9).enumerated() where entry.id != dock.activeWorkItem {
            guard let command = ShortcutCommand.PositionFamily.tab.command(at: index),
                  let shortcut = settings.shortcutBinding(for: command), !command.usesScopedShortcut(shortcut),
                  shortcut.matches(stroke) else { continue }
            return shortcut
        }
        return nil
    }

    func selectNextPanel() {
        activeTabWorkspace.selectNextPanel()
    }

    func selectPreviousPanel() {
        activeTabWorkspace.selectPreviousPanel()
    }

    func selectPanel(_ item: DockItem, extending change: DockWorkspaceModel.SelectionChange = .focusWork) {
        let project = activeTabWorkspace
        let requestsStackInput = item.compositionID != nil
            && (change == .focusWork || project.dock.activeGroup?.selected != item)
        project.selectPanel(item, extending: change)
        if requestsStackInput, project.dock.activeGroup?.selected == item {
            requestDockToolFocus(in: project)
        }
    }

    private var contentHistory: (any DockHistoryNavigating)? {
        guard !isClosed, !workspaceInputCovered,
              dialogs.sheet == nil, dialogs.notice == nil else { return nil }
        switch activeTabWorkspace.focusedContent {
        case .settings(let settings): return settings
        case .browser(let browser): return browser
        default: return nil
        }
    }

    func canNavigateContent(_ direction: DockHistoryDirection, settings: AppSettings = .shared) -> Bool {
        guard settings.showContentNavigation, let contentHistory else { return false }
        return direction == .back ? contentHistory.canGoBack : contentHistory.canGoForward
    }

    func navigateContent(_ direction: DockHistoryDirection, settings: AppSettings = .shared) {
        guard let contentHistory = navigableContentHistory(settings) else { return }
        switch direction {
        case .back: if contentHistory.canGoBack { contentHistory.goBack() }
        case .forward: if contentHistory.canGoForward { contentHistory.goForward() }
        }
    }

    func contentHistoryEntries(_ direction: DockHistoryDirection, settings: AppSettings = .shared) -> [DockHistoryEntry] {
        guard window?.isKeyWindow == true, let history = navigableContentHistory(settings) else { return [] }
        return history.historyEntries(direction).map { entry in
            DockHistoryEntry(title: entry.title) { [weak self, weak history] in
                guard let self, let history, window?.isKeyWindow == true,
                      navigableContentHistory(settings) === history else { return }
                entry.navigate()
            }
        }
    }

    private func navigableContentHistory(_ settings: AppSettings) -> (any DockHistoryNavigating)? {
        guard settings.showContentNavigation, window?.attachedSheet == nil else { return nil }
        return contentHistory
    }

    // MARK: - Browser

    private var selectedBrowser: BrowserTab? {
        if case .browser(let browser)? = activeTabWorkspace.focusedContent {
            return browser
        }
        return nil
    }

    var hasSelectedBrowser: Bool {
        selectedBrowser != nil
    }

    func focusBrowserAddressBar() {
        selectedBrowser?.requestAddressFocus()
    }

    func reloadSelectedBrowser() {
        selectedBrowser?.reload()
    }

    func stopSelectedBrowser() {
        selectedBrowser?.stopLoading()
    }

    func openSelectedPageInDefaultBrowser() {
        selectedBrowser?.openInDefaultBrowser()
    }

    // MARK: - Files

    func newFile() async {
        await newItemAction(isDirectory: false)?()
    }

    func newFolder() async {
        await newItemAction(isDirectory: true)?()
    }

    func newItemAction(isDirectory: Bool) -> (@MainActor () async -> Void)? {
        guard let project = selectedProject else { return nil }
        let context = project.panelContext
        let tree = project.fileTree
        let root = context.cwd
        let hasCurrentTree = tree.matchesIndexTarget(root: root, context: context)
        let directory: String
        if hasCurrentTree, project.dock.isMemberActive(.files) {
            directory = tree.selectedDirectoryPath ?? root
        } else if case .file(let file)? = project.focusedContent,
                  file.workspaceIdentity == context.identity.workspace {
            let parent = (file.path as NSString).deletingLastPathComponent
            directory = LocalPathScope.contains(parent, in: root) ? parent : root
        } else {
            directory = root
        }
        return newItemAction(isDirectory: isDirectory, in: project, directory: directory)
    }

    /// A root context menu captures its own project and directory, even when collapsed.
    func newItemAction(isDirectory: Bool, in project: Project, directory: String,
                       activatesProject: Bool = false) -> (@MainActor () async -> Void) {
        let context = project.panelContext
        let revision = context.connectionRevision
        let tree = project.fileTree
        return { [weak self] in
            guard let self, !isClosed,
                  displayedProjects.contains(where: { $0 === project }),
                  project.matchesPanelTarget(context.identity), context.connectionRevision == revision else { return }
            if activatesProject {
                selectProject(id: project.id)
                tree.clearExplicitSelection()
                tree.focusRoot()
            }
            guard selectedProjectID == project.id else { return }
            project.filesRootExpanded = true
            showPanel(.files)
            guard await tree.sync(
                root: context.cwd, backend: context.backend, scope: context.scope,
                panelIdentity: context.identity, connectionRevision: revision
            ), context.connectionRevision == revision,
                selectedProjectID == project.id, project.matchesPanelTarget(context.identity)
            else { return }
            if isDirectory {
                await tree.beginNewFolder(in: directory)
            } else {
                await tree.beginNewFile(in: directory)
            }
        }
    }

    /// Opens `path` as a file tab in the current project.
    func openFile(_ path: String, activating: Bool = true) {
        selectedProject?.openFile(path, activating: activating)
    }

    /// Opens a git diff tab in the current project.
    func openDiff(
        repoRoot: String, path: String, staged: Bool, untracked: Bool, origPath: String?,
        activating: Bool = true, intent: DocumentOpenIntent = .keep
    ) {
        selectedProject?.openDiff(
            repoRoot: repoRoot, path: path, staged: staged,
            untracked: untracked, origPath: origPath, activating: activating, intent: intent
        )
    }

    /// Opens the selected path as changed by one historical commit.
    func openCommitDiff(
        repoRoot: String,
        path: String,
        commitHash: String,
        parentHash: String?,
        status: Character,
        origPath: String?,
        activating: Bool = true, intent: DocumentOpenIntent = .keep
    ) {
        selectedProject?.openCommitDiff(
            repoRoot: repoRoot,
            path: path,
            commitHash: commitHash,
            parentHash: parentHash,
            status: status,
            origPath: origPath,
            activating: activating, intent: intent
        )
    }

    var canSaveSelectedFile: Bool { activeTabWorkspace.focusedContent?.isDirty == true }

    private var documentMenuWorkspace: TabWorkspace? {
        guard !isClosed, !isCommandPaletteVisible, !isSSHFolderPickerVisible,
              attachedWindow?.isKeyWindow == true, attachedWindow?.attachedSheet == nil else { return nil }
        return activeTabWorkspace
    }

    private var focusedDocumentMenuTab: PaneTab? { documentMenuWorkspace?.focusedTab }

    var focusedFileMenuTab: PaneTab? {
        guard let tab = focusedDocumentMenuTab, case .file = tab.content else { return nil }
        return tab
    }

    struct FileEncodingMenu {
        var current: TextFileEncoding?
        var canReopen: Bool
        var canSave: Bool
    }

    var fileEncodingMenu: FileEncodingMenu? {
        guard let content = focusedDocumentMenuTab?.content else { return nil }
        switch content {
        case .file(let file) where file.offersTextEncoding:
            let current: TextFileEncoding? = if case .text = file.content { file.fileEncoding } else { nil }
            return .init(current: current, canReopen: file.canReopenWithEncoding, canSave: file.canSaveWithEncoding)
        case .diff(let diff) where diff.offersTextEncoding:
            return .init(current: diff.hasLoadedContent ? diff.fileEncoding : nil,
                         canReopen: diff.canReopenWithEncoding, canSave: diff.canSaveWithEncoding)
        default: return nil
        }
    }

    func reopenSelectedFile(using encoding: TextFileEncoding?) {
        guard fileEncodingMenu?.canReopen == true else { return }
        switch focusedDocumentMenuTab?.content {
        case .file(let file): file.reopen(using: encoding)
        case .diff(let diff): diff.reopen(using: encoding)
        default: break
        }
    }

    func saveSelectedFile(using encoding: TextFileEncoding) {
        guard let target = focusedDocumentMenuTab, fileEncodingMenu?.canSave == true else { return }
        Task { [weak self] in
            guard self?.focusedDocumentMenuTab === target, self?.fileEncodingMenu?.canSave == true else { return }
            switch target.content {
            case .file(let file): await file.save(as: encoding)
            case .diff(let diff): await diff.save(as: encoding)
            case .session, .browser, .settings, .plugins: break
            }
        }
    }

    private var filePreviewCommandTarget: (TabWorkspace, PaneTab)? {
        guard let project = documentMenuWorkspace, !project.isClosingPanels,
              project.dock.contextTarget == nil else { return nil }
        if let displayed = project.focusedTab {
            // An explicit document or web tab must not switch some hidden file.
            // A terminal, like Files or Git, leaves the recent document eligible.
            switch displayed.content {
            case .session: break
            case .file, .diff, .browser: return (project, displayed)
            case .settings, .plugins: return nil
            }
        }
        guard let tab = project.recentTabTarget(matching: { tab in
            project.filePreviewToggle(for: tab) == nil ? nil : tab
        }) else { return nil }
        return (project, tab)
    }

    var filePreviewMenuTitle: String? {
        guard let (project, tab) = filePreviewCommandTarget,
              let toggle = project.filePreviewToggle(for: tab), toggle.canToggle else { return nil }
        return toggle.title
    }

    func toggleFilePreview() {
        guard let (project, tab) = filePreviewCommandTarget else { return }
        project.toggleFilePreview(for: tab)
    }

    private var sideBySideFilePreviewTarget: (TabWorkspace, PaneTab)? {
        guard let (project, tab) = filePreviewCommandTarget,
              project.filePreviewToggle(for: tab)?.canShowSideBySide == true else { return nil }
        return (project, tab)
    }

    var canShowFilePreviewSideBySide: Bool { sideBySideFilePreviewTarget != nil }

    func showFilePreviewSideBySide() {
        guard let (project, tab) = sideBySideFilePreviewTarget else { return }
        project.showFilePreviewSideBySide(for: tab)
    }

    /// Saves the focused pane if it holds a file or an editable diff.
    func saveSelectedFile() {
        guard let content = activeTabWorkspace.focusedContent else { return }
        Task { await content.save() }
    }

    /// Protect every open editor on this machine before mutating a directory entry.
    func renameFile(
        _ item: FileTreeModel.Item, to newName: String,
        in project: Project, target: PanelContext.Identity
    ) async -> String? {
        guard selectedProjectID == project.id, project.matchesPanelTarget(target) else { return nil }
        do {
            return try await application.withProtectedFiles(
                paths: ImageAnnotationSidecar.protectedPaths([item.path]), workspace: target.workspace
            ) {
                guard self.selectedProjectID == project.id, project.matchesPanelTarget(target) else {
                    throw CancellationError()
                }
                let newPath = await project.fileTree.rename(item, to: newName) { source, destination in
                    self.application.fileRenamed(from: source, to: destination, workspace: target.workspace)
                }
                if let newPath {
                    self.application.fileRenamed(
                        from: item.path, to: newPath, workspace: target.workspace
                    )
                }
                return newPath
            }
        } catch {
            if !(error is CancellationError) { WorkspaceNativeDialogs.showError(error, in: window) }
            return nil
        }
    }

    func performFileOperation(
        _ operation: FileTreeModel.FileOperation, paths: [String], into directory: String?,
        in project: Project, target: PanelContext.Identity
    ) async -> FileTreeModel.FileBatchResult {
        guard selectedProjectID == project.id, project.matchesPanelTarget(target) else {
            return FileTreeModel.FileBatchResult()
        }
        func perform() async -> FileTreeModel.FileBatchResult {
            guard selectedProjectID == project.id, project.matchesPanelTarget(target) else {
                return FileTreeModel.FileBatchResult()
            }
            let outcome = await project.fileTree.performFileOperation(
                operation, paths: paths, into: directory,
                isCurrentTarget: {
                    self.selectedProjectID == project.id && project.matchesPanelTarget(target)
                }
            )
            for entry in outcome.succeeded {
                switch operation {
                case .move:
                    if let destination = entry.destination {
                        application.fileRenamed(
                            from: entry.source, to: destination, workspace: target.workspace
                        )
                    }
                case .delete:
                    application.filesDeleted(paths: [entry.source], workspace: target.workspace)
                case .copy: break
                }
            }
            return outcome
        }
        if operation == .copy, target.workspace == nil { return await perform() }
        do {
            return try await application.withProtectedFiles(paths: ImageAnnotationSidecar.protectedPaths(paths), workspace: target.workspace) {
                await perform()
            }
        } catch {
            if !(error is CancellationError) { WorkspaceNativeDialogs.showError(error, in: window) }
            return FileTreeModel.FileBatchResult()
        }
    }

    private func clipboardRevision(for target: PanelContext.Identity) -> UInt64? {
        guard let workspace = target.workspace, workspace.hasPrefix("ssh:") else { return nil }
        return SSHHostWorkspaces.connectionRevision(for: String(workspace.dropFirst(4)))
    }

    func beginFileTreeDrag(
        for item: FileTreeModel.Item, in project: Project, target: PanelContext.Identity
    ) -> FileTreeDrag.Record? {
        guard selectedProjectID == project.id, project.matchesPanelTarget(target),
              let drag = project.fileTree.beginDrag(for: item),
              drag.paths.allSatisfy({ target.workspace != nil
                  || LocalPathScope.contains($0, in: project.fileTree.rootPath) })
        else { return nil }
        let source = FileTreeClipboard.Record(
            token: application.fileTransferToken, project: project.id,
            identity: String(reflecting: target), root: project.fileTree.rootPath,
            connectionRevision: clipboardRevision(for: target), paths: drag.paths, cut: false
        )
        return FileTreeDrag.Record(
            source: source, window: String(reflecting: ObjectIdentifier(self)), nonce: drag.nonce
        )
    }

    func receiveFileTreeDrop(
        _ drag: FileTreeDrag.Record, into directory: String, copy: Bool,
        in project: Project, target: PanelContext.Identity,
        onChange: @escaping () -> Void = {}
    ) -> Bool {
        guard selectedProjectID == project.id, project.matchesPanelTarget(target),
              drag.source.token == application.fileTransferToken,
              drag.window == String(reflecting: ObjectIdentifier(self)),
              drag.source.project == project.id,
              drag.source.identity == String(reflecting: target),
              drag.source.root == project.fileTree.rootPath,
              drag.source.connectionRevision == clipboardRevision(for: target),
              project.fileTree.consumeDrag(nonce: drag.nonce, paths: drag.source.paths)
        else { return false }
        performFileTreeCommand(
            .drop(drag.source.paths, into: directory, copy: copy),
            in: project, target: target, onChange: onChange
        )
        return true
    }

    func canPasteFileTree(
        in project: Project, target: PanelContext.Identity,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard selectedProjectID == project.id, project.matchesPanelTarget(target) else {
            return false
        }
        if target.workspace == nil {
            return FileTreeClipboard.canReadFiles(from: pasteboard)
        }
        return pasteboard.availableType(from: [FileTreeClipboard.type]) != nil
    }

    func showFileHistory(path: String, in project: Project, target: PanelContext.Identity, tabID: UUID? = nil) {
        guard !isClosed, selectedProject === project, project.matchesPanelTarget(target),
              attachedWindow?.isKeyWindow == true else { return }
        let context = project.panelContext
        fileHistoryRequest = FileHistoryRequest(path: path, context: context,
                                               connectionRevision: context.connectionRevision,
                                               anchor: tabID.map(FileHistoryRequest.Anchor.tab) ?? .fileRow(path))
    }

    func isCurrentFileHistory(_ request: FileHistoryRequest) -> Bool {
        guard !isClosed, fileHistoryRequest?.id == request.id, let project = selectedProject else { return false }
        guard project.matchesPanelTarget(request.context.identity),
              project.panelContext.connectionRevision == request.connectionRevision else { return false }
        if case .tab(let id) = request.anchor {
            guard let tab = project.tabs.first(where: { $0.id == id }),
                  case .file(let file) = tab.content else { return false }
            return file.path.utf8.elementsEqual(request.path.utf8)
                && file.workspaceIdentity == request.context.identity.workspace
        }
        return true
    }

    func openFileHistoryEntry(_ entry: GitFileHistory.Entry, root: String, request: FileHistoryRequest) {
        guard isCurrentFileHistory(request), let project = selectedProject else { return }
        fileHistoryRequest = nil
        project.openCommitDiff(repoRoot: root, path: entry.path, commitHash: entry.id,
                               parentHash: entry.parent, status: entry.status, origPath: entry.originalPath)
    }

    func performFileTreeCommand(
        _ command: FileTreeCommand, in project: Project, target: PanelContext.Identity,
        pasteboard: NSPasteboard = .general, onChange: @escaping () -> Void = {}
    ) {
        guard selectedProjectID == project.id, project.matchesPanelTarget(target) else { return }
        let root = project.fileTree.rootPath
        func run(
            _ operation: FileTreeModel.FileOperation, paths: [String], directory: String?,
            onFinished: @escaping (FileTreeModel.FileBatchResult) -> Void = { _ in }
        ) {
            guard !paths.isEmpty else { return }
            Task {
                let result = await performFileOperation(
                    operation, paths: paths, into: directory, in: project, target: target
                )
                if !result.succeeded.isEmpty { onChange() }
                onFinished(result)
            }
        }
        switch command {
        case .history(let path):
            showFileHistory(path: path, in: project, target: target)
        case .copy(let paths, let cut):
            guard !paths.isEmpty else { return }
            let local = target.workspace == nil
            if local {
                let physicalRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
                let valid = paths.allSatisfy { path in
                    let url = URL(fileURLWithPath: path).standardizedFileURL
                    guard path == url.path, path != root,
                          LocalPathScope.contains(path, in: root),
                          LocalPathScope.contains(
                            url.deletingLastPathComponent().resolvingSymlinksInPath().path,
                            in: physicalRoot
                          ),
                          let identity = LocalFileIdentity.read(path) else { return false }
                    let kind = identity.mode & UInt16(S_IFMT)
                    return kind == UInt16(S_IFREG) || kind == UInt16(S_IFDIR)
                        || kind == UInt16(S_IFLNK)
                }
                guard valid else {
                    fileCommandError(String(
                        localized: "Could not copy files to the clipboard.", table: "Sidebar"
                    ))
                    return
                }
            }
            let record = FileTreeClipboard.Record(
                token: UUID(), project: project.id,
                identity: String(reflecting: target), root: root,
                connectionRevision: clipboardRevision(for: target), paths: paths, cut: cut
            )
            guard FileTreeClipboard.write(record, local: local, to: pasteboard) else {
                fileCommandError(String(localized: "Could not copy files to the clipboard.", table: "Sidebar"))
                return
            }
            application.rememberFileClipboard(record, local: local, pasteboard: pasteboard)

        case .paste(let directory, let explicitMove):
            if target.workspace == nil {
                pasteLocalFiles(
                    into: directory, explicitMove: explicitMove, in: project, target: target,
                    pasteboard: pasteboard, onChange: onChange
                )
                return
            }
            guard !explicitMove, let record = FileTreeClipboard.read(from: pasteboard),
                  application.trustedFileClipboard(record, pasteboard: pasteboard),
                  record.project == project.id, record.root == root,
                  record.identity == String(reflecting: target),
                  record.connectionRevision == clipboardRevision(for: target) else {
                fileCommandError(String(
                    localized: "Remote files require the original project and active connection.",
                    table: "Sidebar"
                ))
                return
            }
            let version = pasteboard.changeCount
            run(record.cut ? .move : .copy, paths: record.paths, directory: directory) { result in
                guard record.cut, !result.succeeded.isEmpty,
                      pasteboard.changeCount == version,
                      FileTreeClipboard.read(from: pasteboard) == record else { return }
                let remaining = record.paths.filter { path in
                    !result.succeeded.contains { LocalPathScope.contains(path, in: $0.source) }
                }
                if remaining.isEmpty {
                    pasteboard.declareTypes([.string], owner: nil)
                    pasteboard.setString(record.paths.joined(separator: "\n"), forType: .string)
                } else {
                    let pending = FileTreeClipboard.Record(
                        token: record.token, project: record.project, identity: record.identity,
                        root: record.root, connectionRevision: record.connectionRevision,
                        paths: remaining, cut: true
                    )
                    if FileTreeClipboard.write(pending, to: pasteboard) {
                        self.application.rememberFileClipboard(
                            pending, local: false, pasteboard: pasteboard
                        )
                    }
                }
            }

        case .drop(let paths, let directory, let copy):
            run(copy ? .copy : .move, paths: paths, directory: directory)

        case .delete(let paths):
            guard !paths.isEmpty else { return }
            guard let workspace = target.workspace else {
                run(.delete, paths: paths, directory: nil)
                return
            }
            guard let window else { return }
            let title = String(
                localized: "Delete \(paths.count) files on \(workspace)?", table: "Sidebar",
                comment: "Permanent remote deletion. Count and SSH host."
            )
            let message = paths.joined(separator: "\n")
                + "\n" + String(localized: "Remote deletion cannot be undone.", table: "Sidebar")
            let isCurrent = { [weak self, weak project, weak window] in
                guard let self, let project, let window else { return false }
                return self.attachedWindow === window && self.selectedProject === project
                    && project.matchesPanelTarget(target) && project.fileTree.rootPath == root
            }
            dialogs.present(isCurrent: isCurrent) { finish in
                ConfirmationCard(
                    title: title, message: message,
                    confirmTitle: String(localized: "Delete", table: "Sidebar"),
                    cancel: { finish({}) },
                    confirm: { finish { run(.delete, paths: paths, directory: nil) } }
                )
            }
        }
    }

    /// Public file URLs identify copyable Mac files; only a live cut intent or
    /// an explicit Move Here command authorizes deleting an external source.
    private func pasteLocalFiles(
        into directory: String, explicitMove: Bool, in project: Project,
        target: PanelContext.Identity, pasteboard: NSPasteboard,
        onChange: @escaping () -> Void
    ) {
        let urls = FileTreeClipboard.localURLs(from: pasteboard)
        guard !urls.isEmpty else {
            fileCommandError(String(
                localized: "Clipboard does not contain local files.", table: "Sidebar"
            ))
            return
        }
        let paths = urls.map { $0.standardizedFileURL.path }
        let record = FileTreeClipboard.read(from: pasteboard)
        let trustedCut = record?.cut == true && record?.paths == paths
            && record.map { application.trustedFileClipboard($0, pasteboard: pasteboard) } == true
        let moving = explicitMove || trustedCut
        let requestedDirectory = URL(fileURLWithPath: directory, isDirectory: true)
            .standardizedFileURL.path
        // Pasting a copied folder onto itself duplicates it beside the source;
        // other destinations retain the explicitly selected folder.
        let destination = !moving && paths.contains(requestedDirectory)
            ? (requestedDirectory as NSString).deletingLastPathComponent : directory
        let clipboardVersion = pasteboard.changeCount
        var sourceIdentities: [String: LocalFileIdentity] = [:]
        if moving {
            for path in paths {
                if let identity = LocalFileIdentity.read(path) { sourceIdentities[path] = identity }
            }
        }
        Task { @MainActor in
            var expectedIdentities = sourceIdentities
            guard selectedProjectID == project.id, project.matchesPanelTarget(target),
                  (!trustedCut || pasteboard.changeCount == clipboardVersion) else { return }
            @MainActor func transfer() async -> LocalFileTransferResult? {
                guard selectedProjectID == project.id, project.matchesPanelTarget(target),
                      (!trustedCut || pasteboard.changeCount == clipboardVersion) else {
                    return nil
                }
                let result = await project.fileTree.importFromFinder(
                    urls, into: destination, move: moving,
                    expectedIdentities: moving ? expectedIdentities : nil,
                    isCurrentTarget: {
                        self.selectedProjectID == project.id && project.matchesPanelTarget(target)
                    }
                )
                if let result {
                    for entry in result.moved {
                        application.fileRenamed(
                            from: entry.source, to: entry.destination, workspace: nil
                        )
                    }
                    for entry in result.copiedWithoutRemoval where entry.retainedAt != entry.source {
                        application.fileRenamed(
                            from: entry.source, to: entry.retainedAt, workspace: nil
                        )
                    }
                }
                return result
            }

            let result: LocalFileTransferResult?
            if moving {
                let protectedPaths = paths.filter { path in
                    guard let pinned = expectedIdentities[path] else { return false }
                    return LocalFileIdentity.read(path) == pinned
                }
                do {
                    result = try await application.withProtectedFiles(
                        paths: ImageAnnotationSidecar.protectedPaths(protectedPaths), workspace: nil,
                        didSave: { savedPath in
                            let savedPhysicalPath = LocalPathScope.resolvedPath(savedPath)
                            for path in paths {
                                let physicalSource = LocalPathScope.resolvedPath(path)
                                guard LocalPathScope.contains(savedPhysicalPath, in: physicalSource),
                                      let pinned = expectedIdentities[path],
                                      let current = LocalFileIdentity.read(path),
                                      savedPhysicalPath == physicalSource
                                          || current.refersToSameEntry(as: pinned)
                                else { continue }
                                expectedIdentities[path] = current
                            }
                        }
                    ) {
                        await transfer()
                    }
                } catch {
                    if !(error is CancellationError) {
                        WorkspaceNativeDialogs.showError(error, in: window)
                    }
                    return
                }
            } else {
                result = await transfer() // Copy the saved disk version, not the editor's draft.
            }
            guard let result else { return }
            let affected = result.moved.flatMap { [$0.source, $0.destination] }
                + result.copiedWithoutRemoval.flatMap {
                    [$0.source, $0.destination, $0.retainedAt]
                }
            if !affected.isEmpty {
                await application.refreshLocalFileTrees(
                    affectedPaths: affected, excluding: project.fileTree
                )
            }
            if !result.copied.isEmpty || !result.moved.isEmpty { onChange() }

            guard moving, !affected.isEmpty,
                  pasteboard.changeCount == clipboardVersion else { return }
            let remaining = paths.filter { path in
                !result.moved.contains { LocalPathScope.contains(path, in: $0.source) }
            }.map { path in
                result.copiedWithoutRemoval.first(where: { $0.source == path })?.retainedAt ?? path
            }.filter { LocalFileIdentity.read($0) != nil }

            if remaining.isEmpty {
                // The old file URLs must not point to deleted files.
                pasteboard.declareTypes([.string], owner: nil)
                pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
            } else if trustedCut, let record, remaining.allSatisfy({ path in
                let original = result.copiedWithoutRemoval.first(where: {
                    $0.retainedAt == path
                })?.source ?? path
                guard let pinned = expectedIdentities[original],
                      let current = LocalFileIdentity.read(path) else { return false }
                return original == path ? current == pinned : current.refersToSameEntry(as: pinned)
            }) {
                let pending = FileTreeClipboard.Record(
                    token: record.token, project: record.project, identity: record.identity,
                    root: record.root, connectionRevision: record.connectionRevision,
                    paths: remaining, cut: true
                )
                if FileTreeClipboard.write(pending, local: true, to: pasteboard) {
                    application.rememberFileClipboard(pending, local: true, pasteboard: pasteboard)
                }
            } else {
                // Explicit Finder moves keep only extant, still-copyable file URLs.
                FileTreeClipboard.writeLocalFiles(remaining, to: pasteboard)
            }
        }
    }

    private func fileCommandError(_ message: String) {
        WorkspaceNativeDialogs.showError(
            NSError(domain: "Bailey.Files", code: 5,
                    userInfo: [NSLocalizedDescriptionKey: message]),
            in: window
        )
    }

    // MARK: - Panels & appearance

    func toggleCommandPalette() {
        guard !isSSHFolderPickerVisible else { return }
        if isCommandPaletteVisible {
            dismissCommandPalette()
        } else {
            cancelDockToolFocusRequest()
            commandPaletteWindow = window
            commandPaletteContentID = activeTabWorkspace.focusedContent?.id
            if let responder = commandPaletteWindow?.firstResponder,
               commandPaletteWindow?.isKeyWindow == true, NSApp.isActive,
               isStableWorkspaceResponder(responder), ownsActiveResponder(responder) {
                commandPalettePreviousResponder = responder
            } else {
                commandPalettePreviousResponder = nil
            }
            tabSwitcher.cancel()
            isCommandPaletteVisible = true
        }
    }

    func dismissCommandPalette(restoringFocus: Bool = true) {
        guard isCommandPaletteVisible else { return }
        if !restoringFocus {
            commandPaletteWindow = nil
            commandPalettePreviousResponder = nil
            commandPaletteContentID = nil
        }
        isCommandPaletteVisible = false
    }

    /// Called by the palette after SwiftUI has actually removed its focused
    /// search field from the window.
    func restoreFocusAfterCommandPalette() {
        let window = commandPaletteWindow
        let responder = commandPalettePreviousResponder
        let contentID = commandPaletteContentID
        commandPaletteWindow = nil
        commandPalettePreviousResponder = nil
        commandPaletteContentID = nil

        restoreDisplacedWorkspaceFocus(in: window, responder: responder, contentID: contentID)
    }

    private func restoreDisplacedWorkspaceFocus(
        in window: NSWindow?, responder: NSResponder?, contentID: UUID?
    ) {
        DispatchQueue.main.async {
            guard let window, NSApp.isActive, window.isKeyWindow,
                  window === self.window, window.attachedSheet == nil,
                  !self.workspaceInputCovered else { return }
            // A later command or project change must always own the new focus.
            if let current = window.firstResponder,
               self.isStableWorkspaceResponder(current),
               self.ownsActiveResponder(current) { return }
            if let responder, self.activeTabWorkspace.focusedContent?.id == contentID,
               self.ownsActiveResponder(responder) {
                window.makeFirstResponder(responder)
            } else if let activeTree = self.registeredToolResponder(in: window) {
                window.makeFirstResponder(activeTree)
            }
        }
    }

    /// Native tree ownership is supplied by its mounted panel, not inferred from
    /// another view's coordinates or from arbitrary window descendants.
    func registerTreeResponder(_ view: TreeKeyboardView, for panel: ToolPanel, in workspace: TabWorkspace) {
        guard activeTabWorkspace === workspace, view.window === window else { return }
        switch panel {
        case .files: filesTreeResponder = view
        case .git: gitTreeResponder = view
        }
    }

    func registeredToolResponder(in window: NSWindow) -> TreeKeyboardView? {
        let dock = activeTabWorkspace.dock
        guard let active = dock.activeMember, dock.isMemberVisible(active) else { return nil }
        let candidate: TreeKeyboardView?
        switch active {
        case .files: candidate = filesTreeResponder
        case .git: candidate = gitTreeResponder
        default: return nil
        }
        guard let candidate, candidate.window === window,
              !candidate.isHiddenOrHasHiddenAncestor,
              !candidate.visibleRect.isEmpty else { return nil }
        return candidate
    }

    func registerDockFocusScope(_ view: NSView, for item: DockItem, groupID: UUID) {
        guard let window, view.window === window, activeTabWorkspace.dock.group(containing: item)?.id == groupID else { return }
        let project = activeTabWorkspace
        switch item {
        case .files: filesFocusScope = view
        case .git: gitFocusScope = view
        default:
            guard project.dock.isMemberActive(item) else { return }
            activeDockBodyScope = view
            activeDockBodyLocation = (project.id, groupID, item)
        }
    }

    private func activeDockBodyOwnsResponder(_ responder: NSResponder?, item: DockItem,
                                              project: TabWorkspace) -> Bool {
        guard let location = activeDockBodyLocation, location.workspaceID == project.id, location.item == item,
              project.dock.group(containing: item)?.id == location.groupID,
              project.dock.isMemberVisible(item), let scope = activeDockBodyScope,
              scope.window === window else { return false }
        return DockGroupFocusView.containsResponder(responder, in: scope)
    }

    func canFocusDockTool(_ item: DockItem, in project: TabWorkspace, window: NSWindow) -> Bool {
        (item != .git || selectedProject != nil)
            && activeTabWorkspace === project && acceptsDockKeyboard(in: window)
            && project.dock.isMemberActive(item) && project.dock.isMemberVisible(item)
    }

    func acceptsDockKeyboard(in window: NSWindow) -> Bool {
        self.window === window && window.isKeyWindow && NSApp.isActive
            && window.attachedSheet == nil && !workspaceInputCovered
    }

    @discardableResult
    func activateDockTool(_ item: DockItem, in project: TabWorkspace) -> Bool {
        guard activeTabWorkspace === project, !workspaceInputCovered, window?.attachedSheet == nil,
              let group = project.dock.group(containing: item), group.composition(containing: item) != nil,
              !project.dock.isMemberActive(item) else { return false }
        return project.activateVisibleDockBody(item, in: group.id)
    }

    @discardableResult
    func activateDockBody(_ item: DockItem, in groupID: UUID, project: TabWorkspace,
                          window: NSWindow, fromPress: Bool = false) -> Bool {
        guard self.window === window, window.isKeyWindow, activeTabWorkspace === project,
              !workspaceInputCovered, window.attachedSheet == nil else { return false }
        let handOffTool = fromPress && (item == .files || item == .git)
            && project.dock.activeMember != item && project.dock.composition(containing: item) != nil
        guard project.activateVisibleDockBody(item, in: groupID) else { return false }
        if handOffTool, canFocusDockTool(item, in: project, window: window),
           !dockToolOwnsResponder(window.firstResponder, item: item),
           registeredToolResponder(in: window) != nil || window.makeFirstResponder(nil) {
            requestDockToolFocus(in: project)
        }
        return true
    }

    private func dockToolOwnsResponder(_ responder: NSResponder?, item: DockItem) -> Bool {
        let scope: NSView? = switch item {
        case .files: filesFocusScope
        case .git: gitFocusScope
        default: nil
        }
        return scope.map { DockGroupFocusView.containsResponder(responder, in: $0) } == true
    }

    func requestDockToolFocus(in project: TabWorkspace) {
        guard let window, let item = project.dock.activeMember, item == .files || item == .git,
              canFocusDockTool(item, in: project, window: window) else { return }
        dockToolFocusOrigin = window.firstResponder
        dockToolFocusRequest = DockToolFocusRequest(workspaceID: project.id, item: item)
    }

    func cancelDockToolFocusRequest() {
        if dockToolFocusRequest != nil { dockToolFocusRequest = nil }
        dockToolFocusOrigin = nil
    }

    func hasDockToolFocusRequest(_ item: DockItem, in project: TabWorkspace) -> Bool {
        dockToolFocusRequest?.workspaceID == project.id && dockToolFocusRequest?.item == item
    }

    func fulfillDockToolFocus(_ owner: TreeKeyboardOwner, for item: DockItem, in project: TabWorkspace) {
        guard let request = dockToolFocusRequest, hasDockToolFocusRequest(item, in: project),
              let view = owner.view, let window = view.window,
              canFocusDockTool(item, in: project, window: window),
              !view.isHiddenOrHasHiddenAncestor else { return }
        // The retained tree can still be clipped at its previous position.
        // Input follows the selected Dock member; only pointer hit testing uses
        // those old bounds. Do not wait for a window-update notification here.
        if let responder = window.firstResponder,
           responder !== window, responder !== view, responder !== dockToolFocusOrigin {
            cancelDockToolFocusRequest()
            return
        }
        guard window.makeFirstResponder(view), window.firstResponder === view else { return }
        if dockToolFocusRequest == request { cancelDockToolFocusRequest() }
    }

    @discardableResult
    func setDockMemberCollapsed(_ item: DockItem, in compositionID: UUID, collapsed: Bool,
                                project: TabWorkspace) -> Bool {
        let dock = project.dock
        guard activeTabWorkspace === project, let composition = dock.composition(containing: item),
              composition.id == compositionID,
              dock.isMemberCollapsed(item, in: compositionID) != collapsed else { return false }
        if collapsed, !composition.members.contains(where: {
            $0 != item && !dock.isMemberCollapsed($0, in: compositionID)
        }) { return false }
        let window = attachedWindow
        let responder = window?.firstResponder
        let ownsInput = collapsed && window?.isKeyWindow == true && !workspaceInputCovered
            && dock.isMemberActive(item)
            && (dockToolOwnsResponder(responder, item: item)
                || responder.map(ownsActiveResponder) == true)
        if collapsed, case .filePreview(let id) = item, let tab = project.tabs.first(where: { $0.id == id }),
           case .file(let file) = tab.content, !file.finishDelimitedInput() { return false }
        if ownsInput {
            guard window?.makeFirstResponder(nil) == true else { return false }
        }
        guard dock.setMemberCollapsed(item, in: compositionID, collapsed: collapsed) else {
            if ownsInput { window?.makeFirstResponder(responder) }
            return false
        }
        if ownsInput { requestDockToolFocus(in: project) }
        return true
    }

    /// Terminal and editor responders are public host views. WebKit instead
    /// makes a private descendant of WKWebView first responder, so walk its
    /// AppKit ancestry before deciding whether palette dismissal can restore
    /// the page's keyboard focus.
    private func isStableWorkspaceResponder(_ responder: NSResponder) -> Bool {
        if responder is BaileyTerminalView || responder is FocusReportingTextView
            || responder is DiffTextView {
            return true
        }
        if let window, registeredToolResponder(in: window) === responder { return true }
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    func ownsActiveResponder(_ responder: NSResponder) -> Bool {
        guard let window, let view = responder as? NSView, view.window === window,
              !view.isHiddenOrHasHiddenAncestor else { return false }
        if view is TreeKeyboardView {
            return registeredToolResponder(in: window) === responder
        }
        let project = activeTabWorkspace
        guard let member = project.dock.activeMember else { return false }
        if activeDockBodyOwnsResponder(responder, item: member, project: project) { return true }
        guard let content = project.focusedContent else { return false }
        let root: NSView?
        switch content {
        case .session(let session):
            guard session.surface.superview is TerminalContainerView else { return false }
            root = session.surface
        case .file(let file): root = file.editorView
        case .browser(let browser): root = browser.preparedWebView
        case .diff(let diff): root = diff.nativeSurface
        case .settings, .plugins: return false
        }
        guard let root, root.window === window, !root.visibleRect.isEmpty,
              !root.isHiddenOrHasHiddenAncestor else { return false }
        return view === root || view.isDescendant(of: root)
    }

    func toggleDockSide(_ side: DockSide) {
        let dock = activeTabWorkspace.dock
        let groups = dock.root.sideGroups(side)
        if let active = dock.activeGroupID, groups.contains(active),
           let window = attachedWindow, !window.makeFirstResponder(nil) { return }
        dock.toggleSide(side)
    }

    /// Reuse an existing panel or reopen it in a tool group; never create
    /// another copy just because the user relocated the original.
    func showPanel(_ tool: ToolPanel) {
        guard !isClosed else { return }
        let item = tool.dockItem
        let layout = dockLayout.root
        let workspace = activeTabWorkspace
        if workspace.dock.group(containing: item) != nil {
            let wasActive = workspace.dock.isMemberActive(item)
            workspace.selectPanel(item)
            if wasActive || workspace.dock.composition(containing: item) != nil {
                requestDockToolFocus(in: workspace)
            }
            return
        }
        let target = layout.groups.last { $0.contains(.files) || $0.contains(.git) } ?? layout.groups.last
        if let target { workspace.dock.place(item, in: target.id) }
    }

    var activeSettingsPresentation: SettingsPresentation? {
        guard !workspaceInputCovered, case .settings(let settings)? = activeTabWorkspace.focusedContent else { return nil }
        return settings
    }

    var isSettingsActive: Bool { activeSettingsPresentation != nil }

    @discardableResult
    func openSettings() -> SettingsPresentation? {
        guard !isClosed, case .settings(let settings)? = activeTabWorkspace.openBuiltinTab(.settings)?.content else {
            return nil
        }
        return settings
    }

    @discardableResult
    func openPluginCenter() -> PaneTab? {
        guard !isClosed else { return nil }
        return activeTabWorkspace.openBuiltinTab(.plugins)
    }

    func showSpaceSettings(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        guard target.window == settingsIdentity, space(withID: target.space) != nil else { return }
        openSettings()?.openSpace(target)
    }

    func openSettingsFile() {
        guard !isClosed, let window = attachedWindow, window.isKeyWindow, window.attachedSheet == nil else { return }
        let settings = AppSettings.shared
        do {
            try settings.documentConfigurationFile()
            application.openExternalFiles([settings.settingsURL], preferred: self)
        } catch {
            dialogs.inform(String(localized: "Couldn’t Open Settings File", table: "Settings"), error.localizedDescription)
        }
    }

    func revealFileInFileManager(tabID: UUID, in project: Project) {
        guard !isClosed, selectedProjectID == project.id,
              let tab = project.tabs.first(where: { $0.id == tabID }),
              case .file(let file) = tab.content else { return }
        let path = file.path
        let workspace = file.workspaceIdentity
        revealFileInFileManager(path: path, workspace: workspace, in: project) {
            project.tabs.contains(where: { $0.id == tabID })
                && file.path == path && file.workspaceIdentity == workspace
        }
    }

    func revealFileInFileManager(
        path: String, workspace: String?, in project: Project, isCurrentTarget: @escaping () -> Bool
    ) {
        guard !isClosed, selectedProjectID == project.id else { return }
        let context = project.panelContext
        guard context.identity.workspace == workspace else {
            fileCommandError(String(localized:
                "This file belongs to a different machine than the current File Manager.",
                table: "Interface"))
            return
        }
        let revision = context.connectionRevision
        Task {
            @MainActor func isCurrent() -> Bool {
                let current = project.panelContext
                return !isClosed && selectedProjectID == project.id
                    && current.identity == context.identity && current.connectionRevision == revision
                    && isCurrentTarget()
            }
            guard isCurrent() else {
                fileCommandError(String(localized:
                    "Could not locate this file in the current File Manager.",
                    table: "Interface"))
                return
            }
            if project.fileTree.syncedTarget(for: context) == nil {
                _ = await project.syncFiles(isCurrent: isCurrent)
            } else {
                await project.fileTree.updateDisplayedFiles(project.displayedFilePaths, in: context)
            }
            let revealed = await project.fileTree.revealFile(path) {
                isCurrent() && project.fileTree.syncedTarget(for: context) != nil
            }
            guard revealed else {
                if !isClosed && selectedProjectID == project.id
                    && project.matchesPanelTarget(context.identity) {
                    fileCommandError(String(localized:
                        "Could not locate this file in the current File Manager.",
                        table: "Interface"))
                }
                return
            }
            // The menu already selected the intended row; opening its panel is not an auto reveal.
            project.filesRootExpanded = true
            openingFilesAfterExplicitReveal = true
            defer { openingFilesAfterExplicitReveal = false }
            showPanel(.files)
        }
    }

    /// Re-themes every session after a light/dark appearance change.
    func refreshAppearance() {
        for project in projects {
            for session in project.sessions {
                session.applyTheme()
            }
        }
    }

    /// Called when this manager's window closes: drop it from the
    /// persisted set — except for the last window, whose snapshot is kept
    /// saved and queued so reopening (or relaunching) restores it — and
    /// kill its shells.
    func windowClosed() {
        guard !didCloseWindow else { return }
        didCloseWindow = true
        dialogs.cancelAll()
        spaceDraft = nil
        browserRestoration?.cancel()
        browserRestoration = nil
        tabSwitcher.cancel()
        windowCloseObservation = nil
        fullScreenObservation = nil
        window = nil
        isFullScreen = false
        application.windowClosed(self)
        guard !application.isQuitting else { return }
        let closingProjects = projects
        projects.removeAll()
        selectedProjectID = nil
        for project in closingProjects { project.terminateAll() }
        windowTabs.terminateAll()
    }

    // MARK: - Persistence

    var needsPreparationBeforeNativeClose: Bool {
        hasUnsavedEditorsInWindow || shouldCaptureHistoryBeforeClosing
    }

    private var shouldCaptureHistoryBeforeClosing: Bool {
        application.windowCount == 1 && AppSettings.shared.restoreTerminalHistory
            && tabWorkspaces.contains { !$0.sessions.isEmpty }
    }

    func prepareForNativeClose() async -> Bool {
        guard await saveBeforeWindowClose() else { return false }
        if shouldCaptureHistoryBeforeClosing {
            await TerminalSession.capturePersistedHistory(of: tabWorkspaces.flatMap(\.sessions))
        }
        return !hasUnsavedEditorsInWindow
    }

    /// A terminal retains its history key across snapshots and restoration.
    /// A tab without persisted history has no reference in the saved layout.
    func makeWindowSnapshot() -> (snapshot: SessionSnapshot, histories: [String: String]) {
        var histories: [String: String] = [:]
        let snapshot = SessionSnapshot(
            projects: projects.map { makeProjectSnapshot($0, histories: &histories) },
            selectedProjectIndex: projects.firstIndex { $0.id == selectedProjectID },
            layout: dockLayout.root,
            gitWorktreeFolders: git.worktreeFolderSnapshot,
            spaces: savesSpaces ? spaces.map { space in
                SessionSnapshot.SpaceSnapshot(
                    id: space.id, name: space.name,
                    projectIndices: projects.indices.filter { spaceID(for: projects[$0].id) == space.id },
                    selectedProjectIndex: projects.firstIndex {
                        $0.id == space.selectedProjectID && spaceID(for: $0.id) == space.id
                    },
                    iconValue: space.icon
                )
            } : nil,
            selectedSpaceID: savesSpaces ? selectedSpaceID : nil,
            defaultSpaceID: savesSpaces ? defaultSpaceID : nil,
            windowTabs: makeTabWorkspaceSnapshot(windowTabs, histories: &histories)
        )
        return (snapshot, histories)
    }

    private func makeProjectSnapshot(_ project: Project, histories: inout [String: String])
        -> SessionSnapshot.ProjectSnapshot {
        let workspace = makeTabWorkspaceSnapshot(project, histories: &histories)
        return SessionSnapshot.ProjectSnapshot(
            customDirectory: project.customDirectory, sshHost: project.sshHost, pinnedFile: project.pinnedFile,
            tabs: workspace.tabs, selectedTabIndex: workspace.selectedTabIndex, groups: workspace.groups,
            customName: project.customName
        )
    }

    private func makeTabWorkspaceSnapshot(_ workspace: TabWorkspace, histories: inout [String: String])
        -> SessionSnapshot.TabWorkspaceSnapshot {
        // Omit content that cannot be restored on the owning backend.
        // Selection and dock positions use only the tabs that were saved.
        let savedTabs = workspace.tabs.compactMap { tab -> (PaneTab, SessionSnapshot.ProjectSnapshot.TabSnapshot)? in
            guard var saved = workspace.tabSnapshot(tab) else { return nil }
            if case .session(let session) = tab.content,
               let history = session.persistedHistory,
               !history.isEmpty {
                let key = session.historyPersistenceKey
                histories[key] = history
                saved.historyKey = key
            }
            return (tab, saved)
        }
        return SessionSnapshot.TabWorkspaceSnapshot(
            tabs: savedTabs.map(\.1),
            selectedTabIndex: savedTabs.firstIndex { $0.0.id == workspace.selectedTabID },
            groups: workspace.dock.snapshot(tabIDs: savedTabs.map { $0.0.id }),
            activeGroupID: workspace.dock.activeGroupID
        )
    }

    private func restoreProject(from saved: SessionSnapshot.ProjectSnapshot,
                                histories: [String: String]) -> Project? {
        guard let directory = saved.customDirectory, directory.hasPrefix("/"),
              saved.sshHost != nil || saved.pinnedFile == nil else { return nil }
        let project = Project(customDirectory: directory, sshHost: saved.sshHost,
                              pinnedFile: saved.pinnedFile, customName: saved.customName, layout: dockLayout)
        project.restoreTabs(from: saved.tabs, histories: histories,
                            dockLayout: (saved.groups, saved.selectedTabIndex))
        return project
    }

    /// Rebuilds projects and tabs from the saved window snapshot.
    func restore(from snapshot: SessionSnapshot, histories: [String: String]) -> Bool {
        let savedDefault = snapshot.spaces?.first { $0.id == snapshot.defaultSpaceID }
        let saved = snapshot.windowTabs
        let standaloneFilesAreLocal = saved.tabs.allSatisfy { tab in
            if case .file = tab.content { return tab.localFile }
            return true
        }
        guard snapshot.layout.hasValidWindowGroups, snapshot.hasUniqueBuiltinTabs,
              snapshot.spaces == nil || savedDefault != nil, standaloneFilesAreLocal else { return false }
        dockLayout.root = snapshot.layout
        windowTabs.restoreTabs(from: saved.tabs, histories: histories,
                               dockLayout: (saved.groups, saved.selectedTabIndex))
        if let active = saved.activeGroupID, windowTabs.dock.root.group(id: active) != nil {
            windowTabs.dock.activate(active)
        }
        var restoredProjectIDs: [Int: UUID] = [:]
        for (index, saved) in snapshot.projects.enumerated() {
            guard let project = restoreProject(from: saved, histories: histories) else { continue }
            projects.append(project)
            restoredProjectIDs[index] = project.id
        }
        if let savedSpaces = snapshot.spaces, let savedDefault {
            var seen: Set<UUID> = []
            var assigned: Set<UUID> = []
            spaces = savedSpaces.compactMap { saved in
                guard seen.insert(saved.id).inserted else { return nil }
                let id = saved.id == savedDefault.id ? defaultSpaceID : saved.id
                for index in saved.projectIndices {
                    guard let project = restoredProjectIDs[index], assigned.insert(project).inserted else { continue }
                    if id != defaultSpaceID { projectSpaces[project] = id }
                }
                let savedIcon = Space.validatedIcon(saved.iconValue)
                let fallback = id == defaultSpaceID ? Space.Dog.face.rawValue : Space.defaultIcon
                return Space(id: id, name: saved.name,
                             selectedProjectID: saved.selectedProjectIndex.flatMap { restoredProjectIDs[$0] },
                             icon: savedIcon ?? fallback)
            }
            let requested = snapshot.selectedSpaceID == savedDefault.id
                ? defaultSpaceID : snapshot.selectedSpaceID
            selectedSpaceID = spaces.first { $0.id == requested }?.id ?? defaultSpaceID
        }
        git.restoreWorktreeFolders(snapshot.gitWorktreeFolders)
        let visible = activeSpaceProjects
        if let selectedProjectIndex = snapshot.selectedProjectIndex {
            let restoredSelection = restoredProjectIDs[selectedProjectIndex]
            selectedProjectID = visible.first { $0.id == restoredSelection }?.id ?? visible.first?.id
        } else {
            selectedProjectID = nil
        }
        prepareRestoredBrowsers()
        return true
    }

    private func prepareRestoredBrowsers() {
        browserRestoration?.cancel()
        browserRestoration = nil
        let visible = activeTabWorkspace.dock.displayedContentTabIDs
        let tabs = tabWorkspaces.flatMap(\.tabs)
        let ordered = tabs.filter { visible.contains($0.id) } + tabs.filter { !visible.contains($0.id) }
        let browsers = ordered.compactMap { tab -> BrowserTab? in
            guard case .browser(let browser) = tab.content,
                  browser.preparedWebView == nil else { return nil }
            return browser
        }
        guard !browsers.isEmpty else { return }

        browserRestoration = Task(priority: .utility) { @MainActor [weak self] in
            for browser in browsers {
                // Do not build every hidden WebKit view during window
                // registration. Yield between native constructions; all
                // pages still start without a first tab click.
                await Task.yield()
                guard !Task.isCancelled, let self, !self.isClosed else { return }
                browser.prepareRestoredPage()
            }
            if !Task.isCancelled { self?.browserRestoration = nil }
        }
    }
}

import AppKit
import Observation
import SwiftUI

struct BaileyApp: App {
    @NSApplicationDelegateAdaptor(BaileyApplicationDelegate.self)
    private var applicationDelegate

    init() {
        TerminalFont.registerBundledFonts()
        applicationDelegate.workspace.connectServices()
        TerminalNotificationService.shared.configure()
        // Saved forwards are for other apps too (an RDP client, a browser),
        // so they open at launch rather than when Settings is first shown.
        if !BaileyInstanceMode.isIsolated { TunnelManager.shared.start() }
    }

    var body: some Scene {
        WindowGroup(AppIdentity.displayName, id: "main") {
            WindowRootView(application: applicationDelegate.workspace)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(BaileyInstanceMode.isIsolated ? .suppressed : .automatic)
        .restorationBehavior(BaileyInstanceMode.isIsolated ? .disabled : .automatic)
        // Keep title-bar dragging away from interactive tabs. The empty
        // header surfaces opt in explicitly through WindowDragArea.
        .windowBackgroundDragBehavior(.disabled)
        .defaultSize(width: 900, height: 600)
        .commands {
            BaileyCommands(
                application: applicationDelegate.workspace,
                menuPresentation: applicationDelegate.menuPresentation
            )
        }
    }
}

/// Root of one terminal window. Each window owns its own manager, which
/// claims the next unclaimed window snapshot; the first window to appear
/// reopens windows for any snapshots left over.
struct WindowRootView: View {
    let application: WorkspaceApplication
    @State private var manager: WorkspaceWindowModel
    @State private var didFinishRestoration = false

    init(application: WorkspaceApplication) {
        self.application = application
        _manager = State(initialValue: WorkspaceWindowModel(application: application))
    }
    private let settings = AppSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if didFinishRestoration { workspaceContent }
            else { Color.clear }
        }
        .task {
            await application.finishLoadingRestoration()
            guard !Task.isCancelled else { return }
            didFinishRestoration = true
        }
    }

    private var workspaceContent: some View {
        ContentView(manager: manager)
            .navigationTitle(manager.windowTitle)
            .focusedSceneValue(\.baileyManager, manager)
            // Each field is an actual terminal configuration input. Reading
            // them here lets Observation notify the existing native surface
            // only after the settings' didSet has applied and saved its value.
            .onChange(of: settings.fontFamily) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.fontSize) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.fontThicken) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.theme) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.themeDark) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.themeLight) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.macosOptionAsAlt) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.cursorShape) { _, _ in manager.refreshAppearance() }
            .onChange(of: settings.cursorBlinking) { _, _ in manager.refreshAppearance() }
            .onReceive(NotificationCenter.default.publisher(
                for: NSWindow.didResignKeyNotification
            )) { notification in
                guard let window = notification.object as? NSWindow,
                      window === manager.attachedWindow else { return }
                manager.windowResignedKey()
            }
            .onAppear {
                application.register(manager)
                application.openRestoredWindows {
                    openWindow(id: "main")
                }
            }
            .onDisappear {
                manager.windowClosed()
            }
    }
}

struct FocusedPathActions {
    let paths: (Bool) -> [String]
    let revealablePaths: () -> [String]

    static func file(
        _ file: FileTab, in project: TabWorkspace,
        isValid: @escaping () -> Bool
    ) -> Self {
        let paths: (Bool) -> [String] = { [weak file, weak project] absolute in
            guard let file, let project,
                  project.tabs.contains(where: { $0.content.id == file.id }),
                  isValid() else { return [] }
            if absolute { return [file.path] }
            guard file.workspaceIdentity == project.workspaceIdentity, let directory = project.projectRoot else { return [] }
            return relativePaths([file.path], in: directory)
        }
        return Self(paths: paths, revealablePaths: { [weak file] in
            guard let file, file.workspaceIdentity == nil else { return [] }
            return paths(true)
        })
    }

    /// Git worktree targets use the same base as the project's Files panel.
    static func worktree(in project: TabWorkspace, paths: @escaping () -> [String]) -> Self {
        Self(paths: { absolute in
            let targets = paths()
            guard !absolute else { return targets }
            guard let directory = project.projectRoot else { return [] }
            return relativePaths(targets, in: directory)
        }, revealablePaths: {
            project.workspaceIdentity == nil ? paths() : []
        })
    }

    static func relativePaths(_ paths: [String], in directory: String) -> [String] {
        let root = directory == "/" ? "/" : directory + "/"
        return paths.compactMap { $0.hasPrefix(root) ? String($0.dropFirst(root.count)) : nil }
    }

    func copy(absolute: Bool) {
        let value = paths(absolute)
        guard !value.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value.joined(separator: "\n"), forType: .string)
    }

    func copyPathMenu(multiple: Bool = false) -> some View {
        Self.copyPathMenu(multiple: multiple, canCopyRelative: !paths(false).isEmpty) {
            copy(absolute: $0)
        }
    }

    static func copyPathMenu(
        multiple: Bool = false, canCopyRelative: Bool = true, perform: @escaping (Bool) -> Void
    ) -> some View {
        copyPathButton(absolute: true, multiple: multiple, perform: perform)
            .modifierKeyAlternate([.option, .shift]) {
                copyPathButton(absolute: false, multiple: multiple, canCopy: canCopyRelative, perform: perform)
            }
    }

    static func copyPathButton(
        absolute: Bool, multiple: Bool = false, canCopy: Bool = true,
        perform: @escaping (Bool) -> Void
    ) -> some View {
        let title = if absolute {
            multiple ? String(localized: "Copy Paths", table: "Sidebar")
                : String(localized: "Copy Path", table: "Sidebar")
        } else {
            multiple ? String(localized: "Copy Relative Paths", table: "Sidebar")
                : String(localized: "Copy Relative Path", table: "Sidebar")
        }
        return Button(title) { perform(absolute) }
            .keyboardShortcut((absolute ? ShortcutCommand.copyAbsolutePath : .copyRelativePath).defaultShortcut)
            .disabled(!canCopy)
    }

    func revealInFinder() {
        let value = revealablePaths()
        guard !value.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(value.map { URL(fileURLWithPath: $0) })
    }
}

extension FocusedValues {
    @Entry var baileyManager: WorkspaceWindowModel?
    @Entry var baileySettingsReopenOwner: WorkspaceWindowModel?
    @Entry var baileyGitModel: GitStatusModel?
    @Entry var baileyPathActions: FocusedPathActions?
    @Entry var baileyShortcutKeyboardOwner: TreeKeyboardOwner?
}

// Both SwiftUI's commands and AppKit's tracking refer to the same localized menu paths.
enum WorkspaceMenuTitles {
    static var workspace: String { String(localized: "Workspace", table: "Settings") }
    static var space: String { String(localized: "Space", table: "Interface") }
    static var project: String { String(localized: "Project", table: "Interface") }
    static var tabs: String { String(localized: "Tabs", table: "Interface") }
}

/// Resolve an action from the current command context. A missing action
/// is disabled; selection and side-aware dispatch use exactly this resolution.
private struct MainMenuActions {
    let manager: WorkspaceWindowModel?
    let git: GitStatusModel?
    let reopenOwner: WorkspaceWindowModel?
    let settings: AppSettings
    let openWindow: (() -> Void)?

    func enabled(_ command: ShortcutCommand) -> Bool { action(for: command) != nil }
    func run(_ command: ShortcutCommand) { action(for: command)?() }

    func action(for command: ShortcutCommand) -> (() -> Void)? {
        switch command {
        case .newWindow: return openWindow
        case .restoreClosedItem:
            guard let reopenOwner, reopenOwner.canReopenLastClosed else { return nil }
            return { reopenOwner.reopenLastClosed() }
        default: break
        }
        guard let owner = manager else { return nil }
        switch command {
        case .commandPalette: return { owner.toggleCommandPalette() }
        case .nextSpace, .previousSpace:
            guard settings.spacesEnabled, owner.spaces.count >= 2 else { return nil }
            return { owner.selectAdjacentSpace(backward: command == .previousSpace) }
        case .addProjects: return { owner.chooseFolders() }
        case .addSSHItems: return { owner.chooseSSHItems() }
        case .nextProject, .previousProject:
            guard owner.displayedProjects.count >= 2 else { return nil }
            return {
                if command == .nextProject { owner.selectNextProject(inActiveSpace: settings.spacesEnabled) }
                else { owner.selectPreviousProject(inActiveSpace: settings.spacesEnabled) }
            }
        case .closeProject:
            guard let project = owner.selectedProject else { return nil }
            return { owner.close(project) }
        case .nextTab, .previousTab:
            guard owner.activeTabWorkspace.dock.workEntries.count >= 2 else { return nil }
            return {
                if command == .nextTab { owner.selectNextPanel() }
                else { owner.selectPreviousPanel() }
            }
        case .showFiles: return { owner.showPanel(.files) }
        case .showGit:
            return { owner.showPanel(.git) }
        case .toggleLeftPanels, .toggleRightPanels:
            let side: DockSide = command == .toggleLeftPanels ? .left : .right
            guard !owner.activeTabWorkspace.dock.root.sideGroups(side).isEmpty else { return nil }
            return { owner.toggleDockSide(side) }
        case .togglePreview:
            guard owner.filePreviewMenuTitle != nil else { return nil }
            return { owner.toggleFilePreview() }
        case .sideBySidePreview:
            guard owner.canShowFilePreviewSideBySide else { return nil }
            return { owner.showFilePreviewSideBySide() }
        case .toggleExcludedFiles:
            guard owner.selectedProject != nil else { return nil }
            return { owner.toggleExcludedFiles() }
        case .stageAll, .commit:
            guard let git, let project = owner.selectedProject,
                  git.matchesPanelTarget(project.panelContext.identity) else { return nil }
            if command == .stageAll {
                guard git.canStageAllChanges else { return nil }
                return { git.stageAll() }
            }
            guard git.canCommit else { return nil }
            return { git.commit(message: git.commitMessage) }
        case .diffLayout:
            guard owner.diffLayoutTarget != nil else { return nil }
            return { owner.toggleDiffLayout() }
        case .newTerminal, .newBrowserTab:
            return {
                if command == .newTerminal { owner.newSession() }
                else { owner.newBrowserTab() }
            }
        case .clearTerminal:
            guard owner.canClearActiveTerminal else { return nil }
            return { owner.clearActiveTerminal() }
        case .focusAddressBar, .reloadPage, .stopLoading, .openInDefaultBrowser:
            guard owner.hasSelectedBrowser else { return nil }
            return {
                switch command {
                case .focusAddressBar: owner.focusBrowserAddressBar()
                case .reloadPage: owner.reloadSelectedBrowser()
                case .stopLoading: owner.stopSelectedBrowser()
                case .openInDefaultBrowser: owner.openSelectedPageInDefaultBrowser()
                default: break
                }
            }
        case .zoomIn, .zoomOut, .resetZoom:
            guard owner.canZoomContent else { return nil }
            return {
                switch command {
                case .zoomIn: owner.zoomContent(.increase)
                case .zoomOut: owner.zoomContent(.decrease)
                default: owner.zoomContent(.reset)
                }
            }
        default:
            // Position shortcuts use the current order, not a previously opened menu.
            for index in 0..<9 {
                if command == ShortcutCommand.PositionFamily.space.command(at: index),
                   settings.spacesEnabled, owner.spaces.indices.contains(index) {
                    let id = owner.spaces[index].id
                    return { owner.selectSpace(id) }
                }
                if command == ShortcutCommand.PositionFamily.project.command(at: index) {
                    let projects = owner.displayedProjects
                    guard projects.indices.contains(index) else { return nil }
                    let id = projects[index].id
                    return { owner.activateProjectSelection(id: id) }
                }
                if command == ShortcutCommand.PositionFamily.tab.command(at: index) {
                    let project = owner.activeTabWorkspace
                    let entries = project.dock.workEntries
                    guard entries.indices.contains(index) else { return nil }
                    let item = entries[index].id
                    return { if owner.activeTabWorkspace === project { owner.selectPanel(item) } }
                }
            }
            return nil
        }
    }
}

/// Presentation snapshots live only while AppKit tracks an open system menu.
@MainActor
@Observable
final class MainMenuPresentation {
    // Only menu rows refresh during tracking; rebuilding Commands would drop native Window items.
    @ObservationIgnored private(set) var tracked: (
        panels: [PanelMenuEntry], projects: [ProjectMenuEntry],
        activePanel: DockItem?, activeWorkPanel: DockItem?, activeProjectID: UUID?, windowID: UUID?
    )?
    private var completedTrackings = 0
    private(set) var trackingEpoch = 0
    // Only focus-only exceptions need the focused scene values from SwiftUI.
    @ObservationIgnored private weak var shortcutWindow: NSWindow?
    @ObservationIgnored private weak var shortcutKeyboardOwner: TreeKeyboardOwner?
    @ObservationIgnored private weak var settingsReopenOwner: WorkspaceWindowModel?

    func updateShortcutFocus(in window: NSWindow?, keyboardOwner: TreeKeyboardOwner?,
                             reopenOwner: WorkspaceWindowModel?) {
        shortcutWindow = window
        shortcutKeyboardOwner = keyboardOwner
        settingsReopenOwner = reopenOwner
    }

    func performSidedShortcut(_ event: NSEvent, settings: AppSettings,
                              application: WorkspaceApplication, in window: NSWindow?) -> Bool {
        guard tracked == nil, event.window == nil || event.window === window,
              let (command, binding) = settings.sidedShortcut(matching: event) else { return false }
        let owner = window.flatMap { application.owner(of: $0) }
        if command.usesScopedShortcut(binding) {
            guard let window, shortcutWindow === window,
                  shortcutKeyboardOwner?.ownsKeyboard(in: window) == true else { return false }
        }
        let reopen = if owner?.isSettingsActive == true, shortcutWindow === window {
            settingsReopenOwner ?? owner
        } else { owner }
        let actions = MainMenuActions(manager: owner, git: owner?.git, reopenOwner: reopen,
                                      settings: settings, openWindow: application.registeredWindowOpener)
        guard let action = actions.action(for: command) else { return false }
        action()
        return true
    }

    func panelEntries(for project: TabWorkspace?) -> [PanelMenuEntry] {
        _ = completedTrackings
        return tracked?.panels ?? PanelMenuEntry.entries(for: project)
    }

    func projectEntries(for projects: [Project]) -> [ProjectMenuEntry] {
        _ = completedTrackings
        return tracked?.projects ?? ProjectMenuEntry.entries(for: projects)
    }

    func beginTracking(project: TabWorkspace?, projects: [Project], windowID: UUID? = nil) {
        tracked = (PanelMenuEntry.entries(for: project, captureDisplay: true),
                   ProjectMenuEntry.entries(for: projects, captureDisplay: true),
                   project?.dock.activeMember, project?.dock.activeWorkItem, (project as? Project)?.id, windowID)
        trackingEpoch &+= 1
    }

    func activePanel(for project: TabWorkspace?) -> DockItem? {
        if let tracked { return tracked.activePanel }
        return project?.dock.activeMember
    }

    func activeWorkPanel(for project: TabWorkspace?) -> DockItem? {
        if let tracked { return tracked.activeWorkPanel }
        return project?.dock.activeWorkItem
    }

    func activeProjectID(for manager: WorkspaceWindowModel?) -> UUID? {
        if let tracked { return tracked.activeProjectID }
        return manager?.selectedProjectID
    }

    func panelDisplay(for item: PanelMenuEntry) -> PanelMenuEntry {
        guard let panels = tracked?.panels else { return item }
        if panels.indices.contains(item.index), panels[item.index].id == item.id { return panels[item.index] }
        return panels.first { $0.id == item.id } ?? item
    }

    func projectDisplay(for item: ProjectMenuEntry) -> ProjectMenuEntry {
        guard let projects = tracked?.projects else { return item }
        if projects.indices.contains(item.index), projects[item.index].id == item.id { return projects[item.index] }
        return projects.first { $0.id == item.id } ?? item
    }

    func endTracking() {
        tracked = nil
        completedTrackings &+= 1
    }
}

/// Menu commands routed to the focused window's manager.
private struct BaileyCommands: Commands {
    let application: WorkspaceApplication
    let menuPresentation: MainMenuPresentation
    private let settings = AppSettings.shared
    @FocusedValue(\.baileyManager) private var focusedManager: WorkspaceWindowModel?
    @FocusedValue(\.baileySettingsReopenOwner) private var settingsReopenOwner: WorkspaceWindowModel?
    @FocusedValue(\.baileyGitModel) private var focusedGitModel: GitStatusModel?
    @FocusedValue(\.baileyPathActions) private var focusedPathActions: FocusedPathActions?
    @FocusedValue(\.baileyShortcutKeyboardOwner) private var shortcutKeyboardOwner: TreeKeyboardOwner?
    @Environment(\.openWindow) private var openWindow
    private var pathActions: FocusedPathActions? {
        manager != nil ? focusedPathActions : nil
    }
    private var fileProjectForMenu: Project? {
        manager?.selectedProject
    }
    private var gitForMenu: GitStatusModel? {
        guard let project = manager?.selectedProject,
              let git = focusedGitModel,
              git.matchesPanelTarget(project.panelContext.identity) else { return nil }
        return git
    }
    private var diffLayoutMenuTitle: String {
        manager?.diffLayoutTarget?.preferences.diffStyle.switchTitle
            ?? String(localized: "Diff Layout", table: "Git")
    }
    private var manager: WorkspaceWindowModel? {
        guard let focusedManager, NSApp.isActive, let window = focusedManager.attachedWindow,
              window === NSApp.keyWindow else { return nil }
        return focusedManager
    }

    private var reopenOwner: WorkspaceWindowModel? {
        guard let manager, manager.attachedWindow?.attachedSheet == nil else { return nil }
        return manager.isSettingsActive ? settingsReopenOwner ?? manager : manager
    }

    // Path actions describe the current selection, not who receives keyboard input.
    private var allowsScopedShortcutOverrides: Bool {
        guard let window = manager?.attachedWindow,
              window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return shortcutKeyboardOwner?.ownsKeyboard(in: window) == true
    }

    private func menuShortcut(_ command: ShortcutCommand) -> KeyboardShortcut? {
        let shortcut = settings.shortcut(for: command, allowingScopedOverrides: allowsScopedShortcutOverrides)
        if manager?.isSettingsActive == true, let shortcut, shortcut.modifiers == .command,
           shortcut.key == "[" || shortcut.key == "]" { return nil }
        return shortcut
    }

    private func positionMenuShortcut(_ family: ShortcutCommand.PositionFamily, at index: Int) -> KeyboardShortcut? {
        settings.positionShortcut(family, at: index, allowingScopedOverrides: allowsScopedShortcutOverrides)
    }

    private var actions: MainMenuActions {
        MainMenuActions(manager: manager, git: gitForMenu, reopenOwner: reopenOwner,
                        settings: settings, openWindow: { openWindow(id: "main") })
    }

    var body: some Commands {
        let _ = menuPresentation.updateShortcutFocus(in: NSApp.keyWindow,
            keyboardOwner: shortcutKeyboardOwner, reopenOwner: settingsReopenOwner)
        let newFileShortcut = menuShortcut(.newFile)
        let newFolderShortcut = menuShortcut(.newFolder)
        let _ = application.registerWindowOpener {
            openWindow(id: "main")
        }
        CommandGroup(replacing: .appSettings) {
            Button(String(localized: "Settings…", table: "Interface")) {
                application.showSettings(in: manager)
            }
            .keyboardShortcut(menuShortcut(.settings))

            Button(DockItem.plugins.label(project: nil)) {
                manager?.showPanel(.plugins)
            }
            .disabled(manager == nil || manager?.attachedWindow?.attachedSheet != nil)
        }
        CommandGroup(replacing: .newItem) {
            Button(String(localized: "New File…", table: "Sidebar")) {
                let action = manager?.newItemAction(isDirectory: false)
                Task { await action?() }
            }
            .keyboardShortcut(newFileShortcut)
            .disabled(manager?.selectedProject == nil)

            Button(String(localized: "New Folder…", table: "Sidebar")) {
                let action = manager?.newItemAction(isDirectory: true)
                Task { await action?() }
            }
            .keyboardShortcut(newFolderShortcut)
            .disabled(manager?.selectedProject == nil)

            Button(String(localized: "Open File…", table: "Interface")) {
                manager?.chooseFiles()
            }
            .keyboardShortcut(menuShortcut(.openFile))
            .disabled(manager == nil)
        }
        CommandGroup(replacing: .help) {
            Button(String(localized: "Bailey Help", table: "Interface")) {
                NSWorkspace.shared.open(URL(string: "https://github.com/chiimagnus/Bailey/issues/new")!)
            }
        }

        CommandGroup(after: .undoRedo) {
            Button(String(localized: "Save", table: "Interface")) {
                manager?.saveSelectedFile()
            }
            .keyboardShortcut(menuShortcut(.saveFile))
            .disabled(manager?.canSaveSelectedFile != true)
        }

        CommandGroup(after: .pasteboard) {
            let tree = manager?.attachedWindow?.firstResponder as? TreeKeyboardView
            Button(String(localized: "Move Here", table: "Sidebar")) {
                NSApp.sendAction(#selector(TreeKeyboardView.moveTo(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(ShortcutCommand.moveFilesHere.defaultShortcut)
            .disabled(tree?.canEditCommand?(.moveTo) != true)

            Button(String(localized: "Deselect", table: "Sidebar")) {
                NSApp.sendAction(#selector(TreeKeyboardView.deselectAll(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(ShortcutCommand.deselect.defaultShortcut)
            .disabled(tree?.canEditCommand?(.deselectAll) != true)

            FocusedPathActions.copyPathButton(absolute: true, canCopy: pathActions?.paths(true).isEmpty == false) {
                pathActions?.copy(absolute: $0)
            }
            FocusedPathActions.copyPathButton(absolute: false, canCopy: pathActions?.paths(false).isEmpty == false) {
                pathActions?.copy(absolute: $0)
            }

            Button(String(localized: "Reveal in Finder", table: "Sidebar")) {
                pathActions?.revealInFinder()
            }
            .keyboardShortcut(menuShortcut(.revealInFinder))
            .disabled(pathActions?.revealablePaths().isEmpty != false)

            Divider()

            Button(String(localized: "Find…", table: "Interface")) {
                manager?.showFind()
            }
            .keyboardShortcut(menuShortcut(.find))
            .disabled(manager?.canFind != true)
        }

        // Frees ⌘P from the default Print item for the command palette.
        CommandGroup(replacing: .printItem) {}

        CommandGroup(replacing: .sidebar) {}

        CommandMenu(WorkspaceMenuTitles.workspace) {
            Button(String(localized: "Command Palette…", table: "Interface")) {
                actions.run(.commandPalette)
            }
            .keyboardShortcut(menuShortcut(.commandPalette))
            .disabled(!actions.enabled(.commandPalette))

            Divider()

            Button(reopenOwner?.reopenMenuTitle ?? String(localized: "Reopen Closed Tab", table: "Interface")) {
                actions.run(.restoreClosedItem)
            }
            .keyboardShortcut(menuShortcut(.restoreClosedItem))
            .disabled(!actions.enabled(.restoreClosedItem))

            Divider()

            if AppSettings.shared.spacesEnabled {
                Menu(WorkspaceMenuTitles.space) {
                    Button(String(localized: "Next Space", table: "Interface")) {
                        actions.run(.nextSpace)
                    }
                    .keyboardShortcut(menuShortcut(.nextSpace))
                    .disabled(!actions.enabled(.nextSpace))

                    Button(String(localized: "Previous Space", table: "Interface")) {
                        actions.run(.previousSpace)
                    }
                    .keyboardShortcut(menuShortcut(.previousSpace))
                    .disabled(!actions.enabled(.previousSpace))

                    if let manager {
                        Divider()

                        ForEach(Array(manager.spaces.enumerated()), id: \.element.id) { index, space in
                            Button(action: {
                                if AppSettings.shared.spacesEnabled { self.manager?.selectSpace(space.id) }
                            }) {
                                ContentMenuLabel(
                                    title: space.displayName,
                                    icon: NSImage.spaceIcon(space),
                                    isSelected: manager.selectedSpaceID == space.id
                                )
                            }
                            .keyboardShortcut(positionMenuShortcut(.space, at: index))
                        }
                    }
                }
            }

            Menu(WorkspaceMenuTitles.project) {
                Button(String(localized: "Add Projects…", table: "Interface")) {
                    actions.run(.addProjects)
                }
                .keyboardShortcut(menuShortcut(.addProjects))
                .disabled(!actions.enabled(.addProjects))

                Button(String(localized: "Add SSH Files or Projects…", table: "Interface")) {
                    actions.run(.addSSHItems)
                }
                .keyboardShortcut(menuShortcut(.addSSHItems))
                .disabled(!actions.enabled(.addSSHItems))

                Divider()

                Button(String(localized: "Next Project", table: "Interface")) {
                    actions.run(.nextProject)
                }
                .keyboardShortcut(menuShortcut(.nextProject))
                .disabled(!actions.enabled(.nextProject))

                Button(String(localized: "Previous Project", table: "Interface")) {
                    actions.run(.previousProject)
                }
                .keyboardShortcut(menuShortcut(.previousProject))
                .disabled(!actions.enabled(.previousProject))

                Button(String(localized: "Close Project", table: "Sidebar")) {
                    actions.run(.closeProject)
                }
                .keyboardShortcut(menuShortcut(.closeProject))
                .disabled(!actions.enabled(.closeProject))

                if let manager, manager.selectedProject != nil, !manager.windowTabs.tabs.isEmpty {
                    Button(String(localized: "Window Tabs", table: "Interface")) {
                        manager.showWindowTabs()
                    }
                }

                let entries = menuPresentation.projectEntries(for: manager?.displayedProjects ?? [])
                if !entries.isEmpty {
                    Divider()

                    let windowID = menuPresentation.tracked?.windowID ?? manager?.settingsIdentity
                    ForEach(entries) { item in
                        Button(action: {
                            guard let manager, manager.settingsIdentity == windowID else { return }
                            manager.activateProjectSelection(id: item.id)
                        }) {
                            ProjectMenuLabel(item: item, presentation: menuPresentation, manager: manager)
                        }
                        .keyboardShortcut(positionMenuShortcut(.project, at: item.index))
                    }
                }
            }

            Menu(WorkspaceMenuTitles.tabs) {
                Button(String(localized: "Next Tab", table: "Interface")) {
                    actions.run(.nextTab)
                }
                .keyboardShortcut(manager == nil ? nil : menuShortcut(.nextTab))
                .disabled(!actions.enabled(.nextTab))

                Button(String(localized: "Previous Tab", table: "Interface")) {
                    actions.run(.previousTab)
                }
                .keyboardShortcut(manager == nil ? nil : menuShortcut(.previousTab))
                .disabled(!actions.enabled(.previousTab))

                Button(String(localized: "Switch Recent Tab", table: "Interface")) {
                    if let manager {
                        manager.tabSwitcher.cycle(in: manager, reverse: false, holdingControl: NSEvent.modifierFlags.contains(.control))
                    }
                }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(manager?.canSwitchRecentTabs != true)

                Button(String(localized: "Switch Recent Tab Backward", table: "Interface")) {
                    if let manager {
                        manager.tabSwitcher.cycle(in: manager, reverse: true, holdingControl: NSEvent.modifierFlags.contains(.control))
                    }
                }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(manager?.canSwitchRecentTabs != true)

                let entries = menuPresentation.panelEntries(for: manager?.activeTabWorkspace)
                if !entries.isEmpty {
                    Divider()

                    let windowID = menuPresentation.tracked?.windowID ?? manager?.settingsIdentity
                    ForEach(entries) { item in
                        Button(action: {
                            guard let manager, manager.settingsIdentity == windowID,
                                  manager.activeTabWorkspace.id == item.workspaceID else { return }
                            manager.selectPanel(item.id)
                        }) {
                            PanelMenuLabel(item: item, presentation: menuPresentation, project: manager?.activeTabWorkspace)
                        }
                        .keyboardShortcut(positionMenuShortcut(.tab, at: item.index))
                    }
                }
            }

            Divider()

            Button(action: { actions.run(.showFiles) }) {
                ToolMenuLabel(item: .files, title: String(localized: "File Manager", table: "Sidebar"),
                              project: manager?.activeTabWorkspace, presentation: menuPresentation)
            }
            .keyboardShortcut(menuShortcut(.showFiles))
            .disabled(!actions.enabled(.showFiles))

            Button(action: { actions.run(.showGit) }) {
                ToolMenuLabel(item: .git, title: String(localized: "Git Manager", table: "Sidebar"),
                              project: manager?.activeTabWorkspace, presentation: menuPresentation)
            }
            .keyboardShortcut(menuShortcut(.showGit))
            .disabled(!actions.enabled(.showGit))

            if let dock = manager?.activeTabWorkspace.dock {
                let node = dock.root
                let hidden = dock.hiddenGroupIDs(in: node)
                ForEach([DockSide.left, .right], id: \.self) { side in
                    let groups = node.sideGroups(side)
                    if !groups.isEmpty {
                        Button(side.toggleTitle(collapsed: !groups.isDisjoint(with: hidden))) {
                            actions.run(side.shortcutCommand)
                        }
                        .keyboardShortcut(menuShortcut(side.shortcutCommand))
                        .disabled(!actions.enabled(side.shortcutCommand))
                    }
                }
            }
        }

        CommandGroup(after: .saveItem) {
            let previewTitle = manager?.filePreviewMenuTitle
            let togglePreview = Button(previewTitle ?? FilePreviewMode.preview.title) {
                actions.run(.togglePreview)
            }
            .keyboardShortcut(menuShortcut(.togglePreview))
            .disabled(!actions.enabled(.togglePreview))
            let sideBySide = Button(FilePreviewMode.sideBySide.title) {
                actions.run(.sideBySidePreview)
            }
            .keyboardShortcut(menuShortcut(.sideBySidePreview))
            .disabled(!actions.enabled(.sideBySidePreview))
            if settings.usesDefaultPreviewAlternate {
                togglePreview.modifierKeyAlternate(.option) { sideBySide }
            } else {
                togglePreview
                sideBySide
            }

            Divider()

            if manager?.showsWorksheetCSVExport == true {
                Button(String(localized: "Export Worksheet as CSV…", table: "Editor")) {
                    manager?.exportWorksheetCSV()
                }
                .disabled(manager?.canExportWorksheetCSV != true)
            }

            let encodingMenu = manager?.fileEncodingMenu
            Menu(String(localized: "Reopen with Encoding", table: "Editor")) {
                if let name = encodingMenu?.current?.name {
                    Text(String(localized: "Encoding: \(name)", table: "Editor",
                                comment: "Shows the current text encoding in the File menu."))
                }
                Button(String(localized: "Automatic", table: "Editor")) {
                    manager?.reopenSelectedFile(using: nil)
                }
                ForEach(TextFileEncoding.choices, id: \.self) { encoding in
                    Button(encoding.name) { manager?.reopenSelectedFile(using: encoding) }
                }
            }
            .disabled(encodingMenu?.canReopen != true)
            Menu(String(localized: "Save with Encoding", table: "Editor")) {
                ForEach(TextFileEncoding.choices, id: \.self) { encoding in
                    Button(encoding.name) { manager?.saveSelectedFile(using: encoding) }
                }
            }
            .disabled(encodingMenu?.canSave != true)

            Divider()

            Button(fileProjectForMenu?.fileTree.showExcluded == true
                ? String(localized: "Hide Excluded Files", table: "Sidebar")
                : String(localized: "Show Excluded Files", table: "Sidebar")) {
                actions.run(.toggleExcludedFiles)
            }
            .keyboardShortcut(menuShortcut(.toggleExcludedFiles))
            .disabled(!actions.enabled(.toggleExcludedFiles))

            Divider()

            Menu(String(localized: "Git", table: "Settings")) {
                Button(String(localized: "Stage All Changes", table: "Sidebar")) {
                    actions.run(.stageAll)
                }
                .keyboardShortcut(menuShortcut(.stageAll))
                .disabled(!actions.enabled(.stageAll))

                Button(gitForMenu?.defaultCommitTitle ?? String(localized: "Commit", table: "Sidebar")) {
                    actions.run(.commit)
                }
                .keyboardShortcut(menuShortcut(.commit))
                .disabled(!actions.enabled(.commit))

                Button(String(localized: "Refresh Git Status", table: "Sidebar")) {
                    gitForMenu?.refresh()
                }
                .disabled(gitForMenu.map { !$0.canRefresh || $0.isBusy || $0.isResolvingInitialStatus } ?? true)

                Divider()

                Button(diffLayoutMenuTitle) {
                    actions.run(.diffLayout)
                }
                .keyboardShortcut(menuShortcut(.diffLayout))
                .disabled(!actions.enabled(.diffLayout))
            }
        }

        CommandMenu(String(localized: "Terminal", table: "Terminal")) {
            Button(String(localized: "New Terminal", table: "Interface")) {
                actions.run(.newTerminal)
            }
            .keyboardShortcut(menuShortcut(.newTerminal))
            .disabled(!actions.enabled(.newTerminal))

            Divider()

            Button(String(localized: "Clear Terminal", table: "Interface")) {
                actions.run(.clearTerminal)
            }
            .keyboardShortcut(menuShortcut(.clearTerminal))
            .disabled(!actions.enabled(.clearTerminal))
        }

        CommandMenu(String(localized: "Browser", table: "Browser")) {
            Button(String(localized: "New Browser Tab", table: "Interface")) {
                actions.run(.newBrowserTab)
            }
            .keyboardShortcut(menuShortcut(.newBrowserTab))
            .disabled(!actions.enabled(.newBrowserTab))

            Divider()

            Button(String(localized: "Focus Address Bar", table: "Interface")) {
                actions.run(.focusAddressBar)
            }
            .keyboardShortcut(menuShortcut(.focusAddressBar))
            .disabled(!actions.enabled(.focusAddressBar))

            Button(String(localized: "Reload Page", table: "Interface")) {
                actions.run(.reloadPage)
            }
            .keyboardShortcut(menuShortcut(.reloadPage))
            .disabled(!actions.enabled(.reloadPage))

            Button(String(localized: "Stop Loading", table: "Interface")) {
                actions.run(.stopLoading)
            }
            .keyboardShortcut(menuShortcut(.stopLoading))
            .disabled(!actions.enabled(.stopLoading))

            Divider()

            Button(String(localized: "Open in Default Browser", table: "Interface")) {
                actions.run(.openInDefaultBrowser)
            }
            .keyboardShortcut(menuShortcut(.openInDefaultBrowser))
            .disabled(!actions.enabled(.openInDefaultBrowser))
        }

        CommandGroup(before: .windowArrangement) {
            Button(String(localized: "New Window", table: "Interface")) {
                actions.run(.newWindow)
            }
            .keyboardShortcut(menuShortcut(.newWindow))

            Button(
                String(localized: NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
                    ? "Exit Full Screen" : "Enter Full Screen", table: "Interface")
            ) {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }
            .keyboardShortcut("f", modifiers: [.command, .control])
            .disabled(NSApp.keyWindow == nil)

            Divider()

            Button(String(localized: "Zoom In", table: "Interface")) {
                actions.run(.zoomIn)
            }
            .keyboardShortcut(menuShortcut(.zoomIn))
            .disabled(!actions.enabled(.zoomIn))

            Button(String(localized: "Zoom Out", table: "Interface")) {
                actions.run(.zoomOut)
            }
            .keyboardShortcut(menuShortcut(.zoomOut))
            .disabled(!actions.enabled(.zoomOut))

            Button(String(localized: "Reset Zoom", table: "Interface")) {
                actions.run(.resetZoom)
            }
            .keyboardShortcut(menuShortcut(.resetZoom))
            .disabled(!actions.enabled(.resetZoom))
        }
    }
}

private struct ToolMenuLabel: View {
    let item: DockItem
    let title: String
    let project: TabWorkspace?
    let presentation: MainMenuPresentation

    var body: some View {
        let _ = presentation.trackingEpoch
        ContentMenuLabel(title: title,
                         icon: NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) ?? NSImage(),
                         isSelected: presentation.activePanel(for: project) == item)
    }
}

private struct PanelMenuLabel: View {
    let item: PanelMenuEntry
    let presentation: MainMenuPresentation
    let project: TabWorkspace?

    var body: some View {
        let _ = presentation.trackingEpoch
        let display = presentation.panelDisplay(for: item)
        ContentMenuLabel(title: display.title, icon: display.icon,
                         isSelected: presentation.activeWorkPanel(for: project) == item.id)
    }
}

private struct ProjectMenuLabel: View {
    let item: ProjectMenuEntry
    let presentation: MainMenuPresentation
    let manager: WorkspaceWindowModel?

    var body: some View {
        let _ = presentation.trackingEpoch
        let display = presentation.projectDisplay(for: item)
        let active = presentation.activeProjectID(for: manager)
        ContentMenuLabel(title: display.title, icon: display.icon, isSelected: active == item.id)
    }
}

struct PanelMenuEntry: Identifiable {
    let id: DockItem
    let workspaceID: UUID
    let index: Int
    private weak var liveTab: PaneTab?
    private weak var liveProject: TabWorkspace?
    private let capturedDisplay: (title: String, icon: NSImage)?

    var title: String { capturedDisplay?.title ?? liveTab?.displayTitle ?? id.label(project: liveProject) }
    var icon: NSImage { capturedDisplay?.icon ?? Self.icon(for: liveTab, item: id) }

    init(item: DockItem, tab: PaneTab?, project: TabWorkspace, index: Int, captureDisplay: Bool) {
        id = item
        workspaceID = project.id
        self.index = index
        liveTab = captureDisplay ? nil : tab
        liveProject = captureDisplay ? nil : project
        capturedDisplay = captureDisplay
            ? (tab?.displayTitle ?? item.label(project: project), Self.icon(for: tab, item: item)) : nil
    }

    private static func icon(for tab: PaneTab?, item: DockItem) -> NSImage {
        guard let tab else { return NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil) ?? NSImage() }
        if let path = tab.content.fileIconPath {
            let fileIconPath = path.lowercased().hasSuffix(".md") ? "file.md" : path
            return MaterialFileIcon.image(forPath: fileIconPath)
        }
        if case .browser(let browser) = tab.content, let favicon = browser.favicon {
            return favicon
        }
        return NSImage(systemSymbolName: tab.content.systemImage, accessibilityDescription: nil) ?? NSImage()
    }

    static func entries(for project: TabWorkspace?, captureDisplay: Bool = false) -> [Self] {
        guard let project else { return [] }
        let tabsByID = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, $0) })
        return project.dock.workEntries.enumerated().map { index, entry in
            Self(item: entry.id, tab: entry.id.tabID.flatMap { tabsByID[$0] },
                 project: project, index: index, captureDisplay: captureDisplay)
        }
    }
}

struct ProjectMenuEntry: Identifiable {
    let id: UUID
    let index: Int
    private weak var liveProject: Project?
    private let capturedDisplay: (title: String, icon: NSImage)?

    var title: String { capturedDisplay?.title ?? liveProject?.name ?? "" }
    var icon: NSImage { capturedDisplay?.icon ?? liveProject.map(Self.icon(for:)) ?? NSImage() }

    init(project: Project, index: Int, captureDisplay: Bool = false) {
        id = project.id
        self.index = index
        liveProject = captureDisplay ? nil : project
        capturedDisplay = captureDisplay ? (project.name, Self.icon(for: project)) : nil
    }

    private static func icon(for project: Project) -> NSImage {
        NSImage(
            systemSymbolName: project.sshHost == nil ? "folder" : "network",
            accessibilityDescription: nil
        ) ?? NSImage()
    }

    static func entries(for projects: [Project], captureDisplay: Bool = false) -> [Self] {
        projects.enumerated().map {
            Self(project: $0.element, index: $0.offset, captureDisplay: captureDisplay)
        }
    }
}

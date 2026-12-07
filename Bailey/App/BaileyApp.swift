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

        Window(Text("Settings", tableName: "Settings"), id: SettingsView.windowID) {
            SettingsView(application: applicationDelegate.workspace)
        }
        .defaultSize(width: SettingsView.windowWidth, height: 560)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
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
        _ file: FileTab, in project: Project,
        isValid: @escaping () -> Bool
    ) -> Self {
        let paths: (Bool) -> [String] = { [weak file, weak project] absolute in
            guard let file, let project,
                  project.tabs.contains(where: { $0.content.id == file.id }),
                  isValid() else { return [] }
            if absolute { return [file.path] }
            guard file.workspaceIdentity == project.workspaceIdentity else { return [] }
            return relativePaths([file.path], in: project.customDirectory)
        }
        return Self(paths: paths, revealablePaths: { [weak file] in
            guard let file, file.workspaceIdentity == nil else { return [] }
            return paths(true)
        })
    }

    /// Git worktree targets use the same base as the project's Files panel.
    static func worktree(in project: Project, paths: @escaping () -> [String]) -> Self {
        Self(paths: { absolute in
            let targets = paths()
            guard !absolute else { return targets }
            return relativePaths(targets, in: project.customDirectory)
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
        Self.copyPathMenu(multiple: multiple, canCopyRelative: !paths(false).isEmpty,
                          perform: { copy(absolute: $0) })
    }

    @ViewBuilder
    static func copyPathMenu(
        multiple: Bool = false, canCopyRelative: Bool = true, perform: @escaping (Bool) -> Void
    ) -> some View {
        Button(multiple ? String(localized: "Copy Paths", table: "Sidebar")
                        : String(localized: "Copy Path", table: "Sidebar")) {
            perform(true)
        }
        .keyboardShortcut(PathMenuShortcut.copyAbsolute)
        .modifierKeyAlternate([.option, .shift]) {
            Button(multiple ? String(localized: "Copy Relative Paths", table: "Sidebar")
                            : String(localized: "Copy Relative Path", table: "Sidebar")) {
                perform(false)
            }
            .keyboardShortcut(PathMenuShortcut.copyRelative)
            .disabled(!canCopyRelative)
        }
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
}

// Both SwiftUI's commands and AppKit's tracking refer to the same localized menu paths.
enum WorkspaceMenuTitles {
    static var workspace: String { String(localized: "Workspace", table: "Settings") }
    static var space: String { String(localized: "Space", table: "Interface") }
    static var project: String { String(localized: "Project", table: "Interface") }
    static var tabs: String { String(localized: "Tabs", table: "Interface") }
}

/// Presentation snapshots live only while AppKit tracks an open system menu.
@MainActor
@Observable
final class MainMenuPresentation {
    // Only menu rows refresh during tracking; rebuilding Commands would drop native Window items.
    @ObservationIgnored private(set) var tracked: (
        panels: [PanelMenuEntry], projects: [ProjectMenuEntry],
        activePanel: DockItem?, activeProjectID: UUID?
    )?
    private var completedTrackings = 0
    private(set) var trackingEpoch = 0

    func panelEntries(for project: Project?) -> [PanelMenuEntry] {
        _ = completedTrackings
        return tracked?.panels ?? PanelMenuEntry.entries(for: project)
    }

    func projectEntries(for projects: [Project]) -> [ProjectMenuEntry] {
        _ = completedTrackings
        return tracked?.projects ?? ProjectMenuEntry.entries(for: projects)
    }

    func beginTracking(project: Project?, projects: [Project]) {
        tracked = (PanelMenuEntry.entries(for: project, captureDisplay: true),
                   ProjectMenuEntry.entries(for: projects, captureDisplay: true),
                   project?.dock.activeGroup?.selected, project?.id)
        trackingEpoch &+= 1
    }

    func activePanel(for project: Project?) -> DockItem? {
        if let tracked { return tracked.activePanel }
        return project?.dock.activeGroup?.selected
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
        guard let focusedManager, NSApp.isActive,
              focusedManager.attachedWindow === NSApp.keyWindow else { return nil }
        return focusedManager
    }

    private var reopenOwner: WorkspaceWindowModel? {
        if let manager { return manager }
        guard NSApp.isActive, NSApp.keyWindow?.attachedSheet == nil else { return nil }
        return settingsReopenOwner
    }

    var body: some Commands {
        let newFileShortcut = settings.shortcut(for: .newFile)
        let newFolderShortcut = settings.shortcut(for: .newFolder)
        let _ = application.registerWindowOpener {
            openWindow(id: "main")
        }
        CommandGroup(replacing: .appSettings) {
            Button(String(localized: "Settings…", table: "Interface")) {
                openWindow(id: SettingsView.windowID)
            }
            .keyboardShortcut(settings.shortcut(for: .settings))
        }
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .saveItem) {}
        CommandGroup(replacing: .help) {
            Button(String(localized: "Bailey Help", table: "Interface")) {
                NSWorkspace.shared.open(URL(string: "https://github.com/chiimagnus/Bailey/issues/new")!)
            }
        }

        CommandGroup(after: .undoRedo) {
            Button(String(localized: "Save", table: "Interface")) {
                manager?.saveSelectedFile()
            }
            .keyboardShortcut(settings.shortcut(for: .saveFile))
            .disabled(manager?.canSaveSelectedFile != true)
        }

        CommandGroup(after: .pasteboard) {
            let tree = manager?.attachedWindow?.firstResponder as? TreeKeyboardView
            Button(String(localized: "Move Here", table: "Sidebar")) {
                NSApp.sendAction(#selector(TreeKeyboardView.moveTo(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("v", modifiers: [.command, .option])
            .disabled(tree?.canEditCommand?(.moveTo) != true)

            Button(String(localized: "Deselect", table: "Sidebar")) {
                NSApp.sendAction(#selector(TreeKeyboardView.deselectAll(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("a", modifiers: [.command, .option])
            .disabled(tree?.canEditCommand?(.deselectAll) != true)

            Button(String(localized: "Copy Path", table: "Sidebar")) {
                pathActions?.copy(absolute: true)
            }
            .keyboardShortcut(PathMenuShortcut.copyAbsolute)
            .disabled(pathActions?.paths(true).isEmpty != false)

            Button(String(localized: "Copy Relative Path", table: "Sidebar")) {
                pathActions?.copy(absolute: false)
            }
            .keyboardShortcut(PathMenuShortcut.copyRelative)
            .disabled(pathActions?.paths(false).isEmpty != false)

            Divider()

            Button(String(localized: "Find…", table: "Interface")) {
                manager?.showFind()
            }
            .keyboardShortcut(settings.shortcut(for: .find))
            .disabled(manager?.canFind != true)
        }

        // Frees ⌘P from the default Print item for the command palette.
        CommandGroup(replacing: .printItem) {}

        CommandGroup(replacing: .sidebar) {}

        CommandMenu(WorkspaceMenuTitles.workspace) {
            Button(String(localized: "Command Palette…", table: "Interface")) {
                manager?.toggleCommandPalette()
            }
            .keyboardShortcut(settings.shortcut(for: .commandPalette))
            .disabled(manager == nil)

            Divider()

            Button(String(localized: "Close Tab", table: "Interface")) {
                let owner = manager ?? NSApp.keyWindow.flatMap { application.owner(of: $0) }
                if let owner { owner.closeActivePanelOrWindow() }
                else { NSApp.keyWindow?.performClose(nil) }
            }
            .keyboardShortcut("w", modifiers: .command)
            .modifierKeyAlternate(.option) {
                Button(String(localized: "Close Other Tabs", table: "Interface")) {
                    manager?.closeOtherPanels()
                }
                .disabled(manager?.canCloseOtherPanels != true)
            }

            Button(reopenOwner?.reopenMenuTitle ?? String(localized: "Reopen Closed Tab", table: "Interface")) {
                reopenOwner?.reopenLastClosed()
            }
            .keyboardShortcut(settings.shortcut(for: .restoreClosedItem))
            .disabled(reopenOwner?.canReopenLastClosed != true)

            Divider()

            if AppSettings.shared.spacesEnabled {
                Menu(WorkspaceMenuTitles.space) {
                    Button(String(localized: "Next Space", table: "Interface")) {
                        manager?.selectAdjacentSpace(backward: false)
                    }
                    .keyboardShortcut(settings.shortcut(for: .nextSpace))
                    .disabled((manager?.spaces.count ?? 0) < 2)

                    Button(String(localized: "Previous Space", table: "Interface")) {
                        manager?.selectAdjacentSpace(backward: true)
                    }
                    .keyboardShortcut(settings.shortcut(for: .previousSpace))
                    .disabled((manager?.spaces.count ?? 0) < 2)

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
                            .keyboardShortcut(WorkspaceWindowModel.Space.directShortcut(at: index))
                        }
                    }
                }
            }

            Menu(WorkspaceMenuTitles.project) {
                Button(String(localized: "Add Projects…", table: "Interface")) {
                    manager?.chooseFolders()
                }
                .keyboardShortcut(settings.shortcut(for: .addProjects))
                .disabled(manager == nil)

                Button(String(localized: "Add SSH Files or Projects…", table: "Interface")) {
                    manager?.chooseSSHItems()
                }
                .disabled(manager == nil)

                Divider()

                Button(String(localized: "Next Project", table: "Interface")) {
                    manager?.selectNextProject(inActiveSpace: AppSettings.shared.spacesEnabled)
                }
                .keyboardShortcut(settings.shortcut(for: .nextProject))
                .disabled((manager?.displayedProjects.count ?? 0) < 2)

                Button(String(localized: "Previous Project", table: "Interface")) {
                    manager?.selectPreviousProject(inActiveSpace: AppSettings.shared.spacesEnabled)
                }
                .keyboardShortcut(settings.shortcut(for: .previousProject))
                .disabled((manager?.displayedProjects.count ?? 0) < 2)

                Button(String(localized: "Close Project", table: "Sidebar")) {
                    if let project = manager?.selectedProject { manager?.close(project) }
                }
                .disabled(manager?.selectedProject == nil)

                let entries = menuPresentation.projectEntries(for: manager?.displayedProjects ?? [])
                if !entries.isEmpty {
                    Divider()

                    ForEach(entries) { item in
                        Button(action: {
                            if let manager, manager.displayedProjects.contains(where: { $0.id == item.id }) {
                                manager.selectProject(id: item.id)
                            }
                        }) {
                            ProjectMenuLabel(item: item, presentation: menuPresentation, manager: manager)
                        }
                        .keyboardShortcut(item.index < 9
                            ? KeyboardShortcut(KeyEquivalent(Character("\(item.index + 1)")), modifiers: .command)
                            : nil)
                    }
                }
            }

            Menu(WorkspaceMenuTitles.tabs) {
                Button(String(localized: "Next Tab", table: "Interface")) {
                    manager?.selectNextPanel()
                }
                .keyboardShortcut(settings.shortcut(for: .nextTab))
                .disabled((manager?.selectedProject?.dock.tabOrder.count ?? 0) < 2)

                Button(String(localized: "Previous Tab", table: "Interface")) {
                    manager?.selectPreviousPanel()
                }
                .keyboardShortcut(settings.shortcut(for: .previousTab))
                .disabled((manager?.selectedProject?.dock.tabOrder.count ?? 0) < 2)

                Button(String(localized: "Switch Recent Tab", table: "Interface")) {
                    if let manager { manager.tabSwitcher.cycle(in: manager, reverse: false) }
                }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled((manager?.selectedProject?.tabs.count ?? 0) < 2)

                Button(String(localized: "Switch Recent Tab Backward", table: "Interface")) {
                    if let manager { manager.tabSwitcher.cycle(in: manager, reverse: true) }
                }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled((manager?.selectedProject?.tabs.count ?? 0) < 2)

                let entries = menuPresentation.panelEntries(for: manager?.selectedProject)
                if !entries.isEmpty {
                    Divider()

                    ForEach(entries) { item in
                        Button(action: { manager?.selectPanel(item.id) }) {
                            PanelMenuLabel(item: item, presentation: menuPresentation, project: manager?.selectedProject)
                        }
                        .keyboardShortcut(item.index < 9
                            ? KeyboardShortcut(KeyEquivalent(Character("\(item.index + 1)")), modifiers: .control)
                            : nil)
                    }
                }
            }

            Divider()

            Button {
                manager?.showPanel(.projects)
            } label: {
                ToolMenuLabel(item: .projects, title: String(localized: "Projects Tab", table: "Interface"),
                              project: manager?.selectedProject, presentation: menuPresentation)
            }
            .disabled(manager == nil)

            Button(action: { manager?.showPanel(.files) }) {
                ToolMenuLabel(item: .files, title: String(localized: "File Manager", table: "Sidebar"),
                              project: manager?.selectedProject, presentation: menuPresentation)
            }
            .keyboardShortcut(settings.shortcut(for: .showFiles))
            .disabled(manager?.selectedProject == nil)

            Button(action: { manager?.showPanel(.git) }) {
                ToolMenuLabel(item: .git, title: String(localized: "Git Manager", table: "Sidebar"),
                              project: manager?.selectedProject, presentation: menuPresentation)
            }
            .keyboardShortcut(settings.shortcut(for: .showGit))
            .disabled(manager?.selectedProject == nil)
        }

        CommandMenu(String(localized: "File", table: "Interface")) {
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
            .keyboardShortcut(settings.shortcut(for: .openFile))
            .disabled(manager?.selectedProject == nil)

            Divider()

            let previewTitle = manager?.filePreviewMenuTitle
            Button(previewTitle ?? FilePreviewMode.preview.title) {
                manager?.toggleFilePreview()
            }
            .keyboardShortcut(FilePreviewMode.toggleShortcut)
            .disabled(previewTitle == nil)
            .modifierKeyAlternate(.option) {
                Button(FilePreviewMode.sideBySide.title) {
                    manager?.showFilePreviewSideBySide()
                }
                .keyboardShortcut(FilePreviewMode.sideBySideShortcut)
                .disabled(manager?.canShowFilePreviewSideBySide != true)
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

            Button(String(localized: "Reveal in Finder", table: "Sidebar")) {
                pathActions?.revealInFinder()
            }
            .keyboardShortcut(PathMenuShortcut.reveal)
            .disabled(pathActions?.revealablePaths().isEmpty != false)

            Button(fileProjectForMenu?.fileTree.showExcluded == true
                ? String(localized: "Hide Excluded Files", table: "Sidebar")
                : String(localized: "Show Excluded Files", table: "Sidebar")) {
                manager?.toggleExcludedFiles()
            }
            .disabled(fileProjectForMenu == nil)

            Divider()

            Menu(String(localized: "Git", table: "Settings")) {
                Button(String(localized: "Stage All Changes", table: "Sidebar")) {
                    guard let git = gitForMenu, git.canStageAllChanges else { return }
                    git.stageAll()
                }
                .keyboardShortcut(settings.shortcut(for: .stageAll))
                .disabled(gitForMenu?.canStageAllChanges != true)

                Button(gitForMenu?.defaultCommitTitle ?? String(localized: "Commit", table: "Sidebar")) {
                    guard let git = gitForMenu, git.canCommit else { return }
                    git.commit(message: git.commitMessage, includeAll: false)
                }
                .keyboardShortcut(GitPanel.commitShortcut)
                .disabled(gitForMenu?.canCommit != true)
            }

            Divider()

            Button(diffLayoutMenuTitle) {
                manager?.toggleDiffLayout()
            }
            .keyboardShortcut(settings.shortcut(for: .diffLayout))
            .disabled(manager?.diffLayoutTarget == nil)
        }

        CommandMenu(String(localized: "Terminal", table: "Terminal")) {
            Button(String(localized: "New Terminal", table: "Interface")) {
                manager?.newSession()
            }
            .keyboardShortcut(settings.shortcut(for: .newTerminal))
            .disabled(manager?.selectedProject == nil)

            Divider()

            Button(String(localized: "Clear Terminal", table: "Interface")) {
                manager?.clearActiveTerminal()
            }
            .keyboardShortcut(settings.shortcut(for: .clearTerminal))
            .disabled(manager?.canClearActiveTerminal != true)
        }

        CommandMenu(String(localized: "Browser", table: "Browser")) {
            Button(String(localized: "New Browser Tab", table: "Interface")) {
                manager?.newBrowserTab()
            }
            .disabled(manager?.selectedProject == nil)

            Divider()

            Button(String(localized: "Focus Address Bar", table: "Interface")) {
                manager?.focusBrowserAddressBar()
            }
            .keyboardShortcut(settings.shortcut(for: .focusAddressBar))
            .disabled(manager?.hasSelectedBrowser != true)

            Button(String(localized: "Reload Page", table: "Interface")) {
                manager?.reloadSelectedBrowser()
            }
            .keyboardShortcut(settings.shortcut(for: .reloadPage))
            .disabled(manager?.hasSelectedBrowser != true)

            Button(String(localized: "Stop Loading", table: "Interface")) {
                manager?.stopSelectedBrowser()
            }
            .disabled(manager?.hasSelectedBrowser != true)

            Divider()

            Button(String(localized: "Open in Default Browser", table: "Interface")) {
                manager?.openSelectedPageInDefaultBrowser()
            }
            .disabled(manager?.hasSelectedBrowser != true)
        }

        CommandGroup(before: .windowArrangement) {
            Button(String(localized: "New Window", table: "Interface")) {
                openWindow(id: "main")
            }
            .keyboardShortcut(settings.shortcut(for: .newWindow))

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
                manager?.zoomContent(.increase)
            }
            .keyboardShortcut(settings.shortcut(for: .zoomIn))
            .disabled(manager?.canZoomContent != true)

            Button(String(localized: "Zoom Out", table: "Interface")) {
                manager?.zoomContent(.decrease)
            }
            .keyboardShortcut(settings.shortcut(for: .zoomOut))
            .disabled(manager?.canZoomContent != true)

            Button(String(localized: "Reset Zoom", table: "Interface")) {
                manager?.zoomContent(.reset)
            }
            .keyboardShortcut(settings.shortcut(for: .resetZoom))
            .disabled(manager?.canZoomContent != true)
        }
    }
}

private struct ContentMenuLabel: View {
    let title: String
    let icon: NSImage
    let isSelected: Bool

    var body: some View {
        var text = AttributedString(title)
        if isSelected { text.foregroundColor = Color(nsColor: .controlAccentColor) }
        let image = isSelected && icon.isTemplate
            ? icon.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor])) ?? icon : icon
        return Label {
            Text(text)
        } icon: {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        }
        .labelStyle(.titleAndIcon)
    }
}

private struct ToolMenuLabel: View {
    let item: DockItem
    let title: String
    let project: Project?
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
    let project: Project?

    var body: some View {
        let _ = presentation.trackingEpoch
        let display = presentation.panelDisplay(for: item)
        let active = presentation.activePanel(for: project)
        ContentMenuLabel(title: display.title, icon: display.icon,
                         isSelected: active?.contentTabID == item.id.tabID)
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
    let index: Int
    private let tab: PaneTab
    private let capturedDisplay: (title: String, icon: NSImage)?

    var title: String { capturedDisplay?.title ?? tab.displayTitle }
    var icon: NSImage { capturedDisplay?.icon ?? Self.icon(for: tab) }

    init(tab: PaneTab, index: Int, captureDisplay: Bool = false) {
        id = .tab(tab.id)
        self.index = index
        self.tab = tab
        capturedDisplay = captureDisplay ? (tab.displayTitle, Self.icon(for: tab)) : nil
    }

    private static func icon(for tab: PaneTab) -> NSImage {
        if let path = tab.content.fileIconPath {
            let fileIconPath = path.lowercased().hasSuffix(".md") ? "file.md" : path
            return MaterialFileIcon.image(forPath: fileIconPath)
        }
        if case .browser(let browser) = tab.content, let favicon = browser.favicon {
            return favicon
        }
        return NSImage(systemSymbolName: tab.content.systemImage, accessibilityDescription: nil) ?? NSImage()
    }

    static func entries(for project: Project?, captureDisplay: Bool = false) -> [Self] {
        guard let project else { return [] }
        let tabsByID = Dictionary(uniqueKeysWithValues: project.tabs.map { ($0.id, $0) })
        return project.dock.tabOrder.compactMap { tabsByID[$0] }.enumerated().map {
            Self(tab: $0.element, index: $0.offset, captureDisplay: captureDisplay)
        }
    }
}

struct ProjectMenuEntry: Identifiable {
    let id: UUID
    let index: Int
    private let project: Project
    private let capturedDisplay: (title: String, icon: NSImage)?

    var title: String { capturedDisplay?.title ?? project.name }
    var icon: NSImage { capturedDisplay?.icon ?? Self.icon(for: project) }

    init(project: Project, index: Int, captureDisplay: Bool = false) {
        id = project.id
        self.index = index
        self.project = project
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

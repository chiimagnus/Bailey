import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    private let themeChanges = Theme.changes
    let manager: WorkspaceWindowModel
    @Environment(\.colorScheme) private var colorScheme
    private var tabSwitcher: TabSwitcherController { manager.tabSwitcher }
    private var git: GitStatusModel { manager.git }

    var body: some View {
        let _ = themeChanges.revision
        WorkspaceDockView(manager: manager, git: git)
        .ignoresSafeArea()
        .overlay {
            if manager.isCommandPaletteVisible {
                CommandPaletteView(manager: manager)
            }
        }
        .overlay {
            if manager.isSSHFolderPickerVisible {
                SSHFolderPickerView(
                    hosts: SSHHostConfiguration.aliases(),
                    onCancel: { manager.dismissSSHFolderPicker() },
                    onChoose: { host, folder in
                        manager.addSSHFolderFromPicker(host: host, path: folder)
                    }
                )
                .onDisappear { manager.restoreFocusAfterSSHFolderPicker() }
            }
        }
        .overlay {
            let workspace = manager.activeTabWorkspace
            if tabSwitcher.isPresented, tabSwitcher.isPreviewing(workspace) {
                TabSwitcherOverlay(project: workspace, controller: tabSwitcher)
                    .id(tabSwitcher.presentationID)
                    .zIndex(10)
            }
        }
        .onChange(of: tabSwitcher.isPresented && !tabSwitcher.isPreviewing(manager.activeTabWorkspace)) { _, invalid in
            if invalid { tabSwitcher.reconcile() }
        }
        .background {
            TabSwitcherEventMonitor(controller: tabSwitcher)
                .frame(width: 0, height: 0)
        }
        .background(WindowChromeAccessor(
            onAttach: { manager.attach(to: $0) },
            needsPreparation: { manager.needsPreparationBeforeNativeClose },
            hasUnsavedEdits: { manager.hasUnsavedEditorsInWindow },
            saveBeforeClose: { await manager.prepareForNativeClose() }
        ))
        .background {
            WorkspaceGitRefresh(manager: manager, git: git)
        }
        .onChange(of: AppSettings.shared.spacesEnabled) { _, enabled in
            if !enabled, manager.selectedProject == nil, manager.windowTabs.tabs.isEmpty,
               let project = manager.projects.first {
                manager.selectProject(id: project.id)
            }
        }
        .modifier(WorkspaceDialogPresentation(dialogs: manager.dialogs, window: { manager.attachedWindow }))
        .environment(\.dockMetrics, DockMetrics(scale: AppSettings.shared.interfaceChromeScale))
        .environment(\.fileHistoryOwner, manager)
        .focusedSceneValue(\.baileyGitModel, git)
        .onChange(of: colorScheme) {
            manager.refreshAppearance()
        }
    }
}

/// Command completion refreshes Git without re-evaluating the workspace
/// or rebuilding the list of parked terminals.
private struct WorkspaceGitRefresh: View {
    let manager: WorkspaceWindowModel
    let git: GitStatusModel

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear {
                git.setLocalFileEventsForeground(NSApp.isActive)
                syncGit()
            }
            .onChange(of: manager.selectedProject?.panelRefreshKey) { syncGit() }
    }

    private func syncGit() {
        manager.syncGitStatus(git)
    }
}

/// Shared Finder URL conversion for ordinary SwiftUI drop regions. Never
/// mount this delegate above a native Ghostty terminal or WKWebView: those
/// surfaces own their own drag events.
@MainActor
struct FinderWindowDrop: DropDelegate {
    let manager: WorkspaceWindowModel
    var destination: (workspaceID: UUID, groupID: UUID)? = nil

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [UTType.fileURL.identifier])
    }

    func performDrop(info: DropInfo) -> Bool {
        Self.receive(
            info.itemProviders(for: [UTType.fileURL.identifier]),
            preferred: manager, destination: destination
        )
    }

    static func receive(
        _ providers: [NSItemProvider], preferred manager: WorkspaceWindowModel,
        destination: (workspaceID: UUID, groupID: UUID)? = nil
    ) -> Bool {
        let projectID = manager.selectedProjectID
        let spaceID = manager.selectedSpaceID
        return receive(providers, preferred: manager) { urls, owner in
            guard owner.selectedProjectID == projectID, owner.selectedSpaceID == spaceID else { return }
            owner.application.openExternalFiles(
                urls, preferred: owner, destination: destination
            )
        }
    }

    static func receive(
        _ providers: [NSItemProvider], preferred manager: WorkspaceWindowModel,
        action: @escaping @MainActor ([URL], WorkspaceWindowModel) -> Void
    ) -> Bool {
        guard let receivingWindow = manager.attachedWindow else { return false }
        let providers = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                && $0.canLoadObject(ofClass: NSURL.self)
        }
        guard !providers.isEmpty else { return false }
        Task { @MainActor [weak manager, weak receivingWindow] in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                        continuation.resume(returning: (object as? NSURL).map { $0 as URL })
                    }
                }
                if let url, url.isFileURL { urls.append(url) }
            }
            guard let manager, let receivingWindow,
                  manager.attachedWindow === receivingWindow, !urls.isEmpty else { return }
            action(urls, manager)
        }
        return true
    }
}

/// Native Open/Save panels for the currently owned Bailey window. Business-side
/// validation and project mutations remain on WorkspaceWindowModel.
@MainActor
enum WorkspaceNativeDialogs {
    static func folderPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add", table: "Terminal")
        panel.message = String(localized: "Add projects to Bailey", table: "Terminal")
        return panel
    }

    static func filePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Open", table: "Sidebar")
        panel.message = String(localized: "Open files in Bailey", table: "Terminal")
        return panel
    }

    static func chooseFolders(in window: NSWindow, onSelection: @escaping ([URL]) -> Void) {
        choose(folderPanel(), in: window, onSelection: onSelection)
    }

    static func chooseFiles(in window: NSWindow, onSelection: @escaping ([URL]) -> Void) {
        choose(filePanel(), in: window, onSelection: onSelection)
    }

    private static func choose(
        _ panel: NSOpenPanel, in window: NSWindow,
        onSelection: @escaping ([URL]) -> Void
    ) {
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { return }
            onSelection(panel.urls)
        }
    }

    static func showError(_ error: Error, in window: NSWindow?) {
        let issue = error as NSError
        WorkspaceDialogs.owner(of: window)?.inform(issue.localizedDescription, issue.localizedRecoverySuggestion ?? "")
    }
}

import AppKit
import SwiftUI

enum SettingsPage: Hashable, Identifiable {
    case general
    case textEditor
    case terminal
    case fileManager
    case git
    case shortcuts
    case spaces
    case space(WorkspaceApplication.SpaceSettingsTarget)
    case preview(PreviewAppearanceKind)
    case notifications
    case portForwarding

    static let applicationPages: [Self] = [.general, .spaces, .shortcuts]
    static let corePages: [Self] = [.terminal, .textEditor, .fileManager, .git]

    static let builtInExtensionPages: [Self] = PreviewAppearanceKind.allCases.map(Self.preview) + [.portForwarding, .notifications]

    var id: Self { self }
    var category: Self { if case .space = self { .spaces } else { self } }
    var spaceTarget: WorkspaceApplication.SpaceSettingsTarget? {
        if case .space(let target) = self { target } else { nil }
    }

    var title: String {
        switch self {
        case .general: String(localized: "General", table: "Settings")
        case .textEditor: String(localized: "Text Editor", table: "Settings")
        case .terminal: String(localized: "Terminal", table: "Settings")
        case .fileManager: String(localized: "File Manager", table: "Settings")
        case .git: String(localized: "Git", table: "Settings")
        case .preview(let kind): kind.title
        case .shortcuts: String(localized: "Shortcuts", table: "Settings")
        case .spaces, .space: String(localized: "Spaces", table: "Settings")
        case .notifications: String(localized: "Phone Notifications", table: "Settings")
        case .portForwarding: String(localized: "Port Forwarding", table: "Settings")
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .textEditor: "curlybraces"
        case .terminal: "terminal"
        case .fileManager: "folder"
        case .git: DockItem.git.symbol
        case .preview(let kind): kind.icon
        case .shortcuts: "command"
        case .spaces, .space: WorkspaceWindowModel.Space.defaultIcon
        case .notifications: "bell"
        case .portForwarding: "network"
        }
    }
}

struct SettingsView: View {
    static let windowID = "settings"
    static let windowWidth: CGFloat = 820

    let application: WorkspaceApplication
    @Bindable private var settings: AppSettings
    @State private var visits: [SettingsPage] = [.general]
    @State private var visitIndex = 0

    private var selectedPage: SettingsPage { visits[visitIndex] }

    private var sidebarSelection: Binding<SettingsPage?> {
        Binding(get: { selectedPage.category }, set: { page in
            if let page { navigate(to: page) }
        })
    }

    private func navigate(to page: SettingsPage) {
        guard page != selectedPage else { return }
        visits.replaceSubrange((visitIndex + 1)..., with: [page])
        visitIndex += 1
    }

    private func openSpace(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        if selectedPage.category != .spaces { navigate(to: .spaces) }
        navigate(to: .space(target))
    }

    private func receiveShortcutKeySearch(_ input: ShortcutCaptureInput) -> Bool {
        switch input {
        case .preview(let keys):
            shortcutKeyPreview = keys
            return false
        case .unsupported:
            return false
        case .binding(let binding):
            shortcutSearch.keyQuery = binding
        case .cancel, .captureUnavailable:
            break
        }
        shortcutKeyPreview = nil
        return true
    }

    private func handleSpaceSettingsRequest() {
        if let target = application.takeSpaceSettingsRequest(), settings.spacesEnabled { openSpace(target) }
    }

    private struct SSHProjectRequest: Identifiable {
        let id = UUID()
        let target: WorkspaceApplication.SpaceSettingsTarget
    }

    @State private var spaceToDelete: WorkspaceApplication.SpaceSettingsTarget?
    @State private var isDeletingSpace = false
    @State private var spaceDeletionFailed = false
    @State private var sshProjectRequest: SSHProjectRequest?
    @State private var projectError: String?
    @State private var settingsFileError: String?

    @State private var monospaceFontFamilies: [String]?
    @State private var barkSettings = BarkSettingsState()
    @State private var excludedFilesDraft = SettingsRuleDraft()
    @State private var gitHostingDraft = SettingsRuleDraft()
    @State private var shortcutSearch = ShortcutSettingsSearch()
    @State private var shortcutKeyPreview: [String]?

    init(application: WorkspaceApplication, settings: AppSettings = .shared) {
        self.application = application
        self.settings = settings
    }

    var body: some View {
        NavigationSplitView {
            List(selection: sidebarSelection) {
                Section(String(localized: "Application", table: "Settings")) {
                    ForEach(SettingsPage.applicationPages, content: sidebarRow)
                }
                Section(String(localized: "Core Features", table: "Settings")) {
                    ForEach(SettingsPage.corePages, content: sidebarRow)
                }
                Section(String(localized: "Built-in Extensions", table: "Settings")) {
                    ForEach(SettingsPage.builtInExtensionPages, content: sidebarRow)
                }
            }
            .listStyle(.sidebar)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: openSettingsFile) {
                        Label(String(localized: "Open Settings File", table: "Settings"),
                              systemImage: "doc.text")
                    }
                    .labelStyle(.iconOnly)
                    .help(String(localized: "Open Settings File", table: "Settings"))
                    .accessibilityIdentifier("bailey.settings.openFile")
                }
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 180, ideal: 195, max: 215)
        } detail: {
            let form = Form {
                switch selectedPage {
                case .general: GeneralSettingsSections(settings: settings, monospaceFontFamilies: $monospaceFontFamilies)
                case .textEditor: TextEditorSettingsSections(settings: settings)
                case .terminal: TerminalSettingsSections(settings: settings)
                case .fileManager: FileManagerSettingsSections(settings: settings, draft: $excludedFilesDraft)
                case .git: GitSettingsSections(settings: settings, draft: $gitHostingDraft)
                case .preview(let kind):
                    Section(String(localized: "Appearance", table: "Settings")) {
                        let label = kind == .markdown || kind == .table
                            ? String(localized: "Always use light previews", table: "Settings")
                            : String(localized: "Always use white background", table: "Settings")
                        Toggle(label, isOn: Binding(
                            get: { settings[keepLight: kind] },
                            set: { settings[keepLight: kind] = $0 }
                        ))
                        .accessibilityIdentifier("bailey.settings.preview.\(kind.rawValue).keepLight")
                    }
                    if kind == .markdown || kind == .table {
                        Section(String(localized: "Font", table: "Settings")) {
                            if kind == .markdown {
                                SettingsFontSizeRow(String(localized: "Reading font size", table: "Settings"), role: .reader, settings: settings)
                            } else {
                                SettingsFontSizeRow(String(localized: "Table font size", table: "Settings"), role: .table, settings: settings)
                            }
                        }
                    }
                case .shortcuts: ShortcutSettingsSections(settings: settings, search: shortcutSearch)
                case .spaces, .space:
                    if settings.spacesEnabled {
                        SettingsSpaceSections(application: application, detail: selectedPage.spaceTarget,
                                              openSpace: openSpace, isDeletingSpace: isDeletingSpace,
                                              restoreShortcut: settings.shortcutBinding(for: .restoreClosedItem),
                                              deleteSpace: { spaceToDelete = $0 },
                                              openSSHProject: { target in
                                                  DispatchQueue.main.async { sshProjectRequest = SSHProjectRequest(target: target) }
                                              })
                    } else {
                        Section {
                            Text(String(localized: "Enable Spaces to group projects. Your existing spaces are kept while off.", table: "Settings"))
                                .foregroundStyle(.secondary)
                        }
                    }
                case .notifications: BarkSettingsSections(state: barkSettings)
                case .portForwarding: portForwardingSettings
                }
            }
            .formStyle(.grouped)
            Group {
                if selectedPage == .shortcuts {
                    form.searchable(text: $shortcutSearch.query, placement: .toolbar,
                                    prompt: Text("Search Shortcuts", tableName: "Settings"))
                        .background {
                            // The native toolbar may rehost the changing keycap while recording.
                            if shortcutKeyPreview != nil {
                                ShortcutKeyboardCapture(onInput: receiveShortcutKeySearch)
                            }
                        }
                        .onDisappear { shortcutKeyPreview = nil }
                } else {
                    form
                }
            }
            .navigationTitle(selectedPage.title)
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    ControlGroup {
                        Button {
                            visitIndex -= 1
                        } label: {
                            Label(String(localized: "Back", table: "Settings"), systemImage: "chevron.left")
                        }
                        .keyboardShortcut("[")
                        .disabled(visitIndex == 0)
                        .accessibilityIdentifier("bailey.settings.back")

                        Button {
                            visitIndex += 1
                        } label: {
                            Label(String(localized: "Forward", table: "Settings"), systemImage: "chevron.right")
                        }
                        .keyboardShortcut("]")
                        .disabled(visitIndex == visits.count - 1)
                        .accessibilityIdentifier("bailey.settings.forward")
                    }
                    .controlGroupStyle(.navigation)
                }
                if selectedPage == .shortcuts {
                    ToolbarItem(placement: .primaryAction) {
                        ShortcutKeySearchButton(query: $shortcutSearch.keyQuery, preview: $shortcutKeyPreview)
                    }
                }
                if selectedPage.category == .spaces {
                    if #available(macOS 26.0, *) {
                        spaceSwitchToolbarItem.sharedBackgroundVisibility(.hidden)
                    } else {
                        spaceSwitchToolbarItem
                    }
                }
            }
        }
        .onChange(of: settings.spacesEnabled) { _, enabled in
            if !enabled {
                spaceToDelete = nil
                if selectedPage.spaceTarget != nil { navigate(to: .spaces) }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard let target = spaceToDelete else { return }
            let owner = application.spaceOwner(for: target)
            if owner == nil || owner?.attachedWindow === note.object as? NSWindow { spaceToDelete = nil }
        }
        .onChange(of: selectedPage.spaceTarget) { previous, current in
            if previous != current { discardUneditedDraft(previous) }
        }
        .background(SettingsWindowEvent(name: NSWindow.willCloseNotification) {
            discardUneditedDraft(selectedPage.spaceTarget)
        })
        .onAppear(perform: handleSpaceSettingsRequest)
        .background(SettingsWindowEvent(name: NSWindow.didBecomeKeyNotification, action: handleSpaceSettingsRequest))
        .frame(width: Self.windowWidth)
        .frame(minHeight: 400, maxHeight: .infinity)
        .sheet(isPresented: Binding(
            get: { spaceToDelete != nil },
            set: { if !$0 { spaceToDelete = nil } }
        )) {
            if let target = spaceToDelete, let owner = application.spaceOwner(for: target),
               let space = owner.spaces.first(where: { $0.id == target.space }) {
                let name = space.displayName
                ConfirmationCard(
                    title: String(localized: "Delete \(name)?", table: "Settings"),
                    message: String(localized: "All projects and open tabs in this space will close. Files on disk will not be deleted.", table: "Settings"),
                    confirmTitle: String(localized: "Delete Space", table: "Settings"),
                    canConfirm: settings.spacesEnabled && owner.canRemoveSpace(space.id),
                    cancel: { spaceToDelete = nil },
                    confirm: { removeSpace(target) }
                )
            }
        }
        .sheet(item: $sshProjectRequest) { request in
            SSHFolderPickerView(hosts: SSHHostConfiguration.aliases(), onCancel: { sshProjectRequest = nil },
                                onChoose: { host, path in
                sshProjectRequest = nil
                addRemoteProject(host: host, path: path, to: request.target)
            })
            .frame(width: 470, height: 470)
        }
        .alert(String(localized: "Couldn’t Delete Space", table: "Settings"), isPresented: $spaceDeletionFailed) {
            Button(String(localized: "OK", table: "Settings"), role: .cancel) {}
        } message: {
            Text(String(localized: "Make sure the projects can save their changes and are not already closing, then try again.", table: "Settings"))
        }
        .alert(String(localized: "Couldn’t Add Project", table: "Settings"), isPresented: Binding(
            get: { projectError != nil }, set: { if !$0 { projectError = nil } }
        )) {
            Button(String(localized: "OK", table: "Settings"), role: .cancel) {}
        } message: {
            Text(projectError ?? "")
        }
        .alert(String(localized: "Couldn’t Open Settings File", table: "Settings"), isPresented: Binding(
            get: { settingsFileError != nil }, set: { if !$0 { settingsFileError = nil } }
        )) {
            Button(String(localized: "OK", table: "Settings"), role: .cancel) {}
        } message: {
            Text(settingsFileError ?? "")
        }
    }

    private func openSettingsFile() {
        do {
            try settings.documentConfigurationFile()
            application.openExternalFiles([settings.settingsURL], openContainingFolderIfNeeded: true)
        } catch {
            settingsFileError = error.localizedDescription
        }
    }

    private var spaceSwitchToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Toggle(String(localized: "Enable Spaces", table: "Settings"), isOn: $settings.spacesEnabled)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .accessibilityIdentifier("bailey.settings.spacesEnabled")
        }
    }

    private func removeSpace(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        spaceToDelete = nil
        guard !isDeletingSpace, settings.spacesEnabled, selectedPage.spaceTarget == target,
              let owner = application.spaceOwner(for: target) else { return }
        isDeletingSpace = true
        Task {
            defer { isDeletingSpace = false }
            guard await owner.removeSpace(target.space) else {
                spaceDeletionFailed = application.spaceOwner(for: target) != nil
                return
            }
            forgetSpacePage(target)
        }
    }

    private func forgetSpacePage(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        let history = visits.prefix(visitIndex).filter { $0.spaceTarget != target }
        if selectedPage.spaceTarget == target {
            visits = history.last == .spaces ? history : history + [.spaces]
            visitIndex = visits.count - 1
        } else {
            visits.removeAll { $0.spaceTarget == target }
            visitIndex = history.count
        }
    }

    private func discardUneditedDraft(_ target: WorkspaceApplication.SpaceSettingsTarget?) {
        guard let target else { return }
        // Give the name editor's focus-loss / onDisappear commit the current turn first.
        DispatchQueue.main.async {
            guard let owner = application.spaceOwner(for: target), owner.discardSpaceDraft(target.space) else { return }
            forgetSpacePage(target)
        }
    }

    private func addRemoteProject(host: String, path: String, to target: WorkspaceApplication.SpaceSettingsTarget) {
        Task {
            guard let owner = application.spaceOwner(for: target) else { return }
            do {
                try await owner.addSSHItem(host: host, path: path, toSpace: target.space) { application.spaceOwner(for: target) === owner }
            } catch {
                if application.spaceOwner(for: target) === owner { projectError = error.localizedDescription }
            }
        }
    }

    private func sidebarRow(_ page: SettingsPage) -> some View {
        // Keep the glyph and title in one row content view. Sidebar Label's
        // native icon slot may be populated after the text is already visible.
        HStack(spacing: 7) {
            Image(systemName: page.icon)
                .symbolRenderingMode(.monochrome)
                .imageScale(.medium)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(page.title)
        }
        .tag(page)
    }

    private var portForwardingSettings: some View {
        Section {
            TunnelSettingsView(copyText: application.copyText)
        } header: {
            SettingsInfoLabel(
                String(localized: "Port Forwarding", table: "Settings"),
                description: String(localized: "Forwards stay open while Bailey is running, even with no terminal connected. They use your ssh keys and ~/.ssh/config; Bailey never asks for a password.", table: "Workspace")
            )
        }
    }
}

/// AppKit can close a SwiftUI Window without removing its settings view.
struct SettingsWindowEvent: NSViewRepresentable {
    let name: Notification.Name
    let action: () -> Void

    func makeNSView(context: Context) -> Listener { Listener(name: name, action: action) }
    func updateNSView(_ view: Listener, context: Context) { view.action = action }

    final class Listener: NSView {
        let name: Notification.Name
        var action: () -> Void
        private var observer: (any NSObjectProtocol)?

        init(name: Notification.Name, action: @escaping () -> Void) {
            self.name = name
            self.action = action
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.action() }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        isolated deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

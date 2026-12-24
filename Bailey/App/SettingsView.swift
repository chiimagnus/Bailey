import AppKit
import Observation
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

@Observable
final class SettingsPresentation {
    private var visits: [SettingsPage] = [.general]
    private var visitIndex = 0
    var excludedFilesDraft = SettingsRuleDraft()
    var gitHostingDraft = SettingsRuleDraft()

    var selectedPage: SettingsPage { visits[visitIndex] }
    var canGoBack: Bool { visitIndex > 0 }
    var canGoForward: Bool { visitIndex < visits.count - 1 }

    func navigate(to page: SettingsPage) {
        guard page != selectedPage else { return }
        visits.replaceSubrange((visitIndex + 1)..., with: [page])
        visitIndex += 1
    }

    func openSpace(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        if selectedPage.category != .spaces { navigate(to: .spaces) }
        navigate(to: .space(target))
    }

    func goBack() { if canGoBack { visitIndex -= 1 } }
    func goForward() { if canGoForward { visitIndex += 1 } }

    func forgetSpace(_ target: WorkspaceApplication.SpaceSettingsTarget) {
        let history = visits.prefix(visitIndex).filter { $0.spaceTarget != target }
        if selectedPage.spaceTarget == target {
            visits = history.last == .spaces ? history : history + [.spaces]
            visitIndex = visits.count - 1
        } else {
            visits.removeAll { $0.spaceTarget == target }
            visitIndex = history.count
        }
    }
}

struct SettingsView: View {
    let manager: WorkspaceWindowModel
    let isVisible: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dockMetrics) private var metrics
    private let themeChanges = Theme.changes
    @Bindable private var settings: AppSettings
    @Bindable private var presentation: SettingsPresentation

    private var application: WorkspaceApplication { manager.application }
    private var selectedPage: SettingsPage { presentation.selectedPage }
    private var handlesKeys: Bool { isVisible && manager.isSettingsActive }

    private var sidebarSelection: Binding<SettingsPage?> {
        Binding(get: { selectedPage.category }, set: { page in
            if let page { presentation.navigate(to: page) }
        })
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

    private struct SSHProjectRequest: Identifiable {
        let id = UUID()
        let target: WorkspaceApplication.SpaceSettingsTarget
    }

    @State private var spaceToDelete: WorkspaceApplication.SpaceSettingsTarget?
    @State private var isDeletingSpace = false
    @State private var spaceDeletionFailed = false
    @State private var sshProjectRequest: SSHProjectRequest?
    @State private var projectError: String?

    @State private var monospaceFontFamilies: [String]?
    @State private var barkSettings = BarkSettingsState()
    @State private var shortcutSearch = ShortcutSettingsSearch()
    @State private var shortcutKeyPreview: [String]?

    init(manager: WorkspaceWindowModel, isVisible: Bool, settings: AppSettings = .shared) {
        self.manager = manager
        self.isVisible = isVisible
        self.settings = settings
        presentation = manager.settingsPresentation
    }

    var body: some View {
        let _ = themeChanges.revision
        let palette = Theme.terminal(dark: colorScheme == .dark)
        GeometryReader { geometry in
            HStack(spacing: 0) {
                sidebar
                    .frame(width: min(195 * metrics.scale, geometry.size.width * 0.32))
                Rectangle().fill(Color(nsColor: Theme.divider)).frame(width: 1)
                VStack(spacing: 0) {
                    navigationHeader
                    if selectedPage == .shortcuts { shortcutSearchBar }
                    Rectangle().fill(Color(nsColor: Theme.divider)).frame(height: 1)
                    settingsForm
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(Color(nsColor: palette.foregroundNSColor))
        .tint(Color(nsColor: palette.accentNSColor))
        .environment(\.font, .system(size: CGFloat(settings.panelFontSize)))
        .environment(\.panelFontScale, PanelTypography.scale(for: settings.panelFontSize))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Settings", tableName: "Settings"))
        .accessibilityIdentifier("bailey.settings.content")
        .clipped()
        .onChange(of: handlesKeys) { _, active in
            if !active { shortcutKeyPreview = nil }
        }
        .onChange(of: isVisible) { _, visible in
            if !visible { discardUneditedDraft(selectedPage.spaceTarget) }
        }
        .onChange(of: settings.spacesEnabled) { _, enabled in
            if !enabled {
                spaceToDelete = nil
                if selectedPage.spaceTarget != nil { presentation.navigate(to: .spaces) }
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
        .onDisappear { discardUneditedDraft(selectedPage.spaceTarget) }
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
                .systemPresentationTypography()
            }
        }
        .sheet(item: $sshProjectRequest) { request in
            SSHFolderPickerView(hosts: SSHHostConfiguration.aliases(), onCancel: { sshProjectRequest = nil },
                                onChoose: { host, path in
                sshProjectRequest = nil
                addRemoteProject(host: host, path: path, to: request.target)
            })
            .frame(width: 470, height: 470)
            .systemPresentationTypography()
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
    }

    private var sidebar: some View {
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
        .scrollContentBackground(.hidden)
    }

    private var navigationHeader: some View {
        HStack(spacing: metrics.itemSpacing) {
            ControlGroup {
                Button(action: presentation.goBack) {
                    Label(String(localized: "Back", table: "Settings"), systemImage: "chevron.left")
                }
                .keyboardShortcut(handlesKeys ? KeyboardShortcut("[") : nil)
                .disabled(!presentation.canGoBack)
                .accessibilityIdentifier("bailey.settings.back")

                Button(action: presentation.goForward) {
                    Label(String(localized: "Forward", table: "Settings"), systemImage: "chevron.right")
                }
                .keyboardShortcut(handlesKeys ? KeyboardShortcut("]") : nil)
                .disabled(!presentation.canGoForward)
                .accessibilityIdentifier("bailey.settings.forward")
            }
            .labelStyle(.iconOnly)
            Text(selectedPage.title)
                .fontWeight(.semibold)
                .lineLimit(1)
                .accessibilityIdentifier("bailey.settings.pageTitle")
            Spacer(minLength: 0)
            if selectedPage.category == .spaces {
                Toggle(String(localized: "Enable Spaces", table: "Settings"), isOn: $settings.spacesEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("bailey.settings.spacesEnabled")
            }
        }
        .padding(.horizontal, 2 * metrics.itemSpacing)
        .frame(minHeight: metrics.headerHeight)
    }

    private var shortcutSearchBar: some View {
        HStack(spacing: metrics.itemSpacing) {
            TextField(text: $shortcutSearch.query) {
                Text("Search Shortcuts", tableName: "Settings")
            }
            .accessibilityIdentifier("bailey.settings.shortcuts.search")
            ShortcutKeySearchButton(query: $shortcutSearch.keyQuery, preview: $shortcutKeyPreview)
        }
        .padding(.horizontal, 2 * metrics.itemSpacing)
        .padding(.bottom, metrics.itemSpacing)
        .background {
            if handlesKeys && shortcutKeyPreview != nil {
                ShortcutKeyboardCapture(onInput: receiveShortcutKeySearch)
            }
        }
        .onDisappear { shortcutKeyPreview = nil }
    }

    private var settingsForm: some View {
        Form {
            switch selectedPage {
            case .general: GeneralSettingsSections(settings: settings, monospaceFontFamilies: $monospaceFontFamilies)
            case .textEditor: TextEditorSettingsSections(settings: settings)
            case .terminal: TerminalSettingsSections(settings: settings)
            case .fileManager: FileManagerSettingsSections(settings: settings, draft: $presentation.excludedFilesDraft)
            case .git: GitSettingsSections(settings: settings, draft: $presentation.gitHostingDraft)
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
            case .shortcuts: ShortcutSettingsSections(settings: settings, search: shortcutSearch, isActive: handlesKeys)
            case .spaces, .space:
                if settings.spacesEnabled {
                    SettingsSpaceSections(application: application, presentationWindow: { manager.attachedWindow },
                                          detail: selectedPage.spaceTarget, openSpace: presentation.openSpace,
                                          isDeletingSpace: isDeletingSpace,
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
        .scrollContentBackground(.hidden)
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
            presentation.forgetSpace(target)
        }
    }

    private func discardUneditedDraft(_ target: WorkspaceApplication.SpaceSettingsTarget?) {
        guard let target else { return }
        // Give the name editor's focus-loss / onDisappear commit the current turn first.
        DispatchQueue.main.async {
            guard let owner = application.spaceOwner(for: target), owner.discardSpaceDraft(target.space) else { return }
            presentation.forgetSpace(target)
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
        HStack(spacing: 7 * metrics.scale) {
            Image(systemName: page.icon)
                .symbolRenderingMode(.monochrome)
                .imageScale(.medium)
                .frame(width: 18 * metrics.scale)
                .accessibilityHidden(true)
            Text(page.title).lineLimit(1)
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

struct SettingsHostWindowClose: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Listener { Listener(action: action) }
    func updateNSView(_ view: Listener, context: Context) { view.action = action }

    final class Listener: NSView {
        var action: () -> Void
        private var observer: (any NSObjectProtocol)?

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.action() }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        isolated deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

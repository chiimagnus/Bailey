import AppKit
import CoreTransferable
import GhosttyTheme
import SwiftUI
import UniformTypeIdentifiers

private enum SettingsPage: Hashable, Identifiable {
    case general
    case textEditor
    case terminal
    case browser
    case fileManager
    case gitManager
    case shortcuts
    case spaces
    case space(WorkspaceApplication.SpaceSettingsTarget)
    case notifications
    case portForwarding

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
        case .browser: String(localized: "Browser", table: "Settings")
        case .fileManager: String(localized: "File Manager", table: "Settings")
        case .gitManager: String(localized: "Git Manager", table: "Settings")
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
        case .browser: "globe"
        case .fileManager: "folder"
        case .gitManager: DockItem.git.symbol
        case .shortcuts: "command"
        case .spaces, .space: WorkspaceWindowModel.Space.defaultIcon
        case .notifications: "bell"
        case .portForwarding: "network"
        }
    }
}

struct SettingsView: View {
    static let windowID = "settings"
    static let windowWidth: CGFloat = 640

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
        case .focusAcquired:
            shortcutKeySearchCapture = .recording
            return false
        case .unsupported:
            return false
        case .binding(let binding):
            shortcutSearch.keyQuery = binding
        case .cancel, .focusUnavailable:
            break
        }
        shortcutKeySearchCapture = .idle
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

    @State private var terminalFontFamilies: [String]?
    @State private var relaunchError = ""
    @State private var isShowingRelaunchError = false
    @State private var barkURLInput = ""
    @State private var barkDestinations: [BarkDestination] = []
    @State private var barkBusy = true
    @State private var barkLoaded = false
    @State private var barkStatus: String?
    @State private var excludedFilesDraft = SettingsRuleDraft()
    @State private var gitHostingDraft = SettingsRuleDraft()
    @State private var shortcutSearch = ShortcutSettingsSearch()
    @State private var shortcutKeySearchCapture = ShortcutKeySearchCapture.idle

    init(application: WorkspaceApplication, settings: AppSettings = .shared) {
        self.application = application
        self.settings = settings
    }

    var body: some View {
        NavigationSplitView {
            List(selection: sidebarSelection) {
                Section(String(localized: "Preferences", table: "Settings")) {
                    ForEach([SettingsPage.general, .textEditor, .terminal, .browser,
                             .fileManager, .gitManager, .shortcuts, .spaces]) { page in
                        sidebarRow(page)
                    }
                }
                Section(String(localized: "Connections", table: "Settings")) {
                    ForEach([SettingsPage.portForwarding, .notifications]) { page in
                        if !BaileyInstanceMode.isIsolated || page != .notifications {
                            sidebarRow(page)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 180, ideal: 195, max: 215)
        } detail: {
            let form = Form {
                switch selectedPage {
                case .general: generalSettings
                case .textEditor: textEditorSettings
                case .terminal: terminalSettings
                case .browser: browserSettings
                case .fileManager: fileManagerSettings
                case .gitManager: gitManagerSettings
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
                case .notifications: notificationSettings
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
                            if shortcutKeySearchCapture != .idle {
                                ShortcutKeyboardCapture(onInput: receiveShortcutKeySearch)
                            }
                        }
                        .onDisappear { shortcutKeySearchCapture = .idle }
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
                        ShortcutKeySearchButton(query: $shortcutSearch.keyQuery, capture: $shortcutKeySearchCapture)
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
        .alert(
            String(localized: "Couldn’t Relaunch Bailey", table: "Settings"),
            isPresented: $isShowingRelaunchError
        ) {
            Button(String(localized: "OK", table: "Settings"), role: .cancel) {}
        } message: {
            Text(verbatim: relaunchError)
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
        Label(page.title, systemImage: page.icon)
            .tag(page)
    }

    private var appearancePicker: some View {
        Picker(String(localized: "Theme", table: "Settings"), selection: $settings.theme) {
            ForEach(AppTheme.allCases) { theme in
                Text(theme.title).tag(theme)
            }
        }
    }

    @ViewBuilder
    private var generalSettings: some View {
        Section(String(localized: "Appearance", table: "Settings")) {
            if #available(macOS 27.0, *) {
                appearancePicker.pickerStyle(.tabs)
            } else {
                appearancePicker.pickerStyle(.segmented)
            }

            Picker(String(localized: "Language", table: "Settings"), selection: $settings.language) {
                ForEach(AppLanguage.allCases) { language in
                    Text(verbatim: language.title).tag(language)
                }
            }

            if settings.languageRequiresRelaunch {
                HStack {
                    Text(String(localized: "Relaunch Bailey to apply the language change.", table: "Settings"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Relaunch Bailey", table: "Settings")) { relaunch() }
                }
            }
        }

        Section(String(localized: "Colors", table: "Settings")) {
            Picker(String(localized: "Dark theme", table: "Settings"), selection: $settings.themeDark) {
                ForEach(Self.darkThemeNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            Picker(String(localized: "Light theme", table: "Settings"), selection: $settings.themeLight) {
                ForEach(Self.lightThemeNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
        }

        Section(String(localized: "Tabs", table: "Settings")) {
            fontSizeRow(String(localized: "Font Size", table: "Settings"), role: .panel)
        }

        Section {
            HStack {
                Spacer()
                Button(String(localized: "Reset to Defaults", table: "Settings")) {
                    settings.resetToDefaults()
                }
                .disabled(!hasCustomizedPreferences)
            }
        }
    }

    var hasCustomizedPreferences: Bool {
        !settings.fontFamily.isEmpty
            || FontSizeRole.allCases.contains { settings.fontSize(for: $0) != $0.defaultSize }
            || settings.fontThicken
            || settings.cursorShape != .block
            || !settings.cursorBlinking
            || settings.macosOptionAsAlt
            || settings.language != .system
            || settings.theme != .system
            || settings.themeDark != Theme.defaultDarkThemeName
            || settings.themeLight != Theme.defaultLightThemeName
            || !settings.openWebLinksInDefaultBrowser
            || settings.spacesEnabled
            || settings.gitViewMode != .tree
            || !settings.gitHostingRules.isEmpty
            || settings.gitAlwaysAcceptCheckout
            || settings.gitAlwaysProceedPushTag
            || settings.filesExclude != AppSettings.defaultFilesExclude
            || settings.wrapLines
            || settings.longLineDisplayWidth != .standard
            || settings.restoreTerminalHistory
            || settings.hasShortcutOverrides
    }

    private var browserSettings: some View {
        Section {
            Toggle(String(localized: "Open web links in the default browser", table: "Settings"),
                   isOn: $settings.openWebLinksInDefaultBrowser)
                .accessibilityIdentifier("bailey.settings.externalBrowser")
        } footer: {
            Text(String(localized: "Applies to web links in Markdown, HTML previews, and PDF. Turn off to open them in Bailey.",
                        table: "Settings"))
        }
    }

    @ViewBuilder
    private var terminalSettings: some View {
        let families = terminalFontFamilies ?? [settings.fontFamily].filter { !$0.isEmpty }
        Section(String(localized: "Font", table: "Settings")) {
            Picker(String(localized: "Family", table: "Settings"), selection: $settings.fontFamily) {
                Text(String(localized: "\(TerminalFont.bundledFamily) (Bundled)", table: "Settings")).tag("")
                Divider()
                ForEach(families, id: \.self) { family in
                    Text(family).tag(family)
                }
            }
            .onAppear {
                if terminalFontFamilies == nil {
                    terminalFontFamilies = Array(TerminalFont.selectableFamilies().dropFirst())
                }
            }

            fontSizeRow(String(localized: "Size", table: "Settings"), role: .terminal)
        }

        Section(String(localized: "Terminal", table: "Settings")) {
            Picker(String(localized: "Cursor shape", table: "Terminal"), selection: $settings.cursorShape) {
                ForEach(TerminalCursorShape.allCases, id: \.self) { shape in
                    Text(shape.title).tag(shape)
                }
            }
            Toggle(String(localized: "Blink cursor", table: "Terminal"), isOn: $settings.cursorBlinking)

            DescribedSettingsRow(
                String(localized: "Thicken font strokes", table: "Settings"),
                description: String(localized: "Renders terminal text with slightly heavier strokes, like classic macOS font smoothing", table: "Settings")
            ) {
                Toggle(String(localized: "Thicken font strokes", table: "Settings"), isOn: $settings.fontThicken)
                    .labelsHidden()
            }

            DescribedSettingsRow(
                String(localized: "Use Option as Alt/Meta", table: "Settings"),
                description: String(localized: "Sends Option-key combinations to terminal programs as Meta shortcuts instead of macOS text input", table: "Settings")
            ) {
                Toggle(String(localized: "Use Option as Alt/Meta", table: "Settings"), isOn: $settings.macosOptionAsAlt)
                    .labelsHidden()
            }

            DescribedSettingsRow(
                String(localized: "Restore session history on relaunch", table: "Settings"),
                description: String(localized: "Reopened terminals show their previous scrollback above a fresh shell", table: "Settings")
            ) {
                Toggle(String(localized: "Restore session history on relaunch", table: "Settings"), isOn: $settings.restoreTerminalHistory)
                    .labelsHidden()
            }
        }
    }

    private func fontSizeRow(_ title: String, role: FontSizeRole) -> some View {
        let value = Binding(get: { settings.fontSize(for: role) },
                            set: { settings.setFontSize($0, for: role) })
        return HStack {
            Text(title)
            Slider(value: value, in: role.range, step: 1)
                .accessibilityLabel(title)
            Text(String(localized: "\(Int(value.wrappedValue)) pt", table: "Settings"))
                .monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
            Stepper("", value: value, in: role.range, step: 1)
                .labelsHidden().accessibilityLabel(title)
        }
    }

    @ViewBuilder
    private var textEditorSettings: some View {
        Section(String(localized: "Font", table: "Settings")) {
            fontSizeRow(String(localized: "Editor font size", table: "Settings"), role: .editor)
            fontSizeRow(String(localized: "Table font size", table: "Settings"), role: .table)
            fontSizeRow(String(localized: "Reading font size", table: "Settings"), role: .reader)
        }
        Section(String(localized: "Text Editing", table: "Settings")) {
            Toggle(String(localized: "Wrap lines to editor width", table: "Settings"), isOn: $settings.wrapLines)
            Picker(String(localized: "Long line display width", table: "Settings"),
                   selection: $settings.longLineDisplayWidth) {
                ForEach(LongLineDisplayWidth.allCases) { width in
                    Text(width.title).tag(width)
                }
            }
            Text(String(localized: "Limits display only, never file content. Show all wraps lines beyond 24,576 pt.", table: "Settings"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var gitManagerSettings: some View {
        Section(String(localized: "Git", table: "Settings")) {
            Picker(String(localized: "File layout", table: "Settings"), selection: $settings.gitViewMode) {
                Text(String(localized: "Tree", table: "Settings")).tag(GitViewMode.tree)
                Text(String(localized: "List", table: "Settings")).tag(GitViewMode.list)
            }
        }
        Section {
            SettingsRulesEditor(
                label: String(localized: "Custom Git hosting domains", table: "Settings"),
                height: 72, saved: settings.gitHostingRules, draft: $gitHostingDraft,
                rules: { $0.split(whereSeparator: \.isNewline).map(String.init) },
                apply: settings.applyGitHostingRules
            )
        } header: {
            Text(String(localized: "Self-hosted Git Providers", table: "Settings"))
        } footer: {
            Text(String(localized: "Use host=provider, for example git.company.com=gitlab.", table: "Settings"))
        }
    }

    private var fileManagerSettings: some View {
        Section {
            SettingsRulesEditor(
                label: String(localized: "Excluded file patterns", table: "Settings"),
                height: 108, saved: settings.filesExclude, draft: $excludedFilesDraft,
                rules: Self.excludedFileRules,
                apply: settings.applyFilesExclude
            )
        } header: {
            Text(String(localized: "Excluded files", table: "Settings"))
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "One glob per line. Use ! to keep matching paths. Excluded files stay on disk but are hidden from Files and Quick Open.", table: "Settings"))
                Button(String(localized: "Restore Default Exclusions", table: "Settings")) {
                    excludedFilesDraft.commit(rules: AppSettings.defaultFilesExclude,
                                              current: settings.filesExclude, apply: settings.applyFilesExclude)
                }
                .controlSize(.small)
                .disabled(settings.filesExclude == AppSettings.defaultFilesExclude && excludedFilesDraft.text == nil)
            }
        }
    }

    static func excludedFileRules(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return (lines.last?.isEmpty == true ? lines.dropLast() : lines[...]).map(String.init)
    }

    @ViewBuilder
    private var notificationSettings: some View {
        if !BaileyInstanceMode.isIsolated {
            Section(String(localized: "Phone Notifications", table: "Settings")) {
                HStack {
                    SecureField(String(localized: "Bark push URL or device key", table: "Settings"), text: $barkURLInput)
                    Button(String(localized: "Add", table: "Settings")) { addBarkDestination() }
                        .disabled(barkBusy || BarkDestination(barkURLInput) == nil)
                }
                ForEach(barkDestinations) { destination in
                    HStack {
                        Text(verbatim: destination.displayName)
                        Spacer()
                        Button(String(localized: "Remove", table: "Settings")) {
                            removeBarkDestination(destination)
                        }
                        .disabled(barkBusy)
                        .accessibilityLabel(
                            String(localized: "Remove \(destination.displayName)", table: "Settings")
                        )
                    }
                }
                HStack {
                    Spacer()
                    Button(String(localized: "Send Test Notification", table: "Settings")) { sendBarkTest() }
                        .disabled(barkDestinations.isEmpty || barkBusy)
                }
                Text(String(localized: "Codex and other terminal notifications are sent to every Bark destination. Messages may contain sensitive output.", table: "Settings"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let barkStatus {
                    Text(verbatim: barkStatus).font(.callout).foregroundStyle(.secondary)
                }
            }
            .task {
                if !barkLoaded {
                    await loadBarkDestinations()
                    barkLoaded = true
                }
            }
        }
    }

    private var portForwardingSettings: some View {
        Section(String(localized: "Port Forwarding", table: "Settings")) {
            TunnelSettingsView(copyText: application.copyText)
        }
    }

    private func loadBarkDestinations() async {
        do {
            barkDestinations = try await Task.detached(priority: .utility) {
                try BarkPushService.destinations()
            }.value
            barkStatus = nil
        } catch {
            barkStatus = String(localized: "Could not access Bark URLs in Keychain", table: "Settings")
        }
        barkBusy = false
    }

    private func addBarkDestination() {
        let input = barkURLInput
        barkBusy = true
        barkStatus = nil
        Task {
            do {
                let updated = try await Task.detached(priority: .utility) {
                    try BarkPushService.add(input)
                }.value
                if let updated {
                    barkDestinations = updated
                    barkURLInput = ""
                } else {
                    barkStatus = String(localized: "Bark URL already exists", table: "Settings")
                }
            } catch {
                barkStatus = String(localized: "Could not save Bark URL", table: "Settings")
            }
            barkBusy = false
        }
    }

    private func removeBarkDestination(_ destination: BarkDestination) {
        barkBusy = true
        barkStatus = nil
        Task {
            do {
                barkDestinations = try await Task.detached(priority: .utility) {
                    try BarkPushService.remove(destination)
                }.value
            } catch {
                barkStatus = String(localized: "Could not remove Bark URL", table: "Settings")
            }
            barkBusy = false
        }
    }

    private func sendBarkTest() {
        barkBusy = true
        barkStatus = nil
        let message = String(localized: "Test notification from Bailey", table: "Settings")
        Task {
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await BarkPushService.sendConfigured(title: "Bailey", message: message)
                }.value
                barkStatus = String(
                    localized: "Bark accepted \(result.accepted) of \(result.total) pushes",
                    table: "Settings"
                )
            } catch {
                barkStatus = String(localized: "Could not send the test notification", table: "Settings")
            }
            barkBusy = false
        }
    }

    private func relaunch() {
        Task {
            do {
                try await application.relaunch()
            } catch {
                relaunchError = error.localizedDescription
                isShowingRelaunchError = true
            }
        }
    }

    /// The compact catalog of popular terminal themes,
    /// split by the appearance slot they suit.
    private static let darkThemeNames = Theme.commonDarkThemes.map(\.name)
    private static let lightThemeNames = Theme.commonLightThemes.map(\.name)
}

/// Keeps a failed edit visible without replacing the last working configuration.
struct SettingsRuleDraft {
    var text: String?
    private(set) var error: String?

    mutating func commit(rules: [String], current: [String], apply: ([String]) throws -> Void) {
        do {
            if rules != current { try apply(rules) }
            text = nil
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct SettingsRulesEditor: View {
    let label: String
    let height: CGFloat
    let saved: [String]
    @Binding var draft: SettingsRuleDraft
    let rules: (String) -> [String]
    let apply: ([String]) throws -> Void
    @FocusState private var isEditing: Bool

    var body: some View {
        TextEditor(text: Binding(get: { draft.text ?? saved.joined(separator: "\n") },
                                 set: { draft.text = $0 }))
            .font(.system(.body, design: .monospaced))
            .frame(minHeight: height)
            .accessibilityLabel(label)
            .focused($isEditing)
            .onChange(of: isEditing) { _, editing in if !editing { commit() } }
            .onDisappear(perform: commit)
            .background(SettingsWindowEvent(name: NSWindow.willCloseNotification, action: commit))
        if let error = draft.error {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.red)
                .accessibilityIdentifier("bailey.settings.rulesError")
        } else if draft.text != nil {
            Text(String(localized: "Changes apply when you leave this field.", table: "Settings"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func commit() {
        guard let text = draft.text else { return }
        draft.commit(rules: rules(text), current: saved, apply: apply)
    }
}

/// Matches macOS Settings: a title and explanation form one label stack,
/// while the setting control stays aligned to the row's top-right corner.
private struct DescribedSettingsRow<Control: View>: View {
    let title: String
    let description: String
    let control: Control

    init(
        _ title: String,
        description: String,
        @ViewBuilder control: () -> Control
    ) {
        self.title = title
        self.description = description
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                Text(verbatim: description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            control
        }
    }
}


/// Views of the window-owned model, not a second set of Space preferences.
private struct SettingsSpaceSections: View {
    let application: WorkspaceApplication
    let detail: WorkspaceApplication.SpaceSettingsTarget?
    let openSpace: (WorkspaceApplication.SpaceSettingsTarget) -> Void
    let isDeletingSpace: Bool
    let restoreShortcut: ShortcutBinding?
    let deleteSpace: (WorkspaceApplication.SpaceSettingsTarget) -> Void
    let openSSHProject: (WorkspaceApplication.SpaceSettingsTarget) -> Void
    @State private var windows: [WorkspaceWindowModel] = []
    @State private var selectedWindow: UUID?
    @State private var reorder = ProjectRowReorder()

    private var owner: WorkspaceWindowModel? {
        windows.first { $0.settingsIdentity == (detail?.window ?? selectedWindow) }
    }

    var body: some View {
        Group {
            if let owner {
                Group {
                    if let detail {
                        if let space = owner.space(withID: detail.space) {
                            spaceDetails(space, in: owner)
                        } else { unavailableSpace }
                    } else {
                        spaceList(in: owner)
                    }
                }
                .focusedSceneValue(\.baileySettingsReopenOwner, owner)
            } else if detail != nil {
                unavailableSpace
            } else {
                Section {
                    Text(String(localized: "Open a workspace window to see its spaces.", table: "Settings"))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { refreshWindows() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            refreshWindows()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            refreshWindows(excluding: note.object as? NSWindow)
        }
        .onChange(of: detail, initial: true) { previous, target in
            if let target { selectedWindow = target.window }
            if previous != target { reorder.cancel() }
        }
    }

    private var unavailableSpace: some View {
        Section {
            Text(String(localized: "This space is no longer available.", table: "Settings"))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func spaceList(in owner: WorkspaceWindowModel) -> some View {
        if windows.count > 1 {
            Section {
                Picker(String(localized: "Workspace Window", table: "Settings"), selection: $selectedWindow) {
                    ForEach(Array(windows.enumerated()), id: \.offset) { index, window in
                        Text(String(localized: "Window \(index + 1) · \(window.windowTitle)", table: "Settings"))
                            .tag(Optional(window.settingsIdentity))
                    }
                }
                .accessibilityIdentifier("bailey.settings.spaceWindow")
            }
        }
        Section {
            ForEach(owner.spaces) { space in
                let target = WorkspaceApplication.SpaceSettingsTarget(window: owner.settingsIdentity, space: space.id)
                SpaceReorderRow(
                    item: .init(window: owner.settingsIdentity, id: space.id),
                    name: space.displayName, canReorder: owner.spaces.count > 1,
                    moveFrom: { owner.moveSpace($0, to: space.id) },
                    moveBy: { offset in
                        guard let index = owner.spaces.firstIndex(where: { $0.id == space.id }),
                              owner.spaces.indices.contains(index + offset) else { return }
                        owner.moveSpace(space.id, to: owner.spaces[index + offset].id)
                    }
                ) {
                    Button {
                        openSpace(target)
                    } label: {
                        HStack(spacing: 10) {
                            SpaceIconSwatch(icon: space.icon)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(space.displayName).lineLimit(1)
                                Text(projectCount(owner.projects(inSpace: space.id).count))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("bailey.settings.spaceRow")
                }

            }
            Button {
                if let target = owner.addSpaceForSettings() { openSpace(target) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .frame(width: 32, height: 32)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        .padding(.leading, SpaceReorderRow<Text>.leadingInset)
                        .accessibilityHidden(true)
                    Text(String(localized: "Add Space", table: "Settings"))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bailey.settings.addSpace")
        } footer: {
            Text(String(localized: "Drag spaces to reorder them.", table: "Settings"))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func spaceDetails(_ space: WorkspaceWindowModel.Space, in owner: WorkspaceWindowModel) -> some View {
        let projects = owner.projects(inSpace: space.id)
        let preview = reorder.preview(projects)
        Section {
            SpaceIdentityRow(owner: owner, space: space)
                .id(detail)
        }
        Section(String(localized: "Projects", table: "Settings")) {
            ForEach(Array(projects.enumerated()), id: \.element.id) { slot, project in
                SpaceProjectSettingsRow(owner: owner, space: space.id, project: project,
                                        canReorder: projects.count > 1) { enabled in
                    ProjectRowDrag(reorder: $reorder, id: project.id, enabled: enabled,
                        ids: { owner.projects(inSpace: space.id).map(\.id) },
                        move: { owner.moveProject(project.id, to: $0, inSpace: space.id) }
                    )
                }
                .projectRowLayout(project.id, slot: slot, preview: preview, reorder: $reorder)
            }
            Menu {
                Button(String(localized: "Add Local Folder…", table: "Settings")) {
                    addLocalProject(to: .init(window: owner.settingsIdentity, space: space.id))
                }
                Button(String(localized: "Add SSH Project…", table: "Settings")) {
                    openSSHProject(.init(window: owner.settingsIdentity, space: space.id))
                }
            } label: {
                Label(String(localized: "Add Project", table: "Settings"), systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("bailey.settings.spaceAddProject")
        }
        if owner.canRemoveSpace(space.id) {
            Section {
                LabeledContent {
                    Button(role: .destructive) {
                        deleteSpace(.init(window: owner.settingsIdentity, space: space.id))
                    } label: {
                        Text(String(localized: "Delete…", table: "Settings"))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDeletingSpace)
                    .accessibilityIdentifier("bailey.settings.deleteSpace")
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "Delete Space", table: "Settings"))
                        spaceRestorationNote
                    }
                }
            }
        }
    }

    private var spaceRestorationNote: some View {
        let consequence = String(localized: "Closes its projects.", table: "Settings")
        let description = if let restoreShortcut {
            String(localized: "Closes its projects. Press \(restoreShortcut.displayText) to restore the space.", table: "Settings")
        } else { consequence }

        return ViewThatFits(in: .horizontal) {
            if let restoreShortcut {
                HStack(spacing: 3) {
                    Text(verbatim: consequence)
                    let keys = restoreShortcut.keyboardShortcut.keycaps
                    ForEach(keys.indices, id: \.self) { index in
                        ConfirmationKeycap(text: keys[index])
                    }
                    Text("brings it back.", tableName: "Settings")
                }
            }
            Text(verbatim: description)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description)
        .accessibilityIdentifier("bailey.settings.spaceRestorationNote")
    }

    private func addLocalProject(to target: WorkspaceApplication.SpaceSettingsTarget) {
        guard let settingsWindow = NSApp.keyWindow else { return }
        DispatchQueue.main.async { [weak settingsWindow] in
            guard let settingsWindow, settingsWindow.isVisible,
                  settingsWindow.attachedSheet == nil, application.spaceOwner(for: target) != nil else { return }
            WorkspaceNativeDialogs.chooseFolders(in: settingsWindow) { urls in
                application.spaceOwner(for: target)?.addLocalFolders(urls, toSpace: target.space)
            }
        }
    }

    private func projectCount(_ count: Int) -> String {
        if count == 0 { return String(localized: "No projects", table: "Settings") }
        if count == 1 { return String(localized: "1 project", table: "Settings") }
        return String(localized: "\(count) projects", table: "Settings")
    }

    private func refreshWindows(excluding closingWindow: NSWindow? = nil) {
        let current = application.workspaceWindowsForSettings(excluding: closingWindow)
        windows = current
        guard !current.contains(where: { $0.settingsIdentity == selectedWindow }) else { return }
        let front = NSApp.orderedWindows.lazy.compactMap { candidate in
            current.first { $0.attachedWindow === candidate }
        }.first ?? current.first
        selectedWindow = front?.settingsIdentity
    }
}


private struct SpaceProjectSettingsRow: View {
    let owner: WorkspaceWindowModel
    let space: UUID
    let project: Project
    let canReorder: Bool
    let drag: (Bool) -> ProjectRowDrag
    @State private var renaming = false
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            SpaceReorderGrip(name: project.name, canReorder: canReorder, moveBy: move)
            Image(systemName: project.sshHost == nil ? "folder" : "network")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Group {
                if renaming {
                    TextField(String(localized: "Project Name", table: "Settings"), text: $name,
                              prompt: Text(project.defaultName))
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .focused($nameFocused)
                        .onAppear { nameFocused = true }
                        .onSubmit { finishRename() }
                        .onExitCommand { renaming = false }
                        .accessibilityIdentifier("bailey.settings.projectName")
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(project.name).lineLimit(1)
                        Text(project.sshHost.map { "\($0):\(project.customDirectory)" } ?? project.customDirectory)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(project.name)
                    .accessibilityValue(project.customDirectory)
                    .accessibilityIdentifier("bailey.settings.spaceProject")
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .modifier(drag(canReorder && !renaming))
        .contextMenu {
            Button(String(localized: "Rename Project…", table: "Settings")) {
                name = project.customName ?? project.name
                renaming = true
            }
            if owner.spaces.count > 1 {
                MoveProjectToSpaceMenu(destinations: owner.spaces.filter { $0.id != space }) {
                    owner.moveProject(project.id, toSpace: $0)
                }
            }
            Divider()
            Button(String(localized: "Remove Project", table: "Settings"), role: .destructive) {
                owner.close(project)
            }
        }
        .onChange(of: nameFocused) { _, focused in if !focused { finishRename() } }
        .onDisappear(perform: finishRename)
        .background(SettingsWindowEvent(name: NSWindow.willCloseNotification, action: finishRename))
    }

    private func finishRename() {
        guard renaming else { return }
        renaming = false
        guard !owner.isClosed, owner.projects(inSpace: space).contains(where: { $0 === project }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        project.customName = trimmed.isEmpty || trimmed == project.defaultName ? nil : trimmed
    }

    private func move(_ offset: Int) {
        let siblings = owner.projects(inSpace: space)
        guard let index = siblings.firstIndex(where: { $0 === project }),
              siblings.indices.contains(index + offset) else { return }
        owner.moveProject(project.id, to: siblings[index + offset].id, inSpace: space)
    }
}

private struct SpaceIdentityRow: View {
    let owner: WorkspaceWindowModel
    let space: WorkspaceWindowModel.Space
    @FocusState private var nameFocused: Bool
    @State private var name = ""

    var body: some View {
        HStack(spacing: 12) {
            SpaceIconButton(icon: Binding(get: { space.icon }, set: { owner.updateSpace(space.id, icon: $0) }))
            TextField(String(localized: "Space Name", table: "Sidebar"), text: $name,
                      prompt: Text(space.displayName))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($nameFocused)
                .accessibilityIdentifier("bailey.projects.space.name")
                .onSubmit { commitName(); nameFocused = false }
        }
        .padding(.vertical, 4)
        .onChange(of: space.name, initial: true) { _, saved in
            if !nameFocused { name = saved }
        }
        .onChange(of: nameFocused) { _, focused in
            if !focused { commitName() }
        }
        .onDisappear(perform: commitName)
        .background(SettingsWindowEvent(name: NSWindow.willCloseNotification, action: commitName))
    }

    private func commitName() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { owner.updateSpace(space.id, name: trimmed) }
        name = owner.space(withID: space.id)?.name ?? space.name
    }
}


/// AppKit can close a SwiftUI Window without removing its settings view.
private struct SettingsWindowEvent: NSViewRepresentable {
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


nonisolated struct SpaceReorderItem: Codable, Transferable {
    let window: UUID
    let id: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "chiimagnus.bailey.settings-order", conformingTo: .data))
            .visibility(.ownProcess)
    }

    func sourceID(from items: [Self]) -> UUID? {
        guard items.count == 1, let source = items.first, source.window == window,
              source.id != id else { return nil }
        return source.id
    }
}

private struct SpaceReorderRow<Content: View>: View {
    static var leadingInset: CGFloat { SpaceReorderGrip.width + 8 }

    let item: SpaceReorderItem
    let name: String
    let canReorder: Bool
    let moveFrom: (UUID) -> Bool
    let moveBy: (Int) -> Void
    @ViewBuilder let content: () -> Content
    @State private var isDropTarget = false

    var body: some View {
        HStack(spacing: 8) {
            let grip = SpaceReorderGrip(name: name, canReorder: canReorder, moveBy: moveBy)
            if canReorder {
                grip.draggable(item) { Text(name).padding(6) }
            } else {
                grip
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if isDropTarget && canReorder {
                RoundedRectangle(cornerRadius: 6).fill(.tint.opacity(0.12))
            }
        }
        .contentShape(Rectangle())
        .dropDestination(for: SpaceReorderItem.self) { items, _ in
            guard canReorder, let source = item.sourceID(from: items) else { return false }
            return moveFrom(source)
        } isTargeted: { isDropTarget = $0 }
    }

}

private struct SpaceReorderGrip: View {
    static let width: CGFloat = 28

    let name: String
    let canReorder: Bool
    let moveBy: (Int) -> Void

    var body: some View {
        if canReorder {
            dots
                .pointerStyle(.grabIdle)
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier("bailey.settings.spaceGrip")
                .accessibilityLabel(String(localized: "Reorder \(name)", table: "Settings"))
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .decrement: moveBy(-1)
                    case .increment: moveBy(1)
                    @unknown default: break
                    }
                }
        } else {
            dots.accessibilityHidden(true)
        }
    }

    private var dots: some View {
        Canvas { context, size in
            for x in [-2.0, 2.0] {
                for y in [-4.0, 0, 4] {
                    let dot = CGRect(x: size.width / 2 + x - 1, y: size.height / 2 + y - 1, width: 2, height: 2)
                    context.fill(Path(ellipseIn: dot), with: .foreground)
                }
            }
        }
        .foregroundStyle(.tertiary)
        .frame(width: Self.width, height: 36)
        .contentShape(Rectangle())
    }
}

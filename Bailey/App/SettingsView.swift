import AppKit
import GhosttyTheme
import SwiftUI

private enum SettingsPage: Hashable, Identifiable {
    case general
    case textEditor
    case terminal
    case browser
    case fileManager
    case gitManager
    case spaces
    case notifications
    case portForwarding

    var id: Self { self }

    var title: String {
        switch self {
        case .general: String(localized: "General", table: "Settings")
        case .textEditor: String(localized: "Text Editor", table: "Settings")
        case .terminal: String(localized: "Terminal", table: "Settings")
        case .browser: String(localized: "Browser", table: "Settings")
        case .fileManager: String(localized: "File Manager", table: "Settings")
        case .gitManager: String(localized: "Git Manager", table: "Settings")
        case .spaces: String(localized: "Spaces", table: "Settings")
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
        case .spaces: "square.stack"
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
        Binding(get: { selectedPage }, set: { page in
            guard let page, page != selectedPage else { return }
            visits.replaceSubrange((visitIndex + 1)..., with: [page])
            visitIndex += 1
        })
    }
    @State private var terminalFontFamilies: [String]?
    @State private var relaunchError = ""
    @State private var isShowingRelaunchError = false
    @State private var barkURLInput = ""
    @State private var barkDestinations: [BarkDestination] = []
    @State private var barkBusy = true
    @State private var barkLoaded = false
    @State private var barkStatus: String?
    @State private var excludeDraft = ""
    @State private var excludeError: String?
    @State private var gitHostingDraft = ""
    @State private var gitHostingError: String?

    init(application: WorkspaceApplication, settings: AppSettings = .shared) {
        self.application = application
        self.settings = settings
    }

    var body: some View {
        NavigationSplitView {
            List(selection: sidebarSelection) {
                Section(String(localized: "Preferences", table: "Settings")) {
                    ForEach([SettingsPage.general, .textEditor, .terminal, .browser,
                             .fileManager, .gitManager, .spaces]) { page in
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
            Form {
                switch selectedPage {
                case .general: generalSettings
                case .textEditor: textEditorSettings
                case .terminal: terminalSettings
                case .browser: browserSettings
                case .fileManager: fileManagerSettings
                case .gitManager: gitManagerSettings
                case .spaces: SettingsSpaceSections(application: application)
                case .notifications: notificationSettings
                case .portForwarding: portForwardingSettings
                }
            }
            .formStyle(.grouped)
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
            }
        }
        .frame(width: Self.windowWidth)
        .frame(minHeight: 400, maxHeight: .infinity)
        .alert(
            String(localized: "Couldn’t Relaunch Bailey", table: "Settings"),
            isPresented: $isShowingRelaunchError
        ) {
            Button(String(localized: "OK", table: "Settings"), role: .cancel) {}
        } message: {
            Text(verbatim: relaunchError)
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

        Section(String(localized: "Panels", table: "Settings")) {
            fontSizeRow(String(localized: "Panel font size", table: "Settings"), role: .panel)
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
            || settings.gitViewMode != .tree
            || !settings.gitHostingRules.isEmpty
            || settings.gitAlwaysAcceptCheckout
            || settings.gitAlwaysProceedPushTag
            || settings.filesExclude != AppSettings.defaultFilesExclude
            || settings.wrapLines
            || settings.longLineDisplayWidth != .standard
            || settings.restoreTerminalHistory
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
        Section(String(localized: "Self-hosted Git Providers", table: "Settings")) {
            Text(String(localized: "Use host=provider, for example git.company.com=gitlab.", table: "Settings"))
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $gitHostingDraft)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 80)
                .accessibilityLabel(String(localized: "Custom Git hosting domains", table: "Settings"))
            if let gitHostingError {
                Text(verbatim: gitHostingError).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(String(localized: "Apply", table: "Settings")) {
                    let rules = gitHostingDraft.split(separator: "\n").map(String.init)
                    do {
                        try settings.applyGitHostingRules(rules)
                        gitHostingError = nil
                    } catch {
                        gitHostingError = error.localizedDescription
                    }
                }
            }
        }
        .onAppear {
            gitHostingDraft = settings.gitHostingRules.joined(separator: "\n")
            gitHostingError = nil
        }
    }

    private var fileManagerSettings: some View {
        Section(String(localized: "Excluded files", table: "Settings")) {
            Text(String(localized: "One glob per line. Use ! to keep matching paths. Excluded files stay on disk but are hidden from Files and Quick Open.", table: "Settings"))
                .font(.callout)
                .foregroundStyle(.secondary)
            TextEditor(text: $excludeDraft)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 120)
                .accessibilityLabel(String(localized: "Excluded file patterns", table: "Settings"))
            if let excludeError {
                Text(verbatim: excludeError)
                    .foregroundStyle(.red)
            }
            HStack {
                Button(String(localized: "Restore Default Exclusions", table: "Settings")) {
                    applyExclusions(AppSettings.defaultFilesExclude)
                }
                Spacer()
                Button(String(localized: "Apply", table: "Settings")) {
                    let patterns = excludeDraft.isEmpty ? [] : excludeDraft
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .map(String.init)
                    applyExclusions(excludeDraft.hasSuffix("\n")
                        ? Array(patterns.dropLast()) : patterns)
                }
            }
        }
        .onAppear {
            excludeDraft = settings.filesExclude.joined(separator: "\n")
            excludeError = nil
        }
    }

    private func applyExclusions(_ patterns: [String]) {
        do {
            try settings.applyFilesExclude(patterns)
            excludeDraft = patterns.joined(separator: "\n")
            excludeError = nil
        } catch {
            excludeError = error.localizedDescription
        }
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
    @State private var windows: [WorkspaceWindowModel] = []
    @State private var selectedWindow: ObjectIdentifier?
    @State private var expandedSpaces: Set<UUID> = []

    private var owner: WorkspaceWindowModel? {
        windows.first { ObjectIdentifier($0) == selectedWindow }
    }

    var body: some View {
        Group {
            if let owner {
                if windows.count > 1 {
                    Section {
                        Picker(String(localized: "Workspace Window", table: "Settings"), selection: $selectedWindow) {
                            ForEach(Array(windows.enumerated()), id: \.offset) { index, window in
                                Text(String(localized: "Window \(index + 1) · \(window.windowTitle)", table: "Settings"))
                                    .tag(Optional(ObjectIdentifier(window)))
                            }
                        }
                        .accessibilityIdentifier("bailey.settings.spaceWindow")
                    }
                }
                Section {
                    ForEach(owner.spaces) { space in
                        spaceRow(space, in: owner)
                    }
                } header: {
                    Text(String(localized: "Spaces", table: "Settings"))
                } footer: {
                    Text(String(localized: "Switch and customize spaces from the bottom of the Projects panel.", table: "Settings"))
                        .foregroundStyle(.secondary)
                }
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
        .onChange(of: selectedWindow) {
            expandedSpaces = Set(owner.map { [$0.selectedSpaceID] } ?? [])
        }
    }

    private func spaceRow(_ space: WorkspaceWindowModel.Space, in owner: WorkspaceWindowModel) -> some View {
        let projects = owner.projects(inSpace: space.id)
        let expanded = Binding(
            get: { expandedSpaces.contains(space.id) },
            set: { open in
                if open { expandedSpaces.insert(space.id) }
                else { expandedSpaces.remove(space.id) }
            }
        )
        return DisclosureGroup(isExpanded: expanded) {
            if projects.isEmpty {
                Text(String(localized: "No projects in this space.", table: "Settings"))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(projects) { project in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name)
                                .accessibilityIdentifier("bailey.settings.spaceProject")
                            Text(verbatim: project.customDirectory)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    } icon: {
                        Image(systemName: project.sshHost == nil ? "folder" : "network")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        } label: {
            HStack {
                SpaceGlyph(space: space)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(space.displayName)
                Spacer(minLength: 8)
                if owner.selectedSpaceID == space.id {
                    Text(String(localized: "Current Space", table: "Settings"))
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            }
        }
        .accessibilityIdentifier("bailey.settings.spaceRow")
    }

    private func refreshWindows(excluding closingWindow: NSWindow? = nil) {
        let current = application.workspaceWindowsForSettings(excluding: closingWindow)
        windows = current
        guard !current.contains(where: { ObjectIdentifier($0) == selectedWindow }) else { return }
        let front = NSApp.orderedWindows.lazy.compactMap { candidate in
            current.first { $0.attachedWindow === candidate }
        }.first ?? current.first
        selectedWindow = front.map(ObjectIdentifier.init)
    }
}

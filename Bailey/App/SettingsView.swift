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
    @State private var editor = SpaceEditorDraft(space: nil)
    @State private var isEditingSpace = false
    @State private var dragScope = UUID()

    private var owner: WorkspaceWindowModel? {
        windows.first { ObjectIdentifier($0) == selectedWindow }
    }

    var body: some View {
        Group {
            if let owner {
                if isEditingSpace {
                    spaceDetails($editor, in: owner)
                } else {
                    spaceList(in: owner)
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
            isEditingSpace = false
            dragScope = UUID()
        }
        .onChange(of: owner?.spaces.map(\.id)) {
            if isEditingSpace, let id = editor.space?.id, owner?.spaces.contains(where: { $0.id == id }) != true {
                isEditingSpace = false
            }
        }
    }

    @ViewBuilder
    private func spaceList(in owner: WorkspaceWindowModel) -> some View {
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
            ForEach(Array(owner.spaces.enumerated()), id: \.element.id) { index, space in
                Button {
                    editor = SpaceEditorDraft(space: space)
                    isEditingSpace = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        glyphTile(space.icon, size: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(space.displayName).lineLimit(1)
                            Text(projectCount(owner.projects(inSpace: space.id).count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if owner.selectedSpaceID == space.id {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.secondary)
                                .help(String(localized: "Current Space", table: "Settings"))
                                .accessibilityLabel(String(localized: "Current Space", table: "Settings"))
                        }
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
                .draggable("\(dragScope):\(space.id)")
                .dropDestination(for: String.self) { items, _ in
                    let prefix = "\(dragScope):"
                    guard items.count == 1, let item = items.first, item.hasPrefix(prefix),
                          let id = UUID(uuidString: String(item.dropFirst(prefix.count))),
                          id != space.id, owner.spaces.contains(where: { $0.id == id }) else { return false }
                    owner.moveSpace(id, to: space.id)
                    return true
                }
                .contextMenu {
                    Button(String(localized: "Move Up", table: "Settings")) {
                        moveSpace(space.id, by: -1, in: owner)
                    }
                    .disabled(index == 0)
                    Button(String(localized: "Move Down", table: "Settings")) {
                        moveSpace(space.id, by: 1, in: owner)
                    }
                    .disabled(index + 1 >= owner.spaces.count)
                }
            }
            Button {
                editor = SpaceEditorDraft(space: nil)
                isEditingSpace = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus")
                        .frame(width: 26, height: 26)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityHidden(true)
                    Text(String(localized: "Add Space", table: "Settings"))
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("bailey.settings.addSpace")
        } header: {
            spaceHeader(icon: WorkspaceWindowModel.Space.defaultIcon,
                        title: String(localized: "Spaces", table: "Settings"),
                        subtitle: String(localized: "Group the projects in this window into separate spaces.", table: "Settings"))
        }
    }

    @ViewBuilder
    private func spaceDetails(_ draft: Binding<SpaceEditorDraft>, in owner: WorkspaceWindowModel) -> some View {
        let value = draft.wrappedValue
        let projects = value.space.map { owner.projects(inSpace: $0.id) } ?? []
        let title = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        Section {
            SpaceEditorFields(draft: draft)
        } header: {
            spaceHeader(icon: value.icon,
                        title: title.isEmpty
                            ? value.space?.displayName ?? String(localized: "Add Space", table: "Settings") : title,
                        subtitle: projectCount(projects.count))
        }
        if !projects.isEmpty {
            Section(String(localized: "Projects", table: "Settings")) {
                ForEach(projects) { project in
                    Label(project.name, systemImage: project.sshHost == nil ? "folder" : "network")
                        .lineLimit(1)
                        .help(project.customDirectory)
                        .accessibilityIdentifier("bailey.settings.spaceProject")
                        .contextMenu {
                            Menu(String(localized: "Move to Space", table: "Sidebar")) {
                                ForEach(owner.spaces.filter { $0.id != value.space?.id }) { space in
                                    Button(space.displayName) { owner.moveProject(project.id, toSpace: space.id) }
                                }
                            }
                            .disabled(owner.spaces.count < 2)
                        }
                }
            }
        }
        HStack {
            if let id = value.space?.id, owner.canRemoveSpace(id) {
                Button(String(localized: "Remove Empty Space", table: "Sidebar"), role: .destructive) {
                    isEditingSpace = false
                    owner.removeSpace(id)
                }
            }
            Spacer()
            Button(String(localized: "Cancel", table: "Sidebar")) { isEditingSpace = false }
                .keyboardShortcut(.cancelAction)
            Button(value.space == nil
                   ? String(localized: "Create Space", table: "Settings")
                   : String(localized: "Save Space", table: "Sidebar")) {
                value.save(to: owner)
                isEditingSpace = false
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!value.canSave)
        }
        .buttonStyle(.bordered)
    }

    private func moveSpace(_ id: UUID, by offset: Int, in owner: WorkspaceWindowModel) {
        guard let source = owner.spaces.firstIndex(where: { $0.id == id }),
              owner.spaces.indices.contains(source + offset) else { return }
        owner.moveSpace(id, to: owner.spaces[source + offset].id)
    }

    private func spaceHeader(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            glyphTile(icon, size: 46)
            Text(title)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(subtitle).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .textCase(nil)
    }

    private func projectCount(_ count: Int) -> String {
        if count == 0 { return String(localized: "No projects", table: "Settings") }
        if count == 1 { return String(localized: "1 project", table: "Settings") }
        return String(localized: "\(count) projects", table: "Settings")
    }

    private func glyphTile(_ icon: String, size: CGFloat) -> some View {
        SpaceGlyph(icon: icon)
            .font(.system(size: size * 0.48))
            .frame(width: size, height: size)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: size * 0.23))
            .accessibilityHidden(true)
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

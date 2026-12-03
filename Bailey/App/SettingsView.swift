import AppKit
import GhosttyTheme
import SwiftUI

private enum SettingsPage: Hashable, Identifiable {
    case common
    case textEditor
    case terminal
    case browser
    case fileManager
    case gitManager
    case projects
    case notifications
    case portForwarding

    var id: Self { self }

    var title: String {
        switch self {
        case .common: String(localized: "Common", table: "Settings")
        case .textEditor: String(localized: "Text Editor", table: "Settings")
        case .terminal: String(localized: "Terminal", table: "Settings")
        case .browser: String(localized: "Browser", table: "Settings")
        case .fileManager: String(localized: "File Manager", table: "Settings")
        case .gitManager: String(localized: "Git Manager", table: "Settings")
        case .projects: String(localized: "Projects", table: "Settings")
        case .notifications: String(localized: "Phone Notifications", table: "Settings")
        case .portForwarding: String(localized: "Port Forwarding", table: "Settings")
        }
    }

    var icon: String {
        switch self {
        case .common: "gearshape"
        case .textEditor: "curlybraces"
        case .terminal: "terminal"
        case .browser: "globe"
        case .fileManager: "folder"
        case .gitManager: "point.3.connected.trianglepath.dotted"
        case .projects: "square.split.2x2"
        case .notifications: "bell"
        case .portForwarding: "network"
        }
    }
}

struct SettingsView: View {
    static let windowID = "settings"

    let application: WorkspaceApplication
    @Bindable private var settings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    @State private var visits: [SettingsPage] = [.common]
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

    private var themeAccent: Color {
        Color(nsColor: Theme.terminal(dark: colorScheme == .dark).accentNSColor)
    }

    var body: some View {
        let _ = Theme.changes.revision
        let theme = Theme.terminal(dark: colorScheme == .dark)
        let accent = Color(nsColor: theme.accentNSColor)
        NavigationSplitView {
            List(selection: sidebarSelection) {
                Section(String(localized: "Preferences", table: "Settings")) {
                    ForEach([SettingsPage.common, .textEditor, .terminal, .browser,
                             .fileManager, .gitManager, .projects]) { page in
                        sidebarRow(page, accent: accent)
                    }
                }
                Section(String(localized: "Connections", table: "Settings")) {
                    ForEach([SettingsPage.portForwarding, .notifications]) { page in
                        if !BaileyInstanceMode.isIsolated || page != .notifications {
                            sidebarRow(page, accent: accent)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .background(theme.isBaileyDefault ? Color.clear : Color(nsColor: theme.sidebarNSColor))
            .foregroundStyle(Color(nsColor: theme.foregroundNSColor))
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 180, ideal: 195, max: 215)
        } detail: {
            Form {
                switch selectedPage {
                case .common: commonSettings
                case .textEditor: textEditorSettings
                case .terminal: terminalSettings
                case .browser: browserSettings
                case .fileManager: fileManagerSettings
                case .gitManager: gitManagerSettings
                case .projects: placeholderSettings
                case .notifications: notificationSettings
                case .portForwarding: portForwardingSettings
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(theme.isBaileyDefault ? Color.clear : Color(nsColor: theme.backgroundNSColor))
            .foregroundStyle(Color(nsColor: theme.foregroundNSColor))
            .tint(Color(nsColor: theme.foregroundNSColor))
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
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
        .alert(
            String(localized: "Couldn’t Relaunch Bailey", table: "Settings"),
            isPresented: $isShowingRelaunchError
        ) {
            Button(String(localized: "OK", table: "Settings"), role: .cancel) {}
        } message: {
            Text(verbatim: relaunchError)
        }
    }

    private func sidebarRow(_ page: SettingsPage, accent: Color) -> some View {
        let selected = selectedPage == page
        return Label {
            Text(page.title)
                .foregroundStyle(selected ? Color.white : Color.primary)
        } icon: {
            Image(systemName: page.icon)
                .foregroundStyle(selected ? Color.primary : accent)
        }
        .tag(page)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? accent : Color.clear)
                .padding(.horizontal, 8)
        )
    }

    private var appearancePicker: some View {
        Picker(String(localized: "Theme", table: "Settings"), selection: $settings.theme) {
            ForEach(AppTheme.allCases) { theme in
                Text(theme.title).tag(theme)
            }
        }
    }

    @ViewBuilder
    private var commonSettings: some View {
        Section(String(localized: "Appearance", table: "Settings")) {
            if #available(macOS 27.0, *) {
                appearancePicker.pickerStyle(.tabs)
            } else {
                appearancePicker.pickerStyle(.segmented).tint(themeAccent)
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
                .tint(themeAccent)
                .accessibilityIdentifier("bailey.settings.externalBrowser")
        } footer: {
            Text(String(localized: "Applies to web links in Markdown previews and source. Turn off to open them in Bailey.",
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

        Section(String(localized: "Preview", table: "Settings")) {
            FontThickenPreview(font: previewFont, thicken: settings.fontThicken)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: """
                bailey ❯ echo "the quick brown fox" 0O 1lI
                \u{E0A0} main \u{E0B0} ~/dev/bailey \u{E711} \u{F024B} \u{F0A7D}
                bold — permission denied (os error 13)
                """))
                .accessibilityAddTraits(.isStaticText)
        }

        Section(String(localized: "Terminal", table: "Settings")) {
            Picker(String(localized: "Cursor shape", table: "Terminal"), selection: $settings.cursorShape) {
                ForEach(TerminalCursorShape.allCases, id: \.self) { shape in
                    Text(shape.title).tag(shape)
                }
            }
            Toggle(String(localized: "Blink cursor", table: "Terminal"), isOn: $settings.cursorBlinking)
                .tint(themeAccent)

            DescribedSettingsRow(
                String(localized: "Thicken font strokes", table: "Settings"),
                description: String(localized: "Renders terminal text with slightly heavier strokes, like classic macOS font smoothing", table: "Settings")
            ) {
                Toggle(String(localized: "Thicken font strokes", table: "Settings"), isOn: $settings.fontThicken)
                    .labelsHidden()
                    .tint(themeAccent)
            }

            DescribedSettingsRow(
                String(localized: "Use Option as Alt/Meta", table: "Settings"),
                description: String(localized: "Sends Option-key combinations to terminal programs as Meta shortcuts instead of macOS text input", table: "Settings")
            ) {
                Toggle(String(localized: "Use Option as Alt/Meta", table: "Settings"), isOn: $settings.macosOptionAsAlt)
                    .labelsHidden()
                    .tint(themeAccent)
            }

            DescribedSettingsRow(
                String(localized: "Restore session history on relaunch", table: "Settings"),
                description: String(localized: "Reopened terminals show their previous scrollback above a fresh shell", table: "Settings")
            ) {
                Toggle(String(localized: "Restore session history on relaunch", table: "Settings"), isOn: $settings.restoreTerminalHistory)
                    .labelsHidden()
                    .tint(themeAccent)
            }
        }
    }

    private func fontSizeRow(_ title: String, role: FontSizeRole) -> some View {
        let value = Binding(get: { settings.fontSize(for: role) },
                            set: { settings.setFontSize($0, for: role) })
        return HStack {
            Text(title)
            Slider(value: value, in: role.range, step: 1)
                .tint(themeAccent)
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
                .tint(themeAccent)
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

    private var placeholderSettings: some View {
        Section {
            Text(String(localized: "No settings are available yet.", table: "Settings"))
                .foregroundStyle(.secondary)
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
            TunnelSettingsRow()
                .frame(height: 210)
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

    private var previewFont: NSFont {
        TerminalFont.resolve(family: settings.fontFamily, size: CGFloat(settings.fontSize))
    }

    private func relaunch() {
        Task { @MainActor in
            guard await application.saveBeforeTermination() else { return }

            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.activates = true
            NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL,
                configuration: configuration
            ) { _, error in
                DispatchQueue.main.async {
                    if let error {
                        application.cancelPreparedTermination()
                        relaunchError = error.localizedDescription
                        isShowingRelaunchError = true
                    } else {
                        NSApp.terminate(nil)
                    }
                }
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

/// Settings font preview that honors `font-thicken`. Ghostty thickens by
/// enabling CoreText font smoothing when rasterizing glyphs; SwiftUI `Text`
/// does not, so toggling the setting left this preview unchanged.
private struct FontThickenPreview: NSViewRepresentable {
    var font: NSFont
    var thicken: Bool

    func makeNSView(context: Context) -> FontThickenPreviewView {
        FontThickenPreviewView()
    }

    func updateNSView(_ view: FontThickenPreviewView, context: Context) {
        view.previewFont = font
        view.thicken = thicken
        view.needsDisplay = true
        view.invalidateIntrinsicContentSize()
    }
}

private final class FontThickenPreviewView: NSView {
    var previewFont: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var thicken = false

    /// Regular / icon / bold lines — same samples as the old SwiftUI preview.
    private let lines: [(text: String, bold: Bool)] = [
        ("bailey ❯ echo \"the quick brown fox\" 0O 1lI", false),
        ("\u{E0A0} main \u{E0B0} ~/dev/bailey \u{E711} \u{F024B} \u{F0A7D}", false),
        ("bold — permission denied (os error 13)", true),
    ]

    private let lineSpacing: CGFloat = 6
    private let verticalPadding: CGFloat = 4

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        let lineHeight = ceil(previewFont.boundingRectForFont.height)
        let height = verticalPadding * 2
            + CGFloat(lines.count) * lineHeight
            + CGFloat(max(0, lines.count - 1)) * lineSpacing
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Mirror Ghostty's CoreText glyph path (face/coretext.zig):
        // font-thicken == shouldSmoothFonts.
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(thicken)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        ctx.setAllowsFontSubpixelQuantization(false)
        ctx.setShouldSubpixelQuantizeFonts(false)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let color = NSColor.labelColor
        var y = verticalPadding
        let lineHeight = ceil(previewFont.boundingRectForFont.height)
        for (text, bold) in lines {
            let font = bold
                ? NSFontManager.shared.convert(previewFont, toHaveTrait: .boldFontMask)
                : previewFont
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
            ]
            (text as NSString).draw(at: NSPoint(x: 0, y: y), withAttributes: attrs)
            y += lineHeight + lineSpacing
        }
    }
}


#Preview {
    SettingsView(application: WorkspaceApplication())
}

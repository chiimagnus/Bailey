import AppKit
import GhosttyTheme
import SwiftUI

private struct AppIconSettingsRow: View {
    let settings: AppSettings
    @State private var expanded = false
    @State private var preview: AppIconChoice?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Button {
                if !expanded { preview = settings.appIcon }
                withAnimation(reduceMotion ? nil : .smooth) { expanded.toggle() }
            } label: {
                HStack {
                    Text("App Icon", tableName: "Settings")
                    Spacer()
                    image(settings.appIcon, size: 34)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(settings.appIcon.title)
            .accessibilityIdentifier("bailey.settings.appIcon.toggle")

            if expanded {
                GeometryReader { geometry in
                    let center = geometry.size.width / 2
                    let reduced = reduceMotion
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            ForEach(AppIconChoice.allCases) { icon in
                                Button { browse(icon) } label: { image(icon, size: 240) }
                                    .buttonStyle(.plain)
                                    .frame(width: 155, height: 222)
                                    .visualEffect { content, proxy in
                                        let d = (proxy.frame(in: .named("appIconCarousel")).midX - center) / 155
                                        let t = max(-1, min(1, d))
                                        return content.scaleEffect(1 - 0.33 * abs(t))
                                            .rotation3DEffect(.degrees(reduced ? 0 : -49.5 * Double(t)),
                                                              axis: (x: 0, y: 1, z: 0), perspective: 0.35)
                                    }
                                    .accessibilityLabel(icon.title)
                                    .accessibilityIdentifier("bailey.settings.appIcon.preview.\(icon.rawValue)")
                                    .id(icon)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, max(0, center - 77.5), for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .alwaysByOne))
                    .scrollPosition(id: $preview, anchor: .center)
                    .scrollIndicators(.hidden)
                    .coordinateSpace(name: "appIconCarousel")
                }
                .frame(height: 222)

                HStack(spacing: 0) {
                    ForEach(AppIconChoice.allCases) { icon in
                        Button { browse(icon) } label: {
                            Circle().fill(Color.primary.opacity(icon == preview ? 1 : 0.13))
                                .frame(width: 6, height: 6)
                                .frame(width: 15, height: 26).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(icon.title)
                        .accessibilityAddTraits(icon == preview ? .isSelected : [])
                        .accessibilityIdentifier("bailey.settings.appIcon.page.\(icon.rawValue)")
                    }
                }
                let selected = preview ?? settings.appIcon
                Button(selected == settings.appIcon ? String(localized: "In the Dock", table: "Settings")
                                                    : String(localized: "Choose", table: "Settings")) {
                    do { try settings.selectAppIcon(selected) }
                    catch { NSApp.presentError(error) }
                }
                .buttonStyle(.bordered)
                .disabled(selected == settings.appIcon)
                .padding(.bottom, 8)
                .accessibilityIdentifier("bailey.settings.appIcon.choose")
            }
        }
        .background(SettingsWindowEvent(name: NSWindow.willCloseNotification) { expanded = false })
    }

    @ViewBuilder private func image(_ icon: AppIconChoice, size: CGFloat) -> some View {
        if let image = icon.image() {
            Image(nsImage: image).resizable().scaledToFit().frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    private func browse(_ icon: AppIconChoice) {
        withAnimation(reduceMotion ? nil : .interpolatingSpring(stiffness: 370, damping: 23)) {
            preview = icon
        }
    }
}

struct GeneralSettingsSections: View {
    @Bindable var settings: AppSettings
    @Binding var monospaceFontFamilies: [String]?

    private var appearancePicker: some View {
        Picker(String(localized: "Theme", table: "Settings"), selection: $settings.theme) {
            ForEach(AppTheme.allCases) { theme in
                Text(theme.title).tag(theme)
            }
        }
    }

    @ViewBuilder
    var body: some View {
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

            if settings.languageChangePending {
                Text("Language changes take effect the next time Bailey opens.", tableName: "Settings")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            AppIconSettingsRow(settings: settings)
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

        let families = monospaceFontFamilies ?? [settings.fontFamily].filter { !$0.isEmpty }
        Section {
            SettingsFontSizeRow(String(localized: "Font Size", table: "Settings"), role: .panel, settings: settings)
            Picker(String(localized: "Monospace font", table: "Settings"), selection: $settings.fontFamily) {
                Text(String(localized: "\(TerminalFont.bundledFamily) (Bundled)", table: "Settings")).tag("")
                Divider()
                ForEach(families, id: \.self) { family in
                    Text(family).tag(family)
                }
            }
            .accessibilityIdentifier("bailey.settings.monospaceFont")
            .onAppear {
                if monospaceFontFamilies == nil {
                    monospaceFontFamilies = Array(TerminalFont.selectableFamilies().dropFirst())
                }
            }
        } header: {
            Text(String(localized: "Interface", table: "Settings"))
        } footer: {
            Text(String(localized: "Shared by the terminal, text editor, and Git diff.", table: "Settings"))
        }

        Section(String(localized: "Tabs", table: "Settings")) {
            Toggle(String(localized: "Show tab close button on hover", table: "Settings"),
                   isOn: $settings.showTabCloseOnHover)
                .accessibilityIdentifier("bailey.settings.showTabCloseOnHover")
        }

        Section {
            Toggle(String(localized: "Open web links in the default browser", table: "Settings"),
                   isOn: $settings.openWebLinksInDefaultBrowser)
                .accessibilityIdentifier("bailey.settings.externalBrowser")
        } header: {
            Text(String(localized: "Links", table: "Settings"))
        } footer: {
            Text(String(localized: "Applies to web links in Markdown, HTML previews, and PDF. Turn off to open them in Bailey.",
                        table: "Settings"))
        }
    }

    /// The compact catalog of popular terminal themes,
    /// split by the appearance slot they suit.
    private static let darkThemeNames = Theme.commonDarkThemes.map(\.name)
    private static let lightThemeNames = Theme.commonLightThemes.map(\.name)
}

struct TerminalSettingsSections: View {
    @Bindable var settings: AppSettings

    @ViewBuilder
    var body: some View {
        Section(String(localized: "Font", table: "Settings")) {
            SettingsFontSizeRow(String(localized: "Size", table: "Settings"), role: .terminal, settings: settings)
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
}

struct TextEditorSettingsSections: View {
    @Bindable var settings: AppSettings

    @ViewBuilder
    var body: some View {
        Section(String(localized: "Font", table: "Settings")) {
            SettingsFontSizeRow(String(localized: "Editor font size", table: "Settings"), role: .editor, settings: settings)
        }
        Section(String(localized: "Text Editing", table: "Settings")) {
            Picker(String(localized: "Word Wrap", table: "Settings"), selection: $settings.editorWrapMode) {
                ForEach(EditorWrapMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .accessibilityIdentifier("bailey.settings.editorWrapMode")
            Picker(String(localized: "Long line display width", table: "Settings"),
                   selection: $settings.longLineDisplayWidth) {
                ForEach(LongLineDisplayWidth.allCases) { width in
                    Text(width.title).tag(width)
                }
            }
            .accessibilityIdentifier("bailey.settings.longLineDisplayWidth")
            Text(String(localized: "Limits display only, never file content. Show all wraps lines beyond 24,576 pt.", table: "Settings"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

struct GitSettingsSections: View {
    @Bindable var settings: AppSettings
    @Binding var draft: SettingsRuleDraft

    @ViewBuilder
    var body: some View {
        Section(String(localized: "Git", table: "Settings")) {
            Picker(String(localized: "File layout", table: "Settings"), selection: $settings.gitViewMode) {
                Text(String(localized: "Tree", table: "Settings")).tag(GitViewMode.tree)
                Text(String(localized: "List", table: "Settings")).tag(GitViewMode.list)
            }
            Toggle(String(localized: "Smart scrolling", table: "Settings"), isOn: $settings.gitSmartScroll)
                .accessibilityIdentifier("bailey.settings.git.smartScroll")
        }
        Section {
            SettingsRulesEditor(
                label: String(localized: "Custom Git hosting domains", table: "Settings"),
                height: 72, saved: settings.gitHostingRules, draft: $draft,
                rules: { $0.split(whereSeparator: \.isNewline).map(String.init) },
                apply: settings.applyGitHostingRules
            )
        } header: {
            Text(String(localized: "Self-hosted Git Providers", table: "Settings"))
        } footer: {
            Text(String(localized: "Use host=provider, for example git.company.com=gitlab.", table: "Settings"))
        }
    }
}

struct FileManagerSettingsSections: View {
    @Bindable var settings: AppSettings
    @Binding var draft: SettingsRuleDraft

    var body: some View {
        Section(String(localized: "Project Switching", table: "Settings")) {
            Picker(selection: $settings.filesProjectCollapseScope) {
                ForEach(ProjectCollapseScope.allCases) { scope in
                    Text(scope.title).tag(scope)
                }
            } label: {
                SettingsInfoLabel(
                    String(localized: "Automatically collapse when switching projects", table: "Settings"),
                    description: String(localized: "Choose which other project roots to collapse. Nested folders keep their expansion state; switching spaces preserves project roots.", table: "Settings")
                )
            }
            .accessibilityIdentifier("bailey.settings.files.projectCollapseScope")
            Toggle(isOn: $settings.filesAutoExpandSelectedProject) {
                SettingsInfoLabel(
                    String(localized: "Automatically expand the target project when switching", table: "Settings"),
                    description: String(localized: "When off, the target project keeps its existing expansion state. Manual expansion and switching spaces are unaffected.", table: "Settings")
                )
            }
            .accessibilityIdentifier("bailey.settings.files.autoExpandSelectedProject")
            Toggle(isOn: $settings.filesToggleCurrentProjectOnRepeat) {
                SettingsInfoLabel(
                    String(localized: "Toggle expansion by pressing the current project shortcut again", table: "Settings"),
                    description: String(localized: "Press the active project's position shortcut again to collapse or expand its root. The active project, nested folders and open tabs are preserved.", table: "Settings")
                )
            }
            .accessibilityIdentifier("bailey.settings.files.toggleCurrentProjectOnRepeat")
        }
        Section {
            SettingsRulesEditor(
                label: String(localized: "Excluded file patterns", table: "Settings"),
                height: 108, saved: settings.filesExclude, draft: $draft,
                rules: Self.excludedFileRules,
                apply: settings.applyFilesExclude
            )
        } header: {
            Text(String(localized: "Excluded files", table: "Settings"))
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "One glob per line. Use ! to keep matching paths. Excluded files stay on disk but are hidden from Files and Quick Open.", table: "Settings"))
                Button(String(localized: "Restore Default Exclusions", table: "Settings")) {
                    draft.commit(rules: AppSettings.defaultFilesExclude,
                                 current: settings.filesExclude, apply: settings.applyFilesExclude)
                }
                .controlSize(.small)
                .disabled(settings.filesExclude == AppSettings.defaultFilesExclude && draft.text == nil)
            }
        }
    }

    static func excludedFileRules(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return (lines.last?.isEmpty == true ? lines.dropLast() : lines[...]).map(String.init)
    }
}

struct SettingsFontSizeRow: View {
    let title: String
    let role: FontSizeRole
    let settings: AppSettings

    init(_ title: String, role: FontSizeRole, settings: AppSettings) {
        self.title = title
        self.role = role
        self.settings = settings
    }

    var body: some View {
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
}

/// Keeps a failed edit visible without replacing the last working configuration.
struct SettingsRuleDraft {
    var text: String?
    private(set) var error: String?

    mutating func commit(rules: [String], current: [String], retainingText: Bool = false,
                         apply: ([String]) throws -> Void) {
        do {
            if rules != current { try apply(rules) }
            if !retainingText { text = nil }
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
            .task(id: draft.text) {
                guard let text = draft.text else { return }
                do { try await Task.sleep(for: .milliseconds(600)) }
                catch { return }
                guard !Task.isCancelled, draft.text == text else { return }
                saveDraft(retainingText: isEditing)
            }
            .onExitCommand(perform: finishEditing)
            .onChange(of: isEditing) { _, editing in if !editing { commit() } }
            .onDisappear(perform: commit)
            .background(SettingsWindowEvent(name: NSWindow.willCloseNotification, action: commit))
        if let error = draft.error {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.red)
                .accessibilityIdentifier("bailey.settings.rulesError")
        }
    }

    private func saveDraft(retainingText: Bool) {
        guard let text = draft.text else { return }
        draft.commit(rules: rules(text), current: saved, retainingText: retainingText, apply: apply)
    }

    private func commit() { saveDraft(retainingText: false) }

    private func finishEditing() {
        isEditing = false
        commit()
    }
}

/// Keeps static guidance beside the relevant native setting rather than in a separate row.
struct SettingsInfoLabel: View {
    let title: String
    let description: String

    init(_ title: String, description: String) {
        self.title = title
        self.description = description
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: title)
            Image(systemName: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .tooltip(description, edge: .below)
                .accessibilityLabel(Text(verbatim: description))
                .accessibilityIdentifier("bailey.settings.info")
        }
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

import Observation
import SwiftUI

@Observable
final class PluginCenterPresentation {
    nonisolated let id = UUID()

    enum Category: String, CaseIterable {
        case all, previews, utilities

        var title: String {
            switch self {
            case .all: String(localized: "All Plugins", table: "Workspace")
            case .previews: String(localized: "File Previews", table: "Workspace")
            case .utilities: String(localized: "Utilities", table: "Workspace")
            }
        }
    }

    struct Entry: Identifiable {
        let id: String
        let page: SettingsPage
        let category: Category
        let detail: String

        init?(_ page: SettingsPage) {
            self.page = page
            switch page {
            case .preview(let kind):
                id = "bailey.preview.\(kind.rawValue)"
                category = .previews
                detail = switch kind {
                case .markdown:
                    String(localized: "Read Markdown with rendered headings, tables, and code blocks.", table: "Workspace")
                case .table:
                    String(localized: "Edit CSV and TSV files as tables, and browse Excel worksheets.", table: "Workspace")
                case .image:
                    String(localized: "View and zoom images, including SVG files.", table: "Workspace")
                case .pdf:
                    String(localized: "Read, search, and navigate PDF documents.", table: "Workspace")
                case .word:
                    String(localized: "Read Word documents in a preview without editing the source file.", table: "Workspace")
                }
            case .portForwarding:
                id = "bailey.port-forwarding"
                category = .utilities
                detail = String(localized: "Use SSH tunnels to forward ports between this Mac and a remote machine.", table: "Workspace")
            case .notifications:
                id = "bailey.phone-notifications"
                category = .utilities
                detail = String(localized: "Send terminal session notifications to your phone with Bark.", table: "Workspace")
            default:
                return nil
            }
        }
    }

    private static let inventory = SettingsPage.builtInExtensionPages.compactMap { Entry($0) }
    var search = ""
    var category = Category.all
    var preferredEntryID: String?

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasFilters: Bool { category != .all || !query.isEmpty }

    var matches: [Entry] {
        let query = self.query
        return Self.inventory.filter { entry in
            (category == .all || category == entry.category)
                && (query.isEmpty || entry.page.title.localizedStandardContains(query)
                    || entry.detail.localizedStandardContains(query)
                    || entry.id.localizedStandardContains(query))
        }
    }

    func selectedEntry(in entries: [Entry]) -> Entry? {
        entries.first { $0.id == preferredEntryID } ?? entries.first
    }

    func reset() {
        search = ""
        category = .all
        preferredEntryID = nil
    }
}

struct PluginCenterView: View {
    @Environment(\.dockMetrics) private var metrics
    let presentation: PluginCenterPresentation
    let copyText: (String) -> Void

    var body: some View {
        let entries = presentation.matches
        let selected = presentation.selectedEntry(in: entries)
        DockSidebarDetail(fontSize: AppSettings.shared.panelFontSize) {
            List(selection: Binding(
                get: { selected?.id },
                set: { if let id = $0 { presentation.preferredEntryID = id } }
            )) {
                ForEach(PluginCenterPresentation.Category.allCases, id: \.self) { category in
                    let group = entries.filter { $0.category == category }
                    if !group.isEmpty {
                        Section(category.title) {
                            ForEach(group) { entry in
                                DockSidebarRow(title: entry.page.title, icon: entry.page.icon)
                                    .tag(entry.id)
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("bailey.plugins.list")
        } detail: {
            if let selected {
                detail(selected)
                    .id(selected.id)
            } else {
                ContentUnavailableView {
                    Label(String(localized: "No Matching Plugins", table: "Workspace"), systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("bailey.plugins.noMatches")
            }
        }
        .clipped()
        .onDisappear { presentation.reset() }
    }

    private func detail(_ entry: PluginCenterPresentation.Entry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14 * metrics.scale) {
                HStack(alignment: .top, spacing: 10 * metrics.scale) {
                    Image(systemName: entry.page.icon)
                        .panelFont(size: 24)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4 * metrics.scale) {
                        Text(entry.page.title)
                            .panelFont(size: 19, weight: .semibold)
                        HStack(spacing: 6 * metrics.scale) {
                            Text("Bailey")
                            Text("Built-in Plugin", tableName: "Workspace")
                        }
                        .panelFont(size: 11)
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    actions(for: entry)
                }
                Text(entry.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16 * metrics.scale)
        }
        .accessibilityLabel(entry.page.title)
        .accessibilityIdentifier("bailey.plugins.detail")
    }

    private func actions(for entry: PluginCenterPresentation.Entry) -> some View {
        Menu {
            Button(String(localized: "Copy Plugin ID", table: "Workspace")) { copyText(entry.id) }
            Button(String(localized: "Copy Author Info", table: "Workspace")) { copyText("Bailey") }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .systemPresentationTypography()
        .accessibilityLabel(String(localized: "Plugin Actions", table: "Workspace"))
    }
}

struct PluginDockControls: View {
    @Bindable var presentation: PluginCenterPresentation
    let metrics: DockMetrics
    let availableWidth: CGFloat
    let isActive: Bool
    let activate: () -> Bool
    @State private var showsFilters = false
    @FocusState private var searchFocused: Bool

    private var inlineWidth: CGFloat { 220 * metrics.scale }
    private var isCompact: Bool { availableWidth < inlineWidth }
    var width: CGFloat {
        if !isCompact { return inlineWidth }
        return availableWidth >= metrics.itemHeight ? metrics.itemHeight : 0
    }

    var body: some View {
        Group {
            if isCompact {
                ChromeIconButton(systemImage: presentation.hasFilters ? "magnifyingglass.circle.fill" : "magnifyingglass",
                                 tooltip: searchTitle) {
                    if activate() { showsFilters.toggle() }
                }
                .accessibilityLabel(searchTitle)
                .accessibilityIdentifier("bailey.plugins.openFilters")
                .popover(isPresented: $showsFilters, arrowEdge: .bottom) {
                    VStack(alignment: .leading) {
                        searchField
                        categoryPicker(selection: $presentation.category)
                            .neutralMenuPicker()
                    }
                    .frame(width: 220)
                    .padding(8)
                    .systemPresentationTypography()
                    .onAppear { searchFocused = true }
                }
            } else {
                HStack(spacing: metrics.itemSpacing) {
                    searchField
                        .font(.system(size: 12 * metrics.scale))
                        .onChange(of: searchFocused) { _, focused in
                            if focused { _ = activate() }
                        }
                    filterMenu
                }
            }
        }
        .controlSize(.small)
        .frame(width: width)
        .onChange(of: isActive) { _, active in
            if !active { showsFilters = false }
        }
        .onChange(of: isCompact) { _, compact in
            if !compact { showsFilters = false }
        }
    }

    private var searchTitle: String { String(localized: "Search Plugins", table: "Workspace") }
    private var filterTitle: String { String(localized: "Filter Plugins", table: "Workspace") }
    private var filterIcon: String {
        presentation.category == .all ? "line.3.horizontal.decrease.circle"
            : "line.3.horizontal.decrease.circle.fill"
    }

    private var searchField: some View {
        TextField(searchTitle, text: $presentation.search)
            .textFieldStyle(.roundedBorder)
            .focused($searchFocused)
            .accessibilityIdentifier("bailey.plugins.search")
    }

    private var filterMenu: some View {
        Menu {
            categoryPicker(selection: Binding(
                get: { presentation.category },
                set: { if activate() { presentation.category = $0 } }
            ))
            .labelsHidden()
            .pickerStyle(.inline)
        } label: {
            Image(systemName: filterIcon)
                .font(.system(size: 13 * metrics.scale))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: metrics.itemHeight)
        .systemPresentationTypography()
        .accessibilityLabel(filterTitle)
        .accessibilityValue(presentation.category.title)
        .accessibilityIdentifier("bailey.plugins.category")
    }

    private func categoryPicker(selection: Binding<PluginCenterPresentation.Category>) -> some View {
        Picker(filterTitle, selection: selection) {
            ForEach(PluginCenterPresentation.Category.allCases, id: \.self) { category in
                Text(category.title).tag(category)
            }
        }
    }
}

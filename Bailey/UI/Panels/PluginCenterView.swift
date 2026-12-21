import SwiftUI

struct PluginCenterView: View {
    private enum Category: String, CaseIterable {
        case all, previews, utilities

        var title: String {
            switch self {
            case .all: String(localized: "All Plugins", table: "Workspace")
            case .previews: String(localized: "File Previews", table: "Workspace")
            case .utilities: String(localized: "Utilities", table: "Workspace")
            }
        }
    }

    private struct Entry: Identifiable {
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

    let copyText: (String) -> Void
    @State private var search = ""
    @State private var category = Category.all

    private var matches: [Entry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return SettingsPage.builtInExtensionPages.compactMap(Entry.init).filter { entry in
            (category == .all || category == entry.category)
                && (query.isEmpty || entry.page.title.localizedStandardContains(query)
                    || entry.detail.localizedStandardContains(query)
                    || entry.id.localizedStandardContains(query))
        }
    }

    var body: some View {
        let entries = matches
        VStack(alignment: .leading, spacing: 8) {
            controls

            if entries.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "No Matching Plugins", table: "Workspace"), systemImage: "magnifyingglass")
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(entries, content: card)
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.panelFontScale, PanelTypography.scale(for: AppSettings.shared.panelFontSize))
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 7) {
            TextField(String(localized: "Search Plugins", table: "Workspace"), text: $search)
                .textFieldStyle(.roundedBorder)
                .panelFont(size: 13)
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(Category.allCases, id: \.self) { item in
                        Button {
                            category = item
                        } label: {
                            Text(item.title)
                                .panelFont(size: 12, weight: category == item ? .semibold : .regular)
                                .foregroundStyle(category == item ? Color(nsColor: Theme.accent) : .secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(category == item ? Color(nsColor: Theme.accent).opacity(0.12) : .clear,
                                            in: RoundedRectangle(cornerRadius: 4))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(category == item ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private func card(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(entry.page.title, systemImage: entry.page.icon)
                .panelFont(size: 14, weight: .semibold)
            Text(entry.detail)
                .panelFont(size: 13)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Text("Bailey")
                    .lineLimit(1)
                Text("Built-in Plugin", tableName: "Workspace")
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                Spacer(minLength: 0)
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
            .panelFont(size: 11)
            .foregroundStyle(.secondary)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.1))
        }
        .accessibilityElement(children: .contain)
    }
}

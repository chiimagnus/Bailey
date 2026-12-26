import SwiftUI

struct ShortcutSettingsSearch {
    var query = ""
    var keyQuery: ShortcutBinding?

    func includes(_ entry: ShortcutSettingsEntry) -> Bool {
        (keyQuery.map { entry.matches($0) } ?? true) && (query.isEmpty || entry.matches(query))
    }
}

enum ShortcutCommandSearch {
    static func matches(
        _ query: String, title: String, identifier: String, shortcut: String?, sectionTitle: String? = nil
    ) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return true }
        if title.localizedStandardContains(query) || identifier.localizedStandardContains(query)
            || shortcut?.localizedStandardContains(query) == true
            || sectionTitle?.localizedStandardContains(query) == true { return true }

        guard !query.contains(where: { "⌃⌥⇧⌘".contains($0) }) else { return false }
        let letters = searchableCharacters(in: query)
        guard !letters.isEmpty else { return false }
        return [title, identifier].contains { candidate in
            var remaining = letters.makeIterator()
            var next = remaining.next()
            for character in searchableCharacters(in: candidate) where character == next {
                next = remaining.next()
                if next == nil { return true }
            }
            return false
        }
    }

    private static func searchableCharacters(in text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
    }
}

struct SettingsShortcutFilters: View {
    @Environment(\.dockMetrics) private var metrics
    @Binding var search: ShortcutSettingsSearch
    let isActive: Bool
    let isCompact: Bool
    let activate: () -> Bool
    @State private var preview: [String]?
    @State private var showsSearch = false
    @FocusState private var searchFocused: Bool

    private var keyText: String? {
        preview.map { $0.isEmpty ? String(localized: "Press Shortcut", table: "Settings") : $0.joined() }
            ?? search.keyQuery?.displayText
    }

    var body: some View {
        HStack(spacing: metrics.itemSpacing) {
            if isCompact {
                ChromeIconButton(systemImage: search.query.isEmpty ? "magnifyingglass" : "magnifyingglass.circle.fill",
                                 tooltip: String(localized: "Search Shortcuts", table: "Settings")) {
                    if activate() { showsSearch.toggle() }
                }
                .accessibilityLabel(Text("Search Shortcuts", tableName: "Settings"))
                .accessibilityIdentifier("bailey.settings.shortcuts.openSearch")
                .popover(isPresented: $showsSearch, arrowEdge: .bottom) {
                    searchField
                        .frame(width: 200)
                        .padding(8)
                        .systemPresentationTypography()
                        .onAppear { searchFocused = true }
                }
            } else {
                searchField
                    .font(.system(size: 12 * metrics.scale))
                    .onChange(of: searchFocused) { _, focused in
                        if focused { _ = activate() }
                    }
            }
            keySearchButton
        }
        .controlSize(.small)
        .background {
            if isActive && preview != nil { ShortcutKeyboardCapture(onInput: receive) }
        }
        .onChange(of: isActive) { _, active in
            if !active {
                preview = nil
                showsSearch = false
            }
        }
        .onChange(of: isCompact) { _, compact in
            if !compact { showsSearch = false }
        }
    }

    private var searchField: some View {
        TextField(text: $search.query) {
            Text("Search Shortcuts", tableName: "Settings")
        }
        .textFieldStyle(.roundedBorder)
        .focused($searchFocused)
        .accessibilityIdentifier("bailey.settings.shortcuts.search")
    }

    private var keySearchButton: some View {
        Button {
            guard activate() else { return }
            if search.keyQuery != nil { search.keyQuery = nil }
            else { preview = [] }
        } label: {
            if !isCompact, let keyText {
                Text(verbatim: keyText)
                    .font(.system(size: 11 * metrics.scale))
                    .lineLimit(1)
                    .frame(maxWidth: 106 * metrics.scale)
            } else {
                Image(systemName: keyText == nil ? "keyboard" : "keyboard.fill")
                    .frame(width: isCompact ? 12 * metrics.scale : nil)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(search.keyQuery == nil ? Text("Search by Shortcut", tableName: "Settings")
                                                   : Text("Clear Shortcut Search", tableName: "Settings"))
        .accessibilityValue(keyText ?? "")
        .accessibilityIdentifier("bailey.settings.shortcuts.keySearch")
    }

    private func receive(_ input: ShortcutCaptureInput) -> Bool {
        switch input {
        case .preview(let keys):
            preview = keys
            return false
        case .unsupported:
            return false
        case .binding(let binding):
            search.keyQuery = binding
        case .cancel, .captureUnavailable:
            break
        }
        preview = nil
        return true
    }
}

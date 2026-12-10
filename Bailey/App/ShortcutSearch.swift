import SwiftUI

struct ShortcutSettingsSearch {
    var query = ""
    var keyQuery: ShortcutBinding?

    func includes(_ entry: ShortcutSettingsEntry) -> Bool {
        (keyQuery.map { entry.binding?.matches($0) == true } ?? true) && (query.isEmpty || entry.matches(query))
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

enum ShortcutKeySearchCapture: Equatable {
    case idle, requestingFocus, recording([String])

    var previewText: String? {
        guard case .recording(let keys) = self else { return nil }
        return keys.isEmpty ? String(localized: "Press Shortcut", table: "Settings") : keys.joined()
    }
}

struct ShortcutKeySearchButton: View {
    @Binding var query: ShortcutBinding?
    @Binding var capture: ShortcutKeySearchCapture

    var body: some View {
        Button {
            if query != nil { query = nil }
            else { capture = .requestingFocus }
        } label: {
            if let query {
                Text(verbatim: query.displayText)
            } else if let preview = capture.previewText {
                Text(verbatim: preview)
            } else {
                Image(systemName: "keyboard")
            }
        }
        .accessibilityLabel(query == nil ? Text("Search by Shortcut", tableName: "Settings")
                                         : Text("Clear Shortcut Search", tableName: "Settings"))
        .accessibilityValue(capture.previewText ?? query?.displayText ?? "")
        .accessibilityIdentifier("bailey.settings.shortcuts.keySearch")
    }
}

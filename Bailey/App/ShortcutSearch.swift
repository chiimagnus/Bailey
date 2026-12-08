import SwiftUI

enum ShortcutCommandSearch {
    static func matches(_ query: String, title: String, identifier: String, shortcut: String?) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return true }
        if title.localizedStandardContains(query) || identifier.localizedStandardContains(query)
            || shortcut?.localizedStandardContains(query) == true { return true }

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

struct ShortcutKeySearchButton: View {
    @Binding var query: ShortcutBinding?

    private enum Capture { case idle, requestingFocus, recording }
    @State private var capture = Capture.idle

    var body: some View {
        Button {
            if query != nil { query = nil }
            else { capture = .requestingFocus }
        } label: {
            if let query {
                Text(verbatim: query.displayText)
            } else if capture == .recording {
                Text("Press Shortcut", tableName: "Settings")
            } else {
                Image(systemName: "keyboard")
            }
        }
        .accessibilityLabel(query == nil ? Text("Search by Shortcut", tableName: "Settings")
                                         : Text("Clear Shortcut Search", tableName: "Settings"))
        .accessibilityValue(capture == .recording ? String(localized: "Press Shortcut", table: "Settings")
                                                 : query?.displayText ?? "")
        .accessibilityIdentifier("bailey.settings.shortcuts.keySearch")
        .background {
            if capture != .idle {
                ShortcutKeyboardCapture(onInput: receive)
            }
        }
    }

    private func receive(_ input: ShortcutCaptureInput) -> Bool {
        switch input {
        case .focusAcquired:
            capture = .recording
            return false
        case .unsupported:
            return false
        case .binding(let binding):
            query = binding
        case .cancel, .focusUnavailable:
            break
        }
        capture = .idle
        return true
    }
}

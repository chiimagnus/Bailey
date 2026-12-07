import Foundation

/// Unicode's keyboard entries, in upstream order. Search is local and never limits what can be stored.
nonisolated enum SpaceEmojiCatalog {
    struct Entry: Identifiable {
        let glyph: String
        let name: String
        let searchable: String
        let group: String

        var id: String { glyph }
    }

    static let entries: [Entry] = {
        guard let url = Bundle.main.url(forResource: "SpaceEmojiCatalog", withExtension: "tsv"),
              let data = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return data.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("#") else { return nil }
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 5 else { return nil }
            let name = Locale.current.language.languageCode?.identifier == "zh" && !fields[2].isEmpty
                ? String(fields[2]) : String(fields[1])
            return Entry(glyph: String(fields[0]), name: name, searchable: fields.prefix(4).joined(separator: " ").lowercased(),
                         group: String(fields[4]))
        }
    }()

    static let glyphs = Set(entries.map(\.glyph))

    static func matching(_ query: String) -> [Entry] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !terms.isEmpty else { return entries }
        return entries.filter { entry in terms.allSatisfy { entry.searchable.contains($0) } }
    }
}

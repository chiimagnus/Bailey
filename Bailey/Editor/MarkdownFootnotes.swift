import Foundation
import Markdown

/// cmark folds case without merging canonically equivalent UTF-8 labels.
nonisolated struct MarkdownFootnoteName: Hashable, Sendable {
    private let bytes: Data

    init(_ raw: String) {
        bytes = Data(raw.folding(options: .caseInsensitive,
                                 locale: Locale(identifier: "en_US_POSIX")).utf8)
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }
}

nonisolated enum MarkdownFootnoteAnchor: Hashable, Sendable {
    case definition(MarkdownFootnoteName)
    case reference(MarkdownFootnoteName, Int)

    var fragmentBase: String {
        switch self {
        case .definition(let name): "fn-\(name.text)"
        case .reference(let name, let occurrence):
            occurrence == 1 ? "fnref-\(name.text)" : "fnref-\(name.text)-\(occurrence)"
        }
    }
}

nonisolated enum MarkdownFootnoteLink: Sendable, Equatable {
    case citation(name: MarkdownFootnoteName, number: Int, occurrence: Int)
    case backlink(name: MarkdownFootnoteName, occurrence: Int)

    var target: MarkdownFootnoteAnchor {
        switch self {
        case .citation(let name, _, _): .definition(name)
        case .backlink(let name, let occurrence): .reference(name, occurrence)
        }
    }

    var referenceAnchor: MarkdownFootnoteAnchor? {
        if case .citation(let name, _, let occurrence) = self {
            return .reference(name, occurrence)
        }
        return nil
    }

    var label: String {
        switch self {
        case .citation(_, let number, _): String(number)
        case .backlink(_, let occurrence): occurrence == 1 ? "↩" : "↩\(occurrence)"
        }
    }

    func labelNodes(source: NSRange?) -> [MarkdownInline] {
        switch self {
        case .citation:
            return [.format(.superscript, [.text(label, source: source)])]
        case .backlink(_, let occurrence):
            return occurrence == 1 ? [.text("↩")] :
                [.text("↩"), .format(.superscript, [.text(String(occurrence))])]
        }
    }

    func inlines(source: NSRange?, fragments: [MarkdownFootnoteAnchor: String]) -> [MarkdownInline] {
        let nodes = labelNodes(source: source)
        guard let fragment = fragments[target] else { return nodes }
        var components = URLComponents()
        components.fragment = fragment
        guard let destination = components.string else { return nodes }
        return [.link(destination, nodes, source: source)]
    }
}

/// The Swift Markdown converter does not expose cmark-gfm's footnote nodes.
nonisolated struct MarkdownFootnotes {
    struct Note {
        let name: MarkdownFootnoteName
        var rewrite: MarkdownSourceRewrite
        let bytes: Range<Int>
        let line: Int
        let endLine: Int

        func originalBytes(for range: Range<Int>) -> Range<Int>? {
            rewrite.originalBytes(for: range).map {
                (bytes.lowerBound + $0.lowerBound)..<(bytes.lowerBound + $0.upperBound)
            }
        }
    }

    private struct Reference {
        let name: MarkdownFootnoteName
        let bytes: Range<Int>
        let owner: MarkdownFootnoteName?
    }

    private let notes: [MarkdownFootnoteName: Note]
    private(set) var referenced: [MarkdownFootnoteName] = []
    private(set) var referenceLinks: [Range<Int>: MarkdownFootnoteLink] = [:]
    private(set) var referenceCounts: [MarkdownFootnoteName: Int] = [:]
    let rewrite: MarkdownSourceRewrite
    var source: String { rewrite.source }

    init(source original: String, document: Markdown.Document,
         coordinates: MarkdownOriginalCoordinates) {
        guard original.contains("[^") else {
            notes = [:]
            rewrite = MarkdownSourceRewrite(original)
            return
        }

        var ignoredLines = Set<Int>()
        func excludeCode(_ node: any Markdown.Markup) {
            if node is Markdown.CodeBlock || node is Markdown.HTMLBlock,
               let range = node.range {
                ignoredLines.formUnion(range.lowerBound.line...range.upperBound.line)
                return
            }
            for child in node.children { excludeCode(child) }
        }
        excludeCode(document)

        let rawLines = original.split(omittingEmptySubsequences: false, whereSeparator: \.isMarkdownLineEnding)
        let originalBytes = original.utf8
        let starts = rawLines.map {
            originalBytes.distance(from: originalBytes.startIndex, to: $0.startIndex)
        }
        let definitionPattern = /^ {0,3}\[\^([^\] \t\r\n\u{0}]+)\]:[ \t]*(.*)$/
        var definitions: [MarkdownFootnoteName: Note] = [:]
        var prefixEdits: [MarkdownFootnoteName: [MarkdownSourceRewrite.Replacement]] = [:]
        var removed: [Range<Int>] = []
        var bodyEdits: [MarkdownSourceRewrite.Replacement] = []

        // The remaining indentation after four columns belongs to Markdown.
        func continuationPrefix(_ line: Substring) -> Int? {
            var columns = 0
            var bytes = 0
            for byte in line.utf8 {
                if byte == 32 { columns += 1 }
                else if byte == 9 { columns += 4 - columns % 4 }
                else { break }
                bytes += 1
                if columns >= 4 { return bytes }
            }
            return nil
        }
        var index = 0
        while index < rawLines.count {
            defer { index += 1 }
            guard !ignoredLines.contains(index + 1),
                  let match = rawLines[index].firstMatch(of: definitionPattern)
            else { continue }
            let name = MarkdownFootnoteName(String(match.1))
            let first = index
            let start = starts[first]
            let prefix = rawLines[first].utf8.distance(
                from: rawLines[first].startIndex, to: match.2.startIndex
            )
            var edits: [MarkdownSourceRewrite.Replacement] = [
                .init(bytes: 0..<prefix, text: "")
            ]
            var next = first + 1
            while next < rawLines.count {
                let candidate = rawLines[next]
                if candidate.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    next += 1
                    continue
                }
                guard let indentation = continuationPrefix(candidate) else { break }
                let offset = starts[next] - start
                edits.append(.init(bytes: offset..<(offset + indentation), text: ""))
                index = next
                next += 1
            }
            let end = starts[index] + rawLines[index].utf8.count
            let lower = originalBytes.index(originalBytes.startIndex, offsetBy: start)
            let upper = originalBytes.index(lower, offsetBy: end - start)
            // First definition wins; every duplicate body still disappears from the reader.
            if definitions[name] == nil {
                let raw = String(decoding: originalBytes[lower..<upper], as: UTF8.self)
                definitions[name] = Note(name: name, rewrite: .init(raw, replacing: edits),
                                         bytes: start..<end, line: first + 1, endLine: index + 1)
                prefixEdits[name] = edits
            }
            removed.append(start..<end)
            for row in first...index where !rawLines[row].isEmpty {
                bodyEdits.append(.init(bytes: starts[row]..<(starts[row] + rawLines[row].utf8.count), text: ""))
            }
        }
        guard !definitions.isEmpty else {
            notes = [:]
            rewrite = MarkdownSourceRewrite(original)
            return
        }

        let names = Set(definitions.keys)
        var removedIndex = 0
        var found = Self.references(in: original, ast: document, coordinates: coordinates,
                                    names: names, owner: nil, remap: { $0 }).filter { reference in
            while removedIndex < removed.count,
                  removed[removedIndex].upperBound <= reference.bytes.lowerBound {
                removedIndex += 1
            }
            return removedIndex == removed.count || !removed[removedIndex].overlaps(reference.bytes)
        }

        // Only reachable notes can supply visible citations. Walk each definition
        // once, including cycles, then number all citations in original source order.
        var visited = Set<MarkdownFootnoteName>()
        var cursor = 0
        while cursor < found.count, !Task.isCancelled {
            let name = found[cursor].name
            cursor += 1
            guard visited.insert(name).inserted, let note = definitions[name] else { continue }
            let input = note.rewrite.source
            let ast = Markdown.Document(parsing: input, options: [.disableSmartOpts])
            let local = MarkdownOriginalCoordinates(body: input, headerUTF16: 0)
            found += Self.references(in: input, ast: ast, coordinates: local,
                                     names: names, owner: name, remap: note.originalBytes(for:))
        }
        found.sort { $0.bytes.lowerBound < $1.bytes.lowerBound }

        var numbers: [MarkdownFootnoteName: Int] = [:]
        var noteEdits: [MarkdownFootnoteName: [MarkdownSourceRewrite.Replacement]] = [:]
        for item in found {
            let number: Int
            if let existing = numbers[item.name] {
                number = existing
            } else {
                referenced.append(item.name)
                number = referenced.count
                numbers[item.name] = number
            }
            let occurrence = referenceCounts[item.name, default: 0] + 1
            referenceCounts[item.name] = occurrence
            referenceLinks[item.bytes] = .citation(name: item.name, number: number, occurrence: occurrence)
            // Only its exact original range identifies the semantic citation.
            let token = "[\(number)]()"
            if let owner = item.owner, let note = definitions[owner] {
                let start = note.bytes.lowerBound
                noteEdits[owner, default: []].append(.init(
                    bytes: (item.bytes.lowerBound - start)..<(item.bytes.upperBound - start), text: token
                ))
            } else {
                bodyEdits.append(.init(bytes: item.bytes, text: token))
            }
        }
        for (name, references) in noteEdits {
            guard var note = definitions[name] else { continue }
            let lower = originalBytes.index(originalBytes.startIndex, offsetBy: note.bytes.lowerBound)
            let upper = originalBytes.index(lower, offsetBy: note.bytes.count)
            let raw = String(decoding: originalBytes[lower..<upper], as: UTF8.self)
            let extraction = prefixEdits[name, default: []]
            note.rewrite = MarkdownSourceRewrite(raw, replacing: (extraction + references).sorted {
                $0.bytes.lowerBound < $1.bytes.lowerBound
            })
            definitions[name] = note
        }
        notes = definitions
        rewrite = MarkdownSourceRewrite(original, replacing: bodyEdits.sorted {
            $0.bytes.lowerBound < $1.bytes.lowerBound
        })
    }

    /// Inspect complete prose ranges so punctuation inside labels cannot split
    /// a citation across several inline AST nodes. Explicit links, code and HTML
    /// still own their literal source; only exact citation syntax is substituted.
    private static func references(
        in source: String, ast: Markdown.Document, coordinates: MarkdownOriginalCoordinates,
        names: Set<MarkdownFootnoteName>, owner: MarkdownFootnoteName?,
        remap: (Range<Int>) -> Range<Int>?
    ) -> [Reference] {
        let referencePattern = /\[\^([^\[\] \t\r\n\u{0}]+)\]/
        let bytes = Array(source.utf8)
        var found: [Reference] = []
        func span(_ node: any Markdown.Markup) -> Range<Int>? {
            node.range.flatMap(coordinates.bytes)
        }
        func escaped(at index: Int) -> Bool {
            var cursor = index
            while cursor > 0, bytes[cursor - 1] == 92 { cursor -= 1 }
            return !(index - cursor).isMultiple(of: 2)
        }
        struct Exclusion {
            let bytes: Range<Int>
            let canBeInLabel: Bool
        }
        func scan(_ node: any Markdown.Markup, region: Range<Int>) {
            let raw = String(decoding: bytes[region], as: UTF8.self)
            guard raw.contains("[^") else { return }
            var excluded: [Exclusion] = []
            func collect(_ child: any Markdown.Markup) {
                if child is Markdown.Link || child is Markdown.Image
                    || child is Markdown.InlineCode || child is Markdown.InlineHTML {
                    guard let range = span(child) else { return }
                    if child is Markdown.Link,
                       String(decoding: bytes[range], as: UTF8.self).wholeMatch(of: referencePattern) != nil {
                        return
                    }
                    excluded.append(.init(bytes: range,
                                          canBeInLabel: child is Markdown.InlineCode || child is Markdown.InlineHTML))
                    return
                }
                for item in child.children { collect(item) }
            }
            for child in node.children { collect(child) }
            excluded.sort { $0.bytes.lowerBound < $1.bytes.lowerBound }
            var exclusionIndex = 0
            for match in raw.matches(of: referencePattern) {
                let name = MarkdownFootnoteName(String(match.1))
                guard names.contains(name) else { continue }
                let start = region.lowerBound + raw.utf8.distance(from: raw.startIndex, to: match.range.lowerBound)
                let end = region.lowerBound + raw.utf8.distance(from: raw.startIndex, to: match.range.upperBound)
                let range = start..<end
                guard !escaped(at: start), !escaped(at: end - 1) else { continue }
                while exclusionIndex < excluded.count, excluded[exclusionIndex].bytes.upperBound <= start {
                    exclusionIndex += 1
                }
                var allowed = true
                var index = exclusionIndex
                while index < excluded.count, excluded[index].bytes.lowerBound < end {
                    let exclusion = excluded[index]
                    if !exclusion.canBeInLabel || exclusion.bytes.lowerBound <= start
                        || exclusion.bytes.upperBound >= end {
                        allowed = false
                        break
                    }
                    index += 1
                }
                guard allowed, let original = remap(range) else { continue }
                found.append(.init(name: name, bytes: original, owner: owner))
            }
        }
        func visit(_ node: any Markdown.Markup) {
            if Task.isCancelled || node is Markdown.CodeBlock || node is Markdown.HTMLBlock { return }
            if node is Markdown.Paragraph || node is Markdown.Heading || node is Markdown.Table.Cell {
                if let region = span(node) { scan(node, region: region) }
                return
            }
            for child in node.children { visit(child) }
        }
        visit(ast)
        return found.sorted { $0.bytes.lowerBound < $1.bytes.lowerBound }
    }

    var definitions: [(number: Int, note: Note)] {
        referenced.enumerated().compactMap { index, name in
            guard let note = notes[name] else { return nil }
            return (index + 1, note)
        }
    }
}

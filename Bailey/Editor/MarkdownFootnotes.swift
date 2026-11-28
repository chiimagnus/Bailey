import Foundation
import Markdown

nonisolated enum MarkdownFootnoteAnchor: Hashable, Sendable {
    case definition(String)
    case reference(String, Int)

    var fragmentBase: String {
        switch self {
        case .definition(let name): "fn-\(name)"
        case .reference(let name, let occurrence):
            occurrence == 1 ? "fnref-\(name)" : "fnref-\(name)-\(occurrence)"
        }
    }
}

nonisolated enum MarkdownFootnoteLink: Sendable, Equatable {
    case citation(name: String, number: Int, occurrence: Int)
    case backlink(name: String, occurrence: Int)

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
        let name: String
        let rewrite: MarkdownSourceRewrite
        let startByte: Int
        let line: Int
        let endLine: Int

        func originalBytes(for range: Range<Int>) -> Range<Int>? {
            rewrite.originalBytes(for: range).map {
                (startByte + $0.lowerBound)..<(startByte + $0.upperBound)
            }
        }
    }

    private struct Reference {
        let name: String
        let line: Int
        let start: Int
        let end: Int
    }

    private let notes: [String: Note]
    private(set) var referenced: [String] = []
    private(set) var referenceLinks: [Range<Int>: MarkdownFootnoteLink] = [:]
    private(set) var referenceCounts: [String: Int] = [:]
    let rewrite: MarkdownSourceRewrite
    var source: String { rewrite.source }

    init(source original: String, document: Markdown.Document) {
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
            }
            for child in node.children { excludeCode(child) }
        }
        excludeCode(document)

        let rawLines = original.split(omittingEmptySubsequences: false, whereSeparator: \.isMarkdownLineEnding)
        let originalBytes = original.utf8
        let starts = rawLines.map {
            originalBytes.distance(from: originalBytes.startIndex, to: $0.startIndex)
        }
        var lines = rawLines
        var definitions: [String: Note] = [:]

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
        while index < lines.count {
            defer { index += 1 }
            guard !ignoredLines.contains(index + 1),
                  let match = lines[index].firstMatch(of: /^ {0,3}\[\^([A-Za-z0-9_-]+)\]:[ \t]*(.*)$/)
            else { continue }
            let name = String(match.1).lowercased()
            guard definitions[name] == nil else { continue }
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
            let raw = String(decoding: originalBytes[lower..<upper], as: UTF8.self)
            for row in first...index { lines[row] = "" }
            definitions[name] = Note(name: name, rewrite: .init(raw, replacing: edits),
                                     startByte: start, line: first + 1, endLine: index + 1)
        }
        notes = definitions
        guard !definitions.isEmpty else {
            rewrite = MarkdownSourceRewrite(original)
            return
        }

        func rawText(_ range: Markdown.SourceRange) -> String? {
            guard range.lowerBound.line == range.upperBound.line,
                  lines.indices.contains(range.lowerBound.line - 1),
                  !lines[range.lowerBound.line - 1].isEmpty else { return nil }
            let bytes = Array(rawLines[range.lowerBound.line - 1].utf8)
            let start = range.lowerBound.column - 1
            let end = range.upperBound.column - 1
            guard start >= 0, end >= start, end <= bytes.count else { return nil }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }

        var found: [Reference] = []
        func record(_ raw: String, at range: Markdown.SourceRange) {
            guard range.lowerBound.line == range.upperBound.line else { return }
            let bytes = Array(raw.utf8)
            for match in raw.matches(of: /\[\^([A-Za-z0-9_-]+)\]/) {
                let name = String(match.1).lowercased()
                guard definitions[name] != nil else { continue }
                let start = raw.utf8.distance(from: raw.startIndex, to: match.range.lowerBound)
                let end = raw.utf8.distance(from: raw.startIndex, to: match.range.upperBound)
                var escapes = 0
                while start > escapes, bytes[start - escapes - 1] == 92 { escapes += 1 }
                guard escapes.isMultiple(of: 2) else { continue }
                found.append(Reference(name: name, line: range.lowerBound.line - 1,
                                       start: range.lowerBound.column - 1 + start,
                                       end: range.lowerBound.column - 1 + end))
            }
        }

        func visit(_ node: any Markdown.Markup) {
            if node is Markdown.CodeBlock || node is Markdown.HTMLBlock
                || node is Markdown.InlineCode || node is Markdown.Image { return }
            if let link = node as? Markdown.Link {
                // Reference-like links created by cmark from [^name]: definitions.
                if let range = link.range, let raw = rawText(range),
                   raw.wholeMatch(of: /\[\^([A-Za-z0-9_-]+)\]/) != nil {
                    record(raw, at: range)
                }
                return
            }
            if let text = node as? Markdown.Text {
                if text.string.contains("[^"), let range = node.range,
                   let raw = rawText(range) {
                    record(raw, at: range)
                }
                return
            }
            for child in node.children { visit(child) }
        }
        visit(document)

        found.sort { $0.line == $1.line ? $0.start < $1.start : $0.line < $1.line }
        var numbers: [String: Int] = [:]
        var edits = rawLines.indices.compactMap { index -> MarkdownSourceRewrite.Replacement? in
            guard lines[index].isEmpty, !rawLines[index].isEmpty else { return nil }
            let start = originalBytes.distance(from: originalBytes.startIndex, to: rawLines[index].startIndex)
            return .init(bytes: start..<(start + rawLines[index].utf8.count), text: "")
        }
        for item in found {
            guard item.start >= 0, item.end <= lines[item.line].utf8.count,
                  item.start < item.end else { continue }
            if numbers[item.name] == nil {
                referenced.append(item.name)
                numbers[item.name] = referenced.count
            }
            let number = numbers[item.name]!
            referenceCounts[item.name, default: 0] += 1
            let range = (starts[item.line] + item.start)..<(starts[item.line] + item.end)
            referenceLinks[range] = .citation(name: item.name, number: number,
                                             occurrence: referenceCounts[item.name]!)
            // An empty-destination link preserves the AST's inline boundaries.
            // Only its exact original range identifies the semantic citation.
            edits.append(.init(bytes: range, text: "[\(number)]()"))
        }
        edits.sort { $0.bytes.lowerBound < $1.bytes.lowerBound }
        rewrite = MarkdownSourceRewrite(original, replacing: edits)
    }

    var definitions: [(number: Int, note: Note)] {
        referenced.enumerated().compactMap { index, name in
            guard let note = notes[name] else { return nil }
            return (index + 1, note)
        }
    }
}

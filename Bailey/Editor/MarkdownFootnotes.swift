import Foundation
import Markdown
import cmark_gfm
import cmark_gfm_extensions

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

/// A candidate in the definition-stripped input, before prose protection.
nonisolated struct MarkdownFootnoteReference {
    let name: MarkdownFootnoteName
    let bytes: Range<Int>
    let literal: String
}

/// The Swift Markdown converter does not expose cmark-gfm's footnote nodes.
nonisolated struct MarkdownFootnotes {
    struct Note {
        let name: MarkdownFootnoteName
        let rewrite: MarkdownSourceRewrite
        let bytes: Range<Int>
        let line: Int
        let excluded: [Range<Int>]
    }

    struct Parsed {
        let document: Markdown.Document
        let inlineSourceLines: [cmark_inline_source_line]

        init(_ text: String, referencesFrom referenceParser: UnsafeMutablePointer<cmark_parser>? = nil) {
            var lines: [cmark_inline_source_line] = []
            // Only a literal SVG island requires the raw inline source map.
            let capture: (([cmark_inline_source_line]) -> Void)? =
                text.localizedCaseInsensitiveContains("<svg") ? { lines = $0 } : nil
            if let referenceParser {
                document = Markdown.Document(parsing: text, referencesFrom: referenceParser,
                                             options: [.disableSmartOpts], onInlineSourceLines: capture)
            } else {
                document = Markdown.Document(parsing: text, options: [.disableSmartOpts],
                                             onInlineSourceLines: capture)
            }
            inlineSourceLines = lines
        }
    }

    struct Projection {
        let rewrite: MarkdownSourceRewrite
        let startByte: Int
        let excluded: [Range<Int>]
        let protected: MarkdownProse.Protected
        let parsed: Parsed
        var document: Markdown.Document { parsed.document }

        func originalBytes(for range: Range<Int>) -> Range<Int>? {
            rewrite.originalBytes(for: range).map {
                (startByte + $0.lowerBound)..<(startByte + $0.upperBound)
            }
        }

        init(rewrite: MarkdownSourceRewrite, startByte: Int, ast: Parsed? = nil,
             names: Set<MarkdownFootnoteName>, excluded: [Range<Int>] = [],
             referencesFrom referenceParser: UnsafeMutablePointer<cmark_parser>? = nil) {
            self.rewrite = rewrite
            self.startByte = startByte
            self.excluded = excluded
            let input = rewrite.source
            let referenceMap = referenceParser?.pointee.refmap
            let initialExpansion = referenceMap?.pointee.ref_size
            let ast = ast ?? Parsed(input, referencesFrom: referenceParser)
            let references = names.isEmpty ? [] : MarkdownFootnotes.references(
                in: input, ast: ast.document, coordinates: MarkdownOriginalCoordinates(body: input, headerUTF16: 0),
                names: names
            )
            protected = MarkdownProse.protect(input, ast: ast.document, footnotes: references)
            if protected.tokens.isEmpty {
                parsed = ast
            } else {
                // Only the final projection spends the document-wide native
                // expansion budget; a semantic protection pass is not new text.
                if let initialExpansion { referenceMap?.pointee.ref_size = initialExpansion }
                parsed = Parsed(protected.source, referencesFrom: referenceParser)
            }
        }
    }

    /// Actual reader content and the source identities of its protected
    /// citation candidates. Candidates remain literal until they survive
    /// native HTML/Markdown projection; discarded or link-owned text cannot
    /// make a definition reachable or consume the shared reference budget.
    struct Projected {
        let blocks: [MarkdownDocument.Block]
        let candidates: [NSRange: MarkdownFootnoteName]

        func citations() -> [(name: MarkdownFootnoteName, source: NSRange)] {
            guard !candidates.isEmpty else { return [] }
            var found: [NSRange: MarkdownFootnoteName] = [:]
            for block in blocks {
                _ = block.content.resolvingCitations { source in
                    if let name = candidates[source] { found[source] = name }
                    return nil
                }
            }
            return found.map { ($0.value, $0.key) }.sorted { $0.source.location < $1.source.location }
        }

        func resolved(using links: [NSRange: MarkdownFootnoteLink]) -> [MarkdownDocument.Block] {
            guard !candidates.isEmpty else { return blocks }
            return blocks.map { block in
                .init(anchor: block.anchor, line: block.line,
                      content: block.content.resolvingCitations { source in
                          candidates[source] == nil ? nil : links[source]
                      }, sourceRanges: block.sourceRanges)
            }
        }
    }

    struct Resolved {
        let body: [MarkdownDocument.Block]
        let notes: [(number: Int, note: Note, blocks: [MarkdownDocument.Block])]
        let referenceCounts: [MarkdownFootnoteName: Int]
    }

    static func resolve(source original: String, document: Parsed,
                        project: (Projection) throws -> Projected) throws -> Resolved {
        guard original.contains("[^"), original.contains("]:"),
              let parser = cmark_parser_new(CMARK_OPT_FOOTNOTES | CMARK_OPT_TABLE_SPANS) else {
            let body = Projection(rewrite: MarkdownSourceRewrite(original), startByte: 0,
                                  ast: document, names: [])
            return .init(body: try project(body).blocks, notes: [], referenceCounts: [:])
        }

        defer { cmark_parser_free(parser) }
        cmark_gfm_core_extensions_ensure_registered()
        for name in ["table", "strikethrough", "tasklist"] {
            cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension(name))
        }
        cmark_parser_feed(parser, original, original.utf8.count)
        cmark_parser_finish_blocks(parser)
        let structure = Self.definitionStructure(in: original, parser: parser)
        let definitions = structure.notes
        let names = Set(definitions.keys)
        let rewrite = MarkdownSourceRewrite(original, replacing: structure.removals)
        let body = try project(Projection(rewrite: rewrite, startByte: 0,
                                          ast: definitions.isEmpty ? document : nil,
                                          names: names, excluded: structure.excluded,
                                          referencesFrom: definitions.isEmpty ? nil : parser))
        var found = body.citations()
        var projected: [MarkdownFootnoteName: Projected] = [:]
        var cursor = 0
        while cursor < found.count {
            try Task.checkCancellation()
            let name = found[cursor].name
            cursor += 1
            guard projected[name] == nil, let note = definitions[name] else { continue }
            let content = try project(Projection(rewrite: note.rewrite, startByte: note.bytes.lowerBound,
                                                 names: names, excluded: note.excluded, referencesFrom: parser))
            projected[name] = content
            found += content.citations()
        }
        found.sort { $0.source.location < $1.source.location }

        var referenced: [MarkdownFootnoteName] = []
        var numbers: [MarkdownFootnoteName: Int] = [:]
        var referenceLinks: [NSRange: MarkdownFootnoteLink] = [:]
        var referenceCounts: [MarkdownFootnoteName: Int] = [:]
        for item in found where referenceLinks[item.source] == nil {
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
            referenceLinks[item.source] = .citation(name: item.name, number: number, occurrence: occurrence)
        }
        let resolvedNotes = referenced.enumerated().compactMap { index, name -> (Int, Note, [MarkdownDocument.Block])? in
            guard let note = definitions[name], let content = projected[name] else { return nil }
            return (index + 1, note, content.resolved(using: referenceLinks))
        }
        return .init(body: body.resolved(using: referenceLinks), notes: resolvedNotes,
                     referenceCounts: referenceCounts)
    }

    // The installed cmark parser already knows which definitions are real,
    // their container ancestry and lazy continuation boundaries. Read its
    // block tree before finish() discards duplicate/unreferenced definitions
    // and relocates the others. No second Markdown grammar or rendering path.
    private enum Container {
        case quote
        case indentation(Int)
    }

    private struct Definition {
        let name: MarkdownFootnoteName
        let first: Int
        let last: Int
        let marker: Int
        let content: Int
        let containers: [Container]
        let parent: Int?
    }

    /// A consumed container prefix, including any remaining columns of a tab.
    private struct LinePrefix {
        var byte = 0
        var column = 0
        var remainingTab = 0

        mutating func whitespace(_ count: Int, in line: [UInt8]) -> Bool {
            var result = self
            for _ in 0..<count {
                if result.remainingTab == 0 {
                    guard result.byte < line.count else { return false }
                    switch line[result.byte] {
                    case 32: result.remainingTab = 1
                    case 9: result.remainingTab = 4 - result.column % 4
                    default: return false
                    }
                    result.byte += 1
                }
                result.remainingTab -= 1
                result.column += 1
            }
            self = result
            return true
        }

        mutating func consume(_ container: Container, in line: [UInt8]) -> Bool {
            switch container {
            case .indentation(let columns):
                return whitespace(columns, in: line)
            case .quote:
                var result = self
                for _ in 0..<3 {
                    if !result.whitespace(1, in: line) { break }
                }
                guard result.remainingTab == 0, result.byte < line.count,
                      line[result.byte] == 62 else { return false }
                result.byte += 1
                result.column += 1
                _ = result.whitespace(1, in: line)
                self = result
                return true
            }
        }
    }

    private static func definitionStructure(in source: String, parser: UnsafeMutablePointer<cmark_parser>) -> (
        notes: [MarkdownFootnoteName: Note],
        removals: [MarkdownSourceRewrite.Replacement],
        excluded: [Range<Int>]
    ) {
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isMarkdownLineEnding)
        let bytes = source.utf8
        let starts = lines.map { bytes.distance(from: bytes.startIndex, to: $0.startIndex) }

        var definitions: [Definition] = []
        var fencedEnds: [Int: Int] = [:]
        func visit(_ first: UnsafeMutablePointer<cmark_node>?,
                   containers: [Container], parent: Int?) {
            var current = first
            while let node = current, !Task.isCancelled {
                current = cmark_node_next(node)
                let type = cmark_node_get_type(node)
                var descendants = containers
                var owner = parent
                switch type {
                case CMARK_NODE_BLOCK_QUOTE:
                    descendants.append(.quote)
                case CMARK_NODE_ITEM:
                    let list = node.pointee.as.list
                    descendants.append(.indentation(Int(list.marker_offset + list.padding)))
                case CMARK_NODE_CODE_BLOCK:
                    if let owner, node.pointee.as.code.fenced != 0 {
                        let last = Int(cmark_node_get_end_line(node)) - 1
                        fencedEnds[owner] = max(fencedEnds[owner] ?? -1, last)
                    }
                case CMARK_NODE_FOOTNOTE_DEFINITION:
                    let first = Int(cmark_node_get_start_line(node)) - 1
                    let content = Int(cmark_node_get_start_column(node)) - 1
                    let marker = content - Int(node.pointee.internal_offset)
                    let last = min(lines.count - 1, Int(cmark_node_get_end_line(node)) - 1)
                    guard lines.indices.contains(first), last >= first,
                          marker >= 0, content <= lines[first].utf8.count,
                          let literal = cmark_node_get_literal(node) else { continue }
                    let raw = Array(lines[first].utf8)
                    // cmark columns can shift when NUL becomes U+FFFD. Never
                    // remove original text unless the actual marker agrees.
                    let label = String(cString: literal)
                    let prefix = Array(("[^" + label + "]:").utf8)
                    guard marker + prefix.count <= content,
                          raw[marker..<(marker + prefix.count)].elementsEqual(prefix),
                          raw[(marker + prefix.count)..<content].allSatisfy({ $0 == 32 || $0 == 9 })
                    else { continue }
                    owner = definitions.count
                    definitions.append(.init(name: MarkdownFootnoteName(label), first: first, last: last,
                                             marker: marker, content: content, containers: containers, parent: parent))
                    descendants.append(.indentation(4))
                default: break
                }
                visit(cmark_node_first_child(node), containers: descendants, parent: owner)
            }
        }
        visit(parser.pointee.root, containers: [], parent: nil)

        // Every definition owns an actual source interval. Removing it from
        // its parent keeps only the surrounding quote/list prefix and line
        // endings. The same intervals split source lookup for moved notes.
        struct Slice {
            let bytes: Range<Int>
            let removal: [(row: Int, start: Int)]
            let extraction: [MarkdownSourceRewrite.Replacement]
        }
        var slices: [Slice] = []
        for (index, definition) in definitions.enumerated() {
            let start = starts[definition.first] + definition.marker
            var last = definition.last
            var removal = [(row: definition.first, start: definition.marker)]
            var extraction: [MarkdownSourceRewrite.Replacement] = [
                .init(bytes: 0..<(definition.content - definition.marker), text: "")
            ]
            if definition.first < last {
                var lastContent = definition.first
                for row in (definition.first + 1)...last {
                    let line = Array(lines[row].utf8)
                    var prefix = LinePrefix()
                    let matched = definition.containers.allSatisfy { prefix.consume($0, in: line) }
                    let parentEnd = prefix.byte
                    let indented = matched && prefix.whitespace(4, in: line)
                    if indented || row <= (fencedEnds[index] ?? -1)
                        || line.dropFirst(prefix.byte).contains(where: { $0 != 32 && $0 != 9 }) {
                        lastContent = row
                    }
                    removal.append((row, parentEnd))
                    let offset = starts[row] - start
                    extraction.append(.init(bytes: offset..<(offset + prefix.byte),
                                            text: String(repeating: " ", count: prefix.remainingTab)))
                }
                // Trailing separator lines are not part of the note's
                // displayed source range.
                last = lastContent
                removal.removeAll { $0.row > last }
                let end = starts[last] + lines[last].utf8.count - start
                extraction.removeAll { $0.bytes.lowerBound > end }
            }
            let end = starts[last] + lines[last].utf8.count
            slices.append(.init(bytes: start..<end, removal: removal, extraction: extraction))
        }

        var children: [Int: [Int]] = [:]
        var roots: [Int] = []
        for index in definitions.indices {
            if let parent = definitions[index].parent { children[parent, default: []].append(index) }
            else { roots.append(index) }
        }
        func removals(_ indices: [Int]) -> [MarkdownSourceRewrite.Replacement] {
            // A nested definition can begin on the same line as its parent.
            // Multiple removals of a row therefore reduce to one suffix.
            var cutoffs: [Int: Int] = [:]
            for index in indices {
                for (row, start) in slices[index].removal {
                    cutoffs[row] = min(cutoffs[row] ?? start, start)
                }
            }
            return cutoffs.sorted { $0.key < $1.key }.compactMap { row, column in
                let end = starts[row] + lines[row].utf8.count
                let start = starts[row] + column
                return start < end ? .init(bytes: start..<end, text: "") : nil
            }
        }
        var notes: [MarkdownFootnoteName: Note] = [:]
        for index in definitions.indices where !Task.isCancelled {
            let definition = definitions[index]
            guard notes[definition.name] == nil else { continue }
            let slice = slices[index]
            let nested = children[index, default: []]
            let start = slice.bytes.lowerBound
            let rawStart = bytes.index(bytes.startIndex, offsetBy: start)
            // Preserve the final physical line ending, including an empty
            // last line inside an unclosed fenced code block.
            let rawEnd = bytes.index(bytes.startIndex, offsetBy: slice.bytes.upperBound)
            var afterEnding = rawEnd
            if afterEnding < bytes.endIndex, bytes[afterEnding] == 13 {
                afterEnding = bytes.index(after: afterEnding)
            }
            if afterEnding < bytes.endIndex, bytes[afterEnding] == 10 {
                afterEnding = bytes.index(after: afterEnding)
            }
            let raw = String(decoding: bytes[rawStart..<afterEnding], as: UTF8.self)
            // Clip prefix extraction to the retained source of each line,
            // rather than letting overlapping deletions discard a child note.
            let holes = removals(nested).map {
                MarkdownSourceRewrite.Replacement(bytes: ($0.bytes.lowerBound - start)..<($0.bytes.upperBound - start),
                                                  text: "")
            }
            var edits: [MarkdownSourceRewrite.Replacement] = []
            var holeIndex = 0
            for prefix in slice.extraction {
                while holeIndex < holes.count, holes[holeIndex].bytes.upperBound <= prefix.bytes.lowerBound {
                    edits.append(holes[holeIndex])
                    holeIndex += 1
                }
                if holeIndex < holes.count,
                   holes[holeIndex].bytes.lowerBound < prefix.bytes.upperBound {
                    let hole = holes[holeIndex]
                    let begin = min(prefix.bytes.lowerBound, hole.bytes.lowerBound)
                    edits.append(.init(bytes: begin..<max(prefix.bytes.upperBound, hole.bytes.upperBound), text: ""))
                    holeIndex += 1
                } else {
                    edits.append(prefix)
                }
            }
            edits.append(contentsOf: holes[holeIndex...])
            edits.sort { $0.bytes.lowerBound < $1.bytes.lowerBound }
            notes[definition.name] = Note(name: definition.name, rewrite: .init(raw, replacing: edits),
                                          bytes: slice.bytes, line: definition.first + 1,
                                          excluded: nested.map { slices[$0].bytes })
        }
        return (notes, removals(roots), roots.map { slices[$0].bytes })
    }

    /// Inspect complete prose ranges so punctuation inside labels cannot split
    /// a citation across several inline AST nodes. Explicit links, code and HTML
    /// still own their literal source; only exact citation syntax is substituted.
    private static func references(
        in source: String, ast: Markdown.Document, coordinates: MarkdownOriginalCoordinates,
        names: Set<MarkdownFootnoteName>
    ) -> [MarkdownFootnoteReference] {
        let referencePattern = /\[\^([^\[\] \t\r\n\u{0}]+)\]/
        let bytes = Array(source.utf8)
        var found: [MarkdownFootnoteReference] = []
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
                guard allowed else { continue }
                found.append(.init(name: name, bytes: range, literal: String(match.0)))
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

}

// Resolve only actual projected prose, never text used for a media label,
// literal island, code, or a second action inside an authored link.
private nonisolated extension MarkdownInline {
    func resolvingCitations(_ resolve: (NSRange) -> MarkdownFootnoteLink?) -> Self {
        switch self {
        case .text(_, let source?):
            return resolve(source).map { .footnote($0, source: source) } ?? self
        case .emphasis(let children): return .emphasis(children.map { $0.resolvingCitations(resolve) })
        case .strong(let children): return .strong(children.map { $0.resolvingCitations(resolve) })
        case .strike(let children): return .strike(children.map { $0.resolvingCitations(resolve) })
        case .format(let format, let children): return .format(format, children.map { $0.resolvingCitations(resolve) })
        case .html(let children): return .html(children.map { $0.resolvingCitations(resolve) })
        default: return self
        }
    }
}

private nonisolated extension MarkdownNativeBlock {
    func resolvingCitations(_ resolve: (NSRange) -> MarkdownFootnoteLink?) -> Self {
        func inline(_ nodes: [MarkdownInline]) -> [MarkdownInline] {
            nodes.map { $0.resolvingCitations(resolve) }
        }
        func blocks(_ nodes: [Self]) -> [Self] { nodes.map { $0.resolvingCitations(resolve) } }
        switch self {
        case .heading(let level, let children, let source): return .heading(level, inline(children), source: source)
        case .paragraph(let children): return .paragraph(inline(children))
        case .quote(let children): return .quote(blocks(children))
        case .alert(let alert, let children): return .alert(alert, blocks(children))
        case .list(let ordered, let start, let items):
            return .list(ordered: ordered, start: start, items: items.map {
                .init(checked: $0.checked, blocks: blocks($0.blocks))
            })
        case .table(let head, let rows, let alignments):
            return .table(head: head.map(inline), rows: rows.map { $0.map(inline) }, alignments: alignments)
        case .html(let children): return .html(children.map { $0.resolvingCitations(resolve) })
        default: return self
        }
    }
}

private nonisolated extension MarkdownHTML {
    func resolvingCitations(_ resolve: (NSRange) -> MarkdownFootnoteLink?) -> Self {
        func nodes(_ children: [Self]) -> [Self] { children.map { $0.resolvingCitations(resolve) } }
        switch self {
        case .inline(let children): return .inline(children.map { $0.resolvingCitations(resolve) })
        case .markdown(let block, let source): return .markdown(block.resolvingCitations(resolve), source: source)
        case .paragraph(let children): return .paragraph(nodes(children))
        case .quote(let children): return .quote(nodes(children))
        case .definition(let children, let term): return .definition(nodes(children), term: term)
        case .format(let children, let style): return .format(nodes(children), style)
        case .heading(let level, let children, let source): return .heading(level, nodes(children), source: source)
        case .details(let label, let children, let open, let identity):
            return .details(nodes(label), nodes(children), open: open, identity: identity)
        case .list(let ordered, let start, let items):
            return .list(ordered: ordered, start: start, items: items.map(nodes))
        case .table(let caption, let rows):
            return .table(caption: nodes(caption), rows: rows.map { row in
                .init(cells: row.cells.map { cell in
                    var cell = cell
                    cell.nodes = nodes(cell.nodes)
                    return cell
                }, shaded: row.shaded)
            })
        default: return self
        }
    }
}

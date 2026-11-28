import Foundation

/// Original offsets identify glyphs; block indices determine their reading order.
nonisolated struct MarkdownReadingPosition: Comparable, Sendable {
    let blockIndex: Int
    let sourceOffset: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.blockIndex, lhs.sourceOffset) < (rhs.blockIndex, rhs.sourceOffset)
    }
}

nonisolated struct MarkdownReadingSelection: Equatable, Sendable {
    let lower: MarkdownReadingPosition
    let upper: MarkdownReadingPosition

    init(between first: MarkdownReadingPosition, and second: MarkdownReadingPosition) {
        lower = min(first, second)
        upper = max(first, second)
    }

    func range(in index: Int, source: NSRange) -> NSRange? {
        guard lower.blockIndex <= index, index <= upper.blockIndex else { return nil }
        let start = index == lower.blockIndex ? max(lower.sourceOffset, source.location) : source.location
        let end = index == upper.blockIndex ? min(upper.sourceOffset, NSMaxRange(source)) : NSMaxRange(source)
        guard start < end else { return nil }
        return NSRange(location: start, length: end - start)
    }
}

/// Copies the visible projection, never source delimiters, hidden front matter or scripts.
/// The source intervals come from the original swift-markdown projection; no text is laid out twice.
nonisolated enum MarkdownSelectionText {
    private struct Piece {
        let text: String
        let source: NSRange?
        var isMedia = false
    }

    static func fullSelection(in document: MarkdownDocument,
                              collapsed: Set<MarkdownDocument.HeadingIdentity> = []) -> MarkdownReadingSelection? {
        var first: MarkdownReadingPosition?
        var last: MarkdownReadingPosition?
        for index in document.visibleBlockIndices(collapsed: collapsed) {
            guard let range = document.blocks[index].sourceRange, range.length > 0 else { continue }
            if first == nil {
                first = .init(blockIndex: index, sourceOffset: range.location)
            }
            last = .init(blockIndex: index, sourceOffset: NSMaxRange(range))
        }
        guard let first, let last else { return nil }
        return .init(between: first, and: last)
    }

    static func copy(_ range: NSRange, from document: MarkdownDocument,
                     details: [MarkdownHTML.DetailIdentity: Bool] = [:],
                     collapsed: Set<MarkdownDocument.HeadingIdentity> = []) -> String {
        copy(from: document, details: details, collapsed: collapsed) { index, source in
            guard document.blocks[index].sourceRanges.contains(where: {
                NSIntersectionRange(range, $0).length > 0
            }) else { return nil }
            let intersection = NSIntersectionRange(range, source)
            return intersection.length > 0 ? intersection : nil
        }
    }

    static func copy(_ selection: MarkdownReadingSelection, from document: MarkdownDocument,
                     details: [MarkdownHTML.DetailIdentity: Bool] = [:],
                     collapsed: Set<MarkdownDocument.HeadingIdentity> = []) -> String {
        copy(from: document, details: details, collapsed: collapsed, range: selection.range(in:source:))
    }

    private static func copy(from document: MarkdownDocument,
                             details: [MarkdownHTML.DetailIdentity: Bool],
                             collapsed: Set<MarkdownDocument.HeadingIdentity>,
                             range: (Int, NSRange) -> NSRange?) -> String {
        var result: [String] = []
        for index in document.visibleBlockIndices(collapsed: collapsed) {
            let block = document.blocks[index]
            guard let source = block.sourceRange, let selected = range(index, source) else { continue }
            let pieces = visible(block.content, details: details)
            let text = select(pieces, from: selected, inside: source)
            if !text.isEmpty { result.append(text) }
        }
        return result.joined(separator: "\n\n")
    }

    private static func select(_ pieces: [Piece], from selected: NSRange, inside block: NSRange) -> String {
        var nextLocations = [Int](repeating: NSMaxRange(block), count: pieces.count)
        var next = NSMaxRange(block)
        for index in pieces.indices.reversed() {
            nextLocations[index] = next
            if let source = pieces[index].source { next = source.location }
        }

        var result = ""
        var previous = block.location
        for (index, piece) in pieces.enumerated() {
            let position: NSRange
            if let source = piece.source {
                position = source
                previous = NSMaxRange(source)
            } else {
                position = NSRange(location: previous,
                                   length: max(0, nextLocations[index] - previous))
            }
            let intersection = NSIntersectionRange(selected, position)
            if intersection.length == 0 { continue }
            if let source = piece.source, source.length == piece.text.utf16.count {
                let visible = piece.text as NSString
                let offset = intersection.location - source.location
                let covered = NSRange(location: offset, length: intersection.length)
                let composed = visible.rangeOfComposedCharacterSequences(for: covered)
                result += visible.substring(with: composed)
            } else {
                result += piece.text
            }
        }
        return result
    }

    private static func separated(_ groups: [[Piece]], by separator: String) -> [Piece] {
        var output: [Piece] = []
        for group in groups {
            if !output.isEmpty { output.append(Piece(text: separator, source: nil)) }
            output.append(contentsOf: group)
        }
        return output
    }

    static func plainHTMLText(_ nodes: [MarkdownHTML], includeMedia: Bool = true) -> String {
        visible(nodes, grouped: true, details: [:]).filter { includeMedia || !$0.isMedia }.map(\.text).joined()
    }

    private static func visible(_ inline: [MarkdownInline], details: [MarkdownHTML.DetailIdentity: Bool]) -> [Piece] {
        inline.flatMap { item -> [Piece] in
            switch item {
            case .text(let value, let source), .code(let value, let source):
                return [Piece(text: value, source: source)]
            case .strong(let children), .emphasis(let children), .strike(let children),
                 .format(_, let children), .link(_, let children, _):
                return visible(children, details: details)
            case .footnote(let link, let source):
                return [Piece(text: link.label, source: source)]
            case .image(_, let alt, let source):
                return [Piece(text: alt, source: source, isMedia: true)]
            case .math(let latex, _, let source):
                return [Piece(text: latex, source: source)]
            case .html(let nodes):
                return visible(nodes, grouped: true, details: details)
            case .lineBreak:
                return [Piece(text: "\n", source: nil)]
            }
        }
    }

    private static func visible(_ block: MarkdownNativeBlock,
                                details: [MarkdownHTML.DetailIdentity: Bool], depth: Int = 0) -> [Piece] {
        switch block {
        case .paragraph(let inline), .heading(_, let inline, _):
            return visible(inline, details: details)
        case .image(_, let alt, let source):
            return [Piece(text: alt, source: source, isMedia: true)]
        case .quote(let blocks), .alert(_, let blocks):
            return separated(blocks.map { child in
                visible(child, details: details, depth: depth)
            }, by: "\n")
        case .list(let ordered, let start, let items):
            return separated(items.enumerated().map { index, item in
                let marker: String
                if let checked = item.checked {
                    marker = checked ? "- [x] " : "- [ ] "
                } else {
                    marker = ordered ? "\(start + index). " : "- "
                }
                let children = separated(item.blocks.map { child in
                    let nextDepth: Int
                    if case .list = child { nextDepth = depth + 1 }
                    else { nextDepth = depth }
                    return visible(child, details: details, depth: nextDepth)
                }, by: "\n")
                return [Piece(text: String(repeating: "  ", count: depth) + marker, source: nil)]
                    + children
            }, by: "\n")
        case .table(let head, let rows, _):
            let allRows = [head] + rows
            return separated(allRows.map { row in
                separated(row.map { visible($0, details: details) }, by: "\t")
            }, by: "\n")
        case .code(let text, _, let runs):
            guard !runs.isEmpty else { return [Piece(text: text, source: nil)] }
            let value = text as NSString
            var pieces: [Piece] = []
            var cursor = 0
            for run in runs {
                guard run.displayed.location >= cursor,
                      NSMaxRange(run.displayed) <= value.length else { continue }
                if run.displayed.location > cursor {
                    pieces.append(Piece(text: value.substring(with: NSRange(
                        location: cursor, length: run.displayed.location - cursor
                    )), source: nil))
                }
                pieces.append(Piece(text: value.substring(with: run.displayed), source: run.original))
                cursor = NSMaxRange(run.displayed)
            }
            if cursor < value.length {
                pieces.append(Piece(text: value.substring(from: cursor), source: nil))
            }
            return pieces
        case .rawHTML(let text):
            return [Piece(text: text, source: nil)]
        case .mermaid:
            return [Piece(text: "Mermaid diagram", source: nil)]
        case .mathBlock(let latex, _):
            return [Piece(text: latex, source: nil)]
        case .html(let nodes):
            return visible(nodes, grouped: true, details: details)
        case .rule:
            return [Piece(text: "—", source: nil)]
        }
    }

    private static func visible(_ nodes: [MarkdownHTML], grouped: Bool,
                                details: [MarkdownHTML.DetailIdentity: Bool]) -> [Piece] {
        let layoutNodes = grouped ? MarkdownHTML.groupedForPresentation(nodes) : nodes
        let groups = layoutNodes.map { item -> [Piece] in
            switch item {
            case .text(let text, let source):
                return [Piece(text: text, source: source)]
            case .inline(let children):
                return visible(children, details: details)
            case .markdown(let block, _):
                return visible(block, details: details)
            case .preformatted(let children):
                return visible(children, grouped: false, details: details)
            case .quote(let children):
                return visible(children, grouped: true, details: details)
            case .paragraph(let children), .heading(_, let children, _), .definition(let children, _),
                 .format(let children, _), .link(_, let children, _):
                return visible(children, grouped: !MarkdownHTML.isInline(children),
                               details: details)
            case .details(let label, let children, let open, let identity):
                let summary = visible(label, grouped: !MarkdownHTML.isInline(label),
                                      details: details)
                guard details[identity] ?? open else { return summary }
                return separated([summary, visible(children, grouped: true, details: details)],
                                 by: "\n")
            case .lineBreak:
                return [Piece(text: "\n", source: nil)]
            case .image(let image):
                return [Piece(text: image.alt, source: image.source, isMedia: true)]
            case .svg(_, let alt, let source):
                return [Piece(text: alt, source: source, isMedia: true)]
            case .table(let caption, let rows):
                let title = visible(caption, grouped: !MarkdownHTML.isInline(caption),
                                    details: details)
                let body = separated(rows.map { row in
                    separated(row.cells.map { cell in
                        visible(cell.nodes, grouped: !MarkdownHTML.isInline(cell.nodes),
                                details: details)
                    }, by: "\t")
                }, by: "\n")
                return separated([title, body].filter { !$0.isEmpty }, by: "\n\n")
            case .media(_, let video, let source):
                return [Piece(text: video ? "Video" : "Audio", source: source, isMedia: true)]
            case .list(let ordered, let start, let items):
                return separated(items.enumerated().map { itemIndex, children in
                    [Piece(text: ordered ? "\(start + itemIndex). " : "- ", source: nil)]
                        + visible(children, grouped: !MarkdownHTML.isInline(children),
                                  details: details)
                }, by: "\n")
            case .anchor:
                return []
            case .horizontalRule:
                return [Piece(text: "—", source: nil)]
            }
        }
        return grouped ? separated(groups.filter { !$0.isEmpty }, by: "\n\n") : groups.flatMap { $0 }
    }
}

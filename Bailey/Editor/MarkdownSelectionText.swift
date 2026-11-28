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

/// A glyph in transformed presentation text may share an original range with other glyphs.
nonisolated struct MarkdownDisplaySpan: Equatable, Sendable {
    let source: NSRange
    let range: NSRange
    let length: Int
}

/// Copies the visible projection, never source delimiters, hidden front matter or scripts.
/// The source intervals come from the original swift-markdown projection; no text is laid out twice.
nonisolated enum MarkdownSelectionText {
    struct FindResults: Sendable {
        struct Segment: Sendable {
            let blockIndex: Int
            let displayed: NSRange
            let runs: [MarkdownSourceRun]

            func firstRun(intersecting range: NSRange) -> Int {
                var low = 0, high = runs.count
                while low < high {
                    let mid = low + (high - low) / 2
                    if NSMaxRange(runs[mid].displayed) <= range.location { low = mid + 1 }
                    else { high = mid }
                }
                return low
            }

            func sourceRanges(for range: NSRange) -> [NSRange] {
                var result: [NSRange] = []
                for run in runs[firstRun(intersecting: range)...] {
                    guard run.displayed.location < NSMaxRange(range) else { break }
                    let overlap = NSIntersectionRange(run.displayed, range)
                    guard overlap.length > 0 else { continue }
                    if run.displayed.length == run.original.length {
                        result.append(NSRange(location: run.original.location + overlap.location - run.displayed.location,
                                              length: overlap.length))
                    } else {
                        result.append(run.original)
                    }
                }
                return result
            }
        }

        private struct SourceEntry: Sendable {
            let blockIndex: Int
            let run: MarkdownSourceRun
            let end: Int
        }

        let matches: TextFindMatchIndex
        let segments: [Segment]
        private let sources: [SourceEntry]

        init(matches: TextFindMatchIndex, segments: [Segment]) {
            self.matches = matches
            self.segments = segments
            var entries: [SourceEntry] = []
            var block = -1
            var end = 0
            for (blockIndex, runs) in Dictionary(grouping: segments, by: \.blockIndex).sorted(by: { $0.key < $1.key }) {
                for run in runs.flatMap(\.runs).sorted(by: { $0.original.location < $1.original.location }) {
                    if block != blockIndex { block = blockIndex; end = 0 }
                    end = max(end, NSMaxRange(run.original))
                    entries.append(.init(blockIndex: blockIndex, run: run, end: end))
                }
            }
            sources = entries
        }

        var count: Int { matches.count }

        private func firstSourceIndex(blockIndex: Int, offset: Int) -> Int {
            var low = 0, high = sources.count
            while low < high {
                let mid = low + (high - low) / 2
                let entry = sources[mid]
                if entry.blockIndex < blockIndex || (entry.blockIndex == blockIndex && entry.end <= offset) {
                    low = mid + 1
                } else { high = mid }
            }
            return low
        }

        /// Keep the same active occurrence when a disclosure or actual resource state changes.
        func index(containing position: MarkdownReadingPosition, presentation: MarkdownDisplaySpan?) -> Int? {
            let first = firstSourceIndex(blockIndex: position.blockIndex, offset: position.sourceOffset)
            for entry in sources[first...] {
                let run = entry.run
                guard entry.blockIndex == position.blockIndex, run.original.location <= position.sourceOffset else { break }
                guard NSLocationInRange(position.sourceOffset, run.original) else { continue }
                let offset: Int
                if let presentation, presentation.source == run.original, presentation.length == run.displayed.length {
                    offset = presentation.range.location
                } else if run.original.length == run.displayed.length {
                    offset = position.sourceOffset - run.original.location
                } else { offset = 0 }
                let location = run.displayed.location + offset
                let next = matches.lowerBound(location)
                if let range = matches.range(at: next), range.location == location { return next }
                if let range = matches.range(at: next - 1), NSLocationInRange(location, range) { return next - 1 }
            }
            return nil
        }

        /// Resolve the actual laid-out glyph, without expanding the match index.
        func highlight(blockIndex: Int, source: NSRange, presentation: MarkdownDisplaySpan? = nil,
                       active: NSRange?) -> Bool? {
            let first = firstSourceIndex(blockIndex: blockIndex, offset: source.location)
            var found = false
            for entry in sources[first...] {
                let run = entry.run
                guard entry.blockIndex == blockIndex, run.original.location < NSMaxRange(source) else { break }
                let intersection = NSIntersectionRange(run.original, source)
                guard intersection.length > 0 else { continue }
                let displayed: NSRange
                if let presentation, presentation.source == run.original, presentation.length == run.displayed.length {
                    displayed = NSRange(location: run.displayed.location + presentation.range.location,
                                        length: presentation.range.length)
                } else if run.original.length == run.displayed.length {
                    displayed = NSRange(location: run.displayed.location + intersection.location - run.original.location,
                                        length: intersection.length)
                } else {
                    displayed = run.displayed
                }
                if let active, NSIntersectionRange(active, displayed).length > 0 { return true }
                if !matches.intersecting(displayed).isEmpty { found = true }
            }
            return found ? false : nil
        }

        private func segment(for range: NSRange) -> Segment? {
            var low = 0, high = segments.count
            while low < high {
                let mid = low + (high - low) / 2
                if NSMaxRange(segments[mid].displayed) <= range.location { low = mid + 1 }
                else { high = mid }
            }
            guard low < segments.count, NSLocationInRange(range.location, segments[low].displayed) else { return nil }
            return segments[low]
        }

        func location(at index: Int) -> MarkdownReadingPosition? {
            guard let match = matches.range(at: index), let segment = segment(for: match),
                  let source = segment.sourceRanges(for: match).first else { return nil }
            return .init(blockIndex: segment.blockIndex, sourceOffset: source.location)
        }

        func presentation(at index: Int) -> MarkdownDisplaySpan? {
            guard let match = matches.range(at: index), let segment = segment(for: match),
                  let run = segment.runs.dropFirst(segment.firstRun(intersecting: match)).first,
                  run.displayed.length != run.original.length else { return nil }
            let overlap = NSIntersectionRange(match, run.displayed)
            guard overlap.length > 0 else { return nil }
            return .init(source: run.original,
                         range: NSRange(location: overlap.location - run.displayed.location, length: 1),
                         length: run.displayed.length)
        }

        func sourceRanges(at index: Int) -> [NSRange] {
            guard let match = matches.range(at: index), let segment = segment(for: match) else { return [] }
            return segment.sourceRanges(for: match)
        }
    }

    @concurrent static func find(
        _ query: String, in document: MarkdownDocument,
        details: [MarkdownHTML.DetailIdentity: Bool] = [:],
        collapsed: Set<MarkdownDocument.HeadingIdentity> = [],
        fallbacks: [NSRange: String] = [:]
    ) async -> FindResults? {
        var matches = TextFindMatchIndex()
        var segments: [FindResults.Segment] = []
        guard !query.isEmpty else { return .init(matches: matches, segments: segments) }
        let options = TextFindOptions()
        var position = 0
        for blockIndex in document.visibleBlockIndices(collapsed: collapsed) {
            guard !Task.isCancelled else { return nil }
            let block = document.blocks[blockIndex]
            let pieces: [Piece]
            if case .rawHTML(let text) = block.content {
                // The raw fallback renderer maps this actual text to its block.
                pieces = [Piece(text: text, source: block.sourceRange)]
            } else if case .mermaid = block.content {
                pieces = [Piece(text: "", source: block.sourceRange, searchBoundary: true)]
            } else {
                pieces = visible(block.content, details: details)
            }
            var text = ""
            var runs: [MarkdownSourceRun] = []
            var length = 0
            func flush() -> Bool {
                defer {
                    position += length
                    text = ""
                    runs = []
                    length = 0
                }
                guard !runs.isEmpty else { return true }
                let segment = FindResults.Segment(blockIndex: blockIndex,
                    displayed: NSRange(location: position, length: length), runs: runs)
                let oldCount = matches.count
                guard options.enumerateLiteralMatches(
                    in: text, query: query, range: NSRange(location: 0, length: length),
                    visit: { local in
                        let range = NSRange(location: position + local.location, length: local.length)
                        let first = segment.firstRun(intersecting: range)
                        // Unmapped spacing may bridge visible runs, but cannot be a hit itself.
                        guard first < runs.count, runs[first].displayed.location < NSMaxRange(range) else { return }
                        matches.append(range)
                    }
                ) else { return false }
                if matches.count > oldCount { segments.append(segment) }
                return true
            }
            for (index, piece) in pieces.enumerated() {
                if index.isMultiple(of: 1024), Task.isCancelled { return nil }
                if piece.isMedia || piece.searchBoundary {
                    guard flush() else { return nil }
                    if let source = piece.source ?? piece.searchSource, let fallback = fallbacks[source], !fallback.isEmpty {
                        text = fallback
                        length = fallback.utf16.count
                        runs = [.init(displayed: NSRange(location: position, length: length), original: source)]
                        guard flush() else { return nil }
                    }
                    continue
                }
                if piece.source == nil && !piece.text.allSatisfy(\.isWhitespace) {
                    guard flush() else { return nil }
                    continue
                }
                let count = piece.text.utf16.count
                if let source = piece.source, source.length > 0, count > 0 {
                    runs.append(.init(displayed: NSRange(location: position + length, length: count), original: source))
                }
                text.append(piece.text)
                length += count
            }
            guard flush() else { return nil }
        }
        return Task.isCancelled ? nil : .init(matches: matches, segments: segments)
    }

    private struct Piece {
        let text: String
        let source: NSRange?
        var isMedia = false
        // Copy separators and rendered attachments are not searchable text.
        var searchBoundary = false
        var searchSource: NSRange? = nil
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

    /// The active selection may be enormous. Never create a whole-document query seed.
    static func querySeed(_ selection: MarkdownReadingSelection, from document: MarkdownDocument,
                          details: [MarkdownHTML.DetailIdentity: Bool],
                          collapsed: Set<MarkdownDocument.HeadingIdentity>) -> String? {
        var result: String?
        for index in document.visibleBlockIndices(collapsed: collapsed) {
            let block = document.blocks[index]
            guard let source = block.sourceRange, let selected = selection.range(in: index, source: source) else { continue }
            guard let text = select(visible(block.content, details: details), from: selected, inside: source,
                                    queryLimit: 524_288) else { return nil }
            guard !text.isEmpty else { continue }
            guard result == nil else { return nil }
            result = text
        }
        return result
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
            if let text = select(pieces, from: selected, inside: source), !text.isEmpty { result.append(text) }
        }
        return result.joined(separator: "\n\n")
    }

    private static func select(_ pieces: [Piece], from selected: NSRange, inside block: NSRange,
                               queryLimit: Int? = nil) -> String? {
        var nextLocations = [Int](repeating: NSMaxRange(block), count: pieces.count)
        var next = NSMaxRange(block)
        for index in pieces.indices.reversed() {
            nextLocations[index] = next
            if let source = pieces[index].source { next = source.location }
        }

        var result = ""
        var resultUnits = 0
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
            let text: String
            if let source = piece.source, source.length == piece.text.utf16.count {
                let visible = piece.text as NSString
                let offset = intersection.location - source.location
                let covered = NSRange(location: offset, length: intersection.length)
                let composed = visible.rangeOfComposedCharacterSequences(for: covered)
                if let queryLimit, composed.length >= queryLimit - resultUnits { return nil }
                text = visible.substring(with: composed)
            } else {
                if let queryLimit, piece.text.utf16.count >= queryLimit - resultUnits { return nil }
                text = piece.text
            }
            if queryLimit != nil, text.rangeOfCharacter(from: .newlines) != nil { return nil }
            resultUnits += text.utf16.count
            result += text
        }
        return result
    }

    private static func separated(_ groups: [[Piece]], by separator: String) -> [Piece] {
        var output: [Piece] = []
        for group in groups {
            if !output.isEmpty { output.append(Piece(text: separator, source: nil, searchBoundary: true)) }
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
                return [Piece(text: latex, source: source, searchBoundary: true)]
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
            return [Piece(text: "Mermaid diagram", source: nil, searchBoundary: true)]
        case .mathBlock(let latex, let source):
            return [Piece(text: latex, source: nil, searchBoundary: true, searchSource: source)]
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

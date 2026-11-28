import Foundation
import SwiftSoup

nonisolated indirect enum MarkdownHTML: Sendable, Equatable {
    struct TableCell: Sendable, Equatable {
        var nodes: [MarkdownHTML]
        let isHeader: Bool
        let columns: Range<Int>
        let rowSpan: Int
        let alignment: MarkdownColumnAlignment
    }

    struct TableRow: Sendable, Equatable {
        let cells: [TableCell]
        let shaded: Bool
    }

    struct ImageReference: Sendable, Equatable {
        struct Candidate: Sendable, Equatable {
            let url: URL
            let dark: Bool?
            let source: NSRange?
        }

        let fallback: URL?
        let candidates: [Candidate]
        let alt: String
        let width: Int?
        let height: Int?
        let source: NSRange?

        func url(dark: Bool) -> URL? {
            candidates.first { $0.dark == nil || $0.dark == dark }?.url ?? fallback
        }
    }

    case text(String, source: NSRange? = nil)
    case inline([MarkdownInline])
    case markdown(MarkdownNativeBlock, source: NSRange?)
    case paragraph([Self])
    case preformatted([Self])
    case quote([Self])
    case definition([Self], term: Bool)
    case lineBreak
    case image(ImageReference)
    case svg(String, alt: String, source: NSRange? = nil)
    case table(caption: [Self], rows: [TableRow])
    case media([URL], video: Bool, source: NSRange? = nil)
    case details([Self], [Self], open: Bool, identity: DetailIdentity)
    case format([Self], MarkdownInline.Format)
    case link(URL, [Self], source: NSRange? = nil)
    case heading(Int, [Self], source: NSRange? = nil)
    case anchor(String, source: NSRange)
    case list(ordered: Bool, start: Int, items: [[Self]])
    case horizontalRule

    enum DetailIdentity: Sendable, Hashable {
        case source(NSRange)
        case transient(UUID)

        func moved(by editing: NSRange, delta: Int) -> Self? {
            guard case .source(let range) = self else { return nil }
            if NSMaxRange(editing) - delta <= range.location {
                return .source(NSRange(location: range.location + delta, length: range.length))
            }
            return editing.location >= NSMaxRange(range) ? self : nil
        }
    }

    /// Structural grouping shared by the SwiftUI renderer and semantic text selection.
    static func groupedForPresentation(_ nodes: [Self]) -> [Self] {
        var blocks: [Self] = []
        var inline: [Self] = []
        func flush() {
            let meaningful = inline.contains { node in
                if case .text(let value, _) = node {
                    return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return true
            }
            if meaningful {
                if inline.count == 1, let node = inline.first { blocks.append(node) }
                else { blocks.append(.paragraph(inline)) }
            }
            inline.removeAll(keepingCapacity: true)
        }
        for node in nodes {
            if isInline([node]) {
                inline.append(node)
            } else {
                flush()
                blocks.append(node)
            }
        }
        flush()
        return blocks
    }

    static func isInline(_ nodes: [Self]) -> Bool {
        nodes.allSatisfy {
            switch $0 {
            case .text, .lineBreak, .inline, .image, .svg, .anchor: return true
            case .format(let children, _), .link(_, let children, _): return isInline(children)
            default: return false
            }
        }
    }

    static let byteLimit = 256 << 10
    private enum ProjectionError: Error { case unsupportedMarkup }
    private typealias TextProjection = (String, Range<Int>?) throws -> [Self]

    static func nativeInline(_ nodes: [Self]) -> [MarkdownInline]? {
        var result: [MarkdownInline] = []
        for node in nodes {
            switch node {
            case .text(let text, let source): result.append(.text(text, source: source))
            case .lineBreak: result.append(.lineBreak)
            case .inline(let children): result.append(contentsOf: children)
            case .image, .svg, .anchor: result.append(.html([node]))
            case .format(let children, let style):
                guard let inline = nativeInline(children) else { return nil }
                result.append(style.wrap(inline))
            case .link(let url, let children, let source):
                guard let inline = nativeInline(children) else { return nil }
                result.append(.link(url.relativeString, inline.flatMap(\.unlinked), source: source))
            default: return nil
            }
        }
        return result
    }

    static func parseInline(_ source: String, opaque: [Int: [MarkdownInline]],
                            tagRanges: [Int: NSRange],
                            mapLiteralElement: @escaping (Range<Int>) -> (String, NSRange)?) -> [MarkdownInline]? {
        guard let projection = parse(source, mapText: { text, bytes in
            guard !text.isEmpty else { return [] }
            guard let bytes, bytes.count == text.utf8.count,
                  text.utf8.allSatisfy({ $0 == 120 }) else { throw ProjectionError.unsupportedMarkup }
            var inline: [MarkdownInline] = []
            for offset in bytes {
                guard let values = opaque[offset] else { throw ProjectionError.unsupportedMarkup }
                inline.append(contentsOf: values)
            }
            return [.inline(inline)]
        }, mapElement: { tagRanges[$0.lowerBound] }, mapLiteralElement: mapLiteralElement) else { return nil }
        return nativeInline(projection.nodes) ?? [.html(projection.nodes)]
    }

    // The opaque block marker is identified only by its generated byte offset,
    // never by a tag name or attribute supplied by the document.
    static func blockFragment(_ raw: String?) -> String {
        guard let raw else { return "<div></div>\n" }
        return raw.hasSuffix("\n") || raw.hasSuffix("\r") ? raw : raw + "\n"
    }

    // These block containers require an explicit close and can straddle
    // CommonMark's blank-line HTML block boundary.
    private static let blockContainers = ["details", "table", "dl", "figure", "ul", "ol", "div", "blockquote"]

    private struct ContainerRange {
        let start: Int
        let end: Int?
    }

    private static func containerRanges(in body: Element) throws -> [ContainerRange] {
        try body.select(blockContainers.joined(separator: ",")).compactMap { element in
            guard let range = element.originalSourceBytes() else { return nil }
            return ContainerRange(start: range.lowerBound,
                               end: element.originalSourceBytes(requireComplete: true)?.upperBound)
        }.sorted { $0.start < $1.start }
    }

    struct Projection {
        let nodes: [MarkdownHTML]
        let hasOpenContainers: Bool
    }

    /// Find explicitly closed HTML containers spanning sibling AST blocks. The
    /// HTML parser sees only HTML blocks and opaque placeholders, never Markdown
    /// code, links or other syntax serialized as HTML.
    static func continuedContainerCount(_ fragments: ArraySlice<String?>) -> Int? {
        var source = ""
        var boundaries: [Int] = []
        var nextProbe = 0
        var lastCandidate = 0
        var lastProbe = 0
        func resolvedCount(_ prefix: String, ends: ArraySlice<Int>) -> Int? {
            guard let firstEnd = ends.first,
                  let document = try? Parser.htmlParser().parseInput(prefix, ""),
                  let body = document.body(), let ranges = try? containerRanges(in: body) else { return nil }
            var limit = firstEnd
            var count = 1
            for range in ranges {
                guard range.start < limit else { break }
                guard let end = range.end else { return nil }
                if end > limit {
                    guard let index = ends.firstIndex(where: { $0 >= end }) else { return nil }
                    count = index - ends.startIndex + 1
                    limit = ends[index]
                }
            }
            return count > 1 ? count : nil
        }
        for raw in fragments {
            let fragment = blockFragment(raw)
            guard !Task.isCancelled, fragment.utf8.count <= byteLimit - source.utf8.count else { break }
            source += fragment
            boundaries.append(source.utf8.count)
            guard boundaries.count > 1,
                  let raw, raw.contains("</") else { continue }
            lastCandidate = boundaries.count
            guard source.utf8.count >= nextProbe else { continue }
            lastProbe = lastCandidate
            if let count = resolvedCount(source, ends: boundaries[...]) { return count }
            // Amortize unsuccessful probes of nested or commented closing tags.
            nextProbe = source.utf8.count * 2
        }
        if lastCandidate > lastProbe {
            let prefix = String(decoding: source.utf8.prefix(boundaries[lastCandidate - 1]), as: UTF8.self)
            return resolvedCount(prefix, ends: boundaries.prefix(lastCandidate))
        }
        return nil
    }

    static func parse(_ source: String, mapText: ((String, Range<Int>?) throws -> [Self])? = nil,
                      mapElement: ((Range<Int>) -> NSRange?)? = nil,
                      mapLiteralElement: ((Range<Int>) -> (String, NSRange)?)? = nil,
                      opaqueBlocks: [Int: [Self]] = [:]) -> Projection? {
        guard source.utf8.count <= byteLimit else { return nil }
        do {
            let parser = Parser.htmlParser()
            let document = try parser.parseInput(source, "")
            guard let body = document.body() else { return nil }
            let hasOpenContainers = try blockContainers.contains { tag in
                source.range(of: "<" + tag, options: .caseInsensitive) != nil
            } && containerRanges(in: body).contains { $0.end == nil }
            var remaining = opaqueBlocks
            let nodes = try body.getChildNodes().flatMap {
                try render($0, depth: 0, original: source.utf8, mapText: mapText, mapElement: mapElement,
                           mapLiteralElement: mapLiteralElement, opaqueBlocks: &remaining)
            }
            // A repaired DOM must not swallow an original Markdown child.
            guard remaining.isEmpty else { return nil }
            return Projection(nodes: normalizeWhitespace(nodes), hasOpenContainers: hasOpenContainers)
        } catch {
            return nil
        }
    }

    private static func render(_ node: SwiftSoup.Node, depth: Int, original: String.UTF8View,
                               mapText: TextProjection?,
                               mapElement: ((Range<Int>) -> NSRange?)?,
                               mapLiteralElement: ((Range<Int>) -> (String, NSRange)?)?,
                               opaqueBlocks: inout [Int: [Self]]) throws -> [Self] {
        if let text = node as? TextNode {
            if let mapText {
                if let segments = text.originalTextSegments() {
                    return try segments.flatMap { try mapText($0.text, $0.bytes) }
                }
                return try mapText(text.getWholeText(), nil)
            }
            return [.text(text.getWholeText())]
        }
        guard let element = node as? Element else { return [] }
        let elementBytes = element.originalSourceBytes()
        if let offset = elementBytes?.lowerBound, let block = opaqueBlocks.removeValue(forKey: offset) {
            return block
        }
        guard depth < 32 else { throw WorkspaceError.tooLarge }
        func children(of container: Element) throws -> [Self] {
            try container.getChildNodes().flatMap { try render($0, depth: depth + 1, original: original, mapText: mapText, mapElement: mapElement,
                           mapLiteralElement: mapLiteralElement, opaqueBlocks: &opaqueBlocks) }
        }
        let tag = element.tagNameNormal()
        let source = elementBytes.flatMap { mapElement?($0) }
        if let style = MarkdownInline.Format(htmlTag: tag) {
            return [.format(try children(of: element), style)]
        }
        switch tag {
        case "script", "style", "iframe":
            return []
        case "img", "picture":
            let image: Element
            let candidates: [ImageReference.Candidate]
            if tag == "picture" {
                guard let fallback = element.children().first(where: { $0.tagNameNormal() == "img" }) else {
                    throw ProjectionError.unsupportedMarkup
                }
                image = fallback
                candidates = try element.children().prefix { $0 !== fallback }.compactMap { child in
                    guard child.tagNameNormal() == "source" else { return nil }
                    let media = try child.attr("media").lowercased().filter { !$0.isWhitespace }
                    let dark: Bool?
                    switch media {
                    case "": dark = nil
                    case "(prefers-color-scheme:dark)": dark = true
                    case "(prefers-color-scheme:light)": dark = false
                    default: return nil
                    }
                    // Static GitHub pictures select by appearance; do not guess
                    // a responsive width/density from a multi-candidate srcset.
                    let entries = try child.attr("srcset").split(whereSeparator: \.isWhitespace)
                    guard let first = entries.first, entries.count == 1
                            || (entries.count == 2 && entries[1] == "1x"),
                          let url = reference(String(first)) else { return nil }
                    return ImageReference.Candidate(url: url, dark: dark,
                        source: child.originalSourceBytes().flatMap { mapElement?($0) })
                }
            } else {
                image = element
                candidates = []
            }
            return [.image(ImageReference(
                fallback: try reference(image.attr("src")), candidates: candidates,
                alt: try image.attr("alt"), width: dimension(try image.attr("width")),
                height: dimension(try image.attr("height")),
                source: image.originalSourceBytes().flatMap { mapElement?($0) }
            ))]
        case "svg":
            // SVG is a literal XML island. The inline HTML projection's
            // opaque Markdown markers are not its text, title or geometry.
            guard let range = element.originalSourceBytes(requireComplete: true),
                  range.upperBound <= original.count else { throw ProjectionError.unsupportedMarkup }
            let xml: String
            let sourceRange: NSRange?
            if let mapLiteralElement {
                guard let literal = mapLiteralElement(range) else { throw ProjectionError.unsupportedMarkup }
                (xml, sourceRange) = literal
            } else {
                let start = original.index(original.startIndex, offsetBy: range.lowerBound)
                let end = original.index(start, offsetBy: range.count)
                xml = String(decoding: original[start..<end], as: UTF8.self)
                sourceRange = mapElement?(range)
            }
            let alt = (try? SVGArtwork.title(Data(xml.utf8))) ?? String(localized: "SVG image")
            return [.svg(xml, alt: alt, source: sourceRange)]
        case "table":
            let caption = try element.children().first { $0.tagNameNormal() == "caption" }
                .map { try children(of: $0) } ?? []
            var rows: [TableRow] = []
            // SwiftSoup supplies implicit tbody. Only direct row groups belong
            // to this table; nested tables are projected inside their own cell.
            for group in element.children() where ["thead", "tbody", "tfoot"].contains(group.tagNameNormal()) {
                let groupRows = group.children().filter { $0.tagNameNormal() == "tr" }
                var active: [(columns: Range<Int>, endRow: Int)] = []
                for (rowIndex, row) in groupRows.enumerated() {
                    active.removeAll { $0.endRow <= rowIndex }
                    active.sort { $0.columns.lowerBound < $1.columns.lowerBound }
                    var occupied = 0
                    var column = 0
                    var spans: [(columns: Range<Int>, endRow: Int)] = []
                    let cells = try row.children().filter { ["th", "td"].contains($0.tagNameNormal()) }.map { cell in
                        let columnSpan = max(1, span(try cell.attr("colspan"), limit: 1000))
                        let declaredRows = span(try cell.attr("rowspan"), limit: 65_534)
                        let remaining = groupRows.count - rowIndex
                        let rowSpan = declaredRows == 0 ? remaining : min(declaredRows, remaining)
                        while occupied < active.count {
                            let range = active[occupied].columns
                            if range.upperBound <= column {
                                occupied += 1
                            } else if range.lowerBound < column + columnSpan {
                                column = range.upperBound
                                occupied += 1
                            } else {
                                break
                            }
                        }
                        let columns = column..<(column + columnSpan)
                        column = columns.upperBound
                        if rowSpan > 1 { spans.append((columns, rowIndex + rowSpan)) }
                        let header = cell.tagNameNormal() == "th"
                        let align = try cell.attr("align").lowercased()
                        let alignment: MarkdownColumnAlignment = switch align {
                        case "left": .leading
                        case "center": .center
                        case "right": .trailing
                        default: header ? .center : .leading
                        }
                        return TableCell(nodes: try children(of: cell), isHeader: header, columns: columns,
                                         rowSpan: rowSpan, alignment: alignment)
                    }
                    rows.append(TableRow(cells: cells, shaded: !rowIndex.isMultiple(of: 2)))
                    active.append(contentsOf: spans)
                }
            }
            return [.table(caption: caption, rows: rows)]
        case "video", "audio":
            let fallback = element.children().filter { $0.tagNameNormal() == "source" }
            let candidates = try ([element.attr("src")] + fallback.map { try $0.attr("src") })
                .compactMap(reference)
            if element.hasAttr("controls"), !candidates.isEmpty {
                return [.media(candidates, video: tag == "video", source: source)]
            }
            throw ProjectionError.unsupportedMarkup
        case "details":
            let summary = element.children().first { $0.tagNameNormal() == "summary" }
            let label = try summary.map { try children(of: $0) } ?? [.text(String(localized: "Details"))]
            let children = try element.getChildNodes().filter { $0 !== summary }
                .flatMap { try render($0, depth: depth + 1, original: original, mapText: mapText, mapElement: mapElement,
                           mapLiteralElement: mapLiteralElement, opaqueBlocks: &opaqueBlocks) }
            let opening = element.originalOpeningTagBytes().flatMap { mapElement?($0) }
            return [.details(label, children, open: element.hasAttr("open"),
                             identity: opening.map(DetailIdentity.source) ?? .transient(UUID()))]
        case "a":
            let children = try children(of: element)
            let opening = element.originalOpeningTagBytes().flatMap { mapElement?($0) }
            let anchors = try ["id", "name"].compactMap { attribute -> Self? in
                let name = try element.attr(attribute)
                guard !name.isEmpty, let opening else { return nil }
                return .anchor(name, source: opening)
            }
            guard let url = try reference(element.attr("href")),
                  MarkdownInline.isNavigable(url) else { return anchors + children }
            return anchors + [.link(url, children, source: source)]
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let children = try children(of: element)
            let opening = element.originalOpeningTagBytes().flatMap { mapElement?($0) }
            let id = try element.attr("id")
            let anchors: [Self] = !id.isEmpty ? opening.map { [.anchor(id, source: $0)] } ?? [] : []
            return anchors + [.heading(Int(String(tag.suffix(1))) ?? 6, children, source: opening)]
        case "ul", "ol":
            let items = try element.children().filter { $0.tagNameNormal() == "li" }.map { child in
                try children(of: child)
            }
            let start = Int(try element.attr("start")).flatMap {
                (-1_000_000...1_000_000).contains($0) ? $0 : nil
            } ?? 1
            return [.list(ordered: tag == "ol", start: start, items: items)]
        case "hr":
            return [.horizontalRule]
        case "li":
            return [.paragraph(try children(of: element))]
        case "pre":
            return [.preformatted(try children(of: element))]
        case "p", "div", "dl", "figure", "figcaption":
            return [.paragraph(try children(of: element))]
        case "dt", "dd":
            return [.definition(try children(of: element), term: tag == "dt")]
        case "blockquote":
            return [.quote(try children(of: element))]
        case "q":
            var quoteDepth = 0
            var ancestor = element.parent()
            while let parent = ancestor {
                if parent.tagNameNormal() == "q" { quoteDepth += 1 }
                ancestor = parent.parent()
            }
            let opening = element.originalOpeningTagBytes().flatMap { mapElement?($0) }
            let closing = element.originalClosingTagBytes().flatMap { mapElement?($0) }
            return [.text(quoteDepth.isMultiple(of: 2) ? "“" : "‘", source: opening)]
                + (try children(of: element))
                + [.text(quoteDepth.isMultiple(of: 2) ? "”" : "’", source: closing)]
        case "rt", "rp":
            var ancestor = element.parent()
            while let parent = ancestor {
                if parent.tagNameNormal() == "ruby" {
                    // SwiftUI Text has no ruby annotation layout; retain the
                    // actual annotation as raised text, not fallback brackets.
                    return tag == "rt" ? [.format(try children(of: element), .superscript)] : []
                }
                ancestor = parent.parent()
            }
            return try children(of: element)
        case "wbr":
            return []
        case "span", "summary", "abbr", "time", "ruby":
            return try children(of: element)
        case "br":
            return [.lineBreak]
        default:
            // A repaired HTML DOM is not the original MDX or unsupported markup.
            // Let the document projection retain the complete original fragment.
            throw ProjectionError.unsupportedMarkup
        }
    }

    /// Collapse HTML whitespace at its original semantic node. A second,
    /// reverse pass trims block ends without moving spaces across format/link boundaries.
    private static func normalizeWhitespace(_ nodes: [Self]) -> [Self] {
        var hasContent = false
        var spaceEmitted = false
        func reset() {
            hasContent = false
            spaceEmitted = false
        }
        func isWhitespace(_ unit: UInt16) -> Bool {
            unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0C || unit == 0x0D
        }
        func appendText(_ text: String, source: NSRange?, to result: inout [Self]) {
            let value = text as NSString
            var cursor = 0
            func original(_ range: NSRange) -> NSRange? {
                guard let source else { return nil }
                if source.length == value.length {
                    return NSRange(location: source.location + range.location, length: range.length)
                }
                return range.length == value.length ? source : nil
            }
            while cursor < value.length {
                let start = cursor
                if isWhitespace(value.character(at: cursor)) {
                    repeat { cursor += 1 } while cursor < value.length && isWhitespace(value.character(at: cursor))
                    guard hasContent else { continue }
                    let range = original(NSRange(location: start, length: cursor - start))
                    if !spaceEmitted {
                        result.append(.text(" ", source: range))
                        spaceEmitted = true
                    } else if case .text(" ", let previous?) = result.last, let range,
                              NSMaxRange(previous) == range.location {
                        result[result.count - 1] = .text(" ", source: NSUnionRange(previous, range))
                    }
                } else {
                    // Keep ordinary single spaces inside a contiguous, unchanged text run.
                    repeat {
                        cursor += 1
                        if cursor < value.length, value.character(at: cursor) == 0x20,
                           cursor + 1 < value.length, !isWhitespace(value.character(at: cursor + 1)) {
                            cursor += 1
                        }
                    } while cursor < value.length && !isWhitespace(value.character(at: cursor))
                    let range = NSRange(location: start, length: cursor - start)
                    result.append(.text(value.substring(with: range), source: original(range)))
                    hasContent = true
                    spaceEmitted = false
                }
            }
        }
        func walk(_ items: [Self]) -> [Self] {
            var result: [Self] = []
            for item in items {
                switch item {
                case .text(let text, let source):
                    appendText(text, source: source, to: &result)
                case .format(let children, let style):
                    let normalized = walk(children)
                    if !normalized.isEmpty { result.append(.format(normalized, style)) }
                case .link(let url, let children, let source):
                    let normalized = walk(children)
                    if !normalized.isEmpty { result.append(.link(url, normalized, source: source)) }
                case .inline:
                    result.append(item)
                    hasContent = true
                    spaceEmitted = false
                case .paragraph(let children):
                    reset()
                    result.append(.paragraph(normalizeWhitespace(children)))
                case .quote(let children):
                    reset()
                    result.append(.quote(normalizeWhitespace(children)))
                case .definition(let children, let term):
                    reset()
                    result.append(.definition(normalizeWhitespace(children), term: term))
                case .heading(let level, let children, let source):
                    reset()
                    result.append(.heading(level, normalizeWhitespace(children), source: source))
                case .details(let label, let children, let open, let identity):
                    reset()
                    result.append(.details(normalizeWhitespace(label), normalizeWhitespace(children), open: open, identity: identity))
                case .list(let ordered, let start, let items):
                    reset()
                    result.append(.list(ordered: ordered, start: start, items: items.map(normalizeWhitespace)))
                case .table(let caption, let rows):
                    reset()
                    result.append(.table(caption: normalizeWhitespace(caption), rows: rows.map { row in
                        TableRow(cells: row.cells.map { cell in
                            var normalized = cell
                            normalized.nodes = normalizeWhitespace(cell.nodes)
                            return normalized
                        }, shaded: row.shaded)
                    }))
                case .anchor:
                    result.append(item)
                case .image, .svg:
                    result.append(item)
                    hasContent = true
                    spaceEmitted = false
                case .lineBreak, .preformatted, .media, .markdown, .horizontalRule:
                    reset()
                    result.append(item)
                }
            }
            return result
        }
        let normalized = walk(nodes)
        hasContent = false
        func trimTrailing(_ items: [Self]) -> [Self] {
            var result: [Self] = []
            for item in items.reversed() {
                switch item {
                case .text(" ", _):
                    if !hasContent { continue }
                case .format(let children, let style):
                    let trimmed = trimTrailing(children)
                    if !trimmed.isEmpty { result.append(.format(trimmed, style)) }
                    continue
                case .link(let url, let children, let source):
                    let trimmed = trimTrailing(children)
                    if !trimmed.isEmpty { result.append(.link(url, trimmed, source: source)) }
                    continue
                case .anchor: break
                case .text, .inline, .image, .svg:
                    hasContent = true
                default:
                    hasContent = false
                }
                result.append(item)
            }
            return Array(result.reversed())
        }
        return trimTrailing(normalized)
    }

    // HTML's non-negative integer parsing and declared span bounds.
    private static func span(_ value: String, limit: Int) -> Int {
        var remainder = value.drop(while: \.isWhitespace)
        if remainder.first == "+" { remainder = remainder.dropFirst() }
        let digits = remainder.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return 1 }
        return min(Int(digits) ?? limit, limit)
    }

    private static func dimension(_ value: String) -> Int? {
        guard let number = Int(value), (1...4096).contains(number) else { return nil }
        return number
    }

    private static func reference(_ source: String) -> URL? {
        let encoded = source.trimmingCharacters(in: .whitespacesAndNewlines).addingPercentEncoding(
            withAllowedCharacters: .urlFragmentAllowed.union(CharacterSet(charactersIn: "%#[]"))
        )
        guard let encoded, !encoded.isEmpty else { return nil }
        return MarkdownNavigation.documentURL(encoded)
    }
}

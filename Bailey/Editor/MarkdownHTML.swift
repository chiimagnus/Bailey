import Foundation
import SwiftSoup

nonisolated indirect enum MarkdownHTML: Sendable, Equatable {
    struct TableCell: Sendable, Equatable {
        let nodes: [MarkdownHTML]
        let isHeader: Bool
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
    case paragraph([Self])
    case preformatted([Self])
    case quote([Self])
    case lineBreak
    case image(ImageReference)
    case svg(String, alt: String, source: NSRange? = nil)
    case table([TableRow])
    case media(URL, video: Bool, source: NSRange? = nil)
    case details(String, [Self], open: Bool)
    case format([Self], MarkdownInline.Format)
    case link(URL, [Self], source: NSRange? = nil)
    case heading(Int, [Self])
    case list(ordered: Bool, start: Int, items: [[Self]])
    case horizontalRule

    static func detailKey(_ path: [Int]) -> String {
        path.map(String.init).joined(separator: ".")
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
            if meaningful { blocks.append(.paragraph(inline)) }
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
            case .text, .lineBreak, .inline: return true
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
            case .format(let children, let style):
                guard let inline = nativeInline(children) else { return nil }
                result.append(style.wrap(inline))
            case .link(let url, let children, let source):
                guard let inline = nativeInline(children) else { return nil }
                result.append(.link(url.relativeString, inline, source: source))
            default: return nil
            }
        }
        return result
    }

    static func parseInline(_ source: String, opaque: [Int: [MarkdownInline]],
                            tagRanges: [Int: NSRange]) -> [MarkdownInline]? {
        guard let nodes = parse(source, mapText: { text, bytes in
            guard !text.isEmpty else { return [] }
            guard let bytes, bytes.count == text.utf8.count,
                  text.utf8.allSatisfy({ $0 == 120 }) else { throw ProjectionError.unsupportedMarkup }
            var inline: [MarkdownInline] = []
            for offset in bytes {
                guard let values = opaque[offset] else { throw ProjectionError.unsupportedMarkup }
                inline.append(contentsOf: values)
            }
            return [.inline(inline)]
        }, mapElement: { tagRanges[$0.lowerBound] }) else { return nil }
        return nativeInline(nodes) ?? [.html(nodes)]
    }

    static func parse(_ source: String, mapText: ((String, Range<Int>?) throws -> [Self])? = nil,
                      mapElement: ((Range<Int>) -> NSRange?)? = nil) -> [Self]? {
        guard source.utf8.count <= byteLimit else { return nil }
        do {
            let parser = Parser.htmlParser().settings(.preserveCase)
            let document = try parser.parseInput(source, "")
            _ = document.outputSettings().prettyPrint(pretty: false)
            guard let body = document.body() else { return nil }
            return normalizeWhitespace(try body.getChildNodes().flatMap {
                try render($0, depth: 0, mapText: mapText, mapElement: mapElement)
            })
        } catch {
            return nil
        }
    }

    private static func render(_ node: SwiftSoup.Node, depth: Int, mapText: TextProjection?,
                               mapElement: ((Range<Int>) -> NSRange?)?) throws -> [Self] {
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
        guard depth < 32 else { throw WorkspaceError.tooLarge }
        func children(of container: Element) throws -> [Self] {
            try container.getChildNodes().flatMap { try render($0, depth: depth + 1, mapText: mapText, mapElement: mapElement) }
        }
        let tag = element.tagNameNormal()
        let source = element.originalSourceBytes().flatMap { mapElement?($0) }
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
            let title = element.children().first { $0.tagNameNormal() == "title" }
            let alt = try title?.text() ?? String(localized: "SVG image")
            return [.svg(try element.outerHtml(), alt: alt, source: source)]
        case "table":
            let rows = try element.select("tr").filter { row in
                var ancestor = row.parent()
                while let parent = ancestor {
                    if parent.tagNameNormal() == "table" { return parent === element }
                    ancestor = parent.parent()
                }
                return false
            }.map { row in
                let cells = try row.children().filter { ["th", "td"].contains($0.tagNameNormal()) }.map { cell in
                    TableCell(nodes: try children(of: cell),
                              isHeader: cell.tagNameNormal() == "th")
                }
                // CSS tr:nth-child(2n) counts within thead/tbody, not the whole table.
                return TableRow(cells: cells, shaded: try !row.elementSiblingIndex().isMultiple(of: 2))
            }
            return [.table(rows)]
        case "video", "audio":
            let fallback = element.children().filter { $0.tagNameNormal() == "source" }
            let candidates = try [element.attr("src")] + fallback.map { try $0.attr("src") }
            let kind: NativeMedia.Kind = tag == "video" ? .video : .audio
            if element.hasAttr("controls"),
               let url = candidates.compactMap(reference).first(where: { NativeMedia.candidate($0.pathExtension) == kind }) {
                return [.media(url, video: kind == .video, source: source)]
            }
            throw ProjectionError.unsupportedMarkup
        case "details":
            let summary = element.children().first { $0.tagNameNormal() == "summary" }
            let label = try summary?.text() ?? String(localized: "Details")
            let children = try element.getChildNodes().filter { $0 !== summary }
                .flatMap { try render($0, depth: depth + 1, mapText: mapText, mapElement: mapElement) }
            return [.details(label, children, open: element.hasAttr("open"))]
        case "a":
            let children = try children(of: element)
            guard let url = try reference(element.attr("href")),
                  url.scheme == nil || (["http", "https"].contains(url.scheme?.lowercased() ?? "")
                                        && url.host != nil) else { return children }
            return [.link(url, children, source: source)]
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let children = try children(of: element)
            return [.heading(Int(String(tag.suffix(1))) ?? 6, children)]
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
        case "p", "div":
            return [.paragraph(try children(of: element))]
        case "blockquote":
            return [.quote(try children(of: element))]
        case "span", "summary", "abbr", "time":
            return try children(of: element)
        case "br":
            return [.lineBreak]
        default:
            // A repaired HTML DOM is not the original MDX or unsupported markup.
            // Let the document projection retain the complete original fragment.
            throw ProjectionError.unsupportedMarkup
        }
    }

    /// Normalize only HTML text, preserving opaque Markdown AST children and preformatted blocks.
    /// A pending space is emitted only between actual inline content, not at block edges.
    private static func normalizeWhitespace(_ nodes: [Self]) -> [Self] {
        var hasContent = false
        var pending: Self?
        func reset() {
            hasContent = false
            pending = nil
        }
        func flush(into result: inout [Self]) {
            if let space = pending {
                result.append(space)
                pending = nil
            }
        }
        func isWhitespace(_ unit: UInt16) -> Bool {
            unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0C || unit == 0x0D
        }
        func textNodes(_ text: String, source: NSRange?) -> [Self] {
            let value = text as NSString
            var result: [Self] = []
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
                    if case .text(_, let previous?) = pending, let range,
                       NSMaxRange(previous) == range.location {
                        pending = .text(" ", source: NSUnionRange(previous, range))
                    } else if pending == nil {
                        pending = .text(" ", source: range)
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
                    flush(into: &result)
                    let range = NSRange(location: start, length: cursor - start)
                    result.append(.text(value.substring(with: range), source: original(range)))
                    hasContent = true
                }
            }
            return result
        }
        func walk(_ items: [Self]) -> [Self] {
            var result: [Self] = []
            for item in items {
                switch item {
                case .text(let text, let source):
                    result.append(contentsOf: textNodes(text, source: source))
                case .format(let children, let style):
                    let normalized = walk(children)
                    if !normalized.isEmpty { result.append(.format(normalized, style)) }
                case .link(let url, let children, let source):
                    let normalized = walk(children)
                    if !normalized.isEmpty { result.append(.link(url, normalized, source: source)) }
                case .inline:
                    flush(into: &result)
                    result.append(item)
                    hasContent = true
                case .paragraph(let children):
                    reset()
                    result.append(.paragraph(normalizeWhitespace(children)))
                case .quote(let children):
                    reset()
                    result.append(.quote(normalizeWhitespace(children)))
                case .heading(let level, let children):
                    reset()
                    result.append(.heading(level, normalizeWhitespace(children)))
                case .details(let label, let children, let open):
                    reset()
                    result.append(.details(label, normalizeWhitespace(children), open: open))
                case .list(let ordered, let start, let items):
                    reset()
                    result.append(.list(ordered: ordered, start: start, items: items.map(normalizeWhitespace)))
                case .table(let rows):
                    reset()
                    result.append(.table(rows.map { row in
                        TableRow(cells: row.cells.map { cell in
                            TableCell(nodes: normalizeWhitespace(cell.nodes), isHeader: cell.isHeader)
                        }, shaded: row.shaded)
                    }))
                case .lineBreak, .preformatted, .image, .svg, .media, .horizontalRule:
                    reset()
                    result.append(item)
                }
            }
            return result
        }
        return walk(nodes)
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
        return URL(string: encoded)
    }
}

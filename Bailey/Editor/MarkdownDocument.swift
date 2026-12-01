import Foundation
import Markdown
import cmark_gfm
import SwiftSoup
import Yams

/// An immutable, Sendable projection of swift-markdown's AST for the native SwiftUI reader.
nonisolated struct MarkdownDocument: Sendable {
    struct Block: Sendable {
        var anchor: String?
        let line: Int
        let content: MarkdownNativeBlock
        let sourceRanges: [NSRange]

        var sourceRange: NSRange? {
            guard let first = sourceRanges.first, let last = sourceRanges.last else { return nil }
            return NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        }
    }

    let warning: String?
    let blocks: [Block]
    let sourceIndex: MarkdownBlockIndex
    let navigationIndex: MarkdownNavigationIndex

    /// One immutable index of actual fragment destinations and disclosure ancestry.
    struct AnchorTarget: Sendable {
        struct Disclosure: Sendable {
            let identity: MarkdownHTML.DetailIdentity
            let initiallyOpen: Bool
        }

        let blockIndex: Int
        let source: NSRange?
        let sourceOffset: Int?
        let disclosures: [Disclosure]
    }

    let footnoteFragments: [MarkdownFootnoteAnchor: String]
    let headingOutline: [OutlineHeading]
    let headingNamesByOffset: [Int: String]
    let detailIdentities: Set<MarkdownHTML.DetailIdentity>

    private init(warning: String?, blocks input: [Block],
                 footnoteNames: [Int: MarkdownFootnoteName]) {
        var blocks = input
        var anchors: [Data: AnchorTarget] = [:]
        var headings: [OutlineHeading] = []
        var headingNames: [Int: String] = [:]
        var identities: Set<MarkdownHTML.DetailIdentity> = []
        var occupied = Set<Data>()
        var nextSuffix: [Data: Int] = [:]
        var disclosures: [AnchorTarget.Disclosure] = []
        var footnoteTargets: [(MarkdownFootnoteAnchor, AnchorTarget)] = []
        var blockIndex = 0
        var sourceLinks: [MarkdownSourceLink] = []
        var sourceCitations: [(MarkdownFootnoteAnchor, NSRange)] = []
        func record(_ destination: URL?, source: NSRange?) {
            guard let source, source.length > 0 else { return }
            sourceLinks.append(.init(range: source, action: destination.map(MarkdownNavigation.sourceURL)))
        }

        func register(_ name: String, source: NSRange?) {
            let key = Data(name.utf8)
            if anchors[key] == nil {
                anchors[key] = AnchorTarget(blockIndex: blockIndex, source: source,
                                             sourceOffset: source?.location ?? blocks[blockIndex].sourceRange?.location,
                                             disclosures: disclosures)
            }
        }
        func heading(_ level: Int, title: String, slugText: String,
                     source: NSRange?, root: Bool) {
            let initial = Self.headingSlug(slugText)
            let key = Data(initial.utf8)
            var candidate = initial
            if !occupied.insert(key).inserted {
                var suffix = nextSuffix[key, default: 1]
                repeat {
                    candidate = "\(initial)-\(suffix)"
                    suffix += 1
                } while !occupied.insert(Data(candidate.utf8)).inserted
                nextSuffix[key] = suffix
            }
            if root { blocks[blockIndex].anchor = candidate }
            guard let source else { return }
            let identity = HeadingIdentity(offset: source.location, anchor: candidate)
            headingNames[source.location] = candidate
            headings.append(OutlineHeading(blockIndex: blockIndex, level: level, title: title,
                                           anchor: candidate, identity: identity, isRoot: root))
            // The top-level heading is itself a lazy scroll row. Nested
            // headings use the exact mounted source geometry within that row.
            register(candidate, source: root ? nil : source)
        }
        func visitHTML(_ nodes: [MarkdownHTML]) {
            for node in nodes {
                switch node {
                case .details(let label, let children, let open, let identity):
                    identities.insert(identity)
                    visitHTML(label)
                    disclosures.append(.init(identity: identity, initiallyOpen: open))
                    visitHTML(children)
                    disclosures.removeLast()
                case .anchor(let name, let source):
                    register(name, source: source)
                case .heading(let level, let children, let source):
                    heading(level, title: MarkdownSelectionText.plainHTMLText(children),
                            slugText: MarkdownSelectionText.plainHTMLText(children, includeMedia: false),
                            source: source, root: false)
                    visitHTML(children)
                case .paragraph(let children), .preformatted(let children), .quote(let children),
                     .definition(let children, _), .format(let children, _):
                    visitHTML(children)
                case .link(let url, let children, let source):
                    record(url, source: source)
                    visitHTML(children)
                case .image(let image):
                    record(image.fallback, source: image.source)
                    for candidate in image.candidates { record(candidate.url, source: candidate.source) }
                case .media(let candidates, _, let source):
                    record(candidates.first, source: source)
                case .svg(_, _, let source):
                    record(nil, source: source)
                case .table(let caption, let rows):
                    visitHTML(caption)
                    for row in rows {
                        for cell in row.cells { visitHTML(cell.nodes) }
                    }
                case .list(_, _, let items):
                    for item in items { visitHTML(item) }
                case .inline(let children): visitInline(children)
                case .markdown(let block): visitBlock(block)
                default: break
                }
            }
        }
        func visitInline(_ nodes: [MarkdownInline]) {
            for node in nodes {
                switch node {
                case .strong(let children), .emphasis(let children), .strike(let children),
                     .format(_, let children):
                    visitInline(children)
                case .link(let destination, let children, let source):
                    record(MarkdownNavigation.documentURL(destination), source: source)
                    visitInline(children)
                case .image(let destination, _, let source):
                    record(MarkdownNavigation.documentURL(destination), source: source)
                case .math(_, _, let source):
                    record(nil, source: source)
                case .html(let children): visitHTML(children)
                case .footnote(let link, let source):
                    if let id = link.referenceAnchor, let source {
                        sourceCitations.append((link.target, source))
                        footnoteTargets.append((id, .init(blockIndex: blockIndex, source: source,
                                                         sourceOffset: source.location, disclosures: disclosures)))
                    }
                default: break
                }
            }
        }
        func visitBlock(_ block: MarkdownNativeBlock, root: Bool = false) {
            switch block {
            case .heading(let level, let children, let source):
                heading(level, title: Self.inlinePlainText(children),
                        slugText: Self.inlinePlainText(children, includeMedia: false),
                        source: source, root: root)
                visitInline(children)
            case .paragraph(let children):
                visitInline(children)
            case .image(let destination, _, let source):
                record(MarkdownNavigation.documentURL(destination), source: source)
            case .quote(let blocks), .alert(_, let blocks):
                for block in blocks { visitBlock(block) }
            case .list(_, _, let items):
                for item in items { for block in item.blocks { visitBlock(block) } }
            case .table(let head, let rows, _):
                for cell in head { visitInline(cell) }
                for row in rows { for cell in row { visitInline(cell) } }
            case .html(let children): visitHTML(children)
            case .mathBlock(_, let source): record(nil, source: source)
            default: break
            }
        }
        for index in blocks.indices {
            blockIndex = index
            let block = blocks[index]
            if let anchor = block.anchor { register(anchor, source: nil) }
            if let name = footnoteNames[index] {
                footnoteTargets.append((.definition(name), .init(blockIndex: index, source: nil,
                                                                 sourceOffset: block.sourceRange?.location, disclosures: [])))
            }
            visitBlock(block.content, root: true)
        }

        // Preserve authored fragments and every other footnote's base name.
        let reserved = Set(footnoteTargets.map { Data($0.0.fragmentBase.utf8) })
        var fragments: [MarkdownFootnoteAnchor: String] = [:]
        var footnoteSuffixes: [Data: Int] = [:]
        for (id, target) in footnoteTargets {
            let base = id.fragmentBase
            let key = Data(base.utf8)
            var name = base
            if anchors[key] != nil {
                var suffix = footnoteSuffixes[key, default: 1]
                repeat {
                    name = "\(base)-\(suffix)"
                    suffix += 1
                } while anchors[Data(name.utf8)] != nil || reserved.contains(Data(name.utf8))
                footnoteSuffixes[key] = suffix
            }
            anchors[Data(name.utf8)] = target
            fragments[id] = name
            if case .definition = id { blocks[target.blockIndex].anchor = name }
        }
        for (target, source) in sourceCitations {
            var components = URLComponents()
            components.fragment = fragments[target]
            record(components.url, source: source)
        }
        self.navigationIndex = MarkdownNavigationIndex(sourceLinks, anchors: anchors)
        self.footnoteFragments = fragments
        self.warning = warning
        self.blocks = blocks
        self.sourceIndex = MarkdownBlockIndex(blocks)
        self.headingOutline = headings
        self.headingNamesByOffset = headingNames
        self.detailIdentities = identities
    }

    private static func headingSlug(_ text: String) -> String {
        var slug = ""
        for scalar in text.lowercased().unicodeScalars {
            if scalar == " " {
                slug += "-"
            } else if scalar == "-" || scalar == "_" {
                slug.unicodeScalars.append(scalar)
            } else {
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .format:
                    slug.unicodeScalars.append(scalar)
                default: break
                }
            }
        }
        return slug
    }

    struct HeadingIdentity: Sendable, Hashable {
        let offset: Int
        let anchor: String

        func moved(by editing: NSRange, delta: Int) -> Self? {
            let oldEnd = NSMaxRange(editing) - delta
            if offset < editing.location { return self }
            if offset < oldEnd { return nil }
            return Self(offset: offset + delta, anchor: anchor)
        }
    }

    struct OutlineHeading: Sendable, Identifiable {
        let blockIndex: Int
        let level: Int
        let title: String
        let anchor: String
        let identity: HeadingIdentity
        let isRoot: Bool

        var id: HeadingIdentity { identity }
    }

    private var footnoteSectionStart: Int? {
        blocks.firstIndex { block in
            guard block.sourceRange == nil else { return false }
            if case .rule = block.content { return true }
            return false
        }
    }

    func collapsedAncestors(of blockIndex: Int, collapsed: Set<HeadingIdentity>) -> [HeadingIdentity] {
        if let start = footnoteSectionStart, blockIndex >= start { return [] }
        var ancestors: [OutlineHeading] = []
        for heading in headingOutline where heading.isRoot && heading.blockIndex < blockIndex {
            while let last = ancestors.last, last.level >= heading.level {
                ancestors.removeLast()
            }
            ancestors.append(heading)
        }
        return ancestors.compactMap { collapsed.contains($0.identity) ? $0.identity : nil }
    }

    func visibleBlockIndices(collapsed: Set<HeadingIdentity>) -> [Int] {
        guard !collapsed.isEmpty else { return Array(blocks.indices) }
        let headings = headingOutline.filter(\.isRoot)
        let notesStart = footnoteSectionStart
        var output: [Int] = []
        output.reserveCapacity(blocks.count)
        var headingIndex = 0
        var hiddenLevels: [Int] = []

        for index in blocks.indices {
            if index == notesStart { hiddenLevels.removeAll() }
            if headingIndex < headings.count, headings[headingIndex].blockIndex == index {
                let heading = headings[headingIndex]
                while let last = hiddenLevels.last, last >= heading.level {
                    hiddenLevels.removeLast()
                }
                if hiddenLevels.isEmpty { output.append(index) }
                if collapsed.contains(heading.identity) { hiddenLevels.append(heading.level) }
                headingIndex += 1
            } else if hiddenLevels.isEmpty {
                output.append(index)
            }
        }
        return output
    }

    static func supports(_ path: String) -> Bool {
        ["md", "markdown", "mdx"].contains((path as NSString).pathExtension.lowercased())
    }

    @concurrent static func parse(_ source: String) async throws -> Self {
        try Task.checkCancellation()
        let header = splitHeader(source)
        let originalSource = source as NSString
        let headerLineCount = source[..<header.body.startIndex].filter(\.isMarkdownLineEnding).count
        var original = String(header.body)
        original.makeContiguousUTF8()
        let coordinates = MarkdownOriginalCoordinates(
            body: original, headerUTF16: source[..<header.body.startIndex].utf16.count
        )
        let initial = MarkdownFootnotes.Parsed(original)
        let fences = MarkdownMath.fences(in: original, document: initial.document, coordinates: coordinates)
        let inputSource = fences?.rewrite.source ?? original
        func utf16Range(_ bytes: Range<Int>) -> NSRange? {
            if let fences { return fences.rewrite.originalBytes(for: bytes).flatMap(coordinates.utf16Range) }
            return coordinates.utf16Range(bytes)
        }
        func ownedRanges(_ bytes: Range<Int>, excluding holes: [Range<Int>]) -> [NSRange] {
            var low = 0
            var high = holes.count
            while low < high {
                let middle = low + (high - low) / 2
                if holes[middle].upperBound <= bytes.lowerBound { low = middle + 1 }
                else { high = middle }
            }
            var cursor = bytes.lowerBound
            var ranges: [NSRange] = []
            for hole in holes[low...] {
                if hole.lowerBound >= bytes.upperBound { break }
                if cursor < hole.lowerBound,
                   let source = utf16Range(cursor..<hole.lowerBound) { ranges.append(source) }
                cursor = max(cursor, hole.upperBound)
            }
            if cursor < bytes.upperBound,
               let source = utf16Range(cursor..<bytes.upperBound) { ranges.append(source) }
            return ranges
        }
        func projectBlocks(_ input: MarkdownFootnotes.Projection) throws -> MarkdownFootnotes.Projected {
            let protected = input.protected
            let document = input.document
            var candidates: [NSRange: MarkdownFootnoteName] = [:]
            func projectFootnote(_ reference: MarkdownFootnoteReference) -> MarkdownInline {
                guard let source = input.originalBytes(for: reference.bytes).flatMap(utf16Range)
                else { return .text(reference.literal) }
                candidates[source] = reference.name
                return .text(reference.literal, source: source)
            }
            let renderedCoordinates = protected.source == original ? coordinates
                : MarkdownOriginalCoordinates(body: protected.source, headerUTF16: 0)
            func originalBytes(_ rendered: Range<Int>) -> Range<Int>? {
                protected.rewrite.originalBytes(for: rendered).flatMap(input.originalBytes(for:))
            }
            func originalByteRange(_ rendered: Range<Int>) -> NSRange? {
                originalBytes(rendered).flatMap(utf16Range)
            }
            func originalRange(_ range: Markdown.SourceRange) -> NSRange? {
                renderedCoordinates.bytes(range).flatMap(originalByteRange)
            }
            func literalSource(_ range: Markdown.SourceRange) -> (String, NSRange)? {
                guard let original = originalRange(range) else { return nil }
                let literal = renderedCoordinates.inlineLiteral(
                    range, lines: input.parsed.inlineSourceLines,
                    remap: originalByteRange, originalSource: originalSource
                )
                return literal.map { ($0, original) }
            }
            func originalLine(_ range: Markdown.SourceRange?) -> Int {
                let line = range.flatMap(originalRange).map { coordinates.line(atUTF16Offset: $0.location) }
                    ?? range?.lowerBound.line ?? 1
                return line + headerLineCount
            }
            func htmlNodes(_ raw: String, positions: MarkdownHTMLByteMapping?,
                           opaqueBlocks: [Int: [MarkdownHTML]] = [:]) -> MarkdownHTML.Projection? {
                MarkdownHTML.parse(raw, mapText: positions.map { positions in
                    { text, bytes in
                        guard let bytes else { return [.text(text)] }
                        return positions.textNodes(text, bytes: bytes, remap: originalByteRange)
                    }
                }, mapElement: positions.map { positions in
                    { bytes in positions.sourceBytes(bytes).flatMap(originalByteRange) }
                }, opaqueBlocks: opaqueBlocks)
            }
            func projectHTML(_ node: Markdown.HTMLBlock) -> (content: MarkdownNativeBlock?, hasOpenContainers: Bool) {
                let raw = node.rawHTML
                let positions = node.range.flatMap { renderedCoordinates.htmlByteMapping(raw, at: $0) }
                guard let projection = htmlNodes(raw, positions: positions) else {
                    let source = node.range.flatMap(originalRange)
                    return (.rawHTML(source.map { originalSource.substring(with: $0) } ?? raw, source: source), false)
                }
                let nodes = projection.nodes
                return (MarkdownHTML.groupedForPresentation(nodes).isEmpty ? nil : .html(nodes), projection.hasOpenContainers)
            }
            func projectText(_ node: Markdown.Text) -> [MarkdownInline] {
                let value = node.string
                let rawBytes = protected.source.utf8
                guard let span = node.range.flatMap(renderedCoordinates.bytes) else {
                    return protected.inlines(value, projectFootnote: projectFootnote)
                }
                let start = rawBytes.index(rawBytes.startIndex, offsetBy: span.lowerBound)
                let end = rawBytes.index(start, offsetBy: span.count)
                let raw = rawBytes[start..<end]
                let normalized: MarkdownSourceRewrite?
                if value.utf8.elementsEqual(raw) {
                    normalized = nil
                } else {
                    let rewrite = MarkdownSourceRewrite.normalizingInlineText(String(decoding: raw, as: UTF8.self))
                    guard rewrite.source.utf8.elementsEqual(value.utf8) else {
                        return protected.inlines(value, projectFootnote: projectFootnote)
                    }
                    normalized = rewrite
                }
                let bytes = value.utf8
                return protected.inlines(value, projectText: { part in
                    let from = bytes.distance(from: bytes.startIndex, to: part.startIndex)
                    let display = from..<(from + part.utf8.count)
                    if let normalized {
                        return normalized.segments(in: display).map { segment in
                            let start = bytes.index(part.startIndex, offsetBy: segment.lowerBound - from)
                            let end = bytes.index(start, offsetBy: segment.count)
                            let source = normalized.originalBytes(for: segment).flatMap {
                                originalByteRange((span.lowerBound + $0.lowerBound)..<(span.lowerBound + $0.upperBound))
                            }
                            return .text(String(decoding: bytes[start..<end], as: UTF8.self), source: source)
                        }
                    }
                    return [.text(String(part), source: originalByteRange(
                        (span.lowerBound + display.lowerBound)..<(span.lowerBound + display.upperBound)
                    ))]
                }, tokenSource: { token in
                    let lower = bytes.distance(from: bytes.startIndex, to: token.lowerBound)
                    let upper = bytes.distance(from: bytes.startIndex, to: token.upperBound)
                    let displayed = lower..<upper
                    let source = normalized?.originalBytes(for: displayed) ?? (normalized == nil ? displayed : nil)
                    return source.flatMap {
                        originalByteRange((span.lowerBound + $0.lowerBound)..<(span.lowerBound + $0.upperBound))
                    }
                }, projectFootnote: projectFootnote)
            }
            func projectCode(_ node: Markdown.InlineCode) -> [MarkdownInline] {
                let fallback: [MarkdownInline] = [.code(node.code)]
                guard let span = node.range.flatMap(renderedCoordinates.bytes) else { return fallback }
                let bytes = protected.source.utf8
                let start = bytes.index(bytes.startIndex, offsetBy: span.lowerBound)
                let end = bytes.index(start, offsetBy: span.count)
                let raw = bytes[start..<end]
                let fence = raw.prefix(while: { $0 == 0x60 }).count
                guard fence > 0, raw.count >= fence * 2,
                      raw.suffix(fence).allSatisfy({ $0 == 0x60 }) else { return fallback }

                let inner = String(decoding: raw.dropFirst(fence).dropLast(fence), as: UTF8.self)
                let innerBytes = Array(inner.utf8)
                var edits: [MarkdownSourceRewrite.Replacement] = []
                var cursor = 0
                while cursor < innerBytes.count {
                    let size: Int
                    if innerBytes[cursor] == 13 {
                        size = cursor + 1 < innerBytes.count && innerBytes[cursor + 1] == 10 ? 2 : 1
                    } else if innerBytes[cursor] == 10 {
                        size = 1
                    } else {
                        cursor += 1
                        continue
                    }
                    edits.append(.init(bytes: cursor..<(cursor + size), text: " "))
                    cursor += size
                }
                let rewrite = MarkdownSourceRewrite(inner, replacing: edits)
                let normalized = rewrite.source
                let trimmed = normalized.first == " " && normalized.last == " "
                    && normalized.contains(where: { $0 != " " })
                let lower = trimmed ? 1 : 0
                let upper = normalized.utf8.count - (trimmed ? 1 : 0)
                guard lower <= upper else { return fallback }
                let rewrittenBytes = Array(normalized.utf8)
                guard String(decoding: rewrittenBytes[lower..<upper], as: UTF8.self) == node.code
                else { return fallback }

                var mapped: [MarkdownInline] = []
                for segment in rewrite.segments(in: lower..<upper) where !segment.isEmpty {
                    guard let original = rewrite.originalBytes(for: segment) else { return fallback }
                    let offset = span.lowerBound + fence
                    let originalSpan = (offset + original.lowerBound)..<(offset + original.upperBound)
                    mapped.append(.code(String(decoding: rewrittenBytes[segment], as: UTF8.self),
                                        source: originalByteRange(originalSpan)))
                }
                return mapped.isEmpty ? fallback : mapped
            }
            func projectBlockCode(_ node: Markdown.CodeBlock) -> MarkdownNativeBlock {
                guard let bytes = node.range.flatMap(renderedCoordinates.bytes) else {
                    return .code(node.code, language: node.language, sourceRuns: [])
                }
                let rawBytes = protected.source.utf8
                let start = rawBytes.index(rawBytes.startIndex, offsetBy: bytes.lowerBound)
                let end = rawBytes.index(start, offsetBy: bytes.count)
                let raw = String(decoding: rawBytes[start..<end], as: UTF8.self)
                let runs = MarkdownCodeSourceMapping.runs(
                    raw: raw, displayed: node.code, renderedStart: bytes.lowerBound,
                    remap: originalByteRange
                )
                return .code(node.code, language: node.language, sourceRuns: runs)
            }

            func projectSiblings(_ children: Markdown.MarkupChildren, allowsAlert: Bool = false)
                -> [(content: MarkdownNativeBlock, range: Markdown.SourceRange?)] {
                let nodes = Array(children)
                var fragments: [String?]?
                func projectOne(_ node: any Markdown.Markup) -> MarkdownNativeBlock? {
                    project(node, projectText: projectText, projectCode: projectCode,
                            markupRange: { $0.range.flatMap(originalRange) }, originalSource: originalSource,
                            literalSource: literalSource,
                            projectBlockCode: projectBlockCode, markupLine: { originalLine($0.range) },
                            projectChildren: { projectSiblings($0).map(\.content) },
                            allowsAlert: allowsAlert)
                }
                func continuedContainer(_ indices: Range<Int>) -> MarkdownNativeBlock? {
                    var fragment = ""
                    var runs: [MarkdownHTMLByteMapping.Run] = []
                    var opaque: [Int: [MarkdownHTML]] = [:]
                    for index in indices {
                        guard !Task.isCancelled, let range = nodes[index].range,
                              let bytes = renderedCoordinates.bytes(range) else { return nil }
                        let offset = fragment.utf8.count
                        let raw = (nodes[index] as? Markdown.HTMLBlock)?.rawHTML
                        let part = MarkdownHTML.blockFragment(raw)
                        let mappedLength: Int
                        if let raw {
                            guard let mapping = renderedCoordinates.htmlByteMapping(raw, at: range) else { return nil }
                            runs += mapping.runs.map {
                                .init(rendered: (offset + $0.rendered.lowerBound)..<(offset + $0.rendered.upperBound),
                                      source: $0.source)
                            }
                            mappedLength = raw.utf8.count
                        } else {
                            opaque[offset] = projectOne(nodes[index]).map { [.markdown($0)] } ?? []
                            mappedLength = part.utf8.count - 1
                        }
                        // The generated separator has no displayed source glyph.
                        if mappedLength < part.utf8.count {
                            runs.append(.init(rendered: (offset + mappedLength)..<(offset + part.utf8.count),
                                              source: bytes.upperBound..<bytes.upperBound))
                        }
                        fragment += part
                    }
                    guard let projection = htmlNodes(fragment, positions: .init(runs: runs), opaqueBlocks: opaque),
                          !projection.hasOpenContainers else { return nil }
                    return .html(projection.nodes)
                }
                var projected: [(content: MarkdownNativeBlock, range: Markdown.SourceRange?)] = []
                var index = 0
                while index < nodes.count, !Task.isCancelled {
                    if let html = nodes[index] as? Markdown.HTMLBlock {
                        let projection = projectHTML(html)
                        if projection.hasOpenContainers {
                            if fragments == nil { fragments = nodes.map { ($0 as? Markdown.HTMLBlock)?.rawHTML } }
                            if let count = fragments.flatMap({ MarkdownHTML.continuedContainerCount($0[index...]) }),
                               let first = html.range, let last = nodes[index + count - 1].range,
                               let content = continuedContainer(index..<(index + count)) {
                                projected.append((content, first.lowerBound..<last.upperBound))
                                index += count
                                continue
                            }
                        }
                        if let content = projection.content { projected.append((content, html.range)) }
                    } else if let content = projectOne(nodes[index]) {
                        projected.append((content, nodes[index].range))
                    }
                    index += 1
                }
                return projected
            }

            let blocks = try projectSiblings(document.children, allowsAlert: true).map { entry -> Block in
                try Task.checkCancellation()
                let bytes = entry.range.flatMap(renderedCoordinates.bytes).flatMap(originalBytes)
                return Block(anchor: nil, line: originalLine(entry.range), content: entry.content,
                             sourceRanges: bytes.map { ownedRanges($0, excluding: input.excluded) } ?? [])
            }
            return .init(blocks: blocks, candidates: candidates)
        }
        let document = fences?.parsed ?? initial
        let footnotes = try MarkdownFootnotes.resolve(source: inputSource, document: document, project: projectBlocks)
        var blocks = header.block.map { [$0] } ?? []
        blocks.append(contentsOf: footnotes.body)
        try Task.checkCancellation()
        let notes = footnotes.notes
        var footnoteNames: [Int: MarkdownFootnoteName] = [:]
        if let first = notes.first {
            blocks.append(Block(anchor: nil, line: first.note.line + headerLineCount,
                                content: .rule, sourceRanges: []))
        }
        for (number, note, projectedBlocks) in notes {
            try Task.checkCancellation()
            var content = projectedBlocks.map(\.content)
            if let count = footnotes.referenceCounts[note.name], count > 0 {
                let back: [MarkdownInline] = (1...count).flatMap {
                    [.text(" "), .footnote(.backlink(name: note.name, occurrence: $0), source: nil)]
                }
                if case let .paragraph(inlines)? = content.last {
                    content[content.count - 1] = .paragraph(inlines + back)
                } else {
                    content.append(.paragraph(back))
                }
            }
            footnoteNames[blocks.count] = note.name
            blocks.append(Block(anchor: nil,
                                line: note.line + headerLineCount,
                                content: .list(ordered: true, start: number,
                                               items: [.init(checked: nil, blocks: content)]),
                                sourceRanges: ownedRanges(note.bytes, excluding: note.excluded)))
        }
        return Self(warning: header.warning, blocks: blocks, footnoteNames: footnoteNames)
    }

    private typealias TextProjection = (Markdown.Text) -> [MarkdownInline]
    private typealias CodeProjection = (Markdown.InlineCode) -> [MarkdownInline]
    private typealias MarkupRangeProjection = (any Markdown.Markup) -> NSRange?
    private typealias LiteralProjection = (Markdown.SourceRange) -> (String, NSRange)?
    private typealias BlockCodeProjection = (Markdown.CodeBlock) -> MarkdownNativeBlock

    private static func project(_ node: any Markdown.Markup,
                                projectText: TextProjection,
                                projectCode: CodeProjection,
                                markupRange: MarkupRangeProjection,
                                originalSource: NSString,
                                literalSource: @escaping LiteralProjection,
                                projectBlockCode: BlockCodeProjection,
                                markupLine: (any Markdown.Markup) -> Int,
                                projectChildren: (Markdown.MarkupChildren) -> [MarkdownNativeBlock],
                                allowsAlert: Bool = false) -> MarkdownNativeBlock? {
        if let heading = node as? Markdown.Heading {
            return .heading(heading.level, projectInline(
                heading.children, projectText: projectText, projectCode: projectCode,
                markupRange: markupRange, originalSource: originalSource, literalSource: literalSource
            ), source: markupRange(heading))
        }
        if let paragraph = node as? Markdown.Paragraph {
            let inline = projectInline(
                paragraph.children, projectText: projectText, projectCode: projectCode,
                markupRange: markupRange, originalSource: originalSource, literalSource: literalSource
            )
            if inline.count == 1, case let .math(latex, display: true, source: source) = inline[0] {
                return .mathBlock(latex, source: source)
            }
            if inline.count == 1, case let .image(source, alt, range) = inline[0] {
                return .image(source, alt, source: range)
            }
            if inline.count == 1, case let .html(nodes) = inline[0] {
                return .html(nodes)
            }
            return inline.isEmpty ? nil : .paragraph(inline)
        }
        if let quote = node as? Markdown.BlockQuote {
            let blocks = projectChildren(quote.children)
            guard allowsAlert,
                  let opening = quote.child(at: 0) as? Markdown.Paragraph,
                  opening.childCount == 1 || opening.child(at: 1) is Markdown.SoftBreak
                      || opening.child(at: 1) is Markdown.LineBreak,
                  case .paragraph(let contents) = blocks.first,
                  case .text(let marker, let source?) = contents.first,
                  source.length == marker.utf16.count,
                  let alert = MarkdownAlert(rawValue: marker)
            else { return .quote(blocks) }
            let openingBody = Array(contents.dropFirst(2))
            let body = openingBody.isEmpty ? [] : [MarkdownNativeBlock.paragraph(openingBody)]
            return .alert(alert, body + blocks.dropFirst())
        }
        if let list = node as? Markdown.UnorderedList {
            return .list(ordered: false, start: 1,
                         items: projectItems(list.children, projectChildren: projectChildren))
        }
        if let list = node as? Markdown.OrderedList {
            return .list(ordered: true, start: Int(clamping: list.startIndex),
                         items: projectItems(list.children, projectChildren: projectChildren))
        }
        if let table = node as? Markdown.Table {
            func projectCell(_ cell: Markdown.Table.Cell) -> [MarkdownInline] {
                // The locked Swift parser clears ^ in its non-GFM rowspan extension.
                if cell.rowspan == 0, cell.childCount == 0,
                   let source = markupRange(cell),
                   originalSource.substring(with: source).trimmingCharacters(in: .whitespaces) == "^" {
                    return [.text("^", source: originalSource.range(of: "^", options: [], range: source))]
                }
                return projectInline(cell.children, projectText: projectText,
                                     projectCode: projectCode, markupRange: markupRange,
                                     originalSource: originalSource, literalSource: literalSource)
            }
            let head = table.head.children.compactMap { $0 as? Markdown.Table.Cell }.map(projectCell)
            var rows: [[[MarkdownInline]]] = []
            for row in table.body.rows {
                rows.append(row.children.compactMap { $0 as? Markdown.Table.Cell }.map(projectCell))
            }
            let alignments: [MarkdownColumnAlignment] = table.columnAlignments.map {
                switch $0 {
                case .center: .center
                case .right: .trailing
                default: .leading
                }
            }
            return .table(head: head, rows: rows, alignments: alignments)
        }
        if let code = node as? Markdown.CodeBlock {
            switch code.language?.lowercased() {
            case "mermaid": return .mermaid(source: code.code, line: markupLine(code), range: markupRange(code))
            case "math": return .mathBlock(code.code.trimmingCharacters(in: .whitespacesAndNewlines), source: markupRange(code))
            default: return projectBlockCode(code)
            }
        }
        if node is Markdown.ThematicBreak { return .rule }
        // Unsupported extensions stay visible as source rather than silently disappearing.
        let source = markupRange(node)
        return .rawHTML(source.map { originalSource.substring(with: $0) } ?? node.format(), source: source)
    }

    private static func projectItems(_ nodes: Markdown.MarkupChildren,
                                     projectChildren: (Markdown.MarkupChildren) -> [MarkdownNativeBlock]) -> [MarkdownListItem] {
        nodes.compactMap { $0 as? Markdown.ListItem }.map { item in
            var blocks = projectChildren(item.children)
            let checked: Bool?
            switch item.checkbox {
            case .checked: checked = true
            case .unchecked: checked = false
            case nil: checked = recoverTaskMarker(in: &blocks)
            }
            return MarkdownListItem(checked: checked, blocks: blocks)
        }
    }

    private static func recoverTaskMarker(in blocks: inout [MarkdownNativeBlock]) -> Bool? {
        guard case .paragraph(var inline) = blocks.first,
              case .text(let value, let source?) = inline.first,
              source.length == value.utf16.count,
              value.first == "[", value.dropFirst(2).first == "]",
              let mark = value.dropFirst().first,
              mark == "x" || mark == "X" || mark.isWhitespace else { return nil }
        let afterMarker = value.dropFirst(3)
        guard afterMarker.first?.isWhitespace == true else { return nil }
        let label = afterMarker.drop(while: \.isWhitespace)
        if label.isEmpty {
            inline.removeFirst()
        } else {
            let length = label.utf16.count
            inline[0] = .text(String(label), source: NSRange(location: NSMaxRange(source) - length, length: length))
        }
        blocks[0] = .paragraph(inline)
        return !mark.isWhitespace
    }

    private static func projectInline(_ nodes: Markdown.MarkupChildren,
                                      projectText: TextProjection,
                                      projectCode: CodeProjection,
                                      markupRange: MarkupRangeProjection,
                                      originalSource: NSString, literalSource: @escaping LiteralProjection) -> [MarkdownInline] {
        func projectNode(_ node: any Markdown.Markup) -> [MarkdownInline] {
            if let text = node as? Markdown.Text {
                return projectText(text)
            }
            if let code = node as? Markdown.InlineCode { return projectCode(code) }
            if let emphasized = node as? Markdown.Emphasis {
                return [.emphasis(projectInline(emphasized.children, projectText: projectText,
                                                projectCode: projectCode, markupRange: markupRange, originalSource: originalSource, literalSource: literalSource))]
            }
            if let strong = node as? Markdown.Strong {
                return [.strong(projectInline(strong.children, projectText: projectText,
                                              projectCode: projectCode, markupRange: markupRange, originalSource: originalSource, literalSource: literalSource))]
            }
            if let strike = node as? Markdown.Strikethrough {
                return [.strike(projectInline(strike.children, projectText: projectText,
                                              projectCode: projectCode, markupRange: markupRange, originalSource: originalSource, literalSource: literalSource))]
            }
            if let link = node as? Markdown.Link {
                let range = markupRange(link)
                let children = projectInline(link.children, projectText: projectText,
                                             projectCode: projectCode, markupRange: markupRange,
                                             originalSource: originalSource, literalSource: literalSource)
                guard let destination = link.destination, let url = MarkdownNavigation.documentURL(destination),
                      MarkdownInline.isNavigable(url) else { return children }
                return [.link(destination, children, source: range)]
            }
            if let image = node as? Markdown.Image {
                let alt = inlinePlainText(projectInline(image.children, projectText: projectText,
                                                        projectCode: projectCode, markupRange: markupRange,
                                                        originalSource: originalSource, literalSource: literalSource))
                return [.image(image.source ?? "", alt, source: markupRange(image))]
            }
            if node is Markdown.LineBreak { return [.lineBreak] }
            if node is Markdown.SoftBreak { return [.text(" ")] }
            let range = markupRange(node)
            return [.text(range.map { originalSource.substring(with: $0) } ?? node.format(), source: range)]
        }

        // SwiftSoup interprets actual HTML tokens once. Markdown AST children
        // remain opaque values, addressed by their synthetic fragment byte
        // positions rather than serialized Markdown or guessed source text.
        var result: [MarkdownInline] = []
        var fragment: String?
        var byteOffset = 0
        var opaque: [Int: [MarkdownInline]] = [:]
        var tagRanges: [Int: NSRange] = [:]
        var tagStarts: [Int: Markdown.SourceLocation] = [:]
        var tagEnds: [Int: Markdown.SourceLocation] = [:]
        func appendOpaque(_ values: [MarkdownInline]) {
            guard !values.isEmpty else { return }
            opaque[byteOffset] = values
            fragment?.append("x")
            byteOffset += 1
        }
        for node in nodes {
            if let html = node as? Markdown.InlineHTML {
                if fragment == nil {
                    fragment = ""
                    appendOpaque(result)
                }
                let raw = html.rawHTML
                let range = markupRange(html)
                tagRanges[byteOffset] = range
                tagStarts[byteOffset] = html.range?.lowerBound
                fragment?.append(raw)
                byteOffset += raw.utf8.count
                tagEnds[byteOffset] = html.range?.upperBound
                if !raw.hasPrefix("<!--") {
                    result.append(.text(raw, source: markupRange(html)))
                }
            } else {
                let values = projectNode(node)
                if fragment != nil { appendOpaque(values) }
                result.append(contentsOf: values)
            }
        }
        guard let fragment else { return result }
        return MarkdownHTML.parseInline(fragment, opaque: opaque, tagRanges: tagRanges,
                                        mapLiteralElement: { bytes in
            guard let start = tagStarts[bytes.lowerBound], let end = tagEnds[bytes.upperBound],
                  start < end else { return nil }
            return literalSource(start..<end)
        }) ?? result
    }

    private static func inlinePlainText(_ inline: [MarkdownInline], includeMedia: Bool = true) -> String {
        inline.map { node in
            switch node {
            case .text(let source, _), .code(let source, _): source
            case .strong(let children), .emphasis(let children), .strike(let children),
                 .format(_, let children), .link(_, let children, _):
                inlinePlainText(children, includeMedia: includeMedia)
            case .html(let nodes): MarkdownSelectionText.plainHTMLText(nodes, includeMedia: includeMedia)
            case .footnote(let link, _): link.label
            case .image(_, let alt, _): includeMedia ? alt : ""
            case .lineBreak: "\n"
            case .math(let latex, let display, _): display ? "$$\(latex)$$" : "$\(latex)$"
            }
        }.joined()
    }

    private static func splitHeader(_ source: String)
        -> (body: Substring, block: Block?, warning: String?) {
        let content = source.first == "\u{FEFF}" ? source.dropFirst() : source[...]
        guard let firstLineEnd = content.firstIndex(where: \.isMarkdownLineEnding),
              content[..<firstLineEnd] == "---"
        else { return (content, nil, nil) }
        let yamlStart = content.index(after: firstLineEnd)
        var cursor = yamlStart
        while cursor < content.endIndex {
            let newline = content[cursor...].firstIndex(where: \.isMarkdownLineEnding)
            let lineEnd = newline ?? content.endIndex
            let line = content[cursor..<lineEnd]
            if line == "---" {
                let bodyStart = newline.map { content.index(after: $0) } ?? content.endIndex
                let body = content[bodyStart...]
                let yaml = content[yamlStart..<cursor]
                guard yaml.utf8.count <= 64 << 10 else {
                    return (content, nil, "Front matter is too large to preview.")
                }
                do {
                    guard let node = try Yams.compose(yaml: String(yaml)) else {
                        return (yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? body : content, nil, nil)
                    }
                    guard let mapping = node.mapping else {
                        return (content, nil, "Front matter must be a YAML mapping.")
                    }
                    var budget = 64 << 10
                    try limitMetadata(node, budget: &budget)
                    guard !mapping.isEmpty else { return (body, nil, nil) }
                    return (body, frontMatterBlock(node, yaml: yaml, source: source), nil)
                } catch WorkspaceError.tooLarge {
                    return (content, nil, "Front matter is too complex to preview.")
                } catch {
                    return (content, nil, "Invalid YAML front matter.")
                }
            }
            guard let newline else { break }
            cursor = content.index(after: newline)
        }
        return (content, nil, "Unclosed YAML front matter.")
    }

    private static func frontMatterBlock(_ root: Yams.Node, yaml: Substring, source: String) -> Block {
        let start = source[..<yaml.startIndex].utf16.count
        let end = start + yaml.utf16.count
        var offsets = [[start]]
        var offset = start
        for character in yaml {
            if character.isNewline {
                offset += character.utf16.count
                offsets.append([offset])
            } else {
                for scalar in character.unicodeScalars {
                    offset += scalar.utf16.count
                    offsets[offsets.count - 1].append(offset)
                }
            }
        }
        func position(_ node: Yams.Node) -> Int? {
            guard let mark = node.mark, offsets.indices.contains(mark.line - 1),
                  offsets[mark.line - 1].indices.contains(mark.column - 1) else { return nil }
            return offsets[mark.line - 1][mark.column - 1]
        }
        var positions: Set<Int> = [end]
        var terminalPositions = Set<Int>()
        var hasAlias = false
        func collect(_ node: Yams.Node) {
            if let offset = position(node) {
                positions.insert(offset)
                let terminal: Bool
                switch node {
                case .scalar(let value): terminal = !value.string.isEmpty
                case .alias: terminal = true
                case .mapping(let children): terminal = children.isEmpty
                case .sequence(let children): terminal = children.isEmpty
                }
                if terminal, !terminalPositions.insert(offset).inserted { hasAlias = true }
            }
            switch node {
            case .sequence(let children): children.forEach(collect)
            case .mapping(let pairs):
                for (key, value) in pairs { collect(key); collect(value) }
            case .alias: hasAlias = true
            case .scalar: break
            }
        }
        collect(root)
        let ordered = positions.sorted()
        let original = source as NSString
        let ranges = Dictionary(uniqueKeysWithValues: zip(ordered, ordered.dropFirst()).map { lower, upper in
            var end = upper
            while end > lower, let scalar = UnicodeScalar(original.character(at: end - 1)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) { end -= 1 }
            return (lower, NSRange(location: lower, length: end - lower))
        })
        func html(_ node: Yams.Node) -> [MarkdownHTML] {
            let range = position(node).flatMap { ranges[$0] }
            switch node {
            case .scalar(let value):
                guard !value.string.isEmpty else { return [.text("")] }
                if value.style == .plain, let offset = position(node), let range {
                    let exact = NSRange(location: offset, length: value.string.utf16.count)
                    if NSMaxRange(exact) <= NSMaxRange(range),
                       original.substring(with: exact).utf16.elementsEqual(value.string.utf16) {
                        return [.text(value.string, source: exact)]
                    }
                }
                return [.text(value.string, source: range)]
            case .sequence(let children):
                return children.isEmpty ? [.text("[]", source: range)]
                    : [.list(ordered: false, start: 1, items: children.map(html))]
            case .mapping(let pairs):
                guard !pairs.isEmpty else { return [.text("{}", source: range)] }
                return [.table(caption: [], rows: pairs.enumerated().map { row, pair in
                    .init(cells: [
                        .init(nodes: html(pair.key), isHeader: true, columns: 0..<1, rowSpan: 1, alignment: .leading),
                        .init(nodes: html(pair.value), isHeader: false, columns: 1..<2, rowSpan: 1, alignment: .leading)
                    ], shaded: !row.isMultiple(of: 2))
                })]
            case .alias(let alias): return [.text("*" + alias.anchor.rawValue, source: range)]
            }
        }
        let range = NSRange(location: start, length: end - start)
        // Yams resolves aliases to the anchor's original mark. Keep such YAML
        // visible as source rather than publishing false click/find coordinates.
        let content: MarkdownNativeBlock = hasAlias ? .rawHTML(String(yaml), source: range) : .html(html(root))
        return Block(anchor: nil, line: 2, content: content, sourceRanges: [range])
    }

    private static func limitMetadata(_ node: Yams.Node, budget: inout Int, depth: Int = 0) throws {
        budget -= 8
        guard budget >= 0, depth < 32 else { throw WorkspaceError.tooLarge }
        switch node {
        case .scalar(let scalar):
            budget -= scalar.string.utf8.count
            guard budget >= 0 else { throw WorkspaceError.tooLarge }
        case .sequence(let sequence):
            for child in sequence { try limitMetadata(child, budget: &budget, depth: depth + 1) }
        case .mapping(let mapping):
            for (key, value) in mapping {
                try limitMetadata(key, budget: &budget, depth: depth + 1)
                try limitMetadata(value, budget: &budget, depth: depth + 1)
            }
        case .alias: break
        }
    }
}

/// A sorted, compact lookup over the original source ranges of rendered blocks.
/// The extra footnote views can appear in a different order than their source.
nonisolated struct MarkdownBlockIndex: Sendable {
    private struct Entry: Sendable {
        let range: NSRange
        let index: Int
    }
    private let entries: [Entry]

    init(_ blocks: [MarkdownDocument.Block]) {
        entries = blocks.enumerated().flatMap { index, block in
            block.sourceRanges.map { Entry(range: $0, index: index) }
        }.sorted { $0.range.location < $1.range.location }
    }

    func block(atUTF16Offset offset: Int) -> Int? {
        entry(atUTF16Offset: offset)?.index
    }

    func block(containing range: NSRange) -> Int? {
        guard range.length > 0, let entry = entry(atUTF16Offset: range.location),
              range.location >= entry.range.location,
              NSMaxRange(range) <= NSMaxRange(entry.range) else { return nil }
        return entry.index
    }

    private func entry(atUTF16Offset offset: Int) -> Entry? {
        guard !entries.isEmpty else { return nil }
        var lower = 0
        var upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if entries[middle].range.location <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return entries[max(0, lower - 1)]
    }
}

nonisolated struct MarkdownSourceRewrite {
    struct Replacement {
        let bytes: Range<Int>
        let text: String
    }

    private struct Edit {
        let original: Range<Int>
        let rewritten: Range<Int>
    }

    let source: String
    private let edits: [Edit]

    static func normalizingInlineText(_ source: String) -> Self {
        let bytes = Array(source.utf8)
        var edits: [Replacement] = []
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 92, index + 1 < bytes.count {
                let next = bytes[index + 1]
                if (33...47).contains(next) || (58...64).contains(next)
                    || (91...96).contains(next) || (123...126).contains(next) {
                    edits.append(.init(bytes: index..<(index + 2),
                                       text: String(decoding: [next], as: UTF8.self)))
                    index += 2
                    continue
                }
            } else if byte == 38, index + 1 < bytes.count,
                      let semicolon = bytes[(index + 1)..<min(index + 34, bytes.count)].firstIndex(of: 59) {
                let range = index..<(semicolon + 1)
                if bytes[(index + 1)..<semicolon].allSatisfy({
                    $0 == 35 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                }) {
                    let reference = String(decoding: bytes[range], as: UTF8.self)
                    if let value = try? Entities.unescape(string: reference, strict: true),
                       value != reference {
                        edits.append(.init(bytes: range, text: value))
                        index = range.upperBound
                        continue
                    }
                }
            }
            index += 1
        }
        return Self(source, replacing: edits)
    }

    init(_ source: String, replacing replacements: [Replacement] = []) {
        guard !replacements.isEmpty else {
            self.source = source
            edits = []
            return
        }
        let bytes = Array(source.utf8)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        var edits: [Edit] = []
        var cursor = 0
        for replacement in replacements {
            let range = replacement.bytes
            guard range.lowerBound >= cursor, range.upperBound <= bytes.count else { continue }
            result.append(contentsOf: bytes[cursor..<range.lowerBound])
            let start = result.count
            result.append(contentsOf: replacement.text.utf8)
            edits.append(Edit(original: range, rewritten: start..<result.count))
            cursor = range.upperBound
        }
        result.append(contentsOf: bytes[cursor...])
        self.source = String(decoding: result, as: UTF8.self)
        self.edits = edits
    }

    func originalBytes(for rewritten: Range<Int>) -> Range<Int>? {
        guard rewritten.lowerBound >= 0, rewritten.upperBound <= source.utf8.count else { return nil }
        let start = originalBoundary(rewritten.lowerBound, leading: true)
        guard !rewritten.isEmpty else { return start..<start }
        let end = originalBoundary(rewritten.upperBound, leading: false)
        return start..<end
    }

    private func originalBoundary(_ offset: Int, leading: Bool) -> Int {
        let upper = firstEdit(after: offset, includingSameStart: leading)
        guard upper > 0 else { return offset }
        let edit = edits[upper - 1]
        if offset < edit.rewritten.upperBound {
            return leading ? edit.original.lowerBound : edit.original.upperBound
        }
        return edit.original.upperBound + (offset - edit.rewritten.upperBound)
    }

    func segments(in range: Range<Int>) -> [Range<Int>] {
        let start = max(0, firstEdit(after: range.lowerBound, includingSameStart: true) - 1)
        var segments: [Range<Int>] = []
        var cursor = range.lowerBound
        for edit in edits[start...] {
            if edit.rewritten.lowerBound >= range.upperBound { break }
            for boundary in [edit.rewritten.lowerBound, edit.rewritten.upperBound] {
                guard boundary > cursor, boundary < range.upperBound else { continue }
                segments.append(cursor..<boundary)
                cursor = boundary
            }
        }
        segments.append(cursor..<range.upperBound)
        return segments
    }

    private func firstEdit(after offset: Int, includingSameStart: Bool) -> Int {
        var lower = 0
        var upper = edits.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let start = edits[middle].rewritten.lowerBound
            if start < offset || (includingSameStart && start == offset) { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }
}

/// Converts cmark's 1-based UTF-8 byte columns into TextKit's original UTF-16
/// offsets. Line breaks (including CRLF) are measured in the unmodified source.
nonisolated struct MarkdownOriginalCoordinates {
    private struct Checkpoint {
        let byte: Int
        let utf16: Int
    }

    private let body: String
    private let headerUTF16: Int
    private let lineStarts: [String.Index]
    private let lineUTF16Starts: [Int]
    // Sparse scalar-boundary checkpoints also cover single enormous lines.
    // A full byte-to-UTF16 array would multiply the document's memory use.
    private let checkpoints: [Checkpoint]

    init(body: String, headerUTF16: Int) {
        self.body = body
        self.headerUTF16 = headerUTF16
        let scalars = body.unicodeScalars
        let bytes = body.utf8
        var indices = [body.startIndex]
        var starts = [0]
        var checkpoints = [Checkpoint(byte: 0, utf16: 0)]
        var byte = 0
        var nextCheckpoint = 512
        var offset = 0
        var index = scalars.startIndex
        while index < scalars.endIndex {
            if byte >= nextCheckpoint {
                checkpoints.append(Checkpoint(byte: byte, utf16: offset))
                nextCheckpoint = byte + 512
            }
            let scalar = scalars[index]
            var next = scalars.index(after: index)
            if scalar == "\r" || scalar == "\n" {
                offset += 1
                byte += 1
                if scalar == "\r", next < scalars.endIndex, scalars[next] == "\n" {
                    // CRLF is one physical line ending, but retains both
                    // original byte and UTF-16 positions.
                    next = scalars.index(after: next)
                    offset += 1
                    byte += 1
                }
                indices.append(next)
                starts.append(offset)
            } else {
                offset += scalar.value > 0xffff ? 2 : 1
                byte += bytes.distance(from: index, to: next)
            }
            index = next
        }
        lineStarts = indices
        lineUTF16Starts = starts
        self.checkpoints = checkpoints
    }

    private func byteOffset(_ location: Markdown.SourceLocation) -> Int? {
        let row = location.line - 1
        let column = location.column - 1
        guard row >= 0, row < lineStarts.count, column >= 0 else { return nil }
        let start = lineStarts[row]
        let end = row + 1 < lineStarts.count ? lineStarts[row + 1] : body.endIndex
        let bytes = body.utf8
        guard let boundary = bytes.index(start, offsetBy: column, limitedBy: end) else { return nil }
        return bytes.distance(from: bytes.startIndex, to: boundary)
    }

    func bytes(_ source: Markdown.SourceRange) -> Range<Int>? {
        guard let lower = byteOffset(source.lowerBound),
              let upper = byteOffset(source.upperBound),
              upper >= lower else { return nil }
        return lower..<upper
    }

    /// Extract the logical inline input, before Markdown formatting or entity
    /// interpretation, using the native block parser's actual consumed prefix.
    /// The remap restores original text through prose and footnote rewrites.
    fileprivate func inlineLiteral(_ source: Markdown.SourceRange,
                                   lines: [cmark_inline_source_line],
                                   remap: (Range<Int>) -> NSRange?,
                                   originalSource: NSString) -> String? {
        let first = source.lowerBound.line
        let last = source.upperBound.line
        guard first > 0, last >= first, last <= lineStarts.count else { return nil }
        if first == last { return bytes(source).flatMap(remap).map { originalSource.substring(with: $0) } }
        var literal = ""
        for line in first...last {
            let lower: Markdown.SourceLocation
            if line == first {
                lower = source.lowerBound
            } else {
                guard lines.indices.contains(line), lines[line].offset >= 0,
                      lines[line].virtual_spaces >= 0 else { return nil }
                literal += "\n" + String(repeating: " ", count: Int(lines[line].virtual_spaces))
                lower = .init(line: line, column: Int(lines[line].offset) + 1, source: nil)
            }
            let upper: Markdown.SourceLocation
            if line == last {
                upper = source.upperBound
            } else {
                let start = lineStarts[line - 1]
                var end = lineStarts[line]
                let raw = body.utf8
                while end > start {
                    let previous = raw.index(before: end)
                    guard raw[previous] == 10 || raw[previous] == 13 else { break }
                    end = previous
                }
                upper = .init(line: line, column: raw.distance(from: start, to: end) + 1, source: nil)
            }
            guard lower <= upper, let original = bytes(lower..<upper).flatMap(remap) else { return nil }
            literal += originalSource.substring(with: original)
        }
        return literal
    }

    fileprivate func htmlByteMapping(_ html: String, at source: Markdown.SourceRange) -> MarkdownHTMLByteMapping? {
        guard html.utf8.count <= MarkdownHTML.byteLimit else { return nil }
        let rendered = html.utf8
        let original = body.utf8
        let first = source.lowerBound.line - 1
        let last = source.upperBound.line - 1
        guard lineStarts.indices.contains(first), lineStarts.indices.contains(last), first <= last
        else { return nil }

        var runs: [MarkdownHTMLByteMapping.Run] = []
        var cursor = rendered.startIndex
        var offset = 0
        for row in first...last {
            let end = rendered[cursor...].firstIndex { $0 == 10 || $0 == 13 } ?? rendered.endIndex
            let content = rendered[cursor..<end]
            let originalStart = lineStarts[row]
            let originalEnd = row + 1 < lineStarts.count ? lineStarts[row + 1] : original.endIndex
            var lineEnd = originalEnd
            while lineEnd > originalStart {
                let previous = original.index(before: lineEnd)
                guard original[previous] == 10 || original[previous] == 13 else { break }
                lineEnd = previous
            }

            guard let line = MarkdownPhysicalLineProjection(raw: original[originalStart..<lineEnd], displayed: content)
            else { return nil }
            let lineByte = original.distance(from: original.startIndex, to: originalStart)
            for run in line.runs {
                runs.append(.init(rendered: (offset + run.rendered.lowerBound)..<(offset + run.rendered.upperBound),
                                  source: (lineByte + run.source.lowerBound)..<(lineByte + run.source.upperBound)))
            }
            offset += content.count
            if end < rendered.endIndex {
                var afterBreak = rendered.index(after: end)
                if rendered[end] == 13, afterBreak < rendered.endIndex, rendered[afterBreak] == 10 {
                    afterBreak = rendered.index(after: afterBreak)
                }
                let displayedBreak = rendered.distance(from: end, to: afterBreak)
                let breakStart = original.distance(from: original.startIndex, to: lineEnd)
                let breakLength = original.distance(from: lineEnd, to: originalEnd)
                if breakLength > 0 {
                    runs.append(.init(rendered: offset..<(offset + displayedBreak),
                                      source: breakStart..<(breakStart + breakLength)))
                }
                cursor = afterBreak
                offset += displayedBreak
            } else {
                cursor = end
                guard row == last else { return nil }
            }
        }
        guard cursor == rendered.endIndex else { return nil }
        return MarkdownHTMLByteMapping(runs: runs)
    }

    private func utf16Offset(_ byteOffset: Int) -> Int? {
        let bytes = body.utf8
        guard byteOffset >= 0, byteOffset <= bytes.count else { return nil }
        var lower = 0
        var upper = checkpoints.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if checkpoints[middle].byte <= byteOffset { lower = middle + 1 }
            else { upper = middle }
        }
        let checkpoint = checkpoints[lower - 1]
        let start = bytes.index(bytes.startIndex, offsetBy: checkpoint.byte)
        let end = bytes.index(start, offsetBy: byteOffset - checkpoint.byte)
        guard let suffix = String(bytes: bytes[start..<end], encoding: .utf8) else { return nil }
        return headerUTF16 + checkpoint.utf16 + suffix.utf16.count
    }

    func utf16Range(_ bytes: Range<Int>) -> NSRange? {
        guard let lower = utf16Offset(bytes.lowerBound),
              let upper = utf16Offset(bytes.upperBound),
              upper >= lower else { return nil }
        return NSRange(location: lower, length: upper - lower)
    }

    /// Translate an original UTF-16 offset to a physical line within body.
    func line(atUTF16Offset offset: Int) -> Int {
        let bodyOffset = offset - headerUTF16
        var lower = 0
        var upper = lineUTF16Starts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lineUTF16Starts[middle] <= bodyOffset { lower = middle + 1 }
            else { upper = middle }
        }
        return max(1, lower)
    }


}

/// Inverse of cmark add_line: a physical suffix, with at most one partially
/// consumed container tab expanded into leading spaces. Both HTML and code
/// use these same verified byte runs; they never search for repeated words.
private nonisolated struct MarkdownPhysicalLineProjection {
    struct Run {
        let rendered: Range<Int>
        let source: Range<Int>
    }
    let runs: [Run]
    let consumed: Int

    init?<Raw: BidirectionalCollection, Display: BidirectionalCollection>(raw: Raw, displayed: Display)
    where Raw.Element == UInt8, Display.Element == UInt8 {
        var sourceStart = raw.endIndex
        var renderedStart = displayed.endIndex
        while sourceStart > raw.startIndex, renderedStart > displayed.startIndex {
            let previous = raw.index(before: sourceStart)
            let renderedPrevious = displayed.index(before: renderedStart)
            guard raw[previous] == displayed[renderedPrevious] else { break }
            sourceStart = previous
            renderedStart = renderedPrevious
        }
        let expanded = displayed.distance(from: displayed.startIndex, to: renderedStart)
        let prefix = raw.distance(from: raw.startIndex, to: sourceStart)
        var runs: [Run] = []
        if expanded > 0 {
            guard expanded <= 3, sourceStart > raw.startIndex,
                  displayed[..<renderedStart].allSatisfy({ $0 == 32 }),
                  raw[raw.index(before: sourceStart)] == 9 else { return nil }
            runs.append(.init(rendered: 0..<expanded, source: (prefix - 1)..<prefix))
        }
        let length = displayed.count
        if expanded < length {
            runs.append(.init(rendered: expanded..<length, source: prefix..<raw.count))
        }
        self.runs = runs
        consumed = prefix - (expanded > 0 ? 1 : 0)
    }
}

private nonisolated struct MarkdownHTMLByteMapping {
    struct Run {
        let rendered: Range<Int>
        let source: Range<Int>
    }

    let runs: [Run]

    private func firstRun(at offset: Int) -> Int {
        var lower = 0
        var upper = runs.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if runs[middle].rendered.upperBound <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return lower
    }

    func sourceBytes(_ bytes: Range<Int>) -> Range<Int>? {
        guard !bytes.isEmpty else { return nil }
        let lower = firstRun(at: bytes.lowerBound)
        let upper = firstRun(at: bytes.upperBound - 1)
        guard runs.indices.contains(lower), runs.indices.contains(upper) else { return nil }
        let first = runs[lower]
        let last = runs[upper]
        guard first.rendered.contains(bytes.lowerBound),
              last.rendered.contains(bytes.upperBound - 1) else { return nil }
        let start = first.rendered.count == first.source.count
            ? first.source.lowerBound + bytes.lowerBound - first.rendered.lowerBound
            : first.source.lowerBound
        let end = last.rendered.count == last.source.count
            ? last.source.lowerBound + bytes.upperBound - last.rendered.lowerBound
            : last.source.upperBound
        return start..<end
    }

    func textNodes(_ text: String, bytes: Range<Int>,
                   remap: (Range<Int>) -> NSRange?) -> [MarkdownHTML] {
        let rendered = text.utf8
        let lower = firstRun(at: bytes.lowerBound)
        var result: [MarkdownHTML] = []
        var cursor = bytes.lowerBound
        for run in runs[lower...] where run.rendered.lowerBound < bytes.upperBound {
            let start = max(run.rendered.lowerBound, bytes.lowerBound)
            let end = min(run.rendered.upperBound, bytes.upperBound)
            guard cursor == start else { return [.text(text)] }
            let sourceBytes: Range<Int>
            if run.rendered.count == run.source.count {
                let first = run.source.lowerBound + start - run.rendered.lowerBound
                sourceBytes = first..<(first + end - start)
            } else {
                sourceBytes = run.source
            }
            if start == bytes.lowerBound, end == bytes.upperBound {
                return [.text(text, source: remap(sourceBytes))]
            }
            guard rendered.count == bytes.count else { return [.text(text)] }
            let first = rendered.index(rendered.startIndex, offsetBy: start - bytes.lowerBound)
            let last = rendered.index(first, offsetBy: end - start)
            result.append(.text(String(decoding: rendered[first..<last], as: UTF8.self),
                                source: remap(sourceBytes)))
            cursor = end
        }
        return cursor == bytes.upperBound ? result : [.text(text)]
    }
}

extension Character {
    nonisolated var isMarkdownLineEnding: Bool {
        self == "\n" || self == "\r" || self == "\r\n"
    }
}

/// Derives original UTF-16 positions for the text displayed by a fenced or indented code block.
/// Delimiters and consumed indentation are never selected; a retained partial
/// tab maps back to its original byte.
private nonisolated enum MarkdownCodeSourceMapping {
    private struct Line {
        let body: Range<Int>
        let ending: Range<Int>
    }

    private static func lines(_ bytes: [UInt8]) -> [Line] {
        var result: [Line] = []
        var start = 0
        var cursor = 0
        while cursor < bytes.count {
            guard bytes[cursor] == 10 || bytes[cursor] == 13 else {
                cursor += 1
                continue
            }
            let end = bytes[cursor] == 13 && cursor + 1 < bytes.count && bytes[cursor + 1] == 10
                ? cursor + 2 : cursor + 1
            result.append(Line(body: start..<cursor, ending: cursor..<end))
            start = end
            cursor = end
        }
        if start < bytes.count {
            result.append(Line(body: start..<bytes.count, ending: bytes.count..<bytes.count))
        }
        return result
    }

    static func runs(raw: String, displayed: String, renderedStart: Int,
                     remap: (Range<Int>) -> NSRange?) -> [MarkdownSourceRun] {
        let rawBytes = Array(raw.utf8)
        let visibleBytes = Array(displayed.utf8)
        let sourceLines = lines(rawBytes)
        let visibleLines = lines(visibleBytes)
        guard !sourceLines.isEmpty, !visibleLines.isEmpty else { return [] }

        let opening = rawBytes[sourceLines[0].body].drop(while: { $0 == 32 || $0 == 9 })
        let fence = opening.prefix(while: { $0 == 96 || $0 == 126 })
        let fenced = fence.count >= 3 && fence.allSatisfy({ $0 == fence.first })
        var sourceCursor = fenced ? 1 : 0
        var sourceLimit = sourceLines.count
        if fenced, sourceLimit > 1 {
            let closing = rawBytes[sourceLines[sourceLimit - 1].body]
                .drop(while: { $0 == 32 || $0 == 9 })
            if closing.prefix(while: { $0 == fence.first }).count >= fence.count {
                sourceLimit -= 1
            }
        }

        var runs: [MarkdownSourceRun] = []
        var visibleOffset = 0
        for visible in visibleLines {
            let text = visibleBytes[visible.body]
            let visibleLength = String(decoding: text, as: UTF8.self).utf16.count
            var mapped: (Line, MarkdownPhysicalLineProjection)?
            while sourceCursor < sourceLimit {
                let candidate = sourceLines[sourceCursor]
                sourceCursor += 1
                let raw = rawBytes[candidate.body]
                guard let projection = MarkdownPhysicalLineProjection(raw: raw, displayed: text),
                      raw.prefix(projection.consumed).allSatisfy({ $0 == 32 || $0 == 9 || $0 == 62 })
                else { continue }
                mapped = (candidate, projection)
                break
            }
            if let (mapped, projection) = mapped {
                let lineStart = renderedStart + mapped.body.lowerBound
                var projectedOffset = visibleOffset
                for run in projection.runs {
                    let start = visible.body.lowerBound + run.rendered.lowerBound
                    let end = visible.body.lowerBound + run.rendered.upperBound
                    let count = String(decoding: visibleBytes[start..<end], as: UTF8.self).utf16.count
                    if let source = remap((lineStart + run.source.lowerBound)..<(lineStart + run.source.upperBound)) {
                        runs.append(.init(displayed: NSRange(location: projectedOffset, length: count), original: source))
                    }
                    projectedOffset += count
                }
                let newlineStart = renderedStart + mapped.ending.lowerBound
                let newlineEnd = renderedStart + mapped.ending.upperBound
                if !visible.ending.isEmpty, let source = remap(newlineStart..<newlineEnd) {
                    runs.append(.init(displayed: NSRange(location: visibleOffset + visibleLength,
                                                         length: 1),
                                      original: source))
                }
            }
            visibleOffset += visibleLength + (visible.ending.isEmpty ? 0 : 1)
        }
        return runs
    }
}

nonisolated struct MarkdownSourceRun: Sendable, Hashable {
    let displayed: NSRange
    let original: NSRange
}

nonisolated struct MarkdownListItem: Sendable, Equatable {
    let checked: Bool?
    let blocks: [MarkdownNativeBlock]
}

nonisolated enum MarkdownColumnAlignment: Sendable, Equatable {
    case leading, center, trailing
}

nonisolated enum MarkdownAlert: String, Sendable {
    case note = "[!NOTE]"
    case tip = "[!TIP]"
    case important = "[!IMPORTANT]"
    case warning = "[!WARNING]"
    case caution = "[!CAUTION]"
}

nonisolated indirect enum MarkdownNativeBlock: Sendable, Equatable {
    case heading(Int, [MarkdownInline], source: NSRange? = nil)
    case paragraph([MarkdownInline])
    case image(String, String, source: NSRange? = nil)
    case quote([Self])
    case alert(MarkdownAlert, [Self])
    case list(ordered: Bool, start: Int, items: [MarkdownListItem])
    case table(head: [[MarkdownInline]], rows: [[[MarkdownInline]]], alignments: [MarkdownColumnAlignment])
    case code(String, language: String?, sourceRuns: [MarkdownSourceRun])
    case mermaid(source: String, line: Int, range: NSRange?)
    case mathBlock(String, source: NSRange?)
    case html([MarkdownHTML])
    case rawHTML(String, source: NSRange?)
    case rule
}

nonisolated indirect enum MarkdownInline: Sendable, Equatable {
    enum Format: Sendable, Equatable {
        case bold, italic, strikethrough, monospaced, underline, superscript, subscriptText, small, highlighted

        init?(htmlTag: String) {
            switch htmlTag {
            case "b", "strong": self = .bold
            case "i", "em", "cite", "dfn", "var": self = .italic
            case "s", "del", "strike": self = .strikethrough
            case "code", "kbd", "tt", "samp": self = .monospaced
            case "ins", "u": self = .underline
            case "sup": self = .superscript
            case "sub": self = .subscriptText
            case "small": self = .small
            case "mark": self = .highlighted
            default: return nil
            }
        }

        func wrap(_ children: [MarkdownInline]) -> MarkdownInline {
            switch self {
            case .bold: .strong(children)
            case .italic: .emphasis(children)
            case .strikethrough: .strike(children)
            default: .format(self, children)
            }
        }
    }

    case text(String, source: NSRange? = nil)
    case code(String, source: NSRange? = nil)
    case emphasis([Self])
    case strong([Self])
    case strike([Self])
    case link(String, [Self], source: NSRange? = nil)
    case footnote(MarkdownFootnoteLink, source: NSRange?)
    case image(String, String, source: NSRange? = nil)
    case math(String, display: Bool, source: NSRange? = nil)
    case format(Format, [Self])
    case html([MarkdownHTML])
    case lineBreak

    /// Whether the reader has a native action for this URL. Actual resource
    /// authorization and system handoff belong to Project.openMarkdownLink.
    static func isNavigable(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case nil: return url.host == nil
        case "http", "https": return url.host != nil
        case "mailto": return true
        default: return false
        }
    }

    /// HTML anchors can enclose projected Markdown prose. The actual outer
    /// href owns that label; it must not expose a second nested link.
    var unlinked: [Self] {
        switch self {
        case .link(_, let children, _): children.flatMap(\.unlinked)
        case .footnote(let link, let source): link.labelNodes(source: source)
        case .strong(let children): [.strong(children.flatMap(\.unlinked))]
        case .emphasis(let children): [.emphasis(children.flatMap(\.unlinked))]
        case .strike(let children): [.strike(children.flatMap(\.unlinked))]
        case .format(let style, let children): [.format(style, children.flatMap(\.unlinked))]
        default: [self]
        }
    }
}

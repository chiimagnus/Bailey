import Foundation
import Markdown

/// Protect only the inline semantics missing from the locked CommonMark
/// converter. Math, footnotes and GFM links share one protection pass.
nonisolated enum MarkdownProse {
    struct Protected {
        enum Token {
            case math(String, display: Bool)
            case link(String, runs: [(text: String, source: NSRange)])
            case footnote(MarkdownFootnoteReference)

            func inline(source: NSRange?, projectFootnote: (MarkdownFootnoteReference) -> MarkdownInline)
                -> MarkdownInline {
                switch self {
                case .math(let latex, let display):
                    return .math(latex, display: display, source: source)
                case .link(let destination, let runs):
                    return .link(destination, runs.map { run in
                        .text(run.text, source: source.map {
                            NSRange(location: $0.location + run.source.location, length: run.source.length)
                        })
                    }, source: source)
                case .footnote(let reference):
                    return projectFootnote(reference)
                }
            }
        }

        let rewrite: MarkdownSourceRewrite
        var source: String { rewrite.source }
        let tokens: [String: Token]
        let tokenPrefix: String

        var footnoteReferences: [MarkdownFootnoteReference] {
            tokens.values.compactMap { token -> MarkdownFootnoteReference? in
                if case .footnote(let reference) = token { return reference }
                return nil
            }.sorted { $0.bytes.lowerBound < $1.bytes.lowerBound }
        }

        func inlines(_ text: String,
                     projectText: (Substring) -> [MarkdownInline] = { [.text(String($0))] },
                     tokenSource: (Range<String.Index>) -> NSRange? = { _ in nil },
                     projectFootnote: (MarkdownFootnoteReference) -> MarkdownInline)
            -> [MarkdownInline] {
            guard !tokens.isEmpty,
                  let first = text.range(of: tokenPrefix)
            else { return projectText(text[...]) }

            var result: [MarkdownInline] = []
            var cursor = text.startIndex
            var searching: String.Index = first.lowerBound
            while searching < text.endIndex,
                  let open = text.range(of: tokenPrefix, range: searching..<text.endIndex),
                  let close = text[open.upperBound...].firstIndex(of: "\u{E001}") {
                let end = text.index(after: close)
                let token = String(text[open.lowerBound..<end])
                guard let value = tokens[token] else {
                    searching = end
                    continue
                }
                if cursor < open.lowerBound {
                    result.append(contentsOf: projectText(text[cursor..<open.lowerBound]))
                }
                result.append(value.inline(source: tokenSource(open.lowerBound..<end),
                                           projectFootnote: projectFootnote))
                cursor = end
                searching = end
            }
            if cursor < text.endIndex {
                result.append(contentsOf: projectText(text[cursor...]))
            }
            return result.isEmpty ? projectText(text[...]) : result
        }
    }

    /// The first AST locates prose, excluding code, raw HTML and explicit
    /// links/images. Only documents requiring protection are parsed again.
    static func protect(_ source: String, ast: Markdown.Document,
                        footnotes: [MarkdownFootnoteReference]) -> Protected {
        let hasMath = source.contains("$")
        guard hasMath || !footnotes.isEmpty || MarkdownAutolink.mayContain(in: source)
                || source.contains("&") || source.contains("\\") else {
            return Protected(rewrite: MarkdownSourceRewrite(source), tokens: [:], tokenPrefix: "")
        }

        let basePrefix = "\u{E000}BAILEY_PROSE_"
        // The parser may decode entities or escapes into the marker.
        var hasLiteralMarker = source.contains(basePrefix)
        func containsLiteral(_ node: any Markdown.Markup, _ prefix: String) -> Bool {
            if let text = node as? Markdown.Text { return text.string.contains(prefix) }
            return node.children.contains { containsLiteral($0, prefix) }
        }

        let bytes = Array(source.utf8)
        var starts = [0]
        for index in bytes.indices {
            if bytes[index] == 10 || bytes[index] == 13
                && (index + 1 == bytes.count || bytes[index + 1] != 10) {
                starts.append(index + 1)
            }
        }

        func offset(_ location: Markdown.SourceLocation) -> Int? {
            let row = location.line - 1
            guard starts.indices.contains(row) else { return nil }
            let absolute = starts[row] + location.column - 1
            guard absolute >= starts[row], absolute <= bytes.count else { return nil }
            return absolute
        }

        func span(_ node: any Markdown.Markup) -> Range<Int>? {
            guard let range = node.range,
                  let start = offset(range.lowerBound),
                  let end = offset(range.upperBound),
                  start <= end else { return nil }
            return start..<end
        }

        var prose: [(range: Range<Int>, paragraph: Bool)] = []
        var excluded: [Range<Int>] = []
        func collect(_ node: any Markdown.Markup) {
            if let text = node as? Markdown.Text {
                if !hasLiteralMarker { hasLiteralMarker = text.string.contains(basePrefix) }
                return
            }
            if node is Markdown.CodeBlock || node is Markdown.InlineCode
                || node is Markdown.HTMLBlock || node is Markdown.InlineHTML
                || node is Markdown.Link || node is Markdown.Image {
                if let range = span(node) { excluded.append(range) }
                if !hasLiteralMarker, node is Markdown.Link || node is Markdown.Image {
                    hasLiteralMarker = containsLiteral(node, basePrefix)
                }
                return
            }
            if node is Markdown.Paragraph || node is Markdown.Heading
                || node is Markdown.Table.Cell {
                if let range = span(node) { prose.append((range, node is Markdown.Paragraph)) }
            }
            for child in node.children { collect(child) }
        }
        collect(ast)
        var tokenPrefix = basePrefix
        if hasLiteralMarker {
            repeat {
                tokenPrefix = basePrefix + UUID().uuidString + "_"
            } while source.contains(tokenPrefix) || containsLiteral(ast, tokenPrefix)
        }
        prose.sort { $0.range.lowerBound < $1.range.lowerBound }
        excluded.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in excluded {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        func intersectsExcluded(_ range: Range<Int>) -> Bool {
            var low = 0
            var high = merged.count
            while low < high {
                let middle = low + (high - low) / 2
                if merged[middle].upperBound <= range.lowerBound { low = middle + 1 }
                else { high = middle }
            }
            return low < merged.count && merged[low].lowerBound < range.upperBound
        }
        func excludedAt(_ index: Int) -> Bool { intersectsExcluded(index..<(index + 1)) }

        struct Replacement {
            let range: Range<Int>
            let token: String
            let value: Protected.Token
        }

        var replacements: [Replacement] = []
        func append(_ range: Range<Int>, _ value: Protected.Token) {
            let token = "\(tokenPrefix)\(replacements.count)\u{E001}"
            replacements.append(Replacement(range: range, token: token, value: value))
        }

        var footnoteIndex = 0
        for entry in prose {
            let region = entry.range
            let raw = String(decoding: bytes[region], as: UTF8.self)
            if entry.paragraph, MarkdownMath.display(raw) != nil { continue }
            let rawMatches = MarkdownAutolink.matches(in: raw)
            // cmark recognizes literal URLs before escape/entity expansion.
            // Also recognize an encoded prefix or email delimiter that only
            // becomes a URL in the visible prose, retaining its token map.
            var links: [(range: Range<Int>, value: Protected.Token)] = []
            for match in rawMatches {
                let start = region.lowerBound + match.bytes.lowerBound
                let end = region.lowerBound + match.bytes.upperBound
                let label = String(decoding: bytes[start..<end], as: UTF8.self)
                links.append((match.bytes, .link(match.destination, runs: [
                    (label, NSRange(location: 0, length: label.utf16.count))
                ])))
            }
            if raw.contains("&") || raw.contains("\\") {
                let normalized = MarkdownSourceRewrite.normalizingInlineText(raw)
                if normalized.source != raw {
                    let display = Array(normalized.source.utf8)
                    var rawIndex = 0
                    for match in MarkdownAutolink.matches(in: normalized.source) {
                        guard let original = normalized.originalBytes(for: match.bytes) else { continue }
                        while rawIndex < rawMatches.count, rawMatches[rawIndex].bytes.upperBound <= original.lowerBound {
                            rawIndex += 1
                        }
                        if rawIndex < rawMatches.count, rawMatches[rawIndex].bytes.overlaps(original) { continue }
                        var runs: [(String, NSRange)] = []
                        var relative = 0
                        for segment in normalized.segments(in: match.bytes) {
                            guard let source = normalized.originalBytes(for: segment) else { continue }
                            let length = String(decoding: bytes[(region.lowerBound + source.lowerBound)..<(region.lowerBound + source.upperBound)], as: UTF8.self).utf16.count
                            runs.append((String(decoding: display[segment], as: UTF8.self),
                                         NSRange(location: relative, length: length)))
                            relative += length
                        }
                        links.append((original, .link(match.destination, runs: runs)))
                    }
                }
            }
            links = links.compactMap { link in
                let range = (region.lowerBound + link.range.lowerBound)..<(region.lowerBound + link.range.upperBound)
                return intersectsExcluded(range) ? nil : (range, link.value)
            }
            var candidates = links
            while footnoteIndex < footnotes.count, footnotes[footnoteIndex].bytes.lowerBound < region.upperBound {
                let reference = footnotes[footnoteIndex]
                footnoteIndex += 1
                guard reference.bytes.lowerBound >= region.lowerBound,
                      reference.bytes.upperBound <= region.upperBound else { continue }
                // A full footnote label may contain punctuation which cmark
                // interprets as inline formatting. The reference owns that span.
                candidates.append((reference.bytes, .footnote(reference)))
            }
            candidates.sort { $0.range.lowerBound < $1.range.lowerBound }
            var candidateIndex = 0
            var index = region.lowerBound
            while index < region.upperBound {
                while candidateIndex < candidates.count, candidates[candidateIndex].range.lowerBound < index { candidateIndex += 1 }
                if candidateIndex < candidates.count, candidates[candidateIndex].range.lowerBound == index {
                    let candidate = candidates[candidateIndex]
                    append(candidate.range, candidate.value)
                    index = candidate.range.upperBound
                    candidateIndex += 1
                    continue
                }
                if !hasMath {
                    // Without a math candidate, jump directly to the next inline token.
                    guard candidateIndex < candidates.count else { break }
                    index = candidates[candidateIndex].range.lowerBound
                    continue
                }
                guard bytes[index] == 36, !excludedAt(index) else {
                    index += 1
                    continue
                }
                var backslashes = 0
                while index > region.lowerBound + backslashes
                    && bytes[index - backslashes - 1] == 92 {
                    backslashes += 1
                }
                guard backslashes.isMultiple(of: 2) else { index += 1; continue }

                let double = index + 1 < region.upperBound && bytes[index + 1] == 36
                    && !excludedAt(index + 1)
                let size = double ? 2 : 1
                var close = index + size
                var found: Int?
                while close + size <= min(region.upperBound, index + (8 << 10)) {
                    if bytes[close] == 10 || bytes[close] == 13 { break }
                    // Never stretch an expression over code, HTML, or link nodes.
                    // Those regions belong to cmark and must retain their AST semantics.
                    if excludedAt(close) { break }
                    var closeSlashes = 0
                    while close > region.lowerBound + closeSlashes
                        && bytes[close - closeSlashes - 1] == 92 {
                        closeSlashes += 1
                    }
                    if bytes[close] == 36, closeSlashes.isMultiple(of: 2),
                       (size == 1 || close + 1 < region.upperBound
                        && bytes[close + 1] == 36 && !excludedAt(close + 1)) {
                        found = close
                        break
                    }
                    close += 1
                }
                guard let found else { index += size; continue }
                let expressionBytes = bytes[(index + size)..<found]
                guard let first = expressionBytes.first, let last = expressionBytes.last,
                      first != 32, first != 9, last != 32, last != 9,
                      !expressionBytes.isEmpty else {
                    // A rejected candidate has not consumed its closing delimiter:
                    // that dollar may open the next valid expression after currency.
                    index += size
                    continue
                }
                let latex = String(decoding: expressionBytes, as: UTF8.self)
                append(index..<(found + size), .math(latex, display: double))
                index = found + size
            }
        }
        guard !replacements.isEmpty else {
            return Protected(rewrite: MarkdownSourceRewrite(source), tokens: [:], tokenPrefix: "")
        }
        var tokens: [String: Protected.Token] = [:]
        let edits = replacements.map { replacement in
            tokens[replacement.token] = replacement.value
            return MarkdownSourceRewrite.Replacement(bytes: replacement.range, text: replacement.token)
        }
        return Protected(rewrite: MarkdownSourceRewrite(source, replacing: edits),
                         tokens: tokens, tokenPrefix: tokenPrefix)
    }
}

/// The locked swift-markdown converter does not attach cmark's GFM autolink
/// extension. Its underlying extension also emits incorrect or absent source
/// coordinates. Recognize the missing tokens in the existing prose rewrite,
/// retaining exact source intervals across the final CommonMark projection.
nonisolated enum MarkdownAutolink {
    struct Match {
        let bytes: Range<Int>
        let destination: String
    }

    private static func asciiLetter(_ scalar: Unicode.Scalar) -> Bool {
        (65...90).contains(scalar.value) || (97...122).contains(scalar.value)
    }

    private static func asciiAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        asciiLetter(scalar) || (48...57).contains(scalar.value)
    }

    private static func localPart(_ scalar: Unicode.Scalar) -> Bool {
        asciiAlphanumeric(scalar) || scalar == "." || scalar == "-" || scalar == "_" || scalar == "+"
    }

    private static func domainCharacter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar == "." || scalar == "-" || scalar == "_" { return true }
        if scalar.isASCII { return asciiAlphanumeric(scalar) }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark, .decimalNumber, .letterNumber, .otherNumber,
             .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: return true
        default: return false
        }
    }

    static func mayContain(in text: String) -> Bool {
        text.contains("@") || text.contains("://")
            || text.range(of: "www.", options: .caseInsensitive) != nil
    }

    static func matches(in text: String) -> [Match] {
        guard mayContain(in: text) else { return [] }
        let scalars = text.unicodeScalars
        let end = scalars.endIndex
        var cursor = scalars.startIndex
        var consumed = cursor
        var result: [Match] = []

        func prefixEnd(_ prefix: String, at start: String.Index) -> String.Index? {
            var index = start
            for expected in prefix.unicodeScalars {
                guard index < end else { return nil }
                let value = scalars[index].value
                let lower = (65...90).contains(value) ? value + 32 : value
                guard lower == expected.value else { return nil }
                index = scalars.index(after: index)
            }
            return index
        }
        func scan(from start: String.Index, while condition: (Unicode.Scalar) -> Bool) -> String.Index {
            var index = start
            while index < end, condition(scalars[index]) { index = scalars.index(after: index) }
            return index
        }
        func emit(_ start: String.Index, _ finish: String.Index, prefix: String = "") {
            let from = text.utf8.distance(from: text.utf8.startIndex, to: start)
            let to = text.utf8.distance(from: text.utf8.startIndex, to: finish)
            result.append(Match(bytes: from..<to, destination: prefix + String(scalars[start..<finish])))
            consumed = finish
        }
        func trimPath(from start: String.Index, to finish: String.Index) -> String.Index {
            var finish = finish
            var parentheses = 0
            for scalar in scalars[start..<finish] {
                if scalar == "(" { parentheses += 1 }
                if scalar == ")" { parentheses -= 1 }
            }
            while finish > start {
                let last = scalars.index(before: finish)
                let scalar = scalars[last]
                if "?!.,:*_~\"'".unicodeScalars.contains(scalar) {
                    finish = last
                } else if scalar == ")", parentheses < 0 {
                    parentheses += 1
                    finish = last
                } else if scalar == ";" {
                    var entity = last
                    while entity > start, asciiAlphanumeric(scalars[scalars.index(before: entity)]) {
                        entity = scalars.index(before: entity)
                    }
                    if entity < last, entity > start, scalars[scalars.index(before: entity)] == "&" {
                        finish = scalars.index(before: entity)
                    } else {
                        // A trailing ordinary semicolon is also excluded by cmark.
                        finish = last
                    }
                } else { break }
            }
            return finish
        }

        while cursor < end {
            let scalar = scalars[cursor]
            let previous = cursor == scalars.startIndex ? nil : scalars[scalars.index(before: cursor)]
            let www = (scalar == "w" || scalar == "W") && prefixEnd("www.", at: cursor) != nil
            let schemeEnd: String.Index?
            if scalar == "h" || scalar == "H" {
                schemeEnd = prefixEnd("https://", at: cursor) ?? prefixEnd("http://", at: cursor)
            } else if scalar == "f" || scalar == "F" {
                schemeEnd = prefixEnd("ftp://", at: cursor)
            } else { schemeEnd = nil }
            // www has the stricter GFM delimiter rule; explicit schemes may
            // follow punctuation (including quotes), but not an ASCII word.
            let boundary = previous.map {
                www ? ($0.properties.isWhitespace || "*_~(".unicodeScalars.contains($0))
                    : !asciiAlphanumeric($0)
            } ?? true
            if boundary, let domainStart = www ? cursor : schemeEnd {
                let domainEnd = scan(from: domainStart, while: domainCharacter)
                var hostEnd = domainEnd
                while hostEnd > domainStart, scalars[scalars.index(before: hostEnd)] == "." {
                    hostEnd = scalars.index(before: hostEnd)
                }
                let labels = scalars[domainStart..<hostEnd].split(separator: ".", omittingEmptySubsequences: false)
                if !labels.isEmpty, labels.allSatisfy({ !$0.isEmpty }),
                   !www || labels.count >= 2,
                   labels.suffix(2).allSatisfy({ !$0.contains("_") }) {
                    let finish = trimPath(from: cursor, to: scan(from: domainEnd) {
                        !$0.properties.isWhitespace && $0 != "<"
                    })
                    if finish >= hostEnd, hostEnd > domainStart {
                        emit(cursor, finish, prefix: www ? "http://" : "")
                        cursor = finish
                        continue
                    }
                }
                // No other URL can start inside this rejected host. Advancing
                // past it also keeps long malformed domains linear.
                cursor = max(scalars.index(after: cursor), domainEnd)
                continue
            }

            if scalar == "@" {
                var start = cursor
                while start > consumed, localPart(scalars[scalars.index(before: start)]) {
                    start = scalars.index(before: start)
                }
                let domainStart = scalars.index(after: cursor)
                let domainEnd = scan(from: domainStart) {
                    asciiAlphanumeric($0) || $0 == "." || $0 == "-" || $0 == "_"
                }
                var finish = domainEnd
                while finish > domainStart, scalars[scalars.index(before: finish)] == "." {
                    finish = scalars.index(before: finish)
                }
                let domain = scalars[domainStart..<finish]
                if start < cursor, !domain.isEmpty, domain.contains("."),
                   domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }),
                   let last = domain.last, asciiLetter(last) {
                    // Retain an explicitly written mailto: prefix; otherwise
                    // insert it without changing the visible label.
                    let explicit = scalars.index(start, offsetBy: -7, limitedBy: consumed)
                    if let explicit, prefixEnd("mailto:", at: explicit) == start,
                       explicit == consumed || !asciiAlphanumeric(scalars[scalars.index(before: explicit)]) {
                        emit(explicit, finish)
                    } else {
                        emit(start, finish, prefix: "mailto:")
                    }
                    cursor = finish
                    continue
                }
                cursor = max(domainStart, domainEnd)
                continue
            }
            cursor = scalars.index(after: cursor)
        }
        return result
    }

}

import Foundation
import Markdown

nonisolated enum MarkdownMath {
    /// Dollar fences interrupt prose just like a fenced math block. Only convert
    /// matching, literal delimiter lines within the same Markdown container;
    /// let cmark strip its real list/quote prefixes and keep TeX opaque.
    static func fences(in source: String, document: Markdown.Document,
                       coordinates: MarkdownOriginalCoordinates) -> (rewrite: MarkdownSourceRewrite, parsed: MarkdownFootnotes.Parsed)? {
        guard source.contains("$$") else { return nil }
        struct Pair {
            let opening: Range<Int>
            let closing: Range<Int>
            let lines: ClosedRange<Int>
        }
        var input = source
        var pairs = input.withUTF8 { bytes -> [Pair] in
            var pairs: [Pair] = []
            func isBreak(_ node: any Markdown.Markup) -> Bool {
                node is Markdown.SoftBreak || node is Markdown.LineBreak
            }
            func marker(_ node: any Markdown.Markup) -> (bytes: Range<Int>, line: Int)? {
                guard let text = node as? Markdown.Text,
                      text.string.trimmingCharacters(in: .whitespaces) == "$$",
                      let span = text.range, let range = coordinates.bytes(span) else { return nil }
                let raw = bytes[range].drop(while: { $0 == 32 || $0 == 9 })
                let end = raw.startIndex + 2
                guard raw.starts(with: [36, 36]),
                      bytes[end...].prefix(while: { $0 != 10 && $0 != 13 })
                        .allSatisfy({ $0 == 32 || $0 == 9 }) else { return nil }
                return (raw.startIndex..<end, span.lowerBound.line)
            }
            func visit(_ parent: any Markdown.Markup) {
                var opener: (bytes: Range<Int>, line: Int)?
                for block in parent.children {
                    guard let paragraph = block as? Markdown.Paragraph else {
                        opener = nil
                        if block is Markdown.BlockContainer || block is Markdown.ListItemContainer { visit(block) }
                        continue
                    }
                    var children = paragraph.children.makeIterator()
                    var startsLine = true
                    while let node = children.next() {
                        if isBreak(node) { startsLine = true; continue }
                        guard startsLine else { continue }
                        startsLine = false
                        guard let closing = marker(node) else { continue }
                        if let following = children.next() {
                            guard isBreak(following) else { continue }
                            startsLine = true
                        }
                        if let opening = opener {
                            opener = nil
                            guard closing.line > opening.line + 1,
                                  closing.bytes.upperBound - opening.bytes.lowerBound <= 16 << 10 else { continue }
                            pairs.append(.init(opening: opening.bytes, closing: closing.bytes,
                                               lines: opening.line...closing.line))
                        } else {
                            opener = closing
                        }
                    }
                }
            }
            visit(document)
            return pairs
        }
        // An indented or lazy continuation can be plain text in a paragraph
        // but cannot open/close a native fence in its actual container.
        // Retain only pairs that cmark consumed as one complete math block.
        // One probe and, only for mixed valid/invalid input, one reparse.
        // Ambiguous source remains Markdown; never repeatedly parse a hostile document.
        for _ in 0..<2 {
            guard !pairs.isEmpty, !Task.isCancelled else { return nil }
            let rewrite = MarkdownSourceRewrite(source, replacing: pairs.flatMap { [
                .init(bytes: $0.opening, text: "~~~math"), .init(bytes: $0.closing, text: "~~~")
            ] })
            let parsed = MarkdownFootnotes.Parsed(rewrite.source)
            var matched: Set<ClosedRange<Int>> = []
            func inspect(_ node: any Markdown.Markup) {
                if let code = node as? Markdown.CodeBlock, code.language == "math", let range = code.range {
                    let first = range.lowerBound.line, last = range.upperBound.line
                    if code.code.utf8.lazy.filter({ $0 == 10 }).count == last - first - 1,
                       !code.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        matched.insert(first...last)
                    }
                } else if node is Markdown.BlockContainer || node is Markdown.ListItemContainer {
                    for child in node.children { inspect(child) }
                }
            }
            inspect(parsed.document)
            let count = pairs.count
            pairs.removeAll { !matched.contains($0.lines) }
            if pairs.count == count { return (rewrite, parsed) }
        }
        return nil
    }


    /// A display equation label belongs to the reader rather than to the Canvas
    /// engine. Keep the original expression unless its single trailing tag is
    /// a short literal label at the top level.
    static func displayLabel(in latex: String) -> (body: String, label: String)? {
        guard let tag = latex.range(of: #"\tag"#, options: .backwards) else { return nil }
        let argument = latex[tag.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard argument.first == "{", argument.last == "}", argument.count > 2 else { return nil }
        let value = argument.dropFirst().dropLast()
        // ponytail: 仅支持短字面编号；需要任意 TeX 标签时再扩展，不替换或执行标签里的宏。
        guard value.utf8.count <= 24,
              let first = value.first, first.isASCII && (first.isLetter || first.isNumber),
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else {
            return nil
        }

        let prefix = latex[..<tag.lowerBound]
        var index = prefix.startIndex
        var groups = 0
        var environments = 0
        while index < prefix.endIndex {
            let character = prefix[index]
            prefix.formIndex(after: &index)
            switch character {
            case "%":
                let comment = prefix[index...].prefix(while: { !$0.isNewline })
                index = comment.endIndex
                // An apparent tag inside a final comment is not a command.
                guard index < prefix.endIndex else { return nil }
            case "\\":
                guard index < prefix.endIndex else { return nil }
                let command = prefix[index...].prefix(while: { $0.isASCII && $0.isLetter })
                if command.isEmpty {
                    prefix.formIndex(after: &index)
                    continue
                }
                index = command.endIndex
                guard groups == 0 else { continue }
                switch command {
                case "begin": environments += 1
                case "end":
                    guard environments > 0 else { return nil }
                    environments -= 1
                case "tag" where environments == 0: return nil
                default: break
                }
            case "{": groups += 1
            case "}":
                guard groups > 0 else { return nil }
                groups -= 1
            default: break
            }
        }
        let body = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, groups == 0, environments == 0 else { return nil }
        return (body, "(\(value))")
    }

    static func display(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"),
              trimmed.utf8.count <= 16 << 10 else { return nil }
        let inner = trimmed.dropFirst(2).dropLast(2)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty, !inner.contains("$$") else { return nil }
        return inner
    }
}

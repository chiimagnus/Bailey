import Foundation
import Markdown

nonisolated enum MarkdownMath {
    struct Source {
        private let lines: [String]

        init(_ markdown: String) {
            lines = markdown.contains("$")
                ? markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isMarkdownLineEnding)
                    .map(String.init)
                : []
        }

        func raw(_ range: Markdown.SourceRange?) -> String? {
            guard let range, range.lowerBound.line == range.upperBound.line,
                  lines.indices.contains(range.lowerBound.line - 1) else { return nil }
            let bytes = Array(lines[range.lowerBound.line - 1].utf8)
            let start = range.lowerBound.column - 1
            let end = range.upperBound.column - 1
            guard start >= 0, end >= start, end <= bytes.count else { return nil }
            return String(decoding: bytes[start..<end], as: UTF8.self)
        }

        func display(_ paragraph: Markdown.Paragraph) -> String? {
            guard let range = paragraph.range,
                  range.lowerBound.line > 0,
                  range.upperBound.line >= range.lowerBound.line,
                  lines.indices.contains(range.lowerBound.line - 1),
                  lines.indices.contains(range.upperBound.line - 1)
            else { return nil }
            let first = range.lowerBound.line - 1
            let last = range.upperBound.line - 1
            let raw: String
            if first == last {
                guard let portion = self.raw(range) else { return nil }
                raw = portion
            } else {
                let firstBytes = Array(lines[first].utf8)
                let lastBytes = Array(lines[last].utf8)
                let start = range.lowerBound.column - 1
                let end = range.upperBound.column - 1
                guard start >= 0, start <= firstBytes.count,
                      end >= 0, end <= lastBytes.count else { return nil }
                let content = [String(decoding: firstBytes[start...], as: UTF8.self)]
                    + lines[(first + 1)..<last]
                    + [String(decoding: lastBytes[..<end], as: UTF8.self)]
                raw = content.joined(separator: "\n")
            }
            return MarkdownMath.display(raw)
        }
    }

    static func display(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"),
              trimmed.utf8.count >= 5, trimmed.utf8.count <= 16 << 10 else { return nil }
        let inner = trimmed.dropFirst(2).dropLast(2)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty else { return nil }
        return inner
    }
}

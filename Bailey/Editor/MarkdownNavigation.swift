import Foundation

/// Markdown URLs and explicitly typed filesystem paths have different escaping
/// and root semantics. The originating surface also decides where a location
/// is revealed; both actions use the same Project entry and resource scope.
nonisolated enum MarkdownNavigation: Equatable, Sendable {
    case reader(URL)
    case sourceURL(URL)
    case sourcePath(String)
    case htmlPath(String, fragment: String?)

    fileprivate static let extensionlessFilenames: Set<String> = ["README", "LICENSE", "Makefile", "Dockerfile", "AGENTS", "NOTICE"]

    /// A leading filename plus numeric source location is a relative file
    /// reference, not a Foundation URL scheme such as "Guide.md".
    /// Explicit schemes otherwise retain their standard URL semantics.
    static func documentURL(_ destination: String) -> URL? {
        guard let url = encodedReference(destination) else { return nil }
        if let scheme = url.scheme, scheme.contains(".") || extensionlessFilenames.contains(scheme),
           let relative = encodedReference("./" + destination),
           let components = URLComponents(url: relative, resolvingAgainstBaseURL: false),
           MarkdownFileLocation.split(components.path) != nil {
            return components.url
        }
        return url
    }

    private static func encodedReference(_ source: String) -> URL? {
        if let exact = URL(string: source, encodingInvalidCharacters: false) { return exact }
        // Foundation can escape existing %HH again when the same URL component
        // contains raw Unicode. Keep valid escapes and normalize the rest once.
        let normalized = source.replacingOccurrences(of: "%(?![0-9A-Fa-f]{2})",
                                                      with: "%25", options: .regularExpression)
        let parts = normalized.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let base = parts.first else { return nil }
        var authority = ""
        var remainder = base
        // Let Foundation handle the authority itself (including IDNA and IPv6).
        if let range = base.range(of: #"^(?:[A-Za-z][A-Za-z0-9+.-]*:)?//[^/?]*"#,
                                  options: .regularExpression) {
            guard let prefix = URL(string: String(base[range])) else { return nil }
            authority = prefix.absoluteString
            remainder = base[range.upperBound...]
        }
        let allowed = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%"))
        guard let pathAndQuery = remainder.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        var encoded = authority + pathAndQuery
        if parts.count == 2 {
            guard let fragment = parts[1].addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            encoded += "#" + fragment
        }
        return URL(string: encoded, encodingInvalidCharacters: false)
    }

    var url: URL? {
        switch self {
        case .reader(let url), .sourceURL(let url): url
        case .sourcePath, .htmlPath: nil
        }
    }

    var fromSource: Bool {
        switch self {
        case .reader, .htmlPath: false
        case .sourceURL, .sourcePath: true
        }
    }
}

nonisolated struct MarkdownFileLocation: Equatable, Sendable {
    let line: Int
    let column: Int

    /// A colon is a valid filename character. Only attempt this interpretation
    /// after the complete candidate has been reported missing by its backend.
    static func split(_ path: String) -> (String, Self)? {
        guard let last = path.lastIndex(of: ":"),
              let number = positive(path[path.index(after: last)...]) else { return nil }
        let prefix = path[..<last]
        guard !prefix.isEmpty else { return nil }
        if let previous = prefix.lastIndex(of: ":") {
            let tail = prefix[prefix.index(after: previous)...]
            if !tail.isEmpty, tail.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "-" || $0 == "+") }) {
                guard let line = positive(tail), previous != prefix.startIndex else { return nil }
                return (String(prefix[..<previous]), Self(line: line, column: number))
            }
        }
        return (String(prefix), Self(line: number, column: 1))
    }

    private static func positive(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(value), number > 0 else { return nil }
        return number
    }

    @concurrent func offset(in text: String) async -> Int? {
        offset(in: text as NSString)
    }

    func offset(in text: NSString) -> Int? {
        let index = NativeTextLineIndex(text)
        guard line > 0, line <= index.lineCount, column > 0 else { return nil }
        let start = index.offset(atLine: line - 1)
        let end = index.offset(atLine: line)
        var contentsEnd = end
        if end > start {
            var actualEnd = 0
            text.getLineStart(nil, end: nil, contentsEnd: &actualEnd,
                              for: NSRange(location: start, length: 0))
            contentsEnd = min(end, actualEnd)
        }
        guard column - 1 <= contentsEnd - start else { return nil }
        let result = start + column - 1
        if result < contentsEnd, (0xDC00...0xDFFF).contains(text.character(at: result)) { return nil }
        return result
    }
}

nonisolated struct MarkdownSourceLink: Equatable, Sendable {
    let range: NSRange
    let action: MarkdownNavigation?

    /// Common bare paths are a secondary candidate, not a Markdown parser.
    /// Search only the nearby token; explicit Markdown links handle complex names.
    static func bare(at offset: Int, in text: NSString) -> Self? {
        guard offset >= 0, offset < text.length else { return nil }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"`"))
        let start = max(0, offset - 2_048)
        let end = min(text.length, offset + 2_048)
        let left = text.rangeOfCharacter(from: separators, options: .backwards,
                                         range: NSRange(location: start, length: offset - start))
        let right = text.rangeOfCharacter(from: separators,
                                          range: NSRange(location: offset, length: end - offset))
        guard left.location != NSNotFound || start == 0,
              right.location != NSNotFound || end == text.length else { return nil }
        var lower = left.location == NSNotFound ? 0 : NSMaxRange(left)
        var upper = right.location == NSNotFound ? text.length : right.location
        // Remove prose wrappers without changing the interior of a filename.
        while lower < upper, [39, 40, 91, 123].contains(text.character(at: lower)) { lower += 1 }
        while lower < upper, [33, 39, 41, 44, 46, 59, 93, 125].contains(text.character(at: upper - 1)) {
            upper -= 1
        }
        guard lower <= offset, offset < upper else { return nil }
        let range = NSRange(location: lower, length: upper - lower)
        let token = text.substring(with: range)
        if token.contains(":"), let url = MarkdownNavigation.documentURL(token), url.scheme != nil,
           url.isFileURL || MarkdownInline.isNavigable(url) {
            return Self(range: range, action: .sourceURL(url))
        }
        let path = MarkdownFileLocation.split(token)?.0 ?? token
        let name = (path as NSString).lastPathComponent
        guard path.contains("/") || (name as NSString).pathExtension.contains(where: \.isLetter)
              || MarkdownNavigation.extensionlessFilenames.contains(name) else { return nil }
        return Self(range: range, action: .sourcePath(token))
    }
}

/// Nested linked images retain their own source actions. An interval lookup
/// chooses the innermost actual token without scanning the whole document on hover.
nonisolated final class MarkdownNavigationIndex: Sendable {
    private let entries: [MarkdownSourceLink]
    private let maximumEnds: [Int]
    private let anchors: [Data: MarkdownDocument.AnchorTarget]

    init(_ entries: [MarkdownSourceLink], anchors: [Data: MarkdownDocument.AnchorTarget]) {
        self.anchors = anchors
        self.entries = entries.sorted { ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length) }
        var maximum = 0
        maximumEnds = self.entries.map {
            maximum = max(maximum, NSMaxRange($0.range))
            return maximum
        }
    }

    func anchorTarget(_ name: String) -> MarkdownDocument.AnchorTarget? {
        anchors[Data(name.utf8)]
    }

    func candidate(at offset: Int, in text: NSString) -> MarkdownSourceLink? {
        link(at: offset) ?? MarkdownSourceLink.bare(at: offset, in: text)
    }

    func link(at offset: Int) -> MarkdownSourceLink? {
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].range.location <= offset { low = middle + 1 }
            else { high = middle }
        }
        var best: MarkdownSourceLink?
        var index = low
        while index > 0, maximumEnds[index - 1] > offset {
            index -= 1
            let candidate = entries[index]
            if NSLocationInRange(offset, candidate.range),
               best == nil || candidate.range.length < best!.range.length {
                best = candidate
            }
        }
        return best
    }
}

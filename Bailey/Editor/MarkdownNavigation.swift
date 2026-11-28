import Foundation

/// Markdown URLs and explicitly typed filesystem paths have different escaping
/// and root semantics. The originating surface also decides where a location
/// is revealed; both actions use the same Project entry and resource scope.
nonisolated enum MarkdownNavigation: Equatable, Sendable {
    case reader(URL)
    case sourceURL(URL)
    case sourcePath(String)

    /// A leading filename plus numeric source location is a relative file
    /// reference, not a Foundation URL scheme such as "Guide.md".
    /// Explicit schemes otherwise retain their standard URL semantics.
    static func documentURL(_ destination: String) -> URL? {
        guard let url = encodedReference(destination) else { return nil }
        if let scheme = url.scheme, scheme.contains("."),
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
        case .sourcePath: nil
        }
    }

    var fromSource: Bool {
        if case .reader = self { return false }
        return true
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

    /// Match only explicit path-like tokens on the hit physical line. A
    /// quoted path is literal (including %, #, ?, spaces and parentheses).
    /// URLs retain URL syntax, and ordinary prose is not a filesystem query.
    static func literal(at offset: Int, in text: NSString) -> Self? {
        guard offset >= 0, offset < text.length else { return nil }
        var start = 0, end = 0
        text.getLineStart(&start, end: nil, contentsEnd: &end,
                          for: NSRange(location: offset, length: 0))
        guard offset < end else { return nil }
        func delimiter(_ unit: unichar) -> Bool {
            if [60, 62, 34, 39, 96].contains(unit) { return true }
            return Unicode.Scalar(unit).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
        }
        // Work from the actual hit. Long generated lines must not allocate
        // every other token just to recognize one local path.
        var lower = offset
        var upper = offset + 1
        let quoteSet = CharacterSet(charactersIn: "\"'`")
        let previousQuote = text.rangeOfCharacter(from: quoteSet, options: .backwards,
            range: NSRange(location: start, length: offset - start))
        var quoted = false
        if previousQuote.location != NSNotFound {
            let opening = previousQuote.location
            let preceding = opening > start ? text.character(at: opening - 1) : 32
            if delimiter(preceding) || [40, 91, 123, 61].contains(preceding) {
                let quote = text.substring(with: previousQuote)
                let closing = text.range(of: quote, options: [],
                    range: NSRange(location: opening + 1, length: end - opening - 1))
                if closing.location != NSNotFound, offset < closing.location {
                    lower = opening + 1
                    upper = closing.location
                    quoted = true
                }
            }
        }
        if !quoted {
            guard !delimiter(text.character(at: offset)) else { return nil }
            while lower > start, !delimiter(text.character(at: lower - 1)) { lower -= 1 }
            while upper < end, !delimiter(text.character(at: upper)) { upper += 1 }
            while lower < upper, [91, 123, 40].contains(text.character(at: lower)) { lower += 1 }
            var balance = 0
            for index in lower..<upper {
                switch text.character(at: index) {
                case 40: balance += 1
                case 41: balance -= 1
                default: break
                }
            }
            while lower < upper {
                let last = text.character(at: upper - 1)
                if [46, 44, 59, 33, 93, 125].contains(last) { upper -= 1 }
                else if last == 41, balance < 0 { balance += 1; upper -= 1 }
                else { break }
            }
        }
        guard lower <= offset, offset < upper else { return nil }
        let range = NSRange(location: lower, length: upper - lower)
        let token = text.substring(with: range)
        guard !token.isEmpty, !token.utf8.contains(0), !token.contains("\\"),
              !token.hasPrefix("~"), !token.hasPrefix("//") else { return nil }
        let action: MarkdownNavigation
        if let url = MarkdownNavigation.documentURL(token), let scheme = url.scheme?.lowercased(),
           ["https", "http", "mailto", "file"].contains(scheme) {
            guard url.isFileURL || MarkdownInline.isNavigable(url) else { return nil }
            action = .sourceURL(url)
        } else {
            // A URI scheme other than the supported explicit actions is not a
            // literal path, except for a numeric location suffix on a filename.
            let path = MarkdownFileLocation.split(token)?.0 ?? token
            if let colon = path.firstIndex(of: ":"), !path[..<colon].contains("/"),
               let scheme = URL(string: path)?.scheme, !scheme.contains(".") {
                return nil
            }
            let name = (path as NSString).lastPathComponent
            let extensionName = (name as NSString).pathExtension
            guard path.contains("/") || (extensionName.contains(where: \.isLetter) && name != "." && name != "..")
                    || ["README", "LICENSE", "Makefile", "Dockerfile", "AGENTS", "NOTICE"].contains(name) else {
                return nil
            }
            action = .sourcePath(token)
        }
        return Self(range: range, action: action)
    }
}

/// Nested linked images retain their own source actions. An interval lookup
/// chooses the innermost actual token without scanning the whole document on hover.
nonisolated struct MarkdownSourceLinkIndex: Sendable {
    private let entries: [MarkdownSourceLink]
    private let maximumEnds: [Int]

    init(_ entries: [MarkdownSourceLink]) {
        self.entries = entries.sorted { ($0.range.location, -$0.range.length) < ($1.range.location, -$1.range.length) }
        var maximum = 0
        maximumEnds = self.entries.map {
            maximum = max(maximum, NSMaxRange($0.range))
            return maximum
        }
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

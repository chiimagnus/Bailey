import Foundation

/// Compiled root-relative patterns shared by Files and Quick Open.
nonisolated struct FilesExcludeGlob: Hashable, Sendable {
    private static let versionControl = [".git", ".svn", ".hg", ".jj"]
    static let defaults = try! Self((versionControl + [".DS_Store", "Thumbs.db"]).map { "**/" + $0 })

    let patterns: [String]
    private let exclusions: [Pattern]
    private let excludedNames: (exact: Set<String>, folded: Set<String>)
    private let exceptions: [Pattern]
    private let skippedMetadata: (exact: Set<String>, folded: Set<String>)
    var hasExceptions: Bool { !exceptions.isEmpty }

    init(_ patterns: [String]) throws {
        self.patterns = patterns
        var exclusions: [Pattern] = []
        var exceptions: [Pattern] = []
        var named: Set<String> = []
        for source in patterns {
            do {
                let isException = source.drop(while: \.isWhitespace).first == "!"
                let text = isException
                    ? source.drop(while: \.isWhitespace).dropFirst().trimmingCharacters(in: .whitespaces)
                    : source
                for glob in try Self.expand(text[...]) {
                    let value = glob.hasSuffix("/") ? glob.dropLast() : glob[...]
                    let parts = value.split(separator: "/", omittingEmptySubsequences: false)
                    guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                          !value.contains("\\"), !value.utf8.contains(0) else { throw InvalidPattern() }
                    let pattern = try Pattern(parts)
                    if isException {
                        exceptions.append(pattern)
                        named.formUnion(parts.map(String.init))
                    } else {
                        exclusions.append(pattern)
                    }
                }
            } catch {
                throw NSError(domain: "Bailey.FilesExclude", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: String(
                        localized: "Invalid file exclusion pattern: \(source)", table: "Settings"
                    )
                ])
            }
        }
        // Recursive literal exclusions share one component lookup. Preserve
        // the full matcher for wildcard and anchored patterns.
        let simple = exclusions.compactMap(\.recursiveLiteral)
        self.exclusions = exclusions.filter { $0.recursiveLiteral == nil }
        excludedNames = (Set(simple), Set(simple.map { $0.lowercased() }))
        self.exceptions = exceptions
        let metadata = Set(Self.versionControl)
        skippedMetadata = (metadata.subtracting(named), metadata.subtracting(named.map { $0.lowercased() }))
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.patterns == rhs.patterns }
    func hash(into hasher: inout Hasher) { hasher.combine(patterns) }

    func excludes(_ path: String, ignoreCase: Bool = true) -> Bool {
        !isVisible(path, directory: false, ignoreCase: ignoreCase)
    }

    func isVisible(_ path: String, directory: Bool, ignoreCase: Bool) -> Bool {
        let names = ignoreCase ? excludedNames.folded : excludedNames.exact
        guard !exclusions.isEmpty || !names.isEmpty else { return true }
        let parts = Self.components(path, ignoreCase: ignoreCase)
        guard !parts.isEmpty,
              (!names.isEmpty && parts.contains(where: { names.contains(String($0)) }))
                || exclusions.contains(where: { $0.matches(parts, .ancestor, ignoreCase: ignoreCase) })
        else { return true }
        return allowsException(parts, directory: directory, ignoreCase: ignoreCase)
    }

    /// Match children of one root-relative directory prefix (empty at the root).
    func visibilityForChildren(
        of prefix: String, ignoreCase: Bool
    ) -> (_ name: String, _ directory: Bool) -> Bool {
        let fullPath: (String, Bool) -> Bool = { name, directory in
            isVisible(prefix + name, directory: directory, ignoreCase: ignoreCase)
        }
        guard exclusions.isEmpty, exceptions.isEmpty, prefix.isEmpty || prefix.last == "/" else { return fullPath }
        let names = ignoreCase ? excludedNames.folded : excludedNames.exact
        guard !names.isEmpty else { return { _, _ in true } }
        let parentExcluded = Self.components(prefix, ignoreCase: ignoreCase).contains {
            names.contains(String($0))
        }
        return { name, directory in
            // A single ASCII component leaves the trailing slash as its own
            // grapheme. Other names use the exact whole-path matcher.
            guard !name.isEmpty, name.utf8.allSatisfy({ $0 < 128 && $0 != 47 }) else {
                return fullPath(name, directory)
            }
            return !parentExcluded && !names.contains(ignoreCase ? name.lowercased() : name)
        }
    }

    /// A hidden directory can remain visible as a route to an exception, without
    /// restoring its other children. The same rule prunes Quick Open's walker.
    func allowsException(_ path: String, directory: Bool, ignoreCase: Bool) -> Bool {
        allowsException(Self.components(path, ignoreCase: ignoreCase), directory: directory, ignoreCase: ignoreCase)
    }

    private func allowsException(_ parts: [Substring], directory: Bool, ignoreCase: Bool) -> Bool {
        let skipped = ignoreCase ? skippedMetadata.folded : skippedMetadata.exact
        guard !exceptions.isEmpty, !parts.contains(where: { skipped.contains(String($0)) }) else { return false }
        return exceptions.contains {
            $0.matches(parts, .ancestor, ignoreCase: ignoreCase)
                || (directory && $0.matches(parts, .beneath, ignoreCase: ignoreCase))
        }
    }

    private static func components(_ path: String, ignoreCase: Bool) -> [Substring] {
        (ignoreCase ? path.lowercased() : path).split(separator: "/")
    }

    private enum Match { case ancestor, beneath }

    private struct Pattern: Sendable {
        let parts: [Segment]
        let folded: [Segment]

        init(_ parts: [Substring]) throws {
            self.parts = try parts.map(Segment.init)
            folded = try parts.map { try Segment($0.lowercased()[...]) }
        }

        var recursiveLiteral: String? {
            guard parts.count == 2, case .recursive = parts[0], case .literal(let name) = parts[1] else { return nil }
            return name
        }

        func matches(_ path: [Substring], _ mode: Match, ignoreCase: Bool) -> Bool {
            let pattern = ignoreCase ? folded : parts
            if pattern.count == 2, case .recursive = pattern[0], case .literal(let name) = pattern[1] {
                return mode == .beneath || path.contains { $0 == name }
            }
            var matched = [true] + Array(repeating: false, count: path.count)
            for segment in pattern {
                if mode == .beneath, matched[path.count] { return true }
                var next = Array(repeating: false, count: matched.count)
                switch segment {
                case .recursive:
                    next[0] = matched[0]
                    for position in path.indices {
                        next[position + 1] = matched[position + 1] || next[position]
                    }
                default:
                    for position in path.indices where matched[position] {
                        next[position + 1] = segment.matches(path[position])
                    }
                }
                if !next.contains(true) { return false }
                matched = next
            }
            return mode == .ancestor ? matched.dropFirst().contains(true) : matched[path.count]
        }
    }

    private enum Segment: Sendable {
        case recursive
        case literal(String)
        case tokens([Token])

        init(_ source: Substring) throws {
            if source == "**" { self = .recursive; return }
            if !source.contains(where: { "*?[]".contains($0) }) {
                self = .literal(String(source))
                return
            }
            var tokens: [Token] = []
            var remaining = source
            while let char = remaining.popFirst() {
                switch char {
                case "*":
                    if case .star? = tokens.last { continue }
                    tokens.append(.star)
                case "?": tokens.append(.one)
                case "[": tokens.append(try FilesExcludeGlob.readClass(from: &remaining))
                case "]": throw InvalidPattern()
                default: tokens.append(.literal(char))
                }
            }
            self = .tokens(tokens)
        }

        func matches(_ value: Substring) -> Bool {
            switch self {
            case .recursive: return true
            case .literal(let literal): return value == literal
            case .tokens(let tokens):
                var cursor = value.startIndex
                var token = 0
                var star: (token: Int, retry: Substring.Index)?
                while cursor < value.endIndex {
                    if token < tokens.count {
                        if case .star = tokens[token] {
                            star = (token, cursor)
                            token += 1
                            continue
                        }
                        if tokens[token].matches(value[cursor]) {
                            token += 1
                            value.formIndex(after: &cursor)
                            continue
                        }
                    }
                    guard let saved = star else { return false }
                    cursor = value.index(after: saved.retry)
                    star = (saved.token, cursor)
                    token = saved.token + 1
                }
                return tokens.dropFirst(token).allSatisfy { if case .star = $0 { true } else { false } }
            }
        }
    }

    private enum Token: Sendable {
        case star, one, literal(Character), characterSet([ClosedRange<Character>], inverted: Bool)

        func matches(_ value: Character) -> Bool {
            switch self {
            case .star, .one: return true
            case .literal(let character): return character == value
            case .characterSet(let ranges, let inverted):
                return ranges.contains { $0.contains(value) } != inverted
            }
        }
    }

    private struct InvalidPattern: Error {}

    private static func readClass(from remainder: inout Substring) throws -> Token {
        let inverted = remainder.first == "!" || remainder.first == "^"
        if inverted { remainder.removeFirst() }
        var values: [Character] = []
        if remainder.first == "]" { values.append(remainder.removeFirst()) }
        while let value = remainder.popFirst() {
            if value == "]", !values.isEmpty {
                var ranges: [ClosedRange<Character>] = []
                var i = 0
                while i < values.count {
                    if i + 2 < values.count, values[i + 1] == "-" {
                        guard values[i] <= values[i + 2] else { throw InvalidPattern() }
                        ranges.append(values[i]...values[i + 2])
                        i += 3
                    } else {
                        ranges.append(values[i]...values[i])
                        i += 1
                    }
                }
                return .characterSet(ranges, inverted: inverted)
            }
            guard value != "/" else { throw InvalidPattern() }
            values.append(value)
        }
        throw InvalidPattern()
    }

    // Expand independent, non-nested groups. Preserve brackets verbatim so
    // their commas and braces are literals. Bound the total expansion on input.
    private static func expand(_ expression: Substring) throws -> [String] {
        var output = [""]
        var remaining = expression
        var inGroup = false
        var choices: [String] = []
        var text = ""
        func append(_ value: String) {
            if inGroup { text += value }
            else { for index in output.indices { output[index] += value } }
        }
        while let char = remaining.popFirst() {
            switch char {
            case "[":
                let start = remaining.startIndex
                _ = try readClass(from: &remaining)
                append("[" + String(expression[start..<remaining.startIndex]))
            case "{":
                guard !inGroup else { throw InvalidPattern() }
                inGroup = true
            case "," where inGroup:
                choices.append(text)
                text = ""
            case "}":
                guard inGroup else { throw InvalidPattern() }
                choices.append(text)
                guard !choices.contains(""), choices.count <= 256 / output.count else { throw InvalidPattern() }
                output = output.flatMap { prefix in choices.map { prefix + $0 } }
                text = ""
                choices.removeAll()
                inGroup = false
            default:
                append(String(char))
            }
        }
        guard !inGroup else { throw InvalidPattern() }
        return output
    }
}

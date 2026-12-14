import Foundation

/// TOML subset used by Bailey: dotted keys, tables, primitive values,
/// single- and multiline arrays, and comments.
nonisolated enum TOML {
    enum Value: Equatable, Sendable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case array([Value])

        var encoded: String {
            switch self {
            case .string(let value): TOML.quote(value)
            case .number(let value): TOML.number(value)
            case .bool(let value): String(value)
            case .array(let values):
                values.isEmpty ? "[]" : "[\n" + values.map {
                    "    " + $0.encoded.replacingOccurrences(of: "\n", with: "\n    ") + ","
                }.joined(separator: "\n") + "\n]"
            }
        }

        var string: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        var double: Double? {
            if case .number(let n) = self { return n }
            return nil
        }

        var bool: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }

        var strings: [String]? {
            guard case .array(let values) = self else { return nil }
            let strings = values.compactMap(\.string)
            return strings.count == values.count ? strings : nil
        }
    }

    static func parse(at url: URL, matching requestedKey: String? = nil) -> [String: Value]? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var table = ""
        var result: [String: Value] = [:]
        func qualifiedKey(_ key: String) -> String {
            table.isEmpty ? key : "\(table).\(key)"
        }
        forEachStatement(text, including: { line in
            guard let requestedKey else { return true }
            if line.hasPrefix("[") { return true }
            guard let eq = line.firstIndex(of: "=") else { return false }
            return qualifiedKey(line[..<eq].trimmingCharacters(in: .whitespaces)) == requestedKey
        }) { line in
            if line.hasPrefix("["), line.hasSuffix("]") {
                table = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                return
            }
            guard let eq = line.firstIndex(of: "=") else { return }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let qualified = qualifiedKey(key)
            guard !key.isEmpty, requestedKey == nil || requestedKey == qualified else { return }
            let rawValue = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard let value = parseValue(rawValue) else { return }
            result[qualified] = value
        }
        return result
    }

    /// Visit grouped assignments without retaining the document's statements.
    /// A rejected array is still scanned for statement boundaries, but its
    /// contents are never concatenated or decoded.
    static func forEachStatement(_ text: String, including: (Substring) -> Bool = { _ in true },
                                 _ consume: (Substring) -> Void) {
        var pending: String?
        var depth = 0
        let whitespace = CharacterSet.whitespaces
        for scalars in text.unicodeScalars.split(whereSeparator: CharacterSet.newlines.contains) {
            let rawLine = text[scalars.startIndex..<scalars.endIndex]
            var quoted = false
            var escaped = false
            var brackets = 0
            var assignment: String.Index?
            var end = rawLine.endIndex
            let bytes = rawLine.utf8
            scan: for index in bytes.indices {
                let byte = bytes[index]
                if quoted {
                    if escaped { escaped = false }
                    else if byte == 92 { escaped = true } // backslash
                    else if byte == 34 { quoted = false } // quote
                    continue
                }
                switch byte {
                case 35: end = index; break scan // comment
                case 34: quoted = true
                case 91: brackets += 1
                case 93: brackets -= 1
                case 61 where brackets == 0 && assignment == nil: assignment = index
                default: break
                }
            }
            let content = rawLine[..<end].unicodeScalars
            guard let first = content.firstIndex(where: { !whitespace.contains($0) }),
                  let last = content.lastIndex(where: { !whitespace.contains($0) }) else { continue }
            let line = rawLine[first..<content.index(after: last)]

            // A new assignment or table ends an unfinished array.
            if assignment != nil || (line.hasPrefix("[") && line.hasSuffix("]") && parseValue(String(line)) == nil) {
                pending = nil
                depth = 0
            }
            if depth == 0 {
                let include = including(line)
                if let assignment, brackets > 0, !quoted,
                   rawLine[rawLine.index(after: assignment)..<end]
                    .trimmingCharacters(in: .whitespaces).hasPrefix("[") {
                    pending = include ? String(line) : nil
                    depth = brackets
                } else if include {
                    consume(line)
                }
            } else {
                pending?.append("\n")
                pending?.append(contentsOf: line)
                depth += brackets
                if depth <= 0 || quoted {
                    if let pending { consume(pending[...]) }
                    pending = nil
                    depth = 0
                }
            }
        }
    }

    static func parseValue(_ raw: String) -> Value? {
        if raw.hasPrefix("[") {
            var values: [Value] = []
            var token = ""
            var depth = 0
            var quoted = false
            var escaped = false
            var closed = false
            for ch in raw {
                if closed {
                    guard ch.isWhitespace else { return nil }
                    continue
                }
                if quoted {
                    guard !ch.isNewline else { return nil }
                    token.append(ch)
                    if escaped { escaped = false }
                    else if ch == "\\" { escaped = true }
                    else if ch == "\"" { quoted = false }
                    continue
                }
                switch ch {
                case "\"": quoted = true; token.append(ch)
                case "[":
                    depth += 1
                    if depth > 1 { token.append(ch) }
                case "]":
                    depth -= 1
                    guard depth >= 0 else { return nil }
                    if depth == 0 {
                        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !value.isEmpty {
                            guard let item = parseValue(value) else { return nil }
                            values.append(item)
                        }
                        closed = true
                    } else { token.append(ch) }
                case "," where depth == 1:
                    let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !value.isEmpty, let item = parseValue(value) else { return nil }
                    values.append(item)
                    token = ""
                default: token.append(ch)
                }
            }
            return closed && !quoted && depth == 0 ? .array(values) : nil
        }
        if raw.hasPrefix("\"") {
            var out = ""
            var escaped = false
            for index in raw.indices.dropFirst() {
                let ch = raw[index]
                guard !ch.isNewline else { return nil }
                if escaped {
                    switch ch {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    default: out.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    let remainder = raw[raw.index(after: index)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard remainder.isEmpty else { return nil }
                    return .string(out)
                } else {
                    out.append(ch)
                }
            }
            return nil
        }
        let bare = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch bare {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return Double(bare).map(Value.number)
        }
    }

    static func list(_ values: [String]) -> String {
        Value.array(values.map(Value.string)).encoded
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\"", "\\": out.append("\\\(ch)")
            case "\n": out.append("\\n")
            case "\t": out.append("\\t")
            default: out.append(ch)
            }
        }
        return out + "\""
    }

    static func number(_ n: Double) -> String {
        n == n.rounded() && abs(n) < 1e15
            ? String(Int(n)) : String(n)
    }
}

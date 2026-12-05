import Foundation

nonisolated enum XLSXValue: Equatable, Sendable {
    case text(String)
    case number(String)
    case boolean(Bool)
    case error(String)
    case date(raw: String, text: String)
    case formulaWithoutResult

    var displayText: String {
        if case .formulaWithoutResult = self {
            return String(localized: "No saved result", table: "Editor")
        }
        return dataText
    }

    /// Translated preview statuses must not become search results or exported data.
    var dataText: String {
        switch self {
        case .text(let text), .number(let text), .error(let text), .date(_, let text): text
        case .boolean(let value): value ? "TRUE" : "FALSE"
        case .formulaWithoutResult: ""
        }
    }

    static func exactNumber(_ raw: String) -> Bool {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var bytes = input.utf8.makeIterator()
        var current = bytes.next()
        func consumeDigits() -> Int {
            var n = 0
            while let digit = current, (48...57).contains(digit) { n += 1; current = bytes.next() }
            return n
        }
        if current == 43 || current == 45 { current = bytes.next() }
        var digits = consumeDigits()
        if current == 46 { current = bytes.next(); digits += consumeDigits() }
        guard digits > 0 else { return false }
        if current == 69 || current == 101 {
            current = bytes.next()
            if current == 43 || current == 45 { current = bytes.next() }
            guard consumeDigits() > 0 else { return false }
        }
        return current == nil
    }

    /// SpreadsheetML escapes literal control code units and its own escape prefix.
    static func exactText(_ raw: String) throws -> String {
        let result: String
        if raw.contains("_x") {
            let input = Array(raw.utf16)
            var units: [UInt16] = []
            units.reserveCapacity(min(input.count, XLSXPackage.textLimit))
            var i = 0
            while i < input.count {
                if i % 4096 == 0 { try Task.checkCancellation() }
                if i + 6 < input.count, input[i] == 95, input[i + 1] == 120, input[i + 6] == 95 {
                    var value: UInt16 = 0
                    var isHex = true
                    for digit in input[(i + 2)...(i + 5)] {
                        switch digit {
                        case 48...57: value = value * 16 + (digit - 48)
                        case 65...70: value = value * 16 + (digit - 55)
                        case 97...102: value = value * 16 + (digit - 87)
                        default: isHex = false
                        }
                        if !isHex { break }
                    }
                    if isHex {
                        units.append(value)
                        i += 7
                        continue
                    }
                }
                units.append(input[i])
                i += 1
            }
            var remaining = units.makeIterator()
            while let unit = remaining.next() {
                if (0xD800...0xDBFF).contains(unit) {
                    guard let low = remaining.next(), (0xDC00...0xDFFF).contains(low) else { throw XLSXDataError.malformed }
                } else if (0xDC00...0xDFFF).contains(unit) {
                    throw XLSXDataError.malformed
                }
            }
            result = String(decoding: units, as: UTF16.self)
        } else {
            result = raw
        }
        guard result.utf16.count <= XLSXPackage.textLimit else { throw XLSXDataError.limit }
        return result
    }
}

/// A conservative interpretation of date/clock number formats, not an Excel layout engine.
nonisolated enum XLSXDateFormat: Sendable {
    case date, time, dateTime, elapsed

    static func classify(_ id: Int, custom: [Int: String]) -> Self? {
        if let customCode = custom[id] { return classify(customCode) }
        switch id {
        case 14...17: return .date
        case 18...21, 45, 47: return .time
        case 22: return .dateTime
        case 46: return .elapsed
        default: return nil
        }
    }

    private static func classify(_ format: String) -> Self? {
        var quoted = false
        var bracket: String?
        var skipNext = false
        var date = false, monthOrMinute = false, clock = false, elapsed = false
        for char in format.lowercased() {
            if skipNext { skipNext = false; continue }
            if quoted {
                if char == "\"" { quoted = false }
                continue
            }
            if let text = bracket {
                if char == "]" {
                    if ["h", "hh", "m", "mm", "s", "ss"].contains(text) { elapsed = true }
                    else if text.hasPrefix("<") || text.hasPrefix(">") || text.hasPrefix("=") { return nil }
                    bracket = nil
                } else {
                    bracket?.append(char)
                }
                continue
            }
            switch char {
            case "\"": quoted = true
            case "\\", "_", "*": skipNext = true
            case "[": bracket = ""
            case ";", "@", "%", "0", "#", "?": return nil
            case "y", "d": date = true
            case "m": monthOrMinute = true
            case "h", "s": clock = true
            case "a", "p": break // am/pm
            default:
                if char.isLetter { return nil }
            }
        }
        guard !quoted, bracket == nil, !skipNext else { return nil }
        if elapsed { return date ? nil : .elapsed }
        if date && clock { return .dateTime }
        if date || (monthOrMinute && !clock) { return .date }
        return clock ? .time : nil
    }

    func project(_ raw: String, date1904: Bool) -> XLSXValue {
        guard let serial = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              serial.isFinite, serial >= 0, serial < 2_958_466 else { return .number(raw) }
        let absoluteSeconds = Int((serial * 86_400).rounded(.down))
        let days = Int(serial.rounded(.down))
        let withinDay = absoluteSeconds % 86_400
        let time = Self.clock(withinDay)
        if self == .time { return .date(raw: raw, text: time) }
        if self == .elapsed { return .date(raw: raw, text: Self.clock(absoluteSeconds)) }
        let date: String
        if !date1904 && days == 60 {
            date = "1900-02-29"
        } else {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let shifted = !date1904 && days > 60 ? days - 1 : days
            let components = DateComponents(year: date1904 ? 1904 : 1899, month: date1904 ? 1 : 12, day: date1904 ? 1 : 31)
            guard let start = calendar.date(from: components),
                  let offset = calendar.date(byAdding: .day, value: shifted, to: start) else { return .number(raw) }
            let output = calendar.dateComponents([.year, .month, .day], from: offset)
            guard let year = output.year, let month = output.month, let day = output.day, year <= 9999 else {
                return .number(raw)
            }
            date = "\(Self.pad(year, to: 4))-\(Self.pad(month, to: 2))-\(Self.pad(day, to: 2))"
        }
        return .date(raw: raw, text: self == .date ? date : "\(date) \(time)")
    }

    private static func clock(_ seconds: Int) -> String {
        "\(pad(seconds / 3_600, to: 2)):\(pad(seconds / 60 % 60, to: 2)):\(pad(seconds % 60, to: 2))"
    }

    private static func pad(_ value: Int, to width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(width - digits.count, 0)) + digits
    }
}

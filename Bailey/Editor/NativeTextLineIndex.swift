// Adapted from Bailey's former local STTextView line geometry implementation.
// Source license and author attribution: Bailey/Resources/Licenses/LICENSE-sttextview-source.txt
import Foundation

/// UTF-16 line breaks with a Fenwick index; not a rendering engine.
nonisolated struct NativeTextLineIndex {
    enum BreakMode { case native, gitLF }

    private var lineLengths: [Int]
    private var lengths: PrefixSums
    private var nativeOnlyLineEnds: [Bool]
    private var nativeOnlySeparatorCount: Int
    private let breakMode: BreakMode
    private(set) var length: Int

    var lineCount: Int { lineLengths.count }
    var hasNativeOnlySeparators: Bool { nativeOnlySeparatorCount > 0 }

    init(_ text: NSString, breakMode: BreakMode = .native) {
        self.breakMode = breakMode
        length = text.length
        let positions = Self.starts(in: text, from: 0, to: text.length,
                                    breakMode: breakMode)
        lineLengths = positions.enumerated().map { index, start in
            (index + 1 < positions.count ? positions[index + 1] : text.length) - start
        }
        nativeOnlyLineEnds = breakMode == .native ? positions.enumerated().map { index, _ in
            Self.isNativeOnlyTerminator(
                in: text, end: index + 1 < positions.count ? positions[index + 1] : text.length
            )
        } : []
        nativeOnlySeparatorCount = nativeOnlyLineEnds.reduce(0) { $0 + ($1 ? 1 : 0) }
        lengths = PrefixSums(lineLengths)
    }

    /// Git and Tree-sitter count LF only. Stream code units, not Swift
    /// characters or native paragraph terminators.
    init(gitLF text: String) {
        self = Self.prepareGitLF(text)! // Without cancellation construction cannot fail.
    }

    static func prepareGitLF(_ text: String, isCancelled: (() -> Bool)? = nil) -> Self? {
        guard isCancelled?() != true else { return nil }
        var lines: [Int] = []
        var total = 0
        var start = 0
        for unit in text.utf16 {
            total += 1
            if unit == 10 {
                lines.append(total - start)
                start = total
            }
            if total.isMultiple(of: 4_096), isCancelled?() == true { return nil }
        }
        lines.append(total - start)
        guard let prefix = PrefixSums(lines, isCancelled: isCancelled) else { return nil }
        return Self(gitLFLengths: lines, length: total, prefix: prefix)
    }

    private init(gitLFLengths: [Int], length: Int, prefix: PrefixSums) {
        breakMode = .gitLF
        self.length = length
        lineLengths = gitLFLengths
        nativeOnlyLineEnds = []
        nativeOnlySeparatorCount = 0
        lengths = prefix
    }

    /// Share equivalent coordinates without inheriting native break semantics.
    func sharingGitLF() -> Self? {
        guard !hasNativeOnlySeparators else { return nil }
        return Self(gitLFLengths: lineLengths, length: length, prefix: lengths)
    }

    func offset(atLine row: Int) -> Int { lengths.sum(before: row) }

    /// Walk one contiguous range from a single prefix lookup. A caller that
    /// no longer needs widths can stop without visiting the remaining lines.
    func forEachLineRange(in rows: Range<Int>? = nil, _ visit: (_ start: Int, _ end: Int) -> Bool) {
        let rows = rows ?? lineLengths.indices
        var start = offset(atLine: rows.lowerBound)
        for size in lineLengths[rows] {
            let end = start + size
            guard visit(start, end) else { return }
            start = end
        }
    }

    func nativeOnlyLineEndOffsets() -> [Int] {
        guard hasNativeOnlySeparators else { return [] }
        var result: [Int] = []
        result.reserveCapacity(nativeOnlySeparatorCount)
        var offset = 0
        for (length, nativeOnly) in zip(lineLengths, nativeOnlyLineEnds) {
            offset += length
            if nativeOnly { result.append(offset) }
        }
        return result
    }

    func row(at offset: Int) -> Int { min(lengths.containing(offset), lineCount - 1) }

    func utf16Coordinate(at offset: Int) -> (row: Int, byteColumn: Int)? {
        guard offset >= 0, offset <= length else { return nil }
        let row = row(at: offset)
        return (row, (offset - self.offset(atLine: row)) * 2)
    }

    @discardableResult
    mutating func replace(in range: NSRange, replacementLength: Int,
                          text: NSString) -> (replaced: Range<Int>, inserted: Range<Int>) {
        precondition(range.location >= 0 && range.length >= 0 && NSMaxRange(range) <= length)
        let originalCount = lineCount, touched = row(at: range.location)
        let newRange = NSRange(location: range.location, length: replacementLength)
        // An edit strictly inside one existing line, away from either half of
        // CRLF, can't change its boundaries unless it inserts a line separator.
        // This avoids re-scanning megabytes to re-prove a known physical line.
        // A nonempty final physical line has no terminator (otherwise the
        // line index would contain an empty EOF row). Its last glyph is safe.
        let bodyEnd = touched == lineCount - 1 ? length : offset(atLine: touched + 1) - 2
        if range.location > offset(atLine: touched), NSMaxRange(range) <= bodyEnd,
           text.rangeOfCharacter(from: .newlines, options: [], range: newRange).location == NSNotFound {
            let delta = replacementLength - range.length
            lineLengths[touched] += delta
            lengths.add(delta, at: touched)
            length += delta
            return (touched..<(touched + 1), touched..<(touched + 1))
        }
        let first = max(0, touched - 1)
        let last = min(originalCount, row(at: NSMaxRange(range)) + 2)
        let oldEnd = last < originalCount ? offset(atLine: last) : length
        let delta = replacementLength - range.length
        let end = oldEnd + delta
        let inserted = Self.starts(in: text, from: offset(atLine: first), to: end,
                                   includesEnd: last == originalCount,
                                   breakMode: breakMode)
        let newLengths = inserted.enumerated().map { index, start in
            (index + 1 < inserted.count ? inserted[index + 1] : end) - start
        }
        let newNativeOnlyEnds = breakMode == .native ? inserted.enumerated().map { index, _ in
            Self.isNativeOnlyTerminator(
                in: text, end: index + 1 < inserted.count ? inserted[index + 1] : end
            )
        } : []
        if breakMode == .native {
            let removed = nativeOnlyLineEnds[first..<last].reduce(0) { $0 + ($1 ? 1 : 0) }
            let added = newNativeOnlyEnds.reduce(0) { $0 + ($1 ? 1 : 0) }
            nativeOnlySeparatorCount += added - removed
        }
        if newLengths.count == last - first {
            for (offset, value) in newLengths.enumerated() {
                let row = first + offset
                let shift = value - lineLengths[row]
                lineLengths[row] = value
                lengths.add(shift, at: row)
                if breakMode == .native { nativeOnlyLineEnds[row] = newNativeOnlyEnds[offset] }
            }
        } else {
            lineLengths.replaceSubrange(first..<last, with: newLengths)
            lengths = PrefixSums(lineLengths)
            if breakMode == .native {
                nativeOnlyLineEnds.replaceSubrange(first..<last, with: newNativeOnlyEnds)
            }
        }
        length = text.length
        return (first..<last, first..<(first + newLengths.count))
    }

    private struct PrefixSums {
        private var tree: [Int]

        init(_ values: [Int]) {
            self = Self(values, isCancelled: nil)!
        }

        init?(_ values: [Int], isCancelled: (() -> Bool)?) {
            guard isCancelled?() != true else { return nil }
            tree = Array(repeating: 0, count: values.count + 1)
            let complete = tree.withUnsafeMutableBufferPointer { buffer in
                values.withUnsafeBufferPointer { input in
                    for row in input.indices {
                        if row.isMultiple(of: 4_096), isCancelled?() == true { return false }
                        let index = row + 1
                        buffer[index] += input[row]
                        let parent = index + (index & -index)
                        if parent < buffer.count { buffer[parent] += buffer[index] }
                    }
                    return true
                }
            }
            guard complete, isCancelled?() != true else { return nil }
        }

        func sum(before row: Int) -> Int {
            var index = row
            var result = 0
            while index > 0 {
                result += tree[index]
                index -= index & -index
            }
            return result
        }

        func containing(_ offset: Int) -> Int {
            var index = 0
            var covered = 0
            var step = 1
            while step < tree.count { step <<= 1 }
            step >>= 1
            while step > 0 {
                let next = index + step
                if next < tree.count && covered + tree[next] <= offset {
                    index = next
                    covered += tree[next]
                }
                step >>= 1
            }
            return index
        }

        mutating func add(_ delta: Int, at row: Int) {
            guard delta != 0 else { return }
            var index = row + 1
            while index < tree.count {
                tree[index] += delta
                index += index & -index
            }
        }
    }

    private static func isNativeOnlyTerminator(in text: NSString, end: Int) -> Bool {
        guard end > 0 else { return false }
        switch text.character(at: end - 1) {
        case 0x0D, 0x85, 0x2028, 0x2029: return true
        default: return false
        }
    }

    private static func starts(in text: NSString, from start: Int, to end: Int,
                               includesEnd: Bool = true,
                               breakMode: BreakMode) -> [Int] {
        var result = [start]
        if breakMode == .gitLF {
            for offset in start..<end where text.character(at: offset) == 10 {
                let following = offset + 1
                if following < end || (includesEnd && following == text.length) {
                    result.append(following)
                }
            }
            return result
        }
        var offset = start
        while offset < end {
            var lineEnd = 0
            var contentsEnd = 0
            text.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd,
                              for: NSRange(location: offset, length: 0))
            if lineEnd < end || (includesEnd && lineEnd == text.length && lineEnd > contentsEnd) {
                result.append(lineEnd)
            }
            offset = lineEnd
        }
        return result
    }
}

// Adapted from Bailey's former local STTextView line geometry implementation.
// Source license and author attribution: Bailey/Resources/Licenses/LICENSE-sttextview-source.txt
import Foundation

/// LF coordinates are shared by Git and Tree-sitter, not TextKit paragraphs.
nonisolated enum GitLFScan {
    private static let blockSize = 4_096

    static func scan(_ text: String, isCancelled: (() -> Bool)? = nil,
                     _ visit: (String.Index, Int) -> Void) -> Int? {
        if text.isContiguousUTF8 {
            guard isCancelled?() != true else { return nil }
            let bytes = text.utf8
            let end = bytes.endIndex
            var index = bytes.startIndex
            var offset = 0
            while index < end {
                let stop = bytes.index(index, offsetBy: blockSize, limitedBy: end) ?? end
                while index < stop {
                    let byte = bytes[index]
                    if byte == 10 { visit(index, offset) }
                    // Count only scalar leaders; a non-BMP scalar is two UTF-16 units.
                    if byte < 128 || byte >= 192 { offset += byte < 240 ? 1 : 2 }
                    bytes.formIndex(after: &index)
                }
                if isCancelled?() == true { return nil }
            }
            return offset
        }

        // Foreign Swift strings use UTF-16 indices. Read contiguous blocks of
        // the existing Cocoa backing, resolving a Swift index only at each LF.
        let source = text as NSString
        let units = text.utf16
        let start = units.startIndex
        let complete = scanUTF16(source, in: 0..<source.length, isCancelled: isCancelled) { offset in
            visit(units.index(start, offsetBy: offset), offset)
        }
        return complete ? source.length : nil
    }

    @discardableResult
    static func scanUTF16(_ text: NSString, in range: Range<Int>, isCancelled: (() -> Bool)? = nil,
                          _ visit: (Int) -> Void) -> Bool {
        guard isCancelled?() != true else { return false }
        guard !range.isEmpty else { return true }
        let capacity = min(blockSize, range.count)
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: capacity) { buffer in
            for start in stride(from: range.lowerBound, to: range.upperBound, by: capacity) {
                let count = min(capacity, range.upperBound - start)
                text.getCharacters(buffer.baseAddress!, range: NSRange(location: start, length: count))
                for index in 0..<count where buffer[index] == 10 { visit(start + index) }
                if isCancelled?() == true { return false }
            }
            return true
        }
    }
}

/// Physical UTF-16 rows in bounded blocks; individual edits do not rebuild the document index.
nonisolated struct NativeTextLineIndex {
    enum BreakMode { case native, gitLF }

    private var rows: RowBlocks
    private var nativeOnlySeparatorCount: Int
    private let breakMode: BreakMode
    private(set) var length: Int

    var lineCount: Int { rows.count }
    var hasNativeOnlySeparators: Bool { nativeOnlySeparatorCount > 0 }

    init(_ text: NSString, breakMode: BreakMode = .native) {
        self.breakMode = breakMode
        length = text.length
        var builder = RowBlocks.Builder()
        var flags = 0
        Self.scan(in: text, from: 0, to: length, includesEnd: true, breakMode: breakMode) { size, native in
            builder.append(size, nativeOnly: native)
            if native { flags += 1 }
        }
        rows = builder.finish()
        nativeOnlySeparatorCount = flags
    }

    /// Git and Tree-sitter count LF only. Stream code units, not Swift
    /// characters or native paragraph terminators.
    init(gitLF text: String) {
        self = Self.prepareGitLF(text)! // Without cancellation construction cannot fail.
    }

    static func prepareGitLF(_ text: String, isCancelled: (() -> Bool)? = nil) -> Self? {
        var builder = RowBlocks.Builder()
        var start = 0
        guard let total = GitLFScan.scan(text, isCancelled: isCancelled, { _, offset in
            let following = offset + 1
            builder.append(following - start)
            start = following
        }) else { return nil }
        builder.append(total - start)
        let rows = builder.finish()
        guard isCancelled?() != true else { return nil }
        return Self(gitRows: rows, length: total)
    }

    private init(gitRows: RowBlocks, length: Int) {
        breakMode = .gitLF
        self.length = length
        rows = gitRows
        nativeOnlySeparatorCount = 0
    }

    /// Share equivalent coordinates without inheriting native break semantics.
    func sharingGitLF() -> Self? {
        guard !hasNativeOnlySeparators else { return nil }
        return Self(gitRows: rows, length: length)
    }

    func offset(atLine row: Int) -> Int { rows.unit(before: row) }

    func forEachLineRange(in range: Range<Int>? = nil, _ visit: (_ start: Int, _ end: Int) -> Bool) {
        rows.walk(range ?? 0..<lineCount) { start, end, _ in visit(start, end) }
    }

    func forEachLineRangeReversed(_ visit: (Int, Int, Int) -> Bool) {
        rows.walkBack(from: length, visit)
    }

    func nativeOnlyLineEndOffsets() -> [Int] {
        guard hasNativeOnlySeparators else { return [] }
        var result: [Int] = []
        result.reserveCapacity(nativeOnlySeparatorCount)
        rows.walk(0..<lineCount) { _, end, native in
            if native { result.append(end) }
            return true
        }
        return result
    }

    func row(at offset: Int) -> Int { rows.row(at: offset) }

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
            rows.adjust(at: touched, units: delta)
            length += delta
            return (touched..<(touched + 1), touched..<(touched + 1))
        }
        let first = max(0, touched - 1)
        let last = min(originalCount, row(at: NSMaxRange(range)) + 2)
        let oldEnd = last < originalCount ? offset(atLine: last) : length
        let delta = replacementLength - range.length
        let end = oldEnd + delta
        if breakMode == .native {
            rows.walk(first..<last) { _, _, native in
                if native { nativeOnlySeparatorCount -= 1 }
                return true
            }
        }
        var newLengths: [Int] = []
        Self.scan(in: text, from: offset(atLine: first), to: end,
                  includesEnd: last == originalCount, breakMode: breakMode) { size, native in
            newLengths.append(RowBlocks.encoded(size, nativeOnly: native))
            if native { nativeOnlySeparatorCount += 1 }
        }
        rows.splice(first..<last, newLengths)
        length = text.length
        return (first..<last, first..<(first + newLengths.count))
    }

    /// Each block stores physical UTF-16 ends. The sign marks an end that
    /// Tree-sitter/Git do not count. Prefix sums measure blocks, not each row.
    private struct RowBlocks {
        private static let target = 96
        private static let minimum = 48
        private static let maximum = 144
        private struct Block {
            var ends: [Int]
            var count: Int { ends.count }
            var length: Int { end(before: count) }

            func end(before row: Int) -> Int { row == 0 ? 0 : Self.offset(ends[row - 1]) }
            func line(at row: Int) -> Int {
                Self.encode(end(before: row + 1) - end(before: row), nativeOnly: ends[row] < 0)
            }
            func row(at unit: Int) -> Int {
                var low = 0, high = count
                while low < high {
                    let mid = (low + high) >> 1
                    if Self.offset(ends[mid]) <= unit { low = mid + 1 } else { high = mid }
                }
                return min(low, count - 1)
            }
            static func offset(_ packed: Int) -> Int { packed >= 0 ? packed : ~packed }
            static func encode(_ length: Int, nativeOnly: Bool) -> Int { nativeOnly ? ~length : length }

            init(ends: [Int]) { self.ends = ends }

            init<S: Collection>(_ lines: S) where S.Element == Int {
                var end = 0
                ends = lines.map { length in
                    end += Self.offset(length)
                    return Self.encode(end, nativeOnly: length < 0)
                }
            }

            mutating func adjust(at row: Int, units: Int) {
                if units != 0 {
                    for i in row..<ends.count {
                        if ends[i] < 0 { ends[i] -= units } else { ends[i] += units }
                    }
                }
            }

            mutating func splice(_ range: Range<Int>, _ lines: [Int]) {
                var end = end(before: range.lowerBound)
                let original = self.end(before: range.upperBound)
                let replacement = lines.map { length in
                    end += Self.offset(length)
                    return Self.encode(end, nativeOnly: length < 0)
                }
                ends.replaceSubrange(range, with: replacement)
                adjust(at: range.lowerBound + replacement.count, units: end - original)
            }
        }

        private var blocks: [Block]
        private var sums: PrefixMeasures
        private(set) var count: Int

        struct Builder {
            private var blocks: [Block] = []
            private var ends: [Int] = []
            private var end = 0
            private var count = 0

            mutating func append(_ size: Int, nativeOnly: Bool = false) {
                if ends.isEmpty { ends.reserveCapacity(RowBlocks.target) }
                count += 1
                end += size
                ends.append(Block.encode(end, nativeOnly: nativeOnly))
                if ends.count == RowBlocks.target { closeBlock() }
            }
            private mutating func closeBlock() {
                blocks.append(Block(ends: ends))
                ends = []
                end = 0
            }
            mutating func finish() -> RowBlocks {
                if !ends.isEmpty { closeBlock() }
                return RowBlocks(blocks: blocks, count: count)
            }
        }

        private init(blocks: [Block], count: Int) {
            self.blocks = blocks
            self.count = count
            sums = PrefixMeasures(blocks.map { .init(rows: $0.count, units: $0.length) })
        }

        private func blockAt(row: Int) -> (block: Int, row: Int, units: Int) {
            if blocks.count == 1 { return (0, row, 0) }
            // The usual initial partition needs one prefix lookup. If edits
            // moved this row to another block, locate by measured row counts.
            let likely = min(row / Self.target, blocks.count - 1)
            let prefix = sums.before(likely)
            let local = row - prefix.rows
            if (0..<blocks[likely].count).contains(local) { return (likely, local, prefix.units) }
            let (block, covered) = sums.locating(row, byRow: true)
            return (block, row - covered.rows, covered.units)
        }

        func unit(before row: Int) -> Int {
            guard row < count else { return sums.total.units }
            let at = blockAt(row: row)
            return at.units + blocks[at.block].end(before: at.row)
        }
        func row(at unit: Int) -> Int {
            if blocks.count == 1 { return blocks[0].row(at: unit) }
            let (block, covered) = sums.locating(unit, byRow: false)
            guard block < blocks.count else { return count - 1 }
            return covered.rows + blocks[block].row(at: unit - covered.units)
        }
        func walk(_ rows: Range<Int>, _ visit: (Int, Int, Bool) -> Bool) {
            guard !rows.isEmpty else { return }
            let at = blockAt(row: rows.lowerBound)
            var base = at.units, remaining = rows.count
            for b in at.block..<blocks.count {
                let block = blocks[b]
                let first = b == at.block ? at.row : 0
                let take = min(remaining, block.count - first)
                var start = base + block.end(before: first)
                for row in first..<(first + take) {
                    let end = base + block.end(before: row + 1)
                    guard visit(start, end, block.ends[row] < 0) else { return }
                    start = end
                }
                remaining -= take
                if remaining == 0 { return }
                base += block.length
            }
        }

        func walkBack(from length: Int, _ visit: (Int, Int, Int) -> Bool) {
            var end = length, row = count
            for block in blocks.reversed() {
                for local in block.ends.indices.reversed() {
                    row -= 1
                    let start = end - Block.offset(block.line(at: local))
                    guard visit(row, start, end) else { return }
                    end = start
                }
            }
        }

        static func encoded(_ length: Int, nativeOnly: Bool) -> Int { Block.encode(length, nativeOnly: nativeOnly) }

        mutating func adjust(at row: Int, units: Int) {
            guard units != 0 else { return }
            let at = blockAt(row: row)
            blocks[at.block].adjust(at: at.row, units: units)
            sums.add(rows: 0, units: units, at: at.block)
        }

        mutating func splice(_ range: Range<Int>, _ replacement: [Int]) {
            let first = blockAt(row: range.lowerBound)
            let last = blockAt(row: range.upperBound - 1)
            let shift = replacement.count - range.count
            let result = blocks[first.block].count + shift
            count += shift
            if first.block == last.block, result <= Self.maximum,
               result >= Self.minimum || blocks.count == 1 {
                let previous = blocks[first.block].length
                blocks[first.block].splice(first.row..<(last.row + 1), replacement)
                sums.add(rows: shift, units: blocks[first.block].length - previous, at: first.block)
                return
            }

            var lo = first.block, hi = last.block
            var leftCount = first.row, rightCount = blocks[hi].count - (last.row + 1)
            if leftCount + replacement.count + rightCount < Self.minimum {
                // Join with a neighbor instead of leaving tiny fragments after
                // a growing series of small pastes and deletes.
                if lo > 0 { lo -= 1; leftCount += blocks[lo].count }
                else if hi + 1 < blocks.count { hi += 1; rightCount += blocks[hi].count }
            }
            let left = blocks[lo...first.block].flatMap { block in
                (0..<block.count).map { block.line(at: $0) }
            }.prefix(leftCount)
            let right = blocks[last.block...hi].flatMap { block in
                (0..<block.count).map { block.line(at: $0) }
            }.suffix(rightCount)
            let total = leftCount + replacement.count + rightCount
            let blockCount = max(1, (total + Self.target - 1) / Self.target)
            var next: [Block] = []
            var buffer: [Int] = []
            var goal = total / blockCount
            var seen = 0
            buffer.reserveCapacity(goal)
            func emit(_ line: Int) {
                buffer.append(line)
                if buffer.count == goal {
                    next.append(Block(buffer))
                    seen += goal
                    buffer.removeAll(keepingCapacity: true)
                    if next.count < blockCount { goal = (total - seen) / (blockCount - next.count) }
                }
            }
            left.forEach(emit)
            replacement.forEach(emit)
            right.forEach(emit)
            blocks.replaceSubrange(lo...hi, with: next)
            sums = PrefixMeasures(blocks.map { .init(rows: $0.count, units: $0.length) })
        }
    }

    private struct PrefixMeasures {
        struct Measure {
            var rows = 0
            var units = 0

            static func += (lhs: inout Measure, rhs: Measure) {
                lhs.rows += rhs.rows
                lhs.units += rhs.units
            }
        }
        private var tree: [Measure]
        private let step: Int
        private(set) var total = Measure()

        init(_ measures: [Measure]) {
            step = 1 << (Int.bitWidth - 1 - measures.count.leadingZeroBitCount)
            tree = Array(repeating: .init(), count: measures.count + 1)
            for i in measures.indices {
                total += measures[i]
                let index = i + 1
                tree[index] += measures[i]
                let parent = index + (index & -index)
                if parent < tree.count { tree[parent] += tree[index] }
            }
        }

        func before(_ end: Int) -> Measure {
            var index = end
            var covered = Measure()
            while index > 0 {
                covered += tree[index]
                index -= index & -index
            }
            return covered
        }

        func locating(_ value: Int, byRow: Bool) -> (Int, Measure) {
            var index = 0, step = step
            var covered = Measure()
            while step > 0 {
                let next = index + step
                if next < tree.count {
                    let candidate = tree[next]
                    if byRow ? covered.rows + candidate.rows <= value : covered.units + candidate.units <= value {
                        index = next
                        covered += candidate
                    }
                }
                step >>= 1
            }
            return (index, covered)
        }

        mutating func add(rows: Int, units: Int, at block: Int) {
            guard rows != 0 || units != 0 else { return }
            let change = Measure(rows: rows, units: units)
            total += change
            var index = block + 1
            while index < tree.count {
                tree[index] += change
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

    private static func scan(in text: NSString, from start: Int, to end: Int,
                             includesEnd: Bool, breakMode: BreakMode,
                             _ append: (Int, Bool) -> Void) {
        let length = text.length
        var previous = start
        func emit(_ following: Int) {
            append(following - previous, breakMode == .native && isNativeOnlyTerminator(in: text, end: following))
            previous = following
        }
        switch breakMode {
        case .gitLF:
            GitLFScan.scanUTF16(text, in: start..<end) { offset in
                let following = offset + 1
                if following < end || (includesEnd && following == length) { emit(following) }
            }
        case .native:
            var offset = start
            while offset < end {
                var lineEnd = 0
                var contentsEnd = 0
                text.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd,
                                  for: NSRange(location: offset, length: 0))
                if lineEnd < end || (includesEnd && lineEnd == length && lineEnd > contentsEnd) { emit(lineEnd) }
                offset = lineEnd
            }
        }
        emit(end)
    }
}

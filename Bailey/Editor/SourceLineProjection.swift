import Foundation

/// Physical source rows remain canonical. Collapsed rows only change their view position.
nonisolated struct SourceLineProjection: Sendable {
    let sourceLineCount: Int
    private let hidden: [Range<Int>]
    private let prefix: [Int]

    init(sourceLineCount: Int, hidden: [Range<Int>]) {
        self.sourceLineCount = sourceLineCount
        self.hidden = hidden
        var total = 0
        prefix = hidden.map { total += $0.count; return total }
    }

    var hiddenSourceRows: [Range<Int>] { hidden }

    var visibleLineCount: Int { max(1, sourceLineCount - (prefix.last ?? 0)) }

    func displayRow(forSourceRow row: Int) -> Int {
        var low = 0, high = hidden.count
        while low < high {
            let mid = (low + high) / 2
            if hidden[mid].upperBound <= row { low = mid + 1 } else { high = mid }
        }
        let preceding = low == 0 ? 0 : prefix[low - 1]
        if low < hidden.count, hidden[low].contains(row) {
            return max(0, hidden[low].lowerBound - preceding - 1)
        }
        return max(0, row - preceding)
    }

    func sourceRow(forDisplayRow row: Int) -> Int {
        let row = min(max(0, row), visibleLineCount - 1)
        var low = 0, high = sourceLineCount
        while low < high {
            let mid = (low + high) / 2
            if displayRow(forSourceRow: mid) < row { low = mid + 1 } else { high = mid }
        }
        return min(low, max(0, sourceLineCount - 1))
    }
}

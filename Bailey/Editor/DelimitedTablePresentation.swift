import Foundation

nonisolated struct DelimitedTablePresentation: Sendable {
    struct Sort: Hashable, Sendable {
        let column: Int
        let ascending: Bool
    }

    struct Configuration: Hashable, Sendable {
        var filters: [Int: String] = [:]
        var sort: [Sort] = []

        func restricted(to columnCount: Int) -> Self {
            Self(filters: filters.filter { (0..<columnCount).contains($0.key) },
                 sort: sort.filter { (0..<columnCount).contains($0.column) })
        }
    }

    enum Rows: RandomAccessCollection, Equatable, Sendable {
        case consecutive(Range<Int>)
        case indexed([Int])

        var startIndex: Int { 0 }
        var endIndex: Int {
            switch self {
            case .consecutive(let records): records.count
            case .indexed(let records): records.count
            }
        }

        subscript(index: Int) -> Int {
            switch self {
            case .consecutive(let records): records[records.lowerBound + index]
            case .indexed(let records): records[index]
            }
        }

        func firstIndex(of record: Int) -> Int? {
            switch self {
            case .consecutive(let records): records.contains(record) ? record - records.lowerBound : nil
            case .indexed(let records): records.firstIndex(of: record)
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.consecutive(let a), .consecutive(let b)): a == b || (a.isEmpty && b.isEmpty)
            case (.indexed(let a), .indexed(let b)): a == b
            default: lhs.count == rhs.count && lhs.elementsEqual(rhs)
            }
        }
    }

    struct Cell: Hashable, Sendable {
        let row: Int
        let column: Int
    }

    struct Matches: RandomAccessCollection, Equatable, Sendable {
        // Find only visits displayed columns. Every record contains at least
        // one field, so maximumFields × maximumColumns fits in UInt32.
        private var positions: [UInt32] = []
        var startIndex: Int { positions.startIndex }
        var endIndex: Int { positions.endIndex }

        subscript(index: Int) -> Cell {
            let position = Int(positions[index])
            let width = DelimitedTableIndex.maximumColumns
            return Cell(row: position / width, column: position % width)
        }

        fileprivate mutating func append(row: Int, column: Int) {
            positions.append(UInt32(row * DelimitedTableIndex.maximumColumns + column))
        }

        func index(atOrAfter cell: Cell) -> Int {
            guard cell.row >= 0 else { return startIndex }
            guard cell.row < DelimitedTableIndex.maximumFields else { return endIndex }
            let width = DelimitedTableIndex.maximumColumns
            // Out-of-row caret columns mean the beginning of this row or
            // the next row, preserving the original tuple insertion point.
            let position = UInt32(cell.row * width + Swift.min(Swift.max(0, cell.column), width))
            var low = startIndex, high = endIndex
            while low < high {
                let middle = low + (high - low) / 2
                if positions[middle] < position { low = middle + 1 }
                else { high = middle }
            }
            return low
        }
    }

    struct Selection: Hashable, Sendable {
        struct Block: Hashable, Sendable {
            var rows: IndexSet
            var columns: IndexSet

            func contains(_ cell: Cell) -> Bool { rows.contains(cell.row) && columns.contains(cell.column) }
        }

        private(set) var blocks: [Block] = []
        private(set) var anchor: Cell?
        private(set) var caret: Cell?

        mutating func select(_ cell: Cell, extending: Bool = false, adding: Bool = false,
                             rows: Range<Int>? = nil, columns: Range<Int>? = nil) {
            let origin = extending ? anchor ?? cell : cell
            if extending, !blocks.isEmpty { blocks.removeLast() }
            else if !adding { blocks.removeAll(keepingCapacity: true) }
            blocks.append(Block(rows: IndexSet(integersIn: rows ?? min(origin.row, cell.row)..<(max(origin.row, cell.row) + 1)),
                                columns: IndexSet(integersIn: columns ?? min(origin.column, cell.column)..<(max(origin.column, cell.column) + 1))))
            anchor = origin
            caret = cell
        }

        func contains(_ cell: Cell) -> Bool { blocks.contains { $0.contains(cell) } }

        var rows: IndexSet {
            blocks.reduce(into: IndexSet()) { $0.formUnion($1.rows) }
        }

        var columns: IndexSet {
            blocks.reduce(into: IndexSet()) { $0.formUnion($1.columns) }
        }

        func columns(in row: Int) -> IndexSet {
            blocks.reduce(into: IndexSet()) { columns, block in
                if block.rows.contains(row) { columns.formUnion(block.columns) }
            }
        }

        mutating func remapRows(from previous: Rows, to current: Rows) {
            guard !blocks.isEmpty else { return }
            let positions: [Int: Int]?
            switch current {
            case .consecutive: positions = nil
            case .indexed: positions = Dictionary(uniqueKeysWithValues: current.enumerated().lazy.map { ($0.element, $0.offset) })
            }
            func displayed(_ sourceRow: Int) -> Int? {
                if let positions { return positions[sourceRow] }
                return current.firstIndex(of: sourceRow)
            }
            func project(_ cell: Cell?) -> Cell? {
                guard let cell, previous.indices.contains(cell.row), let row = displayed(previous[cell.row]) else { return nil }
                return Cell(row: row, column: cell.column)
            }
            blocks = blocks.compactMap { block in
                var rows = IndexSet()
                if case .consecutive(let old) = previous, case .consecutive(let new) = current {
                    for selected in block.rows.rangeView where selected.lowerBound < old.count {
                        let lower = max(old.lowerBound + selected.lowerBound, new.lowerBound)
                        let upper = min(old.lowerBound + min(selected.upperBound, old.count), new.upperBound)
                        if lower < upper {
                            rows.insert(integersIn: (lower - new.lowerBound)..<(upper - new.lowerBound))
                        }
                    }
                } else {
                    for row in block.rows where previous.indices.contains(row) {
                        if let next = displayed(previous[row]) { rows.insert(next) }
                    }
                }
                return rows.isEmpty ? nil : Block(rows: rows, columns: block.columns)
            }
            let first = blocks.first.flatMap { block in
                block.rows.first.flatMap { row in block.columns.first.map { Cell(row: row, column: $0) } }
            }
            caret = project(caret) ?? first
            anchor = project(anchor) ?? caret
        }

        mutating func remapColumns(_ indexes: [Int: Int]) {
            func project(_ cell: Cell?) -> Cell? {
                guard let cell, let column = indexes[cell.column] else { return nil }
                return Cell(row: cell.row, column: column)
            }
            blocks = blocks.compactMap { block in
                let columns = IndexSet(block.columns.compactMap { indexes[$0] })
                return columns.isEmpty ? nil : Block(rows: block.rows, columns: columns)
            }
            caret = project(caret) ?? blocks.first.flatMap { block in
                block.rows.first.flatMap { row in block.columns.first.map { Cell(row: row, column: $0) } }
            }
            anchor = project(anchor) ?? caret
        }
    }

    struct FieldScope: Sendable {
        let rows: Rows?
        let columns: IndexSet
        let selection: Selection?

        func visit(in index: DelimitedTableIndex, _ visit: (Int, IndexSet) throws -> Void) throws {
            let count = rows?.count ?? max(0, index.records.count - 1)
            let offsets = selection?.rows ?? IndexSet(integersIn: 0..<count)
            for offset in offsets {
                try Task.checkCancellation()
                guard (0..<count).contains(offset) else { continue }
                let record = rows?[offset] ?? offset + 1
                guard record > 0, index.records.indices.contains(record) else { continue }
                let selected = selection.map { $0.columns(in: offset).intersection(columns) } ?? columns
                if !selected.isEmpty { try visit(record, selected) }
            }
        }

        func contains(_ cell: Cell, in index: DelimitedTableIndex) -> Bool {
            guard cell.row > 0, index.records.indices.contains(cell.row), columns.contains(cell.column) else { return false }
            let offset: Int
            if let rows {
                guard let displayed = rows.firstIndex(of: cell.row) else { return false }
                offset = displayed
            } else {
                offset = cell.row - 1
            }
            return selection?.contains(Cell(row: offset, column: cell.column)) ?? true
        }
    }

    struct Occurrence: Sendable, Equatable {
        let cell: Cell
        let range: NSRange
    }

    let id = UUID()
    let configuration: Configuration
    let rows: Rows

    @concurrent static func evaluate(
        source: String, index: DelimitedTableIndex, configuration requested: Configuration
    ) async throws -> Self {
        try Task.checkCancellation()
        let configuration = requested.restricted(to: index.columnCount)
        let sourceRows = min(1, index.records.count)..<index.records.count
        let filters = configuration.filters.filter { !$0.value.isEmpty }
        if filters.isEmpty && configuration.sort.isEmpty {
            return Self(configuration: requested, rows: .consecutive(sourceRows))
        }

        let text = source as NSString
        var rows = Rows.consecutive(sourceRows)
        if !filters.isEmpty {
            var consecutive = sourceRows.lowerBound..<sourceRows.lowerBound
            var scattered: [Int]?
            for row in sourceRows {
                if row.isMultiple(of: 1024) { try Task.checkCancellation() }
                guard filters.allSatisfy({ column, query in
                    value(in: text, index: index, record: row, column: column)
                        .range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                }) else { continue }
                if scattered != nil {
                    scattered!.append(row)
                } else if consecutive.isEmpty {
                    consecutive = row..<(row + 1)
                } else if consecutive.upperBound == row {
                    consecutive = consecutive.lowerBound..<(row + 1)
                } else {
                    // Only the first actual gap requires storing row numbers.
                    var records: [Int] = []
                    records.reserveCapacity(sourceRows.count)
                    records.append(contentsOf: consecutive)
                    records.append(row)
                    scattered = records
                }
            }
            rows = scattered.map(Rows.indexed) ?? .consecutive(consecutive)
        }
        if !configuration.sort.isEmpty {
            var decorated: [(row: Int, keys: [String])] = []
            decorated.reserveCapacity(rows.count)
            for (offset, row) in rows.enumerated() {
                if offset.isMultiple(of: 1024) { try Task.checkCancellation() }
                decorated.append((row, configuration.sort.map {
                    value(in: text, index: index, record: row, column: $0.column)
                }))
            }
            var comparisons = 0
            try decorated.sort { left, right in
                comparisons += 1
                if comparisons.isMultiple(of: 16_384) { try Task.checkCancellation() }
                for (offset, sort) in configuration.sort.enumerated() {
                    let result = left.keys[offset].localizedStandardCompare(right.keys[offset])
                    if result != .orderedSame { return result == (sort.ascending ? .orderedAscending : .orderedDescending) }
                }
                return left.row < right.row
            }
            switch rows {
            case .consecutive(let records) where decorated.enumerated().allSatisfy({
                $0.element.row == records.lowerBound + $0.offset
            }):
                break
            default:
                rows = .indexed(decorated.map(\.row))
            }
        }
        try Task.checkCancellation()
        return Self(configuration: requested, rows: rows)
    }

    /// Plain fields are already the exact displayed value. A quoted field
    /// must still be decoded before offsets can refer to what the user edits.
    private struct FieldSearch {
        let text: NSString
        let bounds: NSRange

        init(text: NSString, bounds: NSRange? = nil) {
            self.text = text
            self.bounds = bounds ?? NSRange(location: 0, length: text.length)
        }

        init(_ field: DelimitedTableIndex.Field, in text: NSString) {
            let raw = field.source
            if field.contentRange(in: text).location == raw.location {
                self.init(text: text, bounds: raw)
            } else {
                self.init(text: field.value(in: text) as NSString)
            }
        }

        func countMatches(_ query: String, into total: inout Int) throws {
            var offset = 0
            while let match = firstMatch(query, from: offset) {
                if total.isMultiple(of: 1024) { try Task.checkCancellation() }
                total += 1
                offset = NSMaxRange(match)
            }
        }

        func firstMatch(_ query: String, from offset: Int = 0) -> NSRange? {
            guard !query.isEmpty, (0..<bounds.length).contains(offset) else { return nil }
            let found = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                   range: NSRange(location: bounds.location + offset, length: bounds.length - offset))
            guard found.location != NSNotFound, found.length > 0 else { return nil }
            return NSRange(location: found.location - bounds.location, length: found.length)
        }
    }

    @concurrent func find(
        _ query: String, source: String, index: DelimitedTableIndex
    ) async throws -> Matches {
        guard !query.isEmpty else { return Matches() }
        let text = source as NSString
        var matches = Matches()
        for (row, original) in rows.enumerated() {
            if row.isMultiple(of: 256) { try Task.checkCancellation() }
            let fields = index.fields(in: index.records[original])
            for (column, field) in fields.prefix(DelimitedTableIndex.maximumColumns).enumerated() {
                if FieldSearch(field, in: text).firstMatch(query) != nil {
                    matches.append(row: row, column: column)
                }
            }
        }
        try Task.checkCancellation()
        return matches
    }

    static func firstMatch(_ query: String, in value: NSString, from offset: Int = 0) -> NSRange? {
        FieldSearch(text: value).firstMatch(query, from: offset)
    }

    /// An accepted Find result already rules out every other visible field.
    @concurrent func countVisibleOccurrences(
        _ query: String, in matches: Matches, source: String, index: DelimitedTableIndex
    ) async throws -> Int {
        let source = source as NSString
        var count = 0
        for (step, match) in matches.enumerated() {
            if step.isMultiple(of: 1024) { try Task.checkCancellation() }
            guard let field = index.field(record: rows[match.row], column: match.column) else { continue }
            try FieldSearch(field, in: source).countMatches(query, into: &count)
        }
        return count
    }

    @concurrent static func countOccurrences(
        _ query: String, in scope: FieldScope, source: String, index: DelimitedTableIndex
    ) async throws -> Int {
        guard !query.isEmpty else { return 0 }
        let source = source as NSString
        var count = 0
        try scope.visit(in: index) { row, columns in
            for column in columns {
                guard let field = index.field(record: row, column: column) else { continue }
                try FieldSearch(field, in: source).countMatches(query, into: &count)
            }
        }
        return count
    }

    @concurrent func nextVisibleOccurrence(
        _ query: String, from matches: Matches, at caret: Cell?, after previous: Occurrence?,
        selection: Selection?, source: String, index: DelimitedTableIndex
    ) async throws -> Occurrence? {
        guard !matches.isEmpty else { return nil }
        let text = source as NSString
        let previousDisplay = previous.flatMap { occurrence in
            rows.firstIndex(of: occurrence.cell.row).map { Cell(row: $0, column: occurrence.cell.column) }
        }
        let continuation = caret == nil || caret == previousDisplay ? previous : nil
        let starting = (caret ?? previousDisplay).map { matches.index(atOrAfter: $0) } ?? 0
        for step in 0..<matches.count {
            try Task.checkCancellation()
            let visible = matches[(starting + step) % matches.count]
            guard rows.indices.contains(visible.row), selection?.contains(visible) != false else { continue }
            let actual = Cell(row: rows[visible.row], column: visible.column)
            guard let field = index.field(record: actual.row, column: actual.column) else { continue }
            let offset = continuation.flatMap { $0.cell == actual ? NSMaxRange($0.range) : nil } ?? 0
            if let match = FieldSearch(field, in: text).firstMatch(query, from: offset) {
                return Occurrence(cell: actual, range: match)
            }
        }
        return nil
    }

    @concurrent func copy(
        _ selection: Selection, source: String, index: DelimitedTableIndex
    ) async throws -> String? {
        let selectedRows = selection.rows
        let selectedColumns = selection.columns
        guard !selectedRows.isEmpty, !selectedColumns.isEmpty,
              let finalRow = selectedRows.last, rows.indices.contains(finalRow),
              selectedRows.count <= DelimitedTableIndex.maximumFields / selectedColumns.count else { return nil }
        let text = source as NSString
        var output = ""
        var size = 0
        for row in selectedRows {
            try Task.checkCancellation()
            let columns = selection.columns(in: row)
            for column in selectedColumns {
                if column != selectedColumns.first { output.append("\t"); size += 1 }
                guard columns.contains(column) else { continue }
                let value = Self.value(in: text, index: index, record: rows[row], column: column)
                let emptyFinalRecord = value.isEmpty && row == finalRow && selectedColumns.count == 1
                let encoded = DelimitedTableMutation.escape(value, separator: .tab, quoted: emptyFinalRecord)
                size += encoded.utf8.count
                guard size <= 64 << 20 else { return nil }
                output.append(encoded)
            }
            if row != selectedRows.last { output.append("\n"); size += 1 }
            guard size <= 64 << 20 else { return nil }
        }
        return output
    }

    static func value(
        in text: NSString, index: DelimitedTableIndex, record: Int, column: Int, limit: Int? = nil
    ) -> String {
        index.field(record: record, column: column)?.value(in: text, limit: limit) ?? ""
    }

    static func finiteNumber(_ value: String) -> Double? {
        var nonzeroMantissa = false
        var inExponent = false
        for byte in value.utf8 {
            switch byte {
            case 69, 101: inExponent = true
            case 49...57: nonzeroMantissa = nonzeroMantissa || !inExponent
            case 43, 45, 46, 48: break
            default: return nil
            }
        }
        guard let result = Double(value), result.isFinite, result != 0 || !nonzeroMantissa else { return nil }
        return result
    }
}

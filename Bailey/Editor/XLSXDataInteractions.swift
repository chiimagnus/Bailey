import Foundation

nonisolated struct XLSXSelection: Equatable, Sendable {
    let anchor: XLSXCoordinate
    let edge: XLSXCoordinate

    var rows: ClosedRange<Int> { min(anchor.row, edge.row)...max(anchor.row, edge.row) }
    var columns: ClosedRange<Int> { min(anchor.column, edge.column)...max(anchor.column, edge.column) }

    func contains(_ coordinate: XLSXCoordinate) -> Bool {
        rows.contains(coordinate.row) && columns.contains(coordinate.column)
    }
}

extension XLSXWorksheet {
    @concurrent func findCells(_ query: String) async throws -> [XLSXCoordinate] {
        guard !query.isEmpty else { return [] }
        var matches: [XLSXCoordinate] = []
        for (coordinate, value) in cells {
            try Task.checkCancellation()
            if value.displayText.range(of: query, options: .caseInsensitive) != nil {
                matches.append(coordinate)
            }
        }
        try Task.checkCancellation()
        return matches.sorted()
    }

    @concurrent func tabSeparatedValues(in selection: XLSXSelection) async throws -> String {
        try delimitedValues(in: selection, separator: .tab)
    }

    struct CSVExport: Sendable {
        let bytes: Data
        let hasAmbiguousEmptyValues: Bool
    }

    @concurrent func csvExport() async throws -> CSVExport {
        guard !cells.isEmpty else { return CSVExport(bytes: Data(), hasAmbiguousEmptyValues: false) }
        let range = XLSXSelection(anchor: .init(row: 1, column: 1), edge: extent)
        let values = try delimitedValues(in: range, separator: .comma)
        let hasAmbiguousEmptyValues = cells.values.contains {
            switch $0 {
            case .formulaWithoutResult: true
            case .text(let text): text.isEmpty
            default: false
            }
        }
        try Task.checkCancellation()
        return CSVExport(bytes: Data(values.utf8), hasAmbiguousEmptyValues: hasAmbiguousEmptyValues)
    }

    /// Counts the physical rectangle before constructing any rows, even for sparse sheets.
    nonisolated func delimitedValues(in selection: XLSXSelection, separator: DelimitedTableIndex.Separator) throws -> String {
        let rows = selection.rows
        let columns = selection.columns
        guard rows.lowerBound > 0, rows.upperBound <= XLSXCoordinate.maxRow,
              columns.lowerBound > 0, columns.upperBound <= XLSXCoordinate.maxColumn else {
            throw XLSXDataError.malformed
        }
        let maximumBytes = 8 * 1024 * 1024
        guard rows.count <= XLSXPackage.cellLimit / columns.count else { throw XLSXDataError.limit }
        let delimiters = rows.count * columns.count - 1
        var remaining = maximumBytes - delimiters
        var result = ""
        let delimiter = Character(UnicodeScalar(UInt8(truncatingIfNeeded: separator.rawValue)))
        for row in rows {
            try Task.checkCancellation()
            if row != rows.lowerBound { result.append("\n") }
            for column in columns {
                if column != columns.lowerBound { result.append(delimiter) }
                if let value = cells[XLSXCoordinate(row: row, column: column)] {
                    // A final one-column empty record needs quotes to remain
                    // a record rather than looking like an empty file or terminator.
                    let text = value.displayText
                    let explicitEmptyRecord = separator == .comma && columns.count == 1
                        && row == rows.upperBound && text.isEmpty
                    let field = DelimitedTableMutation.escape(text, separator: separator, quoted: explicitEmptyRecord)
                    let bytes = field.utf8.count
                    guard bytes <= remaining else { throw XLSXDataError.limit }
                    remaining -= bytes
                    result.append(field)
                }
            }
        }
        try Task.checkCancellation()
        return result
    }
}

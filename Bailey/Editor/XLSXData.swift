import CoreXLSXData
import Foundation
import Observation
import ZIPFoundation

nonisolated enum XLSXDataError: Error, Equatable, Sendable {
    case malformed
    case limit
    case noVisibleWorksheet
}

nonisolated struct XLSXCoordinate: Hashable, Comparable, Sendable {
    static let maxRow = 1_048_576
    static let maxColumn = 16_384

    let row: Int
    let column: Int

    init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    init(_ reference: String) throws {
        guard reference.utf8.count <= 10 else { throw XLSXDataError.malformed }
        var column = 0, row = 0, columnLength = 0, sawDigit = false
        for c in reference.utf8 {
            switch c {
            case 65...90 where !sawDigit:
                columnLength += 1
                guard columnLength <= 3 else { throw XLSXDataError.malformed }
                column = column * 26 + Int(c - 64)
            case 48...57 where column > 0:
                if !sawDigit && c == 48 { throw XLSXDataError.malformed }
                sawDigit = true
                row = row * 10 + Int(c - 48)
            default: throw XLSXDataError.malformed
            }
        }
        guard (1...Self.maxColumn).contains(column), (1...Self.maxRow).contains(row) else {
            throw XLSXDataError.malformed
        }
        self.init(row: row, column: column)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.row, lhs.column) < (rhs.row, rhs.column)
    }
}

nonisolated struct XLSXWorksheet: Sendable {
    let sheet: XLSXWorkbook.Sheet
    let cells: [XLSXCoordinate: XLSXValue]
}

nonisolated struct XLSXWorkbook: Sendable {
    struct Sheet: Hashable, Sendable {
        let id: Int
        let name: String
        fileprivate let path: String
        fileprivate let workbookID: UUID
    }

    let sheets: [Sheet]
    let date1904: Bool
    private let document: ReadOnlyDocument
    private let strings: [String]
    private let formats: [XLSXDateFormat?]

    @concurrent static func read(_ document: ReadOnlyDocument) async throws -> Self {
        try Task.checkCancellation()
        guard let workbook = document.xlsxPackage else { throw XLSXDataError.malformed }
        let index = try workbook.index()
        var strings: [String] = []
        if let path = index.strings {
            let shared = try WorksheetXML.decode(SharedStrings.self, from: member(path, in: document.data))
            if let count = shared.uniqueCount, count != shared.items.count { throw XLSXDataError.malformed }
            strings = try shared.items.map { item in
                try Task.checkCancellation()
                return try text(item.text, rich: item.richText)
            }
        }
        var recognized: [Int: XLSXDateFormat] = [:]
        for id in Set(index.formats) {
            try Task.checkCancellation()
            recognized[id] = XLSXDateFormat.classify(id, custom: index.customFormats)
        }
        let id = UUID()
        return Self(sheets: index.sheets.map { Sheet(id: $0.id, name: $0.name, path: $0.path, workbookID: id) },
                    date1904: index.date1904, document: document, strings: strings,
                    formats: index.formats.map { recognized[$0] })
    }

    @concurrent func readSheet(_ sheet: Sheet) async throws -> XLSXWorksheet {
        try Task.checkCancellation()
        guard sheets.contains(sheet), let package = document.xlsxPackage else { throw XLSXDataError.malformed }
        try package.checkSheet(sheet.path)
        let model = try WorksheetXML.decode(Worksheet.self, from: Self.member(sheet.path, in: document.data))
        var cells: [XLSXCoordinate: XLSXValue] = [:]
        var seen: Set<XLSXCoordinate> = []
        var rows: Set<Int> = []
        for row in model.data.rows {
            try Task.checkCancellation()
            var number = row.reference.flatMap { Int(exactly: $0) }
            if row.reference != nil {
                guard let number, (1...XLSXCoordinate.maxRow).contains(number) else {
                    throw XLSXDataError.malformed
                }
            }
            for cell in row.cells {
                try Task.checkCancellation()
                let at = try XLSXCoordinate(cell.reference)
                let expected = number ?? at.row
                guard expected == at.row, seen.insert(at).inserted else { throw XLSXDataError.malformed }
                number = expected
                if let payload = try value(cell) { cells[at] = payload }
            }
            if let number, !rows.insert(number).inserted { throw XLSXDataError.malformed }
        }
        if let merges = model.mergeCells {
            if let count = merges.count, count != merges.items.count { throw XLSXDataError.malformed }
            try Self.excludeMergeInteriors(from: &cells, using: merges.items)
        }
        try Task.checkCancellation()
        return XLSXWorksheet(sheet: sheet, cells: cells)
    }

    private static func member(_ path: String, in data: Data) throws -> Data {
        let archive = try Archive(data: data, accessMode: .read)
        guard let entry = archive[path], entry.type == .file else { throw XLSXDataError.malformed }
        var remaining = XLSXPackage.partByteLimit
        return try ReadOnlyDocument.verifiedMember(entry, in: archive, remaining: &remaining, collect: true)
    }

    private func value(_ cell: CoreXLSXData.Cell) throws -> XLSXValue? {
        let style = cell.styleIndex ?? 0
        let format: XLSXDateFormat?
        if formats.isEmpty && style == 0 {
            format = nil
        } else {
            guard formats.indices.contains(style) else { throw XLSXDataError.malformed }
            format = formats[style]
        }
        if let inline = cell.inlineString {
            guard cell.type == .inlineStr, cell.formula == nil, cell.value == nil else {
                throw XLSXDataError.malformed
            }
            return .text(try Self.text(inline.text, rich: inline.richText))
        }
        guard let raw = cell.value else {
            if cell.formula != nil { return .formulaWithoutResult }
            if cell.type == .sharedString || cell.type == .inlineStr { throw XLSXDataError.malformed }
            return nil
        }
        switch cell.type {
        case .sharedString:
            guard let index = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  strings.indices.contains(index) else { throw XLSXDataError.malformed }
            return .text(strings[index])
        case .error:
            guard !raw.isEmpty else { throw XLSXDataError.malformed }
            return .error(try XLSXValue.exactText(raw))
        case .bool:
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "1", "true": return .boolean(true)
            case "0", "false": return .boolean(false)
            default: throw XLSXDataError.malformed
            }
        case .inlineStr: throw XLSXDataError.malformed
        case .string: return .text(try XLSXValue.exactText(raw))
        case .date: return .date(raw: raw, text: try XLSXValue.exactText(raw))
        case .number, nil:
            if raw.isEmpty, cell.formula != nil { return .formulaWithoutResult }
            guard XLSXValue.exactNumber(raw) else { throw XLSXDataError.malformed }
            return format?.project(raw, date1904: date1904) ?? .number(raw)
        }
    }

    private static func text(_ flat: String?, rich: [RichText]) throws -> String {
        guard flat == nil || rich.isEmpty else { throw XLSXDataError.malformed }
        var text = ""
        var length = 0
        if let flat { return try XLSXValue.exactText(flat) }
        for run in rich {
            try Task.checkCancellation()
            let piece = try XLSXValue.exactText(run.text ?? "")
            length += piece.utf16.count
            guard length <= XLSXPackage.textLimit else { throw XLSXDataError.limit }
            text.append(piece)
        }
        return text
    }

    private struct MergeEvent {
        let row: Int
        let columns: ClosedRange<Int>
        let delta: Int
    }

    private static func excludeMergeInteriors(from values: inout [XLSXCoordinate: XLSXValue],
                                             using merges: [MergeCell]) throws {
        guard !merges.isEmpty else { return }
        var anchors: Set<XLSXCoordinate> = []
        var events: [MergeEvent] = []
        for merge in merges {
            try Task.checkCancellation()
            let bounds = merge.reference.split(separator: ":", omittingEmptySubsequences: false)
            guard bounds.count == 2 else { throw XLSXDataError.malformed }
            let first = try XLSXCoordinate(String(bounds[0]))
            let last = try XLSXCoordinate(String(bounds[1]))
            guard first != last, first.row <= last.row, first.column <= last.column,
                  anchors.insert(first).inserted else { throw XLSXDataError.malformed }
            events.append(MergeEvent(row: first.row, columns: first.column...last.column, delta: 1))
            events.append(MergeEvent(row: last.row + 1, columns: first.column...last.column, delta: -1))
        }
        events.sort { $0.row < $1.row }
        // A one-column-domain difference index; memory is independent of dimensions or merge area.
        var coverage = Array(repeating: 0, count: XLSXCoordinate.maxColumn + 1)
        func add(at column: Int, _ delta: Int) {
            var i = column
            while i < coverage.count { coverage[i] += delta; i += i & -i }
        }
        func covering(_ column: Int) -> Int {
            var i = column, count = 0
            while i > 0 { count += coverage[i]; i -= i & -i }
            return count
        }
        var next = 0
        for key in Set(values.keys).union(anchors).sorted() {
            try Task.checkCancellation()
            while next < events.count, events[next].row <= key.row {
                let event = events[next]
                add(at: event.columns.lowerBound, event.delta)
                add(at: event.columns.upperBound + 1, -event.delta)
                next += 1
            }
            let count = covering(key.column)
            if count > 1, anchors.contains(key) { throw XLSXDataError.malformed }
            if count > 0, !anchors.contains(key) { values[key] = nil }
        }
    }
}

@MainActor @Observable final class XLSXDataPreview {
    private let document: ReadOnlyDocument
    private(set) var workbook: XLSXWorkbook?
    private(set) var sheet: XLSXWorksheet?
    private(set) var error: XLSXDataError?
    private(set) var isLoading = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var retired = false

    init(_ document: ReadOnlyDocument) {
        self.document = document
    }

    @discardableResult
    func prepare(_ target: XLSXWorkbook.Sheet? = nil) -> Task<Void, Never>? {
        guard !retired, sheet == nil || (target != nil && target != sheet?.sheet) else { return task }
        let previous = task
        previous?.cancel()
        isLoading = true
        sheet = nil
        error = nil
        let current = workbook
        let document = document
        let next = Task { @MainActor [weak self] in
            // XMLCoder's synchronous decode is bounded, but only the surrounding work can be cancelled.
            // Wait for it to leave before beginning another member decode for this tab.
            await previous?.value
            do {
                try Task.checkCancellation()
                let book: XLSXWorkbook
                if let current { book = current }
                else { book = try await XLSXWorkbook.read(document) }
                let data = try await book.readSheet(target ?? book.sheets[0])
                try Task.checkCancellation()
                self?.workbook = book
                self?.sheet = data
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error as? XLSXDataError ?? .malformed
            }
            self?.isLoading = false
            self?.task = nil
        }
        task = next
        return next
    }

    func retire() {
        retired = true
        task?.cancel()
        task = nil
        workbook = nil
        sheet = nil
        error = nil
        isLoading = false
    }
}

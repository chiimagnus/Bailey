import AppKit
import CoreGraphics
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
    let extent: XLSXCoordinate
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
            if number == nil, let reference = row.cells.lazy.compactMap(\.reference).first {
                number = try XLSXCoordinate(reference).row
            }
            var previousColumn = 0
            for cell in row.cells {
                try Task.checkCancellation()
                guard let number else { throw XLSXDataError.malformed }
                let at: XLSXCoordinate
                if let reference = cell.reference {
                    at = try XLSXCoordinate(reference)
                } else {
                    guard previousColumn < XLSXCoordinate.maxColumn else { throw XLSXDataError.malformed }
                    at = XLSXCoordinate(row: number, column: previousColumn + 1)
                }
                guard number == at.row, seen.insert(at).inserted else { throw XLSXDataError.malformed }
                previousColumn = at.column
                if let payload = try value(cell) { cells[at] = payload }
            }
            if let number, !rows.insert(number).inserted { throw XLSXDataError.malformed }
        }
        if let merges = model.mergeCells {
            if let count = merges.count, count != merges.items.count { throw XLSXDataError.malformed }
            try Self.excludeMergeInteriors(from: &cells, using: merges.items)
        }
        try Task.checkCancellation()
        var maxRow = 1, maxColumn = 1
        for at in cells.keys {
            maxRow = max(maxRow, at.row)
            maxColumn = max(maxColumn, at.column)
        }
        return XLSXWorksheet(sheet: sheet, cells: cells, extent: .init(row: maxRow, column: maxColumn))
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
    private(set) var requestedSheet: XLSXWorkbook.Sheet?
    private(set) var selection: XLSXSelection?
    private(set) var showsFind = false
    private(set) var matches: [XLSXCoordinate] = []
    private(set) var matchIndex: Int?
    private(set) var searchReady = false
    private(set) var findFocus = 0
    private(set) var revealRevision = 0
    private(set) var copyFailed = false
    var isExportingCSV: Bool { csvExportTask != nil }
    var query = "" {
        didSet { if oldValue != query { updateSearch() } }
    }
    @ObservationIgnored private weak var nativeGrid: XLSXGridView?
    @ObservationIgnored private var nativeWindow: ObjectIdentifier?
    private var mountRevision = 0
    private(set) var isGridWindowKey = false
    var grid: XLSXGridView? {
        _ = mountRevision
        return nativeGrid
    }
    @ObservationIgnored var gridOffset = CGPoint.zero
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var findIsActive = true
    @ObservationIgnored private var copyTask: Task<Void, Never>?
    private var csvExportTask: Task<Void, Never>?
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
        csvExportTask?.cancel()
        sheet = nil
        requestedSheet = target
        error = nil
        resetForSheetChange()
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
                self?.requestedSheet = data.sheet
                self?.updateSearch()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.error = error as? XLSXDataError ?? .malformed
            }
            self?.task = nil
        }
        task = next
        return next
    }

    var currentMatch: XLSXCoordinate? {
        guard let matchIndex, matches.indices.contains(matchIndex) else { return nil }
        return matches[matchIndex]
    }

    func mountGrid(_ view: XLSXGridView) {
        guard let window = view.window else { return }
        let identity = ObjectIdentifier(window)
        if nativeGrid !== view || nativeWindow != identity {
            nativeGrid = view
            nativeWindow = identity
            mountRevision &+= 1
        }
        if isGridWindowKey != window.isKeyWindow { isGridWindowKey = window.isKeyWindow }
    }

    func unmountGrid(_ view: XLSXGridView) {
        guard nativeGrid === view else { return }
        nativeGrid = nil
        nativeWindow = nil
        isGridWindowKey = false
        mountRevision &+= 1
    }

    func resume() {
        if sheet == nil, error == nil { prepare(requestedSheet) }
        if showsFind, !searchReady { updateSearch() }
    }

    func pause() {
        task?.cancel()
        searchTask?.cancel()
        copyTask?.cancel()
        copyTask = nil
        csvExportTask?.cancel()
    }

    func runCSVExport(_ work: @escaping @MainActor () async -> Void) {
        guard !isExportingCSV, !retired, sheet != nil else { return }
        csvExportTask = Task { @MainActor [weak self] in
            await work()
            self?.csvExportTask = nil
        }
    }

    func selectCell(_ coordinate: XLSXCoordinate, extending: Bool) {
        copyFailed = false
        selection = XLSXSelection(anchor: extending ? selection?.anchor ?? coordinate : coordinate, edge: coordinate)
    }

    func setFindActive(_ active: Bool) {
        guard findIsActive != active else { return }
        findIsActive = active
        if active, !searchReady { updateSearch() }
        else if !active { searchTask?.cancel() }
    }

    func presentFind() {
        guard findIsActive, sheet != nil else { return }
        showsFind = true
        findFocus &+= 1
        if !searchReady { updateSearch() }
    }

    func dismissFind() {
        showsFind = false
        searchTask?.cancel()
        searchReady = false
        matches = []
        matchIndex = nil
    }

    func navigateFind(forward: Bool) {
        guard showsFind, !matches.isEmpty else { return }
        let from = matchIndex ?? (forward ? -1 : 0)
        matchIndex = (from + (forward ? 1 : -1) + matches.count) % matches.count
        revealCurrentMatch()
    }

    func isMatch(_ coordinate: XLSXCoordinate) -> Bool {
        var low = 0
        var high = matches.count
        while low < high {
            let candidate = (low + high) / 2
            if matches[candidate] < coordinate { low = candidate + 1 }
            else { high = candidate }
        }
        return low < matches.count && matches[low] == coordinate
    }

    private func updateSearch() {
        let previous = searchTask
        previous?.cancel()
        matches = []
        matchIndex = nil
        searchReady = false
        guard let sheet, findIsActive, showsFind, !query.isEmpty else { return }
        let request = query
        searchTask = Task { @MainActor [weak self] in
            await previous?.value
            do {
                try Task.checkCancellation()
                let result = try await sheet.findCells(request)
                try Task.checkCancellation()
                guard let self, self.showsFind, self.query == request, self.sheet?.sheet == sheet.sheet else { return }
                self.matches = result
                self.matchIndex = result.isEmpty ? nil : 0
                self.searchReady = true
                self.searchTask = nil
                self.revealCurrentMatch()
            } catch { }
        }
    }

    private func revealCurrentMatch() {
        guard let currentMatch else { return }
        selectCell(currentMatch, extending: false)
        revealRevision &+= 1
    }

    @discardableResult
    func copySelection(canPublish: @escaping @MainActor () -> Bool,
                       publish: @escaping @MainActor (String) -> Void) -> Task<Void, Never>? {
        guard let sheet, let selection, !retired, canPublish() else { return nil }
        copyTask?.cancel()
        copyFailed = false
        let task = Task { @MainActor [weak self] in
            do {
                let value = try await sheet.tabSeparatedValues(in: selection)
                try Task.checkCancellation()
                guard let self, self.sheet?.sheet == sheet.sheet, canPublish() else { return }
                self.copyTask = nil
                publish(value)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.sheet?.sheet == sheet.sheet, canPublish() else { return }
                self.copyTask = nil
                self.copyFailed = true
            }
        }
        copyTask = task
        return task
    }

    private func resetForSheetChange() {
        selection = nil
        gridOffset = .zero
        revealRevision = 0
        copyFailed = false
        copyTask?.cancel()
        copyTask = nil
        updateSearch()
    }

    func retire() {
        retired = true
        pause()
        dismissFind()
        task = nil
        searchTask = nil
        workbook = nil
        sheet = nil
        requestedSheet = nil
        error = nil
        selection = nil
        if let nativeGrid { unmountGrid(nativeGrid) }
        gridOffset = .zero
    }
}

import AppKit
import CoreText
import GhosttyTheme
import Observation
import SwiftUI

@Observable
final class DelimitedTableControls {
    struct ParseRequest: Hashable {
        let source: String
    }

    struct DisplayRequest: Hashable {
        let parse: ParseRequest
        let configuration: DelimitedTablePresentation.Configuration
    }

    enum PendingSelection: Equatable {
        case cell(DelimitedTablePresentation.Cell)
        case column(Int)
    }

    // Only document transactions earn continuity across a new request ID.
    // Keep their geometry, not their text, until the mounted projection catches up.
    enum ProjectionChange {
        case fields(DelimitedTablePresentation.Cell?)
        case columns([Int: Int])
        case insertRecords(IndexSet)
        case deleteRecords(IndexSet)

        init(_ change: DelimitedTableMutation.Change) {
            switch change {
            case .columns(let order):
                self = .columns(Dictionary(uniqueKeysWithValues: order.enumerated().compactMap { entry in
                    entry.element.map { ($0, entry.offset) }
                }))
            case .insertRows(let before, let count):
                self = .insertRecords(IndexSet(integersIn: before..<(before + count)))
            case .deleteRows(let rows):
                self = .deleteRecords(IndexSet(rows))
            case .cells(let cells) where cells.count == 1:
                self = .fields(cells.keys.first)
            default:
                self = .fields(nil)
            }
        }

        var inverse: Self {
            switch self {
            case .columns(let columns):
                .columns(Dictionary(uniqueKeysWithValues: columns.map { ($0.value, $0.key) }))
            case .insertRecords(let records): .deleteRecords(records)
            case .deleteRecords(let records): .insertRecords(records)
            case .fields: self
            }
        }

        var cell: DelimitedTablePresentation.Cell? {
            if case .fields(let cell) = self { return cell }
            return nil
        }

        var mapsRecords: Bool {
            switch self {
            case .insertRecords, .deleteRecords: true
            default: false
            }
        }

        func record(after old: Int) -> Int? {
            switch self {
            case .insertRecords(let records):
                var current = old
                for run in records.rangeView {
                    if run.lowerBound > current { break }
                    current += run.count
                }
                return current
            case .deleteRecords(let records):
                return records.contains(old) ? nil : old - records.count(in: 0..<old)
            default:
                return old
            }
        }
    }

    var configuration = DelimitedTablePresentation.Configuration()
    var query = "" { didSet { if query != oldValue { matchPosition = nil } } }
    var matchPosition: Int?
    var showsFind = false
    var showsReplace = false
    var findFocus = 0
    var findStep = 0
    var editError: String?
    private(set) var parsed: FileTab.DelimitedSnapshot?
    @ObservationIgnored var pendingSelection: PendingSelection?
    @ObservationIgnored weak var grid: DelimitedGrid?
    // Stored at the default table size; manual widths survive a change of scale.
    @ObservationIgnored var columnWidths: [Int: CGFloat] = [:]
    @ObservationIgnored private var columnRevision: String?
    struct ProjectionUpdate {
        let before: ParseRequest
        var after: ParseRequest
        let initialPosition: String
        var columns: [Int: Int]?
        var singleCell: DelimitedTablePresentation.Cell?
        // An Undo/Redo burst can overtake indexing. Compose the bounded column
        // map; if too many record edits accumulate, keep y in points instead.
        private(set) var records: [ProjectionChange]? = []

        var preservesRecords: Bool { records?.isEmpty == true }

        mutating func append(_ change: ProjectionChange, to request: ParseRequest, position: String) {
            after = request
            if position == initialPosition {
                // The mounted source is restored before another projection could replace it.
                columns = nil
                singleCell = nil
                records = []
                return
            }
            if singleCell != change.cell { singleCell = nil }
            if case .columns(let positions) = change {
                columns = columns.map { $0.compactMapValues { positions[$0] } } ?? positions
            }
            if change.mapsRecords {
                if (records?.count ?? 0) >= 8 { records = nil }
                else { records?.append(change) }
            }
        }
    }

    @ObservationIgnored private var projectionUpdate: ProjectionUpdate?

    func request(for file: FileTab) -> ParseRequest {
        ParseRequest(source: file.textPreviewRequestID)
    }

    func accept(_ snapshot: FileTab.DelimitedSnapshot) {
        let index = snapshot.index
        let next: DelimitedTablePresentation.Configuration
        if columnRevision.map({ $0 != snapshot.documentRevision }) == true ||
            parsed.map({ $0.index.separator != index.separator }) == true {
            next = .init()
            columnWidths.removeAll()
            projectionUpdate = nil
        } else {
            next = configuration.restricted(to: min(index.columnCount, DelimitedTableIndex.maximumColumns))
            columnWidths = columnWidths.filter { $0.key < index.columnCount }
        }
        columnRevision = snapshot.documentRevision
        parsed = snapshot
        if next != configuration { configuration = next }
    }

    func acceptEdit(_ change: ProjectionChange, from before: ParseRequest, to after: ParseRequest,
                    documentRevision: String, positions: (from: String, to: String)) {
        columnRevision = documentRevision
        let mounted = grid?.mountedRequest
        if mounted == before {
            projectionUpdate = ProjectionUpdate(before: before, after: before, initialPosition: positions.from,
                                                singleCell: change.cell)
        } else if mounted == nil || projectionUpdate?.before != mounted || projectionUpdate?.after != before {
            projectionUpdate = nil
        }
        projectionUpdate?.append(change, to: after, position: positions.to)
        guard case .columns(let positions) = change else { return }
        columnWidths = Dictionary(uniqueKeysWithValues: columnWidths.compactMap { old, width in
            positions[old].map { ($0, width) }
        })
        configuration.filters = Dictionary(uniqueKeysWithValues: configuration.filters.compactMap { old, filter in
            positions[old].map { ($0, filter) }
        })
        configuration.sort = configuration.sort.compactMap { sort in
            positions[sort.column].map { .init(column: $0, ascending: sort.ascending) }
        }
    }

    func update(from before: ParseRequest, to after: ParseRequest) -> ProjectionUpdate? {
        guard let projectionUpdate, projectionUpdate.before == before,
              projectionUpdate.after == after else { return nil }
        return projectionUpdate
    }

    func finishProjectionUpdate() { projectionUpdate = nil }

    func retire() {
        grid?.clearProjection()
        parsed = nil
        finishProjectionUpdate()
    }

    func presentFind() {
        if let value = grid?.selectedFieldValue(requireFocus: showsFind),
           !value.isEmpty, value.utf16.count < 524_288,
           !value.contains(where: \.isNewline) { query = value }
        showsFind = true
        findFocus &+= 1
    }

    func dismissFind() {
        showsFind = false
        matchPosition = nil
    }

    func navigateFind(forward: Bool) {
        if forward { findStep &+= 1 } else { findStep &-= 1 }
    }
}

struct CSVTableView: View {
    private typealias ParseRequest = DelimitedTableControls.ParseRequest
    private typealias DisplayRequest = DelimitedTableControls.DisplayRequest

    private struct SearchRequest: Hashable {
        let display: UUID
        let query: String
    }

    private enum ReplaceScope: CaseIterable, Hashable {
        case visible, selection, all

        var title: String {
            switch self {
            case .visible: String(localized: "Visible Records", table: "Editor")
            case .selection: String(localized: "Current Selection", table: "Editor")
            case .all: String(localized: "All Data Records", table: "Editor")
            }
        }
    }

    private struct ReplaceRequest: Hashable {
        let display: UUID
        let query: String
        let range: ReplaceScope
        let selection: DelimitedTablePresentation.Selection?
    }

    private struct ReplaceCursor {
        let source: String
        let query: String
        let previous: DelimitedTablePresentation.Occurrence
    }

    let file: FileTab
    let canFocus: () -> Bool
    let onFocused: () -> Void
    @State private var displayed: (DisplayRequest, DelimitedTablePresentation)?
    @State private var search: (SearchRequest, [DelimitedTablePresentation.Cell])?
    @State private var parseFailed: ParseRequest?
    @State private var displayFailed: DisplayRequest?
    @State private var filterTarget: (column: Int, request: DisplayRequest)?
    @State private var filterDraft = ""
    @State private var replacement = ""
    @State private var replaceScope = ReplaceScope.visible
    @State private var pinnedSelection: (UUID, DelimitedTablePresentation.Selection)?
    @State private var occurrenceCount: (ReplaceRequest, Int)?
    @State private var replaceCursor: ReplaceCursor?
    @State private var replaceTask: Task<Void, Never>?
    @FocusState private var filterFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var controls: DelimitedTableControls { file.delimitedTable }

    var body: some View {
        let _ = Theme.changes.revision
        let theme = Theme.terminal(dark: colorScheme == .dark)
        let parse = controls.request(for: file)
        let display = DisplayRequest(parse: parse, configuration: controls.configuration)
        let snapshot = controls.parsed.flatMap { $0.parseRequest == parse ? $0 : nil }
        let active = displayed.flatMap { $0.0 == display ? $0.1 : nil }
        let query = (controls.showsFind && !controls.query.isEmpty ? active : nil).map { projection in
            SearchRequest(display: projection.id, query: controls.query)
        }
        let matches = search.flatMap { $0.0 == query ? $0.1 : nil }
        let retainsRows = controls.grid?.retainsRows(whilePreparing: parse) ?? false
        surface(snapshot: active == nil ? nil : snapshot, active: active, matches: matches, theme: theme,
                retainsRows: retainsRows, failed: parseFailed == parse || displayFailed == display)
            .overlay(alignment: .topTrailing) {
                overlay(display: display, snapshot: snapshot, active: active, matches: matches, theme: theme)
            }
            .task(id: parse) {
                guard snapshot == nil else { return }
                parseFailed = nil
                do {
                    guard let result = try await file.delimitedSnapshot(),
                          !Task.isCancelled, controls.request(for: file) == parse else { return }
                    controls.accept(result)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled, controls.request(for: file) == parse { parseFailed = parse }
                }
            }
            .task(id: snapshot == nil ? nil : display) {
                guard let snapshot else { return }
                displayFailed = nil
                do {
                    let result = try await DelimitedTablePresentation.evaluate(
                        source: snapshot.source, index: snapshot.index, configuration: display.configuration
                    )
                    guard !Task.isCancelled, controls.request(for: file) == parse,
                          controls.configuration == display.configuration else { return }
                    displayed = (display, result)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled, controls.request(for: file) == parse,
                       controls.configuration == display.configuration { displayFailed = display }
                }
            }
            .task(id: query) {
                guard !Task.isCancelled else { return }
                if search?.0 != query { search = nil }
                guard let query, let active, let snapshot else { return }
                do {
                    let found = try await active.find(
                        query.query, source: snapshot.source, index: snapshot.index,
                        columnCount: DelimitedTableIndex.maximumColumns
                    )
                    guard !Task.isCancelled, controls.request(for: file) == parse,
                          controls.configuration == display.configuration, controls.query == query.query else { return }
                    search = (query, found)
                } catch {}
            }
            .onChange(of: controls.findFocus) { filterTarget = nil }
            .onChange(of: display) {
                if filterTarget?.request != display { filterTarget = nil }
                pinnedSelection = nil
            }
            .onChange(of: controls.query) { replaceCursor = nil; replaceTask?.cancel() }
            .onChange(of: controls.findStep) { replaceCursor = nil }
            .onChange(of: controls.showsFind) { if !controls.showsFind { replaceTask?.cancel() } }
            .onDisappear { replaceTask?.cancel() }
    }

    @ViewBuilder
    private func surface(
        snapshot: FileTab.DelimitedSnapshot?, active: DelimitedTablePresentation?,
        matches: [DelimitedTablePresentation.Cell]?, theme: GhosttyThemeDefinition,
        retainsRows: Bool, failed: Bool
    ) -> some View {
        // A proven in-document edit may keep the mounted picture until the
        // new projection arrives; grid actions still require the current ID.
        let hasRows = snapshot.map { !$0.index.records.isEmpty } ?? (retainsRows && !failed)
        VStack(spacing: 0) {
            if let snapshot {
                if let issue = snapshot.index.issue {
                    notice(String(localized: "Table issue at line \(issue.line), column \(issue.column).", table: "Editor"))
                } else if snapshot.index.columnCount > DelimitedTableIndex.maximumColumns {
                    notice(String(localized: "This table has too many columns to display.", table: "Editor"))
                } else if !file.savedTextPreservesOriginalBytes {
                    notice(String(localized: "The current encoding cannot preserve the original bytes.", table: "Editor"))
                }
            }
            ZStack {
                NativeDelimitedGrid(
                    file: file, snapshot: snapshot, presentation: active, theme: theme,
                    fontSize: CGFloat(AppSettings.shared.tableFontSize),
                    findStep: controls.findStep, matches: matches, onFocused: onFocused,
                    onFilter: { column, request in
                        filterDraft = controls.configuration.filters[column] ?? ""
                        filterTarget = (column, request)
                    }
                )
                .opacity(hasRows ? 1 : 0)
                .allowsHitTesting(hasRows)
                .accessibilityHidden(!hasRows)

                if let snapshot, !hasRows {
                    VStack {
                        Spacer()
                        Text("No table rows to display.", tableName: "Editor").foregroundStyle(.secondary)
                        if file.canEditDelimited(snapshot) {
                            Button(String(localized: "Insert Row", table: "Editor")) {
                                guard let active, controls.request(for: file) == snapshot.parseRequest,
                                      controls.configuration == active.configuration else { return }
                                file.submitDelimitedEdit(.insertRows(before: 0, count: 2), using: snapshot,
                                                         selecting: .init(row: 1, column: 0))
                            }
                            .disabled(file.hasPendingDelimitedEdit)
                        }
                        Spacer()
                    }
                } else if snapshot == nil && !hasRows {
                    if failed {
                        notice(String(localized: "Could not display the table.", table: "Editor"))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
    }

    private func notice(_ message: String) -> some View {
        Text(message).frame(maxWidth: .infinity, alignment: .leading).padding(8)
    }

    @ViewBuilder
    private func overlay(display: DisplayRequest, snapshot: FileTab.DelimitedSnapshot?,
                         active: DelimitedTablePresentation?, matches: [DelimitedTablePresentation.Cell]?,
                         theme: GhosttyThemeDefinition) -> some View {
        if let target = filterTarget, target.request == display {
            HStack {
                TextField(String(localized: "Filter Column", table: "Editor"), text: $filterDraft)
                    .accessibilityIdentifier("bailey.csv.filter")
                    .focused($filterFocused)
                    .onSubmit { applyFilter() }
                Button(String(localized: "Apply Filter", table: "Editor")) { applyFilter() }
                Button { filterTarget = nil } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(Text("Close"))
            }
            .onKeyPress(.escape) { filterTarget = nil; return .handled }
            .padding(6).frame(maxWidth: 350)
            .modifier(DelimitedOverlayStyle(theme: theme))
            .onAppear(perform: focusFilter)
        } else if controls.showsFind {
            @Bindable var controls = controls
            let canReplace = snapshot.map { file.canEditDelimited($0) } == true || (controls.showsReplace && file.hasPendingDelimitedEdit)
            let count = matches.map { found in
                found.isEmpty ? String(localized: "No matches", table: "Interface")
                    : String(localized: "\(controls.matchPosition.map { String($0 + 1) } ?? "?") of \(found.count)", table: "Editor")
            }
            FindWidget(query: $controls.query, count: controls.query.isEmpty ? "" : (count ?? ""),
                       hasMatches: matches?.isEmpty == false, noResults: matches?.isEmpty == true && !controls.query.isEmpty,
                       canReplace: canReplace, showsReplace: controls.showsReplace,
                       toggleReplace: { controls.showsReplace.toggle() },
                       focusRequest: controls.findFocus,
                       canFocus: { controls.showsFind && filterTarget == nil && canFocus() && controls.grid?.window?.isKeyWindow == true },
                       onFocused: onFocused,
                       navigate: controls.navigateFind,
                       dismiss: controls.dismissFind,
                       restoreFocus: {
                           DispatchQueue.main.async {
                               guard !controls.showsFind, canFocus(), NSApp.isActive,
                                     let table = controls.grid?.table, let window = table.window,
                                     window.isKeyWindow else { return }
                               window.makeFirstResponder(table)
                           }
                       }, options: { EmptyView() }, replacement: { fieldWidth, showsActions in
                if let snapshot, let active {
                    replacementControls(snapshot: snapshot, active: active, matches: matches ?? [],
                                        fieldWidth: fieldWidth, showsActions: showsActions)
                }
            })
        }
    }

    private func replaceRequest(_ active: DelimitedTablePresentation) -> ReplaceRequest? {
        guard !controls.query.isEmpty else { return nil }
        let selection: DelimitedTablePresentation.Selection?
        if replaceScope == .selection {
            guard let pinnedSelection, pinnedSelection.0 == active.id else { return nil }
            selection = pinnedSelection.1
        } else {
            selection = nil
        }
        return ReplaceRequest(display: active.id, query: controls.query, range: replaceScope, selection: selection)
    }

    private func scope(for request: ReplaceRequest, active: DelimitedTablePresentation,
                       snapshot: FileTab.DelimitedSnapshot) -> DelimitedTablePresentation.FieldScope {
        .init(rows: request.range == .all ? nil : active.rows,
              columns: IndexSet(integersIn: 0..<min(snapshot.index.columnCount, DelimitedTableIndex.maximumColumns)),
              selection: request.selection)
    }

    private func pinGridSelection(_ active: DelimitedTablePresentation) {
        guard let grid = controls.grid, grid.acceptsProjection(active.id),
              !grid.table.selection.blocks.isEmpty else { pinnedSelection = nil; return }
        pinnedSelection = (active.id, grid.table.selection)
    }

    private func replacementControls(snapshot: FileTab.DelimitedSnapshot, active: DelimitedTablePresentation,
                                     matches: [DelimitedTablePresentation.Cell], fieldWidth: CGFloat,
                                     showsActions: Bool) -> some View {
        let request = replaceRequest(active)
        let count = occurrenceCount.flatMap { $0.0 == request ? $0.1 : nil }
        let canWrite = file.canEditDelimited(snapshot) && !file.hasPendingDelimitedEdit && (count ?? 0) > 0
        return VStack(alignment: .leading, spacing: 6) {
            FindReplacementRow(replacement: $replacement, canReplace: canWrite && !matches.isEmpty,
                               canReplaceAll: canWrite,
                               replace: { replace(snapshot: snapshot, active: active, matches: matches, all: false) },
                               replaceAll: { replace(snapshot: snapshot, active: active, matches: matches, all: true) },
                               dismiss: controls.dismissFind, fieldWidth: fieldWidth, showsActions: showsActions)
            Picker(String(localized: "Replace In", table: "Editor"), selection: Binding(get: { replaceScope }, set: { next in
                replaceScope = next
                if next == .selection { pinGridSelection(active) }
            })) {
                ForEach(ReplaceScope.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if replaceScope == .selection {
                Button(String(localized: "Set Range from Grid Selection", table: "Editor")) { pinGridSelection(active) }
                    .controlSize(.small)
            }
            if snapshot.index.columnCount > DelimitedTableIndex.maximumColumns {
                Text("Only displayed columns are included.", tableName: "Editor").font(.caption)
            }
            Text("Matches: \(count ?? 0)", tableName: "Editor")
                .font(.caption)
                .accessibilityIdentifier("bailey.csv.replace-match-count")
        }
        .task(id: request) {
            guard let request else { return }
            let target = scope(for: request, active: active, snapshot: snapshot)
            guard let count = try? await DelimitedTablePresentation.countOccurrences(
                request.query, in: target, source: snapshot.source, index: snapshot.index
            ), !Task.isCancelled, replaceRequest(active) == request else { return }
            occurrenceCount = (request, count)
        }
    }

    private func replace(snapshot: FileTab.DelimitedSnapshot, active: DelimitedTablePresentation,
                         matches: [DelimitedTablePresentation.Cell], all: Bool) {
        guard let request = replaceRequest(active), let count = occurrenceCount,
              count.0 == request, count.1 > 0,
              let grid = controls.grid, grid.acceptsProjection(active.id) else { return }
        replaceTask?.cancel()
        let target = scope(for: request, active: active, snapshot: snapshot)
        let value = replacement
        if all {
            file.submitDelimitedEdit(.replace(target, query: request.query, with: value, single: nil), using: snapshot)
            return
        }
        let caret = grid.table.selection.caret
        let previous = replaceCursor.flatMap { cursor in
            cursor.source == snapshot.requestID && cursor.query == request.query ? cursor.previous : nil
        }
        replaceTask = Task { [weak grid] in
            guard let hit = try? await active.nextVisibleOccurrence(
                request.query, from: matches, at: caret, after: previous, selection: request.selection,
                source: snapshot.source, index: snapshot.index
            ), !Task.isCancelled, grid?.acceptsProjection(active.id) == true,
               controls.showsReplace, controls.showsFind, replaceRequest(active) == request, replacement == value,
               let operation = file.submitDelimitedEdit(.replace(target, query: request.query, with: value, single: hit),
                                                       using: snapshot, selecting: hit.cell),
               await operation.value, !Task.isCancelled else { return }
            replaceCursor = ReplaceCursor(source: file.textPreviewRequestID, query: request.query,
                                          previous: .init(cell: hit.cell, range: NSRange(location: hit.range.location,
                                                                                         length: value.utf16.count)))
        }
    }

    private func applyFilter() {
        guard let target = filterTarget, controls.request(for: file) == target.request.parse,
              controls.configuration == target.request.configuration else { filterTarget = nil; return }
        controls.configuration.filters[target.column] = filterDraft.isEmpty ? nil : filterDraft
        filterTarget = nil
    }

    private func focusFilter() {
        DispatchQueue.main.async {
            guard canFocus(), filterTarget != nil else { return }
            filterFocused = true
        }
    }
}

private struct DelimitedOverlayStyle: ViewModifier {
    let theme: GhosttyThemeDefinition

    func body(content: Content) -> some View {
        content.foregroundStyle(Color(nsColor: theme.foregroundNSColor))
            .background(Color(nsColor: theme.surfaceNSColor(elevation: 0.08)), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: theme.surfaceNSColor(elevation: 0.2)))
                .allowsHitTesting(false) }
            .padding(8)
    }
}

private struct NativeDelimitedGrid: NSViewRepresentable {
    let file: FileTab
    let snapshot: FileTab.DelimitedSnapshot?
    let presentation: DelimitedTablePresentation?
    let theme: GhosttyThemeDefinition
    let fontSize: CGFloat
    let findStep: Int
    let matches: [DelimitedTablePresentation.Cell]?
    let onFocused: () -> Void
    let onFilter: (Int, DelimitedTableControls.DisplayRequest) -> Void

    func makeNSView(context: Context) -> DelimitedGrid { DelimitedGrid() }

    func updateNSView(_ grid: DelimitedGrid, context: Context) {
        if grid.file !== file {
            grid.clearProjection()
            grid.file = file
        }
        grid.applyTheme(theme)
        grid.applyFontSize(fontSize)
        grid.table.onFocused = onFocused
        grid.onFilter = onFilter
        if let snapshot, let presentation, !snapshot.index.records.isEmpty {
            grid.install(snapshot, presentation: presentation)
            grid.showMatch(matches ?? [], step: findStep)
        } else if let snapshot, snapshot.index.records.isEmpty {
            grid.clearProjection()
        } else {
            grid.cancelColumnPreparation()
        }
    }

    static func dismantleNSView(_ grid: DelimitedGrid, coordinator: ()) { grid.detach() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: DelimitedGrid, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

final class DelimitedGrid: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate {
    let table = DelimitedNativeTable()
    let scrollView = NSScrollView()
    private let columnProgress = NSProgressIndicator()
    private var requestedFontSize: CGFloat = CGFloat(FontSizeRole.table.defaultSize)
    private var columnPreparation: (snapshot: FileTab.DelimitedSnapshot, presentation: DelimitedTablePresentation,
                                    task: Task<Void, Never>)?
    private var deferredMatch: (matches: [DelimitedTablePresentation.Cell], step: Int)?
    private lazy var gutter = DelimitedRecordGutter(grid: self)
    weak var file: FileTab? {
        didSet {
            guard file !== oldValue else { return }
            cancelColumnPreparation()
            cancelWrappedPreparation()
            if oldValue?.delimitedTable.grid === self { oldValue?.delimitedTable.grid = nil }
            table.file = file
            controls?.grid = self
            previousStep = controls?.findStep ?? 0
        }
    }
    private var controls: DelimitedTableControls? { file?.delimitedTable }
    private var theme: GhosttyThemeDefinition?
    fileprivate var palette: DelimitedPalette { table.palette }
    var onFilter: (Int, DelimitedTableControls.DisplayRequest) -> Void = { _, _ in }
    private var snapshot: FileTab.DelimitedSnapshot?
    private var presentation: DelimitedTablePresentation?
    private var source: NSString = ""
    private var measuredRows = IndexSet()
    private var wrappedRowHeights: [Int: CGFloat] = [:]
    private var wrappedHeaderHeight: CGFloat?
    private var rowPreparation: (rows: IndexSet, header: Bool, task: Task<Void, Never>)?
    private var copyTask: Task<Void, Never>?
    private struct CellEdit {
        let editor: NSTextView
        let scroll: NSScrollView
        let undo = UndoManager()
        let displayed: DelimitedTablePresentation.Cell?
        let snapshot: FileTab.DelimitedSnapshot
        let physical: DelimitedTablePresentation.Cell
        let original: String
        let selection: DelimitedTableControls.PendingSelection
        let editable: Bool

        func draft(value: String, selecting target: DelimitedTableControls.PendingSelection? = nil) -> FileTab.DelimitedDraft {
            .init(cell: physical, value: value, snapshot: snapshot, selection: target ?? selection)
        }
    }
    private var editing: CellEdit?
    var activeEditor: NSTextView? { editing?.editor }
    private var previousMatches: [DelimitedTablePresentation.Cell] = []
    private var previousStep = 0
    fileprivate var projectionIsCurrent: Bool {
        guard let file, let controls, controls.grid === self, let snapshot, let presentation else { return false }
        return controls.request(for: file) == snapshot.parseRequest &&
            presentation.configuration == controls.configuration
    }
    fileprivate var mountedRequest: DelimitedTableControls.ParseRequest? {
        guard window != nil, let snapshot, !snapshot.index.records.isEmpty, presentation != nil else { return nil }
        return snapshot.parseRequest
    }

    func retainsRows(whilePreparing request: DelimitedTableControls.ParseRequest) -> Bool {
        guard let mountedRequest else { return false }
        return controls?.update(from: mountedRequest, to: request) != nil
    }

    fileprivate var projectionID: UUID? { presentation?.id }
    fileprivate var recordCount: Int { snapshot?.index.records.count ?? 0 }

    fileprivate func recordNumber(_ row: Int) -> Int? {
        guard let presentation, presentation.rows.indices.contains(row) else { return nil }
        return presentation.rows[row] + 1
    }

    init() {
        super.init(frame: .zero)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        let header = DelimitedHeader(frame: NSRect(x: 0, y: 0, width: 0, height: table.compactRowHeight))
        header.onMenu = { [weak self] column in self?.columnMenu(column) }
        header.onEdit = { [weak self] column in self?.editHeader(column) ?? false }
        header.onClick = { [weak self] column, modifiers in
            self?.selectHeaderColumn(column, modifiers: modifiers)
        }
        header.onTrack = { [weak self] column, track in
            self?.trackColumnReorder(from: column, track) ?? false
        }
        table.headerView = header
        table.style = .plain
        table.rowSizeStyle = .custom
        table.rowHeight = table.compactRowHeight
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = true
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityIdentifier("bailey.csv.table")
        table.onCopy = { [weak self] in self?.copySelection() }
        table.onEdit = { [weak self] cell in self?.beginEditing(cell) }
        table.onPaste = { [weak self] text in self?.paste(text) }
        table.onClear = { [weak self] in
            guard let self else { return }
            clearSelection()
        }
        table.acceptsGridActions = { [weak self] in self?.projectionIsCurrent == true }
        table.onSelectionChanged = { [weak self] in
            guard let self else { return }
            gutter.needsDisplay = true
            updateFindPosition()
        }
        scrollView.documentView = table
        addSubview(scrollView)
        addSubview(gutter)
        columnProgress.style = .spinning
        columnProgress.controlSize = .small
        columnProgress.isDisplayedWhenStopped = false
        addSubview(columnProgress)
        applyTheme(Theme.terminal(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        columnProgress.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        let width = min(gutter.preferredWidth, max(0, bounds.width - 36))
        gutter.frame = CGRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        let oldViewportSize = scrollView.contentView.bounds.size
        scrollView.frame = CGRect(x: bounds.minX + width, y: bounds.minY,
                                  width: bounds.width - width, height: bounds.height)
        if scrollView.contentView.bounds.size != oldViewportSize {
            table.tile()
        }
        gutter.needsDisplay = true
        refreshWrappedRows()
        if let edit = editing { layoutEditor(edit) }
    }

    @objc private func viewportChanged(_ notification: Notification) {
        guard !table.updatingColumns else { return }
        table.refreshViewportColumns()
        gutter.needsDisplay = true
        table.refreshHover()
        refreshWrappedRows()
        if let edit = editing { layoutEditor(edit) }
    }

    func applyTheme(_ theme: GhosttyThemeDefinition) {
        guard self.theme != theme else { return }
        self.theme = theme
        table.palette = DelimitedPalette(theme)
        scrollView.backgroundColor = palette.background
        scrollView.contentView.backgroundColor = palette.background
        table.backgroundColor = palette.background
        table.headerView?.needsDisplay = true
        gutter.needsDisplay = true
        table.refreshSelection()
        if let edit = editing { styleEditor(edit) }
    }

    private var fontScale: CGFloat { DelimitedCellLayout.scale(for: table.cellFont.pointSize) }

    func applyFontSize(_ size: CGFloat) {
        guard requestedFontSize != size else { return }
        requestedFontSize = size
        if let pending = columnPreparation, pending.presentation.id != presentation?.id {
            cancelColumnPreparation()
            install(pending.snapshot, presentation: pending.presentation)
        } else if let snapshot, let presentation {
            prepareColumns(snapshot, presentation: presentation) { grid, metrics in
                grid.updateInstalledFont(size, metrics: metrics)
            }
        } else {
            table.updateFonts(size: size)
            table.rowHeight = table.compactRowHeight
        }
    }

    private func updateInstalledFont(_ size: CGFloat, metrics: [DelimitedColumnMetrics]) {
        let viewport = scrollView.contentView.bounds
        let origin = viewport.origin
        let caretColumn = editing?.physical.column ?? table.selection.caret?.column
        let visibleCaret = caretColumn.flatMap { column in
            table.documentColumnRect(column).intersects(viewport) ? column : nil
        }
        let anchorColumn = visibleCaret ?? table.documentColumn(at: max(0, origin.x))
        let oldColumn = table.documentColumnRect(anchorColumn)
        let horizontalOffset = origin.x - oldColumn.minX
        let caretRow = editing?.displayed?.row ?? table.selection.caret?.row
        let visibleRow = caretRow.flatMap { row in
            (0..<table.numberOfRows).contains(row) && table.rect(ofRow: row).intersects(viewport) ? row : nil
        }
        let anchorRow = visibleRow ?? table.row(at: NSPoint(x: max(0, origin.x), y: origin.y))
        let oldRow = anchorRow >= 0 ? table.rect(ofRow: anchorRow) : .zero
        let verticalOffset = origin.y - oldRow.minY
        let currentPresentation = presentation
        presentation = nil
        table.reloadData()
        table.updateFonts(size: size)
        table.updateColumns { applyColumnMetrics(metrics) }
        presentation = currentPresentation
        clearWrappedRows()
        table.rowHeight = table.compactRowHeight
        table.reloadData()
        refreshWrappedRows(editedRow: anchorRow >= 0 ? anchorRow : nil)
        needsLayout = true
        scrollView.tile()
        layoutSubtreeIfNeeded()
        let newRow = (0..<table.numberOfRows).contains(anchorRow) ? table.rect(ofRow: anchorRow) : .zero
        let rowOffset = visibleRow != nil || oldRow.height == 0
            ? verticalOffset : verticalOffset / oldRow.height * newRow.height
        let y = newRow.minY + rowOffset
        // Rounded column widths accumulate over a wide table. Anchor the
        // actual logical column, not a scale factor applied to its absolute x.
        let newColumn = table.documentColumnRect(anchorColumn)
        let offset = visibleCaret != nil || oldColumn.width == 0
            ? horizontalOffset : horizontalOffset / oldColumn.width * newColumn.width
        let x = newColumn.minX + offset
        scrollViewport(to: CGPoint(x: x, y: y))
        table.syncSelection()
        gutter.needsDisplay = true
        if let edit = editing { styleEditor(edit) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { endEditingForProjectionChange() }
        super.viewWillMove(toWindow: newWindow)
    }

    // The view and its first responder survive re-indexing; stale rows, selection
    // and pending clipboard work do not.
    func clearProjection() {
        cancelColumnPreparation()
        if controls?.grid === self { controls?.finishProjectionUpdate() }
        guard snapshot != nil || presentation != nil else { return }
        endEditingForProjectionChange()
        copyTask?.cancel()
        copyTask = nil
        table.clearSelection()
        snapshot = nil
        presentation = nil
        source = ""
        clearWrappedRows()
        previousMatches = []
        table.reloadData()
        table.updateColumns { table.documentColumns = [] }
        needsLayout = true
    }

    func detach() {
        clearProjection()
        file = nil
        table.onFocused = {}
        onFilter = { _, _ in }
    }

    @discardableResult
    func install(_ snapshot: FileTab.DelimitedSnapshot, presentation: DelimitedTablePresentation) -> Task<Void, Never>? {
        guard file.map({ $0.textPreviewRequestID == snapshot.requestID }) ?? true else { return nil }
        if columnPreparation?.presentation.id == presentation.id { return columnPreparation?.task }
        guard presentation.id != self.presentation?.id else { return nil }
        cancelColumnPreparation()
        endEditingForProjectionChange()
        let previous = self.snapshot
        let previousConfiguration = self.presentation?.configuration ?? .init()
        let configuration = presentation.configuration
        let update = previous.flatMap { before -> DelimitedTableControls.ProjectionUpdate? in
            guard before.index.separator == snapshot.index.separator, snapshot.index.issue == nil else { return nil }
            return controls?.update(from: before.parseRequest, to: snapshot.parseRequest)
        }
        let move = update?.columns
        let edited = previous.flatMap { before -> DelimitedTablePresentation.Cell? in
            guard previousConfiguration == configuration,
                  before.index.records.count == snapshot.index.records.count,
                  before.index.columnCount == snapshot.index.columnCount,
                  before.index.separator == snapshot.index.separator, snapshot.index.issue == nil,
                  let cell = update?.singleCell,
                  snapshot.index.field(record: cell.row, column: cell.column) != nil else { return nil }
            return cell
        }
        let previousRows = (update?.preservesRecords == true || previous?.documentRevision == snapshot.documentRevision) &&
            previous?.index.separator == snapshot.index.separator ? self.presentation?.rows : nil
        let rebuildColumns = previous?.requestID != snapshot.requestID ||
            previous?.index.separator != snapshot.index.separator
        if rebuildColumns, edited == nil {
            // Hiding a mounted table gives up AppKit's first responder. Keep
            // it across refresh; projectionIsCurrent still rejects old cells.
            setColumnLoading(self.presentation == nil)
            return prepareColumns(snapshot, presentation: presentation) { grid, metrics in
                let viewport = update.map { grid.viewportAnchor(in: presentation, update: $0) }
                grid.presentation = nil
                grid.table.reloadData()
                if grid.table.cellFont.pointSize != grid.requestedFontSize {
                    grid.table.updateFonts(size: grid.requestedFontSize)
                    grid.table.rowHeight = grid.table.compactRowHeight
                }
                grid.table.updateColumns { grid.applyColumnMetrics(metrics) }
                grid.setColumnLoading(false)
                grid.publish(snapshot, presentation: presentation, rowsBefore: previousRows, move: move,
                             restoring: viewport)
                if let match = grid.deferredMatch {
                    grid.deferredMatch = nil
                    grid.showMatch(match.matches, step: match.step)
                }
            }
        }

        setSource(snapshot)
        if let edited, let previousRows {
            self.presentation = presentation
            // Preserve the caret, not its old search-match status. The current
            // projection's independent search will mark it again if warranted.
            table.selectionIsFindMatch = false
            let rowsChanged = previousRows != presentation.rows
            if rowsChanged {
                clearWrappedRows()
                table.reloadData()
                table.remapRows(from: previousRows, to: presentation.rows, columns: nil)
            } else {
                updateFindPosition()
            }
            refreshEditedCell(edited, current: snapshot.index,
                              presentation: presentation, rowsChanged: rowsChanged)
            finishProjectionUpdate()
        } else {
            if previousConfiguration != configuration {
                table.updateColumns {
                    let columns = table.documentColumns
                    for (index, column) in columns.enumerated() {
                        guard controls?.columnWidths[index] == nil,
                              DelimitedCellLayout.headerSymbols(previousConfiguration, column: index).count !=
                                DelimitedCellLayout.headerSymbols(configuration, column: index).count else { continue }
                        table.documentColumns[index].width = table.clampedWidth(fittedWidth(
                            index, title: column.title, index: snapshot.index, configuration: configuration,
                            samplesPerColumn: 4096 / columns.count
                        ))
                    }
                }
            }
            publish(snapshot, presentation: presentation, rowsBefore: previousRows, move: move)
        }
        if table.cellFont.pointSize != requestedFontSize {
            let size = requestedFontSize
            return prepareColumns(snapshot, presentation: presentation) { grid, metrics in
                grid.updateInstalledFont(size, metrics: metrics)
            }
        }
        return nil
    }

    func cancelColumnPreparation() {
        columnPreparation?.task.cancel()
        columnPreparation = nil
        deferredMatch = nil
        setColumnLoading(false)
    }

    private func setColumnLoading(_ loading: Bool) {
        guard scrollView.isHidden != loading else { return }
        scrollView.isHidden = loading
        gutter.isHidden = loading
        if loading { columnProgress.startAnimation(nil) } else { columnProgress.stopAnimation(nil) }
    }

    @discardableResult
    private func prepareColumns(
        _ snapshot: FileTab.DelimitedSnapshot, presentation: DelimitedTablePresentation,
        apply: @escaping (DelimitedGrid, [DelimitedColumnMetrics]) -> Void
    ) -> Task<Void, Never> {
        columnPreparation?.task.cancel()
        let size = requestedFontSize
        let scale = DelimitedCellLayout.scale(for: size)
        let task = Task { [weak self, weak file] in
            guard let metrics = try? await DelimitedColumnMetrics.prepare(
                source: snapshot.source, index: snapshot.index, configuration: presentation.configuration,
                size: size, scale: scale
            ), !Task.isCancelled, let self else { return }
            guard self.file === file else { return }
            self.columnPreparation = nil
            if let file, file.delimitedTable.grid !== self || file.textPreviewRequestID != snapshot.requestID ||
                file.delimitedTable.configuration != presentation.configuration {
                self.deferredMatch = nil
                self.setColumnLoading(false)
                return
            }
            apply(self, metrics)
        }
        columnPreparation = (snapshot, presentation, task)
        return task
    }

    private func setSource(_ snapshot: FileTab.DelimitedSnapshot) {
        cancelWrappedPreparation()
        self.snapshot = snapshot
        source = snapshot.source as NSString
        previousMatches = []
    }

    private struct ViewportAnchor {
        let column: Int
        let row: Int?
        let offset: CGPoint
    }

    private func viewportAnchor(in next: DelimitedTablePresentation,
                                update: DelimitedTableControls.ProjectionUpdate) -> ViewportAnchor {
        let origin = scrollView.contentView.bounds.origin
        let columns = update.columns
        let leading = max(0, table.documentColumn(at: origin.x))
        let survivingColumn = columns?[leading]
        let column = if let columns, survivingColumn == nil {
            (leading..<table.documentColumnCount).lazy.compactMap { columns[$0] }.first
                ?? (0..<leading).reversed().lazy.compactMap { columns[$0] }.first ?? 0
        } else { survivingColumn ?? leading }
        let x = columns == nil || survivingColumn != nil
            ? origin.x - table.documentColumnRect(leading).minX : 0
        let top = table.row(at: origin)
        guard let previous = presentation?.rows, previous.indices.contains(top), let records = update.records else {
            return ViewportAnchor(column: column, row: nil, offset: CGPoint(x: x, y: origin.y))
        }
        func map(_ record: Int) -> Int? {
            records.reduce(Optional(record)) { result, change in result.flatMap { change.record(after: $0) } }
        }
        if let exact = map(previous[top]).flatMap({ next.rows.firstIndex(of: $0) }) {
            return ViewportAnchor(column: column, row: exact,
                                  offset: CGPoint(x: x, y: origin.y - table.rect(ofRow: top).minY))
        }
        let visible = Set(next.rows)
        func surviving(_ old: Int) -> Int? { map(old).flatMap { visible.contains($0) ? $0 : nil } }
        let neighbor = previous[(top + 1)...].lazy.compactMap(surviving).first
            ?? previous[..<top].reversed().lazy.compactMap(surviving).first
        let row = neighbor.flatMap { next.rows.firstIndex(of: $0) }
            ?? min(top, max(0, next.rows.count - 1))
        return ViewportAnchor(column: column, row: row, offset: CGPoint(x: x, y: 0))
    }

    private func restoreViewport(_ anchor: ViewportAnchor) {
        scrollView.tile()
        layoutSubtreeIfNeeded()
        let column = table.documentColumnRect(anchor.column)
        let y: CGFloat
        if let index = anchor.row {
            let row = (0..<table.numberOfRows).contains(index) ? table.rect(ofRow: index) : .zero
            y = row.minY + min(max(0, anchor.offset.y), max(0, row.height - 1))
        } else {
            y = anchor.offset.y
        }
        scrollViewport(to: CGPoint(
            x: column.minX + min(max(0, anchor.offset.x), max(0, column.width - 1)), y: y
        ))
    }

    private func scrollViewport(to point: CGPoint) {
        let clip = scrollView.contentView
        let proposed = NSRect(origin: point, size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    private func publish(_ snapshot: FileTab.DelimitedSnapshot, presentation: DelimitedTablePresentation,
                         rowsBefore: [Int]?, move: [Int: Int]?, restoring viewport: ViewportAnchor? = nil) {
        if self.snapshot?.requestID != snapshot.requestID { setSource(snapshot) }
        self.presentation = presentation
        clearWrappedRows()
        table.reloadData()
        needsLayout = true
        if let viewport { restoreViewport(viewport) }
        if let rowsBefore {
            table.remapRows(from: rowsBefore, to: presentation.rows, columns: move)
        } else {
            table.clearSelection()
        }
        table.headerView?.needsDisplay = true
        finishProjectionUpdate()
    }

    private func finishProjectionUpdate() {
        refreshWrappedRows()
        guard let controls, controls.grid === self else { return }
        controls.finishProjectionUpdate()
        if let target = controls.pendingSelection {
            controls.pendingSelection = nil
            restoreSelection(target)
        }
    }

    private func refreshEditedCell(_ cell: DelimitedTablePresentation.Cell, current: DelimitedTableIndex,
                                   presentation: DelimitedTablePresentation, rowsChanged: Bool) {
        guard table.documentColumns.indices.contains(cell.column) else { return }
        if cell.row == 0 {
            let title = DelimitedTablePresentation.value(in: source, index: current, record: 0, column: cell.column,
                                                          limit: DelimitedTableIndex.displayLimit)
            table.updateColumns { table.documentColumns[cell.column].title = title }
            wrappedHeaderHeight = nil
        }
        let row = rowsChanged ? nil : presentation.rows.firstIndex(of: cell.row)
        refreshWrappedRows(editedRow: row)
        guard let row else { return }
        if let label = table.documentView(atColumn: cell.column, row: row, makeIfNecessary: false) as? DelimitedCellField {
            let visible = DelimitedTablePresentation.Cell(row: row, column: cell.column)
            displayValue(in: label, at: visible)
            table.style(label, cell: visible)
        }
    }

    private func applyColumnMetrics(_ metrics: [DelimitedColumnMetrics]) {
        let scale = fontScale
        let widths = controls?.columnWidths ?? [:]
        table.documentColumns = metrics.enumerated().map { index, metric in
            .init(title: metric.title, width: table.clampedWidth(widths[index].map { $0 * scale } ?? metric.width))
        }
    }

    private func fittedWidth(_ column: Int, title: String, index: DelimitedTableIndex,
                             configuration: DelimitedTablePresentation.Configuration, samplesPerColumn: Int,
                             visibleRecords: [Int] = []) -> CGFloat {
        DelimitedColumnMetrics.fittedWidth(column, title: title, source: source, index: index,
            configuration: configuration, samplesPerColumn: samplesPerColumn, scale: fontScale,
            titleFont: table.columnTitleFont, cellFont: table.cellFont,
            maximum: DelimitedCellLayout.readableColumnWidth(font: table.cellFont, scale: fontScale),
            visibleRecords: visibleRecords)
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        guard projectionIsCurrent, !table.updatingColumns,
              let column = notification.userInfo?["NSTableColumn"] as? DelimitedColumn,
              table.documentColumns.indices.contains(column.index) else { return }
        controls?.columnWidths[column.index] = column.width / fontScale
        let changed = table.documentColumns[column.index].width != column.width
        table.updateColumns { table.documentColumns[column.index].width = column.width }
        if changed {
            refreshWrappedRows(changedColumn: column.index)
        }
        if let edit = editing { styleEditor(edit) }
    }

    func tableView(_ tableView: NSTableView, sizeToFitWidthOfColumn nativeIndex: Int) -> CGFloat {
        guard tableView.tableColumns.indices.contains(nativeIndex) else { return 0 }
        let item = tableView.tableColumns[nativeIndex]
        guard let snapshot, let column = item as? DelimitedColumn else { return item.width }
        let visible = table.rows(in: table.visibleRect)
        let rows = presentation?.rows ?? []
        var records: [Int] = []
        if let row = table.selection.caret?.row, rows.indices.contains(row) {
            records.append(rows[row])
        }
        if visible.location != NSNotFound, rows.indices.contains(visible.location) {
            records.append(contentsOf: rows[visible.location..<min(rows.count, visible.location + min(24, visible.length))])
        }
        let fitted = fittedWidth(column.index, title: column.title, index: snapshot.index,
                                 configuration: presentation?.configuration ?? .init(), samplesPerColumn: 48,
                                 visibleRecords: records)
        let viewport = scrollView.contentView.bounds.width
        return table.clampedWidth(viewport > 0 ? min(fitted, viewport) : fitted)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { presentation?.rows.count ?? 0 }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard let presentation, presentation.rows.indices.contains(row) else { return table.rowHeight }
        if let height = wrappedRowHeights[row] { return height }
        return baseHeight(record: presentation.rows[row])
    }

    private func cancelWrappedPreparation() {
        rowPreparation?.task.cancel()
        rowPreparation = nil
    }

    private func clearWrappedRows() {
        cancelWrappedPreparation()
        measuredRows.removeAll()
        wrappedRowHeights.removeAll(keepingCapacity: true)
        wrappedHeaderHeight = nil
    }

    private func baseHeight(record: Int) -> CGFloat {
        guard let records = snapshot?.index.records, records.indices.contains(record) else { return table.rowHeight }
        let lines = records[record].displayLineCount
        return lines == 1 ? table.rowHeight : table.height(lines: lines)
    }

    // Horizontal virtualization changes which views exist, never the geometry
    // of a logical row. Shape complete rows off-main, only near the vertical viewport.
    private func refreshWrappedRows(changedColumn: Int? = nil, editedRow: Int? = nil) {
        guard let snapshot, let presentation, !scrollView.isHidden,
              scrollView.contentView.bounds.height > 0 else { return }
        if changedColumn != nil || editedRow != nil {
            cancelWrappedPreparation()
            if changedColumn != nil {
                measuredRows.removeAll()
                wrappedHeaderHeight = nil
            } else if let editedRow {
                measuredRows.remove(editedRow)
            }
        }
        let visible = table.rows(in: table.visibleRect)
        var rows = IndexSet()
        if visible.location != NSNotFound, visible.length > 0 {
            rows = IndexSet(integersIn: max(0, visible.location - 1)..<min(presentation.rows.count, NSMaxRange(visible) + 1))
        }
        if let editedRow, presentation.rows.indices.contains(editedRow) { rows.insert(editedRow) }
        rows.subtract(measuredRows)
        let header = wrappedHeaderHeight == nil
        guard !rows.isEmpty || header else { updateHeaderHeight(); return }
        if let pending = rowPreparation, pending.rows.isSuperset(of: rows), pending.header || !header { return }
        cancelWrappedPreparation()
        let records = rows.map { (row: $0, record: presentation.rows[$0]) }
        let widths = table.documentColumns.map(\.width)
        let size = table.cellFont.pointSize
        let scale = fontScale
        let task = Task { [weak self] in
            guard let result = try? await DelimitedRowMetrics.prepare(
                source: snapshot.source, index: snapshot.index, records: records,
                header: header, widths: widths, configuration: presentation.configuration, size: size, scale: scale
            ), !Task.isCancelled, let self else { return }
            self.rowPreparation = nil
            self.applyWrappedRows(result)
        }
        rowPreparation = (rows, header, task)
    }

    private func applyWrappedRows(_ result: DelimitedRowMetrics) {
        guard let presentation else { return }
        let clip = scrollView.contentView
        let topRow = table.row(at: clip.bounds.origin)
        let offset = topRow >= 0 ? clip.bounds.minY - table.rect(ofRow: topRow).minY : 0
        var changed = IndexSet()
        for (row, lines) in result.rows {
            let before = tableView(table, heightOfRow: row)
            let height = table.height(lines: lines)
            wrappedRowHeights[row] = height
            measuredRows.insert(row)
            if before != height { changed.insert(row) }
        }
        if let lines = result.header { wrappedHeaderHeight = table.height(lines: lines) }
        updateHeaderHeight()
        if !changed.isEmpty {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: changed)
            }
            if presentation.rows.indices.contains(topRow) {
                let row = table.rect(ofRow: topRow)
                var target = clip.bounds
                target.origin.y = row.minY + min(offset, max(0, row.height - 1))
                clip.scroll(to: clip.constrainBoundsRect(target).origin)
                scrollView.reflectScrolledClipView(clip)
            }
        }
        gutter.needsDisplay = true
        if let edit = editing { layoutEditor(edit) }
        refreshWrappedRows()
    }

    private func updateHeaderHeight() {
        guard let header = table.headerView else { return }
        // A large header must not consume the data viewport. The inline editor still opens its full value.
        let height = min(wrappedHeaderHeight ?? baseHeight(record: 0), max(table.rowHeight, bounds.height / 3))
        if header.frame.height != height {
            header.setFrameSize(NSSize(width: header.frame.width, height: height))
            scrollView.tile()
        }
        header.needsDisplay = true
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        guard let column = tableColumn as? DelimitedColumn else { return }
        selectHeaderColumn(column.index, modifiers: NSApp.currentEvent?.modifierFlags ?? [])
    }

    private func selectHeaderColumn(_ column: Int, modifiers: NSEvent.ModifierFlags) {
        guard projectionIsCurrent else { return }
        table.window?.makeFirstResponder(table)
        table.selectColumn(column, modifiers: modifiers)
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column = column as? DelimitedColumn else { return nil }
        let cell = DelimitedTablePresentation.Cell(row: row, column: column.index)
        let cellID = NSUserInterfaceItemIdentifier("bailey.csv.cell")
        let label = tableView.makeView(withIdentifier: cellID, owner: self) as? DelimitedCellField
            ?? DelimitedCellField(frame: .zero)
        label.identifier = cellID
        displayValue(in: label, at: cell)
        table.style(label, cell: cell)
        return label
    }

    private func displayValue(in label: DelimitedCellField, at cell: DelimitedTablePresentation.Cell) {
        let field = physicalCell(cell).flatMap { snapshot?.index.field(record: $0.row, column: $0.column) }
        let value = field?.value(in: source, limit: DelimitedTableIndex.displayLimit) ?? ""
        label.isNumeric = field.map { $0.contentRange(in: source).length <= DelimitedTableIndex.displayLimit } == true &&
            DelimitedTablePresentation.finiteNumber(value) != nil
        label.stringValue = value
    }

    private func value(_ cell: DelimitedTablePresentation.Cell, limit: Int? = nil) -> String {
        guard let snapshot, let presentation, presentation.rows.indices.contains(cell.row) else { return "" }
        return DelimitedTablePresentation.value(
            in: source, index: snapshot.index, record: presentation.rows[cell.row], column: cell.column, limit: limit
        )
    }

    func selectedFieldValue(requireFocus: Bool = false) -> String? {
        guard projectionIsCurrent else { return nil }
        if let editor = activeEditor, window?.firstResponder === editor {
            let range = editor.selectedRange()
            guard !editor.hasMarkedText(), range.location != NSNotFound,
                  range.length > 0, range.length < 524_288,
                  let storage = editor.textStorage, NSMaxRange(range) <= storage.length else { return nil }
            return storage.attributedSubstring(from: range).string
        }
        guard !requireFocus || window?.firstResponder === table else { return nil }
        let selection = table.selection
        guard !table.selectionIsFindMatch, let cell = selection.caret,
              selection.blocks.count == 1, selection.blocks[0].rows.count == 1,
              selection.blocks[0].columns.count == 1 else { return nil }
        return value(cell)
    }

    func acceptsProjection(_ id: UUID) -> Bool { projectionIsCurrent && presentation?.id == id }

    func showMatch(_ matches: [DelimitedTablePresentation.Cell], step: Int) {
        if let pending = columnPreparation, pending.presentation.id != presentation?.id {
            deferredMatch = (matches, step)
            return
        }
        guard projectionIsCurrent else { return }
        let changed = matches != previousMatches
        let delta = step &- previousStep
        previousMatches = matches
        previousStep = step
        guard !matches.isEmpty, delta != 0 || (changed && controls?.showsFind == true) else {
            if changed { updateFindPosition() }
            return
        }

        let count = matches.count
        let start: Int
        if let caret = table.selection.caret {
            let index = DelimitedTablePresentation.matchIndex(atOrAfter: caret, in: matches)
            if delta < 0 { start = (index + count - 1) % count }
            else if delta > 0, index < count, matches[index] == caret { start = (index + 1) % count }
            else { start = index % count }
        } else {
            start = delta < 0 ? count - 1 : 0
        }
        let offset = delta == 0 ? 0 : (delta - (delta > 0 ? 1 : -1)) % count
        table.select(matches[(start + offset + count) % count], reveal: true, findMatch: true)
    }

    private func updateFindPosition() {
        guard let controls, controls.showsFind else { return }
        let query = controls.query
        let caret = table.selection.caret
        let projection = presentation?.id
        // Selection changes may occur during a SwiftUI representable update.
        // Publish only after validating the actual current projection and caret.
        DispatchQueue.main.async { [weak self, weak controls] in
            guard let self, let controls, controls.showsFind, controls.query == query,
                  self.presentation?.id == projection, self.table.selection.caret == caret else { return }
            let position = caret.flatMap { cell -> Int? in
                let index = DelimitedTablePresentation.matchIndex(atOrAfter: cell, in: self.previousMatches)
                return self.previousMatches.indices.contains(index) && self.previousMatches[index] == cell ? index : nil
            }
            if controls.matchPosition != position { controls.matchPosition = position }
        }
    }

    private func physicalCell(_ cell: DelimitedTablePresentation.Cell) -> DelimitedTablePresentation.Cell? {
        guard let presentation, presentation.rows.indices.contains(cell.row),
              (0..<table.documentColumnCount).contains(cell.column) else { return nil }
        return .init(row: presentation.rows[cell.row], column: cell.column)
    }

    private func beginEditing(_ cell: DelimitedTablePresentation.Cell) {
        guard projectionIsCurrent, editing == nil, let physical = physicalCell(cell) else { return }
        table.select(cell, reveal: true)
        table.layoutSubtreeIfNeeded()
        beginField(physical, displayed: cell, selecting: .cell(physical))
    }

    private func editHeader(_ column: Int) -> Bool {
        guard projectionIsCurrent, editing == nil, table.documentColumns.indices.contains(column) else { return false }
        table.scrollDocumentColumnToVisible(column)
        beginField(.init(row: 0, column: column), displayed: nil, selecting: .column(column))
        return editing != nil
    }

    private func beginField(_ physical: DelimitedTablePresentation.Cell,
                            displayed: DelimitedTablePresentation.Cell?, selecting selection: DelimitedTableControls.PendingSelection) {
        guard editing == nil, let window, let file, let snapshot,
              let field = snapshot.index.field(record: physical.row, column: physical.column) else { return }
        let editable = file.canEditDelimited(snapshot)
        if editable, !file.beginDelimitedEditing(in: self, using: snapshot) { return }
        let original = field.value(in: source)
        let editor = NSTextView(usingTextLayoutManager: true)
        editor.isEditable = editable
        editor.isSelectable = true
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.string = original
        editor.delegate = self
        editor.setAccessibilityIdentifier(displayed == nil ? "bailey.csv.header.editor" : "bailey.csv.cell.editor")
        let input = NSScrollView()
        input.borderType = .noBorder
        input.hasVerticalScroller = true
        input.autohidesScrollers = true
        input.wantsLayer = true
        input.documentView = editor
        let edit = CellEdit(editor: editor, scroll: input, displayed: displayed, snapshot: snapshot,
                            physical: physical, original: original, selection: selection, editable: editable)
        editing = edit
        addSubview(input, positioned: .above, relativeTo: scrollView)
        styleEditor(edit)
        guard window.makeFirstResponder(editor) else { cancelEditing(); return }
        editor.selectAll(nil)
        editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    private func styleEditor(_ edit: CellEdit) {
        let editor = edit.editor
        let font = edit.displayed == nil ? table.columnTitleFont : table.cellFont
        if !editor.hasMarkedText(), editor.font != font { editor.font = font }
        editor.backgroundColor = palette.input
        editor.textColor = palette.text
        editor.insertionPointColor = palette.focus
        editor.selectedTextAttributes = [.backgroundColor: palette.selection, .foregroundColor: palette.selectedText]
        editor.textContainerInset = NSSize(width: DelimitedCellLayout.horizontalPadding(scale: fontScale),
                                           height: DelimitedCellLayout.verticalPadding(scale: fontScale))
        edit.scroll.backgroundColor = palette.input
        edit.scroll.layer?.borderColor = palette.focus.cgColor
        edit.scroll.layer?.borderWidth = 1 / (window?.backingScaleFactor ?? 1)
        layoutEditor(edit)
    }

    private func layoutEditor(_ edit: CellEdit) {
        let clip = scrollView.contentView
        var viewport = convert(clip.bounds, from: clip)
        let cell: NSRect
        if let displayed = edit.displayed {
            guard displayed.row < table.numberOfRows, displayed.column < table.documentColumnCount else { return }
            cell = convert(table.documentCellFrame(atColumn: displayed.column, row: displayed.row), from: table)
        } else {
            guard let header = table.headerView, table.documentColumns.indices.contains(edit.physical.column) else { return }
            let column = table.documentColumnRect(edit.physical.column)
            cell = convert(NSRect(x: column.minX, y: header.bounds.minY, width: column.width,
                                  height: header.bounds.height), from: header)
            viewport = viewport.union(convert(header.bounds, from: header).intersection(scrollView.frame))
        }
        guard viewport.width > 0, viewport.height > 0 else { return }
        let x = min(max(viewport.minX, cell.minX), max(viewport.minX, viewport.maxX - min(cell.width, viewport.width)))
        let top = min(max(viewport.minY + min(cell.height, viewport.height), cell.maxY), viewport.maxY)
        let availableWidth = max(1, viewport.maxX - x)
        let availableHeight = max(1, top - viewport.minY)
        let editor = edit.editor
        let font = editor.font ?? table.cellFont
        let inset = editor.textContainerInset
        let size: NSSize
        if let storage = editor.textStorage, storage.length <= DelimitedTableIndex.displayLimit {
            let value = storage.string
            let width = min(availableWidth, max(cell.width, ceil(DelimitedCellLayout.textWidth(value, font: font) + 2 * inset.width + 2)))
            let textWidth = max(1, width - 2 * inset.width)
            let textHeight = (value as NSString).boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
            let lines = DelimitedCellLayout.lines(value).count
            let height = max(cell.height, ceil(max(textHeight + 2 * inset.height + 1, table.height(lines: lines))))
            size = NSSize(width: width, height: min(availableHeight, height))
        } else {
            // Long values remain fully editable in the native scrolling text view without measuring the entire field on each key.
            size = NSSize(width: availableWidth, height: availableHeight)
        }
        let frame = NSRect(x: x, y: top - size.height, width: size.width, height: size.height)
        if edit.scroll.frame != frame { edit.scroll.frame = frame }
        let contentSize = edit.scroll.contentSize
        editor.minSize = NSSize(width: contentSize.width, height: contentSize.height)
        editor.maxSize = NSSize(width: contentSize.width, height: .greatestFiniteMagnitude)
        if editor.frame.width != contentSize.width || editor.frame.height < contentSize.height {
            editor.setFrameSize(NSSize(width: contentSize.width, height: max(contentSize.height, editor.frame.height)))
        }
    }

    func textDidChange(_ notification: Notification) {
        guard let edit = editing, notification.object as? NSTextView === edit.editor else { return }
        layoutEditor(edit)
    }

    func undoManager(for view: NSTextView) -> UndoManager? { editing?.undo }

    var canFinishEditing: Bool { editing?.editor.hasMarkedText() != true }

    func finishEditing() {
        guard let edit = editing, canFinishEditing else { return }
        completeEditing(edit, returnFocus: true)
    }

    private func endEditingForProjectionChange() {
        finishEditing()
        guard let edit = editing else { return }
        if edit.editable { file?.retainDelimitedEditing(in: self, draft: edit.draft(value: edit.editor.string)) }
        cancelEditing()
    }

    private func removeEditor(_ edit: CellEdit, returnFocus: Bool) {
        editing = nil
        edit.editor.delegate = nil
        if returnFocus, window?.firstResponder === edit.editor { window?.makeFirstResponder(table) }
        edit.scroll.removeFromSuperview()
    }

    func cancelEditing() {
        guard let edit = editing else { return }
        if edit.editable { file?.endDelimitedEditing(in: self) }
        removeEditor(edit, returnFocus: true)
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let edit = editing, textView === edit.editor, !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            cancelEditing()
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            if edit.editable { textView.insertText("\n", replacementRange: textView.selectedRange()) }
        case #selector(NSResponder.insertNewline(_:)):
            completeEditing(edit, returnFocus: true)
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            completeEditing(edit, movement: commandSelector == #selector(NSResponder.insertBacktab(_:)) ? NSBacktabTextMovement : NSTabTextMovement,
                            returnFocus: true)
        default: return false
        }
        return true
    }

    func textDidEndEditing(_ notification: Notification) {
        guard let edit = editing, notification.object as? NSTextView === edit.editor else { return }
        if edit.editor.hasMarkedText(), edit.editable {
            file?.retainDelimitedEditing(in: self, draft: edit.draft(value: edit.editor.string))
            removeEditor(edit, returnFocus: false)
        } else {
            completeEditing(edit, returnFocus: false)
        }
    }

    private func completeEditing(_ edit: CellEdit, movement: Int? = nil, returnFocus: Bool) {
        let value = edit.editor.string
        removeEditor(edit, returnFocus: returnFocus)
        guard edit.editable else { return }
        var destination = edit.selection
        if let cell = edit.displayed,
           movement == NSTabTextMovement || movement == NSBacktabTextMovement,
           let next = table.adjacent(to: cell, backwards: movement == NSBacktabTextMovement),
           let physical = physicalCell(next) {
            destination = .cell(physical)
        }
        if value.utf16.elementsEqual(edit.original.utf16) {
            file?.endDelimitedEditing(in: self)
            restoreSelection(destination)
            return
        }
        file?.commitDelimitedEditing(in: self, draft: edit.draft(value: value, selecting: destination))
    }

    private func restoreSelection(_ target: DelimitedTableControls.PendingSelection) {
        switch target {
        case .cell(let cell):
            if let row = presentation?.rows.firstIndex(of: cell.row),
               table.documentColumns.indices.contains(cell.column) {
                let target = DelimitedTablePresentation.Cell(row: row, column: cell.column)
                let selection = table.selection
                if selection.caret == target, selection.blocks.count == 1,
                   selection.blocks[0].rows.count == 1, selection.blocks[0].columns.count == 1,
                   !table.selectionIsFindMatch {
                    table.scrollToVisible(table.documentCellFrame(atColumn: target.column, row: target.row))
                } else {
                    table.select(target, reveal: true)
                }
            }
        case .column(let column):
            if table.documentColumns.indices.contains(column) {
                table.scrollDocumentColumnToVisible(column)
                table.selectColumn(column, modifiers: [])
            }
        }
    }

    /// Read a rectangular TSV clipboard using the same parser as file data.
    /// Literal text (including formulas) is never evaluated or reformatted.
    func paste(_ text: String) {
        guard projectionIsCurrent, let file, let snapshot, let presentation,
              let origin = table.selection.caret, presentation.rows.indices.contains(origin.row) else { return }
        file.submitDelimitedEdit(.paste(text, rows: presentation.rows, origin: origin,
                                        columns: table.documentColumnCount),
                                 using: snapshot,
                                 selecting: .init(row: presentation.rows[origin.row], column: origin.column))
    }

    private struct RecordMenuTarget {
        let projection: UUID
        let row: Int?
        let selection: DelimitedTablePresentation.Selection
    }

    fileprivate func recordMenu(at row: Int?) -> NSMenu? {
        guard projectionIsCurrent, let file, let snapshot, let presentation,
              file.canEditDelimited(snapshot), !file.hasPendingDelimitedEdit else { return nil }
        let target = RecordMenuTarget(projection: presentation.id, row: row, selection: table.selection)
        let menu = NSMenu()
        func item(_ title: String, action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = target
            return item
        }
        let insertion = row == nil ? String(localized: "Insert Row", table: "Editor")
            : String(localized: "Insert Row After", table: "Editor")
        menu.addItem(item(insertion, action: #selector(insertRow(_:))))
        if row != nil {
            menu.addItem(item(String(localized: "Delete Rows", table: "Editor"), action: #selector(deleteRows(_:))))
        }
        return menu
    }

    private func recordTarget(_ sender: NSMenuItem) -> RecordMenuTarget? {
        guard projectionIsCurrent, let target = sender.representedObject as? RecordMenuTarget,
              target.projection == presentation?.id else { return nil }
        return target
    }

    @objc private func insertRow(_ sender: NSMenuItem) {
        guard let target = recordTarget(sender), let snapshot else { return }
        let row = target.row.flatMap { recordNumber($0) } ?? snapshot.index.records.count
        let column = max(0, table.documentColumn(at: scrollView.contentView.bounds.minX))
        file?.submitDelimitedEdit(.insertRows(before: row, count: 1), using: snapshot,
                                  selecting: .init(row: row, column: column))
    }

    @objc private func deleteRows(_ sender: NSMenuItem) {
        guard let target = recordTarget(sender), let snapshot, let presentation else { return }
        let rows = Set(target.selection.rows.compactMap { row in
            guard presentation.rows.indices.contains(row),
                  target.selection.columns(in: row).count == table.documentColumnCount else { return nil as Int? }
            return presentation.rows[row]
        })
        guard !rows.isEmpty else { return }
        file?.submitDelimitedEdit(.deleteRows(rows), using: snapshot, selecting: nil)
    }

    private func clearSelection() {
        let selection = table.selection
        guard projectionIsCurrent, !selection.blocks.isEmpty, let snapshot, let presentation else { return }
        let scope = DelimitedTablePresentation.FieldScope(rows: presentation.rows,
                                                          columns: selection.columns, selection: selection)
        file?.submitDelimitedEdit(.clear(scope), using: snapshot)
    }

    private func copySelection() {
        guard projectionIsCurrent, let presentation, let snapshot, !table.selection.blocks.isEmpty else { return }
        copyTask?.cancel()
        let selection = table.selection
        let changeCount = NSPasteboard.general.changeCount
        copyTask = Task { [weak self] in
            guard let value = try? await presentation.copy(selection, source: snapshot.source, index: snapshot.index),
                  !Task.isCancelled, let self, self.presentation?.id == presentation.id, self.projectionIsCurrent,
                  self.window?.isKeyWindow == true, NSPasteboard.general.changeCount == changeCount else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
    }

    private func columnMenu(_ column: Int) -> NSMenu? {
        guard projectionIsCurrent, let controls, let presentation,
              table.documentColumns.indices.contains(column) else { return nil }
        let menu = NSMenu()
        func item(_ title: String, action: Selector, tag: Int = 0) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.representedObject = presentation.id
            return item
        }
        menu.addItem(item(String(localized: "Sort Ascending", table: "Editor"), action: #selector(sortAscending(_:)), tag: column))
        menu.addItem(item(String(localized: "Sort Descending", table: "Editor"), action: #selector(sortDescending(_:)), tag: column))
        if controls.configuration.sort.contains(where: { $0.column == column }) {
            menu.addItem(item(String(localized: "Clear Column Sort", table: "Editor"), action: #selector(clearSort(_:)), tag: column))
        }
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Filter Column…", table: "Editor"), action: #selector(filter(_:)), tag: column))
        if controls.configuration.filters[column] != nil {
            menu.addItem(item(String(localized: "Clear Column Filter", table: "Editor"), action: #selector(clearFilter(_:)), tag: column))
        }
        if let snapshot, let file, file.canEditDelimited(snapshot), !file.hasPendingDelimitedEdit {
            let count = snapshot.index.columnCount
            if (1...DelimitedTableIndex.maximumColumns).contains(count) {
                menu.addItem(.separator())
                if count < DelimitedTableIndex.maximumColumns {
                    menu.addItem(item(String(localized: "Insert Column Left", table: "Editor"), action: #selector(insertColumnLeft(_:)), tag: column))
                    menu.addItem(item(String(localized: "Insert Column Right", table: "Editor"), action: #selector(insertColumnRight(_:)), tag: column))
                }
                if count > 1 {
                    let selected = table.wholeColumns
                    let columns = selected.contains(column) ? selected : IndexSet(integer: column)
                    if columns.count < count {
                        let deletion = item(String(localized: "Delete Column", table: "Editor"),
                                            action: #selector(deleteColumn(_:)), tag: column)
                        deletion.representedObject = ColumnDeletion(projection: presentation.id, columns: columns)
                        menu.addItem(deletion)
                    }
                }
            }
        }
        return menu
    }

    private struct ColumnDeletion {
        let projection: UUID
        let columns: IndexSet
    }

    private func changeColumns(_ transform: (inout [Int?]) -> Void) {
        guard projectionIsCurrent, let snapshot,
              (1...DelimitedTableIndex.maximumColumns).contains(snapshot.index.columnCount) else { return }
        var order = (0..<snapshot.index.columnCount).map(Optional.some)
        transform(&order)
        guard (1...DelimitedTableIndex.maximumColumns).contains(order.count) else { return }
        file?.submitDelimitedEdit(.columns(order), using: snapshot, selecting: nil)
    }

    @objc private func insertColumnLeft(_ sender: NSMenuItem) {
        if accepts(sender) { changeColumns { $0.insert(nil, at: sender.tag) } }
    }

    @objc private func insertColumnRight(_ sender: NSMenuItem) {
        if accepts(sender) { changeColumns { $0.insert(nil, at: sender.tag + 1) } }
    }

    @objc private func deleteColumn(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ColumnDeletion, target.projection == projectionID else { return }
        changeColumns { order in
            for column in target.columns.reversed() { order.remove(at: column) }
        }
    }

    private var canReorderColumns: Bool {
        guard projectionIsCurrent, editing == nil, let snapshot, let file,
              (2...DelimitedTableIndex.maximumColumns).contains(snapshot.index.columnCount),
              !file.hasPendingDelimitedEdit else { return false }
        return file.canEditDelimited(snapshot)
    }

    // Keep the native table in physical field order throughout the gesture.
    // Only the completed, still-current drop may change the document.
    @discardableResult
    func trackColumnReorder(from column: Int, _ track: (() -> Bool) -> Int?) -> Bool {
        guard canReorderColumns, let projectionID,
              table.documentColumns.indices.contains(column) else { return false }
        let isCurrent = { self.projectionID == projectionID && self.canReorderColumns }
        guard let destination = track(isCurrent), destination != column,
              isCurrent(), table.documentColumns.indices.contains(destination) else { return true }
        table.window?.makeFirstResponder(table)
        guard isCurrent() else { return true }
        changeColumns { order in
            let moved = order.remove(at: column)
            order.insert(moved, at: destination)
        }
        return true
    }

    private func accepts(_ sender: NSMenuItem) -> Bool {
        guard let id = sender.representedObject as? UUID else { return false }
        return acceptsProjection(id)
    }

    @objc private func filter(_ sender: NSMenuItem) {
        guard accepts(sender), let snapshot, let presentation else { return }
        onFilter(sender.tag, .init(parse: snapshot.parseRequest, configuration: presentation.configuration))
    }

    @objc private func sortAscending(_ sender: NSMenuItem) { sort(sender, ascending: true) }
    @objc private func sortDescending(_ sender: NSMenuItem) { sort(sender, ascending: false) }

    private func sort(_ sender: NSMenuItem, ascending: Bool) {
        guard accepts(sender), let controls else { return }
        let rest = controls.configuration.sort.filter { $0.column != sender.tag }
        controls.configuration.sort = [.init(column: sender.tag, ascending: ascending)] + rest
    }

    @objc private func clearSort(_ sender: NSMenuItem) {
        guard accepts(sender) else { return }
        controls?.configuration.sort.removeAll { $0.column == sender.tag }
    }

    @objc private func clearFilter(_ sender: NSMenuItem) {
        guard accepts(sender) else { return }
        controls?.configuration.filters.removeValue(forKey: sender.tag)
    }
}

private final class DelimitedRecordGutter: NSView {
    private weak var grid: DelimitedGrid?
    private var font: NSFont { grid?.table.recordFont ?? .monospacedSystemFont(ofSize: 10, weight: .regular) }
    override var isFlipped: Bool { true }

    init(grid: DelimitedGrid) {
        self.grid = grid
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Record Numbers", table: "Editor"))
        setAccessibilityIdentifier("bailey.csv.records")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var preferredWidth: CGFloat {
        let digits = String(grid?.recordCount ?? 0).count
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let numberWidth = ("0" as NSString).size(withAttributes: attributes).width * CGFloat(digits)
        let padding = DelimitedCellLayout.horizontalPadding(scale: DelimitedCellLayout.scale(for: grid?.table.cellFont.pointSize ?? CGFloat(FontSizeRole.table.defaultSize)))
        return ceil(max(numberWidth, ("#" as NSString).size(withAttributes: attributes).width) + 2 * padding)
    }

    private var headerRect: NSRect {
        guard let header = grid?.table.headerView else { return .zero }
        let geometry = convert(header.bounds, from: header)
        return NSRect(x: 0, y: geometry.minY, width: bounds.width, height: geometry.height)
    }

    private var viewport: NSRect {
        guard let clip = grid?.scrollView.contentView else { return .zero }
        let geometry = convert(clip.bounds, from: clip)
        return NSRect(x: 0, y: geometry.minY, width: bounds.width, height: geometry.height).intersection(bounds)
    }

    private func rowRect(_ row: Int, in table: NSTableView) -> NSRect {
        let geometry = convert(table.rect(ofRow: row), from: table)
        return NSRect(x: 0, y: geometry.minY, width: bounds.width, height: geometry.height)
    }

    private func visibleRows(in table: NSTableView) -> Range<Int> {
        let range = table.rows(in: table.visibleRect)
        return range.location == NSNotFound ? 0..<0 : range.location..<NSMaxRange(range)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let grid else { return }
        let palette = grid.palette
        let table = grid.table
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        palette.background.setFill()
        dirtyRect.intersection(bounds).fill()
        func label(_ title: String, in rect: NSRect, color: NSColor) {
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let size = (title as NSString).size(withAttributes: attributes)
            let padding = DelimitedCellLayout.horizontalPadding(scale: DelimitedCellLayout.scale(for: table.cellFont.pointSize))
            (title as NSString).draw(at: NSPoint(x: max(0, rect.maxX - size.width - padding),
                                                 y: floor(rect.minY + min(rect.height, table.rowHeight) / 2 - size.height / 2)),
                                     withAttributes: attributes)
            palette.grid.setFill()
            NSRect(x: 0, y: rect.maxY - pixel, width: rect.width, height: pixel).fill()
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: viewport).addClip()
        for row in visibleRows(in: table) {
            guard let number = grid.recordNumber(row) else { continue }
            let rect = rowRect(row, in: table)
            guard rect.intersects(dirtyRect) else { continue }
            let selected = table.selection.columns(in: row).count == table.documentColumnCount
            if selected {
                (window?.isKeyWindow == true ? palette.selection : palette.inactiveSelection).setFill()
                rect.fill()
            }
            label(String(number), in: rect, color: selected ? palette.selectedText : palette.recordText)
        }
        NSGraphicsContext.restoreGraphicsState()
        label("#", in: headerRect, color: palette.recordText)
        palette.grid.setFill()
        NSRect(x: bounds.maxX - pixel, y: bounds.minY, width: pixel, height: bounds.height).fill()
    }

    private func row(at point: NSPoint, in table: NSTableView) -> Int? {
        guard viewport.contains(point) else { return nil }
        let point = table.convert(point, from: self)
        let row = table.row(at: NSPoint(x: table.visibleRect.midX, y: point.y))
        return row >= 0 ? row : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard let grid, grid.projectionIsCurrent else { return }
        let point = convert(event.locationInWindow, from: nil)
        if headerRect.contains(point) {
            activate(nil, modifiers: event.modifierFlags)
        } else if let row = row(at: point, in: grid.table) {
            activate(row, modifiers: event.modifierFlags)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let grid, grid.projectionIsCurrent else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        if grid.table.numberOfRows == 0, headerRect.contains(point) {
            return grid.recordMenu(at: nil)
        }
        guard let row = row(at: point, in: grid.table) else { return nil }
        if grid.table.selection.columns(in: row).count != grid.table.documentColumnCount {
            guard activate(row, modifiers: []) else { return nil }
        } else {
            window?.makeFirstResponder(grid.table)
        }
        return grid.recordMenu(at: row)
    }

    @discardableResult
    private func activate(_ row: Int?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let grid, grid.projectionIsCurrent, grid.table.numberOfRows > 0 else { return false }
        if let row, !visibleRows(in: grid.table).contains(row) { return false }
        window?.makeFirstResponder(grid.table)
        if let row { grid.table.selectRecord(row, modifiers: modifiers) } else { grid.table.selectAll(nil) }
        return true
    }

    override func accessibilityChildren() -> [Any]? {
        guard let grid, let window, grid.projectionIsCurrent else { return [] }
        let selected = grid.table.selection
        let projection = grid.projectionID
        func element(_ title: String, frame: NSRect, row: Int?) -> DelimitedRecordAXElement {
            let button = DelimitedRecordAXElement { [weak self] in
                guard let self, self.grid?.projectionID == projection else { return false }
                return self.activate(row, modifiers: [])
            }
            button.setAccessibilityRole(.button)
            button.setAccessibilityLabel(title)
            button.setAccessibilityParent(self)
            button.setAccessibilityFrame(window.convertToScreen(convert(frame, to: nil)))
            button.setAccessibilityEnabled(grid.table.numberOfRows > 0)
            if let row {
                button.setAccessibilitySelected(selected.columns(in: row).count == grid.table.documentColumnCount)
            }
            return button
        }
        let all = element(String(localized: "Select All Cells", table: "Editor"), frame: headerRect, row: nil)
        return [all] + visibleRows(in: grid.table).compactMap { row in
            guard let number = grid.recordNumber(row) else { return nil }
            let frame = rowRect(row, in: grid.table).intersection(viewport)
            guard !frame.isEmpty else { return nil }
            return element(String(localized: "Record \(number)", table: "Editor"), frame: frame, row: row)
        }
    }
}

private nonisolated final class DelimitedRecordAXElement: NSAccessibilityElement {
    private let press: @MainActor @Sendable () -> Bool

    init(press: @escaping @MainActor @Sendable () -> Bool) {
        self.press = press
        super.init()
    }

    override func accessibilityPerformPress() -> Bool {
        MainActor.assumeIsolated(press)
    }
}

private final class DelimitedHeader: NSTableHeaderView {
    var onMenu: (Int) -> NSMenu? = { _ in nil }
    var onEdit: (Int) -> Bool = { _ in false }
    var onClick: (Int, NSEvent.ModifierFlags) -> Void = { _, _ in }
    var onTrack: (Int, (() -> Bool) -> Int?) -> Bool = { _, _ in false }
    private var dropMarker: NSRect?

    override func mouseDown(with event: NSEvent) {
        guard let table = tableView as? DelimitedNativeTable, table.acceptsGridActions() else { return }
        let point = convert(event.locationInWindow, from: nil)
        let column = table.documentColumn(at: point.x)
        // Dividers retain AppKit's native resize and double-click fit behavior.
        guard column >= 0, documentHeaderRect(column, table: table).insetBy(dx: 4, dy: 0).contains(point) else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2, onEdit(column) { return }
        if !onTrack(column, { isCurrent in
            trackDrop(from: column, event: event, isCurrent: isCurrent)
        }) {
            super.mouseDown(with: event)
        }
    }

    private func trackDrop(from source: Int, event: NSEvent, isCurrent: () -> Bool) -> Int? {
        guard let window, let table = tableView as? DelimitedNativeTable,
              let scroll = table.enclosingScrollView else { return nil }
        let origin = event.locationInWindow
        var pointer = origin
        var dragging = false
        var lastScroll = ContinuousClock.now
        defer { setDropMarker(nil) }
        while isCurrent(), self.window === window, tableView === table {
            // A bounded wait also permits horizontal scrolling when the pointer stops at an edge.
            let next = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown],
                                       until: Date(timeIntervalSinceNow: dragging ? 1 / 30 : 0.1),
                                       inMode: .eventTracking, dequeue: true)
            guard isCurrent(), self.window === window else { return nil }
            if let next {
                if next.type == .keyDown {
                    if next.keyCode == 53 { return nil }
                    continue
                }
                guard next.windowNumber == window.windowNumber else { return nil }
                pointer = next.locationInWindow
                if next.type == .leftMouseUp {
                    if !dragging {
                        if documentHeaderRect(source, table: table).contains(convert(pointer, from: nil)) {
                            onClick(source, event.modifierFlags)
                        }
                        return nil
                    }
                    return drop(at: convert(pointer, from: nil), from: source)?.destination
                }
                dragging = dragging || abs(pointer.x - origin.x) >= 4 || abs(pointer.y - origin.y) >= 4
            }
            guard dragging else { continue }
            let now = ContinuousClock.now
            if lastScroll.duration(to: now) >= .milliseconds(33) {
                scrollAtEdge(convert(pointer, from: nil), in: scroll)
                lastScroll = now
            }
            let target = drop(at: convert(pointer, from: nil), from: source)
            setDropMarker(target.flatMap { $0.destination == source ? nil : $0.marker })
        }
        return nil
    }

    private func drop(at point: NSPoint, from source: Int) -> (destination: Int, marker: NSRect)? {
        guard let table = tableView as? DelimitedNativeTable,
              table.documentColumnCount > 0, visibleRect.contains(point) else { return nil }
        let hit = table.documentColumn(at: point.x)
        let boundary: Int
        let x: CGFloat
        if hit >= 0 {
            let rect = documentHeaderRect(hit, table: table)
            let before = point.x < rect.midX
            boundary = before ? hit : hit + 1
            x = before ? rect.minX : rect.maxX
        } else {
            let last = documentHeaderRect(table.documentColumnCount - 1, table: table)
            guard point.x >= last.maxX else { return nil }
            boundary = table.documentColumnCount
            x = last.maxX
        }
        let destination = boundary > source ? boundary - 1 : boundary
        let marker = NSRect(x: x - 1, y: bounds.minY, width: 2, height: bounds.height)
        return (destination, marker)
    }

    private func scrollAtEdge(_ point: NSPoint, in scroll: NSScrollView) {
        let visible = visibleRect
        guard (visible.minY...visible.maxY).contains(point.y) else { return }
        let margin = min(24, visible.width / 4)
        let delta = point.x < visible.minX + margin ? -min(24, visible.minX + margin - point.x)
            : max(0, min(24, point.x - visible.maxX + margin))
        guard delta != 0 else { return }
        let clip = scroll.contentView
        let old = clip.bounds
        let next = clip.constrainBoundsRect(old.offsetBy(dx: delta, dy: 0)).origin
        guard next.x != old.minX else { return }
        clip.scroll(to: next)
        scroll.reflectScrolledClipView(clip)
    }

    private func setDropMarker(_ marker: NSRect?) {
        guard dropMarker != marker else { return }
        if let dropMarker { setNeedsDisplay(dropMarker) }
        dropMarker = marker
        if let marker { setNeedsDisplay(marker) }
        displayIfNeeded()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let table = tableView as? DelimitedNativeTable else { return }
        table.palette.background.setFill()
        dirtyRect.fill()
        // AppKit paints a system filler after the last installed column,
        // including a zero-width trailing spacer. Only actual document
        // columns belong to the native header renderer.
        let end = table.documentColumnRect(table.documentColumnCount - 1).maxX
        if dirtyRect.maxX <= end {
            super.draw(dirtyRect)
        } else if dirtyRect.minX < end {
            let columns = NSRect(x: dirtyRect.minX, y: dirtyRect.minY,
                                 width: end - dirtyRect.minX, height: dirtyRect.height)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: columns).addClip()
            super.draw(columns)
            NSGraphicsContext.restoreGraphicsState()
        }
        table.palette.grid.setFill()
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        NSRect(x: bounds.minX, y: bounds.maxY - pixel, width: bounds.width, height: pixel).fill()
        if let dropMarker {
            table.palette.focus.setFill()
            dropMarker.fill()
        }
    }

    private func documentHeaderRect(_ column: Int, table: DelimitedNativeTable) -> NSRect {
        let rect = table.documentColumnRect(column)
        return NSRect(x: rect.minX, y: bounds.minY, width: rect.width, height: bounds.height)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let table = tableView as? DelimitedNativeTable else { return nil }
        return onMenu(table.documentColumn(at: convert(event.locationInWindow, from: nil).x))
    }
}

private nonisolated struct DelimitedRowMetrics: Sendable {
    var rows: [Int: Int] = [:]
    var header: Int?

    @concurrent
    static func prepare(
        source: String, index: DelimitedTableIndex, records: [(row: Int, record: Int)],
        header: Bool, widths: [CGFloat], configuration: DelimitedTablePresentation.Configuration,
        size: CGFloat, scale: CGFloat
    ) async throws -> Self {
        let source = source as NSString
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let titleFont = NSFont.systemFont(ofSize: size, weight: .medium)
        func lines(record: Int) throws -> Int {
            var maximum = index.records[record].displayLineCount
            let isHeader = record == 0
            for start in stride(from: 0, to: min(widths.count, index.records[record].fieldCount), by: 32) {
                try Task.checkCancellation()
                autoreleasepool {
                    for column in start..<min(start + 32, widths.count, index.records[record].fieldCount) {
                        guard let field = index.field(record: record, column: column),
                              field.contentRange(in: source).length > 0 else { continue }
                        let width = widths[column]
                        let inner = width - 2 * DelimitedCellLayout.horizontalInset(width: width, scale: scale)
                        let markers = isHeader ? DelimitedCellLayout.headerSymbols(configuration, column: column).count : 0
                        let markerWidth = DelimitedCellLayout.headerMarkerWidth(
                            scale: scale, count: markers, availableWidth: inner)
                        maximum = max(maximum, DelimitedCellLayout.wrappedLineCount(
                            field.value(in: source, limit: DelimitedTableIndex.displayLimit),
                            font: isHeader ? titleFont : font, width: inner - CGFloat(markers) * markerWidth))
                    }
                }
            }
            return maximum
        }
        var result = Self()
        if header {
            result.header = 1
            if !index.records.isEmpty { result.header = try lines(record: 0) }
        }
        for item in records {
            try Task.checkCancellation()
            result.rows[item.row] = try lines(record: item.record)
        }
        return result
    }
}

private nonisolated struct DelimitedColumnMetrics: Sendable {
    let title: String
    let width: CGFloat

    @concurrent
    static func prepare(
        source: String, index: DelimitedTableIndex, configuration: DelimitedTablePresentation.Configuration,
        size: CGFloat, scale: CGFloat
    ) async throws -> [Self] {
        let source = source as NSString
        let count = min(index.columnCount, DelimitedTableIndex.maximumColumns)
        let titleFont = NSFont.systemFont(ofSize: size, weight: .medium)
        let cellFont = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let maximum = DelimitedCellLayout.readableColumnWidth(font: cellFont, scale: scale)
        var columns: [Self] = []
        columns.reserveCapacity(count)
        for start in stride(from: 0, to: count, by: 32) {
            try Task.checkCancellation()
            autoreleasepool {
                for column in start..<min(start + 32, count) {
                    let title = DelimitedTablePresentation.value(
                        in: source, index: index, record: 0, column: column, limit: DelimitedTableIndex.displayLimit
                    )
                    columns.append(Self(title: title, width: fittedWidth(
                        column, title: title, source: source, index: index, configuration: configuration,
                        samplesPerColumn: 4096 / count, scale: scale, titleFont: titleFont, cellFont: cellFont,
                        maximum: maximum
                    )))
                }
            }
        }
        return columns
    }

    static func fittedWidth(
        _ column: Int, title: String, source: NSString, index: DelimitedTableIndex,
        configuration: DelimitedTablePresentation.Configuration, samplesPerColumn: Int, scale: CGFloat,
        titleFont: NSFont, cellFont: NSFont, maximum: CGFloat, visibleRecords: [Int] = []
    ) -> CGFloat {
        let padding = 2 * DelimitedCellLayout.horizontalPadding(scale: scale) + 1
        let marker = CGFloat(DelimitedCellLayout.headerSymbols(configuration, column: column).count)
            * DelimitedCellLayout.headerMarkerWidth(scale: scale)
        var width = DelimitedCellLayout.textWidth(String(title.prefix(128)), font: titleFont) + marker
        func include(_ record: Int) {
            if let field = index.field(record: record, column: column) {
                width = max(width, DelimitedCellLayout.textWidth(field.value(in: source, limit: 128), font: cellFont))
            }
        }
        for record in visibleRecords where width + padding < maximum { include(record) }
        let rows = max(0, index.records.count - 1)
        let samples = min(rows, 48, samplesPerColumn)
        for sample in 0..<samples {
            if width + padding >= maximum { break }
            include(samples == 1 ? 1 : 1 + sample * (rows - 1) / (samples - 1))
        }
        return min(maximum, max(DelimitedCellLayout.minimumColumnWidth(scale: scale), ceil(width + padding)))
    }
}

enum DelimitedCellLayout {
    private static let layoutReferenceSize: CGFloat = 11
    static func scale(for size: CGFloat) -> CGFloat { size / layoutReferenceSize }
    static func recordNumberSize(for size: CGFloat) -> CGFloat { 10 * scale(for: size) }
    nonisolated static func horizontalPadding(scale: CGFloat) -> CGFloat { 4 * scale }
    static func verticalPadding(scale: CGFloat) -> CGFloat { 2 * scale }
    nonisolated static func minimumColumnWidth(scale: CGFloat) -> CGFloat { 24 * scale }
    nonisolated static func headerMarkerWidth(scale: CGFloat) -> CGFloat { 11 * scale }

    nonisolated static func headerMarkerWidth(scale: CGFloat, count: Int, availableWidth: CGFloat) -> CGFloat {
        min(headerMarkerWidth(scale: scale), availableWidth / CGFloat(max(1, count)))
    }

    nonisolated static func headerSymbols(_ configuration: DelimitedTablePresentation.Configuration, column: Int) -> [String] {
        var symbols: [String] = []
        if let direction = configuration.sort.first(where: { $0.column == column }) {
            symbols.append(direction.ascending ? "chevron.up" : "chevron.down")
        }
        if configuration.filters[column]?.isEmpty == false {
            symbols.append("line.3.horizontal.decrease")
        }
        return symbols
    }

    nonisolated static func lines(_ value: String) -> [Substring] { value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) }

    nonisolated static func textWidth(_ value: String, font: NSFont) -> CGFloat {
        lines(value).map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
    }

    nonisolated static func readableColumnWidth(font: NSFont, scale: CGFloat) -> CGFloat {
        // A reading character is not necessarily a narrow Latin glyph.
        // Use the same native font's full-width measure so short CJK values
        // need not wrap merely because their glyphs are wider.
        let measure = max(
            (String(repeating: "0", count: 20) as NSString).size(withAttributes: [.font: font]).width,
            (String(repeating: "田", count: 20) as NSString).size(withAttributes: [.font: font]).width)
        return ceil(measure + 2 * horizontalPadding(scale: scale) + 1)
    }

    static func lineHeight(font: NSFont, header: NSFont, records: NSFont) -> CGFloat {
        let layout = NSLayoutManager()
        let line = max(layout.defaultLineHeight(for: font), layout.defaultLineHeight(for: header),
                       layout.defaultLineHeight(for: records))
        return ceil(line) + 1
    }

    static func rowHeight(lines: Int, lineHeight: CGFloat, scale: CGFloat) -> CGFloat {
        ceil(CGFloat(max(1, lines)) * lineHeight + 2 * verticalPadding(scale: scale))
    }

    // Core Text may break an overlong word at a grapheme. Restrict its
    // suggestion to Unicode line opportunities so that word stays clipped
    // on one line, while prose and CJK can wrap without changing the field.
    nonisolated private static func visitLines(
        _ value: String, attributes: [NSAttributedString.Key: Any], width: CGFloat,
        visit: (NSAttributedString, NSRange) -> Bool
    ) {
        for line in lines(value) {
            let text = NSAttributedString(string: String(line), attributes: attributes)
            let fullRange = NSRange(location: 0, length: text.length)
            if text.length == 0 {
                if !visit(text, fullRange) { return }
                continue
            }
            let typesetter = CTTypesetterCreateWithAttributedString(text as CFAttributedString)
            let available = Double(max(1, width))
            let first = CTTypesetterSuggestLineBreak(typesetter, 0, available)
            if first == text.length {
                if !visit(text, fullRange) { return }
                continue
            }
            let tokenizer = CFStringTokenizerCreate(nil, text.string as CFString,
                CFRange(location: 0, length: text.length), kCFStringTokenizerUnitLineBreak, nil)
            func nextBoundary() -> Int {
                guard !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty else { return text.length }
                let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                return range.location + range.length
            }

            var boundary = nextBoundary()
            var start = 0
            while start < text.length {
                let proposed = start == 0 ? first : start + CTTypesetterSuggestLineBreak(typesetter, start, available)
                var fitted = start
                while boundary <= proposed {
                    fitted = boundary
                    if boundary == text.length { break }
                    boundary = nextBoundary()
                }
                let end = fitted > start ? fitted : boundary
                if !visit(text, NSRange(location: start, length: end - start)) { return }
                start = end
                if boundary == end, end < text.length { boundary = nextBoundary() }
            }
        }
    }

    nonisolated static func wrappedLineCount(_ value: String, font: NSFont, width: CGFloat) -> Int {
        var count = 0
        visitLines(value, attributes: [.font: font], width: width) { _, _ in
            count += 1
            return true
        }
        return max(1, count)
    }

    static func draw(_ value: String, font: NSFont, color: NSColor, in rect: NSRect, lineHeight: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: rect).addClip()
        var y = rect.minY
        visitLines(value, attributes: [.font: font, .foregroundColor: color], width: rect.width) { text, range in
            guard y < rect.maxY else { return false }
            if range.length > 0 {
                let line = text.attributedSubstring(from: range)
                let height = ceil(line.size().height)
                line.draw(at: NSPoint(x: rect.minX, y: y + max(0, floor((lineHeight - height) / 2))))
            }
            y += lineHeight
            return true
        }
    }

    nonisolated static func horizontalInset(width: CGFloat, scale: CGFloat) -> CGFloat {
        min(horizontalPadding(scale: scale), width / 4)
    }

    static func textRect(in bounds: NSRect, scale: CGFloat) -> NSRect {
        bounds.insetBy(dx: horizontalInset(width: bounds.width, scale: scale),
                       dy: min(verticalPadding(scale: scale), bounds.height / 4))
    }
}

private final class DelimitedColumn: NSTableColumn {
    var index: Int

    init(index: Int) {
        self.index = index
        super.init(identifier: .init("bailey.csv.column." + UUID().uuidString))
        headerCell = DelimitedColumnHeader(textCell: "")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("DelimitedColumn is programmatic") }
}

private final class DelimitedSpacerColumn: NSTableColumn {
    override init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(identifier: identifier)
        minWidth = 0
        resizingMask = []
        headerCell = DelimitedSpacerHeader(textCell: "")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("DelimitedSpacerColumn is programmatic") }
}

private final class DelimitedSpacerHeader: NSTableHeaderCell {
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {}
    override func isAccessibilityElement() -> Bool { false }
}

private final class DelimitedColumnHeader: NSTableHeaderCell {

    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        guard let table = (controlView as? NSTableHeaderView)?.tableView as? DelimitedNativeTable else { return }
        let palette = table.palette
        palette.background.setFill()
        frame.fill()
        let pixel = 1 / (controlView.window?.backingScaleFactor ?? 1)
        palette.grid.setFill()
        NSRect(x: frame.maxX - pixel, y: frame.minY, width: pixel, height: frame.height).fill()
        let column = table.documentColumn(at: frame.midX)
        let symbols = DelimitedCellLayout.headerSymbols(table.file?.delimitedTable.configuration ?? .init(), column: column)
        let scale = DelimitedCellLayout.scale(for: table.cellFont.pointSize)
        var textRect = DelimitedCellLayout.textRect(in: frame, scale: scale)
        let marker = DelimitedCellLayout.headerMarkerWidth(
            scale: scale, count: symbols.count, availableWidth: textRect.width)
        for name in symbols {
            let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [palette.focus]))
            let size = min(8 * scale, marker, textRect.height)
            symbol?.draw(in: NSRect(x: textRect.maxX - size, y: frame.midY - size / 2, width: size, height: size))
            textRect.size.width -= marker
        }
        DelimitedCellLayout.draw(stringValue, font: table.columnTitleFont, color: palette.text,
                                 in: textRect, lineHeight: table.textLineHeight)
    }
}

fileprivate final class DelimitedCellField: NSTextField {
    var lineHeight: CGFloat = 14
    var isNumeric = false
    var rule: NSColor? {
        didSet { if rule != oldValue { needsDisplay = true } }
    }
    var outline: NSColor? {
        didSet { if outline != oldValue { needsDisplay = true } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        cell = DelimitedCellText(textCell: "")
        cell?.usesSingleLineMode = false
        cell?.isScrollable = false
        isEditable = false
        isSelectable = false
        isBordered = false
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // The table owns cell geometry, not the intrinsic size of its displayed text.
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        if let rule {
            rule.setFill()
            NSRect(x: bounds.maxX - pixel, y: bounds.minY, width: pixel, height: bounds.height).fill()
            NSRect(x: bounds.minX, y: isFlipped ? bounds.maxY - pixel : bounds.minY,
                   width: bounds.width, height: pixel).fill()
        }
        guard let outline else { return }
        outline.setStroke()
        let border = NSBezierPath(rect: bounds.insetBy(dx: pixel / 2, dy: pixel / 2))
        border.lineWidth = pixel
        border.stroke()
    }
}

private final class DelimitedCellText: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        DelimitedCellLayout.textRect(in: rect, scale: DelimitedCellLayout.scale(for: font?.pointSize ?? CGFloat(FontSizeRole.table.defaultSize)))
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        guard let font, let textColor else { return }
        guard let field = controlView as? DelimitedCellField else { return }
        DelimitedCellLayout.draw(stringValue, font: font, color: textColor,
                                 in: drawingRect(forBounds: cellFrame), lineHeight: field.lineHeight)
    }
}

struct DelimitedPalette {
    let background: NSColor
    let text: NSColor
    let numeric: NSColor
    let recordText: NSColor
    let grid: NSColor
    let hover: NSColor
    let focus: NSColor
    let selection: NSColor
    let inactiveSelection: NSColor
    let selectedText: NSColor
    let input: NSColor

    init(_ theme: GhosttyThemeDefinition) {
        let canvas = theme.backgroundNSColor
        let foreground = theme.foregroundNSColor
        let accent = theme.accentNSColor
        background = canvas
        text = foreground
        let green = theme.paletteNSColor(2).flatMap { $0.blended(withFraction: 0.32, of: foreground) } ?? foreground
        numeric = Self.readable(green, on: canvas, toward: foreground, ratio: 4.5)
        recordText = Self.readable(theme.surfaceNSColor(elevation: 0.57), on: canvas, toward: foreground, ratio: 4.5)
        grid = theme.surfaceNSColor(elevation: 0.2)
        hover = theme.surfaceNSColor(elevation: 0.06)
        focus = Self.readable(accent, on: canvas, toward: foreground, ratio: 3)
        selection = canvas.blended(withFraction: 0.22, of: theme.selectionBackground == nil
                                    ? accent : theme.selectionBackgroundNSColor) ?? canvas
        inactiveSelection = theme.surfaceNSColor(elevation: 0.15)
        selectedText = Self.readable(theme.selectionForeground == nil ? foreground : theme.selectionForegroundNSColor,
                                     on: selection, toward: foreground, ratio: 4.5)
        input = canvas.blended(withFraction: 0.12, of: accent) ?? canvas
    }

    private static func readable(_ color: NSColor, on background: NSColor, toward text: NSColor, ratio: CGFloat) -> NSColor {
        func luminance(_ color: NSColor) -> CGFloat {
            guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
            func linear(_ value: CGFloat) -> CGFloat {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(srgb.redComponent) + 0.7152 * linear(srgb.greenComponent)
                + 0.0722 * linear(srgb.blueComponent)
        }
        let base = luminance(background) + 0.05
        for weight in [0.0, 0.25, 0.5, 0.75] {
            let candidate = color.blended(withFraction: weight, of: text) ?? text
            let level = luminance(candidate) + 0.05
            if max(base, level) / min(base, level) >= ratio { return candidate }
        }
        return text
    }
}

final class DelimitedNativeTable: NSTableView, NSMenuItemValidation {
    fileprivate var cellFont = NSFont.monospacedSystemFont(ofSize: CGFloat(FontSizeRole.table.defaultSize), weight: .regular)
    fileprivate var columnTitleFont = NSFont.systemFont(ofSize: CGFloat(FontSizeRole.table.defaultSize), weight: .medium)
    fileprivate var recordFont = NSFont.monospacedSystemFont(
        ofSize: DelimitedCellLayout.recordNumberSize(for: CGFloat(FontSizeRole.table.defaultSize)), weight: .regular)
    fileprivate lazy var textLineHeight = DelimitedCellLayout.lineHeight(font: cellFont, header: columnTitleFont, records: recordFont)

    fileprivate func updateFonts(size: CGFloat) {
        cellFont = .monospacedSystemFont(ofSize: size, weight: .regular)
        columnTitleFont = .systemFont(ofSize: size, weight: .medium)
        recordFont = .monospacedSystemFont(ofSize: DelimitedCellLayout.recordNumberSize(for: size), weight: .regular)
        textLineHeight = DelimitedCellLayout.lineHeight(font: cellFont, header: columnTitleFont, records: recordFont)
    }
    fileprivate var compactRowHeight: CGFloat { height(lines: 1) }
    fileprivate func height(lines: Int) -> CGFloat {
        DelimitedCellLayout.rowHeight(lines: lines, lineHeight: textLineHeight, scale: DelimitedCellLayout.scale(for: cellFont.pointSize))
    }

    typealias Cell = DelimitedTablePresentation.Cell
    fileprivate lazy var palette = DelimitedPalette(
        Theme.terminal(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    )
    private var hoverArea: NSTrackingArea?
    private var hoveredCell: Cell?
    // AppKit scans every attached column when it creates a row. Keep only
    // viewport columns attached without changing the logical scroll geometry.
    struct DocumentColumn {
        var title: String
        var width: CGFloat
    }

    fileprivate(set) var documentColumns: [DocumentColumn] = []
    var documentColumnCount: Int { documentColumns.count }
    private static let baseMaximumWidth = NSTableColumn(identifier: .init("maximum-width")).maxWidth

    private var minimumColumnWidth: CGFloat { DelimitedCellLayout.minimumColumnWidth(
        scale: DelimitedCellLayout.scale(for: cellFont.pointSize)
    ) }
    private var maximumColumnWidth: CGFloat { Self.baseMaximumWidth * DelimitedCellLayout.scale(for: cellFont.pointSize) }

    fileprivate func clampedWidth(_ width: CGFloat) -> CGFloat {
        max(minimumColumnWidth, min(maximumColumnWidth, width))
    }
    private var columnEdges: [CGFloat] = [0]
    private var attachedColumns: Range<Int> = 0..<0
    private var columnPreparationRect: NSRect?
    private let leadingSpace = DelimitedSpacerColumn(identifier: .init("bailey.csv.leading"))
    private let trailingSpace = DelimitedSpacerColumn(identifier: .init("bailey.csv.trailing"))
    fileprivate private(set) var updatingColumns = false

    fileprivate func updateColumns(_ update: () -> Void) {
        updatingColumns = true
        update()
        columnEdges = [0]
        columnEdges.reserveCapacity(documentColumnCount + 1)
        for column in documentColumns { columnEdges.append(columnEdges.last! + column.width) }
        columnPreparationRect = nil
        installViewportColumns(force: true)
        updatingColumns = false
    }

    override func tile() {
        if !updatingColumns { super.tile() }
    }

    override func layout() {
        refreshViewportColumns()
        super.layout()
    }

    override func prepareContent(in rect: NSRect) {
        guard !updatingColumns else { return }
        let preparation = boundedColumnPreparation(rect)
        columnPreparationRect = preparation
        refreshViewportColumns()
        super.prepareContent(in: preparation)
        constrainPreparedColumns()
    }

    private func boundedColumnPreparation(_ rect: NSRect) -> NSRect {
        let viewport = visibleRect
        let nearby = rect.intersection(viewport.insetBy(dx: -viewport.width, dy: -viewport.height))
        return (nearby.isEmpty ? viewport : viewport.union(nearby)).intersection(bounds)
    }

    private func constrainPreparedColumns() {
        let left = columnEdges[attachedColumns.lowerBound]
        let right = columnEdges[attachedColumns.upperBound]
        let prepared = preparedContentRect
        preparedContentRect = NSIntersectionRect(prepared,
            NSRect(x: left, y: prepared.minY, width: right - left, height: prepared.height))
    }

    private func edgeIndex(after x: CGFloat) -> Int {
        var lower = 0, upper = columnEdges.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if columnEdges[middle] <= x { lower = middle + 1 } else { upper = middle }
        }
        return lower
    }

    func documentColumn(at x: CGFloat) -> Int {
        let index = edgeIndex(after: x) - 1
        return documentColumns.indices.contains(index) ? index : -1
    }

    func documentColumnRect(_ column: Int) -> NSRect {
        guard documentColumns.indices.contains(column) else { return .zero }
        return NSRect(x: columnEdges[column], y: 0, width: documentColumns[column].width, height: bounds.height)
    }

    func documentColumns(in rect: NSRect) -> Range<Int> {
        guard rect.width > 0, documentColumnCount > 0 else { return 0..<0 }
        let first = min(documentColumnCount, max(0, edgeIndex(after: rect.minX) - 1))
        let endpoint = max(0, edgeIndex(after: rect.maxX) - 1)
        let last = endpoint < documentColumnCount && columnEdges[endpoint] < rect.maxX ? endpoint + 1 : endpoint
        return first..<max(first, last)
    }

    func documentCellFrame(atColumn column: Int, row: Int) -> NSRect {
        let x = documentColumnRect(column)
        let y = rect(ofRow: row)
        return NSRect(x: x.minX, y: y.minY, width: x.width, height: y.height)
    }

    func scrollDocumentColumnToVisible(_ column: Int) {
        guard documentColumns.indices.contains(column), let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let viewport = clip.bounds
        var target = viewport
        let columnRect = documentColumnRect(column)
        if columnRect.minX < viewport.minX {
            target.origin.x = columnRect.minX
        } else if columnRect.maxX > viewport.maxX {
            target.origin.x = max(columnRect.minX, columnRect.maxX - viewport.width)
        } else { return }
        let x = clip.constrainBoundsRect(target).minX
        // A column command must not change the visible record.
        clip.scroll(to: NSPoint(x: x, y: viewport.minY))
        scroll.reflectScrolledClipView(clip)
    }

    private func nativeColumnIndex(_ column: Int) -> Int? {
        guard attachedColumns.contains(column) else { return nil }
        return column - attachedColumns.lowerBound + 1
    }

    func nativeColumn(for column: Int) -> NSTableColumn? {
        guard let index = nativeColumnIndex(column), tableColumns.indices.contains(index) else { return nil }
        return tableColumns[index]
    }

    func documentView(atColumn column: Int, row: Int, makeIfNecessary: Bool) -> NSView? {
        guard let index = nativeColumnIndex(column), (0..<numberOfRows).contains(row) else { return nil }
        return view(atColumn: index, row: row, makeIfNecessary: makeIfNecessary)
    }

    fileprivate func refreshViewportColumns() {
        guard !updatingColumns else { return }
        updatingColumns = true
        installViewportColumns(force: false)
        updatingColumns = false
    }

    private func installViewportColumns(force: Bool) {
        let clip = enclosingScrollView?.contentView
        let viewport = clip?.bounds ?? visibleRect
        // Vertical scrolling must not retire the prepared horizontal columns.
        let preparation = columnPreparationRect.map {
            boundedColumnPreparation(NSRect(x: $0.minX, y: visibleRect.minY,
                                              width: $0.width, height: visibleRect.height))
        } ?? viewport
        let visible = documentColumns(in: preparation)
        if !force, attachedColumns.lowerBound <= visible.lowerBound, attachedColumns.upperBound >= visible.upperBound,
           attachedColumns.count <= visible.count + 2 { return }
        // Reusing a physical slot changes its data identity, not its position in a visual transition.
        // AppKit must publish the new fields and native geometry together during responsive scrolling.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        defer { NSAnimationContext.endGrouping() }
        let range = max(0, visible.lowerBound - 1)..<min(documentColumnCount, visible.upperBound + 1)
        let current = tableColumns
        let originals = Set(current.map(ObjectIdentifier.init))
        var next: [NSTableColumn] = []
        func attachSpace(_ spacer: NSTableColumn, width: CGFloat) {
            guard documentColumnCount > 0 else { return }
            if spacer.maxWidth < width { spacer.maxWidth = width }
            if spacer.width != width { spacer.width = width }
            next.append(spacer)
        }
        // The spacers stay in native order even at an edge with zero width.
        attachSpace(leadingSpace, width: columnEdges[range.lowerBound])
        let resized = headerView?.resizedColumn ?? -1
        let resizing = current.indices.contains(resized) ? current[resized] as? DelimitedColumn : nil
        // Native slots normally retain their physical order. Only an actual
        // divider drag binds a particular object to its logical index.
        var available = current.compactMap { $0 as? DelimitedColumn }
            .lazy.filter { $0 !== resizing }.makeIterator()
        var rebound = IndexSet()
        for index in range {
            let column = if let resizing, resizing.index == index { resizing }
                else { available.next() ?? DelimitedColumn(index: index) }
            if column.index != index || !originals.contains(ObjectIdentifier(column)) {
                column.index = index
                rebound.insert(next.count)
            }
            let geometry = documentColumns[index]
            if column.minWidth != minimumColumnWidth || column.maxWidth != maximumColumnWidth {
                column.minWidth = 0
                column.maxWidth = maximumColumnWidth
                column.minWidth = minimumColumnWidth
            }
            if column.title != geometry.title { column.title = geometry.title }
            if column.width != geometry.width { column.width = geometry.width }
            let sorted = file?.delimitedTable.configuration.sort.first { $0.column == index }
            column.headerCell.setAccessibilitySortDirection(sorted.map { $0.ascending ? .ascending : .descending } ?? .unknown)
            next.append(column)
        }
        attachSpace(trailingSpace, width: columnEdges.last! - columnEdges[range.upperBound])
        attachedColumns = range
        if current != next {
            let retained = Set(next.map(ObjectIdentifier.init))
            for column in current where !retained.contains(ObjectIdentifier(column)) { removeTableColumn(column) }
            for column in next where !originals.contains(ObjectIdentifier(column)) { addTableColumn(column) }

            // Existing slots are already in native order. Position the end
            // spacer once after appended slots, plus the actual resizing
            // column if its allocated slot changed.
            for index in next.indices.reversed() {
                let column = next[index]
                guard column === trailingSpace || column === resizing ||
                        !originals.contains(ObjectIdentifier(column)) else { continue }
                let installed = tableColumns
                guard let from = installed.firstIndex(where: { $0 === column }) else { continue }
                let successor = index + 1
                let before = successor < next.count
                    ? installed.firstIndex(where: { $0 === next[successor] }) ?? installed.count
                    : installed.count
                let to = before - (from < before ? 1 : 0)
                if from != to { moveColumn(from, toColumn: to) }
            }
        }
        super.tile()
        if let clip, clip.bounds.origin != viewport.origin {
            clip.scroll(to: clip.constrainBoundsRect(viewport).origin)
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
        if !rebound.isEmpty {
            // Rebind live cells once after the whole native geometry is ready.
            // AppKit will ask for current data normally for not-yet-realized rows.
            let count = numberOfRows
            var records = IndexSet()
            enumerateAvailableRowViews { _, row in
                if (0..<count).contains(row) { records.insert(row) }
            }
            let visibleRows = rows(in: visibleRect)
            if visibleRows.location < count {
                records.insert(integersIn: visibleRows.location..<min(count, NSMaxRange(visibleRows)))
            }
            if !records.isEmpty { reloadData(forRowIndexes: records, columnIndexes: rebound) }
        }
        constrainPreparedColumns()
    }

    private(set) var selection = DelimitedTablePresentation.Selection()
    fileprivate(set) var selectionIsFindMatch = false
    var onFocused: () -> Void = {}
    var acceptsGridActions: () -> Bool = { false }
    var onSelectionChanged: () -> Void = {}
    var onCopy: () -> Void = {}
    var onEdit: (Cell) -> Void = { _ in }
    var onPaste: (String) -> Void = { _ in }
    var onClear: () -> Void = {}
    weak var file: FileTab?
    override var undoManager: UndoManager? { file?.documentUndoManager ?? super.undoManager }

    private var focusedDocumentUndoManager: UndoManager? {
        guard window?.firstResponder === self, let file, !file.hasPendingDelimitedEdit else { return nil }
        return file.documentUndoManager
    }

    @objc func undo(_ sender: Any?) {
        guard let manager = focusedDocumentUndoManager, manager.canUndo else { return }
        manager.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard let manager = focusedDocumentUndoManager, manager.canRedo else { return }
        manager.redo()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): focusedDocumentUndoManager?.canUndo == true
        case #selector(redo(_:)): focusedDocumentUndoManager?.canRedo == true
        default: true
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocused()
        return true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        }
        if let newWindow {
            center.addObserver(self, selector: #selector(windowFocusChanged(_:)),
                               name: NSWindow.didBecomeKeyNotification, object: newWindow)
            center.addObserver(self, selector: #selector(windowFocusChanged(_:)),
                               name: NSWindow.didResignKeyNotification, object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowFocusChanged(_ notification: Notification) { refreshSelection() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved,
                                                         .mouseEnteredAndExited], owner: self)
        hoverArea = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { hover(cell(at: event)) }
    override func mouseMoved(with event: NSEvent) { hover(cell(at: event)) }
    override func mouseExited(with event: NSEvent) { hover(nil) }

    fileprivate func refreshHover() {
        guard hoveredCell != nil, let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hover(visibleRect.contains(point) ? cell(at: point) : nil)
    }

    private func hover(_ cell: Cell?) {
        guard cell != hoveredCell else { return }
        let previous = hoveredCell
        hoveredCell = cell
        for target in [previous, cell].compactMap({ $0 }) {
            guard target.row < numberOfRows, target.column < documentColumnCount,
                  let field = documentView(atColumn: target.column, row: target.row, makeIfNecessary: false) as? DelimitedCellField
            else { continue }
            style(field, cell: target)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard acceptsGridActions() else { return }
        guard let cell = cell(at: event) else { super.mouseDown(with: event); return }
        window?.makeFirstResponder(self)
        select(cell, extending: event.modifierFlags.contains(.shift), adding: event.modifierFlags.contains(.command))
        if event.clickCount == 2 { onEdit(cell) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard acceptsGridActions() else { return }
        _ = autoscroll(with: event)
        if let cell = cell(at: event) { select(cell, extending: true) }
    }

    private func cell(at event: NSEvent) -> Cell? {
        cell(at: convert(event.locationInWindow, from: nil))
    }

    private func cell(at point: NSPoint) -> Cell? {
        let row = row(at: point)
        let column = documentColumn(at: point.x)
        return row >= 0 && column >= 0 ? Cell(row: row, column: column) : nil
    }

    override func keyDown(with event: NSEvent) {
        guard acceptsGridActions(), numberOfRows > 0, documentColumnCount > 0,
              let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value else {
            super.keyDown(with: event)
            return
        }
        let previous = selection.caret ?? Cell(row: 0, column: 0)
        var row = previous.row
        var column = previous.column
        switch key {
        case 8, 127, UInt32(NSDeleteFunctionKey):
            if window?.firstResponder === self { onClear() } else { super.keyDown(with: event) }
            return
        case 13, 3:
            onEdit(previous)
            return
        case 9, 25:
            if let next = adjacent(to: previous, backwards: key == 25 || event.modifierFlags.contains(.shift)) {
                select(next, reveal: true)
            } else { super.keyDown(with: event) }
            return
        case UInt32(NSUpArrowFunctionKey): row -= 1
        case UInt32(NSDownArrowFunctionKey): row += 1
        case UInt32(NSLeftArrowFunctionKey): column -= 1
        case UInt32(NSRightArrowFunctionKey): column += 1
        default: super.keyDown(with: event); return
        }
        select(Cell(row: max(0, min(row, numberOfRows - 1)), column: max(0, min(column, documentColumnCount - 1))),
               extending: event.modifierFlags.contains(.shift), reveal: true)
    }

    override func selectAll(_ sender: Any?) {
        guard acceptsGridActions(), numberOfRows > 0, documentColumnCount > 0 else { return }
        selectionIsFindMatch = false
        selection.select(selection.caret ?? Cell(row: 0, column: 0), rows: 0..<numberOfRows, columns: 0..<documentColumnCount)
        syncSelection()
    }

    @objc func copy(_ sender: Any?) { onCopy() }
    @objc func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string) { onPaste(text) }
    }

    func adjacent(to cell: Cell, backwards: Bool) -> Cell? {
        guard documentColumnCount > 0, numberOfRows > 0 else { return nil }
        let index = cell.row * documentColumnCount + cell.column + (backwards ? -1 : 1)
        guard (0..<(numberOfRows * documentColumnCount)).contains(index) else { return nil }
        return .init(row: index / documentColumnCount, column: index % documentColumnCount)
    }

    func select(_ cell: Cell, extending: Bool = false, adding: Bool = false, reveal: Bool = false,
                findMatch: Bool = false) {
        guard (0..<numberOfRows).contains(cell.row), (0..<documentColumnCount).contains(cell.column) else { return }
        selectionIsFindMatch = findMatch
        selection.select(cell, extending: extending, adding: adding)
        if reveal { scrollToVisible(documentCellFrame(atColumn: cell.column, row: cell.row)) }
        syncSelection()
    }

    func selectRecord(_ row: Int, modifiers: NSEvent.ModifierFlags) {
        guard (0..<numberOfRows).contains(row), documentColumnCount > 0 else { return }
        selectionIsFindMatch = false
        selection.select(Cell(row: row, column: selection.caret?.column ?? 0),
                         extending: modifiers.contains(.shift), adding: modifiers.contains(.command),
                         columns: 0..<documentColumnCount)
        syncSelection()
    }

    func selectColumn(_ column: Int, modifiers: NSEvent.ModifierFlags) {
        guard numberOfRows > 0, (0..<documentColumnCount).contains(column) else { return }
        selectionIsFindMatch = false
        selection.select(Cell(row: selection.caret?.row ?? 0, column: column),
                         extending: modifiers.contains(.shift), adding: modifiers.contains(.command),
                         rows: 0..<numberOfRows)
        syncSelection()
    }

    func remapRows(from previous: [Int], to current: [Int], columns: [Int: Int]?) {
        if let columns { selection.remapColumns(columns) }
        if previous != current { selection.remapRows(from: previous, to: current) }
        syncSelection()
    }

    override func accessibilityColumns() -> [Any]? {
        guard let columns = super.accessibilityColumns(), columns.count == tableColumns.count else { return [] }
        return zip(tableColumns, columns).compactMap { $0 is DelimitedColumn ? $1 : nil }
    }

    override func accessibilitySelectedColumns() -> [Any]? {
        guard let columns = accessibilityColumns() else { return [] }
        return attachedColumns.enumerated().compactMap { offset, column in
            wholeColumns.contains(column) && columns.indices.contains(offset) ? columns[offset] : nil
        }
    }

    var wholeColumns: IndexSet {
        guard numberOfRows > 0 else { return [] }
        return selection.blocks.reduce(into: IndexSet()) { indexes, block in
            if block.rows.count == numberOfRows { indexes.formUnion(block.columns) }
        }
    }

    fileprivate func syncSelection() {
        selectRowIndexes(selection.rows, byExtendingSelection: false)
        refreshSelection()
        onSelectionChanged()
    }

    func clearSelection() {
        selection = .init()
        selectionIsFindMatch = false
        hoveredCell = nil
        syncSelection()
    }

    fileprivate func refreshSelection() {
        let columns = documentColumns(in: visibleRect)
        enumerateAvailableRowViews { _, row in
            for column in columns {
                guard let label = documentView(atColumn: column, row: row, makeIfNecessary: false) as? DelimitedCellField else { continue }
                style(label, cell: Cell(row: row, column: column))
            }
        }
    }

    fileprivate func style(_ label: DelimitedCellField, cell: Cell) {
        if label.font != cellFont { label.font = cellFont }
        label.lineHeight = textLineHeight
        let selected = selection.contains(cell)
        let active = window?.isKeyWindow == true
        label.rule = palette.grid
        label.drawsBackground = selected || hoveredCell == cell
        label.backgroundColor = selected ? (active ? palette.selection : palette.inactiveSelection) : palette.hover
        label.outline = selected ? (active ? palette.focus : palette.grid) : nil
        label.textColor = selected && active ? palette.selectedText : label.isNumeric ? palette.numeric : palette.text
        label.setAccessibilitySelected(selected)
    }
}

//  Native NSTextView rendering for the diff viewer: one "code pane" is a text
//  view inside a scroll view, a full-width decoration underlay behind it
//  (row tints, word-level emphasis, filler rows, deleted text), and a native gutter
//  with per-file line numbers to its left.
//
//  The text view is transparent and the scroll view draws no background; the
//  underlay sits *behind* the scroll view, viewport-sized, and repaints on
//  scroll and after every viewport layout pass. Everything it draws is
//  derived from the layout manager's actual fragment frames, so decorations
//  stay glued to the text through resizes, elastic scrolling, and variable
//  line heights.
//

import AppKit

/// Fixed line spacing keeps the rows of side-by-side native diffs aligned.
enum DiffTypography {
    static func lineHeight(for font: NSFont) -> CGFloat {
        ceil(NSLayoutManager().defaultLineHeight(for: font))
    }

    static func paragraphStyle(for font: NSFont) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let height = lineHeight(for: font)
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        style.defaultTabInterval = NativeCodeTextView.tabInterval
        return style
    }

    /// Measurement and painting of immutable deletion projections use identical
    /// font, tab stops, line spacing and wrapping/truncation policy.
    static func ghostLine(_ line: NSAttributedString, in textView: DiffTextView) -> NSMutableAttributedString {
        let result = NSMutableAttributedString(attributedString: line)
        result.addAttributes(ghostLayoutAttributes(in: textView),
                             range: NSRange(location: 0, length: result.length))
        return result
    }

    static func ghostLayoutAttributes(in textView: DiffTextView) -> [NSAttributedString.Key: Any] {
        let font = textView.font ?? TerminalFont.editor()
        return [.font: font, .paragraphStyle: textView.defaultParagraphStyle ?? paragraphStyle(for: font)]
    }

    static let ghostDrawingOptions: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
}

// MARK: - Colors

/// Diff colors derived from the selected ghostty theme: added/removed tints
/// from ANSI green/red over the theme background. Resolved per draw against
/// the current appearance so theme and appearance switches repaint correctly.
struct DiffColorScheme {
    let background: NSColor
    let addedRow: NSColor
    let removedRow: NSColor
    let addedEmphasis: NSColor
    let removedEmphasis: NSColor
    let fillerRow: NSColor
    let fillerStripe: NSColor
    let collapsedBand: NSColor
    let gutterText: NSColor
    let addedGutterText: NSColor
    let removedGutterText: NSColor
    let annotationText: NSColor

    static func current(dark: Bool) -> DiffColorScheme {
        let theme = Theme.terminal(dark: dark)
        let background = theme.backgroundNSColor
        // ANSI green/red follow the theme; fall back to fixed diff hues for
        // palettes that don't define them.
        let green = theme.paletteNSColor(2) ?? NSColor(
            srgbRed: 0.25, green: 0.65, blue: 0.35, alpha: 1
        )
        let red = theme.paletteNSColor(1) ?? NSColor(
            srgbRed: 0.85, green: 0.35, blue: 0.35, alpha: 1
        )
        let foreground = theme.foregroundNSColor

        func over(_ tint: NSColor, _ fraction: CGFloat) -> NSColor {
            background.blended(withFraction: fraction, of: tint) ?? background
        }

        return DiffColorScheme(
            background: background,
            addedRow: over(green, 0.16),
            removedRow: over(red, 0.16),
            addedEmphasis: over(green, 0.38),
            removedEmphasis: over(red, 0.38),
            fillerRow: over(foreground, 0.03),
            fillerStripe: over(foreground, 0.06),
            collapsedBand: over(foreground, 0.05),
            gutterText: theme.surfaceNSColor(elevation: 0.35),
            addedGutterText: over(green, 0.75),
            removedGutterText: over(red, 0.75),
            annotationText: theme.surfaceNSColor(elevation: 0.5)
        )
    }
}

/// Labels for a collapsed-run separator, shared by the foreground painter
/// and the gutter's accessibility elements.
enum DiffCollapsedRunLabel {
    static func text(hiddenLines: Int) -> String {
        hiddenLines == 1
            ? String(
                localized: "1 unmodified line",
                comment: "Separator row standing in for one folded context line in a diff."
            )
            : String(
                localized: "\(hiddenLines) unmodified lines",
                comment: "Separator row standing in for folded context lines in a diff."
            )
    }

    static func expandAction(hiddenLines: Int) -> String {
        String(
            localized: "Expand \(text(hiddenLines: hiddenLines))",
            comment: "Accessibility action for a folded run of context lines in a diff."
        )
    }
}

// MARK: - Decorations model

/// Everything a code pane needs to decorate its document, keyed by paragraph
/// (row) index. Built from a `DiffSideDocument` in review mode, or from the
/// edit-mode line lists while the buffer is live. The line diff runs off-main;
/// native colors, attributed ghost rows and decorations are built on MainActor.
struct DiffDecorations {
    nonisolated struct Row {
        var kind: DiffRowKind
        let oldLine: Int?
        let newLine: Int?
        /// Word spans use line-relative UTF-16 in both Review and Edit.
        let emphasis: [NSRange]
        let missingNewline: Bool
        /// Present on `.collapsed` separator rows.
        var collapsed: DiffCollapsedRun? = nil
    }

    /// A removed block rendered as read-only ghost rows in the gap above its
    /// anchor paragraph. Word emphasis belongs to this projection; syntax
    /// foreground is projected separately from the old source on demand.
    struct GhostBlock: Equatable {
        /// One accepted original shared by all deletion blocks. The syntax
        /// source ID changes only when the captured bytes or grammar path do.
        nonisolated final class Source: Equatable {
            let id: UUID
            let text: NSString
            let foreground: NSColor
            let emphasis: NSColor

            init(id: UUID, text: NSString, foreground: NSColor, emphasis: NSColor) {
                self.id = id
                self.text = text
                self.foreground = foreground
                self.emphasis = emphasis
            }

            static func == (lhs: Source, rhs: Source) -> Bool {
                lhs === rhs || (lhs.id == rhs.id && lhs.foreground == rhs.foreground && lhs.emphasis == rhs.emphasis)
            }
        }

        private enum Content: Equatable {
            case removed(Source, [DiffEditGhostBlock.Line])
            case filler(Int)
        }

        /// Buffer paragraph index the block precedes, or EOF.
        var anchorLine: Int
        let firstOldLine: Int
        private let content: Content

        var kind: DiffRowKind {
            if case .removed = content { .removed } else { .filler }
        }

        var lineCount: Int {
            switch content {
            case .removed(_, let lines): lines.count
            case .filler(let count): count
            }
        }

        static func filler(anchorLine: Int, count: Int) -> Self {
            Self(anchorLine: anchorLine, firstOldLine: 0, content: .filler(count))
        }

        static func removed(_ block: DiffEditGhostBlock, source: Source) -> Self {
            Self(anchorLine: block.anchorLine, firstOldLine: block.firstOldLine,
                 content: .removed(source, block.lines))
        }

        private static func clippedRange(_ range: NSRange, in source: NSString) -> NSRange {
            // The ghost slot replaces Git's LF terminator and its preceding
            // CR, but a bare CR at EOF is still part of the row.
            let end = NSMaxRange(range)
            if range.length > 0, end < source.length,
               source.character(at: end - 1) == 13, source.character(at: end) == 10 {
                return NSRange(location: range.location, length: range.length - 1)
            }
            return range
        }

        func sourceRange(at index: Int) -> NSRange? {
            guard case .removed(let source, let lines) = content else { return nil }
            return Self.clippedRange(lines[index].sourceRange, in: source.text)
        }

        func widthSource() -> String {
            guard case .removed(let source, let lines) = content else { return "" }
            return lines.map { source.text.substring(with: Self.clippedRange($0.sourceRange, in: source.text)) }
                .joined(separator: "\n")
        }

        func plainLine(at index: Int) -> String? {
            guard case .removed(let source, let lines) = content else { return nil }
            return source.text.substring(with: Self.clippedRange(lines[index].sourceRange, in: source.text))
        }

        func attributedLine(at index: Int) -> NSAttributedString? {
            guard case .removed(let source, let lines) = content else { return nil }
            let range = Self.clippedRange(lines[index].sourceRange, in: source.text)
            let text = NSMutableAttributedString(string: source.text.substring(with: range),
                                                 attributes: [.foregroundColor: source.foreground])
            let bounds = NSRange(location: 0, length: text.length)
            for mark in lines[index].emphasis {
                let clipped = NSIntersectionRange(mark, bounds)
                if clipped.length > 0 { text.addAttribute(.backgroundColor, value: source.emphasis, range: clipped) }
            }
            return text
        }
    }

    /// Review borrows the existing rows; only the live editor owns mutable rows.
    nonisolated struct Rows: RandomAccessCollection {
        fileprivate var editable: [Row] = []
        fileprivate var review: [DiffRow]?
        var startIndex: Int { 0 }
        var endIndex: Int { review?.count ?? editable.count }

        subscript(index: Int) -> Row {
            guard let review else { return editable[index] }
            let row = review[index]
            return Row(kind: row.kind, oldLine: row.oldLine, newLine: row.newLine,
                       emphasis: row.emphasis, missingNewline: row.missingNewline, collapsed: row.collapsed)
        }

        fileprivate func kind(at index: Int) -> DiffRowKind {
            review?[index].kind ?? editable[index].kind
        }
    }

    private(set) var rows: Rows
    // Sparse row-kind indexes belong to the same projection as the rows.
    // A local edit shifts their ranges without walking every unchanged row.
    private(set) var addedRows = IndexSet()
    private(set) var removedRows = IndexSet()
    private(set) var collapsedRows = IndexSet()
    /// UTF-16 offset of each row's start; empty in edit mode, where the live
    /// buffer's offsets drift between recomputes and rows are addressed by
    /// paragraph counting instead.
    let lineStartOffsets: [Int]
    /// Edit mode: ghost deletion blocks keyed by anchor paragraph.
    var ghostsByAnchor: [Int: GhostBlock] = [:]
    /// Virtual Git rows, including removed rows absent from the editable buffer.
    struct PositionedGhost: Equatable {
        let startRow: Int
        var visibleStartRow: Int
        let block: GhostBlock
    }
    var positionedGhosts: [PositionedGhost] = []
    let maxOldLine: Int
    private(set) var maxNewLine: Int

    init(rows: [Row], lineStartOffsets: [Int], maxOldLine: Int, maxNewLine: Int) {
        self.init(storage: Rows(editable: rows), lineStartOffsets: lineStartOffsets,
                  maxOldLine: maxOldLine, maxNewLine: maxNewLine)
    }

    private init(storage: Rows, lineStartOffsets: [Int], maxOldLine: Int, maxNewLine: Int) {
        rows = storage
        self.lineStartOffsets = lineStartOffsets
        self.maxOldLine = maxOldLine
        self.maxNewLine = maxNewLine
        // Index contiguous runs once when accepting a new comparison.
        var start = 0
        while start < rows.count {
            let kind = storage.kind(at: start)
            var end = start + 1
            while end < rows.count && storage.kind(at: end) == kind { end += 1 }
            switch kind {
            case .added: addedRows.insert(integersIn: start..<end)
            case .removed: removedRows.insert(integersIn: start..<end)
            case .collapsed: collapsedRows.insert(integersIn: start..<end)
            default: break
            }
            start = end
        }
    }

    /// Until the next accepted comparison, newly edited Git rows are neutral.
    /// All rows beyond the replacement retain their existing decoration.
    mutating func replaceEditRows(_ range: Range<Int>, with count: Int) {
        let delta = count - range.count
        func shift(_ indices: inout IndexSet) {
            indices.remove(integersIn: range)
            if delta != 0 { indices.shift(startingAt: range.upperBound, by: delta) }
        }
        shift(&addedRows)
        shift(&removedRows)
        shift(&collapsedRows)
        rows.editable.replaceSubrange(range, with: (range.lowerBound..<(range.lowerBound + count)).map {
            Row(kind: .context, oldLine: nil, newLine: $0 + 1, emphasis: [], missingNewline: false)
        })
        maxNewLine = rows.count
    }

    mutating func setCollapsed(_ fold: DiffCollapsedRun?, at row: Int) {
        addedRows.remove(row)
        removedRows.remove(row)
        if fold != nil { collapsedRows.insert(row) }
        else { collapsedRows.remove(row) }
        rows.editable[row].kind = fold == nil ? .context : .collapsed
        rows.editable[row].collapsed = fold
    }

    static let empty = DiffDecorations(
        rows: [], lineStartOffsets: [], maxOldLine: 0, maxNewLine: 0
    )

    static func review(_ document: DiffSideDocument) -> DiffDecorations {
        var maxOld = 0, maxNew = 0
        for row in document.rows {
            maxOld = max(maxOld, row.oldLine ?? 0)
            maxNew = max(maxNew, row.newLine ?? 0)
        }
        return DiffDecorations(storage: Rows(review: document.rows), lineStartOffsets: document.lineStartOffsets,
                               maxOldLine: maxOld, maxNewLine: maxNew)
    }

    static func edit(
        state: DiffEditState,
        lineCount: Int,
        ghostBlocks: [GhostBlock]
    ) -> DiffDecorations {
        let added = Set(state.addedLines)
        // An empty buffer still renders one (empty) line.
        let rowCount = max(1, lineCount)
        var rows: [Row] = []
        rows.reserveCapacity(rowCount)
        for index in 0..<rowCount {
            let emphasis = state.addedEmphasis[index] ?? []
            rows.append(Row(
                kind: added.contains(index) ? .added : .context,
                oldLine: nil,
                newLine: index + 1,
                emphasis: emphasis,
                missingNewline: false
            ))
        }
        var ghostsByAnchor: [Int: GhostBlock] = [:]
        var maxOld = 0
        for var block in ghostBlocks {
            // A deleted-to-empty file has one virtual editable row, but
            // no source line to anchor its EOF ghosts above.
            if lineCount == 0 { block.anchorLine = rowCount }
            ghostsByAnchor[block.anchorLine] = block
            maxOld = max(maxOld, block.firstOldLine + block.lineCount - 1)
        }
        var decorations = DiffDecorations(
            rows: rows,
            lineStartOffsets: [],
            maxOldLine: maxOld,
            maxNewLine: rowCount
        )
        decorations.ghostsByAnchor = ghostsByAnchor
        decorations.positionGhosts(for: [])
        return decorations
    }

    /// Rebuild the sorted ghost positions when decorations or folds change,
    /// not during gutter or background drawing.
    mutating func positionGhosts(for folds: [DiffEditFold]) {
        positionedGhosts.removeAll(keepingCapacity: true)
        var precedingGhosts = 0
        var hidden = 0
        var foldIndex = 0
        for (anchor, block) in ghostsByAnchor.sorted(by: { $0.key < $1.key }) {
            while foldIndex < folds.count && folds[foldIndex].range.upperBound <= anchor {
                hidden += max(0, folds[foldIndex].range.count - 1)
                foldIndex += 1
            }
            let partial = foldIndex < folds.count
                ? max(0, min(anchor, folds[foldIndex].range.upperBound)
                    - folds[foldIndex].range.lowerBound - 1) : 0
            let start = anchor + precedingGhosts
            positionedGhosts.append(PositionedGhost(
                startRow: start, visibleStartRow: start - hidden - partial, block: block
            ))
            precedingGhosts += block.lineCount
        }
    }

    /// Row index containing a document UTF-16 offset (review mode only).
    func rowIndex(forUTF16Offset offset: Int) -> Int? {
        DiffSideDocument.rowIndex(in: lineStartOffsets, at: offset)
    }
}

/// Sparse additional visual rows, indexed by the projected Git row (including
/// deletion/filler slots). Prefix queries never enumerate preceding paragraphs.
nonisolated struct DiffRowExpansion: Equatable {
    private struct Entry: Equatable {
        let row: Int
        let prefix: Int
    }
    private let entries: [Entry]

    init(_ extras: [Int: Int] = [:]) {
        var prefix = 0
        entries = extras.filter { $0.value > 0 }.sorted { $0.key < $1.key }.map {
            prefix += $0.value
            return Entry(row: $0.key, prefix: prefix)
        }
    }

    var total: Int { entries.last?.prefix ?? 0 }

    func before(_ row: Int) -> Int {
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].row < row { low = middle + 1 }
            else { high = middle }
        }
        return low == 0 ? 0 : entries[low - 1].prefix
    }

    func count(in rows: Range<Int>) -> Int {
        rows.count + before(rows.upperBound) - before(rows.lowerBound)
    }
}

// MARK: - Text view

/// Pins each unwrapped Git LF paragraph to its known source row, rather than
/// making TextKit estimate all preceding paragraph heights before scrolling.
nonisolated class DiffFixedRowFragment: NSTextLayoutFragment {
    var rowHeight: CGFloat = 0
    var wrapped = false
    var hasNativeLineSeparators = false
    var currentPosition: (() -> (row: Int, trailingRows: Int))?

    override var layoutFragmentFrame: CGRect {
        // U+2028 stays inside one NSTextParagraph but creates several glyph lines.
        let lineCount: Int
        if wrapped {
            lineCount = max(1, textLineFragments.count)
        } else if hasNativeLineSeparators {
            let lines = textLineFragments
            lineCount = max(1, lines.count - (lines.last?.characterRange.length == 0 ? 1 : 0))
        } else {
            lineCount = 1
        }
        return positioned(super.layoutFragmentFrame, visualLines: lineCount)
    }

    func positioned(_ native: CGRect, visualLines: Int) -> CGRect {
        guard rowHeight > 0 else { return native }
        var frame = native
        let position = currentPosition?() ?? (row: 0, trailingRows: 0)
        frame.origin.y = CGFloat(position.row) * rowHeight
        // TextKit tiles by fragment height, including deletion ghost rows.
        frame.size.height = CGFloat(visualLines + position.trailingRows) * rowHeight
        return frame
    }
}

/// Keep the complete writable NSTextStorage while allowing TextKit to skip
/// whole hidden paragraph ranges. Its ordinary delegate filter still visited
/// every hidden paragraph, making initial layout proportional to source size.
nonisolated private final class FoldedDiffContentStorage: SourceContentStorage {
    override var usesOnlyVerifiedTruncation: Bool { true }

}

/// The pane's text view expands collapsed-run separators on click instead
/// of placing a caret in the separator row.
final class DiffTextView: MarkdownNavigatingTextView, NSTextLayoutManagerDelegate {
    init() {
        super.init(contentStorage: FoldedDiffContentStorage())
    }

    var ghostNaturalWidth: CGFloat = 0
    override var supplementaryLineWidth: CGFloat { ghostNaturalWidth }

    let glyphWork = DiffGlyphWork()
    /// Keep AppKit's interpreted commands on their editor when a visual caret
    /// cannot yet be resolved. A global replay would edit the next responder.
    private enum NativeInput {
        case command(Selector), insert(Any, NSRange), mark(Any, NSRange, NSRange), unmark
    }
    private struct PendingInput {
        let needsGeometry: Bool
        let edits: Bool
        let event: NativeInput
    }
    private var queuedInput: [PendingInput] = []
    private(set) var replayingAcceptedInput = false
    private var inputScheduled = false
    private var inputWaiters: [CheckedContinuation<Bool, Never>] = []
    private(set) var hasQueuedNativeEdit = false
    var onPendingEditingChanged: ((Bool) -> Void)?

    private func enqueue(needsGeometry: Bool = false, edits: Bool = true,
                         _ input: @autoclosure () -> NativeInput) -> Bool {
        guard !replayingAcceptedInput, !queuedInput.isEmpty || (needsGeometry && glyphWork.pending) else { return false }
        queuedInput.append(.init(needsGeometry: needsGeometry, edits: edits, event: input()))
        if edits, !hasQueuedNativeEdit {
            hasQueuedNativeEdit = true
            onPendingEditingChanged?(true)
        }
        return true
    }

    /// Only known navigation and copying can be queued without a save barrier.
    /// AppKit also mutates text via commands like transpose, indent and yank.
    /// A command actually dirties the buffer only when TextKit reports an edit.
    private func commandRequirements(_ selector: Selector) -> (geometry: Bool, mightEdit: Bool) {
        switch selector {
        case #selector(moveToBeginningOfDocument(_:)), #selector(moveToEndOfDocument(_:)),
             #selector(moveToBeginningOfDocumentAndModifySelection(_:)), #selector(moveToEndOfDocumentAndModifySelection(_:)),
             #selector(selectAll(_:)), #selector(copy(_:)), #selector(setMark(_:)), #selector(selectToMark(_:)),
             #selector(swapWithMark(_:)):
            return (false, false)
        case #selector(moveForward(_:)), #selector(moveBackward(_:)), #selector(moveRight(_:)), #selector(moveLeft(_:)),
             #selector(moveUp(_:)), #selector(moveDown(_:)),
             #selector(moveWordForward(_:)), #selector(moveWordBackward(_:)), #selector(moveWordRight(_:)), #selector(moveWordLeft(_:)),
             #selector(moveToBeginningOfLine(_:)), #selector(moveToEndOfLine(_:)),
             #selector(moveToBeginningOfParagraph(_:)), #selector(moveToEndOfParagraph(_:)),
             #selector(moveToLeftEndOfLine(_:)), #selector(moveToRightEndOfLine(_:)),
             #selector(moveForwardAndModifySelection(_:)), #selector(moveBackwardAndModifySelection(_:)),
             #selector(moveRightAndModifySelection(_:)), #selector(moveLeftAndModifySelection(_:)),
             #selector(moveUpAndModifySelection(_:)), #selector(moveDownAndModifySelection(_:)),
             #selector(moveWordForwardAndModifySelection(_:)), #selector(moveWordBackwardAndModifySelection(_:)),
             #selector(moveWordRightAndModifySelection(_:)), #selector(moveWordLeftAndModifySelection(_:)),
             #selector(moveToBeginningOfLineAndModifySelection(_:)), #selector(moveToEndOfLineAndModifySelection(_:)),
             #selector(moveToLeftEndOfLineAndModifySelection(_:)), #selector(moveToRightEndOfLineAndModifySelection(_:)),
             #selector(moveToBeginningOfParagraphAndModifySelection(_:)), #selector(moveToEndOfParagraphAndModifySelection(_:)),
             #selector(moveParagraphForwardAndModifySelection(_:)), #selector(moveParagraphBackwardAndModifySelection(_:)),
             #selector(pageDown(_:)), #selector(pageUp(_:)), #selector(pageDownAndModifySelection(_:)), #selector(pageUpAndModifySelection(_:)),
             #selector(selectParagraph(_:)), #selector(selectLine(_:)), #selector(selectWord(_:)),
             #selector(centerSelectionInVisibleArea(_:)),
             #selector(scrollPageUp(_:)), #selector(scrollPageDown(_:)), #selector(scrollLineUp(_:)), #selector(scrollLineDown(_:)),
             #selector(scrollToBeginningOfDocument(_:)), #selector(scrollToEndOfDocument(_:)):
            return (true, false)
        case #selector(deleteToBeginningOfLine(_:)), #selector(deleteToEndOfLine(_:)):
            return (true, true)
        default:
            return (false, true)
        }
    }

    override func doCommand(by selector: Selector) {
        guard !queuedInput.isEmpty || glyphWork.pending else { super.doCommand(by: selector); return }
        let requirements = commandRequirements(selector)
        guard isEditable || !requirements.mightEdit else { return }
        if !enqueue(needsGeometry: requirements.geometry, edits: requirements.mightEdit, .command(selector)) {
            super.doCommand(by: selector)
        }
    }

    /// Input methods may reuse mutable NSString as well as attributed input
    /// immediately after return. Only deferred events need their content copied.
    private func frozenInput(_ value: Any) -> Any {
        (value as? NSAttributedString)?.copy() ?? (value as? NSString)?.copy() ?? value
    }
    override func insertText(_ value: Any, replacementRange: NSRange) {
        guard isEditable else { return }
        if !enqueue(.insert(frozenInput(value), replacementRange)) { super.insertText(value, replacementRange: replacementRange) }
    }
    override func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard isEditable else { return }
        if !enqueue(.mark(frozenInput(value), selectedRange, replacementRange)) {
            super.setMarkedText(value, selectedRange: selectedRange, replacementRange: replacementRange)
        }
    }
    override func unmarkText() {
        if !isEditable || !enqueue(.unmark) { super.unmarkText() }
    }

    func scheduleReadyInput() {
        guard !queuedInput.isEmpty, !glyphWork.pending, !inputScheduled, !replayingAcceptedInput else { return }
        inputScheduled = true
        // AppKit may request layout from inside an edit/Undo transaction.
        // Wait for that stack to unwind, even if the pane has since detached.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.inputScheduled = false
            self.applyReadyInput()
        }
    }

    private func applyReadyInput() {
        guard !replayingAcceptedInput, !queuedInput.isEmpty else { return }
        replayingAcceptedInput = true
        // Replay movement and edits together in the original editing context:
        // AppKit interprets arrow commands differently in a read-only view.
        // This synchronous replay cannot accept new keyboard events.
        let restoreReadOnly = !isEditable && hasQueuedNativeEdit
        if restoreReadOnly { isEditable = true }
        var consumed = 0
        while consumed < queuedInput.count {
            let item = queuedInput[consumed]
            if item.needsGeometry && glyphWork.pending { break }
            consumed += 1
            switch item.event {
            case .command(let selector): super.doCommand(by: selector)
            case .insert(let value, let range): super.insertText(value, replacementRange: range)
            case .mark(let value, let selection, let range): super.setMarkedText(value, selectedRange: selection, replacementRange: range)
            case .unmark: super.unmarkText()
            }
        }
        if restoreReadOnly { isEditable = false }
        queuedInput.removeFirst(consumed)
        replayingAcceptedInput = false
        if hasQueuedNativeEdit, !queuedInput.contains(where: \.edits) { finishAcceptedEdits(applied: true) }
    }

    func awaitAcceptedEdits() async -> Bool {
        guard hasQueuedNativeEdit else { return true }
        return await withCheckedContinuation { inputWaiters.append($0) }
    }

    private func finishAcceptedEdits(applied: Bool) {
        hasQueuedNativeEdit = false
        onPendingEditingChanged?(false)
        let waiters = inputWaiters
        inputWaiters.removeAll()
        waiters.forEach { $0.resume(returning: applied) }
    }
    func discardPendingInput() {
        queuedInput.removeAll()
        onPendingEditingChanged = nil
        finishAcceptedEdits(applied: false)
    }

    override func syntaxTemporaryCoverage(in coverage: IndexSet, source: SourceContentStorage) -> IndexSet {
        var temporary = super.syntaxTemporaryCoverage(in: coverage, source: source)
        guard let storage = textStorage, storage.length > SourceContentStorage.paragraphLimit else { return temporary }
        // Keep exceptional paragraphs independent of the current width policy:
        // backing ink changes could reshape an entire large paragraph.
        var paragraph = NSRange(location: 0, length: 0)
        for offsets in coverage.rangeView {
            var offset = offsets.lowerBound
            while offset < offsets.upperBound {
                if !NSLocationInRange(offset, paragraph) {
                    paragraph = (!hasNativeNonLFSeparators ? nativeLineRange(containingUTF16: offset) : nil)
                        ?? storage.mutableString.paragraphRange(for: NSRange(location: offset, length: 0))
                }
                let end = min(offsets.upperBound, NSMaxRange(paragraph))
                if paragraph.length > SourceContentStorage.paragraphLimit {
                    temporary.insert(integersIn: offset..<end)
                }
                offset = end
            }
        }
        return temporary
    }

    @discardableResult
    override func updateSyntaxForeground(_ desired: [SyntaxForegroundRun], in coverage: IndexSet) -> Bool {
        if let clip = enclosingScrollView?.contentView as? NativeCodeClipView {
            return clip.preservingReadingPosition(preserveY: true) {
                publishSyntaxForeground(desired, in: coverage)
            }
        }
        return publishSyntaxForeground(desired, in: coverage)
    }

    private func publishSyntaxForeground(_ desired: [SyntaxForegroundRun], in coverage: IndexSet) -> Bool {
        let changed = super.updateSyntaxForeground(desired, in: coverage)
        glyphWork.updateSyntaxForeground(desired, in: coverage)
        // Both immutable source and review use backing foreground for ordinary
        // paragraphs. Reestablish the viewport after its actual ink changes.
        if changed, window != nil, !isHiddenOrHasHiddenAncestor {
            nativeLayoutManager.textViewportLayoutController.layoutViewport()
        }
        return changed
    }
    // A find or IME request can arrive before the native glyphs for its real
    // source range. Replay only the most recent active selection after layout.
    private var deferredReveal: (range: NSRange, selection: NSRange)?
    override func scrollRangeToVisible(_ range: NSRange) {
        // A retained editor can still accept input after its pane detaches.
        // With no visible viewport, AppKit's reveal would lay out preceding
        // paragraphs only to scroll an offscreen view. Keep the actual edit
        // and selection, and let the presentation owner restore its viewport.
        guard window != nil, !isHiddenOrHasHiddenAncestor else {
            deferredReveal = nil
            return
        }
        if glyphWork.isPending(at: range.location) {
            deferredReveal = (range, selectedRange())
            return
        }
        deferredReveal = nil
        super.scrollRangeToVisible(range)
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if glyphWork.isPending(at: range.location) {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        }
        return super.firstRect(forCharacterRange: range, actualRange: actualRange)
    }

    func restorePreparedReveal() {
        guard let request = deferredReveal, !glyphWork.isPending(at: request.range.location) else { return }
        deferredReveal = nil
        guard window != nil, !isHiddenOrHasHiddenAncestor, selectedRange() == request.selection else { return }
        super.scrollRangeToVisible(request.range)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { deferredReveal = nil }
        super.viewWillMove(toWindow: newWindow)
    }

    fileprivate var preparesLargeParagraphs = false {
        didSet { if preparesLargeParagraphs { nativeLayoutManager.delegate = self } }
    }
    private var fixedLayoutRowHeight: CGFloat?
    var layoutRowForUTF16: ((Int) -> Int)?
    var ghostStartY: ((DiffDecorations.PositionedGhost) -> CGFloat)?
    var trailingRowsForParagraph: ((Int, Int) -> Int)?
    var alignmentRowsForGitLine: ((Int) -> Int)?
    var virtualRowExpansion = DiffRowExpansion()

    func setFixedLayoutRowHeight(_ height: CGFloat?) {
        guard fixedLayoutRowHeight != height else { return }
        fixedLayoutRowHeight = height
        nativeLayoutManager.delegate = height != nil || preparesLargeParagraphs ? self : nil
        nativeLayoutManager.invalidateLayout(for: nativeLayoutManager.documentRange)
    }

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager,
                           textLayoutFragmentFor location: any NSTextLocation,
                           in textElement: NSTextElement) -> NSTextLayoutFragment {
        guard let range = textElement.elementRange else {
            return NSTextLayoutFragment(textElement: textElement, range: nil)
        }
        let fragment: DiffFixedRowFragment
        if preparesLargeParagraphs, wrapsAtViewport || longLineDisplayWidth == .showAll,
           let paragraph = textElement as? NSTextParagraph,
           DiffGlyphWork.needsWorker(for: paragraph.attributedString),
           let container = textLayoutManager.textContainer,
           let manager = textLayoutManager.textContentManager {
            let deferred = DiffDeferredRowFragment(textElement: textElement, range: range)
            let offset = manager.offset(from: manager.documentRange.location, to: range.location)
            let height = fixedLayoutRowHeight ?? (defaultParagraphStyle?.maximumLineHeight ?? 0)
            let accepted = glyphWork.attach(deferred, paragraph: paragraph, at: offset, width: container.size.width,
                                            padding: container.lineFragmentPadding, rowHeight: max(height, 1))
            fragment = accepted ? deferred : DiffFixedRowFragment(textElement: textElement, range: range)
        } else {
            guard fixedLayoutRowHeight != nil else {
                return NSTextLayoutFragment(textElement: textElement, range: range)
            }
            fragment = DiffFixedRowFragment(textElement: textElement, range: range)
        }
        let height = fixedLayoutRowHeight ?? (fragment as? DiffDeferredRowFragment)?.slot?.rowHeight
        guard let height, let rowForOffset = layoutRowForUTF16 else { return fragment }
        fragment.rowHeight = height
        fragment.wrapped = wrapsLines
        fragment.hasNativeLineSeparators = hasNativeNonLFSeparators
        // A retained fragment's original UTF-16 offset becomes stale when text
        // is inserted before it. Resolve its current paragraph location each time.
        fragment.currentPosition = { [weak self, weak fragment] in
            MainActor.assumeIsolated {
                guard let self, let fragment, let range = fragment.textElement?.elementRange
                else { return (row: 0, trailingRows: 0) }
                let content = self.nativeContentManager
                let offset = content.offset(from: content.documentRange.location,
                                            to: range.location)
                let row = rowForOffset(offset)
                let end = content.offset(from: content.documentRange.location, to: range.endLocation)
                return (row: row, trailingRows: self.trailingRowsForParagraph?(offset, end) ?? 0)
            }
        }
        return fragment
    }

    var onNativeParagraphGeometryChanged: (() -> Void)?
    private(set) var editingFolds: [DiffEditFold] = []
    private var foldedHiddenPrefix: [Int] = []
    private var foldedNativeHiddenPrefix: [Int] = []
    private var foldedGitLines: NativeTextLineIndex?
    /// Git excludes the empty terminal line that TextKit retains after LF.
    private(set) var liveGitSourceLineCount: Int?

    private func rebuildFoldedHiddenPrefix() {
        var hidden = 0
        foldedHiddenPrefix = editingFolds.map { fold in
            hidden += max(0, fold.range.count - 1)
            return hidden
        }
    }

    private func rebuildFoldedUTF16Ranges() {
        let content = nativeContentManager as! FoldedDiffContentStorage
        guard let index = foldedGitLines, let storage = textStorage else {
            content.hiddenRanges = []
            foldedNativeHiddenPrefix = []
            return
        }
        let needsNativeParagraphs = hasNativeNonLFSeparators
        content.hiddenRanges = editingFolds.compactMap { fold in
            let start = index.offset(atLine: fold.range.lowerBound)
            let end = fold.range.upperBound >= index.lineCount
                ? index.length + 1 : index.offset(atLine: fold.range.upperBound)
            // The separator owns the first actual paragraph, even when one
            // Git-LF row contains several native CR/Unicode paragraphs.
            let firstEnd = needsNativeParagraphs && start < storage.length
                ? NSMaxRange(storage.mutableString.paragraphRange(
                    for: NSRange(location: start, length: 0)))
                : index.offset(atLine: fold.range.lowerBound + 1)
            return firstEnd < end ? firstEnd..<end : nil
        }
        var nativeHidden = 0
        foldedNativeHiddenPrefix = content.hiddenRanges.map { range in
            let first = lineNumber(atUTF16Offset: range.lowerBound) - 1
            let last = lineNumber(atUTF16Offset: range.upperBound) - 1
            nativeHidden += max(0, last - first)
            if range.upperBound > storage.length { nativeHidden += 1 }
            return nativeHidden
        }
    }

    func isNativeParagraphHidden(atUTF16 offset: Int) -> Bool {
        let ranges = (nativeContentManager as! FoldedDiffContentStorage).hiddenRanges
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].lowerBound <= offset { low = mid + 1 }
            else { high = mid }
        }
        return low > 0 && ranges[low - 1].contains(offset)
    }

    func hiddenNativeParagraphs(beforeUTF16 offset: Int) -> Int {
        let ranges = (nativeContentManager as! FoldedDiffContentStorage).hiddenRanges
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].upperBound <= offset { low = mid + 1 }
            else { high = mid }
        }
        let preceding = low == 0 ? 0 : foldedNativeHiddenPrefix[low - 1]
        guard low < ranges.count, ranges[low].contains(offset) else { return preceding }
        // A folded Git line may contain several native CR/Unicode paragraphs.
        // Hidden paragraphs inside that range must share the separator's
        // display row; counting only completed folds breaks Y monotonicity.
        let firstNativeRow = lineNumber(atUTF16Offset: ranges[low].lowerBound) - 1
        let currentNativeRow = lineNumber(atUTF16Offset: offset) - 1
        return preceding + currentNativeRow - firstNativeRow + 1
    }

    var totalHiddenNativeParagraphs: Int { foldedNativeHiddenPrefix.last ?? 0 }

    func hiddenSourceRows(before sourceRow: Int) -> Int {
        var low = 0
        var high = editingFolds.count
        while low < high {
            let middle = (low + high) / 2
            if editingFolds[middle].range.upperBound <= sourceRow { low = middle + 1 }
            else { high = middle }
        }
        let fullyHidden = low == 0 ? 0 : foldedHiddenPrefix[low - 1]
        if low < editingFolds.count {
            let fold = editingFolds[low].range
            if fold.contains(sourceRow) {
                // Every source row inside a fold projects onto its separator.
                return fullyHidden + sourceRow - fold.lowerBound
            }
        }
        return fullyHidden
    }

    struct LiveFoldEdit {
        let firstLine: Int
        let lastLine: Int
        let lineDelta: Int
        let endAtLineStart: Bool
        let foldsChanged: Bool
    }

    /// Fold in the TextKit layout, never in the underlying NSTextStorage.
    func setEditingFolds(_ folds: [DiffEditFold]) -> Bool {
        let oldFolds = editingFolds
        let layoutChanged = oldFolds != folds
        editingFolds = folds
        if layoutChanged { rebuildFoldedHiddenPrefix() }
        // A presentation refresh must never replace the live UTF-16 index
        // with offsets from an older immutable Diff snapshot.
        rebuildFoldedUTF16Ranges()
        if layoutChanged {
            if let storage = textStorage, storage.length > 0 {
                let changed = folds.difference(from: oldFolds)
                var first = Int.max
                for difference in changed {
                    let fold: DiffEditFold
                    switch difference {
                    case .insert(_, let value, _), .remove(_, let value, _): fold = value
                    }
                    first = min(first, fold.range.lowerBound)
                }
                let start = liveGitOffset(forLine: first) ?? 0
                storage.beginEditing()
                storage.edited(.editedAttributes,
                               range: NSRange(location: start, length: storage.length - start),
                               changeInLength: 0)
                storage.endEditing()
            }
            nativeLayoutManager.invalidateLayout(for: nativeLayoutManager.documentRange)
            needsLayout = true
            needsDisplay = true
        }
        return layoutChanged
    }

    func resetLiveGitLineIndex() {
        guard let storage = textStorage else {
            foldedGitLines = nil
            liveGitSourceLineCount = 0
            return
        }
        // Use only the actual native document. A same-length, older String
        // must never authorize reuse of another document's row boundaries.
        foldedGitLines = nativeLineIndexForGitLF()
            ?? NativeTextLineIndex(gitLF: storage.string)
        liveGitSourceLineCount = storage.length == 0 ? 0
            : (foldedGitLines?.lineCount ?? 0)
                - (storage.mutableString.character(at: storage.length - 1) == 10 ? 1 : 0)
    }
    var hunkMenuItems: ((NSEvent) -> [NSMenuItem])?

    override func menu(for event: NSEvent) -> NSMenu? {
        let items = hunkMenuItems?(event) ?? []
        let native = super.menu(for: event)
        guard !items.isEmpty else { return native }
        let menu = native?.copy() as? NSMenu ?? NSMenu()
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        items.forEach { menu.addItem($0) }
        return menu
    }

    func liveGitLine(atUTF16 offset: Int) -> Int? { foldedGitLines?.row(at: offset) }
    func liveGitOffset(forLine line: Int) -> Int? {
        guard let foldedGitLines, line >= 0, line < foldedGitLines.lineCount else { return nil }
        return foldedGitLines.offset(atLine: line)
    }

    /// Project collapsed source rows through a character edit before the
    /// background Diff reaches its 120 ms content version.
    func adjustLiveFoldSource(in previousRange: NSRange,
                              replacement: String) -> LiveFoldEdit? {
        guard let storage = textStorage,
              let originalCount = liveGitSourceLineCount,
              NSMaxRange(previousRange) <= (foldedGitLines?.length ?? -1) else { return nil }
        // A zero-width insertion after the final LF starts a new Git line,
        // even though the line index clamps EOF to the preceding row.
        let afterFinalLF = previousRange.length == 0
            && previousRange.location == foldedGitLines?.length
            && previousRange.location > 0
            && (foldedGitLines?.lineCount ?? 0) > originalCount
        let first = afterFinalLF ? originalCount
            : (foldedGitLines?.row(at: previousRange.location) ?? 0)
        let last = afterFinalLF ? originalCount
            : (foldedGitLines?.row(at: NSMaxRange(previousRange)) ?? 0)
        let endAtLineStart = afterFinalLF
            || foldedGitLines?.offset(atLine: last) == NSMaxRange(previousRange)
        // The native storage callback has already updated its index. Reuse
        // that result when the boundaries match, otherwise advance the old
        // Git-LF projection with its own separator semantics.
        if let current = nativeLineIndexForGitLF() {
            foldedGitLines = current
        } else {
            foldedGitLines?.replace(in: previousRange,
                                    replacementLength: replacement.utf16.count,
                                    text: storage.mutableString)
        }
        let sourceCount = storage.length == 0 ? 0
            : (foldedGitLines?.lineCount ?? 0)
                - (storage.mutableString.character(at: storage.length - 1) == 10 ? 1 : 0)
        let lineDelta = sourceCount - originalCount
        liveGitSourceLineCount = sourceCount
        if lineDelta == 0 {
            rebuildFoldedUTF16Ranges()
            return LiveFoldEdit(firstLine: first, lastLine: last,
                                lineDelta: 0, endAtLineStart: endAtLineStart,
                                foldsChanged: false)
        }
        let adjusted = editingFolds.compactMap { fold -> DiffEditFold? in
            if last < fold.range.lowerBound {
                let shifted = (fold.range.lowerBound + lineDelta)..<(fold.range.upperBound + lineDelta)
                return DiffEditFold(range: shifted, separator: fold.separator)
            }
            if first >= fold.range.upperBound { return fold }
            if first >= fold.range.lowerBound && last < fold.range.upperBound {
                let end = fold.range.upperBound + lineDelta
                guard end > fold.range.lowerBound else { return nil }
                return DiffEditFold(range: fold.range.lowerBound..<end,
                                    separator: fold.separator)
            }
            return nil
        }
        let changed = adjusted != editingFolds
        if changed {
            editingFolds = adjusted
            rebuildFoldedHiddenPrefix()
            nativeLayoutManager.invalidateLayout(for: nativeLayoutManager.documentRange)
            needsLayout = true
            needsDisplay = true
        }
        rebuildFoldedUTF16Ranges()
        return LiveFoldEdit(firstLine: first, lastLine: last,
                            lineDelta: lineDelta, endAtLineStart: endAtLineStart,
                            foldsChanged: changed)
    }

    var hasNativeNonLFSeparators: Bool { hasNativeOnlySeparators }

    override func storageCharactersDidChange(in previousRange: NSRange, replacement: String,
                                             nativeParagraphGeometryChanged: Bool) {
        deferredReveal = nil
        if let storage = textStorage {
            glyphWork.reconcileEdit(previousRange, replacement: replacement, text: storage.mutableString)
        }
        // The shared native index tracks both paragraph count and separator
        // kinds. CRLF -> bare CR changes geometry even if row count is stable.
        if wrapsLines || nativeParagraphGeometryChanged {
            onNativeParagraphGeometryChanged?()
        }
    }

    /// Returns true when the click landed on a collapsed-run separator and
    /// was consumed by expanding it.
    var handleCollapsedClick: ((NSPoint) -> Bool)?
    var onResignFirstResponder: (() -> Void)?
    var onBecomeFirstResponder: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onBecomeFirstResponder?() }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onResignFirstResponder?() }
        return resigned
    }

    fileprivate var hunkActionCursor: ((CGPoint) -> NSCursor?)?
    fileprivate var isOverFold: ((CGPoint) -> Bool)?

    override func cursorUpdate(with event: NSEvent) {
        // The document's native cursor tracking overlaps the inline actions.
        // Give the frontmost actionable control precedence only at its own bounds.
        if let cursor = interactionCursor(at: event.locationInWindow) { cursor.set() }
        else { super.cursorUpdate(with: event) }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        interactionCursor(at: event.locationInWindow)?.set()
    }

    private func interactionCursor(at point: NSPoint) -> NSCursor? {
        hunkActionCursor?(point) ?? (isOverFold?(point) == true ? .pointingHand : nil)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if handleCollapsedClick?(point) == true { return }
        super.mouseDown(with: event)
    }
}

// MARK: - Rows geometry

/// One visible row resolved against the current layout: its index, metadata,
/// and frame in text-view coordinates.
struct DiffVisibleRow {
    let index: Int
    let frame: CGRect
    /// Additional native visual line belonging to the same Git LF row.
    let isContinuation: Bool
    /// True only at the actual end of a Git line, not merely the viewport.
    let isLastSegment: Bool
}

/// Shared row-geometry walk used by the underlay and the gutter. Enumerates
/// the viewport's layout fragments and yields one entry per visual row.
///
/// Row indexes come from the immutable document's line-start table in review
/// mode; in edit mode the current TextKit paragraphs determine visible rows.
/// Ordinary LF documents use native paragraph counting; when bare CR splits
/// an additional paragraph, the Git row advances only at its next LF.
@MainActor
enum DiffRowGeometry {


    static func visibleRows(
        textView: DiffTextView, decorations: DiffDecorations, layoutIfNeeded: Bool = true
    ) -> [DiffVisibleRow] {
        let layoutManager = textView.nativeLayoutManager
        let contentManager = textView.nativeContentManager
        let viewport = layoutManager.textViewportLayoutController
        if layoutIfNeeded, viewport.viewportRange == nil { viewport.layoutViewport() }
        guard let viewportRange = viewport.viewportRange else { return [] }

        let byOffsets = !decorations.lineStartOffsets.isEmpty
        let nativeBreaks = textView.hasNativeNonLFSeparators
        var previousGitRow: Int?

        var rows: [DiffVisibleRow] = []
        layoutManager.enumerateTextLayoutFragments(in: viewportRange) { fragment in
            let fragmentFrame = fragment.layoutFragmentFrame
            let offset = contentManager.offset(
                from: layoutManager.documentRange.location,
                to: fragment.rangeInElement.location
            )
            let baseIndex = byOffsets
                ? (decorations.rowIndex(forUTF16Offset: offset) ?? 0)
                : (textView.liveGitLine(atUTF16: offset) ?? 0)
            let lineStart = byOffsets
                ? decorations.lineStartOffsets[baseIndex]
                : textView.liveGitOffset(forLine: baseIndex)
            if let lineStart, offset > lineStart { previousGitRow = baseIndex }

            // Native NSTextLineFragment.attributedString is the whole source
            // paragraph even for the synthetic zero-character terminal line.
            // Only characterRange identifies that extra line reliably.
            let bodyEnd = fragment.textLineFragments.lastIndex { $0.characterRange.length > 0 }
            let atDocumentEnd = fragment.rangeInElement.endLocation.compare(
                layoutManager.documentRange.endLocation
            ) == .orderedSame
            let terminatesGitLine = !nativeBreaks || atDocumentEnd
                || (fragment.textElement as? NSTextParagraph)?
                    .attributedString.string.utf16.last == 10
            var emittedBody = false
            for (linePosition, lineFragment) in fragment.textLineFragments.enumerated() {
                let extra = lineFragment.characterRange.length == 0
                let rowIndex = baseIndex + (extra && emittedBody ? 1 : 0)
                let continued = !extra && (emittedBody || previousGitRow == rowIndex)
                let endsGitLine = extra
                    ? bodyEnd == nil && atDocumentEnd
                    : linePosition == bodyEnd && terminatesGitLine
                let bounds = lineFragment.typographicBounds
                rows.append(DiffVisibleRow(
                    index: rowIndex,
                    frame: CGRect(
                        x: fragmentFrame.origin.x,
                        y: fragmentFrame.origin.y + bounds.minY
                            + textView.textContainerInset.height,
                        width: fragmentFrame.width,
                        height: bounds.height
                    ),
                    isContinuation: continued,
                    isLastSegment: endsGitLine
                ))
                if endsGitLine, let padding = textView.alignmentRowsForGitLine?(rowIndex), padding > 0 {
                    let frame = rows[rows.count - 1].frame
                    rows.append(DiffVisibleRow(index: rowIndex,
                        frame: CGRect(x: frame.minX, y: frame.maxY, width: frame.width,
                                      height: CGFloat(padding) * (textView.defaultParagraphStyle?.maximumLineHeight ?? frame.height)),
                        isContinuation: true, isLastSegment: false))
                }
                if extra {
                    previousGitRow = nil
                } else {
                    emittedBody = true
                    previousGitRow = rowIndex
                }
            }
            return true
        }
        return rows
    }
}

/// Paint ghost rows independently of TextKit paragraph visibility. A long
/// deletion can fill the viewport even when its next live paragraph is far away.
@MainActor
private enum DiffGhostGeometry {
    struct VisibleBlock {
        let block: DiffDecorations.GhostBlock
        let topY: CGFloat
        let rowHeight: CGFloat
        let projectedStart: Int
        let expansion: DiffRowExpansion

        func y(at index: Int) -> CGFloat {
            topY + CGFloat(expansion.count(in: projectedStart..<(projectedStart + index))) * rowHeight
        }

        func frame(at index: Int, width: CGFloat) -> CGRect {
            let start = y(at: index)
            return CGRect(x: 0, y: start, width: width, height: y(at: index + 1) - start)
        }

        func visibleLines(in bounds: CGRect) -> Range<Int> {
            guard rowHeight > 0 else { return 0..<0 }
            func boundary(_ value: CGFloat, after: Bool) -> Int {
                var low = 0, high = block.lineCount
                while low < high {
                    let middle = (low + high) / 2
                    if y(at: middle + (after ? 1 : 0)) <= value { low = middle + 1 }
                    else { high = middle }
                }
                return low
            }
            let first = boundary(bounds.minY, after: true)
            let end = min(block.lineCount, boundary(bounds.maxY, after: false))
            return first < end ? first..<end : 0..<0
        }
    }

    static func visibleBlocks(
        textView: DiffTextView, clipView: NSClipView, decorations: DiffDecorations
    ) -> [VisibleBlock] {
        guard !decorations.positionedGhosts.isEmpty else { return [] }
        let viewport = clipView.bounds
        let configuredHeight = textView.defaultParagraphStyle?.maximumLineHeight ?? 0
        let rowHeight = configuredHeight > 0 ? configuredHeight
            : DiffTypography.lineHeight(for: textView.font ?? TerminalFont.editor())
        let ghosts = decorations.positionedGhosts
        let expansion = textView.virtualRowExpansion
        func topY(_ ghost: DiffDecorations.PositionedGhost) -> CGFloat {
            textView.ghostStartY?(ghost) ?? 0
        }
        func height(_ ghost: DiffDecorations.PositionedGhost) -> CGFloat {
            CGFloat(expansion.count(in: ghost.visibleStartRow..<(ghost.visibleStartRow + ghost.block.lineCount))) * rowHeight
        }
        // Both the gutter and underlay query this on every scroll frame.
        // Skip blocks ending before the viewport instead of walking the file.
        var low = 0
        var high = ghosts.count
        while low < high {
            let middle = (low + high) / 2
            let ghost = ghosts[middle]
            let bottom = topY(ghost) + height(ghost)
            if bottom <= viewport.minY { low = middle + 1 } else { high = middle }
        }
        var result: [VisibleBlock] = []
        for ghost in ghosts[low...] {
            let top = topY(ghost)
            if top >= viewport.maxY { break }
            result.append(VisibleBlock(
                block: ghost.block, topY: top - viewport.minY, rowHeight: rowHeight,
                projectedStart: ghost.visibleStartRow, expansion: expansion
            ))
        }
        return result
    }
}

// MARK: - Decoration underlay

/// Viewport-sized view behind the scroll view. Paints the pane background,
/// row tints, word-level emphasis, filler rows, edit-mode deleted text, and
/// the "no newline at end of file" glyph.
final class DiffDecorationUnderlayView: NSView {
    weak var textView: DiffTextView?
    weak var clipView: NSClipView?
    // Keep only bases from the last drawn viewport. Horizontal scrolling
    // must not re-materialize a whole very long deleted line on every frame.
    private var visibleGhostBases: [Int: NSAttributedString] = [:]
    var decorations: DiffDecorations = .empty {
        didSet {
            visibleGhostBases.removeAll(keepingCapacity: true)
            needsDisplay = true
        }
    }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Text-view coordinates → this view's coordinates. The underlay's frame
    /// matches the scroll view's, and the clip view fills the scroll view, so
    /// the mapping is a translation by the scroll offset.
    private func converted(_ rect: CGRect) -> CGRect {
        guard let clipView else { return rect }
        return rect.offsetBy(
            dx: -clipView.bounds.origin.x, dy: -clipView.bounds.origin.y
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let scheme = DiffColorScheme.current(dark: dark)

        scheme.background.setFill()
        dirtyRect.fill()

        guard let textView, let clipView, !decorations.rows.isEmpty else { return }
        let rows = DiffRowGeometry.visibleRows(textView: textView, decorations: decorations)

        for row in rows {
            guard row.index < decorations.rows.count else { continue }
            let lastVisualSegment = row.isLastSegment
            let metadata = decorations.rows[row.index]
            let rowRect = CGRect(
                x: 0,
                y: converted(row.frame).origin.y,
                width: bounds.width,
                height: row.frame.height
            )
            guard rowRect.intersects(dirtyRect) else { continue }

            switch metadata.kind {
            case .added:
                scheme.addedRow.setFill()
                rowRect.fill()
            case .removed:
                scheme.removedRow.setFill()
                rowRect.fill()
            case .filler:
                scheme.fillerRow.setFill()
                rowRect.fill()
                drawFillerStripes(in: rowRect, color: scheme.fillerStripe)
            case .context, .collapsed:
                break
            }

            if !metadata.emphasis.isEmpty {
                let emphasisColor = metadata.kind == .added
                    ? scheme.addedEmphasis : scheme.removedEmphasis
                emphasisColor.setFill()
                let sourceStart = decorations.lineStartOffsets.isEmpty
                    ? (textView.liveGitOffset(forLine: row.index) ?? 0)
                    : decorations.lineStartOffsets[row.index]
                for range in metadata.emphasis {
                    let absolute = NSRange(location: sourceStart + range.location,
                                           length: range.length)
                    for segment in segmentRects(for: absolute) {
                        let rect = converted(segment).intersection(rowRect)
                        guard !rect.isNull, rect.width > 0 else { continue }
                        NSBezierPath(
                            roundedRect: rect.insetBy(dx: 0, dy: 0.5),
                            xRadius: 2, yRadius: 2
                        ).fill()
                    }
                }
            }

            if metadata.missingNewline, lastVisualSegment {
                drawMissingNewlineBadge(
                    after: converted(row.frame), scheme: scheme
                )
            }

        }
        let textX = textView.textContainerOrigin.x + (textView.textContainer?.lineFragmentPadding ?? 0)
            - clipView.bounds.minX
        var nextGhostBases: [Int: NSAttributedString] = [:]
        for ghost in DiffGhostGeometry.visibleBlocks(textView: textView, clipView: clipView,
                                                     decorations: decorations) {
            drawGhostBlock(ghost, textX: textX, scheme: scheme, keeping: &nextGhostBases)
        }
        visibleGhostBases = nextGhostBases
    }

    var ghostForeground: [Int: [SyntaxForegroundRun]] = [:] {
        didSet { if ghostForeground != oldValue { needsDisplay = true } }
    }

    private func drawGhostBlock(_ ghost: DiffGhostGeometry.VisibleBlock, textX: CGFloat, scheme: DiffColorScheme,
                                keeping bases: inout [Int: NSAttributedString]) {
        guard let textView, let container = textView.textContainer else { return }
        let width = max(1, container.size.width - 2 * container.lineFragmentPadding)
        let block = ghost.block
        for index in ghost.visibleLines(in: bounds) {
            let rect = ghost.frame(at: index, width: bounds.width)
            let y = rect.minY
            (block.kind == .filler ? scheme.fillerRow : scheme.removedRow).setFill()
            rect.fill()
            if block.kind == .filler {
                drawFillerStripes(in: rect, color: scheme.fillerStripe)
            } else {
                let position = ghost.projectedStart + index
                guard let base = visibleGhostBases[position] ?? block.attributedLine(at: index) else { continue }
                bases[position] = base
                let line = DiffTypography.ghostLine(base, in: textView)
                for run in ghostForeground[block.firstOldLine + index] ?? [] where NSMaxRange(run.range) <= line.length {
                    if let color = run.color {
                        line.addAttribute(.foregroundColor, value: color, range: run.range)
                    }
                }
                line.draw(with: CGRect(x: textX, y: y, width: width, height: rect.height),
                          options: DiffTypography.ghostDrawingOptions.union(.truncatesLastVisibleLine))
            }
        }
    }

    /// Frames for a document range, in text-view coordinates. Ranges here are
    /// always within a single row, so segment enumeration yields one rect.
    private func segmentRects(for range: NSRange) -> [CGRect] {
        guard let textView,
              let textRange = NSTextRange(range, in: textView.nativeContentManager)
        else { return [] }
        var rects: [CGRect] = []
        textView.nativeLayoutManager.enumerateTextSegments(
            in: textRange, type: .standard, options: .rangeNotRequired
        ) { _, frame, _, _ in
            if frame.width > 0 { rects.append(frame) }
            return true
        }
        return rects
    }

    private func drawFillerStripes(in rect: CGRect, color: NSColor) {
        // Sparse diagonal hatching so filler rows read as "no content" rather
        // than empty lines.
        color.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        let step: CGFloat = 8
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.line(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += step
        }
        path.stroke()
    }

    private func drawMissingNewlineBadge(after lineFrame: CGRect, scheme: DiffColorScheme) {
        let text = NSAttributedString(
            string: "⌐ no newline",
            attributes: [
                .font: NSFont.systemFont(ofSize: max(8, lineFrame.height * 0.5)),
                .foregroundColor: scheme.annotationText,
            ]
        )
        let size = text.size()
        text.draw(at: CGPoint(
            x: lineFrame.maxX + 8,
            y: lineFrame.midY - size.height / 2
        ))
    }
}

// MARK: - Gutter

/// Which line numbers a pane's gutter shows.
enum DiffGutterLayout {
    /// One column carrying each row's own side: old numbers on removed rows,
    /// new numbers on added and context rows (unified view).
    case single
    /// A single column of old-file numbers (split view, left side).
    case oldOnly
    /// A single column of new-file numbers (split right side and edit mode).
    case newOnly
}

/// Fixed-width gutter to the left of a code pane: line numbers per file side,
/// a +/− change marker and colored backgrounds for changed lines.
/// Sits outside the scroll view and repaints on scroll, so its
/// content never scrolls horizontally with the code.
final class DiffGutterView: NSView {
    weak var textView: DiffTextView?
    weak var clipView: NSClipView?
    var layoutStyle: DiffGutterLayout = .single
    var decorations: DiffDecorations = .empty {
        didSet {
            recalculateThickness()
            needsDisplay = true
        }
    }
    var font: NSFont = TerminalFont.editor() {
        didSet {
            recalculateThickness()
            needsDisplay = true
        }
    }

    /// Width the pane should give the gutter for the current decorations.
    private(set) var thickness: CGFloat = 40

    private static let leadingPad: CGFloat = 8
    private static let markerWidth: CGFloat = 14

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        // An AX group (not an ignored view): its children are the virtual
        // "Expand N unmodified lines" buttons from accessibilityChildren(),
        // which an ignored view would drop from the hierarchy entirely.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(
            localized: "Diff gutter",
            comment: "Accessibility label for the diff view's line-number column."
        ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The number font: the code font's family at a slightly reduced size,
    /// matching how the editor's gutter reads against its text.
    private var numberFont: NSFont {
        let size = max(8, font.pointSize - 1.5)
        return NSFont(descriptor: font.fontDescriptor, size: size)
            ?? NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    private func digitWidth(_ font: NSFont) -> CGFloat {
        ("8" as NSString).size(withAttributes: [.font: font]).width
    }

    private func recalculateThickness() {
        let numberFont = numberFont
        let digit = digitWidth(numberFont)
        func columnWidth(maxLine: Int) -> CGFloat {
            let digits = max(2, String(max(1, maxLine)).count)
            return CGFloat(digits) * digit
        }
        var width = Self.leadingPad
        switch layoutStyle {
        case .single:
            width += columnWidth(
                maxLine: max(decorations.maxOldLine, decorations.maxNewLine)
            )
        case .oldOnly:
            width += columnWidth(maxLine: decorations.maxOldLine)
        case .newOnly:
            width += columnWidth(maxLine: decorations.maxNewLine)
        }
        width += Self.markerWidth
        thickness = ceil(width)
    }

    private var visibleFoldRows: [Range<CGFloat>] = []

    func isOverFold(windowPoint: NSPoint) -> Bool {
        let y = convert(windowPoint, from: nil).y
        return onExpandRun != nil && visibleFoldRows.contains { $0.contains(y) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard onExpandRun != nil else { return }
        for row in visibleFoldRows {
            let rect = NSRect(x: 0, y: row.lowerBound, width: bounds.width,
                              height: row.upperBound - row.lowerBound).intersection(visibleRect)
            if !rect.isEmpty { addCursorRect(rect, cursor: .pointingHand) }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        var foldRows: [Range<CGFloat>] = []
        defer {
            if visibleFoldRows != foldRows {
                visibleFoldRows = foldRows
                window?.invalidateCursorRects(for: self)
            }
        }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let scheme = DiffColorScheme.current(dark: dark)

        scheme.background.setFill()
        dirtyRect.fill()

        guard let textView, let clipView, !decorations.rows.isEmpty else { return }
        let rows = DiffRowGeometry.visibleRows(textView: textView, decorations: decorations)
        let numberFont = numberFont
        let digit = digitWidth(numberFont)

        func columnWidth(maxLine: Int) -> CGFloat {
            CGFloat(max(2, String(max(1, maxLine)).count)) * digit
        }

        // Right edge of the single number column per layout.
        let numberRight: CGFloat
        switch layoutStyle {
        case .single:
            numberRight = Self.leadingPad + columnWidth(
                maxLine: max(decorations.maxOldLine, decorations.maxNewLine)
            )
        case .oldOnly:
            numberRight = Self.leadingPad + columnWidth(maxLine: decorations.maxOldLine)
        case .newOnly:
            numberRight = Self.leadingPad + columnWidth(maxLine: decorations.maxNewLine)
        }
        for row in rows {
            guard row.index < decorations.rows.count else { continue }
            let metadata = decorations.rows[row.index]
            let y = row.frame.origin.y - clipView.bounds.origin.y
            let rowRect = CGRect(x: 0, y: y, width: bounds.width, height: row.frame.height)
            if metadata.collapsed != nil, rowRect.intersects(bounds) {
                foldRows.append(rowRect.minY..<rowRect.maxY)
            }
            guard rowRect.intersects(dirtyRect) else { continue }

            var numberColor = scheme.gutterText
            var accentBar: NSColor?
            switch metadata.kind {
            case .context:
                break
            case .added:
                scheme.addedRow.setFill()
                rowRect.fill()
                numberColor = scheme.addedGutterText
                accentBar = scheme.addedGutterText
            case .removed:
                scheme.removedRow.setFill()
                rowRect.fill()
                numberColor = scheme.removedGutterText
                accentBar = scheme.removedGutterText
            case .filler:
                scheme.fillerRow.setFill()
                rowRect.fill()
            case .collapsed:
                scheme.collapsedBand.setFill()
                rowRect.fill()
                drawExpandChevrons(
                    in: rowRect,
                    direction: metadata.collapsed?.direction ?? .both,
                    color: scheme.annotationText
                )
                continue
            }

            // Edge accent on changed rows, like diffs.com's inline view.
            if let accentBar {
                accentBar.setFill()
                CGRect(x: 0, y: rowRect.minY, width: 3, height: rowRect.height).fill()
                if !row.isContinuation {
                    drawChangeMarker(added: metadata.kind == .added, in: rowRect, color: accentBar)
                }
            }

            // A physical continuation needs tint, not another number/ghost.
            if row.isContinuation { continue }

            // The number a row shows is its own side's: old for removed rows,
            // new for added and context (matching diffs.com's inline gutter);
            // split sides carry their fixed file side.
            let line: Int?
            switch layoutStyle {
            case .single:
                line = decorations.lineStartOffsets.isEmpty ? row.index + 1
                    : (metadata.kind == .removed ? metadata.oldLine : metadata.newLine)
            case .oldOnly:
                line = metadata.oldLine
            case .newOnly:
                line = decorations.lineStartOffsets.isEmpty ? row.index + 1 : metadata.newLine
            }

            let attributes: [NSAttributedString.Key: Any] = [
                .font: numberFont,
                .foregroundColor: numberColor,
            ]
            if let line {
                let string = NSAttributedString(string: String(line), attributes: attributes)
                let size = string.size()
                string.draw(at: CGPoint(
                    x: numberRight - size.width,
                    y: rowRect.midY - size.height / 2
                ))
            }
        }
        for ghost in DiffGhostGeometry.visibleBlocks(
            textView: textView, clipView: clipView, decorations: decorations
        ) {
            drawGhostGutterRows(
                ghost, numberFont: numberFont, numberRight: numberRight, scheme: scheme
            )
        }
    }

    /// Font glyphs can give + and − different side bearings and stroke lengths.
    /// The plus is the same horizontal mark with a vertical stroke added.
    private func drawChangeMarker(added: Bool, in row: CGRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let x = bounds.maxX - Self.markerWidth / 2
        let y = row.midY
        color.setFill()
        func bar(width: CGFloat, height: CGFloat) {
            let rect = CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
            let pixels = context.convertToDeviceSpace(rect)
            let aligned = CGRect(x: pixels.minX.rounded(), y: pixels.minY.rounded(),
                                 width: pixels.width.rounded(), height: pixels.height.rounded())
            context.fill(context.convertToUserSpace(aligned))
        }
        bar(width: 7, height: 1)
        if added { bar(width: 1, height: 7) }
    }

    /// Gutter labels the first visual line; all continuation rows share its tint.
    private func drawGhostGutterRows(
        _ ghost: DiffGhostGeometry.VisibleBlock,
        numberFont: NSFont,
        numberRight: CGFloat,
        scheme: DiffColorScheme
    ) {
        let block = ghost.block
        let attributes: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: scheme.removedGutterText,
        ]
        for lineOffset in ghost.visibleLines(in: bounds) {
            let rect = ghost.frame(at: lineOffset, width: bounds.width)
            let firstLine = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: ghost.rowHeight)
            (block.kind == .filler ? scheme.fillerRow : scheme.removedRow).setFill()
            rect.fill()
            if block.kind == .filler { continue }
            scheme.removedGutterText.setFill()
            CGRect(x: 0, y: rect.minY, width: 3, height: rect.height).fill()
            let number = NSAttributedString(
                string: String(block.firstOldLine + lineOffset), attributes: attributes
            )
            let numberSize = number.size()
            number.draw(at: CGPoint(
                x: numberRight - numberSize.width,
                y: firstLine.midY - numberSize.height / 2
            ))
            drawChangeMarker(added: false, in: firstLine, color: scheme.removedGutterText)
        }
    }

    /// The expand affordance on a collapsed run: a chevron pointing where the
    /// revealed lines will appear, or a stacked pair for middle gaps that
    /// reveal at both edges.
    private func drawExpandChevrons(
        in rowRect: CGRect, direction: DiffCollapsedRun.Direction, color: NSColor
    ) {
        color.setStroke()
        let centerX = bounds.width / 2
        let width: CGFloat = 7
        let rise: CGFloat = 3.5
        let gap: CGFloat = 2.5

        func chevron(tipY: CGFloat, pointingUp: Bool) {
            let path = NSBezierPath()
            path.lineWidth = 1.4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            let baseY = tipY + (pointingUp ? rise : -rise)
            path.move(to: CGPoint(x: centerX - width / 2, y: baseY))
            path.line(to: CGPoint(x: centerX, y: tipY))
            path.line(to: CGPoint(x: centerX + width / 2, y: baseY))
            path.stroke()
        }

        switch direction {
        case .revealUp:
            chevron(tipY: rowRect.midY - rise / 2, pointingUp: true)
        case .revealDown:
            chevron(tipY: rowRect.midY + rise / 2, pointingUp: false)
        case .both:
            chevron(tipY: rowRect.midY - gap - rise, pointingUp: true)
            chevron(tipY: rowRect.midY + gap + rise, pointingUp: false)
        }
    }

    // MARK: Expansion interaction

    /// Fired with the fold's metadata when a collapsed separator row is
    /// clicked.
    var onExpandRun: ((DiffCollapsedRun) -> Void)?

    /// The collapsed run at a point in gutter coordinates, if any.
    private func collapsedRun(atGutterPoint point: NSPoint) -> DiffCollapsedRun? {
        guard let textView, let clipView else { return nil }
        let documentY = point.y + clipView.bounds.origin.y
        guard let row = DiffRowGeometry.visibleRows(textView: textView, decorations: decorations)
            .first(where: { documentY >= $0.frame.minY && documentY < $0.frame.maxY }),
            row.index < decorations.rows.count
        else { return nil }
        return decorations.rows[row.index].collapsed
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let fold = collapsedRun(atGutterPoint: point) {
            onExpandRun?(fold)
            return
        }
        super.mouseDown(with: event)
    }

    /// Each visible collapsed row is exposed as an accessibility button, so
    /// the fold can be expanded without a pointer.
    private nonisolated final class ExpandAXElement: NSAccessibilityElement {
        // Accessibility can invoke this nonisolated ObjC entry point from
        // outside the main actor. Keep only a Sendable, actor-bound action.
        private nonisolated let press: @MainActor @Sendable () -> Void

        init(press: @escaping @MainActor @Sendable () -> Void) {
            self.press = press
            super.init()
        }

        nonisolated override func accessibilityPerformPress() -> Bool {
            let press = press
            if Thread.isMainThread {
                MainActor.assumeIsolated { press() }
            } else {
                Task { @MainActor in press() }
            }
            return true
        }
    }

    /// Owned by the view: the AX bridge resolves returned elements lazily, so
    /// elements built fresh inside `accessibilityChildren()` would be gone by
    /// the time an assistive client queries them.
    private var expandElements: [ExpandAXElement] = []

    override func accessibilityChildren() -> [Any]? {
        guard let textView, let clipView else { return nil }
        var elements: [ExpandAXElement] = []
        for row in DiffRowGeometry.visibleRows(textView: textView, decorations: decorations) {
            guard row.index < decorations.rows.count,
                  let info = decorations.rows[row.index].collapsed
            else { continue }
            let element = ExpandAXElement { [weak self] in
                self?.onExpandRun?(info)
            }
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel(
                DiffCollapsedRunLabel.expandAction(hiddenLines: info.hiddenLines)
            )
            element.setAccessibilityParent(self)
            let top = row.frame.origin.y - clipView.bounds.origin.y
            element.setAccessibilityFrameInParentSpace(NSRect(
                x: 0,
                y: bounds.height - top - row.frame.height,
                width: bounds.width,
                height: row.frame.height
            ))
            elements.append(element)
        }
        expandElements = elements
        return elements.isEmpty ? nil : elements
    }
}

// MARK: - Code pane

/// Clip view that reports every scroll movement directly from its bounds
/// setters. NSScrollView reconfigures its subview stack when the find bar
/// appears, which can silently detach a bounds-change notification observer;
/// an override cannot be bypassed, so split-pane scroll sync and decoration
/// repaints survive.
private final class DiffClipView: NativeCodeClipView {
    var onBoundsChange: (() -> Void)?
    var followsSplitRows = false

    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        if followsSplitRows, documentView != nil {
            // AppKit permits an endpoint margin that can differ between panes.
            // Both columns must stop at the shared visual row extent instead.
            let content = documentRect
            constrained.origin.y = min(max(constrained.minY, content.minY),
                                       max(content.minY, content.maxY - constrained.height))
        }
        return constrained
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        super.setBoundsOrigin(newOrigin)
        onBoundsChange?()
    }

    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: newOrigin)
        onBoundsChange?()
    }
}

/// Paints the same folded separator over both review and editable TextKit.
/// Editable source paragraphs remain in storage, so a backdrop alone cannot
/// conceal their glyphs; one foreground painter keeps both modes identical.
private final class DiffFoldOverlayView: NSView {
    weak var textView: DiffTextView?
    weak var clipView: NSClipView?
    var decorations: DiffDecorations = .empty {
        didSet { needsDisplay = true }
    }
    var labelFont: NSFont = .monospacedSystemFont(ofSize: 10, weight: .regular) {
        didSet { needsDisplay = true }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !decorations.collapsedRows.isEmpty, let textView, let clipView else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let colors = DiffColorScheme.current(dark: dark)
        for row in DiffRowGeometry.visibleRows(textView: textView, decorations: decorations) {
            guard row.index < decorations.rows.count,
                  let fold = decorations.rows[row.index].collapsed,
                  !row.isContinuation else { continue }
            let frame = CGRect(x: 0, y: row.frame.minY - clipView.bounds.minY,
                               width: bounds.width, height: row.frame.height)
            guard frame.intersects(dirtyRect) else { continue }
            colors.collapsedBand.setFill()
            frame.fill()
            let label = NSAttributedString(
                string: DiffCollapsedRunLabel.text(hiddenLines: fold.hiddenLines),
                attributes: [.font: labelFont, .foregroundColor: colors.annotationText]
            )
            let size = label.size()
            label.draw(at: CGPoint(x: 12, y: frame.midY - size.height / 2))
        }
    }
}

/// One diff column: gutter + decoration underlay + transparent scroll/text
/// stack. A pane retains one role for its lifetime: review projection,
/// editable worktree, or immutable historical source.
final class DiffCodePaneView: NSView {
    enum Mode {
        case review
        case edit
        case revision
    }

    let mode: Mode
    let scrollView = NativeEditorScrollView()
    let textView = DiffTextView()
    private let clipView = DiffClipView()
    private let underlay = DiffDecorationUnderlayView()
    private let gutter = DiffGutterView()
    private let foldOverlay = DiffFoldOverlayView()
    /// Re-entrancy guard for vertical scroll syncing between split panes.
    private var isSyncingScroll = false
    private var isRefreshingViewport = false
    private var lastViewportBounds: NSRect?

    var onScroll: ((NSPoint) -> Void)? {
        didSet { clipView.followsSplitRows = onScroll != nil }
    }
    var onSyntaxViewportChange: (() -> Void)?
    /// Fired with the fold's metadata when the user activates a collapsed-run
    /// separator (row click, gutter click, or accessibility press).
    var onExpandCollapsedRun: ((DiffCollapsedRun) -> Void)?
    /// Set while a fold-expansion click is waiting for its rebuilt document,
    /// so the swap keeps the raw scroll offset instead of re-anchoring by
    /// line. Single-shot.
    private var pendingExpansionSwap = false
    /// Identity of the display whose document this pane currently shows, so
    /// re-renders skip the expensive document swap when nothing changed.
    private(set) var renderedDisplayID: UUID?
    private var paintedSyntax = IndexSet()

    func presentReview(_ document: DiffSideDocument, id: UUID, font: NSFont,
                       paragraphStyle: NSParagraphStyle, color: NSColor,
                       longLineDisplayWidth: LongLineDisplayWidth = .standard, wrapLines: Bool = false) {
        applyTypography(font: font, paragraphStyle: paragraphStyle, textColor: color,
                        longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
        guard renderedDisplayID != id else { return }
        setReviewSyntax([])
        renderedDisplayID = id
        let base: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: textView.defaultParagraphStyle ?? paragraphStyle,
            .foregroundColor: color,
        ]
        setReviewDocument(NSAttributedString(string: document.text, attributes: base),
                          decorations: .review(document))
    }

    /// Keep warm views for current-layout switching, but do not let a hidden
    /// pane retain the previous accepted projection's borrowed rows.
    func discardStaleReviewRows(keeping id: UUID) {
        guard mode == .review, isHidden, let renderedDisplayID, renderedDisplayID != id,
              !decorations.rows.isEmpty else { return }
        rememberReviewAnchor()
        self.renderedDisplayID = nil
        decorations = .empty
    }

    func setReviewSyntax(_ runs: [SyntaxForegroundRun]) {
        let old = paintedSyntax
        paintedSyntax = runs.reduce(into: IndexSet()) {
            if let offsets = Range($1.range) { $0.insert(integersIn: offsets) }
        }
        let affected = old.union(paintedSyntax)
        guard !affected.isEmpty else { return }
        textView.updateSyntaxForeground(runs, in: affected)
    }

    func visibleGhostSyntax() -> [(line: Int, source: NSRange)] {
        let clip = scrollView.contentView
        let bounds = CGRect(origin: .zero, size: clip.bounds.size)
        return DiffGhostGeometry.visibleBlocks(textView: textView, clipView: clip, decorations: decorations)
            .flatMap { ghost in
                ghost.visibleLines(in: bounds).compactMap { index in
                    guard let range = ghost.block.sourceRange(at: index), range.length > 0 else { return nil }
                    return (ghost.block.firstOldLine + index, range)
                }
            }
    }

    func setGhostSyntax(_ runs: [Int: [SyntaxForegroundRun]]) {
        underlay.ghostForeground = runs
    }

    var decorations: DiffDecorations = .empty {
        didSet {
            underlay.decorations = decorations
            gutter.decorations = decorations
            foldOverlay.decorations = decorations
            hunkGeometry = nil
            textView.overviewRuler?.needsDisplay = true
            guard scrollView.documentView === textView else { return }
            let thickness = gutter.thickness
            if abs(thickness - gutterWidth) > 0.5 {
                gutterWidth = thickness
                needsLayout = true
            }
            if mode == .edit {
                if decorations.positionedGhosts != oldValue.positionedGhosts {
                    ghostWidthsDirty = true
                    ghostLayoutKey = nil
                    ghostWidthMeasurements = []
                    textView.ghostNaturalWidth = 0
                    ghostExpansion = [:]
                    updateVirtualExpansion()
                    invalidateDocumentLayout()
                } else if decorations.rows.count != oldValue.rows.count {
                    invalidateDocumentLayout()
                }
                applyGhostSpacing()
                applyContentHeightOverride()
            }
        }
    }

    private var appliedFoldRevision: UInt?
    private var needsCompleteDocumentLayout = false
    private var measuredDocumentHeight: CGFloat?
    private struct WrappedExtra {
        struct VisualLine {
            let start: Int
            let y: CGFloat
        }
        let nativeRow: Int
        let prefix: Int
        let range: NSRange
        let lines: [VisualLine]
    }
    private var wrappedExtras: [WrappedExtra] = []
    private var lastWrappedContainerWidth: CGFloat?
    private var alignmentPadding: [Int: Int] = [:]
    private var nativeProjectedExtras: [Int: Int] = [:]
    private var nativeProjectedExpansion = DiffRowExpansion()
    private var ghostExpansion: [Int: Int] = [:]
    private var ghostWidthsDirty = true
    private var ghostWidthFont: NSFont?
    private struct GhostWidthMeasurement {
        let ghost: DiffDecorations.PositionedGhost
        let nativeIndex: NativeTextLineIndex
        let gitIndex: NativeTextLineIndex
        let widths: NativeMeasuredLineWidths
        let hardBreakRows: Set<Int>
    }
    private var ghostWidthMeasurements: [GhostWidthMeasurement] = []
    private struct GhostLayoutKey: Equatable {
        let width: CGFloat
        let rowHeight: CGFloat
        let truncate: Bool
        let font: NSFont
    }
    private var ghostLayoutKey: GhostLayoutKey?
    private var nativeContentHeight: CGFloat?
    private var alignedContentHeight: CGFloat?
    var onRowGeometryInvalidated: (() -> Void)?
    private enum ReviewScrollTarget {
        case anchor(old: Int?, new: Int?, viewportY: CGFloat)
        case offset(CGFloat)
        case row(Int)
    }
    private var pendingReviewScroll: ReviewScrollTarget?

    private func rememberReviewAnchor() {
        guard mode == .review, pendingReviewScroll == nil,
              rowHeight > 0, !decorations.rows.isEmpty else { return }
        let y = scrollOffset.y
        for row in DiffRowGeometry.visibleRows(textView: textView, decorations: decorations, layoutIfNeeded: false)
        where row.frame.maxY > y + 1 && row.index < decorations.rows.count {
            let source = decorations.rows[row.index]
            if source.oldLine != nil || source.newLine != nil {
                pendingReviewScroll = .anchor(old: source.oldLine, new: source.newLine,
                                              viewportY: row.frame.minY - y)
                break
            }
        }
    }

    private func displayRow(forSourceRow sourceRow: Int) -> Int {
        guard mode == .edit else { return sourceRow }
        let visibleRow = sourceRow - textView.hiddenSourceRows(before: sourceRow)
        let ghosts = decorations.positionedGhosts
        var low = 0
        var high = ghosts.count
        while low < high {
            let mid = (low + high) / 2
            if ghosts[mid].block.anchorLine <= sourceRow { low = mid + 1 }
            else { high = mid }
        }
        guard low > 0 else { return visibleRow }
        let last = ghosts[low - 1]
        return visibleRow + last.startRow - last.block.anchorLine + last.block.lineCount
    }

    private var usesNativeParagraphFixedLayout: Bool {
        rowHeight > 0 && !textView.wrapsLines && textView.hasNativeNonLFSeparators
    }

    private var usesPlainSourceFixedLayout: Bool {
        mode == .revision && textView.liveGitSourceLineCount != nil && rowHeight > 0
            && !textView.wrapsLines && !textView.hasNativeNonLFSeparators
    }

    private var usesSparseWrappedLayout: Bool {
        rowHeight > 0 && textView.wrapsLines
    }

    private func extraWrappedRows(beforeNativeRow nativeRow: Int) -> Int {
        var low = 0
        var high = wrappedExtras.count
        while low < high {
            let mid = (low + high) / 2
            if wrappedExtras[mid].nativeRow < nativeRow { low = mid + 1 }
            else { high = mid }
        }
        return low == 0 ? 0 : wrappedExtras[low - 1].prefix
    }

    private func rebuildSparseWrappedLayout() {
        let content = textView.nativeContentManager
        let layout = textView.nativeLayoutManager
        let length = content.length
        guard let storage = textView.textStorage else { return }
        var prefix = 0
        var mapped: [WrappedExtra] = []
        var firstShiftedLocation: (any NSTextLocation)?
        var measuredThrough = 0
        for offset in textView.nativeWrapCandidates() {
            guard offset >= measuredThrough, offset < length,
                  !textView.isNativeParagraphHidden(atUTF16: offset) else { continue }
            // A wrapped paragraph must be laid out through its final line;
            // asking TextKit for only its first character is insufficient.
            let paragraph = storage.mutableString.paragraphRange(
                for: NSRange(location: offset, length: 0))
            measuredThrough = NSMaxRange(paragraph)
            guard let range = NSTextRange(paragraph, in: content) else { continue }
            layout.ensureLayout(for: range)
            guard let fragment = layout.textLayoutFragment(for: range.location) else { continue }
            var estimatedRows: Int?
            if let deferred = fragment as? DiffDeferredRowFragment,
               let element = deferred.textElement as? NSTextParagraph, let container = layout.textContainer {
                _ = textView.glyphWork.attach(deferred, paragraph: element, at: paragraph.location,
                                              width: container.size.width, padding: container.lineFragmentPadding,
                                              rowHeight: rowHeight)
                if let slot = deferred.slot, slot.ready == nil, !slot.useNativeFallback {
                    // One pending paragraph must not hide or postpone the others.
                    // Keep its last known height if present; publish real rows when ready.
                    estimatedRows = slot.estimatedHeight.map { max(1, Int(($0 / rowHeight).rounded())) } ?? 1
                }
            }
            // A hard break like U+2028 can share one native paragraph across
            // multiple logical lines, all already counted by the line index.
            let firstRow = textView.lineNumber(atUTF16Offset: paragraph.location) - 1
            let lastRow = textView.lineNumber(atUTF16Offset: measuredThrough - 1) - 1
            let shaped = estimatedRows == nil ? fragment.textLineFragments.filter { $0.characterRange.length > 0 } : []
            let extra = (estimatedRows ?? shaped.count) - (lastRow - firstRow + 1)
            guard extra > 0 else { continue }
            if firstShiftedLocation == nil {
                firstShiftedLocation = range.endLocation
            }
            prefix += extra
            mapped.append(WrappedExtra(nativeRow: lastRow, prefix: prefix, range: paragraph,
                                      lines: shaped.map {
                .init(start: paragraph.location + $0.characterRange.location, y: $0.typographicBounds.minY)
            }))
        }
        let geometryChanged = !wrappedExtras.elementsEqual(mapped) {
            $0.nativeRow == $1.nativeRow && $0.prefix == $1.prefix
        }
        wrappedExtras = mapped
        if geometryChanged {
            // Added visual rows move later fragments, not the paragraph that
            // contributed them. Keep that first paragraph's native shaping.
            if let firstShiftedLocation,
               let shifted = NSTextRange(location: firstShiftedLocation,
                                         end: layout.documentRange.endLocation), !shifted.isEmpty {
                layout.invalidateLayout(for: shifted)
            }
        }
    }

    private func sourceRow(atUTF16 offset: Int) -> Int {
        if mode == .review { return decorations.rowIndex(forUTF16Offset: offset) ?? 0 }
        return textView.liveGitLine(atUTF16: offset) ?? textView.lineNumber(atUTF16Offset: offset) - 1
    }

    var projectedRowCount: Int {
        displayRow(forSourceRow: decorations.rows.count)
    }

    /// Local TextKit measurements are projected into the shared Git row space.
    /// The other column may reserve the same row height without reshaping its text.
    func naturalExpandedRows() -> [Int: Int] {
        nativeProjectedExtras.merging(ghostExpansion, uniquingKeysWith: +)
    }

    private func rebuildNativeProjectedExpansion() {
        var result: [Int: Int] = [:]
        for end in textView.nativeOnlyLineEndOffsets() where !textView.isNativeParagraphHidden(atUTF16: max(0, end - 1)) {
            result[displayRow(forSourceRow: sourceRow(atUTF16: max(0, end - 1))), default: 0] += 1
        }
        var prefix = 0
        for paragraph in wrappedExtras {
            let row = displayRow(forSourceRow: sourceRow(atUTF16: paragraph.range.location))
            result[row, default: 0] += paragraph.prefix - prefix
            prefix = paragraph.prefix
        }
        nativeProjectedExtras = result
        nativeProjectedExpansion = DiffRowExpansion(result)
    }

    var projectedContentHeight: CGFloat? {
        nativeContentHeight.map { $0 + CGFloat(textView.virtualRowExpansion.total) * rowHeight }
    }

    func heightForAlignment(_ padding: [Int: Int]) -> CGFloat? {
        nativeContentHeight.map { $0 + CGFloat(ghostExpansion.values.reduce(0, +) + padding.values.reduce(0, +)) * rowHeight }
    }

    func alignRows(_ padding: [Int: Int], height: CGFloat?) {
        let changed = alignmentPadding != padding
        let heightChanged = alignedContentHeight != height
        guard changed || heightChanged else { return }
        alignmentPadding = padding
        alignedContentHeight = height
        if changed {
            updateVirtualExpansion()
        }
        applyContentHeightOverride()
        if let width = textView.textContainer?.size.width { textView.setCodeWidth(width) }
        needsLayout = true
        invalidatePaletteDrawing()
    }

    private func updateVirtualExpansion() {
        let expansion = DiffRowExpansion(ghostExpansion.merging(alignmentPadding, uniquingKeysWith: +))
        guard expansion != textView.virtualRowExpansion else { return }
        textView.virtualRowExpansion = expansion
        textView.nativeLayoutManager.invalidateLayout(for: textView.nativeLayoutManager.documentRange)
        lastViewportBounds = nil
    }

    private func measureGhostWidths() {
        let font = textView.font ?? TerminalFont.editor()
        guard ghostWidthsDirty || ghostWidthFont != font else { return }
        ghostWidthsDirty = false
        ghostWidthFont = font
        ghostLayoutKey = nil
        ghostWidthMeasurements = decorations.positionedGhosts.compactMap { ghost in
            guard ghost.block.kind == .removed else { return nil }
            let source = ghost.block.widthSource()
            let content = source as NSString
            let native = NativeTextLineIndex(content)
            let git = NativeTextLineIndex(gitLF: source)
            let widths = NativeMeasuredLineWidths(index: native, text: content, font: font,
                                                   measurementLimit: CGFloat(LongLineDisplayWidth.expanded.rawValue))
            let hardBreakRows = Set(native.nativeOnlyLineEndOffsets().map { git.row(at: max(0, $0 - 1)) })
            return GhostWidthMeasurement(ghost: ghost, nativeIndex: native, gitIndex: git,
                                         widths: widths, hardBreakRows: hardBreakRows)
        }
        textView.ghostNaturalWidth = ghostWidthMeasurements.map { $0.widths.maximum }.max() ?? 0
    }

    private func measureGhostRows() {
        guard rowHeight > 0, let container = textView.textContainer else { return }
        let width = max(1, container.size.width - 2 * container.lineFragmentPadding)
        let key = GhostLayoutKey(width: width, rowHeight: rowHeight, truncate: textView.truncatesLongLines,
                                 font: textView.font ?? TerminalFont.editor())
        guard ghostLayoutKey != key else { return }
        ghostLayoutKey = key
        var extras: [Int: Int] = [:]
        for measurement in ghostWidthMeasurements {
            let ghost = measurement.ghost
            var candidates = measurement.hardBreakRows
            if !key.truncate, measurement.widths.maximum >= width {
                for nativeRow in measurement.widths.rowsExceeding(width) {
                    candidates.insert(measurement.gitIndex.row(at: measurement.nativeIndex.offset(atLine: nativeRow)))
                }
            }
            guard !candidates.isEmpty else { continue }
            let attributes = DiffTypography.ghostLayoutAttributes(in: textView)
            for index in candidates where (0..<ghost.block.lineCount).contains(index) {
                guard let line = ghost.block.plainLine(at: index) else { continue }
                // Foreground and word tint do not affect line geometry.
                let attributed = NSAttributedString(string: line, attributes: attributes)
                let height = attributed.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                    options: DiffTypography.ghostDrawingOptions).height
                let extra = max(0, Int(ceil((height - 0.5) / rowHeight)) - 1)
                if extra > 0 { extras[ghost.visibleStartRow + index] = extra }
            }
        }
        if extras != ghostExpansion {
            ghostExpansion = extras
            updateVirtualExpansion()
            applyContentHeightOverride()
            onRowGeometryInvalidated?()
        }
    }

    private func trailingRowsForParagraph(start: Int, end: Int) -> Int {
        let sourceRow = sourceRow(atUTF16: start)
        let length = textView.nativeContentManager.length
        guard end >= length || self.sourceRow(atUTF16: end) != sourceRow else { return 0 }
        let projected = displayRow(forSourceRow: sourceRow)
        var rows = alignmentPadding[projected] ?? 0
        if mode == .edit, let ghost = decorations.ghostsByAnchor[sourceRow + 1] {
            rows += textView.virtualRowExpansion.count(in: (projected + 1)..<(projected + 1 + ghost.lineCount))
        }
        return rows
    }

    private func fixedFragmentRow(atUTF16 offset: Int) -> Int {
        let sourceRow = sourceRow(atUTF16: offset)
        let projected = displayRow(forSourceRow: sourceRow)
        let padding = textView.virtualRowExpansion.before(projected)
        if usesNativeParagraphFixedLayout || usesSparseWrappedLayout {
            let nativeRow = textView.lineNumber(atUTF16Offset: offset) - 1
            let wrappedRows = extraWrappedRows(beforeNativeRow: nativeRow)
            guard mode == .edit, let gitRow = textView.liveGitLine(atUTF16: offset) else {
                return nativeRow + wrappedRows + padding
            }
            let visibleSourceRow = gitRow - textView.hiddenSourceRows(before: gitRow)
            let precedingGhosts = displayRow(forSourceRow: gitRow) - visibleSourceRow
            let leading = decorations.ghostsByAnchor[0]?.lineCount ?? 0
            return nativeRow - textView.hiddenNativeParagraphs(beforeUTF16: offset)
                + wrappedRows + precedingGhosts - leading + padding
        }
        // Leading deletion ghosts are represented by the native text inset.
        let leading = mode == .edit ? (decorations.ghostsByAnchor[0]?.lineCount ?? 0) : 0
        return projected - leading + padding
    }

    private func invalidateDocumentLayout(preservingWrappedHeights: Bool = false) {
        needsCompleteDocumentLayout = true
        measuredDocumentHeight = nil
        if !preservingWrappedHeights { wrappedExtras = [] }
        lastViewportBounds = nil
        needsLayout = true
        onRowGeometryInvalidated?()
    }

    func setEditingFolds(_ folds: [DiffEditFold],
                         baseDecorations: DiffDecorations, revision: UInt) {
        guard appliedFoldRevision != revision else { return }
        appliedFoldRevision = revision
        if textView.setEditingFolds(folds) {
            invalidateDocumentLayout()
        }
        var decorated = baseDecorations
        decorated.positionGhosts(for: folds)
        for fold in folds where fold.range.lowerBound < decorated.rows.count {
            decorated.setCollapsed(fold.separator, at: fold.range.lowerBound)
        }
        decorations = decorated
        if !folds.isEmpty { setFixedRowCount(nil) }
    }

    private var appliedGhostCounts: [Int: Int] = [:]

    /// Called only after the owning Diff tab is permanently closed.
    func retireNativeDocument() {
        guard scrollView.documentView === textView else { return }
        onScroll = nil
        onSyntaxViewportChange = nil
        paintedSyntax = []
        setGhostSyntax([:])
        onExpandCollapsedRun = nil
        // AppKit can redraw cached pane views after the TextKit detach.
        clipView.onBoundsChange = nil
        gutter.onExpandRun = nil
        gutter.textView = nil
        gutter.clipView = nil
        underlay.textView = nil
        underlay.clipView = nil
        foldOverlay.textView = nil
        foldOverlay.clipView = nil
        textView.handleCollapsedClick = nil
        textView.isOverFold = nil
        textView.ghostStartY = nil
        textView.layoutRowForUTF16 = nil
        textView.trailingRowsForParagraph = nil
        textView.alignmentRowsForGitLine = nil
        textView.virtualRowExpansion = DiffRowExpansion()
        onRowGeometryInvalidated = nil
        alignmentPadding = [:]
        nativeProjectedExtras = [:]
        nativeProjectedExpansion = DiffRowExpansion()
        ghostExpansion = [:]
        ghostWidthMeasurements = []
        textView.ghostNaturalWidth = 0
        ghostLayoutKey = nil
        alignedContentHeight = nil
        textView.onNativeParagraphGeometryChanged = nil
        textView.glyphWork.onChange = nil
        textView.discardPendingInput()
        textView.glyphWork.retire()
        textView.onBecomeFirstResponder = nil
        textView.onResignFirstResponder = nil
        textView.retireNativeDocument()
        // Clear scroll ownership before releasing the cached native layout.
        let storage = textView.textContentStorage
        let layout = textView.textLayoutManager
        scrollView.documentView = nil
        if let storage, let layout { storage.removeTextLayoutManager(layout) }
        decorations = .empty
        appliedGhostCounts = [:]
    }

    /// A new source owns its own undo history, folds, ghosts and decorations.
    /// Invalidate old edit ranges before installing the new editable bytes.
    func setEditBufferText(_ text: String) {
        textView.breakUndoCoalescing()
        textView.undoManager?.removeAllActions()
        appliedFoldRevision = nil
        if !decorations.rows.isEmpty || !decorations.ghostsByAnchor.isEmpty {
            decorations = .empty
        }
        if !textView.editingFolds.isEmpty { _ = textView.setEditingFolds([]) }
        appliedGhostCounts = [:]
        alignmentPadding = [:]
        alignedContentHeight = nil
        nativeContentHeight = nil
        nativeProjectedExtras = [:]
        nativeProjectedExpansion = DiffRowExpansion()
        updateVirtualExpansion()
        textView.textContainerInset = .zero
        invalidateDocumentLayout()
        textView.string = text
        textView.resetLiveGitLineIndex()
        textView.configureWrapping(textView.wrapsAtViewport, viewportWidth: scrollView.contentView.bounds.width)
        applyContentHeightOverride()
    }

    func applyLiveNativeEdit(previousRange: NSRange, replacement: String) {
        let previousFolds = textView.editingFolds
        guard mode == .edit,
              let live = textView.adjustLiveFoldSource(in: previousRange,
                                                        replacement: replacement) else { return }
        guard live.lineDelta != 0 || live.foldsChanged else { return }
        guard let liveCount = textView.liveGitSourceLineCount else { return }
        let count = max(1, liveCount)
        let previous = decorations
        let firstUnaffected = live.lastLine + (live.endAtLineStart ? 0 : 1)
        let newFirstUnaffected = firstUnaffected + live.lineDelta
        let firstChanged = min(live.firstLine, previous.rows.count, count)
        let lastReplaced = liveCount - live.lineDelta == 0 ? previous.rows.count
            : min(max(firstChanged, firstUnaffected), previous.rows.count)
        let nextUnaffected = liveCount == 0 ? count
            : min(max(firstChanged, newFirstUnaffected), count)
        var updated = previous
        updated.replaceEditRows(firstChanged..<lastReplaced, with: nextUnaffected - firstChanged)
        if live.foldsChanged {
            for fold in previousFolds {
                let index = fold.range.lowerBound < firstChanged ? fold.range.lowerBound
                    : fold.range.lowerBound >= firstUnaffected
                        ? fold.range.lowerBound + live.lineDelta : -1
                guard updated.rows.indices.contains(index) else { continue }
                updated.setCollapsed(nil, at: index)
            }
        }
        updated.ghostsByAnchor.removeAll(keepingCapacity: true)
        for (anchor, var block) in previous.ghostsByAnchor {
            guard anchor < live.firstLine || anchor >= firstUnaffected else { continue }
            block.anchorLine = anchor >= firstUnaffected ? anchor + live.lineDelta : anchor
            updated.ghostsByAnchor[block.anchorLine] = block
        }
        updated.positionGhosts(for: textView.editingFolds)
        if live.foldsChanged {
            for fold in textView.editingFolds where fold.range.lowerBound < updated.rows.count {
                updated.setCollapsed(fold.separator, at: fold.range.lowerBound)
            }
        }
        invalidateDocumentLayout()
        decorations = updated
    }

    /// Reserve deletion rows in the same native fragment coordinates as the
    /// source text. Paragraph attributes remain untouched for Undo and syntax.
    private func applyGhostSpacing() {
        guard rowHeight > 0 else { return }
        let wanted = decorations.ghostsByAnchor.mapValues(\.lineCount)
        let leadingHeight = CGFloat(wanted[0] ?? 0) * rowHeight
        guard wanted != appliedGhostCounts
            || abs(textView.textContainerInset.height - leadingHeight) > 0.5 else { return }
        appliedGhostCounts = wanted
        if abs(textView.textContainerInset.height - leadingHeight) > 0.5 {
            textView.textContainerInset = NSSize(width: 0, height: leadingHeight)
        }
        textView.nativeLayoutManager.invalidateLayout(for: textView.nativeLayoutManager.documentRange)
        invalidateDocumentLayout()
    }

    private var gutterWidth: CGFloat = 40

    init(mode: Mode, gutterLayout: DiffGutterLayout) {
        self.mode = mode
        super.init(frame: .zero)
        gutter.layoutStyle = gutterLayout
        textView.preparesLargeParagraphs = mode != .review

        wantsLayer = true

        // Transparent stack: the underlay paints the canvas, row tints and word highlights
        // behind the native text.
        clipView.drawsBackground = false
        scrollView.contentView = clipView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.horizontalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()
        scrollView.clipsToBounds = true
        scrollView.documentView = textView
        textView.layoutRowForUTF16 = { [weak self] offset in
            self?.fixedFragmentRow(atUTF16: offset) ?? 0
        }
        textView.trailingRowsForParagraph = { [weak self] start, end in
            self?.trailingRowsForParagraph(start: start, end: end) ?? 0
        }
        textView.alignmentRowsForGitLine = { [weak self] line in
            guard let self else { return 0 }
            return self.alignmentPadding[self.displayRow(forSourceRow: line)] ?? 0
        }
        textView.ghostStartY = { [weak self] ghost in
            self?.ghostStartY(for: ghost) ?? 0
        }
        textView.onNativeParagraphGeometryChanged = { [weak self] in
            self?.invalidateDocumentLayout()
        }
        textView.glyphWork.onChange = { [weak self] in
            guard let self else { return }
            self.textView.inputContext?.invalidateCharacterCoordinates()
            self.invalidateDocumentLayout(preservingWrappedHeights: true)
            self.textView.needsDisplay = true
            self.updateTypesettingStatus()
            // A retained tab may no longer be mounted. Accepted input belongs
            // to that document even when the user is already in a neighbor.
            if !self.textView.glyphWork.pending {
                self.layoutSubtreeIfNeeded()
                self.textView.scheduleReadyInput()
            }
        }
        clipView.onBoundsChange = { [weak self] in
            self?.handleScrolled()
        }

        // Native NSTextView paints an opaque system background by default;
        // keep row tints, word emphasis and deleted text visible below it.
        textView.drawsBackground = false
        textView.isEditable = mode == .edit
        textView.isSelectable = true
        textView.highlightSelectedLine = false
        textView.showsLineNumbers = false
        textView.configureWrapping(textView.wrapsAtViewport, viewportWidth: scrollView.contentView.bounds.width)
        underlay.textView = textView
        underlay.clipView = scrollView.contentView
        foldOverlay.textView = textView
        foldOverlay.clipView = scrollView.contentView
        gutter.textView = textView
        gutter.clipView = scrollView.contentView

        textView.handleCollapsedClick = { [weak self] point in
            self?.expandCollapsedRow(atDocumentY: point.y) ?? false
        }
        textView.isOverFold = { [weak gutter] point in
            gutter?.isOverFold(windowPoint: point) == true
        }
        gutter.onExpandRun = { [weak self] fold in
            self?.activateFold(fold)
        }

        addSubview(underlay)
        addSubview(gutter)
        textView.overviewRuler = NativeEditorOverviewRuler(editor: textView) { [weak self] height in
            self?.overviewMarks(height: height) ?? []
        }
        addSubview(scrollView)
        // The clipped document layer covers source glyphs, not native scrollers.
        clipView.addSubview(foldOverlay, positioned: .above, relativeTo: textView)
        foldOverlay.frame = clipView.bounds
        foldOverlay.autoresizingMask = [.width, .height]

    }

    private struct HunkActions {
        let snapshotID: UUID
        let displayID: UUID
        let actions: [GitDiffHunk.Action]
        let hunks: [GitDiffHunk]
        let splitBaselineRows: [DiffRow]?
        let perform: (GitDiffHunk.Action, GitDiffHunk) -> Void

        func index(containing line: Int, old: Bool = false, filler: Bool = false) -> Int? {
            var lower = 0, upper = hunks.count
            while lower < upper {
                let middle = (lower + upper) / 2
                let range = old ? hunks[middle].old : hunks[middle].new
                if range.upperBound < line || (range.upperBound == line && !filler) { lower = middle + 1 }
                else { upper = middle }
            }
            guard hunks.indices.contains(lower) else { return nil }
            let hunk = hunks[lower]
            if filler {
                return hunk.new.upperBound == line && hunk.old.count > hunk.new.count ? lower : nil
            }
            return (old ? hunk.old : hunk.new).contains(line) ? lower : nil
        }
    }

    private struct HunkGeometry {
        var rows: [(index: Int, frame: CGRect)] = []
        var frames: [Int: CGRect] = [:]
        var separators: [CGRect] = []
        var sourceRows: Set<Int> = []

        mutating func add(_ frame: CGRect, for index: Int) {
            rows.append((index, frame))
            frames[index] = frames[index]?.union(frame) ?? frame
        }

        func index(atY y: CGFloat) -> Int? {
            rows.first { $0.frame.minY <= y && y < $0.frame.maxY }?.index
        }
    }

    private struct HunkMenuCommand {
        let snapshotID: UUID
        let displayID: UUID
        let hunk: GitDiffHunk
        let action: GitDiffHunk.Action
    }

    private var hunkActions: HunkActions?
    private var hunkTracking: NSTrackingArea?
    private var hunkPointer: CGPoint?
    private var hunkGeometry: HunkGeometry? {
        didSet { hunkCaretFrame = nil }
    }
    private var hunkCaretFrame: (offset: Int, frame: CGRect)?
    private var hunkStrips: [Int: DiffHunkControlsStrip] = [:]
    private var isUpdatingHunkStrips = false

    func setHunkActions(snapshotID: UUID, displayID: UUID, actions: [GitDiffHunk.Action], hunks: [GitDiffHunk],
                        splitBaselineRows: [DiffRow]?, perform: @escaping (GitDiffHunk.Action, GitDiffHunk) -> Void) {
        let changed = hunkActions?.snapshotID != snapshotID || hunkActions?.displayID != displayID
        if changed {
            hunkGeometry = nil
            hideHunkControls()
        }
        hunkActions = .init(snapshotID: snapshotID, displayID: displayID, actions: actions, hunks: hunks,
                            splitBaselineRows: splitBaselineRows, perform: perform)
        if hunkTracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                            .mouseEnteredAndExited, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hunkTracking = area
            textView.hunkMenuItems = { [weak self] event in self?.hunkCommandItems(for: event) ?? [] }
            textView.hunkActionCursor = { [weak self] point in self?.hunkCursor(at: point) }
            NotificationCenter.default.addObserver(self, selector: #selector(updateHunkForSelection),
                                                   name: NSTextView.didChangeSelectionNotification, object: textView)
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(hunkWindowKeyChanged(_:)),
                                                       name: name, object: nil)
            }
        }
        if changed { updateHunkControls() }
    }

    func clearHunkActions() {
        guard let hunkTracking else { return }
        removeTrackingArea(hunkTracking)
        self.hunkTracking = nil
        NotificationCenter.default.removeObserver(self, name: NSTextView.didChangeSelectionNotification,
                                                  object: textView)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: nil)
        }
        textView.hunkMenuItems = nil
        textView.hunkActionCursor = nil
        hunkActions = nil
        hunkPointer = nil
        hunkGeometry = nil
        hideHunkControls()
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseMoved(with event: NSEvent) {
        guard hunkActions != nil else { return }
        hunkPointer = event.locationInWindow
        updateHunkControls()
        hunkCursor(at: event.locationInWindow)?.set()
    }

    private func hunkCursor(at point: CGPoint) -> NSCursor? {
        hunkStrips.values.lazy.compactMap { $0.actionCursor(at: point) }.first
    }

    override func mouseExited(with event: NSEvent) {
        hunkPointer = nil
        updateHunkControls()
    }

    @objc private func updateHunkForSelection() { updateHunkControls() }

    @objc private func hunkWindowKeyChanged(_ notification: Notification) {
        guard let owner = notification.object as? NSWindow, owner === window else { return }
        if !owner.isKeyWindow { hunkPointer = nil }
        updateHunkControls()
    }

    private func hunkIndex(forRow row: Int, actions: HunkActions) -> Int? {
        if mode == .edit { return actions.index(containing: row) }
        guard decorations.rows.indices.contains(row) else { return nil }
        let metadata = decorations.rows[row]
        if metadata.kind == .added, let line = metadata.newLine { return actions.index(containing: line - 1) }
        if metadata.kind == .removed, let line = metadata.oldLine { return actions.index(containing: line - 1, old: true) }
        if metadata.kind == .filler, let left = actions.splitBaselineRows, left.indices.contains(row),
           left[row].kind == .removed, let line = left[row].oldLine {
            return actions.index(containing: line - 1, old: true)
        }
        return nil
    }

    private func visibleHunkGeometry(_ actions: HunkActions) -> HunkGeometry {
        if let hunkGeometry { return hunkGeometry }
        let clip = scrollView.contentView
        let viewport = convert(clip.bounds, from: clip)
        let nativeRows = DiffRowGeometry.visibleRows(textView: textView, decorations: decorations)
        var geometry = HunkGeometry()
        func fullWidth(_ frame: CGRect) -> CGRect {
            CGRect(x: viewport.minX, y: frame.minY, width: viewport.width, height: frame.height)
        }
        for row in nativeRows {
            let frame = fullWidth(convert(row.frame, from: textView))
            guard frame.intersects(viewport) else { continue }
            if decorations.rows.indices.contains(row.index), decorations.rows[row.index].kind == .collapsed {
                geometry.separators.append(frame)
                continue
            }
            geometry.sourceRows.insert(row.index)
            if let index = hunkIndex(forRow: row.index, actions: actions) {
                geometry.add(frame, for: index)
            }
        }
        for ghost in DiffGhostGeometry.visibleBlocks(textView: textView, clipView: clip, decorations: decorations) {
            let block = ghost.block
            let index = block.kind == .filler
                ? actions.index(containing: block.anchorLine, filler: true)
                : actions.index(containing: block.firstOldLine - 1, old: true)
            guard let index else { continue }
            for line in ghost.visibleLines(in: CGRect(origin: .zero, size: clip.bounds.size)) {
                let frame = ghost.frame(at: line, width: clip.bounds.width)
                    .offsetBy(dx: clip.bounds.minX, dy: clip.bounds.minY)
                geometry.add(fullWidth(convert(frame, from: clip)), for: index)
            }
        }
        hunkGeometry = geometry
        return geometry
    }

    func updateHunkControls(caretIsFocused: Bool? = nil) {
        guard !isUpdatingHunkStrips else { return }
        guard let actions = hunkActions, let window, window.isKeyWindow,
              !isHiddenOrHasHiddenAncestor else { hideHunkControls(); return }
        let ownsCaret = caretIsFocused ?? (window.firstResponder === textView)
        guard ownsCaret || hunkPointer != nil else { hideHunkControls(); return }
        isUpdatingHunkStrips = true
        defer { isUpdatingHunkStrips = false }

        let clip = scrollView.contentView
        let viewport = convert(clip.bounds, from: clip)
        let geometry = visibleHunkGeometry(actions)
        var active: [Int] = []
        if let pointer = hunkPointer {
            let point = convert(pointer, from: nil)
            let strip = hunkStrips.first { $0.value.frame.contains(point) }?.key
            if viewport.contains(point) || gutter.frame.contains(point),
               let index = strip ?? geometry.index(atY: point.y) {
                active.append(index)
            }
        }

        var caret: CGRect?
        if ownsCaret {
            let offset = textView.selectedRange().location
            let row = mode == .edit ? textView.liveGitLine(atUTF16: offset)
                : decorations.rowIndex(forUTF16Offset: offset)
            if let row, geometry.sourceRows.contains(row) {
                if let index = hunkIndex(forRow: row, actions: actions), !active.contains(index) {
                    active.append(index)
                }
                if !active.isEmpty {
                    if let cached = hunkCaretFrame, cached.offset == offset {
                        caret = cached.frame
                    } else {
                        let screenRect = textView.firstRect(forCharacterRange: NSRange(location: offset, length: 0),
                                                           actualRange: nil)
                        if screenRect.height > 0 {
                            let frame = convert(window.convertFromScreen(screenRect), from: nil).insetBy(dx: -2, dy: 0)
                            hunkCaretFrame = (offset, frame)
                            caret = frame
                        }
                    }
                }
            }
        }

        var displayed: [Int: DiffHunkControlsStrip] = [:]
        let lineHeight = rowHeight > 0 ? rowHeight : DiffTypography.lineHeight(for: textView.font ?? TerminalFont.editor())
        for index in active {
            guard let hunkFrame = geometry.frames[index] else { continue }
            let strip: DiffHunkControlsStrip
            if let existing = hunkStrips[index], existing.rowHeight == lineHeight {
                strip = existing
            } else {
                strip = DiffHunkControlsStrip(actions: actions.actions, lineHeight: lineHeight) { [weak self] action in
                    guard let current = self?.hunkActions, current.snapshotID == actions.snapshotID,
                          current.displayID == actions.displayID else { return }
                    current.perform(action, actions.hunks[index])
                }
            }
            let others = geometry.frames.compactMap { $0.key == index ? nil : $0.value }
            let occupied = geometry.separators + others + displayed.values.map(\.frame)
            guard let placement = DiffHunkControlsPlacement.resolve(
                hunk: hunkFrame, viewport: viewport, size: CGSize(width: strip.contentWidth, height: lineHeight),
                occupied: occupied, caret: caret
            ) else { continue }
            if strip.superview == nil {
                addSubview(strip, positioned: .above, relativeTo: textView.overviewRuler)
                strip.applyPalette()
            }
            strip.attachment = placement.attachment
            if strip.frame != placement.frame { strip.frame = placement.frame }
            displayed[index] = strip
        }
        for (index, strip) in hunkStrips where displayed[index] !== strip { strip.removeFromSuperview() }
        hunkStrips = displayed
    }

    private func hideHunkControls() {
        for strip in hunkStrips.values { strip.removeFromSuperview() }
        hunkStrips.removeAll()
    }

    private func hunkCommandItems(for event: NSEvent) -> [NSMenuItem] {
        guard let actions = hunkActions else { return [] }
        let y = convert(event.locationInWindow, from: nil).y
        guard let index = visibleHunkGeometry(actions).index(atY: y) else { return [] }
        return actions.actions.map { action in
            let item = NSMenuItem(title: action.title, action: #selector(selectHunkCommand(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = HunkMenuCommand(snapshotID: actions.snapshotID, displayID: actions.displayID,
                                                     hunk: actions.hunks[index], action: action)
            return item
        }
    }

    @objc private func selectHunkCommand(_ sender: NSMenuItem) {
        guard let actions = hunkActions, let command = sender.representedObject as? HunkMenuCommand,
              actions.snapshotID == command.snapshotID, actions.displayID == command.displayID else { return }
        actions.perform(command.action, command.hunk)
    }

    private var typesettingStatus: NSTextField?
    private func updateTypesettingStatus() {
        if textView.glyphWork.pending {
            if typesettingStatus == nil {
                let status = NSTextField(labelWithString: String(localized: "Preparing text layout…", table: "Git"))
                status.textColor = .secondaryLabelColor
                status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                status.setAccessibilityIdentifier("bailey.diff.preparing")
                status.sizeToFit()
                status.frame.origin = CGPoint(x: gutterWidth + 12, y: 6)
                addSubview(status, positioned: .above, relativeTo: nil)
                typesettingStatus = status
            }
        } else {
            typesettingStatus?.removeFromSuperview()
            typesettingStatus = nil
        }
    }

    /// Repaint viewport decorations and synchronize both axes in split mode.
    private func handleScrolled() {
        let viewport = scrollView.contentView.bounds
        if !isRefreshingViewport && !needsCompleteDocumentLayout
            && lastViewportBounds != viewport {
            isRefreshingViewport = true
            let previousY = lastViewportBounds?.minY ?? 0
            if viewport.height > 0 && abs(viewport.minY - previousY) > viewport.height {
                materializeNativeViewport(at: viewport.minY)
            }
            lastViewportBounds = viewport
            if !isSyncingScroll {
                scrollView.reflectScrolledClipView(scrollView.contentView)
                textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
            }
            lastViewportBounds = scrollView.contentView.bounds
            hunkGeometry = nil
            isRefreshingViewport = false
            updateHunkControls()
        }
        if foldOverlay.frame != viewport { foldOverlay.frame = viewport }
        underlay.needsDisplay = true
        gutter.needsDisplay = true
        foldOverlay.needsDisplay = true
        textView.overviewRuler?.needsDisplay = true
        if !isSyncingScroll {
            onScroll?(scrollView.contentView.bounds.origin)
        }
        onSyntaxViewportChange?()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        guard scrollView.documentView === textView else { return }
        gutter.frame = CGRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        let contentFrame = CGRect(
            x: gutterWidth, y: 0,
            width: max(0, bounds.width - gutterWidth), height: bounds.height
        )
        scrollView.frame = contentFrame
        let viewportWidth = scrollView.contentView.bounds.width
        measureGhostWidths()
        textView.configureWrapping(textView.wrapsAtViewport, viewportWidth: viewportWidth)
        measureGhostRows()
        if viewportWidth > 0 {
            // Show All can keep the same native wrap width as the viewport resizes.
            let wrappedWidth = textView.wrapsLines ? textView.textContainer?.size.width : nil
            if wrappedWidth != lastWrappedContainerWidth {
                lastWrappedContainerWidth = wrappedWidth
                invalidateDocumentLayout()
            }
        }
        if needsCompleteDocumentLayout, bounds.width > 0, bounds.height > 0 {
            needsCompleteDocumentLayout = false
            let fixedLF = rowHeight > 0 && !textView.wrapsLines
                && !textView.hasNativeNonLFSeparators
                && (mode != .review || !decorations.rows.isEmpty)
            let fixedNative = usesNativeParagraphFixedLayout
            let sparseWrapped = usesSparseWrappedLayout
            textView.setFixedLayoutRowHeight(fixedLF || fixedNative || sparseWrapped ? rowHeight : nil)
            if sparseWrapped {
                rebuildSparseWrappedLayout()
            } else if !fixedLF && !fixedNative {
                let layout = textView.nativeLayoutManager
                layout.ensureLayout(for: layout.documentRange)
                measuredDocumentHeight = ceil(layout.usageBoundsForTextContainer.maxY)
            }
            rebuildNativeProjectedExpansion()
            applyContentHeightOverride()
        }
        if let target = pendingReviewScroll, !isHidden, bounds.width > 0, bounds.height > 0 {
            pendingReviewScroll = nil
            switch target {
            case .offset(let y):
                setVerticalScrollOffset(y)
            case .row(let index):
                setVerticalScrollOffset(documentY(forRow: index))
            case .anchor(let old, let new, let viewportY):
                if let index = decorations.rows.firstIndex(where: {
                    $0.oldLine == old && $0.newLine == new
                }) {
                    // A replaced TextKit document may preserve the clip Y
                    // while its target paragraph has no realized glyph lines.
                    materializeSourceRow(index)
                    setVerticalScrollOffset(max(0, documentY(forRow: index) - viewportY))
                    textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
                } else {
                    setVerticalScrollOffset(0)
                }
            }
        }
        underlay.frame = contentFrame
        foldOverlay.frame = scrollView.contentView.bounds
        // A document swap can shrink past the previous viewport origin.
        // NSClipView does not necessarily re-constrain that old origin when
        // NSTextView changes its frame during the same layout pass.
        scrollView.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        var constrained = clip.constrainBoundsRect(clip.bounds).origin
        if mode == .review, let height = textView.overrideContentHeight,
           height <= clip.bounds.height {
            // A compact diff fits entirely in the viewport. Previous deep
            // scroll coordinates have no matching content after the swap.
            constrained.y = 0
        }
        setScrollOffset(constrained)
        textView.restorePreparedReveal()
        textView.scheduleReadyInput()
        // Row rects span the current width; a resize must repaint them.
        underlay.needsDisplay = true
        gutter.needsDisplay = true
        foldOverlay.needsDisplay = true
        hunkGeometry = nil
        updateHunkControls()
        onSyntaxViewportChange?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidatePaletteDrawing()
    }

    /// The palette can change without a different NSAppearance or row projection.
    func invalidatePaletteDrawing() {
        for strip in hunkStrips.values { strip.applyPalette() }
        underlay.needsDisplay = true
        gutter.needsDisplay = true
        foldOverlay.needsDisplay = true
        textView.overviewRuler?.needsDisplay = true
    }

    /// Follow a sibling pane without echoing scroll events back to it.
    func setScrollOffset(_ origin: NSPoint) {
        let clipView = scrollView.contentView
        let constrained = clipView.constrainBoundsRect(NSRect(origin: origin, size: clipView.bounds.size)).origin
        let current = clipView.bounds.origin
        guard abs(current.x - constrained.x) > 0.01 || abs(current.y - constrained.y) > 0.01 else { return }
        isSyncingScroll = true
        defer { isSyncingScroll = false }
        clipView.scroll(to: constrained)
        scrollView.reflectScrolledClipView(clipView)
        textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
    }

    func setVerticalScrollOffset(_ y: CGFloat) {
        let current = scrollView.contentView.bounds.origin
        setScrollOffset(NSPoint(x: current.x, y: y))
    }

    var scrollOffset: NSPoint { scrollView.contentView.bounds.origin }

    private var indexedRowCount: Int {
        mode == .revision ? textView.liveGitSourceLineCount ?? 0 : decorations.rows.count
    }

    private func sourceOffset(forRow row: Int) -> Int? {
        if mode == .review {
            return decorations.lineStartOffsets.indices.contains(row) ? decorations.lineStartOffsets[row] : nil
        }
        return textView.liveGitOffset(forLine: row)
    }

    private func overviewY(forRow row: Int) -> CGFloat {
        guard rowHeight > 0 else { return 0 }
        if row >= indexedRowCount {
            return textView.overrideContentHeight ?? CGFloat(displayRow(forSourceRow: row)) * rowHeight
        }
        if let offset = sourceOffset(forRow: row) {
            return CGFloat(fixedFragmentRow(atUTF16: offset)) * rowHeight + textView.textContainerInset.height
        }
        return CGFloat(displayRow(forSourceRow: row)) * rowHeight
    }


    private func overviewY(forWrapped paragraph: WrappedExtra) -> CGFloat {
        CGFloat(fixedFragmentRow(atUTF16: paragraph.range.location)) * rowHeight
            + textView.textContainerInset.height
    }

    private func overviewWrappedY(atUTF16 offset: Int) -> CGFloat? {
        var low = 0, high = wrappedExtras.count
        while low < high {
            let middle = (low + high) / 2
            if wrappedExtras[middle].range.location <= offset { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let paragraph = wrappedExtras[low - 1]
        guard NSLocationInRange(offset, paragraph.range), !paragraph.lines.isEmpty else { return nil }
        low = 0
        high = paragraph.lines.count
        while low < high {
            let middle = (low + high) / 2
            if paragraph.lines[middle].start <= offset { low = middle + 1 } else { high = middle }
        }
        return overviewY(forWrapped: paragraph) + paragraph.lines[max(0, low - 1)].y
    }

    private func overviewWrappedOffset(atY y: CGFloat, includingNextRow: Bool) -> Int? {
        var low = 0, high = wrappedExtras.count
        while low < high {
            let middle = (low + high) / 2
            if overviewY(forWrapped: wrappedExtras[middle]) <= y { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return nil }
        let paragraph = wrappedExtras[low - 1]
        let localY = y - overviewY(forWrapped: paragraph)
        guard let last = paragraph.lines.last, localY < last.y + rowHeight else { return nil }
        low = 0
        high = paragraph.lines.count
        while low < high {
            let middle = (low + high) / 2
            if paragraph.lines[middle].y <= localY { low = middle + 1 } else { high = middle }
        }
        let row = max(0, low - 1) + (includingNextRow ? 1 : 0)
        return row < paragraph.lines.count ? paragraph.lines[row].start : NSMaxRange(paragraph.range)
    }

    private func overviewOffset(atY y: CGFloat, includingNextRow: Bool = false) -> Int {
        if let offset = overviewWrappedOffset(atY: y, includingNextRow: includingNextRow) { return offset }
        var lower = 0, upper = indexedRowCount
        while lower < upper {
            let middle = (lower + upper) / 2
            if overviewY(forRow: middle) <= y { lower = middle + 1 } else { upper = middle }
        }
        let row = max(0, lower - 1) + (includingNextRow ? 1 : 0)
        guard row < indexedRowCount else { return textView.textStorage?.length ?? 0 }
        return sourceOffset(forRow: row) ?? 0
    }

    private func overviewMarks(height: CGFloat) -> [EditorOverviewMark] {
        func marks(_ rows: IndexSet, kind: EditorOverviewMark.Kind) -> [EditorOverviewMark] {
            rows.rangeView.map { range in
                let start = overviewY(forRow: range.lowerBound)
                return EditorOverviewMark(start: start, end: max(start + rowHeight, overviewY(forRow: range.upperBound)),
                                          kind: kind)
            }
        }
        var result = marks(decorations.addedRows, kind: .added) + marks(decorations.removedRows, kind: .removed)
        if mode == .edit {
            for ghost in decorations.positionedGhosts where ghost.block.kind == .removed {
                let start = ghostStartY(for: ghost)
                result.append(.init(start: max(0, start),
                                    end: start + ghostHeight(ghost), kind: .removed))
            }
        }
        return result + EditorOverviewGeometry.searchMarks(
            find: textView.findOwner, railHeight: height, documentHeight: max(1, textView.frame.height),
            contentBottom: overviewY(forRow: indexedRowCount), length: textView.textStorage?.length ?? 0,
            lineHeight: rowHeight, offsets: { firstY, lastY in
                let first = overviewOffset(atY: firstY)
                let last = overviewOffset(atY: lastY, includingNextRow: true)
                return first..<max(first, last)
            }, lineY: { offset in
                if let wrapped = overviewWrappedY(atUTF16: offset) { return wrapped }
                let row = mode == .review
                    ? decorations.rowIndex(forUTF16Offset: offset)
                    : textView.liveGitLine(atUTF16: offset)
                return row.map(overviewY(forRow:)) ?? 0
            }
        )
    }

    /// The fixed row height from the last applied paragraph style, for
    /// layout-independent scroll math.
    private var rowHeight: CGFloat = 0
    /// Review documents have a known row count; with the pinned line height
    /// that fixes the exact content height, so both split sides agree on
    /// their scroll range instead of trusting TextKit2's estimates (which
    /// undershoot runs of empty filler lines). Nil for the live edit buffer.
    private var fixedRowCount: Int?

    func setFixedRowCount(_ rows: Int?) {
        fixedRowCount = rows
        applyContentHeightOverride()
    }

    /// Marks the coming document swap as a fold expansion and reports it.
    private func activateFold(_ info: DiffCollapsedRun) {
        pendingExpansionSwap = true
        onExpandCollapsedRun?(info)
    }

    /// Swaps in a review document while keeping the reading position.
    ///
    /// Fold expansion inserts rows at the clicked separator, which is on
    /// screen — every row above the viewport keeps its index — so keeping the
    /// raw scroll offset leaves the content above the separator untouched
    /// while the revealed lines flow in at the click point (how GitHub and
    /// diffs.com behave). Other swaps (reloads, font/theme rebuilds) may
    /// change content anywhere, so they re-anchor to the first visible row
    /// carrying file line numbers instead.
    func setReviewDocument(_ text: NSAttributedString, decorations newDecorations: DiffDecorations) {
        let isExpansionSwap = pendingExpansionSwap
        pendingExpansionSwap = false
        guard let storage = textView.textStorage else { return }
        let changed = NativeCodeTextView.changedTextRanges(
            from: storage.string as NSString, to: text.string as NSString
        )
        let contentChanged = changed != nil
        if isExpansionSwap {
            pendingReviewScroll = .offset(scrollOffset.y)
        } else if contentChanged {
            rememberReviewAnchor()
        }
        if contentChanged { invalidateDocumentLayout() }
        defer {
            if contentChanged && !isExpansionSwap {
                let y = scrollView.contentView.bounds.origin.y
                setScrollOffset(NSPoint(x: 0, y: y))
            }
        }

        // The left projection is rebuilt after live edits. Preserve its TextKit
        // document and replace only the changed characters or attributes.
        if contentChanged || !storage.isEqual(to: text) {
            storage.beginEditing()
            if let changed {
                storage.replaceCharacters(
                    in: changed.old, with: text.attributedSubstring(from: changed.new)
                )
            }
            var offset = 0
            while offset < text.length {
                var existingRange = NSRange()
                var desiredRange = NSRange()
                let existing = storage.attributes(at: offset, effectiveRange: &existingRange)
                let desired = text.attributes(at: offset, effectiveRange: &desiredRange)
                let end = min(NSMaxRange(existingRange), NSMaxRange(desiredRange))
                if !NSDictionary(dictionary: existing).isEqual(to: desired) {
                    storage.setAttributes(desired, range: NSRange(location: offset, length: end - offset))
                }
                offset = end
            }
            storage.endEditing()
        }
        if contentChanged {
            textView.configureWrapping(textView.wrapsAtViewport, viewportWidth: scrollView.contentView.bounds.width)
        }
        decorations = newDecorations
        // The shared native line index already owns paragraph separator kinds.
        setFixedRowCount(textView.wrapsLines || textView.hasNativeNonLFSeparators
            ? nil : newDecorations.rows.count)

        // The actual row positions are available after the next complete
        // layout; restoration there avoids anchoring to estimated TextKit Y.
    }

    /// Expands the collapsed run whose separator row contains `documentY`
    /// (text-view coordinates); returns whether one was hit.
    private func expandCollapsedRow(atDocumentY documentY: CGFloat) -> Bool {
        guard let row = DiffRowGeometry.visibleRows(textView: textView, decorations: decorations)
            .first(where: { documentY >= $0.frame.minY && documentY < $0.frame.maxY }),
            row.index < decorations.rows.count,
            let info = decorations.rows[row.index].collapsed
        else { return false }
        activateFold(info)
        return true
    }

    private func applyContentHeightOverride() {
        var height = fixedRowCount.map { CGFloat($0) * rowHeight }
        if usesNativeParagraphFixedLayout || usesSparseWrappedLayout
            || usesPlainSourceFixedLayout {
            let length = textView.textStorage?.length ?? 0
            let ghostRows = mode == .edit ? decorations.ghostsByAnchor.values.reduce(0) {
                $0 + $1.lineCount
            } : 0
            height = needsCompleteDocumentLayout && usesSparseWrappedLayout
                ? nativeContentHeight
                : CGFloat(textView.lineNumber(atUTF16Offset: length)
                    - textView.totalHiddenNativeParagraphs + ghostRows
                    + (wrappedExtras.last?.prefix ?? 0)) * rowHeight
        } else if textView.wrapsLines || textView.hasNativeNonLFSeparators
            || (mode == .edit && decorations.rows.isEmpty) {
            height = measuredDocumentHeight
        } else if mode == .edit {
            let empty = textView.nativeContentManager.documentRange.isEmpty
            if empty, let ghosts = decorations.ghostsByAnchor[decorations.rows.count] {
                height = CGFloat(ghosts.lineCount + 1) * rowHeight
            } else if !empty, !textView.wrapsLines, !textView.hasNativeNonLFSeparators,
                      max(1, textView.liveGitSourceLineCount ?? 0) == decorations.rows.count {
                let hidden = textView.editingFolds.reduce(0) {
                    $0 + max(0, $1.range.count - 1)
                }
                let removed = decorations.ghostsByAnchor.values.reduce(0) {
                    $0 + $1.lineCount
                }
                height = CGFloat(max(1, decorations.rows.count - hidden) + removed) * rowHeight
            } else {
                height = nil
            }
        }
        nativeContentHeight = height
        height = projectedContentHeight
        if let alignedContentHeight { height = max(height ?? 0, alignedContentHeight) }
        if textView.overrideContentHeight != height {
            textView.overrideContentHeight = height
            textView.needsLayout = true
        }
    }

    /// Guarded assignments: the font/color/paragraph-style setters restyle the
    /// whole document, and this runs on every re-render (each keystroke while
    /// editing).
    func applyTypography(font: NSFont, paragraphStyle: NSParagraphStyle, textColor: NSColor,
                         longLineDisplayWidth: LongLineDisplayWidth = .standard, wrapLines: Bool = false) {
        let previousFont = textView.font
        let previousWidth = textView.longLineDisplayWidth
        let wasWrapping = textView.wrapsLines
        let viewportWrapChanged = textView.wrapsAtViewport != wrapLines
        if previousFont != font || previousWidth != longLineDisplayWidth || viewportWrapChanged {
            rememberReviewAnchor()
        }
        if textView.font != font {
            textView.font = font
        }
        if (textView.wrapsAtViewport || previousWidth == .showAll),
           !wrapLines && longLineDisplayWidth != .showAll {
            textView.glyphWork.retire(resumeNative: true)
            updateTypesettingStatus()
        }
        textView.longLineDisplayWidth = longLineDisplayWidth
        textView.configureWrapping(wrapLines, viewportWidth: scrollView.contentView.bounds.width)
        let geometryChanged = previousFont != font || previousWidth != longLineDisplayWidth
            || viewportWrapChanged || wasWrapping != textView.wrapsLines
        if geometryChanged { invalidateDocumentLayout() }
        let effectiveStyle: NSParagraphStyle
        if textView.truncatesLongLines {
            let style = paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
            style.lineBreakMode = .byTruncatingTail
            effectiveStyle = style
        } else {
            effectiveStyle = paragraphStyle
        }
        let paragraphChanged = textView.defaultParagraphStyle?.isEqual(effectiveStyle) != true
        if paragraphChanged {
            textView.defaultParagraphStyle = effectiveStyle
            textView.typingAttributes[.paragraphStyle] = effectiveStyle
            // A review's row style is uniform. Restyle only the paragraph
            // attribute, leaving already-published syntax ink untouched.
            if mode == .review, let storage = textView.textStorage, storage.length > 0 {
                storage.addAttribute(.paragraphStyle, value: effectiveStyle,
                                     range: NSRange(location: 0, length: storage.length))
            }
        }
        let inkChanged: Bool
        if mode != .edit {
            inkChanged = textView.setSourceBaseForeground(textColor)
        } else {
            inkChanged = textView.textColor != textColor
            if inkChanged { textView.textColor = textColor }
        }
        if gutter.font != font {
            gutter.font = font
        }
        let labelFont = NSFont(
            descriptor: font.fontDescriptor, size: max(8, font.pointSize - 1.5)
        ) ?? font
        if foldOverlay.labelFont != labelFont {
            foldOverlay.labelFont = labelFont
        }
        if (geometryChanged || paragraphChanged || inkChanged), (textView.findOwner?.total ?? 0) > 0 {
            textView.refreshFindMarks()
        }
        let oldRowHeight = rowHeight
        rowHeight = paragraphStyle.maximumLineHeight
        // Keep one fragment geometry from the first source load through later
        // projections. TextKit can retain fragments created before pane layout.
        textView.setFixedLayoutRowHeight(rowHeight)
        if mode == .edit {
            let typographyChanged = previousFont != font || abs(oldRowHeight - rowHeight) > 0.5
            if typographyChanged || wasWrapping != textView.wrapsLines {
                applyGhostSpacing()
            }
        }
        if mode == .review, !decorations.rows.isEmpty {
            fixedRowCount = textView.wrapsLines || textView.hasNativeNonLFSeparators
                ? nil : decorations.rows.count
        }
        applyContentHeightOverride()
    }

    /// A reading anchor only exists in the already realized viewport.
    var firstVisibleRowIndex: Int? {
        DiffRowGeometry.visibleRows(textView: textView, decorations: decorations, layoutIfNeeded: false)
            .first(where: { $0.frame.maxY > scrollView.contentView.bounds.minY + 1 })?
            .index
    }

    /// The same native row geometry is used for explicit navigation and for
    /// keeping a stable reading anchor when a review document is replaced.
    /// Materialize the owning source paragraph before a cold scrollbar jump;
    /// TextKit's estimated folded positions cannot locate it by Y alone.
    private func materializeNativeViewport(at y: CGFloat) {
        guard rowHeight > 0, textView.nativeLayoutManager.delegate != nil else { return }
        // A live comparison may temporarily describe an earlier edit.
        if mode == .edit {
            guard let liveCount = textView.liveGitSourceLineCount,
                  max(1, liveCount) == decorations.rows.count else { return }
        }
        let rowCount = indexedRowCount
        guard rowCount > 0 else { return }
        // Materialize the row containing the clip's leading edge, including
        // a wrapped paragraph taller than the viewport or its alignment gap.
        var low = 0
        var high = rowCount
        while low < high {
            let mid = (low + high) / 2
            if documentY(forRow: mid) <= y { low = mid + 1 }
            else { high = mid }
        }
        materializeSourceRow(max(0, low - 1))
    }

    private func materializeSourceRow(_ row: Int) {
        guard let offset = sourceOffset(forRow: row), let storage = textView.textStorage else { return }
        let range = textView.wrapsLines
            ? storage.mutableString.paragraphRange(for: NSRange(location: offset, length: 0))
            : NSRange(location: offset, length: 1)
        guard let target = NSTextRange(range, in: textView.nativeContentManager) else { return }
        textView.nativeLayoutManager.ensureLayout(for: target)
    }

    private func ghostHeight(_ ghost: DiffDecorations.PositionedGhost) -> CGFloat {
        let start = ghost.visibleStartRow
        return CGFloat(textView.virtualRowExpansion.count(in: start..<(start + ghost.block.lineCount))) * rowHeight
    }

    private func ghostStartY(for ghost: DiffDecorations.PositionedGhost) -> CGFloat {
        let row = ghost.visibleStartRow
        return CGFloat(row + nativeProjectedExpansion.before(row)
                       + textView.virtualRowExpansion.before(row)) * rowHeight
    }

    private func documentY(forRow rowIndex: Int) -> CGFloat {
        if usesNativeParagraphFixedLayout || usesSparseWrappedLayout {
            if let offset = sourceOffset(forRow: rowIndex) {
                return CGFloat(fixedFragmentRow(atUTF16: offset)) * rowHeight
                    + textView.textContainerInset.height
            }
        }
        if textView.wrapsLines || textView.hasNativeNonLFSeparators {
            if let offset = sourceOffset(forRow: rowIndex) {
                let content = textView.nativeContentManager
                if let target = NSTextRange(NSRange(location: offset, length: 1),
                                            in: content) {
                    let layout = textView.nativeLayoutManager
                    layout.ensureLayout(for: target)
                    if let fragment = layout.textLayoutFragment(for: target.location) {
                        scrollView.layoutSubtreeIfNeeded()
                        return fragment.layoutFragmentFrame.minY
                            + textView.textContainerInset.height
                    }
                }
            }
        }
        let projected = displayRow(forSourceRow: rowIndex)
        return CGFloat(projected + textView.virtualRowExpansion.before(projected)) * rowHeight
    }

    func scrollToRow(_ rowIndex: Int) {
        if mode == .review, needsCompleteDocumentLayout {
            pendingReviewScroll = .row(rowIndex)
            return
        }
        guard rowIndex > 0, rowHeight > 0 else {
            setVerticalScrollOffset(0)
            return
        }
        if mode != .review, let rowCount = textView.liveGitSourceLineCount, rowIndex < rowCount {
            if textView.nativeLayoutManager.delegate != nil,
               (mode == .revision || max(1, rowCount) == decorations.rows.count) {
                let y = documentY(forRow: rowIndex)
                if mode == .revision {
                    materializeSourceRow(rowIndex)
                } else {
                    materializeNativeViewport(at: y)
                }
                setVerticalScrollOffset(y)
            } else if let offset = textView.liveGitOffset(forLine: rowIndex) {
                textView.scrollRangeToVisible(NSRange(location: offset, length: 1))
            }
            return
        }
        setVerticalScrollOffset(documentY(forRow: rowIndex))
    }
}

import AppKit
import SwiftTreeSitter
import TreeSitterClient

/// Maximum unwrapped display width, in points. Full display wraps exceptionally
/// long lines inside a bounded native TextKit 2 layout instead of hiding text.
enum LongLineDisplayWidth: Int, CaseIterable, Identifiable {
    case compact = 8192
    case standard = 12288
    case expanded = 24576
    case showAll = -1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .compact: String(localized: "8,192 pt", table: "Settings")
        case .standard: String(localized: "12,288 pt (Default)", table: "Settings")
        case .expanded: String(localized: "24,576 pt", table: "Settings")
        case .showAll: String(localized: "Show all (wrap extra-long lines)", table: "Settings")
        }
    }
}

/// A single AppKit text editor backed by TextKit 2. Source and Diff both use it.
/// File editors attach their tab-owned NSTextStorage; Diff retains its own view document.
@MainActor
class NativeCodeTextView: NSTextView {
    static let tabInterval: CGFloat = {
        let stops = NSParagraphStyle.default.tabStops
        return stops.count > 1 ? stops[1].location - stops[0].location : 28
    }()
    weak var findOwner: TextFind?
    var overviewRuler: NativeEditorOverviewRuler?
    private(set) var sourceFolding: NativeSourceFolding?
    private var findMarks: NativeFindMarks?
    private let documentUndoManager: UndoManager

    override var undoManager: UndoManager? { documentUndoManager }
    var nativeContentManager: NSTextContentStorage { textContentStorage! }
    var nativeLayoutManager: NSTextLayoutManager { textLayoutManager! }

    /// AppKit's accessibility setter can replace a read-only NSTextView's
    /// contents when called directly; the source buffer must enforce the same
    /// write boundary for keyboard and accessibility input.
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if !isEditable,
           selector == #selector(setAccessibilityValue(_:))
            || selector == #selector(setAccessibilitySelectedText(_:)) {
            return false
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func setAccessibilityValue(_ accessibilityValue: Any?) {
        guard isEditable else { return }
        super.setAccessibilityValue(accessibilityValue)
    }

    override func setAccessibilitySelectedText(_ accessibilitySelectedText: String?) {
        guard isEditable else { return }
        super.setAccessibilitySelectedText(accessibilitySelectedText)
    }

    override func accessibilityLine(for index: Int) -> Int {
        guard let lines = unwrappedAccessibilityLines, (0...lines.length).contains(index) else {
            return super.accessibilityLine(for: index)
        }
        return lines.row(at: index)
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        guard let lines = unwrappedAccessibilityLines, (0..<lines.lineCount).contains(line) else {
            return super.accessibilityRange(forLine: line)
        }
        let start = lines.offset(atLine: line)
        return NSRange(location: start, length: lines.offset(atLine: line + 1) - start)
    }

    private var unwrappedAccessibilityLines: NativeTextLineIndex? {
        guard !isWrappingLines, !hasFormFeed,
              (type(of: nativeContentManager) == NSTextContentStorage.self
               || type(of: nativeContentManager) == SourceContentStorage.self),
              let lineIndex, lineIndex.length == textStorage?.length else {
            return nil
        }
        return lineIndex
    }

    /// Offscreen file operations cannot rely on the NSTextView responder
    /// chain to record undo. Treat direct NSTextStorage edits as the same
    /// document transaction as interactive typing.
    func appendDocumentText(_ suffix: String) -> Bool {
        guard let length = textStorage?.length else { return false }
        return replaceDocumentText(in: NSRange(location: length, length: 0), with: suffix)
    }

    func replaceDocumentText(in range: NSRange, with replacement: String, undoName: String? = nil) -> Bool {
        guard isEditable, !hasMarkedText(), let storage = textStorage, NSMaxRange(range) <= storage.length else { return false }
        let original = storage.mutableString.substring(with: range)
        guard !original.utf16.elementsEqual(replacement.utf16) else { return true }
        // This command is an independent undo step, not a continuation of typing.
        breakUndoCoalescing()
        while documentUndoManager.groupingLevel > 0 { documentUndoManager.endUndoGrouping() }
        documentUndoManager.beginUndoGrouping()
        replaceDocumentText(in: storage, at: range.location, expecting: original, with: replacement)
        if let undoName { documentUndoManager.setActionName(undoName) }
        documentUndoManager.endUndoGrouping()
        return true
    }

    private func replaceDocumentText(in storage: NSTextStorage, at location: Int,
                                     expecting expected: String, with replacement: String) {
        let range = NSRange(location: location, length: expected.utf16.count)
        guard NSMaxRange(range) <= storage.length,
              storage.attributedSubstring(from: range).string == expected else { return }
        documentUndoManager.registerUndo(withTarget: storage) { [weak self] storage in
            self?.replaceDocumentText(in: storage, at: location,
                                      expecting: replacement, with: expected)
        }
        pendingCharacterReplacement = nil
        storage.replaceCharacters(in: range, with: replacement)
    }

    private let evaluateSyntaxViewport: SyntaxViewportQuery.Evaluation
    private(set) var syntaxCoordinator: SyntaxHighlightCoordinator?
    private var syntaxConfiguration: SyntaxHighlightConfiguration?
    private var syntaxPreparation: (source: SyntaxSourcePreparation, delivery: Task<Void, Never>)?
    private var syntaxGitLFIndex: NativeTextLineIndex?
    private var syntaxSuspended = false
    private var syntaxForegroundIsStale = false
    private var sourceBaseForeground: NSColor?
    private var nativeDocumentRetired = false

    /// Only a true content-owner retirement may detach this TextKit document.
    /// SwiftUI mount/dismantle and Dock reparenting must never call this.
    func retireNativeDocument() {
        guard !nativeDocumentRetired else { return }
        nativeDocumentRetired = true
        cancelSourceWidthPreparation()
        overviewRuler?.removeFromSuperview()
        overviewRuler = nil
        findOwner?.detach(from: self)
        sourceFolding?.retire()
        sourceFolding = nil
        (superview as? NativeCodeClipView)?.removeCaretRowBackdrop(for: self)
        composition = nil
        pendingCharacterReplacement = nil
        isEditable = false
        isSelectable = false
        breakUndoCoalescing()
        allowsUndo = false
        documentUndoManager.removeAllActions()
        suspendSyntaxHighlighting()
        syntaxConfiguration = nil
        if sourceBaseForeground != nil {
            (textContentStorage as? SourceContentStorage)?.beforeProjectionChanges = nil
        }
        delegate = nil
        onCharacterEdit = nil
        for observer in textEditObservers { NotificationCenter.default.removeObserver(observer) }
        textEditObservers.removeAll()
        charactersBeforeAttributeRepair = nil
        // AppKit can retain a detached NSTextView after a tab is closed.
        // Retirement must release the old document bytes now, independently
        // of when the view object itself is eventually deallocated.
        textStorage?.setAttributedString(NSAttributedString(string: ""))
        resetDocumentIndex("")
        documentUndoManager.removeAllActions()
    }

    var overrideContentHeight: CGFloat? {
        didSet {
            if let height = overrideContentHeight, height > 0 {
                updatePinnedContentHeight()
            } else {
                maxSize.height = CGFloat.greatestFiniteMagnitude
                minSize.height = 0
                needsLayout = true
            }
        }
    }

    private func updatePinnedContentHeight() {
        guard let contentHeight = overrideContentHeight, contentHeight > 0 else { return }
        let height = max(contentHeight, enclosingScrollView?.contentView.bounds.height ?? 0)
        if minSize.height != height { minSize.height = height }
        if maxSize.height != height { maxSize.height = height }
        if abs(frame.height - height) > 0.5 {
            setFrameSize(NSSize(width: frame.width, height: height))
        }
    }

    private var syntaxViewportUpdate: Task<Void, Never>?

    /// TextKit's viewport can name the entire source paragraph when only a few
    /// wrapped glyph lines are on screen. Request their real UTF-16 ranges;
    /// a pending or folded line paints nothing and must not trigger text styling.
    func syntaxVisibleRanges() -> IndexSet {
        guard let layout = textLayoutManager, let manager = layout.textContentManager,
              let viewport = layout.textViewportLayoutController.viewportRange else { return [] }
        let source = NSRange(viewport, in: manager)
        let clip = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        guard !clip.isEmpty else { return [] }
        var visible = IndexSet()
        layout.enumerateTextLayoutFragments(in: viewport) { fragment in
            guard fragment.state == .layoutAvailable else { return true }
            let frame = fragment.layoutFragmentFrame
            guard frame.intersects(clip) else { return true }
            let start = manager.offset(from: manager.documentRange.location, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments where line.characterRange.length > 0 {
                let bounds = line.typographicBounds.offsetBy(dx: frame.minX, dy: frame.minY)
                guard bounds.intersects(clip) else { continue }
                let range = NSRange(location: start + line.characterRange.location, length: line.characterRange.length)
                let valid = NSIntersectionRange(range, source)
                if valid.length > 0, let offsets = Range(valid) { visible.insert(integersIn: offsets) }
            }
            return true
        }
        return visible
    }

    /// Read after existing native layout or scroll work settles. Do not force
    /// another layout pass, and don't capture a Files-only clip notification.
    func scheduleSyntaxViewport() {
        guard syntaxViewportUpdate == nil, syntaxCoordinator != nil, window != nil,
              !syntaxSuspended, !isHiddenOrHasHiddenAncestor else { return }
        syntaxViewportUpdate = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.syntaxViewportUpdate = nil
            self.syntaxCoordinator?.updateViewport(self.syntaxVisibleRanges())
        }
    }

    /// NSTextView.textColor can describe the first known token rather than
    /// the applied default. Focus/reselection is not a palette transition.
    @discardableResult
    func setSourceBaseForeground(_ base: NSColor) -> Bool {
        guard sourceBaseForeground != base, let source = textContentStorage as? SourceContentStorage else { return false }
        let first = sourceBaseForeground == nil
        sourceBaseForeground = base
        if first {
            source.beforeProjectionChanges = { [weak self] temporary, backing, projectionChanged in
                MainActor.assumeIsolated {
                    self?.retireSourceForeground(temporary: temporary, backing: backing, changed: projectionChanged)
                }
            }
        }
        textColor = base
        syntaxCoordinator?.invalidatePublishedForeground()
        return true
    }

    private func retireSourceForeground(temporary: IndexSet, backing: IndexSet, changed: IndexSet) {
        guard let storage = textStorage, let base = sourceBaseForeground else { return }
        let retired = SyntaxForegroundRun.retireTemporary(in: temporary, on: nativeLayoutManager,
                                                          currentLength: storage.length)
        SyntaxForegroundRun.apply([], in: backing, to: storage, base: base)
        let invalidated = changed.union(retired)
        if !invalidated.isEmpty { syntaxCoordinator?.invalidatePublishedForeground(in: invalidated) }
    }

    func syntaxTemporaryCoverage(in coverage: IndexSet, source: SourceContentStorage) -> IndexSet {
        coverage.intersection(source.projectedSourceOffsets)
    }

    /// Returns whether backing attributes changed and invalidated native layout.
    @discardableResult
    func updateSyntaxForeground(_ desired: [SyntaxForegroundRun], in coverage: IndexSet) -> Bool {
        guard let base = sourceBaseForeground, let source = textContentStorage as? SourceContentStorage,
              let storage = textStorage else {
            SyntaxForegroundRun.apply(desired, in: coverage, to: nativeLayoutManager)
            return false
        }
        let projected = syntaxTemporaryCoverage(in: coverage, source: source)
        let ordinary = coverage.subtracting(projected)
        var backingChanged = false
        if !ordinary.isEmpty {
            source.updateSyntaxForeground {
                storage.beginEditing()
                defer { storage.endEditing() }
                backingChanged = SyntaxForegroundRun.apply(
                    projected.isEmpty ? desired : SyntaxForegroundRun.clipped(desired, to: ordinary),
                    in: ordinary, to: storage, base: base)
            }
        }
        if !projected.isEmpty {
            SyntaxForegroundRun.apply(ordinary.isEmpty ? desired : SyntaxForegroundRun.clipped(desired, to: projected),
                                      in: projected, to: nativeLayoutManager)
        }
        return backingChanged
    }

    func updateSyntaxHighlighting(for path: String, preparation: SyntaxSourcePreparation? = nil) {
        let language = SyntaxHighlighting.language(for: path)
        var newFolding = false
        if sourceFolding == nil, let source = nativeContentManager as? SourceContentStorage,
           !source.usesOnlyVerifiedTruncation {
            sourceFolding = NativeSourceFolding(editor: self)
            if syntaxSuspended { sourceFolding?.suspend() }
            newFolding = true
            // Reserve the fold lane before first mount, not when ranges arrive.
            updateGutter()
        }
        let offSide = ["py", "pyw", "yaml", "yml"].contains((path as NSString).pathExtension.lowercased())
        let providerChanged = sourceFolding?.configure(language: language, offSide: offSide) == true
        if language != syntaxConfiguration?.language {
            installSyntaxHighlighting(SyntaxHighlighting.configuration(for: path), preparation: preparation)
            // A mounted syntax owner schedules folding once its parser is ready.
            if syntaxCoordinator == nil, syntaxPreparation == nil { sourceFolding?.refresh() }
        } else {
            preparation?.cancel()
            if newFolding || providerChanged { sourceFolding?.refresh() }
        }
    }

    func installSyntaxHighlighting(_ configuration: SyntaxHighlightConfiguration?,
                                   preparation: SyntaxSourcePreparation? = nil) {
        guard !nativeDocumentRetired else {
            preparation?.cancel()
            return
        }
        cancelSyntaxPreparation()
        syntaxCoordinator?.deactivate()
        syntaxCoordinator = nil
        syntaxGitLFIndex = nil
        syntaxForegroundIsStale = syntaxForegroundIsStale || syntaxConfiguration != nil
        syntaxConfiguration = configuration
        if syntaxSuspended { preparation?.cancel() }
        else { resumeSyntaxHighlighting(preparation: preparation) }
    }

    private func cancelSyntaxPreparation() {
        syntaxPreparation?.source.cancel()
        syntaxPreparation?.delivery.cancel()
        syntaxPreparation = nil
    }

    private func suspendSyntaxHighlighting() {
        sourceFolding?.suspend()
        syntaxSuspended = true
        syntaxViewportUpdate?.cancel()
        syntaxViewportUpdate = nil
        cancelSyntaxPreparation()
        syntaxCoordinator?.deactivate()
        syntaxCoordinator = nil
        syntaxGitLFIndex = nil
    }

    private func resumeSyntaxHighlighting(preparation: SyntaxSourcePreparation? = nil) {
        guard !nativeDocumentRetired else {
            preparation?.cancel()
            return
        }
        syntaxSuspended = false
        sourceFolding?.resume()
        if syntaxForegroundIsStale {
            updateSyntaxForeground([], in: IndexSet(integersIn: 0..<(textStorage?.length ?? 0)))
            syntaxForegroundIsStale = false
        }
        guard syntaxCoordinator == nil, syntaxPreparation == nil, let configuration = syntaxConfiguration else {
            preparation?.cancel()
            return
        }
        switch preparation?.coordinates {
        case .none:
            mountSyntaxCoordinator(configuration, source: preparation, coordinates: nil)
        case .ready(let coordinates):
            mountSyntaxCoordinator(configuration, source: preparation, coordinates: coordinates)
        case .pending(let task):
            guard let preparation else { return }
            // Text can paint and accept edits while the uncommon LF index is
            // being prepared. The already-running root still has one owner.
            let delivery = Task { [weak self] in
                let coordinates = await task.value
                guard !Task.isCancelled, let self else { return }
                self.syntaxPreparation = nil
                self.mountSyntaxCoordinator(configuration, source: preparation, coordinates: coordinates)
            }
            syntaxPreparation = (preparation, delivery)
        }
    }

    private func mountSyntaxCoordinator(_ configuration: SyntaxHighlightConfiguration,
                                        source: SyntaxSourcePreparation?, coordinates: NativeTextLineIndex?) {
        syntaxCoordinator = SyntaxHighlightCoordinator(
            textView: self, theme: configuration.theme, language: configuration.language,
            root: source?.root, coordinates: coordinates, evaluate: evaluateSyntaxViewport
        )
        sourceFolding?.refresh()
        scheduleSyntaxViewport()
    }

    // Parsing is presentation state, not part of the retained native document.
    // Keep valid rendering colors on an unchanged document during reattachment.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow == nil { suspendSyntaxHighlighting() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        if (findOwner?.total ?? 0) > 0 { refreshFindMarks() }
        if isHiddenOrHasHiddenAncestor {
            suspendSyntaxHighlighting()
        } else {
            resumeSyntaxHighlighting()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { findMarks?.needsDisplay = true }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { findMarks?.needsDisplay = true }
        return accepted
    }

    override func viewDidHide() {
        super.viewDidHide()
        if window != nil { suspendSyntaxHighlighting() }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if window != nil, !isHiddenOrHasHiddenAncestor { resumeSyntaxHighlighting() }
    }
    var showsLineNumbers = false {
        didSet { if showsLineNumbers != oldValue { configureGutter() } }
    }
    var selectedLineHighlightColor: NSColor = .clear {
        didSet { if oldValue != selectedLineHighlightColor { updateCaretRowBackdrop() } }
    }
    var highlightSelectedLine = false {
        didSet { if oldValue != highlightSelectedLine { updateCaretRowBackdrop() } }
    }
    private var paperColor: NSColor {
        if backgroundColor == .clear, let scroll = enclosingScrollView { return scroll.backgroundColor }
        return backgroundColor
    }
    private(set) var gutterView: NativeLineNumberGutter?
    private var lineIndex: NativeTextLineIndex?
    private var sourceLineRevision: UInt = 0
    private var sourceProjectionCache: (source: UInt, hidden: UInt, projection: SourceLineProjection)?
    private var hasFormFeed = false
    private var measuredLineWidths: NativeMeasuredLineWidths?
    private var sourceWidthPreparation: (font: NSFont, limit: CGFloat, task: Task<Void, Never>)?

    var isPreparingSourceWidths: Bool { sourceWidthPreparation != nil }

    func cancelSourceWidthPreparation() {
        sourceWidthPreparation?.task.cancel()
        sourceWidthPreparation = nil
    }

    /// Resolve a source-editor preference without shaping an entire previously
    /// wrapped document on the main actor. Keep its current wrapped layout until
    /// the real width is ready; the native scroll view can continue resizing it.
    func configureSourceWrapping(_ wraps: Bool, viewportWidth: CGFloat) {
        let font = gutterNumberFont
        let limit = max(viewportWidth, CGFloat(LongLineDisplayWidth.expanded.rawValue))
        guard !wraps, let index = lineIndex,
              cachedLineWidths(index: index, font: font, limit: limit) == nil,
              wrapsAtViewport || index.lineCount >= 1_000 else {
            cancelSourceWidthPreparation()
            configureWrapping(wraps, viewportWidth: viewportWidth)
            return
        }
        if let preparation = sourceWidthPreparation,
           preparation.font.isEqual(font), preparation.limit >= limit { return }
        cancelSourceWidthPreparation()
        guard let descriptorData = try? NSKeyedArchiver.archivedData(
            withRootObject: font.fontDescriptor, requiringSecureCoding: true
        ) else {
            configureWrapping(false, viewportWidth: viewportWidth)
            return
        }
        let source = string
        let revision = sourceLineRevision
        configureWrapping(true, viewportWidth: viewportWidth)
        let task = Task { [weak self] in
            let widths = await NativeMeasuredLineWidths.prepareAsync(
                source, index: index, descriptorData: descriptorData, fontSize: font.pointSize,
                tabInterval: Self.tabInterval, measurementLimit: limit
            )
            guard !Task.isCancelled, let self else { return }
            self.sourceWidthPreparation = nil
            let width = self.enclosingScrollView?.contentView.bounds.width ?? viewportWidth
            guard self.sourceLineRevision == revision, self.gutterNumberFont.isEqual(font), width <= limit else {
                self.configureSourceWrapping(false, viewportWidth: width)
                return
            }
            if let widths { _ = self.installPreparedLineWidths(widths, font: font) }
            self.configureWrapping(false, viewportWidth: width)
        }
        sourceWidthPreparation = (font, limit, task)
    }

    func installPreparedLineWidths(_ prepared: NativeMeasuredLineWidths.Prepared,
                                  font: NSFont) -> Bool {
        guard let index = lineIndex, index.length == prepared.length,
              index.lineCount == prepared.widths.count else { return false }
        measuredLineWidths = NativeMeasuredLineWidths(font: font, prepared: prepared)
        return true
    }
    private var isWrappingLines = false
    private(set) var wrapsAtViewport = false
    var longLineDisplayWidth: LongLineDisplayWidth = .standard
    private var isTruncatingLongLines = false
    var wrapsLines: Bool { isWrappingLines }
    var truncatesLongLines: Bool { isTruncatingLongLines }

    /// Called for actual character mutations, including Undo/Redo, which do
    /// not necessarily emit NSTextViewDelegate.textDidChange.
    struct CharacterReplacement {
        let range: NSRange
        let removed: String
        let inserted: String
        let originalLength: Int
    }
    var onCharacterEdit: ((NSRange, String, CharacterReplacement?) -> Void)?
    private var pendingCharacterReplacement: CharacterReplacement?
    private var textEditObservers: [any NSObjectProtocol] = []
    private var charactersBeforeAttributeRepair: (range: NSRange, delta: Int)?
    private struct CompositionChange {
        let range: NSRange
        let removed: String
        let inserted: String
    }

    private struct CompositionTransaction {
        let originalSelection: NSRange
        let originalLength: Int
        var changes: [CompositionChange] = []
        var pending: (range: NSRange, removed: String, originalLength: Int)?
    }

    private var composition: CompositionTransaction?
    private var committingComposition = false

    /// Record exactly the ranges that AppKit is about to replace. A whole
    /// document snapshot on each IME session makes one local keystroke copy GB.
    override func shouldChangeText(in affectedCharRange: NSRange,
                                   replacementString: String?) -> Bool {
        pendingCharacterReplacement = nil
        guard super.shouldChangeText(in: affectedCharRange,
                                     replacementString: replacementString) else { return false }
        if let storage = textStorage, affectedCharRange.location != NSNotFound,
           affectedCharRange.location >= 0, affectedCharRange.length >= 0,
           NSMaxRange(affectedCharRange) <= storage.length {
            let removed = storage.mutableString.substring(with: affectedCharRange)
            if let replacementString {
                pendingCharacterReplacement = CharacterReplacement(
                    range: affectedCharRange, removed: removed,
                    inserted: replacementString, originalLength: storage.length)
            }
            composition?.pending = (affectedCharRange, removed, storage.length)
        }
        return true
    }

    /// AppKit can omit provisional marked-text edits from its undo history.
    /// One grouped range transaction also handles a final insertion targeting
    /// a different region from the marked text, without copying intervening text.
    override func setMarkedText(_ string: Any, selectedRange: NSRange,
                                replacementRange: NSRange) {
        guard !nativeDocumentRetired else { return }
        if !hasMarkedText(), composition == nil {
            composition = CompositionTransaction(
                originalSelection: self.selectedRange(),
                originalLength: textStorage?.length ?? 0
            )
            documentUndoManager.disableUndoRegistration()
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !nativeDocumentRetired else { return }
        if replacementRange.location == NSNotFound, composition == nil, !hasMarkedText(),
           let replacement = (string as? NSAttributedString)?.string ?? (string as? String),
           insertAcrossSelections(replacement) {
            return
        }
        let hasComposition = composition != nil
        committingComposition = hasComposition
        super.insertText(string, replacementRange: replacementRange)
        committingComposition = false
        if hasComposition { finishComposition() }
    }

    override func unmarkText() {
        super.unmarkText()
        if !committingComposition { finishComposition() }
    }

    /// Native NSTextView stores disjoint selections but its default insertText
    /// edits only the primary range. Apply the complete TextKit 2 selection as
    /// one storage transaction and one UndoManager group.
    private func insertAcrossSelections(_ replacement: String) -> Bool {
        guard isEditable, let storage = textStorage else { return false }
        let ranges = nativeLayoutManager.textSelections.flatMap(\.textRanges)
            .map { NSRange($0, in: nativeContentManager) }
        guard ranges.count > 1 else { return false }
        let sorted = ranges.sorted { $0.location < $1.location }
        guard sorted.allSatisfy({ $0.location != NSNotFound && $0.length >= 0
            && NSMaxRange($0) <= storage.length }),
              zip(sorted, sorted.dropFirst()).allSatisfy({ NSMaxRange($0.0) <= $0.1.location }) else {
            return true // Refuse an invalid multi-range; never apply a partial edit.
        }
        breakUndoCoalescing()
        while documentUndoManager.groupingLevel > 0 {
            documentUndoManager.endUndoGrouping()
        }
        documentUndoManager.beginUndoGrouping()
        storage.beginEditing()
        for range in sorted.reversed() {
            let old = storage.attributedSubstring(from: range).string
            replaceDocumentText(in: storage, at: range.location, expecting: old,
                                with: replacement)
        }
        storage.endEditing()
        documentUndoManager.endUndoGrouping()

        var shift = 0
        let carets: [NSTextSelection] = sorted.compactMap { range in
            let offset = range.location + shift + replacement.utf16.count
            shift += replacement.utf16.count - range.length
            guard let location = nativeContentManager.location(
                nativeContentManager.documentRange.location, offsetBy: offset
            ) else { return nil }
            return NSTextSelection(location, affinity: .downstream)
        }
        if carets.count == sorted.count { nativeLayoutManager.textSelections = carets }
        return true
    }

    private func finishComposition() {
        guard let completed = composition, !hasMarkedText() else { return }
        composition = nil
        documentUndoManager.enableUndoRegistration()
        guard let storage = textStorage else { return }
        var changes = completed.changes
        var predictedLength = completed.originalLength
        for change in changes {
            predictedLength += change.inserted.utf16.count - change.removed.utf16.count
        }
        // AppKit can report a provisional deletion while ending marked text,
        // then keep those characters as the settled result. Only published
        // content belongs in the undo transaction, not transient notifications.
        while predictedLength != storage.length, let last = changes.last,
              last.inserted.isEmpty,
              predictedLength + last.removed.utf16.count == storage.length {
            predictedLength += last.removed.utf16.count
            changes.removeLast()
        }
        guard predictedLength == storage.length, !changes.isEmpty else { return }
        if let last = changes.last, !last.inserted.isEmpty {
            let range = NSRange(location: last.range.location,
                                length: last.inserted.utf16.count)
            guard NSMaxRange(range) <= storage.length,
                  storage.attributedSubstring(from: range).string == last.inserted else {
                return
            }
        }
        let finalSelection = selectedRange()
        documentUndoManager.beginUndoGrouping()
        documentUndoManager.registerUndo(withTarget: storage) { [weak self] storage in
            self?.replayComposition(changes, undoing: true, in: storage,
                                    initialSelection: completed.originalSelection,
                                    finalSelection: finalSelection)
        }
        documentUndoManager.endUndoGrouping()
    }

    private func replayComposition(
        _ changes: [CompositionChange], undoing: Bool, in storage: NSTextStorage,
        initialSelection: NSRange, finalSelection: NSRange
    ) {
        let sequence = undoing ? Array(changes.reversed()) : changes
        var applied: [CompositionChange] = []
        for change in sequence {
            let expected = undoing ? change.inserted : change.removed
            let replacement = undoing ? change.removed : change.inserted
            let range = NSRange(location: change.range.location, length: expected.utf16.count)
            guard NSMaxRange(range) <= storage.length,
                  storage.attributedSubstring(from: range).string == expected else {
                // A stale undo must never leave half of a multi-range edit applied.
                for prior in applied.reversed() {
                    let restore = undoing ? prior.inserted : prior.removed
                    let current = undoing ? prior.removed : prior.inserted
                    storage.replaceCharacters(
                        in: NSRange(location: prior.range.location,
                                    length: current.utf16.count), with: restore
                    )
                }
                return
            }
            storage.replaceCharacters(in: range, with: replacement)
            applied.append(change)
        }
        documentUndoManager.registerUndo(withTarget: storage) { [weak self] storage in
            self?.replayComposition(changes, undoing: !undoing, in: storage,
                                    initialSelection: initialSelection,
                                    finalSelection: finalSelection)
        }
        let selection = undoing ? initialSelection : finalSelection
        let location = min(selection.location, storage.length)
        setSelectedRange(NSRange(
            location: location, length: min(selection.length, storage.length - location)
        ))
    }

    /// Return the minimal UTF-16 edit without splitting surrogate pairs.
    static func changedTextRanges(from old: NSString, to next: NSString)
        -> (old: NSRange, new: NSRange)? {
        let oldLength = old.length
        let nextLength = next.length
        var start = 0
        while start < min(oldLength, nextLength),
              old.character(at: start) == next.character(at: start) {
            start += 1
        }
        var end = 0
        while end < min(oldLength, nextLength) - start,
              old.character(at: oldLength - end - 1) == next.character(at: nextLength - end - 1) {
            end += 1
        }
        guard start < oldLength - end || start < nextLength - end else { return nil }
        if start > 0, start < oldLength,
           (0xD800...0xDBFF).contains(old.character(at: start - 1)) { start -= 1 }
        if end > 0, end < oldLength,
           (0xDC00...0xDFFF).contains(old.character(at: oldLength - end)) { end -= 1 }
        return (
            NSRange(location: start, length: oldLength - start - end),
            NSRange(location: start, length: nextLength - start - end)
        )
    }

    init(contentStorage storage: NSTextContentStorage = NSTextContentStorage(),
         undoManager: UndoManager = UndoManager(),
         evaluateSyntaxViewport: @escaping SyntaxViewportQuery.Evaluation = SyntaxViewportQuery.evaluate) {
        documentUndoManager = undoManager
        self.evaluateSyntaxViewport = evaluateSyntaxViewport
        let layout = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 1000, height: CGFloat.greatestFiniteMagnitude))
        storage.addTextLayoutManager(layout)
        (storage as? SourceContentStorage)?.configure(layout)
        layout.textContainer = container
        super.init(frame: CGRect(x: 0, y: 0, width: 1000, height: 0), textContainer: container)
        isRichText = false
        // Code must retain the exact characters typed, including HTML attributes.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        allowsUndo = true
        isVerticallyResizable = true
        isHorizontallyResizable = false
        textContainer?.widthTracksTextView = true
        textContainerInset = .zero
        let paragraph = NSMutableParagraphStyle()
        paragraph.defaultTabInterval = Self.tabInterval
        defaultParagraphStyle = paragraph
        minSize = NSSize(width: 1000, height: 0)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        usesFindBar = false
        usesFindPanel = false
        if let prepared = (storage as? SourceContentStorage)?.takeInitialIndex() {
            lineIndex = prepared.lines
            hasFormFeed = prepared.hasFormFeed
        } else {
            resetDocumentIndex(textStorage?.string ?? "")
        }
        if let textStorage {
            let notifications = NotificationCenter.default
            textEditObservers = [
                notifications.addObserver(forName: NSTextStorage.willProcessEditingNotification,
                                          object: textStorage, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let storage = self.textStorage else { return }
                        // AppKit fixes attributes after this event, which can
                        // extend the reported character edit to a paragraph.
                        self.charactersBeforeAttributeRepair = storage.editedMask.contains(.editedCharacters)
                            ? (storage.editedRange, storage.changeInLength) : nil
                    }
                },
                notifications.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                          object: textStorage, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, let storage = self.textStorage else { return }
                        self.processStorageEdit(storage)
                    }
                },
            ]
        }
    }

    isolated deinit {
        syntaxPreparation?.source.cancel()
        syntaxPreparation?.delivery.cancel()
        syntaxViewportUpdate?.cancel()
        syntaxCoordinator?.deactivate()
        for observer in textEditObservers { NotificationCenter.default.removeObserver(observer) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Native TextKit 2 can keep its paragraph cache bounded when the actual
    /// document view and its text container have the same *finite* width.
    func setCodeWidth(_ width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        let visibleHeight = enclosingScrollView?.contentView.bounds.height ?? 0
        let minimumHeight = max(overrideContentHeight ?? 0, visibleHeight)
        if overrideContentHeight != nil, abs(maxSize.height - minimumHeight) > 0.5 {
            maxSize.height = minimumHeight
        }
        if abs(minSize.width - width) > 0.5 || abs(minSize.height - minimumHeight) > 0.5 {
            minSize = NSSize(width: width, height: minimumHeight)
        }
        if abs(frame.width - width) > 0.5 || frame.height < minimumHeight
            || (overrideContentHeight != nil && abs(frame.height - minimumHeight) > 0.5) {
            let height = overrideContentHeight == nil ? max(frame.height, minimumHeight) : minimumHeight
            setFrameSize(NSSize(width: width, height: height))
        }
        if let container = textContainer, abs(container.size.width - width) > 0.5 {
            container.size.width = width
        }
    }

    private func layoutRange(for range: NSRange,
                             in manager: NSTextContentManager) -> NSTextRange? {
        guard range.location != NSNotFound, range.location >= 0,
              range.length >= 0, NSMaxRange(range) <= manager.length else { return nil }
        if isWrappingLines, let bounded = manager as? SourceContentStorage,
           let range = bounded.displayRange(at: range.location) { return range }
        if isWrappingLines, let index = lineIndex, index.length == manager.length {
            // One TextKit 2 paragraph can contain many visual lines. Layout
            // for just the last character need not realize those lines on
            // macOS 26 even though the paragraph is in the viewport range.
            let row = index.row(at: range.location)
            let start = index.offset(atLine: row)
            let end = index.offset(atLine: row + 1)
            return NSTextRange(NSRange(location: start, length: end - start), in: manager)
        }
        let requested = range.length == 0 && range.location < manager.length
            ? NSRange(location: range.location, length: 1) : range
        return NSTextRange(requested, in: manager)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity,
                                    stillSelecting: Bool) {
        for value in ranges { sourceFolding?.reveal(value.rangeValue) }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        updateCaretRowBackdrop()
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        sourceFolding?.reveal(range)
        guard let layout = textLayoutManager, let manager = textContentStorage,
              let target = layoutRange(for: range, in: manager) else {
            super.scrollRangeToVisible(range)
            return
        }
        layout.ensureLayout(for: target)
        super.scrollRangeToVisible(range)
        guard isWrappingLines, range.location < manager.length,
              let scrollView = enclosingScrollView else { return }
        // The text container can know its last wrapped line before AppKit has
        // resized the document and clip. Reconcile those two views *before*
        // calculating the scroll target, or a valid Y offset gets clamped to
        // zero against the provisional document size on macOS 26.
        scrollView.layoutSubtreeIfNeeded()
        layout.ensureLayout(for: target)
        guard let position = manager.location(manager.documentRange.location,
                                              offsetBy: range.location),
              let fragment = layout.textLayoutFragment(for: position) else { return }
        let local = manager.offset(from: fragment.rangeInElement.location, to: position)
        guard let line = fragment.textLineFragments.first(where: {
            local >= $0.characterRange.location && local < NSMaxRange($0.characterRange)
        }) else { return }
        let bounds = line.typographicBounds
        let lineRect = NSRect(
            x: fragment.layoutFragmentFrame.minX + bounds.minX + textContainerInset.width,
            y: fragment.layoutFragmentFrame.minY + bounds.minY + textContainerInset.height,
            width: max(1, bounds.width), height: bounds.height
        )
        let clip = scrollView.contentView
        let visible = clip.bounds
        let newY: CGFloat
        if lineRect.maxY > visible.maxY {
            newY = lineRect.maxY - visible.height
        } else if lineRect.minY < visible.minY {
            newY = lineRect.minY
        } else {
            return
        }
        clip.scroll(to: NSPoint(x: visible.minX, y: newY))
        scrollView.reflectScrolledClipView(clip)
    }

    override func characterIndex(for point: NSPoint) -> Int {
        guard window != nil else { return NSNotFound }
        return super.characterIndex(for: point)
    }

    /// AppKit's nearest insertion point may be in empty space or at the
    /// ellipsis of a truncated line. Require a real native segment under the
    /// pointer, including the preceding glyph when it returned the trailing caret.
    func characterHit(atWindowPoint point: NSPoint) -> Int? {
        guard let window, let storage = textStorage,
              let layout = textLayoutManager, let content = textContentStorage else { return nil }
        let local = convert(point, from: nil)
        guard visibleRect.contains(local) else { return nil }
        let nearest = characterIndex(for: window.convertPoint(toScreen: point))
        guard nearest != NSNotFound, nearest >= 0, nearest <= storage.length else { return nil }
        let string = storage.mutableString
        for offset in [nearest, nearest - 1] where offset >= 0 && offset < storage.length {
            let range = string.rangeOfComposedCharacterSequence(at: offset)
            let value = string.substring(with: range)
            guard !value.contains(where: { $0.isNewline }),
                  let target = NSTextRange(range, in: content) else { continue }
            var hit = false
            layout.enumerateTextSegments(in: target, type: .standard, options: .rangeNotRequired) { _, rect, _, _ in
                let frame = rect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
                if frame.width > 0, frame.height > 0, frame.contains(local) { hit = true; return false }
                return true
            }
            if hit { return range.location }
        }
        return nil
    }

    override func firstRect(forCharacterRange range: NSRange,
                            actualRange: NSRangePointer?) -> NSRect {
        guard window != nil else { return .zero }
        let rect = super.firstRect(forCharacterRange: range, actualRange: actualRange)
        guard rect.isEmpty, let content = textContentStorage,
              let target = layoutRange(for: range, in: content) else { return rect }
        textLayoutManager?.ensureLayout(for: target)
        return super.firstRect(forCharacterRange: range, actualRange: actualRange)
    }

    func refreshFindMarks() {
        overviewRuler?.needsDisplay = true
        needsDisplay = true
        guard (findOwner?.total ?? 0) > 0, selectedRanges.contains(where: { $0.rangeValue.length > 0 }),
              let scroll = enclosingScrollView, scroll.documentView === self else {
            findMarks?.removeFromSuperview()
            findMarks = nil
            return
        }
        if findMarks?.superview !== scroll {
            findMarks?.removeFromSuperview()
            let overlay = NativeFindMarks(editor: self, clip: scroll.contentView)
            scroll.addSubview(overlay, positioned: .above, relativeTo: scroll.contentView)
            findMarks = overlay
        }
        findMarks?.needsDisplay = true
    }

    fileprivate func drawFindMatches(in dirty: NSRect, context: CGContext, selectedOnly: Bool) {
        guard let findOwner, findOwner.isPresented, let current = findOwner.currentMatch,
              let layout = textLayoutManager, let manager = textContentStorage else { return }
        let selections = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }.sorted { $0.location < $1.location }
        if selectedOnly && selections.isEmpty { return }
        let origin = textContainerOrigin
        let viewport = layout.textViewportLayoutController.viewportRange
        let visibleRect = dirty.intersection(self.visibleRect)
        let clip = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        guard !clip.isEmpty else { return }

        let normal = CGMutablePath()
        let active = CGMutablePath()

        func mark(_ range: NSRange, current: Bool) {
            guard let textRange = NSTextRange(range, in: manager) else { return }
            layout.enumerateTextSegments(in: textRange, type: .standard, options: .rangeNotRequired) { _, frame, _, _ in
                let box = frame.offsetBy(dx: origin.x, dy: origin.y)
                if box.intersects(visibleRect) { (current ? active : normal).addRect(box) }
                return true
            }
        }
        func markMatches(in range: NSRange) {
            var start = range.location
            for selection in selections {
                let overlap = NSIntersectionRange(selection, range)
                guard overlap.length > 0 else { continue }
                if selectedOnly {
                    markWithin(overlap)
                } else {
                    if overlap.location > start {
                        markWithin(NSRange(location: start, length: overlap.location - start))
                    }
                    start = max(start, NSMaxRange(overlap))
                }
            }
            if !selectedOnly, start < NSMaxRange(range) {
                markWithin(NSRange(location: start, length: NSMaxRange(range) - start))
            }
        }

        func markWithin(_ visible: NSRange) {
            var pending: NSRange?
            for match in findOwner.visibleMatches(in: visible) {
                let range = NSIntersectionRange(match, visible)
                guard range.length > 0 else { continue }
                if let previous = pending {
                    if match != current, NSMaxRange(previous) == range.location {
                        pending = NSUnionRange(previous, range)
                        continue
                    }
                    mark(previous, current: false)
                    pending = nil
                }
                if match == current { mark(range, current: true) } else { pending = range }
            }
            if let pending { mark(pending, current: false) }
        }

        // A TextKit viewport can include an entire truncated or wrapped
        // paragraph. Only its actual visible line fragments need decoration.
        if let viewport {
            layout.enumerateTextLayoutFragments(in: viewport) { fragment in
                let offset = manager.offset(from: manager.documentRange.location, to: fragment.rangeInElement.location)
                for line in fragment.textLineFragments {
                    let frame = line.typographicBounds.offsetBy(dx: fragment.layoutFragmentFrame.minX,
                                                               dy: fragment.layoutFragmentFrame.minY)
                    let visible = frame.intersection(clip)
                    guard !visible.isEmpty, line.characterRange.length > 0 else { continue }
                    let full = NSRange(location: offset + line.characterRange.location, length: line.characterRange.length)
                    // Native visual selection maps the clipped horizontal band to
                    // document ranges, including bidirectional glyph runs. Expand
                    // the band slightly to retain partially visible edge glyphs.
                    if full.length > 4_096, visible.width < frame.width {
                        let padding = gutterNumberFont.pointSize * 2
                        let left = NSPoint(x: max(frame.minX, visible.minX - padding), y: frame.midY)
                        let right = NSPoint(x: min(frame.maxX, visible.maxX + padding), y: frame.midY)
                        let navigation = layout.textSelectionNavigation
                        let bounds = frame.union(clip)
                        let anchors = navigation.textSelections(interactingAt: left,
                            inContainerAt: manager.documentRange.location, anchors: [],
                            modifiers: [], selecting: false, bounds: bounds)
                        let ranges = navigation.textSelections(interactingAt: right,
                            inContainerAt: manager.documentRange.location, anchors: anchors,
                            modifiers: [.extend, .visual, .multiple], selecting: true, bounds: bounds)
                            .flatMap(\.textRanges)
                            .map { NSIntersectionRange(NSRange($0, in: manager), full) }
                            .filter { $0.length > 0 }
                        if !ranges.isEmpty {
                            for range in ranges { markMatches(in: range) }
                            continue
                        }
                    }
                    markMatches(in: full)
                }
                return true
            }
        }
        if !selectedOnly, current.length == 0, let window {
            // Zero-width regex hits have no glyph span; use the actual
            // native insertion geometry without requesting offscreen layout.
            let visibleOffsets = viewport.map { NSRange($0, in: manager) }
            if visibleOffsets.map({ current.location >= $0.location && current.location <= NSMaxRange($0) })
                ?? (manager.documentRange.isEmpty && current.location == 0) {
                let caret = super.firstRect(forCharacterRange: current, actualRange: nil)
                if caret.height > 0 {
                    let local = convert(window.convertFromScreen(caret), from: nil)
                    let box = CGRect(x: local.midX - 2, y: local.minY, width: 4, height: local.height)
                    if box.intersects(visibleRect) { active.addRect(box) }
                }
            }
        }
        guard !normal.isEmpty || !active.isEmpty else { return }
        let appearance = effectiveAppearance
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            || appearance.name == .accessibilityHighContrastAqua
            || appearance.name == .accessibilityHighContrastDarkAqua
        appearance.performAsCurrentDrawingAppearance {
            let style: FindMatchStyle
            if selectedOnly {
                let focused = window?.isKeyWindow == true && window?.firstResponder === self
                let background = focused ? selectedTextAttributes[.backgroundColor] as? NSColor ?? .selectedTextBackgroundColor
                    : .unemphasizedSelectedTextBackgroundColor
                let foreground = focused ? selectedTextAttributes[.foregroundColor] as? NSColor ?? .selectedTextColor
                    : .unemphasizedSelectedTextColor
                style = FindMatchStyle(background: background, foreground: foreground,
                                       increasedContrast: increased, overText: true)
            } else {
                let theme = Theme.terminal(dark: dark)
                style = FindMatchStyle(background: drawsBackground ? paperColor : theme.backgroundNSColor,
                                       foreground: theme.foregroundNSColor, increasedContrast: increased, overText: false)
            }
            context.saveGState()
            context.clip(to: visibleRect)
            style.draw(ordinary: normal, current: active, in: context)
            context.restoreGState()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let findOwner, findOwner.isPresented, !hasMarkedText() {
            findOwner.dismiss()
        } else { super.cancelOperation(sender) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        sourceFolding?.addMarkerCursorRects()
    }

    override func cursorUpdate(with event: NSEvent) {
        if let cursor = sourceFolding?.markerCursor(at: convert(event.locationInWindow, from: nil)) {
            cursor.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        sourceFolding?.markerCursor(at: convert(event.locationInWindow, from: nil))?.set()
    }

    override func mouseDown(with event: NSEvent) {
        if sourceFolding?.unfoldMarker(at: convert(event.locationInWindow, from: nil)) == true { return }
        super.mouseDown(with: event)
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        defer { sourceFolding?.drawMarkers(in: rect) }
        defer {
            if let context = NSGraphicsContext.current?.cgContext {
                drawFindMatches(in: rect, context: context, selectedOnly: false)
            }
        }
        updateCaretRowBackdrop()
    }

    private func updateCaretRowBackdrop() {
        guard let clip = superview as? NativeCodeClipView else { return }
        clip.updateCaretRow(nativeDocumentRetired ? nil : caretRowFrame(),
                            color: selectedLineHighlightColor, for: self)
    }

    private func caretRowFrame() -> NSRect? {
        guard highlightSelectedLine, selectedRange().length == 0,
              let manager = textContentStorage, let layout = textLayoutManager else { return nil }
        if manager.documentRange.isEmpty {
            // No TextKit fragment exists for an empty buffer's insertion line.
            let lineHeight = ceil(NSLayoutManager().defaultLineHeight(
                for: gutterNumberFont
            ))
            return NSRect(x: bounds.minX, y: 0, width: bounds.width, height: lineHeight)
        }
        guard let viewport = layout.textViewportLayoutController.viewportRange else { return nil }
        let offset = selectedRange().location
        let start = manager.offset(from: manager.documentRange.location, to: viewport.location)
        let end = manager.offset(from: manager.documentRange.location, to: viewport.endLocation)
        guard offset >= start, offset <= end,
              let location = manager.location(manager.documentRange.location, offsetBy: offset)
        else { return nil }
        // The document-end caret has no owning TextKit 2 fragment. Resolve
        // the preceding text position, whose fragment also owns the extra line.
        let fragment = layout.textLayoutFragment(for: location) ?? (
            offset > 0
                ? manager.location(manager.documentRange.location, offsetBy: offset - 1)
                    .flatMap { layout.textLayoutFragment(for: $0) }
                : nil
        )
        guard let fragment else { return nil }
        let local = manager.offset(from: fragment.rangeInElement.location, to: location)
        let lines = fragment.textLineFragments
        // The insertion point after a final newline belongs to TextKit 2's
        // zero-length extra line, not the preceding line's inclusive end.
        guard let line = lines.first(where: {
            $0.characterRange.length == 0 && $0.characterRange.location == local
        }) ?? lines.first(where: {
            local >= $0.characterRange.location && local < NSMaxRange($0.characterRange)
        }) ?? lines.last else { return nil }
        let bounds = line.typographicBounds
        return NSRect(x: self.bounds.minX, y: fragment.layoutFragmentFrame.minY + bounds.minY,
                      width: self.bounds.width, height: bounds.height)
    }

    override func layout() {
        super.layout()
        defer {
            updateCaretRowBackdrop()
            findMarks?.needsDisplay = true
            scheduleSyntaxViewport()
        }
        if let height = overrideContentHeight, height > 0 {
            updatePinnedContentHeight()
            return
        }
        // Even short documents must cover the viewport so clicks focus the editor.
        guard let height = enclosingScrollView?.contentView.bounds.height,
              frame.height < height else { return }
        setFrameSize(NSSize(width: frame.width, height: height))
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        updatePinnedContentHeight()
        configureGutter()
    }

    private var textWidthBeforeLiveResize: CGFloat?

    override func viewWillStartLiveResize() {
        textWidthBeforeLiveResize = textContainer?.size.width
        super.viewWillStartLiveResize()
    }

    override func viewDidEndLiveResize() {
        let reflows = textWidthBeforeLiveResize != textContainer?.size.width
        defer { textWidthBeforeLiveResize = nil }
        guard let clip = enclosingScrollView?.contentView as? NativeCodeClipView,
              clip.documentView === self else {
            super.viewDidEndLiveResize()
            return
        }
        clip.preservingReadingPosition(preserveY: !reflows) { super.viewDidEndLiveResize() }
    }

    private func configureGutter() {
        guard let scroll = enclosingScrollView else { return }
        if showsLineNumbers {
            let gutter = gutterView ?? NativeLineNumberGutter(frame: .zero)
            gutter.editor = self
            gutter.preferredWidth = gutterWidth(gutter)
            gutter.backgroundColor = paperColor
            gutter.selectedLineHighlightColor = selectedLineHighlightColor
            gutterView = gutter
            scroll.superview?.needsLayout = true
        } else if let gutter = gutterView {
            gutter.removeFromSuperview()
            gutterView = nil
            scroll.superview?.needsLayout = true
        }
    }

    var gutterNumberFont: NSFont {
        font ?? TerminalFont.editor()
    }

    private func gutterWidth(_ gutter: NativeLineNumberGutter) -> CGFloat {
        gutter.width(for: gutterNumberFont, digits: String(lineIndex?.lineCount ?? 1).count,
                     includesFolding: sourceFolding != nil)
    }

    private func resetDocumentIndex(_ document: String) {
        let index = SourceContentStorage.InitialIndex(document as NSString)
        lineIndex = index.lines
        sourceLineRevision &+= 1
        hasFormFeed = index.hasFormFeed
        measuredLineWidths = nil
        if let source = textContentStorage as? SourceContentStorage, source.usesOnlyVerifiedTruncation {
            source.installVerifiedTruncation(ranges: [])
        }
    }

    private var canShareNativeSyntaxCoordinates: Bool {
        lineIndex?.hasNativeOnlySeparators == false && lineIndex?.length == textStorage?.length
    }

    func installSyntaxCoordinates(for text: String, prepared: NativeTextLineIndex?) {
        syntaxGitLFIndex = canShareNativeSyntaxCoordinates ? nil : (prepared ?? NativeTextLineIndex(gitLF: text))
    }

    /// Borrow only a point from the current owner; never retain a native index
    /// snapshot across an edit (which would copy its backing arrays).
    func syntaxPoint(at offset: Int) -> Point? {
        guard let point = (syntaxGitLFIndex ?? lineIndex)?.utf16Coordinate(at: offset) else { return nil }
        return Point(row: point.row, column: point.byteColumn)
    }

    /// Git-LF rows coincide with native paragraphs when no bare CR or Unicode
    /// paragraph separator is present. Share the current index arrays while
    /// preserving Git-LF break semantics for subsequent independent edits.
    func nativeLineIndexForGitLF() -> NativeTextLineIndex? {
        guard let index = lineIndex, let storage = textStorage,
              index.length == storage.length else { return nil }
        return index.sharingGitLF()
    }

    func updateGutter() {
        guard let gutterView else { return }
        let width = gutterWidth(gutterView)
        if abs(gutterView.preferredWidth - width) > 0.5 {
            gutterView.preferredWidth = width
            enclosingScrollView?.superview?.needsLayout = true
        }
        gutterView.needsDisplay = true
    }

    /// Capture text and physical coordinates together on the editor's actor.
    /// A later edit copies only the touched row blocks and their measurements.
    func sourceFoldInput() -> (text: String, lines: NativeTextLineIndex)? {
        guard let storage = textStorage, let lineIndex, lineIndex.length == storage.length else { return nil }
        return (storage.string, lineIndex)
    }

    /// The existing native index describes physical lines, including their
    /// terminators, independently of wrapping, truncation or viewport layout.
    func nativeLineRange(containingUTF16 offset: Int) -> NSRange? {
        guard let index = lineIndex, index.length == textStorage?.length,
              (0..<index.length).contains(offset) else { return nil }
        let row = index.row(at: offset), start = index.offset(atLine: row)
        return NSRange(location: start, length: index.offset(atLine: row + 1) - start)
    }

    func lineNumber(atUTF16Offset offset: Int) -> Int {
        (lineIndex?.row(at: min(max(offset, 0), lineIndex?.length ?? 0)) ?? 0) + 1
    }

    var hasNativeOnlySeparators: Bool { lineIndex?.hasNativeOnlySeparators ?? false }
    var sourceNativeLineIndexSnapshot: NativeTextLineIndex? { lineIndex }

    var sourceLineProjection: SourceLineProjection {
        let content = nativeContentManager as? SourceContentStorage
        let revision = content?.hiddenRangesRevision ?? 0
        if let cached = sourceProjectionCache,
           cached.source == sourceLineRevision, cached.hidden == revision { return cached.projection }
        let hidden = (content?.hiddenRanges ?? []).compactMap { range -> Range<Int>? in
            let first = lineNumber(atUTF16Offset: range.lowerBound) - 1
            let last = lineNumber(atUTF16Offset: range.upperBound - 1)
            return first < last ? first..<last : nil
        }
        let projection = SourceLineProjection(sourceLineCount: lineIndex?.lineCount ?? 1, hidden: hidden)
        sourceProjectionCache = (sourceLineRevision, revision, projection)
        return projection
    }

    var totalVisibleSourceRows: Int { sourceLineProjection.visibleLineCount }

    func sourceDisplayRow(forUTF16 offset: Int) -> Int {
        sourceLineProjection.displayRow(forSourceRow: lineNumber(atUTF16Offset: offset) - 1)
    }

    func sourceUTF16Offset(forDisplayRow row: Int) -> Int {
        lineIndex?.offset(atLine: sourceLineProjection.sourceRow(forDisplayRow: row)) ?? 0
    }

    func nativeOnlyLineEndOffsets() -> [Int] { lineIndex?.nativeOnlyLineEndOffsets() ?? [] }

    /// UTF-16 starts of logical lines wider than the native container.
    /// Several such lines can belong to one TextKit paragraph.
    func nativeWrapCandidates() -> [Int] {
        guard isWrappingLines, let lineIndex,
              let container = textContainer else { return [] }
        let available = container.size.width - 2 * container.lineFragmentPadding
        guard available > 0 else { return [] }
        return measureLineWidths(index: lineIndex, viewportWidth: container.size.width)
            .rowsExceeding(available).map {
            lineIndex.offset(atLine: $0)
        }
    }

    func approximateCharacterOffset(atDocumentY y: CGFloat) -> Int? {
        guard let lineIndex, let font else { return nil }
        let lineHeight = max(1, ceil(font.ascender - font.descender + font.leading))
        let line = min(lineIndex.lineCount - 1, max(0, Int(y / lineHeight)))
        return sourceUTF16Offset(forDisplayRow: line)
    }

    /// Read-only projections, such as deleted Diff rows, contribute to the same width policy.
    var supplementaryLineWidth: CGFloat { 0 }

    func configureWrapping(_ wraps: Bool, viewportWidth: CGFloat) {
        wrapsAtViewport = wraps
        let showAll = longLineDisplayWidth == .showAll
        let source = textContentStorage as? SourceContentStorage
        source?.wrapsLongParagraphs = wraps || showAll
        guard viewportWidth > 0 else {
            isWrappingLines = wraps || showAll
            return
        }
        let codeWidth: CGFloat
        let truncate: Bool
        var needsWrap = wraps
        if wraps {
            // Preserve already measured widths across a temporary wrap mode.
            // Character edits continue updating the cache via the line index.
            codeWidth = viewportWidth
            truncate = false
        } else if let index = lineIndex {
            let widths = measureLineWidths(index: index, viewportWidth: viewportWidth)
            let padding = (textContainer?.lineFragmentPadding ?? 5) * 2
            let width = sourceFolding == nil ? widths.maximum
                : widths.maximum(excluding: sourceLineProjection.hiddenSourceRows)
            let marker = sourceFolding?.hasCollapsed == true ? CGFloat(23) : 0
            let naturalWidth = max(viewportWidth, ceil(max(width, supplementaryLineWidth) + padding + marker))
            // TextKit 2 can omit glyphs from very wide single-line surfaces.
            // Full display keeps every glyph by wrapping only beyond the
            // largest width verified in the real App compositor.
            let limit = max(viewportWidth, CGFloat(showAll
                ? LongLineDisplayWidth.expanded.rawValue : longLineDisplayWidth.rawValue))
            codeWidth = min(naturalWidth, limit)
            truncate = !showAll && naturalWidth > limit
            needsWrap = showAll && naturalWidth > limit
        } else {
            codeWidth = viewportWidth
            truncate = false
        }
        isWrappingLines = needsWrap
        setLongLineTruncation(truncate)
        if let source, source.usesOnlyVerifiedTruncation {
            let verified: [NSRange]
            if truncate, !hasFormFeed, let index = lineIndex, let measured = measuredLineWidths {
                verified = measured.widePrefixRows.sorted().map { row in
                    let start = index.offset(atLine: row)
                    return NSRange(location: start, length: index.offset(atLine: row + 1) - start)
                }
            } else {
                verified = []
            }
            source.installVerifiedTruncation(ranges: verified)
        }
        // Keep the native document and TextKit 2 container at the same finite
        // width so far-distance navigation does not eagerly lay out every row.
        setCodeWidth(codeWidth)
    }

    private func measureLineWidths(index: NativeTextLineIndex, viewportWidth: CGFloat) -> NativeMeasuredLineWidths {
        let currentFont = gutterNumberFont
        let source = textContentStorage as? SourceContentStorage
        // A wider viewport needs a new measurement if it exceeds the previous witness.
        let measurementLimit = source?.projectsLongParagraphs == true
            ? max(viewportWidth, CGFloat(LongLineDisplayWidth.expanded.rawValue)) : .greatestFiniteMagnitude
        if let widths = cachedLineWidths(index: index, font: currentFont, limit: measurementLimit) {
            return widths
        }
        let widths = NativeMeasuredLineWidths(
            index: index, text: string as NSString, font: currentFont, measurementLimit: measurementLimit
        )
        measuredLineWidths = widths
        return widths
    }

    private func cachedLineWidths(index: NativeTextLineIndex, font: NSFont,
                                  limit: CGFloat) -> NativeMeasuredLineWidths? {
        guard let widths = measuredLineWidths, widths.font.isEqual(font),
              widths.count == index.lineCount, widths.measurementLimit >= limit,
              !((textContentStorage as? SourceContentStorage)?.usesOnlyVerifiedTruncation == true
                && limit < .greatestFiniteMagnitude
                && widths.measurementLimit == .greatestFiniteMagnitude) else { return nil }
        return widths
    }

    private func setLongLineTruncation(_ truncate: Bool) {
        guard isTruncatingLongLines != truncate else { return }
        isTruncatingLongLines = truncate
        let breakMode: NSLineBreakMode = truncate ? .byTruncatingTail : .byWordWrapping
        if let storage = textStorage {
            applyLineBreakMode(breakMode, to: storage, in: NSRange(location: 0, length: storage.length))
        }
        let defaultStyle = (defaultParagraphStyle ?? .default).mutableCopy() as! NSMutableParagraphStyle
        defaultStyle.lineBreakMode = breakMode
        defaultParagraphStyle = defaultStyle
        var attributes = typingAttributes
        let typingStyle = ((attributes[.paragraphStyle] as? NSParagraphStyle) ?? defaultStyle)
            .mutableCopy() as! NSMutableParagraphStyle
        typingStyle.lineBreakMode = breakMode
        attributes[.paragraphStyle] = typingStyle
        typingAttributes = attributes
        textContainer?.lineBreakMode = breakMode
    }

    private func applyLineBreakMode(_ mode: NSLineBreakMode, to storage: NSTextStorage, in range: NSRange) {
        guard range.length > 0 else { return }
        var replacements: [(NSRange, NSParagraphStyle)] = []
        storage.enumerateAttribute(.paragraphStyle, in: range) { value, range, _ in
            guard (value as? NSParagraphStyle)?.lineBreakMode != mode else { return }
            let original = (value as? NSParagraphStyle) ?? defaultParagraphStyle ?? .default
            let style = original.mutableCopy() as! NSMutableParagraphStyle
            style.lineBreakMode = mode
            replacements.append((range, style))
        }
        guard !replacements.isEmpty else { return }
        storage.beginEditing()
        for (range, style) in replacements {
            storage.addAttribute(.paragraphStyle, value: style, range: range)
        }
        storage.endEditing()
    }

    private func processStorageEdit(_ storage: NSTextStorage) {
        guard storage.editedMask.contains(.editedCharacters) else { return }
        let pending = pendingCharacterReplacement
        pendingCharacterReplacement = nil
        if syntaxSuspended, syntaxConfiguration != nil { syntaxForegroundIsStale = true }
        let repaired = storage.editedRange
        let delta = storage.changeInLength
        let attributesChanged = storage.editedMask.contains(.editedAttributes)
        let early = charactersBeforeAttributeRepair
        charactersBeforeAttributeRepair = nil
        guard repaired.location != NSNotFound, repaired.location >= 0,
              repaired.length >= max(0, delta), NSMaxRange(repaired) <= storage.length else {
            resetDocumentIndex(storage.string)
            sourceFolding?.invalidateUnlocatedEdit()
            if syntaxCoordinator != nil || syntaxPreparation != nil {
                installSyntaxHighlighting(syntaxConfiguration)
            } else {
                sourceFolding?.refresh()
            }
            updateGutter()
            findOwner?.documentChanged(in: self)
            return
        }
        let edited: NSRange
        if let early, early.delta == delta, early.range.location >= repaired.location,
           early.range.location <= NSMaxRange(repaired), early.range.length >= max(0, delta),
           early.range.length <= NSMaxRange(repaired) - early.range.location {
            edited = early.range
        } else {
            edited = repaired
        }
        let previousRange = NSRange(location: edited.location, length: edited.length - delta)
        let currentText = storage.mutableString
        // An enclosing range can contain another coalesced mutation. Borrow
        // a large proposed insertion only after proving the actual UTF-16.
        let proposed = pending.flatMap { edit in
            previousRange == edit.range && edit.originalLength == storage.length - delta ? edit : nil
        }
        let replacement: String
        let precise: CharacterReplacement?
        if let proposed, edited.length >= 8_192,
           Self.matchesCodeUnits(in: currentText, range: edited, proposed.inserted as NSString) {
            replacement = proposed.inserted
            precise = proposed
        } else {
            replacement = currentText.substring(with: edited)
            precise = proposed.flatMap { replacement.utf8.elementsEqual($0.inserted.utf8) ? $0 : nil }
        }
        // The edited range covers an entire paragraph on preloaded TextKit 2
        // storage. Recover the actual IME replacement from its pre-edit range
        // and the document-length delta, not from that paragraph-wide range.
        if let pending = composition?.pending,
           previousRange.location <= pending.range.location,
           NSMaxRange(previousRange) >= NSMaxRange(pending.range),
           storage.length >= pending.originalLength - pending.range.length {
            let insertedLength = storage.length - pending.originalLength + pending.range.length
            let insertedRange = NSRange(location: pending.range.location, length: insertedLength)
            if NSMaxRange(insertedRange) <= storage.length {
                composition?.changes.append(CompositionChange(
                    range: pending.range, removed: pending.removed,
                    inserted: currentText.substring(with: insertedRange)
                ))
                composition?.pending = nil
            }
        }
        if replacement.utf16.contains(0x000C) {
            hasFormFeed = true
        } else if hasFormFeed, precise?.removed.utf16.contains(0x000C) != false {
            hasFormFeed = currentText.range(of: "\u{000C}", options: .literal).location != NSNotFound
        }
        let previousParagraphCount = lineIndex?.lineCount
        let previousNativeOnlySeparators = lineIndex?.hasNativeOnlySeparators
        let oldLength = storage.length - delta
        let syntaxHasOldCoordinates = (syntaxGitLFIndex?.length ?? lineIndex?.length) == oldLength
        let start = syntaxCoordinator != nil && syntaxHasOldCoordinates ? syntaxPoint(at: previousRange.location) : nil
        let oldEnd = start != nil ? syntaxPoint(at: NSMaxRange(previousRange)) : nil
        if lineIndex?.length == oldLength,
           let changed = lineIndex?.replace(
               in: previousRange, replacementLength: edited.length,
               text: currentText
           ), let index = lineIndex {
            if let measured = measuredLineWidths, measured.font.isEqual(font) {
                measured.replace(changed, index: index, text: currentText)
            } else {
                measuredLineWidths = nil
            }
        } else {
            resetDocumentIndex(storage.string)
        }
        sourceLineRevision &+= 1
        // The parser needs immutable bytes, not a reconstructed attributed
        // document on every edit. Storage already owns the current string.
        if let preparation = syntaxPreparation {
            // Missing pre-edit points forbid interpolation. Replace only the
            // demand, not the document's parser owner or its pending lifetime.
            var source = preparation.source
            source.cancelCoordinates()
            preparation.delivery.cancel()
            syntaxPreparation = nil
            let text = storage.string
            source.root.replaceContent(text)
            source.coordinates = canShareNativeSyntaxCoordinates ? nil
                : .pending(Task { await SyntaxSourcePreparation.prepareCoordinates(text) })
            resumeSyntaxHighlighting(preparation: source)
        } else if let syntaxCoordinator {
            let source = storage.string
            if canShareNativeSyntaxCoordinates {
                syntaxGitLFIndex = nil
            } else if syntaxGitLFIndex?.length == oldLength {
                syntaxGitLFIndex?.replace(in: previousRange, replacementLength: edited.length, text: currentText)
            } else {
                syntaxGitLFIndex = NativeTextLineIndex(gitLF: source)
            }
            let edit: InputEdit?
            if let start, let oldEnd, let newEnd = syntaxPoint(at: NSMaxRange(edited)) {
                edit = InputEdit(startByte: previousRange.location * 2,
                                 oldEndByte: NSMaxRange(previousRange) * 2, newEndByte: NSMaxRange(edited) * 2,
                                 startPoint: start, oldEndPoint: oldEnd, newEndPoint: newEnd)
            } else {
                edit = nil
            }
            syntaxCoordinator.didChangeContent(source, edit: edit, in: previousRange,
                                               delta: delta, contentLength: storage.length)
        }
        sourceFolding?.edited(previousRange, replacementLength: edited.length)
        scheduleSyntaxViewport()
        updateGutter()
        if !isWrappingLines, let width = enclosingScrollView?.contentView.bounds.width {
            configureWrapping(false, viewportWidth: width)
        }
        storageCharactersDidChange(in: previousRange, replacement: replacement,
                                   nativeParagraphGeometryChanged: previousParagraphCount != lineIndex?.lineCount
                                       || previousNativeOnlySeparators != lineIndex?.hasNativeOnlySeparators)
        onCharacterEdit?(previousRange, replacement, precise)
        findOwner?.documentChanged(in: self, previousRange: previousRange, insertedLength: edited.length)
        // Native attributed replacements can replace paragraph styles without
        // changing the current width mode. Repair only the edited range.
        if attributesChanged, isTruncatingLongLines {
            applyLineBreakMode(.byTruncatingTail, to: storage, in: repaired)
        }
    }

    private static func matchesCodeUnits(in source: NSString, range: NSRange, _ expected: NSString) -> Bool {
        guard range.length == expected.length else { return false }
        let capacity = 8_192
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity * 2) { buffer in
            let actual = buffer.baseAddress!
            let proposed = actual + capacity
            for offset in stride(from: 0, to: range.length, by: capacity) {
                let count = min(capacity, range.length - offset)
                source.getCharacters(actual, range: NSRange(location: range.location + offset, length: count))
                expected.getCharacters(proposed, range: NSRange(location: offset, length: count))
                if memcmp(actual, proposed, count * 2) != 0 { return false }
            }
            return true
        }
    }

    /// Subclasses receive actual Undo/Redo and IME edits plus native paragraph
    /// changes, already measured by the shared incremental UTF-16 index.
    func storageCharactersDidChange(in previousRange: NSRange, replacement: String,
                                   nativeParagraphGeometryChanged: Bool) {}
}

/// A passive resize is not a request to reveal a different visual line's
/// caret. Keep the reader's position, except where the actual geometry clips
/// it or new text wrapping requires AppKit's vertical caret adjustment.
class NativeCodeClipView: NSClipView {
    private var resizeAnchor: (origin: NSPoint, preserveY: Bool)?
    private var caretRowBackdrop: NativeCaretRowBackdrop?

    func installCaretRowBackdrop() {
        guard caretRowBackdrop == nil, let documentView else { return }
        let backdrop = NativeCaretRowBackdrop(frame: .zero)
        backdrop.isHidden = true
        addSubview(backdrop, positioned: .below, relativeTo: documentView)
        caretRowBackdrop = backdrop
    }

    // Retire with the source, not a documentView override: AppKit reads
    // its native accessor from the concurrent scrolling event queue.
    fileprivate func removeCaretRowBackdrop(for editor: NativeCodeTextView) {
        guard documentView === editor else { return }
        caretRowBackdrop?.removeFromSuperview()
        caretRowBackdrop = nil
    }

    fileprivate func updateCaretRow(_ row: NSRect?, color: NSColor, for editor: NativeCodeTextView) {
        guard let backdrop = caretRowBackdrop, documentView === editor else { return }
        guard let row else {
            if !backdrop.isHidden { backdrop.isHidden = true }
            return
        }
        let frame = convert(row, from: editor)
        if backdrop.frame != frame { backdrop.frame = frame }
        backdrop.color = color
        if backdrop.isHidden { backdrop.isHidden = false }
    }

    @discardableResult
    func preservingReadingPosition<Result>(preserveY: Bool, _ finish: () -> Result) -> Result {
        resizeAnchor = (bounds.origin, preserveY)
        defer { resizeAnchor = nil }
        return finish()
    }

    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        let previous = bounds.origin
        super.setBoundsOrigin(newOrigin)
        if bounds.origin != previous { (documentView as? NativeCodeTextView)?.scheduleSyntaxViewport() }
    }

    override func scroll(to newOrigin: NSPoint) {
        let previous = bounds.origin
        defer {
            if bounds.origin != previous { (documentView as? NativeCodeTextView)?.scheduleSyntaxViewport() }
        }
        guard let anchor = resizeAnchor else {
            super.scroll(to: newOrigin)
            return
        }
        let wanted = NSPoint(x: anchor.origin.x, y: anchor.preserveY ? anchor.origin.y : newOrigin.y)
        super.scroll(to: constrainBoundsRect(NSRect(origin: wanted, size: bounds.size)).origin)
    }
}

/// Keeps a solid color under native glyphs, instead of making the text
/// compositor allocate a color backing surface for the whole editor.
private final class NativeCaretRowBackdrop: NSView {
    var color: NSColor = .clear {
        didSet { if oldValue != color { needsDisplay = true } }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = color.cgColor
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// TextKit 2 paints selection above the editor's background. Fill only
/// selected intersections here so ordinary glyphs keep their native colors.
private final class NativeFindMarks: NSView {
    private weak var editor: NativeCodeTextView?

    init(editor: NativeCodeTextView, clip: NSClipView) {
        self.editor = editor
        super.init(frame: clip.frame)
        setAccessibilityElement(false)
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        for event in [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)),
                                                   name: event, object: clip)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { NotificationCenter.default.removeObserver(self) }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let center = NotificationCenter.default
        for event in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            if let window { center.removeObserver(self, name: event, object: window) }
            if let newWindow {
                center.addObserver(self, selector: #selector(windowFocusChanged(_:)), name: event, object: newWindow)
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowFocusChanged(_ notification: Notification) { needsDisplay = true }

    @objc private func viewportChanged(_ notification: Notification) {
        if let clip = notification.object as? NSClipView, frame != clip.frame { frame = clip.frame }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let editor, let context = NSGraphicsContext.current?.cgContext else { return }
        let origin = convert(NSPoint.zero, from: editor)
        context.saveGState()
        context.translateBy(x: origin.x, y: origin.y)
        editor.drawFindMatches(in: editor.convert(dirtyRect, from: self), context: context, selectedOnly: true)
        context.restoreGState()
    }
}

/// Cached natural line widths, updated only for the rows affected by an edit.
@MainActor
final class NativeMeasuredLineWidths {
    nonisolated struct Prepared: Sendable {
        let length: Int
        let widths: [CGFloat]
        fileprivate let widest: WidestRows
        let widePrefixRows: Set<Int>
        /// Values above this bound mean overflow, never a claimed exact width.
        let measurementLimit: CGFloat
    }

    /// Count equal maxima so editing one widest row need not scan every other row.
    fileprivate nonisolated struct WidestRows: Sendable {
        var width: CGFloat = 0
        var count = 0

        mutating func include(_ candidate: CGFloat, count matching: Int = 1) {
            guard matching > 0 else { return }
            if candidate > width { self = Self(width: candidate, count: matching) }
            else if candidate == width { count += matching }
        }

        func replacing(_ removed: Int, with inserted: Self) -> Self? {
            guard count > removed || inserted.width >= width else { return nil }
            var retained = self
            retained.count -= removed
            retained.include(inserted.width, count: inserted.count)
            return retained
        }

        mutating func include(_ candidates: some Sequence<CGFloat>) {
            for candidate in candidates { include(candidate) }
        }
    }

    private nonisolated struct RowScan: Sendable {
        var widths: [CGFloat] = []
        var widest = WidestRows()
        var widePrefixRows: Set<Int> = []
    }

    init(font: NSFont, prepared: Prepared) {
        self.font = font
        widths = prepared.widths
        widest = prepared.widest
        widePrefixRows = prepared.widePrefixRows
        self.measurementLimit = prepared.measurementLimit
    }

    @concurrent static func prepareAsync(
        _ source: String, index: NativeTextLineIndex, descriptorData: Data, fontSize: CGFloat,
        tabInterval: CGFloat, measurementLimit: CGFloat
    ) async -> Prepared? {
        guard !Task.isCancelled else { return nil }
        let count = index.lineCount
        // Preserve CPU capacity for AppKit and the main actor even on small CI Macs.
        let availableWorkers = max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
        let workers = min(4, availableWorkers, max(1, count / 10_000))
        @Sendable func measureRows(_ rows: Range<Int>) -> RowScan? {
            guard !Task.isCancelled,
                  let descriptor = try? NSKeyedUnarchiver.unarchivedObject(
                    ofClass: NSFontDescriptor.self, from: descriptorData
                  ), let font = NSFont(descriptor: descriptor, size: fontSize) else { return nil }
            let result = scan(index: index, rows: rows, text: source as NSString, font: font,
                              tabInterval: tabInterval, measurementLimit: measurementLimit, cancellable: true)
            return Task.isCancelled ? nil : result
        }
        if workers == 1 {
            guard let result = measureRows(0..<count) else { return nil }
            return Prepared(length: index.length, widths: result.widths, widest: result.widest,
                            widePrefixRows: result.widePrefixRows, measurementLimit: measurementLimit)
        }

        // Each worker starts at its indexed row and walks the same ordered
        // line lengths; no second array of whole-document offsets is needed.
        return await withTaskGroup(of: (Int, RowScan?).self) { group in
            for worker in 0..<workers {
                let first = worker * count / workers, last = (worker + 1) * count / workers
                group.addTask { (worker, measureRows(first..<last)) }
            }
            var parts = Array(repeating: RowScan(), count: workers)
            for await (worker, result) in group {
                guard let result else { group.cancelAll(); return nil }
                parts[worker] = result
            }
            guard !Task.isCancelled else { return nil }
            var widths: [CGFloat] = []
            var widest = WidestRows()
            var widePrefixRows = Set<Int>()
            widths.reserveCapacity(count)
            for part in parts {
                widths.append(contentsOf: part.widths)
                widest.include(part.widest.width, count: part.widest.count)
                widePrefixRows.formUnion(part.widePrefixRows)
            }
            return Prepared(length: index.length, widths: widths, widest: widest,
                            widePrefixRows: widePrefixRows, measurementLimit: measurementLimit)
        }
    }

    nonisolated private static func scan(
        index: NativeTextLineIndex, rows: Range<Int>, text: NSString, font: NSFont,
        tabInterval: CGFloat, measurementLimit: CGFloat, cancellable: Bool = false
    ) -> RowScan {
        var result = RowScan()
        result.widths.reserveCapacity(rows.count)
        var cache: [String: CGFloat] = [:]
        var units = [UInt16](repeating: 0, count: 4_096)
        let fixedAdvance = font.isFixedPitch ? font.maximumAdvancement.width : nil
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let paragraph = NSParagraphStyle.default.mutableCopy() as! NSMutableParagraphStyle
        paragraph.defaultTabInterval = tabInterval
        let tabAttributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph]
        index.forEachLineRange(in: rows) { start, end in
            if cancellable, result.widths.count.isMultiple(of: 1_024), Task.isCancelled { return false }
            var provedPrefix = false
            let width = measure(start: start, end: end, text: text,
                                fixedAdvance: fixedAdvance, attributes: attributes,
                                tabAttributes: tabAttributes, cache: &cache, units: &units,
                                measurementLimit: measurementLimit, provedPrefix: &provedPrefix)
            if provedPrefix { result.widePrefixRows.insert(rows.lowerBound + result.widths.count) }
            result.widths.append(width)
            result.widest.include(width)
            return true
        }
        return result
    }
    let font: NSFont
    let measurementLimit: CGFloat
    private var widths: [CGFloat]
    private var widest: WidestRows
    private var excludedMaximum: (ranges: [Range<Int>], widest: WidestRows)?
    private(set) var widePrefixRows: Set<Int>
    var maximum: CGFloat { widest.width }
    var count: Int { widths.count }

    func maximum(excluding hidden: [Range<Int>]) -> CGFloat {
        guard !hidden.isEmpty else { return maximum }
        if let cached = excludedMaximum, cached.ranges == hidden { return cached.widest.width }
        var end = 0
        var widest = WidestRows()
        for range in hidden {
            if end < range.lowerBound { widest.include(widths[end..<range.lowerBound]) }
            end = range.upperBound
        }
        if end < widths.count { widest.include(widths[end...]) }
        excludedMaximum = (hidden, widest)
        return widest.width
    }

    func rowsExceeding(_ width: CGFloat) -> [Int] {
        widths.indices.filter { widths[$0] >= width }
    }

    init(index: NativeTextLineIndex, text: NSString, font: NSFont,
         measurementLimit: CGFloat = .greatestFiniteMagnitude) {
        self.font = font
        let prepared = Self.scan(index: index, rows: 0..<index.lineCount, text: text, font: font,
                                 tabInterval: NativeCodeTextView.tabInterval, measurementLimit: measurementLimit)
        widths = prepared.widths
        widest = prepared.widest
        widePrefixRows = prepared.widePrefixRows
        self.measurementLimit = measurementLimit
    }

    func replace(
        _ changed: (replaced: Range<Int>, inserted: Range<Int>),
        index: NativeTextLineIndex, text: NSString
    ) {
        let updated = Self.scan(index: index, rows: changed.inserted, text: text, font: font,
                                tabInterval: NativeCodeTextView.tabInterval, measurementLimit: measurementLimit)
        if let cached = excludedMaximum, changed.replaced.count == changed.inserted.count {
            // The same rows remain visible. Invalidate only if the last
            // visible row at the previous maximum disappeared.
            func isVisible(_ row: Int) -> Bool {
                var low = 0, high = cached.ranges.count
                while low < high {
                    let mid = (low + high) / 2
                    if cached.ranges[mid].upperBound <= row { low = mid + 1 } else { high = mid }
                }
                return low == cached.ranges.count || !cached.ranges[low].contains(row)
            }
            var removed = 0
            var inserted = WidestRows()
            for (offset, row) in changed.replaced.enumerated() where isVisible(row) {
                if widths[row] == cached.widest.width { removed += 1 }
                inserted.include(updated.widths[offset])
            }
            excludedMaximum = cached.widest.replacing(removed, with: inserted).map { (cached.ranges, $0) }
        } else {
            excludedMaximum = nil
        }
        let next: WidestRows?
        if changed.replaced.count == widths.count || updated.widest.width > widest.width {
            next = updated.widest
        } else {
            var removed = 0
            for width in widths[changed.replaced] where width == widest.width {
                removed += 1
                if removed == widest.count { break }
            }
            next = widest.replacing(removed, with: updated.widest)
        }
        widths.replaceSubrange(changed.replaced, with: updated.widths)
        if !widePrefixRows.isEmpty {
            let shift = changed.inserted.count - changed.replaced.count
            widePrefixRows = Set(widePrefixRows.compactMap { row in
                if row < changed.replaced.lowerBound { return row }
                return row >= changed.replaced.upperBound ? row + shift : nil
            })
        }
        widePrefixRows.formUnion(updated.widePrefixRows)
        if let next {
            widest = next
        } else {
            widest = WidestRows()
            widest.include(widths)
        }
    }

    nonisolated private static func measure(
        start: Int, end: Int, text: NSString, fixedAdvance: CGFloat?,
        attributes: [NSAttributedString.Key: Any], tabAttributes: [NSAttributedString.Key: Any],
        cache: inout [String: CGFloat], units: inout [UInt16], measurementLimit: CGFloat, provedPrefix: inout Bool
    ) -> CGFloat {
        guard start < end else { return 0 }
        var contentEnd = end
        if end > start {
            switch text.character(at: end - 1) {
            case 10:
                contentEnd -= 1
                if contentEnd > start && text.character(at: contentEnd - 1) == 13 {
                    contentEnd -= 1
                }
            case 13, 0x85, 0x2028, 0x2029:
                contentEnd -= 1
            default:
                break
            }
        }
        let length = contentEnd - start
        guard length > 0 else { return 0 }

        if length > SourceContentStorage.paragraphLimit, measurementLimit < .greatestFiniteMagnitude {
            // The file renderer shapes this exact first grapheme-safe segment as
            // one TextKit element. Its measured width alone can prove overflow at
            // this viewport, regardless of bidi, tabs or shaping in later pieces.
            // Never sum separately shaped widths or cap an accessible character.
            let prefix = SourceContentStorage.boundary(1, in: text, start: start, end: contentEnd)
            if start < prefix, prefix < contentEnd {
                let visible = measure(start: start, end: prefix, text: text, fixedAdvance: fixedAdvance,
                                      attributes: attributes, tabAttributes: tabAttributes,
                                      cache: &cache, units: &units, measurementLimit: .greatestFiniteMagnitude,
                                      provedPrefix: &provedPrefix)
                if visible > measurementLimit {
                    provedPrefix = true
                    return measurementLimit + 1
                }
            }
        }

        // Printable ASCII in a fixed-pitch font requires no glyph shaping.
        // Reuse one bounded buffer, not per-character Foundation calls.
        if let fixedAdvance {
            var ascii = true
            var position = start
            while position < contentEnd && ascii {
                let count = min(units.count, contentEnd - position)
                units.withUnsafeMutableBufferPointer {
                    text.getCharacters($0.baseAddress!,
                                       range: NSRange(location: position, length: count))
                }
                for unit in units.prefix(count) where unit < 32 || unit > 126 {
                    ascii = false
                    break
                }
                position += count
            }
            if ascii { return CGFloat(length) * fixedAdvance }
        }

        let line = text.substring(with: NSRange(location: start, length: length))
        // A rare paragraph whose first layout segment did not prove overflow
        // still receives the exact font measurement. Do not cache a many-MiB
        // normalized duplicate of a source line as a lookup key.
        if length > SourceContentStorage.paragraphLimit {
            let width = (line as NSString).size(withAttributes: line.contains("\t") ? tabAttributes : attributes).width
            return min(width, measurementLimit + 1)
        }
        // In a fixed-pitch font, substituting one printable ASCII digit for
        // another leaves each glyph advance, tab stop and the full shaped line
        // width unchanged. Reuse the exact CoreText result for code rows whose
        // numeric values differ; never sum separately shaped fragments.
        let key: String
        if fixedAdvance != nil, line.utf8.contains(where: { $0 >= 48 && $0 <= 57 }) {
            key = String(decoding: line.utf8.map { $0 >= 48 && $0 <= 57 ? 48 : $0 },
                         as: UTF8.self)
        } else {
            key = line
        }
        if let cached = cache[key] { return cached }
        let width = (line as NSString).size(
            withAttributes: line.contains("\t") ? tabAttributes : attributes
        ).width
        if cache.count < 4_096 { cache[key] = width }
        return width
    }
}

/// UTF-16 range conversion onto the actual TextKit 2 document.
extension NSTextRange {
    convenience init?(_ range: NSRange, in manager: NSTextContentManager) {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0,
              let start = manager.location(manager.documentRange.location, offsetBy: range.location),
              let end = manager.location(start, offsetBy: range.length) else { return nil }
        self.init(location: start, end: end)
    }
}

extension NSRange {
    init(_ range: NSTextRange, in manager: NSTextContentManager) {
        let start = manager.offset(from: manager.documentRange.location, to: range.location)
        let end = manager.offset(from: manager.documentRange.location, to: range.endLocation)
        self.init(location: start, length: end - start)
    }
}

extension NSTextLayoutManager {
    func enumerateTextLayoutFragments(in range: NSTextRange,
                                      using block: (NSTextLayoutFragment) -> Bool) {
        enumerateTextLayoutFragments(from: range.location) { fragment in
            if fragment.rangeInElement.location.compare(range.endLocation) != .orderedAscending {
                return false
            }
            return block(fragment)
        }
    }
}

extension NSTextContentManager {
    var length: Int { offset(from: documentRange.location, to: documentRange.endLocation) }

    func attributedString(in range: NSTextRange?) -> NSAttributedString? {
        guard let storage = (self as? NSTextContentStorage)?.textStorage else { return nil }
        guard let range else { return storage }
        if range.isEmpty { return nil }
        return storage.attributedSubstring(from: NSRange(range, in: self))
    }
}


@MainActor
final class NativeLineNumberGutter: NSView {
    weak var editor: NativeCodeTextView?
    static let horizontalPadding: CGFloat = 6
    static let foldWidth: CGFloat = 16
    private final class FoldButton: NSButton {
        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(visibleRect, cursor: .pointingHand)
        }
    }

    private var foldButtons: [Int: FoldButton] = [:]
    private var digitMetric: (font: NSFont, width: CGFloat)?
    var preferredWidth: CGFloat = 0

    fileprivate func width(for font: NSFont, digits: Int, includesFolding: Bool) -> CGFloat {
        // The document and viewport can change without changing digit metrics.
        let digitWidth: CGFloat
        if let digitMetric, digitMetric.font == font {
            digitWidth = digitMetric.width
        } else {
            let attributes: [NSAttributedString.Key: Any] = [.font: font]
            digitWidth = (0...9).map { (String($0) as NSString).size(withAttributes: attributes).width }.max() ?? 0
            digitMetric = (font, digitWidth)
        }
        return ceil(CGFloat(digits) * digitWidth + 2 * Self.horizontalPadding
                    + (includesFolding ? Self.foldWidth : 0))
    }
    var backgroundColor: NSColor = .textBackgroundColor {
        didSet { if backgroundColor != oldValue { needsDisplay = true } }
    }
    var textColor: NSColor = .secondaryLabelColor {
        didSet { if textColor != oldValue { needsDisplay = true } }
    }
    var selectedLineTextColor: NSColor = .labelColor {
        didSet { if selectedLineTextColor != oldValue { needsDisplay = true } }
    }
    var selectedLineHighlightColor: NSColor = .clear {
        didSet { if selectedLineHighlightColor != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        // AppKit may supply a parent's dirty region, so the fixed gutter
        // must never paint beyond its own bounds into the adjacent editor.
        let visible = dirtyRect.intersection(bounds)
        guard !visible.isNull else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: bounds).addClip()
        backgroundColor.setFill()
        visible.fill()
        drawLineNumbers(in: visible)
        NSColor.separatorColor.withAlphaComponent(0.1).setStroke()
        NSBezierPath.strokeLine(from: NSPoint(x: bounds.maxX - 0.5, y: visible.minY),
                                to: NSPoint(x: bounds.maxX - 0.5, y: visible.maxY))
    }

    @objc private func toggleFold(_ sender: NSButton) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        _ = editor?.sourceFolding?.toggle(header: sender.tag,
            recursive: flags.contains(.shift), surrounding: flags.contains(.option))
    }

    private func drawLineNumbers(in rect: NSRect) {
        guard let editor, let content = editor.textContentStorage,
              let layout = editor.textLayoutManager else { return }
        let font = editor.gutterNumberFont
        var visibleFolds = Set<Int>()
        defer {
            for (header, button) in foldButtons where !visibleFolds.contains(header) {
                button.removeFromSuperview()
                foldButtons.removeValue(forKey: header)
            }
        }
        let selection = editor.selectedRange()
        let firstSelectedRow = editor.lineNumber(atUTF16Offset: selection.location)
        let lastSelectedRow = editor.lineNumber(atUTF16Offset:
            selection.length == 0 ? selection.location : NSMaxRange(selection) - 1)
        func drawLine(_ number: Int, header: Int, at centerY: CGFloat, height: CGFloat) {
            let selected = number >= firstSelectedRow && number <= lastSelectedRow
            if selected && selection.length == 0 && editor.highlightSelectedLine {
                selectedLineHighlightColor.setFill()
                NSRect(x: 0, y: centerY - height / 2, width: bounds.width, height: height)
                    .intersection(rect).fill()
            }
            let label = NSAttributedString(string: String(number), attributes: [
                .font: font,
                .foregroundColor: selected && editor.highlightSelectedLine
                    ? selectedLineTextColor : textColor
            ])
            let size = label.size()
            let y = centerY - size.height / 2
            if y + size.height >= bounds.minY, y <= bounds.maxY {
                let foldSpace = editor.sourceFolding == nil ? 0 : Self.foldWidth
                if y + size.height >= rect.minY, y <= rect.maxY {
                    label.draw(at: NSPoint(x: bounds.maxX - foldSpace - size.width - Self.horizontalPadding, y: y))
                }
                if let source = editor.sourceFolding, source.region(atHeader: header) != nil {
                    visibleFolds.insert(header)
                    let button = foldButtons[header] ?? FoldButton()
                    if button.superview == nil {
                        button.isBordered = false
                        button.refusesFirstResponder = true
                        button.imagePosition = .imageOnly
                        button.target = self
                        button.action = #selector(toggleFold(_:))
                        addSubview(button)
                        foldButtons[header] = button
                    }
                    let collapsed = source.isCollapsed(header)
                    button.tag = header
                    button.setAccessibilityIdentifier("bailey.editor.fold.\(number)")
                    button.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down",
                                           accessibilityDescription: nil)
                    button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .medium)
                    button.contentTintColor = selected && editor.highlightSelectedLine
                        ? selectedLineTextColor : textColor
                    button.frame = NSRect(x: bounds.maxX - Self.foldWidth,
                                          y: centerY - 7, width: Self.foldWidth, height: 14)
                    let label = collapsed ? String(localized: "Unfold", table: "Editor") : String(localized: "Fold", table: "Editor")
                    button.setBaileyTooltip(label)
                    button.setAccessibilityLabel("\(label), \(number)")
                }
            }
        }
        if content.documentRange.isEmpty {
            // TextKit 2 has no paragraph to enumerate for an empty document.
            let height = ceil(NSLayoutManager().defaultLineHeight(for: editor.font ?? font))
            let centerY = bounds.maxY - height / 2
            drawLine(1, header: 0, at: centerY, height: height)
            return
        }
        guard let viewport = layout.textViewportLayoutController.viewportRange else { return }
        layout.enumerateTextLayoutFragments(in: viewport) { fragment in
            let offset = content.offset(from: content.documentRange.location,
                                        to: fragment.rangeInElement.location)
            // A trailing line break contributes a zero-length *second* native
            // line fragment: preserve its own visible line number.
            for (index, line) in fragment.textLineFragments.enumerated() {
                guard index == 0 || line.characterRange.length == 0 else { continue }
                let position = offset + line.characterRange.location
                if index == 0, content is SourceContentStorage, position < content.length,
                   let physical = editor.nativeLineRange(containingUTF16: position), physical.location != position {
                    continue    // A display slice continues the same physical source line.
                }
                let number = editor.lineNumber(atUTF16Offset: position)
                let point = editor.convert(NSPoint(x: 0,
                    y: fragment.layoutFragmentFrame.minY + line.typographicBounds.midY), to: self)
                drawLine(number, header: position, at: point.y, height: line.typographicBounds.height)
            }
            return true
        }
    }
}

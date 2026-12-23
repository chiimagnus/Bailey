import AppKit
import SwiftUI

/// One retained TextKit surface for a diff tab. Layout and gestures never
/// create a second editor document when SwiftUI moves the enclosing pane.
@MainActor
final class DiffNativeSurface: NSView, NSTextViewDelegate, MarkdownSourceNavigationDelegate {
    private(set) weak var diff: DiffTab?
    var canFocus: () -> Bool = { false }
    private var pendingFocus = false

    func requestFocus(_ focused: Bool) {
        pendingFocus = focused
        if focused { needsLayout = true }
    }

    private func focusIfRequested() {
        guard pendingFocus, canFocus(), NSApp.isActive, let window, window.isKeyWindow,
              let pane = [editPane, rightPane, unifiedPane, leftPane].compactMap({ $0 })
                .first(where: { !$0.isHidden }) else { return }
        if window.makeFirstResponder(pane.textView) { pendingFocus = false }
    }
    var onFocused: (() -> Void)?
    var onHunk: ((GitDiffHunk.Request) -> Void)?

    var onMarkdownLink: ((FileTab, MarkdownNavigation) async -> Bool)?
    weak var linkHoverStatus: LinkHoverStatus?
    private var rawNavigationInput: DiffSyntaxInput?
    private var navigationIndexes: [UUID: Task<MarkdownNavigationIndex?, Never>] = [:]
    private var navigationHoverTask: Task<Void, Never>?
    private var navigationAction: Task<Void, Never>?
    private weak var hoveredEditor: MarkdownNavigatingTextView?
    private var hoveredOffset: Int?

    private struct NavigationContext {
        let input: DiffSyntaxInput
        let before: Bool
        let offset: Int
        let sourceRange: NSRange
        let targetStart: Int
    }

    private func navigationContext(at offset: Int, in editor: MarkdownNavigatingTextView) -> NavigationContext? {
        guard let diff, !diff.isRetired, !diff.showsVersionPreview, diff.error == nil,
              let pane = visibleFindPanes.first(where: { $0.textView === editor }),
              offset >= 0, offset < (editor.textStorage?.length ?? 0) else { return nil }
        if pane === editPane {
            let path = diff.resolvedWorktreePath ?? diff.path
            guard MarkdownDocument.supports(path) else { return nil }
            if rawNavigationInput?.path != path {
                rawNavigationInput = DiffSyntaxInput(path: path, text: editor.string)
            }
            guard let input = rawNavigationInput else { return nil }
            return .init(input: input, before: false, offset: offset,
                         sourceRange: NSRange(location: 0, length: editor.textStorage?.length ?? 0), targetStart: 0)
        }
        guard let document = currentReviewDocument(for: pane),
              let row = DiffSideDocument.rowIndex(in: document.lineStartOffsets, at: offset),
              let slice = DiffSyntaxSlice.row(document, at: row),
              NSLocationInRange(offset, slice.target),
              let input = diff.syntaxInput(slice.side), MarkdownDocument.supports(input.path) else { return nil }
        return .init(input: input, before: slice.side == .old,
                     offset: slice.source.location + offset - slice.target.location,
                     sourceRange: slice.source, targetStart: slice.target.location)
    }

    /// Navigation and syntax must use exactly the projection installed in the
    /// visible pane. Editable Split is available only for a canonical baseline.
    private func currentReviewDocument(for pane: DiffCodePaneView) -> DiffSideDocument? {
        guard let diff, !pane.isHidden else { return nil }
        if pane === leftPane, diff.isEditing {
            guard let baseline = diff.editableBaseline, pane.renderedDisplayID == baseline.id else { return nil }
            return baseline.document
        }
        guard let display = diff.display, pane.renderedDisplayID == display.id,
              let review = display.review else { return nil }
        if pane === unifiedPane { return review.unified }
        if pane === leftPane { return review.layouts?.splitLeft }
        return pane === rightPane ? review.layouts?.splitRight : nil
    }

    private func navigationIndex(for input: DiffSyntaxInput) async -> MarkdownNavigationIndex? {
        if let existing = navigationIndexes[input.id] { return await existing.value }
        let task = Task(priority: .userInitiated) {
            try? await MarkdownDocument.parse(input.text).navigationIndex
        }
        navigationIndexes[input.id] = task
        return await task.value
    }

    private func currentNavigation(_ context: NavigationContext, at offset: Int,
                                   in editor: MarkdownNavigatingTextView) -> Bool {
        guard !Task.isCancelled, editor.window?.isKeyWindow == true,
              !editor.isHiddenOrHasHiddenAncestor, let current = navigationContext(at: offset, in: editor)
        else { return false }
        return current.input.id == context.input.id && current.offset == context.offset
            && current.before == context.before
    }

    private func navigationLink(_ index: MarkdownNavigationIndex, context: NavigationContext) -> MarkdownSourceLink? {
        if let link = index.link(at: context.offset) { return link }
        // Explicit Markdown links and bare external URLs need no speculative
        // file reads. Ambiguous bare filesystem tokens in a diff are not links.
        guard let link = index.candidate(at: context.offset, in: context.input.text as NSString),
              let url = link.action?.url, !url.isFileURL else { return nil }
        return link
    }

    func updateNavigationHover(at offset: Int, in editor: MarkdownNavigatingTextView) {
        guard onMarkdownLink != nil, let context = navigationContext(at: offset, in: editor) else {
            clearNavigationHover(in: editor)
            return
        }
        if hoveredEditor === editor, hoveredOffset == offset { return }
        if let former = hoveredEditor, former !== editor { clearNavigationHover(in: former) }
        hoveredEditor = editor
        hoveredOffset = offset
        editor.navigationHover = nil
        navigationHoverTask?.cancel()
        navigationHoverTask = Task { [weak self, weak editor] in
            guard let self, let editor, let index = await self.navigationIndex(for: context.input),
                  self.currentNavigation(context, at: offset, in: editor),
                  self.hoveredEditor === editor, self.hoveredOffset == offset,
                  let hit = self.navigationLink(index, context: context), let action = hit.action else { return }
            if action.url?.isFileURL == true && (context.before || self.diff?.source.hasWorktreeAfter != true) { return }
            let range = NSIntersectionRange(hit.range, context.sourceRange)
            guard range.length > 0 else { return }
            editor.navigationHover = .init(range: NSRange(location: context.targetStart + range.location - context.sourceRange.location,
                                                          length: range.length), action: action)
        }
    }

    func activateNavigation(at offset: Int, in editor: MarkdownNavigatingTextView) {
        guard let diff, let onMarkdownLink, canFocus(), let context = navigationContext(at: offset, in: editor)
        else { return }
        clearNavigationHover(in: editor)
        navigationAction?.cancel()
        navigationAction = Task { [weak self, weak diff, weak editor] in
            guard let self, let diff, let editor,
                  let index = await self.navigationIndex(for: context.input),
                  self.currentNavigation(context, at: offset, in: editor), self.canFocus(),
                  let link = self.navigationLink(index, context: context), var action = link.action else { return }
            if let url = action.url, url.scheme == nil,
               let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
               parts.path.isEmpty, let fragment = parts.fragment, !fragment.isEmpty {
                if editor === self.editPane?.textView {
                    guard let target = index.anchorTarget(fragment)?.sourceOffset else { return }
                    editor.setSelectedRange(NSRange(location: target, length: 0))
                    editor.scrollRangeToVisible(NSRange(location: target, length: 0))
                    return
                }
                // The target heading may be hidden by the diff projection.
                // Open the corresponding full source, not a fabricated row.
                var same = URLComponents()
                same.path = "./" + (context.input.path as NSString).lastPathComponent
                same.fragment = fragment
                guard let url = same.url else { return }
                action = .sourceURL(url)
            }
            guard let file = await diff.navigationVersionFile(before: context.before, input: context.input),
                  self.currentNavigation(context, at: offset, in: editor), self.canFocus() else { return }
            _ = await onMarkdownLink(file, action)
        }
    }

    func clearNavigationHover(in editor: MarkdownNavigatingTextView) {
        if hoveredEditor === editor {
            navigationHoverTask?.cancel()
            navigationHoverTask = nil
            hoveredEditor = nil
            hoveredOffset = nil
        }
        editor.navigationHover = nil
    }

    func invalidateSourceNavigation(in editor: MarkdownNavigatingTextView) {
        clearNavigationHover(in: editor)
        navigationAction?.cancel()
        navigationAction = nil
    }

    private func invalidateNavigationIndexes() {
        for task in navigationIndexes.values { task.cancel() }
        navigationIndexes.removeAll()
        rawNavigationInput = nil
        if let editor = hoveredEditor { clearNavigationHover(in: editor) }
        navigationAction?.cancel()
        navigationAction = nil
    }

    private var unifiedPane: DiffCodePaneView?
    private var leftPane: DiffCodePaneView?
    private var rightPane: DiffCodePaneView?
    private var divider: NSView?
    private var editPane: DiffCodePaneView?
    private weak var focusedFindPane: DiffCodePaneView?
    private var renderedEditRevision: UInt?
    private var renderedPaletteRevision: Int?
    private var renderedGhostSourceID: UUID?
    let visibleSyntax = DiffVisibleSyntax()
    private var syntaxViewportTask: Task<Void, Never>?
    fileprivate var isMovingBetweenHosts = false

    var hasMarkedText: Bool { editPane?.textView.hasMarkedText() == true }

    func awaitAcceptedEdits() async -> Bool { await editPane?.textView.awaitAcceptedEdits() ?? true }

    func setWorktreeEditable(_ editable: Bool) {
        guard let pane = editPane, pane.mode == .edit,
              pane.textView.isEditable != editable else { return }
        pane.textView.isEditable = editable
    }

    var editedText: String? {
        guard let diff, renderedEditRevision == diff.editBufferRevision else { return nil }
        return editPane?.textView.string
    }

    func restoreWorktreeText(_ text: String) -> Bool {
        guard let editor = editPane?.textView, let current = editedText,
              let ranges = NativeCodeTextView.changedTextRanges(from: current as NSString, to: text as NSString)
        else { return false }
        let replacement = (text as NSString).substring(with: ranges.new)
        let applied = editor.replaceDocumentText(in: ranges.old, with: replacement,
                                                 undoName: GitDiffHunk.Action.restore.title)
        if applied, window?.isKeyWindow == true { window?.makeFirstResponder(editor) }
        return applied
    }

    /// True tab/project closure, never a temporary SwiftUI dismantle.
    func retireNativeDocument() {
        cancelVisibleWork()
        visibleSyntax.onChange = nil
        onFocused = nil
        onHunk = nil
        onMarkdownLink = nil
        clearHunkActions()
        canFocus = { false }
        pendingFocus = false
        pendingViewportOffsets = []
        pendingAnchor = nil
        focusedFindPane = nil
        for pane in [editPane, unifiedPane, leftPane, rightPane].compactMap({ $0 }) {
            pane.retireNativeDocument()
            pane.removeFromSuperview()
        }
        divider?.removeFromSuperview()
        editPane = nil
        unifiedPane = nil
        leftPane = nil
        rightPane = nil
        divider = nil
        diff = nil
    }
    private var pendingAnchor: (oldLine: Int?, newLine: Int?)?
    private var didRevealInitialChange = false
    private var pendingFirstChangeRow: Int?

    /// The worktree is always one editable TextKit document. Unchanged
    /// paragraphs are folded in layout without replacing its backing string.
    private var showsEditor: Bool { diff?.isEditing == true }

    init(diff: DiffTab) {
        self.diff = diff.isRetired ? nil : diff
        super.init(frame: .zero)
        wantsLayer = true
        visibleSyntax.onChange = { [weak self] in self?.scheduleVisibleSyntax() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// AppKit may reset scroll offsets when SwiftUI reattaches a retained pane.
    private var pendingViewportOffsets: [(pane: DiffCodePaneView, origin: NSPoint)] = []

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow == nil {
            pendingViewportOffsets = [unifiedPane, leftPane, rightPane, editPane]
                .compactMap { pane in pane.map { ($0, $0.scrollView.contentView.bounds.origin) } }
            suspendVisibleSyntax()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if !pendingViewportOffsets.isEmpty { needsLayout = true }
            scheduleVisibleSyntax()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        suspendVisibleSyntax()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleVisibleSyntax()
    }

    private func cancelVisibleWork() {
        invalidateNavigationIndexes()
        syntaxViewportTask?.cancel()
        syntaxViewportTask = nil
        visibleSyntax.update([:])
    }

    func suspendVisibleSyntax() {
        cancelVisibleWork()
        for pane in [unifiedPane, leftPane, rightPane].compactMap({ $0 }) {
            pane.setReviewSyntax([])
        }
        editPane?.setGhostSyntax([:])
    }

    func scheduleVisibleSyntax() {
        guard syntaxViewportTask == nil, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        syntaxViewportTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.syntaxViewportTask = nil
            self.updateVisibleSyntax()
        }
    }

    private func updateVisibleSyntax() {
        guard let diff, window?.isVisible == true, !isHiddenOrHasHiddenAncestor else {
            suspendVisibleSyntax()
            return
        }
        let review = [unifiedPane, leftPane, rightPane].compactMap { $0 }.map { pane in
            let slices = currentReviewDocument(for: pane).map {
                DiffSyntaxSlice.review($0, visible: pane.textView.syntaxVisibleRanges())
            } ?? []
            return (pane, slices)
        }
        let input = Dictionary(uniqueKeysWithValues: [DiffSyntaxSide.old, .new, .editOld].compactMap { side in
            diff.syntaxInput(side).map { (side, $0) }
        })
        // The ghost ranges index the accepted old bytes, not the newest layout revision.
        let hasRenderedGhostSource = input[.editOld].map { $0.id == renderedGhostSourceID } == true
        let ghostLines = editPane?.isHidden == false && hasRenderedGhostSource
            ? editPane?.visibleGhostSyntax() ?? [] : []
        var needs: [UUID: DiffVisibleSyntax.Need] = [:]
        func include(_ range: NSRange, side: DiffSyntaxSide) {
            guard let source = input[side], let offsets = Range(range) else { return }
            needs[source.id, default: .init(input: source, ranges: [])].ranges.insert(integersIn: offsets)
        }
        for (_, slices) in review {
            for slice in slices { include(slice.source, side: slice.side) }
        }
        for ghost in ghostLines { include(ghost.source, side: .editOld) }
        let pair: DiffVisibleSyntax.Pair?
        if !diff.isEditing, let display = diff.display, display.review?.kind == .selectable,
           let old = input[.old], let new = input[.new], old.id != new.id,
           needs[old.id] != nil, needs[new.id] != nil {
            pair = .init(old: old, new: new, core: display.core)
        } else {
            pair = nil
        }
        visibleSyntax.update(needs, pair: pair)

        let theme = SyntaxHighlighting.theme
        let colored = needs.compactMapValues { need in
            visibleSyntax.published(for: need.input).map { published in
                SyntaxForegroundRun.resolve(published.captures, in: published.ranges) {
                    SyntaxHighlightCoordinator.themeColor(for: $0, theme: theme)
                }
            }
        }
        func runs(for side: DiffSyntaxSide) -> [SyntaxForegroundRun] {
            input[side].flatMap { colored[$0.id] } ?? []
        }
        for (pane, slices) in review {
            pane.setReviewSyntax(slices.flatMap { $0.project(runs(for: $0.side)) })
        }
        let old = runs(for: .editOld)
        var ghosts: [Int: [SyntaxForegroundRun]] = [:]
        for ghost in ghostLines {
            let line = DiffSyntaxSlice(side: .editOld, source: ghost.source,
                                       target: NSRange(location: 0, length: ghost.source.length))
            ghosts[ghost.line] = line.project(old)
        }
        editPane?.setGhostSyntax(ghosts)
    }

    private func restorePendingViewports() {
        guard window != nil, bounds.width > 0, bounds.height > 0,
              !pendingViewportOffsets.isEmpty else { return }
        let offsets = pendingViewportOffsets
        pendingViewportOffsets = []
        for (pane, origin) in offsets {
            pane.layoutSubtreeIfNeeded()
            pane.scrollView.layoutSubtreeIfNeeded()
            pane.textView.layoutSubtreeIfNeeded()
            let scroll = pane.scrollView
            scroll.contentView.setBoundsOrigin(origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    override func layout() {
        super.layout()
        let editing = showsEditor
        let canonical = editing && diff?.showsCanonicalComparison == true
        let paired = editing && ((canonical && diff?.display != nil)
            || (diff?.preferences.diffStyle == .split && diff?.editableBaseline != nil))
        let half = floor((bounds.width - 1) / 2)
        let leftFrame = CGRect(x: 0, y: 0, width: half, height: bounds.height)
        unifiedPane?.frame = canonical && paired ? leftFrame : bounds
        editPane?.frame = paired
            ? CGRect(x: half + 1, y: 0, width: max(0, bounds.width - half - 1),
                     height: bounds.height) : bounds
        if paired {
            leftPane?.frame = leftFrame
            divider?.frame = CGRect(x: half, y: 0, width: 1, height: bounds.height)
        }
        if let leftPane, let rightPane, let divider, !editing {
            let leftWidth = floor((bounds.width - 1) / 2)
            leftPane.frame = CGRect(x: 0, y: 0, width: leftWidth, height: bounds.height)
            divider.frame = CGRect(x: leftWidth, y: 0, width: 1, height: bounds.height)
            rightPane.frame = CGRect(
                x: leftWidth + 1, y: 0, width: max(0, bounds.width - leftWidth - 1),
                height: bounds.height
            )
        }
        if bounds.width > 0, bounds.height > 0 {
            alignVisibleRows()
            restorePendingViewports()
            if let diff, let offset = diff.pendingLinkedSourceOffset, diff.source.isPlainRevision,
               let pane = editPane, !pane.isHidden {
                diff.pendingLinkedSourceOffset = nil
                let range = NSRange(location: offset, length: 0)
                pane.textView.setSelectedRange(range)
                pane.textView.scrollRangeToVisible(range)
            }
            if let row = pendingFirstChangeRow, let pane = editPane, !pane.isHidden {
                pane.layoutSubtreeIfNeeded()
                pane.scrollToRow(row)
                if let leftPane, !leftPane.isHidden {
                    leftPane.layoutSubtreeIfNeeded()
                    leftPane.setScrollOffset(pane.scrollOffset)
                }
                let rowHeight = DiffTypography.paragraphStyle(for: TerminalFont.editor())
                    .maximumLineHeight
                let visibleRows = Int(pane.scrollView.contentView.bounds.height / max(1, rowHeight))
                if row < visibleRows || (pane.scrollOffset.y > 1
                    && (leftPane?.isHidden != false
                        || abs((leftPane?.scrollOffset.y ?? 0) - pane.scrollOffset.y) < 2)) {
                    pendingFirstChangeRow = nil
                }
            }
        }
        focusIfRequested()
        scheduleVisibleSyntax()
    }

    /// Both columns measure their actual native visual rows. Reserve the
    /// maximum height for each shared Git slot, including editable filler rows.
    private func alignVisibleRows() {
        let panes = visibleFindPanes
        guard let left = leftPane, !left.isHidden,
              let right = showsEditor ? editPane : rightPane, !right.isHidden else {
            for pane in panes { pane.alignRows([:], height: nil) }
            return
        }
        left.layoutSubtreeIfNeeded()
        right.layoutSubtreeIfNeeded()
        guard left.projectedRowCount == right.projectedRowCount else {
            left.alignRows([:], height: nil)
            right.alignRows([:], height: nil)
            return
        }
        let old = left.naturalExpandedRows(), new = right.naturalExpandedRows()
        let shared = old.merging(new, uniquingKeysWith: max)
        func padding(_ local: [Int: Int]) -> [Int: Int] {
            shared.reduce(into: [:]) { result, entry in
                let extra = entry.value - (local[entry.key] ?? 0)
                if extra > 0 { result[entry.key] = extra }
            }
        }
        let oldPadding = padding(old), newPadding = padding(new)
        let height = max(left.heightForAlignment(oldPadding) ?? 0, right.heightForAlignment(newPadding) ?? 0)
        left.alignRows(oldPadding, height: height)
        right.alignRows(newPadding, height: height)
        left.layoutSubtreeIfNeeded()
        right.layoutSubtreeIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        diff?.refreshNativeAppearance()
    }

    func rememberScrollAnchor() {
        guard let diff else { return }
        if diff.isEditing {
            if let row = editPane?.firstVisibleRowIndex { pendingAnchor = (nil, row + 1) }
            return
        }
        guard let review = diff.display?.review else { return }
        let split = diff.preferences.diffStyle == .split ? review.layouts : nil
        let pane = split == nil ? unifiedPane : rightPane
        let rows = split?.splitRight.rows ?? review.unified.rows
        guard let index = pane?.firstVisibleRowIndex, index < rows.count else { return }
        for row in rows[index...] where row.oldLine != nil || row.newLine != nil {
            pendingAnchor = (row.oldLine, row.newLine)
            return
        }
    }

    func render() {
        guard let diff else { return }
        let font = TerminalFont.editor()
        let style = DiffTypography.paragraphStyle(for: font)
        let settings = AppSettings.shared
        let longLineDisplayWidth = settings.longLineDisplayWidth
        let wrapLines = settings.editorWrapMode.wraps(path: diff.path)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette = EditorPalette.theme(dark: dark)
        let editing = showsEditor
        let folds = editing && !diff.showsCanonicalComparison ? diff.editFolds : []
        let split = diff.preferences.diffStyle == .split
        let plain = diff.source.isPlainRevision
        let canonical = editing && diff.showsCanonicalComparison && diff.display?.review != nil
        let editableSplit = editing && split && !diff.showsCanonicalComparison && diff.editableBaseline != nil
        let reviewLayouts = !editing && split && !plain ? diff.display?.review?.layouts : nil
        let reviewSplit = reviewLayouts != nil

        if !editableSplit { editPane?.onScroll = nil }
        if !reviewSplit { rightPane?.onScroll = nil }
        if !editableSplit && !reviewSplit { leftPane?.onScroll = nil }

        if plain {
            // A historical revision is an actual read-only document, not a diff
            // whose every line should be colored as an insertion.
            let pane = editPane ?? makeSourcePane(mode: .revision)
            pane.applyTypography(font: font, paragraphStyle: style, textColor: palette.text,
                                 longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
            loadSourceText(diff.newContent, revision: diff.editBufferRevision,
                           path: diff.path, into: pane)
        } else if editing {
            let pane = editPane ?? makeSourcePane(mode: .edit)
            pane.applyTypography(font: font, paragraphStyle: style, textColor: palette.text,
                                 longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
            pane.textView.insertionPointColor = palette.insertionPoint
            pane.textView.isEditable = diff.isEditableNow
            loadSourceText(diff.editedNewContent, revision: diff.editBufferRevision,
                           path: diff.resolvedWorktreePath ?? diff.path, into: pane)
            pane.setEditingFolds(folds, baseDecorations: diff.editDecorations,
                                 revision: diff.editPresentationRevision)
            renderedGhostSourceID = diff.syntaxInput(.editOld)?.id
            if diff.showsCanonicalComparison, let display = diff.display,
               let review = display.review {
                let pane = unifiedPane ?? makeUnifiedPane()
                apply(review.unified,
                      id: display.id, to: pane, font: font, style: style, palette: palette,
                      longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
                _ = ensureDivider()
            }
            if editableSplit, let baseline = diff.editableBaseline {
                let left = leftPane ?? makeSplitPane(side: .oldOnly)
                apply(baseline.document,
                      id: baseline.id, to: left, font: font, style: style, palette: palette,
                      longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
                _ = ensureDivider()
                left.onScroll = { [weak pane] offset in pane?.setScrollOffset(offset) }
                pane.onScroll = { [weak left] offset in left?.setScrollOffset(offset) }
                left.setScrollOffset(pane.scrollOffset)
            }
            if let anchor = pendingAnchor, let line = anchor.newLine {
                pendingAnchor = nil
                didRevealInitialChange = true
                pane.scrollToRow(max(0, line - 1))
            } else if !didRevealInitialChange, !diff.isDirty,
                      !diff.editDecorations.rows.isEmpty {
                didRevealInitialChange = true
                let firstAdded = diff.editDecorations.rows.firstIndex { $0.kind == .added }
                let firstDeleted = diff.editDecorations.ghostsByAnchor.keys.min()
                if let row = [firstAdded, firstDeleted].compactMap({ $0 }).min() {
                    pendingFirstChangeRow = max(0, row - 3)
                }
            }
        } else if let display = diff.display, let review = display.review {
            if let layouts = reviewLayouts {
                let left = leftPane ?? makeSplitPane(side: .oldOnly)
                let right = rightPane ?? makeSplitPane(side: .newOnly)
                _ = ensureDivider()
                apply(layouts.splitLeft,
                      id: display.id, to: left, font: font, style: style, palette: palette,
                      longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
                apply(layouts.splitRight,
                      id: display.id, to: right, font: font, style: style, palette: palette,
                      longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
                left.onScroll = { [weak right] offset in right?.setScrollOffset(offset) }
                right.onScroll = { [weak left] offset in left?.setScrollOffset(offset) }
                restoreAnchor(to: right, rows: layouts.splitRight.rows)
                left.setScrollOffset(right.scrollOffset)
            } else {
                let pane = unifiedPane ?? makeUnifiedPane()
                apply(review.unified,
                      id: display.id, to: pane, font: font, style: style, palette: palette,
                      longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
                restoreAnchor(to: pane, rows: review.unified.rows)
            }
        }

        unifiedPane?.isHidden = editing ? !canonical : reviewSplit || plain
        leftPane?.isHidden = editing ? !editableSplit : !reviewSplit
        rightPane?.isHidden = !reviewSplit
        divider?.isHidden = editing ? !(canonical || editableSplit) : !reviewSplit
        editPane?.isHidden = !(editing || plain)
        if let id = diff.display?.id {
            unifiedPane?.discardStaleReviewRows(keeping: id)
            rightPane?.discardStaleReviewRows(keeping: id)
        }
        if let leftID = (editing ? diff.editableBaseline?.id : nil) ?? diff.display?.id {
            leftPane?.discardStaleReviewRows(keeping: leftID)
        }
        let activeIDs = Set([diff.syntaxInput(.old)?.id, diff.syntaxInput(.new)?.id,
                             diff.syntaxInput(.editOld)?.id, rawNavigationInput?.id].compactMap { $0 })
        for id in Array(navigationIndexes.keys) where !activeIDs.contains(id) {
            navigationIndexes.removeValue(forKey: id)?.cancel()
        }
        for pane in visibleFindPanes {
            pane.textView.navigationCoordinator = onMarkdownLink != nil && [diff.path, diff.origPath ?? diff.path].contains(where: MarkdownDocument.supports) ? self : nil
            pane.textView.linkHoverStatus = linkHoverStatus
            pane.textView.hoverWorkspace = diff.workspaceIdentity
        }
        updateHunkActions(editing: editing, split: reviewSplit)
        if let divider {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                divider.layer?.backgroundColor = Theme.divider.cgColor
            }
        }

        if diff.textFind.isPresented {
            let visible = visibleFindPanes
            if let target = diff.textFind.target,
               !visible.contains(where: { $0.textView === target }) {
                diff.textFind.detach()
            }
            if diff.textFind.target == nil,
               let pane = visible.first(where: { $0 === focusedFindPane }) ?? visible.first {
                diff.textFind.attach(to: pane.textView)
            }
        }
        let paletteRevision = Theme.changes.revision
        if renderedPaletteRevision != paletteRevision {
            renderedPaletteRevision = paletteRevision
            for pane in [editPane, unifiedPane, leftPane, rightPane].compactMap({ $0 }) {
                pane.invalidatePaletteDrawing()
            }
        }
        needsLayout = true
        scheduleVisibleSyntax()
    }

    func clearHunkActions() {
        for pane in [editPane, unifiedPane, leftPane, rightPane].compactMap({ $0 }) {
            pane.clearHunkActions()
        }
    }

    private func updateHunkActions(editing: Bool, split: Bool) {
        let preferred = editing ? editPane : (split ? rightPane : unifiedPane)
        for pane in [editPane, unifiedPane, leftPane, rightPane].compactMap({ $0 }) {
            if let onHunk, let diff, let snapshot = diff.hunkSnapshot, let display = diff.display,
               !display.hunks.isEmpty, pane === preferred, !pane.isHidden {
                let id = snapshot.id
                let displayID = display.id
                pane.setHunkActions(snapshotID: id, displayID: displayID, actions: snapshot.actions,
                                    hunks: display.hunks, splitBaselineRows: split ? display.review?.layouts?.splitLeft.rows : nil) { [weak diff] action, hunk in
                    guard let diff, diff.display?.id == displayID,
                          let request = diff.hunkRequest(action, hunk: hunk),
                          request.snapshot.id == id else { return }
                    onHunk(request)
                }
            } else {
                pane.clearHunkActions()
            }
        }
    }

    /// Both a historical source and a live worktree use the same native
    /// source editor and token provider; only the write permission differs.
    private func loadSourceText(_ text: String, revision: UInt, path: String,
                                into pane: DiffCodePaneView) {
        if renderedEditRevision != revision {
            invalidateNavigationIndexes()
            renderedEditRevision = revision
            let onEdit = pane.textView.onCharacterEdit
            pane.textView.onCharacterEdit = nil
            pane.setEditBufferText(text)
            pane.textView.onCharacterEdit = onEdit
        }
        pane.textView.updateSyntaxHighlighting(for: path)
    }

    func detachFind() { diff?.textFind.detach() }

    private var visibleFindPanes: [DiffCodePaneView] {
        [editPane, rightPane, unifiedPane, leftPane].compactMap { $0 }.filter { !$0.isHidden }
    }

    func presentFind(replacing: Bool = false) {
        guard let diff else { return }
        if replacing {
            guard diff.isEditing, diff.isEditableNow, let editPane, !editPane.isHidden else { return }
            focusedFindPane = editPane
            diff.textFind.attach(to: editPane.textView)
        } else {
            let visible = visibleFindPanes
            guard let pane = visible.first(where: { $0 === focusedFindPane }) ?? visible.first else { return }
            diff.textFind.attach(to: pane.textView)
        }
        diff.textFind.present(replacing: replacing)
    }

    private func makePane(mode: DiffCodePaneView.Mode, gutter: DiffGutterLayout) -> DiffCodePaneView {
        let pane = DiffCodePaneView(mode: mode, gutterLayout: gutter)
        pane.textView.onBecomeFirstResponder = { [weak self, weak pane] in
            guard let self, let pane else { return }
            self.focusedFindPane = pane
            if let find = self.diff?.textFind, find.isPresented {
                find.attach(to: pane.textView)
                if !pane.textView.isEditable { find.showsReplace = false }
            }
            if pane.mode == .edit { self.diff?.setEditorActive(true) }
            self.onFocused?()
            pane.updateHunkControls(caretIsFocused: true)
        }
        pane.textView.onResignFirstResponder = { [weak self, weak pane] in
            guard let self, let pane else { return }
            pane.updateHunkControls(caretIsFocused: false)
            if pane.mode == .edit {
                if !self.isMovingBetweenHosts { self.diff?.autoSaveOnFocusLoss() }
                self.diff?.setEditorActive(false)
            }
        }
        pane.onExpandCollapsedRun = { [weak self] run in self?.diff?.expandRun(run) }
        pane.onSyntaxViewportChange = { [weak self] in self?.scheduleVisibleSyntax() }
        pane.onRowGeometryInvalidated = { [weak self] in
            guard let self, self.leftPane?.isHidden == false else { return }
            self.needsLayout = true
        }
        addSubview(pane)
        return pane
    }

    private func makeSourcePane(mode: DiffCodePaneView.Mode) -> DiffCodePaneView {
        let pane = makePane(mode: mode, gutter: .single)
        pane.textView.setAccessibilityIdentifier("bailey.diff.worktree")
        if mode == .edit {
            pane.textView.onCharacterEdit = { [weak self] range, replacement, precise in
                self?.editTextDidChange(previousRange: range, replacement: replacement, precise: precise)
            }
            pane.textView.onPendingEditingChanged = { [weak self] active in self?.diff?.setHasQueuedNativeEdit(active) }
            pane.textView.delegate = self
        }
        editPane = pane
        return pane
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        guard view === editPane?.textView else { return nil }
        return editPane?.textView.undoManager
    }

    private func makeUnifiedPane() -> DiffCodePaneView {
        let pane = makePane(mode: .review, gutter: .single)
        pane.textView.setAccessibilityIdentifier("bailey.diff.canonical")
        unifiedPane = pane
        return pane
    }

    private func makeSplitPane(side: DiffGutterLayout) -> DiffCodePaneView {
        let pane = makePane(mode: .review, gutter: side)
        pane.textView.setAccessibilityIdentifier(
            side == .oldOnly ? "bailey.diff.baseline" : "bailey.diff.readonly-new"
        )
        if side == .oldOnly {
            leftPane = pane
        } else {
            rightPane = pane
        }
        return pane
    }

    private func ensureDivider() -> NSView {
        if let divider { return divider }
        let view = NSView()
        view.wantsLayer = true
        addSubview(view)
        divider = view
        return view
    }

    private func apply(
        _ document: DiffSideDocument, id: UUID,
        to pane: DiffCodePaneView, font: NSFont, style: NSParagraphStyle,
        palette: EditorPalette, longLineDisplayWidth: LongLineDisplayWidth, wrapLines: Bool = false
    ) {
        if pane.renderedDisplayID != id { invalidateSourceNavigation(in: pane.textView) }
        pane.presentReview(document, id: id, font: font, paragraphStyle: style, color: palette.text,
                           longLineDisplayWidth: longLineDisplayWidth, wrapLines: wrapLines)
    }

    private func restoreAnchor(to pane: DiffCodePaneView, rows: [DiffRow]) {
        guard let anchor = pendingAnchor else { return }
        pendingAnchor = nil
        if let index = rows.firstIndex(where: { row in
            if let line = anchor.newLine, let next = row.newLine { return next >= line }
            if let line = anchor.oldLine, let old = row.oldLine { return old >= line }
            return false
        }) {
            pane.scrollToRow(index)
        }
    }

    private func editTextDidChange(previousRange: NSRange, replacement: String,
                                   precise: NativeCodeTextView.CharacterReplacement?) {
        guard let diff, diff.isEditing else { return }
        invalidateNavigationIndexes()
        let removed = precise?.removed ?? (previousRange.length == 0 ? "" : nil)
        editPane?.applyLiveNativeEdit(previousRange: previousRange, replacement: replacement)
        diff.nativeTextDidChange(previousRange: previousRange, removed: removed, replacement: replacement,
                                 acceptedReplay: editPane?.textView.replayingAcceptedInput == true)
    }

}

/// Each presentation mounts the one tab-owned surface. An older host may be
/// dismantled after its replacement already owns the document.
final class DiffSurfaceMount: NSView {
    private(set) weak var surface: DiffNativeSurface?

    func attach(_ surface: DiffNativeSurface) {
        self.surface = surface
        surface.isMovingBetweenHosts = true
        defer { surface.isMovingBetweenHosts = false }
        surface.removeFromSuperview()
        surface.frame = bounds
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
    }

    func detach() {
        guard let surface, surface.superview === self else { return }
        surface.isMovingBetweenHosts = true
        defer { surface.isMovingBetweenHosts = false }
        surface.onFocused = nil
        surface.onHunk = nil
        surface.onMarkdownLink = nil
        surface.linkHoverStatus = nil
        surface.clearHunkActions()
        surface.canFocus = { false }
        surface.requestFocus(false)
        surface.suspendVisibleSyntax()
        surface.detachFind()
        surface.removeFromSuperview()
    }
}

/// SwiftUI owns only the mount, never the native diff document and undo stack.
struct DiffNativeRoot: NSViewRepresentable {
    let diff: DiffTab
    var isFocused = false
    var canFocus: () -> Bool = { true }
    var onFocused: () -> Void = {}
    var onHunk: ((GitDiffHunk.Request) -> Void)?
    var onMarkdownLink: ((FileTab, MarkdownNavigation) async -> Bool)?
    @Environment(\.linkHoverStatus) private var linkHoverStatus

    final class Coordinator {
        var wasFocused = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DiffSurfaceMount {
        let mount = DiffSurfaceMount()
        mount.attach(diff.mountNativeSurface())
        return mount
    }

    func updateNSView(_ mount: DiffSurfaceMount, context: Context) {
        guard let view = mount.surface, view.superview === mount else { return }
        view.canFocus = canFocus
        view.onFocused = onFocused
        view.onHunk = onHunk
        view.onMarkdownLink = onMarkdownLink
        view.linkHoverStatus = linkHoverStatus
        view.render()
        if isFocused != context.coordinator.wasFocused { view.requestFocus(isFocused && !diff.textFind.isPresented) }
        context.coordinator.wasFocused = isFocused
    }

    static func dismantleNSView(_ mount: DiffSurfaceMount, coordinator: Coordinator) {
        mount.detach()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: DiffSurfaceMount, context: Context
    ) -> CGSize? {
        CGSize(
            width: proposal.width ?? nsView.frame.width,
            height: proposal.height ?? nsView.frame.height
        )
    }
}

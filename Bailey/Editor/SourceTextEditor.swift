import AppKit
import SwiftUI

/// Scroll offset and cursor position of a file tab's editor, kept on the
/// `FileTab` so it survives tab switches, and in the session snapshot so it
/// survives relaunches. Optional fields represent state not yet captured.
nonisolated struct EditorState: Codable, Equatable, Sendable {
    var selectionLocation: Int?
    var selectionLength: Int?
    var scrollX: Double?
    var scrollY: Double?
}

/// Editor colors derived from the selected ghostty theme (`Theme.background`
/// is the same color, so the editor blends into the window). Selection color
/// is not included: NSTextView uses the system selection color.
struct EditorPalette: Equatable {
    var text: NSColor
    var background: NSColor
    var insertionPoint: NSColor
    var lineHighlight: NSColor
    var gutterText: NSColor

    static func theme(dark: Bool) -> EditorPalette {
        let theme = Theme.terminal(dark: dark)
        return EditorPalette(
            text: theme.foregroundNSColor,
            background: theme.backgroundNSColor,
            insertionPoint: theme.accentNSColor,
            lineHighlight: theme.surfaceNSColor(elevation: 0.04),
            gutterText: theme.surfaceNSColor(elevation: 0.3)
        )
    }
}

/// Native NSTextView wrapped for SwiftUI: plain-text editing with line numbers.
/// Edits mutate the tab-owned native storage. Find is a pane-local overlay;
/// the tab retains scroll/cursor state and the native editor across remounts.
struct SourceTextEditor: NSViewRepresentable {
    @Environment(\.linkHoverStatus) private var linkHoverStatus
    let file: FileTab
    let document: FileTab.NativeDocument
    let font: NSFont
    let palette: EditorPalette
    let wrapLines: Bool
    var longLineDisplayWidth: LongLineDisplayWidth = .standard
    var isFocused: Bool = true
    var canFocus: () -> Bool = { true }
    var onFocused: () -> Void = {}
    var resourceDirectory: String? = nil
    var onMarkdownNavigation: ((MarkdownNavigation) async -> Bool)? = nil
    var onFileHistory: (() -> Void)?

    private var onResignFirstResponder: () -> Void {
        { [weak file] in
            guard let file, !file.showsFilePreview else { return }
            file.autoSaveOnFocusLoss()
        }
    }

    func makeCoordinator() -> Coordinator {
        let isCurrent = file.nativeDocument?.storage === document.storage
        if isCurrent, let coordinator = file.editorCoordinator,
           coordinator.revision == file.reloadRevision {
            return coordinator
        }
        let coordinator = Coordinator(file: file)
        if isCurrent { file.editorCoordinator = coordinator }
        return coordinator
    }

    func makeNSView(context: Context) -> NSView {
        guard file.nativeDocument?.storage === document.storage else { return NSView() }
        let scrollView = context.coordinator.scrollView ?? makeScrollView(coordinator: context.coordinator)
        let textView = scrollView.documentView as? FocusReportingTextView
        textView?.onBecomeFirstResponder = nil
        textView?.onResignFirstResponder = nil
        let container = SourceEditorContainer(scrollView: scrollView, sourceChanges: file.sourceGitChanges)
        if let textView {
            textView.onBecomeFirstResponder = onFocused
            textView.onResignFirstResponder = onResignFirstResponder
            textView.onFileHistory = onFileHistory
            textView.linkHoverStatus = linkHoverStatus
            textView.hoverWorkspace = file.workspaceIdentity
            context.coordinator.bindNavigation(file.canPreviewMarkdown ? onMarkdownNavigation : nil, directory: resourceDirectory, to: textView)
            apply(to: textView, scrollView: scrollView)
        }
        context.coordinator.wasFocused = isFocused
        file.editorView = scrollView
        if file.pendingMarkdownSource != nil, let restorable = scrollView as? RestorableScrollView {
            let restoreSavedPosition = restorable.restoreOnFirstLayout
            restorable.restoreOnFirstLayout = { [weak coordinator = context.coordinator] in
                if coordinator?.consumePendingMarkdownSource() != true {
                    restoreSavedPosition?()
                }
            }
        }
        if let textView {
            file.textFind.attach(to: textView)
            file.sourceGitChanges.attach(to: textView)
        }
        container.focusOnAttach = isFocused && !file.textFind.isPresented
        container.canFocus = canFocus
        return container
    }

    private func makeScrollView(coordinator: Coordinator) -> NativeEditorScrollView {
        let scrollView = RestorableScrollView()
        let clip = NativeCodeClipView()
        scrollView.contentView = clip
        document.contentStorage.wrapsLongParagraphs = wrapLines || longLineDisplayWidth == .showAll
        let textView = FocusReportingTextView(contentStorage: document.contentStorage,
                                              undoManager: document.undoManager)
        if let snapshot = file.preparedLineWidths {
            if snapshot.font.isEqual(font) {
                _ = textView.installPreparedLineWidths(snapshot.widths, font: font)
            }
            file.preparedLineWidths = nil
        }
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = textView
        clip.installCaretRowBackdrop()

        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        // The window uses a full-size content view, so automatic insets
        // would add a titlebar-height top inset that misaligns the gutter
        // numbers against the text by one line.
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets()
        // Keep the scrolling text inside its pane, beside the fixed gutter.
        scrollView.clipsToBounds = true

        // Configure typography before first layout: restyling after layout
        // can leave stale fragments and incorrect gutter numbering.
        textView.showsLineNumbers = true
        textView.highlightSelectedLine = true
        apply(to: textView, scrollView: scrollView)

        // Mount the accepted source's running syntax owner when it exists.
        // Colors are rendering attributes; the file storage and font stay native.
        textView.updateSyntaxHighlighting(for: file.path, preparation: file.takeSourceSyntaxPreparation())

        // Captured before the coordinator attaches, because its scroll
        // observer starts overwriting `editorState` immediately.
        let state = file.editorState
        if let location = state.selectionLocation {
            let limit = textView.textStorage?.length ?? 0
            let start = min(max(0, location), limit)
            let length = min(max(0, state.selectionLength ?? 0), limit - start)
            textView.setSelectedRange(NSRange(location: start, length: length))
        } else if state.scrollY != nil {
            // A newly loaded NSTextView can leave its insertion point at EOF.
            // With a restored scroll but no saved caret, that would make AppKit
            // scroll to EOF again while attaching the view.
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }

        // Restore the saved scroll offset during the first layout pass — while
        // the frame is finally known but before the first paint — so the file
        // opens already at its saved position. Doing this asynchronously (after
        // the initial paint at the top) makes the editor visibly scroll into
        // place and flashes the auto-hiding scroller.
        if state.scrollX != nil || state.scrollY != nil {
            scrollView.restoreOnFirstLayout = { [weak scrollView, weak textView] in
                guard let scrollView, let textView else { return }
                let clipView = scrollView.contentView
                // Locate the saved region before positioning the clip. The
                // first AppKit layout may still report only one viewport of
                // document height; native range navigation establishes the
                // estimated height without laying out the whole file.
                if let offset = textView.approximateCharacterOffset(atDocumentY: state.scrollY ?? 0) {
                    textView.scrollRangeToVisible(NSRange(location: offset, length: 0))
                }
                // Finish TextKit's layout before applying the exact saved offset;
                // older AppKit versions can otherwise scroll to the provisional
                // paragraph anchor during their next layout pass.
                textView.needsLayout = true
                textView.layoutSubtreeIfNeeded()
                clipView.setBoundsOrigin(NSPoint(x: state.scrollX ?? 0, y: state.scrollY ?? 0))
                scrollView.reflectScrolledClipView(clipView)
            }
        }

        coordinator.attach(textView: textView, scrollView: scrollView)
        return scrollView
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard file.nativeDocument?.storage === document.storage,
              let container = container as? SourceEditorContainer,
              container.scrollView.superview === container else { return }
        let scrollView = container.scrollView
        container.canFocus = canFocus
        container.focusOnAttach = isFocused && !file.textFind.isPresented
        guard let textView = scrollView.documentView as? NativeCodeTextView else { return }
        (textView as? FocusReportingTextView)?.onBecomeFirstResponder = onFocused
        (textView as? FocusReportingTextView)?.onResignFirstResponder = onResignFirstResponder
        if let editor = textView as? FocusReportingTextView {
            editor.onFileHistory = onFileHistory
            if editor.linkHoverStatus !== linkHoverStatus { editor.linkHoverStatus?.clear(from: editor) }
            editor.linkHoverStatus = linkHoverStatus
            editor.hoverWorkspace = file.workspaceIdentity
            context.coordinator.bindNavigation(file.canPreviewMarkdown ? onMarkdownNavigation : nil, directory: resourceDirectory, to: editor)
        }
        apply(to: textView, scrollView: scrollView)
        file.sourceGitChanges.attach(to: textView)
        textView.overviewRuler?.needsDisplay = true
        // Take focus on the unfocused→focused edge (keyboard navigation moving
        // focus here), never on every render.
        if isFocused, !context.coordinator.wasFocused {
            DispatchQueue.main.async { [weak container, weak textView] in
                guard let container, let textView, container.canFocus(),
                      container.focusOnAttach, let window = textView.window,
                      window.isKeyWindow, NSApp.isActive else { return }
                window.makeFirstResponder(textView)
            }
        }
        context.coordinator.wasFocused = isFocused
        context.coordinator.consumePendingMarkdownSource()
    }

    static func dismantleNSView(_ container: NSView, coordinator: Coordinator) {
        guard let container = container as? SourceEditorContainer,
              container.scrollView.superview === container else { return }
        (container.scrollView.documentView as? NativeCodeTextView)?.cancelSourceWidthPreparation()
        (container.scrollView.documentView as? FocusReportingTextView)?.onBecomeFirstResponder = nil
        (container.scrollView.documentView as? FocusReportingTextView)?.onResignFirstResponder = nil
        (container.scrollView.documentView as? FocusReportingTextView)?.onFileHistory = nil
        coordinator.unbindNavigation()
        (container.scrollView.documentView as? FocusReportingTextView)?.linkHoverStatus = nil
        container.scrollView.removeFromSuperview()
        if coordinator.file?.editorView === container.scrollView {
            coordinator.file?.textFind.detach(from: container.scrollView.documentView as? NativeCodeTextView)
            coordinator.file?.sourceGitChanges.detach()
            coordinator.file?.editorView = nil
        }
    }

    /// Take exactly the space SwiftUI offers. Without this, SwiftUI sizes the
    /// editor from the scroll view's `fittingSize`, which AppKit derives
    /// from the entire document — enormous for a large file, and degenerate
    /// for an empty one. Because the main window tracks its content's ideal
    /// size, that runaway measurement drives the window size and drops it into
    /// an unbounded layout loop (a hard crash: "more Layout Window passes than
    /// there are views"). Reporting the proposed size keeps the editor a
    /// space-filling pane that never influences the window's size.
    func sizeThatFits(
        _ proposal: ProposedViewSize, nsView: NSView, context: Context
    ) -> CGSize? {
        func resolve(_ value: CGFloat?, fallback: CGFloat) -> CGFloat {
            guard let value, value.isFinite else { return fallback }
            return value
        }
        return CGSize(
            width: resolve(proposal.width, fallback: nsView.frame.width),
            height: resolve(proposal.height, fallback: nsView.frame.height)
        )
    }

    /// Guarded assignments: the font/color setters restyle the whole
    /// document, and this runs on every SwiftUI render.
    private func apply(to textView: NativeCodeTextView, scrollView: NSScrollView) {
        textView.isEditable = file.readOnlyReason == nil && file.reloadError == nil && file.delimitedEditTask == nil
        let fontChanged = textView.font != font
        let reconfigureWidth = fontChanged || textView.longLineDisplayWidth != longLineDisplayWidth
            || textView.wrapsAtViewport != wrapLines
        if fontChanged {
            textView.font = font
            textView.updateGutter()
        }
        textView.setSourceBaseForeground(palette.text)
        // The clip supplies the paper color; TextKit still runs its normal
        // drawBackground path for source Find and fold decorations.
        if textView.backgroundColor != .clear { textView.backgroundColor = .clear }
        if scrollView.backgroundColor != palette.background { scrollView.backgroundColor = palette.background }
        textView.insertionPointColor = palette.insertionPoint
        textView.selectedLineHighlightColor = palette.lineHighlight
        if reconfigureWidth || textView.isPreparingSourceWidths {
            textView.longLineDisplayWidth = longLineDisplayWidth
            textView.configureSourceWrapping(wrapLines, viewportWidth: scrollView.contentView.bounds.width)
        }
        if let gutter = textView.gutterView {
            gutter.backgroundColor = palette.background
            gutter.textColor = palette.gutterText
            gutter.selectedLineTextColor = palette.text
            gutter.selectedLineHighlightColor = palette.lineHighlight
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, MarkdownSourceNavigationDelegate {
        fileprivate weak var file: FileTab?
        let revision: UInt
        private(set) var scrollView: NativeEditorScrollView?
        private weak var textView: NativeCodeTextView?
        private var scrollObserver: (any NSObjectProtocol)?
        private var navigate: ((MarkdownNavigation) async -> Bool)?
        private var navigationDirectory: String?
        private var hoverOffset: Int?
        private var hoverTask: Task<Void, Never>?
        private var sourceAction: Task<Void, Never>?

        func bindNavigation(_ action: ((MarkdownNavigation) async -> Bool)?, directory: String?,
                            to editor: FocusReportingTextView) {
            if (navigate != nil && action == nil) || navigationDirectory != directory { invalidateSourceNavigation() }
            navigate = action
            navigationDirectory = directory
            editor.navigationCoordinator = action == nil ? nil : self
        }

        func unbindNavigation() {
            invalidateSourceNavigation()
            (textView as? FocusReportingTextView)?.navigationCoordinator = nil
            navigate = nil
            navigationDirectory = nil
        }

        func updateNavigationHover(at offset: Int, in editor: MarkdownNavigatingTextView) {
            updateNavigationHover(at: offset)
        }

        func activateNavigation(at offset: Int, in editor: MarkdownNavigatingTextView) {
            activateNavigation(at: offset)
        }

        func clearNavigationHover(in editor: MarkdownNavigatingTextView) { clearNavigationHover() }

        func invalidateSourceNavigation(in editor: MarkdownNavigatingTextView) { invalidateSourceNavigation() }

        func invalidateSourceNavigation() {
            clearNavigationHover()
            sourceAction?.cancel()
            sourceAction = nil
        }

        func clearNavigationHover() {
            hoverOffset = nil
            hoverTask?.cancel()
            hoverTask = nil
            (textView as? FocusReportingTextView)?.navigationHover = nil
        }

        private func currentEditor(request: String, opening: Bool = false) -> FocusReportingTextView? {
            guard let file, file.editorCoordinator === self, file.textPreviewRequestID == request,
                  let editor = textView as? FocusReportingTextView, editor.navigationCoordinator === self,
                  let storage = editor.textStorage, storage === file.nativeDocument?.storage,
                  editor.window?.isKeyWindow == true, !editor.isHiddenOrHasHiddenAncestor,
                  !opening || (scrollView?.superview as? SourceEditorContainer)?.canFocus() == true else { return nil }
            return editor
        }

        private func hoverLink(at offset: Int, request: String) async -> MarkdownSourceLink? {
            guard let file, let index = await file.sourceNavigation(),
                  !Task.isCancelled, let source = currentEditor(request: request)?.textStorage?.mutableString,
                  let hit = index.candidate(at: offset, in: source),
                  let action = hit.action else { return nil }
            if let url = action.url, !url.isFileURL { return hit }
            // Hover probes heuristic file paths; the actual click resolves once
            // at the shared Project boundary, including first-read authorization.
            let resource = file.previewResource(in: navigationDirectory)
            return (try? await resource.resolvedNavigation(action)) == nil ? nil : hit
        }

        func updateNavigationHover(at offset: Int) {
            guard let file, let editor = currentEditor(request: file.textPreviewRequestID),
                  !editor.hasMarkedText() else { clearNavigationHover(); return }
            guard hoverOffset != offset else { return }
            hoverOffset = offset
            if let link = editor.navigationHover, let source = editor.textStorage?.mutableString,
               file.currentSourceNavigation?.candidate(at: offset, in: source) == link {
                return
            }
            editor.navigationHover = nil
            guard hoverTask == nil else { return }
            let request = file.textPreviewRequestID
            hoverTask = Task { [weak self] in
                while !Task.isCancelled, let self, let offset = self.hoverOffset {
                    let link = await self.hoverLink(at: offset, request: request)
                    guard !Task.isCancelled else { return }
                    if self.hoverOffset == offset {
                        self.currentEditor(request: request)?.navigationHover = link
                        self.hoverTask = nil
                        return
                    }
                }
            }
        }

        func activateNavigation(at offset: Int) {
            guard let file, let navigate,
                  let editor = currentEditor(request: file.textPreviewRequestID, opening: true),
                  !editor.hasMarkedText() else { return }
            let hovered = editor.navigationHover
            clearNavigationHover()
            sourceAction?.cancel()
            file.markdownNavigationFailed = false
            let request = file.textPreviewRequestID
            sourceAction = Task { [weak self, weak file] in
                guard let self, let file else { return }
                defer { if !Task.isCancelled { self.sourceAction = nil } }
                guard let index = await file.sourceNavigation(), !Task.isCancelled,
                      let source = self.currentEditor(request: request, opening: true)?.textStorage?.mutableString,
                      let hit = index.candidate(at: offset, in: source),
                      let action = hit.action else { return }
                let reportFailure = hovered == hit || index.link(at: offset) != nil
                    || action.url.map { !$0.isFileURL } == true
                let opened = await navigate(action)
                if !opened, reportFailure, !Task.isCancelled, self.currentEditor(request: request, opening: true) != nil {
                    file.markdownNavigationFailed = true
                }
            }
        }
        /// Last-applied focus state, so `updateNSView` can act only on the
        /// unfocused→focused edge.
        var wasFocused = false

        init(file: FileTab) {
            self.file = file
            revision = file.reloadRevision
        }

        /// Consume only after the current editor is actually attached and laid out.
        @discardableResult
        func consumePendingMarkdownSource() -> Bool {
            guard let file, file.editorCoordinator === self,
                  let scrollView, file.editorView === scrollView, scrollView.window != nil,
                  scrollView.bounds.width > 0, scrollView.bounds.height > 0,
                  let pending = file.pendingMarkdownSource else { return false }
            guard pending.request == file.textPreviewRequestID else {
                file.pendingMarkdownSource = nil
                return false
            }
            if pending.focus {
                guard let container = scrollView.superview as? SourceEditorContainer,
                      container.canFocus() else { return false }
            }
            defer { file.pendingMarkdownSource = nil }
            return pending.focus ? locateMarkdownSource(atUTF16Offset: pending.offset)
                : showMarkdownSource(atUTF16Offset: pending.offset)
        }

        @discardableResult
        func showMarkdownSource(atUTF16Offset offset: Int) -> Bool {
            guard let file, file.editorCoordinator === self,
                  let scrollView, file.editorView === scrollView, scrollView.window != nil,
                  let editor = scrollView.documentView as? NativeCodeTextView,
                  let source = editor.textStorage, source === file.nativeDocument?.storage,
                  offset >= 0, offset <= source.length else { return false }
            editor.scrollRangeToVisible(NSRange(location: offset, length: 0))
            guard let layout = editor.textLayoutManager,
                  let storage = editor.textContentStorage,
                  let position = storage.location(storage.documentRange.location, offsetBy: offset),
                  let fragment = layout.textLayoutFragment(for: position) else { return true }
            let relative = storage.offset(from: fragment.rangeInElement.location, to: position)
            guard let line = fragment.textLineFragments.first(where: {
                relative >= $0.characterRange.location
                    && relative < NSMaxRange($0.characterRange)
            }) ?? fragment.textLineFragments.last else { return true }
            let y = fragment.layoutFragmentFrame.minY + line.typographicBounds.minY
                + editor.textContainerOrigin.y
            let clip = scrollView.contentView
            let maximumY = max(0, (scrollView.documentView?.frame.height ?? 0) - clip.bounds.height)
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, y), maximumY)))
            scrollView.reflectScrolledClipView(clip)
            return true
        }

        @discardableResult
        func locateMarkdownSource(atUTF16Offset offset: Int) -> Bool {
            guard let file, file.editorCoordinator === self,
                  let scrollView, file.editorView === scrollView, let window = scrollView.window,
                  let container = scrollView.superview as? SourceEditorContainer, container.canFocus(),
                  let editor = scrollView.documentView as? NativeCodeTextView,
                  let source = editor.textStorage, source === file.nativeDocument?.storage,
                  offset >= 0, offset <= source.length else { return false }
            editor.setSelectedRange(NSRange(location: offset, length: 0))
            editor.scrollRangeToVisible(NSRange(location: offset, length: 0))
            if window.isKeyWindow, NSApp.isActive { window.makeFirstResponder(editor) }
            return true
        }

        func refreshMarkdownViewport() {
            guard let file, file.canPreviewMarkdown,
                  let mapping = file.currentMarkdownSnapshot?.document.sourceIndex,
                  let scrollView, scrollView.window != nil,
                  let editor = scrollView.documentView as? NativeCodeTextView,
                  let source = editor.textStorage, source === file.nativeDocument?.storage else { return }
            guard let layout = editor.textLayoutManager,
                  let content = editor.textContentStorage else { return }
            let controller = layout.textViewportLayoutController
            controller.layoutViewport()
            guard let viewport = controller.viewportRange else { return }
            let visibleY = scrollView.contentView.bounds.minY - editor.textContainerOrigin.y
            var firstVisible: Int?
            layout.enumerateTextLayoutFragments(in: viewport) { fragment in
                let lines = fragment.textLineFragments
                var lower = 0
                var upper = lines.count
                while lower < upper {
                    let middle = lower + (upper - lower) / 2
                    let bottom = fragment.layoutFragmentFrame.minY
                        + lines[middle].typographicBounds.maxY
                    if bottom <= visibleY { lower = middle + 1 }
                    else { upper = middle }
                }
                guard lower < lines.count else { return true }
                firstVisible = content.offset(from: content.documentRange.location,
                                              to: fragment.rangeInElement.location)
                    + lines[lower].characterRange.location
                return false
            }
            guard let offset = firstVisible, offset >= 0,
                  offset <= source.length,
                  mapping.block(atUTF16Offset: offset) != nil,
                  offset != file.markdownSourceOffset else { return }
            file.markdownSourceOffset = offset
        }

        func attach(textView: NativeCodeTextView, scrollView: NativeEditorScrollView) {
            self.textView = textView
            self.scrollView = scrollView
            textView.delegate = self
            textView.onCharacterEdit = { [weak self] _, _, precise in
                self?.handleNativeCharacterEdit(precise)
            }
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self, weak scrollView] _ in
                MainActor.assumeIsolated {
                    guard let self, let file = self.file,
                          file.editorCoordinator === self,
                          let scrollView, scrollView.window != nil else { return }
                    // A stationary pointer no longer identifies the same glyph
                    // when the native source viewport scrolls or reflows.
                    self.clearNavigationHover()
                    let clipView = scrollView.contentView
                    let editor = scrollView.documentView as? NativeCodeTextView
                    editor?.gutterView?.needsDisplay = true
                    editor?.overviewRuler?.needsDisplay = true
                    // Ignore early AppKit clip updates until the saved
                    // position is applied to a sized document view.
                    if (scrollView as? RestorableScrollView)?.restoreOnFirstLayout != nil { return }
                    file.editorState.scrollX = clipView.bounds.origin.x
                    file.editorState.scrollY = clipView.bounds.origin.y
                    self.refreshMarkdownViewport()
                }
            }
        }

        func retireObsoleteDocument() {
            unbindNavigation()
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
                self.scrollObserver = nil
            }
            let storage = textView?.textContentStorage
            let layout = textView?.textLayoutManager
            if let editor = textView as? FocusReportingTextView {
                editor.onBecomeFirstResponder = nil
                editor.onResignFirstResponder = nil
                editor.retireNativeDocument()
            }
            // Detach the obsolete view before releasing its TextKit layout,
            // just as for a retired Diff document.
            scrollView?.documentView = nil
            if let storage, let layout { storage.removeTextLayoutManager(layout) }
            scrollView = nil
            textView = nil
        }

        isolated deinit {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
            }
        }

        func appendText(_ suffix: String) -> Bool {
            guard let textView else { return false }
            return textView.appendDocumentText(suffix)
        }

        func updateSyntaxHighlighting(for path: String) {
            textView?.updateSyntaxHighlighting(for: path)
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            guard view === textView else { return nil }
            return textView?.undoManager
        }

        func textView(_ view: NSTextView, shouldChangeTextIn range: NSRange,
                      replacementString: String?) -> Bool {
            guard view === textView, let file, file.editorCoordinator === self,
                  replacementString != nil else { return true }
            return file.delimitedEditTask == nil
        }

        private func handleNativeCharacterEdit(_ precise: NativeCodeTextView.CharacterReplacement?) {
            guard let file, file.editorCoordinator === self else { return }
            if let precise {
                file.recordNativeReplacement(in: precise.range, removing: precise.removed, inserting: precise.inserted)
            } else {
                file.nativeTextChangedWithoutReplacement()
                file.refreshDirtyState()
            }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, let file, file.editorCoordinator === self else { return }
            let selection = textView.selectedRange()
            textView.needsDisplay = true
            textView.gutterView?.needsDisplay = true
            file.editorState.selectionLocation = selection.location
            file.editorState.selectionLength = selection.length
        }
    }
}

final class SourceEditorContainer: NSView {
    let scrollView: NativeEditorScrollView
    var focusOnAttach = false
    var canFocus: () -> Bool = { true }

    init(scrollView: NativeEditorScrollView, sourceChanges: SourceGitChanges? = nil) {
        self.scrollView = scrollView
        super.init(frame: .zero)
        if let editor = scrollView.documentView as? NativeCodeTextView, editor.overviewRuler == nil {
            editor.overviewRuler = NativeEditorOverviewRuler(editor: editor) { [weak editor, weak sourceChanges] height in
                guard let editor else { return [] }
                return SourceOverviewProjection.marks(for: editor, changes: sourceChanges?.marks ?? [],
                                                      railHeight: height)
            }
        }
        addSubview(scrollView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusOnAttach, canFocus(), let window, window.isKeyWindow, NSApp.isActive,
              let editor = scrollView.documentView as? FocusReportingTextView else { return }
        window.makeFirstResponder(editor)
    }

    override func layout() {
        super.layout()
        guard scrollView.superview === self, bounds.width > 0, bounds.height > 0 else { return }
        let editor = scrollView.documentView as? NativeCodeTextView
        let gutter = editor?.gutterView
        if let gutter {
            if gutter.superview !== self { addSubview(gutter) }
            let frame = NSRect(x: 0, y: 0, width: gutter.preferredWidth, height: bounds.height)
            if gutter.frame != frame { gutter.frame = frame }
        }
        let leading = gutter?.preferredWidth ?? 0
        let frame = NSRect(x: leading, y: 0,
                           width: max(0, bounds.width - leading), height: bounds.height)
        if scrollView.frame != frame { scrollView.frame = frame }
    }
}

@MainActor
protocol MarkdownSourceNavigationDelegate: AnyObject {
    func updateNavigationHover(at offset: Int, in editor: MarkdownNavigatingTextView)
    func activateNavigation(at offset: Int, in editor: MarkdownNavigatingTextView)
    func clearNavigationHover(in editor: MarkdownNavigatingTextView)
    func invalidateSourceNavigation(in editor: MarkdownNavigatingTextView)
}

@MainActor
class MarkdownNavigatingTextView: NativeCodeTextView {
    weak var navigationCoordinator: (any MarkdownSourceNavigationDelegate)? {
        didSet {
            // AppKit keeps an inVisibleRect area current as the clip moves.
            // Bind one area to the navigation lifetime, not each layout pass.
            if navigationCoordinator == nil {
                guard let navigationTracking else { return }
                self.navigationTracking = nil
                removeTrackingArea(navigationTracking)
            } else if navigationTracking == nil {
                let area = NSTrackingArea(rect: .zero,
                                          options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved,
                                                    .mouseEnteredAndExited, .cursorUpdate],
                                          owner: self, userInfo: nil)
                navigationTracking = area
                addTrackingArea(area)
            }
        }
    }
    weak var linkHoverStatus: LinkHoverStatus?
    var hoverWorkspace: String?

    private func reportNavigationHover() {
        let destination: String? = navigationHover?.action.flatMap { action in
            switch action {
            case .sourceURL(let url), .reader(let url):
                let value = LinkHoverStatus.destination(url)
                if (url.scheme == nil || url.isFileURL), !value.hasPrefix("#"), let hoverWorkspace { return hoverWorkspace + ": " + value }
                return value
            case .sourcePath(let path), .htmlPath(let path, _):
                return hoverWorkspace.map { $0 + ": " + path } ?? path
            }
        }
        linkHoverStatus?.report(destination, from: self)
    }

    var navigationHover: MarkdownSourceLink? {
        didSet {
            reportNavigationHover()
            guard navigationHover != oldValue else { return }
            needsDisplay = true
            if let window, visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                (navigationHover == nil
                    ? sourceFolding?.markerCursor(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)) ?? .iBeam
                    : .pointingHand).set()
            }
        }
    }
    private var navigationTracking: NSTrackingArea?

    private func commandOnly(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
    }

    private func updateNavigationPointer(_ event: NSEvent) {
        guard let navigationCoordinator, commandOnly(event), !hasMarkedText(),
              let point = window?.mouseLocationOutsideOfEventStream,
              let offset = characterHit(atWindowPoint: point) else {
            navigationCoordinator?.clearNavigationHover(in: self)
            return
        }
        navigationCoordinator.updateNavigationHover(at: offset, in: self)
        // NSTextView can restore its text cursor on every mouse movement,
        // including a hit already present in the navigation cache.
        if navigationHover != nil {
            NSCursor.pointingHand.set()
            reportNavigationHover()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateNavigationPointer(event)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updateNavigationPointer(event)
    }

    override func mouseExited(with event: NSEvent) {
        navigationCoordinator?.clearNavigationHover(in: self)
        super.mouseExited(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        updateNavigationPointer(event)
    }

    override func cursorUpdate(with event: NSEvent) {
        if navigationHover != nil, commandOnly(event) { NSCursor.pointingHand.set() }
        else { super.cursorUpdate(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        guard let navigationCoordinator, commandOnly(event), event.clickCount == 1,
              !hasMarkedText(), let window,
              let offset = characterHit(atWindowPoint: event.locationInWindow),
              let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: false),
              next.type == .leftMouseUp, commandOnly(next) else {
            super.mouseDown(with: event)
            return
        }
        // Peek, rather than consuming or reposting the event. NSTextView owns
        // selection and drag tracking; the original down/up sequence stays intact.
        super.mouseDown(with: event)
        navigationCoordinator.activateNavigation(at: offset, in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let range = navigationHover?.range, let layout = textLayoutManager,
              let content = textContentStorage, let viewport = layout.textViewportLayoutController.viewportRange,
              let visible = NSTextRange(NSIntersectionRange(range, NSRange(viewport, in: content)), in: content),
              !visible.isEmpty else { return }
        insertionPointColor.setFill()
        layout.enumerateTextSegments(in: visible, type: .standard, options: .rangeNotRequired) { _, rect, _, _ in
            let frame = rect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
            let underline = NSRect(x: frame.minX, y: frame.maxY - 1, width: frame.width, height: 1)
            if underline.intersects(dirtyRect) { underline.intersection(dirtyRect).fill() }
            return true
        }
    }

    override func viewDidHide() {
        navigationCoordinator?.invalidateSourceNavigation(in: self)
        super.viewDidHide()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow != window { navigationCoordinator?.invalidateSourceNavigation(in: self) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { navigationCoordinator?.invalidateSourceNavigation(in: self) }
        return resigned
    }
}

/// Native NSTextView that reports when it takes first-responder status (a click, or a
/// programmatic focus), so the owning work tab can mark itself selected.
final class FocusReportingTextView: MarkdownNavigatingTextView {
    var onBecomeFirstResponder: (() -> Void)?
    var onResignFirstResponder: (() -> Void)?
    var onFileHistory: (() -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let original = super.menu(for: event)
        guard onFileHistory != nil else { return original }
        let menu = original?.copy() as? NSMenu ?? NSMenu()
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let action = NSMenuItem(title: String(localized: "Show File History", table: "Git"),
                                action: #selector(showFileHistory), keyEquivalent: "")
        action.target = self
        menu.addItem(action)
        return menu
    }

    @objc private func showFileHistory() {
        guard window?.isKeyWindow == true else { return }
        onFileHistory?()
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onBecomeFirstResponder?() }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onResignFirstResponder?()
        }
        return resigned
    }
}

/// NSScrollView that runs a one-shot restoration during its first real layout
/// pass — before the first paint — so a restored file opens already scrolled to
/// its saved position instead of visibly jumping there afterward.
private final class RestorableScrollView: NativeEditorScrollView {
    var restoreOnFirstLayout: (() -> Void)? {
        didSet {
            // A requested source position supersedes an origin saved before unmount.
            if restoreOnFirstLayout != nil {
                reparentedOffset = nil
                allowsEarlyEmbeddedViewport = false
            }
        }
    }
    private var allowsEarlyEmbeddedViewport = true
    private var appliedViewportSize: NSSize?
    private var visibleViewportSize: NSSize? {
        let size = contentView.bounds.size
        guard window != nil, !isHiddenOrHasHiddenAncestor, size.width > 0, size.height > 0 else { return nil }
        return size
    }
    private var geometryUpdateScheduled = false
    private var reparentedOffset: NSPoint?
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow == nil {
            reparentedOffset = contentView.bounds.origin
            allowsEarlyEmbeddedViewport = false
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if reparentedOffset != nil { scheduleEditorGeometryUpdate() }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        scheduleEditorGeometryUpdate()
    }

    override func layout() {
        super.layout()
        guard let size = visibleViewportSize, let editor = documentView as? NativeCodeTextView else { return }
        if appliedViewportSize == nil {
            // The first navigation needs measured geometry, not the provisional
            // TextKit width from before AppKit mounted the scroll view.
            appliedViewportSize = size
            editor.configureWrapping(editor.wrapsAtViewport, viewportWidth: size.width)
        } else {
            scheduleEditorGeometryUpdate()
        }
        restoreInitialOffsetIfReady()
        // Submit the first embedded query only after visible glyphs are positioned.
        if allowsEarlyEmbeddedViewport, !geometryUpdateScheduled,
           let owner = editor.syntaxCoordinator, owner.needsInitialEmbeddedViewport {
            let ranges = editor.syntaxVisibleRanges()
            if !ranges.isEmpty { owner.updateViewport(ranges) }
        }
    }

    private func restoreInitialOffsetIfReady() {
        guard let size = visibleViewportSize, size == appliedViewportSize,
              let textView = documentView as? NativeCodeTextView,
              textView.frame.width > 0, let restore = restoreOnFirstLayout else { return }
        restoreOnFirstLayout = nil
        restore()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scheduleEditorGeometryUpdate()
    }

    /// TextKit 2's document view can inherit the viewport's width while the
    /// window is resizing. Re-run its content sizing after AppKit finishes the
    /// scroll-view layout, then clamp the old offset to the new scroll range
    /// and refresh the scroller thumb/proportion.
    private func scheduleEditorGeometryUpdate() {
        guard !geometryUpdateScheduled, let size = visibleViewportSize,
              size != appliedViewportSize || reparentedOffset != nil else { return }
        geometryUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.geometryUpdateScheduled = false
            guard let size = self.visibleViewportSize,
                  let textView = self.documentView as? NativeCodeTextView,
                  size != self.appliedViewportSize || self.reparentedOffset != nil else { return }
            let widthChanged = size.width != self.appliedViewportSize?.width
            let reparented = self.reparentedOffset != nil
            self.appliedViewportSize = size
            let clipView = self.contentView
            // TextKit 2 can revise the estimated document height during tile().
            // Save the reader's position before layout, not after AppKit has
            // already anchored the scroll view to a new document end.
            let previousOrigin = self.reparentedOffset ?? clipView.bounds.origin

            if widthChanged {
                textView.configureWrapping(textView.wrapsAtViewport, viewportWidth: size.width)
            } else if let width = textView.textContainer?.size.width {
                textView.setCodeWidth(width)
            }
            textView.layoutSubtreeIfNeeded()

            // Re-place faded overlay scrollers when the horizontal geometry
            // changes; otherwise AppKit can fade them in at the old edge.
            if widthChanged || reparented { self.tile() }

            // Reparenting can change the available scroll viewport width.
            // Restore the same clamped position after layout, without a second
            // caret-follow scrollRangeToVisible that later overrides it.
            let desiredBounds = NSRect(
                origin: NSPoint(x: max(0, previousOrigin.x),
                                y: max(-clipView.contentInsets.top, previousOrigin.y)),
                size: clipView.bounds.size
            )
            let constrainedBounds = clipView.constrainBoundsRect(desiredBounds)
            if constrainedBounds.origin != clipView.bounds.origin {
                clipView.setBoundsOrigin(constrainedBounds.origin)
            }
            self.reparentedOffset = nil
            self.reflectScrolledClipView(clipView)
            self.restoreInitialOffsetIfReady()
        }
    }
}

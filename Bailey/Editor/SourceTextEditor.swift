import AppKit
import SwiftUI
import SwiftTreeSitter
import TreeSitterClient

/// Scroll offset and cursor position of a file tab's editor, kept on the
/// `FileTab` so it survives tab switches, and in the session snapshot so it
/// survives relaunches. Optional fields represent state not yet captured.
struct EditorState: Codable, Equatable {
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
/// Find is a pane-local overlay. Text edits are written
/// straight back to `FileTab.text`; scroll/cursor state is written back to
/// `FileTab.editorState` as it changes and restored when the view is
/// restored on relaunch. The tab retains the native editor across remounts.
struct SourceTextEditor: NSViewRepresentable {
    let file: FileTab
    let font: NSFont
    let palette: EditorPalette
    let wrapLines: Bool
    var longLineDisplayWidth: LongLineDisplayWidth = .standard
    var isFocused: Bool = true
    var canFocus: () -> Bool = { true }
    var onFocused: () -> Void = {}
    var onMarkdownNavigation: ((MarkdownNavigation) async -> Bool)? = nil

    private var onResignFirstResponder: () -> Void {
        { [weak file] in
            guard let file, !file.showsFilePreview else { return }
            file.autoSaveOnFocusLoss()
        }
    }

    func makeCoordinator() -> Coordinator {
        if let coordinator = file.editorCoordinator,
           coordinator.revision == file.reloadRevision {
            return coordinator
        }
        let coordinator = Coordinator(file: file)
        file.editorCoordinator = coordinator
        return coordinator
    }

    func makeNSView(context: Context) -> NSView {
        let scrollView = context.coordinator.scrollView ?? makeScrollView(coordinator: context.coordinator)
        let textView = scrollView.documentView as? FocusReportingTextView
        textView?.onBecomeFirstResponder = nil
        textView?.onResignFirstResponder = nil
        let container = SourceEditorContainer(scrollView: scrollView)
        if let textView {
            textView.onBecomeFirstResponder = onFocused
            textView.onResignFirstResponder = onResignFirstResponder
            context.coordinator.bindNavigation(file.canPreviewMarkdown ? onMarkdownNavigation : nil, to: textView)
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
        if let textView { file.textFind.attach(to: textView) }
        container.focusOnAttach = isFocused && !file.textFind.isPresented
        container.canFocus = canFocus
        return container
    }

    private func makeScrollView(coordinator: Coordinator) -> NSScrollView {
        let scrollView = RestorableScrollView()
        file.nativeContentStorage.wrapsLongParagraphs = wrapLines || longLineDisplayWidth == .showAll
        let textView = FocusReportingTextView(contentStorage: file.nativeContentStorage,
                                              undoManager: file.documentUndoManager)
        if let snapshot = file.preparedLineWidths {
            if !wrapLines, snapshot.font.isEqual(font) {
                _ = textView.installPreparedLineWidths(snapshot.widths, font: font)
            }
            file.preparedLineWidths = nil
        }
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.horizontalScrollElasticity = .none
        scrollView.documentView = textView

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

        // Tree-sitter syntax highlighting, for file types with
        // a bundled grammar. The file-owned storage is already populated;
        // the initial parse sees the whole document on first attachment.
        // The plugin only layers foreground
        // colors as rendering attributes; the font stays bailey's (see
        // SyntaxHighlighting.theme).
        textView.updateSyntaxHighlighting(for: file.path)

        // Captured before the coordinator attaches, because its scroll
        // observer starts overwriting `editorState` immediately.
        let state = file.editorState
        if let location = state.selectionLocation {
            let limit = textView.textStorage?.length ?? 0
            let start = min(max(0, location), limit)
            let length = min(max(0, state.selectionLength ?? 0), limit - start)
            textView.textSelection = NSRange(location: start, length: length)
        } else if state.scrollY != nil {
            // A newly loaded NSTextView can leave its insertion point at EOF.
            // With a restored scroll but no saved caret, that would make AppKit
            // scroll to EOF again while attaching the view.
            textView.textSelection = NSRange(location: 0, length: 0)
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
        guard let container = container as? SourceEditorContainer,
              container.scrollView.superview === container else { return }
        let scrollView = container.scrollView
        container.canFocus = canFocus
        container.focusOnAttach = isFocused && !file.textFind.isPresented
        guard let textView = scrollView.documentView as? NativeCodeTextView else { return }
        (textView as? FocusReportingTextView)?.onBecomeFirstResponder = onFocused
        (textView as? FocusReportingTextView)?.onResignFirstResponder = onResignFirstResponder
        if let editor = textView as? FocusReportingTextView {
            context.coordinator.bindNavigation(file.canPreviewMarkdown ? onMarkdownNavigation : nil, to: editor)
            if !isFocused { context.coordinator.clearNavigationHover() }
        }
        apply(to: textView, scrollView: scrollView)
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
        (container.scrollView.documentView as? FocusReportingTextView)?.onBecomeFirstResponder = nil
        (container.scrollView.documentView as? FocusReportingTextView)?.onResignFirstResponder = nil
        coordinator.unbindNavigation()
        container.scrollView.removeFromSuperview()
        if coordinator.file?.editorView === container.scrollView {
            coordinator.file?.textFind.detach(from: container.scrollView.documentView as? NativeCodeTextView)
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
        if textView.font != font {
            textView.font = font
            textView.updateGutter()
        }
        if textView.textColor != palette.text {
            textView.textColor = palette.text
        }
        if textView.backgroundColor != palette.background {
            textView.backgroundColor = palette.background
            scrollView.backgroundColor = palette.background
        }
        textView.insertionPointColor = palette.insertionPoint
        textView.selectedLineHighlightColor = palette.lineHighlight
        textView.longLineDisplayWidth = longLineDisplayWidth
        textView.configureWrapping(wrapLines, viewportWidth: scrollView.contentView.bounds.width)
        if let gutter = textView.gutterView {
            gutter.backgroundColor = palette.background
            gutter.textColor = palette.gutterText
            gutter.selectedLineTextColor = palette.text
            gutter.selectedLineHighlightColor = palette.lineHighlight
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate weak var file: FileTab?
        let revision: UInt
        private(set) var scrollView: NSScrollView?
        private weak var textView: NativeCodeTextView?
        private var scrollObserver: (any NSObjectProtocol)?
        private var navigate: ((MarkdownNavigation) async -> Bool)?
        private let hoverConsumer = UUID()
        private var hoverRetained = false
        private var hoverIntent: (offset: Int, request: String)?
        private var hoverTask: Task<Void, Never>?
        private var sourceAction: Task<Void, Never>?

        func bindNavigation(_ action: ((MarkdownNavigation) async -> Bool)?, to editor: FocusReportingTextView) {
            navigate = action
            if action == nil { invalidateSourceNavigation() }
            editor.navigationCoordinator = action == nil ? nil : self
        }

        func unbindNavigation() {
            invalidateSourceNavigation()
            (textView as? FocusReportingTextView)?.navigationCoordinator = nil
            navigate = nil
        }

        func invalidateSourceNavigation() {
            clearNavigationHover()
            sourceAction?.cancel()
            sourceAction = nil
        }

        func clearNavigationHover() {
            hoverIntent = nil
            hoverTask?.cancel()
            hoverTask = nil
            (textView as? FocusReportingTextView)?.navigationHover = nil
            if hoverRetained {
                hoverRetained = false
                file?.releaseMarkdown(hoverConsumer)
            }
        }

        private func currentEditor(request: String) -> FocusReportingTextView? {
            guard let file, file.editorCoordinator === self,
                  file.textPreviewRequestID == request, file.canPreviewMarkdown,
                  let editor = textView as? FocusReportingTextView, editor.window?.isKeyWindow == true,
                  !editor.isHiddenOrHasHiddenAncestor, editor.navigationCoordinator === self,
                  let container = scrollView?.superview as? SourceEditorContainer,
                  container.canFocus(), editor.textStorage === file.nativeTextStorage else { return nil }
            return editor
        }

        /// The rendered AST is authoritative. The already-mounted syntax
        /// parser also exposes reference definitions, which swift-markdown
        /// deliberately omits from its document AST.
        private func candidate(at offset: Int, request: String) async -> MarkdownSourceLink? {
            guard let file, let editor = currentEditor(request: request),
                  let snapshot = file.currentMarkdownSnapshot else { return nil }
            if let semantic = snapshot.document.sourceLinks.link(at: offset) { return semantic }
            if let syntax = editor.syntaxCoordinator,
               let tree = try? await syntax.tsClient.currentTree() {
                guard !Task.isCancelled, currentEditor(request: request) === editor,
                      file.currentMarkdownSnapshot === snapshot,
                      editor.syntaxCoordinator === syntax else { return nil }
                let string = file.nativeTextStorage.mutableString
                guard offset >= 0, offset < string.length else { return nil }
                var node = tree.rootNode?.descendant(in: NSRange(location: offset, length: 1).byteRange)
                while let ancestor = node {
                    if ancestor.nodeType == "link_reference_definition" {
                        let range = ancestor.range
                        guard NSMaxRange(range) <= string.length,
                              !string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[^")
                        else { break }
                        for index in 0..<ancestor.namedChildCount {
                            guard let child = ancestor.namedChild(at: index),
                                  child.nodeType == "link_destination",
                                  NSMaxRange(child.range) <= string.length else { continue }
                            var destination = string.substring(with: child.range)
                            if destination.hasPrefix("<"), destination.hasSuffix(">") {
                                destination = String(destination.dropFirst().dropLast())
                            }
                            let normalized = MarkdownSourceRewrite.normalizingInlineText(destination).source
                            let url = MarkdownNavigation.documentURL(normalized)
                            return .init(range: range, action: url.flatMap {
                                MarkdownInline.isNavigable($0) ? .sourceURL($0) : nil
                            })
                        }
                        return nil
                    }
                    node = ancestor.parent
                }
            }
            guard !Task.isCancelled, currentEditor(request: request) === editor,
                  let range = editor.nativeLineRange(containingUTF16: offset) else { return nil }
            // NSTextStorage's mutable string must not escape the main actor.
            let line = file.nativeTextStorage.mutableString.substring(with: range)
            let hit = await MarkdownSourceLink.literal(at: offset, inLine: line, startingAt: range.location)
            guard !Task.isCancelled, currentEditor(request: request) === editor,
                  file.currentMarkdownSnapshot === snapshot else { return nil }
            return hit
        }

        func updateNavigationHover(at offset: Int) {
            guard let file, navigate != nil, let editor = currentEditor(request: file.textPreviewRequestID),
                  !editor.hasMarkedText() else { clearNavigationHover(); return }
            let request = file.textPreviewRequestID
            if hoverIntent?.request == request,
               let current = editor.navigationHover, NSLocationInRange(offset, current.range) { return }
            if hoverIntent?.request == request, hoverIntent?.offset == offset { return }
            hoverIntent = (offset, request)
            editor.navigationHover = nil
            if !hoverRetained {
                hoverRetained = true
                file.retainMarkdown(hoverConsumer)
            }
            // Coalesce pointer movement during the shared parse/tree request.
            guard hoverTask == nil else { return }
            hoverTask = Task { [weak self, weak file] in
                guard let file else { return }
                while !Task.isCancelled, let self, let intent = self.hoverIntent {
                    await file.refreshMarkdown(for: self.hoverConsumer)?.value
                    guard !Task.isCancelled else { return }
                    let result = await self.candidate(at: intent.offset, request: intent.request)
                    guard !Task.isCancelled else { return }
                    if self.hoverIntent?.offset == intent.offset, self.hoverIntent?.request == intent.request {
                        self.currentEditor(request: intent.request)?.navigationHover = result?.action == nil ? nil : result
                        self.hoverTask = nil
                        return
                    }
                }
            }
        }

        var navigationRequest: String? { file?.textPreviewRequestID }

        func activateNavigation(at offset: Int, request expectedRequest: String? = nil) {
            guard let file, expectedRequest == nil || expectedRequest == file.textPreviewRequestID,
                  let navigate, let editor = currentEditor(request: file.textPreviewRequestID),
                  !editor.hasMarkedText() else { return }
            sourceAction?.cancel()
            file.markdownNavigationFailed = false
            let request = file.textPreviewRequestID
            let consumer = UUID()
            let task = file.retainMarkdown(consumer)
            sourceAction = Task { [weak self, weak file] in
                guard let file else { return }
                defer { file.releaseMarkdown(consumer) }
                await task?.value
                guard !Task.isCancelled, let self else { return }
                defer {
                    if !Task.isCancelled { self.sourceAction = nil }
                }
                guard let candidate = await self.candidate(at: offset, request: request),
                      let action = candidate.action, !Task.isCancelled,
                      self.currentEditor(request: request) != nil else { return }
                let opened = await navigate(action)
                if !opened, !Task.isCancelled, self.currentEditor(request: request) != nil {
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
                  file.markdownScrollSyncEnabled,
                  let scrollView, file.editorView === scrollView, scrollView.window != nil,
                  let editor = scrollView.documentView as? NativeCodeTextView,
                  editor.textStorage === file.nativeTextStorage,
                  offset >= 0, offset <= file.nativeTextStorage.length else { return false }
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
                  editor.textStorage === file.nativeTextStorage,
                  offset >= 0, offset <= file.nativeTextStorage.length else { return false }
            editor.textSelection = NSRange(location: offset, length: 0)
            editor.scrollRangeToVisible(NSRange(location: offset, length: 0))
            if window.isKeyWindow, NSApp.isActive { window.makeFirstResponder(editor) }
            return true
        }

        func refreshMarkdownViewport() {
            guard let file, file.canPreviewMarkdown, file.markdownScrollSyncEnabled,
                  let mapping = file.currentMarkdownSnapshot?.document.sourceIndex,
                  let scrollView, scrollView.window != nil,
                  let editor = scrollView.documentView as? NativeCodeTextView else { return }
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
                  offset <= file.nativeTextStorage.length,
                  mapping.block(atUTF16Offset: offset) != nil,
                  offset != file.markdownSourceOffset else { return }
            file.markdownSourceOffset = offset
        }

        func attach(textView: NativeCodeTextView, scrollView: NSScrollView) {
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
                    let clipView = scrollView.contentView
                    let editor = scrollView.documentView as? NativeCodeTextView
                    editor?.gutterView?.needsDisplay = true
                    // Ignore early AppKit clip updates until the saved
                    // position is applied to a sized document view.
                    if (scrollView as? RestorableScrollView)?.restoreOnFirstLayout != nil { return }
                    file.editorState.scrollX = clipView.bounds.origin.x
                    file.editorState.scrollY = clipView.bounds.origin.y
                    editor?.syntaxCoordinator?.updateViewportRange(
                        editor?.textLayoutManager?.textViewportLayoutController.viewportRange
                    )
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
            (textView as? FocusReportingTextView)?.updateSyntaxHighlighting(for: path)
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
                file.recordNativeReplacement(at: precise.range, removing: precise.removed,
                                             inserting: precise.inserted)
            } else {
                file.nativeTextChangedWithoutReplacement()
            }
            file.refreshDirtyState()
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, let file, file.editorCoordinator === self else { return }
            let selection = textView.textSelection
            textView.needsDisplay = true
            textView.gutterView?.needsDisplay = true
            file.editorState.selectionLocation = selection.location
            file.editorState.selectionLength = selection.length
        }
    }
}

final class SourceEditorContainer: NSView {
    let scrollView: NSScrollView
    var focusOnAttach = false
    var canFocus: () -> Bool = { true }

    init(scrollView: NSScrollView) {
        self.scrollView = scrollView
        super.init(frame: .zero)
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
        let gutter = (scrollView.documentView as? NativeCodeTextView)?.gutterView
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

/// Native NSTextView that reports when it takes first-responder status (a click, or a
/// programmatic focus), so the owning work tab can mark itself selected.
final class FocusReportingTextView: NativeCodeTextView {
    var onBecomeFirstResponder: (() -> Void)?
    var onResignFirstResponder: (() -> Void)?
    private var syntaxLanguage: SyntaxLanguage?
    weak var navigationCoordinator: SourceTextEditor.Coordinator? {
        didSet {
            if (oldValue == nil) != (navigationCoordinator == nil) { updateTrackingAreas() }
        }
    }
    var navigationHover: MarkdownSourceLink? {
        didSet {
            guard navigationHover != oldValue else { return }
            needsDisplay = true
            if let window, visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) {
                (navigationHover == nil ? NSCursor.iBeam : NSCursor.pointingHand).set()
            }
        }
    }
    private var navigationTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let navigationTracking { removeTrackingArea(navigationTracking) }
        navigationTracking = nil
        guard navigationCoordinator != nil else { return }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        navigationTracking = area
    }

    private func commandOnly(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
    }

    private func updateNavigationPointer(_ event: NSEvent) {
        guard let navigationCoordinator, commandOnly(event), !hasMarkedText(),
              let point = window?.mouseLocationOutsideOfEventStream,
              let offset = characterHit(atWindowPoint: point) else {
            navigationCoordinator?.clearNavigationHover()
            return
        }
        navigationCoordinator.updateNavigationHover(at: offset)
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
        navigationCoordinator?.clearNavigationHover()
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
        guard let navigationCoordinator, commandOnly(event), event.clickCount == 1, !hasMarkedText(),
              let window, let offset = characterHit(atWindowPoint: event.locationInWindow),
              let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                          until: .distantFuture, inMode: .eventTracking, dequeue: true) else {
            super.mouseDown(with: event)
            return
        }
        // Only an actual single click is an open intent. Return the original
        // native event sequence to NSTextView for dragging or mixed modifiers.
        guard next.type == .leftMouseUp, commandOnly(next),
              characterHit(atWindowPoint: next.locationInWindow) == offset else {
            NSApp.postEvent(next, atStart: true)
            super.mouseDown(with: event)
            return
        }
        if navigationHover.map({ NSLocationInRange(offset, $0.range) }) != true {
            // The cold path must still behave like a normal native click when
            // no semantic candidate ultimately exists.
            NSApp.postEvent(next, atStart: true)
            super.mouseDown(with: event)
        } else {
            window.makeFirstResponder(self)
        }
        navigationCoordinator.activateNavigation(at: offset)
    }

    private struct NavigationIntent {
        let offset: Int
        let request: String
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let request = navigationCoordinator?.navigationRequest, !hasMarkedText(),
              let offset = characterHit(atWindowPoint: event.locationInWindow) else { return menu }
        let result = menu ?? NSMenu()
        let item = NSMenuItem(title: String(localized: "Open Link or File", table: "Editor"),
                              action: #selector(openSourceNavigation(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = NavigationIntent(offset: offset, request: request)
        result.insertItem(item, at: 0)
        result.insertItem(.separator(), at: 1)
        return result
    }

    @objc private func openSourceNavigation(_ sender: NSMenuItem) {
        guard let intent = sender.representedObject as? NavigationIntent else { return }
        window?.makeFirstResponder(self)
        navigationCoordinator?.activateNavigation(at: intent.offset, request: intent.request)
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
        navigationCoordinator?.invalidateSourceNavigation()
        super.viewDidHide()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow != window { navigationCoordinator?.invalidateSourceNavigation() }
        super.viewWillMove(toWindow: newWindow)
    }

    func updateSyntaxHighlighting(for path: String) {
        let language = SyntaxHighlighting.language(for: path)
        guard language != syntaxLanguage else { return }
        installSyntaxHighlighting(SyntaxHighlighting.configuration(for: path))
        syntaxLanguage = language
    }
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onBecomeFirstResponder?() }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            navigationCoordinator?.invalidateSourceNavigation()
            onResignFirstResponder?()
        }
        return resigned
    }
}

/// NSScrollView that runs a one-shot restoration during its first real layout
/// pass — before the first paint — so a restored file opens already scrolled to
/// its saved position instead of visibly jumping there afterward.
private final class RestorableScrollView: NSScrollView {
    var restoreOnFirstLayout: (() -> Void)? {
        didSet {
            // A requested source position supersedes an origin saved before unmount.
            if restoreOnFirstLayout != nil { reparentedOffset = nil }
        }
    }
    private var lastViewportSize: NSSize = .zero
    private var geometryUpdateScheduled = false
    private var reparentedOffset: NSPoint?
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow == nil {
            reparentedOffset = contentView.bounds.origin
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, reparentedOffset != nil { scheduleEditorGeometryUpdate() }
    }

    override func layout() {
        super.layout()
        let viewportSize = contentView.bounds.size
        if viewportSize.width > 0, viewportSize.height > 0, viewportSize != lastViewportSize {
            let first = lastViewportSize == .zero
            lastViewportSize = viewportSize
            if first, let editor = documentView as? NativeCodeTextView {
                // The first navigation must use final width, not a pixel
                // offset calculated in the provisional TextKit container.
                editor.configureWrapping(editor.wrapsAtViewport, viewportWidth: viewportSize.width)
            } else {
                scheduleEditorGeometryUpdate()
            }
        }
        restoreInitialOffsetIfReady()
    }

    private func restoreInitialOffsetIfReady() {
        guard window != nil, bounds.width > 0, bounds.height > 0,
              let textView = documentView as? NativeCodeTextView,
              textView.frame.width > 0, let restore = restoreOnFirstLayout else { return }
        // The initial 1000pt TextKit container may wrap long lines until the
        // scroll view gets its actual width. Size it first, before mapping a
        // persisted document Y position back to a paragraph.
        textView.configureWrapping(textView.wrapsAtViewport,
                                   viewportWidth: contentView.bounds.width)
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
        guard !geometryUpdateScheduled else { return }
        geometryUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.geometryUpdateScheduled = false
            guard let textView = self.documentView as? NativeCodeTextView else { return }
            let clipView = self.contentView
            // TextKit 2 can revise the estimated document height during tile().
            // Save the reader's position before layout, not after AppKit has
            // already anchored the scroll view to a new document end.
            let previousOrigin = self.reparentedOffset ?? clipView.bounds.origin

            textView.configureWrapping(textView.wrapsAtViewport,
                                       viewportWidth: self.contentView.bounds.width)
            textView.needsLayout = true
            textView.layoutSubtreeIfNeeded()

            // Re-place the scrollers against the new width. An overlay scroller
            // that was faded out when the viewport changed keeps the frame it
            // had, so it comes back at the editor's *old* trailing edge — most
            // visibly after Dock group resizing, where it reappears
            // mid-document with text running past it.
            self.tile()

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

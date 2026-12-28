import AppKit
import AVFoundation
import AVKit
import Darwin
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum FilePreviewMode {
    case source, preview, sideBySide

    var title: String {
        switch self {
        case .source: String(localized: "Show Source", table: "Editor")
        case .preview: String(localized: "Show Preview", table: "Editor")
        case .sideBySide: String(localized: "Show Side by Side", table: "Editor")
        }
    }

    func title(for kind: FilePreviewKind?) -> String {
        if self == .preview, kind == .delimited {
            return String(localized: "Show Table", table: "Editor")
        }
        return title
    }
}

enum FilePreviewKind: Equatable {
    case markdown
    case delimited
    case svg
    case html

    init?(path: String) {
        if MarkdownDocument.supports(path) {
            self = .markdown
        } else if DelimitedTableIndex.Separator.preferred(for: path) != nil {
            self = .delimited
        } else if (path as NSString).pathExtension.lowercased() == "svg" {
            self = .svg
        } else if ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) {
            self = .html
        } else {
            return nil
        }
    }
}

/// A file opened as a tab in a project. Text content lives here (not in the
/// view) so edits survive tab switches.
@MainActor
@Observable
final class FileTab: nonisolated Identifiable {
    nonisolated let id = UUID()
    /// Mutable so a rename in the file tree can re-point the tab without
    /// tearing it down (the id — hence the editor and its state — is stable).
    private(set) var path: String {
        didSet { if path != oldValue { onSnapshotChange?() } }
    }
    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    @ObservationIgnored var onBrowsingDocumentEdit: (() -> Void)?

    nonisolated enum Content: Sendable {
        case text
        case image(RasterPreview)
        case media(NativeMedia)
        case document(ReadOnlyDocument)
        case unavailable(String)
        /// Waiting for a consumer to request the first read.
        case loading
    }

    typealias OpenNativeMedia = @Sendable (String, String?) async throws -> NativeMedia

    @ObservationIgnored private let openNativeMedia: OpenNativeMedia
    private(set) var content: Content
    private(set) var mediaPlayer: AVPlayer?
    private(set) var documentPreview: OfficeDocumentPreview?
    private(set) var wordPreview: WordDocumentPreview?
    private(set) var xlsxDataPreview: XLSXDataPreview?
    private(set) var pdfPreview: PDFDocumentPreview?
    private(set) var mediaSleeping = false
    @ObservationIgnored private var mediaEnvironmentObservation: NativeMediaEnvironmentObservation?
    @ObservationIgnored private var filePresentation: UUID?
    @ObservationIgnored private var sourceSyntaxLanguage: SyntaxLanguage?
    @ObservationIgnored private var sourceInputPreparation: (
        generation: UInt, accepted: Bool, source: SyntaxSourcePreparation
    )?
    @ObservationIgnored private var pendingHTMLFragment: String?
    private(set) var htmlPreview: HTMLPreview? {
        didSet {
            if let oldValue, oldValue !== htmlPreview { oldValue.retire() }
        }
    }
    private(set) var gifPlayback: GIFPlayback?
    private(set) var svgPreview: SVGPreviewSnapshot?
    private(set) var imageAnnotations: ImageAnnotationDocument?
    /// A publication may have reached the same machine even if its response
    /// or connection was lost. Keep the attempted snapshot until read-back.
    private struct AnnotationPublication {
        let state: ImageAnnotationState
        let version: WorkspaceFileVersion
    }
    @ObservationIgnored private var pendingAnnotationPublication: AnnotationPublication?
    private(set) var annotationError: String?
    @ObservationIgnored weak var graphicViewport: PreviewScrollView?
    weak var annotationViewport: ImageAnnotationViewport?
    @ObservationIgnored var graphicViewportPosition: PreviewScrollView.Position?
    /// An accepted text revision owns one native document and its undo stack,
    /// independently of any mounted editor. Unvisited and non-text tabs have none.
    struct NativeDocument {
        let storage: NSTextStorage
        let contentStorage: SourceContentStorage
        let undoManager: UndoManager
    }

    @ObservationIgnored private(set) var nativeDocument: NativeDocument?
    var acceptedTextDocument: NativeDocument {
        guard let nativeDocument else { preconditionFailure("Expected an accepted text document") }
        return nativeDocument
    }
    private var acceptedTextStorage: NSTextStorage { acceptedTextDocument.storage }
    private var acceptedUndoManager: UndoManager { acceptedTextDocument.undoManager }
    @ObservationIgnored private var textEditDelta = TextEditDelta()
    @ObservationIgnored private var nativeEditObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var dirtyBeforeStorageChange: Bool?
    @ObservationIgnored private var insertionFromClean: NSRange?
    @ObservationIgnored private var pendingStorageChangeCheck = false
    @ObservationIgnored var text: String { nativeDocument?.storage.string ?? "" }
    /// The content as last loaded from or saved to disk. `isDirty` is the
    /// difference between this and `text`, so undoing edits back to it (or
    /// retyping the same characters) clears the dirty indicator rather than
    /// leaving it stuck on.
    @ObservationIgnored private var savedText = ""
    /// Actual source bytes, not a re-encoding of decoded or normalized text.
    @ObservationIgnored private var savedSourceVersion: WorkspaceFileVersion?
    // Rename and reconnection advance the target; neither may reuse a prior decode.
    private struct TextReadOptions: Equatable {
        let target: UInt
        let override: TextFileEncoding?
    }
    @ObservationIgnored private var reusableTextReadOptions: TextReadOptions?
    /// Proof about the accepted disk baseline, not the derived table index.
    private(set) var savedTextPreservesOriginalBytes = false
    @ObservationIgnored private var pendingTextPublication: (
        snapshot: TextFileEncoding.Publication, delta: TextEditDelta
    )?
    /// Scroll position and cursor, written back by the editor as they
    /// change. Lives here (not in the view) so the state survives tab
    /// switches, and in the session snapshot so it survives relaunches. Not
    /// published for the same reason as `text`.
    @ObservationIgnored var editorState = EditorState() {
        didSet {
            if editorState.selectionLocation != oldValue.selectionLocation {
                markdownOutlineLocationObserver?.changed()
            }
        }
    }

    private(set) var isDirty = false
    private(set) var fileEncoding = TextFileEncoding.utf8
    @ObservationIgnored private var preferredEncoding: TextFileEncoding?
    private var saveFailure = WorkspaceSaveFailure()
    var saveError: String? {
        get { saveFailure.message }
        set { saveFailure.message = newValue }
    }
    private(set) var reloadError: String?
    /// Why this file cannot be written, or nil while it is writable. Set when
    /// the remote machine it lives on is no longer reachable.
    private(set) var readOnlyReason: String?
    /// Changes only when a clean tab picks up different bytes from disk. Text
    /// editors use this as their identity so an already-mounted pane is rebuilt
    /// with the new content while preserving its stored cursor/scroll state.
    private(set) var reloadRevision: UInt = 0

    /// The editor's scroll view while this file is on screen, so a pane-move
    /// drag can snapshot it for the drag thumbnail. Weak — owned by the mounted
    /// editor, nils out when the pane unmounts.
    @ObservationIgnored weak var editorView: NSView?
    @ObservationIgnored var editorCoordinator: SourceTextEditor.Coordinator?
    let textFind = TextFind()
    @ObservationIgnored private var sourceGitOwner: SourceGitChanges?
    var sourceGitChanges: SourceGitChanges {
        if let sourceGitOwner { return sourceGitOwner }
        let owner = SourceGitChanges(file: self)
        sourceGitOwner = owner
        return owner
    }
    var sourceGitBackend: WorkspaceBackend { backend }
    var canShowSourceGitChanges: Bool { !isRetired && readOnlyReason == nil }

    @ObservationIgnored var preparedLineWidths: (font: NSFont, widths: NativeMeasuredLineWidths.Prepared)?

    /// Clear the retired native generation before dropping or replacing its owner.
    /// A cached SwiftUI/AppKit view may still hold that empty document.
    private func retireNativeEditor(keepingMarkdownLink: Bool = false) {
        delimitedEditingGrid?.cancelEditing()
        delimitedEditTask?.cancel()
        delimitedTable.retire()
        markdownDetailsState.reset()
        cachedSourceNavigation = nil
        invalidateMarkdown()
        pendingMarkdownSource = nil
        markdownNavigationFailed = false
        if !keepingMarkdownLink || pendingMarkdownFragment?.waitsForFileRead != true {
            pendingMarkdownFragment = nil
        }
        delimitedEditContext = nil
        invalidateSVGPreview()
        (graphicViewport as? RasterScrollView)?.retire()
        annotationViewport?.retire()
        retireImageAnnotations()
        originalImageTask?.cancel()
        originalImageTask = nil
        if let nativeEditObserver {
            NotificationCenter.default.removeObserver(nativeEditObserver)
            self.nativeEditObserver = nil
        }
        textFind.detach()
        sourceGitOwner?.detach()
        sourceGitOwner = nil
        let coordinator = editorCoordinator
        editorCoordinator = nil
        editorView = nil
        preparedLineWidths = nil
        coordinator?.retireObsoleteDocument()
        nativeDocument?.undoManager.removeAllActions()
        nativeDocument?.storage.setAttributedString(NSAttributedString(string: ""))
        savedText = ""
        savedSourceVersion = nil
        reusableTextReadOptions = nil
        savedTextPreservesOriginalBytes = false
        pendingTextPublication = nil
        dirtyBeforeStorageChange = nil
        insertionFromClean = nil
        textEditDelta = .init()
    }

    func retireContent() {
        isRetired = true
        filePresentation = nil
        sourceSyntaxLanguage = nil
        markdownFind?.dismiss()
        markdownFind = nil
        delimitedDraft = nil
        saveError = nil
        htmlPreview = nil
        targetGeneration &+= 1
        markdownConsumers.removeAll()
        gifPlayback = nil
        graphicViewportPosition = nil
        invalidateReload()
        retireMedia()
        versionPreviewMedia = nil
        retireDocumentPreview()
        content = .loading
        retireNativeEditor()
        nativeDocument = nil
    }

    func deactivate() {
        cancelMarkdownLocation()
        invalidateSourceNavigation()
        mediaPlayer?.pause()
        autoSaveOnFocusLoss()
    }

    func handleMediaEnvironmentEvent(_ event: NativeMediaEnvironmentObservation.Event) {
        guard !isRetired, let player = mediaPlayer else { return }
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        switch event {
        case .sleep:
            mediaSleeping = true
        case .wake:
            mediaSleeping = false
            reloadFromDiskIfClean()
        case .outputChanged:
            if !mediaSleeping { reloadFromDiskIfClean() }
        }
    }

    private func installMedia(_ media: NativeMedia) {
        let player = media.makePlayer()
        mediaPlayer = player
        mediaEnvironmentObservation = NativeMediaEnvironmentObservation { [weak self, weak player] event in
            guard let self, let player, self.mediaPlayer === player else { return }
            self.handleMediaEnvironmentEvent(event)
        }
    }

    private func retireMedia() {
        mediaEnvironmentObservation?.invalidate()
        mediaEnvironmentObservation = nil
        mediaSleeping = false
        if case .media(let media) = content { media.asset.cancelLoading() }
        mediaPlayer?.pause()
        mediaPlayer?.currentItem?.cancelPendingSeeks()
        mediaPlayer?.replaceCurrentItem(with: nil)
        mediaPlayer = nil
    }

    private func installNativeDocument(_ text: String, paragraphs: [SourceContentStorage.Paragraph],
                                       index: SourceContentStorage.InitialIndex?) {
        markdownCollapsedHeadings.removeAll()
        markdownDetailsState.reset()
        let storage = NSTextStorage(string: text)
        let contentStorage = SourceContentStorage()
        contentStorage.install(storage, paragraphs: paragraphs, index: index)
        savedText = storage.string
        // A cached, retired NSTextView must never receive the new undo stack.
        nativeDocument = NativeDocument(storage: storage, contentStorage: contentStorage,
                                        undoManager: UndoManager())
        let identity = ObjectIdentifier(storage)
        nativeEditObserver = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: storage, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let storage = self.nativeDocument?.storage,
                      ObjectIdentifier(storage) == identity,
                      storage.editedMask.contains(.editedCharacters) else { return }
                self.nativeStorageDidChange(in: storage)
            }
        }
    }

    /// Direct offscreen storage edits must not be invisible to dirty state.
    /// A mounted editor supplies the exact old/new range later in this same
    /// notification; only direct edits require one deferred full reconciliation.
    private func nativeStorageDidChange(in storage: NSTextStorage) {
        guard case .text = content else { return }
        onBrowsingDocumentEdit?()
        let edited = storage.editedRange
        let delta = storage.changeInLength
        if let offset = markdownReadingOffset {
            if offset >= NSMaxRange(edited) - delta {
                markdownReadingOffset = offset + delta
            } else if offset >= edited.location {
                markdownReadingOffset = min(offset, NSMaxRange(edited))
            }
        }
        if !markdownCollapsedHeadings.isEmpty {
            markdownCollapsedHeadings = Set(markdownCollapsedHeadings.compactMap {
                $0.moved(by: edited, delta: delta)
            })
        }
        markdownDetailsState.move(by: edited, delta: delta)
        textEditRevision &+= 1
        sourceGitOwner?.documentChanged()
        invalidateMarkdown(keepingLast: true)
        invalidateSourceNavigation()
        cancelMarkdownLocation()
        markdownNavigationFailed = false
        pendingMarkdownSource = nil
        if pendingMarkdownFragment != nil { pendingMarkdownFragment = nil }
        preparedLineWidths = nil
        cancelSourceInputPreparation()
        if dirtyBeforeStorageChange != nil { nativeTextChangedWithoutReplacement() }
        dirtyBeforeStorageChange = isDirty
        if !isDirty {
            isDirty = true
            invalidateReload()
        }
        guard !pendingStorageChangeCheck else { return }
        pendingStorageChangeCheck = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingStorageChangeCheck = false
            guard self.dirtyBeforeStorageChange != nil else { return }
            self.nativeTextChangedWithoutReplacement()
            self.refreshDirtyState()
        }
    }

    isolated deinit {
        sourceInputPreparation?.source.cancel()
        markdownTask?.task.cancel()
        htmlPreview?.retire()
        retireDocumentPreview()
        if let nativeEditObserver { NotificationCenter.default.removeObserver(nativeEditObserver) }
    }

    nonisolated static let maxTextBytes = 32 << 20
    nonisolated static let maxImageBytes = 256 << 20
    private nonisolated static let imageExtensionHints: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp", "icns",
    ]

    private enum ReloadDemand {
        case scheduled, reading, needsFollowUp
    }

    @ObservationIgnored private var reloadGeneration: UInt = 0
    @ObservationIgnored private var isRetired = false
    private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var originalImageTask: (id: UUID, cancel: () -> Void)?
    @ObservationIgnored private var reloadDemand = ReloadDemand.scheduled
    /// A previously requested read must resume after reconnect; restored tabs
    /// that no consumer has touched must remain lazy.
    @ObservationIgnored private var hasReadDemand = false
    /// Changes when a rename or remote reconnect changes the save target.
    /// An in-flight write must not claim to have saved a different target.
    private var targetGeneration: UInt = 0 {
        didSet {
            htmlPreview?.invalidate()
            cachedMarkdownResource = nil
            invalidateMarkdown()
            invalidateSourceNavigation()
            cancelMarkdownLocation()
            pendingMarkdownSource = nil
            pendingMarkdownFragment = nil
            markdownNavigationFailed = false
            invalidateSVGPreview()
            gifPlayback?.reset()
        }
    }
    @ObservationIgnored private var lastSaveTask: Task<Void, Never>?
    @ObservationIgnored private var saveLatestRequested = false
    /// Encoding changes are explicit user actions, never merged or silently dropped.
    @ObservationIgnored private var pendingEncodingSaves: [TextFileEncoding] = []
    private var fileMutationHeld = false
    @ObservationIgnored private var saveDeferredUntilMutation = false
    @ObservationIgnored private var deletedFromWorkspace = false
    var isSaving: Bool { lastSaveTask != nil }
    var autoSaveSuspendedForClose = false
    @ObservationIgnored private var openingSavedHTML = false
    /// The workspace this file lives on. The tab keeps its own, so it never
    /// follows the session onto another machine — and re-binds to a new
    /// connection to the same machine when one arrives.
    // A link's authorization must also apply to the actual first content
    // read, not just to its earlier path resolution. Once accepted, the
    // explicitly opened document is an ordinary file tab.
    @ObservationIgnored private var openingReadDirectory: String?
    @ObservationIgnored private var backend: WorkspaceBackend
    @ObservationIgnored private var versionResource: PreviewResource?
    @ObservationIgnored private var readVersionPreviewBytes: (@Sendable (Int) async throws -> Data)?
    @ObservationIgnored private var versionPreviewMedia: MarkdownMedia.Accepted?

    /// The workspace this file belongs to: nil for this Mac, else the machine
    /// it was opened from. Part of the tab's identity, so the same path on two
    /// machines is two tabs, and a file opened locally is never read-only.
    let workspaceIdentity: String?
    private var previewOverride: Bool?
    @ObservationIgnored lazy var delimitedTable = DelimitedTableControls()
    // An exact grid history retains its logical position and dialect across Undo/Redo.
    // A native-source edit changes the revision and invalidates this proof.
    @ObservationIgnored private var delimitedEditContext: (
        revision: String, separator: DelimitedTableIndex.Separator, position: String?
    )?
    private weak var delimitedEditingGrid: DelimitedGrid?
    private(set) var delimitedEditTask: Task<Bool, Never>?
    private(set) var delimitedDraft: DelimitedDraft? {
        didSet { delimitedDraftRevision &+= 1 }
    }
    @ObservationIgnored private var delimitedDraftRevision: UInt = 0
    var hasQueuedDelimitedInput: Bool { delimitedEditingGrid != nil || delimitedEditTask != nil }
    var hasPendingDelimitedEdit: Bool { hasQueuedDelimitedInput || delimitedDraft != nil }

    struct DraftRevision: Equatable {
        let source: String
        let table: UInt
        let annotation: ObjectIdentifier?
        let annotationEdits: UInt?
    }

    var draftRevision: DraftRevision {
        DraftRevision(source: textPreviewRequestID, table: delimitedDraftRevision,
                      annotation: imageAnnotations.map(ObjectIdentifier.init),
                      annotationEdits: imageAnnotations?.editRevision)
    }

    /// Uncommitted input is owned by the native editor, not the saved text buffer.
    var hasMarkedSourceText: Bool {
        let editor = editorCoordinator?.scrollView?.documentView as? NativeCodeTextView
        return editor?.hasMarkedText() == true
    }

    var canReplaceBrowsingTab: Bool {
        !isRetired && !isDirty && !isSaving && saveError == nil && !autoSaveSuspendedForClose
            && !hasPendingDelimitedEdit && !fileMutationHeld && pendingTextPublication == nil
            && pendingAnnotationPublication == nil && !hasMarkedSourceText
    }

    private var textEditRevision: UInt = 0
    @ObservationIgnored private var cachedMarkdownResource: PreviewResource?
    @ObservationIgnored var markdownReadingOffset: Int? {
        didSet {
            if markdownReadingOffset != oldValue { markdownOutlineLocationObserver?.changed() }
        }
    }
    // Only a mounted outline listens; scroll positions stay outside Observation.
    @ObservationIgnored var markdownOutlineLocationObserver: (id: UUID, changed: () -> Void)?
    @ObservationIgnored var markdownReadingViewportY: CGFloat = 0
    var markdownSourceOffset: Int?
    @ObservationIgnored var pendingMarkdownSource: (request: String, offset: Int, focus: Bool)?
    enum MarkdownFragment: Equatable {
        case snapshot(String)
        case link(String)

        var waitsForFileRead: Bool {
            if case .link = self { return true }
            return false
        }
    }

    var pendingMarkdownFragment: MarkdownFragment?

    var readyMarkdownFragment: String? {
        switch pendingMarkdownFragment {
        case .snapshot(let name): return name
        case .link(let name): return reloadTask == nil ? name : nil
        case nil: return nil
        }
    }
    var markdownNavigationFailed = false
    private var markdownLocationTask: Task<Bool, Never>?
    var isPreparingMarkdownLocation: Bool { markdownLocationTask != nil && editorView == nil }
    @ObservationIgnored let markdownDetailsState = MarkdownDetailsState()
    var markdownCollapsedHeadings: Set<MarkdownDocument.HeadingIdentity> = []

    final class MarkdownSnapshot {
        let document: MarkdownDocument
        let request: String
        let target: String

        init(document: MarkdownDocument, request: String, target: String) {
            self.document = document
            self.request = request
            self.target = target
        }
    }

    private(set) var markdownSnapshot: MarkdownSnapshot?
    weak var markdownFind: MarkdownReaderFind?
    private var markdownFailedRequest: String?
    private enum MarkdownConsumer {
        case reader
        case source(AsyncStream<Void>.Continuation)
    }

    @ObservationIgnored private var markdownConsumers: [UUID: MarkdownConsumer] = [:]
    @ObservationIgnored private var markdownTask: (request: String, task: Task<Void, Never>)?
    @ObservationIgnored private let parseMarkdown: (String) async throws -> MarkdownDocument
    @ObservationIgnored private var cachedSourceNavigation: MarkdownNavigationIndex?

    private func invalidateSourceNavigation() {
        cachedSourceNavigation = nil
        editorCoordinator?.invalidateSourceNavigation()
    }

    var currentSourceNavigation: MarkdownNavigationIndex? {
        cachedSourceNavigation ?? currentMarkdownSnapshot?.document.navigationIndex
    }

    func sourceNavigation() async -> MarkdownNavigationIndex? {
        guard !Task.isCancelled else { return nil }
        if let index = currentSourceNavigation {
            cachedSourceNavigation = index
            return index
        }
        let request = textPreviewRequestID
        let consumer = UUID()
        let (finished, completion) = AsyncStream<Void>.makeStream()
        defer { releaseMarkdown(consumer) }
        guard retainMarkdown(consumer, as: .source(completion)) != nil else { return nil }
        // Wait for this consumer, not for the shared Task. Cancellation
        // ends the stream immediately while a mounted reader can keep parsing.
        var iterator = finished.makeAsyncIterator()
        _ = await iterator.next(isolation: MainActor.shared)
        guard !Task.isCancelled, textPreviewRequestID == request,
              let index = currentMarkdownSnapshot?.document.navigationIndex else { return nil }
        cachedSourceNavigation = index
        return index
    }

    var currentMarkdownSnapshot: MarkdownSnapshot? {
        guard let markdownSnapshot, markdownSnapshot.request == textPreviewRequestID else { return nil }
        return markdownSnapshot
    }

    var markdownFailed: Bool { markdownFailedRequest == textPreviewRequestID }

    @discardableResult
    func retainMarkdown(_ consumer: UUID) -> Task<Void, Never>? {
        retainMarkdown(consumer, as: .reader)
    }

    private func retainMarkdown(_ consumer: UUID, as kind: MarkdownConsumer) -> Task<Void, Never>? {
        guard !isRetired, canPreviewMarkdown else { return nil }
        markdownConsumers[consumer] = kind
        return refreshMarkdown(for: consumer)
    }

    func releaseMarkdown(_ consumer: UUID) {
        guard markdownConsumers.removeValue(forKey: consumer) != nil, markdownConsumers.isEmpty else { return }
        invalidateMarkdown()
    }

    private func finishMarkdownSourceWaiters() {
        for consumer in markdownConsumers.values {
            if case .source(let completion) = consumer { completion.finish() }
        }
    }

    @discardableResult
    func refreshMarkdown(for consumer: UUID) -> Task<Void, Never>? {
        guard !isRetired, canPreviewMarkdown, markdownConsumers[consumer] != nil,
              currentMarkdownSnapshot == nil, !markdownFailed else { return nil }
        let request = textPreviewRequestID
        if let markdownTask, markdownTask.request == request { return markdownTask.task }
        markdownTask?.task.cancel()
        let target = fileContentRevision
        let debounce = markdownSnapshot?.target == target
        let task = Task { [weak self] in
            do {
                if debounce { try await Task.sleep(for: .milliseconds(150)) }
                guard !Task.isCancelled, let source = self?.text, let parse = self?.parseMarkdown else { return }
                let document = try await parse(source)
                guard !Task.isCancelled, let self, self.textPreviewRequestID == request,
                      !self.markdownConsumers.isEmpty else { return }
                self.markdownCollapsedHeadings.formIntersection(Set(document.headingOutline.map(\.identity)))
                self.markdownDetailsState.reconcile(with: document)
                if self.cachedSourceNavigation != nil { self.cachedSourceNavigation = document.navigationIndex }
                self.markdownSnapshot = MarkdownSnapshot(document: document, request: request, target: target)
                self.markdownTask = nil
                self.finishMarkdownSourceWaiters()
                if self.markdownReadingOffset == nil { self.editorCoordinator?.refreshMarkdownViewport() }
            } catch {
                guard !Task.isCancelled, let self, self.textPreviewRequestID == request else { return }
                self.invalidateMarkdown()
                self.markdownFailedRequest = request
            }
        }
        markdownTask = (request, task)
        return task
    }

    private func cancelMarkdownLocation() {
        markdownLocationTask?.cancel()
        markdownLocationTask = nil
        if pendingMarkdownSource?.focus == true { pendingMarkdownSource = nil }
        if pendingMarkdownFragment != nil { pendingMarkdownFragment = nil }
    }

    @discardableResult
    func locateMarkdownSource(_ offset: Int) -> Bool {
        guard let storage = nativeDocument?.storage, offset >= 0, offset <= storage.length else { return false }
        markdownNavigationFailed = false
        pendingMarkdownSource = (request: textPreviewRequestID, offset: offset, focus: true)
        editorCoordinator?.consumePendingMarkdownSource()
        return true
    }

    /// Once a user action selects this file, loading and locating belong to
    /// the destination. Unmounting the old reader is not a cancellation.
    func resolveMarkdownLocation(_ location: MarkdownFileLocation?, fragment: String?,
                                 isCurrent: @escaping () -> Bool) async -> Bool {
        cancelMarkdownLocation()
        markdownNavigationFailed = false
        let task = Task { [weak self] in
            guard let self else { return false }
            defer { if !Task.isCancelled { self.markdownLocationTask = nil } }
            do {
                try await self.waitForText()
                guard isCurrent(), !Task.isCancelled else { return false }
                let request = self.textPreviewRequestID
                let offset: Int?
                if let location {
                    offset = await location.offset(in: self.text)
                } else if let fragment {
                    offset = await self.sourceNavigation()?.anchorTarget(fragment)?.sourceOffset
                } else { return true }
                guard isCurrent(), !Task.isCancelled, self.textPreviewRequestID == request else { return false }
                guard let offset else {
                    self.markdownNavigationFailed = true
                    return false
                }
                return self.locateMarkdownSource(offset)
            } catch {
                return false
            }
        }
        markdownLocationTask = task
        return await task.value
    }

    private func invalidateMarkdown(keepingLast: Bool = false) {
        markdownTask?.task.cancel()
        markdownTask = nil
        finishMarkdownSourceWaiters()
        if !keepingLast, markdownSnapshot != nil { markdownSnapshot = nil }
        if markdownFailedRequest != nil { markdownFailedRequest = nil }
        if markdownSourceOffset != nil { markdownSourceOffset = nil }
    }

    var previewKind: FilePreviewKind? { FilePreviewKind(path: path) }

    var isMediaFile: Bool { NativeMedia.candidate((path as NSString).pathExtension) != nil }

    var canPreviewFile: Bool {
        guard case .text = content else { return false }
        return previewKind != nil
    }

    var canChangePreviewFromMenu: Bool {
        canPreviewFile && !isRetired && delimitedEditTask == nil && delimitedDraft == nil
            && delimitedEditingGrid?.canFinishEditing != false
    }

    var canPreviewMarkdown: Bool { canPreviewFile && previewKind == .markdown }

    var isGitVersionPreview: Bool { versionResource != nil }

    var offersTextEncoding: Bool {
        switch content {
        case .text: true
        case .unavailable: !isMediaFile && !ReadOnlyDocument.isCandidate(path)
        case .loading, .image, .media, .document: false
        }
    }

    var canReopenWithEncoding: Bool {
        offersTextEncoding && !isRetired && readOnlyReason == nil && !hasSaveConflict && canReplaceEncoding
    }

    private var canReplaceEncoding: Bool {
        !isDirty && !isSaving && !hasPendingDelimitedEdit && !fileMutationHeld && pendingTextPublication == nil
    }

    var canSaveWithEncoding: Bool {
        guard case .text = content else { return false }
        return !isRetired && readOnlyReason == nil && reloadError == nil && !hasSaveConflict && !fileMutationHeld
    }

    var showsFilePreview: Bool {
        guard let previewKind else { return false }
        if let previewOverride { return previewOverride }
        switch previewKind {
        case .markdown, .html: return false
        case .delimited, .svg: return true
        }
    }

    var fileContentRevision: String { "\(id)-\(targetGeneration)-\(reloadRevision)" }
    var textPreviewRequestID: String { "\(fileContentRevision)-\(textEditRevision)" }
    private(set) var previewAssetRevision: UInt = 0

    private var documentEditRevision: String { "\(id)-\(reloadRevision)-\(textEditRevision)" }

    struct DelimitedSnapshot {
        let index: DelimitedTableIndex
        let source: String
        let requestID: String
        let documentRevision: String

        var parseRequest: DelimitedTableControls.ParseRequest {
            .init(source: requestID)
        }
    }

    struct DelimitedDraft {
        let cell: DelimitedTablePresentation.Cell
        let value: String
        let snapshot: DelimitedSnapshot
        let selection: DelimitedTableControls.PendingSelection?
    }

    func delimitedSnapshot() async throws -> DelimitedSnapshot? {
        guard !isRetired, case .text = content, savedSourceVersion != nil,
              let preferred = DelimitedTableIndex.Separator.preferred(for: path) else { return nil }
        let request = textPreviewRequestID
        let source = text
        let revision = documentEditRevision
        let selected = delimitedEditContext.flatMap { $0.revision == revision ? $0.separator : nil }
        let index = try await DelimitedTableIndex.parse(source, preferred: preferred, selected: selected)
        try Task.checkCancellation()
        guard request == textPreviewRequestID else { return nil }
        return DelimitedSnapshot(index: index, source: source, requestID: request,
                                 documentRevision: revision)
    }

    private func matchesDelimitedDocument(_ snapshot: DelimitedSnapshot) -> Bool {
        guard !isRetired, case .text = content else { return false }
        return snapshot.documentRevision == documentEditRevision && savedTextPreservesOriginalBytes &&
            snapshot.index.issue == nil && !snapshot.index.hasAmbiguousSeparator
    }

    func canEditDelimited(_ snapshot: DelimitedSnapshot) -> Bool {
        matchesDelimitedDocument(snapshot) && previewKind == .delimited &&
            readOnlyReason == nil && reloadError == nil && !fileMutationHeld &&
            snapshot.requestID == textPreviewRequestID
    }

    func beginDelimitedEditing(in grid: DelimitedGrid, using snapshot: DelimitedSnapshot) -> Bool {
        guard !hasPendingDelimitedEdit, canEditDelimited(snapshot) else { return false }
        delimitedEditingGrid = grid
        invalidateReload()
        return true
    }

    func endDelimitedEditing(in grid: DelimitedGrid) {
        if delimitedEditingGrid === grid { delimitedEditingGrid = nil }
    }

    func commitDelimitedEditing(in grid: DelimitedGrid, draft: DelimitedDraft) {
        guard delimitedEditingGrid === grid else { return }
        delimitedEditingGrid = nil
        enqueueDelimitedEdit(.cells([draft.cell: draft.value]), using: draft.snapshot, selecting: nil, draft: draft)
    }

    func retainDelimitedEditing(in grid: DelimitedGrid, draft: DelimitedDraft) {
        guard delimitedEditingGrid === grid else { return }
        delimitedEditingGrid = nil
        delimitedDraft = draft
    }

    var canRetryDelimitedDraft: Bool {
        guard let draft = delimitedDraft, delimitedEditTask == nil else { return false }
        return canEditDelimited(draft.snapshot) && draft.snapshot.parseRequest == delimitedTable.request(for: self)
    }

    func retryDelimitedDraft() {
        guard canRetryDelimitedDraft, let draft = delimitedDraft else { return }
        enqueueDelimitedEdit(.cells([draft.cell: draft.value]), using: draft.snapshot, selecting: nil, draft: draft)
    }

    func discardDelimitedDraft() {
        guard delimitedEditTask == nil, delimitedDraft != nil else { return }
        delimitedDraft = nil
        if saveError == delimitedTable.editError { saveError = nil }
        delimitedTable.editError = nil
    }

    @discardableResult
    func submitDelimitedEdit(_ change: DelimitedTableMutation.Change, using snapshot: DelimitedSnapshot,
                             selecting cell: DelimitedTablePresentation.Cell? = nil) -> Task<Bool, Never>? {
        guard !hasPendingDelimitedEdit, canEditDelimited(snapshot) else { return nil }
        return enqueueDelimitedEdit(change, using: snapshot, selecting: cell)
    }

    /// An accepted native input belongs to the document, not to the view or
    /// connection. Transport loss prevents new input and writes, but cannot
    /// discard an input transaction already accepted by this document.
    @discardableResult
    private func enqueueDelimitedEdit(_ change: DelimitedTableMutation.Change, using snapshot: DelimitedSnapshot,
                                      selecting cell: DelimitedTablePresentation.Cell?,
                                      draft: DelimitedDraft? = nil) -> Task<Bool, Never> {
        let message = if case .paste = change {
            String(localized: "Could not paste into the table.", table: "Editor")
        } else {
            String(localized: "Could not edit the table.", table: "Editor")
        }
        let encoding = fileEncoding
        invalidateReload()
        let task = Task { [weak self] in
            guard let self else { return false }
            defer { delimitedEditTask = nil }
            do {
                delimitedTable.pendingSelection = draft?.selection ?? cell.map(DelimitedTableControls.PendingSelection.cell)
                try await applyAcceptedDelimitedEdit(change, using: snapshot, encoding: encoding)
                if documentEditRevision == snapshot.documentRevision { delimitedTable.pendingSelection = nil }
                if draft != nil { delimitedDraft = nil }
                if saveError == delimitedTable.editError { saveError = nil }
                delimitedTable.editError = nil
                return true
            } catch {
                delimitedTable.pendingSelection = nil
                if !Task.isCancelled {
                    if let draft { delimitedDraft = draft }
                    delimitedTable.editError = message
                }
                return false
            }
        }
        delimitedEditTask = task
        return task
    }

    /// Accepted edits belong to the file, but marked input still belongs to its mounted editor.
    func finishDelimitedInput() -> Bool {
        delimitedEditingGrid?.finishEditing()
        return delimitedEditingGrid == nil
    }

    private func finishPendingDelimitedEdit() async -> Bool {
        guard finishDelimitedInput() else { return false }
        if let task = delimitedEditTask, !(await task.value) {
            saveError = delimitedTable.editError
            return false
        }
        return !hasPendingDelimitedEdit
    }

    private func applyAcceptedDelimitedEdit(_ change: DelimitedTableMutation.Change,
                                            using snapshot: DelimitedSnapshot,
                                            encoding: TextFileEncoding) async throws {
        guard matchesDelimitedDocument(snapshot) else { throw WorkspaceError.changedExternally }
        let storage = ObjectIdentifier(acceptedTextStorage)
        let prepared = try await DelimitedTableMutation.prepare(
            change, source: snapshot.source, index: snapshot.index, encoding: encoding
        )
        try Task.checkCancellation()
        // Publishing an encoding changes the saved baseline, not the accepted draft.
        // A subsequent save validates the draft against the newly selected encoding.
        // The native character revision is advanced by every edit notification.
        // With the same storage and revision, this is the snapshot already
        // validated by prepare; do not read each old fragment again.
        guard matchesDelimitedDocument(snapshot), nativeDocument.map({ ObjectIdentifier($0.storage) }) == storage else {
            throw WorkspaceError.changedExternally
        }
        guard !prepared.replacements.isEmpty else { return }
        if let editor = editorCoordinator?.scrollView?.documentView as? NativeCodeTextView {
            guard !editor.hasMarkedText() else { throw WorkspaceError.changedExternally }
            editor.breakUndoCoalescing()
        }
        while acceptedUndoManager.groupingLevel > 0 {
            acceptedUndoManager.endUndoGrouping()
        }
        acceptedUndoManager.beginUndoGrouping()
        applyDocumentReplacements(prepared, undoing: false, undoRevision: nil, positions: nil,
                                  separator: snapshot.index.separator, change: .init(change))
        acceptedUndoManager.endUndoGrouping()
    }

    private func applyDocumentReplacements(_ prepared: DelimitedTableMutation.Prepared,
                                           undoing: Bool, undoRevision: String?,
                                           positions: (before: String, after: String)?,
                                           separator: DelimitedTableIndex.Separator,
                                           change: DelimitedTableControls.ProjectionChange) {
        let storage = acceptedTextStorage
        if let undoRevision, undoRevision != documentEditRevision {
            // Interleaved native source edits may have restored the expected
            // text at a new revision. Prove the exact ranges before replay.
            let characters = storage.mutableString
            let length = characters.length
            for (index, edit) in prepared.replacements.enumerated() {
                let range = undoing ? prepared.inverseRanges[index] : edit.range
                let expected = undoing ? edit.new : edit.old
                guard NSMaxRange(range) <= length,
                      characters.compare(expected, options: .literal, range: range) == .orderedSame else { return }
            }
        }
        let previousRequest = delimitedTable.request(for: self)
        let previousRevision = documentEditRevision
        let previousPosition = delimitedEditContext.flatMap { $0.revision == previousRevision ? $0.position : nil }
        storage.beginEditing()
        for (index, edit) in prepared.replacements.enumerated() {
            let range = undoing ? prepared.inverseRanges[index] : edit.range
            storage.replaceCharacters(in: range, with: undoing ? edit.old : edit.new)
        }
        storage.endEditing()
        let appliedRevision = documentEditRevision
        let transition = positions ?? (before: previousPosition ?? previousRevision, after: appliedRevision)
        let from = undoing ? transition.after : transition.before
        let to = undoing ? transition.before : transition.after
        let followsGridHistory = positions == nil || previousPosition == from
        delimitedEditContext = (appliedRevision, separator, followsGridHistory ? to : nil)
        if followsGridHistory {
            delimitedTable.acceptEdit(undoing ? change.inverse : change, from: previousRequest,
                                      to: delimitedTable.request(for: self), documentRevision: appliedRevision,
                                      positions: (from, to))
        } else {
            // Matching replacement fragments prove the undo, not the surrounding grid geometry.
            delimitedTable.finishProjectionUpdate()
        }
        acceptedUndoManager.registerUndo(withTarget: storage) { [weak self] target in
            MainActor.assumeIsolated {
                guard let self, self.nativeDocument?.storage === target, !self.isRetired else { return }
                self.applyDocumentReplacements(prepared, undoing: !undoing, undoRevision: appliedRevision,
                                               positions: transition, separator: separator, change: change)
            }
        }
        nativeTextChangedWithoutReplacement()
        refreshDirtyState()
    }

    @discardableResult
    func setFilePreview(_ enabled: Bool) -> Bool {
        guard previewKind != nil, finishDelimitedInput() else { return false }
        switch content {
        case .text, .loading, .unavailable:
            // Requested presentation is independent of read/decode success.
            previewOverride = enabled
            return true
        case .image, .media, .document: return false
        }
    }

    private func previewAssetDirectory(in directory: String?) -> String? {
        guard readOnlyReason == nil else { return nil }
        // A Finder-opened document may be outside the active project's root.
        // Its own parent is the narrowest authorized scope for relative assets.
        return directory.flatMap { LocalPathScope.contains(path, in: $0) ? $0 : nil }
            ?? (path as NSString).deletingLastPathComponent
    }

    func previewResource(in directory: String?) -> PreviewResource {
        if let versionResource { return versionResource }
        let authorized = previewAssetDirectory(in: directory)
        if previewKind == .markdown,
           let cached = cachedMarkdownResource, cached.path == path, cached.directory == authorized {
            return cached
        }
        let resource = PreviewResource(path: path, directory: authorized, backend: backend)
        if previewKind == .markdown { cachedMarkdownResource = resource }
        return resource
    }

    private func invalidateSVGPreview() {
        (graphicViewport as? SVGPreviewScrollView)?.clear()
        svgPreview = nil
    }

    func showSVGPreview(request: String) async {
        guard !Task.isCancelled, !isRetired, canPreviewFile, previewKind == .svg,
              request == textPreviewRequestID, svgPreview?.request != request else { return }
        do {
            if svgPreview != nil { try await Task.sleep(for: .milliseconds(120)) }
            guard !isRetired, request == textPreviewRequestID else { return }
            let artwork = try await SVGPreviewSnapshot.parse(text)
            try Task.checkCancellation()
            guard !isRetired, previewKind == .svg, request == textPreviewRequestID else { return }
            svgPreview = SVGPreviewSnapshot(request: request,
                                            drawing: .init(request: request, artwork: artwork), error: nil)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, !isRetired, previewKind == .svg, request == textPreviewRequestID else { return }
            let message: String
            if case WorkspaceError.tooLarge = error {
                message = String(localized: "SVG is too large to preview. You can still edit the source.", table: "Editor")
            } else {
                let description = String(localized: "Could not display this SVG.", table: "Editor")
                let diagnostic = error as NSError
                message = diagnostic.domain == XMLParser.errorDomain
                    ? description + " " + diagnostic.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                    : description
            }
            svgPreview = SVGPreviewSnapshot(request: request, drawing: svgPreview?.drawing, error: message)
        }
    }

    func svgOutputDrawing(request: String) -> SVGArtwork.Vector? {
        guard !isRetired, canPreviewFile, previewKind == .svg, reloadError == nil,
              readOnlyReason == nil, request == textPreviewRequestID,
              let drawing = svgPreview?.drawing, drawing.request == request else { return nil }
        return drawing.artwork
    }

    private func svgPNG(request: String, options: SVGArtwork.PNGOptions) async throws -> Data {
        guard let artwork = svgOutputDrawing(request: request) else { throw WorkspaceError.changedExternally }
        let png = try await SVGArtwork.png(artwork, options: options)
        try Task.checkCancellation()
        guard svgOutputDrawing(request: request) != nil else { throw WorkspaceError.changedExternally }
        return png
    }

    func copySVGPNG(request: String, options: SVGArtwork.PNGOptions, to pasteboard: NSPasteboard = .general) async throws {
        let png = try await svgPNG(request: request, options: options)
        pasteboard.clearContents()
        guard pasteboard.setData(png, forType: .png) else { throw CocoaError(.fileWriteUnknown) }
    }

    func exportSVGPNG(request: String, options: SVGArtwork.PNGOptions, to destination: URL) async throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "png" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let png = try await svgPNG(request: request, options: options)
        try await LocalWorkspaceBackend.shared.writeNewFile(path: destination.path, data: png)
    }

    var canRunLocalHTML: Bool {
        canPreviewFile && previewKind == .html && workspaceIdentity == nil &&
            backend is LocalWorkspaceBackend && !isRetired && readOnlyReason == nil &&
            reloadError == nil && !fileMutationHeld && !autoSaveSuspendedForClose
    }

    /// Never stage or execute the editor's in-memory draft. Verify that the
    /// real local file still has the accepted saved bytes before granting WebKit access.
    func savedHTMLForBrowser(request: String) async throws -> URL {
        guard canRunLocalHTML, request == textPreviewRequestID,
              lastSaveTask == nil, let version = savedSourceVersion else {
            throw WorkspaceError.changedExternally
        }
        let path = self.path
        let resolved = try await Self.checkSavedHTML(path: path, version: version)
        try Task.checkCancellation()
        guard canRunLocalHTML, request == textPreviewRequestID,
              lastSaveTask == nil, version == savedSourceVersion,
              LocalPathScope.physicalPath(path) == resolved.path,
              LocalFileIdentity.read(resolved.path) == resolved.identity else {
            throw WorkspaceError.changedExternally
        }
        return URL(fileURLWithPath: resolved.path)
    }

    @concurrent private static func checkSavedHTML(
        path: String, version: WorkspaceFileVersion
    ) async throws -> (path: String, identity: LocalFileIdentity) {
        let resolved = try LocalWorkspaceBackend.readableFile(at: path)
        let bytes = try await LocalWorkspaceBackend.shared.read(path: resolved.path, maxBytes: version.byteCount)
        guard version.matches(bytes), LocalFileIdentity.read(resolved.path) == resolved.identity else {
            throw WorkspaceError.changedExternally
        }
        return (resolved.path, resolved.identity)
    }

    /// The explicit "open saved version" action is not an ordinary focus-save
    /// request. Resign the actual native editor synchronously while suppression
    /// is active; Dock deactivation then uses the same boundary. Later genuine
    /// focus transitions and explicit Save retain their usual behavior.
    func openSavedHTMLWithoutAutoSave<T>(_ open: () -> T) throws -> T {
        guard canRunLocalHTML, lastSaveTask == nil else { throw WorkspaceError.changedExternally }
        openingSavedHTML = true
        defer { openingSavedHTML = false }
        if let editor = editorCoordinator?.scrollView?.documentView as? NativeCodeTextView,
           let window = editor.window, window.firstResponder === editor {
            guard !editor.hasMarkedText(), window.makeFirstResponder(nil) else {
                throw WorkspaceError.changedExternally
            }
        }
        return open()
    }

    func revealHTMLFragment(_ fragment: String) {
        if let htmlPreview { htmlPreview.revealFragment(fragment) }
        else { pendingHTMLFragment = fragment }
    }

    func showHTMLPreview(request: String, in directory: String?,
                         openLink: ((MarkdownNavigation) async -> Bool)? = nil) async {
        guard !Task.isCancelled, !isRetired, canPreviewFile, previewKind == .html,
              request == textPreviewRequestID else { return }
        let assets = previewAssetRevision
        let preview = htmlPreview ?? HTMLPreview()
        if htmlPreview == nil { htmlPreview = preview }
        preview.openLink = openLink
        preview.hoverWorkspace = workspaceIdentity
        if let pendingHTMLFragment {
            self.pendingHTMLFragment = nil
            preview.revealFragment(pendingHTMLFragment)
        }
        await preview.display(text, resource: previewResource(in: directory), target: fileContentRevision,
                              request: request, assets: assets) {
            !isRetired && request == textPreviewRequestID && assets == previewAssetRevision
        }
    }

    func mountedPreviewAssetDirectory(in directory: String?) -> String? {
        guard !isRetired, versionResource?.isPinnedVersion != true,
              readOnlyReason == nil || versionResource != nil else { return nil }
        switch previewKind {
        case .markdown where markdownFind != nil:
            return versionResource?.directory ?? previewAssetDirectory(in: directory)
        case .html: return htmlPreview?.mountedAssetDirectory
        default: return nil
        }
    }

    func refreshPreviewAssets() {
        guard !isRetired, readOnlyReason == nil || versionResource?.isPinnedVersion == false else { return }
        switch previewKind {
        case .markdown:
            cachedMarkdownResource = nil
            previewAssetRevision &+= 1
        case .html where htmlPreview?.hasRefreshableAssets == true:
            previewAssetRevision &+= 1
        default:
            break
        }
    }

    private nonisolated struct LoadedContent: Sendable {
        let content: Content
        let text: String
        let encoding: TextFileEncoding?
        let decodingFailed: Bool
        let sourceVersion: WorkspaceFileVersion?
        var annotations: ImageAnnotationSidecar.Loaded? = nil
        var textPreservesOriginalBytes = false
        var hasStableTextDecoder = false
    }

    var canOpenDocumentExternally: Bool {
        !isRetired && !deletedFromWorkspace && versionResource == nil && workspaceIdentity == nil && backend is LocalWorkspaceBackend
            && ReadOnlyDocument.isCandidate(path)
    }

    var offersExternalDocumentFallback: Bool {
        guard canOpenDocumentExternally else { return false }
        if case .unavailable = content { return true }
        return wordPreview?.error != nil || documentPreview?.error != nil
            || pdfPreview?.error != nil || xlsxDataPreview?.error != nil
    }

    func externalDocumentURL(isCurrent: @MainActor () -> Bool) async throws -> URL {
        guard canOpenDocumentExternally, isCurrent() else { throw CancellationError() }
        let expectedPath = path
        let generation = targetGeneration
        let target = try await Self.readableDocumentURL(expectedPath, confinedTo: openingReadDirectory)
        guard !Task.isCancelled, canOpenDocumentExternally, path == expectedPath,
              targetGeneration == generation, isCurrent() else { throw CancellationError() }
        return target
    }

    @concurrent private static func readableDocumentURL(_ path: String, confinedTo directory: String?) async throws -> URL {
        let file = try LocalWorkspaceBackend.readableFile(at: path, confinedTo: directory)
        return URL(fileURLWithPath: file.path)
    }

    func openDocumentExternally(isCurrent: @MainActor () -> Bool) async throws {
        let url = try await externalDocumentURL(isCurrent: isCurrent)
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let workspace = NSWorkspace.shared
        guard let application = Self.externalDocumentApplication(
            preferred: workspace.urlForApplication(toOpen: url),
            alternatives: workspace.urlsForApplications(toOpen: url)
        ) else {
            throw NSError(domain: "Bailey.Document", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "No other installed application can open this document.", table: "Editor")
            ])
        }
        _ = try await workspace.open([url], withApplicationAt: application,
                                     configuration: NSWorkspace.OpenConfiguration())
    }

    static func externalDocumentApplication(preferred: URL?, alternatives: @autoclosure () -> [URL]) -> URL? {
        func external(_ url: URL) -> Bool {
            guard let identifier = Bundle(url: url)?.bundleIdentifier else { return false }
            return identifier != "chiimagnus.bailey" && identifier != "chiimagnus.bailey.dev"
        }
        if let preferred, external(preferred) { return preferred }
        return alternatives().first(where: external)
    }

    func worksheetCSVExportRequest(for preview: XLSXDataPreview) async throws -> XLSXCSVExportRequest {
        guard canOpenDocumentExternally, xlsxDataPreview === preview,
              let sheet = preview.sheet, let version = savedSourceVersion else {
            throw CancellationError()
        }
        let path = self.path
        let generation = targetGeneration
        let revision = reloadRevision
        let identity = sheet.sheet
        let isCurrent: @MainActor () -> Bool = { [weak self, weak preview] in
            guard let self, let preview else { return false }
            return self.canOpenDocumentExternally && self.targetGeneration == generation && self.reloadRevision == revision
                && self.savedSourceVersion == version && self.xlsxDataPreview === preview && preview.sheet?.sheet == identity
        }
        let csv = try await sheet.csvExport()
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let source = try await LocalWorkspaceBackend.captureExportSource(at: path, confinedTo: openingReadDirectory, version: version)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        return XLSXCSVExportRequest(source: source, csv: csv, sheetName: identity.name, isCurrent: isCurrent)
    }

    func prepareDocumentPreview() {
        guard !isRetired, case .document(let document) = content else { return }
        switch document.kind {
        case .word:
            if wordPreview == nil { wordPreview = WordDocumentPreview(data: document.data) }
        case .pdf:
            if pdfPreview == nil { pdfPreview = PDFDocumentPreview(data: document.data) }
        case .slides:
            if documentPreview == nil { documentPreview = OfficeDocumentPreview(data: document.data) }
        case .workbook:
            if xlsxDataPreview == nil { xlsxDataPreview = XLSXDataPreview(document) }
        }
    }

    private func retireDocumentPreview() {
        documentPreview?.retire()
        wordPreview?.retire()
        pdfPreview?.retire()
        xlsxDataPreview?.retire()
        documentPreview = nil
        wordPreview = nil
        pdfPreview = nil
        xlsxDataPreview = nil
    }

    func reopen(using encoding: TextFileEncoding?) {
        guard !hasSaveConflict else { return }
        guard !isMediaFile else { return }
        guard canReplaceEncoding else {
            saveError = String(localized: "Save or discard edits before changing encoding.", table: "Editor")
            return
        }
        preferredEncoding = encoding
        reusableTextReadOptions = nil
        reloadFromDiskIfClean()
    }

    init(
        path: String,
        backend: WorkspaceBackend,
        workspaceIdentity: String?,
        openingReadDirectory: String? = nil,
        parseMarkdown: @escaping (String) async throws -> MarkdownDocument = MarkdownDocument.parse,
        openNativeMedia: @escaping OpenNativeMedia = NativeMedia.open(_:confinedTo:)
    ) {
        self.path = path
        self.openingReadDirectory = openingReadDirectory
        self.parseMarkdown = parseMarkdown
        self.openNativeMedia = openNativeMedia
        // Files opened from a remote session keep reading and writing over
        // that connection even while the panels follow another session.
        self.backend = backend
        self.workspaceIdentity = workspaceIdentity
        content = .loading
    }

    static func supportsVersionPreview(_ path: String) -> Bool {
        let suffix = (path as NSString).pathExtension.lowercased()
        return FilePreviewKind(path: path) != nil || imageExtensionHints.contains(suffix)
            || ReadOnlyDocument.isCandidate(path) || NativeMedia.candidate(suffix) != nil
    }

    nonisolated static func versionPreviewLimit(for path: String) -> Int {
        let suffix = (path as NSString).pathExtension.lowercased()
        if suffix == "pdf" { return ReadOnlyDocument.pdfInputLimit }
        if imageExtensionHints.contains(suffix) { return maxImageBytes }
        if NativeMedia.candidate(suffix) != nil { return 64 << 20 }
        return maxTextBytes
    }

    /// Versions use the file renderer but never create a writable workspace tab.
    static func versionPreview(
        resource: PreviewResource, workspaceIdentity: String?,
        encoding: TextFileEncoding?, data: Data, version: WorkspaceFileVersion,
        read: @escaping @Sendable (Int) async throws -> Data
    ) async throws -> FileTab {
        try Task.checkCancellation()
        let suffix = (resource.path as NSString).pathExtension.lowercased()
        let tab = FileTab(path: resource.path, backend: resource.backend, workspaceIdentity: workspaceIdentity)
        tab.versionResource = resource
        tab.savedSourceVersion = version
        tab.readOnlyReason = String(localized: "Read-only Git preview", table: "Git")
        if NativeMedia.candidate(suffix) != nil {
            let staged = try await MarkdownMedia.loadSnapshot(data, pathExtension: suffix)
            try Task.checkCancellation()
            tab.versionPreviewMedia = staged
            tab.content = .media(staged.media)
            tab.installMedia(staged.media)
            return tab
        }
        let loaded = try await decodeContent(data, path: resource.path, backend: resource.backend,
                                             override: encoding, version: version, allowsAnnotations: false)
        let geometry: (paragraphs: [SourceContentStorage.Paragraph], index: SourceContentStorage.InitialIndex)?
        if case .text = loaded.content { geometry = await prepareNativeGeometry(loaded.text) }
        else { geometry = nil }
        try Task.checkCancellation()
        if case .text = loaded.content {
            tab.installNativeDocument(loaded.text, paragraphs: geometry?.paragraphs ?? [], index: geometry?.index)
        }
        tab.content = loaded.content
        tab.savedSourceVersion = loaded.sourceVersion
        tab.savedTextPreservesOriginalBytes = loaded.textPreservesOriginalBytes
        if let encoding = loaded.encoding { tab.fileEncoding = encoding }
        if case .text = loaded.content {
            tab.previewOverride = true
        } else if case .image(let image) = loaded.content {
            tab.readVersionPreviewBytes = read
            if image.animationFrameCount > 1 { tab.gifPlayback = GIFPlayback() }
        }
        return tab
    }

    // MARK: - Remote workspace

    func waitForText() async throws {
        if !isMediaFile {
            loadIfNeeded()
            let generation = targetGeneration
            var readGeneration: UInt
            repeat {
                readGeneration = reloadGeneration
                await reloadTask?.value
            } while generation == targetGeneration && readOnlyReason == nil && readGeneration != reloadGeneration
            if generation == targetGeneration, readOnlyReason == nil, case .text = content { return }
        }
        throw NSError(domain: "Bailey.Editor", code: 1, userInfo: [NSLocalizedDescriptionKey:
            String(localized: "The file is unavailable or its workspace changed. Reopen it and try again.", table: "Editor")])
    }

    func waitForTextBeforeAppending() async throws {
        if case .text = content, !isDirty, reloadTask == nil {
            reloadFromDiskIfClean()
        }
        try await waitForText()
        if let reloadError {
            throw NSError(domain: "Bailey.Editor", code: 3, userInfo: [
                NSLocalizedDescriptionKey: reloadError,
            ])
        }
    }

    func loadIfNeeded() {
        hasReadDemand = true
        guard reloadTask == nil else { return }
        switch content {
        case .loading, .unavailable: reloadFromDiskIfClean()
        case .text, .image, .media, .document: break
        }
    }

    /// The FileViewer's actual source route is distinct from generic read demand.
    /// While loading, extension and the current mode are the only type hints.
    func sourceLanguageForPresentation(previewOnly: Bool) -> SyntaxLanguage? {
        guard !isRetired, !previewOnly, !isMediaFile, !showsFilePreview,
              !isPreparingMarkdownLocation else { return nil }
        switch content {
        case .loading, .text: return SyntaxHighlighting.language(for: path)
        case .image, .media, .document, .unavailable: return nil
        }
    }

    func attachFilePresentation(_ identity: UUID, sourceLanguage: SyntaxLanguage? = nil) {
        guard !isRetired else { return }
        filePresentation = identity
        updateSourceSyntaxDemand(identity, language: sourceLanguage)
        refreshWhenSelected()
    }

    func updateSourceSyntaxDemand(_ identity: UUID, language: SyntaxLanguage?) {
        guard filePresentation == identity, !isRetired, sourceSyntaxLanguage != language,
              language == nil || language == sourceLanguageForPresentation(previewOnly: false) else { return }
        sourceSyntaxLanguage = language
        cancelSourceInputPreparation()
        if let language { HighlightQueryCache.shared.prepare(language) }
    }

    fileprivate func hasFilePresentation(_ identity: UUID) -> Bool {
        filePresentation == identity
    }

    func detachFilePresentation(_ identity: UUID) {
        guard filePresentation == identity else { return }
        updateSourceSyntaxDemand(identity, language: nil)
        filePresentation = nil
        // Text IO and saves have their own owners. Only media validation
        // requires a mounted consumer, including its initial loading view.
        if isMediaFile { cancelReload() }
    }

    /// Transfer this accepted generation to the native owner once. File text
    /// does not wait for the query or coordinate worker before being published.
    func takeSourceSyntaxPreparation() -> SyntaxSourcePreparation? {
        guard !isRetired, let sourceSyntaxLanguage,
              sourceSyntaxLanguage == sourceLanguageForPresentation(previewOnly: false),
              let preparation = sourceInputPreparation, preparation.accepted else { return nil }
        sourceInputPreparation = nil
        return preparation.source
    }

    private func cancelSourceInputPreparation() {
        sourceInputPreparation?.source.cancel()
        sourceInputPreparation = nil
    }

    func refreshWhenSelected() {
        hasReadDemand = true
        if versionResource != nil { return }
        if readOnlyReason != nil, let workspaceIdentity {
            SSHHostWorkspaces.retryConnection(for: workspaceIdentity, path: path)
            return
        }
        requestContentRefresh()
    }

    private func requestContentRefresh() {
        if reloadTask == nil {
            reloadFromDiskIfClean()
        } else if reloadDemand == .reading {
            reloadDemand = .needsFollowUp
        }
    }

    func watchLocalContent() async {
        guard versionResource == nil, workspaceIdentity == nil else { return }
        let expectedPath = path
        await GitFileEventWatcher.watchContent(files: [expectedPath]) { [weak self] in
            guard let self, self.path == expectedPath, self.canReplaceBrowsingTab else { return }
            self.requestContentRefresh()
        }
    }

    /// Read only the relevant native characters, never construct a whole
    /// multi-megabyte Swift String just to choose a line-ending separator.
    func lineEndingForAppend() -> (newline: String, separator: String) {
        let source = acceptedTextStorage.mutableString
        let newline = source.range(of: "\r\n").location == NSNotFound ? "\n" : "\r\n"
        let separator = source.length == 0 || source.character(at: source.length - 1) == 10
            ? "" : newline
        return (newline, separator)
    }

    /// Sample only a bounded UTF-16 region from the authoritative document.
    func previewExcerpt(aroundUTF16 location: Int?, maxCodeUnits: Int = 7_000)
        -> (text: String, startsInsideLine: Bool) {
        guard let source = nativeDocument?.storage.mutableString, source.length > 0 else { return ("", false) }
        let center = min(max(0, location ?? 0), source.length)
        let start = max(0, center - (location == nil ? 0 : 1_200))
        let length = min(maxCodeUnits, source.length - start)
        return (source.substring(with: NSRange(location: start, length: length)), start > 0)
    }

    func appendText(_ suffix: String) {
        guard !suffix.isEmpty else { return }
        if editorCoordinator?.revision == reloadRevision,
           editorCoordinator?.appendText(suffix) == true { return }
        let range = NSRange(location: acceptedTextStorage.length, length: 0)
        acceptedTextStorage.replaceCharacters(in: range, with: suffix)
        recordNativeReplacement(in: range, removing: "", inserting: suffix)
    }

    /// Re-checks this tab against the project's connections: adopts a live
    /// workspace for its own machine, or marks it read-only. Driven by the
    /// project rather than by the session the tab was opened from, because a
    /// user who reconnects in another terminal of the same project is
    /// reconnecting to the same machine.
    func reevaluateWorkspace(in project: Project) {
        guard let workspaceIdentity else { return }
        rebindWorkspace(to: project.connectedWorkspace(for: workspaceIdentity))
    }

    func rebindWorkspace(to live: WorkspaceBackend?) {
        guard !deletedFromWorkspace, let workspaceIdentity else { return }
        guard let live else {
            setReadOnly(true, destination: workspaceIdentity)
            return
        }
        guard readOnlyReason != nil || (backend as AnyObject) !== (live as AnyObject) else { return }
        if readOnlyReason == nil {
            targetGeneration &+= 1
            invalidateReload()
        }
        // A reconnection is a new channel; reading or saving over the old one
        // fails, so the tab takes the live one.
        backend = live
        setReadOnly(false, destination: workspaceIdentity)
        // Previously requested content must recover even without a new
        // onAppear; an unconsumed restored tab must not start remote IO.
        if hasReadDemand { reloadFromDiskIfClean() }
    }

    private func setReadOnly(_ isReadOnly: Bool, destination: String) {
        let reason = isReadOnly
            ? String(
                localized: "Disconnected from \(destination) — read-only until reconnected", table: "Workspace",
                comment: "Editor banner. The placeholder is a remote machine as user@host."
            )
            : nil
        guard readOnlyReason != reason else { return }
        targetGeneration &+= 1
        invalidateReload()
        readOnlyReason = reason
        if isReadOnly { delimitedEditingGrid?.finishEditing() }
        if let reason, case .loading = content { content = .unavailable(reason) }
    }

    var name: String {
        (path as NSString).lastPathComponent
    }

    /// Tab strip and switcher label. A remote file says which machine it is
    /// on; a local file reads exactly as it always has.
    var tabTitle: String {
        guard let workspaceIdentity else { return name }
        return "\(workspaceIdentity): \(name)"
    }

    /// Re-points this tab at a new location after the file (or a directory
    /// above it) was renamed on disk. An initial read follows the new path;
    /// loaded buffers and subsequent saves retain their content.
    func updatePath(_ newPath: String) {
        guard newPath != path else { return }
        let wasReading = reloadTask != nil
        let wasMedia = isMediaFile
        let wasDocument: Bool = if case .document = content { true } else { false }
        invalidateReload()
        targetGeneration &+= 1
        let previousKind = previewKind
        path = newPath
        if previewKind != previousKind {
            previewOverride = nil
            if previousKind == .svg || previewKind == .svg { graphicViewportPosition = nil }
        }
        if previewKind != .html { htmlPreview = nil }
        editorCoordinator?.updateSyntaxHighlighting(for: newPath)
        if hasReadDemand, !isDirty, wasMedia || isMediaFile || wasDocument || ReadOnlyDocument.isCandidate(newPath) {
            if wasDocument {
                retireDocumentPreview()
                content = .loading
            } else if case .media = content {
                retireMedia()
                content = .loading
            }
            reloadFromDiskIfClean()
        } else if wasReading {
            loadIfNeeded()
        }
    }

    func recordNativeReplacement(in range: NSRange, removing old: String, inserting new: String) {
        let wasDirty = dirtyBeforeStorageChange
        dirtyBeforeStorageChange = nil
        let previous = insertionFromClean
        insertionFromClean = nil
        if wasDirty == true, range == previous, new.isEmpty, pendingTextPublication == nil,
           acceptedTextStorage.length == (savedText as NSString).length {
            textEditDelta = .init()
            isDirty = false
            return
        }
        if wasDirty == false, range.length == 0, !new.isEmpty {
            insertionFromClean = NSRange(location: range.location, length: new.utf16.count)
        }
        textEditDelta.record(removing: old, inserting: new)
        refreshDirtyState()
    }

    func nativeTextChangedWithoutReplacement() {
        dirtyBeforeStorageChange = nil
        insertionFromClean = nil
        textEditDelta.invalidate()
    }

    func refreshDirtyState() {
        let dirty: Bool
        if case .text = content {
            let storage = acceptedTextStorage
            let textDirty = textEditDelta.differs(length: storage.length, text: storage.string, from: savedText)
            // Undo to the old base is not clean if a different revision may
            // already be on disk. Encoding-only saves still use isSaving/error.
            dirty = textDirty || pendingTextPublication?.snapshot.changesText == true
        } else if case .image = content {
            dirty = imageAnnotations?.isDirty == true || pendingAnnotationPublication != nil
        } else {
            dirty = false
        }
        if isDirty != dirty {
            isDirty = dirty
            if dirty {
                onBrowsingDocumentEdit?()
                // A read started while the buffer was clean must never replace
                // an edit that happened before that read completed.
                invalidateReload()
            }
        }
    }

    private var saveConflictContext: WorkspaceSaveConflict.Context? {
        guard !isRetired, !fileMutationHeld, readOnlyReason == nil, reloadError == nil,
              let failure = saveFailure.conflict, let source = savedSourceVersion else { return nil }
        switch content {
        case .text:
            return .init(owner: id, generation: targetGeneration, failure: failure,
                         path: path, baseline: source)
        case .image:
            guard let document = imageAnnotations else { return nil }
            return .init(owner: id, generation: targetGeneration, failure: failure,
                         path: ImageAnnotationSidecar.path(for: path), baseline: document.sidecarVersion)
        default:
            return nil
        }
    }

    var hasSaveConflict: Bool { saveFailure.conflict != nil }
    var canCompareSaveConflict: Bool { !isSaving && saveConflictContext != nil }

    func compareSaveConflict() async throws -> WorkspaceSaveConflict {
        if hasPendingDelimitedEdit, !(await finishPendingDelimitedEdit()) { throw WorkspaceError.changedExternally }
        guard !isSaving, let context = saveConflictContext else { throw WorkspaceError.changedExternally }
        let review: WorkspaceSaveConflict
        if case .image = content, let document = imageAnnotations, let version = savedSourceVersion {
            review = try await .annotations(context: context, image: path, backend: backend, version: version,
                                            size: document.size, draft: document.state)
        } else {
            review = try await .text(context: context, backend: backend, draft: text, encoding: fileEncoding,
                                     preferred: preferredEncoding, maxBytes: Self.maxTextBytes)
        }
        try Task.checkCancellation()
        guard !isSaving, context == saveConflictContext else { throw WorkspaceError.changedExternally }
        return review
    }

    func resolveSaveConflict(_ review: WorkspaceSaveConflict) async throws {
        guard !isSaving, review.context == saveConflictContext else { throw WorkspaceError.changedExternally }
        await save(as: review.context.failure.encoding, resolving: review)
        guard saveError == nil, !isRetired, targetGeneration == review.context.generation else {
            throw WorkspaceError.changedExternally
        }
    }

    /// A focus transition schedules one save, never a timed file-write loop.
    func autoSaveOnFocusLoss() {
        guard !autoSaveSuspendedForClose, !openingSavedHTML else { return }
        delimitedEditingGrid?.finishEditing()
        guard saveFailure.conflict == nil, isDirty || hasPendingDelimitedEdit else { return }
        if lastSaveTask != nil {
            saveLatestRequested = true
        } else {
            Task { [weak self] in await self?.save() }
        }
    }

    /// Hold the original save target stable until all queued writes have completed.
    func beginFileMutation() async -> Bool {
        guard !fileMutationHeld, !autoSaveSuspendedForClose else { return false }
        if hasPendingDelimitedEdit, !(await finishPendingDelimitedEdit()) { return false }
        guard !fileMutationHeld, !autoSaveSuspendedForClose else { return false }
        fileMutationHeld = true
        await lastSaveTask?.value
        if isDirty || pendingTextPublication != nil { await writeCurrentContent() }
        guard !isDirty, pendingTextPublication == nil, saveError == nil else {
            endFileMutation()
            return false
        }
        return true
    }

    func endFileMutation() {
        guard fileMutationHeld else { return }
        fileMutationHeld = false
        let needsSave = saveDeferredUntilMutation
        saveDeferredUntilMutation = false
        if needsSave { Task { await save() } }
    }

    /// Preserve an in-flight edit without allowing late saves to recreate the deleted path.
    func invalidateDeletedFile() {
        deletedFromWorkspace = true
        targetGeneration &+= 1
        invalidateReload()
        let reason = String(localized: "This file was deleted. Copy your edits before closing.", table: "Editor")
        readOnlyReason = reason
        delimitedEditingGrid?.finishEditing()
        if case .document = content {
            retireDocumentPreview()
            content = .unavailable(reason)
        } else if case .media = content {
            retireMedia()
            content = .unavailable(reason)
        }
    }

    /// One owned writer drains requests. Repeated ordinary saves only request
    /// the latest edit; explicit encoding changes retain their own intent.
    func save(as encoding: TextFileEncoding? = nil, resolving review: WorkspaceSaveConflict? = nil) async {
        // A reviewed overwrite is an explicit, one-shot intent, never queued or
        // merged with ordinary autosaves. The original byte baseline stays put.
        if let review {
            guard lastSaveTask == nil, review.context == saveConflictContext else { return }
        }
        if fileMutationHeld {
            if encoding != nil {
                saveError = String(localized: "Cannot change encoding during a file operation.", table: "Editor")
                return
            }
            saveDeferredUntilMutation = true
            return
        }
        if let running = lastSaveTask {
            if let encoding { pendingEncodingSaves.append(encoding) }
            else { saveLatestRequested = true }
            await running.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            var intent = encoding
            var approval = review
            while true {
                await self.writeCurrentContent(as: intent, resolving: approval)
                approval = nil
                if !self.pendingEncodingSaves.isEmpty {
                    intent = self.pendingEncodingSaves.removeFirst()
                    self.saveLatestRequested = false
                } else if self.saveLatestRequested {
                    self.saveLatestRequested = false
                    intent = nil
                } else {
                    break
                }
            }
            self.lastSaveTask = nil
        }
        lastSaveTask = task
        await task.value
    }

    private func writeCurrentContent(as encoding: TextFileEncoding? = nil,
                                     resolving review: WorkspaceSaveConflict? = nil) async {
        if hasPendingDelimitedEdit, !(await finishPendingDelimitedEdit()) { return }
        if let review, review.context != saveConflictContext { return }
        if case .image = content, encoding == nil {
            await writeCurrentAnnotations(resolving: review)
        } else {
            await writeCurrentText(as: encoding, resolving: review)
        }
    }

    var canAnnotateImage: Bool {
        imageAnnotations != nil && annotationError == nil && !isRetired &&
            readOnlyReason == nil && reloadError == nil && !fileMutationHeld &&
            !autoSaveSuspendedForClose
    }

    private func retireImageAnnotations() {
        pendingAnnotationPublication = nil
        imageAnnotations?.permitsMutation = { false }
        imageAnnotations?.onChange = nil
        imageAnnotations?.undoManager.removeAllActions()
        imageAnnotations = nil
        annotationError = nil
    }

    private func installImageAnnotations(_ loaded: LoadedContent) {
        guard case .image(let preview) = loaded.content, let annotations = loaded.annotations else {
            retireImageAnnotations()
            return
        }
        let state: ImageAnnotationState
        let version: WorkspaceFileVersion?
        switch annotations {
        case .missing: state = .init(); version = nil
        case .existing(let value, let accepted): state = value; version = accepted
        case .unavailable(let message):
            retireImageAnnotations()
            annotationError = message
            return
        }
        annotationError = nil
        if let current = imageAnnotations, current.size == preview.pixelSize,
           current.savedState == state, current.sidecarVersion == version { return }
        retireImageAnnotations()
        let document = ImageAnnotationDocument(size: preview.pixelSize, state: state, version: version)
        document.onChange = { [weak self] in self?.refreshDirtyState() }
        document.permitsMutation = { [weak self, weak document] in
            guard let self, let document else { return false }
            return self.imageAnnotations === document && self.canAnnotateImage
        }
        imageAnnotations = document
    }

    private func writeCurrentAnnotations(resolving review: WorkspaceSaveConflict? = nil) async {
        guard let document = imageAnnotations, isDirty || review != nil else { return }
        guard !isRetired, readOnlyReason == nil, reloadError == nil,
              let version = savedSourceVersion else {
            saveError = readOnlyReason ?? String(localized: "The original image is unavailable.", table: "Editor")
            return
        }
        let target = backend
        let savedPath = path
        let generation = targetGeneration
        invalidateReload()
        do {
            if review == nil, let pending = pendingAnnotationPublication {
                let confirmed = try await ImageAnnotationSidecar.confirmsPublication(
                    image: savedPath, backend: target, version: version, written: pending.version)
                guard generation == targetGeneration, imageAnnotations === document,
                      path == savedPath, readOnlyReason == nil else { return }
                pendingAnnotationPublication = nil
                if confirmed {
                    document.markSaved(pending.state, version: pending.version)
                } else {
                    refreshDirtyState()
                }
                saveError = nil
            }
            guard document.isDirty || review != nil else { return }
            let snapshot = document.state
            let previous = review?.diskVersion ?? document.sidecarVersion
            let bytes = try await ImageAnnotationSidecar.encode(snapshot, version: version, size: document.size)
            guard generation == targetGeneration, imageAnnotations === document, path == savedPath,
                  readOnlyReason == nil else { throw WorkspaceError.changedExternally }
            let written = WorkspaceFileVersion(data: bytes)
            if let review, !review.authorizes(context: saveConflictContext, draft: written) {
                throw WorkspaceError.changedExternally
            }
            pendingAnnotationPublication = AnnotationPublication(state: snapshot, version: written)
            do {
                try await ImageAnnotationSidecar.publish(bytes, image: savedPath, backend: target,
                                                         version: version, previous: previous)
            } catch {
                if imageAnnotations === document, !WorkspaceError.publicationUncertain(error) {
                    pendingAnnotationPublication = nil
                    refreshDirtyState()
                }
                throw error
            }
            guard generation == targetGeneration, imageAnnotations === document, path == savedPath else { return }
            pendingAnnotationPublication = nil
            document.markSaved(snapshot, version: written)
            saveError = nil
        } catch {
            guard generation == targetGeneration, imageAnnotations === document else { return }
            saveFailure.record(error, message: String(localized: "Could not save image annotations.", table: "Editor") + " " + error.localizedDescription)
        }
    }

    func annotatedImageData(request: String, options: ImageAnnotationDrawing.Options) async throws -> Data {
        guard canAnnotateImage, request == fileContentRevision, let document = imageAnnotations,
              let version = savedSourceVersion, case .image(let preview) = content else {
            throw WorkspaceError.changedExternally
        }
        let snapshot = document.state
        let target = backend
        let sourcePath = path
        let size = preview.pixelSize
        let sourceBytes = try await target.read(path: sourcePath, maxBytes: version.byteCount)
        let original = try await Self.decodeOriginalImage(sourceBytes, version: version) { bytes, source in
            try RasterPreview.original(bytes, source: source, size: size)
        }
        let bytes = try await ImageAnnotationDrawing.export(snapshot, source: original, options: options)
        try await ImageAnnotationSidecar.verifySource(sourcePath, backend: target, version: version)
        guard !Task.isCancelled, request == fileContentRevision, imageAnnotations === document,
              snapshot == document.state, canAnnotateImage else { throw WorkspaceError.changedExternally }
        return bytes
    }

    func copyAnnotatedImage(request: String, to pasteboard: NSPasteboard = .general) async throws {
        guard let document = imageAnnotations, canAnnotateImage, request == fileContentRevision else {
            throw WorkspaceError.changedExternally
        }
        let png = try await annotatedImageData(request: request, options: document.fullSizePNGOptions)
        try Task.checkCancellation()
        pasteboard.clearContents()
        guard pasteboard.setData(png, forType: .png) else { throw CocoaError(.fileWriteUnknown) }
    }

    func prepareAnnotationExport(request: String, options: ImageAnnotationDrawing.Options,
                                 to destination: URL) async throws -> LocalWorkspaceBackend.ImageExportTarget {
        try Task.checkCancellation()
        guard destination.isFileURL, UTType(filenameExtension: destination.pathExtension)?.conforms(to: options.format.type) == true else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        guard canAnnotateImage, request == fileContentRevision else { throw WorkspaceError.changedExternally }
        let target = try await LocalWorkspaceBackend.shared.prepareImageExport(
            path: destination.path, protecting: workspaceIdentity == nil ? path : nil
        )
        try Task.checkCancellation()
        guard canAnnotateImage, request == fileContentRevision else {
            throw WorkspaceError.changedExternally
        }
        return target
    }

    func exportAnnotatedImage(request: String, options: ImageAnnotationDrawing.Options, to destination: URL,
                              confirmedTarget: LocalWorkspaceBackend.ImageExportTarget? = nil) async throws {
        let target: LocalWorkspaceBackend.ImageExportTarget
        if let confirmedTarget {
            target = confirmedTarget
            guard destination.isFileURL,
                  UTType(filenameExtension: destination.pathExtension)?.conforms(to: options.format.type) == true else {
                throw WorkspaceError.changedExternally
            }
        } else {
            target = try await prepareAnnotationExport(request: request, options: options, to: destination)
            guard !target.replacesExistingFile else { throw CocoaError(.fileWriteFileExists) }
        }
        let bytes = try await annotatedImageData(request: request, options: options)
        try await LocalWorkspaceBackend.shared.writeImageExport(target, to: destination.path, data: bytes)
    }

    private func resolveTextPublication(path: String, target: WorkspaceBackend, generation: UInt,
                                        replacingEncodingIntent: Bool = false)
        async throws -> WorkspaceFileVersion.PublicationStatus? {
        guard let pending = pendingTextPublication else { return nil }
        let snapshot = pending.snapshot
        guard snapshot.path == path else { throw WorkspaceError.changedExternally }
        let status = try await snapshot.version.publicationStatus(
            at: path, previous: snapshot.previous, backend: target)
        guard generation == targetGeneration, !isRetired else { return nil }
        // A confirmed unchanged file still has an unresolved explicit encoding
        // request. Only another explicit encoding choice can supersede it.
        if status == .unchanged, snapshot.explicit, !replacingEncodingIntent { return status }
        pendingTextPublication = nil
        if status == .published {
            acceptPublishedText(snapshot.text, encoding: snapshot.encoding, wasExplicit: snapshot.explicit,
                                version: snapshot.version, deltaAtWrite: pending.delta)
        } else {
            refreshDirtyState()
            if !isDirty && !snapshot.explicit { saveError = nil }
        }
        return status
    }

    private func reportTextPublicationError(_ error: Error, generation: UInt, encoding: TextFileEncoding? = nil) {
        guard !isRetired else { return }
        if generation != targetGeneration {
            if pendingTextPublication != nil {
                saveError = readOnlyReason ?? String(localized: "Save result could not be confirmed.", table: "Workspace")
            }
            return
        }
        let intent = encoding ?? (pendingTextPublication?.snapshot.explicit == true ? pendingTextPublication?.snapshot.encoding : nil)
        let message: String
        if case WorkspaceError.changedExternally = error {
            message = String(localized: "The file changed outside Bailey. Your edits remain unsaved.", table: "Editor")
        } else {
            message = error.localizedDescription
        }
        saveFailure.record(error, message: message, encoding: intent)
    }

    private func writeCurrentText(as encoding: TextFileEncoding? = nil,
                                  resolving review: WorkspaceSaveConflict? = nil) async {
        guard case .text = content, !isRetired,
              pendingTextPublication != nil || isDirty || (encoding != nil && encoding != fileEncoding) || review != nil else { return }
        if let readOnlyReason {
            saveError = readOnlyReason
            return
        }
        guard reloadError == nil else { return }
        let target = backend
        let generation = targetGeneration
        let savedPath = path
        // Reconnect does not change the document's accepted version. Resolve
        // the actual previous attempt on this machine before any new write.
        if review == nil, pendingTextPublication != nil {
            do {
                guard let status = try await resolveTextPublication(
                    path: savedPath, target: target, generation: generation,
                    replacingEncodingIntent: encoding != nil), pendingTextPublication == nil else { return }
                if status == .unchanged, encoding == fileEncoding, !isDirty {
                    saveError = nil
                    return
                }
            } catch {
                reportTextPublicationError(error, generation: generation, encoding: encoding)
                return
            }
        }
        guard isDirty || (encoding != nil && encoding != fileEncoding) || review != nil else { return }
        guard let baseline = savedSourceVersion else {
            saveError = String(localized: "Original file bytes are unknown. Reopen before saving.",
                               table: "Editor")
            return
        }
        // TextKit stores marked input alongside the settled text. It is
        // not a writeable revision until the input method settles it.
        guard !hasMarkedSourceText else { return }
        invalidateReload()
        let written = text
        let deltaAtWrite = textEditDelta
        let changedText = isDirty
        let chosen = encoding ?? fileEncoding
        let prepared = await TextFileEncoding.prepareSave(
            written, as: chosen, path: savedPath, checkDeclaration: chosen != fileEncoding
        )
        guard generation == targetGeneration, path == savedPath, !isRetired,
              readOnlyReason == nil else { return }
        guard savedSourceVersion == baseline else {
            reportTextPublicationError(WorkspaceError.changedExternally, generation: generation, encoding: encoding)
            return
        }
        let payload: TextFileEncoding.EncodedSave
        switch prepared {
        case .failure(.contradictsDeclaration):
            saveError = String(localized:
                "Update the declared coding header before changing the file encoding.",
                table: "Editor")
            return
        case .failure(.cannotRoundTrip):
            saveError = String(localized:
                "Text cannot be saved in \(chosen.name) without losing characters.", table: "Editor")
            return
        case .success(let encoded):
            payload = encoded
        }
        guard payload.bytes.count <= Self.maxTextBytes else {
            saveError = String(localized:
                "Text exceeds the 32 MiB file limit. Reduce its size before saving.", table: "Editor")
            return
        }
        if let review, !review.authorizes(context: saveConflictContext, draft: payload.version) {
            reportTextPublicationError(WorkspaceError.changedExternally, generation: generation, encoding: encoding)
            return
        }
        let expected = review?.diskVersion ?? baseline
        invalidateReload()
        pendingTextPublication = (.init(path: savedPath, text: written, encoding: chosen, explicit: encoding != nil,
                                        changesText: changedText, previous: expected, version: payload.version),
                                  deltaAtWrite)
        refreshDirtyState()
        do {
            try await target.write(path: savedPath, data: payload.bytes, ifUnchanged: expected)
        } catch {
            // Retirement releases the attempted snapshot; there is no
            // document left to update with a late response.
            guard pendingTextPublication != nil else { return }
            if !WorkspaceError.publicationUncertain(error) {
                pendingTextPublication = nil
                refreshDirtyState()
                reportTextPublicationError(error, generation: targetGeneration, encoding: encoding)
                return
            }
            if generation == targetGeneration {
                do {
                    let status = try await resolveTextPublication(
                        path: savedPath, target: target, generation: generation)
                    if status == .published || (status == .unchanged && !isDirty && encoding == nil) {
                        return
                    }
                } catch {
                    reportTextPublicationError(error, generation: generation, encoding: encoding)
                    return
                }
            }
            reportTextPublicationError(error, generation: generation, encoding: encoding)
            return
        }
        guard generation == targetGeneration, !isRetired else {
            if !isRetired, pendingTextPublication != nil {
                saveError = readOnlyReason ?? String(localized: "Save result could not be confirmed.", table: "Workspace")
            }
            return
        }
        pendingTextPublication = nil
        acceptPublishedText(written, encoding: chosen, wasExplicit: encoding != nil,
                            version: payload.version, deltaAtWrite: deltaAtWrite)
    }

    private func acceptPublishedText(
        _ written: String, encoding: TextFileEncoding, wasExplicit: Bool,
        version: WorkspaceFileVersion, deltaAtWrite: TextEditDelta
    ) {
        fileEncoding = encoding
        if wasExplicit { preferredEncoding = encoding }
        savedText = written
        savedSourceVersion = version
        reusableTextReadOptions = nil
        // The acknowledged bytes were produced by strict prepareSave.
        savedTextPreservesOriginalBytes = true
        insertionFromClean = nil
        textEditDelta.rebase(onto: deltaAtWrite)
        refreshDirtyState()
        saveError = nil
        reloadError = nil
    }

    /// Re-read a clean preview when it returns on screen. Disk I/O happens off
    /// the main actor; generation/path/dirty guards keep an older read from
    /// winning over a rename, save, or edit performed while it was in flight.
    func reloadFromDiskIfClean() {
        // While the file's machine is unreachable a read can only fail, and
        // replacing the content with "Could not read file" would throw away
        // what the user was looking at. The banner already says why.
        guard !isRetired, readOnlyReason == nil, !isDirty, !hasPendingDelimitedEdit,
              pendingTextPublication == nil, saveFailure.conflict == nil, !hasMarkedSourceText,
              !isMediaFile || filePresentation != nil else { return }
        hasReadDemand = true
        cancelReload()
        let generation = reloadGeneration
        let expectedPath = path
        let isLocal = workspaceIdentity == nil
        let currentMedia: NativeMedia? = if case .media(let media) = content { media } else { nil }
        let openNativeMedia = self.openNativeMedia

        let backend = self.backend
        let openingReadDirectory = self.openingReadDirectory
        let textRead = TextReadOptions(target: targetGeneration, override: preferredEncoding)
        let reusableSourceVersion: WorkspaceFileVersion?
        switch content {
        case .document: reusableSourceVersion = savedSourceVersion
        case .text where textRead == reusableTextReadOptions: reusableSourceVersion = savedSourceVersion
        default: reusableSourceVersion = nil
        }
        reloadTask = Task { [weak self] in
            guard !Task.isCancelled, self?.reloadGeneration == generation else { return }
            self?.reloadDemand = .reading
            defer {
                if let self, self.reloadGeneration == generation {
                    let needsFollowUp = self.reloadDemand == .needsFollowUp
                    self.reloadTask = nil
                    self.reloadDemand = .scheduled
                    if needsFollowUp { self.reloadFromDiskIfClean() }
                }
            }
            // Reject a known replaced source before loading or decoding the
            // new asset, not after that potentially slow validation finishes.
            if let currentMedia {
                if await NativeMedia.stillIdentifies(expectedPath, media: currentMedia, confinedTo: openingReadDirectory) {
                    return
                }
                guard !Task.isCancelled, let self, self.reloadGeneration == generation,
                      !self.isDirty, self.readOnlyReason == nil else { return }
                self.retireMedia()
                self.content = .loading
                self.reloadRevision &+= 1
            }
            let loaded: LoadedContent?
            do {
                loaded = try await Self.readContent(
                    path: expectedPath, backend: backend, override: textRead.override,
                    reusingSourceVersion: reusableSourceVersion,
                    isLocal: isLocal, confinedTo: openingReadDirectory,
                    openNativeMedia: openNativeMedia
                )
            } catch {
                let missingOrOversized: Bool
                switch error {
                case WorkspaceError.notFound, WorkspaceError.tooLarge: missingOrOversized = true
                default: missingOrOversized = false
                }
                if !missingOrOversized, let self,
                   self.reloadGeneration == generation, !self.isDirty, self.readOnlyReason == nil {
                    switch self.content {
                    case .text, .image:
                        self.reloadError = String(
                            localized: "Could not refresh file; showing last loaded content.",
                            table: "Editor"
                        )
                        return
                    case .loading, .media, .document, .unavailable: break
                    }
                }
                let reason: String
                if case WorkspaceError.tooLarge = error {
                    reason = String(localized: "File is too large to open", table: "Workspace")
                } else {
                    reason = String(localized: "Could not read file", table: "Workspace")
                }
                loaded = LoadedContent(content: .unavailable(reason), text: "",
                                       encoding: nil,
                                       decodingFailed: false, sourceVersion: nil)
            }
            guard !Task.isCancelled,
                  let self,
                  self.reloadGeneration == generation,
                  !self.isDirty, !self.hasMarkedSourceText, !self.hasPendingDelimitedEdit,
                  // The connection may have dropped while this read was in
                  // flight; its failure must not become the tab's content.
                  self.readOnlyReason == nil
            else { return }

            if let loaded, loaded.decodingFailed, case .unavailable(let reason) = loaded.content {
                switch self.content {
                case .text, .image:
                    self.reloadError = reason
                    return
                case .loading, .media, .document, .unavailable:
                    break
                }
            }
            if self.reloadError != nil { self.reloadError = nil }
            if self.saveError != nil { self.saveError = nil }
            guard let loaded else { return }
            if self.matches(loaded) {
                // Reload can accept changed bytes without changing decoded text.
                self.savedSourceVersion = loaded.sourceVersion
                self.reusableTextReadOptions = loaded.hasStableTextDecoder ? textRead : nil
                self.savedTextPreservesOriginalBytes = loaded.textPreservesOriginalBytes
                if case .image = loaded.content { self.installImageAnnotations(loaded) }
                return
            }
            // Prepare only an actual replacement. Same-byte refreshes keep
            // the existing native document, undo state, and first-mount index.
            self.cancelSourceInputPreparation()
            var geometry: (paragraphs: [SourceContentStorage.Paragraph], index: SourceContentStorage.InitialIndex)?
            var prepared: (font: NSFont, widths: NativeMeasuredLineWidths.Prepared)?
            let syntaxLanguage = SyntaxHighlighting.language(for: expectedPath)
            defer {
                if let preparation = self.sourceInputPreparation,
                   preparation.generation == generation, !preparation.accepted {
                    self.cancelSourceInputPreparation()
                }
            }
            if case .text = loaded.content {
                if let syntaxLanguage, self.sourceSyntaxLanguage == syntaxLanguage,
                   self.sourceLanguageForPresentation(previewOnly: false) == syntaxLanguage {
                    self.sourceInputPreparation = (generation, false,
                        SyntaxSourcePreparation(language: syntaxLanguage, text: loaded.text))
                }
                geometry = await Self.prepareNativeGeometry(loaded.text)
                if geometry?.index.lines.hasNativeOnlySeparators == true,
                   !Task.isCancelled, self.reloadGeneration == generation, !self.isDirty,
                   self.sourceInputPreparation?.generation == generation {
                    let text = loaded.text
                    let task = Task { [weak self] in
                        let coordinates = await SyntaxSourcePreparation.prepareCoordinates(text)
                        // No deferred actor turn if the accepted input is ready at mount.
                        if let coordinates, self?.sourceInputPreparation?.generation == generation {
                            self?.sourceInputPreparation?.source.coordinates = .ready(coordinates)
                        }
                        return coordinates
                    }
                    self.sourceInputPreparation?.source.coordinates = .pending(task)
                }
                if let index = geometry?.index, !Task.isCancelled, !AppSettings.shared.editorWrapMode.wraps(path: expectedPath) {
                    let font = TerminalFont.editor()
                    if let descriptorData = try? NSKeyedArchiver.archivedData(
                        withRootObject: font.fontDescriptor, requiringSecureCoding: true
                    ), let widths = await NativeMeasuredLineWidths.prepareAsync(
                        loaded.text, index: index.lines, descriptorData: descriptorData, fontSize: font.pointSize,
                        tabInterval: NativeCodeTextView.tabInterval,
                        measurementLimit: CGFloat(LongLineDisplayWidth.expanded.rawValue)
                    ) {
                        prepared = (font, widths)
                    }
                }
            }
            guard !Task.isCancelled, self.reloadGeneration == generation,
                  !self.isDirty, !self.hasMarkedSourceText, !self.hasPendingDelimitedEdit,
                  self.readOnlyReason == nil else { return }
            self.retireMedia()
            self.retireDocumentPreview()
            let hasText = if case .text = loaded.content { true } else { false }
            self.retireNativeEditor(keepingMarkdownLink: hasText)
            if hasText {
                self.installNativeDocument(loaded.text, paragraphs: geometry?.paragraphs ?? [], index: geometry?.index)
            }
            self.graphicViewportPosition = nil
            self.content = loaded.content
            if !hasText { self.nativeDocument = nil }
            switch loaded.content {
            case .text, .image, .media: self.openingReadDirectory = nil
            case .loading, .unavailable, .document: break
            }
            self.gifPlayback?.reset()
            if case .image(let image) = loaded.content, image.animationFrameCount > 1 {
                self.gifPlayback = GIFPlayback()
            } else {
                self.gifPlayback = nil
            }
            if let encoding = loaded.encoding { self.fileEncoding = encoding }
            if case .media(let media) = loaded.content {
                self.installMedia(media)
            }
            self.preparedLineWidths = prepared
            if self.sourceInputPreparation?.generation == generation, self.sourceSyntaxLanguage == syntaxLanguage,
               self.sourceLanguageForPresentation(previewOnly: false) == syntaxLanguage {
                self.sourceInputPreparation?.accepted = true
            }
            self.savedSourceVersion = loaded.sourceVersion
            self.reusableTextReadOptions = loaded.hasStableTextDecoder ? textRead : nil
            self.savedTextPreservesOriginalBytes = loaded.textPreservesOriginalBytes
            self.installImageAnnotations(loaded)
            self.textEditDelta = .init()
            self.reloadRevision &+= 1
        }
    }

    @concurrent private static func prepareNativeGeometry(_ text: String) async
        -> (paragraphs: [SourceContentStorage.Paragraph], index: SourceContentStorage.InitialIndex)? {
        guard !Task.isCancelled else { return nil }
        let prepared = SourceContentStorage.initialGeometry(in: text as NSString)
        return Task.isCancelled ? nil : prepared
    }

    private func cancelReload() {
        cancelSourceInputPreparation()
        reloadDemand = .scheduled
        reloadTask?.cancel()
        reloadTask = nil
        reloadGeneration &+= 1
    }

    private func invalidateReload() {
        cancelReload()
        originalImageTask?.cancel()
        originalImageTask = nil
    }

    private func matches(_ loaded: LoadedContent) -> Bool {
        switch (content, loaded.content) {
        case (.text, .text):
            // Exact bytes plus the same decoder imply the same text. A
            // different raw version may still decode to identical text (BOM).
            return fileEncoding == loaded.encoding &&
                (savedSourceVersion == loaded.sourceVersion || TextFileEncoding.hasIdenticalCodeUnits(savedText, loaded.text))
        case (.image, .image), (.document, .document):
            return savedSourceVersion == loaded.sourceVersion
        case (.media(let current), .media(let new)):
            return current.asset === new.asset
        case (.unavailable(let current), .unavailable(let new)):
            return current == new
        default:
            return false
        }
    }

    func mountRasterViewport(_ viewport: RasterScrollView, request: String) -> Bool {
        guard !isRetired, case .image = content, request == fileContentRevision else { return false }
        guard annotationViewport == nil else { return false }
        if let previous = graphicViewport as? RasterScrollView, previous !== viewport { previous.retire() }
        graphicViewport = viewport
        return true
    }

    func mountAnnotationViewport(_ viewport: ImageAnnotationViewport, request: String) -> Bool {
        guard !isRetired, case .image = content, request == fileContentRevision,
              imageAnnotations != nil else { return false }
        if annotationViewport !== viewport { annotationViewport?.retire() }
        (graphicViewport as? RasterScrollView)?.retire()
        annotationViewport = viewport
        return true
    }

    func originalImageRequest() -> (() async throws -> RasterDetail)? {
        guard case .image(let preview) = content, preview.animationFrameCount < 2,
              preview.poster.width < Int(preview.pixelSize.width) ||
                preview.poster.height < Int(preview.pixelSize.height) else { return nil }
        let size = preview.pixelSize
        return imageRequest { bytes, source in try RasterPreview.original(bytes, source: source, size: size) }
    }

    func gifFramesRequest() -> (() async throws -> GIFPlayback.Frames)? {
        guard case .image(let preview) = content, preview.animationFrameCount > 1 else { return nil }
        let count = preview.animationFrameCount
        let maximumDimension = Int(max(preview.pixelSize.width, preview.pixelSize.height))
        return imageRequest { bytes, source in
            guard !RasterPreview.hasEmptyGIFFrame(bytes) else { throw CocoaError(.fileReadCorruptFile) }
            let frames = GIFFrameSource(source: source, maximumDimension: maximumDimension)
            return GIFPlayback.Frames(count: count) { index in try await frames.frame(at: index) }
        }
    }

    private func imageRequest<Output: Sendable>(
        _ decode: @escaping @Sendable (Data, sending CGImageSource) throws -> Output
    ) -> (() async throws -> Output)? {
        guard (readOnlyReason == nil || readVersionPreviewBytes != nil),
              let version = savedSourceVersion else { return nil }
        let reader = readVersionPreviewBytes
        let backend = self.backend
        let path = self.path
        let target = targetGeneration
        let revision = reloadRevision
        return { [weak self] in
            guard self?.targetGeneration == target, self?.reloadRevision == revision,
                  self?.savedSourceVersion == version else { throw WorkspaceError.changedExternally }
            try Task.checkCancellation()
            let id = UUID()
            let task = Task {
                let bytes = if let reader { try await reader(version.byteCount) }
                            else { try await backend.read(path: path, maxBytes: version.byteCount) }
                return try await Self.decodeOriginalImage(bytes, version: version, decode: decode)
            }
            self?.originalImageTask?.cancel()
            self?.originalImageTask = (id, { task.cancel() })
            defer {
                if self?.originalImageTask?.id == id { self?.originalImageTask = nil }
            }
            let image = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            try Task.checkCancellation()
            guard let self, self.targetGeneration == target, self.reloadRevision == revision,
                  self.savedSourceVersion == version else { throw WorkspaceError.changedExternally }
            return image
        }
    }

    @concurrent private static func decodeOriginalImage<Output: Sendable>(
        _ bytes: Data, version: WorkspaceFileVersion,
        decode: @Sendable (Data, sending CGImageSource) throws -> Output
    ) async throws -> Output {
        try Task.checkCancellation()
        guard version.matches(bytes) else { throw WorkspaceError.changedExternally }
        try Task.checkCancellation()
        guard let source = try RasterPreview.source(bytes) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try decode(bytes, source)
    }

    @concurrent private static func readLargeRaster(
        _ path: String, backend: WorkspaceBackend, info: WorkspaceStat, resource: PreviewResource?
    ) async throws -> Data {
        guard (info.isRegular || info.isSymlink), info.size > maxTextBytes, info.size <= maxImageBytes else {
            throw WorkspaceError.tooLarge
        }
        let prefix: Data
        if let resource { prefix = try await resource.read(path: path, maxBytes: 65_536, prefixOnly: true) }
        else { prefix = try await backend.readPrefix(path: path, maxBytes: 65_536) }
        guard RasterPreview.recognizesHeader(prefix) else { throw WorkspaceError.tooLarge }
        // Use the observed length, not the image ceiling, in case the path grows.
        if let resource { return try await resource.read(path: path, maxBytes: info.size) }
        return try await backend.read(path: path, maxBytes: info.size)
    }

    /// Nil means the current stable text was checked against identical raw bytes.
    @concurrent private static func readContent(
        path: String, backend: WorkspaceBackend, override: TextFileEncoding?, reusingSourceVersion: WorkspaceFileVersion?,
        isLocal: Bool, confinedTo directory: String?, openNativeMedia: OpenNativeMedia
    ) async throws -> LoadedContent? {
        guard !path.utf8.contains(0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let suffix = (path as NSString).pathExtension.lowercased()
        if NativeMedia.candidate(suffix) != nil {
            let content: Content
            if isLocal, backend is LocalWorkspaceBackend {
                do {
                    content = .media(try await openNativeMedia(path, directory))
                } catch NativeMedia.Failure.unsupported {
                    content = .unavailable(String(localized: "This media file is damaged or uses an unsupported format.", table: "Editor"))
                } catch WorkspaceError.changedExternally {
                    content = .unavailable(String(localized: "The media file changed while opening. Reopen the file to try again.", table: "Editor"))
                }
            } else {
                content = .unavailable(String(localized: "Media playback is only available for files on this Mac.", table: "Editor"))
            }
            return LoadedContent(content: content, text: "", encoding: nil, decodingFailed: false, sourceVersion: nil)
        }
        if !isLocal, ReadOnlyDocument.isCandidate(path) {
            return LoadedContent(content: .unavailable(String(localized: "Document preview is only available for files on this Mac.", table: "Editor")),
                                 text: "", encoding: nil, decodingFailed: false, sourceVersion: nil)
        }
        let data: Data
        var capturedVersion: WorkspaceFileVersion?
        let resource = directory.map { PreviewResource(path: path, directory: $0, backend: backend) }
        // The suffix is only a size-probe hint, not the format decision. Avoid
        // transferring the first 32 MiB twice for ordinary large SSH images.
        if imageExtensionHints.contains(suffix), let info = try await backend.stat(path: path),
           info.size > maxTextBytes {
            data = try await readLargeRaster(path, backend: backend, info: info, resource: resource)
        } else {
            do {
                if let resource { data = try await resource.read(path: path, maxBytes: maxTextBytes) }
                else { data = try await backend.read(path: path, maxBytes: maxTextBytes) }
            } catch WorkspaceError.tooLarge {
                if suffix == "pdf", isLocal, let local = backend as? LocalWorkspaceBackend,
                   let captured = try await local.readMappedSnapshot(
                    path: path, confinedTo: directory, maxBytes: ReadOnlyDocument.pdfInputLimit,
                    prefixCount: ReadOnlyDocument.pdfHeaderLength, acceptsPrefix: ReadOnlyDocument.hasPDFHeader
                   ) {
                    data = captured.data
                    capturedVersion = captured.version
                } else {
                    guard let info = try await backend.stat(path: path) else { throw WorkspaceError.tooLarge }
                    data = try await readLargeRaster(path, backend: backend, info: info, resource: resource)
                }
            }
        }
        try Task.checkCancellation()
        // Still read and verify all bytes. A matching disk timestamp alone can
        // neither prove the content nor justify reusing its decoded string.
        let version = capturedVersion ?? (
            reusingSourceVersion?.byteCount == data.count ? WorkspaceFileVersion(data: data) : nil
        )
        if let version, version == reusingSourceVersion { return nil }
        return try await decodeContent(data, path: path, backend: backend, override: override,
                                       version: version, allowsAnnotations: true)
    }

    @concurrent private static func decodeContent(
        _ data: Data, path: String, backend: WorkspaceBackend, override: TextFileEncoding?,
        version: WorkspaceFileVersion?, allowsAnnotations: Bool
    ) async throws -> LoadedContent {
        let suffix = (path as NSString).pathExtension.lowercased()
        if (suffix == "svg" || suffix == "svgz"), data.starts(with: [0x1f, 0x8b, 0x08]) {
            return LoadedContent(
                content: .unavailable(String(localized: "Compressed SVG is not supported. Open an uncompressed SVG file.",
                                             table: "Workspace")),
                text: "", encoding: nil, decodingFailed: false, sourceVersion: nil
            )
        }
        let invalidRaster: Bool
        do {
            if let source = try RasterPreview.source(data) {
                guard let preview = RasterPreview.decode(source, maximumDimension: 4096) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let version = version ?? WorkspaceFileVersion(data: data)
                let annotations = allowsAnnotations && preview.animationFrameCount <= 1
                    ? await ImageAnnotationSidecar.load(image: path, backend: backend, version: version, size: preview.pixelSize)
                    : nil
                return LoadedContent(
                    content: .image(preview), text: "", encoding: nil,
                    decodingFailed: false, sourceVersion: version, annotations: annotations
                )
            }
            invalidRaster = false
        } catch {
            try Task.checkCancellation()
            // A recognized magic prefix is only a candidate (e.g. a plain
            // text file starting with GIF89a). Preserve genuinely valid text.
            invalidRaster = true
        }
        do {
            if let document = try await ReadOnlyDocument.decode(data, path: path) {
                return LoadedContent(content: .document(document), text: "", encoding: nil, decodingFailed: false,
                                     sourceVersion: version ?? WorkspaceFileVersion(data: data))
            }
        } catch let failure as ReadOnlyDocument.Failure {
            let message = switch failure {
            case .externalOnly:
                String(localized: "This Office document can only be opened in another application.", table: "Editor")
            case .externalContent:
                String(localized: "This document contains external or active content.", table: "Editor")
            case .lockedPDF:
                String(localized: "This PDF is password protected.", table: "Editor")
            }
            return LoadedContent(content: .unavailable(message), text: "", encoding: nil,
                                 decodingFailed: false, sourceVersion: nil)
        }
        if data.count <= maxTextBytes {
            let decoded = await TextFileEncoding.decode(data, path: path, backend: backend, override: override)
            switch decoded {
            case .success(let document):
                return LoadedContent(content: .text, text: document.text,
                                     encoding: document.encoding, decodingFailed: false,
                                     sourceVersion: version ?? WorkspaceFileVersion(data: data),
                                     textPreservesOriginalBytes: document.preservesOriginalBytes,
                                     hasStableTextDecoder: !document.usesMachineCodePage)
            case .failure(let failure) where !invalidRaster:
                let unknownTextEncoding: Bool
                if case .binary = failure { unknownTextEncoding = false }
                else { unknownTextEncoding = true }
                return LoadedContent(content: .unavailable(failure.message), text: "",
                                     encoding: nil, decodingFailed: unknownTextEncoding, sourceVersion: nil)
            case .failure: break
            }
        } else if !invalidRaster {
            throw WorkspaceError.tooLarge
        }
        return LoadedContent(
            content: .unavailable(String(localized: "Image is too large or invalid", table: "Workspace")),
            text: "", encoding: nil, decodingFailed: false, sourceVersion: nil
        )
    }
}

/// Content of a file tab: native editing, file previews and unavailable-file states.
struct FileViewerView: View {
    let file: FileTab
    /// Whether this file is visible in the foreground active Dock group.
    var isFocused: Bool = true
    var canFocus: () -> Bool = { true }
    /// Called when the editor takes focus itself (e.g. a click), so the
    /// selected work tab can follow.
    var onFocused: () -> Void = {}
    var presentationWindow: () -> NSWindow? = { nil }
    var resourceDirectory: String?
    var rendersOnlyPreview = false
    var pdfPaneHost = PDFPaneHost()
    var onMarkdownLink: (MarkdownNavigation) async -> Bool = { _ in false }
    var onPDFLink: (URL) -> Void = { _ in }
    var onRevealFileSource: () -> Void = {}
    var onFileHistory: (() -> Void)?

    private let settings = AppSettings.shared
    private let themeChanges = Theme.changes
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorScheme) private var colorScheme
    @State private var presentationIdentity = UUID()

    var body: some View {
        let _ = themeChanges.revision
        Group {
            switch file.content {
            case .text:
                VStack(spacing: 0) {
                    if !file.isGitVersionPreview, let reason = file.readOnlyReason {
                        WorkspaceErrorBanner(message: reason, isReadOnly: true)
                    }
                    if let error = file.reloadError {
                        errorBar(error)
                    }
                    if let error = file.saveError {
                        saveErrorBar(String(localized: "Could not save: \(error)", table: "Editor"))
                    } else if let error = file.delimitedTable.editError {
                        errorBar(error)
                    }
                    if let draft = file.delimitedDraft {
                        DelimitedDraftNotice(file: file, draft: draft)
                    }
                    if (file.showsFilePreview || rendersOnlyPreview), let kind = file.previewKind {
                        switch kind {
                        case .markdown:
                            MarkdownFilePreview(
                                file: file, directory: resourceDirectory,
                                onOpenLink: { await onMarkdownLink(.reader($0)) },
                                onLocateSource: { offset in
                                    file.pendingMarkdownSource = (
                                        request: file.textPreviewRequestID, offset: offset, focus: true
                                    )
                                    revealSource()
                                    file.editorCoordinator?.consumePendingMarkdownSource()
                                }, canFocus: canFocus, onFocused: onFocused
                            )
                            .previewAppearance(.markdown)
                        case .delimited:
                            CSVTableView(file: file, canFocus: canFocus, onFocused: onFocused)
                                .previewAppearance(.table)
                        case .svg:
                            SVGFilePreview(file: file, onFocused: onFocused, onShowSource: revealSource)
                                .previewAppearance(.image)
                        case .html:
                            HTMLFilePreview(file: file, directory: resourceDirectory, canFocus: canFocus,
                                            onFocused: onFocused, openLink: onMarkdownLink,
                                            onShowSource: revealSource)
                        }
                    } else if !rendersOnlyPreview && file.isPreparingMarkdownLocation {
                        // Do not expose an editable first frame before the requested
                        // caret has been resolved against the accepted document.
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if !rendersOnlyPreview {
                        if file.markdownNavigationFailed {
                            errorBar(String(localized: "Could not open this link.", table: "Editor"))
                        }
                        SourceTextEditor(
                            file: file, document: file.acceptedTextDocument,
                            font: TerminalFont.editor(),
                            palette: .theme(dark: colorScheme == .dark),
                            wrapLines: settings.editorWrapMode.wraps(path: file.path),
                            longLineDisplayWidth: settings.longLineDisplayWidth,
                            isFocused: isFocused,
                            canFocus: canFocus,
                            onFocused: onFocused,
                            resourceDirectory: resourceDirectory,
                            onMarkdownNavigation: onMarkdownLink,
                            onFileHistory: file.isGitVersionPreview ? nil : onFileHistory
                        )
                        .linkHoverStatus()
                        .id(file.reloadRevision)
                        .overlay(alignment: .topTrailing) {
                            TextFindWidget(find: file.textFind, canReplace: file.readOnlyReason == nil && !file.hasPendingDelimitedEdit,
                                           canFocus: canFocus, onFocused: onFocused,
                                           toggleReplace: { file.textFind.showsReplace.toggle() })
                        }
                    }
                }
            case .image(let image):
                let revision = file.reloadRevision
                VStack(spacing: 0) {
                    if let error = file.reloadError {
                        errorBar(error)
                    }
                    if let error = file.annotationError { errorBar(error) }
                    if let error = file.saveError { saveErrorBar(error) }
                    ImageInspector(image: image, loadOriginal: file.originalImageRequest(),
                                   playback: file.gifPlayback, loadAnimation: file.gifFramesRequest(),
                                   resourceRevision: file.fileContentRevision,
                                   annotationFile: file, presentationWindow: presentationWindow, onFocused: onFocused,
                                   viewportPosition: file.graphicViewportPosition,
                                   onViewportPositionChange: { position in
                        guard case .image = file.content, file.reloadRevision == revision else { return }
                        file.graphicViewportPosition = position
                    })
                        .id(revision)
                }
            case .media(let media):
                if let player = file.mediaPlayer {
                    let active = isFocused && appearsActive && !file.mediaSleeping
                    let isAudio = media.kind == .audio
                    let surface = NativePlayerView(player: player, allowsFullScreen: !isAudio,
                                                   controlsStyle: isAudio ? .floating : .inline, isDockActive: active)
                    Group {
                        if isAudio {
                            // AVKit hides essential transport controls when compressed.
                            // Keep its native controls at a usable width; only narrow panes scroll.
                            ScrollView(.horizontal) {
                                surface.frame(width: 520, height: 112)
                            }
                            .defaultScrollAnchor(.center)
                            .scrollBounceBehavior(.basedOnSize)
                            .frame(maxWidth: 520)
                            .frame(height: 112)
                        } else if let aspectRatio = media.videoAspectRatio {
                            surface.aspectRatio(aspectRatio, contentMode: .fit)
                        } else {
                            surface
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .id(ObjectIdentifier(player))
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { [weak player] _ in
                        player?.pause()
                    }
                    .onDisappear { [weak player] in player?.pause() }
                }
            case .document:
                Group {
                    if let pdf = file.pdfPreview {
                        PDFDocumentView(preview: pdf, host: pdfPaneHost, isFocused: isFocused,
                                        canFocus: canFocus, onFocused: onFocused,
                                        onOpenLink: { [weak file, presentationIdentity, onPDFLink] url in
                            guard file?.hasFilePresentation(presentationIdentity) == true else { return }
                            onPDFLink(url)
                        }, onOpenExternal: openDocumentExternally)
                            .previewAppearance(.pdf)
                    } else if let workbook = file.xlsxDataPreview {
                        XLSXDocumentView(data: workbook, isFocused: isFocused, canFocus: canFocus, onFocused: onFocused,
                                         onOpenExternal: openDocumentExternally)
                            .id(ObjectIdentifier(workbook))
                            .previewAppearance(.table)
                    } else if let word = file.wordPreview {
                        WordDocumentView(preview: word, canFocus: canFocus, onFocused: onFocused,
                                         onOpenExternal: openDocumentExternally)
                            .previewAppearance(.word)
                    } else if let preview = file.documentPreview {
                        OfficeDocumentView(preview: preview, canFocus: canFocus, onFocused: onFocused,
                                           onOpenExternal: openDocumentExternally)
                    } else {
                        ProgressView()
                    }
                }
                .task(id: file.reloadRevision) { file.prepareDocumentPreview() }
            case .loading:
                Color.clear
            case .unavailable(let reason):
                VStack(spacing: 8) {
                    MaterialFileIconView(path: file.path, size: 28, opacity: 0.72)
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                    if !rendersOnlyPreview, file.canOpenDocumentExternally {
                        Button(String(localized: "Open in Another Application", table: "Editor")) {
                            openDocumentExternally()
                        }
                    } else if file.offersTextEncoding, file.readOnlyReason == nil {
                        Text(String(localized: "Use File → Reopen with Encoding to try another encoding.", table: "Editor"))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: rendersOnlyPreview, initial: true) { _, previewOnly in
            if previewOnly {
                file.detachFilePresentation(presentationIdentity)
                file.loadIfNeeded()
            } else {
                file.attachFilePresentation(presentationIdentity,
                                            sourceLanguage: file.sourceLanguageForPresentation(previewOnly: false))
            }
        }
        .onChange(of: file.sourceLanguageForPresentation(previewOnly: rendersOnlyPreview)) { _, language in
            file.updateSourceSyntaxDemand(presentationIdentity, language: language)
        }
        .onDisappear { file.detachFilePresentation(presentationIdentity) }
        .task(id: file.path) { await file.watchLocalContent() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard let window = presentationWindow(), notification.object as? NSWindow === window else { return }
            if rendersOnlyPreview || file.showsFilePreview { file.refreshPreviewAssets() }
            if !rendersOnlyPreview, file.readOnlyReason == nil { file.refreshWhenSelected() }
        }
    }

    private func openDocumentExternally() {
        guard let window = presentationWindow(), window.isKeyWindow, canFocus() else { return }
        onFocused()
        Task { @MainActor in
            @MainActor func isCurrent() -> Bool {
                window.isKeyWindow && presentationWindow() === window
                    && file.hasFilePresentation(presentationIdentity) && canFocus()
            }
            do {
                try await file.openDocumentExternally(isCurrent: isCurrent)
            } catch is CancellationError {
                return
            } catch {
                if isCurrent() { WorkspaceNativeDialogs.showError(error, in: window) }
            }
        }
    }

    private func revealSource() {
        if rendersOnlyPreview { onRevealFileSource() }
        else { file.setFilePreview(false) }
    }

    private func saveErrorBar(_ message: String) -> some View {
        WorkspaceSaveErrorBanner(message: message, canCompare: file.canCompareSaveConflict,
                                 compare: file.compareSaveConflict, overwrite: file.resolveSaveConflict)
    }

    private func errorBar(_ message: String) -> some View {
        WorkspaceErrorBanner(message: message)
    }
}

private struct DelimitedDraftNotice: View {
    let file: FileTab
    let draft: FileTab.DelimitedDraft
    @State private var reviewing = false

    var body: some View {
        HStack {
            Text("A table field still has unapplied input.", tableName: "Editor")
                .lineLimit(1)
            Spacer()
            Button(String(localized: "Review Field Draft…", table: "Editor")) { reviewing = true }
                .popover(isPresented: $reviewing) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Unapplied Field", tableName: "Editor").font(.headline)
                        ScrollView {
                            Text(verbatim: draft.value)
                                .font(.system(.body, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        HStack {
                            Button(String(localized: "Copy Field Draft", table: "Editor")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(draft.value, forType: .string)
                            }
                            Spacer()
                            Button(String(localized: "Discard Field Draft", table: "Editor"), role: .destructive) {
                                reviewing = false
                                file.discardDelimitedDraft()
                            }
                            .disabled(file.delimitedEditTask != nil)
                            Button(String(localized: "Retry Field Edit", table: "Editor")) {
                                reviewing = false
                                file.retryDelimitedDraft()
                            }
                            .disabled(!file.canRetryDelimitedDraft)
                        }
                    }
                    .padding(12)
                    .frame(width: 420, height: 230)
                }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

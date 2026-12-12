import AppKit
import Observation
import PDFKit
import SwiftUI

@MainActor @Observable
final class PDFDocumentPreview {
    var view: ReadOnlyPDFView? { host?.view(for: self) }
    @ObservationIgnored private(set) var document: PDFDocument?
    private(set) var error: String?
    private(set) var page = 0
    private(set) var pageCount = 0
    private(set) var canZoomIn = false
    private(set) var canZoomOut = false
    private(set) var showsFind = false
    private(set) var focusRequest = 0
    var query = "" { didSet { if query != oldValue { requestFind() } } }
    var matches: [PDFSelection] { isSearching ? [] : findSelections }
    private(set) var activeMatch: Int?
    private(set) var hasSearchableText: Bool?
    private(set) var isSearching = false

    private let data: Data
    @ObservationIgnored private var documentObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var viewportObservers: [NSObjectProtocol] = []
    @ObservationIgnored private weak var host: PDFPaneHost?
    @ObservationIgnored private var zoomOverride: CGFloat?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var textCheck: Task<Void, Never>?
    @ObservationIgnored private var searchRevision: UInt64 = 0
    @ObservationIgnored private var activeSearch: UInt64?
    private var findSelections: [PDFSelection] = []
    @ObservationIgnored fileprivate private(set) var retired = false
    @ObservationIgnored private var presentation: UUID?

    init(data: Data) { self.data = data }

    fileprivate func attach(to host: PDFPaneHost, identity: UUID, view: ReadOnlyPDFView) {
        self.host = host
        presentation = identity
        viewportObservers = [
            observe(.PDFViewPageChanged, object: view) { owner, _ in
                owner.view?.clearLinkHover()
                owner.updatePage()
            },
            observe(.PDFViewScaleChanged, object: view) { owner, _ in
                owner.view?.clearLinkHover()
                owner.updateZoom()
            }
        ]
        if let document { display(document, in: view) }
        else { prepare() }
    }

    func deactivate(_ identity: UUID) {
        if presentation == identity { dismissFind() }
    }

    fileprivate func relinquishViewport() {
        guard let presentation else { return }
        host?.unmount(presentation)
    }

    fileprivate func detach(_ identity: UUID, view: ReadOnlyPDFView) {
        guard presentation == identity else { return }
        if !retired, let document, view.document === document {
            if let current = view.currentPage { page = document.index(for: current) + 1 }
            zoomOverride = view.autoScales ? nil : view.scaleFactor
        }
        viewportObservers.forEach(NotificationCenter.default.removeObserver)
        viewportObservers.removeAll()
        host = nil
        presentation = nil
        if document == nil { preparation?.cancel(); preparation = nil }
        dismissFind()
    }

    private func display(_ document: PDFDocument, in view: ReadOnlyPDFView) {
        let previousPage = page
        let automaticZoom = zoomOverride == nil
        if view.autoScales != automaticZoom { view.autoScales = automaticZoom }
        view.document = document
        if let zoomOverride { view.scaleFactor = zoomOverride }
        if previousPage > 1, let target = document.page(at: previousPage - 1) { view.go(to: target) }
        updatePage()
        updateZoom()
        scheduleFind()
    }

    private func prepare() {
        guard !retired, preparation == nil, error == nil else { return }
        let data = data
        preparation = Task { [weak self] in
            defer { if !Task.isCancelled { self?.preparation = nil } }
            do {
                let document = try await Self.decode(data)
                guard !Task.isCancelled, let self, !self.retired, let view = self.view else { return }
                self.document = document
                self.pageCount = document.pageCount
                self.documentObservers = [
                    self.observe(.PDFDocumentDidFindMatch, object: document) { owner, note in
                        guard owner.activeSearch == owner.searchRevision,
                              let selection = note.userInfo?["PDFDocumentFoundSelection"] as? PDFSelection else { return }
                        selection.color = .systemYellow.withAlphaComponent(0.40)
                        owner.findSelections.append(selection)
                    },
                    self.observe(.PDFDocumentDidEndFind, object: document) { owner, _ in owner.finishSearch() }
                ]
                self.display(document, in: view)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, !self.retired else { return }
                self.error = String(localized: "Could not preview this document.", table: "Editor")
            }
        }
    }

    @concurrent private static func decode(_ data: Data) async throws -> sending PDFDocument {
        guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if document.allowsFormFieldEntry, let catalog = document.documentRef?.catalog {
            var form: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form) {
                for index in 0..<document.pageCount {
                    try Task.checkCancellation()
                    // PDFAnnotation.type 返回名称值 Widget，不是构造器中带斜杠的 /Widget。
                    for annotation in document.page(at: index)?.annotations ?? [] where annotation.type == "Widget" {
                        annotation.isReadOnly = true
                        guard annotation.isReadOnly else { throw ReadOnlyDocument.Failure.externalContent }
                    }
                }
            }
        }
        try Task.checkCancellation()
        return document
    }

    private func observe(_ name: Notification.Name, object: AnyObject,
                         receive: @escaping @MainActor (PDFDocumentPreview, Notification) -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] note in
            // NotificationCenter 同步在指定的 .main 队列交付，不跨线程发送 PDFSelection。
            nonisolated(unsafe) let deliveredOnMain = note
            assumeMainActor {
                guard let self, !self.retired else { return }
                receive(self, deliveredOnMain)
            }
        }
    }

    private func updatePage() {
        guard let document, let view, view.document === document, let current = view.currentPage else { return }
        page = document.index(for: current) + 1
    }

    private func updateZoom() {
        canZoomIn = view?.canZoomIn == true
        canZoomOut = view?.canZoomOut == true
    }

    func stepPage(_ forward: Bool) {
        if forward { view?.goToNextPage(nil) } else { view?.goToPreviousPage(nil) }
    }

    func zoom(_ action: ContentZoomAction) {
        guard let view, view.document != nil else { return }
        switch action {
        case .increase:
            view.autoScales = false
            view.zoomIn(nil)
        case .decrease:
            view.autoScales = false
            view.zoomOut(nil)
        case .reset:
            view.autoScales = true
        }
        updateZoom()
    }

    func presentFind() {
        guard !retired, view?.document != nil else { return }
        showsFind = true
        focusRequest &+= 1
    }

    func dismissFind() {
        showsFind = false
        query = ""
    }

    private func requestFind() {
        searchRevision &+= 1
        findSelections.removeAll()
        activeMatch = nil
        view?.highlightedSelections = nil
        view?.clearSelection()
        isSearching = !query.isEmpty && hasSearchableText != false
        if document?.isFinding == true { document?.cancelFindString() }
        scheduleFind()
    }

    private func scheduleFind() {
        guard !retired, view?.document != nil, !query.isEmpty, hasSearchableText != false, startTask == nil else { return }
        startTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.startTask = nil
            guard !self.retired, !self.query.isEmpty, self.activeSearch == nil,
                  let document = self.document, self.view?.document === document, !document.isFinding else { return }
            self.activeSearch = self.searchRevision
            document.beginFindString(self.query, withOptions: [.caseInsensitive, .literal])
        }
    }

    private func finishSearch() {
        let revision = activeSearch
        activeSearch = nil
        guard revision == searchRevision else { scheduleFind(); return }
        isSearching = false
        view?.highlightedSelections = findSelections
        if findSelections.isEmpty { checkForText() } else { hasSearchableText = true }
    }

    private func checkForText() {
        guard hasSearchableText == nil, textCheck == nil else { return }
        let data = data
        textCheck = Task { [weak self] in
            let hasText = await Self.containsText(data)
            guard let self, !Task.isCancelled, !self.retired else { return }
            self.hasSearchableText = hasText
        }
    }

    @concurrent private static func containsText(_ data: Data) async -> Bool {
        guard let doc = PDFDocument(data: data) else { return false }
        for index in 0..<doc.pageCount {
            if Task.isCancelled { return false }
            if (doc.page(at: index)?.numberOfCharacters ?? 0) > 0 { return true }
        }
        return false
    }

    var findCount: String {
        if query.isEmpty { return "" }
        if hasSearchableText == false { return String(localized: "No searchable text", table: "Editor") }
        if isSearching { return "…" }
        return "\(activeMatch.map { $0 + 1 } ?? 0)/\(matches.count)"
    }

    func navigateMatch(_ forward: Bool) {
        let matches = matches
        guard let view, !matches.isEmpty else { return }
        if let activeMatch { matches[activeMatch].color = .systemYellow.withAlphaComponent(0.40) }
        let index = if let activeMatch { (activeMatch + (forward ? 1 : matches.count - 1)) % matches.count }
            else { forward ? 0 : matches.count - 1 }
        activeMatch = index
        let selection = matches[index]
        selection.color = .systemOrange.withAlphaComponent(0.55)
        view.highlightedSelections = matches
        view.clearLinkHover()
        view.go(to: selection)
    }

    isolated deinit { retire() }

    func retire() {
        guard !retired else { return }
        retired = true
        preparation?.cancel()
        startTask?.cancel()
        textCheck?.cancel()
        relinquishViewport()
        documentObservers.forEach(NotificationCenter.default.removeObserver)
        documentObservers.removeAll()
        viewportObservers.forEach(NotificationCenter.default.removeObserver)
        viewportObservers.removeAll()
        document?.cancelFindString()
        document = nil
        findSelections.removeAll()
    }
}

/// Each live Dock pane owns at most one native viewport, not one per file.
/// Releasing a lease clears the native document even when the empty view stays warm.
@MainActor final class PDFPaneHost {
    private var nativeView: ReadOnlyPDFView?
    private weak var owner: PDFDocumentPreview?
    private weak var surface: DocumentSurface?
    private var presentation: UUID?

    func view(for owner: PDFDocumentPreview) -> ReadOnlyPDFView? {
        self.owner === owner ? nativeView : nil
    }

    func mount(_ preview: PDFDocumentPreview, in surface: DocumentSurface, identity: UUID,
               openLink: @escaping (URL) -> Void) {
        guard !preview.retired else { return }
        guard owner !== preview || self.surface !== surface || presentation != identity else {
            nativeView?.openLink = openLink
            return
        }
        unmountCurrent()
        preview.relinquishViewport()
        let view: ReadOnlyPDFView
        if let nativeView {
            view = nativeView
        } else {
            view = ReadOnlyPDFView()
            view.displayMode = .singlePageContinuous
            view.displayDirection = .vertical
            view.acceptsDraggedFiles = false
            view.isInMarkupMode = false
            nativeView = view
        }
        owner = preview
        self.surface = surface
        presentation = identity
        surface.install(view)
        view.openLink = openLink
        preview.attach(to: self, identity: identity, view: view)
    }

    func unmount(_ identity: UUID) {
        if presentation == identity { unmountCurrent() }
    }

    private func unmountCurrent() {
        guard let presentation, let view = nativeView else { return }
        owner?.detach(presentation, view: view)
        owner = nil
        self.presentation = nil
        view.openLink = nil
        view.linkHoverStatus?.clear(from: view)
        view.linkHoverStatus = nil
        view.highlightedSelections = nil
        view.clearSelection()
        view.document = nil
        surface?.install(nil)
        surface = nil
    }

    isolated deinit { unmountCurrent() }
}

@MainActor final class ReadOnlyPDFView: PDFView {
    var openLink: ((URL) -> Void)?
    weak var linkHoverStatus: LinkHoverStatus?
    var allowsExternalLinks = true
    private var linkTracking: NSTrackingArea?
    private lazy var defaultBackground = backgroundColor

    func applyPreviewAppearance(keepLight: Bool) {
        let original = defaultBackground
        PreviewAppearance.apply(to: self, keepLight: keepLight)
        let color: NSColor = keepLight ? .white : original
        if backgroundColor != color { backgroundColor = color }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if linkTracking == nil {
            let area = NSTrackingArea(rect: .zero,
                options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved], owner: self, userInfo: nil)
            linkTracking = area
            addTrackingArea(area)
        }
    }

    func hoverDestination(at point: CGPoint) -> String? {
        guard let document, let page = page(for: point, nearest: false),
              let annotation = page.annotation(at: convert(point, to: page)),
              annotation.type == "Link" else { return nil }
        if allowsExternalLinks, let action = annotation.action as? PDFActionURL,
           let url = action.url, PDFPreviewPolicy.allowsWebLink(url) { return url.absoluteString }
        let destination = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
        guard let target = destination?.page, target.document === document else { return nil }
        let index = document.index(for: target)
        guard index >= 0, index < document.pageCount else { return nil }
        return String(localized: "Page \(index + 1)", table: "Editor")
    }

    func clearLinkHover() { linkHoverStatus?.clear(from: self) }

    private func reportHover(_ event: NSEvent) {
        linkHoverStatus?.report(hoverDestination(at: convert(event.locationInWindow, from: nil)), from: self, at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        reportHover(event)
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        reportHover(event)
    }
    override func mouseExited(with event: NSEvent) {
        clearLinkHover()
        super.mouseExited(with: event)
    }

    override func perform(_ action: PDFAction) {
        guard let document else { return }
        if let local = action as? PDFActionGoTo, local.destination.page?.document === document {
            super.perform(action)
        } else if let link = action as? PDFActionURL, let url = link.url,
                  PDFPreviewPolicy.allowsWebLink(url), window?.isKeyWindow == true,
                  let event = NSApp.currentEvent, [.leftMouseUp, .leftMouseDown, .keyDown].contains(event.type) {
            openLink?(url)
        }
    }

    override func copy(_ sender: Any?) {
        guard document?.allowsCopying == true else { return }
        super.copy(sender)
    }

    override func print(with printInfo: NSPrintInfo, autoRotate doRotate: Bool) {}
    override func print(with printInfo: NSPrintInfo, autoRotate doRotate: Bool, pageScaling: PDFPrintScalingMode) {}

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        let copy = NSMenuItem(title: String(localized: "Copy", table: "Interface"), action: #selector(copy(_:)), keyEquivalent: "")
        copy.target = self
        copy.isEnabled = document?.allowsCopying == true && currentSelection != nil
        menu.autoenablesItems = false
        menu.addItem(copy)
        return menu
    }

    override func accessibilityChildren() -> [Any]? {
        guard document?.allowsContentAccessibility == true else { return [] }
        return super.accessibilityChildren()
    }

    override func accessibilityValue() -> Any? {
        guard document?.allowsContentAccessibility == true else { return nil }
        return super.accessibilityValue()
    }
}

private struct PDFNativeMount: NSViewRepresentable {
    @Environment(\.previewKeepsLight) private var keepLight
    @Environment(\.linkHoverStatus) private var linkHoverStatus
    let host: PDFPaneHost
    let preview: PDFDocumentPreview
    let identity: UUID
    let canFocus: () -> Bool
    let onFocused: () -> Void
    var allowsExternalLinks: Bool = true
    let openLink: (URL) -> Void

    @MainActor final class Coordinator {
        weak var host: PDFPaneHost?
        let identity: UUID
        init(_ identity: UUID) { self.identity = identity }
    }

    func makeCoordinator() -> Coordinator { Coordinator(identity) }
    func makeNSView(context: Context) -> DocumentSurface { DocumentSurface() }

    func updateNSView(_ surface: DocumentSurface, context: Context) {
        let coordinator = context.coordinator
        if coordinator.host !== host {
            coordinator.host?.unmount(coordinator.identity)
            coordinator.host = host
        }
        surface.canFocus = canFocus
        surface.onFocused = onFocused
        PreviewAppearance.apply(to: surface, keepLight: keepLight)
        host.mount(preview, in: surface, identity: coordinator.identity, openLink: openLink)
        if let view = host.view(for: preview) {
            if view.linkHoverStatus !== linkHoverStatus { view.linkHoverStatus?.clear(from: view) }
            view.linkHoverStatus = linkHoverStatus
            view.allowsExternalLinks = allowsExternalLinks
            view.applyPreviewAppearance(keepLight: keepLight)
        }
    }

    static func dismantleNSView(_ surface: DocumentSurface, coordinator: Coordinator) {
        coordinator.host?.unmount(coordinator.identity)
    }
}

struct PDFDocumentView: View {
    @Bindable var preview: PDFDocumentPreview
    let host: PDFPaneHost
    let isFocused: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void
    let onOpenLink: (URL) -> Void
    let onOpenExternal: () -> Void
    var allowsExternalLinks = true
    @State private var presentationID = UUID()

    var body: some View {
        PDFNativeMount(host: host, preview: preview, identity: presentationID,
                       canFocus: canFocus, onFocused: onFocused, allowsExternalLinks: allowsExternalLinks) { url in
            guard canFocus() else { return }
            onFocused()
            onOpenLink(url)
        }
            .linkHoverStatus()
            .overlay {
                if let error = preview.error {
                    ContentUnavailableView {
                        Label(error, systemImage: "doc")
                    } actions: {
                        Button(String(localized: "Open in Another Application", table: "Editor"), action: onOpenExternal)
                    }
                } else if preview.pageCount == 0 {
                    ProgressView()
                }
            }
            .overlay(alignment: .bottom) {
                if preview.pageCount > 0 { controls.padding(8) }
            }
            .overlay(alignment: .topTrailing) {
                if preview.showsFind {
                    FindWidget(query: $preview.query, count: preview.findCount,
                               hasMatches: !preview.matches.isEmpty,
                               noResults: !preview.query.isEmpty && !preview.isSearching && preview.matches.isEmpty,
                               focusRequest: preview.focusRequest,
                               canFocus: { canFocus() && preview.view?.window?.isKeyWindow == true },
                               onFocused: onFocused, navigate: preview.navigateMatch, dismiss: preview.dismissFind,
                               restoreFocus: {
                        if canFocus(), let view = preview.view { view.window?.makeFirstResponder(view) }
                    }, options: { EmptyView() }, replacement: { _, _ in EmptyView() })
                }
            }
            .onChange(of: isFocused) { _, active in
                if !active { preview.deactivate(presentationID) }
            }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button { preview.stepPage(false) } label: {
                Label(String(localized: "Previous Page", table: "Editor"), systemImage: "chevron.up")
            }
            .disabled(preview.page <= 1)
            .accessibilityIdentifier("bailey.pdf.previousPage")
            Text(verbatim: "\(preview.page) / \(preview.pageCount)")
                .monospacedDigit()
                .accessibilityIdentifier("bailey.pdf.page")
            Button { preview.stepPage(true) } label: {
                Label(String(localized: "Next Page", table: "Editor"), systemImage: "chevron.down")
            }
            .disabled(preview.page >= preview.pageCount)
            .accessibilityIdentifier("bailey.pdf.nextPage")
            Button { preview.zoom(.decrease) } label: {
                Label(String(localized: "Zoom Out", table: "Editor"), systemImage: "minus.magnifyingglass")
            }
            .disabled(!preview.canZoomOut)
            .accessibilityIdentifier("bailey.pdf.zoomOut")
            Button { preview.zoom(.reset) } label: {
                Label(String(localized: "Fit Width", table: "Editor"), systemImage: "arrow.left.and.right")
            }
            .accessibilityIdentifier("bailey.pdf.fitWidth")
            Button { preview.zoom(.increase) } label: {
                Label(String(localized: "Zoom In", table: "Editor"), systemImage: "plus.magnifyingglass")
            }
            .disabled(!preview.canZoomIn)
            .accessibilityIdentifier("bailey.pdf.zoomIn")
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
        .padding(7)
        .workspaceFloatingSurface()
    }
}

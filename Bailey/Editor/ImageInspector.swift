import Accessibility
import AppKit
import SwiftUI

struct ImageInspector: View {
    let image: RasterPreview
    var loadOriginal: (() async throws -> RasterDetail)? = nil
    var showsCloseButton = false
    var playback: GIFPlayback? = nil
    var loadAnimation: (() async throws -> GIFPlayback.Frames)? = nil
    var resourceRevision = ""
    var annotationFile: FileTab? = nil
    var presentationWindow: () -> NSWindow? = { nil }
    var onFocused: () -> Void = {}
    var viewportPosition: PreviewScrollView.Position? = nil
    var onViewportPositionChange: ((PreviewScrollView.Position?) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityPlayAnimatedImages) private var automaticallyPlays
    @State private var detailUnavailable = false

    private struct AnimationDemand: Hashable {
        let revision: String
        let playing: Bool
    }

    var body: some View {
        let paused = playback?.isPaused(automaticallyPlays: automaticallyPlays)
        let demand = AnimationDemand(revision: resourceRevision,
                                     playing: active && paused == false && loadAnimation != nil)
        Group {
            if let file = annotationFile, let document = file.imageAnnotations, loadAnimation == nil {
                SwiftUIImageAnnotationCanvas(image: image, file: file, document: document, revision: resourceRevision,
                                             loadOriginal: loadOriginal, window: presentationWindow, onFocused: onFocused,
                                             viewportPosition: viewportPosition,
                                             onViewportPositionChange: onViewportPositionChange)
            } else {
                RasterViewport(image: image, loadOriginal: loadOriginal, animationFrame: playback?.image,
                               paused: loadAnimation == nil ? nil : paused, toggleAnimation: playback.map { playback in
                    { playback.togglePause(automaticallyPlays: automaticallyPlays) }
                }, resourceRevision: resourceRevision, viewportPosition: viewportPosition,
                               onViewportPositionChange: onViewportPositionChange, file: annotationFile,
                               onFocused: onFocused, onDetailFailure: { detailUnavailable = $0 })
                    .task(id: demand) {
                        guard demand.playing, let playback, let loadAnimation else { return }
                        await playback.play(automaticallyPlays: automaticallyPlays, load: loadAnimation)
                    }
                    .overlay(alignment: .bottom) {
                        if detailUnavailable || playback?.failed == true {
                            Label(playback?.failed == true
                                  ? String(localized: "Could not play this GIF.", table: "Editor")
                                  : String(localized: "Could not load original image pixels.", table: "Editor"),
                                  systemImage: "exclamationmark.triangle")
                                .padding(8).workspaceFloatingSurface().padding(8)
                        }
                    }
            }
        }
        .overlay(alignment: .topTrailing) {
            if showsCloseButton {
                Button(String(localized: "Done", table: "Editor")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("bailey.image.close")
                    .padding(12)
            }
        }
        .previewAppearance(.image)
    }
}

private struct RasterViewport: NSViewRepresentable {
    @Environment(\.previewKeepsLight) private var keepLight
    let image: RasterPreview
    let loadOriginal: (() async throws -> RasterDetail)?
    let animationFrame: CGImage?
    let paused: Bool?
    let toggleAnimation: (() -> Void)?
    let resourceRevision: String
    let viewportPosition: PreviewScrollView.Position?
    let onViewportPositionChange: ((PreviewScrollView.Position?) -> Void)?
    let file: FileTab?
    let onFocused: () -> Void
    let onDetailFailure: (Bool) -> Void

    func makeNSView(context: Context) -> RasterScrollView { RasterScrollView(frame: .zero) }

    func updateNSView(_ scroll: RasterScrollView, context: Context) {
        scroll.applyPreviewAppearance(keepLight: keepLight)
        scroll.update(image, loadOriginal: loadOriginal, animationFrame: animationFrame,
                      paused: paused, toggleAnimation: toggleAnimation,
                      resourceRevision: resourceRevision, viewportPosition: viewportPosition,
                      onViewportPositionChange: onViewportPositionChange,
                      file: file, onFocused: onFocused, onDetailFailure: onDetailFailure)
    }

    static func dismantleNSView(_ scroll: RasterScrollView, coordinator: ()) { scroll.retire() }
}

class PreviewScrollView: NSScrollView {
    struct Position: Equatable {
        let pixelScale: CGFloat
        let center: CGPoint
    }

    private var fitting = true
    private var positionToRestore: Position?
    private var viewportSize = CGSize.zero
    private var backingScale: CGFloat = 1
    var onViewportPositionChange: ((Position?) -> Void)?
    private var dragPoint: CGPoint?
    private var dragOrigin: CGPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView = CenteredPreviewClipView()
        drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        allowsMagnification = true
        let menu = NSMenu()
        let actions: [(String, Selector)] = [
            (String(localized: "Fit", table: "Editor"), #selector(fit)),
            ("100%", #selector(actualSize)),
            (String(localized: "Zoom in", table: "Editor"), #selector(zoomIn)),
            (String(localized: "Zoom out", table: "Editor"), #selector(zoomOut)),
        ]
        for (title, action) in actions {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        self.menu = menu
    }

    func applyPreviewAppearance(keepLight: Bool) {
        PreviewAppearance.apply(to: self, keepLight: keepLight)
        if drawsBackground != keepLight {
            backgroundColor = keepLight ? .white : .clear
            drawsBackground = keepLight
        }
    }

    override func accessibilityLabel() -> String? {
        let label = isScalableVector
            ? String(localized: "SVG preview", table: "Editor")
            : String(localized: "Image preview", table: "Editor")
        return String(localized: "\(label), \(accessibilityZoomDescription)", table: "Editor")
    }

    override func accessibilityValue() -> Any? { accessibilityZoomDescription }

    private var accessibilityZoomDescription: String {
        fitting ? String(localized: "Fit", table: "Editor")
            : Double(pixelScale).formatted(.percent.precision(.fractionLength(0)))
    }

    private func notifyAccessibilityZoomChange(from previous: String) {
        guard window != nil, accessibilityZoomDescription != previous else { return }
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        menu?.items.compactMap { item in
            guard item.target === self, item.action != nil else { return nil }
            let title = item.title
            return NSAccessibilityCustomAction(name: title) { [weak self, weak item] in
                guard let self, let item, item.menu === self.menu, item.title == title,
                      let action = item.action else { return false }
                let previousZoom = self.accessibilityZoomDescription
                let handled = NSApp.sendAction(action, to: self, from: item)
                let zoom = self.accessibilityZoomDescription
                if handled, zoom != previousZoom {
                    // VoiceOver does not speak value changes on an AXScrollArea.
                    var announcement = AttributedString(zoom)
                    announcement.accessibilitySpeechAnnouncementPriority = .high
                    AccessibilityNotification.Announcement(announcement).post()
                }
                return handled
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var isScalableVector: Bool { false }
    var pixelScale: CGFloat { magnification * backingScale }
    fileprivate var hasViewportLayout: Bool { viewportSize != .zero }
    private var minimumManualMagnification: CGFloat { 0.1 / backingScale }

    fileprivate var isPanning: Bool { dragPoint != nil }

    func canvasCursor(modifiers: NSEvent.ModifierFlags) -> NSCursor {
        guard !fitting, let document = documentView else { return .arrow }
        let overflow = max(document.frame.width - contentView.bounds.width,
                           document.frame.height - contentView.bounds.height)
        // Fit and manual magnification can differ by a floating-point fraction of a backing pixel.
        guard overflow * pixelScale > 0.5 else { return .arrow }
        return isPanning ? .closedHand : .openHand
    }

    fileprivate func invalidateCanvasCursor() {
        if let documentView { window?.invalidateCursorRects(for: documentView) }
    }

    fileprivate func updateCanvasCursor(with event: NSEvent) {
        let cursor = canvasCursor(modifiers: event.modifierFlags)
        if isPanning, cursor == .closedHand {
            cursor.set()
            return
        }
        guard let document = documentView,
              document.visibleRect.contains(document.convert(event.locationInWindow, from: nil)) else { return }
        cursor.set()
    }

    override func flagsChanged(with event: NSEvent) {
        super.flagsChanged(with: event)
        invalidateCanvasCursor()
    }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { true }

    override func layout() {
        super.layout()
        updateViewport()
        restorePositionWhenReady()
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if window != nil { onViewportPositionChange?(position) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateViewport()
    }

    private func updateViewport() {
        let size = contentView.frame.size
        let scale = window?.backingScaleFactor ?? 1
        guard size.width > 0, size.height > 0,
              size != viewportSize || scale != backingScale else { return }
        let oldPixelScale = pixelScale
        viewportSize = size
        backingScale = scale
        if fitting {
            fit()
        } else {
            minMagnification = minimumManualMagnification
            updateMaximumMagnification(preserving: oldPixelScale)
            if pixelScale != oldPixelScale { setZoom(oldPixelScale, at: center) }
        }
    }

    private var center: CGPoint {
        CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    var position: Position? {
        positionToRestore ?? (fitting ? nil : Position(pixelScale: pixelScale, center: center))
    }

    func restorePosition(_ saved: Position?) {
        positionToRestore = saved
        if saved == nil {
            fit()
        } else {
            restorePositionWhenReady()
        }
    }

    private func restorePositionWhenReady() {
        guard let saved = positionToRestore, window != nil, viewportSize != .zero else { return }
        updateMaximumMagnification(preserving: saved.pixelScale)
        setZoom(saved.pixelScale, at: center)
        let bounds = contentView.bounds
        positionToRestore = nil
        scroll(to: CGPoint(x: saved.center.x - bounds.width / 2, y: saved.center.y - bounds.height / 2))
    }

    private var fitMagnification: CGFloat? {
        guard let size = documentView?.frame.size, size.width > 0, size.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        let scale = min(viewportSize.width / size.width, viewportSize.height / size.height)
        return isScalableVector ? scale : min(1 / backingScale, scale)
    }

    private func updateMaximumMagnification(preserving pixelScale: CGFloat = 0) {
        // Vector documents are not constrained by their intrinsic pixel size.
        // Very small SVGs still need room to zoom beyond their fitted scale.
        maxMagnification = isScalableVector
            ? max(64 / backingScale, (fitMagnification ?? 0) * 4, pixelScale / backingScale)
            : 4 / backingScale
    }

    @objc func fit() {
        let previous = accessibilityZoomDescription
        defer { notifyAccessibilityZoomChange(from: previous) }
        fitting = true
        guard let size = documentView?.frame.size, let scale = fitMagnification else { return }
        updateMaximumMagnification()
        minMagnification = min(minimumManualMagnification, scale)
        magnification = scale
        let bounds = contentView.bounds
        scroll(to: CGPoint(x: (size.width - bounds.width) / 2, y: (size.height - bounds.height) / 2))
    }

    @objc func actualSize() { setZoom(1, at: center) }
    @objc func zoomIn() { setZoom(pixelScale * 1.25, at: center) }
    @objc func zoomOut() {
        guard magnification > minimumManualMagnification else { return }
        setZoom(pixelScale / 1.25, at: center)
    }

    func setZoom(_ scale: CGFloat, at anchor: CGPoint) {
        let previous = accessibilityZoomDescription
        defer { notifyAccessibilityZoomChange(from: previous) }
        fitting = false
        minMagnification = minimumManualMagnification
        setMagnification(scale / backingScale, centeredAt: anchor)
    }

    override func magnify(with event: NSEvent) {
        let previous = accessibilityZoomDescription
        defer { notifyAccessibilityZoomChange(from: previous) }
        if fitting, magnification < minimumManualMagnification, event.magnification <= 0 { return }
        fitting = false
        minMagnification = minimumManualMagnification
        super.magnify(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let mouseWheelZoom = !event.hasPreciseScrollingDeltas
            && event.modifierFlags.intersection([.shift, .option, .control]).isEmpty
            && abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
        guard event.modifierFlags.contains(.command) || mouseWheelZoom else {
            super.scrollWheel(with: event)
            return
        }
        let delta = event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 70 : 8)
        guard delta > 0 || (delta < 0 && magnification > minimumManualMagnification) else { return }
        setZoom(pixelScale * exp(delta), at: contentView.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            if fitting {
                setZoom(1, at: contentView.convert(event.locationInWindow, from: nil))
            } else {
                fit()
            }
            return
        }
        dragPoint = event.locationInWindow
        dragOrigin = contentView.bounds.origin
        invalidateCanvasCursor()
        updateCanvasCursor(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragPoint, let dragOrigin else { return }
        scroll(to: CGPoint(
            x: dragOrigin.x - (event.locationInWindow.x - dragPoint.x) / magnification,
            y: dragOrigin.y - (event.locationInWindow.y - dragPoint.y) / magnification
        ))
        updateCanvasCursor(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        dragPoint = nil
        dragOrigin = nil
        invalidateCanvasCursor()
        updateCanvasCursor(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            dragPoint = nil
            dragOrigin = nil
        }
    }

    private func scroll(to origin: CGPoint) {
        let bounds = contentView.constrainBoundsRect(CGRect(origin: origin, size: contentView.bounds.size))
        contentView.scroll(to: bounds.origin)
        reflectScrolledClipView(contentView)
    }
}

private final class CenteredPreviewClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        guard let documentView else { return bounds }
        let frame = documentView.frame
        if bounds.width > frame.width { bounds.origin.x = frame.midX - bounds.width / 2 }
        if bounds.height > frame.height { bounds.origin.y = frame.midY - bounds.height / 2 }
        return bounds
    }
}

final class RasterScrollView: PreviewScrollView {
    private let detailPresentation: RasterDetailPresentation
    private let canvas = RasterPreviewCanvas()
    private var thumbnail: CGImage?
    private var loadOriginal: (() async throws -> RasterDetail)?
    private var onDetailFailure: ((Bool) -> Void)?
    private var detailFailed = false
    private var resourceRevision = ""
    private var retired = false
    private var toggleAnimation: (() -> Void)?
    private lazy var animationMenuItem = NSMenuItem(title: "", action: #selector(togglePlayback), keyEquivalent: "")
    private weak var file: FileTab?
    private var onFocused: (() -> Void)?

    init(frame: NSRect, renderDetail: @escaping RasterDetailPresentation.Render = { try await $0.render($1) }) {
        detailPresentation = RasterDetailPresentation(render: renderDetail)
        super.init(frame: frame)
        documentView = canvas
        detailPresentation.onChanged = { [weak self] in self?.detailPresentationDidChange() }
        setAccessibilityIdentifier("bailey.image.inspector")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(_ image: RasterPreview, loadOriginal: (() async throws -> RasterDetail)?,
                animationFrame: CGImage?, paused: Bool?, toggleAnimation: (() -> Void)?,
                resourceRevision: String, viewportPosition: Position?, onViewportPositionChange: ((Position?) -> Void)?,
                file: FileTab?, onFocused: @escaping () -> Void, onDetailFailure: @escaping (Bool) -> Void) {
        guard !retired, file?.mountRasterViewport(self, request: resourceRevision) != false else { return }
        self.loadOriginal = loadOriginal
        self.onDetailFailure = onDetailFailure
        self.toggleAnimation = toggleAnimation
        self.onFocused = onFocused
        if self.file?.graphicViewport === self, self.file !== file { self.file?.graphicViewport = nil }
        self.file = file
        let changedResource = self.resourceRevision != resourceRevision
        self.resourceRevision = resourceRevision
        if thumbnail !== image.poster {
            self.onViewportPositionChange = nil
            detailPresentation.reset()
            thumbnail = image.poster
            canvas.image = image.poster
            let bounds = CGRect(origin: .zero, size: image.pixelSize)
            canvas.imageBounds = bounds
            if canvas.bounds != bounds, !bounds.isEmpty {
                canvas.setFrameSize(bounds.size)
                canvas.setBoundsOrigin(bounds.origin)
                fit()
            }
            restorePosition(viewportPosition)
        } else if changedResource {
            detailPresentation.reset()
        }
        self.onViewportPositionChange = onViewportPositionChange
        if let paused {
            let frame = animationFrame ?? image.poster
            if canvas.image !== frame { canvas.image = frame }
            animationMenuItem.title = paused ? String(localized: "Resume Animation", table: "Editor")
                : String(localized: "Pause Animation", table: "Editor")
            if animationMenuItem.menu == nil {
                animationMenuItem.target = self
                menu?.addItem(animationMenuItem)
            }
        } else {
            animationMenuItem.menu?.removeItem(animationMenuItem)
        }
        updateDetailDemand()
    }

    override func mouseDown(with event: NSEvent) {
        onFocused?()
        super.mouseDown(with: event)
    }

    @objc private func togglePlayback() { toggleAnimation?() }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        updateDetailDemand()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            detailPresentation.reset()
            if canvas.image !== thumbnail { canvas.image = thumbnail }
        } else {
            updateDetailDemand()
        }
    }

    func retire() {
        guard !retired else { return }
        retired = true
        thumbnail = nil
        loadOriginal = nil
        onDetailFailure = nil
        toggleAnimation = nil
        onViewportPositionChange = nil
        animationMenuItem.menu?.removeItem(animationMenuItem)
        if file?.graphicViewport === self { file?.graphicViewport = nil }
        file = nil
        onFocused = nil
        detailPresentation.reset()
        canvas.image = nil
        invalidateCanvasCursor()
    }

    private func updateDetailDemand() {
        let size = canvas.imageBounds.size
        guard window != nil, hasViewportLayout, let thumbnail,
              size.width * pixelScale > CGFloat(thumbnail.width)
                || size.height * pixelScale > CGFloat(thumbnail.height) else {
            detailPresentation.reset()
            return
        }
        let revision = resourceRevision
        detailPresentation.update(revision: revision, visible: documentVisibleRect.intersection(canvas.bounds),
                                  extent: canvas.bounds, load: loadOriginal) { [weak self] in
            guard let self, !retired else { return false }
            return (file?.fileContentRevision ?? resourceRevision) == revision
        }
    }

    private func detailPresentationDidChange() {
        let patch = detailPresentation.patch
        if patch?.image !== canvas.patch?.image || patch?.rect != canvas.patch?.rect { canvas.patch = patch }
        let failed = detailPresentation.failed
        guard detailFailed != failed else { return }
        detailFailed = failed
        // A native viewport can reset in the middle of a SwiftUI update.
        Task { [weak self] in
            guard let self else { return }
            self.onDetailFailure?(self.detailFailed)
        }
    }
}

class PreviewCanvasView: NSView {
    private var pointerTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard pointerTracking == nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [
            .activeInKeyWindow, .inVisibleRect, .mouseMoved, .cursorUpdate
        ], owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let scroll = enclosingScrollView as? PreviewScrollView else { return }
        addCursorRect(visibleRect, cursor: scroll.canvasCursor(modifiers: NSEvent.modifierFlags))
    }

    override func cursorUpdate(with event: NSEvent) {
        (enclosingScrollView as? PreviewScrollView)?.updateCanvasCursor(with: event)
    }

    override func mouseMoved(with event: NSEvent) { cursorUpdate(with: event) }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func menu(for event: NSEvent) -> NSMenu? {
        enclosingScrollView?.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) { enclosingScrollView?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { enclosingScrollView?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { enclosingScrollView?.mouseUp(with: event) }
}

private final class RasterPreviewCanvas: PreviewCanvasView {
    var imageBounds: CGRect = .zero
    var image: CGImage? { didSet { needsDisplay = true } }
    var patch: RasterDetail.Patch? {
        didSet {
            if let oldValue { setNeedsDisplay(oldValue.rect) }
            if let patch { setNeedsDisplay(patch.rect) }
        }
    }
    private let checker = NSColor(patternImage: NSImage(size: CGSize(width: 16, height: 16), flipped: false) { rect in
        NSColor.windowBackgroundColor.setFill()
        rect.fill()
        NSColor.quaternaryLabelColor.setFill()
        CGRect(x: 0, y: 0, width: 8, height: 8).fill()
        CGRect(x: 8, y: 8, width: 8, height: 8).fill()
        return true
    })

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        checker.setFill()
        dirtyRect.fill()
        ImageAnnotationCanvasFrame(poster: .init(image: image, rect: imageBounds), detail: patch)
            .draw(in: context, clippedTo: bounds, dirty: dirtyRect,
                  magnification: enclosingScrollView?.magnification ?? 1, accent: NSColor.controlAccentColor.cgColor)
    }
}

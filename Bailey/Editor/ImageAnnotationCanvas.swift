import Accessibility
import AppKit
import SwiftUI

@MainActor @Observable
final class ImageAnnotationViewport {
    let interactions = ImageAnnotationInteraction()
    let output: ImageAnnotationOutput
    let details: RasterDetailPresentation
    let composition = ImageAnnotationComposition()
    private weak var file: FileTab?
    private weak var window: NSWindow?
    private(set) var mountedRevision: String?
    var installed: Bool { mountedRevision != nil }
    struct ScrollMeasurement: Equatable {
        let offset: CGPoint
        let contentSize: CGSize
    }

    private var observedOffset = CGPoint.zero
    @ObservationIgnored private var measuredContentSize = CGSize.zero
    @ObservationIgnored private var deliverScroll: ((CGPoint) -> Void)?
    @ObservationIgnored private var scrollDelivery: Task<Void, Never>?
    private var extent = CGRect.zero
    private var geometry = CGSize.zero
    private var displayScale: CGFloat = 1
    private var zoom: ImageAnnotationViewportLayout.Zoom = .fit
    private enum ScrollTarget {
        case offset(CGPoint)
        case anchor(source: CGPoint, viewport: CGPoint?)
    }
    @ObservationIgnored private var scrollTarget: ScrollTarget?

    init(output: ImageAnnotationOutput = .init(), details: RasterDetailPresentation = .init()) {
        self.output = output
        self.details = details
    }

    var layout: ImageAnnotationViewportLayout {
        .init(extent: extent, viewport: geometry, displayScale: displayScale,
              zoom: zoom, observedOffset: observedOffset)
    }

    var hasLayout: Bool { !extent.isEmpty && geometry.width > 0 && geometry.height > 0 }
    var isFitting: Bool { zoom == .fit }

    func install(file: FileTab, revision: String, window: NSWindow?) {
        if installed, self.file === file {
            self.window = window
            guard mountedRevision != revision else { return }
            guard file.mountAnnotationViewport(self, request: revision) else { retire(); return }
            // A rename changes the file request, not the accepted pixels or this
            // view's layout. A new pixel revision mounts a separate SwiftUI view.
            interactions.cancel()
            output.cancel()
            details.reset()
            composition.reset()
            mountedRevision = revision
            return
        }
        if installed { retire() }
        guard file.mountAnnotationViewport(self, request: revision) else { return }
        self.file = file
        self.window = window
        mountedRevision = revision
    }

    func canControl(in window: NSWindow) -> Bool {
        guard let mountedRevision else { return false }
        return hasLayout && self.window === window && file?.fileContentRevision == mountedRevision
    }

    func retire() {
        if file?.annotationViewport === self { file?.annotationViewport = nil }
        file = nil
        window = nil
        mountedRevision = nil
        interactions.cancel()
        output.cancel()
        details.reset()
        composition.reset()
        scrollTarget = nil
        scrollDelivery?.cancel()
        scrollDelivery = nil
        deliverScroll = nil
        zoom = .fit
        extent = .zero
        geometry = .zero
        measuredContentSize = .zero
        observedOffset = .zero
    }

    func reshape(extent: CGRect, viewport: CGSize, displayScale: CGFloat,
                 restored: PreviewScrollView.Position?) {
        guard !extent.isEmpty, viewport.width > 0, viewport.height > 0, displayScale > 0 else { return }
        guard self.extent != extent || geometry != viewport || self.displayScale != displayScale else { return }
        let previous = hasLayout ? layout.imagePoint(for: layout.viewportCenter) : restored?.center
        if !hasLayout, let restored { zoom = .pixels(restored.pixelScale) }
        self.extent = extent
        geometry = viewport
        self.displayScale = displayScale
        if scrollTarget == nil, let previous, !isFitting { scrollTarget = .anchor(source: previous, viewport: nil) }
        // Resizing changes the mapping of a pending command, but must not replace it.
        scrollDelivery?.cancel()
        scrollDelivery = nil
        applyScrollWhenMeasured()
    }

    func connectScroll(_ delivery: @escaping (CGPoint) -> Void) {
        deliverScroll = delivery
        applyScrollWhenMeasured()
    }

    func observe(_ measurement: ScrollMeasurement) {
        if observedOffset != measurement.offset { observedOffset = measurement.offset }
        measuredContentSize = measurement.contentSize
        applyScrollWhenMeasured()
    }

    var storedPosition: PreviewScrollView.Position? {
        guard hasLayout, !isFitting else { return nil }
        return .init(pixelScale: layout.pixelScale, center: layout.imagePoint(for: layout.viewportCenter))
    }

    func zoom(_ action: ContentZoomAction) {
        guard hasLayout else { return }
        switch action {
        case .increase: setZoom(.pixels(layout.pixelScale * 1.25), at: layout.viewportCenter)
        case .decrease: setZoom(.pixels(layout.pixelScale / 1.25), at: layout.viewportCenter)
        case .reset: setZoom(.fit, at: layout.viewportCenter)
        }
    }

    func setZoom(_ zoom: ImageAnnotationViewportLayout.Zoom, at anchor: CGPoint, sourcePoint: CGPoint? = nil) {
        guard hasLayout else { return }
        let previous = layout
        let center = sourcePoint ?? previous.imagePoint(for: anchor)
        self.zoom = zoom
        scheduleScroll(zoom == .fit ? .offset(.zero) : .anchor(source: center, viewport: anchor))
    }

    func pan(to offset: CGPoint) {
        if hasLayout { scheduleScroll(.offset(offset)) }
    }

    private func scheduleScroll(_ target: ScrollTarget) {
        scrollDelivery?.cancel()
        scrollDelivery = nil
        scrollTarget = target
        applyScrollWhenMeasured()
    }

    private var hasMeasuredContent: Bool {
        abs(measuredContentSize.width - layout.contentSize.width) < 0.5 &&
        abs(measuredContentSize.height - layout.contentSize.height) < 0.5
    }

    private func applyScrollWhenMeasured() {
        guard installed, scrollTarget != nil, deliverScroll != nil, scrollDelivery == nil, hasMeasuredContent else { return }
        // Don't write the native binding back while SwiftUI is processing a geometry notification.
        scrollDelivery = Task { [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            scrollDelivery = nil
            guard installed, hasMeasuredContent, let target = scrollTarget, let deliverScroll else { return }
            scrollTarget = nil
            let layout = self.layout
            let offset: CGPoint = switch target {
            case .offset(let point): layout.clampedScrollOffset(point)
            case .anchor(let source, let point): layout.scrollOffset(placing: source, at: point ?? layout.viewportCenter)
            }
            guard hypot(offset.x - observedOffset.x, offset.y - observedOffset.y) > 0.01 else { return }
            deliverScroll(offset)
        }
    }
}

/// A SwiftUI viewport owns dimensions in points, while tools and raster sampling use original pixels.
/// Image points are bottom-left; SwiftUI viewport points are top-left.
nonisolated struct ImageAnnotationViewportLayout: Equatable {
    enum Zoom: Equatable {
        case fit
        case pixels(CGFloat)

        static let manualRange: ClosedRange<CGFloat> = 0.1...4
    }

    let extent: CGRect
    let viewport: CGSize
    let displayScale: CGFloat
    let zoom: Zoom
    let contentOffset: CGPoint

    init(extent: CGRect, viewport: CGSize, displayScale: CGFloat, zoom: Zoom,
         observedOffset: CGPoint = .zero) {
        self.extent = extent
        self.viewport = viewport
        self.displayScale = displayScale
        self.zoom = zoom
        // Track the actual pixels SwiftUI presents during native rubber-banding.
        contentOffset = observedOffset
    }

    var pixelScale: CGFloat {
        switch zoom {
        case .fit:
            let scale = min(max(1, viewport.width) / extent.width, max(1, viewport.height) / extent.height)
            return min(1, scale * displayScale)
        case .pixels(let zoom):
            return min(Zoom.manualRange.upperBound, max(Zoom.manualRange.lowerBound, zoom))
        }
    }

    var magnification: CGFloat { pixelScale / displayScale }

    var contentSize: CGSize {
        CGSize(width: max(viewport.width, extent.width * magnification),
               height: max(viewport.height, extent.height * magnification))
    }

    var viewportCenter: CGPoint { CGPoint(x: viewport.width / 2, y: viewport.height / 2) }

    private var contentImageOrigin: CGPoint {
        let size = contentSize
        return CGPoint(x: (size.width - extent.width * magnification) / 2,
                       y: (size.height - extent.height * magnification) / 2)
    }

    var viewportImageFrame: CGRect {
        let origin = contentImageOrigin
        return CGRect(x: origin.x - contentOffset.x, y: origin.y - contentOffset.y,
                      width: extent.width * magnification, height: extent.height * magnification)
    }

    var visibleContentRect: CGRect {
        let bottomLeft = imagePoint(for: CGPoint(x: 0, y: viewport.height))
        let topRight = imagePoint(for: CGPoint(x: viewport.width, y: 0))
        return CGRect(x: bottomLeft.x, y: bottomLeft.y,
                      width: topRight.x - bottomLeft.x, height: topRight.y - bottomLeft.y).intersection(extent)
    }

    func imagePoint(for location: CGPoint) -> CGPoint {
        let frame = viewportImageFrame
        return CGPoint(x: extent.minX + (location.x - frame.minX) / magnification,
                       y: extent.maxY - (location.y - frame.minY) / magnification)
    }

    func viewportPoint(for point: CGPoint) -> CGPoint {
        let frame = viewportImageFrame
        return CGPoint(x: frame.minX + (point.x - extent.minX) * magnification,
                       y: frame.minY + (extent.maxY - point.y) * magnification)
    }

    func clampedScrollOffset(_ offset: CGPoint) -> CGPoint {
        let size = contentSize
        return CGPoint(x: min(max(0, offset.x), size.width - viewport.width),
                       y: min(max(0, offset.y), size.height - viewport.height))
    }

    func scrollOffset(placing point: CGPoint, at anchor: CGPoint) -> CGPoint {
        let origin = contentImageOrigin
        return clampedScrollOffset(CGPoint(
            x: origin.x + (point.x - extent.minX) * magnification - anchor.x,
            y: origin.y + (extent.maxY - point.y) * magnification - anchor.y
        ))
    }

    var hasScrollablePixels: Bool {
        let size = contentSize
        return max(size.width - viewport.width, size.height - viewport.height) * displayScale > 0.5
    }
}

struct SwiftUIImageAnnotationCanvas: View {
    let image: RasterPreview
    let file: FileTab
    let document: ImageAnnotationDocument
    let revision: String
    let loadOriginal: (() async throws -> RasterDetail)?
    let window: () -> NSWindow?
    let onFocused: () -> Void
    let viewportPosition: PreviewScrollView.Position?
    let onViewportPositionChange: ((PreviewScrollView.Position?) -> Void)?

    @Environment(\.displayScale) private var displayScale
    @State private var viewport = ImageAnnotationViewport()
    @State private var scrollPosition = ScrollPosition()
    @FocusState private var canvasFocused: Bool
    @State private var modifiers = EventModifiers()
    @State private var hover: CGPoint?
    @State private var drag: Drag?
    @State private var pinch: Pinch?
    @State private var recognizedText: (file: UUID, pixels: UInt, targets: [CGRect])?
    private static let coordinateName = "Bailey annotation viewport"

    private enum Drag { case annotation, pan(CGPoint), textOutside, ignored }
    private struct Pinch { let scale: CGFloat; let anchor: CGPoint; let source: CGPoint }

    private struct Shape: Equatable {
        let extent: CGRect
        let size: CGSize
        let backingScale: CGFloat
        let installed: Bool
    }

    private struct TextRecognitionRequest: Equatable {
        let revision: String
        let needed: Bool
    }

    private struct RegionRequest: Equatable {
        let mountedRevision: String?
        let visible: CGRect
        let extent: CGRect
        let pixelScale: CGFloat
        let state: ImageAnnotationState
    }

    private var annotating: Bool { document.isEditing && file.canAnnotateImage }
    private var editable: Bool { annotating && document.canMutate && document.textEdit == nil }
    private var textTargets: [CGRect]? {
        guard let recognizedText, recognizedText.file == file.id, recognizedText.pixels == file.reloadRevision else { return nil }
        return recognizedText.targets
    }
    private var bounds: CGRect { document.cropDraft == nil ? document.canvasState.crop ?? document.imageBounds : document.imageBounds }

    var body: some View {
        VStack(spacing: 0) {
            if annotating {
                VStack(spacing: 0) {
                    ImageAnnotationToolbar(document: document, focusCanvas: focus, export: export)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                    Divider()
                }
                .background(.bar)
                .fixedSize(horizontal: false, vertical: true)
            }
            GeometryReader { proxy in
                let shape = Shape(extent: bounds, size: proxy.size, backingScale: displayScale, installed: viewport.installed)
                let layout = viewport.layout
                let request = RegionRequest(mountedRevision: viewport.mountedRevision,
                                            visible: viewport.hasLayout ? layout.visibleContentRect : .zero,
                                            extent: bounds, pixelScale: viewport.hasLayout ? layout.pixelScale : 1,
                                            state: visibleAnnotations)
                canvas(layout, size: proxy.size)
                    .onChange(of: shape, initial: true) { _, new in
                        viewport.reshape(extent: new.extent, viewport: new.size, displayScale: new.backingScale,
                                         restored: viewportPosition)
                    }
                    .onChange(of: request, initial: true) { _, new in updateRendering(new) }
                    .onChange(of: viewport.details.patch.map { ObjectIdentifier($0.image) }) { _, _ in
                        updateRendering(request)
                    }
                    .overlay { textEditor(layout, size: proxy.size) }
                    .overlay(alignment: .bottom) { displayError }
            }
        }
        .task(id: revision) {
            viewport.install(file: file, revision: revision, window: window())
            let binding = $scrollPosition
            viewport.connectScroll { point in
                var position = binding.wrappedValue
                position.scrollTo(point: point)
                binding.wrappedValue = position
            }
        }
        .onChange(of: viewport.storedPosition) { _, position in onViewportPositionChange?(position) }
        .task(id: TextRecognitionRequest(revision: revision, needed: annotating && document.tool == .highlight)) {
            guard annotating, document.tool == .highlight, textTargets == nil else { return }
            let pixels = file.reloadRevision
            let targets = try? await ImageAnnotationHighlightTargets.recognize(image.poster, size: document.size)
            guard !Task.isCancelled, file.fileContentRevision == revision, file.reloadRevision == pixels else { return }
            recognizedText = (file.id, pixels, targets ?? [])
        }
        .onDisappear { viewport.retire() }
        .onChange(of: annotating) { _, _ in viewport.interactions.cancel(); drag = nil }
        .imageAnnotationOutput(viewport.output)
    }

    private func canvas(_ layout: ImageAnnotationViewportLayout, size: CGSize) -> some View {
        let surface = scrollSurface(scrollContent(layout, size: size))
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: ImageAnnotationViewport.ScrollMeasurement.self, of: {
                .init(offset: $0.visibleRect.origin, contentSize: $0.contentSize)
            }) { _, new in viewport.observe(new) }
            .simultaneousGesture(pinchGesture)
            .coordinateSpace(.named(Self.coordinateName))
            .background(BackgroundStyle())
            .overlay { ImageAnnotationArtwork(frame: currentFrame, layout: layout).allowsHitTesting(false).accessibilityHidden(true) }
        return canvasKeyboard(surface)
            .accessibilityLabel(Text(verbatim: String(localized: "Image preview", table: "Editor")))
            .accessibilityValue(Text(verbatim: zoomAccessibilityValue))
            .accessibilityActions { imageActions(announceZoom: true) }
            .accessibilityIdentifier("bailey.image.inspector")
    }

    private func scrollContent(_ layout: ImageAnnotationViewportLayout, size: CGSize) -> some View {
        let contentSize = viewport.hasLayout ? layout.contentSize : size
        return Color(white: 0, opacity: 0)
            .frame(width: contentSize.width, height: contentSize.height)
            .contentShape(Rectangle())
            .contextMenu { imageActions(announceZoom: false) }
            .gesture(dragGesture)
            .simultaneousGesture(SpatialTapGesture(count: 2, coordinateSpace: .named(Self.coordinateName)).onEnded { value in
                guard editable, document.tool == .select else { return }
                viewport.interactions.editText(at: layout.imagePoint(for: value.location), document: document)
            })
            .onContinuousHover(coordinateSpace: .named(Self.coordinateName)) { phase in
                switch phase {
                case .active(let location): hover = location
                case .ended: hover = nil
                }
            }
            .pointerStyle(pointer(layout))
    }

    private func canvasKeyboard<Content: View>(_ surface: Content) -> some View {
        let undoAction: (() -> Void)?
        let redoAction: (() -> Void)?
        if canvasFocused, editable, document.undoManager.canUndo { undoAction = { self.undo() } }
        else { undoAction = nil }
        if canvasFocused, editable, document.undoManager.canRedo { redoAction = { self.redo() } }
        else { redoAction = nil }
        let deleteAction = canvasFocused && editable && document.selectsLayers && !document.selection.isEmpty
            ? document.removeSelection : nil
        return surface
            .focusable(true, interactions: .automatic)
            .focusEffectDisabled()
            .focused($canvasFocused)
            .onModifierKeysChanged(mask: [.command, .shift, .option, .control]) { _, new in modifiers = new }
            .onKeyPress(phases: [.down, .repeat]) { event in
                guard canvasFocused, editable else { return .ignored }
                return viewport.interactions.handleKey(event.key, modifiers: event.modifiers, document: document)
            }
            .onDeleteCommand(perform: deleteAction)
            .onCommand(Selector(("undo:")), perform: undoAction)
            .onCommand(Selector(("redo:")), perform: redoAction)
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture().onChanged { value in
            guard viewport.hasLayout, drag == nil else { return }
            if pinch == nil {
                let layout = viewport.layout
                pinch = .init(scale: layout.pixelScale, anchor: value.startLocation,
                              source: layout.imagePoint(for: value.startLocation))
            }
            if let pinch { viewport.setZoom(.pixels(pinch.scale * value.magnification), at: pinch.anchor, sourcePoint: pinch.source) }
        }.onEnded { _ in pinch = nil }
    }

    private func scrollSurface<Content: View>(_ content: Content) -> ScrollView<Content> {
        let initializer: (Axis.Set, () -> Content) -> ScrollView<Content> = ScrollView<Content>.init(_:content:)
        return initializer([.horizontal, .vertical]) { content }
    }

    private var visibleAnnotations: ImageAnnotationState {
        var state = document.canvasState
        if let id = document.textEdit?.id {
            state.layers.removeAll { $0.id == id }
        }
        return state
    }

    private var currentFrame: ImageAnnotationCanvasFrame {
        let state: ImageAnnotationState
        let crop: CGRect?
        switch viewport.interactions.draft {
        case .crop(let draft): state = visibleAnnotations; crop = draft
        case .marks(let draft): state = draft; crop = document.cropDraft
        case nil: state = visibleAnnotations; crop = document.cropDraft
        }
        return .init(poster: .init(image: image.poster, rect: document.imageBounds), detail: viewport.details.patch,
                     state: state, published: viewport.composition.frame, selection: document.canvasSelection,
                     editing: annotating, crop: crop)
    }

    private func updateRendering(_ request: RegionRequest) {
        guard request.mountedRevision == revision, file.fileContentRevision == revision else { return }
        let sourceRegion = request.visible.intersection(document.imageBounds)
        let needsDetail = document.size.width * request.pixelScale > CGFloat(image.poster.width) ||
            document.size.height * request.pixelScale > CGFloat(image.poster.height)
        viewport.details.update(revision: revision, visible: sourceRegion, extent: request.extent.intersection(document.imageBounds),
                                load: needsDetail ? loadOriginal : nil) { [weak file] in file?.fileContentRevision == revision }
        viewport.composition.update(revision: revision, state: request.state,
                                    poster: .init(image: image.poster, rect: document.imageBounds),
                                    detail: viewport.details.patch, original: viewport.details.source,
                                    visible: request.visible, bounds: request.extent, pixelScale: request.pixelScale)
    }

    @ViewBuilder private func textEditor(_ layout: ImageAnnotationViewportLayout, size: CGSize) -> some View {
        if let draft = document.textDraftLayout, file.canAnnotateImage, viewport.hasLayout {
            let origin = layout.viewportPoint(for: CGPoint(x: draft.rect.minX, y: draft.rect.maxY))
            let scale = layout.magnification
            let box = CGRect(x: origin.x, y: origin.y, width: draft.rect.width * scale, height: draft.rect.height * scale)
                .insetBy(dx: -3, dy: -3)
            let visible = box.intersection(layout.viewportImageFrame).intersection(CGRect(origin: .zero, size: size))
            if !visible.isEmpty {
                ImageAnnotationTextEntry(document: document, draft: draft, magnification: scale,
                                         finish: finishTextEditing, cancel: cancelTextEditing)
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX - visible.minX, y: box.midY - visible.minY)
                    .frame(width: visible.width, height: visible.height)
                    .clipped()
                    .contentShape(Rectangle())
                    .position(x: visible.midX, y: visible.midY)
            }
        }
    }

    private func finishTextEditing() {
        if document.textEdit?.text.isEmpty == true { document.cancelText() }
        else { document.commitText() }
        if document.textEdit == nil { focus() }
    }

    private func cancelTextEditing() {
        document.cancelText()
        focus()
    }

    @ViewBuilder private var displayError: some View {
        if let textError = document.textError {
            Text(textError).font(.caption).foregroundStyle(.red)
                .padding(8).background(.regularMaterial, in: .rect(cornerRadius: 8)).padding(8)
        } else if viewport.composition.failed || viewport.details.failed {
            Label(viewport.composition.failed
                  ? String(localized: "Could not render image annotations.", table: "Editor")
                  : String(localized: "Could not load original image pixels.", table: "Editor"),
                  systemImage: "exclamationmark.triangle")
                .padding(8).background(.regularMaterial, in: .rect(cornerRadius: 8)).padding(8)
        }
    }

    private var canOutput: Bool { file.canAnnotateImage && document.canMutate && document.textEdit == nil && document.cropDraft == nil }

    private var zoomAccessibilityValue: String {
        viewport.isFitting ? String(localized: "Fit", table: "Editor") :
            Double(viewport.layout.pixelScale).formatted(.percent.precision(.fractionLength(0)))
    }

    private func performZoom(announced: Bool, _ action: () -> Void) {
        let previous = zoomAccessibilityValue
        action()
        let updated = zoomAccessibilityValue
        if announced && updated != previous {
            var announcement = AttributedString(updated)
            announcement.accessibilitySpeechAnnouncementPriority = .high
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    @ViewBuilder private func imageActions(announceZoom: Bool) -> some View {
        Button(String(localized: "Fit", table: "Editor")) { performZoom(announced: announceZoom) { viewport.zoom(.reset) } }
        Button("100%") {
            performZoom(announced: announceZoom) { viewport.setZoom(.pixels(1), at: viewport.layout.viewportCenter) }
        }
        Button(String(localized: "Zoom in", table: "Editor")) {
            performZoom(announced: announceZoom) { viewport.zoom(.increase) }
        }
        Button(String(localized: "Zoom out", table: "Editor")) {
            performZoom(announced: announceZoom) { viewport.zoom(.decrease) }
        }
        if file.canAnnotateImage {
            Divider()
            Button(annotating ? String(localized: "Finish Annotations", table: "Editor") :
                                String(localized: "Annotate Image", table: "Editor")) {
                focus()
                if annotating { document.finish() } else { document.begin() }
            }.accessibilityIdentifier("toggleAnnotations")
            Button(String(localized: "Copy Annotated Image", table: "Editor")) { if canOutput { viewport.output.copy(file) } }
                .disabled(!canOutput).accessibilityIdentifier("copyAnnotations")
            Button(String(localized: "Export Annotated Image…", table: "Editor"), action: export)
                .disabled(!canOutput).accessibilityIdentifier("exportAnnotations")
        }
    }

    private func focus() {
        viewport.install(file: file, revision: revision, window: window())
        onFocused()
        canvasFocused = true
    }

    private func undo() { viewport.interactions.cancel(); document.undoManager.undo() }
    private func redo() { viewport.interactions.cancel(); document.undoManager.redo() }
    private func export() {
        guard canOutput, let window = window() else { return }
        viewport.output.chooseDestination(file, in: window)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.coordinateName)).onChanged { value in
            guard viewport.hasLayout else { return }
            if document.textEdit != nil {
                if drag == nil, modifiers.intersection([.control, .option]).isEmpty { drag = .textOutside }
                return
            }
            let layout = viewport.layout
            let modifiers = modifiers
            func press(_ location: CGPoint) -> ImageAnnotationInteraction.Press {
                .init(point: layout.imagePoint(for: location), modifiers: modifiers, magnification: layout.magnification)
            }
            if drag == nil {
                guard !modifiers.contains(.control) else { drag = .ignored; return }
                focus()
                if (!editable || modifiers.contains(.option)), layout.hasScrollablePixels {
                    drag = .pan(layout.contentOffset)
                } else if editable {
                    let start = viewport.interactions.begin(press(value.startLocation), in: bounds, document: document)
                    drag = start == .started ? .annotation : .ignored
                } else { drag = .ignored }
            }
            switch drag {
            case .annotation where value.location != value.startLocation:
                viewport.interactions.update(press(value.location), document: document, recognizedText: textTargets)
            case .pan(let offset):
                viewport.pan(to: CGPoint(x: offset.x - value.translation.width, y: offset.y - value.translation.height))
            default: break
            }
        }.onEnded { value in
            defer { drag = nil }
            if case .textOutside = drag {
                if hypot(value.translation.width, value.translation.height) <= 2 { finishTextEditing() }
                return
            }
            guard case .annotation = drag else { return }
            let layout = viewport.layout
            let press = ImageAnnotationInteraction.Press(point: layout.imagePoint(for: value.location),
                modifiers: modifiers, magnification: layout.magnification)
            let result = viewport.interactions.end(press, document: document, recognizedText: textTargets)
            if result == .inkLimit {
                viewport.output.report(String(localized: "Delete a stroke or export a copy before adding more ink.", table: "Editor"),
                                       title: String(localized: "Stroke limit reached", table: "Editor"))
            }
        }
    }

    private func pointer(_ layout: ImageAnnotationViewportLayout) -> PointerStyle? {
        let panning = switch drag { case .pan: true; default: false }
        let point = viewport.hasLayout ? hover.map(layout.imagePoint(for:)) : nil
        let cursor = viewport.interactions.cursor(at: point, magnification: layout.magnification,
            document: document, canAnnotate: file.canAnnotateImage, canPan: layout.hasScrollablePixels,
            isPanning: panning, modifiers: modifiers)
        return switch cursor {
        case .system: nil
        case .arrow: .default
        case .text: .horizontalText
        case .selection: .rectSelection
        case .grab: .grabIdle
        case .grabbing: .grabActive
        case .resize(let x, let y): resize(x: x, y: y)
        }
    }

    private func resize(x: Int, y: Int) -> PointerStyle {
        if y == 0 { return .columnResize }
        if x == 0 { return .rowResize }
        return .frameResize(position: y > 0 ? (x > 0 ? .topTrailing : .topLeading) :
                                              (x > 0 ? .bottomTrailing : .bottomLeading))
    }
}

private struct ImageAnnotationTextEntry: View {
    let document: ImageAnnotationDocument
    let draft: ImageAnnotationDocument.TextDraftLayout
    let magnification: CGFloat
    let finish: () -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool
    @State private var textSelection: (text: String, value: TextSelection)?
    @State private var shiftIsDown = false

    var body: some View {
        let inset = draft.style.inset(for: draft.fontSize)
        let outline = RoundedRectangle(cornerRadius: 3)
        TextField("", text: Binding(get: { document.textEdit?.text ?? "" },
                                    set: { document.textEdit?.text = $0 }),
                  selection: Binding(
                    get: { textSelection?.text == document.textEdit?.text ? textSelection?.value : nil },
                    set: { selection in
                        if let selection, let text = document.textEdit?.text { textSelection = (text, selection) }
                        else { textSelection = nil }
                    }
                  ), axis: .vertical)
            .textFieldStyle(.plain)
            .font(Font(ImageAnnotationDrawing.textFont(size: max(1, draft.fontSize * magnification), style: draft.style)))
            .foregroundStyle(foreground)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 3 + inset.width * magnification)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(background, in: outline)
            .overlay { outline.strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1).allowsHitTesting(false) }
            .focused($focused)
            .onModifierKeysChanged(mask: .shift) { _, modifiers in shiftIsDown = modifiers.contains(.shift) }
            .onSubmit(submit)
            .onExitCommand(perform: cancel)
            .defaultFocus($focused, true)
            .task {
                await Task.yield()
                if !Task.isCancelled, document.textEdit != nil { focused = true }
            }
            .disabled(!document.canMutate)
            .accessibilityLabel(String(localized: "Annotation Text", table: "Editor"))
            .accessibilityIdentifier("bailey.annotation.text.entry")
    }

    private func submit() {
        guard shiftIsDown else { finish(); return }
        guard var text = document.textEdit?.text else { return }
        func currentIndex(_ index: String.Index) -> String.Index? {
            if index == text.endIndex { return text.endIndex }
            return text.indices.first { $0 == index }
        }
        let range: Range<String.Index>
        if let textSelection, textSelection.text == text,
           case .selection(let selected) = textSelection.value.indices,
           let start = currentIndex(selected.lowerBound), let end = currentIndex(selected.upperBound), start <= end {
            range = start..<end
        } else {
            range = text.endIndex..<text.endIndex
        }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        text.replaceSubrange(range, with: "\n")
        let updated = text
        document.textEdit?.text = updated
        let caret = updated.index(updated.startIndex, offsetBy: offset + 1, limitedBy: updated.endIndex) ?? updated.endIndex
        // Let the native submit service finish updating the field before restoring its caret.
        Task { @MainActor in
            await Task.yield()
            guard document.textEdit?.text == updated else { return }
            textSelection = (updated, TextSelection(insertionPoint: caret))
        }
    }

    private var foreground: Color {
        switch draft.style {
        case .darkLabel: .white
        case .lightLabel: .black
        case .colorLabel: draft.color == .white || draft.color == .yellow ? .black : .white
        default: Color(cgColor: draft.color.cgColor)
        }
    }

    private var background: Color {
        switch draft.style {
        case .darkLabel: .black
        case .lightLabel: .white
        case .colorLabel: Color(cgColor: draft.color.cgColor)
        case .box, .monoBox, .roundedBox: draft.color == .white ? .black : .white
        default: .clear
        }
    }
}

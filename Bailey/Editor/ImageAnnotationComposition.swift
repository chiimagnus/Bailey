import CoreGraphics
import Foundation
import Observation
import SwiftUI

struct PublishedAnnotationFrame {
    let state: ImageAnnotationState
    let patch: RasterDetail.Patch
    let revision: String
    let poster: ObjectIdentifier

    func reusableLayerCount(in current: ImageAnnotationState) -> Int? {
        let count = state.layers.count
        guard count > 0, current.layers.count >= count, current.crop == state.crop,
              current.spotlightOpacity == state.spotlightOpacity,
              current.counterSettings == state.counterSettings else { return nil }
        if current.layers.count == count { return current.layers == state.layers ? count : nil }
        // The completed old composition can only stand in for unchanged lower layers.
        guard current.layers.starts(with: state.layers),
              !current.layers.dropFirst(count).contains(where: { $0.kind == .spotlight }) else { return nil }
        return count
    }
}

/// Caches the current resource’s bounded raster composition for the SwiftUI canvas.
@MainActor @Observable
final class ImageAnnotationComposition {
    typealias Render = @MainActor (
        ImageAnnotationState, RasterDetail.Patch, RasterDetail.Patch?, CGRect, CGFloat, RasterDetail?
    ) async throws -> RasterDetail.Patch

    private struct Demand: Equatable {
        let revision: String
        let state: ImageAnnotationState
        let poster: ObjectIdentifier
        let detail: ObjectIdentifier?
        let scale: CGFloat
        let region: CGRect
    }

    private let render: Render
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var demand: Demand?
    private(set) var frame: PublishedAnnotationFrame?
    private(set) var failed = false

    init(render: @escaping Render = { state, poster, detail, region, scale, original in
        try await ImageAnnotationDrawing.preview(state, poster: poster, detail: detail,
                                                 region: region, scale: scale, original: original)
    }) {
        self.render = render
    }

    func update(revision: String, state: ImageAnnotationState?, poster: RasterDetail.Patch?,
                detail: RasterDetail.Patch?, original: RasterDetail?, visible: CGRect, bounds: CGRect, pixelScale: CGFloat) {
        guard let state, !state.layers.isEmpty, let poster, !visible.isEmpty else { reset(); return }
        let region = visible.insetBy(dx: -visible.width / 4, dy: -visible.height / 4).integral.intersection(bounds)
        let next = Demand(revision: revision, state: state, poster: ObjectIdentifier(poster.image),
                          detail: detail.map { ObjectIdentifier($0.image) }, scale: min(pixelScale, 1), region: region)
        if let current = demand, current.revision == next.revision, current.state == state,
           current.poster == next.poster, current.detail == next.detail, current.scale == next.scale,
           current.region.contains(visible) { return }
        let compatibleSource = frame.map { $0.revision == next.revision && $0.poster == next.poster } == true
        reset(keepingFrame: compatibleSource)
        demand = next
        let render = render
        task = Task { [weak self] in
            do {
                let patch = try await render(state, poster, detail, region, next.scale, original)
                guard !Task.isCancelled, let self, self.demand == next else { return }
                self.task = nil
                self.frame = .init(state: state, patch: patch, revision: next.revision, poster: next.poster)
            } catch {
                guard !Task.isCancelled, let self, self.demand == next else { return }
                self.task = nil
                self.failed = true
            }
        }
    }

    func reset(keepingFrame: Bool = false) {
        task?.cancel()
        task = nil
        demand = nil
        if !keepingFrame, frame != nil { frame = nil }
        if failed { failed = false }
    }
}

struct ImageAnnotationCanvasFrame {
    let poster: RasterDetail.Patch
    var detail: RasterDetail.Patch?
    var state: ImageAnnotationState?
    var published: PublishedAnnotationFrame?
    var selection: Set<UUID> = []
    var editing = false
    var crop: CGRect?

    func draw(in context: CGContext, clippedTo bounds: CGRect, dirty: CGRect,
              magnification: CGFloat, accent: CGColor) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: bounds)
        context.interpolationQuality = .high
        let retained: (patch: RasterDetail.Patch, layers: Int)? = state.flatMap { state in
            published.flatMap { frame in frame.reusableLayerCount(in: state).map { (frame.patch, $0) } }
        }
        let dirty = context.boundingBoxOfClipPath.intersection(dirty)
        // Completed patches include source alpha: never draw the source again underneath them.
        if retained?.patch.rect.contains(dirty) != true {
            context.saveGState()
            if let retained, retained.patch.rect.intersects(bounds) {
                context.addRects([bounds, retained.patch.rect.intersection(bounds)])
                context.clip(using: .evenOdd)
            }
            if let detail {
                if !detail.rect.contains(bounds) {
                    context.saveGState()
                    if detail.rect.intersects(bounds) {
                        context.addRects([bounds, detail.rect.intersection(bounds)])
                        context.clip(using: .evenOdd)
                    }
                    context.draw(poster.image, in: poster.rect)
                    context.restoreGState()
                }
                context.draw(detail.image, in: detail.rect)
            } else {
                context.draw(poster.image, in: poster.rect)
            }
            if let state { ImageAnnotationDrawing.drawPending(state, bounds: poster.rect, in: context) }
            context.restoreGState()
        }
        if let state {
            if let retained, retained.patch.rect.intersects(dirty) {
                context.saveGState()
                context.clip(to: retained.patch.rect)
                context.draw(retained.patch.image, in: retained.patch.rect)
                if retained.layers < state.layers.count {
                    ImageAnnotationDrawing.drawPending(state, bounds: poster.rect, in: context, after: retained.layers)
                }
                context.restoreGState()
            }
            ImageAnnotationDrawing.drawGuides(state, selection: selection, editing: editing,
                                               magnification: magnification, accent: accent, in: context)
        }
        if let crop {
            ImageAnnotationDrawing.drawCrop(crop, in: poster.rect, magnification: magnification, context: context)
        }
    }
}

struct ImageAnnotationArtwork: View {
    let frame: ImageAnnotationCanvasFrame
    let layout: ImageAnnotationViewportLayout
    @Environment(\.self) private var environment

    var body: some View {
        let accent = Color.accentColor.resolve(in: environment).cgColor
        Canvas { graphics, _ in
            guard !layout.extent.isEmpty, !layout.visibleContentRect.isEmpty else { return }
            let checker = layout.viewportImageFrame.intersection(CGRect(origin: .zero, size: layout.viewport))
            var alternating = Path()
            let cell: CGFloat = 8
            for row in Int(floor(checker.minY / cell))..<Int(ceil(checker.maxY / cell)) {
                for column in Int(floor(checker.minX / cell))..<Int(ceil(checker.maxX / cell)) where (row + column).isMultiple(of: 2) {
                    let square = CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                    alternating.addRect(square.intersection(checker))
                }
            }
            graphics.fill(alternating, with: .color(Color.primary.opacity(0.12)))
            graphics.withCGContext { context in
                let origin = layout.viewportPoint(for: .zero)
                context.translateBy(x: origin.x, y: origin.y)
                context.scaleBy(x: layout.magnification, y: -layout.magnification)
                frame.draw(in: context, clippedTo: layout.extent, dirty: layout.visibleContentRect,
                           magnification: layout.magnification, accent: accent)
            }
        }
    }
}

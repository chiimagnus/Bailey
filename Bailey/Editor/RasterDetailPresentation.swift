import CoreGraphics
import Foundation
import Observation

/// Owns the decoded detail and the two physical task slots for one visible raster viewport.
@MainActor @Observable
final class RasterDetailPresentation {
    typealias Render = @MainActor (RasterDetail, CGRect) async throws -> RasterDetail.Patch

    private enum Result {
        case source(RasterDetail)
        case patch(RasterDetail.Patch)
    }

    private struct Demand {
        let revision: String
        let visible: CGRect
        let extent: CGRect
        let load: () async throws -> RasterDetail
        let isCurrent: () -> Bool
    }

    private struct Work {
        let region: CGRect? // A nil region is the viewport-independent image read.
        let revision: String
        let task: Task<Void, Never>
    }

    private let render: Render
    @ObservationIgnored private var work: [UUID: Work] = [:]
    @ObservationIgnored private var demand: Demand?
    @ObservationIgnored var onChanged: (() -> Void)?
    @ObservationIgnored private(set) var source: RasterDetail?
    private(set) var patch: RasterDetail.Patch?
    private(set) var failed = false

    init(render: @escaping Render = { try await $0.render($1) }) {
        self.render = render
    }

    func update(revision: String, visible: CGRect, extent: CGRect, load: (() async throws -> RasterDetail)?,
                isCurrent: @escaping () -> Bool) {
        guard let load, !visible.isEmpty, isCurrent() else { reset(); return }
        if let demand, demand.revision != revision { reset() }
        demand = .init(revision: revision, visible: visible, extent: extent, load: load, isCurrent: isCurrent)
        drive()
    }

    func reset() {
        demand = nil
        for item in work.values { item.task.cancel() }
        source = nil
        // Only actual pixel/error publication invalidates either viewport. In particular, the
        // ordinary GIF adapter can ask for an empty reset during every representable update.
        let changed = patch != nil || failed
        if patch != nil { patch = nil }
        if failed { failed = false }
        if changed { onChanged?() }
    }

    private func drive() {
        guard let demand, demand.isCurrent(), !failed else { return }
        let visible = demand.visible
        let hasCurrentPixels = patch?.rect.contains(visible) == true
        for item in work.values {
            if let region = item.region, hasCurrentPixels || !region.contains(visible) { item.task.cancel() }
        }
        // A canceled system decoder can still own a physical slot. Don't queue viewport requests behind it.
        guard !hasCurrentPixels, work.count < 2, !work.values.contains(where: { !$0.task.isCancelled }) else { return }

        let region: CGRect?
        let operation: () async throws -> Result
        if let source {
            let requested: CGRect
            if case .whole = source {
                requested = source.bounds
            } else {
                requested = visible.insetBy(dx: -visible.width / 4, dy: -visible.height / 4)
                    .integral.intersection(demand.extent)
            }
            guard !requested.isEmpty else { return }
            region = requested
            operation = { [render] in .patch(try await render(source, requested)) }
        } else {
            guard !work.values.contains(where: { $0.region == nil && $0.revision == demand.revision }) else { return }
            region = nil
            operation = { .source(try await demand.load()) }
        }
        let id = UUID()
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                self?.finish(id, .success(try await operation()))
            } catch {
                self?.finish(id, .failure(error))
            }
        }
        work[id] = .init(region: region, revision: demand.revision, task: task)
    }

    private func finish(_ id: UUID, _ result: Swift.Result<Result, any Error>) {
        guard let item = work.removeValue(forKey: id), let demand, demand.isCurrent() else { return }
        if !item.task.isCancelled, item.revision == demand.revision,
           item.region?.contains(demand.visible) != false {
            switch result {
            case .success(.source(let decoded)):
                source = decoded
            case .success(.patch(let pixels)):
                if pixels.rect.contains(demand.visible) {
                    patch = pixels
                    onChanged?()
                }
            case .failure(let error):
                if !(error is CancellationError) {
                    failed = true
                    onChanged?()
                }
                return
            }
        }
        drive()
    }
}

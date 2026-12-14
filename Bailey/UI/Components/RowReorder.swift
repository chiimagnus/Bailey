import SwiftUI

/// Shared in-place reordering gesture for Space and project rows.
struct RowReorderDrag: ViewModifier {
    private static let animation = Animation.easeInOut(duration: 0.12)
    @Binding var reorder: RowReorder
    let id: UUID
    let enabled: Bool
    let ids: () -> [UUID]
    let move: (UUID) -> Void
    @GestureState private var active = false

    var opacity: Double { reorder.source == id ? 0.65 : 1 }

    func body(content: Content) -> some View {
        content
            .highPriorityGesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .updating($active) { _, active, _ in active = true }
                    .onChanged { value in
                        withAnimation(Self.animation) { reorder.update(id, at: value.location, ids: ids()) }
                    }
                    .onEnded { value in
                        withAnimation(Self.animation) {
                            if let target = reorder.finish(id, at: value.location, ids: ids()) { move(target) }
                        }
                    },
                including: enabled ? .all : .none
            )
            .pointerStyle(reorder.source == id ? .grabActive : nil)
            .onChange(of: active) { _, active in
                guard !active, reorder.source == id else { return }
                // SwiftUI may reset GestureState before calling onEnded.
                Task { @MainActor in
                    guard !self.active else { return }
                    withAnimation(Self.animation) { reorder.cancel(id) }
                }
            }
    }
}

/// Transient offsets over stable row identities; the window owns the committed order.
struct RowReorder {
    private struct Drag {
        let source: UUID
        let originalIDs: [UUID]
        var slot: Int?
    }

    var frames: [UUID: RowReorderFrame] = [:]
    private var drag: Drag?
    var source: UUID? { drag?.source }

    func previewOffsets(_ ids: [UUID]) -> [UUID: CGFloat] {
        guard let drag, let slot = drag.slot, ids == drag.originalIDs,
              let start = ids.firstIndex(of: drag.source), start != slot,
              let source = frames[drag.source], let target = frames[ids[slot]] else { return [:] }

        let following = ids.indices.contains(start + 1) ? frames[ids[start + 1]] : nil
        let preceding = start > 0 ? frames[ids[start - 1]] : nil
        let gap = following.map { $0.top - source.top - source.height }
            ?? preceding.map { source.top - $0.top - $0.height } ?? 0
        let step = source.height + max(0, gap)
        let down = slot > start
        let displacement = down ? -step : step
        var offsets: [UUID: CGFloat] = [
            drag.source: target.top - source.top + (down ? target.height - source.height : 0)
        ]
        for index in min(start, slot)...max(start, slot) where index != start {
            offsets[ids[index]] = displacement
        }
        return offsets
    }

    mutating func update(_ source: UUID, at point: CGPoint, ids: [UUID]) {
        if drag == nil, ids.count > 1, ids.contains(source) {
            drag = Drag(source: source, originalIDs: ids)
        }
        guard let drag, drag.source == source, drag.originalIDs == ids,
              let slot = slot(at: point, ids: ids), slot != drag.slot else { return }
        self.drag?.slot = slot
    }

    mutating func finish(_ source: UUID, at point: CGPoint, ids: [UUID]) -> UUID? {
        guard let drag, drag.source == source else { return nil }
        self.drag = nil
        guard drag.originalIDs == ids, let slot = slot(at: point, ids: ids),
              ids[slot] != source else { return nil }
        return ids[slot]
    }

    mutating func cancel(_ source: UUID? = nil) {
        if source == nil || drag?.source == source { drag = nil }
    }

    private func slot(at point: CGPoint, ids: [UUID]) -> Int? {
        frames.lazy.filter { id, frame in
            ids.indices.contains(frame.slot) && ids[frame.slot] == id && frame.bounds.contains(point)
        }.min {
            abs($0.value.bounds.midY - point.y) < abs($1.value.bounds.midY - point.y)
        }?.value.slot
    }
}

nonisolated struct RowReorderFrame: Equatable, Sendable {
    let slot: Int
    let top: CGFloat
    let bounds: CGRect
    let height: CGFloat
}

extension View {
    func reorderRowLayout(_ id: UUID, slot: Int, previewOffset: CGFloat, reorder: Binding<RowReorder>) -> some View {
        offset(y: previewOffset)
            .zIndex(reorder.wrappedValue.source == id ? 1 : 0)
            // Keep the row and hit geometry in their original layout slots during preview.
            .background {
                Color.clear.onGeometryChange(for: RowReorderFrame.self) { geometry in
                    let rect = CGRect(origin: .zero, size: geometry.size)
                    let viewport = geometry.bounds(of: .scrollView(axis: .vertical))
                    let visible = viewport.map { rect.intersection($0) } ?? rect
                    let origin = geometry.frame(in: .global).origin
                    return RowReorderFrame(slot: slot, top: origin.y,
                        bounds: visible.offsetBy(dx: origin.x, dy: origin.y), height: rect.height)
                } action: { frame in
                    reorder.wrappedValue.frames[id] = frame
                }
            }
            .onDisappear {
                reorder.wrappedValue.frames[id] = nil
                reorder.wrappedValue.cancel(id)
            }
    }
}

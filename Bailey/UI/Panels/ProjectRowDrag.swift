import SwiftUI

/// The same SwiftUI interaction for project rows in both lists.
struct ProjectRowDrag: ViewModifier {
    private static let animation = Animation.easeInOut(duration: 0.12)
    @Binding var reorder: ProjectRowReorder
    let id: UUID
    let enabled: Bool
    let ids: () -> [UUID]
    let move: (UUID) -> Void
    @GestureState private var active = false

    func body(content: Content) -> some View {
        let lifted = reorder.source == id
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
            .opacity(lifted ? 0.65 : 1)
            .pointerStyle(lifted ? .grabActive : nil)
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

/// One transient placement; preview and commit use the same window-owned order.
struct ProjectRowReorder {
    private struct Drag {
        let source: UUID
        let originalIDs: [UUID]
        var slot: Int?
    }

    var frames: [UUID: ProjectRowFrame] = [:]
    private var drag: Drag?
    var source: UUID? { drag?.source }

    func previewOffsets(_ projects: [Project]) -> [UUID: CGFloat] {
        guard let drag, let slot = drag.slot, projects.map(\.id) == drag.originalIDs,
              let preview = WorkspaceWindowModel.projectsMoving(drag.source, to: slot, in: projects) else { return [:] }
        return Dictionary(uniqueKeysWithValues: preview.enumerated().map { index, project in
            (project.id, offset(project.id, to: index))
        })
    }

    mutating func update(_ source: UUID, at point: CGPoint, ids: [UUID]) {
        if drag == nil, ids.count > 1, ids.contains(source) {
            drag = Drag(source: source, originalIDs: ids)
        }
        guard let drag, drag.source == source, drag.originalIDs == ids,
              let slot = slot(at: point), slot != drag.slot else { return }
        self.drag?.slot = slot
    }

    mutating func finish(_ source: UUID, at point: CGPoint, ids: [UUID]) -> UUID? {
        guard let drag, drag.source == source else { return nil }
        self.drag = nil
        guard drag.originalIDs == ids, let slot = slot(at: point),
              ids.indices.contains(slot), ids[slot] != source else { return nil }
        return ids[slot]
    }

    mutating func cancel(_ source: UUID? = nil) {
        if source == nil || drag?.source == source { drag = nil }
    }

    private func offset(_ id: UUID, to slot: Int) -> CGFloat {
        guard drag != nil, let start = frames[id], start.slot != slot,
              let target = frames.values.first(where: { $0.slot == slot }) else { return 0 }
        guard let source = drag?.source, let sourceFrame = frames[source] else { return 0 }
        if source == id {
            return target.top - start.top + (slot > start.slot ? target.height - start.height : 0)
        }
        let following = frames.values.first { $0.slot == sourceFrame.slot + 1 }
        let preceding = frames.values.first { $0.slot == sourceFrame.slot - 1 }
        let gap = following.map { $0.top - sourceFrame.top - sourceFrame.height }
            ?? preceding.map { sourceFrame.top - $0.top - $0.height } ?? 0
        return (slot > start.slot ? 1 : -1) * (sourceFrame.height + max(0, gap))
    }

    private func slot(at point: CGPoint) -> Int? {
        frames.values.lazy.filter { $0.bounds.contains(point) }.min {
            abs($0.bounds.midY - point.y) < abs($1.bounds.midY - point.y)
        }?.slot
    }
}

nonisolated struct ProjectRowFrame: Equatable, Sendable {
    let slot: Int
    let top: CGFloat
    let bounds: CGRect
    let height: CGFloat
}

extension View {
    func projectRowLayout(_ id: UUID, slot: Int, previewOffset: CGFloat, reorder: Binding<ProjectRowReorder>) -> some View {
        offset(y: previewOffset)
            .zIndex(reorder.wrappedValue.source == id ? 1 : 0)
            // Keep the row and hit geometry in their original layout slots during preview.
            .background {
                Color.clear.onGeometryChange(for: ProjectRowFrame.self) { geometry in
                    let rect = CGRect(origin: .zero, size: geometry.size)
                    let viewport = geometry.bounds(of: .scrollView(axis: .vertical))
                    let visible = viewport.map { rect.intersection($0) } ?? rect
                    let origin = geometry.frame(in: .global).origin
                    return ProjectRowFrame(slot: slot, top: origin.y,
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

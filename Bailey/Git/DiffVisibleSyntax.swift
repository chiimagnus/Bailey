import AppKit
import SwiftTreeSitter

nonisolated enum DiffSyntaxSide: Hashable, Sendable {
    case old, new, editOld
}

/// One Git-accepted source side, not the review projection or its pane.
nonisolated struct DiffSyntaxInput: Sendable {
    let id = UUID()
    let path: String
    let text: String

    /// Layout only cares about bytes; syntax also depends on the path's grammar.
    static func accept(path: String, text: String, previous: Self?) -> (input: Self, textChanged: Bool) {
        let textChanged = !DiffEngine.haveSameUTF8(previous?.text ?? "", text)
        if !textChanged, let previous, DiffEngine.haveSameUTF8(previous.path, path) {
            return (previous, false)
        }
        return (Self(path: path, text: text), textChanged)
    }

    /// No raw baseline falls back to the comparison side; an empty one does not.
    static func accept(path: String, rawBaseline text: String?, previous: Self?) -> (input: Self?, changed: Bool) {
        guard let text else { return (nil, previous != nil) }
        let accepted = accept(path: path, text: text, previous: previous)
        return (accepted.input, previous == nil || accepted.textChanged)
    }
}

/// Only the real row content maps to a source; synthetic terminators and
/// placeholder rows have no syntax. Target offsets identify the native pane.
nonisolated struct DiffSyntaxSlice {
    let side: DiffSyntaxSide
    let source: NSRange
    let target: NSRange

    static func review(_ document: DiffSideDocument, visible: IndexSet) -> [Self] {
        var result: [Self] = []
        for offsets in visible.rangeView {
            guard var index = DiffSideDocument.rowIndex(in: document.lineStartOffsets, at: offsets.lowerBound) else { continue }
            while document.rows.indices.contains(index), document.lineStartOffsets[index] < offsets.upperBound {
                if let slice = row(document, at: index, intersecting: NSRange(offsets)) {
                    result.append(slice)
                }
                index += 1
            }
        }
        return result
    }

    static func row(_ document: DiffSideDocument, at index: Int, intersecting visible: NSRange? = nil) -> Self? {
        let row = document.rows[index]
        let side: DiffSyntaxSide
        switch row.source {
        case .old: side = .old
        case .new: side = .new
        case .none: return nil
        }
        let start = document.lineStartOffsets[index]
        let full = NSRange(location: start, length: row.sourceRange.length)
        let target = visible.map { NSIntersectionRange(full, $0) } ?? full
        guard target.length > 0 else { return nil }
        return Self(side: side,
                    source: NSRange(location: row.sourceRange.location + target.location - start, length: target.length),
                    target: target)
    }

    @MainActor func project(_ runs: [SyntaxForegroundRun]) -> [SyntaxForegroundRun] {
        var low = 0, high = runs.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(runs[middle].range) <= source.location { low = middle + 1 } else { high = middle }
        }
        var result: [SyntaxForegroundRun] = []
        for run in runs[low...] {
            if run.range.location >= NSMaxRange(source) { break }
            let overlap = NSIntersectionRange(run.range, source)
            guard overlap.length > 0 else { continue }
            result.append(.init(range: NSRange(location: target.location + overlap.location - source.location,
                                               length: overlap.length), color: run.color))
        }
        return result
    }
}

/// Lives with the retained native surface, but owns only its visible query
/// work. Each real source has at most one active request and the newest
/// viewport; that source can be shared by multiple projections.
@MainActor
final class DiffVisibleSyntax {
    nonisolated private static let retainedSourceUTF8Bytes = 5 << 20

    struct Need {
        let input: DiffSyntaxInput
        var ranges: IndexSet
    }

    nonisolated struct Pair: Sendable {
        let old: DiffSyntaxInput
        let new: DiffSyntaxInput
        let core: DiffCore

        init?(old: DiffSyntaxInput, new: DiffSyntaxInput, core: DiffCore) {
            guard core.canSeedReadonlySyntax, old.text.isContiguousUTF8, new.text.isContiguousUTF8,
                  old.text.utf8.count <= DiffVisibleSyntax.retainedSourceUTF8Bytes,
                  new.text.utf8.count <= DiffVisibleSyntax.retainedSourceUTF8Bytes else { return nil }
            self.old = old
            self.new = new
            self.core = core
        }

        @concurrent func change(for recipient: UUID) async -> InputEdit? {
            guard !Task.isCancelled,
                  let replacement = core.smallSourceReplacement(original: old.text, modified: new.text)
            else { return nil }
            let before = recipient == new.id ? replacement.oldEnd : replacement.newEnd
            let after = recipient == new.id ? replacement.newEnd : replacement.oldEnd
            func point(_ p: DiffCore.SourceReplacement.Position) -> Point {
                Point(row: p.row, column: p.column * 2)
            }
            return InputEdit(startByte: replacement.start.offset * 2, oldEndByte: before.offset * 2,
                             newEndByte: after.offset * 2, startPoint: point(replacement.start),
                             oldEndPoint: point(before), newEndPoint: point(after))
        }

        func donor(for recipient: UUID) -> DiffSyntaxInput? {
            if recipient == old.id { return new }
            if recipient == new.id { return old }
            return nil
        }
    }

    struct Published {
        let ranges: IndexSet
        let captures: [SyntaxColorSpan]
    }

    private final class Work {
        let reader: SyntaxReadOnlySource
        var viewport = IndexSet()
        var valid = IndexSet()
        var layerViewport = IndexSet()
        var failed = IndexSet()
        var captures: [SyntaxColorSpan] = []
        var active: (ranges: IndexSet, task: Task<Void, Never>)?

        init(input: DiffSyntaxInput, language: SyntaxLanguage) {
            // The Git read cap is measured in raw bytes before decoding.
            // A decoded source beyond this separate UTF-8 budget can render,
            // but its parser tree cannot persist as a tab-owned cache.
            reader = SyntaxReadOnlySource(text: input.text, language: language, maxRetainedUTF8Bytes: DiffVisibleSyntax.retainedSourceUTF8Bytes)
        }

        deinit { active?.task.cancel() }
    }

    private var work: [UUID: Work] = [:]
    var onChange: (() -> Void)?

    func update(_ needs: [UUID: Need], pair: Pair? = nil) {
        for id in Array(work.keys) where needs[id] == nil {
            work.removeValue(forKey: id)?.active?.task.cancel()
        }
        // Use readiness of the preceding presentation, before the new
        // viewport clips either peer's published ranges.
        let oldWasReady = pair.flatMap { work[$0.old.id] }?.valid.isEmpty == false
        let newWasReady = pair.flatMap { work[$0.new.id] }?.valid.isEmpty == false
        for (id, need) in needs {
            guard let language = SyntaxHighlighting.language(for: need.input.path) else { continue }
            let existing = work[id]
            let source = existing ?? Work(input: need.input, language: language)
            let donor = existing == nil ? pair?.donor(for: id) : nil
            let readyDonor = donor.flatMap { input -> UUID? in
                let wasReady = input.id == pair?.old.id ? oldWasReady : newWasReady
                guard wasReady, needs[input.id] != nil,
                      SyntaxHighlighting.language(for: input.path) == language else { return nil }
                return input.id
            }
            work[id] = source
            if source.viewport != need.ranges {
                source.viewport = need.ranges
                source.valid.formIntersection(need.ranges)
                source.failed.formIntersection(need.ranges)
                source.captures = Self.clipped(source.captures, to: need.ranges)
                if let active = source.active, active.ranges.intersection(need.ranges).isEmpty {
                    active.task.cancel()
                }
            }
            start(source, id: id, reuse: pair.flatMap { pair in readyDonor.map { (pair, $0) } })
        }
    }

    func published(for input: DiffSyntaxInput) -> Published? {
        work[input.id].map { Published(ranges: $0.valid, captures: $0.captures) }
    }

    private func start(_ source: Work, id: UUID, reuse: (pair: Pair, donor: UUID)? = nil) {
        guard source.active == nil else { return }
        let missing = source.viewport.subtracting(source.valid).subtracting(source.failed)
        let reader = source.reader, viewport = source.viewport
        guard !missing.isEmpty || source.layerViewport != viewport else { return }
        let task = Task { [weak self, weak source] in
            let captures: [SyntaxColorSpan]?
            if missing.isEmpty {
                await reader.trimLayers(outside: viewport)
                captures = nil
            } else {
                var seed: SyntaxReadOnlySource.RootSeed?
                if let reuse, let change = await reuse.pair.change(for: id), !Task.isCancelled,
                   let donor = self?.work[reuse.donor]?.reader,
                   let snapshot = await donor.snapshotRoot(), !Task.isCancelled,
                   self?.work[reuse.donor]?.reader === donor {
                    seed = .init(snapshot: snapshot, change: change)
                }
                captures = await reader.captures(in: missing, retainingLayersIn: viewport, seed: consume seed)
            }
            guard let self, let source, self.work[id] === source else { return }
            source.active = nil
            if !Task.isCancelled { source.layerViewport = viewport }
            let current = missing.intersection(source.viewport)
            if !Task.isCancelled, !current.isEmpty {
                if let captures {
                    source.captures.append(contentsOf: Self.clipped(captures, to: current))
                    source.valid.formUnion(current)
                    self.onChange?()
                } else {
                    source.failed.formUnion(current)
                }
            }
            self.start(source, id: id)
        }
        source.active = (missing, task)
    }

    private static func clipped(_ captures: [SyntaxColorSpan], to coverage: IndexSet) -> [SyntaxColorSpan] {
        captures.flatMap { capture -> [SyntaxColorSpan] in
            guard let range = Range(capture.range) else { return [] }
            return coverage.rangeView(of: range).map { .init(range: NSRange($0), name: capture.name) }
        }
    }
}

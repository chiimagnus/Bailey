import AppKit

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
            guard var index = rowIndex(in: document.lineStartOffsets, at: offsets.lowerBound) else { continue }
            while document.rows.indices.contains(index) {
                let start = document.lineStartOffsets[index]
                if start >= offsets.upperBound { break }
                let row = document.rows[index]
                let side: DiffSyntaxSide?
                switch row.source {
                case .old: side = .old
                case .new: side = .new
                case .none: side = nil
                }
                if let side {
                    let projected = NSIntersectionRange(NSRange(offsets),
                        NSRange(location: start, length: row.sourceRange.length))
                    if projected.length > 0 {
                        let source = NSRange(location: row.sourceRange.location + projected.location - start,
                                             length: projected.length)
                        result.append(Self(side: side, source: source, target: projected))
                    }
                }
                index += 1
            }
        }
        return result
    }

    static func rowIndex(in starts: [Int], at offset: Int) -> Int? {
        guard !starts.isEmpty else { return nil }
        var low = 0, high = starts.count
        while low + 1 < high {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return low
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
    struct Need {
        let input: DiffSyntaxInput
        var ranges: IndexSet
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
            reader = SyntaxReadOnlySource(text: input.text, language: language, maxRetainedUTF8Bytes: 5 << 20)
        }

        deinit { active?.task.cancel() }
    }

    private var work: [UUID: Work] = [:]
    var onChange: (() -> Void)?

    func update(_ needs: [UUID: Need]) {
        for id in Array(work.keys) where needs[id] == nil {
            work.removeValue(forKey: id)?.active?.task.cancel()
        }
        for (id, need) in needs {
            guard let language = SyntaxHighlighting.language(for: need.input.path) else { continue }
            let source = work[id] ?? Work(input: need.input, language: language)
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
            start(source, id: id)
        }
    }

    func published(for input: DiffSyntaxInput) -> Published? {
        work[input.id].map { Published(ranges: $0.valid, captures: $0.captures) }
    }

    private func start(_ source: Work, id: UUID) {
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
                captures = await reader.captures(in: missing, retainingLayersIn: viewport)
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

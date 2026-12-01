import Foundation
import os
import Rearrange
import SwiftTreeSitter

public enum TreeSitterClientError: Error {
    case stateInvalid
    case staleContent
}

/// Main-actor demand for one displayed source document. The worker owns the
/// only parser and its mutable tree; submission never waits for native work.
@MainActor
public final class TreeSitterClient {
    public struct Snapshot: Sendable {
        public let revision: UInt
        public let tree: Tree
        public let text: String
    }

    nonisolated private static let checkpoint: TimeInterval = 0.004

    private struct Demand: Sendable {
        var revision: UInt
        var text: String
        var rebuild: Bool
        var length: Int? = nil
        var edits: [InputEdit] = []
    }

    /// Let a small parse finish naturally, but abandon superseded expensive
    /// work at its next real native checkpoint. Retirement cancels immediately.
    private final class Supersession: Sendable {
        private let superseded = OSAllocatedUnfairLock(initialState: false)

        func replace() { superseded.withLock { $0 = true } }

        func shouldStop(started: ContinuousClock.Instant) -> Bool {
            Task.isCancelled || (superseded.withLock { $0 }
                && started.duration(to: .now) >= .seconds(TreeSitterClient.checkpoint))
        }
    }

    private actor Worker {
        typealias Reader = @Sendable (String) -> Parser.ReadBlock

        private let language: Language
        private let read: Reader
        private var parser: Parser?
        // Keep the last published tree, interpolated through every exact edit.
        // An obsolete returned tree must not replace that diff baseline.
        private var baseline: (revision: UInt?, tree: MutableTree, text: String?)?
        private var candidate: (revision: UInt, tree: MutableTree, text: String)?
        private var isRetired = false

        init(language: Language, read: @escaping Reader) {
            self.language = language
            self.read = read
        }

        func accept(_ revision: UInt) {
            guard let candidate, candidate.revision == revision else { return }
            baseline = (revision, candidate.tree, candidate.text)
            self.candidate = nil
        }

        func parse(_ demand: Demand, accepted: UInt?, supersession: Supersession) -> IndexSet? {
            guard !isRetired else { return nil }
            if let accepted { accept(accepted) }
            candidate = nil
            if demand.rebuild { baseline = nil }
            if let baseline {
                self.baseline?.revision = nil
                self.baseline?.text = nil
                for edit in demand.edits { baseline.tree.edit(edit) }
            }
            // Apply the input edits even when canceled before the first read,
            // so another demand starts from the right coordinate version.
            let started = ContinuousClock.now
            let shouldStop = { supersession.shouldStop(started: started) }
            guard !shouldStop() else { return nil }
            let active: Parser
            if let parser {
                active = parser
            } else {
                active = Parser()
                do { try active.setLanguage(language) } catch { return nil }
                parser = active
            }
            guard let parsed = active.parseWhileActive(tree: baseline?.tree, readBlock: read(demand.text),
                                                       checkpoint: TreeSitterClient.checkpoint,
                                                       isCancelled: shouldStop) else { return nil }
            let length = demand.length ?? demand.text.utf16.count
            let ranges: IndexSet
            if let baseline {
                ranges = baseline.tree.changedRanges(from: parsed).reduce(into: IndexSet()) {
                    $0.insert(range: $1.bytes.range.clamped(to: length))
                }
            } else {
                ranges = IndexSet(integersIn: 0..<length)
            }
            guard !shouldStop() else { return nil }
            candidate = (demand.revision, parsed, demand.text)
            return ranges
        }

        func snapshot(_ revision: UInt) -> Snapshot? {
            if let candidate, candidate.revision == revision, let tree = candidate.tree.copy() {
                return Snapshot(revision: revision, tree: tree, text: candidate.text)
            }
            if let baseline, baseline.revision == revision, let text = baseline.text, let tree = baseline.tree.copy() {
                return Snapshot(revision: revision, tree: tree, text: text)
            }
            return nil
        }

        func retire() {
            isRetired = true
            candidate = nil
            baseline = nil
            parser = nil
        }
    }

    private let worker: Worker
    private var revision: UInt = 0
    private var accepted: UInt?
    private var pending: Demand?
    private var edited = IndexSet()
    private var active: (task: Task<Void, Never>, supersession: Supersession)?
    private var isRetired = false

    public var invalidationHandler: (IndexSet) -> Void = { _ in }

    public convenience init(language: Language) {
        self.init(language: language, read: { Parser.utf16SnapshotReader(for: $0) })
    }

    @_spi(Testing)
    public init(language: Language, read: @escaping @Sendable (String) -> Parser.ReadBlock) {
        worker = Worker(language: language, read: read)
    }

    public func replaceContent(_ text: String) {
        guard !isRetired else { return }
        revision &+= 1
        pending = Demand(revision: revision, text: text, rebuild: true)
        edited = []
        schedule()
    }

    /// The previous range and new positions come from the native edit that
    /// already happened, never from a guessed delta against a stale snapshot.
    public func updateContent(_ text: String, edit: InputEdit, length: Int) {
        guard !isRetired else { return }
        let start = Int(edit.startByte) / 2
        let oldEnd = Int(edit.oldEndByte) / 2
        let newEnd = Int(edit.newEndByte) / 2
        let range = NSRange(start..<oldEnd)
        let delta = newEnd - oldEnd
        revision &+= 1
        if pending != nil {
            pending?.revision = revision
            pending?.text = text
            pending?.length = length
            if pending?.rebuild == false { pending?.edits.append(edit) }
        } else {
            pending = Demand(revision: revision, text: text, rebuild: false, length: length, edits: [edit])
        }
        edited = RangeMutation(range: range, delta: delta).transform(set: edited)
        // A same-width token can still change a predicate/capture; include its
        // neighbors so paired punctuation and boundary tokens are invalidated.
        let lower = max(start - 1, 0)
        let upper = min(newEnd + 1, length)
        if lower < upper { edited.insert(integersIn: lower..<upper) }
        schedule()
    }

    private func schedule() {
        if let active {
            active.supersession.replace()
            return
        }
        guard let demand = pending else { return }
        pending = nil
        let worker = worker
        let accepted = accepted
        let supersession = Supersession()
        let task = Task(priority: .userInitiated) { [weak self] in
            let changes = await worker.parse(demand, accepted: accepted, supersession: supersession)
            self?.finish(demand.revision, changes: changes)
        }
        active = (task, supersession)
    }

    private func finish(_ completed: UInt, changes: IndexSet?) {
        active = nil
        guard !isRetired else { return }
        if completed == revision, let changes {
            accepted = completed
            let invalidated = changes.union(edited)
            edited = []
            let worker = worker
            // Reclaim the superseded baseline on the worker even if no next
            // edit arrives. A concurrent submission carries the same acceptance.
            Task { await worker.accept(completed) }
            if !invalidated.isEmpty { invalidationHandler(invalidated) }
        }
        if active == nil { schedule() }
    }

    public func retire() {
        guard !isRetired else { return }
        isRetired = true
        pending = nil
        edited = []
        accepted = nil
        invalidationHandler = { _ in }
        active?.task.cancel()
        let worker = worker
        Task { await worker.retire() }
    }

    public var currentRevision: UInt? {
        !isRetired && accepted == revision ? accepted : nil
    }

    /// Authorize a background read of precisely this already-accepted
    /// revision without a second MainActor turn; publication rechecks identity.
    public func snapshotRead(for revision: UInt) -> (@Sendable () async -> Snapshot?)? {
        guard currentRevision == revision else { return nil }
        let worker = worker
        return { await worker.snapshot(revision) }
    }

    /// Source and its independent immutable tree come from a single acceptance.
    /// UI never blocks; queries schedule only for a non-nil current revision.
    public func syntaxSnapshot() async throws -> Snapshot {
        let expected = revision
        while expected == revision, !isRetired, accepted != expected, let task = active?.task {
            await task.value
        }
        try requireCurrent(expected)
        guard accepted == expected, let tree = await worker.snapshot(expected) else {
            try requireCurrent(expected)
            throw TreeSitterClientError.stateInvalid
        }
        try requireCurrent(expected)
        return tree
    }

    private func requireCurrent(_ expected: UInt) throws {
        guard !Task.isCancelled, !isRetired, expected == revision else {
            throw TreeSitterClientError.staleContent
        }
    }

}

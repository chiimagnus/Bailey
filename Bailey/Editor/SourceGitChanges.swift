import AppKit

/// Read-only index annotations belong to the open source document, not a second Diff tab.
@MainActor
final class SourceGitChanges {
    private weak var file: FileTab?
    private weak var editor: NativeCodeTextView?
    private var baseline: (oid: String, text: String, root: String)?
    private var cancelBaseline: (() -> Void)?
    private enum BaselineRequest { case latest(SourceIndexRefreshBatch?) }
    private var pendingBaseline: BaselineRequest?
    private var changesTask: Task<Void, Never>?
    private var generation: UInt = 0
    private var changeGeneration: UInt = 0
    private var pendingChanges = false
    private var comparisonKey: (request: String, oid: String)?
    private var notification: NSObjectProtocol?
    private var mountedTarget: String?
    private(set) var marks: [SourceMark] = []

    nonisolated struct SourceMark: Sendable, Equatable {
        let range: NSRange
        let kind: EditorOverviewMark.Kind
    }

    init(file: FileTab) { self.file = file }

    func attach(to editor: NativeCodeTextView) {
        guard let file else { return }
        let target = file.fileContentRevision
        guard self.editor !== editor || mountedTarget != target else { return }
        detach()
        mountedTarget = target
        self.editor = editor
        notification = NotificationCenter.default.addObserver(
            forName: GitStatusModel.repositoryStatusRefreshed, object: nil, queue: nil
        ) { [weak self] event in
            guard let backend = event.object as? any WorkspaceBackend,
                  let root = event.userInfo?["root"] as? String else { return }
            let batch = event.userInfo?["indexBatch"] as? SourceIndexRefreshBatch
            MainActor.assumeIsolated {
                guard let self, let file = self.file,
                      (backend as AnyObject) === (file.sourceGitBackend as AnyObject),
                      self.baseline == nil || self.baseline?.root == root
                        || file.path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return }
                self.refreshBaseline(using: batch)
            }
        }
        refreshBaseline()
    }

    func detach() {
        cancelBaseline?()
        // Keep the cancelled comparison in its slot until it actually exits.
        // A remount may replace its pending request, but cannot start another producer.
        changesTask?.cancel()
        generation &+= 1
        changeGeneration &+= 1
        cancelBaseline = nil
        pendingBaseline = nil
        pendingChanges = false
        comparisonKey = nil
        baseline = nil
        clearMarks()
        mountedTarget = nil
        if let notification { NotificationCenter.default.removeObserver(notification) }
        notification = nil
        editor = nil
    }

    private func clearMarks() {
        guard !marks.isEmpty else { return }
        marks = []
        editor?.overviewRuler?.needsDisplay = true
    }

    private func refreshBaseline(using batch: SourceIndexRefreshBatch? = nil) {
        guard let file, editor != nil, file.canShowSourceGitChanges else { return }
        guard cancelBaseline == nil else {
            pendingBaseline = .latest(batch)
            return
        }
        generation &+= 1
        let generation = generation, path = file.path, target = file.fileContentRevision
        let backend = file.sourceGitBackend, oldOID = baseline?.oid
        let finish: (DiffTab.SourceIndexBaseline?) -> Void = { [weak self, weak file] value in
            guard let self, self.generation == generation else { return }
            defer {
                self.cancelBaseline = nil
                if case let .latest(batch) = self.pendingBaseline {
                    self.pendingBaseline = nil
                    self.refreshBaseline(using: batch)
                }
            }
            guard let value, let file, file.path == path, file.fileContentRevision == target,
                  self.editor != nil else { return }
            switch value {
            case .unchanged: break
            case let .content(oid, text, root): self.baseline = (oid, text, root)
            case .unavailable: self.baseline = nil
            }
            self.documentChanged()
        }
        let ticket = batch.flatMap { $0.uses(backend) ? $0.request(path: path) : nil }
        let task = Task {
            let value = await DiffTab.sourceIndexBaseline(
                filePath: path, backend: backend, reusingOID: oldOID, shared: ticket?.read)
            ticket?.cancel()
            finish(Task.isCancelled ? nil : value)
        }
        cancelBaseline = {
            task.cancel()
            ticket?.cancel()
        }
    }

    func documentChanged() {
        guard editor != nil, let file else { return }
        guard file.canShowSourceGitChanges, let baseline else {
            changesTask?.cancel()
            changeGeneration &+= 1
            pendingChanges = false
            comparisonKey = nil
            clearMarks()
            return
        }
        guard comparisonKey?.request != file.textPreviewRequestID || comparisonKey?.oid != baseline.oid else { return }
        comparisonKey = (file.textPreviewRequestID, baseline.oid)
        // These UTF-16 ranges describe the previous text/index snapshot.
        clearMarks()
        changesTask?.cancel()
        changeGeneration &+= 1
        pendingChanges = true
        startPendingChanges()
    }

    private func startPendingChanges() {
        guard changesTask == nil, pendingChanges else { return }
        pendingChanges = false
        // The snapshot was cleared before this request was queued.
        guard let file, file.canShowSourceGitChanges, let editor, let baseline else { return }
        let generation = changeGeneration
        let text = file.text
        changesTask = Task { [weak self, weak editor] in
            defer {
                self?.changesTask = nil
                self?.startPendingChanges()
            }
            let value = await Self.compute(old: baseline.text, current: text)
            guard !Task.isCancelled, let self, let editor,
                  self.editor === editor, self.changeGeneration == generation,
                  let value else { return }
            guard !value.isEmpty else { return }
            self.marks = value
            editor.overviewRuler?.needsDisplay = true
        }
    }

    @concurrent static func compute(old: String, current: String) async -> [SourceMark]? {
        let oldLines = DiffLineSplitter.lines(of: old, normalizingCRLF: true).lines
        let newLines = DiffLineSplitter.lines(of: current, normalizingCRLF: true).lines
        guard let ops = DiffEngine.lineOpsIfActive(old: oldLines, new: newLines,
                                                   cancellation: { Task.isCancelled }) else { return nil }
        var marks: [SourceMark] = []
        var index = 0
        var newCursor = 0
        let length = current.utf16.count
        while index < ops.count {
            if index.isMultiple(of: 256), Task.isCancelled { return nil }
            switch ops[index] {
            case let .equal(_, newStart, count):
                newCursor = newStart + count
                index += 1
            case .insert, .delete:
                var removed = false
                var inserted: Range<Int>?
                while index < ops.count {
                    switch ops[index] {
                    case .delete:
                        removed = true
                    case let .insert(start, count):
                        inserted = inserted.map { min($0.lowerBound, start)..<max($0.upperBound, start + count) }
                            ?? start..<(start + count)
                        newCursor = start + count
                    case .equal:
                        break
                    }
                    if case .equal = ops[index] { break }
                    index += 1
                }
                if let inserted, !inserted.isEmpty, newLines.indices.contains(inserted.lowerBound) {
                    let first = newLines[inserted.lowerBound].utf16Range.location
                    let last = newLines[min(newLines.count - 1, inserted.upperBound - 1)].utf16Range
                    marks.append(.init(range: NSRange(location: first, length: NSMaxRange(last) - first),
                                       kind: removed ? .modified : .added))
                } else if removed {
                    let anchor = newCursor > 0 && newLines.indices.contains(newCursor - 1)
                        ? NSMaxRange(newLines[newCursor - 1].utf16Range) : 0
                    marks.append(.init(range: NSRange(location: min(anchor, length), length: 0), kind: .removed))
                }
            }
        }
        return Task.isCancelled ? nil : marks
    }

    isolated deinit {
        cancelBaseline?()
        changesTask?.cancel()
        if let notification { NotificationCenter.default.removeObserver(notification) }
    }
}

/// Shares only the immutable index lookup prompted by one verified Git core.
@MainActor
final class SourceIndexRefreshBatch {
    nonisolated struct Ticket: Sendable {
        let read: @MainActor @Sendable () async -> DiffTab.SourceIndexRecord?
        let cancel: @MainActor @Sendable () -> Void
    }

    private final class Directory {
        var names: [UUID: String] = [:]
        var task: Task<DiffTab.SourceIndexMetadata?, Never>?
    }

    private let backend: WorkspaceBackend
    private var directories: [Data: Directory] = [:]

    init(backend: WorkspaceBackend) { self.backend = backend }

    fileprivate func uses(_ backend: WorkspaceBackend) -> Bool {
        (self.backend as AnyObject) === (backend as AnyObject)
    }

    func request(path: String) -> Ticket? {
        let path = path as NSString
        let directory = path.deletingLastPathComponent
        let name = path.lastPathComponent
        let key = Data(directory.utf8)
        let group = directories[key] ?? Directory()
        // A deferred source must read the current index, not the result of
        // another source's already-issued list of names.
        guard group.task == nil else { return nil }
        directories[key] = group
        let id = UUID()
        group.names[id] = name

        let cancel: @MainActor @Sendable () -> Void = { [self] in
            guard let group = directories[key], group.names.removeValue(forKey: id) != nil else { return }
            if group.names.isEmpty {
                group.task?.cancel()
                directories.removeValue(forKey: key)
            }
        }
        return Ticket(read: { [self] in
            defer { cancel() }
            guard !Task.isCancelled, let group = directories[key], group.names[id] != nil else { return nil }
            if group.task == nil {
                // Capture existing requests once a source's file-type check
                // succeeds. Later requests cannot join this immutable read.
                guard group.names.count > 1 else { return nil }
                let names = Array(group.names.values)
                let backend = backend
                group.task = Task {
                    await DiffTab.batchSourceIndexMetadata(names, in: directory, backend: backend)
                }
            }
            guard let metadata = await group.task?.value, !Task.isCancelled else { return nil }
            return .init(root: metadata.root, data: metadata.records[Data(name.utf8)] ?? Data())
        }, cancel: cancel)
    }
}

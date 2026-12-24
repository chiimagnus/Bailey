import AppKit
import Combine
import Darwin
import Dispatch
import Foundation
import Observation
import OSLog

/// Loads repository state in response to explicit UI events and performs
/// source-control operations without blocking the UI.
@MainActor
@Observable
final class GitStatusModel {
    nonisolated static let repositoryStatusRefreshed = Notification.Name("BaileyRepositoryStatusRefreshed")
    private nonisolated static let statusLogger = Logger(subsystem: "chiimagnus.bailey", category: "GitStatus")

    @ObservationIgnored private var activeObserver: AnyCancellable?
    @ObservationIgnored private var inactiveObserver: AnyCancellable?
    @ObservationIgnored private var connectionObserver: AnyCancellable?

    private let operations: RunningOperations
    private let operationOwner = UUID()

    init(operations: RunningOperations = RunningOperations()) {
        self.operations = operations
        activeObserver = NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification
        ).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.setLocalFileEventsForeground(true) }
        }
        inactiveObserver = NotificationCenter.default.publisher(
            for: NSApplication.didResignActiveNotification
        ).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.setLocalFileEventsForeground(false) }
        }
    }

    deinit {
        statusRefreshTask?.cancel()
        statusTimeoutTask?.cancel()
        for task in changeDetailTasks.values { task.cancel() }
        for task in historicalFileTasks.values { task.cancel() }
        for task in stashFileTasks.values { task.cancel() }
    }

    /// Values shared by all rows of one snapshot, not an authorization token.
    fileprivate nonisolated final class EntryOrigin: Hashable, Sendable {
        let root: String
        let generation: UInt
        let branch: String?
        let head: String?

        init(root: String, generation: UInt, branch: String?, head: String?) {
            self.root = root
            self.generation = generation
            self.branch = branch
            self.head = head
        }

        static func == (lhs: EntryOrigin, rhs: EntryOrigin) -> Bool {
            lhs === rhs || (lhs.root == rhs.root && lhs.generation == rhs.generation
                           && lhs.branch == rhs.branch && lhs.head == rhs.head)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(root)
            hasher.combine(generation)
            hasher.combine(branch)
            hasher.combine(head)
        }
    }

    nonisolated struct Entry: Identifiable, Hashable, Sendable {
        var id: String { path }
        /// Relative to the repository root, as porcelain v2 reports it.
        let path: String
        /// Index (staged) status letter, "." when clean, "?" for untracked.
        let staged: Character
        /// Worktree (unstaged) status letter.
        let unstaged: Character
        var isConflict = false
        /// Previous path for renames/copies (porcelain "2" entries).
        var origPath: String?
        fileprivate var origin: EntryOrigin?
        var repositoryRoot: String { origin?.root ?? "" }

        init(path: String, staged: Character, unstaged: Character,
             isConflict: Bool = false, origPath: String? = nil) {
            self.path = path
            self.staged = staged
            self.unstaged = unstaged
            self.isConflict = isConflict
            self.origPath = origPath
        }

        var fileName: String { (path as NSString).lastPathComponent }
        var directory: String {
            let dir = (path as NSString).deletingLastPathComponent
            return dir.isEmpty ? "" : dir
        }
        /// Intent-to-add (`git add -N`) is represented as `.A`; restoring it
        /// from the empty index blob would truncate user content, so destructive
        /// handling treats it like an untracked file and uses the Trash.
        var isIntentToAdd: Bool { staged == "." && unstaged == "A" }
        var isUntracked: Bool { staged == "?" || isIntentToAdd }
        var isStaged: Bool { staged != "." && staged != "?" }
        var isWorktreeRename: Bool { unstaged == "R" && origPath != nil }
        var isWorktreeCopy: Bool { unstaged == "C" && origPath != nil }
        /// Git reports untracked embedded repositories as one trailing-slash entry.
        /// A file discard must never recursively remove an entire nested checkout.
        var supportsExplicitDiscard: Bool { !isWorktreeCopy && !path.hasSuffix("/") }
        var discardRemovesWorkingFile: Bool { isUntracked || isWorktreeRename }
        var supportsDiscardAll: Bool { supportsExplicitDiscard && !isUntracked }

        /// The unstaged half of an indexed rename/copy compares the index
        /// destination with the working destination, not the pre-rename path.
        func diffOriginalPath(staged: Bool) -> String? {
            !staged && (self.staged == "R" || self.staged == "C") ? nil : origPath
        }
    }

    /// Window-owned SCM navigation survives a temporarily hidden Git panel.
    /// Section distinguishes the staged and worktree sides of the same path.
    nonisolated struct ChangeSelection: Hashable, Sendable {
        let scope: String
        let repository: String
        let section: String
        let path: String
        var isDirectory = false

        var oppositeKind: Self {
            var key = self
            key.isDirectory.toggle()
            return key
        }
    }

    /// Index the visible tree once, then share its exact ordering across
    /// keyboard navigation, selection reconciliation and context commands.
    nonisolated struct ChangeSelectionOrder: RandomAccessCollection, Equatable, Sendable {
        let keys: [ChangeSelection]
        private let positions: [ChangeSelection: Int]
        private let duplicates: Set<ChangeSelection>

        init(_ keys: [ChangeSelection]) {
            self.keys = keys
            var positions: [ChangeSelection: Int] = [:]
            positions.reserveCapacity(keys.count)
            var duplicates = Set<ChangeSelection>()
            for (index, key) in keys.enumerated() {
                if positions[key] == nil { positions[key] = index }
                else { duplicates.insert(key) }
            }
            self.positions = positions
            self.duplicates = duplicates
        }

        var startIndex: Int { keys.startIndex }
        var endIndex: Int { keys.endIndex }
        subscript(index: Int) -> ChangeSelection { keys[index] }

        func position(of key: ChangeSelection) -> Int? { positions[key] }
        func contains(_ key: ChangeSelection) -> Bool { positions[key] != nil }

        // Context commands must reject missing or ambiguous visible targets,
        // rather than partially applying to a selection from a previous tree.
        func uniquelyContains(_ selection: Set<ChangeSelection>) -> Bool {
            selection.allSatisfy { positions[$0] != nil && !duplicates.contains($0) }
        }

        func ordered(_ selection: Set<ChangeSelection>) -> [ChangeSelection]? {
            guard uniquelyContains(selection) else { return nil }
            if selection.count == keys.count { return keys }
            return selection.compactMap { positions[$0] }.sorted().map { keys[$0] }
        }
    }

    nonisolated enum ChangeSection: String, Codable, Hashable, Sendable, CaseIterable {
        case merge, staged, unstaged

        func contains(_ entry: Entry) -> Bool {
            switch self {
            case .merge: entry.isConflict
            case .staged: !entry.isConflict && entry.isStaged
            case .unstaged: !entry.isConflict && entry.unstaged != "."
            }
        }

        func folderPrefix(in root: String) -> String {
            GitStatusModel.worktreeFolderPrefix(root) + rawValue + "\u{0}"
        }

        nonisolated func status(_ entry: Entry) -> Character {
            switch self {
            case .merge: "U"
            case .staged: entry.staged
            case .unstaged: entry.unstaged
            }
        }
    }

    /// A file belongs to a selected folder only if a whole path component matches.
    nonisolated static func entriesUnderSelection(
        _ entries: [Entry], selectedPaths: Set<String>
    ) -> [Entry] {
        entries.filter { entry in
            if selectedPaths.contains(entry.path) { return true }
            var prefix = entry.path[...]
            while let slash = prefix.lastIndex(of: "/") {
                prefix = prefix[..<slash]
                if selectedPaths.contains(String(prefix)) { return true }
            }
            return false
        }
    }

    var changeCursor: ChangeSelection?
    private(set) var selectedChanges: Set<ChangeSelection> = []
    private(set) var changeAnchor: ChangeSelection?
    var expandedCommitIDs: Set<String> = [] {
        didSet {
            let closed = oldValue.subtracting(expandedCommitIDs)
            pendingExpandedHistoryIDs.subtract(closed)
            for oid in closed { releaseHistoricalFiles(oid) }
            for stash in stashes where closed.contains(stash.id) {
                if !stashes.contains(where: { $0.oid == stash.oid && expandedCommitIDs.contains($0.id) }) {
                    stashFileTasks.removeValue(forKey: stash.oid)?.cancel()
                    stashFilesByOID.removeValue(forKey: stash.oid)
                }
            }
            let opened = expandedCommitIDs.subtracting(oldValue)
            loadHistoryFiles(for: opened)
        }
    }

    func loadExpandedHistoryFiles() { loadHistoryFiles(for: expandedCommitIDs) }

    private func loadHistoryFiles(for ids: Set<String>) {
        pendingExpandedHistoryIDs.formUnion(ids)
        drainExpandedHistoryReads()
    }

    private func drainExpandedHistoryReads() {
        guard !pendingExpandedHistoryIDs.isEmpty else { return }
        func hasCapacity() -> Bool {
            historicalFileTasks.count + changeDetailTasks.count + stashFileTasks.count < 4
        }
        guard hasCapacity() else { return }
        for commit in recentCommits where pendingExpandedHistoryIDs.remove(commit.id) != nil {
            loadHistoricalFiles(for: commit)
            if !hasCapacity() || pendingExpandedHistoryIDs.isEmpty { return }
        }
        for stash in stashes where pendingExpandedHistoryIDs.remove(stash.id) != nil {
            loadStashFiles(for: stash)
            if !hasCapacity() || pendingExpandedHistoryIDs.isEmpty { return }
        }
        pendingExpandedHistoryIDs.removeAll()
    }

    /// Git resource selection is independent of the keyboard cursor and Graph disclosure.
    /// Mouse Shift replaces only the anchor's current contiguous range; other islands survive.
    func selectChange(
        _ key: ChangeSelection, visible: ChangeSelectionOrder,
        extending: Bool = false, toggling: Bool = false
    ) {
        guard let end = visible.position(of: key) else { return }
        if extending {
            let anchor = changeAnchor ?? changeCursor ?? key
            let start = visible.position(of: anchor) ?? end
            var lower = start
            var upper = start
            while lower > 0 && selectedChanges.contains(visible[lower - 1]) { lower -= 1 }
            while upper + 1 < visible.count && selectedChanges.contains(visible[upper + 1]) { upper += 1 }
            selectedChanges.subtract(visible[lower...upper])
            selectedChanges.formUnion(visible[min(start, end)...max(start, end)])
            changeAnchor = visible[start]
        } else if toggling {
            if !selectedChanges.insert(key).inserted { selectedChanges.remove(key) }
            changeAnchor = key
        } else {
            selectedChanges = [key]
            changeAnchor = key
        }
        changeCursor = key
    }

    /// Workbench keyboard Shift incrementally expands and contracts; it is not mouse range select.
    func moveChangeCursor(visible: ChangeSelectionOrder, by delta: Int, extending: Bool = false) {
        guard !visible.isEmpty else {
            changeCursor = nil
            selectedChanges.removeAll()
            changeAnchor = nil
            return
        }
        let current = changeCursor.flatMap { visible.position(of: $0) }
        let start = current ?? (delta >= 0 ? -1 : visible.count)
        let next = max(0, min(visible.count - 1, start + delta))
        if extending {
            if current != next {
                if selectedChanges.contains(visible[next]) {
                    if let current { selectedChanges.remove(visible[current]) }
                } else {
                    selectedChanges.insert(visible[next])
                }
            }
        } else {
            changeAnchor = visible[next]
        }
        changeCursor = visible[next]
    }

    func selectAllChanges(visible: ChangeSelectionOrder) {
        selectedChanges = Set(visible)
        if changeCursor.map({ visible.contains($0) }) != true { changeCursor = visible.first }
        changeAnchor = nil
    }

    func clearChangeSelection() {
        selectedChanges.removeAll()
        changeAnchor = nil
    }

    func reconcileChangeSelection(visible: ChangeSelectionOrder) {
        if !selectedChanges.isEmpty {
            let retained = selectedChanges.filter { visible.contains($0) }
            if retained != selectedChanges { selectedChanges = retained }
        }
        if let changeAnchor, !visible.contains(changeAnchor) {
            self.changeAnchor = changeCursor.flatMap { visible.contains($0) ? $0 : nil }
        }
        if let changeCursor, !visible.contains(changeCursor) {
            self.changeCursor = visible.first
        }
    }

    private func clearPanelNavigation() {
        changeCursor = nil
        clearChangeSelection()
        expandedCommitIDs.removeAll()
    }

    typealias FileDecoration = TreeDisplayModel.Status

    nonisolated enum CommitAction: CaseIterable, Sendable {
        case checkout, cherryPick, revert, merge, rebase, reset, drop

        var title: String {
            switch self {
            case .checkout: String(localized: "Checkout (Detached)", table: "Git")
            case .cherryPick: String(localized: "Cherry Pick Commit…", table: "Git")
            case .revert: String(localized: "Revert Commit…", table: "Git")
            case .merge: String(localized: "Merge Commit into Worktree…", table: "Git")
            case .rebase: String(localized: "Rebase Worktree onto Commit…", table: "Git")
            case .reset: String(localized: "Reset Worktree to Commit…", table: "Git")
            case .drop: String(localized: "Drop Commit…", table: "Git")
            }
        }
    }

    nonisolated enum CommitBatchAction: CaseIterable, Sendable {
        case cherryPick, revert, drop

        var title: String {
            switch self {
            case .cherryPick: String(localized: "Cherry Pick…", table: "Git")
            case .revert: String(localized: "Revert…", table: "Git")
            case .drop: String(localized: "Drop…", table: "Git")
            }
        }
    }

    nonisolated enum ResetMode: String, CaseIterable, Sendable {
        case soft, mixed, hard

        var title: String {
            switch self {
            case .soft: String(localized: "Soft — keep index and working files", table: "Git")
            case .mixed: String(localized: "Mixed — reset index, keep working files", table: "Git")
            case .hard: String(localized: "Hard — overwrite index and working files", table: "Git")
            }
        }
    }

    nonisolated struct Stash: Identifiable, Equatable, Sendable {
        var id: String { selector + "\0" + oid }
        let selector: String
        let oid: String
        let message: String
        let baseHash: String
        let untrackedFilesHash: String?
        let author: String
        let date: Date
    }

    nonisolated enum StashAction: CaseIterable, Sendable {
        case apply, branch, pop, drop

        var title: String {
            switch self {
            case .apply: String(localized: "Apply Stash…", table: "Git")
            case .branch: String(localized: "Create Branch from Stash…", table: "Git")
            case .pop: String(localized: "Pop Stash…", table: "Git")
            case .drop: String(localized: "Drop Stash…", table: "Git")
            }
        }
    }

    nonisolated struct ActionTarget: Sendable {
        fileprivate let generation: UInt
        let repository: String
        let scope: String
        fileprivate let head: String?
        fileprivate let branch: String?
    }

    func actionTarget() -> ActionTarget {
        .init(generation: contextGeneration, repository: repoRoot, scope: currentScope,
              head: headOID, branch: branch)
    }

    func isCurrent(_ target: ActionTarget, requiresStableHead: Bool = true) -> Bool {
        canUseCurrentStatus && canBrowse(target)
            && (!requiresStableHead || (target.head == headOID && target.branch == branch))
    }

    func canBrowse(_ target: ActionTarget) -> Bool {
        isRepo && target.generation == contextGeneration && target.repository == repoRoot
            && target.scope == currentScope
    }

    nonisolated static func dropCommitPossible(
        _ selected: String, head: String?, parents: [String: [String]]
    ) -> Bool {
        guard let head, let selectedParents = parents[selected], !selectedParents.isEmpty else { return false }
        var children: [String: [String]] = [:]
        for (commit, ancestors) in parents {
            for ancestor in ancestors { children[ancestor, default: []].append(commit) }
        }
        var current = selected
        var containsHead = false
        while let ancestors = parents[current] {
            guard ancestors.count <= 1 else { return false }
            let descendants = children[current] ?? []
            guard descendants.count <= 1 else { return false }
            containsHead = containsHead || current == head
            guard let child = descendants.first else { return containsHead }
            current = child
        }
        return false
    }

    func canDrop(_ commit: RecentCommit) -> Bool {
        !historyRewriteTargets(selected: [commit.hash], kind: .drop).isEmpty
    }

    nonisolated struct SquashPlan: Equatable, Sendable {
        let newest: String
        let oldest: String
        let parent: String?
        let newerCount: Int
    }

    nonisolated enum HistoryRewriteKind: Equatable, Sendable { case drop, squash }

    nonisolated enum WorktreeTarget: Equatable, Sendable {
        case current
        case worktree(WorktreeLocation)

        var worktree: WorktreeLocation? {
            if case .worktree(let location) = self { return location }
            return nil
        }
    }

    /// A commit may be in several worktree histories; never infer one owner.
    nonisolated static func historyRewriteTargets(
        selected: [String], kind: HistoryRewriteKind, head: String?,
        root: String, worktrees: [WorktreeLocation], parents: [String: [String]]
    ) -> [WorktreeTarget] {
        func eligible(_ candidate: String?) -> Bool {
            if kind == .drop, selected.count == 1, let hash = selected.first {
                return dropCommitPossible(hash, head: candidate, parents: parents)
            }
            return kind == .drop
                ? batchDropPlan(selected: selected, head: candidate, parents: parents) != nil
                : squashPlan(selected: selected, head: candidate, parents: parents) != nil
        }
        var targets: [WorktreeTarget] = eligible(head) ? [.current] : []
        targets += worktrees.filter {
            $0.path != root && !$0.isLocked && !$0.isPrunable && eligible($0.headOID)
        }.map { .worktree($0) }
        return targets
    }

    func availableWorktreeTargets() -> [WorktreeTarget] {
        [.current] + worktreeLocations.filter {
            $0.path != repoRoot && !$0.isLocked && !$0.isPrunable && $0.headOID != nil
        }.map { .worktree($0) }
    }

    func historyRewriteTargets(
        selected: [String], kind: HistoryRewriteKind
    ) -> [WorktreeTarget] {
        let parents = Dictionary(uniqueKeysWithValues: recentCommits.filter {
            $0.stash == nil && $0.worktree == nil
        }.map { ($0.hash, $0.parentHashes) })
        return Self.historyRewriteTargets(
            selected: selected, kind: kind, head: headOID, root: repoRoot,
            worktrees: worktreeLocations, parents: parents
        )
    }

    /// Only a single-parent segment on the selected HEAD ancestry can be rewritten.
    nonisolated static func squashPlan(
        selected: [String], head: String?, parents: [String: [String]]
    ) -> SquashPlan? {
        guard let head, selected.count >= 2,
              Set(selected).count == selected.count else { return nil }
        let wanted = Set(selected)
        var current: String? = head
        var visited = Set<String>()
        var newest: String?
        var count = 0
        var newerCount = 0
        while let hash = current, visited.insert(hash).inserted,
              let ancestors = parents[hash] {
            guard ancestors.count <= 1 else { return nil }
            if wanted.contains(hash) {
                if newest == nil { newest = hash }
                count += 1
                if count == wanted.count, let newest {
                    return SquashPlan(
                        newest: newest, oldest: hash, parent: ancestors.first,
                        newerCount: newerCount
                    )
                }
            } else if newest != nil {
                return nil
            } else {
                newerCount += 1
            }
            current = ancestors.first
        }
        return nil
    }

    /// Rebase can drop a whole range only when it is linear, non-root and unbranched.
    nonisolated static func batchDropPlan(
        selected: [String], head: String?, parents: [String: [String]]
    ) -> SquashPlan? {
        guard let plan = squashPlan(selected: selected, head: head, parents: parents),
              plan.parent != nil, dropCommitPossible(plan.oldest, head: head, parents: parents)
        else { return nil }
        return plan
    }

    /// Dependency order, with the visible Graph order breaking unrelated-branch ties.
    nonisolated static func orderedBatchCommits(
        _ hashes: [String], from commits: [RecentCommit], reverse: Bool
    ) -> [String] {
        let wanted = Set(hashes)
        let byHash = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0) })
        var visited: Set<String> = []
        var ordered: [String] = []
        func visit(_ hash: String) {
            guard wanted.contains(hash), visited.insert(hash).inserted,
                  let commit = byHash[hash] else { return }
            for parent in commit.parentHashes { visit(parent) }
            ordered.append(hash)
        }
        for commit in commits.reversed() where wanted.contains(commit.hash) {
            visit(commit.hash)
        }
        return reverse ? ordered.reversed() : ordered
    }

    nonisolated static func parseCommitTopology(_ output: String) -> [String: [String]]? {
        var parents: [String: [String]] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            guard let hash = fields.first, parents[hash] == nil,
                  fields.allSatisfy({ ($0.count == 40 || $0.count == 64) && $0.allSatisfy(\.isHexDigit) }) else { return nil }
            parents[hash] = Array(fields.dropFirst())
        }
        return parents
    }

    func actOnCommit(
        _ commit: RecentCommit, action: CommitAction, target: ActionTarget,
        parent: Int = 1, recordOrigin: Bool = false, noCommit: Bool = false,
        noFastForward: Bool = true, squash: Bool = false,
        resetMode: ResetMode = .mixed, ignoreDate: Bool = true,
        interactiveLaunch: (@MainActor () throws -> Void)? = nil,
        selectedRef: (name: String, oid: String)? = nil,
        worktreeTarget: WorktreeTarget = .current,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target, requiresStableHead: worktreeTarget.worktree == nil),
              availableWorktreeTargets().contains(worktreeTarget),
              repositoryOperation == nil,
              commit.hash.count == 40 || commit.hash.count == 64,
              commit.hash.allSatisfy({ $0.isHexDigit }),
              commit.parentHashes.count < 2 || (1...commit.parentHashes.count).contains(parent)
        else {
            failImmediately(String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git"), completion: completion)
            return
        }
        var arguments: [String]
        switch action {
        case .checkout:
            arguments = ["switch", "--detach", commit.hash]
        case .cherryPick:
            arguments = ["cherry-pick"]
            if commit.parentHashes.count > 1 { arguments += ["-m", String(parent)] }
            if recordOrigin { arguments.append("-x") }
            if noCommit { arguments.append("--no-commit") }
            arguments.append(commit.hash)
        case .revert:
            arguments = ["revert", "--no-edit"]
            if commit.parentHashes.count > 1 { arguments += ["-m", String(parent)] }
            arguments.append(commit.hash)
        case .merge:
            arguments = ["merge", "--no-edit"]
            if squash { arguments.append("--squash") }
            else if noFastForward { arguments.append("--no-ff") }
            if noCommit { arguments.append("--no-commit") }
            arguments.append(commit.hash)
        case .rebase:
            arguments = ["rebase"]
            if ignoreDate { arguments.append("--ignore-date") }
            arguments.append(commit.hash)
        case .reset:
            arguments = ["reset", "--" + resetMode.rawValue, commit.hash]
        case .drop:
            guard historyRewriteTargets(selected: [commit.hash], kind: .drop)
                .contains(worktreeTarget) else {
                failImmediately(String(localized: "This commit cannot be dropped from the current HEAD without crossing a merge or fork.", table: "Git"), completion: completion)
                return
            }
            arguments = ["rebase", "--onto", commit.hash + "^", commit.hash]
        }
        perform(
            label: action == .rebase && interactiveLaunch != nil
                ? String(localized: "Launch Interactive Rebase", table: "Git") : action.title,
            commands: action == .rebase && interactiveLaunch != nil ? [] : [arguments],
            directory: worktreeTarget.worktree?.path,
            requiredStatus: .history,
            squashMessage: action == .merge && squash && !noCommit
                ? "Merge commit '\(commit.hash)'" : nil,
            dropCommit: action == .drop ? commit.hash : nil,
            terminalAction: action == .rebase ? interactiveLaunch : nil,
            expectedRef: selectedRef,
            operationWorktree: worktreeTarget.worktree,
            requiresCleanWorktree: action == .drop,
            prepare: prepare,
            isCurrentTarget: {
                self.isCurrent(target, requiresStableHead: worktreeTarget.worktree == nil)
                    && (isCurrentTarget?() ?? true)
            }, completion: completion
        )
    }

    func actOnCommits(
        _ hashes: [String], action: CommitBatchAction, target: ActionTarget,
        recordOrigin: Bool = false, noCommit: Bool = false,
        worktreeTarget: WorktreeTarget = .current,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let commits = recentCommits.filter { $0.stash == nil && $0.worktree == nil }
        let byHash = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0) })
        let selected = hashes.compactMap { byHash[$0] }
        let parents = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0.parentHashes) })
        guard isCurrent(target, requiresStableHead: worktreeTarget.worktree == nil),
              availableWorktreeTargets().contains(worktreeTarget),
              repositoryOperation == nil, !isBusy,
              hashes.count >= 2, Set(hashes).count == hashes.count,
              selected.count == hashes.count,
              selected.allSatisfy({ $0.parentHashes.count <= 1 })
        else {
            failImmediately(String(localized: "The selected Git commits changed. Select them again.", table: "Git"),
                            completion: completion)
            return
        }
        let ordered = Self.orderedBatchCommits(hashes, from: commits, reverse: action == .revert)
        var dropCommit: String?
        let arguments: [String]
        switch action {
        case .cherryPick:
            arguments = ["cherry-pick"] + (recordOrigin ? ["-x"] : [])
                + (noCommit ? ["--no-commit"] : []) + ordered
        case .revert:
            arguments = ["revert", "--no-edit"] + ordered
        case .drop:
            guard historyRewriteTargets(selected: hashes, kind: .drop).contains(worktreeTarget),
                  let plan = Self.batchDropPlan(
                      selected: hashes,
                      head: worktreeTarget.worktree?.headOID ?? headOID,
                      parents: parents
                  ), let parent = plan.parent else {
                failImmediately(String(localized: "The selected commits cannot all be dropped from this HEAD.", table: "Git"),
                                completion: completion)
                return
            }
            dropCommit = plan.oldest
            arguments = ["rebase", "--onto", parent, plan.newest]
        }
        perform(
            label: action.title, commands: [arguments],
            directory: worktreeTarget.worktree?.path,
            requiredStatus: .history, dropCommit: dropCommit,
            operationWorktree: worktreeTarget.worktree,
            requiresCleanWorktree: action == .drop,
            prepare: prepare,
            isCurrentTarget: {
                self.isCurrent(target, requiresStableHead: worktreeTarget.worktree == nil)
                    && (isCurrentTarget?() ?? true)
            }, completion: completion
        )
    }

    private nonisolated struct SquashRequest: Sendable {
        let selected: [String]
        let message: String
        let historyLimit: Int
    }

    func squashCommits(
        _ hashes: [String], message: String, target: ActionTarget,
        worktreeTarget: WorktreeTarget = .current,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let title = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            failImmediately(String(localized: "Enter a commit message", table: "Git"),
                            completion: completion)
            return
        }
        let commits = recentCommits.filter { $0.stash == nil && $0.worktree == nil }
        let parents = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0.parentHashes) })
        guard isCurrent(target, requiresStableHead: worktreeTarget.worktree == nil),
              repositoryOperation == nil, !isBusy,
              hashes.allSatisfy({ ($0.count == 40 || $0.count == 64) && $0.allSatisfy(\.isHexDigit) }),
              availableWorktreeTargets().contains(worktreeTarget),
              historyRewriteTargets(selected: hashes, kind: .squash).contains(worktreeTarget),
              Self.squashPlan(
                  selected: hashes, head: worktreeTarget.worktree?.headOID ?? headOID,
                  parents: parents
              ) != nil else {
            failImmediately(String(localized: "The selected commits are no longer a continuous linear range on HEAD.", table: "Git"),
                            completion: completion)
            return
        }
        perform(
            label: String(localized: "Squash Commits", table: "Git"),
            commands: [], directory: worktreeTarget.worktree?.path, requiredStatus: .history,
            squashHistory: SquashRequest(
                selected: hashes, message: message, historyLimit: commits.count
            ),
            operationWorktree: worktreeTarget.worktree,
            requiresCleanWorktree: true,
            prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion
        )
    }

    /// Working-tree state is not a Git object. Its identity is the checkout
    /// path, never a branch name or a fabricated commit hash.
    nonisolated struct WorktreeChanges: Equatable, Sendable {
        let path: String
        let branch: String?
        let headOID: String?
        let entries: [Entry]
        let isCurrent: Bool
    }

    nonisolated struct RecentCommit: Identifiable, Equatable, Sendable {
        nonisolated struct Reference: Identifiable, Hashable, Sendable {
            enum Kind: String, Sendable {
                case currentBranch, localBranch, remoteBranch, remoteAlias, tag, detachedHead
            }

            let kind: Kind
            let name: String
            var objectOID: String? = nil
            var id: String { kind.rawValue + ":" + name }
        }

        nonisolated struct FileChange: Identifiable, Equatable, Sendable {
            let status: Character
            let path: String
            let originalPath: String?
            var fromStashUntracked = false

            var id: String {
                "\(status)\u{0}\(originalPath ?? "")\u{0}\(path)\u{0}\(fromStashUntracked)"
            }
            var fileName: String { (path as NSString).lastPathComponent }
            var directory: String {
                let dir = (path as NSString).deletingLastPathComponent
                return dir.isEmpty ? "" : dir
            }
        }

        var id: String { worktree.map { "worktree:" + $0.path } ?? stash?.id ?? hash }
        let hash: String
        let shortHash: String
        let subject: String
        let author: String
        let date: Date
        let parentHashes: [String]
        let references: [Reference]
        var stash: Stash? = nil
        var worktree: WorktreeChanges? = nil
        var checkedOutWorktrees: [WorktreeLocation] = []

        var relativeDate: String {
            date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        }
    }

    nonisolated struct Operation: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable {
            case running
            case succeeded
            case failed(exitCode: Int32)
        }

        let id: UUID
        let label: String
        var state: State
        var output: String
        var failedCommand: [String]? = nil
        var gitError: String? = nil
        let startedAt: Date
        var finishedAt: Date?

        var isRunning: Bool { state == .running }

        var statusLabel: String {
            switch state {
            case .running:
                return String(localized: "\(label)…", table: "Git", comment: "A Git operation that is still running.")
            case .succeeded:
                return String(localized: "\(label) completed", table: "Git", comment: "A Git operation that completed successfully.")
            case .failed:
                return String(localized: "\(label) failed", table: "Git", comment: "A Git operation that failed.")
            }
        }
    }

    private(set) var rootPath = ""
    /// Stable canonical repository root, used by the UI to key drafts. It is
    /// preserved while a cwd change is being resolved inside the same repo.
    private(set) var repositoryIdentity = ""
    private(set) var isRepo = false
    private(set) var fileDecorations: [String: FileDecoration] = [:]
    @ObservationIgnored private var directoryDecorations: [String: FileDecoration] = [:]
    /// Relative porcelain paths. Directory records retain their trailing slash
    /// so expanded descendants can inherit the ignored state.
    private(set) var ignoredPaths: Set<String> = []
    private(set) var branch: String?
    private(set) var headOID: String?
    private(set) var hasHead = true
    private(set) var upstream: String?
    private(set) var ahead = 0
    private(set) var behind = 0
    private(set) var hasUpstream = false
    private(set) var mergeEntries: [Entry] = []
    private(set) var stagedEntries: [Entry] = []
    private(set) var changedEntries: [Entry] = []
    private(set) var changeEntriesRevision: UInt64 = 0
    private var changeLineCountsRevision: UInt64 = 0
    private var changeLineStatistics: [ChangeSection: LineCounts] = [:]

    var changeLineCountsRequest: UInt64? {
        guard isRepo, canUseCurrentStatus, !isBusy,
              !stagedEntries.isEmpty || !changedEntries.isEmpty else { return nil }
        return changeLineCountsRevision
    }

    func changeLineCounts(in section: ChangeSection) -> LineCounts? {
        guard changeLineCountsRequest != nil else { return nil }
        return changeLineStatistics[section]
    }

    /// Only the mounted Changes panel requests this optional detail. A new
    /// core snapshot refreshes it even when porcelain paths and letters match.
    func loadChangeLineCounts(request: UInt64) async {
        guard changeLineCountsRequest == request, !Task.isCancelled else { return }
        let root = repoRoot
        let backend = backend
        let staged = stagedEntries
        let changed = changedEntries
        let generation = contextGeneration
        await withTaskGroup(of: (ChangeSection, LineCounts?).self) { group in
            group.addTask {
                (.staged, await Self.readSectionLineStatistics(staged, staged: true, root: root, backend: backend))
            }
            group.addTask {
                (.unstaged, await Self.readSectionLineStatistics(changed, staged: false, root: root, backend: backend))
            }
            for await (section, statistics) in group {
                guard !Task.isCancelled, contextGeneration == generation,
                      changeLineCountsRequest == request else { group.cancelAll(); return }
                if changeLineStatistics[section] != statistics { changeLineStatistics[section] = statistics }
            }
        }
    }

    struct ChangeItem {
        let kind: ChangeSection
        let row: TreeDisplayModel.Row
        let entry: Entry?
    }

    /// Keyboard navigation walks the same three arrays rendered by Changes.
    nonisolated struct ChangeNavigation: RandomAccessCollection {
        let merge: [ChangeItem]
        let staged: [ChangeItem]
        let changed: [ChangeItem]

        var startIndex: Int { 0 }
        var endIndex: Int { merge.count + staged.count + changed.count }

        subscript(index: Int) -> ChangeItem {
            if index < merge.count { return merge[index] }
            let afterMerge = index - merge.count
            if afterMerge < staged.count { return staged[afterMerge] }
            return changed[afterMerge - staged.count]
        }
    }

    struct ChangeDisplay {
        let revision: UInt64
        let mergeCount: Int
        let stagedCount: Int
        let changedCount: Int
        let navigation: ChangeNavigation
        var mergeRows: [ChangeItem] { navigation.merge }
        var stagedRows: [ChangeItem] { navigation.staged }
        var changedRows: [ChangeItem] { navigation.changed }
        let selections: ChangeSelectionOrder
        let filePositions: [ChangeSection: [String: Int]]
        let pathFlags: [ChangeSection: [String: ChangePathFlags]]

        func file(path: String, sections: [ChangeSection]) -> ChangeItem? {
            for section in sections {
                if let position = filePositions[section]?[path] { return navigation[position] }
            }
            return nil
        }

        func folders(in targets: Set<ChangeSelection>) -> [ChangeItem] {
            guard selections.uniquelyContains(targets) else { return [] }
            return targets.compactMap { key in
                guard let index = selections.position(of: key), navigation[index].row.isDirectory else { return nil }
                return navigation[index]
            }
        }
    }

    private struct ChangeSourceKey: Equatable {
        let scope: String
        let repository: String
        let entriesRevision: UInt64
    }

    private struct ChangeDisplayKey: Equatable {
        let source: ChangeSourceKey
        let mode: GitViewMode
        let folders: Set<String>
        let closed: Set<ChangeSection>
    }

    private nonisolated static func changeDisplayRow(
        _ entry: Entry, section: ChangeSection
    ) -> TreeDisplayModel.Row {
        .init(name: entry.fileName, path: entry.path,
              isDirectory: false, status: .init(section.status(entry)),
              namespace: section.rawValue + ":")
    }

    nonisolated struct ChangePathFlags: OptionSet, Sendable {
        let rawValue: UInt8
        static let untracked = Self(rawValue: 1 << 0)
        static let undiscardable = Self(rawValue: 1 << 1)
        static let hasDescendants = Self(rawValue: 1 << 2)
    }

    nonisolated struct StatusPresentation: Sendable {
        struct Section: Sendable {
            var entries: [Entry]
            let tree: TreeDisplayModel.PathTree
            let positions: [String: Int]
            let pathFlags: [String: ChangePathFlags]
            private let additionalPositions: [String: [Int]]

            init(_ entries: [Entry], section: ChangeSection) {
                self.entries = entries
                tree = TreeDisplayModel.PathTree(
                    entries.map { GitStatusModel.changeDisplayRow($0, section: section) },
                    section: section.rawValue
                )
                var firstPositions: [String: Int] = [:]
                firstPositions.reserveCapacity(entries.count)
                var additional: [String: [Int]] = [:]
                for (position, entry) in entries.enumerated() {
                    if let first = firstPositions.updateValue(position, forKey: entry.path) {
                        firstPositions[entry.path] = first
                        additional[entry.path, default: []].append(position)
                    }
                }
                positions = firstPositions
                additionalPositions = additional
                pathFlags = Self.summarizePaths(entries)
            }

            func contains(_ entry: Entry) -> Bool {
                guard let first = positions[entry.path] else { return false }
                return entries[first] == entry
                    || additionalPositions[entry.path]?.contains { entries[$0] == entry } == true
            }

            // Aggregate path capabilities once instead of scanning the changes for every row.
            static func summarizePaths(_ entries: [Entry]) -> [String: ChangePathFlags] {
                var result: [String: ChangePathFlags] = [:]
                for entry in entries {
                    var path = entry.path[...]
                    var flags: ChangePathFlags = []
                    if entry.staged == "?" { flags.insert(.untracked) }
                    if !entry.supportsExplicitDiscard { flags.insert(.undiscardable) }
                    while true {
                        let key = String(path)
                        result[key, default: []].formUnion(flags)
                        guard let slash = path.lastIndex(of: "/") else { break }
                        path = path[..<slash]
                        flags.insert(.hasDescendants)
                    }
                }
                return result
            }
        }

        private var origin: EntryOrigin
        private var verified = true
        var sections: [ChangeSection: Section]
        let decorations: [String: FileDecoration]
        let directoryDecorations: [String: FileDecoration]

        init(_ result: StatusResult, generation: UInt) {
            let origin = EntryOrigin(root: result.topLevel, generation: generation,
                                     branch: result.branch, head: result.headOID)
            self.origin = origin
            var groups: [ChangeSection: [Entry]] = [.merge: [], .staged: [], .unstaged: []]
            var decorations: [String: FileDecoration] = [:]
            for var entry in result.entries {
                entry.origin = origin
                if decorations[entry.path] == nil {
                    decorations[entry.path] = FileDecoration(
                        staged: entry.staged, unstaged: entry.unstaged, isConflict: entry.isConflict
                    )
                }
                if entry.isConflict {
                    groups[.merge, default: []].append(entry)
                } else {
                    if entry.isStaged {
                        groups[.staged, default: []].append(entry)
                    }
                    if entry.unstaged != "." {
                        groups[.unstaged, default: []].append(entry)
                    }
                }
            }
            var ancestors: [String: FileDecoration] = [:]
            for (path, decoration) in decorations {
                var parent = path
                while let slash = parent.lastIndex(of: "/") {
                    parent = String(parent[..<slash])
                    if let current = ancestors[parent],
                       current.directoryPriority >= decoration.directoryPriority { continue }
                    ancestors[parent] = decoration
                }
            }
            self.decorations = decorations
            directoryDecorations = ancestors
            sections = Dictionary(uniqueKeysWithValues: groups.map {
                ($0.key, Section($0.value, section: $0.key))
            })
        }

        func contains(_ entry: Entry, in section: ChangeSection) -> Bool {
            verified && sections[section]?.contains(entry) == true
        }

        // Cached rows can be shown before Git verifies them for writes.
        func rebound(to generation: UInt, verified: Bool) -> Self {
            var result = self
            result.verified = verified
            guard generation != origin.generation else { return result }
            let rebased = EntryOrigin(root: origin.root, generation: generation,
                                      branch: origin.branch, head: origin.head)
            result.origin = rebased
            for section in ChangeSection.allCases {
                guard var group = result.sections[section] else { continue }
                group.entries = group.entries.map {
                    var entry = $0
                    entry.origin = rebased
                    return entry
                }
                result.sections[section] = group
            }
            return result
        }
    }

    @ObservationIgnored private var statusPresentation: StatusPresentation?

    private func hasEntry(_ entry: Entry, in section: ChangeSection) -> Bool {
        statusPresentation?.contains(entry, in: section) == true
    }

    private struct ChangeSectionSource {
        let entries: [Entry]
        let section: ChangeSection
        let pathFlags: [String: ChangePathFlags]
        private let tree: TreeDisplayModel.PathTree
        private let positions: [String: Int]
        private var projection: (mode: GitViewMode, folders: Set<String>, rows: [ChangeItem])?

        init(section: ChangeSection, prepared: StatusPresentation.Section) {
            entries = prepared.entries
            self.section = section
            tree = prepared.tree
            positions = prepared.positions
            pathFlags = prepared.pathFlags
        }

        mutating func rows(mode: GitViewMode, folders: Set<String>, disclosurePrefix: String) -> [ChangeItem] {
            if let projection, projection.mode == mode, projection.folders == folders {
                return projection.rows
            }
            func displayRow(_ entry: Entry) -> TreeDisplayModel.Row {
                GitStatusModel.changeDisplayRow(entry, section: section)
            }
            let rows: [ChangeItem]
            if mode == .list {
                rows = entries.map { ChangeItem(kind: section, row: displayRow($0), entry: $0) }
            } else {
                rows = tree.rows(collapsed: folders, disclosurePrefix: disclosurePrefix).compactMap { row in
                    if row.isDirectory { return ChangeItem(kind: section, row: row, entry: nil) }
                    guard let position = positions[row.path] else { return nil }
                    return ChangeItem(kind: section, row: row, entry: entries[position])
                }
            }
            projection = (mode, folders, rows)
            return rows
        }
    }

    @ObservationIgnored private var changeSourceCache: (key: ChangeSourceKey, sections: [ChangeSection: ChangeSectionSource])?
    @ObservationIgnored private var changeDisplayCache: (key: ChangeDisplayKey, value: ChangeDisplay)?
    @ObservationIgnored private var changeDisplayRevision: UInt64 = 0

    /// Source hierarchy and sibling order survive disclosure and selection changes.
    func displayChanges(
        mode: GitViewMode, closed: Set<ChangeSection>
    ) -> ChangeDisplay {
        let folders = mode == .tree ? worktreeFolderKeys(at: repoRoot) : []
        let sourceKey = ChangeSourceKey(
            scope: currentScope, repository: repoRoot, entriesRevision: changeEntriesRevision
        )
        let key = ChangeDisplayKey(source: sourceKey, mode: mode, folders: folders, closed: closed)
        if let cached = changeDisplayCache, cached.key == key { return cached.value }

        if changeSourceCache?.key != sourceKey {
            changeSourceCache = (sourceKey, Dictionary(uniqueKeysWithValues: ChangeSection.allCases.map { section in
                (section, ChangeSectionSource(section: section,
                    prepared: statusPresentation?.sections[section] ?? .init([], section: section)))
            }))
        }
        func rows(_ section: ChangeSection) -> [ChangeItem] {
            guard !closed.contains(section) else { return [] }
            let prefix = section.folderPrefix(in: repoRoot)
            return changeSourceCache!.sections[section]!.rows(
                mode: mode, folders: Set(folders.filter { $0.hasPrefix(prefix) }), disclosurePrefix: prefix
            )
        }
        let mergeCount = changeSourceCache!.sections[.merge]!.entries.count
        let stagedCount = changeSourceCache!.sections[.staged]!.entries.count
        let changedCount = changeSourceCache!.sections[.unstaged]!.entries.count
        let navigation = ChangeNavigation(
            merge: rows(.merge), staged: rows(.staged), changed: rows(.unstaged)
        )
        var filePositions: [ChangeSection: [String: Int]] = [:]
        let selections = ChangeSelectionOrder(navigation.enumerated().map { index, item in
            if item.entry != nil, filePositions[item.kind]?[item.row.path] == nil {
                filePositions[item.kind, default: [:]][item.row.path] = index
            }
            return ChangeSelection(scope: sourceKey.scope, repository: sourceKey.repository,
                                   section: item.kind.rawValue, path: item.row.path, isDirectory: item.row.isDirectory)
        })
        changeDisplayRevision &+= 1
        let display = ChangeDisplay(
            revision: changeDisplayRevision,
            mergeCount: mergeCount, stagedCount: stagedCount, changedCount: changedCount,
            navigation: navigation, selections: selections, filePositions: filePositions,
            pathFlags: changeSourceCache!.sections.mapValues(\.pathFlags)
        )
        changeDisplayCache = (key, display)
        return display
    }
    nonisolated struct GitRef: Equatable, Sendable {
        struct Upstream: Equatable, Sendable {
            let trackingRef: String
            let remote: String
            let remoteRef: String
        }
        let oid: String
        let symbolic: String?
        let objectType: String
        var upstream: Upstream? = nil
    }

    nonisolated struct TagDetails: Sendable {
        nonisolated enum Verification: Sendable { case unsigned, valid, unverified }
        let name: String
        let objectOID: String
        let commitOID: String
        let tagger: String
        let message: String
        let verification: Verification
    }

    func readCommitMessage(for commit: RecentCommit, target: ActionTarget) async -> String? {
        guard commit.stash == nil, commit.worktree == nil,
              canBrowse(target), recentCommits.contains(where: { $0.hash == commit.hash })
        else { return nil }
        let result = await GitCommandExecution.runData(
            ["show", "-s", "--format=%b", "--encoding=UTF-8",
             "--no-notes", "--no-show-signature", "--color=never", commit.hash, "--"],
            in: target.repository, timeout: 5, stdoutLimit: 2 << 20,
            environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
        )
        guard !Task.isCancelled, result.status == 0, canBrowse(target),
              recentCommits.contains(where: { $0.hash == commit.hash })
        else { return nil }
        return String(data: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .newlines)
    }

    /// Commit history contains only metadata. File changes are read for
    /// expanded commits and discarded on collapse or Graph disappearance.
    func historicalFiles(for commit: RecentCommit) -> [RecentCommit.FileChange]? {
        if case .loaded(let files) = historicalFilesByOID[commit.hash] { return files }
        return nil
    }

    func loadHistoricalFiles(for commit: RecentCommit) {
        let oid = commit.hash
        guard isRepo, recentCommits.contains(where: {
            $0.hash == oid && $0.parentHashes == commit.parentHashes
        }) else { return }
        if let cached = historicalFilesByOID[oid] {
            switch cached {
            case .loading, .loaded: return
            case .failed: break
            }
        }
        historicalFilesByOID[oid] = .loading
        let generation = contextGeneration
        let root = repoRoot
        let backend = backend
        historicalFileTasks[oid] = Task(priority: .userInitiated) { [weak self] in
            let state = await Self.readHistoricalFiles(oid: oid, root: root, backend: backend)
            guard !Task.isCancelled, let self, self.contextGeneration == generation,
                  self.repoRoot == root else { return }
            self.historicalFileTasks[oid] = nil
            self.historicalFilesByOID[oid] = state
            if case .loaded(let files) = state {
                if files.isEmpty {
                    self.historicalChangeDetails[oid] = HistoricalChangeDetails()
                } else {
                    self.loadHistoricalChangeDetails(for: commit)
                }
            }
            self.drainExpandedHistoryReads()
        }
    }

    @concurrent private static func readHistoricalFiles(
        oid: String, root: String, backend: WorkspaceBackend
    ) async -> HistoryFilesState {
        let result = await GitCommandExecution.runData(
            ["show", "--format=", "--name-status", "-z", "--diff-merges=first-parent", oid, "--"],
            in: root, backend: backend
        )
        guard result.status == 0, let files = parseGitFileChanges(result.stdout) else {
            return .failed(result.stderr.isEmpty
                ? String(localized: "Unable to read commit changes", table: "Git")
                : result.stderr)
        }
        return .loaded(files)
    }

    private func releaseHistoricalFiles(_ oid: String) {
        historicalFileTasks.removeValue(forKey: oid)?.cancel()
        historicalFilesByOID.removeValue(forKey: oid)
        changeDetailTasks.removeValue(forKey: oid)?.cancel()
        historicalChangeDetails.removeValue(forKey: oid)
    }

    /// Each expanded commit is queried once, not each file or each hover.
    func loadHistoricalChangeDetails(for commit: RecentCommit) {
        let oid = commit.hash
        guard historicalChangeDetails[oid] == nil, changeDetailTasks[oid] == nil,
              isRepo, recentCommits.contains(where: { $0.hash == oid }) else { return }
        let generation = contextGeneration
        let root = repoRoot
        let backend = backend
        changeDetailTasks[oid] = Task(priority: .utility) { [weak self] in
            let details = await Self.readHistoricalChangeDetails(oid: oid, root: root, backend: backend)
            guard !Task.isCancelled, let self, self.contextGeneration == generation,
                  self.repoRoot == root else { return }
            self.changeDetailTasks[oid] = nil
            if let details { self.historicalChangeDetails[oid] = details }
            self.drainExpandedHistoryReads()
        }
    }

    @concurrent private static func readHistoricalChangeDetails(
        oid: String, root: String, backend: WorkspaceBackend
    ) async -> HistoricalChangeDetails? {
        let result = await GitCommandExecution.runData(
            ["show", "--format=", "--numstat", "-z", "--diff-merges=first-parent",
             "--no-ext-diff", "--no-textconv", "--no-notes", "--no-show-signature", "--color=never", oid, "--"],
            in: root, stdoutLimit: (2 << 20) + 1, backend: backend
        )
        guard !Task.isCancelled, result.status == 0, result.stdout.count <= (2 << 20) else {
            return nil
        }
        return parseHistoricalChangeDetails(result.stdout)
    }

    nonisolated struct HistoricalChangeDetails: Equatable, Sendable {
        var insertions: Int = 0
        var deletions: Int = 0
        var binaryPaths: Set<String> = []
    }

    nonisolated struct LineCounts: Equatable, Sendable {
        var insertions = 0
        var deletions = 0

        mutating func add(_ other: Self) -> Bool {
            let added = insertions.addingReportingOverflow(other.insertions)
            let removed = deletions.addingReportingOverflow(other.deletions)
            guard !added.overflow, !removed.overflow else { return false }
            insertions = added.partialValue
            deletions = removed.partialValue
            return true
        }
    }

    /// A nil count represents a binary file, not an incomplete result.
    private nonisolated static func parseNumstat(
        _ output: Data, consume: (String, LineCounts?) -> Bool
    ) -> Bool {
        guard output.isEmpty || output.last == 0 else { return false }
        if output.isEmpty { return true }
        let entries = output.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        var i = 0
        while i < entries.count {
            let fields = entries[i].split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { return false }
            let filename: Data
            if fields[2].isEmpty {
                guard i + 2 < entries.count, !entries[i + 1].isEmpty else { return false }
                filename = Data(entries[i + 2])
                i += 3
            } else {
                filename = Data(fields[2])
                i += 1
            }
            guard !filename.isEmpty, let path = String(data: filename, encoding: .utf8) else { return false }
            if fields[0] == Data("-".utf8) && fields[1] == Data("-".utf8) {
                guard consume(path, nil) else { return false }
            } else {
                func count(_ data: Data) -> Int? {
                    guard !data.isEmpty, data.allSatisfy({ (48...57).contains($0) }) else { return nil }
                    return Int(String(decoding: data, as: UTF8.self))
                }
                guard let added = count(Data(fields[0])), let removed = count(Data(fields[1])),
                      consume(path, LineCounts(insertions: added, deletions: removed)) else { return false }
            }
        }
        return true
    }

    nonisolated static func parseHistoricalChangeDetails(_ output: Data) -> HistoricalChangeDetails? {
        var details = HistoricalChangeDetails()
        var counts = LineCounts()
        guard parseNumstat(output, consume: { path, lines in
            if let lines { return counts.add(lines) }
            details.binaryPaths.insert(path)
            return true
        }) else { return nil }
        details.insertions = counts.insertions
        details.deletions = counts.deletions
        return details
    }

    @concurrent private static func readSectionLineStatistics(
        _ entries: [Entry], staged: Bool, root: String, backend: WorkspaceBackend
    ) async -> LineCounts? {
        guard !entries.isEmpty else { return nil }
        let deadline = Date().addingTimeInterval(backend is LocalWorkspaceBackend ? 3 : 8)
        let options = ["--numstat", "-z", "--no-ext-diff", "--no-textconv", "--color=never"]
        let untracked = staged ? [] : entries.filter { $0.staged == "?" }
        let expected = Set(entries.map(\.path))
        let newPaths = Set(untracked.map(\.path))
        let tracked = expected.subtracting(newPaths)
        var seen = Set<String>()
        var total = LineCounts()
        @Sendable func read(_ arguments: [String]) async -> (status: Int32, stdout: Data, stderr: String)? {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0, !Task.isCancelled else { return nil }
            return await GitCommandExecution.runData(arguments, in: root, timeout: remaining,
                stdoutLimit: 2 << 20, environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend)
        }
        if !tracked.isEmpty {
            // Status and diff can have distinct rename configuration. Match
            // the actual section's path identities rather than losing an old path.
            let section: ChangeSection = staged ? .staged : .unstaged
            let renameOption = entries.contains { section.status($0) == "C" } ? "--find-copies"
                : entries.contains { section.status($0) == "R" } ? "--find-renames" : "--no-renames"
            let arguments = ["diff"] + (staged ? ["--cached"] : []) + options
                + [renameOption, "--ita-invisible-in-index", "--diff-filter=ACDMRT", "--"]
            guard let result = await read(arguments), result.status == 0,
                  parseNumstat(result.stdout, consume: { path, lines in
                      // Conflicts are a separate section; never mix their counts into Changes.
                      guard tracked.contains(path) else { return true }
                      seen.insert(path)
                      return total.add(lines ?? LineCounts())
                  }), tracked.isSubset(of: seen) else { return nil }
        }
        // Git cannot include untracked paths in ordinary diff. Use the same
        // numstat semantics against /dev/null, including binary and empty files.
        // ponytail: The optional statistic has a bounded budget; very large
        // untracked sets may omit it instead of delaying normal Git refreshes.
        let complete = await withTaskGroup(of: (String, LineCounts?).self) { group in
            var outstanding = 0
            for entry in untracked {
                if entry.path.hasSuffix("/") {
                    // An embedded repository is a single non-text status entry.
                    seen.insert(entry.path)
                    continue
                }
                if outstanding == 4 {
                    guard let (path, counts) = await group.next(), let counts else { group.cancelAll(); return false }
                    guard total.add(counts) else { group.cancelAll(); return false }
                    seen.insert(path)
                    outstanding -= 1
                }
                guard !Task.isCancelled, deadline.timeIntervalSinceNow > 0 else { group.cancelAll(); return false }
                group.addTask {
                    let path = entry.path
                    guard let result = await read(["diff", "--no-index"] + options + ["--", "/dev/null", "./" + path]),
                          result.status == 1 else { return (path, nil) }
                    var counts: LineCounts?
                    guard parseNumstat(result.stdout, consume: { filename, lines in
                        guard filename == "./" + path, counts == nil else { return false }
                        counts = lines ?? LineCounts()
                        return true
                    }) else { return (path, nil) }
                    return (path, counts)
                }
                outstanding += 1
            }
            for await (path, counts) in group {
                guard let counts, total.add(counts) else { group.cancelAll(); return false }
                seen.insert(path)
            }
            return true
        }
        guard complete else { return nil }
        guard !Task.isCancelled, seen == expected else { return nil }
        return total
    }

    func isHistoricalBinaryFile(commit: RecentCommit, path: String) -> Bool {
        historicalChangeDetails[commit.hash]?.binaryPaths.contains(path) == true
    }

    func isAnnotatedTag(named name: String) -> Bool {
        refsByName["refs/tags/" + name]?.objectType == "tag"
    }

    private(set) var refsByName: [String: GitRef] = [:]

    @ObservationIgnored private var knownRemotesCache: (
        commits: [RecentCommit], refs: [String: GitRef], remotes: [String],
        value: [String: Set<String>]
    )?

    /// A local tracking ref proves known fetched/pushed history, not live server state.
    var knownRemotesByCommit: [String: Set<String>] {
        guard canUseCurrentReferences, hasCurrentHistory else { return [:] }
        if let cached = knownRemotesCache,
           cached.commits == recentCommits, cached.refs == refsByName,
           cached.remotes == remotes { return cached.value }
        let value = Self.knownRemotesByCommit(
            recentCommits, refsByName: refsByName, remotes: remotes
        )
        knownRemotesCache = (recentCommits, refsByName, remotes, value)
        return value
    }

    nonisolated static func knownRemotesByCommit(
        _ commits: [RecentCommit], refsByName: [String: GitRef], remotes: [String]
    ) -> [String: Set<String>] {
        let parents = Dictionary(uniqueKeysWithValues: commits.map { ($0.hash, $0.parentHashes) })
        let names = remotes.sorted { $0.count > $1.count }
        var containing: [String: Set<String>] = [:]
        for (name, ref) in refsByName where name.hasPrefix("refs/remotes/")
            && ref.symbolic == nil && ref.objectType == "commit" {
            let suffix = name.dropFirst("refs/remotes/".count)
            guard let remote = names.first(where: { suffix.hasPrefix($0 + "/") }) else { continue }
            var stack = [ref.oid]
            while let oid = stack.popLast() {
                guard let ancestors = parents[oid],
                      containing[oid, default: []].insert(remote).inserted else { continue }
                stack.append(contentsOf: ancestors)
            }
        }
        return containing
    }
    /// Loaded only when a historical commit's files are expanded. No per-row
    /// SSH queries or eager change inspection during regular status refresh.
    private(set) var historicalChangeDetails: [String: HistoricalChangeDetails] = [:]
    @ObservationIgnored private var changeDetailTasks: [String: Task<Void, Never>] = [:]

    nonisolated struct RemoteBranchTarget: Equatable, Sendable {
        let remote: String
        let branch: String
        let oid: String
        var browserTrackingRef: String? = nil
    }

    func remoteBranch(named displayName: String) -> RemoteBranchTarget? {
        // Names such as `origin/team/topic` may fit more than one configured
        // remote. The longest configured prefix owns the selected ref.
        let matched = remotes
            .filter { displayName.hasPrefix($0 + "/") }
            .max { $0.count < $1.count }
        guard let remote = matched,
              let ref = refsByName["refs/remotes/" + displayName],
              ref.symbolic == nil else { return nil }
        return RemoteBranchTarget(
            remote: remote,
            branch: String(displayName.dropFirst(remote.count + 1)),
            oid: ref.oid
        )
    }

    private(set) var branches: [String] = []
    private(set) var remotes: [String] = []

    /// Only fetch URLs are needed to open hosted repositories.
    nonisolated static func parseRemoteURLs(_ output: String) -> [String: String] {
        var urls: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, !fields[0].isEmpty,
                  fields[1].hasSuffix(" (fetch)") else { continue }
            urls[String(fields[0])] = String(fields[1].dropLast(" (fetch)".count))
        }
        return urls
    }

    nonisolated struct RemoteURLTarget: Hashable, Sendable {
        fileprivate let generation: UInt
        fileprivate let connectionRevision: UInt64
        fileprivate let repository: String
        fileprivate let storageIdentity: String?
        fileprivate let remotes: [String]
    }

    var remoteURLTarget: RemoteURLTarget? {
        guard isRepo, canUseCurrentReferences, !remotes.isEmpty else { return nil }
        return RemoteURLTarget(generation: contextGeneration, connectionRevision: connectionRevision,
                               repository: repoRoot, storageIdentity: gitCommonDirectoryIdentity, remotes: remotes)
    }

    func remoteURLs(for target: RemoteURLTarget) async -> [String: String]? {
        guard remoteURLTarget == target else { return nil }
        let result = await GitCommandExecution.run(["remote", "-v"], in: target.repository, backend: backend)
        guard !Task.isCancelled, remoteURLTarget == target, result.status == 0 else { return nil }
        return Self.parseRemoteURLs(result.stdout)
    }

    nonisolated enum HostedObject: Sendable {
        case commit(String)
        case branch(RecentCommit.Reference, oid: String)
    }

    /// Git's own upstream atoms handle differently named upstreams and custom
    /// tracking refspecs. Missing/unborn/local-only branches have no web link.
    func hostedBranch(_ reference: RecentCommit.Reference, oid: String) -> RemoteBranchTarget? {
        guard canUseCurrentReferences else { return nil }
        switch reference.kind {
        case .currentBranch, .localBranch:
            guard let ref = refsByName["refs/heads/" + reference.name], ref.oid == oid,
                  let upstream = ref.upstream, upstream.remoteRef.hasPrefix("refs/heads/"),
                  remotes.contains(upstream.remote),
                  let tracking = refsByName[upstream.trackingRef], tracking.objectType == "commit"
            else { return nil }
            return .init(remote: upstream.remote,
                         branch: String(upstream.remoteRef.dropFirst("refs/heads/".count)), oid: tracking.oid)
        case .remoteBranch:
            guard var branch = remoteBranch(named: reference.name), branch.oid == oid else { return nil }
            branch.browserTrackingRef = "refs/remotes/" + reference.name
            return branch
        case .remoteAlias:
            let prefix = "refs/remotes/"
            guard let ref = refsByName[prefix + reference.name], ref.oid == oid,
                  let symbolic = ref.symbolic, symbolic.hasPrefix(prefix),
                  var branch = remoteBranch(named: String(symbolic.dropFirst(prefix.count))),
                  branch.oid == oid else { return nil }
            branch.browserTrackingRef = symbolic
            return branch
        case .tag, .detachedHead: return nil
        }
    }

    nonisolated static func originalRemoteBranch(trackingRef: String, fetchSpecs: String) -> String? {
        func wildcard(_ pattern: Substring, in value: String) -> String? {
            guard let star = pattern.firstIndex(of: "*") else { return String(pattern) == value ? "" : nil }
            let prefix = pattern[..<star]
            let suffix = pattern[pattern.index(after: star)...]
            guard !suffix.contains("*"), value.hasPrefix(prefix), value.hasSuffix(suffix),
                  value.count >= prefix.count + suffix.count else { return nil }
            return String(value.dropFirst(prefix.count).dropLast(suffix.count))
        }
        var candidates = Set<String>()
        var excluded: [Substring] = []
        for spec in fetchSpecs.split(separator: "\n") {
            if spec.hasPrefix("^") { excluded.append(spec.dropFirst()); continue }
            let entry = spec.hasPrefix("+") ? spec.dropFirst() : spec
            let sides = entry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard sides.count == 2, sides[0].hasPrefix("refs/heads/"),
                  let middle = wildcard(sides[1], in: trackingRef) else { continue }
            candidates.insert(sides[0].replacingOccurrences(of: "*", with: middle))
        }
        let valid = candidates.filter { name in !excluded.contains { wildcard($0, in: name) != nil } }
        guard valid.count == 1, let name = valid.first else { return nil }
        return String(name.dropFirst("refs/heads/".count))
    }

    private func hostedBranchName(_ branch: RemoteBranchTarget, target: ActionTarget) async -> String? {
        guard let tracking = branch.browserTrackingRef else { return branch.branch }
        let config = await GitCommandExecution.run(
            ["config", "--get-all", "remote.\(branch.remote).fetch"], in: target.repository, timeout: 5,
            backend: backend
        )
        guard !Task.isCancelled, canBrowse(target), config.status == 0 else { return nil }
        return Self.originalRemoteBranch(trackingRef: tracking, fetchSpecs: config.stdout)
    }

    private func resolvedHostedRemote(
        _ remote: String, target: ActionTarget, expectedURL: String,
        hostProviders: [String: GitHostedRemoteURL.Provider]
    ) async -> GitHostedRemoteURL? {
        guard canBrowse(target), remotes.contains(remote) else { return nil }
        let result = await GitCommandExecution.run(
            ["remote", "get-url", "--", remote], in: target.repository, timeout: 5, backend: backend
        )
        guard !Task.isCancelled, canBrowse(target), remotes.contains(remote) else { return nil }
        let raw = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, expectedURL == raw,
              let link = GitHostedRemoteURL(remoteURL: raw, hostProviders: hostProviders)
        else {
            failImmediately(String(localized: "This Git remote has no supported web address.", table: "Git"))
            return nil
        }
        return link
    }

    func resolveHostedObject(
        _ object: HostedObject, on remote: String, expectedURL: String,
        hostProviders: [String: GitHostedRemoteURL.Provider] = [:]
    ) async -> URL? {
        let target = actionTarget()
        guard let link = await resolvedHostedRemote(remote, target: target,
                                                    expectedURL: expectedURL, hostProviders: hostProviders)
        else { return nil }
        switch object {
        case .commit(let oid):
            guard knownRemotesByCommit[oid]?.contains(remote) == true else { return nil }
            return link.commitURL(oid)
        case .branch(let reference, let oid):
            guard let branch = hostedBranch(reference, oid: oid), branch.remote == remote,
                  let name = await hostedBranchName(branch, target: target),
                  hostedBranch(reference, oid: oid) == branch else { return nil }
            return link.branchURL(name)
        }
    }

    func openInBrowser(
        remote: String, object: HostedObject, expectedURL: String,
        hostProviders: [String: GitHostedRemoteURL.Provider]
    ) {
        Task {
            if let url = await resolveHostedObject(object, on: remote, expectedURL: expectedURL,
                                                   hostProviders: hostProviders) {
                openHostedURL(url)
            }
        }
    }

    private func openHostedURL(_ url: URL) {
        if !NSWorkspace.shared.open(url) {
            failImmediately(String(localized: "Could not open the Git repository in the browser.", table: "Git"))
        }
    }

    private(set) var recentCommits: [RecentCommit] = []
    private(set) var hasMoreRecentCommits = false
    private(set) var isLoadingMoreCommits = false
    private(set) var repositoryOperation: String?
    private(set) var stashes: [Stash] = []
    private(set) var currentWorktree: WorktreeChanges?
    private(set) var otherWorktrees: [WorktreeChanges] = []
    private(set) var worktreeLocations: [WorktreeLocation] = []
    private(set) var hasCurrentWorktrees = false

    func canCreateWorktree(for branchName: String) -> Bool {
        hasCurrentWorktrees && canUseCurrentReferences
            && refsByName["refs/heads/" + branchName] != nil
            && !worktreeLocations.contains { $0.branch == branchName }
    }

    nonisolated enum HistoryFilesState: Equatable, Sendable {
        case loading
        case loaded([RecentCommit.FileChange])
        case failed(String)
    }

    private(set) var historicalFilesByOID: [String: HistoryFilesState] = [:]
    @ObservationIgnored private var pendingExpandedHistoryIDs: Set<String> = []
    @ObservationIgnored private var historicalFileTasks: [String: Task<Void, Never>] = [:]
    private(set) var stashFilesByOID: [String: HistoryFilesState] = [:]
    @ObservationIgnored private var stashFileTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var graphCommitsCache: (
        commits: [RecentCommit], stashes: [Stash], worktrees: [WorktreeChanges],
        locations: [WorktreeLocation], value: [RecentCommit]
    )?

    var graphCommits: [RecentCommit] {
        let worktrees = [currentWorktree].compactMap { $0 } + otherWorktrees
        if let cached = graphCommitsCache,
           cached.commits == recentCommits, cached.stashes == stashes,
           cached.worktrees == worktrees, cached.locations == worktreeLocations {
            return cached.value
        }
        let value = Self.graphCommits(recentCommits, stashes: stashes,
                                      worktrees: worktrees, locations: worktreeLocations)
        graphCommitsCache = (recentCommits, stashes, worktrees, worktreeLocations, value)
        return value
    }

    /// A stash follows its base commit; each dirty checkout follows its own
    /// HEAD, not another checkout's current branch.
    nonisolated static func graphCommits(
        _ commits: [RecentCommit], stashes: [Stash],
        worktrees: [WorktreeChanges] = [], locations: [WorktreeLocation] = []
    ) -> [RecentCommit] {
        let locationsByHead = Dictionary(grouping: locations.compactMap { location -> (String, WorktreeLocation)? in
            location.headOID.map { ($0, location) }
        }, by: { $0.0 })
        let commits = commits.map { commit -> RecentCommit in
            var annotated = commit
            annotated.checkedOutWorktrees = (locationsByHead[commit.hash] ?? []).map(\.1)
            return annotated
        }
        let positions = Dictionary(uniqueKeysWithValues: commits.enumerated().map {
            ($0.element.hash, $0.offset)
        })
        let sorted = stashes.enumerated().map { index, stash in
            (position: positions[stash.baseHash] ?? commits.count, order: index, stash: stash)
        }.sorted {
            if $0.position != $1.position { return $0.position < $1.position }
            if $0.stash.date != $1.stash.date { return $0.stash.date > $1.stash.date }
            return $0.order < $1.order
        }
        var graph = commits
        for entry in sorted.reversed() {
            let stash = entry.stash
            graph.insert(RecentCommit(
                hash: stash.oid, shortHash: String(stash.oid.prefix(7)),
                subject: stash.message, author: stash.author, date: stash.date,
                parentHashes: [stash.baseHash], references: [], stash: stash
            ), at: entry.position)
        }
        for worktree in worktrees.filter({ !$0.entries.isEmpty })
            .sorted(by: { $0.path > $1.path }) {
            let at = worktree.headOID.flatMap { oid in
                graph.firstIndex { $0.hash == oid && $0.stash == nil && $0.worktree == nil }
            } ?? 0
            graph.insert(RecentCommit(
                hash: "worktree:" + worktree.path, shortHash: "",
                subject: String(localized: "Uncommitted Changes", table: "Git"),
                author: "", date: .distantPast,
                parentHashes: worktree.headOID.map { [$0] } ?? [],
                references: [], worktree: worktree
            ), at: at)
        }
        return graph
    }
    private(set) var isRefreshing = false
    /// True once a status load has completed for the current `rootPath`. The
    /// UI keeps showing resolved content during later event-driven refreshes
    /// instead of flashing a loading placeholder.
    private(set) var hasResolvedStatus = false
    private(set) var statusError: String?
    private(set) var hasCurrentReferences = false
    private(set) var hasCurrentHistory = false
    private(set) var hasCurrentStashes = false
    var canUseCurrentReferences: Bool { canUseCurrentStatus && hasCurrentReferences }
    var canUseCurrentHistory: Bool { canUseCurrentReferences && hasCurrentHistory }
    var canUseCurrentStashes: Bool { canUseCurrentStatus && hasCurrentStashes }
    /// A restored cache or a replaced SSH channel is display-only until
    /// the current core status verifies the active repository and HEAD.
    private(set) var needsCoreVerification = false
    var canUseCurrentStatus: Bool {
        !needsCoreVerification && statusError == nil
    }
    /// Optional history, stash, ignored paths or worktree metadata failed.
    /// The independently verified core status remains usable.
    private var fullDetailError: String?
    private var historyPageError: String?
    var detailError: String? { historyPageError ?? fullDetailError }
    /// Only operations in the selected repository block its actions.
    var isBusy: Bool { runningOperationID != nil }
    private(set) var operation: Operation?
    var lastError: String?

    /// Absolute repository root. Porcelain paths are relative to this path,
    /// which may contain the project's selected directory.
    private var topLevel = ""
    /// Invalidates async reads and operations when the project target changes.
    private var contextGeneration: UInt = 0
    private var connectionRevision: UInt64 = 0
    private var workspaceScope = "local"
    var currentScope: String { workspaceScope }
    private var scopedRoot: String { workspaceScope + "\u{0}" + rootPath }
    private var commitMessagesByRepository: [String: String] = [:]

    private var commitDraftKey: String? {
        guard isRepo, !repositoryIdentity.isEmpty else { return nil }
        return workspaceScope + "\u{0}" + repositoryIdentity
    }

    var commitMessage: String {
        get { commitDraftKey.flatMap { commitMessagesByRepository[$0] } ?? "" }
        set {
            guard let key = commitDraftKey else { return }
            commitMessagesByRepository[key] = newValue
        }
    }
    /// Restores a previously resolved directory immediately when switching
    /// tabs. Without this, every return to a repository clears `isRepo` until
    /// the asynchronous Git refresh finishes, briefly removing the toolbar
    /// and resizing the terminal through the wrong height.
    @ObservationIgnored private var cachedStatusByRoot: [String: StatusLoadResult] = [:]
    // Navigation and drafts are independent of these recomputable snapshots.
    // Keep a small warm working set; the active repository has no row limit.
    @ObservationIgnored private var inactiveStatusRoots: [String] = []
    private static let inactiveSnapshotLimit = 4
    private static let inactiveRecordBudget = 50_000

    private func parkCurrentSnapshot() {
        guard !rootPath.isEmpty, let cached = cachedStatusByRoot[scopedRoot] else { return }
        if case .repository(var result, let presentation) = cached,
           let history = result.history {
            let limit = Self.recentCommitPageSize * 2
            if history.commits.count > limit {
                result.history = StatusHistory(refsByName: history.refsByName,
                    commits: Array(history.commits.prefix(limit)), hasMore: true)
                cachedStatusByRoot[scopedRoot] = .repository(result, presentation)
            }
        }
        inactiveStatusRoots.removeAll { $0 == scopedRoot }
        inactiveStatusRoots.append(scopedRoot)
    }

    private func activateSnapshot(_ key: String) {
        inactiveStatusRoots.removeAll { $0 == key }
        var retainedRecords = inactiveStatusRoots.reduce(0) {
            $0 + (cachedStatusByRoot[$1]?.retainedRecordCount ?? 0)
        }
        while inactiveStatusRoots.count > Self.inactiveSnapshotLimit
                || retainedRecords > Self.inactiveRecordBudget {
            let oldest = inactiveStatusRoots.removeFirst()
            retainedRecords -= cachedStatusByRoot.removeValue(forKey: oldest)?.retainedRecordCount ?? 0
        }
    }

    /// Invalidates an in-flight status refresh when a mutation begins, so its
    /// pre-operation snapshot cannot overwrite the post-operation state.
    private var statusRequestID: UInt = 0
    @ObservationIgnored private var statusRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var statusTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var coreCompletedRequestID: UInt?
    /// Coalesces an event that arrives while another refresh or mutation is
    /// running. Without polling, dropping that event could leave the snapshot
    /// stale indefinitely.
    nonisolated enum RefreshKind: Sendable { case full, indexOnly, historyOnly }
    private var pendingRefresh: RefreshKind?
    @ObservationIgnored private var localWatcher: GitFileEventWatcher?
    @ObservationIgnored private var localWatcherPaths: [String] = []
    @ObservationIgnored private var pendingFileEvent: Task<Void, Never>?
    @ObservationIgnored private var localWatcherForeground = true
    private static let recentCommitPageSize = 30
    private var recentCommitLimit = recentCommitPageSize
    nonisolated struct WorktreeFolderDisclosure: Codable, Equatable, Sendable {
        var visible: Set<ChangeSection>
        var folded: Set<ChangeSection> = []

        mutating func reconcile(_ sections: Set<ChangeSection>) {
            let leaving = visible.subtracting(sections)
            let arriving = sections.subtracting(visible)
            // Only a newly appearing row can inherit from a disappearing row.
            // Rows that survive keep their own disclosure.
            if leaving.count == 1, arriving.count == 1,
               let source = leaving.first, let destination = arriving.first, folded.contains(source) {
                folded.insert(destination)
            }
            folded.formIntersection(sections)
            visible = sections
        }
    }

    // Machine → checkout → repository-relative directory. Keep visible
    // sections with each fold so the first verified refresh can detect moves.
    typealias WorktreeFolderSnapshot = [String: [String: [String: WorktreeFolderDisclosure]]]

    private var worktreeFoldersByMachine: WorktreeFolderSnapshot = [:]
    private var historyFoldersByMachine: [String: Set<String>] = [:]
    @ObservationIgnored var onWorktreeFolderSnapshotChange: (() -> Void)?

    var worktreeFolderSnapshot: WorktreeFolderSnapshot? {
        worktreeFoldersByMachine.isEmpty ? nil : worktreeFoldersByMachine
    }

    func restoreWorktreeFolders(_ snapshot: WorktreeFolderSnapshot?) {
        worktreeFoldersByMachine = snapshot ?? [:]
    }

    private func setWorktreeFolders(_ folders: [String: WorktreeFolderDisclosure], at root: String) {
        var roots = worktreeFoldersByMachine[workspaceScope] ?? [:]
        roots[root] = folders.isEmpty ? nil : folders
        setWorktreeFolders(roots)
    }

    private func setWorktreeFolders(_ roots: [String: [String: WorktreeFolderDisclosure]]) {
        guard roots != (worktreeFoldersByMachine[workspaceScope] ?? [:]) else { return }
        worktreeFoldersByMachine[workspaceScope] = roots.isEmpty ? nil : roots
        onWorktreeFolderSnapshotChange?()
    }

    private func worktreeFolderKeys(at root: String) -> Set<String> {
        guard let folders = worktreeFoldersByMachine[workspaceScope]?[root] else { return [] }
        return Set(folders.flatMap { path, state in
            state.folded.map { $0.folderPrefix(in: root) + path }
        })
    }

    var collapsedFolders: Set<String> {
        var keys = historyFoldersByMachine[workspaceScope] ?? []
        guard let worktrees = worktreeFoldersByMachine[workspaceScope] else { return keys }
        for root in worktrees.keys {
            keys.formUnion(worktreeFolderKeys(at: root))
        }
        return keys
    }

    private func folderSections(
        in worktree: WorktreeChanges, paths: Set<String>, presentation: StatusPresentation? = nil
    ) -> [String: Set<ChangeSection>] {
        if let presentation {
            return Dictionary(uniqueKeysWithValues: paths.compactMap { path in
                let sections = Set(ChangeSection.allCases.filter {
                    presentation.sections[$0]?.pathFlags[path]?.contains(.hasDescendants) == true
                })
                return sections.isEmpty ? nil : (path, sections)
            })
        }
        if paths.count == 1, let path = paths.first {
            let prefix = path + "/"
            let entries = worktree.entries.lazy.filter { $0.path.hasPrefix(prefix) }
            let sections = Set(ChangeSection.allCases.filter { section in entries.contains(where: section.contains) })
            return sections.isEmpty ? [:] : [path: sections]
        }
        var result: [String: Set<ChangeSection>] = [:]
        for entry in worktree.entries {
            var path = entry.path[...]
            while let slash = path.lastIndex(of: "/") {
                path = path[..<slash]
                let directory = String(path)
                if paths.contains(directory) {
                    for section in ChangeSection.allCases where section.contains(entry) {
                        result[directory, default: []].insert(section)
                    }
                }
            }
        }
        return result
    }

    private func reconcileWorktreeFolders(_ worktree: WorktreeChanges, presentation: StatusPresentation? = nil) {
        guard let folders = worktreeFoldersByMachine[workspaceScope]?[worktree.path], !folders.isEmpty else { return }
        let sections = folderSections(in: worktree, paths: Set(folders.keys), presentation: presentation)
        var next = folders
        for (path, var state) in folders {
            state.reconcile(sections[path] ?? [])
            next[path] = state.folded.isEmpty ? nil : state
        }
        setWorktreeFolders(next, at: worktree.path)
    }

    nonisolated static func worktreeFolderPrefix(_ root: String) -> String {
        "worktree:" + root + "\u{0}"
    }

    nonisolated static func historyFolderPrefix(_ root: String) -> String {
        "commit:" + root + "\u{0}"
    }

    func toggleChangeFolder(_ path: String, section: ChangeSection) {
        toggleCollapsedFolder(section.folderPrefix(in: repoRoot) + path)
    }

    func toggleCollapsedFolder(_ key: String) {
        setFolderExpansion(collapsedFolders.contains(key), keys: [key])
    }

    func setFolderExpansion(_ expanded: Bool, keys: Set<String>) {
        let historyPrefix = Self.historyFolderPrefix(repoRoot)
        var history = historyFoldersByMachine[workspaceScope] ?? []
        var worktreeTargets: [String: [String: Set<ChangeSection>]] = [:]
        for key in keys {
            if key.hasPrefix(historyPrefix) {
                if expanded { history.remove(key) }
                else { history.insert(key) }
                continue
            }
            guard key.hasPrefix("worktree:") else { continue }
            let parts = key.split(separator: "\u{0}", maxSplits: 2)
            guard parts.count == 3, let section = ChangeSection(rawValue: String(parts[1])) else { continue }
            let root = String(parts[0].dropFirst("worktree:".count))
            worktreeTargets[root, default: [:]][String(parts[2]), default: []].insert(section)
        }
        if history != (historyFoldersByMachine[workspaceScope] ?? []) {
            historyFoldersByMachine[workspaceScope] = history.isEmpty ? nil : history
        }
        guard !worktreeTargets.isEmpty else { return }
        var roots = worktreeFoldersByMachine[workspaceScope] ?? [:]
        for (root, paths) in worktreeTargets {
            guard let worktree = currentWorktree?.path == root ? currentWorktree
                : otherWorktrees.first(where: { $0.path == root }) else { continue }
            let sectionsByPath = folderSections(in: worktree, paths: Set(paths.keys),
                                               presentation: worktree.isCurrent ? statusPresentation : nil)
            var folders = roots[root] ?? [:]
            for (path, sections) in paths {
                guard let visible = sectionsByPath[path] else { continue }
                let eligible = sections.intersection(visible)
                guard !eligible.isEmpty else { continue }
                var state = folders[path] ?? WorktreeFolderDisclosure(visible: visible)
                if expanded { state.folded.subtract(eligible) }
                else { state.folded.formUnion(eligible) }
                folders[path] = state.folded.isEmpty ? nil : state
            }
            roots[root] = folders.isEmpty ? nil : folders
        }
        setWorktreeFolders(roots)
    }

    /// Only in-flight reservations are shared. Each window owns its UI state.
    @MainActor
    @Observable
    final class RunningOperations {
        struct Reservation {
            let owner: UUID
            let operation: Operation
            let permitsReads: Bool
        }

        fileprivate var byRepository: [String: Reservation] = [:]
        private let didFinish: @MainActor (String, UUID) -> Void

        init(didFinish: @escaping @MainActor (String, UUID) -> Void = { _, _ in }) {
            self.didFinish = didFinish
        }

        fileprivate func finish(_ id: UUID, scope: String) -> Bool {
            guard let entry = byRepository[scope], entry.operation.id == id else { return false }
            byRepository[scope] = nil
            didFinish(scope, entry.owner)
            return true
        }
    }

    /// Common Git directories join aliases and linked worktrees, while the
    /// workspace scope separates the same path on different machines.
    private var gitCommonDirectoryIdentity: String?
    private var currentOperationScope: String {
        workspaceScope + "\u{0}" + (gitCommonDirectoryIdentity ?? repoRoot)
    }
    private var runningOperationID: UUID? { operations.byRepository[currentOperationScope]?.operation.id }
    var canRefresh: Bool { operations.byRepository[currentOperationScope]?.permitsReads ?? true }

    private func beginOperation(_ value: Operation, permitsReads: Bool = false) -> String {
        let scope = currentOperationScope
        operations.byRepository[scope] = .init(owner: operationOwner, operation: value, permitsReads: permitsReads)
        operation = value
        return scope
    }

    func anotherWindowFinishedGitOperation(in scope: String, owner: UUID) {
        guard owner != operationOwner, currentOperationScope == scope, !rootPath.isEmpty else { return }
        invalidateStatusRefresh()
        refresh()
    }
    var totalChangeCount: Int {
        mergeEntries.count + stagedEntries.count + changedEntries.count
    }

    /// True while the first status load for the current directory is still in
    /// flight, so later event-driven refreshes do not replace resolved content
    /// with a loading state.
    var isResolvingInitialStatus: Bool {
        !hasResolvedStatus && isRefreshing
    }

    var repoRoot: String {
        topLevel.isEmpty ? rootPath : topLevel
    }

    func absolutePath(for entry: Entry) -> String {
        let base = entry.repositoryRoot.isEmpty ? repoRoot : entry.repositoryRoot
        return (base as NSString).appendingPathComponent(entry.path)
    }

    func isCurrent(_ entry: Entry) -> Bool {
        canUseCurrentStatus && canBrowse(entry)
    }

    func canBrowse(_ entry: Entry) -> Bool {
        guard isRepo, let origin = entry.origin else { return false }
        return origin.root == repoRoot && origin.generation == contextGeneration
            && origin.branch == branch && origin.head == headOID
    }

    /// Returns a Git decoration only when `absolutePath` belongs to the
    /// currently resolved repository. Plain folders therefore keep the normal
    /// file-tree appearance, even when their names resemble ignored paths.
    func fileDecoration(for absolutePath: String, isDirectory: Bool) -> FileDecoration? {
        guard isRepo, !topLevel.isEmpty else { return nil }
        let relativePath: String
        let literalPrefix = topLevel + "/"
        if absolutePath == topLevel {
            relativePath = ""
        } else if absolutePath.hasPrefix(literalPrefix),
                  !absolutePath.dropFirst(literalPrefix.count).split(separator: "/")
                    .contains(where: { $0 == "." || $0 == ".." }) {
            // Git paths are lexical; standardizing a deleted leaf can resolve
            // /private/var differently from its existing repository root.
            relativePath = String(absolutePath.dropFirst(literalPrefix.count))
        } else {
            let repositoryPath = (topLevel as NSString).standardizingPath
            let itemPath = (absolutePath as NSString).standardizingPath
            if itemPath == repositoryPath {
                relativePath = ""
            } else {
                let prefix = repositoryPath + "/"
                guard itemPath.hasPrefix(prefix) else { return nil }
                relativePath = String(itemPath.dropFirst(prefix.count))
            }
        }

        if let decoration = fileDecorations[relativePath] {
            return decoration
        }
        if ignoredPaths.contains(relativePath) || ignoredPaths.contains(relativePath + "/") {
            return .ignored
        }
        var parent = relativePath
        while let slash = parent.lastIndex(of: "/") {
            parent = String(parent[..<slash])
            if ignoredPaths.contains(parent + "/") { return .ignored }
        }
        return isDirectory ? directoryDecorations[relativePath] : nil
    }

    /// The workspace selected by the project's current panel context.
    private var backend: WorkspaceBackend = LocalWorkspaceBackend.shared
    private var panelTargetIdentity: PanelContext.Identity?

    func matchesPanelTarget(_ identity: PanelContext.Identity) -> Bool {
        panelTargetIdentity == identity
    }

    /// The selected project owns a fixed directory; only its identity can
    /// authorize a Git result or operation.
    func syncSelectedProject(
        project: Project?, isCurrent: @MainActor (Project) -> Bool
    ) {
        guard let project, isCurrent(project) else {
            sync(root: "")
            if project == nil {
                cachedStatusByRoot.removeAll()
                inactiveStatusRoots.removeAll()
            }
            return
        }
        let context = project.panelContext
        sync(root: context.cwd, backend: context.backend, scope: context.scope,
             panelIdentity: context.identity)
    }

    /// Omitting the backend selects the Mac; scope keeps cached state and
    /// drafts distinct when the same path exists on another machine.
    func sync(root: String, backend: WorkspaceBackend? = nil, scope: String = "local",
              panelIdentity: PanelContext.Identity? = nil) {
        setTarget(root: root, backend: backend ?? LocalWorkspaceBackend.shared,
                  scope: scope, panelIdentity: panelIdentity)
        refresh()
    }

    private func setTarget(root: String, backend targetBackend: WorkspaceBackend, scope: String,
                           panelIdentity: PanelContext.Identity?) {
        let revision = panelIdentity.map {
            PanelContext(identity: $0, backend: targetBackend).connectionRevision
        } ?? 0
        let backendChanged = (self.backend as AnyObject) !== (targetBackend as AnyObject)
        let channelChanged = backendChanged || connectionRevision != revision
        let rootChanged = root != rootPath || workspaceScope != scope
        let projectChanged = panelTargetIdentity != panelIdentity
        let targetChanged = rootChanged || channelChanged || projectChanged
        if targetChanged {
            contextGeneration &+= 1
            pendingFileEvent?.cancel()
            pendingFileEvent = nil
            localWatcher = nil
            localWatcherPaths = []
        }
        if rootChanged || projectChanged { clearPanelNavigation() }
        if backendChanged { self.backend = targetBackend }
        connectionRevision = revision
        if projectChanged {
            panelTargetIdentity = panelIdentity
            connectionObserver = nil
            if let workspace = panelIdentity?.workspace, workspace.hasPrefix("ssh:") {
                let host = String(workspace.dropFirst(4))
                connectionObserver = NotificationCenter.default.publisher(
                    for: SSHHostWorkspaces.connectionChanged
                ).sink { [weak self] notification in
                    guard notification.object as? String == host else { return }
                    self?.connectionChanged(host: host)
                }
            }
        }
        if rootChanged {
            parkCurrentSnapshot()
            activateSnapshot(scope + "\u{0}" + root)
            workspaceScope = scope
            rootPath = root
            let pageSize = Self.recentCommitPageSize
            let retainedCommits: Int
            if case .repository(let result, _) = cachedStatusByRoot[scopedRoot] {
                retainedCommits = result.history?.commits.count ?? 0
            } else {
                retainedCommits = 0
            }
            recentCommitLimit = max(pageSize, ((retainedCommits + pageSize - 1) / pageSize) * pageSize)
            hasResolvedStatus = false
            clearRepositoryState(preserveIdentity: true)
            if let cachedStatus = cachedStatusByRoot[scopedRoot] {
                apply(cachedStatus, fromCache: true)
                hasResolvedStatus = true
                hasCurrentReferences = false
                hasCurrentHistory = false
                hasCurrentStashes = false
                hasCurrentWorktrees = false
                needsCoreVerification = true
            }
        } else if targetChanged {
            // A different project or channel must verify its own status, even
            // when the repository path is unchanged.
            hasCurrentReferences = false
            hasCurrentHistory = false
            hasCurrentStashes = false
            hasCurrentWorktrees = false
            releaseHistoryDetails()
            invalidateStatusRefresh()
            needsCoreVerification = true
        }
        if self.backend is LocalWorkspaceBackend, targetChanged || localWatcher == nil {
            configureLocalWatcher(root: root, gitDirectory: nil)
        }
    }

    private func connectionChanged(host: String) {
        guard let identity = panelTargetIdentity, identity.workspace == "ssh:" + host,
              connectionRevision != SSHHostWorkspaces.connectionRevision(for: host) else { return }
        setTarget(root: rootPath, backend: backend, scope: workspaceScope, panelIdentity: identity)
        if SSHHostWorkspaces.connectionState(for: host) == false {
            apply(.failed(String(localized: "Remote host is disconnected.", table: "Interface")))
            hasResolvedStatus = true
        } else {
            refresh()
        }
    }

    /// The owning Git panel task controls the lifetime; leaving the panel cancels the loop.
    func runRemoteRefreshLoop(
        sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        let scope = currentScope
        guard scope != "local" else { return }
        while !Task.isCancelled {
            do { try await sleep(.seconds(5)) }
            catch { return }
            guard !Task.isCancelled, currentScope == scope else { return }
            if !canRefresh { continue }
            while isRefreshing {
                do { try await sleep(.milliseconds(250)) }
                catch { return }
                guard !Task.isCancelled, currentScope == scope else { return }
            }
            if canRefresh { refresh() }
        }
    }

    func setLocalFileEventsForeground(_ foreground: Bool) {
        guard localWatcherForeground != foreground else { return }
        localWatcherForeground = foreground
        if !foreground {
            pendingFileEvent?.cancel()
            pendingFileEvent = nil
            localWatcher = nil
            localWatcherPaths = []
        } else {
            if case .repository(let previous, _) = cachedStatusByRoot[scopedRoot] {
                configureLocalWatcher(root: previous.topLevel, gitDirectory: previous.gitDirectory)
            } else {
                configureLocalWatcher(root: rootPath, gitDirectory: nil)
            }
            if !rootPath.isEmpty { refresh() }
        }
    }

    private func configureLocalWatcher(root: String, gitDirectory: String?) {
        guard localWatcherForeground else { return }
        let paths = backend is LocalWorkspaceBackend
            ? GitFileEventWatcher.paths(
                root: root, gitDirectory: gitDirectory,
                worktrees: worktreeLocations.map(\.path)
            ) : []
        guard paths != localWatcherPaths || localWatcher == nil else { return }
        let replacingWatcher = localWatcher != nil
        let generation = contextGeneration
        guard let watcher = GitFileEventWatcher(paths: paths, onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleLocalRefresh(generation: generation)
            }
        }) else { return }
        localWatcher = watcher
        localWatcherPaths = paths
        if replacingWatcher {
            // New coverage may miss older buffered deliveries. Reconcile
            // with the same debounce as a real event, not another request.
            scheduleLocalRefresh(generation: generation)
        }
    }

    private func scheduleLocalRefresh(generation: UInt) {
        guard localWatcherForeground, contextGeneration == generation,
              pendingFileEvent == nil else { return }
        // Coalesce from the first event so continuous edits cannot starve it.
        pendingFileEvent = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return }
            guard let self, self.localWatcherForeground,
                  self.contextGeneration == generation else { return }
            self.pendingFileEvent = nil
            self.refresh()
        }
    }

    private func queueRefresh(_ kind: RefreshKind) {
        if let pendingRefresh {
            self.pendingRefresh = pendingRefresh == kind ? kind : .full
        } else {
            pendingRefresh = kind
        }
    }

    func refresh(kind: RefreshKind = .full) {
        let root = rootPath
        let generation = contextGeneration
        let commitLimit = recentCommitLimit
        guard !root.isEmpty else { return }
        guard !isRefreshing, canRefresh else {
            queueRefresh(kind)
            return
        }
        let requestKind = pendingRefresh.map { $0 == kind ? kind : .full } ?? kind
        pendingRefresh = nil
        let previousSnapshot = cachedStatusByRoot[scopedRoot]
        let expectedCore: StatusResult?
        if requestKind == .historyOnly,
           case .repository(let previous, _) = previousSnapshot {
            expectedCore = previous
        } else {
            expectedCore = nil
        }
        statusRequestID &+= 1
        let requestID = statusRequestID
        coreCompletedRequestID = nil
        isRefreshing = true

        // A blocked filesystem may outlive the Git command timeout.
        let refreshTimeout: Duration = backend is LocalWorkspaceBackend
            ? .seconds(12) : .seconds(30)
        statusTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: refreshTimeout) }
            catch { return }
            guard let self,
                  self.isRefreshing,
                  self.contextGeneration == generation,
                  self.statusRequestID == requestID,
                  self.rootPath == root else { return }
            let phase = self.coreCompletedRequestID == requestID ? "details" : "core"
            let remote = !(self.backend is LocalWorkspaceBackend)
            Self.statusLogger.error("refresh watchdog timed out id=\(requestID, privacy: .public) remote=\(remote, privacy: .public) phase=\(phase, privacy: .public)")
            let pending = self.pendingRefresh
            self.invalidateStatusRefresh()
            let timeout = String(localized: "Git did not respond in time.", table: "Git")
            if self.coreCompletedRequestID == requestID {
                if requestKind == .historyOnly {
                    self.historyPageError = timeout
                } else {
                    self.fullDetailError = timeout
                    self.historyPageError = nil
                    if requestKind == .full {
                        self.hasCurrentReferences = false
                        self.hasCurrentHistory = false
                        self.hasCurrentStashes = false
                        self.hasCurrentWorktrees = false
                    }
                }
            } else {
                self.apply(.failed(timeout))
            }
            self.hasResolvedStatus = true
            if let pending { self.refresh(kind: pending) }
        }

        let backend = backend
        statusRefreshTask = Task(priority: .utility) { [weak self] in
            let result = await Self.runGitStatus(
                    in: root, recentCommitLimit: commitLimit, backend: backend,
                    kind: requestKind, requestID: requestID, generation: generation,
                    previous: previousSnapshot
                ) { [weak self] core, presentation in
                    guard let self, self.contextGeneration == generation,
                          self.statusRequestID == requestID, self.rootPath == root else { return false }
                    let priorRows = self.changeEntriesRevision
                    self.apply(.repository(core, presentation))
                    if requestKind != .historyOnly || self.changeEntriesRevision != priorRows {
                        self.changeLineCountsRevision &+= 1
                    }
                    self.coreCompletedRequestID = requestID
                    let previous: StatusResult?
                    if case .repository(let saved, _) = self.cachedStatusByRoot[self.scopedRoot] {
                        previous = saved
                    } else {
                        previous = nil
                    }
                    self.cachedStatusByRoot[self.scopedRoot] = .repository(
                        core.retainingDisplayMetadata(from: previous), presentation
                    )
                    if !self.hasResolvedStatus { self.hasResolvedStatus = true }
                    // The verified core is the one prompt to check the index.
                    // Display cache and optional details do not reread it.
                    let batch = backend is LocalWorkspaceBackend ? SourceIndexRefreshBatch(backend: backend) : nil
                    var event: [String: Any] = ["root": core.topLevel]
                    if let batch { event["indexBatch"] = batch }
                    NotificationCenter.default.post(name: Self.repositoryStatusRefreshed, object: backend,
                                                    userInfo: event)
                    return true
                }
            guard let self, self.contextGeneration == generation,
                  self.statusRequestID == requestID,
                  self.rootPath == root else { return }
            self.statusRefreshTask = nil
            self.statusTimeoutTask?.cancel()
            self.statusTimeoutTask = nil
            self.isRefreshing = false
            let loadingMore = commitLimit < self.recentCommitLimit
            if self.isLoadingMoreCommits != loadingMore { self.isLoadingMoreCommits = loadingMore }
            switch result {
            case .repository(let latest, let presentation):
                if requestKind == .historyOnly {
                    // A page failure does not mean the verified repository changed.
                    // Only a changed core/ref snapshot requires a new full query.
                    if expectedCore?.matchesCore(latest) == true,
                       let history = latest.history,
                       history.refsByName == self.refsByName,
                       latest.worktreeLocations == self.worktreeLocations,
                       self.canUseCurrentReferences {
                        self.applyHistory(history)
                        self.historyPageError = nil
                        if case .repository(let cached, let cachedPresentation) = self.cachedStatusByRoot[self.scopedRoot] {
                            var updated = cached
                            updated.history = history
                            self.cachedStatusByRoot[self.scopedRoot] = .repository(updated, cachedPresentation)
                        }
                    } else if expectedCore?.matchesCore(latest) != true
                                || !self.canUseCurrentReferences
                                || (latest.worktreeLocations != nil && latest.worktreeLocations != self.worktreeLocations)
                                || (latest.history != nil && latest.history?.refsByName != self.refsByName) {
                        self.queueRefresh(.full)
                    } else if let error = latest.detailError {
                        self.historyPageError = error
                    }
                } else {
                    let previous: StatusResult?
                    if case .repository(let cached, _) = self.cachedStatusByRoot[self.scopedRoot] {
                        previous = cached
                    } else {
                        previous = nil
                    }
                    self.cachedStatusByRoot[self.scopedRoot] = .repository(
                        latest.retainingDisplayMetadata(from: previous), presentation
                    )
                    // Readable cached details are not evidence that this query
                    // verified them. Only the raw result can authorize actions.
                    self.apply(.repository(latest, presentation))
                    if requestKind == .indexOnly, !self.hasCurrentReferences {
                        self.queueRefresh(.full)
                    }
                }
            case .notRepository:
                self.cachedStatusByRoot[self.scopedRoot] = result
                self.apply(result)
            case .failed:
                self.apply(result)
            }
            if !self.hasResolvedStatus { self.hasResolvedStatus = true }
            if let pending = self.pendingRefresh {
                self.pendingRefresh = nil
                self.refresh(kind: pending)
            }
        }
    }

    @discardableResult
    func loadMoreCommits() -> Bool {
        guard isRepo, hasMoreRecentCommits,
              !isLoadingMoreCommits, canRefresh else { return false }
        recentCommitLimit += Self.recentCommitPageSize
        isLoadingMoreCommits = true
        if isRefreshing {
            // Recheck the larger limit after the in-flight snapshot finishes.
            queueRefresh(.historyOnly)
        } else {
            refresh(kind: canUseCurrentHistory ? .historyOnly : .full)
        }
        return true
    }

    func dismissOperation() {
        guard operation?.isRunning != true else { return }
        operation = nil
        lastError = nil
    }

    /// A local item must still exist before opening the file editor. Remote
    /// tabs can be opened while disconnected and will remain read-only.
    func canOpen(_ entry: Entry, isRemote: Bool) -> Bool {
        guard canBrowse(entry) else { return false }
        return isRemote || FileManager.default.fileExists(atPath: absolutePath(for: entry))
    }

    // MARK: - Discard review

    /// Identity captured when the confirmation is prepared, before remote IO.
    /// A reconnect can replace the backend without changing its filesystem path.
    struct DiscardContext: Equatable {
        let repositoryRoot: String
        let scope: String
        let branch: String?
        let headOID: String?
        let generation: UInt
        let backendID: ObjectIdentifier
    }

    struct PendingDiscard {
        let entry: Entry
        let fingerprints: [String: WorkspaceDiscardFingerprint]
        let context: DiscardContext
    }

    enum DiscardReviewError: Error {
        case stale
    }

    private var discardContext: DiscardContext {
        DiscardContext(
            repositoryRoot: repoRoot, scope: workspaceScope, branch: branch,
            headOID: headOID, generation: contextGeneration,
            backendID: ObjectIdentifier(backend as AnyObject)
        )
    }

    private func discardPaths(for entry: Entry) -> [String] {
        var paths = [entry.path]
        if entry.isWorktreeRename, let original = entry.origPath {
            paths.append(original)
        }
        return paths
    }

    private func absoluteDiscardPath(_ path: String, for entry: Entry) -> String {
        let root = entry.repositoryRoot.isEmpty ? repoRoot : entry.repositoryRoot
        return (root as NSString).appendingPathComponent(path)
    }

    /// Native local confirmation opens immediately, with no new loading state.
    func prepareLocalDiscard(_ entries: [Entry]) -> [PendingDiscard] {
        guard backend is LocalWorkspaceBackend, isRepo, canUseCurrentStatus else { return [] }
        let context = discardContext
        guard entries.allSatisfy({ $0.supportsExplicitDiscard && isCurrent($0) && hasEntry($0, in: .unstaged) }) else {
            return []
        }
        do {
            return try entries.map { entry in
                let fingerprints = try Dictionary(uniqueKeysWithValues: discardPaths(for: entry).map {
                    ($0, try LocalWorkspaceBackend.discardFingerprintSync(absoluteDiscardPath($0, for: entry)))
                })
                return PendingDiscard(entry: entry, fingerprints: fingerprints, context: context)
            }
        } catch {
            return []
        }
    }

    /// Remote metadata is gathered on the selected WorkspaceBackend, never on
    /// the Mac. The context must still match the identity held before awaits.
    func prepareRemoteDiscard(_ entries: [Entry]) async throws -> [PendingDiscard] {
        let selectedBackend = backend
        guard !(selectedBackend is LocalWorkspaceBackend), isRepo, canUseCurrentStatus, !entries.isEmpty else {
            throw DiscardReviewError.stale
        }
        let context = discardContext
        guard entries.allSatisfy({ $0.supportsExplicitDiscard && isCurrent($0) && hasEntry($0, in: .unstaged) }) else {
            throw DiscardReviewError.stale
        }
        var reviews: [PendingDiscard] = []
        for entry in entries {
            var fingerprints: [String: WorkspaceDiscardFingerprint] = [:]
            for path in discardPaths(for: entry) {
                fingerprints[path] = try await selectedBackend.discardFingerprint(
                    path: absoluteDiscardPath(path, for: entry)
                )
            }
            reviews.append(PendingDiscard(entry: entry, fingerprints: fingerprints, context: context))
        }
        guard reviews.allSatisfy(isReviewedDiscardCurrent) else {
            throw DiscardReviewError.stale
        }
        return reviews
    }

    private func isReviewedDiscardCurrent(_ review: PendingDiscard) -> Bool {
        isRepo && canUseCurrentStatus && !isBusy && discardContext == review.context
            && isCurrent(review.entry) && hasEntry(review.entry, in: .unstaged)
    }

    private func executeReviewedDiscard(
        _ reviews: [PendingDiscard],
        isCurrentTarget: (@MainActor () -> Bool)?,
        completion: (@MainActor (Bool) -> Void)?
    ) {
        if reviews.count == 1 {
            discard(reviews[0], isCurrentTarget: isCurrentTarget, completion: completion)
        } else {
            discardChanges(reviews, isCurrentTarget: isCurrentTarget, completion: completion)
        }
    }

    /// Called on the destructive confirmation button, not on dialog opening.
    @discardableResult
    func confirmLocalDiscard(
        _ reviews: [PendingDiscard],
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        guard (isCurrentTarget?() ?? true), backend is LocalWorkspaceBackend, !reviews.isEmpty,
              reviews.allSatisfy(isReviewedDiscardCurrent),
              reviews.allSatisfy({ review in
                  review.fingerprints.allSatisfy { path, fingerprint in
                      (try? LocalWorkspaceBackend.discardFingerprintSync(absoluteDiscardPath(path, for: review.entry)))
                          == fingerprint
                  }
              }) else {
            cancelStaleDiscard()
            completion?(false)
            return false
        }
        executeReviewedDiscard(reviews, isCurrentTarget: isCurrentTarget, completion: completion)
        return true
    }

    /// Rechecks remote files and target identity after each await, before any deletion.
    @discardableResult
    func confirmRemoteDiscard(
        _ reviews: [PendingDiscard],
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) async -> Bool {
        let selectedBackend = backend
        guard (isCurrentTarget?() ?? true),
              !(selectedBackend is LocalWorkspaceBackend), !reviews.isEmpty,
              reviews.allSatisfy(isReviewedDiscardCurrent) else {
            cancelStaleDiscard()
            completion?(false)
            return false
        }
        for review in reviews {
            for (path, fingerprint) in review.fingerprints {
                guard let current = try? await selectedBackend.discardFingerprint(
                    path: absoluteDiscardPath(path, for: review.entry)
                ), current == fingerprint, isReviewedDiscardCurrent(review),
                      (isCurrentTarget?() ?? true) else {
                    cancelStaleDiscard()
                    completion?(false)
                    return false
                }
            }
        }
        guard reviews.allSatisfy(isReviewedDiscardCurrent), (isCurrentTarget?() ?? true) else {
            cancelStaleDiscard()
            completion?(false)
            return false
        }
        executeReviewedDiscard(reviews, isCurrentTarget: isCurrentTarget, completion: completion)
        return true
    }

    // MARK: - File operations

    nonisolated static func ignorePatterns(_ paths: [String], isDirectory: Bool) throws -> [String] {
        try paths.map { path in
            guard !path.isEmpty, !path.hasPrefix("/"),
                  !path.contains("\n"), !path.contains("\r"), !path.contains("\0"),
                  !path.split(separator: "/").contains("..") else {
                throw NSError(domain: "Bailey.Git", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    String(localized: "This path cannot be safely added to .gitignore.", table: "Git")])
            }
            let escaped = path.map { character -> String in
                "\\*?[]#! ".contains(character) ? "\\" + String(character) : String(character)
            }.joined()
            return "/" + escaped + (isDirectory ? "/" : "")
        }
    }

    func stageEntries(_ entries: [Entry]) {
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return entries.allSatisfy { self.isCurrent($0)
                && (self.hasEntry($0, in: .unstaged) || self.hasEntry($0, in: .merge)) }
        }
        guard !entries.isEmpty, entries.allSatisfy(validate), valid() else { return }
        let paths = entries.flatMap { entry in
            [entry.path] + (entry.unstaged == "R" ? entry.origPath.map { [$0] } ?? [] : [])
        }
        perform(
            label: entries.count == 1
                ? String(localized: "Stage \(entries[0].fileName)", table: "Git")
                : String(localized: "Stage Changes", table: "Sidebar"),
            commands: [["--literal-pathspecs", "add", "--"] + Set(paths).sorted()],
            requiredStatus: .core, refreshKind: .indexOnly, isCurrentTarget: valid
        )
    }

    func unstageEntries(_ entries: [Entry]) {
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return entries.allSatisfy { self.isCurrent($0) && self.hasEntry($0, in: .staged) }
        }
        guard !entries.isEmpty, entries.allSatisfy(validate), valid() else { return }
        let paths = entries.flatMap { entry in
            [entry.path] + (entry.staged == "R" ? entry.origPath.map { [$0] } ?? [] : [])
        }
        let uniquePaths = Set(paths).sorted()
        let args = hasHead
            ? ["--literal-pathspecs", "restore", "--staged", "--"] + uniquePaths
            : ["--literal-pathspecs", "rm", "--cached", "-f", "--"] + uniquePaths
        perform(label: entries.count == 1
                ? String(localized: "Unstage \(entries[0].fileName)", table: "Git")
                : String(localized: "Unstage Changes", table: "Sidebar"), commands: [args],
                requiredStatus: .core, refreshKind: .indexOnly, isCurrentTarget: valid)
    }

    func performHunk(
        _ request: GitDiffHunk.Request, target: ActionTarget,
        isCurrentTarget: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard request.action != .restore, isCurrent(target), isCurrentTarget() else {
            completion(false)
            return
        }
        perform(label: request.action.title, commands: [], requiredStatus: .core,
                refreshKind: .indexOnly,
                hunkMutation: request, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    var canStageAllChanges: Bool {
        isRepo && canUseCurrentStatus && !isBusy && !changedEntries.isEmpty
    }

    func stageAll() {
        perform(label: String(localized: "Stage all changes", table: "Git"), commands: [["add", "-A"]],
                requiredStatus: .core, refreshKind: .indexOnly)
    }

    func unstageAll() {
        let args = hasHead
            ? ["restore", "--staged", "--", "."]
            : ["rm", "--cached", "-r", "-f", "--", "."]
        perform(label: String(localized: "Unstage all changes", table: "Git"), commands: [args],
                requiredStatus: .core, refreshKind: .indexOnly)
    }

    /// Restores a tracked file from the index, or moves an untracked file to
    /// the Trash locally. Only the confirmed snapshot can reach this entry.
    private func discard(
        _ review: PendingDiscard,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let entry = review.entry
        guard entry.supportsExplicitDiscard, hasEntry(entry, in: .unstaged),
              validate(entry), (isCurrentTarget?() ?? true) else {
            completion?(false)
            return
        }
        if entry.isIntentToAdd {
            perform(
                label: String(localized: "Remove intent-to-add for \(entry.fileName)", table: "Git"),
                commands: [[
                    "--literal-pathspecs", "rm", "--cached", "--", entry.path,
                ]], requiredStatus: .core, prepare: discardPreparation(for: [entry]),
                isCurrentTarget: isCurrentTarget, completion: { [weak self] success in
                guard success else { completion?(false); return }
                self?.trash(
                    paths: [entry.path], fingerprints: review.fingerprints,
                    expectedUntrackedPaths: [entry.path],
                    label: String(localized: "Discard changes in \(entry.fileName)", table: "Git"),
                    completedBefore: String(localized: "Removed the intent-to-add index entry.", table: "Git"),
                    isCurrentTarget: isCurrentTarget, completion: completion
                )
            })
        } else if entry.isUntracked {
            trash(
                paths: [entry.path], fingerprints: review.fingerprints,
                expectedUntrackedPaths: [entry.path],
                label: String(localized: "Discard changes in \(entry.fileName)", table: "Git"),
                isCurrentTarget: isCurrentTarget, completion: completion
            )
        } else if entry.isWorktreeRename, let original = entry.origPath {
            perform(
                label: String(localized: "Restore \((original as NSString).lastPathComponent)", table: "Git"),
                commands: [["--literal-pathspecs", "restore", "--worktree", "--", original]],
                requiredStatus: .core, isCurrentTarget: isCurrentTarget,
                completion: { [weak self] success in
                    guard success else { completion?(false); return }
                    self?.trash(
                        paths: [entry.path], fingerprints: review.fingerprints,
                        label: String(localized: "Discard changes in \(entry.fileName)", table: "Git"),
                        completedBefore: String(localized: "Restored \((original as NSString).lastPathComponent).", table: "Git"),
                        isCurrentTarget: isCurrentTarget, completion: completion
                    )
                }
            )
        } else {
            perform(
                label: String(localized: "Discard changes in \(entry.fileName)", table: "Git"),
                commands: [["--literal-pathspecs", "restore", "--worktree", "--", entry.path]],
                requiredStatus: .core, isCurrentTarget: isCurrentTarget, completion: completion
            )
        }
    }

    /// Discards only the confirmed snapshot. This prevents new files written
    /// by an agent while the dialog is open from joining a bulk destructive action.
    private func discardChanges(
        _ reviews: [PendingDiscard],
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let entries = reviews.map(\.entry)
        let fingerprints = Dictionary(reviews.flatMap { $0.fingerprints.map { ($0.key, $0.value) } },
                                      uniquingKeysWith: { first, _ in first })
        guard entries.allSatisfy({ $0.supportsExplicitDiscard && isCurrent($0) && hasEntry($0, in: .unstaged) }),
              (isCurrentTarget?() ?? true) else {
            cancelStaleDiscard()
            completion?(false)
            return
        }
        let intentToAdd = entries.filter(\.isIntentToAdd)
        let renames = entries.filter(\.isWorktreeRename)
        let newPaths = entries.filter(\.isUntracked).map(\.path)
        let removals = newPaths + renames.map(\.path)
        let tracked = entries.filter { !$0.isUntracked && !$0.isWorktreeRename }.map(\.path)
            + renames.compactMap(\.origPath)
        var commands: [[String]] = []
        if !tracked.isEmpty {
            commands.append(["--literal-pathspecs", "restore", "--worktree", "--"] + tracked)
        }
        if !intentToAdd.isEmpty {
            commands.append(
                ["--literal-pathspecs", "rm", "--cached", "--"]
                    + intentToAdd.map(\.path)
            )
        }

        if commands.isEmpty {
            trash(paths: removals, fingerprints: fingerprints, expectedUntrackedPaths: newPaths,
                  label: String(localized: "Discard Changes", table: "Sidebar"),
                  isCurrentTarget: isCurrentTarget, completion: completion)
        } else {
            var completedSteps: [String] = []
            if !tracked.isEmpty {
                completedSteps.append(
                    String(localized: "Restored \(tracked.count) tracked paths.", table: "Git")
                )
            }
            if !intentToAdd.isEmpty {
                completedSteps.append(
                    String(localized: "Removed \(intentToAdd.count) intent-to-add index entries.", table: "Git")
                )
            }
            perform(label: String(localized: "Discard all changes", table: "Git"), commands: commands,
                    requiredStatus: .core, prepare: discardPreparation(for: entries),
                    isCurrentTarget: isCurrentTarget,
                    completion: { [weak self] success in
                guard success, !removals.isEmpty else { completion?(success); return }
                self?.trash(
                    paths: removals, fingerprints: fingerprints,
                    expectedUntrackedPaths: newPaths,
                    label: String(localized: "Finish discarding all changes", table: "Git"),
                    completedBefore: completedSteps.joined(separator: "\n"),
                    isCurrentTarget: isCurrentTarget, completion: completion
                )
            })
        }
    }

    /// A file fingerprint cannot reveal a change to the index or ignore rules.
    /// Validate every newly added target before changing any tracked path or index entry.
    private func discardPreparation(for entries: [Entry]) -> (@MainActor () async -> Bool)? {
        let additions = entries.filter(\.isUntracked)
        guard !additions.isEmpty else { return nil }
        let root = repoRoot
        let backend = backend
        return {
            let status = await GitCommandExecution.run(
                Self.discardStatusArguments(for: additions.map(\.path)), in: root, backend: backend
            )
            guard status.status == 0 else { return false }
            let live = Self.parseStatus(status.stdout).entries
            let unstagedAdditions = Set(live.filter(\.isUntracked).map {
                DiscardAddition(path: $0.path, intentToAdd: $0.isIntentToAdd)
            })
            return additions.allSatisfy {
                unstagedAdditions.contains(DiscardAddition(path: $0.path, intentToAdd: $0.isIntentToAdd))
            }
        }
    }

    private nonisolated struct DiscardAddition: Hashable {
        let path: String
        let intentToAdd: Bool
    }

    private nonisolated static func discardStatusArguments(for paths: [String]) -> [String] {
        ["--literal-pathspecs", "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--"] + paths
    }

    private nonisolated static func canRemoveReviewedUntracked(
        _ paths: [String], in repository: String, backend: WorkspaceBackend, branch: String?, headOID: String?
    ) async -> Bool {
        let status = await GitCommandExecution.run(discardStatusArguments(for: paths),
                                                   in: repository, backend: backend)
        guard status.status == 0 else { return false }
        let live = parseStatus(status.stdout)
        guard live.branch == branch, live.headOID == headOID else { return false }
        let untracked = Set(live.entries.filter { $0.staged == "?" }.map(\.path))
        return Set(paths).isSubset(of: untracked)
    }

    func cancelStaleDiscard() {
        failImmediately(String(localized: "Files changed while the confirmation was open. Review them and try again.", table: "Git"))
    }

    // MARK: - Commit and remote operations

    private enum RequiredStatus { case core, references, history, stashes }

    private func requireStatus(
        _ requirement: RequiredStatus, completion: (@MainActor (Bool) -> Void)? = nil
    ) -> Bool {
        let verified: Bool = switch requirement {
        case .core: canUseCurrentStatus
        case .references: canUseCurrentReferences
        case .history: canUseCurrentHistory
        case .stashes: canUseCurrentStashes
        }
        guard verified else {
            failImmediately(String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git"), completion: completion)
            return false
        }
        return true
    }

    var canCommit: Bool {
        isRepo && canUseCurrentStatus && !isBusy && mergeEntries.isEmpty
            && (!stagedEntries.isEmpty || willStageForCommit)
            && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canAmend: Bool {
        isRepo && canUseCurrentStatus && !isBusy && hasHead && mergeEntries.isEmpty
            && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var willStageForCommit: Bool {
        stagedEntries.isEmpty && !changedEntries.isEmpty && repositoryOperation == nil
    }

    var defaultCommitTitle: String {
        if !stagedEntries.isEmpty { return String(localized: "Commit Staged", table: "Sidebar") }
        if willStageForCommit { return String(localized: "Commit All Changes", table: "Sidebar") }
        return String(localized: "Commit", table: "Sidebar")
    }

    func commit(
        message: String,
        amend: Bool = false
    ) {
        guard !amend || hasHead else {
            failImmediately(String(localized: "There is nothing staged to commit", table: "Git"))
            return
        }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failImmediately(String(localized: "Enter a commit message", table: "Git"))
            return
        }
        guard amend || !changedEntries.isEmpty || !stagedEntries.isEmpty else {
            failImmediately(String(localized: "There are no changes to commit.", table: "Git"))
            return
        }

        let expectedStaging = amend ? nil : !stagedEntries.isEmpty
        let idleGitDirectory: String?
        if expectedStaging == false {
            guard willStageForCommit,
                  case .repository(let status, _) = cachedStatusByRoot[scopedRoot],
                  let gitDirectory = status.gitDirectory else {
                failImmediately(Self.smartCommitChangedMessage)
                return
            }
            idleGitDirectory = gitDirectory
        } else {
            idleGitDirectory = nil
        }
        let stagesWorktree = idleGitDirectory != nil
        var commitArgs = ["commit"]
        if amend { commitArgs.append("--amend") }
        commitArgs += ["-m", trimmed]
        let commands = stagesWorktree ? [["add", "-A"], commitArgs] : [commitArgs]
        let label: String = if amend {
            String(localized: "Amend commit", table: "Git")
        } else {
            defaultCommitTitle
        }
        let draftKey = commitDraftKey
        perform(label: label, commands: commands, requiredStatus: .core,
                commitPreflight: (expectedStaging, stagesWorktree, idleGitDirectory), completion: { [weak self] success in
            if success, let self, let draftKey,
               self.commitMessagesByRepository[draftKey] == message {
                self.commitMessagesByRepository[draftKey] = ""
            }
        })
    }

    private nonisolated static var smartCommitChangedMessage: String {
        String(localized: "Git is already in the middle of an operation. Review the changes before committing.", table: "Git")
    }

    func fetch() {
        guard !remotes.isEmpty else {
            failImmediately(String(localized: "No Git remote is configured", table: "Git"))
            return
        }
        perform(
            label: String(localized: "Fetch", table: "Git"),
            commands: [["fetch", "--all", "--prune"]],
            requiresStableHead: false
        )
    }

    func pull(
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard hasUpstream else {
            failImmediately(String(localized: "This branch has no upstream to pull from", table: "Git"),
                            completion: completion)
            return
        }
        perform(
            label: String(localized: "Pull", table: "Git"),
            commands: [["pull", "--ff-only"]],
            requiresStableUpstream: true,
            prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion
        )
    }

    func push() {
        guard hasUpstream else {
            failImmediately(String(localized: "This branch has no upstream to push to", table: "Git"))
            return
        }
        perform(label: String(localized: "Push", table: "Git"), commands: [["push"]], requiresStableUpstream: true)
    }

    func publish(to remote: String) {
        guard branch != "detached HEAD" else {
            failImmediately(String(localized: "Create or switch to a branch before publishing detached HEAD", table: "Git"))
            return
        }
        guard remotes.contains(remote) else {
            failImmediately(String(localized: "The selected Git remote is no longer available", table: "Git"))
            return
        }
        perform(
            label: String(localized: "Publish branch to \(remote)", table: "Git"),
            commands: [["push", "-u", remote, "HEAD"]]
        )
    }

    // MARK: - Branches, stash, and repository setup

    func switchBranch(
        to name: String, expectedOID: String,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !name.isEmpty, name != branch else {
            completion?(name == branch)
            return
        }
        guard refsByName["refs/heads/" + name]?.oid == expectedOID else {
            failImmediately(
                String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git"),
                completion: completion
            )
            return
        }
        perform(
            label: String(localized: "Switch to \(name)", table: "Git"),
            commands: [["switch", "--", name]],
            preflight: [["check-ref-format", "--branch", name]],
            expectedRef: (name: "refs/heads/" + name, oid: expectedOID),
            prepare: prepare, isCurrentTarget: isCurrentTarget,
            completion: completion
        )
    }

    nonisolated enum BranchPushMode: String, CaseIterable, Sendable {
        case normal, forceWithLease, force
    }

    func preferredPushRemote(for name: String?) async -> String? {
        guard canUseCurrentReferences else { return nil }
        let available = remotes
        guard !available.isEmpty else { return nil }
        let generation = contextGeneration
        let result = await GitCommandExecution.run(
            ["config", "--null", "--get-regexp", "^(branch\\..*\\.(pushremote|remote)|remote\\.pushdefault)$"],
            in: repoRoot, backend: backend
        )
        guard generation == contextGeneration, canUseCurrentReferences else { return nil }
        var config: [String: String] = [:]
        if result.status == 0 {
            for pair in result.stdout.split(separator: "\0") {
                guard let boundary = pair.firstIndex(of: "\n") else { continue }
                config[String(pair[..<boundary])] = String(pair[pair.index(after: boundary)...])
            }
        }
        let keys: [String] = name.map { ["branch.\($0).pushremote", "branch.\($0).remote"] } ?? []
        return (keys + ["remote.pushdefault"]).compactMap { config[$0] }
            .first(where: available.contains)
            ?? (available.contains("origin") ? "origin" : available.first)
    }

    func referenceOID(named reference: String, target: ActionTarget) async -> String? {
        guard isCurrent(target, requiresStableHead: false) else { return nil }
        let generation = contextGeneration
        let result = await GitCommandExecution.run(
            ["show-ref", "--verify", "--hash", reference], in: repoRoot, backend: backend
        )
        guard generation == contextGeneration,
              isCurrent(target, requiresStableHead: false) else { return nil }
        guard result.status == 0 else {
            failImmediately(result.stderr.isEmpty
                ? String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git")
                : result.stderr)
            return nil
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func trackingRemotes(for name: String) -> [String] {
        remotes.filter { remote in
            let ref = refsByName["refs/remotes/\(remote)/\(name)"]
            return ref != nil && ref?.symbolic == nil
        }
    }

    func createBranch(
        named name: String, at hash: String?, checkout: Bool, replacing expectedOID: String?,
        target: ActionTarget,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target, requiresStableHead: checkout) else {
            failImmediately(String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git"), completion: completion)
            return
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            failImmediately(String(localized: "Enter a branch name", table: "Git"), completion: completion)
            return
        }
        let start = hash ?? "HEAD"
        let commands: [[String]]
        if expectedOID != nil {
            commands = [["branch", "-f", "--", name, start]]
                + (checkout ? [["switch", "--", name]] : [])
        } else if checkout {
            commands = [["switch", "-c", name, "--", start]]
        } else {
            commands = [["branch", "--", name, start]]
        }
        perform(label: String(localized: "Create branch \(name)", table: "Git"),
                commands: commands, requiresStableHead: checkout,
                preflight: [["check-ref-format", "--branch", name]],
                expectedRef: expectedOID.map { (name: "refs/heads/" + name, oid: $0) },
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func renameBranch(
        from oldName: String, to newName: String, target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let name = "refs/heads/" + oldName
        guard isCurrent(target, requiresStableHead: false), let ref = refsByName[name] else {
            failImmediately(String(localized: "The selected branch no longer exists.", table: "Git"), completion: completion)
            return
        }
        perform(label: String(localized: "Rename branch \(oldName)", table: "Git"),
                commands: [["branch", "-m", "--", oldName, newName]], requiresStableHead: false,
                preflight: [["check-ref-format", "--branch", newName]],
                expectedRef: (name, ref.oid), completion: completion)
    }

    func deleteBranch(
        _ name: String, force: Bool, remoteNames: [String], target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let full = "refs/heads/" + name
        guard isCurrent(target, requiresStableHead: false), let ref = refsByName[full],
              name != branch, remoteNames.allSatisfy({ trackingRemotes(for: name).contains($0) }) else {
            failImmediately(String(localized: "The selected branch no longer exists.", table: "Git"), completion: completion)
            return
        }
        let commands = [["branch", force ? "-D" : "-d", "--", name]]
            + remoteNames.map { ["push", $0, "--delete", full] }
        perform(label: String(localized: "Delete branch \(name)", table: "Git"),
                commands: commands, requiresStableHead: false,
                expectedRef: (full, ref.oid), continueAfterFirstSuccess: true,
                completion: completion)
    }

    func createWorktree(
        for branchName: String, at path: String, expectedOID: String, target: ActionTarget,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let validPath = path.hasPrefix("/") || (
            path.count >= 3 && path.first?.isLetter == true && path.dropFirst().hasPrefix(":/")
        )
        guard isCurrent(target), canCreateWorktree(for: branchName),
              refsByName["refs/heads/" + branchName]?.oid == expectedOID,
              validPath, !path.contains("\0"), path != repoRoot else {
            failImmediately(String(localized: "The branch, repository, or worktree path changed. Review and try again.", table: "Git"),
                            completion: completion)
            return
        }
        perform(label: String(localized: "Create Worktree", table: "Git"),
                commands: [["worktree", "add", "--", path, branchName]],
                expectedRef: ("refs/heads/" + branchName, expectedOID),
                expectedVacantWorktreeBranch: branchName,
                isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func removeWorktree(
        _ selected: WorktreeLocation, target: ActionTarget,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target), hasCurrentWorktrees, canUseCurrentReferences,
              !selected.isMain, !selected.isLocked, !selected.isPrunable,
              worktreeLocations.contains(selected) else {
            failImmediately(String(localized: "The selected Worktree is unavailable or protected. Refresh and try again.", table: "Git"),
                            completion: completion)
            return
        }
        perform(label: String(localized: "Remove Worktree", table: "Git"),
                commands: [["worktree", "remove", "--", selected.path]],
                expectedWorktree: selected,
                isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func pushBranch(
        _ name: String, remotes selected: [String], setUpstream: Bool,
        mode: BranchPushMode, target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let full = "refs/heads/" + name
        guard isCurrent(target, requiresStableHead: false), let ref = refsByName[full],
              !selected.isEmpty, selected.allSatisfy(remotes.contains) else {
            failImmediately(String(localized: "The selected branch or remote is no longer available.", table: "Git"), completion: completion)
            return
        }
        let commands = selected.map { remote in
            var args = ["push"]
            if setUpstream { args.append("-u") }
            switch mode {
            case .normal: break
            case .forceWithLease: args.append("--force-with-lease")
            case .force: args.append("--force")
            }
            args += [remote, full + ":" + full]
            return args
        }
        perform(label: String(localized: "Push branch \(name)", table: "Git"),
                commands: commands, requiresStableHead: false,
                expectedRef: (full, ref.oid), completion: completion)
    }


    private func isSelectedRemoteBranchCurrent(
        _ selected: RemoteBranchTarget, target: ActionTarget
    ) -> Bool {
        guard isCurrent(target, requiresStableHead: false),
              let actual = remoteBranch(named: selected.remote + "/" + selected.branch)
        else { return false }
        return actual.remote == selected.remote && actual.branch == selected.branch
            && actual.oid == selected.oid
    }

    func checkoutRemoteBranch(
        _ selected: RemoteBranchTarget, localName: String,
        checkoutExistingAndPull: Bool, target: ActionTarget,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isSelectedRemoteBranchCurrent(selected, target: target) else {
            failImmediately(String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git"),
                            completion: completion)
            return
        }
        let localName = localName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !localName.isEmpty else {
            failImmediately(String(localized: "Enter a branch name", table: "Git"), completion: completion)
            return
        }
        let trackingRef = "refs/remotes/" + selected.remote + "/" + selected.branch
        let serverRef = "refs/heads/" + selected.branch
        let commands: [[String]]
        if checkoutExistingAndPull {
            commands = [["switch", "--", localName],
                        ["pull", "--no-edit", selected.remote, serverRef]]
        } else {
            commands = [["switch", "-c", localName, "--track", trackingRef]]
        }
        perform(label: String(localized: "Checkout Remote Branch", table: "Git"),
                commands: commands,
                preflight: [["check-ref-format", "--branch", localName]],
                expectedRef: (trackingRef, selected.oid),
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func fetchIntoLocalBranch(
        _ selected: RemoteBranchTarget, force: Bool, destinationOID: String, target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let localRef = "refs/heads/" + selected.branch
        guard isSelectedRemoteBranchCurrent(selected, target: target),
              refsByName[localRef] != nil, selected.branch != branch else {
            failImmediately(String(localized: "The selected branch or remote is no longer available.", table: "Git"),
                            completion: completion)
            return
        }
        let commands = [["fetch"] + (force ? ["-f"] : [])
                        + [selected.remote, "refs/heads/" + selected.branch + ":" + localRef]]
        perform(label: String(localized: "Fetch into Local Branch", table: "Git"),
                commands: commands, requiresStableHead: false,
                expectedRef: (localRef, destinationOID),
                completion: completion)
    }

    func pullRemoteBranch(
        _ selected: RemoteBranchTarget, noFastForward: Bool, squash: Bool,
        target: ActionTarget,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isSelectedRemoteBranchCurrent(selected, target: target) else {
            failImmediately(String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git"),
                            completion: completion)
            return
        }
        let options = squash ? ["--squash"] : (noFastForward ? ["--no-ff"] : [])
        perform(label: String(localized: "Pull Remote Branch", table: "Git"),
                commands: [["pull", "--no-edit"] + options
                           + [selected.remote, "refs/heads/" + selected.branch]],
                squashMessage: squash ? "Merge branch '\(selected.remote)/\(selected.branch)'" : nil,
                expectedRef: ("refs/remotes/" + selected.remote + "/" + selected.branch, selected.oid),
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func deleteRemoteBranch(
        _ selected: RemoteBranchTarget, target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isSelectedRemoteBranchCurrent(selected, target: target) else {
            failImmediately(String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git"),
                            completion: completion)
            return
        }
        perform(label: String(localized: "Delete Remote Branch", table: "Git"),
                commands: [["push", selected.remote, "--delete", "refs/heads/" + selected.branch]],
                requiresStableHead: false,
                expectedRef: ("refs/remotes/" + selected.remote + "/" + selected.branch, selected.oid),
                completion: completion)
    }

    /// The Git object is captured before the save sheet opens, so a later
    /// branch movement cannot quietly change the downloaded archive.
    func createArchive(
        reference: String, objectOID: String,
        destination: URL, target: ActionTarget
    ) async {
        guard requireStatus(.references) else { return }
        guard isCurrent(target, requiresStableHead: false),
              refsByName[reference]?.oid == objectOID, !isBusy,
              destination.isFileURL else {
            failImmediately(String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git"))
            return
        }
        let operationID = UUID()
        let generation = contextGeneration
        let panelIdentity = panelTargetIdentity
        let root = repoRoot
        let backend = backend
        lastError = nil
        let operationScope = beginOperation(Operation(id: operationID,
                              label: String(localized: "Create Archive", table: "Git"),
                              state: .running, output: "", startedAt: Date(), finishedAt: nil))
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.contextGeneration == generation
                && self.panelTargetIdentity == panelIdentity
                && self.runningOperationID == operationID
                && self.isCurrent(target, requiresStableHead: false)
        }
        let result = await Task.detached(priority: .userInitiated) { () async -> (error: String?, output: String) in
            let temporary = destination.deletingLastPathComponent()
                .appendingPathComponent(".bailey-archive-" + UUID().uuidString + ".zip")
            var remoteFolder: String?
            var output = ""
            var error: String?
            var destinationSaved = false
            do {
                guard await current() else {
                    throw NSError(domain: "BaileyGitArchive", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git")
                    ])
                }
                let live = await GitCommandExecution.run(
                    ["show-ref", "--verify", "--hash", reference], in: root, backend: backend
                )
                guard live.status == 0,
                      live.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == objectOID else {
                    throw NSError(domain: "BaileyGitArchive", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git")
                    ])
                }

                var archiveOutput = temporary.path
                if !(backend is LocalWorkspaceBackend) {
                    let created = try await backend.run(
                        argv: ["mktemp", "-d", "/tmp/bailey-archive-XXXXXXXX"],
                        cwd: nil, env: nil, stdin: nil, timeout: 25
                    )
                    let folder = String(decoding: created.stdout, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard created.status == 0, folder.hasPrefix("/tmp/bailey-archive-"),
                          !folder.contains("\n"), !folder.contains("\r") else {
                        throw NSError(domain: "BaileyGitArchive", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: String(decoding: created.stderr, as: UTF8.self)
                        ])
                    }
                    remoteFolder = folder
                    archiveOutput = folder + "/archive.zip"
                }
                guard await current() else {
                    throw NSError(domain: "BaileyGitArchive", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git")
                    ])
                }
                let archived = await GitCommandExecution.run(
                    ["archive", "--format=zip", "-o", archiveOutput, objectOID],
                    in: root, backend: backend
                )
                guard archived.status == 0 else {
                    throw NSError(domain: "BaileyGitArchive", code: 3, userInfo: [
                        NSLocalizedDescriptionKey: archived.stderr
                    ])
                }
                output = "$ git archive --format=zip " + reference
                if remoteFolder != nil {
                    let maximumSize = 64 * 1024 * 1024
                    let data = try await backend.read(path: archiveOutput, maxBytes: maximumSize)
                    try data.write(to: temporary, options: .atomic)
                }
                guard await current() else {
                    throw NSError(domain: "BaileyGitArchive", code: 4, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git")
                    ])
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
                } else {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }
                destinationSaved = true
            } catch WorkspaceError.tooLarge {
                error = String(localized: "Remote archive exceeds the 64 MiB transfer limit.", table: "Git")
            } catch let failure {
                error = failure.localizedDescription
            }
            if let remoteFolder {
                do { try await backend.delete(paths: [remoteFolder]) }
                catch let cleanupFailure {
                    let cleanup = String(localized: "Remote temporary archive could not be removed:", table: "Git")
                        + " " + remoteFolder + " (" + cleanupFailure.localizedDescription + ")"
                    let detail = destinationSaved
                        ? String(localized: "Archive saved to:", table: "Git") + " " + destination.path + "\n" + cleanup
                        : cleanup
                    error = [error, detail].compactMap { $0 }.joined(separator: "\n")
                }
            }
            try? FileManager.default.removeItem(at: temporary)
            return (error, output)
        }.value
        guard operations.finish(operationID, scope: operationScope) else { return }
        guard currentOperationScope == operationScope, contextGeneration == generation,
              panelTargetIdentity == panelIdentity else {
            if currentOperationScope == operationScope { refresh() }
            return
        }
        let finished = Date()
        if let error = result.error {
            lastError = error
            operation = Operation(id: operationID,
                label: String(localized: "Create Archive", table: "Git"),
                state: .failed(exitCode: -1), output: error,
                startedAt: operation?.startedAt ?? finished, finishedAt: finished)
        } else {
            operation = Operation(id: operationID,
                label: String(localized: "Create Archive", table: "Git"),
                state: .succeeded, output: result.output,
                startedAt: operation?.startedAt ?? finished, finishedAt: finished)
        }
        refresh()
    }

    func createTag(
        named name: String, at commitOID: String, replacing expectedOID: String?, target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target, requiresStableHead: false),
              recentCommits.contains(where: { $0.hash == commitOID }) else {
            failImmediately(String(
                localized: "Repository or commit changed; reopen the history menu and try again.",
                table: "Git"
            ), completion: completion)
            return
        }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            failImmediately(String(localized: "Enter a tag name", table: "Git"), completion: completion)
            return
        }
        let refName = "refs/tags/" + name
        let command = if let expectedOID {
            // Compare the raw tag object in the same ref transaction that replaces it.
            ["update-ref", "--no-deref", refName, commitOID, expectedOID]
        } else {
            ["tag", "--no-sign", "--", name, commitOID]
        }
        perform(
            label: String(localized: "Create tag \(name)", table: "Git"),
            commands: [command], requiresStableHead: false,
            preflight: [["check-ref-format", refName]],
            completion: completion
        )
    }

    func deleteTag(
        _ name: String, fromRemote selectedRemote: String?, target: ActionTarget,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let refName = "refs/tags/" + name
        guard isCurrent(target, requiresStableHead: false),
              let ref = refsByName[refName],
              selectedRemote.map(remotes.contains) ?? true else {
            failImmediately(String(
                localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git"
            ), completion: completion)
            return
        }
        // Delete on the selected remote first, as Git Graph does. The local
        // compare-and-delete protects a tag changed while that network call ran.
        var commands: [[String]] = []
        if let selectedRemote {
            commands.append(["push", selectedRemote, "--delete", refName])
        }
        commands.append(["update-ref", "-d", refName, ref.oid])
        perform(
            label: String(localized: "Delete tag \(name)", table: "Git"),
            commands: commands, requiresStableHead: false,
            expectedRef: (name: refName, oid: ref.oid),
            completion: completion
        )
    }

    func pushTag(
        _ name: String, to selectedRemotes: [String], target: ActionTarget,
        selectedOID: String? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let refName = "refs/tags/" + name
        guard isCurrent(target, requiresStableHead: false),
              let oid = selectedOID ?? refsByName[refName]?.oid, !selectedRemotes.isEmpty,
              selectedRemotes.allSatisfy(remotes.contains) else {
            failImmediately(String(
                localized: "The selected tag or remote is no longer available.", table: "Git"
            ), completion: completion)
            return
        }
        let commands = selectedRemotes.map {
            ["push", "--no-follow-tags", $0, refName + ":" + refName]
        }
        perform(
            label: String(localized: "Push tag \(name)", table: "Git"),
            commands: commands, requiredStatus: selectedOID == nil ? .references : .core,
            requiresStableHead: false,
            expectedRef: (name: refName, oid: oid),
            completion: completion
        )
    }

    /// Reads details only when selected, not on every status or remote SSH poll.
    func tagDetails(named name: String, target: ActionTarget) async -> TagDetails? {
        let refName = "refs/tags/" + name
        guard isCurrent(target, requiresStableHead: false),
              let selected = refsByName[refName], selected.objectType == "tag" else {
            return nil
        }
        let generation = contextGeneration
        let directory = repoRoot
        let backend = backend
        let object = await GitCommandExecution.run(
            ["cat-file", "-p", selected.oid], in: directory,
            environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
        )
        let commit = await GitCommandExecution.run(
            ["rev-parse", selected.oid + "^{commit}"], in: directory,
            environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
        )
        guard generation == contextGeneration, isCurrent(target, requiresStableHead: false),
              refsByName[refName]?.oid == selected.oid else { return nil }
        guard object.status == 0, commit.status == 0,
              let boundary = object.stdout.range(of: "\n\n") else {
            return nil
        }
        let header = String(object.stdout[..<boundary.lowerBound])
        let body = String(object.stdout[boundary.upperBound...])
        let tagger = header.split(separator: "\n").first(where: { $0.hasPrefix("tagger ") })
            .map { String($0.dropFirst("tagger ".count)) } ?? ""
        let signatureRange = body.range(of: "-----BEGIN PGP SIGNATURE-----")
            ?? body.range(of: "-----BEGIN SSH SIGNATURE-----")
        let message = signatureRange
            .map { String(body[..<$0.lowerBound]) } ?? body
        let verification: TagDetails.Verification
        if signatureRange != nil {
            let check = await GitCommandExecution.run(
                ["verify-tag", selected.oid], in: directory,
                environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
            )
            guard generation == contextGeneration, isCurrent(target, requiresStableHead: false),
                  refsByName[refName]?.oid == selected.oid else { return nil }
            verification = check.status == 0 ? .valid : .unverified
        } else {
            verification = .unsigned
        }
        return TagDetails(
            name: name, objectOID: selected.oid,
            commitOID: commit.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            tagger: tagger,
            message: message.trimmingCharacters(in: .newlines),
            verification: verification
        )
    }

    nonisolated struct FileState: Equatable, Sendable {
        let worktreeOID: String?
        let indexOID: String?
    }

    private nonisolated static func readHistoricalFileState(
        path: String, root: String, backend: WorkspaceBackend
    ) async -> FileState? {
        let index = await GitCommandExecution.run(
            ["rev-parse", "--verify", ":" + path], in: root, backend: backend
        )
        let worktree = await GitCommandExecution.run(
            ["hash-object", "--", path], in: root, backend: backend
        )
        guard [0, 128].contains(index.status), [0, 128].contains(worktree.status),
              worktree.status == 0 || worktree.stderr.contains("No such file") else { return nil }
        return FileState(
            worktreeOID: worktree.status == 0
                ? worktree.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            indexOID: index.status == 0
                ? index.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        )
    }

    func historicalFileState(_ path: String, target: ActionTarget) async -> FileState? {
        guard isCurrent(target), !isBusy else { return nil }
        let generation = contextGeneration
        let snapshot = await Self.readHistoricalFileState(
            path: path, root: target.repository, backend: backend
        )
        guard generation == contextGeneration, isCurrent(target), !isBusy else { return nil }
        return snapshot
    }

    func resetHistoricalFile(
        _ path: String, at commit: RecentCommit, target: ActionTarget,
        expectedFileState: FileState,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target), !path.isEmpty,
              recentCommits.contains(where: { $0.hash == commit.hash }),
              historicalFiles(for: commit)?.contains(where: { $0.path == path && $0.status != "D" }) == true else {
            failImmediately(String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git"),
                            completion: completion)
            return
        }
        perform(label: String(localized: "Reset File to Revision", table: "Git"),
                commands: [["--literal-pathspecs", "checkout", commit.hash, "--", path]],
                requiredStatus: .history,
                preflight: [["cat-file", "-e", commit.hash + ":" + path]],
                expectedFileState: (path, expectedFileState),
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func stash(
        message: String = "", includeUntracked: Bool = true, target: ActionTarget,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target), totalChangeCount > 0 else {
            failImmediately(String(localized: "There are no changes to stash", table: "Git"))
            return
        }
        var args = ["stash", "push"]
        if includeUntracked { args.append("--include-untracked") }
        if !message.isEmpty { args += ["--message", message] }
        perform(label: String(localized: "Stash changes", table: "Git"), commands: [args],
                requiredStatus: .core,
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func resetUncommitted(
        mode: ResetMode, target: ActionTarget,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target), hasHead, mode != .soft else { return }
        perform(label: String(localized: "Reset…", table: "Git"),
                commands: [["reset", "--" + mode.rawValue, "HEAD"]],
                requiredStatus: .core,
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func cleanUntracked(
        includeDirectories: Bool, target: ActionTarget,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target) else { return }
        perform(label: String(localized: "Clean…", table: "Git"),
                commands: [["clean", includeDirectories ? "-fd" : "-f"]],
                requiredStatus: .core,
                prepare: prepare, isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func actOnStash(
        _ stash: Stash, action: StashAction, reinstateIndex: Bool = false,
        branchName: String = "", target: ActionTarget,
        expectedStashes: [Stash]? = nil,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard isCurrent(target, requiresStableHead: action != .drop),
              (stash.oid.count == 40 || stash.oid.count == 64), stash.oid.allSatisfy(\.isHexDigit),
              stash.selector.hasPrefix("stash@{"), stash.selector.hasSuffix("}"),
              Int(stash.selector.dropFirst(7).dropLast()) != nil else {
            failImmediately(String(localized: "The selected stash changed. Reopen the menu and select it again.", table: "Git"), completion: completion)
            return
        }
        let commands: [[String]]
        let preflight: [[String]]
        switch action {
        case .apply, .pop:
            commands = [["stash", action == .apply ? "apply" : "pop"]
                + (reinstateIndex ? ["--index"] : []) + [action == .apply ? stash.oid : stash.selector]]
            preflight = []
        case .drop:
            commands = [["stash", "drop", stash.selector]]
            preflight = []
        case .branch:
            let name = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.hasPrefix("-") else {
                failImmediately(String(localized: "Enter a branch name", table: "Git"), completion: completion)
                return
            }
            commands = [["stash", "branch", name, stash.selector]]
            preflight = [["check-ref-format", "--branch", name]]
        }
        let originalStashes = expectedStashes ?? stashes
        guard originalStashes.contains(stash) else {
            failImmediately(String(localized: "The selected stash changed. Reopen the menu and select it again.", table: "Git"),
                            completion: completion)
            return
        }
        perform(label: action.title, commands: commands,
                requiredStatus: .stashes,
                requiresStableHead: action != .drop, preflight: preflight,
                expectedStashes: originalStashes,
                prepare: action == .drop ? nil : prepare,
                isCurrentTarget: isCurrentTarget, completion: completion)
    }

    func initializeRepository(completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !rootPath.isEmpty else {
            failImmediately(String(localized: "Select a project first", table: "Git"), completion: completion)
            return
        }
        perform(
            label: String(localized: "Initialize repository", table: "Git"),
            commands: [["init"]],
            directory: rootPath, requiredStatus: .core,
            completion: completion
        )
    }

    // MARK: - Operation runner

    private func validate(_ entry: Entry) -> Bool {
        guard isCurrent(entry) else {
            failImmediately(String(localized: "Repository changed; refresh and try the Git action again", table: "Git"))
            return false
        }
        return true
    }

    private func perform(
        label: String,
        commands: [[String]],
        directory: String? = nil,
        requiredStatus: RequiredStatus = .references,
        refreshKind: RefreshKind = .full,
        requiresStableHead: Bool = true,
        requiresStableUpstream: Bool = false,
        squashMessage: String? = nil,
        dropCommit: String? = nil,
        squashHistory: SquashRequest? = nil,
        terminalAction: (@MainActor () throws -> Void)? = nil,
        preflight: [[String]] = [],
        commitPreflight: (expectedStaging: Bool?, stagesWorktree: Bool, idleGitDirectory: String?)? = nil,
        expectedRef: (name: String, oid: String)? = nil,
        expectedWorktree: WorktreeLocation? = nil, expectedVacantWorktreeBranch: String? = nil,
        operationWorktree: WorktreeLocation? = nil,
        requiresCleanWorktree: Bool = false,
        expectedFileState: (path: String, state: FileState)? = nil,
        expectedStashes: [Stash]? = nil,
        continueAfterFirstSuccess: Bool = false,
        hunkMutation: GitDiffHunk.Request? = nil,
        prepare: (@MainActor () async -> Bool)? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard requireStatus(requiredStatus, completion: completion) else { return }
        if !canUseCurrentStatus || (directory == nil && !isRepo) {
            failImmediately(
                String(localized: "Repository changed; review the current directory and try the Git action again.", table: "Git"),
                completion: completion
            )
            return
        }
        let dir = directory ?? repoRoot
        let generation = contextGeneration
        let expectedPanelTarget = panelTargetIdentity
        let validationRoot = rootPath
        let worktreeListRoot = repoRoot
        let expectedRepositoryRoot = directory == nil && isRepo ? repoRoot : nil
        let expectedHeadOID = operationWorktree?.headOID ?? headOID
        let expectedBranch = operationWorktree.map { $0.branch ?? "detached HEAD" } ?? branch
        let expectedUpstream = upstream
        guard !dir.isEmpty, !isBusy,
              (!commands.isEmpty || terminalAction != nil || squashHistory != nil || hunkMutation != nil) else {
            completion?(false)
            return
        }

        let operationID = UUID()
        invalidateStatusRefresh()
        lastError = nil
        let permitsReads = terminalAction == nil && squashHistory == nil && hunkMutation == nil
            && commands.allSatisfy { ["fetch", "push"].contains($0.first ?? "") }
        let operationScope = beginOperation(Operation(
            id: operationID,
            label: label,
            state: .running,
            output: "",
            startedAt: Date(),
            finishedAt: nil
        ), permitsReads: permitsReads)

        let backend = backend
        Task { [weak self, operations] in
            let isCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.contextGeneration == generation
                    && self.panelTargetIdentity == expectedPanelTarget
                    && self.runningOperationID == operationID
                    && (isCurrentTarget?() ?? true)
            }
            let fileUnchanged: Bool
            if let expectedFileState {
                fileUnchanged = await Self.readHistoricalFileState(
                    path: expectedFileState.path, root: dir, backend: backend
                ) == expectedFileState.state
            } else {
                fileUnchanged = true
            }
            let prepared: Bool
            if fileUnchanged {
                prepared = await prepare?() ?? true
            } else {
                prepared = false
            }
            let preparedFileState: FileState?
            if let expectedFileState, prepared {
                preparedFileState = await Self.readHistoricalFileState(
                    path: expectedFileState.path, root: dir, backend: backend
                )
            } else {
                preparedFileState = nil
            }
            let batch = await Task.detached(priority: .userInitiated) {
                var transcript: [String] = []
                var failureCode: Int32?
                var failureMessage: String?
                var failedCommand: [String]?
                var gitError: String?
                let staleMessage = String(localized: "The Git action target changed or edits could not be saved. No further Git commands were run.", table: "Git")
                let fileChangedMessage = String(localized:
                    "The selected file changed since the confirmation opened. Review it and try again.", table: "Git")
                guard fileUnchanged else {
                    return CommandBatchResult(output: fileChangedMessage, failureCode: -1,
                                              failureMessage: fileChangedMessage)
                }
                guard prepared, await isCurrent() else {
                    return CommandBatchResult(output: staleMessage, failureCode: -1, failureMessage: staleMessage)
                }

                if let expectedRepositoryRoot {
                    guard await Self.resolveRepositoryRoot(
                        in: validationRoot, backend: backend
                    ) == expectedRepositoryRoot else {
                        let message = String(localized: "Repository changed before the Git action could run. Review the current changes and try again.", table: "Git")
                        return CommandBatchResult(
                            output: message, failureCode: -1, failureMessage: message
                        )
                    }
                    if let gitDirectory = commitPreflight?.idleGitDirectory {
                        do {
                            if try await Self.detectRepositoryOperation(gitDirectory: gitDirectory, backend: backend) != nil {
                                let message = Self.smartCommitChangedMessage
                                return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                            }
                        } catch {
                            let message = error.localizedDescription
                            return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                        }
                    }
                    if requiresStableHead {
                        let liveStatus = await GitCommandExecution.run(
                            ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=no"],
                            in: expectedRepositoryRoot,
                            backend: backend
                        )
                        let live = liveStatus.status == 0
                            ? Self.parseStatus(liveStatus.stdout)
                            : nil
                        guard let live,
                              live.headOID == expectedHeadOID,
                              live.branch == expectedBranch,
                              !requiresStableUpstream || live.upstream == expectedUpstream else {
                            let message = requiresStableUpstream
                                ? String(localized: "Branch, HEAD, or upstream changed before the Git action could run. Review the current changes and try again.", table: "Git")
                                : String(localized: "Branch or HEAD changed before the Git action could run. Review the current changes and try again.", table: "Git")
                            return CommandBatchResult(
                                output: message, failureCode: -1, failureMessage: message
                            )
                        }
                        if let commitPreflight {
                            let hasStaged = live.entries.contains(where: \.isStaged)
                            let message: String?
                            if live.entries.contains(where: \.isConflict) {
                                message = String(localized: "Resolve before committing", table: "Git")
                            } else if let expected = commitPreflight.expectedStaging, expected != hasStaged {
                                message = String(localized: "Staged changes changed before committing. Review them and try again.", table: "Git")
                            } else {
                                message = nil
                            }
                            if let message {
                                return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                            }
                        }
                    }
                }

                if let expectedRef {
                    let actual = await GitCommandExecution.run(
                        ["show-ref", "--verify", "--hash", expectedRef.name], in: dir, backend: backend
                    )
                    guard actual.status == 0,
                          actual.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == expectedRef.oid else {
                        let message = String(localized: "The selected Git reference changed. Reopen the menu and try again.", table: "Git")
                        return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                    }
                }
                if expectedWorktree != nil || expectedVacantWorktreeBranch != nil
                    || operationWorktree != nil {
                    let list = await GitCommandExecution.run(
                        ["worktree", "list", "--porcelain", "-z"],
                        in: operationWorktree == nil ? dir : worktreeListRoot, backend: backend
                    )
                    guard list.status == 0, let locations = Self.parseWorktreeList(list.stdout) else {
                        let message = String(localized: "Could not verify the current Worktree list. Nothing was changed.", table: "Git")
                        return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                    }
                    if let branch = expectedVacantWorktreeBranch,
                       locations.contains(where: { $0.branch == branch }) {
                        let message = String(localized: "The branch is already checked out in another Worktree.", table: "Git")
                        return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                    }
                    if let operationWorktree {
                        guard !operationWorktree.isPrunable, !operationWorktree.isLocked,
                              locations.contains(operationWorktree) else {
                            let message = String(localized: "The selected Worktree changed. Reopen Git Graph and try again.", table: "Git")
                            return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                        }
                        let status = await GitCommandExecution.run(
                            ["status", "--porcelain=v2", "--branch", "-z",
                             requiresCleanWorktree ? "--untracked-files=all" : "--untracked-files=no"],
                            in: dir, backend: backend
                        )
                        let live = status.status == 0 ? Self.parseStatus(status.stdout) : nil
                        guard let live, live.headOID == operationWorktree.headOID,
                              live.branch == (operationWorktree.branch ?? "detached HEAD"),
                              !requiresCleanWorktree || live.entries.isEmpty else {
                            let message = String(localized: "The selected Worktree changed or is not clean enough for this operation.", table: "Git")
                            return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                        }
                    }
                    if let expectedWorktree {
                        guard !expectedWorktree.isMain, !expectedWorktree.isLocked,
                              !expectedWorktree.isPrunable,
                              locations.contains(expectedWorktree) else {
                            let message = String(localized: "The selected Worktree changed, is locked, or is the main Worktree.", table: "Git")
                            return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                        }
                        let status = await GitCommandExecution.run(
                            ["-C", expectedWorktree.path, "status", "--porcelain=v2",
                             "--branch", "-z", "--untracked-files=all"],
                            in: dir, backend: backend
                        )
                        let live = status.status == 0 ? Self.parseStatus(status.stdout) : nil
                        guard let live, live.headOID == expectedWorktree.headOID,
                              (live.branch == "detached HEAD" ? nil : live.branch) == expectedWorktree.branch,
                              live.entries.isEmpty else {
                            let message = String(localized: "The Worktree changed or contains uncommitted files. Nothing was removed.", table: "Git")
                            return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                        }
                    }
                }
                for args in preflight {
                    guard await isCurrent() else {
                        return CommandBatchResult(output: staleMessage, failureCode: -1, failureMessage: staleMessage)
                    }
                    let validation = await GitCommandExecution.run(args, in: dir, backend: backend)
                    if validation.status != 0 {
                        let message = [validation.stderr, validation.stdout].filter { !$0.isEmpty }.joined(separator: "\n")
                        return CommandBatchResult(output: message, failureCode: validation.status,
                                                  failureMessage: message, failedCommand: args, gitError: validation.stderr)
                    }
                }
                if let dropCommit {
                    let topology = await GitCommandExecution.run(["rev-list", "--parents", "--all", "HEAD"], in: dir, backend: backend)
                    guard topology.status == 0,
                          let parents = Self.parseCommitTopology(topology.stdout),
                          Self.dropCommitPossible(dropCommit, head: expectedHeadOID, parents: parents) else {
                        let message = topology.status == 0
                            ? String(localized: "This commit cannot be dropped from the current HEAD without crossing a merge or fork.", table: "Git")
                            : topology.stderr
                        return CommandBatchResult(output: message, failureCode: topology.status == 0 ? -1 : topology.status,
                                                  failureMessage: message)
                    }
                }
                if let expectedStashes {
                    let actual = await GitCommandExecution.run(
                        Self.stashListArguments, in: dir, backend: backend
                    )
                    guard actual.status == 0,
                          Self.parseStashes(actual.stdout) == expectedStashes else {
                        let message = String(localized: "The selected stash changed. Reopen the menu and select it again.", table: "Git")
                        return CommandBatchResult(output: message, failureCode: -1, failureMessage: message)
                    }
                }
                if let expectedFileState {
                    guard let preparedFileState,
                          preparedFileState.indexOID == expectedFileState.state.indexOID,
                          await isCurrent(),
                          await Self.readHistoricalFileState(
                            path: expectedFileState.path, root: dir, backend: backend
                          ) == preparedFileState else {
                        return CommandBatchResult(output: fileChangedMessage, failureCode: -1,
                                                  failureMessage: fileChangedMessage)
                    }
                }
                if let hunkMutation {
                    let result = await DiffTab.performHunkMutation(hunkMutation, root: dir, backend: backend, isCurrent: isCurrent)
                    let output = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                    return CommandBatchResult(output: output, failureCode: result.status == 0 ? nil : result.status,
                                              failureMessage: result.status == 0 ? nil : output, gitError: result.stderr)
                }
                if let squashHistory {
                    return await Self.runSquashHistory(
                        squashHistory, in: dir, backend: backend,
                        expectedHead: expectedHeadOID, expectedBranch: expectedBranch,
                        isCurrent: isCurrent
                    )
                }
                if squashMessage != nil {
                    guard await isCurrent() else {
                        return CommandBatchResult(output: staleMessage, failureCode: -1,
                                                  failureMessage: staleMessage)
                    }
                    let baseline = await GitCommandExecution.run(
                        ["diff", "--cached", "--quiet"], in: dir, backend: backend
                    )
                    guard baseline.status == 0 else {
                        let message = baseline.status == 1
                            ? String(localized: "Commit or unstage existing staged changes before automatic Squash Merge.", table: "Git")
                            : (baseline.stderr.isEmpty
                               ? String(localized: "Unable to inspect staged changes.", table: "Git")
                               : baseline.stderr)
                        return CommandBatchResult(output: message, failureCode: baseline.status,
                                                  failureMessage: message,
                                                  failedCommand: ["diff", "--cached", "--quiet"],
                                                  gitError: baseline.stderr)
                    }
                }
                for (index, args) in commands.enumerated() {
                    guard await isCurrent() else {
                        return CommandBatchResult(output: transcript.joined(separator: "\n") + "\n" + staleMessage,
                                                  failureCode: -1, failureMessage: staleMessage)
                    }
                    transcript.append("$ git " + Self.displayCommand(args))
                    let run = await GitCommandExecution.run(args, in: dir, backend: backend)
                    let text = [run.stdout, run.stderr]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    if !text.isEmpty { transcript.append(text) }
                    if run.status != 0 {
                        let fallback = String(localized: "Git command failed", table: "Git")
                        if failureCode == nil {
                            failureCode = run.status
                            let detail = text.isEmpty ? fallback : text
                            if commitPreflight?.stagesWorktree == true, index == 1 {
                                let staged = String(localized:
                                    "Changes were staged, but Git did not report a successful commit. Review the changes before trying again.",
                                    table: "Git")
                                transcript.append(staged)
                                failureMessage = staged + "\n" + detail
                            } else {
                                failureMessage = detail
                            }
                            failedCommand = args
                            gitError = run.stderr
                        }
                        if !continueAfterFirstSuccess || index == 0 {
                            let remaining = commands.dropFirst(index + 1)
                            if !remaining.isEmpty {
                                transcript.append(String(localized: "Not attempted after failure:", table: "Git")
                                    + "\n" + remaining.map { "$ git " + Self.displayCommand($0) }.joined(separator: "\n"))
                            }
                            break
                        }
                    }
                }
                if failureCode == nil, let squashMessage {
                    guard await isCurrent() else {
                        return CommandBatchResult(output: transcript.joined(separator: "\n") + "\n" + staleMessage,
                                                  failureCode: -1, failureMessage: staleMessage)
                    }
                    let staged = await GitCommandExecution.run(["diff", "--cached", "--quiet"], in: dir, backend: backend)
                    if staged.status == 1 {
                        guard await isCurrent() else {
                            return CommandBatchResult(output: transcript.joined(separator: "\n") + "\n" + staleMessage,
                                                      failureCode: -1, failureMessage: staleMessage)
                        }
                        let args = ["commit", "-m", squashMessage]
                        transcript.append("$ git " + Self.displayCommand(args))
                        let commit = await GitCommandExecution.run(args, in: dir, backend: backend)
                        let text = [commit.stdout, commit.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                        transcript.append(text)
                        if commit.status != 0 {
                            failureCode = commit.status
                            failureMessage = text
                            failedCommand = args
                            gitError = commit.stderr
                        }
                    } else if staged.status != 0 {
                        failureCode = staged.status
                        failureMessage = staged.stderr
                        failedCommand = ["diff", "--cached", "--quiet"]
                        gitError = staged.stderr
                        transcript.append(staged.stderr)
                    }
                }
                return CommandBatchResult(
                    output: transcript.joined(separator: "\n"),
                    failureCode: failureCode,
                    failureMessage: failureMessage,
                    failedCommand: failedCommand, gitError: gitError
                )
            }.value

            guard operations.finish(operationID, scope: operationScope), let self else { return }
            guard self.currentOperationScope == operationScope,
                  self.contextGeneration == generation,
                  self.panelTargetIdentity == expectedPanelTarget,
                  self.operation?.id == operationID else {
                // The command may have completed in the old repository, but
                // success-only follow-ups (for example moving a renamed file
                // to Trash) must never continue in the newly selected context.
                completion?(false)
                if self.operation?.id == operationID { self.operation = nil }
                if self.currentOperationScope == operationScope {
                    self.invalidateStatusRefresh()
                    self.refresh()
                }
                return
            }
            // Reads started during a transfer are intermediate snapshots, not
            // the final repository state. Discard them before the final refresh.
            if permitsReads { self.invalidateStatusRefresh() }
            let finishedAt = Date()
            if let failureCode = batch.failureCode {
                self.lastError = batch.failureMessage
                self.operation = Operation(
                    id: operationID,
                    label: label,
                    state: .failed(exitCode: failureCode),
                    output: batch.output,
                    failedCommand: batch.failedCommand, gitError: batch.gitError,
                    startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
                completion?(false)
            } else {
                if let terminalAction {
                    guard isCurrentTarget?() ?? true else {
                        self.failImmediately(String(localized: "The Git action target changed. Reopen the menu and try again.", table: "Git"), completion: completion)
                        self.refresh()
                        return
                    }
                    do {
                        try terminalAction()
                    } catch {
                        self.failImmediately(error.localizedDescription, completion: completion)
                        self.refresh()
                        return
                    }
                }
                self.lastError = nil
                self.operation = Operation(
                    id: operationID,
                    label: label,
                    state: .succeeded,
                    output: batch.output.isEmpty
                        ? String(localized: "Completed successfully.", table: "Git")
                        : batch.output,
                    startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
                completion?(true)
            }
            self.refresh(kind: refreshKind)
        }
    }

    private func failImmediately(
        _ message: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !isBusy else {
            completion?(false)
            return
        }
        lastError = message
        operation = Operation(
            id: UUID(),
            label: String(localized: "Git action", table: "Git"),
            state: .failed(exitCode: -1),
            output: message,
            startedAt: Date(),
            finishedAt: Date()
        )
        completion?(false)
    }

    private func trash(
        paths: [String], fingerprints: [String: WorkspaceDiscardFingerprint], expectedUntrackedPaths: [String] = [],
        label: String, completedBefore: String? = nil,
        isCurrentTarget: (@MainActor () -> Bool)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !paths.isEmpty, !isBusy, canUseCurrentStatus,
              (isCurrentTarget?() ?? true) else { completion?(false); return }
        let base = URL(fileURLWithPath: repoRoot, isDirectory: true)
        let expectedRepositoryRoot = repoRoot
        let expectedHeadOID = headOID
        let expectedBranch = branch
        let validationRoot = rootPath
        let generation = contextGeneration
        let operationID = UUID()
        invalidateStatusRefresh()
        lastError = nil
        let operationScope = beginOperation(Operation(
            id: operationID, label: label, state: .running, output: "",
            startedAt: Date(), finishedAt: nil
        ))

        let backend = backend
        let movesToTrash = backend is LocalWorkspaceBackend
        Task { [weak self, operations] in
            let result = await Task.detached(priority: .userInitiated) {
                guard await (isCurrentTarget?() ?? true) else {
                    return TrashResult(
                        moved: [],
                        failure: String(localized: "Files changed while the confirmation was open. Review them and try again.", table: "Git")
                    )
                }
                guard await Self.resolveRepositoryRoot(
                    in: validationRoot, backend: backend
                ) == expectedRepositoryRoot else {
                    return TrashResult(
                        moved: [],
                        failure: String(localized: "Repository changed before the file action could run. Review the current changes and try again.", table: "Git")
                    )
                }
                let liveStatus = await GitCommandExecution.run(
                    ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=no"],
                    in: expectedRepositoryRoot,
                    backend: backend
                )
                let live = liveStatus.status == 0 ? Self.parseStatus(liveStatus.stdout) : nil
                guard let live,
                      live.headOID == expectedHeadOID,
                      live.branch == expectedBranch else {
                    return TrashResult(
                        moved: [],
                        failure: String(localized: "Branch or HEAD changed before the file action could run. Review the current changes and try again.", table: "Git")
                    )
                }
                let untracked = Set(expectedUntrackedPaths)
                let staleReview = String(localized: "Files changed while the confirmation was open. Review them and try again.", table: "Git")
                if !untracked.isEmpty,
                   !(await Self.canRemoveReviewedUntracked(
                    expectedUntrackedPaths, in: expectedRepositoryRoot, backend: backend,
                    branch: expectedBranch, headOID: expectedHeadOID
                   )) {
                    return TrashResult(moved: [], failure: staleReview)
                }
                var moved: [String] = []
                var failure: String?
                for path in paths {
                    // An earlier removal or concurrent Git writer can change
                    // the index or ignore rules without changing this inode.
                    if !moved.isEmpty, untracked.contains(path),
                       !(await Self.canRemoveReviewedUntracked([path], in: expectedRepositoryRoot, backend: backend,
                                                             branch: expectedBranch, headOID: expectedHeadOID)) {
                        failure = staleReview
                        break
                    }
                    guard await (isCurrentTarget?() ?? true) else {
                        failure = String(localized: "The selected Git target changed. Nothing further was deleted.", table: "Git")
                        break
                    }
                    do {
                        guard let fingerprint = fingerprints[path] else { throw WorkspaceError.changedExternally }
                        try await backend.deleteReviewed(path: base.appendingPathComponent(path).path,
                                                         matching: fingerprint)
                        moved.append(path)
                    } catch WorkspaceError.changedExternally, WorkspaceError.notFound {
                        failure = staleReview
                        break
                    } catch {
                        failure = error.localizedDescription
                        break
                    }
                }
                return TrashResult(moved: moved, failure: failure)
            }.value

            guard operations.finish(operationID, scope: operationScope), let self else {
                completion?(false)
                return
            }
            guard self.currentOperationScope == operationScope, self.contextGeneration == generation,
                  self.operation?.id == operationID else {
                completion?(false)
                if self.currentOperationScope == operationScope { self.refresh() }
                return
            }
            let finishedAt = Date()
            if let failure = result.failure {
                let completedResult = completedBefore.map { $0 + "\n" } ?? ""
                let partialResult = result.moved.isEmpty
                    ? ""
                    : "\n\n" + (movesToTrash
                        ? String(localized: "Moved to Trash before the failure:", table: "Git")
                        : String(localized: "Permanently deleted before the failure:", table: "Git"))
                        + "\n" + result.moved.joined(separator: "\n")
                let output = completedResult + failure + partialResult
                self.lastError = result.moved.isEmpty
                    ? completedResult + failure
                    : completedResult + (movesToTrash
                        ? String(localized: "\(failure) (\(result.moved.count) items were already moved to Trash.)", table: "Git")
                        : String(localized: "\(failure) (\(result.moved.count) items were already permanently deleted.)", table: "Git"))
                self.operation = Operation(
                    id: operationID, label: label, state: .failed(exitCode: -1),
                    output: output, startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
            } else {
                let output = [
                    completedBefore,
                    (movesToTrash ? String(localized: "Moved to Trash:", table: "Git")
                        : String(localized: "Permanently deleted:", table: "Git"))
                        + "\n" + result.moved.joined(separator: "\n"),
                ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                self.operation = Operation(
                    id: operationID, label: label, state: .succeeded,
                    output: output,
                    startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
            }
            completion?(result.failure == nil)
            self.refresh()
        }
    }

    /// Build the replacement Git object before changing any ref, then replay only
    /// the newer commits through Git's own rebase/recovery machinery.
    private nonisolated static func runSquashHistory(
        _ request: SquashRequest, in directory: String, backend: WorkspaceBackend,
        expectedHead: String?, expectedBranch: String?,
        isCurrent: @escaping @MainActor () -> Bool
    ) async -> CommandBatchResult {
        func failed(_ message: String, code: Int32 = -1, command: [String]? = nil) -> CommandBatchResult {
            CommandBatchResult(output: message, failureCode: code,
                               failureMessage: message, failedCommand: command)
        }
        let changed = String(localized:
            "The selected commits changed on disk. Refresh Git Graph and select them again.", table: "Git")
        let stale = String(localized:
            "The Git action target changed or edits could not be saved. No further Git commands were run.", table: "Git")
        guard let expectedHead, await isCurrent() else { return failed(stale) }

        let statusArgs = ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=no"]
        let status = await GitCommandExecution.run(statusArgs, in: directory, backend: backend)
        guard status.status == 0 else { return failed(changed) }
        let live = parseStatus(status.stdout)
        guard live.headOID == expectedHead, live.branch == expectedBranch else {
            return failed(changed)
        }
        guard live.entries.isEmpty else {
            return failed(String(localized:
                "Squash requires a clean index and working tree.", table: "Git"))
        }

        let historyArgs = ["log", "--first-parent", "--format=%H %P",
                           "--max-count=\(request.historyLimit)", "HEAD"]
        let history = await GitCommandExecution.run(historyArgs, in: directory, backend: backend)
        guard history.status == 0, let parents = parseCommitTopology(history.stdout),
              let plan = squashPlan(selected: request.selected, head: expectedHead, parents: parents)
        else { return failed(changed) }

        let oldTreeArgs = ["rev-parse", expectedHead + "^{tree}"]
        let oldTree = await GitCommandExecution.run(oldTreeArgs, in: directory, backend: backend)
        let selectedTreeArgs = ["rev-parse", plan.newest + "^{tree}"]
        let selectedTree = await GitCommandExecution.run(selectedTreeArgs, in: directory, backend: backend)
        guard oldTree.status == 0, selectedTree.status == 0 else { return failed(changed) }
        let tree = selectedTree.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        // Git's interactive squash retains the oldest commit's author.
        let authorArgs = ["log", "-1", "--format=%an%x00%ae%x00%aI", plan.oldest]
        let author = await GitCommandExecution.run(authorArgs, in: directory, backend: backend)
        let authorParts = author.stdout.split(separator: "\0", omittingEmptySubsequences: false)
        guard author.status == 0, authorParts.count == 3 else {
            return failed(String(localized: "Could not preserve the original commit author.", table: "Git"))
        }
        let authorEnvironment = [
            "GIT_AUTHOR_NAME": String(authorParts[0]),
            "GIT_AUTHOR_EMAIL": String(authorParts[1]),
            "GIT_AUTHOR_DATE": String(authorParts[2]).trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        let signing = await GitCommandExecution.run(
            ["config", "--bool", "--get", "commit.gpgsign"], in: directory, backend: backend
        )
        guard signing.status == 0 || signing.status == 1 else {
            return failed(signing.stderr.isEmpty ? changed : signing.stderr, code: signing.status)
        }
        guard await isCurrent() else { return failed(stale) }

        var createArgs = ["commit-tree", tree]
        if let parent = plan.parent { createArgs += ["-p", parent] }
        if signing.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true" {
            createArgs.append("-S")
        }
        createArgs += ["-F", "-"]
        let created = await GitCommandExecution.runData(
            createArgs, in: directory, stdin: Data(request.message.utf8),
            environment: authorEnvironment, backend: backend
        )
        let newHash = String(decoding: created.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard created.status == 0, (newHash.count == 40 || newHash.count == 64),
              newHash.allSatisfy(\.isHexDigit) else {
            let reason = created.stderr.isEmpty
                ? String(localized: "Git command failed", table: "Git") : created.stderr
            return failed(reason, code: created.status, command: createArgs)
        }
        // A failed or cancelled preflight leaves HEAD and all existing refs intact.
        guard await isCurrent() else { return failed(stale) }
        let liveStatus = await GitCommandExecution.run(statusArgs, in: directory, backend: backend)
        guard liveStatus.status == 0 else { return failed(changed) }
        let actual = parseStatus(liveStatus.stdout)
        guard actual.headOID == expectedHead, actual.branch == expectedBranch,
              actual.entries.isEmpty else { return failed(changed) }

        let replayArgs = ["rebase", "--reapply-cherry-picks", "--empty=keep",
                          "--onto", newHash, plan.newest]
        let replay = await GitCommandExecution.run(replayArgs, in: directory, backend: backend)
        let output = [replay.stdout, replay.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
        guard replay.status == 0 else {
            return failed(output.isEmpty ? String(localized: "Git command failed", table: "Git") : output,
                          code: replay.status, command: replayArgs)
        }
        let finalTree = await GitCommandExecution.run(["rev-parse", "HEAD^{tree}"],
                                                       in: directory, backend: backend)
        let count = await GitCommandExecution.run(
            ["rev-list", "--first-parent", "--count", "HEAD", "^" + newHash],
            in: directory, backend: backend
        )
        guard finalTree.status == 0, count.status == 0,
              finalTree.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                == oldTree.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
              count.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                == String(plan.newerCount) else {
            return failed(String(localized:
                "Squash finished but the resulting history did not match the selected range. Review Git history before continuing.",
                table: "Git"))
        }
        let summary = String(localized: "Squashed \(request.selected.count) commits into one.", table: "Git",
                             comment: "History rewrite completion summary.")
        return CommandBatchResult(output: summary + "\n" + output,
                                  failureCode: nil, failureMessage: nil)
    }

    private nonisolated struct CommandBatchResult: Sendable {
        let output: String
        let failureCode: Int32?
        let failureMessage: String?
        var failedCommand: [String]? = nil
        var gitError: String? = nil
    }

    private nonisolated struct TrashResult: Sendable {
        let moved: [String]
        let failure: String?
    }

    func releaseHistoryDetails() {
        pendingExpandedHistoryIDs.removeAll()
        for task in changeDetailTasks.values { task.cancel() }
        changeDetailTasks.removeAll()
        for task in historicalFileTasks.values { task.cancel() }
        historicalFileTasks.removeAll()
        for task in stashFileTasks.values { task.cancel() }
        stashFileTasks.removeAll()
        if !historicalFilesByOID.isEmpty { historicalFilesByOID = [:] }
        if !historicalChangeDetails.isEmpty { historicalChangeDetails = [:] }
        if !stashFilesByOID.isEmpty { stashFilesByOID = [:] }
    }

    private func invalidateStatusRefresh() {
        changeLineCountsRevision &+= 1
        if !changeLineStatistics.isEmpty { changeLineStatistics = [:] }
        statusRefreshTask?.cancel()
        statusRefreshTask = nil
        statusTimeoutTask?.cancel()
        statusTimeoutTask = nil
        statusRequestID &+= 1
        isRefreshing = false
        isLoadingMoreCommits = false
        pendingRefresh = nil
    }

    private nonisolated static func displayCommand(_ args: [String]) -> String {
        let safeCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_@%+=:,./-")
        )
        return args.map { arg in
            guard arg.isEmpty || arg.unicodeScalars.contains(where: { !safeCharacters.contains($0) }) else {
                return arg
            }
            return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    // MARK: - Status

    private nonisolated static let commonDirectoryArguments = ["rev-parse", "--path-format=absolute", "--git-common-dir"]

    private nonisolated static let stashListArguments = [
        "stash", "list", "-z", "--format=%gd%x00%H%x00%gs%x00%P%x00%an%x00%ct"
    ]

    nonisolated static func parseStashes(_ output: String) -> [Stash]? {
        if output.isEmpty { return [] }
        var fields = output.components(separatedBy: "\0")
        guard fields.removeLast() == "", fields.count.isMultiple(of: 6) else { return nil }
        var stashes: [Stash] = []
        for index in stride(from: 0, to: fields.count, by: 6) {
            let selector = fields[index]
            let oid = fields[index + 1]
            let parents = fields[index + 3].split(separator: " ").map(String.init)
            guard selector == "stash@{\(stashes.count)}",
                  (oid.count == 40 || oid.count == 64), oid.allSatisfy(\.isHexDigit),
                  (2...3).contains(parents.count),
                  parents.allSatisfy({ $0.count == oid.count && $0.allSatisfy(\.isHexDigit) }),
                  let timestamp = TimeInterval(fields[index + 5]) else { return nil }
            stashes.append(Stash(
                selector: selector, oid: oid, message: fields[index + 2],
                baseHash: parents[0], untrackedFilesHash: parents.count == 3 ? parents[2] : nil,
                author: fields[index + 4], date: Date(timeIntervalSince1970: timestamp)
            ))
        }
        return stashes
    }

    nonisolated static func parseGitFileChanges(
        _ output: Data, fromUntracked: Bool = false
    ) -> [RecentCommit.FileChange]? {
        if output.isEmpty { return [] }
        guard let text = String(data: output, encoding: .utf8) else { return nil }
        var tokens = text.components(separatedBy: "\0")
        guard tokens.removeLast() == "" else { return nil }
        var changes: [RecentCommit.FileChange] = []
        var index = 0
        while index < tokens.count {
            let code = tokens[index]
            guard let status = code.first, "ACDMRT".contains(status) else { return nil }
            index += 1
            let original: String?
            if status == "R" || status == "C" {
                guard index < tokens.count, !tokens[index].isEmpty else { return nil }
                original = tokens[index]
                index += 1
            } else {
                original = nil
            }
            guard index < tokens.count, !tokens[index].isEmpty else { return nil }
            changes.append(.init(
                status: status, path: tokens[index], originalPath: original,
                fromStashUntracked: fromUntracked
            ))
            index += 1
        }
        return changes
    }

    /// File details are fetched only for an expanded stash, never per status poll.
    func loadStashFiles(for stash: Stash) {
        guard isRepo, stashes.contains(stash) else { return }
        if let cached = stashFilesByOID[stash.oid] {
            switch cached {
            case .loading, .loaded: return
            case .failed: break
            }
        }
        stashFilesByOID[stash.oid] = .loading
        let generation = contextGeneration
        let root = repoRoot
        let backend = backend
        stashFileTasks[stash.oid] = Task(priority: .utility) { [weak self] in
            let state = await Self.readStashFiles(stash, root: root, backend: backend)
            guard !Task.isCancelled, let self, self.contextGeneration == generation,
                  self.repoRoot == root, self.stashes.contains(where: { $0.oid == stash.oid })
            else { return }
            self.stashFileTasks[stash.oid] = nil
            self.stashFilesByOID[stash.oid] = state
            self.drainExpandedHistoryReads()
        }
    }

    @concurrent private static func readStashFiles(
        _ stash: Stash, root: String, backend: WorkspaceBackend
    ) async -> HistoryFilesState {
        let tracked = await GitCommandExecution.runData([
            "diff", "--name-status", "-z", "--no-ext-diff", stash.baseHash, stash.oid, "--"
        ], in: root, backend: backend)
        guard tracked.status == 0,
              let trackedFiles = parseGitFileChanges(tracked.stdout) else {
            return .failed(tracked.stderr.isEmpty
                ? String(localized: "Unable to read stash changes", table: "Git")
                : tracked.stderr)
        }
        guard let untracked = stash.untrackedFilesHash else { return .loaded(trackedFiles) }
        let extra = await GitCommandExecution.runData([
            "diff-tree", "--root", "-r", "--name-status", "-z",
            "--no-commit-id", untracked, "--"
        ], in: root, backend: backend)
        guard extra.status == 0,
              let extraFiles = parseGitFileChanges(extra.stdout, fromUntracked: true) else {
            return .failed(extra.stderr.isEmpty
                ? String(localized: "Unable to read stash changes", table: "Git")
                : extra.stderr)
        }
        return .loaded(trackedFiles + extraFiles)
    }

    private func clearRepositoryState(
        preserveIdentity: Bool = false,
        preserveFailedOperation: Bool = false
    ) {
        let failedOperation = preserveFailedOperation ? operation : nil
        let failedError = preserveFailedOperation ? lastError : nil
        topLevel = ""
        isRepo = false
        branch = nil
        headOID = nil
        hasHead = true
        upstream = nil
        ahead = 0
        behind = 0
        hasUpstream = false
        clearDetails()
        if !mergeEntries.isEmpty || !stagedEntries.isEmpty || !changedEntries.isEmpty {
            changeEntriesRevision &+= 1
        }
        mergeEntries = []
        stagedEntries = []
        changedEntries = []
        statusPresentation = nil
        changeSourceCache = nil
        changeDisplayCache = nil
        graphCommitsCache = nil
        knownRemotesCache = nil
        directoryDecorations = [:]
        fileDecorations = [:]
        ignoredPaths = []
        repositoryOperation = nil
        invalidateStatusRefresh()
        gitCommonDirectoryIdentity = nil
        operation = failedOperation
        lastError = failedError
        statusError = nil
        fullDetailError = nil
        historyPageError = nil
        needsCoreVerification = false
        coreCompletedRequestID = nil
        if !preserveIdentity {
            repositoryIdentity = ""
            clearPanelNavigation()
        }
    }

    private func clearDetails() {
        hasCurrentReferences = false
        hasCurrentHistory = false
        hasCurrentStashes = false
        branches = []
        refsByName = [:]
        remotes = []
        recentCommits = []
        releaseHistoryDetails()
        hasMoreRecentCommits = false
        isLoadingMoreCommits = false
        stashes = []
        currentWorktree = nil
        otherWorktrees = []
        worktreeLocations = []
        hasCurrentWorktrees = false
    }

    private func apply(_ loadResult: StatusLoadResult, fromCache: Bool = false) {
        switch loadResult {
        case .notRepository:
            // A refresh can finish after a user action starts. Do not let a
            // transient status failure erase the active operation/result.
            if isBusy { return }
            let preserveFailure: Bool
            if let operation, case .failed = operation.state {
                preserveFailure = true
            } else {
                preserveFailure = false
            }
            clearRepositoryState(preserveFailedOperation: preserveFailure)
            return
        case .failed(let message):
            if isBusy { return }
            // A failed refresh is not evidence that the repository disappeared.
            // Keep its last successful snapshot until a refresh succeeds or the
            // selected workspace is proven to be a different/non-Git root.
            if statusError != message { statusError = message }
            if hasCurrentReferences { hasCurrentReferences = false }
            if hasCurrentHistory { hasCurrentHistory = false }
            if hasCurrentStashes { hasCurrentStashes = false }
            if hasCurrentWorktrees { hasCurrentWorktrees = false }
            return
        case .repository(let result, let presentation):
            if statusError != nil { statusError = nil }
            applyRepository(result, presentation: presentation.rebound(
                to: contextGeneration, verified: !fromCache
            ), verified: !fromCache)
        }
    }

    private func applyHistory(_ history: StatusHistory) {
        if recentCommits != history.commits {
            let oldParents = Dictionary(uniqueKeysWithValues: recentCommits.map { ($0.hash, $0.parentHashes) })
            let newParents = Dictionary(uniqueKeysWithValues: history.commits.map { ($0.hash, $0.parentHashes) })
            let details = Set(historicalFilesByOID.keys).union(changeDetailTasks.keys)
                .union(historicalChangeDetails.keys)
            let invalid = details.filter { newParents[$0] == nil || oldParents[$0] != newParents[$0] }
            for oid in invalid { releaseHistoricalFiles(oid) }
            recentCommits = history.commits
            let removed = Set(oldParents.keys).subtracting(newParents.keys)
            if !expandedCommitIDs.isDisjoint(with: removed) {
                expandedCommitIDs.subtract(removed)
            }
            // If a shallow boundary changes a still-expanded commit, reread
            // only its displayed details, not every historical file.
            loadHistoryFiles(for: Set(invalid).intersection(expandedCommitIDs))
        }
        if hasMoreRecentCommits != history.hasMore { hasMoreRecentCommits = history.hasMore }
        if !hasCurrentHistory { hasCurrentHistory = true }
    }

    private func applyRepository(_ result: StatusResult, presentation: StatusPresentation, verified: Bool) {
        if needsCoreVerification { needsCoreVerification = false }
        if result.detailsCompleted {
            if fullDetailError != result.detailError { fullDetailError = result.detailError }
            if historyPageError != nil { historyPageError = nil }
            if result.coreMetadata == nil, hasCurrentReferences { hasCurrentReferences = false }
        }
        let storageChanged = gitCommonDirectoryIdentity != nil
            && gitCommonDirectoryIdentity != result.gitCommonDirectoryIdentity
        let changed = storageChanged || repositoryIdentity != result.topLevel || headOID != result.headOID
            || branch != result.branch || repositoryOperation != result.repositoryOperation
            || (result.coreMetadata.map { $0.refsByName != refsByName || $0.remotes != remotes } ?? false)
        if changed {
            hasCurrentReferences = false
            hasCurrentHistory = false
            hasCurrentStashes = false
            hasCurrentWorktrees = false
        }
        if repositoryIdentity != result.topLevel {
            clearPanelNavigation()
            clearDetails()
            ignoredPaths = []
        }
        if storageChanged {
            operation = nil
            lastError = nil
        }
        if !isRepo { isRepo = true }
        gitCommonDirectoryIdentity = result.gitCommonDirectoryIdentity
        if let active = operations.byRepository[currentOperationScope], active.owner == operationOwner {
            operation = active.operation
        }
        if branch != result.branch { branch = result.branch }
        if headOID != result.headOID { headOID = result.headOID }
        if hasHead != result.hasHead { hasHead = result.hasHead }
        if upstream != result.upstream { upstream = result.upstream }
        if ahead != result.ahead { ahead = result.ahead }
        if behind != result.behind { behind = result.behind }
        if hasUpstream != (result.upstream != nil) { hasUpstream = result.upstream != nil }
        if repositoryOperation != result.repositoryOperation { repositoryOperation = result.repositoryOperation }
        if topLevel != result.topLevel { topLevel = result.topLevel }
        if repositoryIdentity != result.topLevel { repositoryIdentity = result.topLevel }
        let current = WorktreeChanges(
            path: result.topLevel,
            branch: result.branch == "detached HEAD" ? nil : result.branch,
            headOID: result.headOID, entries: result.entries, isCurrent: true
        )
        if verified {
            reconcileWorktreeFolders(current, presentation: presentation)
            for worktree in result.worktrees ?? [] { reconcileWorktreeFolders(worktree) }
        }
        if currentWorktree != current { currentWorktree = current }
        if let worktrees = result.worktrees, otherWorktrees != worktrees {
            otherWorktrees = worktrees
        }
        if let locations = result.worktreeLocations {
            if worktreeLocations != locations { worktreeLocations = locations }
            if !hasCurrentWorktrees { hasCurrentWorktrees = true }
        } else if result.detailsCompleted, hasCurrentWorktrees {
            hasCurrentWorktrees = false
        }
        if let core = result.coreMetadata {
            if branches != core.branches { branches = core.branches }
            if refsByName != core.refsByName { refsByName = core.refsByName }
            if remotes != core.remotes { remotes = core.remotes }
            if !hasCurrentReferences { hasCurrentReferences = true }
        }
        if let history = result.history { applyHistory(history) }
        if let freshStashes = result.stashes {
            let removed = Set(stashes.map(\.id)).subtracting(freshStashes.map(\.id))
            if !expandedCommitIDs.isDisjoint(with: removed) { expandedCommitIDs.subtract(removed) }
            if stashes != freshStashes { stashes = freshStashes }
            if !hasCurrentStashes { hasCurrentStashes = true }
            let liveStashOIDs = Set(freshStashes.map(\.oid))
            for oid in stashFileTasks.keys.filter({ !liveStashOIDs.contains($0) }) {
                stashFileTasks.removeValue(forKey: oid)?.cancel()
            }
            let surviving = stashFilesByOID.filter { liveStashOIDs.contains($0.key) }
            if stashFilesByOID != surviving { stashFilesByOID = surviving }
        }
        if result.detailsCompleted {
            if hasCurrentHistory != (result.history != nil) {
                hasCurrentHistory = result.history != nil
            }
            if hasCurrentStashes != (result.stashes != nil) {
                hasCurrentStashes = result.stashes != nil
            }
        }
        if presentation.decorations != fileDecorations {
            directoryDecorations = presentation.directoryDecorations
            fileDecorations = presentation.decorations
        }
        if result.ignoredLoaded, ignoredPaths != result.ignoredPaths {
            ignoredPaths = result.ignoredPaths
        }
        let conflicts = presentation.sections[.merge]?.entries ?? []
        let staged = presentation.sections[.staged]?.entries ?? []
        let changedFiles = presentation.sections[.unstaged]?.entries ?? []
        var rowsChanged = false
        if mergeEntries != conflicts { mergeEntries = conflicts; rowsChanged = true }
        if stagedEntries != staged { stagedEntries = staged; rowsChanged = true }
        if changedEntries != changedFiles { changedEntries = changedFiles; rowsChanged = true }
        statusPresentation = presentation
        if rowsChanged { changeEntriesRevision &+= 1 }
        if rowsChanged, !changeLineStatistics.isEmpty { changeLineStatistics = [:] }
        if backend is LocalWorkspaceBackend {
            configureLocalWatcher(root: result.topLevel, gitDirectory: result.gitDirectory)
        }
    }

    nonisolated enum StatusLoadResult: Sendable {
        case repository(StatusResult, StatusPresentation)
        case notRepository
        case failed(String)

        var retainedRecordCount: Int {
            guard case .repository(let result, _) = self else { return 0 }
            let core = result.entries.count + result.ignoredPaths.count
            let history = (result.history?.commits.count ?? 0)
                + (result.coreMetadata?.refsByName.count ?? 0)
            let worktrees = (result.worktrees?.reduce(0) { $0 + $1.entries.count } ?? 0)
                + (result.worktreeLocations?.count ?? 0)
            return core + history + worktrees + (result.stashes?.count ?? 0)
        }
    }

    nonisolated struct StatusResult: Equatable, Sendable {
        var branch: String?
        var headOID: String?
        var hasHead = true
        var upstream: String?
        var ahead = 0
        var behind = 0
        var topLevel = ""
        var gitDirectory: String?
        var gitCommonDirectoryIdentity: String?
        var entries: [Entry] = []
        var ignoredPaths: Set<String> = []
        var ignoredLoaded = false
        var repositoryOperation: String?
        var coreMetadata: StatusCoreMetadata?
        var detailsCompleted = false
        var detailError: String?
        var history: StatusHistory?
        var stashes: [Stash]?
        var worktrees: [WorktreeChanges]?
        var worktreeLocations: [WorktreeLocation]?

        // A missing optional query must preserve its last readable result in
        // the tab cache, without treating that copy as freshly verified.
        nonisolated func retainingDisplayMetadata(from previous: StatusResult?) -> StatusResult {
            guard let previous, topLevel == previous.topLevel else { return self }
            var snapshot = self
            if snapshot.coreMetadata == nil { snapshot.coreMetadata = previous.coreMetadata }
            if snapshot.history == nil { snapshot.history = previous.history }
            if snapshot.stashes == nil { snapshot.stashes = previous.stashes }
            if snapshot.worktrees == nil { snapshot.worktrees = previous.worktrees }
            if snapshot.worktreeLocations == nil { snapshot.worktreeLocations = previous.worktreeLocations }
            if !snapshot.ignoredLoaded, previous.ignoredLoaded {
                snapshot.ignoredLoaded = true
                snapshot.ignoredPaths = previous.ignoredPaths
            }
            return snapshot
        }

        nonisolated func matchesCore(_ other: StatusResult) -> Bool {
            topLevel == other.topLevel && gitDirectory == other.gitDirectory
                && gitCommonDirectoryIdentity == other.gitCommonDirectoryIdentity && branch == other.branch
                && headOID == other.headOID && hasHead == other.hasHead
                && upstream == other.upstream && ahead == other.ahead && behind == other.behind
                && repositoryOperation == other.repositoryOperation
                && entries == other.entries
        }
    }

    nonisolated struct StatusCoreMetadata: Equatable, Sendable {
        var branches: [String] = []
        var refsByName: [String: GitRef] = [:]
        var remotes: [String] = []
    }

    nonisolated struct StatusHistory: Equatable, Sendable {
        let refsByName: [String: GitRef]
        let commits: [RecentCommit]
        let hasMore: Bool
    }

    /// Resolves the active repository and distinguishes a normal non-repo
    /// directory from an actual Git failure that the UI should surface.
    @concurrent private static func runGitStatus(
        in root: String,
        recentCommitLimit: Int,
        backend: WorkspaceBackend,
        kind: RefreshKind,
        requestID: UInt,
        generation: UInt,
        previous: StatusLoadResult?,
        onCore: @MainActor @Sendable (StatusResult, StatusPresentation) -> Bool
    ) async -> StatusLoadResult {
        let started = ProcessInfo.processInfo.systemUptime
        let remote = !(backend is LocalWorkspaceBackend)
        var phase = "core"
        var outcome = "failed"
        defer {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
            Self.statusLogger.log(level: outcome == "failed" ? .error : .debug,
                                  "refresh id=\(requestID, privacy: .public) remote=\(remote, privacy: .public) phase=\(phase, privacy: .public) result=\(outcome, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
        }
        // A filesystem, Git helper, or corrupt repository must not leave the
        // initial sidebar spinner running forever. Share one deadline across
        // the full snapshot instead of allowing every detail command its own
        // timeout.
        // A first SSH connection on Windows can spend several seconds in
        // authentication before the already-batched Git commands begin.
        let deadline = Date().addingTimeInterval(
            backend is LocalWorkspaceBackend ? 10 : 24
        )
        let timeoutMessage = String(localized: "Git did not respond in time.", table: "Git")
        let plainStatusArguments = ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"]
        let statusArguments = kind == .full ? plainStatusArguments + ["--ignored=matching"] : plainStatusArguments
        let gitDirectoryArguments = ["rev-parse", "--absolute-git-dir"]
        let coreArguments = [["rev-parse", "--show-toplevel"], statusArguments,
                             gitDirectoryArguments, commonDirectoryArguments]
        var prefetched = await prefetchedSnapshotCommands(
            in: root, argumentSets: coreArguments, discoverRoot: true,
            backend: backend, deadline: deadline
        )
        func statusGit(
            _ args: [String], in directory: String, batched: Bool = true
        ) async -> (status: Int32, stdout: String, stderr: String) {
            let remaining = deadline.timeIntervalSinceNow
            let result: (status: Int32, stdout: String, stderr: String)
            if remaining <= 0 {
                result = (-2, "", timeoutMessage)
            } else if remote, batched {
                result = prefetched[args.joined(separator: " ")]
                    ?? (-1, "", String(localized: "Unable to read Git status.", table: "Git"))
            } else {
                result = await GitCommandExecution.run(
                    args, in: directory, timeout: remaining,
                    environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
                )
            }
            if result.status == -2 {
                let command = args.first ?? "unknown"
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
                Self.statusLogger.error("query timed out id=\(requestID, privacy: .public) remote=\(remote, privacy: .public) command=\(command, privacy: .public) status=\(result.status, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
            }
            return result
        }

        let top = await statusGit(["rev-parse", "--show-toplevel"], in: root)
        guard top.status == 0 else {
            let failure = gitFailureMessage(
                top,
                fallback: String(localized: "Unable to locate the Git repository.", table: "Git")
            )
            if top.status == 128,
               failure.localizedCaseInsensitiveContains("not a git repository"),
               (await containsGitMetadata(atOrAbove: root, backend: backend, deadline: deadline)) == false {
                outcome = "not-repository"
                return .notRepository
            }
            return .failed(failure)
        }
        let resolvedRoot = strippingTrailingLineEnding(top.stdout)
        guard !resolvedRoot.isEmpty else {
            return .failed(String(localized: "Git returned an empty repository path.", table: "Git"))
        }
        var status = await statusGit(statusArguments, in: resolvedRoot)
        var ignoredStatusError: String?
        // Only a completed Git failure can justify a separate core read.
        if kind == .full, status.status > 0,
           !Task.isCancelled,
           !remote || prefetched[gitDirectoryArguments.joined(separator: " ")]?.status == 0 {
            ignoredStatusError = gitFailureMessage(
                status, fallback: String(localized: "Unable to read ignored files.", table: "Git")
            )
            status = await statusGit(plainStatusArguments, in: resolvedRoot, batched: false)
        }
        guard status.status == 0 else {
            return .failed(
                gitFailureMessage(
                    status,
                    fallback: String(localized: "Unable to read Git status.", table: "Git")
                )
            )
        }
        var result = parseStatus(status.stdout)
        result.topLevel = resolvedRoot
        // Keep ignored-file decoration updates in the detail publication.
        let pendingIgnoredPaths = result.ignoredPaths
        result.ignoredPaths = []

        let path: String
        let commonPathOrIdentity: String
        let localPaths: (directory: String, commonDirectory: String)?
        if remote {
            localPaths = nil
        } else {
            let pair = await statusGit(
                ["rev-parse", "--absolute-git-dir", "--path-format=absolute", "--git-common-dir"],
                in: resolvedRoot)
            localPaths = pair.status == 0 ? localGitDirectoryPair(pair.stdout) : nil
        }
        if let localPaths {
            path = localPaths.directory
            commonPathOrIdentity = localPaths.commonDirectory
        } else {
            let gitDir = await statusGit(gitDirectoryArguments, in: resolvedRoot)
            guard gitDir.status == 0 else {
                return .failed(gitFailureMessage(
                    gitDir, fallback: String(localized: "Unable to read Git status.", table: "Git")
                ))
            }
            path = strippingTrailingLineEnding(gitDir.stdout)
            let common = await statusGit(commonDirectoryArguments, in: resolvedRoot)
            guard common.status == 0 else {
                return .failed(gitFailureMessage(
                    common, fallback: String(localized: "Unable to read Git status.", table: "Git")
                ))
            }
            commonPathOrIdentity = strippingTrailingLineEnding(common.stdout)
        }
        result.gitDirectory = path
        let commonIdentity: String?
        if remote {
            let parts = commonPathOrIdentity.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 2, let device = UInt64(parts[0]), let inode = UInt64(parts[1]), inode > 0 {
                commonIdentity = "\(device):\(inode)"
            } else {
                commonIdentity = nil
            }
        } else {
            let commonPath = commonPathOrIdentity
            var info = Darwin.stat()
            commonIdentity = !commonPath.utf8.contains(0) && commonPath.hasPrefix("/")
                && stat(commonPath, &info) == 0 && (info.st_mode & UInt16(S_IFMT)) == UInt16(S_IFDIR)
                ? "\(info.st_dev):\(info.st_ino)" : nil
        }
        guard let commonIdentity else {
            return .failed(String(localized: "Unable to read Git status.", table: "Git"))
        }
        result.gitCommonDirectoryIdentity = commonIdentity
        do {
            result.repositoryOperation = try await detectRepositoryOperation(
                gitDirectory: path, backend: backend, deadline: deadline
            )
        } catch WorkspaceError.timedOut {
            return .failed(timeoutMessage)
        } catch {
            return .failed(error.localizedDescription)
        }

        guard !Task.isCancelled else { return .failed(timeoutMessage) }
        let presentation: StatusPresentation
        if case .repository(let prior, let prepared) = previous,
           prior.topLevel == result.topLevel, prior.branch == result.branch,
           prior.headOID == result.headOID, prior.entries == result.entries {
            presentation = prepared.rebound(to: generation, verified: true)
        } else {
            presentation = StatusPresentation(result, generation: generation)
        }
        guard !Task.isCancelled else { return .failed(timeoutMessage) }
        phase = "details"
        outcome = "partial"
        let coreMilliseconds = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
        Self.statusLogger.debug("core ready id=\(requestID, privacy: .public) remote=\(remote, privacy: .public) elapsed_ms=\(coreMilliseconds, privacy: .public)")
        guard await onCore(result, presentation) else { return .repository(result, presentation) }
        if kind != .indexOnly {
            let worktrees = await statusGit(
                ["worktree", "list", "--porcelain", "-z"], in: resolvedRoot, batched: false
            )
            if worktrees.status == 0, let locations = parseWorktreeList(worktrees.stdout) {
                result.worktreeLocations = locations
            } else {
                result.detailError = gitFailureMessage(worktrees,
                    fallback: String(localized: "Unable to read every worktree status.", table: "Git"))
            }
        }
        let logArguments = recentCommitLogArguments(
            limit: recentCommitLimit, worktrees: result.worktreeLocations ?? []
        )
        if kind == .historyOnly {
            guard result.worktreeLocations != nil else { return .repository(result, presentation) }
            prefetched = await prefetchedSnapshotCommands(
                in: resolvedRoot,
                argumentSets: [Self.refSnapshotArguments, logArguments],
                discoverRoot: false, backend: backend, deadline: deadline
            )
            let refs = await statusGit(Self.refSnapshotArguments, in: resolvedRoot)
            guard refs.status == 0 else {
                result.detailError = gitFailureMessage(refs, fallback: timeoutMessage)
                return .repository(result, presentation)
            }
            let names = parseRefSnapshot(refs.stdout)
            let log = await statusGit(logArguments, in: resolvedRoot)
            guard log.status == 0 else {
                result.detailError = gitFailureMessage(log, fallback: timeoutMessage)
                return .repository(result, presentation)
            }
            let commits = parseRecentCommits(log.stdout, refsByName: names)
            result.history = StatusHistory(
                refsByName: names,
                commits: Array(commits.prefix(recentCommitLimit)),
                hasMore: commits.count > recentCommitLimit
            )
            outcome = "complete"
            return .repository(result, presentation)
        }

        if kind == .full {
            result.detailsCompleted = true
            var optionalArguments = [Self.refSnapshotArguments, ["remote"], stashListArguments]
            if result.worktreeLocations != nil { optionalArguments.append(logArguments) }
            prefetched = await prefetchedSnapshotCommands(
                in: resolvedRoot, argumentSets: optionalArguments,
                discoverRoot: false, backend: backend, deadline: deadline
            )
            let refs = await statusGit(Self.refSnapshotArguments, in: resolvedRoot)
            let remoteRun = await statusGit(["remote"], in: resolvedRoot)
            if refs.status == 0, remoteRun.status == 0 {
                var metadata = StatusCoreMetadata()
                metadata.refsByName = parseRefSnapshot(refs.stdout)
                metadata.branches = metadata.refsByName.keys.compactMap { name in
                    name.hasPrefix("refs/heads/") ? String(name.dropFirst("refs/heads/".count)) : nil
                }.sorted()
                metadata.remotes = remoteRun.stdout.split(separator: "\n").map(String.init).sorted()
                result.coreMetadata = metadata
            } else {
                result.detailError = gitFailureMessage(
                    refs.status != 0 ? refs : remoteRun,
                    fallback: String(localized: "Unable to read Git references.", table: "Git")
                )
            }
            if let verified = result.coreMetadata, result.worktreeLocations != nil {
                let log = await statusGit(logArguments, in: resolvedRoot)
                if log.status == 0 {
                    let commits = parseRecentCommits(log.stdout, refsByName: verified.refsByName)
                    if !result.hasHead || !commits.isEmpty {
                        result.history = StatusHistory(
                            refsByName: verified.refsByName,
                            commits: Array(commits.prefix(recentCommitLimit)),
                            hasMore: commits.count > recentCommitLimit
                        )
                    } else {
                        result.detailError = String(localized: "Unable to read Git history.", table: "Git")
                    }
                } else if result.hasHead || !verified.refsByName.isEmpty
                            || result.worktreeLocations?.contains(where: { !$0.isPrunable && $0.headOID != nil }) == true {
                    result.detailError = gitFailureMessage(log,
                        fallback: String(localized: "Unable to read Git history.", table: "Git"))
                } else {
                    // Unborn repositories have no commit history to fetch.
                    result.history = StatusHistory(refsByName: verified.refsByName, commits: [], hasMore: false)
                }
            }

            let stash = await statusGit(stashListArguments, in: resolvedRoot)
            if stash.status == 0, let values = parseStashes(stash.stdout) {
                result.stashes = values
            } else if result.detailError == nil {
                result.detailError = gitFailureMessage(stash,
                    fallback: String(localized: "Unable to read the stash list.", table: "Git"))
            }
            if let ignoredStatusError {
                if result.detailError == nil { result.detailError = ignoredStatusError }
            } else {
                result.ignoredPaths = pendingIgnoredPaths
                result.ignoredLoaded = true
            }
        }

        if kind == .full, let locations = result.worktreeLocations {
            let worktrees = await loadOtherWorktrees(
                in: resolvedRoot, locations: locations, backend: backend, deadline: deadline
            )
            if worktrees.complete { result.worktrees = worktrees.worktrees }
            if !worktrees.complete, result.detailError == nil {
                result.detailError = String(
                    localized: "Unable to read every worktree status.", table: "Git"
                )
            }
        }
        outcome = result.detailError == nil ? "complete" : "degraded"
        return .repository(result, presentation)
    }


    /// A checkout path may contain spaces, Unicode or newlines. Porcelain -z
    /// separates fields and records without quoting any path contents.
    nonisolated struct WorktreeLocation: Equatable, Sendable {
        let path: String
        let headOID: String?
        let branch: String?
        var isMain = false
        var isLocked = false
        var isPrunable = false
    }

    nonisolated static func parseWorktreeList(_ output: String) -> [WorktreeLocation]? {
        guard output.hasSuffix("\0\0") else { return nil }
        var worktrees: [WorktreeLocation] = []
        var path: String?
        var headOID: String?
        var branch: String?
        var hasHead = false
        var isLocked = false
        var isPrunable = false
        var bare = false
        for field in output.split(separator: "\0", omittingEmptySubsequences: false) {
            if field.isEmpty {
                if let path, hasHead, !bare,
                   path.hasPrefix("/") || (path.count >= 3 && path.first?.isLetter == true
                                           && path.dropFirst().hasPrefix(":/")) {
                    worktrees.append(WorktreeLocation(
                        path: path, headOID: headOID, branch: branch,
                        isMain: worktrees.isEmpty, isLocked: isLocked, isPrunable: isPrunable
                    ))
                }
                path = nil
                headOID = nil
                branch = nil
                hasHead = false
                isLocked = false
                isPrunable = false
                bare = false
            } else if field.hasPrefix("worktree ") {
                path = String(field.dropFirst("worktree ".count))
            } else if field.hasPrefix("HEAD ") {
                let oid = String(field.dropFirst("HEAD ".count))
                guard (oid.count == 40 || oid.count == 64),
                      oid.allSatisfy(\.isHexDigit) else { return nil }
                headOID = oid.allSatisfy { $0 == "0" } ? nil : oid
                hasHead = true
            } else if field.hasPrefix("branch refs/heads/") {
                branch = String(field.dropFirst("branch refs/heads/".count))
            } else if field == "bare" {
                bare = true
            } else if field == "locked" || field.hasPrefix("locked ") {
                isLocked = true
            } else if field == "prunable" || field.hasPrefix("prunable ") {
                isPrunable = true
            }
        }
        return worktrees
    }

    /// An optional detail read, never a source of Git actions. Read external
    /// worktrees through the selected workspace backend (including SSH).
    private nonisolated static func loadOtherWorktrees(
        in root: String, locations: [WorktreeLocation], backend: WorkspaceBackend, deadline: Date
    ) async -> (worktrees: [WorktreeChanges], complete: Bool) {
        let current = (root as NSString).standardizingPath
        let others = locations.filter {
            !($0.isPrunable) && ($0.path as NSString).standardizingPath != current
        }
        // Linked-worktree rows use branch identity and file changes, not the
        // reachability counts that the current worktree displays.
        let statusArguments = [
            "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all", "--no-ahead-behind",
        ]
        let commandSets = others.map { ["-C", $0.path] + statusArguments }
        let batched = await prefetchedSnapshotCommands(
            in: root, argumentSets: commandSets, discoverRoot: false,
            backend: backend, deadline: deadline
        )
        var loaded: [WorktreeChanges] = []
        var complete = true
        for (location, args) in zip(others, commandSets) {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { complete = false; break }
            let run: (status: Int32, stdout: String, stderr: String)
            if backend is LocalWorkspaceBackend {
                run = await GitCommandExecution.run(
                    args, in: root, timeout: remaining,
                    environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
                )
            } else {
                run = batched[args.joined(separator: " ")] ?? (-1, "", "")
            }
            guard run.status == 0 else {
                complete = false
                continue
            }
            let state = parseStatus(run.stdout)
            let branch = state.branch == "detached HEAD" ? nil : state.branch
            // A checkout may have moved its HEAD during this read; never
            // connect its changes to an out-of-date ref from the first query.
            guard state.headOID == location.headOID, branch == location.branch else {
                complete = false
                continue
            }
            if !state.entries.isEmpty {
                loaded.append(WorktreeChanges(
                    path: location.path, branch: branch, headOID: state.headOID,
                    entries: state.entries, isCurrent: false
                ))
            }
        }
        return (loaded, complete)
    }

    private nonisolated static func prefetchedSnapshotCommands(
        in root: String, argumentSets: [[String]], discoverRoot: Bool,
        backend: WorkspaceBackend, deadline: Date
    ) async -> [String: (status: Int32, stdout: String, stderr: String)] {
        guard !(backend is LocalWorkspaceBackend), !argumentSets.isEmpty else { return [:] }
        let tag = UUID().uuidString
        let commands = argumentSets.enumerated().map { index, args in
            let git = "env GIT_OPTIONAL_LOCKS=0 GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1 LC_ALL=C git "
                + args.map(RemoteCommands.quote).joined(separator: " ") + " 2>&1"
            // Git can preserve the caller's spelling on a case-insensitive host.
            // Resolve physical identity without a separate SSH round trip.
            let command = args == commonDirectoryArguments
                ? "p=$(\(git) && printf .) && p=${p%?} && p=${p%'\n'} && test -d \"$p\" "
                    + "&& { stat -L -c '%d:%i' -- \"$p\" 2>/dev/null || stat -L -f '%d:%i' -- \"$p\"; }"
                : git
            return (name: "command-\(index)", command: command)
        }
        // The first batch resolves an arbitrary cwd; detail batches already
        // have the verified repository root and avoid rediscovering it.
        let script: String
        if discoverRoot {
            // Reuse the captured path and status for the first response. A
            // sentinel keeps command substitution from trimming path newlines.
            let toplevel = commands[0]
            let rootFrame = RemoteCommands.batchCommand([(toplevel.name, "git_top_level")], tag: tag)
            let details = RemoteCommands.batchCommand(Array(commands.dropFirst()), tag: tag)
            script = "cd \(RemoteCommands.quote(root)) || exit 1; "
                + "git_top_level() { t=$(\(toplevel.command); s=$?; printf .; exit \"$s\"); "
                + "s=$?; t=${t%?}; printf '%s' \"$t\"; return \"$s\"; }; "
                + rootFrame + "; p=${t%'\n'}; "
                + "if [ \"$s\" -eq 0 ] && [ -n \"$p\" ]; then cd \"$p\" || exit 1; \(details); fi"
        } else {
            script = "cd \(RemoteCommands.quote(root)) || exit 1; "
                + RemoteCommands.batchCommand(commands, tag: tag)
        }

        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0,
            let result = try? await backend.run(
                argv: ["sh", "-s"], cwd: nil, env: nil,
                stdin: Data(script.utf8), timeout: remaining
            )
        else { return [:] }

        var answers: [String: (status: Int32, stdout: String, stderr: String)] = [:]
        let parsed = RemoteCommands.parseBatch(result.stdout, tag: tag)
        for (index, args) in argumentSets.enumerated() {
            guard let batched = parsed["command-\(index)"] else { continue }
            answers[args.joined(separator: " ")] = (
                batched.status, String(decoding: batched.stdout, as: UTF8.self), ""
            )
        }
        return answers
    }

    private nonisolated static func resolveRepositoryRoot(
        in root: String, backend: WorkspaceBackend
    ) async -> String? {
        let top = await GitCommandExecution.run(["rev-parse", "--show-toplevel"], in: root, backend: backend)
        guard top.status == 0 else { return nil }
        let path = strippingTrailingLineEnding(top.stdout)
        return path.isEmpty ? nil : path
    }

    /// A malformed `.git` directory/file can produce the same rev-parse text
    /// as a plain folder. Preserve that as an actionable status error instead
    /// of offering to initialize a nested repository on top of broken metadata.
    private nonisolated static func containsGitMetadata(
        atOrAbove root: String, backend: WorkspaceBackend, deadline: Date
    ) async -> Bool? {
        if !(backend is LocalWorkspaceBackend) {
            // The ancestor walk is one round trip per level otherwise, and it
            // runs every time the panel leaves a repository.
            guard let result = try? await backend.run(
                argv: [
                    "sh", "-c",
                    RemoteCommands.gitMetadataAtOrAboveCommand(path: root),
                ],
                cwd: nil, env: nil, stdin: nil, timeout: max(0.001, deadline.timeIntervalSinceNow)
            ), result.status == 0 else { return nil }
            return String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines) == "yes"
        }
        // Walk path strings, not URLs: `URL.deletingLastPathComponent()` keeps
        // appending ".." at the filesystem root, so a URL ascent never
        // reaches its fixed point and spins forever. The NSString walk
        // terminates at "/".
        var directory = URL(fileURLWithPath: root, isDirectory: true)
            .standardizedFileURL.path as NSString
        while true {
            let marker = directory.appendingPathComponent(".git")
            do {
                if try await backend.stat(path: marker) != nil { return true }
            } catch { return nil }
            let parent = directory.deletingLastPathComponent as NSString
            if parent.isEqual(to: directory as String) { return false }
            directory = parent
        }
    }

    /// One round trip instead of one per marker.
    private nonisolated static func remoteRepositoryOperation(
        gitDirectory: String, backend: WorkspaceBackend, deadline: Date?
    ) async throws -> String? {
        let remaining = deadline?.timeIntervalSinceNow
        if let remaining, remaining <= 0 { throw WorkspaceError.timedOut }
        let result = try await backend.run(
            argv: ["sh", "-c", RemoteCommands.repositoryOperationCommand(gitDirectory: gitDirectory)],
            cwd: nil, env: nil, stdin: nil, timeout: remaining
        )
        guard result.status == 0 else {
            throw RemoteConnectionError.commandFailed(
                status: result.status, message: String(decoding: result.stderr, as: UTF8.self)
            )
        }
        let marker = String(decoding: result.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch marker {
        case "rebase-merge", "rebase-apply": return String(localized: "Rebase in progress", table: "Git")
        case "MERGE_HEAD": return String(localized: "Merge in progress", table: "Git")
        case "CHERRY_PICK_HEAD": return String(localized: "Cherry-pick in progress", table: "Git")
        case "REVERT_HEAD": return String(localized: "Revert in progress", table: "Git")
        case "BISECT_LOG": return String(localized: "Bisect in progress", table: "Git")
        default: return nil
        }
    }

    /// Git prints two unescaped lines. Unusual paths keep independent commands.
    private nonisolated static func localGitDirectoryPair(
        _ output: String
    ) -> (directory: String, commonDirectory: String)? {
        guard !output.utf8.contains(13), !output.utf8.contains(0) else { return nil }
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 3, lines[2].isEmpty,
              lines[0].hasPrefix("/"), lines[1].hasPrefix("/") else { return nil }
        return (String(lines[0]), String(lines[1]))
    }

    private nonisolated static func strippingTrailingLineEnding(_ value: String) -> String {
        var value = value
        if value.hasSuffix("\n") { value.removeLast() }
        if value.hasSuffix("\r") { value.removeLast() }
        return value
    }

    private nonisolated static func gitFailureMessage(
        _ run: (status: Int32, stdout: String, stderr: String), fallback: String
    ) -> String {
        let message = [run.stderr, run.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return message ?? fallback
    }

    /// Parses NUL-delimited porcelain v2. Unlike Git's default quoted output,
    /// this preserves spaces, quotes, tabs, and newlines in file names.
    nonisolated static func parseStatus(_ output: String) -> StatusResult {
        var unread = output.utf8[...]
        func nextRecord() -> Substring? {
            while unread.first == 0 { unread = unread.dropFirst() }
            guard !unread.isEmpty else { return nil }
            let start = unread.startIndex
            guard let end = unread.firstIndex(of: 0) else {
                unread = unread[unread.endIndex...]
                return output[start...]
            }
            unread = unread[unread.index(after: end)...]
            return output[start..<end]
        }
        var result = StatusResult()
        // After `git rm --cached`, Git reports both staged deletion and
        // untracked content at the same path. Those belong to different
        // sections; keep each while deduplicating within its own section.
        var trackedPaths: Set<String> = []
        var untrackedPaths: Set<String> = []
        func addEntry(_ entry: Entry) {
            let inserted = entry.staged == "?"
                ? untrackedPaths.insert(entry.path).inserted
                : trackedPaths.insert(entry.path).inserted
            if inserted { result.entries.append(entry) }
        }
        while let record = nextRecord() {
            if record.hasPrefix("# branch.oid ") {
                let oid = String(record.dropFirst("# branch.oid ".count))
                result.hasHead = oid != "(initial)"
                result.headOID = result.hasHead ? oid : nil
            } else if record.hasPrefix("# branch.head ") {
                let name = String(record.dropFirst("# branch.head ".count))
                result.branch = name == "(detached)" ? "detached HEAD" : name
            } else if record.hasPrefix("# branch.upstream ") {
                result.upstream = String(record.dropFirst("# branch.upstream ".count))
            } else if record.hasPrefix("# branch.ab ") {
                let parts = record.dropFirst("# branch.ab ".count).split(separator: " ")
                for part in parts {
                    if part.hasPrefix("+") { result.ahead = Int(part.dropFirst()) ?? 0 }
                    if part.hasPrefix("-") { result.behind = Int(part.dropFirst()) ?? 0 }
                }
            } else if record.hasPrefix("1 ") {
                let fields = record.split(separator: " ", maxSplits: 8)
                if fields.count == 9, fields[1].count == 2 {
                    let xy = Array(fields[1])
                    addEntry(
                        Entry(path: String(fields[8]), staged: xy[0], unstaged: xy[1])
                    )
                }
            } else if record.hasPrefix("2 ") {
                let fields = record.split(separator: " ", maxSplits: 9)
                if fields.count == 10, fields[1].count == 2, let originalPath = nextRecord() {
                    let xy = Array(fields[1])
                    // With -z, the destination is in this record and the
                    // original path is the following NUL-delimited token.
                    addEntry(
                        Entry(
                            path: String(fields[9]), staged: xy[0], unstaged: xy[1],
                            origPath: String(originalPath)
                        )
                    )
                }
            } else if record.hasPrefix("u ") {
                let fields = record.split(separator: " ", maxSplits: 10)
                if fields.count == 11, fields[1].count == 2 {
                    let xy = Array(fields[1])
                    addEntry(
                        Entry(
                            path: String(fields[10]), staged: xy[0], unstaged: xy[1],
                            isConflict: true
                        )
                    )
                }
            } else if record.hasPrefix("? ") {
                addEntry(
                    Entry(path: String(record.dropFirst(2)), staged: "?", unstaged: "?")
                )
            } else if record.hasPrefix("! ") {
                result.ignoredPaths.insert(String(record.dropFirst(2)))
            }
        }
        return result
    }

    private nonisolated static let refSnapshotArguments = [
        "for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)%00%(objecttype)%00%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)",
        "refs/heads", "refs/remotes", "refs/tags",
    ]

    nonisolated static func parseRefSnapshot(_ output: String) -> [String: GitRef] {
        var refs: [String: GitRef] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false)
            guard fields.count == 7, fields[0].hasPrefix("refs/"), !fields[1].isEmpty else { continue }
            let name = String(fields[0])
            let upstream: GitRef.Upstream? = fields[4...6].contains(where: \.isEmpty) ? nil
                : .init(trackingRef: String(fields[4]), remote: String(fields[5]), remoteRef: String(fields[6]))
            refs[name] = GitRef(
                oid: String(fields[1]),
                symbolic: fields[2].isEmpty ? nil : String(fields[2]),
                objectType: String(fields[3]),
                upstream: upstream
            )
        }
        return refs
    }

    private nonisolated static func recentCommitLogArguments(
        limit: Int, worktrees: [WorktreeLocation]
    ) -> [String] {
        // Every valid checkout is already represented by its full OID.
        // Passing the current symbolic HEAD first changes Git's equal-date
        // traversal order when viewing a different detached worktree.
        let heads = Set(worktrees.filter { !$0.isPrunable }.compactMap(\.headOID)).sorted()
        return [
            "log", "-n", "\(limit + 1)", "--branches", "--remotes", "--tags",
        ] + heads + [
            "--date-order", "--diff-merges=first-parent", "--decorate=full",
            "--pretty=format:%x1e%H%x1f%h%x1f%s%x1f%an%x1f%ct%x1f%P%x1f%(decorate:prefix=,suffix=,separator=%x1d)",
            "--no-patch", "-z",
        ]
    }

    private nonisolated static func parseCommitReferences(
        _ decorations: String
    ) -> [RecentCommit.Reference] {
        typealias Reference = RecentCommit.Reference
        // Git refs can contain commas, but never ASCII control separators.
        return decorations.split(separator: "\u{1d}").compactMap { item in
            let value = item.trimmingCharacters(in: .whitespaces)
            func named(_ prefix: String, as kind: Reference.Kind) -> Reference? {
                guard value.hasPrefix(prefix) else { return nil }
                let name = String(value.dropFirst(prefix.count))
                return name.isEmpty ? nil : Reference(kind: kind, name: name)
            }
            if value == "HEAD" { return Reference(kind: .detachedHead, name: "HEAD") }
            if let current = named("HEAD -> refs/heads/", as: .currentBranch) {
                return current
            }
            if let branch = named("refs/heads/", as: .localBranch) {
                return branch
            }
            if let remote = named("refs/remotes/", as: .remoteBranch) {
                let name = String(remote.name.components(separatedBy: " -> ").first ?? "")
                return name.isEmpty ? nil : Reference(kind: .remoteBranch, name: name)
            }
            return named("tag: refs/tags/", as: .tag)
        }
    }

    nonisolated static func parseRecentCommits(
        _ output: String, refsByName: [String: GitRef] = [:]
    ) -> [RecentCommit] {
        output.split(separator: "\u{1e}").compactMap { record in
            guard let header = record.split(separator: "\0").first else { return nil }
            let fields = header.split(separator: "\u{1f}", omittingEmptySubsequences: false)
            guard fields.count == 7, let timestamp = TimeInterval(fields[4]) else { return nil }
            return RecentCommit(
                hash: String(fields[0]), shortHash: String(fields[1]),
                subject: String(fields[2]), author: String(fields[3]),
                date: Date(timeIntervalSince1970: timestamp),
                parentHashes: fields[5].split(separator: " ").map(String.init),
                references: parseCommitReferences(String(fields[6])).map { reference in
                    if reference.kind == .tag {
                        return .init(
                            kind: .tag, name: reference.name,
                            objectOID: refsByName["refs/tags/" + reference.name]?.oid
                        )
                    }
                    guard reference.kind == .remoteBranch,
                          refsByName["refs/remotes/" + reference.name]?.symbolic != nil else {
                        return reference
                    }
                    return .init(kind: .remoteAlias, name: reference.name)
                }
            )
        }
    }

    nonisolated static func detectRepositoryOperation(
        gitDirectory: String, backend: WorkspaceBackend, deadline: Date? = nil
    ) async throws -> String? {
        let git = URL(fileURLWithPath: gitDirectory, isDirectory: true)
        if !(backend is LocalWorkspaceBackend) {
            return try await remoteRepositoryOperation(gitDirectory: gitDirectory, backend: backend, deadline: deadline)
        }
        func exists(_ name: String) async throws -> Bool {
            if let deadline, deadline.timeIntervalSinceNow <= 0 { throw WorkspaceError.timedOut }
            let path = git.appendingPathComponent(name).path
            return try await backend.stat(path: path) != nil
        }

        let merging = try await exists("rebase-merge")
        let applying = try await exists("rebase-apply")
        if merging || applying {
            return String(localized: "Rebase in progress", table: "Git")
        }
        if try await exists("MERGE_HEAD") {
            return String(localized: "Merge in progress", table: "Git")
        }
        if try await exists("CHERRY_PICK_HEAD") {
            return String(localized: "Cherry-pick in progress", table: "Git")
        }
        if try await exists("REVERT_HEAD") {
            return String(localized: "Revert in progress", table: "Git")
        }
        if try await exists("BISECT_LOG") {
            return String(localized: "Bisect in progress", table: "Git")
        }
        return nil
    }
}

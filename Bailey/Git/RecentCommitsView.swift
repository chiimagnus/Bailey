import AppKit
import GhosttyTheme
import SwiftUI

struct GitGraphReferenceGroup {
    typealias Reference = GitStatusModel.RecentCommit.Reference

    let primary: Reference
    let remotes: [Reference]

    var references: [Reference] { [primary] + remotes }

    static func grouped(
        _ references: [Reference], remotes: [String],
        worktrees: [GitStatusModel.WorktreeLocation] = []
    ) -> [Self] {
        let checkedOut = Set(worktrees.compactMap(\.branch))
        let branches = references.filter { $0.kind == .localBranch }
        var ordered = references.filter { $0.kind == .currentBranch }
        ordered += references.filter { $0.kind == .detachedHead }
        ordered += branches.filter { checkedOut.contains($0.name) }
        ordered += branches.filter { !checkedOut.contains($0.name) }
        for kind in [Reference.Kind.remoteBranch, .tag, .remoteAlias] {
            ordered += references.filter { $0.kind == kind }
        }
        let locals = ordered.filter {
            $0.kind == .currentBranch || $0.kind == .localBranch
        }
        var ownerByName: [String: Reference] = [:]
        for local in locals where ownerByName[local.name] == nil {
            ownerByName[local.name] = local
        }

        var matchedRemoteIDs = Set<String>()
        var followers: [String: [Reference]] = [:]
        for reference in references where reference.kind == .remoteBranch {
            guard let remote = remotes.filter({
                reference.name.hasPrefix($0 + "/")
            }).max(by: { $0.count < $1.count }) else { continue }
            let branchName = String(reference.name.dropFirst(remote.count + 1))
            guard let owner = ownerByName[branchName] else { continue }
            followers[owner.id, default: []].append(reference)
            matchedRemoteIDs.insert(reference.id)
        }

        return ordered.compactMap { reference in
            guard !matchedRemoteIDs.contains(reference.id) else { return nil }
            return Self(primary: reference, remotes: followers[reference.id] ?? [])
        }
    }
}

nonisolated struct CommitGraphLayoutCache: Sendable {
    private var cached: (commits: [GitStatusModel.RecentCommit], layout: CommitGraphLayout)?

    mutating func layout(for commits: [GitStatusModel.RecentCommit]) -> CommitGraphLayout {
        if let cached, cached.commits == commits { return cached.layout }
        let layout = cached.flatMap { $0.layout.reusingGeometry(from: $0.commits, for: commits) }
            ?? CommitGraphLayout(commits: commits)
        cached = (commits, layout)
        return layout
    }
}

/// Commit history shares the file-tree rows while drawing its own real Git DAG.
struct RecentCommitsView: View {
    typealias Commit = GitStatusModel.RecentCommit
    typealias Reference = Commit.Reference

    enum BranchAction { case rename, delete, push, merge, rebase, archive, createWorktree }
    enum RemoteAction { case checkout, fetch, merge, pull, delete, archive }
    enum TagAction { case details, delete, push, archive }
    enum HistoricalFileAction {
        case viewRevision, compareWorktree, resetFile
        case workingFile(HistoricalWorkingFileAction)
    }
    enum WorktreeAction { case open, revealInFinder, remove }

    /// Git Graph selection is independent of history topology, focus, and disclosure.
    struct Selection {
        private(set) var ids: Set<String> = []
        private(set) var anchor: String?
        private var extendedRange: Set<String> = []

        mutating func select(
            _ id: String, visible: [String], extending: Bool = false,
            toggling: Bool = false, fallbackAnchor: String? = nil
        ) {
            guard let end = visible.firstIndex(of: id) else { return }
            if extending {
                let source = [anchor, fallbackAnchor, id].compactMap { $0 }
                    .first { visible.contains($0) } ?? id
                let start = visible.firstIndex(of: source) ?? end
                let range = Set(visible[min(start, end)...max(start, end)])
                ids.subtract(extendedRange)
                ids.formUnion(range)
                extendedRange = range
                anchor = source
            } else {
                extendedRange.removeAll()
                if toggling {
                    if !ids.insert(id).inserted { ids.remove(id) }
                } else {
                    ids = [id]
                }
                anchor = id
            }
        }

        mutating func selectAll(visible: [String]) {
            ids = Set(visible)
            anchor = nil
            extendedRange.removeAll()
        }

        mutating func clear() {
            ids.removeAll()
            anchor = nil
            extendedRange.removeAll()
        }

        mutating func reconcile(visible: [String]) {
            guard !ids.isEmpty || anchor != nil else { return }
            let valid = Set(visible)
            ids.formIntersection(valid)
            extendedRange.formIntersection(valid)
            if let anchor, !valid.contains(anchor) {
                self.anchor = nil
                extendedRange.removeAll()
            }
        }
    }

    static let badgeHeight: CGFloat = 16
    static let badgeIconSize: CGFloat = 16
    static let badgeFontSize: CGFloat = 9
    static let badgeHorizontalPadding: CGFloat = 4

    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    @Binding private var expandedCommitIDs: Set<String>
    private let readCollapsedFolders: () -> Set<String>
    private let setFolderExpansion: (Bool, Set<String>) -> Void
    @State private var requestedLastCommit: String?
    @State private var viewportWidth: CGFloat = 0
    @State private var displayCache = GraphDisplayCache()
    @State private var keyboardFocused = false
    @State private var focusedRowID: String?
    @State private var selection = Selection()
    @State private var contextRowID: String?
    @Environment(\.controlActiveState) private var controlActiveState

    private let keyboardOwner: TreeKeyboardOwner
    private let isPresented: Bool
    private let loadCommitMessage: (Commit) async -> String?
    @State private var commitMessages: [String: String] = [:]
    @State private var messageRowHeights: [String: CGFloat] = [:]
    private let isKeyboardActive: Bool
    private let isPointerReading: () -> Bool
    private let isCurrentTarget: () -> Bool
    private let requestKeyboardForPointer: () -> Bool
    private let onKeyboardFocused: () -> Void
    private let onKeyboardAttached: () -> Void

    private var currentTheme: GhosttyThemeDefinition {
        Theme.terminal(dark: colorScheme == .dark)
    }

    private var graphPalette: GitGraphPalette { GitGraphPalette.resolved(theme: currentTheme) }
    private var graphTextColor: Color { Color(nsColor: currentTheme.foregroundNSColor) }
    private var graphSecondaryText: Color { graphTextColor.opacity(0.65) }
    private var graphTertiaryText: Color { graphTextColor.opacity(0.45) }

    let commits: [Commit]
    let remotes: [String]
    let remoteURLs: [String: String]
    let knownRemotesByCommit: [String: Set<String>]
    let hostProviders: [String: GitHostedRemoteURL.Provider]
    let hostedBranch: (Reference, String) -> GitStatusModel.RemoteBranchTarget?
    let openHosted: (String, GitStatusModel.HostedObject, String) -> Void
    let historicalFilesByOID: [String: GitStatusModel.HistoryFilesState]
    let historicalChangeDetails: [String: GitStatusModel.HistoricalChangeDetails]
    let stashFilesByOID: [String: GitStatusModel.HistoryFilesState]
    let repoRoot: String
    let selectionScope: String
    let displayedDiff: DiffTab?
    let fileAction: (Commit, Commit.FileChange, HistoricalFileAction) -> Void
    let isBinaryFile: (Commit, Commit.FileChange) -> Bool
    let viewMode: GitViewMode
    let fontScale: CGFloat
    let hasMoreCommits: Bool
    let loadMore: () -> Bool
    let openDiff: (Commit, Commit.FileChange) -> Void
    let canSwitchBranch: Bool
    let switchBranch: (String, String) -> Void
    let branchAction: (Reference, Commit, BranchAction) -> Void
    let remoteAction: (Reference, Commit, RemoteAction) -> Void
    let tagAction: (Reference, Commit, TagAction) -> Void
    let isAnnotatedTag: (String) -> Bool
    let canReadTagDetails: Bool
    let canFetchRemoteBranch: (Reference) -> Bool
    let createBranch: (Commit) -> Void
    let addTag: (Commit) -> Void
    let canActOnCommit: Bool
    let canDropCommit: (Commit) -> Bool
    let commitAction: (Commit, GitStatusModel.CommitAction) -> Void
    let squashAction: ([String]) -> Void
    let commitBatchAction: ([String], GitStatusModel.CommitBatchAction) -> Void
    let headOID: String?
    let worktreeLocations: [GitStatusModel.WorktreeLocation]
    let canActOnStash: Bool
    let stashAction: (GitStatusModel.Stash, GitStatusModel.StashAction) -> Void
    let openWorktreeDiff: (GitStatusModel.WorktreeChanges, GitStatusModel.Entry, Bool) -> Void
    let canActOnWorktrees: Bool
    let canRevealInFinder: Bool
    let worktreeAction: (GitStatusModel.WorktreeLocation, WorktreeAction) -> Void
    let canCreateWorktree: (Reference) -> Bool
    let createWorktree: (Reference, Commit) -> Void

    init(
        commits: [Commit],
        remotes: [String],
        remoteURLs: [String: String],
        knownRemotesByCommit: [String: Set<String>],
        hostProviders: [String: GitHostedRemoteURL.Provider],
        hostedBranch: @escaping (Reference, String) -> GitStatusModel.RemoteBranchTarget?,
        openHosted: @escaping (String, GitStatusModel.HostedObject, String) -> Void,
        historicalFilesByOID: [String: GitStatusModel.HistoryFilesState],
        historicalChangeDetails: [String: GitStatusModel.HistoricalChangeDetails],
        stashFilesByOID: [String: GitStatusModel.HistoryFilesState],
        repoRoot: String,
        selectionScope: String,
        displayedDiff: DiffTab?,
        fileAction: @escaping (Commit, Commit.FileChange, HistoricalFileAction) -> Void,
        isBinaryFile: @escaping (Commit, Commit.FileChange) -> Bool,
        expandedCommitIDs: Binding<Set<String>>,
        collapsedFolders: @escaping () -> Set<String>,
        setFolderExpansion: @escaping (Bool, Set<String>) -> Void,
        viewMode: GitViewMode,
        fontScale: CGFloat,
        hasMoreCommits: Bool,
        loadMore: @escaping () -> Bool,
        openDiff: @escaping (Commit, Commit.FileChange) -> Void,
        canSwitchBranch: Bool,
        switchBranch: @escaping (String, String) -> Void,
        branchAction: @escaping (Reference, Commit, BranchAction) -> Void,
        remoteAction: @escaping (Reference, Commit, RemoteAction) -> Void,
        tagAction: @escaping (Reference, Commit, TagAction) -> Void,
        isAnnotatedTag: @escaping (String) -> Bool,
        canReadTagDetails: Bool,
        canFetchRemoteBranch: @escaping (Reference) -> Bool,
        createBranch: @escaping (Commit) -> Void,
        addTag: @escaping (Commit) -> Void,
        canActOnCommit: Bool,
        canDropCommit: @escaping (Commit) -> Bool,
        commitAction: @escaping (Commit, GitStatusModel.CommitAction) -> Void,
        squashAction: @escaping ([String]) -> Void,
        commitBatchAction: @escaping ([String], GitStatusModel.CommitBatchAction) -> Void,
        headOID: String?,
        worktreeLocations: [GitStatusModel.WorktreeLocation],
        canActOnStash: Bool,
        stashAction: @escaping (GitStatusModel.Stash, GitStatusModel.StashAction) -> Void,
        openWorktreeDiff: @escaping (GitStatusModel.WorktreeChanges, GitStatusModel.Entry, Bool) -> Void,
        canActOnWorktrees: Bool,
        canRevealInFinder: Bool,
        worktreeAction: @escaping (GitStatusModel.WorktreeLocation, WorktreeAction) -> Void,
        canCreateWorktree: @escaping (Reference) -> Bool,
        createWorktree: @escaping (Reference, Commit) -> Void,
        keyboardOwner: TreeKeyboardOwner,
        isPresented: Bool = true,
        loadCommitMessage: @escaping (Commit) async -> String?,
        isKeyboardActive: Bool,
        isPointerReading: @escaping () -> Bool,
        isCurrentTarget: @escaping () -> Bool,
        requestKeyboardForPointer: @escaping () -> Bool,
        onKeyboardFocused: @escaping () -> Void,
        onKeyboardAttached: @escaping () -> Void
    ) {
        self.commits = commits
        self.remotes = remotes
        self.remoteURLs = remoteURLs
        self.knownRemotesByCommit = knownRemotesByCommit
        self.hostProviders = hostProviders
        self.hostedBranch = hostedBranch
        self.openHosted = openHosted
        self.historicalFilesByOID = historicalFilesByOID
        self.historicalChangeDetails = historicalChangeDetails
        self.stashFilesByOID = stashFilesByOID
        self.repoRoot = repoRoot
        self.selectionScope = selectionScope
        self.displayedDiff = displayedDiff
        self.fileAction = fileAction
        self.isBinaryFile = isBinaryFile
        _expandedCommitIDs = expandedCommitIDs
        self.readCollapsedFolders = collapsedFolders
        self.setFolderExpansion = setFolderExpansion
        self.viewMode = viewMode
        self.fontScale = fontScale
        self.hasMoreCommits = hasMoreCommits
        self.loadMore = loadMore
        self.openDiff = openDiff
        self.canSwitchBranch = canSwitchBranch
        self.switchBranch = switchBranch
        self.branchAction = branchAction
        self.remoteAction = remoteAction
        self.tagAction = tagAction
        self.isAnnotatedTag = isAnnotatedTag
        self.canReadTagDetails = canReadTagDetails
        self.canFetchRemoteBranch = canFetchRemoteBranch
        self.createBranch = createBranch
        self.addTag = addTag
        self.canActOnCommit = canActOnCommit
        self.canDropCommit = canDropCommit
        self.commitAction = commitAction
        self.squashAction = squashAction
        self.commitBatchAction = commitBatchAction
        self.headOID = headOID
        self.worktreeLocations = worktreeLocations
        self.canActOnStash = canActOnStash
        self.stashAction = stashAction
        self.openWorktreeDiff = openWorktreeDiff
        self.canActOnWorktrees = canActOnWorktrees
        self.canRevealInFinder = canRevealInFinder
        self.worktreeAction = worktreeAction
        self.canCreateWorktree = canCreateWorktree
        self.createWorktree = createWorktree
        self.keyboardOwner = keyboardOwner
        self.isPresented = isPresented
        self.loadCommitMessage = loadCommitMessage
        self.isKeyboardActive = isKeyboardActive
        self.isPointerReading = isPointerReading
        self.isCurrentTarget = isCurrentTarget
        self.requestKeyboardForPointer = requestKeyboardForPointer
        self.onKeyboardFocused = onKeyboardFocused
        self.onKeyboardAttached = onKeyboardAttached
    }

    var body: some View {
        let _ = themeChanges.revision
        let key = displayKey
        let presentation = displayCache.presentation(for: key)
        VStack(alignment: .leading, spacing: 0) {
            if let presentation {
                let graph = presentation.layout
                let spacing = CommitGraphRails.spacing(
                    lanes: graph.laneCount, viewportWidth: viewportWidth, scale: fontScale
                )
                let gutter = CommitGraphRails.gutter(
                    lanes: graph.laneCount, spacing: spacing, scale: fontScale
                )
                ForEach(presentation.display.runs) { run in
                    if run.height == .details {
                        ForEach(run.rows) { row in
                            graphRow(row, commit: presentation.key.commits[row.commitIndex],
                                     graph: graph, gutter: gutter, spacing: spacing)
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(run.rows) { row in
                                graphRow(row, commit: presentation.key.commits[row.commitIndex],
                                         graph: graph, gutter: gutter, spacing: spacing)
                            }
                        }
                        .frame(height: CGFloat(run.rows.count) * run.height.points(at: fontScale),
                               alignment: .topLeading)
                    }
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
            if let presentation, hasMoreCommits,
               let last = presentation.key.commits.last(where: { $0.stash == nil })?.id {
                Color.clear.frame(height: 1)
                    .id(last)
                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                        if visible, presentation.key.commits == commits { requestMoreIfNeeded(after: last) }
                    }
            }
        }
        // A long ref label must not dictate the Graph's viewport width.
        .containerRelativeFrame(.horizontal, alignment: .leading)
        .background {
            TreeKeyboardHost(owner: keyboardOwner, onKeyDown: handleGraphKey,
                onFocusChanged: { focused in
                    keyboardFocused = focused
                    if focused {
                        if focusedRowID == nil, !isPointerReading() { focusedRowID = keyboardRows.first?.id }
                        onKeyboardFocused()
                    }
                }, onAttachedToWindow: {
                    keyboardOwner.view?.setAccessibilityIdentifier("bailey.git.graph.keyboard")
                    onKeyboardAttached()
                },
                onEditCommand: performSelectionCommand,
                canEditCommand: { isKeyboardActive && canPerformSelectionCommand($0) })
        }
        .task(id: isPresented ? key : nil) {
            guard isPresented, !displayCache.isPrepared(for: key) else { return }
            if let prepared = await GraphDisplayCache.prepare(key, previous: displayCache),
               !Task.isCancelled {
                displayCache = prepared
            }
        }
        .onChange(of: commits.last(where: { $0.stash == nil })?.id) {
            requestedLastCommit = nil
        }
        .onChange(of: repoRoot) { _, _ in
            commitMessages.removeAll()
            messageRowHeights.removeAll()
            focusedRowID = nil
            selection.clear()
            contextRowID = nil
        }
        .onChange(of: selectionScope) { _, _ in
            commitMessages.removeAll()
            messageRowHeights.removeAll()
            focusedRowID = nil
            selection.clear()
            contextRowID = nil
        }
        .onChange(of: expandedCommitIDs) { _, expanded in
            commitMessages = commitMessages.filter { expanded.contains($0.key) }
            messageRowHeights = messageRowHeights.filter { expanded.contains($0.key) }
        }
        .onChange(of: headOID) { _, _ in
            selection.clear()
        }
        .onChange(of: presentation?.display.navigationIDs) { _, ids in
            guard let ids else { return }
            selection.reconcile(visible: ids)
            if let contextRowID, !ids.contains(contextRowID) {
                self.contextRowID = nil
            }
            if let focusedRowID, !ids.contains(focusedRowID) {
                self.focusedRowID = isPointerReading() ? nil : ids.first
            } else if focusedRowID == nil && keyboardFocused && !isPointerReading() {
                focusedRowID = ids.first
            }
        }
        .onChange(of: focusedRowID) { _, id in
            if keyboardFocused, let id { revealKeyboardRow(id) }
        }
        .onChange(of: keyboardFocused) { _, focused in
            if focused, !isPointerReading(), let focusedRowID { revealKeyboardRow(focusedRowID) }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) {
            viewportWidth = $0
        }
        .tint(Color(nsColor: currentTheme.accentNSColor))
    }

    nonisolated struct GraphDisclosure: Hashable, Sendable {
        let commitID: String
        var folderKey: String? = nil
    }

    nonisolated struct GraphRow: Identifiable, Sendable {
        enum Content: Sendable {
            case commit(expanded: Bool)
            case commitDetails
            case folder(TreeDisplayModel.Row, key: String)
            case historicalFile(Commit.FileChange, row: TreeDisplayModel.Row, showDirectory: Bool)
            case worktreeFile(GitStatusModel.WorktreeChanges, GitStatusModel.Entry,
                              row: TreeDisplayModel.Row, section: String, staged: Bool, showDirectory: Bool)
            case section(label: String, count: Int)
            case placeholder(String, secondary: Bool = false)
        }

        let id: String
        let commitIndex: Int
        var parent: String? = nil
        let content: Content

        static func historyID(_ commitID: String, file: Commit.FileChange) -> String {
            commitID + "\u{0}history\u{0}" + file.id
        }

        static func worktreeID(_ commitID: String, section: String, path: String) -> String {
            commitID + "\u{0}worktree\u{0}" + section + "\u{0}" + path
        }

        enum Height: Sendable {
            case commit, standard, details

            @MainActor func points(at scale: CGFloat) -> CGFloat {
                switch self {
                case .commit: RecentCommitsView.commitRowHeight(scale)
                case .standard: TreeRowStyle.rowHeight(scale)
                case .details: 0 // Intrinsic message height is measured by the view.
                }
            }
        }

        var height: Height {
            switch content {
            case .commit: .commit
            case .commitDetails: .details
            default: .standard
            }
        }

        var isNavigable: Bool {
            switch content {
            case .commitDetails, .section, .placeholder: false
            default: true
            }
        }

        func disclosure(in commit: Commit) -> GraphDisclosure? {
            switch content {
            case .commit: GraphDisclosure(commitID: commit.id)
            case .folder(_, let key): GraphDisclosure(commitID: commit.id, folderKey: key)
            default: nil
            }
        }
    }

    nonisolated struct GraphRun: Identifiable, Sendable {
        let rows: ArraySlice<GraphRow>
        let height: GraphRow.Height
        let id: UUID
    }

    nonisolated struct GraphDisplay: Sendable {
        static let empty = GraphDisplay(rows: [])
        struct Position {
            let index: Int
            let precedingCommits: Int
            let precedingDetails: Int
            let navigationIndex: Int
            let runIndex: Int
            let height: GraphRow.Height

            @MainActor func offset(at scale: CGFloat, messageHeight: CGFloat) -> CGFloat {
                CGFloat(index - precedingCommits - precedingDetails) * GraphRow.Height.standard.points(at: scale)
                    + CGFloat(precedingCommits) * GraphRow.Height.commit.points(at: scale)
                    + messageHeight
            }
        }

        let runs: [GraphRun]
        let messageRows: [GraphRow]
        let navigation: [GraphRow]
        let navigationIDs: [String]
        let positions: [String: Position]

        init(rows: [GraphRow], previous: Self? = nil) {
            var runs: [GraphRun] = []
            var reusedRunIDs: Set<UUID> = []
            // Details do not enter keyboard positions, but their visible host
            // must survive a files/state refresh just like the commit row.
            let detailRuns: [String: UUID] = Dictionary(uniqueKeysWithValues:
                (previous?.runs ?? []).compactMap { run in
                    guard run.height == .details, let first = run.rows.first else { return nil }
                    return (first.id, run.id)
                })
            var navigation: [GraphRow] = []
            var positions: [String: Position] = [:]
            var precedingCommits = 0
            var messageRows: [GraphRow] = []
            var start = rows.startIndex
            while start < rows.endIndex {
                let height = rows[start].height
                var end = start + 1
                while end < rows.endIndex, rows[end].height == height { end += 1 }
                let slice = rows[start..<end]
                // Preserve the lazy stack when a surviving run gains or loses
                // its first row. Split/merged runs may reuse an old ID only once.
                var reusedID = height == .details ? slice.first.flatMap { detailRuns[$0.id] } : nil
                if reusedID == nil, let previous {
                    for row in slice {
                        guard let position = previous.positions[row.id] else { continue }
                        let oldRun = previous.runs[position.runIndex]
                        if oldRun.height == height, reusedRunIDs.insert(oldRun.id).inserted {
                            reusedID = oldRun.id
                            break
                        }
                    }
                }
                let runIndex = runs.count
                runs.append(GraphRun(rows: slice, height: height, id: reusedID ?? UUID()))
                for index in slice.indices {
                    let row = slice[index]
                    if row.isNavigable {
                        positions[row.id] = Position(index: index, precedingCommits: precedingCommits,
                                                     precedingDetails: messageRows.count,
                                                     navigationIndex: navigation.count, runIndex: runIndex,
                                                     height: row.height)
                        navigation.append(row)
                    }
                    if row.height == .commit { precedingCommits += 1 }
                    if row.height == .details { messageRows.append(row) }
                }
                start = end
            }
            self.runs = runs
            self.messageRows = messageRows
            self.navigation = navigation
            navigationIDs = navigation.map(\.id)
            self.positions = positions
        }
    }

    nonisolated struct GraphDisplayKey: Equatable, Sendable {
        let scope: String
        let repository: String
        let commits: [Commit]
        let historicalFiles: [String: GitStatusModel.HistoryFilesState]
        let stashFiles: [String: GitStatusModel.HistoryFilesState]
        let expanded: Set<String>
        let collapsed: Set<String>
        let mode: GitViewMode

        var prefix: String { "graph:\(scope)\u{0}\(repository)\u{0}" }

        func sameRepository(as other: Self) -> Bool {
            scope == other.scope && repository == other.repository
        }
    }

    nonisolated struct GraphDisplayCache: Sendable {
        private struct FileIndex<Value: Equatable & Sendable>: Sendable {
            let files: [Value]
            let byPath: [String: Value]
            let tree: TreeDisplayModel.PathTree

            init(_ files: [Value], section: String, row: (Value) -> TreeDisplayModel.Row) {
                self.files = files
                let mapped = files.map { (value: $0, row: row($0)) }
                byPath = Dictionary(mapped.map { ($0.row.path, $0.value) },
                                    uniquingKeysWith: { first, _ in first })
                tree = TreeDisplayModel.PathTree(mapped.map(\.row), section: section)
            }
        }

        struct Presentation: Sendable {
            let key: GraphDisplayKey
            let display: GraphDisplay
            let layout: CommitGraphLayout

            func disclosures(in ids: Set<String>) -> Set<GraphDisclosure> {
                Set(ids.compactMap { id in
                    guard let position = display.positions[id] else { return nil }
                    let row = display.navigation[position.navigationIndex]
                    return row.disclosure(in: key.commits[row.commitIndex])
                })
            }
        }

        private var cached: Presentation?
        private var layoutCache = CommitGraphLayoutCache()
        private var historical: [String: FileIndex<Commit.FileChange>] = [:]
        private var worktrees: [String: FileIndex<GitStatusModel.Entry>] = [:]

        func isPrepared(for key: GraphDisplayKey) -> Bool { cached?.key == key }

        func presentation(for key: GraphDisplayKey) -> Presentation? {
            // The old rows, commits and rails are one coherent presentation.
            // Keep it visible until the replacement is ready, even after a rewrite.
            guard let cached, cached.key.sameRepository(as: key) else { return nil }
            return cached
        }

        @concurrent static func prepare(_ key: GraphDisplayKey, previous: Self) async -> Self? {
            var cache = previous
            cache.update(for: key)
            return Task.isCancelled ? nil : cache
        }

        private mutating func update(for key: GraphDisplayKey) {
            let previous = presentation(for: key)?.display
            if previous == nil {
                historical.removeAll()
                worktrees.removeAll()
                layoutCache = CommitGraphLayoutCache()
            }
            if key.mode == .tree {
                let expanded = key.commits.filter { key.expanded.contains($0.id) }
                let historySections = Set(expanded.compactMap { commit -> String? in
                    let state = commit.stash == nil
                        ? key.historicalFiles[commit.hash]
                        : commit.stash.flatMap { key.stashFiles[$0.oid] }
                    guard case .loaded = state else { return nil }
                    return GitStatusModel.historyFolderPrefix(key.repository) + commit.id
                })
                let worktreeSections = Set(expanded.compactMap(\.worktree).flatMap { worktree in
                    let prefix = GitStatusModel.worktreeFolderPrefix(worktree.path)
                    return ["merge", "staged", "changes"].map { prefix + $0 }
                })
                historical = historical.filter { historySections.contains($0.key) }
                worktrees = worktrees.filter { worktreeSections.contains($0.key) }
            } else {
                historical.removeAll()
                worktrees.removeAll()
            }
            guard let rows = buildRows(for: key), !Task.isCancelled else { return }
            let layout = layoutCache.layout(for: key.commits)
            guard !Task.isCancelled else { return }
            cached = Presentation(key: key, display: GraphDisplay(rows: rows, previous: previous), layout: layout)
        }

        mutating func historyRows(
            _ files: [Commit.FileChange], section: String, collapsed: Set<String>,
            row: (Commit.FileChange) -> TreeDisplayModel.Row
        ) -> (nodes: [TreeDisplayModel.Row], byPath: [String: Commit.FileChange]) {
            if historical[section]?.files != files {
                historical[section] = FileIndex(files, section: section, row: row)
            }
            let index = historical[section]!
            return (index.tree.rows(collapsed: collapsed), index.byPath)
        }

        mutating func worktreeRows(
            _ files: [GitStatusModel.Entry], section: String, collapsed: Set<String>,
            disclosurePrefix: String, row: (GitStatusModel.Entry) -> TreeDisplayModel.Row
        ) -> (nodes: [TreeDisplayModel.Row], byPath: [String: GitStatusModel.Entry]) {
            if worktrees[section]?.files != files {
                worktrees[section] = FileIndex(files, section: section, row: row)
            }
            let index = worktrees[section]!
            return (index.tree.rows(collapsed: collapsed, disclosurePrefix: disclosurePrefix), index.byPath)
        }

        private static func folderID(_ commitID: String, section: String, path: String) -> String {
            commitID + "\u{0}folder\u{0}" + section + "\u{0}" + path
        }

        private mutating func buildRows(for key: GraphDisplayKey) -> [GraphRow]? {
            var rows: [GraphRow] = []
            for (index, commit) in key.commits.enumerated() {
                guard !Task.isCancelled else { return nil }
                let id = key.prefix + commit.id
                let expanded = key.expanded.contains(commit.id)
                rows.append(GraphRow(id: id, commitIndex: index, content: .commit(expanded: expanded)))
                guard expanded else { continue }
                if commit.stash == nil, commit.worktree == nil {
                    rows.append(GraphRow(id: id + "\u{0}commit-details", commitIndex: index,
                                         content: .commitDetails))
                }
                if let worktree = commit.worktree {
                    appendWorktreeRows(worktree, commit: commit, index: index, key: key, to: &rows)
                } else {
                    let state: GitStatusModel.HistoryFilesState?
                    if let stash = commit.stash {
                        state = key.stashFiles[stash.oid]
                    } else {
                        state = key.historicalFiles[commit.hash]
                    }
                    switch state {
                    case .loaded(let files):
                        appendHistoricalRows(files, commit: commit, index: index, key: key, to: &rows)
                    case .failed(let message):
                        rows.append(GraphRow(id: id + "\u{0}detail", commitIndex: index,
                                             content: .placeholder(message, secondary: true)))
                    case .loading, nil:
                        if commit.stash != nil {
                            rows.append(GraphRow(id: id + "\u{0}detail", commitIndex: index,
                                content: .placeholder(String(localized: "Loading stash changes…", table: "Git"),
                                                      secondary: true)))
                        }
                    }
                }
            }
            return rows
        }

        private mutating func appendHistoricalRows(
            _ files: [Commit.FileChange], commit: Commit, index: Int, key: GraphDisplayKey,
            to rows: inout [GraphRow]
        ) {
            let id = key.prefix + commit.id
            if files.isEmpty {
                rows.append(GraphRow(id: id + "\u{0}detail", commitIndex: index,
                    content: .placeholder(String(localized: "No changed files", table: "Git"))))
            } else if key.mode == .tree
                && (commit.stash == nil || Set(files.map(\.path)).count == files.count) {
                let section = GitStatusModel.historyFolderPrefix(key.repository) + commit.id
                let projection = historyRows(files, section: section, collapsed: key.collapsed,
                                                           row: RecentCommitsView.displayRow)
                var parents: [(path: String, id: String)] = []
                for node in projection.nodes {
                    if Task.isCancelled { return }
                    while let last = parents.last, !node.path.hasPrefix(last.path + "/") {
                        parents.removeLast()
                    }
                    let parent = parents.last?.id ?? id
                    if node.isDirectory {
                        let rowID = Self.folderID(id, section: section, path: node.path)
                        rows.append(GraphRow(id: rowID, commitIndex: index, parent: parent,
                            content: .folder(node, key: section + ":" + node.path)))
                        parents.append((node.path, rowID))
                    } else if let file = projection.byPath[node.path] {
                        rows.append(GraphRow(id: GraphRow.historyID(id, file: file),
                            commitIndex: index, parent: parent,
                            content: .historicalFile(file, row: node, showDirectory: false)))
                    }
                }
            } else {
                for file in files {
                    if Task.isCancelled { return }
                    rows.append(GraphRow(id: GraphRow.historyID(id, file: file),
                        commitIndex: index, parent: id,
                        content: .historicalFile(file, row: RecentCommitsView.displayRow(file), showDirectory: true)))
                }
            }
        }

        private mutating func appendWorktreeRows(
            _ worktree: GitStatusModel.WorktreeChanges, commit: Commit, index: Int,
            key: GraphDisplayKey, to rows: inout [GraphRow]
        ) {
            let sections: [(name: String, kind: GitStatusModel.ChangeSection, label: String)] = [
                ("merge", .merge, String(localized: "MERGE CHANGES", table: "Sidebar")),
                ("staged", .staged, String(localized: "STAGED CHANGES", table: "Sidebar")),
                ("changes", .unstaged, String(localized: "CHANGES", table: "Sidebar"))
            ]
            let worktreePrefix = GitStatusModel.worktreeFolderPrefix(worktree.path)
            for section in sections {
                let entries = worktree.entries.filter { section.kind.contains($0) }
                guard !entries.isEmpty else { continue }
                let staged = section.kind == .staged
                let parentID = key.prefix + commit.id
                rows.append(GraphRow(id: parentID + "\u{0}section\u{0}" + section.name,
                    commitIndex: index, content: .section(label: section.label, count: entries.count)))
                func displayRow(_ entry: GitStatusModel.Entry) -> TreeDisplayModel.Row {
                    .init(name: entry.fileName, path: entry.path, isDirectory: false,
                          status: .init(RecentCommitsView.worktreeDisplayStatus(entry, staged: staged)))
                }
                if key.mode == .tree {
                    let sectionKey = worktreePrefix + section.name
                    let disclosurePrefix = section.kind.folderPrefix(in: worktree.path)
                    let projection = worktreeRows(
                        entries, section: sectionKey, collapsed: key.collapsed,
                        disclosurePrefix: disclosurePrefix, row: displayRow
                    )
                    var parents: [(path: String, id: String)] = []
                    for node in projection.nodes {
                    if Task.isCancelled { return }
                        while let last = parents.last, !node.path.hasPrefix(last.path + "/") {
                            parents.removeLast()
                        }
                        let parent = parents.last?.id ?? parentID
                        if node.isDirectory {
                            let rowID = Self.folderID(parentID, section: section.name, path: node.path)
                            rows.append(GraphRow(id: rowID, commitIndex: index, parent: parent,
                                content: .folder(node, key: disclosurePrefix + node.path)))
                            parents.append((node.path, rowID))
                        } else if let entry = projection.byPath[node.path] {
                            rows.append(GraphRow(
                                id: GraphRow.worktreeID(parentID, section: section.name, path: entry.path),
                                commitIndex: index, parent: parent,
                                content: .worktreeFile(worktree, entry, row: node, section: section.name,
                                                      staged: staged, showDirectory: false)))
                        }
                    }
                } else {
                    for entry in entries {
                        if Task.isCancelled { return }
                        rows.append(GraphRow(
                            id: GraphRow.worktreeID(parentID, section: section.name, path: entry.path),
                            commitIndex: index, parent: parentID,
                            content: .worktreeFile(worktree, entry, row: displayRow(entry), section: section.name,
                                                  staged: staged, showDirectory: true)))
                    }
                }
            }
        }

    }

    private func commitRowID(_ commit: Commit) -> String {
        "graph:\(selectionScope)\u{0}\(repoRoot)\u{0}\(commit.id)"
    }

    private func historicalFileRowID(_ commit: Commit, file: Commit.FileChange) -> String {
        GraphRow.historyID(commitRowID(commit), file: file)
    }

    private func worktreeFileRowID(
        _ commit: Commit, section: String, path: String
    ) -> String {
        GraphRow.worktreeID(commitRowID(commit), section: section, path: path)
    }

    private var displayKey: GraphDisplayKey {
        let expanded = expandedCommitIDs
        let historyPrefix = GitStatusModel.historyFolderPrefix(repoRoot)
        let collapsed = viewMode == .tree ? Set(readCollapsedFolders().filter { key in
            if key.hasPrefix("worktree:"), let separator = key.firstIndex(of: "\u{0}") {
                return expanded.contains(String(key[..<separator]))
            }
            return key.hasPrefix(historyPrefix)
        }) : []
        return GraphDisplayKey(
            scope: selectionScope, repository: repoRoot, commits: commits,
            historicalFiles: historicalFilesByOID, stashFiles: stashFilesByOID,
            expanded: expanded, collapsed: collapsed,
            mode: viewMode
        )
    }

    private var graphPresentation: GraphDisplayCache.Presentation? {
        displayCache.presentation(for: displayKey)
    }

    private var graphDisplay: GraphDisplay {
        graphPresentation?.display ?? .empty
    }

    private var keyboardRows: [GraphRow] { graphDisplay.navigation }

    @ViewBuilder
    private func graphRow(
        _ row: GraphRow, commit: Commit, graph: CommitGraphLayout, gutter: CGFloat, spacing: CGFloat
    ) -> some View {
        let layout = graph.rows[row.commitIndex]
        let inset = gutter + 8 * fontScale
        switch row.content {
        case .commit(let expanded):
            commitRow(commit, graph: layout, gutter: gutter, spacing: spacing, expanded: expanded,
                      inHeadHistory: graph.knownHeadHistory.contains(commit.hash))
                .task(id: expanded && isPresented) {
                    guard expanded, isPresented, commit.stash == nil, commit.worktree == nil,
                          commitMessages[commit.hash] == nil else { return }
                    let message = await loadCommitMessage(commit)
                    guard !Task.isCancelled, isCurrentTarget(), expandedCommitIDs.contains(commit.id) else { return }
                    commitMessages[commit.hash] = message ?? ""
                }
        case .commitDetails:
            VStack(alignment: .leading, spacing: 5 * fontScale) {
                if let message = commitMessages[commit.hash], !message.isEmpty {
                    ScrollView(.horizontal) {
                        Text(verbatim: message)
                            .font(.system(size: 11 * fontScale))
                            .fixedSize()
                            .textSelection(.enabled)
                            .accessibilityIdentifier("bailey.git.commitMessage.text")
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .fixedSize(horizontal: false, vertical: true)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 8 * fontScale) {
                        if let details = historicalChangeDetails[commit.hash] {
                            GitLineCountLabels(insertions: details.insertions, deletions: details.deletions,
                                               spacing: 8 * fontScale, identifier: "bailey.git.commitDetails")
                        }
                        Text(commit.date.formatted(date: .abbreviated, time: .standard))
                            .foregroundStyle(graphSecondaryText)
                            .accessibilityIdentifier("bailey.git.commitDetails.date")
                    }
                    .font(.system(size: 10 * fontScale))
                    .monospacedDigit()
                    .fixedSize()
                    .textSelection(.enabled)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, inset)
            .padding(.trailing, TreeRowStyle.contentInset)
            .padding(.top, 6 * fontScale)
            .padding(.bottom, 4 * fontScale)
            .background { fileRails(layout.bottomRails, spacing: spacing) }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                if height > 0 { messageRowHeights[commit.hash] = height }
            }
        case .folder(let node, _):
            TreeFolderRow(
                row: node, scale: fontScale, leadingInset: inset,
                focusRing: isFocusedRow(row.id), contextRing: contextRowID == row.id,
                isSelected: selection.ids.contains(row.id),
                listActive: listFocused
            ) {
                if !selectRow(row.id) { activate(row, commit: commit) }
            }
            .background { fileRails(layout.bottomRails, spacing: spacing) }
            .background { contextTarget(for: row.id) }
            .contextMenu { disclosureMenu(for: row.id) }
        case .historicalFile(let file, let node, let showDirectory):
            changedFile(file, row: node, in: commit, showDirectory: showDirectory, inset: inset)
                .background { fileRails(layout.bottomRails, spacing: spacing) }
        case .worktreeFile(let worktree, let entry, let node, let section, let staged, let showDirectory):
            worktreeFile(entry, row: node, staged: staged, section: section, worktree: worktree,
                         commit: commit, inset: inset, showDirectory: showDirectory)
                .background { fileRails(layout.bottomRails, spacing: spacing) }
        case .section(let label, let count):
            TreeRowSurface(depth: 0, scale: fontScale, hoverEnabled: false, leadingInset: inset) { _, layout in
                HStack {
                    Text(verbatim: label)
                        .font(.system(size: 9 * fontScale, weight: .semibold))
                        .foregroundStyle(graphSecondaryText)
                    Spacer()
                    Text(count, format: .number)
                        .font(.system(size: 9 * fontScale))
                        .foregroundStyle(graphTertiaryText)
                }
                .modifier(layout)
            }
            .background { fileRails(layout.bottomRails, spacing: spacing) }
        case .placeholder(let message, let secondary):
            TreeRowSurface(depth: 0, scale: fontScale, hoverEnabled: false, leadingInset: inset) { _, layout in
                Text(verbatim: message)
                    .font(.system(size: 9.5 * fontScale))
                    .foregroundStyle(secondary ? graphSecondaryText : graphTertiaryText)
                    .modifier(layout)
            }
            .background { fileRails(layout.bottomRails, spacing: spacing) }
        }
    }

    private var listFocused: Bool {
        keyboardFocused && isKeyboardActive && controlActiveState == .key
    }

    private func isFocusedRow(_ id: String) -> Bool {
        focusedRowID == id && listFocused
    }

    private func isDisplayedHistoryFile(_ file: Commit.FileChange, in commit: Commit) -> Bool {
        guard let diff = displayedDiff, diff.repoRoot == repoRoot,
              diff.path == file.path else { return false }
        let hash = file.fromStashUntracked
            ? (commit.stash?.untrackedFilesHash ?? commit.hash) : commit.hash
        if case .commit(let openedHash, _, _) = diff.source { return openedHash == hash }
        return false
    }

    private func isDisplayedWorktreeFile(
        _ entry: GitStatusModel.Entry, staged: Bool, in worktree: GitStatusModel.WorktreeChanges
    ) -> Bool {
        guard let diff = displayedDiff else { return false }
        return diff.repoRoot == worktree.path && diff.path == entry.path
            && diff.source == (staged ? .staged : .worktree)
    }

    private var commitParents: [String: [String]] {
        Dictionary(uniqueKeysWithValues: commits.filter {
            $0.stash == nil && $0.worktree == nil
        }.map { ($0.hash, $0.parentHashes) })
    }

    /// Modifier selection does not expand commits, directories, or open a Diff.
    /// Shift uses the rendered commit order, never the HEAD ancestry.
    @discardableResult
    private func selectRow(_ id: String, commit: Bool = false) -> Bool {
        let flags = TreePointerSelection.modifiers(event: NSApp.currentEvent, window: keyboardOwner.view?.window)
        let extending = flags.contains(.shift)
        let toggling = flags.contains(.command) && !extending
        guard let presentation = graphPresentation else { return true }
        let visible = commit ? presentation.key.commits.filter {
            $0.stash == nil && $0.worktree == nil
        }.map(commitRowID) : presentation.display.navigationIDs
        selection.select(id, visible: visible, extending: extending, toggling: toggling,
                         fallbackAnchor: focusedRowID)
        focusRow(id)
        return extending || toggling
    }

    /// Reveal the row and, during keyboard navigation, its next neighbor in
    /// the direction of travel. The native viewport decides the minimum scroll.
    private func revealKeyboardRow(_ id: String, direction: Int = 0) {
        guard let presentation = graphPresentation else { return }
        let display = presentation.display
        guard isKeyboardActive, let view = keyboardOwner.view,
              view.window?.firstResponder === view,
              let scroll = view.enclosingScrollView, let document = scroll.documentView,
              let position = display.positions[id] else { return }
        let visible = scroll.documentVisibleRect
        // Measure from the Graph keyboard host inside its own scroll document.
        let top = view.convert(NSPoint(x: view.bounds.minX,
                                      y: view.isFlipped ? view.bounds.minY : view.bounds.maxY),
                               to: document)
        func rect(for position: GraphDisplay.Position) -> NSRect {
            let messages = display.messageRows.prefix(position.precedingDetails).reduce(CGFloat(0)) { total, row in
                total + (messageRowHeights[presentation.key.commits[row.commitIndex].hash] ?? 0)
            }
            let offset = position.offset(at: fontScale, messageHeight: messages)
            let height = position.height.points(at: fontScale)
            let y = document.isFlipped ? top.y + offset : top.y - offset - height
            return NSRect(x: visible.minX, y: y, width: min(1, visible.width), height: height)
        }
        var target = rect(for: position)
        let neighbor = position.navigationIndex + direction
        if direction != 0, display.navigation.indices.contains(neighbor),
           let adjacent = display.positions[display.navigation[neighbor].id] {
            let pair = target.union(rect(for: adjacent))
            if pair.height <= visible.height { target = pair }
        }
        guard target.minY < visible.minY || target.maxY > visible.maxY else { return }
        document.scrollToVisible(target)
    }

    private func moveKeyboardCursor(to id: String, direction: Int) {
        focusedRowID = id
        revealKeyboardRow(id, direction: direction)
    }

    private func focusRow(_ id: String) {
        focusedRowID = id
        if isKeyboardActive || requestKeyboardForPointer() {
            onKeyboardFocused()
            keyboardOwner.focus()
        }
    }

    private func selectContextRow(_ id: String) {
        contextRowID = id
    }

    private func dismissContextRow(_ id: String) {
        guard contextRowID == id else { return }
        contextRowID = nil
    }

    private func contextTarget(for id: String) -> ContextMenuClickTarget {
        ContextMenuClickTarget(
            onContextClick: { selectContextRow(id) },
            onMenuClosed: { dismissContextRow(id) },
            isExpectedMenu: { _ in contextRowID == id }
        )
    }

    private func applyDisclosure(_ expanded: Bool, to targets: Set<GraphDisclosure>) {
        guard isCurrentTarget(), !targets.isEmpty else { return }
        let live = targets.count > 1 ? Set(commits.map(\.id)) : nil
        var commitIDs: Set<String> = []
        var folders: Set<String> = []
        for target in targets where live?.contains(target.commitID)
            ?? commits.contains(where: { $0.id == target.commitID }) {
            if let key = target.folderKey {
                if viewMode == .tree, expandedCommitIDs.contains(target.commitID) {
                    folders.insert(key)
                }
            } else {
                commitIDs.insert(target.commitID)
            }
        }
        if !folders.isEmpty { setFolderExpansion(expanded, folders) }
        let next = expanded ? expandedCommitIDs.union(commitIDs) : expandedCommitIDs.subtracting(commitIDs)
        if next != expandedCommitIDs { expandedCommitIDs = next }
    }

    private func disclosureMenu(for id: String) -> TreeDisclosureMenu {
        let ids = TreeDisclosure.targets(at: id, in: selection.ids)
        let targets = graphPresentation?.disclosures(in: ids) ?? []
        let collapsed = readCollapsedFolders()
        return TreeDisclosureMenu(states: targets.map { target in
            target.folderKey.map { !collapsed.contains($0) } ?? expandedCommitIDs.contains(target.commitID)
        }) { expanded in
            guard let presentation = graphPresentation,
                  presentation.disclosures(in: ids) == targets else { return }
            applyDisclosure(expanded, to: targets)
        }
    }

    private func isRequestedExpanded(_ target: GraphDisclosure) -> Bool {
        target.folderKey.map { !readCollapsedFolders().contains($0) } ?? expandedCommitIDs.contains(target.commitID)
    }

    private func activate(_ row: GraphRow, commit: Commit) {
        switch row.content {
        case .commit, .folder:
            if let target = row.disclosure(in: commit) {
                applyDisclosure(!isRequestedExpanded(target), to: [target])
            }
        case .historicalFile(let file, _, _):
            openDiff(commit, file)
        case .worktreeFile(let worktree, let entry, _, _, let staged, _):
            openWorktreeDiff(worktree, entry, staged)
        case .commitDetails, .section, .placeholder:
            break
        }
    }

    private func canPerformSelectionCommand(_ action: TreeEditAction) -> Bool {
        guard isCurrentTarget() else { return false }
        switch action {
        case .selectAll:
            return graphPresentation?.key.commits.contains { $0.stash == nil && $0.worktree == nil } == true
        case .deselectAll:
            return !selection.ids.isEmpty
        default:
            return false
        }
    }

    private func performSelectionCommand(_ action: TreeEditAction) {
        guard isCurrentTarget() else { return }
        switch action {
        case .selectAll:
            guard let presentation = graphPresentation else { return }
            selection.selectAll(visible: presentation.key.commits.filter {
                $0.stash == nil && $0.worktree == nil
            }.map(commitRowID))
        case .deselectAll:
            selection.clear()
        default:
            break
        }
    }

    private func handleGraphKey(_ event: NSEvent) -> Bool {
        guard isKeyboardActive, keyboardOwner.view?.window?.firstResponder === keyboardOwner.view,
              event.modifierFlags.intersection([.control, .option]).isEmpty,
              let presentation = graphPresentation
        else { return false }
        let display = presentation.display
        let rows = display.navigation
        guard !rows.isEmpty else { return false }
        let current = focusedRowID.flatMap { display.positions[$0]?.navigationIndex }
        if event.modifierFlags.contains(.command) {
            guard let current, event.keyCode == 125 || event.keyCode == 126,
                  case .commit = rows[current].content,
                  let next = Self.navigationTarget(
                    commits: presentation.key.commits, current: presentation.key.commits[rows[current].commitIndex], parent: event.keyCode == 125,
                    alternate: event.modifierFlags.contains(.shift),
                    layout: presentation.layout
                  ) else { return false }
            moveKeyboardCursor(to: commitRowID(next), direction: event.keyCode == 125 ? 1 : -1)
            applyDisclosure(true, to: [GraphDisclosure(commitID: next.id)])
            return true
        }
        let extending = event.modifierFlags.contains(.shift)
        if !extending, let batch = TreeDisclosure.keyboardBatch(event.keyCode, cursor: focusedRowID,
                                                               selection: selection.ids) {
            let targets = presentation.disclosures(in: batch.targets)
            if !targets.isEmpty {
                applyDisclosure(batch.expanded, to: targets)
                return true
            }
        }
        switch event.keyCode {
        case 125, 126: // Down / Up: Shift extends the selection, plain arrows move focus only.
            let start = current ?? (event.keyCode == 125 ? -1 : rows.count)
            let direction = event.keyCode == 125 ? 1 : -1
            let next = max(0, min(rows.count - 1, start + direction))
            if extending {
                selection.select(rows[next].id, visible: display.navigationIDs, extending: true,
                                 fallbackAnchor: current.map { rows[$0].id })
            }
            moveKeyboardCursor(to: rows[next].id, direction: direction)
        case 49, 36, 76: // Space / Return / Enter: same action as clicking the current row
            guard !extending, let current else { return false }
            selection.select(rows[current].id, visible: display.navigationIDs)
            let row = rows[current]
            activate(row, commit: presentation.key.commits[row.commitIndex])
        case 124: // Right expands or enters the first visible child
            guard !extending, let current else { return false }
            let row = rows[current]
            let commit = presentation.key.commits[row.commitIndex]
            if let target = row.disclosure(in: commit), !isRequestedExpanded(target) {
                applyDisclosure(true, to: [target])
            } else if rows.indices.contains(current + 1), rows[current + 1].parent == row.id {
                moveKeyboardCursor(to: rows[current + 1].id, direction: 1)
            } else { return false }
        case 123: // Left collapses or selects the parent
            guard !extending, let current else { return false }
            let row = rows[current]
            let commit = presentation.key.commits[row.commitIndex]
            if let target = row.disclosure(in: commit), isRequestedExpanded(target) {
                applyDisclosure(false, to: [target])
            } else if let parent = row.parent {
                moveKeyboardCursor(to: parent, direction: -1)
            } else { return false }
        case 53:
            guard !extending else { return false }
            selection.clear() // Escape clears selection without changing the keyboard cursor.
        default: return false
        }
        return true
    }

    private func requestMoreIfNeeded(after id: String) {
        guard requestedLastCommit != id else { return }
        if loadMore() { requestedLastCommit = id }
    }

    /// Navigate only real Git commits. Worktree and Stash pseudo nodes never form edges.
    static func navigationTarget(
        commits: [Commit], current: Commit, parent: Bool, alternate: Bool,
        layout: CommitGraphLayout
    ) -> Commit? {
        guard current.stash == nil, current.worktree == nil else { return nil }
        if parent {
            let index = alternate ? 1 : 0
            guard current.parentHashes.indices.contains(index) else { return nil }
            return commits.first {
                $0.stash == nil && $0.worktree == nil && $0.hash == current.parentHashes[index]
            }
        }
        let lane = commits.firstIndex {
            $0.stash == nil && $0.worktree == nil && $0.hash == current.hash
        }.map { layout.rows.node(at: $0).lane }
        // Preserve the existing history order within each group; only direct
        // children on the current path take priority over other children.
        var sameLane: [Commit] = []
        var otherLanes: [Commit] = []
        for (commit, row) in zip(commits, layout.rows)
            where commit.stash == nil && commit.worktree == nil && commit.parentHashes.contains(current.hash) {
            if row.node.lane == lane { sameLane.append(commit) }
            else { otherLanes.append(commit) }
        }
        return (sameLane + otherLanes).dropFirst(alternate ? 1 : 0).first
    }

    private func selectAndToggle(_ commit: Commit) {
        let isRealCommit = commit.stash == nil && commit.worktree == nil
        if !selectRow(commitRowID(commit), commit: isRealCommit) {
            applyDisclosure(!expandedCommitIDs.contains(commit.id), to: [GraphDisclosure(commitID: commit.id)])
        }
    }

    private var selectedHistoryCommits: [Commit] {
        (graphPresentation?.key.commits ?? []).filter {
            $0.stash == nil && $0.worktree == nil && selection.ids.contains(commitRowID($0))
        }
    }

    private func isMultipleSelection(for id: String) -> Bool {
        selection.ids.count > 1 && selection.ids.contains(id)
    }

    static func nodeHelp(_ commit: Commit, inHeadHistory: Bool) -> String {
        if let worktree = commit.worktree {
            return [String(localized: "Uncommitted Changes", table: "Git"),
                    worktree.branch ?? String(localized: "Detached HEAD", table: "Git"),
                    worktree.path].joined(separator: "\n")
        }
        var lines = [commit.hash]
        if !commit.subject.isEmpty { lines.append(commit.subject) }
        if let stash = commit.stash {
            lines.append(stash.selector)
        } else if !commit.references.isEmpty {
            lines.append(commit.references.map(\.name).joined(separator: ", "))
        }
        if inHeadHistory {
            lines.append(String(localized: "In HEAD History", table: "Git"))
        }
        return lines.joined(separator: "\n")
    }

    nonisolated static func commitRowHeight(_ scale: CGFloat) -> CGFloat {
        max(36, ceil(38 * scale))
    }

    @ViewBuilder
    private func commitRow(
        _ commit: Commit, graph: CommitGraphLayout.Row, gutter: CGFloat,
        spacing: CGFloat, expanded: Bool, inHeadHistory: Bool
    ) -> some View {
        let id = commitRowID(commit)
        let isOrdinaryCommit = commit.stash == nil && commit.worktree == nil
        let content = TreeRowSurface(
            depth: 0, scale: fontScale,
            isSelected: selection.ids.contains(id),
            listActive: listFocused,
            focusRing: isFocusedRow(commitRowID(commit)),
            contextRing: contextRowID == commitRowID(commit),
            leadingInset: gutter, trailingInset: TreeRowStyle.contentInset,
            showsGuides: false,
            height: Self.commitRowHeight(fontScale)
        ) { hovering, layout in
            GeometryReader { bounds in
                VStack(alignment: .leading, spacing: 2 * fontScale) {
                    HStack(spacing: 4 * fontScale) {
                        if let stash = commit.stash {
                            stashBadge(stash, in: commit, colorIndex: graph.node.color)
                                .layoutPriority(1)
                        } else if commit.worktree == nil {
                            if !commit.references.isEmpty || !commit.checkedOutWorktrees.isEmpty {
                                referenceStrip(commit.references, commit: commit,
                                               colorIndex: graph.node.color)
                                    .layoutPriority(1)
                            }
                        }
                        Button { selectAndToggle(commit) } label: {
                            if commit.worktree != nil {
                                Text(verbatim: commit.subject)
                                    .font(.system(size: 12 * fontScale))
                                    .foregroundStyle(graphSecondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                ScrollView(.horizontal) {
                                    Text(verbatim: commit.subject)
                                        .font(.system(size: 12.5 * fontScale))
                                        .foregroundStyle(
                                            commit.stash == nil && commit.parentHashes.count > 1
                                                && !hovering
                                                ? graphTextColor.opacity(0.55) : graphTextColor
                                        )
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .scrollIndicators(.hidden)
                                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                                .frame(minWidth: 0,
                                       maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                        .layoutPriority(1)
                        .tooltip(isOrdinaryCommit ? "" : commit.subject)
                        .overlay {
                            if commit.worktree == nil {
                                contextTarget(for: commitRowID(commit))
                                    .contextMenu { commitContextMenu(commit) }
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel(commit.subject)
                        .accessibilityValue(expanded
                            ? String(localized: "Expanded", table: "Git")
                            : String(localized: "Collapsed", table: "Git"))
                        .accessibilityAddTraits(
                            selection.ids.contains(commitRowID(commit)) ? .isSelected : []
                        )
                        Spacer(minLength: 0)
                    }

                    HStack(alignment: .firstTextBaseline, spacing: 6 * fontScale) {
                        if let worktree = commit.worktree {
                            Text(verbatim: Self.worktreeDisplayPath(
                                worktree.path, among: worktreePaths
                            ))
                                .font(.system(size: 10 * fontScale, design: .monospaced))
                                .foregroundStyle(graphSecondaryText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .tooltip(worktree.path)
                                .accessibilityLabel(worktree.path)
                        } else {
                        Button { copy(commit.hash) } label: {
                            Text(verbatim: commit.shortHash)
                                .font(.system(size: 10.5 * fontScale, design: .monospaced))
                                .foregroundStyle(graphSecondaryText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .tooltip(isOrdinaryCommit ? "" : commit.hash)
                        .accessibilityLabel(String(localized: "Copy Commit Hash", table: "Git"))
                        .accessibilityIdentifier("bailey.git.history.copyHash")

                        Text(verbatim: commit.author)
                            .font(.system(size: 11 * fontScale))
                            .foregroundStyle(graphSecondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)

                        Spacer(minLength: 3)

                        Text(verbatim: commit.relativeDate)
                            .font(.system(size: 10.5 * fontScale))
                            .foregroundStyle(graphSecondaryText)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .frame(width: max(0, bounds.size.width - gutter - TreeRowStyle.contentInset))
                .modifier(layout)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(graphTextColor.opacity(0.09))
                        .frame(height: 0.5)
                        .padding(.leading, gutter)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: Self.commitRowHeight(fontScale))
        }
        .background {
            CommitGraphRails(
                row: graph,
                isHead: commit.references.contains {
                    $0.kind == .currentBranch || $0.kind == .detachedHead
                },
                isStash: commit.stash != nil,
                isWorktree: commit.worktree != nil,
                fontScale: fontScale, laneSpacing: spacing
            )
        }
        .overlay(alignment: .topLeading) {
            graphNodeButton(commit, lane: graph.node.lane, spacing: spacing,
                            showsNodeHelp: !isOrdinaryCommit, inHeadHistory: inHeadHistory)
        }
        .contentShape(Rectangle())
        .onTapGesture { selectAndToggle(commit) }
        content
            .background { contextTarget(for: id) }
            .contextMenu { commitContextMenu(commit) }
    }

    private func graphNodeButton(
        _ commit: Commit, lane: Int, spacing: CGFloat, showsNodeHelp: Bool, inHeadHistory: Bool
    ) -> some View {
        let label = commit.worktree.map { $0.branch ?? $0.path } ?? "\(commit.shortHash): \(commit.subject)"
        let title = showsNodeHelp ? Self.nodeHelp(commit, inHeadHistory: inHeadHistory) : ""
        return Button { selectAndToggle(commit) } label: {
            Circle()
                .fill(Color.clear)
                .frame(width: 14 * fontScale, height: 14 * fontScale)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .offset(
            x: (8 + CGFloat(lane) * spacing - 7) * fontScale,
            y: Self.commitRowHeight(fontScale) / 2 - 7 * fontScale
        )
        .tooltip(title)
        .accessibilityLabel(label)
        .accessibilityValue(commit.worktree?.path ?? commit.hash)
    }

    @ViewBuilder
    private func commitContextMenu(_ commit: Commit) -> some View {
        disclosureMenu(for: commitRowID(commit))
        if isMultipleSelection(for: commitRowID(commit)) {
            multipleSelectionMenu()
        } else if let stash = commit.stash {
            stashActions(stash)
        } else if commit.worktree == nil {
            hostedCommitMenu(commit)
            Button(String(localized: "Create Branch…", table: "Git")) {
                createBranch(commit)
            }
            .disabled(!canSwitchBranch)
            Button(String(localized: "Create Tag…", table: "Git")) {
                addTag(commit)
            }
            .disabled(!canSwitchBranch)
            Divider()
            Button(String(localized: "Cherry Pick…", table: "Git")) {
                commitAction(commit, .cherryPick)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Revert…", table: "Git")) {
                commitAction(commit, .revert)
            }
            .disabled(!canActOnCommit)
            if canActOnCommit {
                Menu(String(localized: "History", table: "Git")) {
                    Button(GitStatusModel.CommitAction.checkout.title) {
                        commitAction(commit, .checkout)
                    }
                    Button(String(localized: "Merge…", table: "Git")) {
                        commitAction(commit, .merge)
                    }
                    Button(String(localized: "Rebase…", table: "Git")) {
                        commitAction(commit, .rebase)
                    }
                    Button(String(localized: "Reset…", table: "Git")) {
                        commitAction(commit, .reset)
                    }
                    if canDropCommit(commit) {
                        Button(String(localized: "Drop…", table: "Git")) {
                            commitAction(commit, .drop)
                        }
                    }
                }
            }
            Divider()
            Button(String(localized: "Copy Commit Hash", table: "Git")) {
                copy(commit.hash)
            }
            Button(String(localized: "Copy Commit Subject", table: "Git")) {
                copy(commit.subject)
            }
        }
    }

    @ViewBuilder
    private func multipleSelectionMenu() -> some View {
        let selected = selectedHistoryCommits
        if selected.count == selection.ids.count {
            let hashes = selected.map(\.hash)
            let allOrdinary = selected.allSatisfy { $0.parentHashes.count <= 1 }
            let parents = commitParents
            let canDrop = !GitStatusModel.historyRewriteTargets(
                selected: hashes, kind: .drop, head: headOID, root: repoRoot,
                worktrees: worktreeLocations, parents: parents
            ).isEmpty
            let canSquash = !GitStatusModel.historyRewriteTargets(
                selected: hashes, kind: .squash, head: headOID, root: repoRoot,
                worktrees: worktreeLocations, parents: parents
            ).isEmpty
            Button(String(localized: "Copy Hashes", table: "Git")) {
                copy(hashes.joined(separator: "\n"))
            }
            Button(String(localized: "Copy Subjects", table: "Git")) {
                copy(selected.map(\.subject).joined(separator: "\n"))
            }
            Button(String(localized: "Copy Summaries", table: "Git")) {
                copy(selected.map { $0.hash + " " + $0.subject }.joined(separator: "\n"))
            }
            Divider()
            ForEach(GitStatusModel.CommitBatchAction.allCases, id: \.self) { action in
                Button(action.title) { commitBatchAction(hashes, action) }
                    .disabled(!canActOnCommit || !allOrdinary || (action == .drop && !canDrop))
            }
            Button(String(localized: "Squash…", table: "Git")) {
                squashAction(hashes)
            }
            .disabled(!canActOnCommit || !canSquash)
        }
    }

    private struct HostedRemote: Identifiable {
        let id: String
        let rawURL: String
        let link: GitHostedRemoteURL
    }

    private func hostedRemote(_ name: String) -> HostedRemote? {
        guard let raw = remoteURLs[name],
              let link = GitHostedRemoteURL(remoteURL: raw, hostProviders: hostProviders) else { return nil }
        return .init(id: name, rawURL: raw, link: link)
    }

    private func hostedCommitRemotes(_ commit: Commit) -> [HostedRemote] {
        let containing = knownRemotesByCommit[commit.hash] ?? []
        return remotes.filter { containing.contains($0) }.compactMap(hostedRemote)
            .filter { $0.link.commitURL(commit.hash) != nil }
    }

    @ViewBuilder
    private func hostedCommitMenu(_ commit: Commit) -> some View {
        let available = hostedCommitRemotes(commit)
        if let remote = available.first {
            let object = GitStatusModel.HostedObject.commit(commit.hash)
            if available.count == 1 {
                Button(String(localized: "Open Commit on \(remote.link.provider.title)", table: "Git")) {
                    openHosted(remote.id, object, remote.rawURL)
                }
            } else {
                Menu(String(localized: "Open Commit in Browser", table: "Git")) {
                    ForEach(available) { remote in
                        Button("\(remote.link.provider.title) · \(remote.id)") {
                            openHosted(remote.id, object, remote.rawURL)
                        }
                    }
                }
            }
            Divider()
        }
    }

    @ViewBuilder
    private func hostedBranchMenu(_ reference: Reference, commit: Commit) -> some View {
        if let branch = hostedBranch(reference, commit.hash),
           let source = hostedRemote(branch.remote), source.link.branchURL(branch.branch) != nil {
            let object = GitStatusModel.HostedObject.branch(reference, oid: commit.hash)
            Button(String(localized: "Open Branch on \(source.link.provider.title)", table: "Git")) {
                openHosted(source.id, object, source.rawURL)
            }
            Divider()
        }
    }

    static func worktreeDisplayPath(_ path: String, among paths: [String]) -> String {
        let components = (path as NSString).pathComponents.filter { $0 != "/" }
        guard !components.isEmpty else { return path }
        for length in 1...components.count {
            let suffix = Array(components.suffix(length))
            let matches = paths.filter {
                Array(($0 as NSString).pathComponents.filter { $0 != "/" }.suffix(length))
                    == suffix
            }
            if matches.count == 1 { return suffix.joined(separator: "/") }
        }
        return path
    }

    static func worktreeDisplayLabel(
        _ location: GitStatusModel.WorktreeLocation, among paths: [String]
    ) -> String {
        let name = worktreeDisplayPath(location.path, among: paths)
        return location.branch ?? String(localized: "\(name) · No branch", table: "Git")
    }

    nonisolated static func worktreeDisplayStatus(_ entry: GitStatusModel.Entry,
                                      staged: Bool) -> Character {
        entry.isConflict ? "U" : staged ? entry.staged : entry.unstaged
    }

    private func worktrees(
        for reference: Reference, in commit: Commit
    ) -> [GitStatusModel.WorktreeLocation] {
        switch reference.kind {
        case .currentBranch, .localBranch:
            commit.checkedOutWorktrees.filter { $0.branch == reference.name }
        case .detachedHead:
            commit.checkedOutWorktrees.filter { $0.branch == nil }
        default:
            []
        }
    }

    private var worktreePaths: [String] {
        let displayed = graphPresentation?.key.commits ?? []
        return Array(Set([repoRoot] + displayed.flatMap { $0.checkedOutWorktrees.map(\.path) }
            + displayed.compactMap { $0.worktree?.path }))
    }

    private func checkedOutWorktreeIndicator(
        _ commit: Commit, colorIndex: Int
    ) -> some View {
        let locations = commit.checkedOutWorktrees
        let paths = locations.map(\.path)
        let location = locations.first { $0.path == repoRoot }
            ?? locations.first { $0.branch == nil } ?? locations[0]
        let label = Self.worktreeDisplayLabel(location, among: worktreePaths)
        let outline = RoundedRectangle(cornerRadius: 4 * fontScale)
        let palette = graphPalette
        return Button { selectAndToggle(commit) } label: {
            HStack(spacing: 0) {
                Image(systemName: "square.stack")
                    .font(.system(size: Self.badgeFontSize * fontScale))
                    .foregroundStyle(palette.iconColor(colorIndex))
                    .frame(width: Self.badgeIconSize * fontScale,
                           height: Self.badgeHeight * fontScale)
                    .background(palette.color(colorIndex))
                if viewportWidth >= 180 * fontScale {
                    Text(verbatim: label)
                        .font(.system(size: Self.badgeFontSize * fontScale, weight: .medium))
                        .foregroundStyle(graphTextColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: min(128, max(52, viewportWidth * 0.32)) * fontScale)
                        .padding(.horizontal, Self.badgeHorizontalPadding * fontScale)
                }
                if locations.count > 1 {
                    Text("\(locations.count)")
                        .font(.system(size: Self.badgeFontSize * fontScale, weight: .medium))
                        .padding(.trailing, Self.badgeHorizontalPadding * fontScale)
                }
            }
            .foregroundStyle(graphSecondaryText)
            .frame(height: Self.badgeHeight * fontScale)
            .background(graphTextColor.opacity(0.04))
            .clipShape(outline)
            .overlay(outline.stroke(graphTextColor.opacity(0.35), lineWidth: 1 * fontScale))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .tooltip(label + "\n" + paths.joined(separator: "\n"))
        .accessibilityLabel(label + ", " + String(localized: "Worktree", table: "Git")
                            + ": " + paths.joined(separator: ", "))
        .background {
            contextTarget(for: commitRowID(commit))
        }
        .contextMenu {
            disclosureMenu(for: commitRowID(commit))
            if isMultipleSelection(for: commitRowID(commit)) {
                multipleSelectionMenu()
            } else if let head = commit.references.first(where: { $0.kind == .detachedHead }) {
                referenceActions(head, commit: commit)
            } else if let location = locations.first, locations.count == 1 {
                worktreeActions(location)
            } else {
                ForEach(locations, id: \.path) { location in
                    Menu(Self.worktreeDisplayPath(location.path, among: worktreePaths)) {
                        worktreeActions(location)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func worktreeActions(_ location: GitStatusModel.WorktreeLocation) -> some View {
        Button(String(localized: "Open Worktree", table: "Git")) {
            worktreeAction(location, .open)
        }
        .disabled(!canActOnWorktrees || location.isPrunable)
        if canRevealInFinder {
            Button(String(localized: "Reveal in Finder", table: "Git")) {
                worktreeAction(location, .revealInFinder)
            }
            .disabled(!canActOnWorktrees || location.isPrunable)
        }
        Button(String(localized: "Remove Worktree…", table: "Git"), role: .destructive) {
            worktreeAction(location, .remove)
        }
        .disabled(!canActOnWorktrees || location.isMain
                  || location.isLocked || location.isPrunable)
    }

    private func stashBadge(
        _ stash: GitStatusModel.Stash, in commit: Commit, colorIndex: Int
    ) -> some View {
        let outline = RoundedRectangle(cornerRadius: 4 * fontScale)
        let palette = graphPalette
        return Button { selectAndToggle(commit) } label: {
            HStack(spacing: 0) {
                Image(systemName: "archivebox")
                    .font(.system(size: Self.badgeFontSize * fontScale))
                    .foregroundStyle(palette.iconColor(colorIndex))
                    .frame(width: Self.badgeIconSize * fontScale,
                           height: Self.badgeHeight * fontScale)
                    .background(palette.color(colorIndex))
                if viewportWidth >= 180 * fontScale {
                    Text(verbatim: stash.selector)
                        .font(.system(size: Self.badgeFontSize * fontScale, weight: .medium))
                        .foregroundStyle(graphTextColor)
                        .padding(.horizontal, Self.badgeHorizontalPadding * fontScale)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(height: Self.badgeHeight * fontScale)
            .background(graphTextColor.opacity(0.06))
            .clipShape(outline)
            .overlay(outline.stroke(graphTextColor.opacity(0.35),
                                    lineWidth: 1 * fontScale))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .tooltip(stash.selector + ": " + stash.message)
        .accessibilityLabel(stash.selector)
        .accessibilityAddTraits(
            selection.ids.contains(commitRowID(commit)) ? .isSelected : []
        )
        .background {
            contextTarget(for: commitRowID(commit))
        }
        .contextMenu {
            disclosureMenu(for: commitRowID(commit))
            if isMultipleSelection(for: commitRowID(commit)) {
                multipleSelectionMenu()
            } else {
                stashActions(stash)
            }
        }
    }

    @ViewBuilder
    private func stashActions(_ stash: GitStatusModel.Stash) -> some View {
        ForEach(GitStatusModel.StashAction.allCases, id: \.self) { action in
            Button(action.title) { stashAction(stash, action) }
                .disabled(!canActOnStash)
        }
        Divider()
        Button(String(localized: "Copy Stash Name", table: "Git")) { copy(stash.selector) }
        Button(String(localized: "Copy Stash Hash", table: "Git")) { copy(stash.oid) }
    }

    private func referenceStrip(
        _ references: [Reference], commit: Commit, colorIndex: Int
    ) -> some View {
        let groups = GitGraphReferenceGroup.grouped(
            references, remotes: remotes, worktrees: commit.checkedOutWorktrees
        )
        let primary = groups.first?.primary
        let showsWorktree = !commit.checkedOutWorktrees.isEmpty
            && (primary == nil || primary?.kind == .detachedHead
                || primary.map { worktrees(for: $0, in: commit).isEmpty } == true)
        let hidden = showsWorktree
            ? groups.flatMap(\.references).filter { $0.kind != .detachedHead }
            : (groups.first?.remotes ?? []) + groups.dropFirst().flatMap(\.references)
        return HStack(spacing: 3 * fontScale) {
            if showsWorktree {
                checkedOutWorktreeIndicator(commit, colorIndex: colorIndex)
            } else if let primary {
                referenceBadge(primary, commit: commit, colorIndex: colorIndex)
            }
            if !hidden.isEmpty {
                let referencesMenu = Menu {
                    ForEach(hidden) { reference in
                        Menu(reference.name) {
                            referenceActions(reference, commit: commit)
                        }
                    }
                } label: {
                    Text("+\(hidden.count)")
                        .font(.system(size: Self.badgeFontSize * fontScale, weight: .medium))
                        .foregroundStyle(graphSecondaryText)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .tooltip(hidden.map(\.name).joined(separator: ", "))
                .accessibilityLabel(hidden.map(\.name).joined(separator: ", "))
                if isMultipleSelection(for: commitRowID(commit)) {
                    referencesMenu
                        .background { contextTarget(for: commitRowID(commit)) }
                        .contextMenu {
                            disclosureMenu(for: commitRowID(commit))
                            multipleSelectionMenu()
                        }
                } else {
                    referencesMenu
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func referenceBadge(
        _ reference: Reference, commit: Commit, colorIndex: Int
    ) -> some View {
        let current = reference.kind == .currentBranch
        let matched = worktrees(for: reference, in: commit)
        let outline = RoundedRectangle(cornerRadius: 4 * fontScale)
        let palette = graphPalette
        return Button { selectAndToggle(commit) } label: {
            HStack(spacing: 0) {
                Image(systemName: reference.kind == .tag ? "tag.fill"
                      : reference.kind == .detachedHead ? "circle"
                      : "arrow.triangle.branch")
                    .font(.system(size: Self.badgeFontSize * fontScale))
                    .foregroundStyle(palette.iconColor(colorIndex))
                    .frame(width: Self.badgeIconSize * fontScale,
                           height: Self.badgeHeight * fontScale)
                    .background(palette.color(colorIndex))
                if viewportWidth >= 180 * fontScale {
                    Text(verbatim: reference.name)
                        .font(.system(size: Self.badgeFontSize * fontScale,
                                      weight: current ? .semibold : .medium))
                        .foregroundStyle(graphTextColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: min(88, max(42, viewportWidth * 0.22)) * fontScale)
                        .padding(.horizontal, Self.badgeHorizontalPadding * fontScale)
                }
                if !matched.isEmpty {
                    Image(systemName: "square.stack")
                        .font(.system(size: 8 * fontScale))
                        .foregroundStyle(graphSecondaryText)
                    if commit.checkedOutWorktrees.count > 1 {
                        Text("\(commit.checkedOutWorktrees.count)")
                            .font(.system(size: Self.badgeFontSize * fontScale))
                            .foregroundStyle(graphSecondaryText)
                    }
                    Spacer(minLength: Self.badgeHorizontalPadding * fontScale)
                        .frame(width: Self.badgeHorizontalPadding * fontScale)
                }
            }
            .frame(height: Self.badgeHeight * fontScale)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(graphTextColor.opacity(0.04))
        .clipShape(outline)
        .overlay(outline.stroke(current ? palette.color(colorIndex)
                                        : graphTextColor.opacity(0.35),
                                lineWidth: 1 * fontScale))
        .tooltip(reference.name + (matched.isEmpty ? ""
              : "\n" + matched.map(\.path).joined(separator: "\n")))
        .accessibilityLabel(reference.name + (matched.isEmpty ? ""
            : ", " + String(localized: "Worktree", table: "Git")))
        .background {
            contextTarget(for: commitRowID(commit))
        }
        .contextMenu {
            disclosureMenu(for: commitRowID(commit))
            if isMultipleSelection(for: commitRowID(commit)) {
                multipleSelectionMenu()
            } else {
                referenceActions(reference, commit: commit)
            }
        }
    }

    @ViewBuilder
    private func referenceActions(_ reference: Reference, commit: Commit) -> some View {
        switch reference.kind {
        case .currentBranch, .localBranch, .remoteBranch, .remoteAlias:
            hostedBranchMenu(reference, commit: commit)
        case .tag, .detachedHead:
            // A local tag does not prove the tag has been pushed.
            hostedCommitMenu(commit)
        }
        let matches = worktrees(for: reference, in: commit)
        if !matches.isEmpty {
            let locations = commit.checkedOutWorktrees.count > 1
                ? commit.checkedOutWorktrees : matches
            Menu(String(localized: "Worktree", table: "Git")) {
                if let location = locations.first, locations.count == 1 {
                    worktreeActions(location)
                } else {
                    ForEach(locations, id: \.path) { location in
                        Menu(Self.worktreeDisplayPath(location.path, among: worktreePaths)) {
                            worktreeActions(location)
                        }
                    }
                }
            }
            Divider()
        }
        switch reference.kind {
        case .currentBranch, .localBranch:
            if reference.kind == .localBranch && canCreateWorktree(reference) {
                Button(String(localized: "Create Worktree…", table: "Git")) {
                    createWorktree(reference, commit)
                }
                .disabled(!canActOnWorktrees)
            }
            if reference.kind == .localBranch {
                Button(String(localized: "Switch to This Branch", table: "Git")) {
                    switchBranch(reference.name, commit.hash)
                }
                .disabled(!canSwitchBranch)
            }
            Button(String(localized: "Rename Branch…", table: "Git")) {
                branchAction(reference, commit, .rename)
            }
            .disabled(!canActOnCommit)
            if reference.kind == .localBranch {
                Button(String(localized: "Delete Branch…", table: "Git")) {
                    branchAction(reference, commit, .delete)
                }
                .disabled(!canActOnCommit)
                Button(String(localized: "Merge into Worktree…", table: "Git")) {
                    branchAction(reference, commit, .merge)
                }
                .disabled(!canActOnCommit)
                Button(String(localized: "Rebase Worktree onto This Branch…", table: "Git")) {
                    branchAction(reference, commit, .rebase)
                }
                .disabled(!canActOnCommit)
            }
            Button(String(localized: "Push Branch…", table: "Git")) {
                branchAction(reference, commit, .push)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Create Archive…", table: "Git")) {
                branchAction(reference, commit, .archive)
            }
            .disabled(!canActOnCommit)
            Divider()
            Button(String(localized: "Copy Branch Name", table: "Git")) {
                copy(reference.name)
            }
        case .tag:
            if isAnnotatedTag(reference.name) {
                Button(String(localized: "View Tag Details", table: "Git")) {
                    tagAction(reference, commit, .details)
                }
                .disabled(!canReadTagDetails)
            }
            Button(String(localized: "Delete Tag…", table: "Git")) {
                tagAction(reference, commit, .delete)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Push Tag…", table: "Git")) {
                tagAction(reference, commit, .push)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Create Archive…", table: "Git")) {
                tagAction(reference, commit, .archive)
            }
            .disabled(!canActOnCommit)
            Divider()
            Button(String(localized: "Copy Tag Name", table: "Git")) {
                copy(reference.name)
            }
        case .detachedHead:
            Button(String(localized: "Copy Commit Hash", table: "Git")) { copy(commit.hash) }
        case .remoteAlias:
            Button(String(localized: "Copy Remote Branch Name", table: "Git")) {
                copy(reference.name)
            }
        case .remoteBranch:
            Button(String(localized: "Checkout Remote Branch…", table: "Git")) {
                remoteAction(reference, commit, .checkout)
            }
            .disabled(!canActOnCommit)
            if canFetchRemoteBranch(reference) {
                Button(String(localized: "Fetch into Local Branch…", table: "Git")) {
                    remoteAction(reference, commit, .fetch)
                }
                .disabled(!canActOnCommit)
            }
            Button(String(localized: "Merge into Worktree…", table: "Git")) {
                remoteAction(reference, commit, .merge)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Pull into Current Branch…", table: "Git")) {
                remoteAction(reference, commit, .pull)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Delete Remote Branch…", table: "Git")) {
                remoteAction(reference, commit, .delete)
            }
            .disabled(!canActOnCommit)
            Button(String(localized: "Create Archive…", table: "Git")) {
                remoteAction(reference, commit, .archive)
            }
            .disabled(!canActOnCommit)
            Divider()
            Button(String(localized: "Copy Remote Branch Name", table: "Git")) {
                copy(reference.name)
            }
        }
    }

    private func worktreeFile(
        _ entry: GitStatusModel.Entry, row: TreeDisplayModel.Row, staged: Bool,
        section: String, worktree: GitStatusModel.WorktreeChanges, commit: Commit,
        inset: CGFloat, showDirectory: Bool
    ) -> some View {
        let id = worktreeFileRowID(commit,
            section: section, path: entry.path)
        return TreeFileRow(
            row: row, scale: fontScale,
            directory: showDirectory ? entry.directory : nil,
            displayed: isDisplayedWorktreeFile(entry, staged: staged, in: worktree),
            isSelected: selection.ids.contains(id), listActive: listFocused,
            focusRing: isFocusedRow(id), contextRing: contextRowID == id,
            leadingInset: inset,
            accessibilityHint: staged
                ? String(localized: "Open Staged Diff", table: "Git")
                : String(localized: "Open Working Changes", table: "Git"),
            open: {
                if !selectRow(id) { openWorktreeDiff(worktree, entry, staged) }
            }
        ) { _ in EmptyView() }
        .background { if isMultipleSelection(for: id) { contextTarget(for: id) } }
        .contextMenu { if isMultipleSelection(for: id) { disclosureMenu(for: id) } }
    }

    @ViewBuilder
    private func changedFile(
        _ file: Commit.FileChange, row: TreeDisplayModel.Row,
        in commit: Commit, showDirectory: Bool, inset: CGFloat
    ) -> some View {
        let id = historicalFileRowID(commit, file: file)
        let content = TreeFileRow(
            row: row, scale: fontScale,
            directory: showDirectory ? file.directory : nil,
            displayed: isDisplayedHistoryFile(file, in: commit),
            isSelected: selection.ids.contains(id),
            listActive: listFocused,
            focusRing: isFocusedRow(id),
            contextRing: contextRowID == id,
            leadingInset: inset,
            accessibilityHint: String(localized: "Opens changes", table: "Sidebar"),
            accessibilityID: "bailey.git.history.file",
            open: {
                if !selectRow(id) { openDiff(commit, file) }
            }
        ) { _ in EmptyView() }
        let hasFileActions = file.status != "D" && commit.stash == nil
        if hasFileActions || isMultipleSelection(for: id) {
            content
                .background { contextTarget(for: id) }
                .contextMenu {
                    disclosureMenu(for: id)
                    if hasFileActions && !isMultipleSelection(for: id) {
                        Button(String(localized: "Open File", table: "Sidebar")) {
                            fileAction(commit, file, .workingFile(.open))
                        }
                        Button(String(localized: "View File at Revision", table: "Git")) {
                            fileAction(commit, file, .viewRevision)
                        }
                        .disabled(isBinaryFile(commit, file) && !FileTab.supportsVersionPreview(file.path))
                        Button(String(localized: "Compare with Working File", table: "Git")) {
                            fileAction(commit, file, .compareWorktree)
                        }
                        .disabled(isBinaryFile(commit, file) && !FileTab.supportsVersionPreview(file.path))
                        Divider()
                        HistoricalWorkingFileAction.pathMenu(isLocal: canRevealInFinder) {
                            fileAction(commit, file, .workingFile($0))
                        }
                        Divider()
                        Button(String(localized: "Reset File to Revision…", table: "Git")) {
                            fileAction(commit, file, .resetFile)
                        }
                        .disabled(!canActOnCommit)
                    }
                }
        } else {
            content
        }
    }

    private nonisolated static func displayRow(_ file: Commit.FileChange) -> TreeDisplayModel.Row {
        TreeDisplayModel.Row(name: file.fileName, path: file.path, isDirectory: false,
                             status: .init(file.status))
    }

    private func fileRails(_ rails: [CommitGraphLayout.Rail], spacing: CGFloat) -> some View {
        CommitGraphRails(bottomRails: rails, fontScale: fontScale, laneSpacing: spacing)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

struct GitGraphPalette {
    // Twelve stable lane identities, using Ghostty's normal and bright ANSI hues.
    private static let slots = [4, 5, 2, 3, 6, 1, 12, 13, 10, 11, 14, 9]

    private static var palettes: [GhosttyThemeDefinition: Self] = [:]

    static func resolved(theme: GhosttyThemeDefinition) -> Self {
        if let palette = palettes[theme] { return palette }
        let palette = Self(theme: theme)
        palettes[theme] = palette
        return palette
    }

    let colors: [NSColor]
    let iconInks: [NSColor]
    private let disconnected: NSColor

    init(theme: GhosttyThemeDefinition) {
        let background = theme.backgroundNSColor.usingColorSpace(.sRGB) ?? theme.backgroundNSColor
        let foreground = theme.foregroundNSColor.usingColorSpace(.sRGB) ?? theme.foregroundNSColor
        let fallback = Self.contrast(foreground, background) >= 2.5
            ? foreground : (Self.luminance(background) >= 0.18 ? NSColor.black : .white)
        func visible(_ color: NSColor) -> NSColor {
            if Self.contrast(color, background) >= 2.5 { return color }
            for step in 1...10 {
                let mixed = color.blended(withFraction: CGFloat(step) / 10, of: fallback) ?? fallback
                if Self.contrast(mixed, background) >= 2.5 { return mixed }
            }
            return fallback
        }
        var lanes: [NSColor] = []
        for slot in Self.slots {
            let base = (theme.paletteNSColor(slot) ?? theme.accentNSColor)
                .usingColorSpace(.sRGB) ?? theme.accentNSColor
            var candidate = visible(base)
            if lanes.contains(where: { Self.distance(candidate, $0) < 0.12 }) {
                var hue: CGFloat = 0
                var saturation: CGFloat = 0
                var brightness: CGFloat = 0
                var alpha: CGFloat = 0
                base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
                let lightBackdrop = Self.luminance(background) >= 0.18
                search: for shade in 0...4 {
                    let delta = CGFloat(shade) * 0.15
                    let value = lightBackdrop ? max(0.2, brightness - delta)
                                              : min(1, brightness + delta)
                    for step in 1...24 {
                        let shift = CGFloat((step + 1) / 2) * (step.isMultiple(of: 2) ? -0.06 : 0.06)
                        let hueValue = (hue + shift + 2).truncatingRemainder(dividingBy: 1)
                        let variant = NSColor(calibratedHue: hueValue,
                            saturation: max(saturation, 0.55), brightness: value, alpha: 1)
                        let adjusted = visible(variant.usingColorSpace(.sRGB) ?? variant)
                        if lanes.allSatisfy({ Self.distance(adjusted, $0) >= 0.12 }) {
                            candidate = adjusted
                            break search
                        }
                    }
                }
            }
            lanes.append(candidate)
        }
        colors = lanes
        iconInks = colors.map { Self.luminance($0) >= 0.18 ? .black : .white }
        disconnected = foreground.withAlphaComponent(0.55)
    }

    func color(_ index: Int) -> Color {
        if index == CommitGraphLayout.unconnectedWorktreeColor {
            return Color(nsColor: disconnected)
        }
        return Color(nsColor: colors[index % colors.count])
    }

    func iconColor(_ index: Int) -> Color {
        Color(nsColor: iconInks[index % iconInks.count])
    }

    private static func luminance(_ color: NSColor) -> CGFloat {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent)
            + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
    }

    private static func contrast(_ left: NSColor, _ right: NSColor) -> CGFloat {
        let a = luminance(left)
        let b = luminance(right)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private static func distance(_ left: NSColor, _ right: NSColor) -> CGFloat {
        let a = left.usingColorSpace(.sRGB) ?? left
        let b = right.usingColorSpace(.sRGB) ?? right
        return max(abs(a.redComponent - b.redComponent),
                   abs(a.greenComponent - b.greenComponent),
                   abs(a.blueComponent - b.blueComponent))
    }
}

struct CommitGraphRails: View {
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    private static let firstLaneX: CGFloat = 8

    static func spacing(lanes: Int, viewportWidth: CGFloat, scale: CGFloat) -> CGFloat {
        guard lanes > 1, viewportWidth > 0 else { return 9 }
        let maxGutter = viewportWidth * 0.34 / scale
        return min(9, max(0, (maxGutter - firstLaneX - 8) / CGFloat(lanes - 1)))
    }

    static func gutter(lanes: Int, spacing: CGFloat, scale: CGFloat) -> CGFloat {
        (firstLaneX + CGFloat(max(0, lanes - 1)) * spacing + 8) * scale
    }

    var row: CommitGraphLayout.Row? = nil
    var bottomRails: [CommitGraphLayout.Rail] = []
    var isHead = false
    var isStash = false
    var isWorktree = false
    let fontScale: CGFloat
    let laneSpacing: CGFloat

    private func laneX(_ lane: Int) -> CGFloat {
        (Self.firstLaneX + CGFloat(lane) * laneSpacing) * fontScale
    }

    var body: some View {
        let _ = themeChanges.revision
        let theme = Theme.terminal(dark: colorScheme == .dark)
        let palette = GitGraphPalette.resolved(theme: theme)
        Canvas { context, size in
            let middle = size.height / 2
            let backdrop = Color(nsColor: theme.backgroundNSColor)
            let separation = StrokeStyle(
                lineWidth: min(4, max(2, laneSpacing - 0.6)) * fontScale,
                lineCap: .round, lineJoin: .round
            )
            let stroke = StrokeStyle(
                lineWidth: 2 * fontScale, lineCap: .round, lineJoin: .round
            )
            if let row {
                for link in row.links {
                    var path = Path()
                    let linkColor: Int
                    switch link {
                    case .incoming(let rail):
                        path.move(to: CGPoint(x: laneX(rail.lane), y: 0))
                        path.addLine(to: CGPoint(x: laneX(rail.lane), y: middle))
                        linkColor = rail.color
                    case .outgoing(let rail):
                        path.move(to: CGPoint(x: laneX(rail.lane), y: middle))
                        path.addLine(to: CGPoint(x: laneX(rail.lane), y: size.height))
                        linkColor = rail.color
                    case .through(let rail):
                        path.move(to: CGPoint(x: laneX(rail.lane), y: 0))
                        path.addLine(to: CGPoint(x: laneX(rail.lane), y: size.height))
                        linkColor = rail.color
                    case .depart(let from, let to, let color):
                        let x1 = laneX(from)
                        let x2 = laneX(to)
                        path.move(to: CGPoint(x: x1, y: middle))
                        path.addCurve(
                            to: CGPoint(x: x2, y: size.height),
                            control1: CGPoint(x: x1, y: middle + size.height / 5),
                            control2: CGPoint(x: x2, y: size.height - size.height / 5)
                        )
                        linkColor = color
                    case .arrive(let from, let to, let color):
                        let x1 = laneX(from)
                        let x2 = laneX(to)
                        path.move(to: CGPoint(x: x1, y: 0))
                        path.addCurve(
                            to: CGPoint(x: x2, y: middle),
                            control1: CGPoint(x: x1, y: size.height / 5),
                            control2: CGPoint(x: x2, y: middle - size.height / 5)
                        )
                        linkColor = color
                    }
                    context.stroke(path, with: .color(backdrop), style: separation)
                    context.stroke(path, with: .color(palette.color(linkColor)),
                                   style: stroke)
                }
                let radius = 4 * fontScale
                let x = laneX(row.node.lane)
                let node = Path(ellipseIn: CGRect(
                    x: x - radius, y: middle - radius, width: 2 * radius, height: 2 * radius
                ))
                let nodeColor = palette.color(row.node.color)
                if isWorktree {
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: x, y: middle - radius - 1.5 * fontScale))
                    diamond.addLine(to: CGPoint(x: x + radius + 1.5 * fontScale, y: middle))
                    diamond.addLine(to: CGPoint(x: x, y: middle + radius + 1.5 * fontScale))
                    diamond.addLine(to: CGPoint(x: x - radius - 1.5 * fontScale, y: middle))
                    diamond.closeSubpath()
                    context.fill(diamond, with: .color(backdrop))
                    context.stroke(diamond, with: .color(nodeColor), lineWidth: 2 * fontScale)
                } else if isHead || isStash {
                    context.fill(node, with: .color(backdrop))
                    context.stroke(node, with: .color(nodeColor), lineWidth: 2 * fontScale)
                    if isStash {
                        let innerRadius = 1.8 * fontScale
                        let inner = Path(ellipseIn: CGRect(
                            x: x - innerRadius, y: middle - innerRadius,
                            width: 2 * innerRadius, height: 2 * innerRadius
                        ))
                        context.stroke(inner, with: .color(nodeColor), lineWidth: fontScale)
                    }
                } else {
                    context.fill(node, with: .color(nodeColor))
                }
            } else {
                for rail in bottomRails {
                    var path = Path()
                    path.move(to: CGPoint(x: laneX(rail.lane), y: 0))
                    path.addLine(to: CGPoint(x: laneX(rail.lane), y: size.height))
                    context.stroke(path, with: .color(backdrop), style: separation)
                    context.stroke(path, with: .color(palette.color(rail.color)),
                                   style: stroke)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Shared Git line-count presentation for commit metadata and Changes headers.
struct GitLineCountLabels: View {
    let insertions: Int
    let deletions: Int
    let spacing: CGFloat
    let identifier: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let theme = Theme.terminal(dark: colorScheme == .dark)
        HStack(spacing: spacing) {
            Text(verbatim: "+\(insertions.formatted())")
                .foregroundStyle(Color(nsColor: theme.paletteNSColor(2) ?? theme.foregroundNSColor))
                .accessibilityLabel(String(localized: "\(insertions) insertions", table: "Git"))
                .accessibilityIdentifier(identifier + ".insertions")
            Text(verbatim: "−\(deletions.formatted())")
                .foregroundStyle(Color(nsColor: theme.paletteNSColor(1) ?? theme.foregroundNSColor))
                .accessibilityLabel(String(localized: "\(deletions) deletions", table: "Git"))
                .accessibilityIdentifier(identifier + ".deletions")
        }
        .monospacedDigit()
        .lineLimit(1)
    }
}

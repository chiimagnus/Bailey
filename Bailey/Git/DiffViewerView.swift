import AppKit
import Foundation
import Observation
import SwiftUI

/// Lightweight UI state that should follow Bailey across launches without
/// becoming a user-facing TOML setting.
@MainActor
@Observable
final class DiffViewPreferences {
    static let shared = DiffViewPreferences()

    private static let layoutKey = "diffView.layout"
    @ObservationIgnored private let defaults: UserDefaults

    var diffStyle: DiffLayoutStyle {
        didSet {
            defaults.set(diffStyle.rawValue, forKey: Self.layoutKey)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let rawValue = defaults.string(forKey: Self.layoutKey),
           let style = DiffLayoutStyle(rawValue: rawValue) {
            diffStyle = style
        } else {
            diffStyle = .unified
        }
    }
}

/// Values match the existing persisted unified/split preference.
enum DiffLayoutStyle: String {
    case unified
    case split
}

/// Compute a text layout only when a visible pane needs it. The editable
/// worktree never displays these review documents unless Git requires a
/// separate canonical comparison, so building all three on every load wastes
/// main-thread time and memory.
@MainActor
final class DiffDisplay {
    let id = UUID()
    let computation: DiffComputation
    private let oldRuns: [DiffHighlightRun]
    private let newRuns: [DiffHighlightRun]
    private let baseAttributes: [NSAttributedString.Key: Any]

    fileprivate init(computation: DiffComputation, inputs: DiffDisplayInputs,
         font: NSFont, paragraphStyle: NSParagraphStyle, textColor: NSColor) {
        self.computation = computation
        oldRuns = inputs.oldRuns
        newRuns = inputs.newRuns
        baseAttributes = [.font: font, .foregroundColor: textColor,
                          .paragraphStyle: paragraphStyle]
    }

    lazy var unifiedText = DiffSyntaxHighlighter.attributedDocument(
        computation.unified, oldRuns: oldRuns, newRuns: newRuns,
        baseAttributes: baseAttributes
    )
    lazy var leftText = DiffSyntaxHighlighter.attributedDocument(
        computation.splitLeft, oldRuns: oldRuns, newRuns: newRuns,
        baseAttributes: baseAttributes
    )
    lazy var rightText = DiffSyntaxHighlighter.attributedDocument(
        computation.splitRight, oldRuns: oldRuns, newRuns: newRuns,
        baseAttributes: baseAttributes
    )
}

/// The readonly split side, projected from the same live buffer as edit decorations.
struct DiffEditableBaseline {
    let id = UUID()
    let document: DiffSideDocument
    let text: NSAttributedString
}

private struct DiffDisplayInputs {
    let core: DiffCore
    let oldRuns: [DiffHighlightRun]
    let newRuns: [DiffHighlightRun]
}

/// Git and worktree text live with the tab, surviving view remounts and
/// refreshing live sources when selected.
@MainActor
@Observable
final class DiffTab: nonisolated Identifiable {
    nonisolated enum Source: Hashable, Sendable, Codable {
        case worktree
        case staged
        case commit(hash: String, parent: String?, status: String)
        case revision(hash: String)
        case revisionWorktree(hash: String)

        var isLive: Bool {
            switch self {
            case .worktree, .staged, .revisionWorktree: true
            case .commit, .revision: false
            }
        }

        var isPlainRevision: Bool {
            if case .revision = self { return true }
            return false
        }
    }

    nonisolated let id = UUID()

    /// Absolute repository root the diff runs in.
    let repoRoot: String
    /// Repo-relative path, as porcelain reports it.
    let path: String
    /// The single source of truth for a worktree, index, historical diff, or revision.
    /// Different sources of the same path own different native tabs and snapshots.
    let source: Source
    var untracked: Bool {
        didSet { if untracked != oldValue { onSnapshotChange?() } }
    }
    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    /// Resolved current file path for Revision ↔ Worktree after an actual rename.
    /// Nil if the worktree side is absent (a deletion).
    private(set) var resolvedWorktreePath: String?
    /// Previous path when the change is a rename/copy; the "before" side
    /// reads from here so renames diff old file → new file like VS Code.
    var origPath: String? {
        didSet { if origPath != oldValue { onSnapshotChange?() } }
    }

    private(set) var error: String?
    private(set) var hasLoadedContent = false
    private(set) var isLoading = true
    private(set) var isUnmerged = false
    private(set) var isEditable = false
    private(set) var isDirty = false
    private(set) var hasQueuedNativeEdit = false
    func setHasQueuedNativeEdit(_ value: Bool) {
        hasQueuedNativeEdit = value
        if value { invalidateReload() }
        else { publishReadOnlyDraft() }
    }
    private(set) var fileEncoding = TextFileEncoding.utf8
    @ObservationIgnored private var preferredEncoding: TextFileEncoding?
    private var saveFailure = WorkspaceSaveFailure()
    var saveError: String? {
        get { saveFailure.message }
        set { saveFailure.message = newValue }
    }
    /// Why this file cannot be written, or nil while it is writable. Set when
    /// the remote machine it lives on is no longer reachable.
    private(set) var readOnlyReason: String?

    let preferences: DiffViewPreferences
    private(set) var oldContent = ""
    private var comparisonOld = ""
    private var comparisonNew = ""
    private var editComparisonOld: String?
    private(set) var newContent = ""
    private(set) var display: DiffDisplay?
    private(set) var editDecorations = DiffDecorations.empty
    private(set) var editFolds: [DiffEditFold] = []
    private(set) var editFoldsReady = false
    @ObservationIgnored private(set) var editPresentationRevision: UInt = 0
    private(set) var editableBaseline: DiffEditableBaseline?
    /// Owned by the tab, never by a transient SwiftUI mount.
    @ObservationIgnored var nativeSurface: DiffNativeSurface?
    let textFind = TextFind()

    // Every live tab owns syntax work even when no grammar matches its file.
    var isRetired: Bool { syntaxWork == nil }

    func mountNativeSurface() -> DiffNativeSurface {
        if let nativeSurface { return nativeSurface }
        let surface = DiffNativeSurface(diff: self)
        if surface.diff != nil { nativeSurface = surface }
        return surface
    }

    func retireContent() {
        // Actual Project close has resolved saving. A cached SwiftUI model
        // must no longer own any native or derived document.
        guard let syntaxWork else { return }
        self.syntaxWork = nil
        syntaxWork.context.cancel()
        invalidateReload()
        displayTask?.cancel()
        displayCoreTask?.cancel()
        editTask?.cancel()
        displayTask = nil
        displayCoreTask = nil
        editTask = nil
        targetGeneration &+= 1
        nativeSurface?.retireNativeDocument()
        nativeSurface = nil

        oldContent = ""
        comparisonOld = ""
        comparisonNew = ""
        editComparisonOld = nil
        newContent = ""
        savedNewContent = ""
        savedSourceVersion = nil
        pendingTextPublication = nil
        textEditDelta = .init()
        reversibleEdit = nil
        display = nil
        displayInputs = nil
        editableBaseline = nil
        editDecorations = .empty
        editFolds = []
        revealedOldLines = []
        saveError = nil
        hasLoadedContent = false
        hasChanges = false
        isEditable = false
        editorActive = false
        isDirty = false
        hasQueuedNativeEdit = false
        editFoldsReady = false
    }

    private(set) var hasChanges = false
    private(set) var encodingOnlyChange: String?
    /// A writable worktree owns one editor; historical and staged snapshots remain read-only.
    var isEditing: Bool { source == .worktree && isEditable }
    /// Transient editing intent; the native editor remains the only text/Undo owner.
    private(set) var editorActive = false

    func setEditorActive(_ active: Bool) {
        if editorActive != active { editorActive = active }
    }

    /// A changed file must not mount full source while its first diff is computing.
    /// An already-active editor remains visible through saves and refreshes.
    var canPresentNativeContent: Bool {
        guard hasLoadedContent else { return false }
        if source.isPlainRevision || isDirty { return true }
        // Once mounted, the worktree editor survives save/reload while its new
        // diff projection is being prepared; only initial display waits for it.
        if isEditing && (nativeSurface != nil || editorActive || !hasChanges) { return true }
        return display != nil && (!isEditing || editFoldsReady)
    }
    /// A non-invertible clean filter needs Git's canonical Review alongside the raw editor.
    var showsCanonicalComparison: Bool { isEditing && editComparisonOld != nil }

    private nonisolated static let maxBytes = 5 << 20
    @ObservationIgnored private var savedNewContent = ""
    /// Immutable raw bytes version accepted with the editable worktree snapshot.
    @ObservationIgnored private var savedSourceVersion: WorkspaceFileVersion?
    @ObservationIgnored private var pendingTextPublication: TextFileEncoding.Publication?
    var editedNewContent: String { nativeSurface?.editedText ?? savedNewContent }
    @ObservationIgnored private var textEditDelta = TextEditDelta()
    @ObservationIgnored private var reversibleEdit: (
        range: NSRange, removed: String, inserted: String, wasClean: Bool
    )?
    @ObservationIgnored private(set) var editBufferRevision: UInt = 0
    @ObservationIgnored private var displayGeneration: UInt = 0
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var displayCoreTask: Task<DiffCore?, Never>?
    @ObservationIgnored private var hasAppeared = false
    @ObservationIgnored private var displayInputs: DiffDisplayInputs?
    @ObservationIgnored private var revealedOldLines: [Range<Int>] = []
    @ObservationIgnored private var editGeneration: UInt = 0
    @ObservationIgnored private var editTask: Task<Void, Never>?
    @ObservationIgnored private var reloadGeneration: UInt = 0
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var lastSaveTask: Task<Void, Never>?
    @ObservationIgnored private var fileMutationHeld = false
    @ObservationIgnored private var saveDeferredUntilMutation = false
    @ObservationIgnored private var originalFileMovedOrDeleted = false
    var isSaving: Bool { lastSaveTask != nil }
    @ObservationIgnored private var saveLatestRequested = false
    @ObservationIgnored private var pendingEncodingSaves: [TextFileEncoding] = []
    @ObservationIgnored var autoSaveSuspendedForClose = false
    @ObservationIgnored private var targetGeneration: UInt = 0
    /// The workspace this diff reads. The tab keeps its own, so it never
    /// follows the session onto another machine — and re-binds to a new
    /// connection to the same machine when one arrives.
    @ObservationIgnored private var backend: WorkspaceBackend
    @ObservationIgnored private var syntaxWork: (
        context: Task<DiffHighlightContext?, Never>, original: DiffSyntaxSource, modified: DiffSyntaxSource
    )?
    /// The workspace this diff belongs to: nil for this Mac, else the machine
    /// it was opened from. Part of the tab's identity, so the same path on two
    /// machines is two tabs, and a diff opened locally is never read-only.
    let workspaceIdentity: String?

    init(
        repoRoot: String,
        path: String,
        source: Source,
        untracked: Bool,
        origPath: String?,
        backend: WorkspaceBackend,
        workspaceIdentity: String?,
        preferences: DiffViewPreferences = .shared
    ) {
        self.backend = backend
        self.workspaceIdentity = workspaceIdentity
        self.preferences = preferences
        self.repoRoot = repoRoot
        self.path = path
        self.source = source
        self.untracked = untracked
        self.origPath = origPath
        // Compile the immutable syntax query while Git and file IO are
        // running, rather than adding first-use compilation after the read.
        syntaxWork = (Task { await DiffSyntaxHighlighter.context(for: path) }, .init(), .init())
        reload()
    }

    deinit {
        syntaxWork?.context.cancel()
        reloadTask?.cancel()
        displayTask?.cancel()
        displayCoreTask?.cancel()
        editTask?.cancel()
    }

    /// Whether the file can be edited right now: a regular worktree file whose
    /// machine is still reachable.
    var isEditableNow: Bool {
        isEditable && readOnlyReason == nil
    }

    func reopen(using encoding: TextFileEncoding?) {
        guard !isRetired, !hasSaveConflict else { return }
        guard !isDirty, !hasQueuedNativeEdit, !isSaving, !fileMutationHeld, pendingTextPublication == nil else {
            saveError = String(localized: "Save or discard edits before changing encoding.", table: "Git")
            return
        }
        preferredEncoding = encoding
        reload()
    }

    // MARK: - Remote workspace

    /// Re-checks this tab against the project's connections: adopts a live
    /// workspace for its own machine, or marks it read-only. Driven by the
    /// project rather than by the session the tab was opened from, because a
    /// user who reconnects in another terminal of the same project is
    /// reconnecting to the same machine.
    func reevaluateWorkspace(in project: Project) {
        guard let workspaceIdentity else { return }
        rebindWorkspace(to: project.connectedWorkspace(for: workspaceIdentity))
    }

    func rebindWorkspace(to live: WorkspaceBackend?) {
        guard !isRetired, !originalFileMovedOrDeleted, let workspaceIdentity else { return }
        guard let live else {
            setReadOnly(true, destination: workspaceIdentity)
            return
        }
        guard readOnlyReason != nil || (backend as AnyObject) !== (live as AnyObject) else { return }
        if readOnlyReason == nil {
            targetGeneration &+= 1
            invalidateReload()
        }
        // A reconnection is a new channel; reading or saving over the old one
        // fails, so the tab takes the live one.
        backend = live
        setReadOnly(false, destination: workspaceIdentity)
        // No-op while the buffer is dirty, so edits made during the outage
        // survive and can now be saved.
        reload()
    }

    private func setReadOnly(_ isReadOnly: Bool, destination: String) {
        let reason = isReadOnly
            ? String(
                localized: "Disconnected from \(destination) — read-only until reconnected", table: "Git",
                comment: "Diff banner. The placeholder is a remote machine as user@host."
            )
            : nil
        guard readOnlyReason != reason else { return }
        targetGeneration &+= 1
        invalidateReload()
        readOnlyReason = reason
        nativeSurface?.setWorktreeEditable(isEditableNow)
        publishReadOnlyDraft()
        if isEditing { refreshEditDecorations(immediate: true) }
    }

    /// Publish a retained draft when the origin becomes read-only, or after
    /// its already accepted input reaches the native buffer.
    private func publishReadOnlyDraft() {
        guard readOnlyReason != nil, isDirty else { return }
        let draft = editedNewContent
        guard !newContent.utf8.elementsEqual(draft.utf8) else { return }
        newContent = draft
        revealedOldLines.removeAll()
        recomputeDisplay()
    }

    var name: String {
        (path as NSString).lastPathComponent
    }

    var title: String {
        switch source {
        case .commit(let hash, let parent, let status):
            let after = "\(name) (\(hash.prefix(7)))"
            guard let parent else { return after }
            let beforeName = ((origPath ?? path) as NSString).lastPathComponent
            let before = "\(beforeName) (\(parent.prefix(7)))"
            switch status {
            case "A": return after
            case "D": return before
            default: return "\(before) ↔ \(after)"
            }
        case .revision(let hash):
            return "\(name) (\(hash.prefix(7)))"
        case .revisionWorktree(let hash):
            return "\(name) (\(hash.prefix(7))) ↔ Worktree"
        case .staged:
            return String(localized: "\(name) (Staged)", table: "Git", comment: "Tab title for the staged diff of a file.")
        case .worktree:
            return name
        }
    }

    /// Tab strip and switcher label. A remote diff says which machine it is
    /// on; a local diff reads exactly as it always has.
    var tabTitle: String {
        guard let workspaceIdentity else { return title }
        return "\(workspaceIdentity): \(title)"
    }

    private func invalidateReload() {
        reloadGeneration &+= 1
        reloadTask?.cancel()
        reloadTask = nil
        isLoading = false
    }

    func reload(snapshotAttempt: Int = 0) {
        // While the machine is unreachable both sides can only fail to load,
        // and an error would replace the diff the user was reading.
        guard !isRetired, readOnlyReason == nil, !isDirty, !hasQueuedNativeEdit,
              pendingTextPublication == nil, saveFailure.conflict == nil else { return }
        // The last accepted snapshot can finish rendering while Git rereads.
        // Only a different accepted snapshot supersedes its projection.
        invalidateReload()
        let generation = reloadGeneration
        isLoading = true
        error = nil
        let root = repoRoot
        let path = path
        let oldPath = origPath ?? path
        let source = source
        let untracked = untracked
        let chosenEncoding = preferredEncoding

        let backend = self.backend

        reloadTask = Task { [weak self] in
            // Run Git on a cancellable child owned by this reload, not an
            // untracked detached task that survives tab close or selection.
            guard let git = await Self.runBackgroundDiffWork({
                var failure: String?
                var old = ""
                var oldEncoding: TextFileEncoding?
                var newFromGit: String?
                var newFromGitEncoding: TextFileEncoding?
                var worktreePath = path
                var unmerged = false
                var oldOID: String?
                var oldFromIndex = false
                var oldIsLFS = false
                var stagedOutdated = false
                func take(_ result: (text: String, error: String?)) -> String {
                    if let error = result.error { failure = error }
                    return result.text
                }
                switch source {
                case .commit(let hash, let parent, let status):
                    if status != "A", let parent {
                        let previous = await Self.requiredGitContent(
                            .tree(revision: parent, path: oldPath), in: root,
                            backend: backend, override: chosenEncoding)
                        old = take((previous.text, previous.error))
                        oldEncoding = previous.encoding
                    }
                    if status == "D" {
                        let deleted = await Self.firstGitContent(
                            [.tree(revision: hash, path: path)], in: root,
                            backend: backend, override: chosenEncoding
                        )
                        newFromGit = take((deleted.text, deleted.error))
                        newFromGitEncoding = deleted.encoding
                    } else {
                        let next = await Self.requiredGitContent(
                            .tree(revision: hash, path: path), in: root,
                            backend: backend, override: chosenEncoding)
                        newFromGit = take((next.text, next.error))
                        newFromGitEncoding = next.encoding
                    }
                case .revision(let hash):
                    let revision = await Self.requiredGitContent(
                        .tree(revision: hash, path: path), in: root,
                        backend: backend, override: chosenEncoding)
                    newFromGit = take((revision.text, revision.error))
                    newFromGitEncoding = revision.encoding
                case .revisionWorktree(let hash):
                    let revision = await Self.requiredGitContent(
                        .tree(revision: hash, path: path), in: root,
                        backend: backend, override: chosenEncoding)
                    old = take((revision.text, revision.error))
                    oldEncoding = revision.encoding
                    oldOID = revision.oid
                    oldIsLFS = revision.isLFS
                    switch await GitHistoricalFileLocator.resolve(
                        root: root, path: path, revision: hash, backend: backend
                    ) {
                    case .found(let current): worktreePath = current
                    case .missing: newFromGit = ""
                    case .failed(let message): failure = message
                    }
                case .staged:
                    async let previous = Self.firstGitContent(
                        [.tree(revision: "HEAD", path: oldPath)], in: root,
                        backend: backend, override: chosenEncoding
                    )
                    async let indexed = Self.firstGitContent(
                        [.index(path: path, stages: [0])], in: root,
                        backend: backend, override: chosenEncoding
                    )
                    let (earlier, staged) = await (previous, indexed)
                    old = take((earlier.text, earlier.error))
                    oldEncoding = earlier.encoding
                    newFromGit = take((staged.text, staged.error))
                    newFromGitEncoding = staged.encoding
                    unmerged = staged.isUnmerged
                    if staged.isUnmerged && staged.error == nil {
                        failure = String(localized: "Unresolved merge conflict", table: "Git")
                    }
                    if failure == nil {
                        // Parallel HEAD/index reads lock each object's bytes,
                        // not the repository generation. Recheck both selected
                        // OIDs before publishing a potentially mixed snapshot.
                        async let currentHead = Self.gitObject(
                            .tree(revision: "HEAD", path: oldPath), in: root, backend: backend
                        )
                        async let currentIndex = Self.gitObject(
                            .index(path: path, stages: [0]), in: root, backend: backend
                        )
                        let (headNow, indexNow) = await (currentHead, currentIndex)
                        if let issue = headNow.error ?? indexNow.error {
                            failure = issue
                        } else {
                            stagedOutdated = headNow.oid != earlier.oid
                                || indexNow.oid != staged.oid
                                || indexNow.isUnmerged != staged.isUnmerged
                        }
                    }
                case .worktree:
                    if !untracked {
                        let earlier = await Self.firstGitContent(
                            [.index(path: oldPath, stages: [0, 2, 1]),
                             .tree(revision: "HEAD", path: oldPath)],
                            in: root, backend: backend, override: chosenEncoding
                        )
                        unmerged = earlier.isUnmerged
                        old = take((earlier.text, earlier.error))
                        oldEncoding = earlier.encoding
                        oldOID = earlier.oid
                        oldFromIndex = earlier.fromIndex
                        oldIsLFS = earlier.isLFS
                    }
                }
                return (old: old, oldEncoding: oldEncoding,
                        newFromGit: newFromGit, newEncoding: newFromGitEncoding,
                        worktreePath: worktreePath, failure: failure, unmerged: unmerged,
                        stagedOutdated: stagedOutdated, oldOID: oldOID,
                        oldFromIndex: oldFromIndex, oldIsLFS: oldIsLFS)
            }), !Task.isCancelled else { return }

            var failure = git.failure
            let new: String
            var newEncoding = git.newEncoding ?? .utf8
            var worktreeBytes: Data?
            var sourceVersion: WorkspaceFileVersion?
            let editable: Bool
            if let newFromGit = git.newFromGit {
                new = newFromGit
                editable = false
            } else if failure != nil {
                new = ""
                editable = false
            } else {
                let worktree: (text: String, error: String?, encoding: TextFileEncoding?,
                               bytes: Data?, version: WorkspaceFileVersion?)
                if case .worktree = source {
                    // File IO and metadata lookup are independent. On SSH,
                    // serializing them adds an avoidable full round trip.
                    async let fileIsEditable = Self.isEditableWorktreeFile(
                        root: root, path: git.worktreePath, backend: backend)
                    worktree = await Self.readWorktreeFile(
                        root: root, path: git.worktreePath, backend: backend,
                        override: chosenEncoding)
                    editable = await fileIsEditable
                } else {
                    worktree = await Self.readWorktreeFile(
                        root: root, path: git.worktreePath, backend: backend,
                        override: chosenEncoding)
                    editable = false
                }
                new = worktree.text
                newEncoding = worktree.encoding ?? .utf8
                worktreeBytes = worktree.bytes
                sourceVersion = worktree.version
                if let error = worktree.error { failure = error }
            }
            var baseline = git.old
            var reviewNew = new
            var editBaseline: String?
            var verifiedCore: DiffCore?
            var snapshotOutdated = git.stagedOutdated
            if failure == nil, !snapshotOutdated, let oldOID = git.oldOID, !git.unmerged {
                let projected = await Self.gitComparisonBaseline(
                    source: source, oldPath: oldPath, path: path,
                    worktreePath: git.worktreePath, oldFromIndex: git.oldFromIndex,
                    root: root, oldOID: oldOID, oldIsLFS: git.oldIsLFS,
                    old: git.old, worktree: new,
                    oldEncoding: git.oldEncoding, newEncoding: newEncoding,
                    worktreeBytes: worktreeBytes, override: chosenEncoding, backend: backend
                )
                if let content = projected.content {
                    baseline = content.old
                    reviewNew = content.new
                    editBaseline = content.editBaseline
                    verifiedCore = projected.core
                }
                if let error = projected.error { failure = error }
                snapshotOutdated = projected.outdated
            }
            let encodingOnlyChange: String?
            if let previousEncoding = git.oldEncoding,
               previousEncoding != newEncoding,
               DiffEngine.haveSameUTF8(git.old, new),
               DiffEngine.haveSameUTF8(baseline, reviewNew) {
                encodingOnlyChange = "\(previousEncoding.name) → \(newEncoding.name)"
            } else {
                encodingOnlyChange = nil
            }
            let result = (
                old: git.old, baseline: baseline, reviewNew: reviewNew,
                encodingOnlyChange: encodingOnlyChange,
                editBaseline: editBaseline, verifiedCore: verifiedCore,
                new: new, failure: failure,
                snapshotOutdated: snapshotOutdated,
                unmerged: git.unmerged, editable: editable, encoding: newEncoding,
                sourceVersion: source == .worktree && editable ? sourceVersion : nil,
                resolvedPath: source.isLive ? git.worktreePath : nil
            )
            // The connection may have dropped while these reads were in
            // flight; their failure must not become the tab's content.
            guard let self, self.reloadGeneration == generation,
                  self.readOnlyReason == nil, !Task.isCancelled
            else { return }
            defer {
                if self.reloadGeneration == generation { self.reloadTask = nil }
            }
            guard !self.isDirty else { return }
            if result.snapshotOutdated {
                if snapshotAttempt < 3 {
                    try? await Task.sleep(for: .milliseconds(90))
                    guard self.reloadGeneration == generation, !self.isDirty else { return }
                    self.reload(snapshotAttempt: snapshotAttempt + 1)
                    return
                }
                self.isLoading = false
                self.error = String(localized: "Git file changed while loading. Refresh to retry.", table: "Git")
                return
            }
            self.isLoading = false
            self.error = result.failure
            guard result.failure == nil else {
                // A broken repository must not erase a previously loaded review.
                self.isEditable = false
                return
            }
            self.hasLoadedContent = true
            self.isUnmerged = result.unmerged
            self.isEditable = result.editable && result.failure == nil
            self.fileEncoding = result.encoding
            self.savedSourceVersion = result.sourceVersion
            self.resolvedWorktreePath = result.resolvedPath
            let filteredBaselineChanged: Bool
            switch (self.editComparisonOld, result.editBaseline) {
            case (nil, nil): filteredBaselineChanged = false
            case (let previous?, let current?):
                filteredBaselineChanged = !DiffEngine.haveSameUTF8(previous, current)
            default: filteredBaselineChanged = true
            }
            let baselineChanged = !DiffEngine.haveSameUTF8(self.oldContent, result.old)
                || !DiffEngine.haveSameUTF8(self.comparisonOld, result.baseline)
                || filteredBaselineChanged
            let changed = baselineChanged
                || !DiffEngine.haveSameUTF8(self.comparisonNew, result.reviewNew)
                || !DiffEngine.haveSameUTF8(self.newContent, result.new)
                || self.encodingOnlyChange != result.encodingOnlyChange
            self.oldContent = result.old
            self.comparisonOld = result.baseline
            self.comparisonNew = result.reviewNew
            self.encodingOnlyChange = result.encodingOnlyChange
            self.hasChanges = !DiffEngine.haveSameUTF8(result.baseline, result.reviewNew)
                || result.encodingOnlyChange != nil
            self.editComparisonOld = result.editBaseline
            self.newContent = result.new
            if changed {
                if baselineChanged { self.revealedOldLines.removeAll() }
                self.editFoldsReady = false
                self.editFolds = []
                self.editDecorations = .empty
                if baselineChanged { self.editableBaseline = nil }
                self.editPresentationRevision &+= 1
                self.display = nil  // Never pair an old review with a newly accepted worktree snapshot.
            }
            if changed || (self.hasChanges && self.display == nil && self.displayTask == nil) {
                self.recomputeDisplay(core: result.verifiedCore)
            }
            if !DiffEngine.haveSameUTF8(self.editedNewContent, result.new) {
                self.editBufferRevision &+= 1
            }
            self.savedNewContent = result.new
            self.textEditDelta = .init()
            self.reversibleEdit = nil
            if self.isEditing { self.refreshEditDecorations(immediate: true) }
            self.isDirty = false
            self.saveError = nil
        }
    }

    /// The initial read starts in init; a first view mount must not launch another read.
    func refreshOnAppear() {
        guard hasAppeared else { hasAppeared = true; return }
        refreshWhenSelected(preservePendingDisplay: true)
    }

    /// Actual selection refreshes a live diff. Reopening the same Git Changes
    /// row or remounting its view must not duplicate ongoing preparation.
    func refreshWhenSelected(preservePendingDisplay: Bool = false) {
        guard !isRetired else { return }
        if readOnlyReason != nil, let workspaceIdentity {
            SSHHostWorkspaces.retryConnection(for: workspaceIdentity, path: repoRoot + "/" + path)
            return
        }
        guard source.isLive, !isLoading, !preservePendingDisplay || displayTask == nil else { return }
        reload()
    }

    /// The native storage is the only writable text; ordinary edits update
    /// a small difference tally instead of rereading the entire document.
    func nativeTextDidChange(previousRange: NSRange, removed: String?, replacement: String, acceptedReplay: Bool) {
        guard isEditing, isEditableNow || acceptedReplay else { return }
        let previouslyClean = !isDirty
        let reverted = reversibleEdit.map { previous in
            previous.wasClean && previous.range.location == previousRange.location
                && previousRange.length == previous.inserted.utf16.count
                && replacement.utf16.elementsEqual(previous.removed.utf16)
        } ?? false
        if reverted {
            textEditDelta = .init()
            reversibleEdit = nil
            isDirty = pendingTextPublication?.changesText == true
        } else {
            if let removed, textEditDelta.record(removing: removed, inserting: replacement) {
                reversibleEdit = (previousRange, removed, replacement, previouslyClean)
            } else {
                textEditDelta.invalidate()
                reversibleEdit = nil
            }
            refreshNativeDirtyState()
        }
        if previouslyClean && isDirty { invalidateReload() }
        refreshEditDecorations()
    }

    private func refreshNativeDirtyState() {
        let current = editedNewContent
        let textDirty = textEditDelta.differs(length: (current as NSString).length, text: current, from: savedNewContent)
        isDirty = textDirty || pendingTextPublication?.changesText == true
    }

    func setDiffStyle(_ style: DiffLayoutStyle) {
        guard !isRetired, preferences.diffStyle != style else { return }
        nativeSurface?.rememberScrollAnchor()
        preferences.diffStyle = style
        if isEditing { refreshEditDecorations(immediate: true) }
    }

    /// Generate review rows and syntax tokens off the main actor. Superseded
    /// results never overwrite a newer local/remote target or edit.
    func recomputeDisplay(core verifiedCore: DiffCore? = nil) {
        guard let syntaxWork else { return }
        displayGeneration &+= 1
        let generation = displayGeneration
        displayInputs = nil
        displayTask?.cancel()
        displayTask = nil
        displayCoreTask?.cancel()
        displayCoreTask = nil
        guard !source.isPlainRevision, hasLoadedContent, hasChanges else {
            display = nil
            return
        }
        let before = comparisonOld
        let after = comparisonNew
        let revealedLines = revealedOldLines
        let highlightModified = !isEditing || showsCanonicalComparison
        // The edit decorations and review projection use the same initial
        // old/new snapshot. Share the expensive line diff instead of running
        // Myers twice while the initial worktree pane waits to appear.
        let coreTask = Task.detached(priority: .userInitiated) { () -> DiffCore? in
            guard !Task.isCancelled else { return nil }
            return verifiedCore ?? DiffCore.computeIfActive(
                oldText: before, newText: after, cancellation: { Task.isCancelled }
            )
        }
        displayCoreTask = coreTask
        displayTask = Task { [weak self] in
            guard let core = await coreTask.value, !Task.isCancelled else { return }
            let computed: DiffComputation? = await Self.runBackgroundDiffWork {
                DiffComputation.build(core: core, revealedLines: revealedLines)
            }
            guard let computation = computed else { return }
            do {
                guard let self, !Task.isCancelled,
                      self.displayGeneration == generation else { return }
                let plain = DiffDisplayInputs(core: core, oldRuns: [], newRuns: [])
                self.displayCoreTask = nil
                // Do not retain the tab across a long syntax parse: a closed
                // tab must be able to cancel and release its own work.
                self.publishDisplay(computation, inputs: plain)
                if self.isEditing && self.preferences.diffStyle == .split {
                    self.refreshEditDecorations(immediate: true)
                }
            }
            let context = await syntaxWork.context.value
            let captures = await Self.captureVisibleSyntax(
                before: before, after: after, computation: computation, context: context,
                originalSyntax: syntaxWork.original, modifiedSyntax: syntaxWork.modified,
                highlightModified: highlightModified
            )
            guard let self, !Task.isCancelled,
                  self.displayGeneration == generation else { return }
            let colored = DiffDisplayInputs(
                core: core,
                oldRuns: DiffSyntaxHighlighter.colors(for: captures.old),
                newRuns: DiffSyntaxHighlighter.colors(for: captures.new)
            )
            self.publishDisplay(computation, inputs: colored)
            self.displayTask = nil
            if self.isEditing && (!colored.oldRuns.isEmpty || self.preferences.diffStyle == .split) {
                self.refreshEditDecorations(immediate: true)
            }
        }
    }

    private func publishDisplay(_ computation: DiffComputation, inputs: DiffDisplayInputs) {
        displayInputs = inputs
        let font = TerminalFont.editor()
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        display = DiffDisplay(
            computation: computation, inputs: inputs,
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: Theme.terminal(dark: dark).foregroundNSColor
        )
    }

    /// Structured child work inherits the owner task's cancellation instead
    /// of continuing as an unrelated detached diff after its tab has moved on.
    nonisolated static func runBackgroundDiffWork<Result: Sendable>(
        _ work: @escaping @Sendable () async -> Result?
    ) async -> Result? {
        await withTaskGroup(of: Result?.self) { group in
            group.addTask(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil }
                let result = await work()
                return Task.isCancelled ? nil : result
            }
            return await group.next() ?? nil
        }
    }

    nonisolated static func captureVisibleSyntax(
        before: String, after: String, computation: DiffComputation,
        context: DiffHighlightContext?, originalSyntax: DiffSyntaxSource,
        modifiedSyntax: DiffSyntaxSource, highlightModified: Bool
    ) async -> (old: [DiffCaptureRun], new: [DiffCaptureRun]) {
        guard !Task.isCancelled, let context else { return ([], []) }
        let oldRanges = DiffSyntaxHighlighter.visibleRanges(
            in: computation.splitLeft, source: .old
        )
        // The editable source is colored by Neon's live TextKit plugin.
        // Only read-only/canonical views consume modified-side offline runs.
        let newRanges = highlightModified
            ? DiffSyntaxHighlighter.visibleRanges(in: computation.splitRight, source: .new)
            : []
        let captureTask = Task.detached(priority: .userInitiated) {
            async let old = originalSyntax.captures(
                text: before, context: context, ranges: oldRanges
            )
            async let new = modifiedSyntax.captures(
                text: after, context: context, ranges: newRanges
            )
            return (await old, await new)
        }
        return await withTaskCancellationHandler {
            await captureTask.value
        } onCancel: {
            captureTask.cancel()
        }
    }

    func expandRun(_ fold: DiffCollapsedRun) {
        guard hasChanges, let inputs = displayInputs, let syntaxWork else { return }
        let next = fold.revealNext(excluding: revealedOldLines)
        guard !next.isEmpty else { return }
        revealedOldLines.append(contentsOf: next)
        revealedOldLines.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int>] = []
        for range in revealedOldLines {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        revealedOldLines = merged
        displayGeneration &+= 1
        let generation = displayGeneration
        let revealedLines = revealedOldLines
        let core = inputs.core
        let before = comparisonOld
        let after = comparisonNew
        let highlightModified = !isEditing || showsCanonicalComparison
        displayTask?.cancel()
        displayTask = Task { [weak self] in
            let computed: DiffComputation? = await Self.runBackgroundDiffWork {
                DiffComputation.build(core: core, revealedLines: revealedLines)
            }
            guard let computation = computed else { return }
            do {
                guard let self, !Task.isCancelled,
                      self.displayGeneration == generation else { return }
                self.publishDisplay(computation, inputs: inputs)
                if self.isEditing { self.refreshEditDecorations(immediate: true) }
            }
            let context = await syntaxWork.context.value
            let captures = await Self.captureVisibleSyntax(
                before: before, after: after, computation: computation, context: context,
                originalSyntax: syntaxWork.original, modifiedSyntax: syntaxWork.modified,
                highlightModified: highlightModified
            )
            guard let self, !Task.isCancelled,
                  self.displayGeneration == generation else { return }
            let updated = DiffDisplayInputs(
                core: core,
                oldRuns: DiffSyntaxHighlighter.colors(for: captures.old),
                newRuns: DiffSyntaxHighlighter.colors(for: captures.new)
            )
            self.publishDisplay(computation, inputs: updated)
            self.displayTask = nil
            if self.isEditing { self.refreshEditDecorations(immediate: true) }
        }
    }

    func refreshEditDecorations(immediate: Bool = false) {
        guard !isRetired else { return }
        editGeneration &+= 1
        let generation = editGeneration
        let before = editComparisonOld ?? comparisonOld
        let oldRuns = editComparisonOld == nil ? (displayInputs?.oldRuns ?? []) : []
        let revealedLines = revealedOldLines
        let prepareSplit = isEditing && preferences.diffStyle == .split
            && editComparisonOld == nil
        let matchingReviewSnapshot = !isDirty && editComparisonOld == nil
        let inFlightCore = matchingReviewSnapshot ? displayCoreTask : nil
        let cachedCore = matchingReviewSnapshot ? displayInputs?.core : nil
        let font = TerminalFont.editor()
        let style = DiffTypography.paragraphStyle(for: font)
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = Theme.terminal(dark: dark)
        let color = theme.foregroundNSColor
        let emphasis = DiffColorScheme.current(dark: dark).removedEmphasis
        editTask?.cancel()
        editTask = Task { [weak self] in
            if !immediate { try? await Task.sleep(for: .milliseconds(120)) }
            let after: String
            do {
                guard let current = self, !Task.isCancelled,
                      current.editGeneration == generation else { return }
                after = current.editedNewContent
            }
            // Pure edit-line diff remains in the background; AppKit ghost
            // attributed strings and view decorations remain on MainActor.
            let prepared: (DiffEditState, [Int], Int, [Int: Int]?, DiffComputation)? =
                await Self.runBackgroundDiffWork {
                    let core: DiffCore
                    if let cachedCore {
                        core = cachedCore
                    } else if let inFlightCore {
                        guard let active = await inFlightCore.value else { return nil }
                        core = active
                    } else {
                        guard let active = DiffCore.computeIfActive(
                            oldText: before, newText: after, cancellation: { Task.isCancelled }
                        ) else { return nil }
                        core = active
                    }
                    guard !Task.isCancelled else { return nil }
                    let padding = prepareSplit ? DiffComputation.editableSplitPadding(core: core) : nil
                    guard !Task.isCancelled else { return nil }
                    let folded = DiffComputation.build(core: core, revealedLines: revealedLines)
                    return (
                        folded.editState,
                        core.newLines.map(\.utf16Range.location), core.newLines.count, padding, folded
                    )
                }
            guard let (state, offsets, lineCount, padding, folded) = prepared,
                  let self, !Task.isCancelled, self.editGeneration == generation else { return }
            let base: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .paragraphStyle: style,
            ]
            let ghosts: [DiffDecorations.GhostBlock]
            if var missing = padding {
                if lineCount == 0, let count = missing.removeValue(forKey: 0), count > 1 {
                    // The empty TextKit buffer already supplies the first filler row.
                    missing[1] = count - 1
                }
                let empty = NSAttributedString(string: "")
                ghosts = missing.sorted(by: { $0.key < $1.key }).map { anchor, count in
                    DiffDecorations.GhostBlock(
                        anchorLine: anchor, firstOldLine: 0,
                        lines: Array(repeating: empty, count: count), kind: .filler
                    )
                }
                self.editableBaseline = DiffEditableBaseline(
                    document: folded.splitLeft,
                    text: DiffSyntaxHighlighter.attributedDocument(
                        folded.splitLeft, oldRuns: oldRuns, newRuns: [], baseAttributes: base
                    )
                )
            } else {
                ghosts = state.ghosts.map { block in
                    DiffDecorations.GhostBlock(
                        anchorLine: block.anchorLine,
                        firstOldLine: block.firstOldLine,
                        lines: DiffSyntaxHighlighter.attributedGhostLines(
                            oldText: before as NSString, block: block, runs: oldRuns,
                            baseAttributes: base, emphasisColor: emphasis
                        )
                    )
                }
                self.editableBaseline = nil
            }
            self.editFolds = DiffEditFold.sourceFolds(in: folded.unified, lineCount: lineCount)
            self.editFoldsReady = true
            self.editPresentationRevision &+= 1
            self.editDecorations = DiffDecorations.edit(
                state: state, snapshotOffsets: offsets,
                lineCount: lineCount, ghostBlocks: ghosts
            )
        }
    }

    /// No parallel editor state: native NSTextView keeps selection and undo.
    func refreshNativeAppearance() {
        guard !isRetired else { return }
        if let display, let inputs = displayInputs {
            publishDisplay(display.computation, inputs: inputs)
        } else if displayTask == nil, hasChanges {
            recomputeDisplay()
        }
        if isEditing { refreshEditDecorations(immediate: true) }
    }

    private var saveConflictContext: WorkspaceSaveConflict.Context? {
        guard isEditableNow, !fileMutationHeld, !originalFileMovedOrDeleted,
              let failure = saveFailure.conflict, let baseline = savedSourceVersion else { return nil }
        return .init(owner: id, generation: targetGeneration, failure: failure,
                     path: (repoRoot as NSString).appendingPathComponent(path), baseline: baseline)
    }

    var hasSaveConflict: Bool { saveFailure.conflict != nil }
    var canCompareSaveConflict: Bool { !isSaving && saveConflictContext != nil }

    func compareSaveConflict() async throws -> WorkspaceSaveConflict {
        if hasQueuedNativeEdit, await nativeSurface?.awaitAcceptedEdits() != true {
            throw WorkspaceError.changedExternally
        }
        guard !isSaving, let context = saveConflictContext else { throw WorkspaceError.changedExternally }
        let review = try await WorkspaceSaveConflict.text(context: context, backend: backend,
            draft: editedNewContent, encoding: fileEncoding, preferred: preferredEncoding, maxBytes: Self.maxBytes)
        try Task.checkCancellation()
        guard !isSaving, !hasQueuedNativeEdit, context == saveConflictContext else { throw WorkspaceError.changedExternally }
        return review
    }

    func resolveSaveConflict(_ review: WorkspaceSaveConflict) async throws {
        guard !isSaving, review.context == saveConflictContext else { throw WorkspaceError.changedExternally }
        await save(as: review.context.failure.encoding, resolving: review)
        guard saveError == nil, targetGeneration == review.context.generation else { throw WorkspaceError.changedExternally }
    }

    func autoSaveOnFocusLoss() {
        guard saveFailure.conflict == nil, isDirty || hasQueuedNativeEdit, !autoSaveSuspendedForClose else { return }
        Task { await save() }
    }

    func beginFileMutation() async -> Bool {
        guard !isRetired, !fileMutationHeld, !autoSaveSuspendedForClose else { return false }
        if hasQueuedNativeEdit, await nativeSurface?.awaitAcceptedEdits() != true { return false }
        guard !isRetired, !fileMutationHeld, !autoSaveSuspendedForClose else { return false }
        fileMutationHeld = true
        await lastSaveTask?.value
        if isDirty || pendingTextPublication != nil { await writeCurrentText() }
        guard !isRetired, !isDirty, pendingTextPublication == nil, saveError == nil else {
            endFileMutation()
            return false
        }
        return true
    }

    func endFileMutation() {
        guard fileMutationHeld else { return }
        fileMutationHeld = false
        let shouldSave = saveDeferredUntilMutation
        saveDeferredUntilMutation = false
        if shouldSave { Task { await save() } }
    }

    /// Worktree changes are now bound to another name (or the file was removed).
    func invalidateMovedFile() {
        guard !isRetired, source == .worktree else { return }
        originalFileMovedOrDeleted = true
        targetGeneration &+= 1
        invalidateReload()
        readOnlyReason = String(
            localized: "The file was moved or deleted. Reopen its new location to edit.", table: "Git"
        )
        nativeSurface?.setWorktreeEditable(false)
        publishReadOnlyDraft()
    }

    /// One write task coalesces repeated saves without dropping explicit encodings.
    func save(as encoding: TextFileEncoding? = nil, resolving review: WorkspaceSaveConflict? = nil) async {
        if hasQueuedNativeEdit, await nativeSurface?.awaitAcceptedEdits() != true { return }
        guard !isRetired else { return }
        if let review {
            guard lastSaveTask == nil, review.context == saveConflictContext else { return }
        }
        if fileMutationHeld {
            if encoding != nil {
                saveError = String(localized: "Cannot change encoding during a file operation.", table: "Git")
                return
            }
            saveDeferredUntilMutation = true
            return
        }
        if let running = lastSaveTask {
            if let encoding { pendingEncodingSaves.append(encoding) }
            else { saveLatestRequested = true }
            await running.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            var intent = encoding
            var approval = review
            while true {
                await self.writeCurrentText(as: intent, resolving: approval)
                approval = nil
                if !self.pendingEncodingSaves.isEmpty {
                    intent = self.pendingEncodingSaves.removeFirst()
                    self.saveLatestRequested = false
                } else if self.saveLatestRequested {
                    self.saveLatestRequested = false
                    intent = nil
                } else {
                    break
                }
            }
            self.lastSaveTask = nil
        }
        lastSaveTask = task
        await task.value
    }

    private func resolveTextPublication(path: String, target: WorkspaceBackend, generation: UInt,
                                        replacingEncodingIntent: Bool = false)
        async throws -> WorkspaceFileVersion.PublicationStatus? {
        guard let pending = pendingTextPublication else { return nil }
        guard pending.path == path else { throw WorkspaceError.changedExternally }
        let status = try await pending.version.publicationStatus(
            at: path, previous: pending.previous, backend: target)
        guard generation == targetGeneration else { return nil }
        if status == .unchanged, pending.explicit, !replacingEncodingIntent { return status }
        pendingTextPublication = nil
        if status == .published {
            acceptPublishedText(pending.text, encoding: pending.encoding, explicit: pending.explicit,
                                version: pending.version)
        } else {
            refreshNativeDirtyState()
            if !isDirty && !pending.explicit { saveError = nil }
        }
        return status
    }

    private func reportTextPublicationError(_ error: Error, generation: UInt, encoding: TextFileEncoding? = nil) {
        if generation != targetGeneration {
            if pendingTextPublication != nil {
                saveError = readOnlyReason ?? String(localized: "Save result could not be confirmed.", table: "Workspace")
            }
            return
        }
        let intent = encoding ?? (pendingTextPublication?.explicit == true ? pendingTextPublication?.encoding : nil)
        let message: String
        if case WorkspaceError.changedExternally = error {
            message = String(localized: "The file changed outside Bailey. Your edits remain unsaved.", table: "Git")
        } else {
            message = error.localizedDescription
        }
        saveFailure.record(error, message: message, encoding: intent)
    }

    private func writeCurrentText(as encoding: TextFileEncoding? = nil,
                                  resolving review: WorkspaceSaveConflict? = nil) async {
        if let review, review.context != saveConflictContext { return }
        guard isEditable, pendingTextPublication != nil || isDirty || (encoding != nil && encoding != fileEncoding) || review != nil
        else { return }
        if let readOnlyReason {
            saveError = readOnlyReason
            return
        }
        let target = backend
        let generation = targetGeneration
        let filePath = (repoRoot as NSString).appendingPathComponent(path)
        if review == nil, pendingTextPublication != nil {
            do {
                guard let status = try await resolveTextPublication(
                    path: filePath, target: target, generation: generation,
                    replacingEncodingIntent: encoding != nil), pendingTextPublication == nil else { return }
                if status == .unchanged, encoding == fileEncoding, !isDirty {
                    saveError = nil
                    return
                }
            } catch {
                reportTextPublicationError(error, generation: generation, encoding: encoding)
                return
            }
        }
        guard isDirty || (encoding != nil && encoding != fileEncoding) || review != nil else { return }
        guard let baseline = savedSourceVersion else {
            saveError = String(localized: "Original file bytes are unknown. Reopen before saving.",
                               table: "Git")
            return
        }
        invalidateReload()
        let chosen = encoding ?? fileEncoding
        let written = editedNewContent
        let changedText = isDirty
        let prepared = await TextFileEncoding.prepareSave(
            written, as: chosen, path: filePath, checkDeclaration: chosen != fileEncoding
        )
        guard generation == targetGeneration, readOnlyReason == nil, isEditable else { return }
        guard savedSourceVersion == baseline else {
            reportTextPublicationError(WorkspaceError.changedExternally, generation: generation, encoding: encoding)
            return
        }
        let payload: TextFileEncoding.EncodedSave
        switch prepared {
        case .failure(.contradictsDeclaration):
            saveError = String(localized: "Update the declared coding header before changing the file encoding.",
                               table: "Git")
            return
        case .failure(.cannotRoundTrip):
            saveError = String(localized: "Text cannot be saved in \(chosen.name) without losing characters.",
                               table: "Git")
            return
        case .success(let encoded):
            payload = encoded
        }
        guard payload.bytes.count <= Self.maxBytes else {
            saveError = String(localized: "Text exceeds the 5 MiB diff limit. Reduce its size before saving.",
                               table: "Git")
            return
        }
        if let review, !review.authorizes(context: saveConflictContext, draft: payload.version) {
            reportTextPublicationError(WorkspaceError.changedExternally, generation: generation, encoding: encoding)
            return
        }
        let expected = review?.diskVersion ?? baseline
        invalidateReload()
        pendingTextPublication = .init(path: filePath, text: written, encoding: chosen, explicit: encoding != nil,
                                       changesText: changedText, previous: expected, version: payload.version)
        refreshNativeDirtyState()
        do {
            try await target.write(path: filePath, data: payload.bytes, ifUnchanged: expected)
        } catch {
            // Retirement releases the attempted snapshot; there is no
            // document left to update with a late response.
            guard pendingTextPublication != nil else { return }
            if !WorkspaceError.publicationUncertain(error) {
                pendingTextPublication = nil
                refreshNativeDirtyState()
                reportTextPublicationError(error, generation: targetGeneration, encoding: encoding)
                return
            }
            if generation == targetGeneration {
                do {
                    let status = try await resolveTextPublication(
                        path: filePath, target: target, generation: generation)
                    if status == .published || (status == .unchanged && !isDirty && encoding == nil) {
                        return
                    }
                } catch {
                    reportTextPublicationError(error, generation: generation, encoding: encoding)
                    return
                }
            }
            reportTextPublicationError(error, generation: generation, encoding: encoding)
            return
        }
        guard generation == targetGeneration else {
            if pendingTextPublication != nil {
                saveError = readOnlyReason ?? String(localized: "Save result could not be confirmed.", table: "Workspace")
            }
            return
        }
        pendingTextPublication = nil
        acceptPublishedText(written, encoding: chosen, explicit: encoding != nil, version: payload.version)
    }

    private func acceptPublishedText(
        _ written: String, encoding: TextFileEncoding, explicit: Bool,
        version: WorkspaceFileVersion
    ) {
        savedSourceVersion = version
        fileEncoding = encoding
        if explicit { preferredEncoding = encoding }
        savedNewContent = written
        // The frozen snapshot may differ from edits made while saving.
        textEditDelta.invalidate()
        reversibleEdit = nil
        refreshNativeDirtyState()
        saveError = nil
        if !isDirty { reload() }
    }

    private nonisolated enum GitContent {
        case missing
        case content(TextFileEncoding.Document, oid: String, isLFS: Bool)
        case binary
        case tooLarge
        case failed(String)
    }

    private nonisolated enum LFSPointer: Sendable {
        case valid(sha256: String, size: Int)
        case invalid
    }

    /// The immutable Git blob identifies the LFS object, even when current
    /// .gitattributes no longer declares a filter for this historical path.
    private nonisolated static func lfsPointer(in blob: Data) -> LFSPointer? {
        let signature = "version https://git-lfs.github.com/spec/v1\n"
        guard blob.starts(with: Data(signature.utf8)) else { return nil }
        guard blob.count <= 1024, let text = String(data: blob, encoding: .utf8) else {
            return .invalid
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 4, lines[0] == signature.dropLast(), lines[3].isEmpty,
              lines[1].hasPrefix("oid sha256:"), lines[2].hasPrefix("size ") else {
            return .invalid
        }
        let digest = String(lines[1].dropFirst("oid sha256:".count))
        let sizeText = String(lines[2].dropFirst("size ".count))
        guard digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let size = Int(sizeText), size >= 0, String(size) == sizeText else {
            return .invalid
        }
        return .valid(sha256: digest, size: size)
    }

    private nonisolated static func cachedLFSObject(
        sha256: String, size: Int, in root: String, backend: WorkspaceBackend
    ) async -> (data: Data?, failure: GitContent?) {
        guard size <= maxBytes else { return (nil, .tooLarge) }
        // `git lfs env` is local metadata only: unlike `cat-file --filters`,
        // it never downloads missing LFS media. It respects custom lfs.storage.
        let info = await GitCommandExecution.runData(
            ["lfs", "env"], in: root, timeout: 60, stdoutLimit: 64 << 10, backend: backend
        )
        guard info.status == 0, let environment = String(data: info.stdout, encoding: .utf8) else {
            let unavailable = String(localized: "Git LFS is unavailable", table: "Git")
            let reason = info.stderr.isEmpty ? unavailable : unavailable + ": " + info.stderr
            return (nil, .failed(reason))
        }
        let prefix = "LocalMediaDir="
        guard let entry = environment.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
            return (nil, .failed(String(localized: "Git LFS did not report its local media directory", table: "Git")))
        }
        var directory = String(entry.dropFirst(prefix.count))
        if !directory.hasPrefix("/") {
            // Git LFS on Windows reports a native drive path even when Bailey's
            // SSH workspace uses MSYS2 paths. Resolve on that same machine.
            let converted = try? await backend.runLimited(
                argv: ["cygpath", "-u", directory], cwd: root, env: nil, stdin: nil,
                timeout: 30, stdoutLimit: 4096, stderrLimit: 4096
            )
            guard let converted, converted.status == 0,
                  let path = String(data: converted.stdout, encoding: .utf8) else {
                return (nil, .failed(String(localized: "Unable to resolve Git LFS media directory", table: "Git")))
            }
            directory = path.trimmingCharacters(in: .newlines)
        }
        guard directory.hasPrefix("/") else {
            return (nil, .failed(String(localized: "Git LFS reported an unsupported media directory path", table: "Git")))
        }
        let media = (directory as NSString).appendingPathComponent(
            "\(sha256.prefix(2))/\(sha256.dropFirst(2).prefix(2))/\(sha256)"
        )
        let bytes: Data
        do {
            bytes = try await backend.read(path: media, maxBytes: maxBytes)
        } catch WorkspaceError.notFound {
            return (nil, .failed(String(localized: "Git LFS object is not cached locally; run git lfs fetch to obtain it", table: "Git")))
        } catch WorkspaceError.tooLarge {
            return (nil, .tooLarge)
        } catch {
            return (nil, .failed(String(localized: "Unable to read Git LFS object", table: "Git") + ": " + error.localizedDescription))
        }
        let version = WorkspaceFileVersion(data: bytes)
        guard version.byteCount == size, version.sha256 == sha256 else {
            return (nil, .failed(String(localized: "Git LFS object failed size or SHA-256 verification", table: "Git")))
        }
        return (bytes, nil)
    }

    /// Resolve path metadata once; reading a stable OID must not follow a
    /// moving index or ref between the size query and blob read.
    private nonisolated enum GitLocation {
        case index(path: String, stages: [Int])
        case tree(revision: String, path: String)

        var path: String {
            switch self {
            case .index(let path, _), .tree(_, let path): path
            }
        }
    }

    private nonisolated static func firstGitContent(
        _ locations: [GitLocation], in root: String, backend: WorkspaceBackend,
        override: TextFileEncoding?
    ) async -> (text: String, error: String?, isUnmerged: Bool,
                 oid: String?, fromIndex: Bool, encoding: TextFileEncoding?, isLFS: Bool) {
        var isUnmerged = false
        for location in locations {
            let result = await gitContent(location, in: root, backend: backend, override: override)
            isUnmerged = isUnmerged || result.isUnmerged
            switch result.content {
            case .missing: continue
            case .content(let document, let oid, let isLFS):
                let fromIndex: Bool
                if case .index = location { fromIndex = true } else { fromIndex = false }
                return (document.text, nil, isUnmerged, oid, fromIndex, document.encoding, isLFS)
            case .binary: return ("", String(localized: "Binary file", table: "Git"), isUnmerged, nil, false, nil, false)
            case .tooLarge: return ("", String(localized: "File is too large to diff", table: "Git"), isUnmerged, nil, false, nil, false)
            case .failed(let message): return ("", message, isUnmerged, nil, false, nil, false)
            }
        }
        return ("", nil, isUnmerged, nil, false, nil, false)
    }

    private nonisolated static func requiredGitContent(
        _ location: GitLocation, in root: String, backend: WorkspaceBackend,
        override: TextFileEncoding?
    ) async -> (text: String, error: String?, oid: String?,
                 encoding: TextFileEncoding?, isLFS: Bool) {
        let result = await gitContent(location, in: root, backend: backend, override: override)
        switch result.content {
        case .content(let document, let oid, let isLFS):
            return (document.text, nil, oid, document.encoding, isLFS)
        case .missing:
            return ("", String(localized: "Selected Git revision does not contain this file", table: "Git"), nil, nil, false)
        case .binary: return ("", String(localized: "Binary file", table: "Git"), nil, nil, false)
        case .tooLarge: return ("", String(localized: "File is too large to diff", table: "Git"), nil, nil, false)
        case .failed(let message): return ("", message, nil, nil, false)
        }
    }

    private nonisolated static func gitContent(
        _ location: GitLocation, in root: String, backend: WorkspaceBackend,
        override: TextFileEncoding?
    ) async -> (content: GitContent, isUnmerged: Bool) {
        let selection = await gitObject(location, in: root, backend: backend)
        if let error = selection.error { return (.failed(error), selection.isUnmerged) }
        guard let oid = selection.oid else { return (.missing, selection.isUnmerged) }
        // Read the immutable OID through the same Git environment as metadata.
        // One bounded --batch exchange returns type, size and complete bytes.
        let result = await GitCommandExecution.runData(
            ["cat-file", "--batch"], in: root, timeout: 60,
            stdoutLimit: maxBytes + 128, stdin: Data((oid + "\n").utf8), backend: backend
        )
        if result.status == -3 { return (.tooLarge, selection.isUnmerged) }
        let failure = String(localized: "Unable to read Git content", table: "Git")
        guard result.status == 0 else {
            return (.failed(result.stderr.isEmpty ? failure : result.stderr), selection.isUnmerged)
        }
        let data = result.stdout
        guard let headerEnd = data.firstIndex(of: 10), headerEnd <= 128,
              let header = String(bytes: data[..<headerEnd], encoding: .utf8) else {
            return (.failed(failure), selection.isUnmerged)
        }
        let fields = header.split(separator: " ")
        guard fields.count == 3, fields[0] == oid, fields[1] == "blob",
              let byteCount = Int(fields[2]), byteCount >= 0 else {
            return (.failed(failure), selection.isUnmerged)
        }
        guard byteCount <= maxBytes else { return (.tooLarge, selection.isUnmerged) }
        let start = headerEnd + 1
        guard data.count == start + byteCount + 1, data.last == 10 else {
            return (.failed(String(localized: "Incomplete Git content", table: "Git")), selection.isUnmerged)
        }
        var blob = Data(data[start..<(start + byteCount)])
        let pointer = lfsPointer(in: blob)
        if let pointer {
            switch pointer {
            case .invalid:
                return (.failed(String(localized: "Invalid Git LFS pointer", table: "Git")), selection.isUnmerged)
            case .valid(let digest, let size):
                let local = await cachedLFSObject(
                    sha256: digest, size: size, in: root, backend: backend
                )
                if let failure = local.failure { return (failure, selection.isUnmerged) }
                guard let content = local.data else {
                    return (.failed(String(localized: "Unable to read Git LFS object", table: "Git")), selection.isUnmerged)
                }
                blob = content
            }
        }
        switch await TextFileEncoding.decode(blob, path: location.path, backend: backend, override: override) {
        case .success(let document):
            return (.content(document, oid: oid, isLFS: pointer != nil), selection.isUnmerged)
        case .failure(.binary):
            return (.binary, selection.isUnmerged)
        case .failure(let failure):
            return (.failed(failure.message), selection.isUnmerged)
        }
    }

    private nonisolated static func gitObject(
        _ location: GitLocation, in root: String, backend: WorkspaceBackend
    ) async -> (oid: String?, isUnmerged: Bool, error: String?) {
        let path = location.path
        let args: [String]
        switch location {
        case .index:
            // A literal pathspec includes directory descendants. Exclude that
            // subtree in Git itself so a reused directory cannot exhaust the
            // metadata budget before we can determine the exact index entry.
            args = ["--no-literal-pathspecs", "ls-files", "--stage", "-z", "--",
                    ":(literal)" + path, ":(exclude,literal)" + path + "/"]
        case .tree(let revision, _):
            args = ["--literal-pathspecs", "ls-tree", "-z", "--full-tree", revision, "--", path]
        }
        let limit = 1 << 16
        let metadata = await GitCommandExecution.runData(
            args, in: root, timeout: 60, stdoutLimit: limit + 1, backend: backend
        )
        if metadata.status != 0 {
            if case .tree("HEAD", _) = location {
                // A verified unborn HEAD has no tree. An arbitrary bad ref,
                // missing repository or failed command must not masquerade as one.
                let head = await GitCommandExecution.run(
                    ["rev-parse", "-q", "--verify", "HEAD^{commit}"],
                    in: root, timeout: 60, backend: backend
                )
                if head.status == 1 {
                    let symbolic = await GitCommandExecution.run(
                        ["symbolic-ref", "-q", "HEAD"],
                        in: root, timeout: 60, backend: backend
                    )
                    if symbolic.status == 0 {
                        let branch = symbolic.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        let ref = await GitCommandExecution.run(
                            ["show-ref", "--verify", "--quiet", branch],
                            in: root, timeout: 60, backend: backend
                        )
                        if ref.status == 1 { return (nil, false, nil) }
                    }
                }
            }
            return (nil, false, metadata.stderr.isEmpty
                ? String(localized: "Unable to read Git content", table: "Git") : metadata.stderr)
        }
        guard metadata.stdout.count <= limit,
              metadata.stdout.isEmpty || metadata.stdout.last == 0 else {
            return (nil, false, String(localized: "Unable to read Git content", table: "Git"))
        }
        var found: [(stage: Int, oid: String)] = []
        for record in metadata.stdout.split(separator: 0, omittingEmptySubsequences: true) {
            guard let tab = record.firstIndex(of: 9),
                  Data(record[record.index(after: tab)...]) == Data(path.utf8),
                  let header = String(bytes: record[..<tab], encoding: .utf8)
            else {
                return (nil, false, String(localized: "Unable to read Git content", table: "Git"))
            }
            let fields = header.split(separator: " ")
            let oid: String
            let stage: Int
            switch location {
            case .index:
                guard fields.count == 3, let parsedStage = Int(fields[2]),
                      (0...3).contains(parsedStage) else {
                    return (nil, false, String(localized: "Unable to read Git content", table: "Git"))
                }
                oid = String(fields[1])
                stage = parsedStage
            case .tree:
                guard fields.count == 3 else {
                    return (nil, false, String(localized: "Unable to read Git content", table: "Git"))
                }
                // A directory replacing this file is an absent file, not a Git blob.
                if fields[1] == "tree" { continue }
                guard fields[1] == "blob" else {
                    return (nil, false, String(localized: "Unable to read Git content", table: "Git"))
                }
                oid = String(fields[2])
                stage = 0
            }
            guard (oid.count == 40 || oid.count == 64),
                  oid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                return (nil, false, String(localized: "Unable to read Git content", table: "Git"))
            }
            found.append((stage, oid))
        }
        switch location {
        case .index(_, let stages):
            let unmerged = found.contains { $0.stage != 0 }
            for stage in stages {
                if let entry = found.first(where: { $0.stage == stage }) {
                    return (entry.oid, unmerged, nil)
                }
            }
            return (nil, unmerged, nil)
        case .tree:
            return (found.first?.oid, false, nil)
        }
    }

    /// Editing is limited to regular worktree files. In particular, writing a
    /// symlink atomically would replace the link itself with a regular file.
    private nonisolated static func isEditableWorktreeFile(
        root: String, path: String, backend: WorkspaceBackend
    ) async -> Bool {
        let filePath = (root as NSString).appendingPathComponent(path)
        guard let stat = try? await backend.stat(path: filePath) else { return false }
        return !stat.isSymlink && stat.isRegular
    }

    /// Git owns comparison semantics; Review uses canonical Git content when
    /// a clean filter cannot map its line ranges back to raw worktree lines.
    /// The actual blob and editable buffer are never rewritten.
    // Verify the Git projection off the window actor inside this read task.
    @concurrent private static func gitComparisonBaseline(
        source: Source, oldPath: String, path: String, worktreePath: String,
        oldFromIndex: Bool, root: String, oldOID: String, oldIsLFS: Bool, old: String,
        worktree: String, oldEncoding: TextFileEncoding?, newEncoding: TextFileEncoding,
        worktreeBytes: Data?, override: TextFileEncoding?, backend: WorkspaceBackend
    ) async -> (content: GitWorktreeComparison.Content?, core: DiffCore?,
                error: String?, outdated: Bool) {
        let pointerOnly = worktreeBytes.flatMap { lfsPointer(in: $0) } != nil
        let checkoutError = String(
            localized: "Git LFS worktree is still a pointer; restore its actual content before editing",
            table: "Git"
        )
        if oldIsLFS && pointerOnly { return (nil, nil, checkoutError, false) }
        let comparison: [String]
        switch source {
        case .worktree where oldPath == path:
            comparison = oldFromIndex ? [] : ["HEAD"]
        case .revisionWorktree(let revision) where worktreePath == path:
            comparison = [revision]
        default:
            return (.init(old: old, new: worktree, editBaseline: nil), nil, nil, false)
        }
        guard let bytes = worktreeBytes else {
            return (.init(old: old, new: worktree, editBaseline: nil), nil, nil, false)
        }
        let currentUsesLFS: Bool
        if oldIsLFS {
            currentUsesLFS = false
        } else {
            // A file committed before LFS was enabled has no pointer in its
            // old Git blob. The current filter alone still makes Git patches
            // describe LFS pointers and can write new media during hash-object.
            let attributes = await GitCommandExecution.runData(
                ["--literal-pathspecs", "check-attr", "-z", "filter", "--", worktreePath],
                in: root, timeout: 60, stdoutLimit: 4096, backend: backend
            )
            let fields = attributes.stdout.split(separator: 0)
            guard attributes.status == 0, attributes.stdout.last == 0,
                  fields.count == 3, Data(fields[0]) == Data(worktreePath.utf8),
                  fields[1] == Data("filter".utf8) else {
                return (nil, nil, attributes.stderr.isEmpty
                    ? String(localized: "Unable to read Git content", table: "Git")
                    : attributes.stderr, false)
            }
            currentUsesLFS = fields[2] == Data("lfs".utf8)
        }
        if oldIsLFS || currentUsesLFS {
            // Git's patch describes a pointer instead of the actual media.
            // Never run a clean filter on LFS worktree bytes just to render Diff.
            if pointerOnly { return (nil, nil, checkoutError, false) }
            let current = await readWorktreeFile(
                root: root, path: worktreePath, backend: backend, override: override
            )
            if let error = current.error { return (nil, nil, error, false) }
            guard current.bytes == bytes else { return (nil, nil, nil, true) }
            let location: GitLocation
            switch source {
            case .worktree:
                location = oldFromIndex
                    ? .index(path: oldPath, stages: [0, 2, 1])
                    : .tree(revision: "HEAD", path: oldPath)
            case .revisionWorktree(let revision):
                location = .tree(revision: revision, path: path)
            default:
                return (.init(old: old, new: worktree, editBaseline: nil), nil, nil, false)
            }
            let selected = await gitObject(location, in: root, backend: backend)
            if let error = selected.error { return (nil, nil, error, false) }
            guard selected.oid == oldOID else { return (nil, nil, nil, true) }
            return (.init(old: old, new: worktree, editBaseline: nil), nil, nil, false)
        }
        guard let oldEncoding, oldEncoding == newEncoding else {
            return (.init(old: old, new: worktree, editBaseline: nil), nil, nil, false)
        }
        let failure = String(localized: "Unable to read Git content", table: "Git")
        let cleaned = await GitCommandExecution.runData(
            ["hash-object", "--path=" + worktreePath, "--stdin"],
            in: root, timeout: 60, stdoutLimit: 128,
            stdin: bytes, backend: backend
        )
        guard cleaned.status == 0, cleaned.stdout.count <= 128 else {
            return (nil, nil, cleaned.stderr.isEmpty ? failure : cleaned.stderr, false)
        }
        let newOID = String(decoding: cleaned.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !newEncoding.supportsGitTextPatch {
            guard newOID == oldOID else {
                return (.init(old: old, new: worktree, editBaseline: nil), nil, nil, false)
            }
            let current = await readWorktreeFile(
                root: root, path: worktreePath, backend: backend, override: override
            )
            if let error = current.error { return (nil, nil, error, false) }
            guard current.bytes == bytes else { return (nil, nil, nil, true) }
            return (.init(old: worktree, new: worktree, editBaseline: nil), nil, nil, false)
        }
        let patch = await GitCommandExecution.runData(
            ["--literal-pathspecs", "-c", "core.quotePath=true", "diff",
             "--no-ext-diff", "--no-textconv",
             "--no-color", "--no-renames", "--full-index", "--unified=0",
             "--inter-hunk-context=0"] + comparison + ["--", path],
            in: root, timeout: 60, stdoutLimit: maxBytes * 4 + 1, backend: backend
        )
        guard !Task.isCancelled else { return (nil, nil, nil, false) }
        guard patch.status == 0, patch.stdout.count <= maxBytes * 4,
              let text = newEncoding.decoded(patch.stdout) else {
            return (nil, nil, patch.stderr.isEmpty ? failure : patch.stderr, false)
        }
        if let content = GitWorktreeComparison.resolve(
            old: old, worktree: worktree, patch: text,
            oldOID: oldOID, newOID: newOID
        ) {
            // Git's normalized OID cannot distinguish different raw files
            // when a clean filter discards or rewrites their bytes. The filter
            // itself may have replaced the worktree during hash-object/diff.
            // Confirm the editable source, not just the canonical Git patch.
            let current = await readWorktreeFile(
                root: root, path: worktreePath, backend: backend, override: override
            )
            if let error = current.error { return (nil, nil, error, false) }
            guard current.bytes == bytes else {
                return (nil, nil, nil, true)
            }
            guard !Task.isCancelled else { return (nil, nil, nil, false) }
            return (content, content.verifiedCore(), nil, false)
        }
        // Git diff reads a live file. A different index OID or file content
        // means the patch does not describe the snapshot we already loaded.
        let refreshed = await readWorktreeFile(
            root: root, path: worktreePath, backend: backend, override: override
        )
        let worktreeMoved = refreshed.error == nil && refreshed.bytes != bytes
        let indexLine = DiffLineSplitter.lines(of: text).lines
            .first(where: { $0.text.hasPrefix("index ") })?.text
        let patchIDs = indexLine?.dropFirst(6).split(separator: " ").first?
            .components(separatedBy: "..")
        let gitMoved = patchIDs?.count == 2
            && (patchIDs?[0] != oldOID || patchIDs?[1] != newOID)
        let outdated = worktreeMoved || gitMoved
        return (nil, nil, outdated ? nil : (patch.stderr.isEmpty ? failure : patch.stderr), outdated)
    }

    private nonisolated static func readWorktreeFile(
        root: String, path: String, backend: WorkspaceBackend,
        override: TextFileEncoding?
    ) async -> (text: String, error: String?, encoding: TextFileEncoding?,
                bytes: Data?, version: WorkspaceFileVersion?) {
        let filePath = (root as NSString).appendingPathComponent(path)
        let symlink = (try? await backend.readSymlinkDestination(path: filePath)) ?? nil
        if let symlink {
            guard symlink.utf8.count <= maxBytes else {
                return ("", String(localized: "File is too large to diff", table: "Git"), nil, nil, nil)
            }
            return (symlink, nil, .utf8, Data(symlink.utf8), nil)
        }
        do {
            let data = try await backend.read(path: filePath, maxBytes: maxBytes)
            switch await TextFileEncoding.decode(data, path: filePath, backend: backend, override: override) {
            case .success(let document):
                return (document.text, nil, document.encoding, data,
                        WorkspaceFileVersion(data: data))
            case .failure(let failure):
                return ("", failure.message, nil, nil, nil)
            }
        } catch WorkspaceError.tooLarge {
            return ("", String(localized: "File is too large to diff", table: "Git"), nil, nil, nil)
        } catch WorkspaceError.notFound {
            // Deleted from the worktree: an empty "after" side is the diff.
            return ("", nil, .utf8, Data(), nil)
        } catch {
            // Git can report deletion when a new directory occupies the old file path.
            if let stat = try? await backend.stat(path: filePath), stat.isDirectory {
                return ("", nil, .utf8, Data(), nil)
            }
            return ("", String(
                localized: "Unable to read file: \(error.localizedDescription)", table: "Git",
                comment: "Diff error followed by a system-provided error description."
            ), nil, nil, nil)
        }
    }
}

/// Native TextKit-backed diff with a tab-retained editor and scroll state.
struct DiffViewerView: View {
    let diff: DiffTab
    private let themeChanges = Theme.changes
    private let settings = AppSettings.shared
    private let preferences: DiffViewPreferences
    /// The view stays mounted while other tabs are selected (see
    /// ContentView); this flags when it is the frontmost tab so content
    /// refreshes on each re-visit, not just on first mount.
    let isSelected: Bool
    let isFocused: Bool
    let canFocus: () -> Bool
    let onFocused: () -> Void

    init(diff: DiffTab, isSelected: Bool = true, isFocused: Bool = false,
         canFocus: @escaping () -> Bool = { true }, onFocused: @escaping () -> Void = {}) {
        self.diff = diff
        preferences = diff.preferences
        self.isSelected = isSelected
        self.isFocused = isFocused
        self.canFocus = canFocus
        self.onFocused = onFocused
    }

    var body: some View {
        let _ = themeChanges.revision
        let _ = preferences.diffStyle
        let _ = diff.display
        let _ = diff.showsCanonicalComparison
        let _ = diff.editDecorations
        let _ = diff.editableBaseline
        VStack(spacing: 0) {
            if let reason = diff.readOnlyReason {
                RemoteReadOnlyBanner(message: reason)
                    .frame(height: 22)
            }
            if diff.isUnmerged {
                conflictBanner
            }
            if let saveError = diff.saveError {
                saveErrorBar(saveError)
            }
            if let error = diff.error, diff.hasLoadedContent {
                readErrorBar(error)
            }
            Group {
                if let error = diff.error, !diff.hasLoadedContent {
                    placeholder(icon: "exclamationmark.triangle", text: error)
                } else if !diff.hasChanges && !diff.source.isPlainRevision && !diff.isEditing {
                    if diff.isLoading {
                        initialLoadingSkeleton
                    } else if diff.isUnmerged {
                        placeholder(
                            icon: "arrow.triangle.merge",
                            text: String(localized: "Conflict is still unresolved", table: "Git")
                        )
                    } else {
                        placeholder(icon: "checkmark.circle", text: String(localized: "No changes", table: "Git"))
                    }
                } else {
                    VStack(spacing: 0) {
                        if !diff.source.isPlainRevision { controlBar }
                        if let encodingChange = diff.encodingOnlyChange {
                            HStack(spacing: 5) {
                                Text(String(localized: "Text encoding changed:", table: "Git"))
                                Text(encodingChange)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .frame(height: 22)
                        }
                        if diff.canPresentNativeContent {
                            // Each tab retains its own TextKit document; never reuse another tab's NSView.
                            DiffNativeRoot(diff: diff, isFocused: isFocused,
                                           canFocus: canFocus, onFocused: onFocused)
                                .id(diff.id)
                                .overlay(alignment: .topTrailing) {
                                    TextFindWidget(find: diff.textFind, canReplace: diff.isEditing && diff.isEditableNow,
                                                   canFocus: canFocus, onFocused: onFocused,
                                                   toggleReplace: {
                                        if diff.textFind.showsReplace { diff.textFind.showsReplace = false }
                                        else { diff.nativeSurface?.presentFind(replacing: true) }
                                    })
                                }
                        } else {
                            DiffSkeletonView()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if isSelected { diff.refreshOnAppear() }
        }
        .onChange(of: isSelected) {
            if isSelected { diff.refreshWhenSelected() }
        }
        .onChange(of: preferences.diffStyle) { _, style in
            guard diff.isEditing, !diff.showsCanonicalComparison else { return }
            if (style == .split) != (diff.editableBaseline != nil) {
                diff.refreshEditDecorations(immediate: true)
            }
        }
        .onChange(of: settings.fontFamily) { _, _ in diff.refreshNativeAppearance() }
        .onChange(of: settings.editorFontSize) { _, _ in diff.refreshNativeAppearance() }
        .onChange(of: settings.longLineDisplayWidth) { _, _ in diff.nativeSurface?.render() }
        .onChange(of: themeChanges.revision) { _, _ in diff.refreshNativeAppearance() }
    }

    private var conflictBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.merge")
            Text(String(localized: "Unresolved merge conflict", table: "Git"))
                .fontWeight(.medium)
            Spacer(minLength: 0)
            Text(String(localized: "Resolve before committing", table: "Git"))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.1))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.orange.opacity(0.22))
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private var controlBar: some View {
        HStack(spacing: 8) {
            DiffControlsBar(
                diffStyle: Binding(
                    get: { preferences.diffStyle },
                    set: { diff.setDiffStyle($0) }
                )
            )
            .frame(maxWidth: .infinity)
            encodingMenu
                .padding(.trailing, 12)
        }
        .frame(height: DiffViewerLayout.controlsHeight)
    }

    private var encodingMenu: some View {
        Menu {
            Menu(String(localized: "Reopen with Encoding", table: "Git")) {
                Button(String(localized: "Automatic", table: "Git")) {
                    diff.reopen(using: nil)
                }
                ForEach(TextFileEncoding.choices, id: \.self) { encoding in
                    Button(encoding.name) { diff.reopen(using: encoding) }
                }
            }
            .disabled(diff.isDirty || diff.hasQueuedNativeEdit || diff.hasSaveConflict)
            if diff.isEditing {
                Menu(String(localized: "Save with Encoding", table: "Git")) {
                    ForEach(TextFileEncoding.choices, id: \.self) { encoding in
                        Button(encoding.name) { Task { await diff.save(as: encoding) } }
                    }
                }
            }
        } label: {
            Text(diff.hasLoadedContent ? diff.fileEncoding.name
                 : String(localized: "Choose Encoding", table: "Git"))
                .font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    /// Reserve the toolbar row while the native diff is computing so its
    /// layout never jumps when the text panes become available.
    private var initialLoadingSkeleton: some View {
        VStack(spacing: 0) {
            DiffControlsSkeletonBar()
                .frame(height: DiffViewerLayout.controlsHeight)
            DiffSkeletonView()
        }
    }

    private func placeholder(icon: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.quaternary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            if diff.error != nil { encodingMenu }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func saveErrorBar(_ message: String) -> some View {
        WorkspaceSaveErrorBanner(message: String(localized: "Could not save: \(message)", table: "Git"),
                                 canCompare: diff.canCompareSaveConflict,
                                 compare: diff.compareSaveConflict, overwrite: diff.resolveSaveConflict)
    }

    private func readErrorBar(_ message: String) -> some View {
        WorkspaceErrorBanner(message: message)
    }
}

private enum DiffViewerLayout {
    static let controlsHeight: CGFloat = 37
}

/// AppKit diff controls mounted in the SwiftUI diff toolbar.
private struct DiffControlsBar: NSViewRepresentable {
    @Binding var diffStyle: DiffLayoutStyle

    func makeNSView(context: Context) -> DiffControlsNSView {
        DiffControlsNSView()
    }

    func updateNSView(_ view: DiffControlsNSView, context: Context) {
        view.update(diffStyle: diffStyle, onDiffStyleChange: { diffStyle = $0 })
    }
}

/// Matches the native controls row while the diff metadata is still loading.
/// Keeping this in AppKit gives the placeholder the same sizing and divider
/// behavior as the toolbar that replaces it.
private struct DiffControlsSkeletonBar: NSViewRepresentable {
    func makeNSView(context: Context) -> DiffControlsSkeletonNSView {
        DiffControlsSkeletonNSView()
    }

    func updateNSView(_ view: DiffControlsSkeletonNSView, context: Context) {
        view.updateAppearanceColors()
    }
}

private final class DiffControlsSkeletonNSView: NSView {
    private let layoutPlaceholder = NSView()
    private let divider = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)

        layoutPlaceholder.wantsLayer = true
        layoutPlaceholder.layer?.cornerRadius = 5
        layoutPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(layoutPlaceholder)

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        NSLayoutConstraint.activate([
            layoutPlaceholder.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            layoutPlaceholder.centerYAnchor.constraint(equalTo: centerYAnchor),
            layoutPlaceholder.widthAnchor.constraint(equalToConstant: 111),
            layoutPlaceholder.heightAnchor.constraint(equalToConstant: 20),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            divider.layer?.backgroundColor = Theme.divider.cgColor
            layoutPlaceholder.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.05).cgColor
        }
    }
}

private final class DiffControlsNSView: NSView {
    private let layoutControl = NSSegmentedControl(
        labels: [
            String(localized: "Unified", table: "Git", comment: "A single-column diff layout."),
            String(localized: "Split", table: "Git", comment: "A side-by-side diff layout."),
        ],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let divider = NSView()
    private var onDiffStyleChange: ((DiffLayoutStyle) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        layoutControl.controlSize = .small
        layoutControl.translatesAutoresizingMaskIntoConstraints = false
        addSubview(layoutControl)
        layoutControl.target = self
        layoutControl.action = #selector(layoutChanged)
        layoutControl.setAccessibilityLabel(String(localized: "Diff Layout", table: "Git"))
        layoutControl.setAccessibilityIdentifier("bailey.diff.layout")
        layoutControl.toolTip = String(localized: "Diff Layout", table: "Git") + " (⌥⌘U)"

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        NSLayoutConstraint.activate([
            layoutControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            layoutControl.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(diffStyle: DiffLayoutStyle, onDiffStyleChange: @escaping (DiffLayoutStyle) -> Void) {
        self.onDiffStyleChange = onDiffStyleChange
        updateAppearanceColors()
        layoutControl.selectedSegment = diffStyle == .split ? 1 : 0
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
        layoutControl.needsDisplay = true
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            divider.layer?.backgroundColor = Theme.divider.cgColor
        }
    }

    @objc private func layoutChanged() {
        onDiffStyleChange?(layoutControl.selectedSegment == 1 ? .split : .unified)
    }
}

/// Code-shaped gray bars shown while native diff computation completes.
private struct DiffSkeletonView: View {
    /// (indent level, width fraction) per line, repeated to fill the pane.
    private static let pattern: [(indent: CGFloat, width: CGFloat)] = [
        (0, 0.42), (1, 0.62), (1, 0.30), (1, 0.55),
        (2, 0.38), (2, 0.50), (1, 0.24), (0, 0.16),
    ]

    var body: some View {
        GeometryReader { geo in
            VStack(alignment: .leading, spacing: 9) {
                ForEach(0..<24, id: \.self) { index in
                    let line = Self.pattern[index % Self.pattern.count]
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.05))
                        .frame(width: geo.size.width * line.width * 0.55, height: 9)
                        .padding(.leading, line.indent * 18)
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

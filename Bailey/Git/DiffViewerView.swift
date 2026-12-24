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

    var otherLayout: Self { self == .unified ? .split : .unified }

    var title: String {
        switch self {
        case .unified: String(localized: "Unified", table: "Git", comment: "A single-column diff layout.")
        case .split: String(localized: "Split", table: "Git", comment: "A side-by-side diff layout.")
        }
    }

    var switchTitle: String {
        String(format: String(localized: "Switch to %@", table: "Git"), otherLayout.title)
    }

    var icon: String { self == .unified ? "rectangle" : "rectangle.split.2x1" }
}

/// Diff structure owns only text and row mapping. Syntax publication cannot
/// change this identity or reinstall a native review document.
@MainActor
final class DiffDisplay {
    nonisolated enum Review: Sendable {
        enum Kind: Sendable, Equatable { case normalized, selectable }

        case normalized(DiffSideDocument)
        case selectable(DiffComputation)

        var kind: Kind {
            switch self {
            case .normalized: .normalized
            case .selectable: .selectable
            }
        }

        var unified: DiffSideDocument {
            switch self {
            case .normalized(let document): document
            case .selectable(let comparison): comparison.unified
            }
        }

        var layouts: DiffComputation? {
            guard case .selectable(let comparison) = self else { return nil }
            return comparison
        }
    }

    let id = UUID()
    let core: DiffCore
    let review: Review?
    let hunks: [GitDiffHunk]

    fileprivate init(core: DiffCore, review: Review?, hunks: [GitDiffHunk]) {
        self.core = core
        self.review = review
        self.hunks = hunks
    }
}

/// The readonly split side, projected from the same live buffer as edit decorations.
struct DiffEditableBaseline {
    let id = UUID()
    let document: DiffSideDocument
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
        /// Linked immutable Tree/Index document, retained only in this session.
        case snapshot(id: UUID, label: String)

        var isLive: Bool {
            switch self {
            case .worktree, .staged, .revisionWorktree: true
            case .commit, .revision, .snapshot: false
            }
        }

        var hasWorktreeAfter: Bool {
            switch self {
            case .worktree, .revisionWorktree: true
            case .staged, .commit, .revision, .snapshot: false
            }
        }

        var isPlainRevision: Bool {
            switch self {
            case .revision, .snapshot: true
            default: false
            }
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
    var showsVersionPreview = false
    private var remoteChangesFileExists = false
    private var focusedVersionSide: Bool?
    private var versionPresentations: [Bool: VersionPresentation] = [:]
    private(set) var versionPreviewRevision: UInt = 0
    @ObservationIgnored private var versionReads: [Bool: Task<Void, Never>] = [:]
    var untracked: Bool {
        didSet { if untracked != oldValue { onSnapshotChange?() } }
    }
    @ObservationIgnored var onSnapshotChange: (() -> Void)?
    @ObservationIgnored var onBrowsingDocumentEdit: (() -> Void)?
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
    private(set) var isLoading = false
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
    @ObservationIgnored private var originalSyntax: DiffSyntaxInput?
    @ObservationIgnored private var modifiedSyntax: DiffSyntaxInput?
    @ObservationIgnored private var rawBaselineSyntax: DiffSyntaxInput?
    private var comparisonOld: String { originalSyntax?.text ?? "" }
    private var comparisonNew: String { modifiedSyntax?.text ?? "" }
    private var editComparisonOld: String? { rawBaselineSyntax?.text }
    func syntaxInput(_ side: DiffSyntaxSide) -> DiffSyntaxInput? {
        switch side {
        case .old: originalSyntax
        case .new: modifiedSyntax
        case .editOld: rawBaselineSyntax ?? originalSyntax
        }
    }
    private(set) var newContent = ""
    private(set) var display: DiffDisplay?
    private(set) var hunkSnapshot: GitDiffHunk.Snapshot?
    private var hasCurrentHunkSnapshot: Bool {
        hunkSnapshot != nil && !isRetired && !isUnmerged
            && readOnlyReason == nil && error == nil && saveError == nil
            && !isLoading && !isDirty && !isSaving && !hasQueuedNativeEdit
    }

    var canOperateOnHunks: Bool { hasCurrentHunkSnapshot && !fileMutationHeld }

    func hunkRequest(_ action: GitDiffHunk.Action, hunk: GitDiffHunk) -> GitDiffHunk.Request? {
        guard canOperateOnHunks, nativeSurface?.hasMarkedText != true,
              let snapshot = hunkSnapshot, snapshot.actions.contains(action),
              display?.hunks.contains(hunk) == true else { return nil }
        return .init(action: action, hunk: hunk, path: path, snapshot: snapshot)
    }

    func matchesHunkRequest(_ request: GitDiffHunk.Request) -> Bool {
        canOperateOnHunks && hunkSnapshot?.id == request.snapshot.id
            && nativeSurface?.hasMarkedText != true
    }

    func restoreHunk(_ request: GitDiffHunk.Request, isCurrent: @MainActor () -> Bool) async -> Bool {
        guard request.action == .restore, request.path == path, isEditing, matchesHunkRequest(request) else { return false }
        guard let text = await Self.prepareHunkRestore(request, root: repoRoot, backend: backend),
              isCurrent(), matchesHunkRequest(request), !Task.isCancelled else { return false }
        return nativeSurface?.restoreWorktreeText(text) == true
    }

    private(set) var editDecorations = DiffDecorations.empty
    private(set) var editFolds: [DiffEditFold] = []
    private(set) var editFoldsReady = false
    @ObservationIgnored private(set) var editPresentationRevision: UInt = 0
    private(set) var editableBaseline: DiffEditableBaseline?
    /// Owned by the tab, never by a transient SwiftUI mount.
    @ObservationIgnored var nativeSurface: DiffNativeSurface?
    let textFind = TextFind()

    private(set) var isRetired = false

    var canReplaceBrowsingTab: Bool {
        !isRetired && !isDirty && !hasQueuedNativeEdit && !isSaving && saveError == nil
            && !autoSaveSuspendedForClose && !fileMutationHeld && pendingTextPublication == nil
            && nativeSurface?.hasMarkedText != true
    }

    func mountNativeSurface() -> DiffNativeSurface {
        if let nativeSurface { return nativeSurface }
        let surface = DiffNativeSurface(diff: self)
        if surface.diff != nil { nativeSurface = surface }
        return surface
    }

    func retireContent() {
        // Actual Project close has resolved saving. A cached SwiftUI model
        // must no longer own any native or derived document.
        guard !isRetired else { return }
        isRetired = true
        invalidateReload()
        focusedVersionSide = nil
        for presentation in versionPresentations.values { presentation.result.retire() }
        versionPresentations.removeAll()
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
        originalSyntax = nil
        modifiedSyntax = nil
        rawBaselineSyntax = nil
        newContent = ""
        savedNewContent = ""
        savedSourceVersion = nil
        pendingTextPublication = nil
        textEditDelta = .init()
        reversibleEdit = nil
        display = nil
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
    private var reviewKind: DiffDisplay.Review.Kind? {
        if !isEditing { return .selectable }
        return showsCanonicalComparison ? .normalized : nil
    }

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
    struct DraftRevision: Equatable {
        let buffer: UInt
        let edits: UInt
        let target: UInt
    }

    @ObservationIgnored private(set) var editBufferRevision: UInt = 0
    @ObservationIgnored private var nativeEditRevision: UInt = 0
    var draftRevision: DraftRevision {
        DraftRevision(buffer: editBufferRevision, edits: nativeEditRevision, target: targetGeneration)
    }
    @ObservationIgnored private var displayGeneration: UInt = 0
    @ObservationIgnored private var displayTask: Task<Void, Never>?
    @ObservationIgnored private var displayCoreTask: Task<DiffCore?, Never>?
    @ObservationIgnored private var hasAppeared = false
    @ObservationIgnored private var defersInitialRead: Bool
    @ObservationIgnored private var revealedOldLines: [Range<Int>] = []
    @ObservationIgnored private var editGeneration: UInt = 0
    @ObservationIgnored private var editTask: Task<Void, Never>?
    private var reloadGeneration: UInt = 0
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var externalRefreshPending = false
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
        preferences: DiffViewPreferences = .shared,
        linkedVersion: FileTab? = nil,
        deferInitialRead: Bool = false
    ) {
        self.backend = backend
        self.workspaceIdentity = workspaceIdentity
        self.preferences = preferences
        self.repoRoot = repoRoot
        self.path = path
        self.source = source
        self.untracked = untracked
        self.origPath = origPath
        defersInitialRead = deferInitialRead && linkedVersion == nil
        if FileTab.supportsVersionPreview(path), FilePreviewKind(path: path) == nil {
            showsVersionPreview = true
        }
        if let linkedVersion {
            versionPresentations[false] = .init(generation: versionPreviewRevision, result: .file(linkedVersion))
            hasLoadedContent = true
            isLoading = false
            newContent = linkedVersion.text
            savedNewContent = newContent
            fileEncoding = linkedVersion.fileEncoding
            if case .text = linkedVersion.content {
                showsVersionPreview = linkedVersion.canPreviewFile && linkedVersion.showsFilePreview
            } else {
                showsVersionPreview = true
            }
        } else if !defersInitialRead {
            reload()
        }
    }

    deinit {
        reloadTask?.cancel()
        displayTask?.cancel()
        displayCoreTask?.cancel()
        editTask?.cancel()
    }

    /// Whether the file can be edited right now: a regular worktree file whose
    /// machine is still reachable.
    var isEditableNow: Bool {
        isEditable && readOnlyReason == nil && error == nil
    }

    var canChangeLayout: Bool {
        !showsVersionPreview && hasLoadedContent && !source.isPlainRevision && (hasChanges || isEditing)
    }

    var offersTextEncoding: Bool {
        !showsVersionPreview && (canChangeLayout || (!hasLoadedContent && error != nil))
    }

    var canReopenWithEncoding: Bool {
        offersTextEncoding && !isRetired && readOnlyReason == nil && !hasSaveConflict && canReplaceEncoding
    }

    var canSaveWithEncoding: Bool {
        isEditing && isEditableNow && !isRetired && !fileMutationHeld && !hasSaveConflict
    }

    private var canReplaceEncoding: Bool {
        !isDirty && !hasQueuedNativeEdit && !isSaving && !fileMutationHeld && pendingTextPublication == nil
    }

    func reopen(using encoding: TextFileEncoding?) {
        guard !isRetired, !hasSaveConflict else { return }
        guard canReplaceEncoding else {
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
        if case .snapshot = source { return }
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
        remoteChangesFileExists = false
        setReadOnly(false, destination: workspaceIdentity)
        // No-op while the buffer is dirty, so edits made during the outage
        // survive and can now be saved.
        reloadAfterWorkspaceChange()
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
        case .snapshot(_, let label):
            return "\(name) (\(label))"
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

    /// Changes tabs can offer working-file paths, never a revision's
    /// spelling. SSH presence comes from the current workspace reload.
    var changesMenuFilePath: String? {
        guard source == .worktree || source == .staged, !isRetired, readOnlyReason == nil else { return nil }
        let target = (repoRoot as NSString).appendingPathComponent(path)
        if workspaceIdentity != nil { return remoteChangesFileExists ? target : nil }
        guard let state = LocalWorkspaceBackend.statSync(target),
              state.isRegular || state.isSymlink else { return nil }
        return target
    }

    var historicalMenuRevision: String? {
        switch source {
        case .commit(let hash, _, let status): status == "D" ? nil : hash
        case .revision(let hash): hash
        case .revisionWorktree(let hash): hasLoadedContent && resolvedWorktreePath == nil ? nil : hash
        case .worktree, .staged, .snapshot: nil
        }
    }

    private nonisolated static func verifyRemoteChangesFile(
        source: Source, root: String, path: String, backend: WorkspaceBackend
    ) async -> Bool {
        guard source == .staged, let state = try? await backend.stat(path: (root as NSString).appendingPathComponent(path))
        else { return false }
        return state.isRegular || state.isSymlink
    }

    private func invalidateVersionPreviews() {
        versionPreviewRevision &+= 1
        for task in versionReads.values { task.cancel() }
        versionReads.removeAll()
    }

    private func invalidateReload() {
        reloadGeneration &+= 1
        invalidateVersionPreviews()
        reloadTask?.cancel()
        reloadTask = nil
        externalRefreshPending = false
        isLoading = false
    }

    func reloadAfterWorkspaceChange() {
        guard !defersInitialRead || hasAppeared else { return }
        reload()
    }

    func reload(snapshotAttempt: Int = 0) {
        // While the machine is unreachable both sides can only fail to load,
        // and an error would replace the diff the user was reading.
        if case .snapshot = source { return }
        guard !isRetired, readOnlyReason == nil, !isDirty, !hasQueuedNativeEdit,
              pendingTextPublication == nil, saveFailure.conflict == nil,
              nativeSurface?.hasMarkedText != true else { return }
        defersInitialRead = false
        // The last accepted snapshot can finish rendering while Git rereads.
        // Only a different accepted snapshot supersedes its projection.
        invalidateReload()
        let generation = reloadGeneration
        isLoading = true
        if !hasLoadedContent { error = nil }
        let root = repoRoot
        let path = path
        let oldPath = origPath ?? path
        let source = source
        let chosenEncoding = preferredEncoding
        let endpoints = VersionEndpoints(source, path: path, oldPath: oldPath)

        let backend = self.backend

        let isRemote = workspaceIdentity != nil
        reloadTask = Task { [weak self] in
            async let remoteFile = isRemote
                ? Self.verifyRemoteChangesFile(source: source, root: root, path: path, backend: backend)
                : false
            // Run Git on a cancellable child owned by this reload, not an
            // untracked detached task that survives tab close or selection.
            guard let git = await Self.runBackgroundDiffWork({
                var failure: String?
                var old = ""
                var oldEncoding: TextFileEncoding?
                var newFromGit: String?
                var newFromGitEncoding: TextFileEncoding?
                var worktreePath = path
                var historicalWorktreeMissing = false
                var unmerged = false
                var oldOID: String?
                var oldFromIndex = false
                var oldIsLFS = false
                var stagedOutdated = false
                var hunkIndexOID: String?
                var hunkIndexMode: String?
                var hunkHeadBlobOID: String?
                func take(_ result: (text: String, error: String?)) -> String {
                    if let error = result.error { failure = error }
                    return result.text
                }
                switch source {
                case .commit:
                    if !endpoints.before.isEmpty {
                        let previous = await Self.requiredGitContent(
                            endpoints.before, in: root,
                            backend: backend, override: chosenEncoding)
                        old = take((previous.text, previous.error))
                        oldEncoding = previous.encoding
                    }
                    if !endpoints.requireAfter {
                        let deleted = await Self.firstGitContent(
                            endpoints.after, in: root,
                            backend: backend, override: chosenEncoding
                        )
                        newFromGit = take((deleted.text, deleted.error))
                        newFromGitEncoding = deleted.encoding
                    } else {
                        let next = await Self.requiredGitContent(
                            endpoints.after, in: root,
                            backend: backend, override: chosenEncoding)
                        newFromGit = take((next.text, next.error))
                        newFromGitEncoding = next.encoding
                    }
                case .snapshot:
                    failure = String(localized: "Unable to read Git content", table: "Git")
                case .revision:
                    let revision = await Self.requiredGitContent(
                        endpoints.after, in: root,
                        backend: backend, override: chosenEncoding)
                    newFromGit = take((revision.text, revision.error))
                    newFromGitEncoding = revision.encoding
                case .revisionWorktree(let hash):
                    let revision = await Self.requiredGitContent(
                        endpoints.before, in: root,
                        backend: backend, override: chosenEncoding)
                    old = take((revision.text, revision.error))
                    oldEncoding = revision.encoding
                    oldOID = revision.oid
                    oldIsLFS = revision.isLFS
                    switch await GitHistoricalFileLocator.resolve(
                        root: root, path: path, revision: hash, backend: backend
                    ) {
                    case .found(let current): worktreePath = current
                    case .missing:
                        historicalWorktreeMissing = true
                        newFromGit = ""
                    case .failed(let message): failure = message
                    }
                case .staged:
                    async let previous = Self.firstGitContent(
                        endpoints.before, in: root,
                        backend: backend, override: chosenEncoding
                    )
                    async let indexed = Self.firstGitContent(
                        endpoints.after, in: root,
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
                            if headNow.regularMode != nil, oldPath == path,
                               !earlier.isLFS, !staged.isLFS {
                                hunkIndexOID = staged.oid
                                hunkIndexMode = indexNow.regularMode
                                hunkHeadBlobOID = earlier.oid
                            }
                        }
                    }
                case .worktree:
                    let earlier = await Self.firstGitContent(
                        endpoints.before, in: root, backend: backend, override: chosenEncoding
                    )
                    unmerged = earlier.isUnmerged
                    old = take((earlier.text, earlier.error))
                    oldEncoding = earlier.encoding
                    oldOID = earlier.oid
                    oldFromIndex = earlier.fromIndex
                    oldIsLFS = earlier.isLFS
                    if oldPath == path, earlier.fromIndex, !earlier.isLFS {
                        hunkIndexOID = earlier.oid
                        hunkIndexMode = earlier.regularMode
                    }
                }
                return (old: old, oldEncoding: oldEncoding,
                        newFromGit: newFromGit, newEncoding: newFromGitEncoding,
                        worktreePath: worktreePath, historicalWorktreeMissing: historicalWorktreeMissing,
                        failure: failure, unmerged: unmerged,
                        stagedOutdated: stagedOutdated, oldOID: oldOID,
                        oldFromIndex: oldFromIndex, oldIsLFS: oldIsLFS,
                        hunkIndexOID: hunkIndexOID, hunkIndexMode: hunkIndexMode, hunkHeadBlobOID: hunkHeadBlobOID)
            }), !Task.isCancelled else { return }

            var failure = git.failure
            let new: String
            var newEncoding = git.newEncoding ?? .utf8
            var worktreeBytes: Data?
            var sourceVersion: WorkspaceFileVersion?
            var worktreeFileExists = false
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
                    let filePath = (root as NSString).appendingPathComponent(git.worktreePath)
                    async let fileState = try? backend.stat(path: filePath)
                    worktree = await Self.readWorktreeFile(
                        root: root, path: git.worktreePath, backend: backend,
                        override: chosenEncoding)
                    let state = await fileState
                    editable = state?.isRegular == true && state?.isSymlink == false
                    worktreeFileExists = state?.isRegular == true || state?.isSymlink == true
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
            var canonicalWorktree: (text: String, oid: String)?
            var snapshotOutdated = git.stagedOutdated
            if failure == nil, !snapshotOutdated, let oldOID = git.oldOID, !git.unmerged {
                let projected = await Self.gitComparisonBaseline(
                    source: source, oldPath: oldPath, path: path,
                    worktreePath: git.worktreePath, oldFromIndex: git.oldFromIndex,
                    root: root, oldOID: oldOID, oldIsLFS: git.oldIsLFS,
                    old: git.old, worktree: new,
                    oldEncoding: git.oldEncoding, newEncoding: newEncoding,
                    worktreeBytes: worktreeBytes, worktreeWasDecoded: sourceVersion != nil,
                    override: chosenEncoding, backend: backend
                )
                if let content = projected.content {
                    baseline = content.old
                    reviewNew = content.new
                    editBaseline = content.editBaseline
                    verifiedCore = projected.core
                    if content.editBaseline == nil, projected.core != nil {
                        canonicalWorktree = content.canonicalNew
                    }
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
            var hunkSnapshot: GitDiffHunk.Snapshot?
            if failure == nil, !snapshotOutdated, !git.unmerged,
               let indexOID = git.hunkIndexOID, let indexMode = git.hunkIndexMode, git.oldEncoding == newEncoding,
               newEncoding.supportsGitTextPatch {
                if source == .worktree, editable, let sourceVersion, let canonicalWorktree {
                    // Keep the existing local-only Restore eligibility.
                    let ending = if backend is LocalWorkspaceBackend {
                        await GitDiffHunk.restoreEnding(raw: new, canonical: canonicalWorktree.text)
                    } else { nil as String? }
                    hunkSnapshot = .init(indexOID: indexOID, indexMode: indexMode, headBlobOID: nil, comparisonOID: canonicalWorktree.oid,
                                         encoding: newEncoding, before: git.old, after: canonicalWorktree.text,
                                         worktreeVersion: sourceVersion, restoreEnding: ending)
                } else if source == .staged, let headBlob = git.hunkHeadBlobOID {
                    hunkSnapshot = .init(indexOID: indexOID, indexMode: indexMode, headBlobOID: headBlob, comparisonOID: indexOID,
                                         encoding: newEncoding, before: git.old, after: new,
                                         worktreeVersion: nil, restoreEnding: nil)
                }
            }
            let result = (
                old: git.old, baseline: baseline, reviewNew: reviewNew,
                encodingOnlyChange: encodingOnlyChange,
                editBaseline: editBaseline, verifiedCore: verifiedCore,
                new: new, failure: failure,
                snapshotOutdated: snapshotOutdated,
                unmerged: git.unmerged, editable: editable, encoding: newEncoding,
                sourceVersion: source == .worktree && editable ? sourceVersion : nil,
                resolvedPath: source.isLive && !git.historicalWorktreeMissing ? git.worktreePath : nil
            )
            // The connection may have dropped while these reads were in
            // flight; their failure must not become the tab's content.
            guard let self, self.reloadGeneration == generation,
                  self.readOnlyReason == nil, !Task.isCancelled
            else { return }
            defer {
                if self.reloadGeneration == generation {
                    self.reloadTask = nil
                    self.isLoading = false
                    if self.externalRefreshPending {
                        self.externalRefreshPending = false
                        self.refreshAfterExternalChange()
                    }
                }
            }
            guard !self.isDirty, !self.hasQueuedNativeEdit,
                  self.nativeSurface?.hasMarkedText != true else { return }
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
            if source == .worktree { self.remoteChangesFileExists = worktreeFileExists }
            self.error = result.failure
            let hadHunkSnapshot = self.hunkSnapshot != nil
            if self.hunkSnapshot?.matches(hunkSnapshot) != true {
                self.hunkSnapshot = hunkSnapshot
            }
            guard result.failure == nil else {
                // Preserve the presentation of the last accepted snapshot,
                // but don't accept new mutations from an unreadable checkout.
                self.nativeSurface?.setWorktreeEditable(false)
                return
            }
            let previousReviewKind = self.reviewKind
            self.hasLoadedContent = true
            self.isUnmerged = result.unmerged
            self.isEditable = result.editable
            self.nativeSurface?.setWorktreeEditable(self.isEditableNow)
            self.fileEncoding = result.encoding
            self.savedSourceVersion = result.sourceVersion
            self.resolvedWorktreePath = result.resolvedPath
            let original = DiffSyntaxInput.accept(
                path: oldPath, text: result.baseline, previous: self.originalSyntax)
            let modified = DiffSyntaxInput.accept(
                path: result.resolvedPath ?? path, text: result.reviewNew, previous: self.modifiedSyntax)
            let rawBaseline = DiffSyntaxInput.accept(
                path: oldPath, rawBaseline: result.editBaseline, previous: self.rawBaselineSyntax)
            let baselineChanged = original.textChanged || rawBaseline.changed
                || !DiffEngine.haveSameUTF8(self.oldContent, result.old)
            let changed = baselineChanged || modified.textChanged
                || !DiffEngine.haveSameUTF8(self.newContent, result.new)
                || self.encodingOnlyChange != result.encodingOnlyChange
            let syntaxChanged = self.originalSyntax?.id != original.input.id
                || self.modifiedSyntax?.id != modified.input.id
            self.oldContent = result.old
            self.originalSyntax = original.input
            self.modifiedSyntax = modified.input
            self.encodingOnlyChange = result.encodingOnlyChange
            self.hasChanges = !DiffEngine.haveSameUTF8(result.baseline, result.reviewNew)
                || result.encodingOnlyChange != nil
            self.rawBaselineSyntax = rawBaseline.input
            self.newContent = result.new
            let reviewKind = self.reviewKind
            // An accepted editability change must cancel an older projection
            // even when its first result has not reached display yet.
            let changedPresentation = previousReviewKind != reviewKind
                || (self.display.map { $0.review?.kind != reviewKind } ?? false)
            if changed || changedPresentation {
                if baselineChanged { self.revealedOldLines.removeAll() }
                self.editFoldsReady = false
                self.editFolds = []
                self.editDecorations = .empty
                if baselineChanged { self.editableBaseline = nil }
                self.editPresentationRevision &+= 1
                self.display = nil  // Never pair an old review with a newly accepted worktree snapshot.
            }
            if changed || changedPresentation || hadHunkSnapshot != (hunkSnapshot != nil)
                || (self.hasChanges && self.display == nil && self.displayTask == nil) {
                self.recomputeDisplay(.prepare(verified: result.verifiedCore))
            } else if syntaxChanged {
                // A byte-identical rename can still select another grammar.
                self.nativeSurface?.scheduleVisibleSyntax()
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
            // The auxiliary SSH index-tab target must not delay publishing the diff.
            if isRemote, source == .staged {
                let exists = await remoteFile
                guard self.reloadGeneration == generation, self.readOnlyReason == nil,
                      !Task.isCancelled else { return }
                self.remoteChangesFileExists = exists
            }
        }
    }

    func refreshOnAppear() {
        let shouldRefresh = hasAppeared || defersInitialRead
        hasAppeared = true
        if shouldRefresh { refreshWhenSelected(preservePendingDisplay: true) }
    }

    var watchedWorktreePaths: [String] {
        switch source {
        case .worktree, .revisionWorktree:
            return Array(Set([path, origPath, resolvedWorktreePath].compactMap { $0 })).sorted()
                .map { repoRoot + "/" + $0 }
        default: return []
        }
    }

    func watchLocalContent() async {
        guard workspaceIdentity == nil, source.isLive else { return }
        let files = watchedWorktreePaths
        let gitDirectories: [String]
        if case .revisionWorktree = source {
            gitDirectories = []
        } else {
            let result = await GitCommandExecution.run(
                ["rev-parse", "--absolute-git-dir"], in: repoRoot, timeout: 5, backend: backend
            )
            let directory = String(result.stdout.dropLast(result.stdout.hasSuffix("\n") ? 1 : 0))
            gitDirectories = result.status == 0 && directory.hasPrefix("/")
                ? GitFileEventWatcher.gitMetadataDirectories(directory) : []
        }
        guard !Task.isCancelled else { return }
        await GitFileEventWatcher.watchContent(files: files, gitDirectories: gitDirectories) { [weak self] in
            self?.refreshAfterExternalChange()
        }
    }

    private func refreshAfterExternalChange() {
        guard canReplaceBrowsingTab else { return }
        if reloadTask != nil { externalRefreshPending = true }
        else { reload() }
    }

    /// Actual selection refreshes a live diff. Reopening the same Git Changes
    /// row or remounting its view must not duplicate ongoing preparation.
    func refreshWhenSelected(preservePendingDisplay: Bool = false) {
        guard !isRetired else { return }
        if readOnlyReason != nil, let workspaceIdentity {
            SSHHostWorkspaces.retryConnection(for: workspaceIdentity, path: repoRoot + "/" + path)
            return
        }
        guard defersInitialRead || source.isLive, !isLoading,
              !preservePendingDisplay || displayTask == nil else { return }
        reload()
    }

    /// The native storage is the only writable text; ordinary edits update
    /// a small difference tally instead of rereading the entire document.
    func nativeTextDidChange(previousRange: NSRange, removed: String?, replacement: String, acceptedReplay: Bool) {
        guard isEditing, isEditableNow || acceptedReplay else { return }
        nativeEditRevision &+= 1
        onBrowsingDocumentEdit?()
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

    enum DisplayBasis {
        case prepare(verified: DiffCore?)
        case revealing(DiffDisplay)
    }

    /// Produce geometry independently of syntax. Only the actual native pane
    /// can decide which parts of a source need tokens.
    func recomputeDisplay(_ basis: DisplayBasis = .prepare(verified: nil)) {
        guard !isRetired else { return }
        displayGeneration &+= 1
        let generation = displayGeneration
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
        let revealed = revealedOldLines
        let reviewKind = self.reviewKind
        let supportsHunks = hunkSnapshot != nil
        let verifiedCore: DiffCore?
        let priorUnifiedRows: [DiffRow]?
        switch basis {
        case let .prepare(verified):
            verifiedCore = verified
            priorUnifiedRows = nil
        case let .revealing(accepted):
            verifiedCore = accepted.core
            priorUnifiedRows = accepted.review?.kind == reviewKind ? accepted.review?.unified.rows : nil
        }
        let coreTask = Task.detached(priority: .userInitiated) { () -> DiffCore? in
            guard !Task.isCancelled else { return nil }
            return verifiedCore ?? DiffCore.computeIfActive(
                oldText: before, newText: after, cancellation: { Task.isCancelled }
            )
        }
        displayCoreTask = coreTask
        displayTask = Task { [weak self] in
            defer {
                if let self, self.displayGeneration == generation {
                    self.displayCoreTask = nil
                    self.displayTask = nil
                }
            }
            guard let core = await coreTask.value, !Task.isCancelled else { return }
            let review: DiffDisplay.Review?
            if let reviewKind {
                guard let projection = await Self.runBackgroundDiffWork({
                    switch reviewKind {
                    case .normalized:
                        DiffDisplay.Review.normalized(DiffComputation.unifiedReview(
                            core: core, revealedLines: revealed, priorUnifiedRows: priorUnifiedRows
                        ))
                    case .selectable:
                        DiffDisplay.Review.selectable(DiffComputation.review(
                            core: core, revealedLines: revealed, priorUnifiedRows: priorUnifiedRows
                        ))
                    }
                }) else { return }
                review = projection
            } else {
                review = nil
            }
            var hunks: [GitDiffHunk] = []
            if supportsHunks {
                guard let changes = await Self.runBackgroundDiffWork({
                    GitDiffHunk.changes(in: core.ops)
                }) else { return }
                hunks = changes
            }
            guard let self, !Task.isCancelled, self.displayGeneration == generation else { return }
            self.display = DiffDisplay(core: core, review: review, hunks: hunks)
        }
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

    func expandRun(_ fold: DiffCollapsedRun) {
        guard !isRetired, hasChanges, let accepted = display else { return }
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
        recomputeDisplay(.revealing(accepted))
        if isEditing { refreshEditDecorations(immediate: true) }
    }

    func refreshEditDecorations(immediate: Bool = false) {
        guard !isRetired else { return }
        editGeneration &+= 1
        let generation = editGeneration
        let originalInput = syntaxInput(.editOld)
        let before = originalInput?.text ?? ""
        let revealedLines = revealedOldLines
        let prepareSplit = isEditing && preferences.diffStyle == .split
            && editComparisonOld == nil
        let matchingReviewSnapshot = !isDirty && editComparisonOld == nil
        let inFlightCore = matchingReviewSnapshot ? displayCoreTask : nil
        let cachedCore = matchingReviewSnapshot ? display?.core : nil
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = Theme.terminal(dark: dark).foregroundNSColor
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
            // Background diff prepares source ranges. The native pane only
            // attaches text attributes for rendered or measured ghost lines.
            let prepared: DiffComputation.Editing? =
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
                    return DiffComputation.editing(
                        core: core, revealedLines: revealedLines, split: prepareSplit
                    )
                }
            guard let prepared, let self, !Task.isCancelled,
                  self.editGeneration == generation else { return }
            let lineCount = prepared.lineCount
            let ghosts: [DiffDecorations.GhostBlock]
            if let split = prepared.split {
                var missing = split.padding
                if lineCount == 0, let count = missing.removeValue(forKey: 0), count > 1 {
                    // The empty TextKit buffer already supplies the first filler row.
                    missing[1] = count - 1
                }
                ghosts = missing.sorted(by: { $0.key < $1.key }).map { anchor, count in
                    .filler(anchorLine: anchor, count: count)
                }
                self.editableBaseline = DiffEditableBaseline(document: split.left)
            } else {
                if let originalInput, !prepared.state.ghosts.isEmpty {
                    let source = DiffDecorations.GhostBlock.Source(id: originalInput.id, text: before as NSString,
                                                                  foreground: color, emphasis: emphasis)
                    ghosts = prepared.state.ghosts.map { .removed($0, source: source) }
                } else {
                    ghosts = []
                }
                self.editableBaseline = nil
            }
            self.editFolds = prepared.folds
            self.editFoldsReady = true
            self.editPresentationRevision &+= 1
            self.editDecorations = DiffDecorations.edit(
                state: prepared.state, lineCount: lineCount, ghostBlocks: ghosts
            )
        }
    }

    /// No parallel editor state: native NSTextView keeps selection and undo.
    func refreshNativeAppearance() {
        guard !isRetired else { return }
        if display == nil, displayTask == nil, hasChanges { recomputeDisplay() }
        nativeSurface?.render()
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
        // Marked characters already live in TextKit storage, but are not
        // committed input. Inspect them at the actual save snapshot, after
        // any pending publication has been resolved.
        guard nativeSurface?.hasMarkedText != true else { return }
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

    nonisolated enum SourceIndexBaseline: Sendable {
        case unchanged
        case content(oid: String, text: String, root: String)
        case unavailable
    }

    nonisolated struct SourceIndexRecord: Sendable {
        let root: String
        let data: Data
    }

    nonisolated struct SourceIndexMetadata: Sendable {
        let root: String
        let records: [Data: Data]
    }

    /// Ordinary source changes use the index, like VS Code's primary Git provider.
    nonisolated static func sourceIndexBaseline(
        filePath: String, backend: WorkspaceBackend, reusingOID: String?,
        shared: (@MainActor @Sendable () async -> SourceIndexRecord?)? = nil
    ) async -> SourceIndexBaseline {
        guard !Task.isCancelled, let stat = try? await backend.stat(path: filePath),
              stat.isRegular, !stat.isSymlink else { return .unavailable }
        let path = filePath as NSString
        let directory = path.deletingLastPathComponent
        let location = GitLocation.index(path: path.lastPathComponent, stages: [0])
        let prefetched = await shared?()
        guard !Task.isCancelled else { return .unavailable }
        let root: String
        if let prefetched { root = prefetched.root }
        else if let resolved = await sourceIndexRoot(in: directory, backend: backend) { root = resolved }
        else { return .unavailable }
        var object = await gitObject(location, in: directory, backend: backend, indexMetadata: prefetched?.data)
        if prefetched != nil, object.error != nil, !Task.isCancelled {
            object = await gitObject(location, in: directory, backend: backend)
        }
        guard !Task.isCancelled, object.error == nil, !object.isUnmerged, let oid = object.oid else { return .unavailable }
        if oid == reusingOID { return .unchanged }
        let result = await gitContent(location, in: directory, backend: backend, override: nil, object: object)
        guard case let .content(document, loadedOID, _) = result.content else { return .unavailable }
        return .content(oid: loadedOID, text: document.text, root: root)
    }

    private nonisolated static func sourceIndexRoot(in directory: String, backend: WorkspaceBackend) async -> String? {
        let result = await GitCommandExecution.run(
            ["rev-parse", "--show-toplevel"], in: directory, timeout: 15, backend: backend)
        guard result.status == 0, result.stdout.hasSuffix("\n") else { return nil }
        return String(result.stdout.dropLast())
    }

    @concurrent nonisolated static func batchSourceIndexMetadata(
        _ paths: [String], in directory: String, backend: WorkspaceBackend
    ) async -> SourceIndexMetadata? {
        let limit = 1 << 16
        let names = Dictionary(paths.map { (Data($0.utf8), $0) }, uniquingKeysWith: { first, _ in first })
        var args = ["--no-literal-pathspecs", "ls-files", "--stage", "-z", "--"]
        var budget = 32 << 10
        for name in names.values {
            let include = ":(literal)" + name
            let exclude = ":(exclude,literal)" + name + "/"
            budget -= include.utf8.count + exclude.utf8.count + 2
            guard budget >= 0 else { return nil }
            args.append(include)
            args.append(exclude)
        }
        guard !Task.isCancelled, let root = await sourceIndexRoot(in: directory, backend: backend) else { return nil }
        let result = await GitCommandExecution.runData(
            args, in: directory, timeout: 60,
            stdoutLimit: min(2 << 20, names.count * limit + 1), backend: backend)
        guard !Task.isCancelled, result.status == 0,
              result.stdout.isEmpty || result.stdout.last == 0 else { return nil }
        var records: [Data: Data] = [:]
        for record in result.stdout.split(separator: 0, omittingEmptySubsequences: true) {
            guard let tab = record.firstIndex(of: 9) else { return nil }
            let name = Data(record[record.index(after: tab)...])
            guard names[name] != nil, record.count + 1 <= limit - (records[name]?.count ?? 0)
            else { return nil }
            records[name, default: Data()].append(contentsOf: record)
            records[name, default: Data()].append(0)
        }
        return .init(root: root, records: records)
    }

    private nonisolated enum GitContent: Error {
        case missing
        case content(TextFileEncoding.Document, oid: String, isLFS: Bool)
        case binary
        case tooLarge
        case failed(String)
    }

    private nonisolated static let lfsPointerLimit = 1024

    private nonisolated enum LFSPointer: Sendable {
        case valid(sha256: String, size: Int)
        case invalid
    }

    /// The immutable Git blob identifies the LFS object, even when current
    /// .gitattributes no longer declares a filter for this historical path.
    private nonisolated static func lfsPointer(in blob: Data) -> LFSPointer? {
        let signature = "version https://git-lfs.github.com/spec/v1\n"
        guard blob.starts(with: Data(signature.utf8)) else { return nil }
        guard blob.count <= lfsPointerLimit, let text = String(data: blob, encoding: .utf8) else {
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
        sha256: String, size: Int, in root: String, backend: WorkspaceBackend, limit: Int
    ) async -> Result<Data, GitContent> {
        guard size <= limit else { return .failure(.tooLarge) }
        // `git lfs env` is local metadata only: unlike `cat-file --filters`,
        // it never downloads missing LFS media. It respects custom lfs.storage.
        let info = await GitCommandExecution.runData(
            ["lfs", "env"], in: root, timeout: 60, stdoutLimit: 64 << 10, backend: backend
        )
        guard info.status == 0, let environment = String(data: info.stdout, encoding: .utf8) else {
            let unavailable = String(localized: "Git LFS is unavailable", table: "Git")
            let reason = info.stderr.isEmpty ? unavailable : unavailable + ": " + info.stderr
            return .failure(.failed(reason))
        }
        let prefix = "LocalMediaDir="
        guard let entry = environment.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
            return .failure(.failed(String(localized: "Git LFS did not report its local media directory", table: "Git")))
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
                return .failure(.failed(String(localized: "Unable to resolve Git LFS media directory", table: "Git")))
            }
            directory = path.trimmingCharacters(in: .newlines)
        }
        guard directory.hasPrefix("/") else {
            return .failure(.failed(String(localized: "Git LFS reported an unsupported media directory path", table: "Git")))
        }
        let media = (directory as NSString).appendingPathComponent(
            "\(sha256.prefix(2))/\(sha256.dropFirst(2).prefix(2))/\(sha256)"
        )
        let bytes: Data
        do {
            bytes = try await backend.read(path: media, maxBytes: limit)
        } catch WorkspaceError.notFound {
            return .failure(.failed(String(localized: "Git LFS object is not cached locally; run git lfs fetch to obtain it", table: "Git")))
        } catch WorkspaceError.tooLarge {
            return .failure(.tooLarge)
        } catch {
            return .failure(.failed(String(localized: "Unable to read Git LFS object", table: "Git") + ": " + error.localizedDescription))
        }
        let version = WorkspaceFileVersion(data: bytes)
        guard version.byteCount == size, version.sha256 == sha256 else {
            return .failure(.failed(String(localized: "Git LFS object failed size or SHA-256 verification", table: "Git")))
        }
        return .success(bytes)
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

    private nonisolated struct VersionEndpoints {
        var before: [GitLocation] = []
        var after: [GitLocation] = []
        var requireBefore = false
        var requireAfter = false

        init(_ source: Source, path: String, oldPath: String) {
            switch source {
            case .worktree:
                before = [.index(path: oldPath, stages: [0, 2, 1]), .tree(revision: "HEAD", path: oldPath)]
            case .staged:
                before = [.tree(revision: "HEAD", path: oldPath)]
                after = [.index(path: path, stages: [0])]
            case .commit(let hash, let parent, let status):
                if let parent, status != "A" {
                    before = [.tree(revision: parent, path: oldPath)]
                    requireBefore = true
                }
                after = [.tree(revision: hash, path: path)]
                requireAfter = status != "D"
            case .revision(let hash):
                after = [.tree(revision: hash, path: path)]
                requireAfter = true
            case .snapshot: break
            case .revisionWorktree(let hash):
                before = [.tree(revision: hash, path: path)]
                requireBefore = true
            }
        }
    }

    enum VersionPreview {
        case file(FileTab)
        case missing
        case failed(String)

        func retire() {
            if case .file(let file) = self { file.retireContent() }
        }
    }

    var supportsVersionPreview: Bool {
        if case .snapshot = source, case .file(let file)? = presentedVersionPreview(before: false) {
            if case .text = file.content { return file.canPreviewFile }
            return true
        }
        return FileTab.supportsVersionPreview(path) || origPath.map(FileTab.supportsVersionPreview) == true
    }

    private struct VersionIdentity: Equatable {
        let path: String
        let bytes: WorkspaceFileVersion
        let assets: GitPreviewAssets?
        let pinned: Bool
        let target: UInt
        let encoding: TextFileEncoding?
    }

    private struct VersionInput {
        let resource: PreviewResource
        let assets: GitPreviewAssets?
        let read: @Sendable (Int) async throws -> Data
    }

    private struct VersionPresentation {
        let generation: UInt
        let result: VersionPreview
        var identity: VersionIdentity? = nil
    }

    func presentedVersionPreview(before: Bool) -> VersionPreview? {
        versionPresentations[before]?.result
    }

    /// The original renderer must still own the visible link when its async
    /// target read finishes. A different column or reload cannot redirect it.
    func ownsVersionFile(_ file: FileTab) -> Bool {
        !isRetired && presentedVersionFiles.contains { $0 === file }
    }

    /// A projected row may only use the version of its own source. Reject
    /// a moving Index/HEAD if its bytes no longer match the accepted row input.
    func navigationVersionFile(before: Bool, input: DiffSyntaxInput) async -> FileTab? {
        let generation = versionPreviewRevision
        await prepareVersionPreview(before: before)
        guard !Task.isCancelled, !isRetired, versionPreviewRevision == generation,
              case .file(let file)? = presentedVersionPreview(before: before),
              file.path == (repoRoot as NSString).appendingPathComponent(input.path) else { return nil }
        let resource = file.previewResource(in: repoRoot)
        guard !resource.isPinnedVersion || DiffEngine.haveSameUTF8(file.text, input.text) else { return nil }
        return file
    }

    var pendingLinkedSourceOffset: Int?

    var focusedVersionFile: FileTab? {
        let side = focusedVersionSide ?? false
        if case .file(let file)? = presentedVersionPreview(before: side) { return file }
        guard !source.isPlainRevision, presentedVersionPreview(before: side) != nil,
              case .file(let file)? = presentedVersionPreview(before: !side) else { return nil }
        return file
    }

    @discardableResult
    func focusVersionFile(_ file: FileTab, before: Bool) -> Bool {
        guard !isRetired, case .file(let accepted)? = presentedVersionPreview(before: before),
              accepted === file else { return false }
        focusedVersionSide = before
        return true
    }

    var presentedVersionFiles: [FileTab] {
        versionPresentations.values.compactMap {
            if case .file(let file) = $0.result { return file }
            return nil
        }
    }

    /// HEAD and the index may change independently of the displayed document.
    /// A dependency-only Git action must not discard an unsaved editor buffer.
    func invalidateVersionAssetSnapshots() {
        guard !isRetired, readOnlyReason == nil, source == .worktree || source == .staged,
              showsVersionPreview || !versionPresentations.isEmpty || !versionReads.isEmpty,
              [path, origPath].compactMap({ $0 }).contains(where: {
                  let kind = FilePreviewKind(path: $0)
                  return kind == .markdown || kind == .html
              }) else { return }
        invalidateVersionPreviews()
    }

    /// Accepted version renderers belong to the tab, not its temporary SwiftUI view.
    func prepareVersionPreview(before: Bool) async {
        guard !isRetired else { return }
        let generation = versionPreviewRevision
        if let reason = readOnlyReason {
            if versionPresentations[before] == nil {
                versionPresentations[before] = .init(generation: generation, result: .failed(reason))
            }
            return
        }
        if let existing = versionPresentations[before], existing.generation == generation {
            switch existing.result {
            case .file, .missing: return
            case .failed: break
            }
        }
        if let task = versionReads[before] {
            await task.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.versionPreviewRevision == generation { self.versionReads[before] = nil }
            }
            let previous = self.versionPresentations[before]
            guard let preview = try? await self.loadVersionPreview(before: before, retaining: previous) else { return }
            let reused = preview.identity != nil && previous?.identity == preview.identity
            guard !Task.isCancelled, !self.isRetired, self.versionPreviewRevision == generation else {
                if !reused { preview.result.retire() }
                return
            }
            self.versionPresentations[before] = preview
            if reused {
                if preview.identity?.pinned == false, case .file(let file) = preview.result {
                    file.refreshPreviewAssets()
                }
                return
            }
            previous?.result.retire()
        }
        versionReads[before] = task
        await task.value
    }

    @concurrent private static func previewByteIdentity(_ data: Data) async -> WorkspaceFileVersion {
        WorkspaceFileVersion(data: data)
    }

    /// Resolve version and dependency scope before decoding or allocating a renderer.
    private func loadVersionPreview(before: Bool, retaining previous: VersionPresentation?) async throws
        -> VersionPresentation {
        guard !isRetired else { throw CancellationError() }
        let generation = versionPreviewRevision
        if let readOnlyReason { return .init(generation: generation, result: .failed(readOnlyReason)) }
        let root = repoRoot, backend = backend
        let target = targetGeneration
        let encoding = preferredEncoding
        let endpoints = VersionEndpoints(source, path: path, oldPath: origPath ?? path)
        let locations = before ? endpoints.before : endpoints.after
        let required = before ? endpoints.requireBefore : endpoints.requireAfter
        var input: VersionInput?
        do {
            if !locations.isEmpty {
                input = try await Self.previewBlob(locations, required: required, root: root, backend: backend)
            } else if !before && source.isLive {
                var destination: String? = path
                if case .revisionWorktree(let from) = source {
                    switch await GitHistoricalFileLocator.resolve(root: root, path: path, revision: from, backend: backend) {
                    case .found(let current): destination = current
                    case .missing: destination = nil
                    case .failed(let message): throw VersionReadError(message)
                    }
                }
                if let destination {
                    let absolute = (root as NSString).appendingPathComponent(destination)
                    let resource = PreviewResource(path: absolute, directory: root, backend: backend)
                    let read: @Sendable (Int) async throws -> Data = { limit in
                        let raw = try await resource.read(path: absolute, maxBytes: max(limit, Self.lfsPointerLimit))
                        return try await Self.resolveLFS(raw, in: root, backend: backend, limit: limit)
                            .mapError(VersionReadError.init).get().data
                    }
                    input = .init(resource: resource, assets: nil, read: read)
                }
            }
            guard !Task.isCancelled, !isRetired, versionPreviewRevision == generation else {
                throw CancellationError()
            }
            guard let input else { return .init(generation: generation, result: .missing) }
            let data: Data
            do {
                data = try await input.read(FileTab.versionPreviewLimit(for: input.resource.path))
            } catch WorkspaceError.notFound where !input.resource.isPinnedVersion {
                return .init(generation: generation, result: .missing)
            }
            let bytes = await Self.previewByteIdentity(data)
            let identity = VersionIdentity(path: input.resource.path, bytes: bytes, assets: input.assets,
                                           pinned: input.resource.isPinnedVersion, target: target, encoding: encoding)
            guard !Task.isCancelled, !isRetired, versionPreviewRevision == generation else { throw CancellationError() }
            if let previous, previous.identity == identity, case .file = previous.result {
                return .init(generation: generation, result: previous.result, identity: identity)
            }
            let file = try await FileTab.versionPreview(resource: input.resource, workspaceIdentity: workspaceIdentity,
                                                        encoding: encoding, data: data, version: bytes, read: input.read)
            guard !Task.isCancelled, !isRetired, versionPreviewRevision == generation else {
                file.retireContent()
                throw CancellationError()
            }
            return .init(generation: generation, result: .file(file), identity: identity)
        } catch {
            try Task.checkCancellation()
            guard !isRetired, versionPreviewRevision == generation else { throw CancellationError() }
            if error is CancellationError { throw error }
            return .init(generation: generation, result: .failed(error.localizedDescription))
        }
    }

    private nonisolated struct VersionReadError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
        init(_ failure: GitContent) {
            switch failure {
            case .failed(let message): self.init(message)
            case .tooLarge: self.init(String(localized: "File is too large to open", table: "Workspace"))
            default: self.init(String(localized: "Unable to read Git content", table: "Git"))
            }
        }
    }

    private static func previewBlob(
        _ locations: [GitLocation], required: Bool, root: String, backend: WorkspaceBackend
    ) async throws -> VersionInput? {
        for location in locations {
            let object = await gitObject(location, in: root, backend: backend)
            try Task.checkCancellation()
            if let error = object.error { throw VersionReadError(error) }
            guard let oid = object.oid else {
                if object.isUnmerged && locations.count == 1 {
                    throw VersionReadError(String(localized: "Unresolved merge conflict", table: "Git"))
                }
                continue
            }
            guard object.regularMode != nil else { throw CocoaError(.fileReadUnsupportedScheme) }
            let path = (root as NSString).appendingPathComponent(location.path)
            let readsAssets: Bool = FilePreviewKind(path: path) == .markdown || FilePreviewKind(path: path) == .html
            let assets: GitPreviewAssets?
            if readsAssets {
                switch location {
                case .tree(let revision, _):
                    let tree = try await previewTree(revision, root: root, backend: backend)
                    let pinned = await gitObject(.tree(revision: tree, path: location.path), in: root, backend: backend)
                    guard pinned.error == nil, pinned.regularMode != nil, pinned.oid == oid else {
                        throw WorkspaceError.changedExternally
                    }
                    assets = .tree(tree)
                case .index(_, let stages):
                    do {
                        let index = try await previewIndex(root: root, backend: backend, stages: stages)
                        guard index[Data(location.path.utf8)] == oid else { throw WorkspaceError.changedExternally }
                        assets = .index(index)
                    } catch WorkspaceError.tooLarge {
                        assets = nil
                    }
                }
            } else {
                assets = nil
            }
            let versionLabel: String
            switch location {
            case .tree(let revision, _):
                if revision == "HEAD", case .tree(let tree)? = assets { versionLabel = String(tree.prefix(7)) }
                else { versionLabel = String(revision.prefix(7)) }
            case .index: versionLabel = String(localized: "Staged", table: "Git")
            }
            let resource = PreviewResource(path: path, directory: root, backend: backend,
                                           versionLabel: versionLabel) { relative, limit in
                guard let assets else { throw CocoaError(.fileReadNoPermission) }
                let blob: String?
                switch assets {
                case .tree(let tree):
                    let item = await gitObject(.tree(revision: tree, path: relative), in: root, backend: backend)
                    if let failure = item.error { throw VersionReadError(failure) }
                    blob = item.regularMode == nil ? nil : item.oid
                case .index(let index):
                    blob = index[Data(relative.utf8)]
                }
                guard let blob else { throw WorkspaceError.notFound }
                return try await previewBytes(blob, root: root, backend: backend, limit: limit)
            }
            return VersionInput(resource: resource, assets: assets, read: { limit in
                try await previewBytes(oid, root: root, backend: backend, limit: limit)
            })
        }
        if required { throw VersionReadError(String(localized: "Selected Git revision does not contain this file", table: "Git")) }
        return nil
    }

    private nonisolated enum GitPreviewAssets: Sendable, Equatable {
        case tree(String)
        case index([Data: String])
    }

    private nonisolated static func validBlobID(_ oid: String) -> Bool {
        (oid.utf8.count == 40 || oid.utf8.count == 64)
            && oid.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private nonisolated static func previewTree(
        _ revision: String, root: String, backend: WorkspaceBackend
    ) async throws -> String {
        let result = await GitCommandExecution.runData(
            ["rev-parse", "--verify", "--end-of-options", revision + "^{tree}"],
            in: root, timeout: 15, stdoutLimit: 128, backend: backend
        )
        let oid = String(decoding: result.stdout.dropLast(), as: UTF8.self)
        guard result.status == 0, result.stdout.last == 10, validBlobID(oid) else {
            throw VersionReadError(String(localized: "Unable to read Git content", table: "Git"))
        }
        return oid
    }

    private nonisolated static func previewIndex(
        root: String, backend: WorkspaceBackend, stages: [Int]
    ) async throws -> [Data: String] {
        // Pin resource OIDs once. Reading a later index for an image could
        // otherwise render a dependency belonging to a different staged version.
        let result = await GitCommandExecution.runData(
            ["ls-files", "--stage", "-z"], in: root, timeout: 25,
            stdoutLimit: 16 << 20, backend: backend
        )
        if result.status == -3 { throw WorkspaceError.tooLarge }
        guard result.status == 0, result.stdout.isEmpty || result.stdout.last == 0 else {
            throw VersionReadError(String(localized: "Unable to read Git content", table: "Git"))
        }
        var versions: [Data: (rank: Int, oid: String)] = [:]
        for record in result.stdout.split(separator: 0) {
            try Task.checkCancellation()
            guard let tab = record.firstIndex(of: 9),
                  let header = String(bytes: record[..<tab], encoding: .utf8) else {
                throw VersionReadError(String(localized: "Incomplete Git content", table: "Git"))
            }
            let fields = header.split(separator: " ")
            guard fields.count == 3, let stage = Int(fields[2]), validBlobID(String(fields[1])) else {
                throw VersionReadError(String(localized: "Incomplete Git content", table: "Git"))
            }
            guard let rank = stages.firstIndex(of: stage) else { continue }
            let path = Data(record[record.index(after: tab)...])
            if let previous = versions[path], previous.rank <= rank { continue }
            // An index symlink or gitlink never resolves through the worktree.
            versions[path] = (rank, fields[0] == "100644" || fields[0] == "100755" ? String(fields[1]) : "")
        }
        return versions.compactMapValues { $0.oid.isEmpty ? nil : $0.oid }
    }

    private nonisolated static func previewBytes(
        _ oid: String, root: String, backend: WorkspaceBackend, limit: Int
    ) async throws -> Data {
        try await gitBlob(oid, in: root, backend: backend, limit: limit).mapError(VersionReadError.init).get().data
    }

    private nonisolated static func firstGitContent(
        _ locations: [GitLocation], in root: String, backend: WorkspaceBackend,
        override: TextFileEncoding?
    ) async -> (text: String, error: String?, isUnmerged: Bool,
                 oid: String?, fromIndex: Bool, encoding: TextFileEncoding?, isLFS: Bool, regularMode: String?) {
        var isUnmerged = false
        for location in locations {
            let object = await gitObject(location, in: root, backend: backend)
            let result = await gitContent(location, in: root, backend: backend, override: override, object: object)
            isUnmerged = isUnmerged || result.isUnmerged
            switch result.content {
            case .missing: continue
            case .content(let document, let oid, let isLFS):
                let fromIndex: Bool
                if case .index = location { fromIndex = true } else { fromIndex = false }
                return (document.text, nil, isUnmerged, oid, fromIndex, document.encoding, isLFS, object.regularMode)
            case .binary: return ("", String(localized: "Binary file", table: "Git"), isUnmerged, nil, false, nil, false, nil)
            case .tooLarge: return ("", String(localized: "File is too large to diff", table: "Git"), isUnmerged, nil, false, nil, false, nil)
            case .failed(let message): return ("", message, isUnmerged, nil, false, nil, false, nil)
            }
        }
        return ("", nil, isUnmerged, nil, false, nil, false, nil)
    }

    private nonisolated static func requiredGitContent(
        _ locations: [GitLocation], in root: String, backend: WorkspaceBackend,
        override: TextFileEncoding?
    ) async -> (text: String, error: String?, oid: String?,
                 encoding: TextFileEncoding?, isLFS: Bool) {
        guard let location = locations.first else {
            return ("", String(localized: "Selected Git revision does not contain this file", table: "Git"), nil, nil, false)
        }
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

    private typealias GitObject = (oid: String?, isUnmerged: Bool, error: String?, regularMode: String?)

    private nonisolated static func gitContent(
        _ location: GitLocation, in root: String, backend: WorkspaceBackend,
        override: TextFileEncoding?,
        object: GitObject? = nil
    ) async -> (content: GitContent, isUnmerged: Bool) {
        let selection = if let object { object } else { await gitObject(location, in: root, backend: backend) }
        if let error = selection.error { return (.failed(error), selection.isUnmerged) }
        guard let oid = selection.oid else { return (.missing, selection.isUnmerged) }
        let blob: Data, isLFS: Bool
        switch await gitBlob(oid, in: root, backend: backend, limit: maxBytes) {
        case .success(let loaded): (blob, isLFS) = loaded
        case .failure(let failure): return (failure, selection.isUnmerged)
        }
        switch await TextFileEncoding.decode(blob, path: location.path, backend: backend, override: override) {
        case .success(let document):
            return (.content(document, oid: oid, isLFS: isLFS), selection.isUnmerged)
        case .failure(.binary):
            return (.binary, selection.isUnmerged)
        case .failure(let failure):
            return (.failed(failure.message), selection.isUnmerged)
        }
    }

    private nonisolated static func gitBlob(
        _ oid: String, in root: String, backend: WorkspaceBackend, limit: Int
    ) async -> Result<(data: Data, isLFS: Bool), GitContent> {
        // Read the immutable OID through the same Git environment as metadata.
        // One bounded --batch exchange returns type, size and complete bytes.
        let rawLimit = max(limit, lfsPointerLimit)
        let result = await GitCommandExecution.runData(
            ["cat-file", "--batch"], in: root, timeout: 60,
            stdoutLimit: rawLimit + 128, stdin: Data((oid + "\n").utf8), backend: backend
        )
        if result.status == -3 { return .failure(.tooLarge) }
        let failure = String(localized: "Unable to read Git content", table: "Git")
        guard result.status == 0 else {
            return .failure(.failed(result.stderr.isEmpty ? failure : result.stderr))
        }
        let data = result.stdout
        guard let headerEnd = data.firstIndex(of: 10), headerEnd <= 128,
              let header = String(bytes: data[..<headerEnd], encoding: .utf8) else {
            return .failure(.failed(failure))
        }
        let fields = header.split(separator: " ")
        guard fields.count == 3, fields[0] == oid, fields[1] == "blob",
              let byteCount = Int(fields[2]), byteCount >= 0 else {
            return .failure(.failed(failure))
        }
        guard byteCount <= rawLimit else { return .failure(.tooLarge) }
        let start = headerEnd + 1
        guard data.count == start + byteCount + 1, data.last == 10 else {
            return .failure(.failed(String(localized: "Incomplete Git content", table: "Git")))
        }
        return await resolveLFS(Data(data[start..<(start + byteCount)]), in: root, backend: backend, limit: limit)
    }

    private nonisolated static func resolveLFS(
        _ bytes: Data, in root: String, backend: WorkspaceBackend, limit: Int
    ) async -> Result<(data: Data, isLFS: Bool), GitContent> {
        switch lfsPointer(in: bytes) {
        case nil:
            return bytes.count <= limit ? .success((bytes, false)) : .failure(.tooLarge)
        case .invalid:
            return .failure(.failed(String(localized: "Invalid Git LFS pointer", table: "Git")))
        case .valid(let digest, let size):
            return await cachedLFSObject(sha256: digest, size: size, in: root, backend: backend, limit: limit)
                .map { ($0, true) }
        }
    }

    private nonisolated static func gitObject(
        _ location: GitLocation, in root: String, backend: WorkspaceBackend, indexMetadata: Data? = nil
    ) async -> GitObject {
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
        let metadata: (status: Int32, stdout: Data, stderr: String)
        if case .index = location, let indexMetadata {
            metadata = (0, indexMetadata, "")
        } else {
            metadata = await GitCommandExecution.runData(
                args, in: root, timeout: 60, stdoutLimit: limit + 1, backend: backend
            )
        }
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
                        if ref.status == 1 { return (nil, false, nil, nil) }
                    }
                }
            }
            return (nil, false, metadata.stderr.isEmpty
                ? String(localized: "Unable to read Git content", table: "Git") : metadata.stderr, nil)
        }
        guard metadata.stdout.count <= limit,
              metadata.stdout.isEmpty || metadata.stdout.last == 0 else {
            return (nil, false, String(localized: "Unable to read Git content", table: "Git"), nil)
        }
        var found: [(stage: Int, oid: String, regularMode: String?)] = []
        for record in metadata.stdout.split(separator: 0, omittingEmptySubsequences: true) {
            guard let tab = record.firstIndex(of: 9),
                  Data(record[record.index(after: tab)...]) == Data(path.utf8),
                  let header = String(bytes: record[..<tab], encoding: .utf8)
            else {
                return (nil, false, String(localized: "Unable to read Git content", table: "Git"), nil)
            }
            let fields = header.split(separator: " ")
            let oid: String
            let stage: Int
            switch location {
            case .index:
                guard fields.count == 3, let parsedStage = Int(fields[2]),
                      (0...3).contains(parsedStage) else {
                    return (nil, false, String(localized: "Unable to read Git content", table: "Git"), nil)
                }
                oid = String(fields[1])
                stage = parsedStage
            case .tree:
                guard fields.count == 3 else {
                    return (nil, false, String(localized: "Unable to read Git content", table: "Git"), nil)
                }
                // A directory replacing this file is an absent file, not a Git blob.
                if fields[1] == "tree" { continue }
                guard fields[1] == "blob" else {
                    return (nil, false, String(localized: "Unable to read Git content", table: "Git"), nil)
                }
                oid = String(fields[2])
                stage = 0
            }
            guard validBlobID(oid) else {
                return (nil, false, String(localized: "Unable to read Git content", table: "Git"), nil)
            }
            let regularMode = fields[0] == "100644" || fields[0] == "100755" ? String(fields[0]) : nil
            found.append((stage, oid, regularMode))
        }
        switch location {
        case .index(_, let stages):
            let unmerged = found.contains { $0.stage != 0 }
            for stage in stages {
                if let entry = found.first(where: { $0.stage == stage }) {
                    return (entry.oid, unmerged, nil, entry.regularMode)
                }
            }
            return (nil, unmerged, nil, nil)
        case .tree:
            return (found.first?.oid, false, nil, found.first?.regularMode)
        }
    }

    @concurrent private static func prepareHunkRestore(
        _ request: GitDiffHunk.Request, root: String, backend: WorkspaceBackend
    ) async -> String? {
        let path = request.path
        let snapshot = request.snapshot
        let absolute = (root as NSString).appendingPathComponent(path)
        guard let version = snapshot.worktreeVersion,
              await isEditableWorktreeFile(root: root, path: path, backend: backend),
              let live = try? await backend.read(path: absolute, maxBytes: maxBytes),
              version.matches(live), await matchesHunkObjects(snapshot, path: path, root: root, backend: backend),
              let bytes = snapshot.prepare(.restore, hunk: request.hunk, path: path, worktree: live),
              bytes.count <= maxBytes else { return nil }
        return snapshot.encoding.decoded(bytes)
    }

    @concurrent static func performHunkMutation(
        _ request: GitDiffHunk.Request, root: String, backend: WorkspaceBackend,
        isCurrent: @MainActor () -> Bool
    ) async -> (status: Int32, stdout: String, stderr: String) {
        let stale = String(localized: "These changes no longer match the file. Review the refreshed diff and try again.", table: "Git")
        guard request.action != .restore else { return (-1, "", stale) }
        let path = request.path
        let snapshot = request.snapshot
        let absolute = (root as NSString).appendingPathComponent(path)
        let worktree: Data?
        if let version = snapshot.worktreeVersion {
            guard await isEditableWorktreeFile(root: root, path: path, backend: backend),
                  let live = try? await backend.read(path: absolute, maxBytes: maxBytes),
                  version.matches(live) else { return (-1, "", stale) }
            worktree = live
        } else {
            worktree = nil
        }
        guard let bytes = snapshot.prepare(request.action, hunk: request.hunk, path: path, worktree: worktree),
              await matchesHunkObjects(snapshot, path: path, root: root, backend: backend),
              await isCurrent() else { return (-1, "", stale) }
        let args = ["-c", "apply.ignoreWhitespace=no", "apply", "--cached", "--whitespace=nowarn", "-"]
        let result = await GitCommandExecution.runData(
            args, in: root, timeout: 60, stdoutLimit: 4096, stdin: bytes, backend: backend)
        return (result.status, String(decoding: result.stdout, as: UTF8.self), result.stderr)
    }

    private nonisolated static func matchesHunkObjects(
        _ snapshot: GitDiffHunk.Snapshot, path: String, root: String, backend: WorkspaceBackend
    ) async -> Bool {
        let index = await gitObject(.index(path: path, stages: [0]), in: root, backend: backend)
        guard index.error == nil, index.regularMode != nil, !index.isUnmerged, index.oid == snapshot.indexOID
        else { return false }
        guard let expected = snapshot.headBlobOID else { return true }
        let head = await gitObject(.tree(revision: "HEAD", path: path), in: root, backend: backend)
        return head.error == nil && head.regularMode != nil && head.oid == expected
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
        worktreeBytes: Data?, worktreeWasDecoded: Bool, override: TextFileEncoding?, backend: WorkspaceBackend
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
        let filePath = (root as NSString).appendingPathComponent(worktreePath)
        func confirmWorktreeBytes() async -> (error: String?, outdated: Bool) {
            await revalidateWorktreeBytes(bytes, initialWasDecoded: worktreeWasDecoded, path: filePath,
                                          backend: backend, override: override)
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
            let current = await confirmWorktreeBytes()
            if current.error != nil || current.outdated {
                return (nil, nil, current.error, current.outdated)
            }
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
            let current = await confirmWorktreeBytes()
            if current.error != nil || current.outdated {
                return (nil, nil, current.error, current.outdated)
            }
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
            let current = await confirmWorktreeBytes()
            if current.error != nil || current.outdated {
                return (nil, nil, current.error, current.outdated)
            }
            guard !Task.isCancelled else { return (nil, nil, nil, false) }
            return (content, content.verifiedCore(), nil, false)
        }
        // Git diff reads a live file. A different index OID or file content
        // means the patch does not describe the snapshot we already loaded.
        let worktreeMoved = await confirmWorktreeBytes().outdated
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
        switch await rawWorktreeFile(path: filePath, backend: backend) {
        case .file(let data):
            switch await TextFileEncoding.decode(data, path: filePath, backend: backend, override: override) {
            case .success(let document):
                return (document.text, nil, document.encoding, data, WorkspaceFileVersion(data: data))
            case .failure(let failure):
                return ("", failure.message, nil, nil, nil)
            }
        case .link(let destination):
            return (destination, nil, .utf8, Data(destination.utf8), nil)
        case .absent:
            return ("", nil, .utf8, Data(), nil)
        case .failure(let message):
            return ("", message, nil, nil, nil)
        }
    }

    private nonisolated static func revalidateWorktreeBytes(
        _ initial: Data, initialWasDecoded: Bool, path: String, backend: WorkspaceBackend, override: TextFileEncoding?
    ) async -> (error: String?, outdated: Bool) {
        switch await rawWorktreeFile(path: path, backend: backend) {
        case .file(let current):
            let changed = current != initial
            // Link targets and missing sides never pass through the file decoder.
            if !changed, initialWasDecoded { return (nil, false) }
            if case .failure(let failure) = await TextFileEncoding.decode(
                current, path: path, backend: backend, override: override
            ) {
                return (failure.message, false)
            }
            return (nil, changed)
        case .link(let destination):
            return (nil, Data(destination.utf8) != initial)
        case .absent:
            return (nil, !initial.isEmpty)
        case .failure(let message):
            return (message, false)
        }
    }

    private enum RawWorktreeFile: Sendable {
        case file(Data)
        case link(String)
        case absent
        case failure(String)
    }

    private nonisolated static func rawWorktreeFile(
        path: String, backend: WorkspaceBackend
    ) async -> RawWorktreeFile {
        lazy var tooLarge = String(localized: "File is too large to diff", table: "Git")
        if let destination = try? await backend.readSymlinkDestination(path: path) {
            return destination.utf8.count <= maxBytes ? .link(destination) : .failure(tooLarge)
        }
        do {
            return .file(try await backend.read(path: path, maxBytes: maxBytes))
        } catch WorkspaceError.tooLarge {
            return .failure(tooLarge)
        } catch WorkspaceError.notFound {
            return .absent
        } catch {
            // Git can report deletion when a new directory occupies the old file path.
            if let stat = try? await backend.stat(path: path), stat.isDirectory {
                return .absent
            }
            return .failure(String(
                localized: "Unable to read file: \(error.localizedDescription)", table: "Git",
                comment: "Diff error followed by a system-provided error description."
            ))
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
    let onHunk: ((GitDiffHunk.Request) -> Void)?
    let presentationWindow: () -> NSWindow?
    let onMarkdownLink: (FileTab, MarkdownNavigation) async -> Bool

    init(diff: DiffTab, isSelected: Bool = true, isFocused: Bool = false,
         canFocus: @escaping () -> Bool = { true }, onFocused: @escaping () -> Void = {},
         onHunk: ((GitDiffHunk.Request) -> Void)? = nil,
         presentationWindow: @escaping () -> NSWindow? = { nil },
         onMarkdownLink: @escaping (FileTab, MarkdownNavigation) async -> Bool = { _, _ in false }) {
        self.diff = diff
        preferences = diff.preferences
        self.isSelected = isSelected
        self.isFocused = isFocused
        self.canFocus = canFocus
        self.onFocused = onFocused
        self.onHunk = onHunk
        self.presentationWindow = presentationWindow
        self.onMarkdownLink = onMarkdownLink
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
                WorkspaceErrorBanner(message: reason, isReadOnly: true)
            }
            if diff.isUnmerged {
                conflictBanner
            }
            if let saveError = diff.saveError {
                saveErrorBar(saveError)
            }
            if let error = diff.error, diff.hasLoadedContent, !diff.showsVersionPreview {
                readErrorBar(error)
            }
            Group {
                if diff.showsVersionPreview && diff.supportsVersionPreview {
                    DiffVersionPreviewView(diff: diff, isFocused: isFocused, canFocus: canFocus,
                                           onFocused: onFocused, presentationWindow: presentationWindow,
                                           onMarkdownLink: onMarkdownLink)
                } else if let error = diff.error, !diff.hasLoadedContent {
                    placeholder(icon: "exclamationmark.triangle", text: error)
                } else if !diff.hasChanges && !diff.source.isPlainRevision && !diff.isEditing {
                    if diff.isLoading || (!diff.hasLoadedContent && diff.readOnlyReason == nil) {
                        DiffSkeletonView()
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
                                           canFocus: canFocus, onFocused: onFocused,
                                           onHunk: diff.canOperateOnHunks && !diff.textFind.isPresented ? onHunk : nil,
                                           onMarkdownLink: onMarkdownLink)
                                .linkHoverStatus()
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
        .task(id: diff.watchedWorktreePaths) { if isSelected { await diff.watchLocalContent() } }
        .onChange(of: settings.fontFamily) { _, _ in diff.refreshNativeAppearance() }
        .onChange(of: settings.editorFontSize) { _, _ in diff.refreshNativeAppearance() }
        .onChange(of: settings.longLineDisplayWidth) { _, _ in diff.nativeSurface?.render() }
        .onChange(of: settings.editorWrapMode.wraps(path: diff.path)) { _, _ in diff.nativeSurface?.render() }
        .onChange(of: themeChanges.revision) { _, _ in diff.refreshNativeAppearance() }
    }

    private var conflictBanner: some View {
        let scale = AppSettings.shared.interfaceChromeScale
        return HStack(spacing: 6 * scale) {
            Image(systemName: "arrow.triangle.merge")
            Text(String(localized: "Unresolved merge conflict", table: "Git"))
                .fontWeight(.medium)
            Spacer(minLength: 0)
            Text(String(localized: "Resolve before committing", table: "Git"))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11 * scale))
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 10 * scale)
        .padding(.vertical, 6 * scale)
        .background(Color.orange.opacity(0.1))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.orange.opacity(0.22))
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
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
            if diff.offersTextEncoding && diff.readOnlyReason == nil {
                Text(String(localized: "Use File → Reopen with Encoding to try another encoding.", table: "Editor"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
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

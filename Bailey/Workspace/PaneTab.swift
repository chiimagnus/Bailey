import Foundation

nonisolated enum DocumentOpenIntent: Equatable { case browse, keep }

enum PaneContent: nonisolated Identifiable {
    case session(TerminalSession)
    case file(FileTab)
    case browser(BrowserTab)
    case diff(DiffTab)

    nonisolated var id: UUID {
        switch self {
        case .session(let session): session.id
        case .file(let file): file.id
        case .browser(let browser): browser.id
        case .diff(let diff): diff.id
        }
    }

    @MainActor var title: String {
        switch self {
        case .session(let session): session.title
        case .file(let file): file.tabTitle
        case .browser(let browser): browser.title
        case .diff(let diff): diff.tabTitle
        }
    }

    @MainActor var systemImage: String {
        switch self {
        case .session: "terminal"
        case .file: "doc.text"
        case .browser: "globe"
        case .diff: "plus.forwardslash.minus"
        }
    }

    @MainActor var fileIconPath: String? {
        switch self {
        case .file(let file): file.path
        case .diff(let diff): diff.path
        case .session, .browser: nil
        }
    }

    @MainActor var canReplaceBrowsingTab: Bool {
        switch self {
        case .file(let file): file.canReplaceBrowsingTab
        case .diff(let diff): diff.canReplaceBrowsingTab
        case .session, .browser: false
        }
    }

    @MainActor @discardableResult
    func setBrowsingEditHandler(_ handler: (() -> Void)?) -> Bool {
        switch self {
        case .file(let file): file.onBrowsingDocumentEdit = handler
        case .diff(let diff): diff.onBrowsingDocumentEdit = handler
        case .session, .browser: return false
        }
        return true
    }

    @MainActor var isDirty: Bool {
        switch self {
        case .file(let file): file.isDirty || file.hasPendingDelimitedEdit
        case .diff(let diff): diff.isDirty || diff.hasQueuedNativeEdit
        case .session, .browser: false
        }
    }

    enum DraftRevision: Equatable {
        case file(FileTab.DraftRevision)
        case diff(DiffTab.DraftRevision)
    }

    @MainActor var draftRevision: DraftRevision? {
        switch self {
        case .file(let file): .file(file.draftRevision)
        case .diff(let diff): .diff(diff.draftRevision)
        case .session, .browser: nil
        }
    }

    @MainActor var hasProvisionalTextInput: Bool {
        switch self {
        case .file(let file): file.hasMarkedSourceText || file.imageAnnotations?.textEdit != nil
        case .diff(let diff): diff.nativeSurface?.hasMarkedText == true
        case .session, .browser: false
        }
    }

    @MainActor var hasUncommittedInput: Bool {
        if hasProvisionalTextInput { return true }
        switch self {
        case .file(let file): return file.hasQueuedDelimitedInput
        case .diff(let diff): return diff.hasQueuedNativeEdit
        case .session, .browser: return false
        }
    }

    @MainActor func prepareInputForClose() async -> Bool {
        guard !hasProvisionalTextInput else { return false }
        switch self {
        case .file(let file):
            return file.finishDelimitedInput()
        case .diff(let diff):
            if diff.hasQueuedNativeEdit, await diff.nativeSurface?.awaitAcceptedEdits() != true { return false }
            return !hasUncommittedInput
        case .session, .browser: return true
        }
    }

    @MainActor var isSaving: Bool {
        switch self {
        case .file(let file): file.isSaving
        case .diff(let diff): diff.isSaving
        case .session, .browser: false
        }
    }

    @MainActor var hasUnresolvedSave: Bool { isDirty || isSaving || hasSaveError }

    @MainActor var hasSaveError: Bool {
        switch self {
        case .file(let file): file.saveError != nil
        case .diff(let diff): diff.saveError != nil
        case .session, .browser: false
        }
    }

    @MainActor func save() async {
        switch self {
        case .file(let file): await file.save()
        case .diff(let diff): await diff.save()
        case .session, .browser: break
        }
    }

    @MainActor func deactivate() {
        switch self {
        case .file(let file): file.deactivate()
        case .diff(let diff): diff.autoSaveOnFocusLoss()
        case .session, .browser: break
        }
    }

    @MainActor func autoSaveOnFocusLoss() {
        switch self {
        case .file(let file): file.autoSaveOnFocusLoss()
        case .diff(let diff): diff.autoSaveOnFocusLoss()
        case .session, .browser: break
        }
    }

    @MainActor var isClosing: Bool {
        switch self {
        case .file(let file): file.autoSaveSuspendedForClose
        case .diff(let diff): diff.autoSaveSuspendedForClose
        case .session, .browser: false
        }
    }

    @MainActor func suspendAutoSaveForClose(_ suspended: Bool) {
        switch self {
        case .file(let file): file.autoSaveSuspendedForClose = suspended
        case .diff(let diff): diff.autoSaveSuspendedForClose = suspended
        case .session, .browser: break
        }
    }
}

@MainActor
final class PaneTab: nonisolated Identifiable {
    nonisolated let id = UUID()
    let content: PaneContent

    init(content: PaneContent) {
        self.content = content
    }

    var displayTitle: String { content.title }
}

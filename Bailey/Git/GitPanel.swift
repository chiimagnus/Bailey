import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Git panel

struct GitPanel: View {
    var settings: AppSettings = .shared
    private let themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme

    private var themeAccent: Color {
        Color(nsColor: Theme.terminal(dark: colorScheme == .dark).accentNSColor)
    }

    private func statusColor(_ slot: Int) -> Color {
        let theme = Theme.terminal(dark: colorScheme == .dark)
        return Color(nsColor: theme.paletteNSColor(slot) ?? theme.foregroundNSColor)
    }

    private enum EntryOperation: Equatable {
        case stage
        case unstage
        case discard
    }

    private enum OperationTrigger: Equatable {
        case branchMenu
        case moreMenu
        case primaryAction
        case commitMenu
        case syncButton
        case stageAll
        case unstageAll
        case discardAll
        case entry(path: String, operation: EntryOperation)
        case initializeRepository
    }

    let model: GitStatusModel
    let manager: WorkspaceWindowModel
    let project: Project?
    let sshHost: String?
    let openFile: (String) -> Void
    let openDiff: (_ entry: GitStatusModel.Entry, _ staged: Bool) -> Void
    let openCommitDiff: (
        _ commit: GitStatusModel.RecentCommit,
        _ file: GitStatusModel.RecentCommit.FileChange
    ) -> Void

    private var commitMessage: String { model.commitMessage }
    private var commitMessageBinding: Binding<String> {
        Binding(get: { model.commitMessage }, set: { model.commitMessage = $0 })
    }
    @FocusState private var isCommitFieldFocused: Bool
    @State private var gitDialog: GitDialog?
    @State private var dialogActionAfterDismissal: (@MainActor () -> Void)?
    @State private var gitNotice: GitNotice?
    @State private var remoteDiscardPreparation: Task<Void, Never>?
    @State private var mergeCollapsed = false
    @State private var stagedCollapsed = false
    @State private var changesCollapsed = false
    @State private var historyCollapsed = false
    @State private var scrollFocus = GitScrollFocus()
    @State private var changesContentHeight: CGFloat?
    @State private var changesViewportFraction: CGFloat?
    @GestureState private var graphResizeTranslation: CGFloat?
    @State private var remoteURLs: [String: String] = [:]
    private var remoteLookupID: String {
        [model.currentScope, model.repoRoot, model.remotes.joined(separator: ","),
         String(model.canUseCurrentReferences)].joined(separator: "\u{0}")
    }
    private var expandedCommitIDsBinding: Binding<Set<String>> {
        Binding(
            get: { model.expandedCommitIDs },
            set: {
                guard hasCurrentPanelTarget else { return }
                model.expandedCommitIDs = $0
            }
        )
    }
    @State private var filterText = ""
    @State private var showFilter = false
    @State private var keyboardOwner = TreeKeyboardOwner()
    @State private var graphKeyboardOwner = TreeKeyboardOwner()
    @State private var lastKeyboardRegion: GitScrollFocus.Region = .changes
    @State private var keyboardFocused = false
    private var selectedChange: ChangeSelection? {
        get { model.changeCursor }
        nonmutating set { model.changeCursor = newValue }
    }
    @State private var contextChange: ChangeSelection?
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var operationExpanded = false
    @State private var operationTrigger: OperationTrigger?
    @Environment(\.panelFontScale) private var panelFontScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct GitNotice {
        let title: String
        let message: String
    }

    private var showGitNotice: Binding<Bool> {
        Binding(get: { gitNotice != nil }, set: { if !$0 { gitNotice = nil } })
    }

    private var preparingDiscard: Bool { remoteDiscardPreparation != nil }

    private var canPresentGitDialog: Bool {
        gitDialog == nil && gitNotice == nil && dialogActionAfterDismissal == nil && !preparingDiscard
    }

    private func presentGitDialog<Content: View>(
        @ViewBuilder _ content: @escaping (@escaping GitDialog.Finish) -> Content
    ) {
        guard canPresentGitDialog else { return }
        gitDialog = GitDialog(content: content)
    }

    private func presentGitForm<Content: View>(
        _ view: @escaping (@escaping GitDialog.Finish, @escaping @MainActor () -> Void) -> Content,
        submit: @escaping @MainActor () -> Void
    ) {
        presentGitDialog { finish in view(finish, submit) }
    }

    private func presentGitDestructive(
        title: String, message: String, actionTitle: String, submit: @escaping @MainActor () -> Void
    ) {
        presentGitDialog { finish in
            ConfirmationCard(title: title, message: message, confirmTitle: actionTitle,
                             cancel: { finish({}) }, confirm: { finish(submit) })
        }
    }

    private typealias ChangeSelection = GitStatusModel.ChangeSelection

    private typealias VisibleChange = GitStatusModel.ChangeItem

    private var changesDisplay: GitStatusModel.ChangeDisplay {
        var closed = Set<GitStatusModel.ChangeSection>()
        if mergeCollapsed { closed.insert(.merge) }
        if stagedCollapsed { closed.insert(.staged) }
        if changesCollapsed { closed.insert(.unstaged) }
        return model.displayChanges(filter: filterText, mode: settings.gitViewMode, closed: closed)
    }

    private var isGitActive: Bool {
        guard let project, manager.selectedProject === project,
              let group = project.dock.group(containing: .git) else { return false }
        return project.dock.activeGroupID == group.id && group.selected == .git
    }

    private func selection(for row: VisibleChange) -> ChangeSelection {
        ChangeSelection(scope: model.currentScope, repository: model.repoRoot,
                        section: row.kind.rawValue, path: row.row.path)
    }

    private var hasCurrentPanelTarget: Bool {
        guard let project, manager.selectedProject === project else { return false }
        return model.matchesPanelTarget(project.panelContext.identity)
    }

    private var displayedDiff: DiffTab? {
        guard let project, case .diff(let diff)? = project.selectedTab?.content,
              diff.workspaceIdentity == project.workspaceIdentity else { return nil }
        return diff
    }

    var body: some View {
        let _ = themeChanges.revision
        VStack(spacing: 0) {
            header.disabled(!hasCurrentPanelTarget)
            operationFailureBanner.disabled(!hasCurrentPanelTarget)

            if !hasCurrentPanelTarget {
                // Never display another project's tree while its Git root is
                // still resolving. Keep the retry actionable after failures.
                if let statusError = model.statusError {
                    statusFailure(statusError)
                } else {
                    placeholder(icon: "arrow.clockwise", text: String(localized: "Finding repository…", table: "Sidebar"))
                }
            } else {
                Group {
                    if !model.isRepo {
                        if let statusError = model.statusError {
                            statusFailure(statusError)
                        } else if model.isResolvingInitialStatus || model.needsCoreVerification {
                            placeholder(icon: "arrow.clockwise", text: String(localized: "Finding repository…", table: "Sidebar"))
                        } else {
                            notRepository
                        }
                    } else {
                        if let statusError = model.statusError {
                            statusWarning(statusError)
                        } else if let detailError = model.detailError {
                            statusWarning(detailError, isDetail: true)
                        }
                        trackingBar
                        repositoryOperationBanner
                        commitBox
                        filterBar
                        changeList
                    }
                }
                .disabled(!hasCurrentPanelTarget)
            }
        }
        .sheet(item: $gitDialog, onDismiss: {
            let action = dialogActionAfterDismissal
            dialogActionAfterDismissal = nil
            action?()
        }) { dialog in
            dialog.content { action in
                guard gitDialog?.id == dialog.id else { return }
                dialogActionAfterDismissal = action
                gitDialog = nil
            }
            .systemPresentationTypography()
            .tint(Color.accentColor)
        }
        .alert(gitNotice?.title ?? "", isPresented: showGitNotice, presenting: gitNotice) { _ in
            Button(String(localized: "OK", table: "Sidebar"), role: .cancel) {}
        } message: { notice in
            Text(verbatim: notice.message)
        }
        .onChange(of: model.rootPath) {
            // A dialog must never carry a target across working directories.
            clearGitPresentation()
        }
        .onChange(of: model.repositoryIdentity) {
            resetRepositoryDrafts()
        }
        .onChange(of: model.currentScope) {
            clearGitPresentation()
        }
        .onChange(of: manager.selectedProject?.id) {
            clearGitPresentation()
        }
        .onDisappear(perform: clearGitPresentation)
        .onChange(of: model.isBusy) {
            if !model.isBusy { operationTrigger = nil }
        }
        .task(id: remoteLookupID) {
            remoteURLs = [:]
            remoteURLs = await model.remoteURLs()
        }
        .tint(themeAccent)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 6) {
            if model.isRepo {
                branchMenu.disabled(!model.canUseCurrentStatus)
            } else {
                Image(systemName: "arrow.triangle.branch")
                    .panelFont(size: 11, weight: .medium)
                    .foregroundStyle(themeAccent)
                PanelHeader(title: String(localized: "Git Manager", table: "Sidebar"), subtitle: model.rootPath)
            }
            // User operations surface progress in their initiating control.
            // Keep repository discovery here because it has no trigger button.
            if model.isResolvingInitialStatus || model.needsCoreVerification {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
                    .frame(width: 12, height: 12)
                    .accessibilityLabel(String(localized: "Refreshing Git status", table: "Sidebar"))
            }
            if preparingDiscard {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "Verifying remote files", table: "Sidebar"))
            }
            if model.isRepo {
                headerButton(
                    "line.3.horizontal.decrease",
                    help: String(localized: "Filter Changed Files", table: "Sidebar"),
                    disabled: false
                ) {
                    showFilter.toggle()
                    if !showFilter { filterText = "" }
                }
                headerButton(
                    "arrow.clockwise",
                    help: String(localized: "Refresh Git Status", table: "Sidebar"),
                    disabled: model.isBusy || model.isResolvingInitialStatus
                ) {
                    model.refresh()
                }
                moreMenu
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var branchMenu: some View {
        Menu {
            if !model.branches.isEmpty {
                ForEach(model.branches, id: \.self) { branch in
                    let expectedOID = model.refsByName["refs/heads/" + branch]?.oid
                    Button {
                        switchBranchSafely(to: branch, expectedOID: expectedOID)
                    } label: {
                        if branch == model.branch {
                            Label(branch, systemImage: "checkmark")
                        } else {
                            Text(branch)
                        }
                    }
                    .disabled(branch == model.branch || model.isBusy)
                }
                Divider()
            }
            Button(String(localized: "Create New Branch…", table: "Sidebar")) {
                presentCreateBranchDialog()
            }
            .disabled(model.isBusy)
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    Image(systemName: "arrow.triangle.branch")
                        .panelFont(size: 11, weight: .medium)
                        .foregroundStyle(themeAccent)
                        .opacity(operationIsLoading(.branchMenu) ? 0 : 1)
                    if operationIsLoading(.branchMenu) {
                        operationProgressView()
                    }
                }
                PanelHeader(
                    title: model.branch ?? String(localized: "Detached HEAD", table: "Sidebar"),
                    subtitle: model.rootPath
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(model.canUseCurrentReferences ? .link : .default)
        .tooltip(String(localized: "Switch or Create Branch", table: "Sidebar"))
        .disabled(!model.canUseCurrentReferences)
        .accessibilityLabel(
            String(localized: "Current branch, \(model.branch ?? String(localized: "detached HEAD", table: "Sidebar"))", table: "Sidebar")
        )
    }

    private var moreMenu: some View {
        Menu {
            Button(String(localized: "Fetch", table: "Sidebar")) {
                performOperation(.moreMenu, model.fetch)
            }
                .disabled(model.isBusy || !model.canUseCurrentReferences || model.remotes.isEmpty)
            Button(String(localized: "Pull (Fast-forward Only)", table: "Sidebar")) { performOperation(.moreMenu, model.pull) }
                .disabled(model.isBusy || !model.canUseCurrentReferences || !model.hasUpstream)
            if model.hasUpstream {
                Button(String(localized: "Push", table: "Sidebar")) { performOperation(.moreMenu, model.push) }
                    .disabled(model.isBusy || !model.canUseCurrentReferences)
            } else if model.remotes.count > 1 {
                Menu(String(localized: "Publish Branch to", table: "Sidebar")) {
                    ForEach(model.remotes, id: \.self) { remote in
                        Button(remote) {
                            performOperation(.moreMenu) { model.publish(to: remote) }
                        }
                    }
                }
                .disabled(model.isBusy || !model.canUseCurrentReferences || model.branch == "detached HEAD")
            } else {
                Button(String(localized: "Publish Branch", table: "Sidebar")) { performOperation(.moreMenu, model.push) }
                    .disabled(model.isBusy || !model.canUseCurrentReferences
                    || model.remotes.isEmpty || model.branch == "detached HEAD")
            }
            Button(String(localized: "Sync Changes", table: "Sidebar")) { performOperation(.moreMenu, model.syncChanges) }
                .disabled(
                    model.isBusy || !model.canUseCurrentReferences || model.remotes.isEmpty
                        || (!model.hasUpstream && model.remotes.count != 1)
                        || model.branch == "detached HEAD"
                )
            Divider()
            ForEach(uncommittedMenuActions) { action in
                Button(action.title, action: action.perform).disabled(action.disabled)
            }
            if let latest = model.stashes.first {
                Button(String(localized: "Pop Latest Stash…", table: "Git")) {
                    presentStashDialog(latest, action: .pop)
                }.disabled(model.isBusy || !model.canUseCurrentStashes)
            }
            if !model.remotes.isEmpty || remoteName == nil { Divider() }
            if !model.remotes.isEmpty {
                Menu(String(localized: "Open Remote in Browser", table: "Git")) {
                    ForEach(model.remotes, id: \.self) { remote in
                        let link = remoteURLs[remote].flatMap {
                            GitHostedRemoteURL(remoteURL: $0,
                                               hostProviders: settings.gitHostProviders)
                        }
                        Button(link.map { "\($0.provider.title) · \(remote)" } ?? remote) {
                            model.openInBrowser(remote: remote, expectedURL: remoteURLs[remote],
                                                hostProviders: settings.gitHostProviders)
                        }
                    }
                }
            }
            // Finder can only show a path on this Mac.
            if remoteName == nil {
                Button(String(localized: "Reveal Repository in Finder", table: "Sidebar")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.repoRoot)])
                }
            }
        } label: {
            ZStack {
                Image(systemName: "ellipsis")
                    .panelFont(size: 10, weight: .medium)
                    .foregroundStyle(.secondary)
                    .opacity(operationIsLoading(.moreMenu) ? 0 : 1)
                if operationIsLoading(.moreMenu) {
                    operationProgressView()
                }
            }
            .frame(width: 18, height: 18)
            .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .pointerStyle(model.canUseCurrentStatus ? .link : .default)
        .tooltip(String(localized: "More Actions…", table: "Sidebar"))
        .disabled(!model.canUseCurrentStatus)
        .accessibilityLabel(String(localized: "More Git Actions", table: "Sidebar"))
        .accessibilityIdentifier("bailey.git.more-actions")
    }

    private func headerButton(
        _ systemImage: String, help: String, disabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .panelFont(size: 10, weight: .medium)
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .pointerStyle(disabled ? .default : .link)
        .opacity(disabled ? 0.4 : 1)
        .tooltip(help)
        .accessibilityLabel(help)
    }

    @ViewBuilder
    private var trackingBar: some View {
        if let branch = model.branch {
            HStack(spacing: 5) {
                Image(systemName: model.hasUpstream ? "arrow.triangle.2.circlepath" : "icloud.slash")
                    .panelFont(size: 9, weight: .medium)
                    .foregroundStyle(.secondary)
                Text(verbatim: model.upstream ?? (branch == "detached HEAD"
                    ? String(localized: "Detached HEAD", table: "Sidebar")
                    : String(localized: "Unpublished branch", table: "Sidebar")))
                    .panelFont(size: 9.5)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if model.behind > 0 {
                    badge(
                        "↓\(model.behind)",
                        label: String(localized: "\(model.behind) incoming commits", table: "Sidebar")
                    )
                }
                if model.ahead > 0 {
                    badge(
                        "↑\(model.ahead)",
                        label: String(localized: "\(model.ahead) outgoing commits", table: "Sidebar")
                    )
                }
            }
            .frame(height: 17)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Repository and operation state

    @ViewBuilder
    private var repositoryOperationBanner: some View {
        if let current = model.repositoryOperation {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.merge")
                    .panelFont(size: 10, weight: .semibold)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: current)
                        .panelFont(size: 10.5, weight: .medium)
                    Text(model.mergeEntries.isEmpty
                         ? String(localized: "Finish or abort from the terminal", table: "Sidebar")
                         : String(
                            localized: "Resolve and stage \(model.mergeEntries.count) conflicted files", table: "Sidebar",
                            comment: "Git merge guidance. The placeholder is the number of conflicted files."
                         ))
                        .panelFont(size: 9.5)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(statusColor(5))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(statusColor(5).opacity(0.08))
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 7)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var operationFailureBanner: some View {
        if let operation = model.operation,
           case .failed = operation.state {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .panelFont(size: 10)
                    Text(operation.statusLabel)
                        .panelFont(size: 10.5, weight: .medium)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if !operation.output.isEmpty {
                        Button {
                            operationExpanded.toggle()
                        } label: {
                            Image(systemName: "chevron.right")
                                .panelFont(size: 8, weight: .semibold)
                                .rotationEffect(.degrees(operationExpanded ? 90 : 0))
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .pointerStyle(.link)
                        .tooltip(
                            operationExpanded
                                ? String(localized: "Hide Git Output", table: "Sidebar")
                                : String(localized: "Show Git Output", table: "Sidebar")
                        )
                        .accessibilityLabel(
                            operationExpanded
                                ? String(localized: "Hide Git Output", table: "Sidebar")
                                : String(localized: "Show Git Output", table: "Sidebar")
                        )
                    }
                    Button {
                        operationExpanded = false
                        model.dismissOperation()
                    } label: {
                        Image(systemName: "xmark")
                            .panelFont(size: 8, weight: .semibold)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .tooltip(String(localized: "Dismiss", table: "Sidebar"))
                    .accessibilityLabel(String(localized: "Dismiss Git Error", table: "Sidebar"))
                }
                if operationExpanded, !operation.output.isEmpty {
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: operation.output)
                            .panelFont(size: 9, design: .monospaced)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
                    }
                    .frame(maxHeight: 96)
                    .accessibilityLabel(String(localized: "Git Output", table: "Sidebar"))
                }
            }
            .foregroundStyle(statusColor(1))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(statusColor(1).opacity(0.08))
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 7)
        }
    }

    private func switchBranchSafely(to name: String, expectedOID: String?) {
        guard let project, let expectedOID else { return }
        performOperation(.branchMenu) {
            manager.switchGitBranch(to: name, expectedOID: expectedOID,
                                    in: project, model: model)
        }
    }

    private func presentCreateBranchDialog() {
        presentBranchCreate(at: nil, initialCheckout: true)
    }

    func presentBranchCreate(
        at commit: GitStatusModel.RecentCommit?, initialName: String = "",
        initialCheckout: Bool
    ) {
        guard let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !model.isBusy else { return }
        let target = model.actionTarget()
        let detail = commit.map {
            String(localized: "Repository \(target.scope): \(target.repository)\nCommit \($0.shortHash): \($0.subject)", table: "Git")
        } ?? String(localized: "Enter a name for the new branch.", table: "Sidebar")
        let dialog = GitBranchDialog(kind: .create(checkout: initialCheckout),
            title: commit == nil ? String(localized: "Create New Branch", table: "Sidebar")
                : String(localized: "Create Branch at Commit", table: "Git"),
            detail: detail, initialName: initialName)
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: dialog.checkout)
        }
        presentGitForm(dialog.view) {
            guard isCurrent() else { return }
            let name = dialog.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let checkout = dialog.checkout
            let run: @MainActor () -> Void = {
                performOperation(.branchMenu) {
                    model.createBranch(named: name, at: commit?.hash,
                        checkout: checkout, replacing: nil, target: target,
                        prepare: {
                            if !checkout { return true }
                            return await manager.application.saveBeforeGitAction(repository: target.repository,
                                scope: target.scope, isCurrent: isCurrent)
                        }, isCurrentTarget: {
                            isCurrent() && (!checkout || manager.application.canRunGitAction(
                                repository: target.repository, scope: target.scope))
                        }) { success in
                        if success, checkout {
                            manager.application.reloadAfterGitAction(repository: target.repository, scope: target.scope)
                        }
                        if !success,
                           model.operation?.gitError?.localizedCaseInsensitiveContains("already exists") == true,
                           isCurrent() {
                            presentBranchReplacement(name: name, checkout: checkout,
                                commit: commit, target: target,
                                isCurrent: isCurrent)
                        }
                    }
                }
            }
            if model.refsByName["refs/heads/" + name] != nil {
                presentBranchReplacement(name: name, checkout: checkout,
                    commit: commit, target: target, isCurrent: isCurrent)
            } else {
                run()
            }
        }
    }

    private func presentBranchReplacement(
        name: String, checkout: Bool, commit: GitStatusModel.RecentCommit?,
        target: GitStatusModel.ActionTarget,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard isCurrent() else { return }
        Task { @MainActor in
            guard let oid = await model.referenceOID(named: "refs/heads/" + name, target: target),
                  isCurrent() else { return }
            presentGitDialog { finish in
                GitDialogForm(title: String(localized: "Branch already exists", table: "Git"), detail: name) {
                    EmptyView()
                } actions: {
                    ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
                    ConfirmationButton(String(localized: "Choose Another Name", table: "Git"),
                                       kind: .secondary) {
                        finish {
                            guard isCurrent() else { return }
                            presentBranchCreate(at: commit, initialName: name, initialCheckout: checkout)
                        }
                    }
                    ConfirmationButton(String(localized: "Replace Existing Branch", table: "Git"),
                                       kind: .destructive) {
                        finish {
                            guard isCurrent() else { return }
                            performOperation(.branchMenu) {
                                model.createBranch(named: name, at: commit?.hash,
                                    checkout: checkout, replacing: oid, target: target,
                                    prepare: {
                                        if !checkout { return true }
                                        return await manager.application.saveBeforeGitAction(repository: target.repository,
                                            scope: target.scope, isCurrent: isCurrent)
                                    }, isCurrentTarget: {
                                        isCurrent() && (!checkout || manager.application.canRunGitAction(
                                            repository: target.repository, scope: target.scope))
                                    }, completion: { success in
                                        if success, checkout {
                                            manager.application.reloadAfterGitAction(repository: target.repository, scope: target.scope)
                                        }
                                    })
                            }
                        }
                    }
                }
            }
        }
    }

    func presentTagCreate(
        at commit: GitStatusModel.RecentCommit, initialName: String = "",
        initialRemote: String? = nil
    ) {
        guard let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !model.isBusy else { return }
        let target = model.actionTarget()
        let dialog = GitTagDialog(kind: .create(remotes: model.remotes),
                                  initialName: initialName, initialRemote: initialRemote)
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: false)
                && model.recentCommits.contains(where: { $0.hash == commit.hash })
        }
        presentGitForm(dialog.view) {
            guard isCurrent() else { return }
            let name = dialog.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let remote = dialog.creationRemote
            let submit: @MainActor () -> Void = {
                performOperation(.branchMenu) {
                    model.createTag(named: name, at: commit.hash, replacing: nil, target: target) { success in
                        guard isCurrent() else { return }
                        if success {
                            pushCreatedTag(name: name, to: remote, commitOID: commit.hash,
                                           target: target, isCurrent: isCurrent)
                        } else if model.operation?.gitError?.localizedCaseInsensitiveContains("already exists") == true {
                            presentTagReplacement(name: name, remote: remote, commit: commit,
                                                  target: target, isCurrent: isCurrent)
                        }
                    }
                }
            }
            if model.refsByName["refs/tags/" + name] != nil {
                presentTagReplacement(name: name, remote: remote, commit: commit,
                                      target: target, isCurrent: isCurrent)
            } else {
                submit()
            }
        }
    }

    private func presentTagReplacement(
        name: String, remote: String?, commit: GitStatusModel.RecentCommit,
        target: GitStatusModel.ActionTarget,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard isCurrent() else { return }
        Task { @MainActor in
            guard let previous = await model.referenceOID(named: "refs/tags/" + name, target: target),
                  isCurrent() else { return }
            presentGitDialog { finish in
                GitDialogForm(title: String(localized: "Tag already exists", table: "Git"), detail: name) {
                    EmptyView()
                } actions: {
                    ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
                    ConfirmationButton(String(localized: "Choose Another Name", table: "Git"),
                                       kind: .secondary) {
                        finish {
                            guard isCurrent() else { return }
                            presentTagCreate(at: commit, initialName: name, initialRemote: remote)
                        }
                    }
                    ConfirmationButton(String(localized: "Replace Existing Tag", table: "Git"),
                                       kind: .destructive) {
                        finish {
                            guard isCurrent() else { return }
                            performOperation(.branchMenu) {
                                model.createTag(named: name, at: commit.hash,
                                                replacing: previous, target: target) { success in
                                    guard success else { return }
                                    pushCreatedTag(name: name, to: remote, commitOID: commit.hash,
                                                   target: target, isCurrent: isCurrent)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func pushCreatedTag(
        name: String, to remote: String?, commitOID: String, target: GitStatusModel.ActionTarget,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard let remote, isCurrent() else { return }
        performOperation(.branchMenu) {
            model.pushTag(name, to: [remote], target: target, selectedOID: commitOID)
        }
    }

    private func presentBranchAction(
        _ reference: GitStatusModel.RecentCommit.Reference,
        commit: GitStatusModel.RecentCommit,
        action: RecentCommitsView.BranchAction
    ) {
        guard reference.kind == .currentBranch || reference.kind == .localBranch,
              let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !model.isBusy,
              model.refsByName["refs/heads/" + reference.name]?.oid == commit.hash else { return }
        let target = model.actionTarget()
        let name = reference.name
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: false)
                && model.refsByName["refs/heads/" + name]?.oid == commit.hash
        }
        switch action {
        case .createWorktree:
            guard model.canCreateWorktree(for: name) else { return }
            let parent = (target.repository as NSString).deletingLastPathComponent
            let basename = (target.repository as NSString).lastPathComponent
            let suggested = (parent as NSString).appendingPathComponent(
                basename + "-" + name.replacingOccurrences(of: "/", with: "-")
            )
            presentGitDialog { finish in
                GitDialogValueForm(
                    title: String(localized: "Create Worktree…", table: "Git"), detail: name,
                    confirmTitle: String(localized: "Create Worktree", table: "Git"),
                    value: suggested, finish: finish
                ) { path in
                    GitDialogField(label: String(localized: "Absolute Worktree Directory", table: "Git"),
                                   text: path)
                } submit: { path in
                    guard isCurrent(), model.canCreateWorktree(for: name) else { return }
                    performOperation(.branchMenu) {
                        model.createWorktree(
                            for: name, at: path, expectedOID: commit.hash,
                            target: target, isCurrentTarget: isCurrent
                        )
                    }
                }
            }
        case .merge, .rebase:
            presentCommitDialog(commit, action: action == .merge ? .merge : .rebase,
                                selectedRefName: "refs/heads/" + name)
        case .rename:
            let dialog = GitBranchDialog(kind: .rename,
                title: String(localized: "Rename Branch…", table: "Git"),
                detail: name, initialName: name)
            presentGitForm(dialog.view) {
                guard isCurrent() else { return }
                performOperation(.branchMenu) {
                    model.renameBranch(from: name, to: dialog.name, target: target)
                }
            }
        case .delete:
            let remotes = model.trackingRemotes(for: name)
            let dialog = GitBranchDialog(kind: .delete(remotes: remotes),
                title: String(localized: "Delete Branch…", table: "Git"), detail: name)
            presentGitForm(dialog.view) {
                guard isCurrent() else { return }
                let remoteNames = dialog.deleteRemotes ? remotes : []
                let force = dialog.forceDelete
                performOperation(.branchMenu) {
                    model.deleteBranch(name, force: force, remoteNames: remoteNames, target: target) { success in
                        guard !success, !force, isCurrent(),
                              model.operation?.gitError?.localizedCaseInsensitiveContains("not fully merged") == true else { return }
                        presentGitDestructive(
                            title: String(localized: "Branch is not fully merged", table: "Git"),
                            message: name,
                            actionTitle: String(localized: "Yes, Force Delete Branch", table: "Git")
                        ) {
                            guard isCurrent() else { return }
                            performOperation(.branchMenu) {
                                model.deleteBranch(name, force: true, remoteNames: remoteNames, target: target)
                            }
                        }
                    }
                }
            }
        case .push:
            Task { @MainActor in
                let preferred = await model.preferredPushRemote(for: name)
                guard isCurrent() else { return }
                let dialog = GitBranchDialog(kind: .push(remotes: model.remotes, preferred: preferred),
                    title: String(localized: "Push Branch…", table: "Git"), detail: name)
                presentGitForm(dialog.view) {
                    guard isCurrent() else { return }
                    performOperation(.branchMenu) {
                        model.pushBranch(name, remotes: dialog.selectedRemotes,
                            setUpstream: dialog.setUpstream,
                            mode: dialog.pushMode, target: target)
                    }
                }
            }
        case .archive:
            presentArchiveDialog(reference: "refs/heads/" + name,
                                 objectOID: commit.hash, target: target,
                                 context: context, window: window, isCurrent: isCurrent)
        }
    }

    private func presentWorktreeAction(
        _ location: GitStatusModel.WorktreeLocation,
        action: RecentCommitsView.WorktreeAction
    ) {
        guard let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !model.isBusy,
              model.hasCurrentWorktrees, model.worktreeLocations.contains(location) else { return }
        let target = model.actionTarget()
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target) && model.worktreeLocations.contains(location)
        }
        guard isCurrent() else { return }
        switch action {
        case .open:
            guard !location.isPrunable else { return }
            if context.isRemote {
                guard target.scope.hasPrefix("ssh:") else { return }
                let host = String(target.scope.dropFirst(4))
                Task { @MainActor in
                    do {
                        try await manager.addSSHItem(
                            host: host, path: location.path, isCurrentTarget: isCurrent
                        )
                    } catch {
                        if isCurrent() { WorkspaceNativeDialogs.showError(error, in: window) }
                    }
                }
            } else {
                manager.addLocalFolders([URL(fileURLWithPath: location.path, isDirectory: true)])
            }
        case .revealInFinder:
            guard !context.isRemote, !location.isPrunable else { return }
            NSWorkspace.shared.activateFileViewerSelecting([
                URL(fileURLWithPath: location.path, isDirectory: true)
            ])
        case .remove:
            guard canPresentGitDialog, !location.isMain, !location.isLocked, !location.isPrunable else { return }
            guard !manager.application.isWorktreeInUse(path: location.path, scope: target.scope) else {
                gitNotice = GitNotice(
                    title: String(localized: "Worktree is in use", table: "Git"),
                    message: String(localized: "Close the Worktree's projects, editors and terminals before removing it.", table: "Git")
                )
                return
            }
            presentGitDestructive(
                title: String(localized: "Remove Worktree…", table: "Git"),
                message: [
                    location.path,
                    location.branch ?? String(localized: "Detached HEAD", table: "Git"),
                    String(localized: "Only clean Worktrees can be removed. The branch is preserved.", table: "Git")
                ].joined(separator: "\n"),
                actionTitle: String(localized: "Remove Worktree", table: "Git")
            ) {
                guard isCurrent() else { return }
                performOperation(.moreMenu) {
                    model.removeWorktree(location, target: target, isCurrentTarget: {
                        isCurrent() && !manager.application.isWorktreeInUse(
                            path: location.path, scope: target.scope
                        )
                    })
                }
            }
        }
    }

    func presentRemoteBranchAction(
        _ reference: GitStatusModel.RecentCommit.Reference,
        commit: GitStatusModel.RecentCommit,
        action: RecentCommitsView.RemoteAction
    ) {
        guard reference.kind == .remoteBranch,
              let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !model.isBusy,
              let selected = model.remoteBranch(named: reference.name),
              selected.oid == commit.hash else { return }
        let target = model.actionTarget()
        let referenceName = "refs/remotes/" + reference.name
        let stillSelected: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: false)
                && model.refsByName[referenceName]?.oid == selected.oid
                && model.remoteBranch(named: reference.name)?.remote == selected.remote
        }
        let saveBeforeChangingWorktree: @MainActor () async -> Bool = {
            await manager.application.saveBeforeGitAction(
                repository: target.repository, scope: target.scope, isCurrent: stillSelected
            )
        }
        let canMutateWorktree: @MainActor () -> Bool = {
            stillSelected() && manager.application.canRunGitAction(
                repository: target.repository, scope: target.scope
            )
        }
        let onFinish: @MainActor (Bool) -> Void = { _ in
            manager.application.reloadAfterGitAction(repository: target.repository, scope: target.scope)
        }

        switch action {
        case .checkout:
            presentRemoteCheckoutDialog(
                selected, localName: selected.branch,
                target: target, isCurrent: stillSelected,
                prepare: saveBeforeChangingWorktree,
                canMutate: canMutateWorktree, completion: onFinish
            )
        case .fetch:
            guard let destinationOID = model.refsByName["refs/heads/" + selected.branch]?.oid,
                  model.branch != selected.branch else { return }
            let dialog = GitBranchDialog(kind: .remoteFetch,
                title: String(localized: "Fetch into Local Branch…", table: "Git"),
                detail: reference.name)
            presentGitForm(dialog.view) {
                guard stillSelected() else { return }
                performOperation(.branchMenu) {
                    model.fetchIntoLocalBranch(
                        selected, force: dialog.forceFetch,
                        destinationOID: destinationOID, target: target
                    )
                }
            }
        case .merge:
            presentCommitDialog(commit, action: .merge, selectedRefName: referenceName)
        case .pull:
            let dialog = GitBranchDialog(kind: .remotePull,
                title: String(localized: "Pull into Current Branch…", table: "Git"),
                detail: reference.name)
            presentGitForm(dialog.view) {
                guard stillSelected() else { return }
                performOperation(.branchMenu) {
                    model.pullRemoteBranch(selected,
                        noFastForward: dialog.noFastForward,
                        squash: dialog.squash, target: target,
                        prepare: saveBeforeChangingWorktree,
                        isCurrentTarget: canMutateWorktree, completion: onFinish
                    )
                }
            }
        case .delete:
            presentGitDestructive(
                title: String(localized: "Delete Remote Branch…", table: "Git"),
                message: selected.remote + " / " + selected.branch,
                actionTitle: String(localized: "Yes, Delete", table: "Git")
            ) {
                guard stillSelected() else { return }
                performOperation(.branchMenu) {
                    model.deleteRemoteBranch(selected, target: target)
                }
            }
        case .archive:
            presentArchiveDialog(reference: referenceName, objectOID: selected.oid,
                                 target: target, context: context, window: window,
                                 isCurrent: stillSelected)
        }
    }

    private func presentRemoteCheckoutDialog(
        _ selected: GitStatusModel.RemoteBranchTarget, localName: String,
        target: GitStatusModel.ActionTarget,
        isCurrent: @escaping @MainActor () -> Bool,
        prepare: @escaping @MainActor () async -> Bool,
        canMutate: @escaping @MainActor () -> Bool,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard isCurrent(), !model.isBusy else { return }
        let dialog = GitBranchDialog(kind: .remoteCheckout,
            title: String(localized: "Checkout Remote Branch…", table: "Git"),
            detail: selected.remote + " / " + selected.branch,
            initialName: localName)
        presentGitForm(dialog.view) {
            guard isCurrent() else { return }
            let name = dialog.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let performCheckout: @MainActor (Bool) -> Void = { useExisting in
                performOperation(.branchMenu) {
                    model.checkoutRemoteBranch(selected, localName: name,
                        checkoutExistingAndPull: useExisting, target: target,
                        prepare: prepare, isCurrentTarget: canMutate,
                        completion: completion
                    )
                }
            }
            if model.refsByName["refs/heads/" + name] == nil {
                performCheckout(false)
                return
            }
            presentGitDialog { finish in
                GitDialogForm(title: String(localized: "Branch already exists", table: "Git"), detail: name) {
                    EmptyView()
                } actions: {
                    ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
                    ConfirmationButton(String(localized: "Checkout Existing Branch & Pull Changes", table: "Git"),
                                       kind: .secondary) {
                        finish {
                            guard isCurrent() else { return }
                            performCheckout(true)
                        }
                    }
                    ConfirmationButton(String(localized: "Choose Another Name", table: "Git"),
                                       kind: .confirm) {
                        finish {
                            guard isCurrent() else { return }
                            presentRemoteCheckoutDialog(
                                selected, localName: name, target: target,
                                isCurrent: isCurrent, prepare: prepare,
                                canMutate: canMutate, completion: completion
                            )
                        }
                    }
                }
            }
        }
    }

    func presentTagAction(
        _ reference: GitStatusModel.RecentCommit.Reference,
        commit: GitStatusModel.RecentCommit,
        action: RecentCommitsView.TagAction
    ) {
        guard reference.kind == .tag, let window = manager.attachedWindow,
              let project, manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity),
              (!model.isBusy || action == .details), let selected = model.refsByName["refs/tags/" + reference.name],
              reference.objectOID == selected.oid,
              model.recentCommits.contains(where: {
                  $0.hash == commit.hash && $0.references.contains(reference)
              })
        else { return }
        let name = reference.name
        let oid = selected.oid
        let target = model.actionTarget()
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: false)
                && model.refsByName["refs/tags/" + name]?.oid == oid
        }

        switch action {
        case .details:
            guard selected.objectType == "tag" else { return }
            Task { @MainActor in
                let details = await model.tagDetails(named: name, target: target)
                guard isCurrent() else { return }
                guard let details else {
                    let error = NSError(domain: "BaileyGitTag", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "Unable to read the selected annotated tag.", table: "Git")
                    ])
                    WorkspaceNativeDialogs.showError(error, in: window)
                    return
                }
                let verification: String
                switch details.verification {
                case .unsigned: verification = String(localized: "Unsigned", table: "Git")
                case .valid: verification = String(localized: "Signature Verified", table: "Git")
                case .unverified: verification = String(localized: "Signature Unverified", table: "Git")
                }
                let body = [
                    String(localized: "Tag Object", table: "Git") + ": " + details.objectOID,
                    String(localized: "Commit", table: "Git") + ": " + details.commitOID,
                    String(localized: "Tagger", table: "Git") + ": " + details.tagger,
                    String(localized: "Signature", table: "Git") + ": " + verification,
                    "", details.message
                ].joined(separator: "\n")
                presentGitDialog { finish in
                    GitDialogForm(title: String(localized: "Tag Details", table: "Git"), detail: name) {
                        ScrollView {
                            Text(verbatim: body)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 190)
                    } actions: {
                        ConfirmationButton(String(localized: "Close", table: "Sidebar"), kind: .confirm) {
                            finish({})
                        }
                    }
                }
            }
        case .delete:
            let dialog = GitTagDialog(kind: .delete(remotes: model.remotes),
                title: String(localized: "Delete Tag…", table: "Git"), detail: name)
            presentGitForm(dialog.view) {
                guard isCurrent() else { return }
                performOperation(.branchMenu) {
                    model.deleteTag(name, fromRemote: dialog.selectedRemote, target: target)
                }
            }
        case .push:
            Task { @MainActor in
                let preferred = await model.preferredPushRemote(for: nil)
                guard isCurrent() else { return }
                let dialog = GitTagDialog(kind: .push(remotes: model.remotes, preferred: preferred),
                    title: String(localized: "Push Tag…", table: "Git"), detail: name)
                presentGitForm(dialog.view) {
                    guard isCurrent() else { return }
                    performOperation(.branchMenu) {
                        model.pushTag(name, to: dialog.selectedPushRemotes, target: target, selectedOID: oid)
                    }
                }
            }
        case .archive:
            presentArchiveDialog(reference: "refs/tags/" + name, objectOID: oid,
                target: target, context: context, window: window, isCurrent: isCurrent)
        }
    }

    private func handleHistoricalFile(
        _ commit: GitStatusModel.RecentCommit,
        file: GitStatusModel.RecentCommit.FileChange,
        action: RecentCommitsView.HistoricalFileAction
    ) {
        guard let project, let window = manager.attachedWindow,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity),
              model.historicalFiles(for: commit)?.contains(file) == true else { return }
        let target = model.actionTarget()
        let current: @MainActor () -> Bool = {
            manager.selectedProject === project && manager.attachedWindow === window
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.canBrowse(target)
        }
        switch action {
        case .viewRevision:
            guard file.status != "D", current() else { return }
            project.openHistoricalDiff(repoRoot: target.repository, path: file.path,
                source: .revision(hash: commit.hash), origPath: file.originalPath)
        case .compareWorktree:
            guard file.status != "D", current() else { return }
            project.openHistoricalDiff(repoRoot: target.repository, path: file.path,
                source: .revisionWorktree(hash: commit.hash), origPath: file.originalPath)
        case .workingFile(let action):
            guard file.status != "D" else { return }
            action.perform(root: target.repository, path: file.path, revision: commit.hash,
                           project: project, manager: manager, isCurrentTarget: current)
        case .resetFile:
            let currentForWrite: @MainActor () -> Bool = {
                current() && model.isCurrent(target)
            }
            guard file.status != "D", !model.isBusy, currentForWrite() else { return }
            Task { @MainActor in
                guard let state = await model.historicalFileState(file.path, target: target),
                      currentForWrite() else { return }
                presentGitDestructive(
                    title: String(localized: "Reset File to Revision", table: "Git"),
                    message: String(localized:
                        "The selected revision will replace this file in both the Git index and working directory. Any local changes to this file will be lost.", table: "Git")
                        + "\n\n" + file.path + "\n" + commit.hash,
                    actionTitle: String(localized: "Yes, Reset File", table: "Git")
                ) {
                    guard currentForWrite() else { return }
                    performOperation(.commitMenu) {
                        model.resetHistoricalFile(file.path, at: commit, target: target,
                            expectedFileState: state,
                            prepare: {
                                await manager.application.saveBeforeGitAction(repository: target.repository,
                                    scope: target.scope, isCurrent: currentForWrite)
                            }, isCurrentTarget: {
                                currentForWrite() && manager.application.canRunGitAction(repository: target.repository,
                                    scope: target.scope)
                            }, completion: { success in
                                if success {
                                    manager.application.reloadAfterGitAction(repository: target.repository,
                                        scope: target.scope)
                                }
                            })
                    }
                }
            }
        }
    }

    private func presentArchiveDialog(
        reference: String, objectOID: String, target: GitStatusModel.ActionTarget,
        context: PanelContext, window: NSWindow,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        guard isCurrent(), model.refsByName[reference]?.oid == objectOID else { return }
        let panel = NSSavePanel()
        panel.prompt = String(localized: "Create Archive", table: "Git")
        panel.message = reference
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = reference.replacingOccurrences(of: "/", with: "-") + ".zip"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, isCurrent(),
                  model.refsByName[reference]?.oid == objectOID,
                  let destination = panel.url,
                  project?.matchesPanelTarget(context.identity) == true else { return }
            Task { @MainActor in
                await model.createArchive(reference: reference, objectOID: objectOID,
                    destination: destination, target: target)
            }
        }
    }

    func presentCommitDialog(
        _ commit: GitStatusModel.RecentCommit, action: GitStatusModel.CommitAction,
        selectedRefName: String? = nil
    ) {
        guard !model.isBusy, model.repositoryOperation == nil,
              let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity) else { return }
        let targets = action == .drop
            ? model.historyRewriteTargets(selected: [commit.hash], kind: .drop)
            : model.availableWorktreeTargets()
        guard !targets.isEmpty else { return }
        let target = model.actionTarget()
        let isCurrent: @MainActor (GitStatusModel.WorktreeTarget) -> Bool = { chosen in
            manager.attachedWindow === window && manager.selectedProject === project
                && context.scope == target.scope
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: chosen.worktree == nil)
                && (selectedRefName.map { model.refsByName[$0]?.oid == commit.hash } ?? true)
                && (action == .drop
                    ? model.historyRewriteTargets(selected: [commit.hash], kind: .drop)
                        .contains(chosen)
                    : model.availableWorktreeTargets().contains(chosen))
        }
        let execute: @MainActor (GitCommitDialog?) -> Void = { dialog in
            let chosen = dialog?.worktree.selected ?? .current
            guard targets.contains(chosen), isCurrent(chosen) else { return }
            let repository = chosen.worktree?.path ?? target.repository
            let isStillCurrent: @MainActor () -> Bool = { isCurrent(chosen) }
            let resetMode = dialog?.resetMode ?? .mixed
            let changesWorktree = action != .reset || resetMode == .hard
            var interactiveLaunch: (@MainActor () throws -> Void)?
            if action == .rebase, dialog?.interactive == true {
                interactiveLaunch = {
                    _ = try project.newInteractiveGitSession(
                        repository: repository, arguments: ["rebase", "--interactive", commit.hash], context: context
                    )
                }
            }
            performOperation(.commitMenu) {
                model.actOnCommit(
                    commit, action: action, target: target,
                    parent: dialog?.parent ?? 1,
                    recordOrigin: dialog?.recordOrigin == true,
                    noCommit: dialog?.noCommit == true,
                    noFastForward: dialog?.noFastForward == true,
                    squash: dialog?.squash == true,
                    resetMode: resetMode,
                    ignoreDate: dialog?.ignoreDate ?? true,
                    interactiveLaunch: interactiveLaunch,
                    selectedRef: selectedRefName.map { ($0, commit.hash) },
                    worktreeTarget: chosen,
                    prepare: {
                        if !changesWorktree { return true }
                        return await manager.application.saveBeforeGitAction(
                            repository: repository, scope: target.scope, isCurrent: isStillCurrent
                        )
                    }, isCurrentTarget: {
                        isStillCurrent() && (!changesWorktree
                            || manager.application.canRunGitAction(repository: repository, scope: target.scope))
                    },
                    completion: { _ in
                        manager.application.reloadAfterGitAction(repository: repository, scope: target.scope)
                    }
                )
            }
        }
        if action == .checkout, targets == [.current] {
            execute(nil)
            return
        }
        let dialog = GitCommitDialog(action: action, commit: commit, target: target, worktrees: targets)
        presentGitForm(dialog.view) {
            execute(dialog)
        }
    }

    func presentCommitBatchDialog(
        _ hashes: [String], action: GitStatusModel.CommitBatchAction
    ) {
        guard hashes.count >= 2, !model.isBusy, model.repositoryOperation == nil,
              let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity) else { return }
        let target = model.actionTarget()
        let commits = model.recentCommits.filter {
            $0.stash == nil && $0.worktree == nil && hashes.contains($0.hash)
        }
        guard commits.count == hashes.count,
              commits.allSatisfy({ $0.parentHashes.count <= 1 }) else { return }
        let targets = action == .drop
            ? model.historyRewriteTargets(selected: hashes, kind: .drop)
            : model.availableWorktreeTargets()
        guard !targets.isEmpty else { return }
        let isCurrent: @MainActor (GitStatusModel.WorktreeTarget) -> Bool = { chosen in
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: chosen.worktree == nil)
                && (action == .drop
                    ? model.historyRewriteTargets(selected: hashes, kind: .drop).contains(chosen)
                    : model.availableWorktreeTargets().contains(chosen))
        }
        let dialog = GitBatchCommitDialog(
            action: action, commits: commits, target: target, worktrees: targets
        )
        presentGitForm(dialog.view) {
            let chosen = dialog.worktree.selected
            guard targets.contains(chosen), isCurrent(chosen) else { return }
            let repository = chosen.worktree?.path ?? target.repository
            let isStillCurrent: @MainActor () -> Bool = { isCurrent(chosen) }
            performOperation(.commitMenu) {
                model.actOnCommits(
                    hashes, action: action, target: target,
                    recordOrigin: dialog.recordOrigin,
                    noCommit: dialog.noCommit,
                    worktreeTarget: chosen,
                    prepare: {
                        await manager.application.saveBeforeGitAction(
                            repository: repository, scope: target.scope, isCurrent: isStillCurrent
                        )
                    }, isCurrentTarget: {
                        isStillCurrent() && manager.application.canRunGitAction(
                            repository: repository, scope: target.scope
                        )
                    }, completion: { _ in
                        manager.application.reloadAfterGitAction(
                            repository: repository, scope: target.scope
                        )
                    }
                )
            }
        }
    }

    func presentSquashDialog(_ hashes: [String]) {
        guard hashes.count >= 2, !model.isBusy, model.repositoryOperation == nil,
              let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity) else { return }
        let target = model.actionTarget()
        let targets = model.historyRewriteTargets(selected: hashes, kind: .squash)
        guard let firstTarget = targets.first else { return }
        let current = model.recentCommits.filter { $0.stash == nil && $0.worktree == nil }
        let parents = Dictionary(uniqueKeysWithValues: current.map { ($0.hash, $0.parentHashes) })
        guard let plan = GitStatusModel.squashPlan(
            selected: hashes, head: firstTarget.worktree?.headOID ?? model.headOID,
            parents: parents
        ), let oldest = current.first(where: { $0.hash == plan.oldest }) else { return }

        let isCurrent: @MainActor (GitStatusModel.WorktreeTarget) -> Bool = { chosen in
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: chosen.worktree == nil)
                && model.historyRewriteTargets(selected: hashes, kind: .squash)
                    .contains(chosen)
        }
        let dialog = GitSquashDialog(
            count: hashes.count, suggestedMessage: oldest.subject,
            target: target, worktrees: targets
        )
        presentGitForm(dialog.view) {
            let chosen = dialog.worktree.selected
            guard targets.contains(chosen),
                  isCurrent(chosen), !dialog.commitMessage.isEmpty else { return }
            let repository = chosen.worktree?.path ?? target.repository
            let isStillCurrent: @MainActor () -> Bool = { isCurrent(chosen) }
            performOperation(.commitMenu) {
                model.squashCommits(
                    hashes, message: dialog.commitMessage, target: target,
                    worktreeTarget: chosen,
                    prepare: {
                        await manager.application.saveBeforeGitAction(
                            repository: repository, scope: target.scope, isCurrent: isStillCurrent
                        )
                    }, isCurrentTarget: {
                        isStillCurrent() && manager.application.canRunGitAction(
                            repository: repository, scope: target.scope
                        )
                    }, completion: { _ in
                        manager.application.reloadAfterGitAction(
                            repository: repository, scope: target.scope
                        )
                    }
                )
            }
        }
    }

    // MARK: Commit box

    var commitShortcut: KeyboardShortcut? { settings.shortcut(for: .commit) }

    private var commitBox: some View {
        VStack(spacing: 6) {
            TextField(
                "",
                text: commitMessageBinding,
                prompt: Text("Commit message", tableName: "Sidebar").foregroundStyle(.tertiary),
                axis: .vertical
            )
                .textFieldStyle(.plain)
                .panelFont(size: 11.5)
                .lineLimit(1...4)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.05))
                )
                .focused($isCommitFieldFocused)
                .accessibilityIdentifier("bailey.git.commit.message")

            if !showSyncButton || model.canCommit {
                HStack(spacing: 4) {
                    actionButton(
                        icon: "checkmark",
                        title: commitButtonTitle,
                        enabled: model.canCommit,
                        isLoading: operationIsLoading(.primaryAction),
                        help: commitButtonHelp,
                        shortcut: model.canCommit ? settings.shortcutBinding(for: .commit) : nil,
                        action: performPrimaryAction
                    )
                    commitMenu
                }
            }

            if showSyncButton {
                actionButton(
                    icon: "arrow.triangle.2.circlepath",
                    title: syncButtonTitle,
                    enabled: !model.isBusy && model.canUseCurrentReferences,
                    isLoading: operationIsLoading(.syncButton),
                    help: String(localized: "Pull remote commits, then push local ones", table: "Sidebar"),
                    action: {
                        performOperation(.syncButton, model.syncChanges)
                    }
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private var commitMenu: some View {
        Menu {
            Button(model.defaultCommitTitle) {
                performCommit(includeAll: false, trigger: .commitMenu)
            }
                .keyboardShortcut(isCommitFieldFocused ? commitShortcut : nil)
                .disabled(!model.canCommit)
            if !model.stagedEntries.isEmpty {
                Button(String(localized: "Stage All & Commit", table: "Sidebar")) {
                    performCommit(includeAll: true, trigger: .commitMenu)
                }
                .disabled(!model.canCommit)
            }
            Divider()
            Button(String(localized: "Amend Last Commit", table: "Sidebar")) {
                performCommit(includeAll: false, amend: true, trigger: .commitMenu)
            }
                .disabled(!canAmend(includeAll: false))
            Button(String(localized: "Stage All & Amend", table: "Sidebar")) {
                performCommit(includeAll: true, amend: true, trigger: .commitMenu)
            }
                .disabled(!canAmend(includeAll: true))
        } label: {
            ZStack {
                Image(systemName: "chevron.down")
                    .panelFont(size: 8, weight: .semibold)
                    .foregroundStyle(.secondary)
                    .opacity(operationIsLoading(.commitMenu) ? 0 : 1)
                if operationIsLoading(.commitMenu) {
                    operationProgressView()
                }
            }
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(0.06))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .tooltip(String(localized: "Commit Options", table: "Sidebar"))
        .accessibilityLabel(String(localized: "Commit Options", table: "Sidebar"))
    }

    private func actionButton(
        icon: String, title: String, enabled: Bool, isLoading: Bool, help: String,
        shortcut: ShortcutBinding? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isLoading {
                    operationProgressView()
                } else {
                    Image(systemName: icon)
                        .panelFont(size: 10, weight: .semibold)
                }
                Text(title)
                    .panelFont(size: 11, weight: .medium)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(themeAccent.opacity(enabled || isLoading ? 0.85 : 0.3))
            )
            .foregroundStyle(.white)
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .pointerStyle(enabled ? .link : .default)
        .tooltip(help, shortcut: shortcut)
        .accessibilityLabel(
            isLoading ? String(localized: "\(title), in progress", table: "Sidebar") : title
        )
    }

    private var showSyncButton: Bool {
        model.totalChangeCount == 0 && (model.ahead > 0 || model.behind > 0)
    }

    private var syncButtonTitle: String {
        var title = String(localized: "Sync Changes", table: "Sidebar")
        if model.behind > 0 { title += " \(model.behind)↓" }
        if model.ahead > 0 { title += " \(model.ahead)↑" }
        return title
    }

    private var commitButtonTitle: String {
        guard !model.stagedEntries.isEmpty else {
            return model.defaultCommitTitle
        }
        return String(
            localized: "Commit \(model.stagedEntries.count) Staged Files", table: "Sidebar",
            comment: "Commit button title. The placeholder is the number of staged files."
        )
    }

    private var commitButtonHelp: String {
        if model.willStageForCommit {
            return String(localized: "Commit all changes", table: "Sidebar")
        }
        if !model.stagedEntries.isEmpty {
            return String(localized: "Commit staged changes", table: "Sidebar")
        }
        return model.defaultCommitTitle
    }

    private func canAmend(includeAll: Bool) -> Bool {
        let hasCommit = model.hasHead
        let hasEligibleChanges = !includeAll
            || !model.changedEntries.isEmpty
            || !model.stagedEntries.isEmpty
        return !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hasCommit
            && hasEligibleChanges
            && model.mergeEntries.isEmpty
            && model.canUseCurrentStatus
            && !model.isBusy
    }

    private func performPrimaryAction() {
        performCommit(includeAll: false, trigger: .primaryAction)
    }

    private func performCommit(
        includeAll: Bool,
        amend: Bool = false,
        trigger: OperationTrigger
    ) {
        guard amend ? canAmend(includeAll: includeAll) : model.canCommit
        else { return }
        let submittedMessage = commitMessage
        performOperation(trigger) {
            model.commit(message: submittedMessage, includeAll: includeAll, amend: amend)
        }
    }

    // MARK: Filter

    @ViewBuilder
    private var filterBar: some View {
        if showFilter {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .panelFont(size: 10)
                    .foregroundStyle(.tertiary)
                TextField(String(localized: "Filter changed files", table: "Sidebar"), text: $filterText)
                    .textFieldStyle(.plain)
                    .panelFont(size: 11)
                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .panelFont(size: 10)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .pointerStyle(.link)
                    .tooltip(String(localized: "Clear Filter", table: "Sidebar"))
                    .accessibilityLabel(String(localized: "Clear Git Filter", table: "Sidebar"))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.045))
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
    }

    // MARK: Change list

    private static let scrollEndPadding: CGFloat = 16

    // The default allocation favors Changes without wasting space on short lists.
    // An explicit resize overrides it until the handle is double-clicked or the panel is remounted.
    private var changeList: some View {
        let changes = changesDisplay
        let selected = model.selectedChanges
        let allowsBatchMutation = selected.count < 2 || (
            Set(selected.map(\.section)).count == 1
                && changes.selections.uniquelyContains(selected)
        )
        let graphCommits = model.graphCommits
        let showsGraph = model.hasHead || !graphCommits.isEmpty
        let graphExpanded = showsGraph && !historyCollapsed
        return GeometryReader { geometry in
            let reading = settings.gitSmartScroll ? scrollFocus.reading : nil
            let readingRegion = reading?.region
            let progress = reading?.progress ?? 0
            let available = max(0, geometry.size.height - PanelSectionHeader.viewportHeight(panelFontScale))
            let minimumChanges = min(available / 4, TreeRowStyle.rowHeight(panelFontScale) * 2)
            let minimumGraph = min(available - minimumChanges,
                                   RecentCommitsView.commitRowHeight(panelFontScale) * 2)
            let maximumChanges = available - minimumGraph
            let clamped: (CGFloat) -> CGFloat = {
                min(max($0, minimumChanges), maximumChanges)
            }
            let baseline = changesViewportFraction.map { clamped($0 * available) }
                ?? min(changesContentHeight ?? .infinity, available * 0.75, maximumChanges)
            // Freeze the split at the start of reading; a refresh of the
            // clipped list must not resize the viewport being read.
            let readingBaseline = reading.map {
                $0.region == .changes ? $0.initialViewportHeight : available - $0.initialViewportHeight
            }.map { min(max(0, $0), available) }
            let height = readingBaseline ?? graphResizeTranslation.map { clamped(baseline + $0) } ?? baseline
            let headerHeight = min(height, PanelSectionHeader.viewportHeight(panelFontScale))
            let changesVisible = readingRegion == .changes
                ? height + (available - height) * progress
                : readingRegion == .graph ? height - (height - headerHeight) * progress : height
            let graphVisible = max(0, available - changesVisible)
            let graphHidden = readingRegion == .changes && progress == 1
            let changesHidden = readingRegion == .graph && progress == 1
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    changesScroll(changes, allowsBatchMutation: allowsBatchMutation,
                                  width: geometry.size.width)
                        .frame(height: graphExpanded ? (readingRegion == .graph ? height : changesVisible) : nil)
                        .frame(maxHeight: graphExpanded ? nil : .infinity)
                        .frame(height: graphExpanded ? changesVisible : nil, alignment: .top)
                        .clipped()
                        .contentShape(Rectangle())
                        .opacity(changesHidden ? 0 : 1)
                        .accessibilityHidden(changesHidden)
                        .allowsHitTesting(!changesHidden)
                    if changesHidden {
                        PanelSectionHeader(
                            title: String(localized: "GIT CHANGES", table: "Git"),
                            count: model.totalChangeCount,
                            isCollapsed: Binding(get: { true }, set: { _ in restoreReadingSpace() }),
                            actions: [],
                            isViewportHeader: true
                        )
                        .padding(.horizontal, 6)
                    }
                }
                if showsGraph {
                    PanelSectionHeader(
                        title: String(localized: "GIT GRAPH", table: "Git"),
                        count: graphCommits.count,
                        isCollapsed: Binding(
                            get: { historyCollapsed || graphHidden },
                            set: { collapsed in
                                if scrollFocus.reading != nil {
                                    restoreReadingSpace()
                                } else {
                                    historyCollapsed = collapsed
                                }
                            }
                        ),
                        actions: [],
                        actionsDisabled: model.isBusy,
                        isViewportHeader: true
                    )
                    .padding(.horizontal, 6)
                    .overlay(alignment: .top) {
                        if graphExpanded, readingRegion == nil, available > 0 {
                            graphResizeHandle { translation in
                                changesViewportFraction = clamped(baseline + translation) / available
                            }
                        }
                    }
                    if graphExpanded {
                        graphScroll(graphCommits, width: geometry.size.width)
                            .frame(height: readingRegion == .changes ? available - height : graphVisible)
                            .frame(height: graphVisible, alignment: .top)
                            .clipped()
                            .contentShape(Rectangle())
                            .accessibilityHidden(graphHidden)
                            .allowsHitTesting(!graphHidden)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onHover { inside in
                withAnimation(inside ? nil : readingRestoreAnimation) {
                    scrollFocus.pointerInside(inside)
                }
            }
            .onChange(of: settings.gitSmartScroll) { _, enabled in
                if !enabled { scrollFocus.reset() }
            }
            .onChange(of: filterText) { scrollFocus.reset() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                if note.object as? NSWindow === manager.attachedWindow { scrollFocus.reset() }
            }
            .onChange(of: graphExpanded) { _, expanded in
                if !expanded { scrollFocus.reset() }
                if !expanded, lastKeyboardRegion == .graph {
                    lastKeyboardRegion = .changes
                    focusGitChanges()
                }
            }
        }
    }

    private var canExpandReadingRegion: Bool {
        settings.gitSmartScroll && hasCurrentPanelTarget && !historyCollapsed && graphResizeTranslation == nil
            && (model.hasHead || !model.graphCommits.isEmpty)
    }

    private var scrollThreshold: CGFloat { TreeRowStyle.rowHeight(panelFontScale) * 2 }

    private var readingRestoreAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.18)
    }

    private func restoreReadingSpace() {
        withAnimation(readingRestoreAnimation) { scrollFocus.reset() }
    }

    private func updateScrollPhase(_ region: GitScrollFocus.Region, _ phase: ScrollPhase,
                                   _ geometry: ScrollGeometry) {
        guard settings.gitSmartScroll else { return }
        let started = withAnimation(phase == .idle ? readingRestoreAnimation : nil) {
            scrollFocus.phase(region, phase, at: .init(geometry),
                              minimumTravel: scrollThreshold, canExpand: canExpandReadingRegion)
        }
        if started { focusReadingRegion(region) }
    }

    private func updateScrollGeometry(_ region: GitScrollFocus.Region,
                                      _ new: GitScrollFocus.Measurement) {
        guard settings.gitSmartScroll,
              scrollFocus.geometryChanged(region, to: new,
                                          minimumTravel: scrollThreshold,
                                          canExpand: canExpandReadingRegion) else { return }
        focusReadingRegion(region)
    }

    private func focusReadingRegion(_ region: GitScrollFocus.Region) {
        let peer = region == .changes ? graphKeyboardOwner : keyboardOwner
        if let window = peer.view?.window, peer.ownsKeyboard(in: window) {
            (region == .changes ? keyboardOwner : graphKeyboardOwner).focus()
        }
    }

    private func graphResizeHandle(resize: @escaping (CGFloat) -> Void) -> some View {
        Rectangle()
            .fill(Color(nsColor: Theme.divider))
            .frame(height: 1)
            .frame(height: 7)
            .contentShape(Rectangle())
            .pointerStyle(.rowResize)
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($graphResizeTranslation) { value, state, _ in
                    state = value.translation.height
                }
                .onEnded { resize($0.translation.height) })
            .onTapGesture(count: 2) { changesViewportFraction = nil }
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("bailey.git.graph.resize")
            .accessibilityLabel(String(localized: "Resize Git Graph", table: "Git"))
            .accessibilityAction(named: Text("Restore Automatic Height", tableName: "Git")) {
                changesViewportFraction = nil
            }
            .accessibilityAdjustableAction { direction in
                let step = TreeRowStyle.rowHeight(panelFontScale) * 2
                switch direction {
                case .increment: resize(-step)
                case .decrement: resize(step)
                @unknown default: break
                }
            }
            .offset(y: -3)
    }

    // Only text scrolls horizontally. Section controls and row actions remain
    // anchored to the visible sidebar, even for exceptionally long paths.
    private func changesScroll(
        _ changes: GitStatusModel.ChangeDisplay, allowsBatchMutation: Bool,
        width: CGFloat
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if model.totalChangeCount == 0 {
                        cleanState
                    } else if changes.filteredCount == 0 {
                        inlinePlaceholder(
                            icon: "line.3.horizontal.decrease",
                            text: String(localized: "No changed files match “\(filterText)”", table: "Sidebar")
                        )
                    }
                    if changes.mergeCount > 0 {
                        PanelSectionHeader(
                            title: String(localized: "MERGE CHANGES", table: "Sidebar"),
                            count: changes.mergeCount,
                            isCollapsed: $mergeCollapsed,
                            actions: [],
                            actionsDisabled: model.isBusy,
                            menuActions: uncommittedMenuActions
                        )
                        if !mergeCollapsed {
                            changedFileRows(changes.mergeRows,
                                            allowsBatchMutation: allowsBatchMutation)
                        }
                    }
                    if changes.stagedCount > 0 {
                        PanelSectionHeader(
                            title: String(localized: "STAGED CHANGES", table: "Sidebar"),
                            count: changes.stagedCount,
                            isCollapsed: $stagedCollapsed,
                            actions: filterText.isEmpty ? [
                                .init(
                                    systemImage: "minus",
                                    help: String(localized: "Unstage All Changes", table: "Sidebar"),
                                    isLoading: operationIsLoading(.unstageAll)
                                ) {
                                    performOperation(.unstageAll, model.unstageAll)
                                }
                            ] : [],
                            actionsDisabled: model.isBusy,
                            menuActions: uncommittedMenuActions
                        )
                        if !stagedCollapsed {
                            changedFileRows(changes.stagedRows,
                                            allowsBatchMutation: allowsBatchMutation)
                        }
                    }
                    if changes.changedCount > 0 {
                        PanelSectionHeader(
                            title: String(localized: "CHANGES", table: "Sidebar"),
                            count: changes.changedCount,
                            isCollapsed: $changesCollapsed,
                            actions: filterText.isEmpty ? changeHeaderActions : [],
                            actionsDisabled: model.isBusy,
                            menuActions: uncommittedMenuActions
                        )
                        if !changesCollapsed {
                            changedFileRows(changes.changedRows,
                                            allowsBatchMutation: allowsBatchMutation)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, Self.scrollEndPadding)
                .frame(width: width, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                    changesContentHeight = $0
                }
            }
            .accessibilityIdentifier("bailey.git.changes.scroll")
            .onScrollPhaseChange { _, phase, context in
                updateScrollPhase(.changes, phase, context.geometry)
            }
            .onScrollGeometryChange(for: GitScrollFocus.Measurement.self, of: GitScrollFocus.Measurement.init) { _, new in
                updateScrollGeometry(.changes, new)
            }
            .background {
                TreeKeyboardHost(owner: keyboardOwner, onKeyDown: { event in
                                     let handled = handleGitChangeKey(event)
                                     if handled, scrollFocus.reading?.region == .changes,
                                        let selectedChange,
                                        let index = changesDisplay.selections.position(of: selectedChange) {
                                         proxy.scrollTo(changesDisplay.navigation[index].row.id)
                                     }
                                     return handled
                                 },
                                 onFocusChanged: { focused in
                                     keyboardFocused = focused
                                     if focused {
                                         if scrollFocus.reading?.region == .graph { scrollFocus.reset() }
                                         lastKeyboardRegion = .changes
                                         if let tree = keyboardOwner.view, let project {
                                             manager.registerTreeResponder(tree, for: .git, in: project)
                                         }
                                     }
                                 },
                                 onAttachedToWindow: focusGitChanges,
                                 onEditCommand: { action in
                                     switch action {
                                     case .selectAll:
                                         model.selectAllChanges(visible: changes.selections)
                                     case .deselectAll:
                                         model.clearChangeSelection()
                                     default: break
                                     }
                                 },
                                 canEditCommand: { action in
                                     guard isGitActive && hasCurrentPanelTarget else { return false }
                                     switch action {
                                     case .selectAll: return !changes.navigation.isEmpty
                                     case .deselectAll: return !model.selectedChanges.isEmpty
                                     default: return false
                                     }
                                 })
                    .focusedValue(\.baileyPathActions, focusedChangePathActions)
                    .focusedValue(\.baileyShortcutKeyboardOwner, keyboardFocused && isGitActive ? keyboardOwner : nil)
            }
            .onAppear {
                focusGitChanges()
                revealActiveChange()
            }
            .onChange(of: project?.dock.activeGroup?.selected) { _, _ in
                revealActiveChange()
            }
            .onChange(of: isGitActive) { _, active in
                if active {
                    focusGitChanges()
                    revealActiveChange()
                }
            }
            .onChange(of: hasCurrentPanelTarget) { _, current in
                if current {
                    focusGitChanges()
                    revealActiveChange()
                }
            }
            .onChange(of: model.repositoryIdentity) { _, _ in
                selectedChange = nil
                model.clearChangeSelection()
                contextChange = nil
                if isGitActive { focusGitChanges() }
            }
            .onChange(of: model.currentScope) { _, _ in
                selectedChange = nil
                model.clearChangeSelection()
                contextChange = nil
                lastKeyboardRegion = .changes
                if isGitActive { focusGitChanges() }
            }
            .onChange(of: changes.revision) { _, _ in
                model.reconcileChangeSelection(visible: changes.selections)
                // Data refresh reconciles navigation without requesting native focus.
                if selectedChange == nil, keyboardFocused {
                    selectedChange = changes.selections.first
                }
                if let contextChange, !changes.selections.contains(contextChange) {
                    self.contextChange = nil
                }
                if !isGitActive { revealActiveChange() }
            }
            .onChange(of: selectedChange) { _, key in
                if keyboardFocused, scrollFocus.reading?.region != .changes,
                   let key, let index = changes.selections.position(of: key) {
                    proxy.scrollTo(changes.navigation[index].row.id)
                }
            }
            .onChange(of: keyboardFocused) { _, focused in
                if focused, scrollFocus.reading?.region != .changes,
                   let selectedChange, let index = changes.selections.position(of: selectedChange) {
                    proxy.scrollTo(changes.navigation[index].row.id)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
                notification in
                if (notification.object as? NSWindow) === keyboardOwner.view?.window {
                    focusGitChanges()
                }
            }
        }
    }

    private func graphScroll(_ graphCommits: [GitStatusModel.RecentCommit], width: CGFloat) -> some View {
        let graphTarget = model.actionTarget()
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                if graphCommits.isEmpty {
                    if model.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    } else {
                        Text(String(localized: "Unable to read Git history.", table: "Git"))
                            .panelFont(size: 11)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    }
                } else {
                    RecentCommitsView(
                        commits: graphCommits,
                        remotes: model.remotes,
                        remoteURLs: remoteURLs,
                        knownRemotesByCommit: model.knownRemotesByCommit,
                        hostProviders: settings.gitHostProviders,
                        hostedBranch: { reference, oid in
                            guard hasCurrentPanelTarget, model.canBrowse(graphTarget) else { return nil }
                            return model.hostedBranch(reference, oid: oid)
                        },
                        openHosted: { remote, object, url in
                            guard hasCurrentPanelTarget, model.canBrowse(graphTarget) else { return }
                            model.openInBrowser(remote: remote, object: object, expectedURL: url,
                                                hostProviders: settings.gitHostProviders)
                        },
                        historicalFilesByOID: model.historicalFilesByOID,
                        stashFilesByOID: model.stashFilesByOID,
                        repoRoot: model.repoRoot,
                        selectionScope: model.currentScope,
                        displayedDiff: displayedDiff,
                        fileAction: { commit, file, action in
                            guard model.canBrowse(graphTarget) else { return }
                            handleHistoricalFile(commit, file: file, action: action)
                        },
                        isBinaryFile: { commit, file in
                            model.isHistoricalBinaryFile(commit: commit, path: file.path)
                        },
                        expandedCommitIDs: expandedCommitIDsBinding,
                        collapsedFolders: { model.collapsedFolders },
                        toggleFolder: { key in
                            guard hasCurrentPanelTarget else { return }
                            model.toggleCollapsedFolder(key)
                        },
                        viewMode: settings.gitViewMode,
                        fontScale: panelFontScale,
                        hasMoreCommits: model.hasMoreRecentCommits,
                        loadMore: model.loadMoreCommits,
                        openDiff: { commit, file in
                            guard hasCurrentPanelTarget, model.canBrowse(graphTarget) else { return }
                            openCommitDiff(commit, file)
                        },
                        canSwitchBranch: !model.isBusy && model.canUseCurrentReferences,
                        switchBranch: { name, oid in
                            switchBranchSafely(to: name, expectedOID: oid)
                        },
                        branchAction: { ref, commit, action in
                            presentBranchAction(ref, commit: commit, action: action)
                        },
                        remoteAction: { ref, commit, action in
                            presentRemoteBranchAction(ref, commit: commit, action: action)
                        },
                        tagAction: { ref, commit, action in
                            presentTagAction(ref, commit: commit, action: action)
                        },
                        isAnnotatedTag: model.isAnnotatedTag,
                        canReadTagDetails: model.canUseCurrentHistory && model.repositoryOperation == nil,
                        canFetchRemoteBranch: { ref in
                            guard let selected = model.remoteBranch(named: ref.name) else { return false }
                            return model.branches.contains(selected.branch)
                                && model.branch != selected.branch
                        },
                        createBranch: { commit in
                            presentBranchCreate(at: commit, initialCheckout: false)
                        },
                        addTag: { commit in
                            presentTagCreate(at: commit)
                        },
                        canActOnCommit: !model.isBusy && model.canUseCurrentHistory && model.repositoryOperation == nil,
                        canDropCommit: model.canDrop,
                        commitAction: { commit, action in
                            presentCommitDialog(commit, action: action)
                        },
                        squashAction: presentSquashDialog,
                        commitBatchAction: presentCommitBatchDialog,
                        headOID: model.headOID,
                        worktreeLocations: model.worktreeLocations,
                        canActOnStash: !model.isBusy && model.canUseCurrentStashes,
                        stashAction: { stash, action in
                            presentStashDialog(stash, action: action)
                        },
                        openWorktreeDiff: { worktree, entry, staged in
                            guard hasCurrentPanelTarget,
                                  model.canBrowse(graphTarget),
                                  model.graphCommits.contains(where: {
                                      $0.worktree?.path == worktree.path
                                          && $0.worktree?.entries.contains(entry) == true
                                  })
                            else { return }
                            manager.openDiff(
                                repoRoot: worktree.path, path: entry.path,
                                staged: staged, untracked: entry.isUntracked,
                                origPath: entry.diffOriginalPath(staged: staged),
                                activating: false, intent: .browse
                            )
                        },
                        canActOnWorktrees: !model.isBusy && model.hasCurrentWorktrees
                            && model.canUseCurrentReferences,
                        canRevealInFinder: graphTarget.scope == "local",
                        worktreeAction: { location, action in
                            presentWorktreeAction(location, action: action)
                        },
                        canCreateWorktree: { ref in
                            model.canCreateWorktree(for: ref.name)
                        },
                        createWorktree: { ref, commit in
                            presentBranchAction(ref, commit: commit, action: .createWorktree)
                        },
                        keyboardOwner: graphKeyboardOwner,
                        loadCommitMessage: { commit in
                            await model.readCommitMessage(for: commit, target: graphTarget)
                        },
                        isKeyboardActive: isGitActive && hasCurrentPanelTarget,
                        isPointerReading: { scrollFocus.reading?.region == .graph },
                        isCurrentTarget: { hasCurrentPanelTarget && model.canBrowse(graphTarget) },
                        onKeyboardFocused: {
                            if scrollFocus.reading?.region == .changes { scrollFocus.reset() }
                            lastKeyboardRegion = .graph
                            if let tree = graphKeyboardOwner.view, let project {
                                manager.registerTreeResponder(tree, for: .git, in: project)
                            }
                        },
                        onKeyboardAttached: focusGitChanges
                    )
                        .frame(maxWidth: .infinity)
                        .onAppear {
                            if hasCurrentPanelTarget, model.canBrowse(graphTarget) {
                                model.loadExpandedHistoryFiles()
                            }
                        }
                        .onDisappear {
                            if hasCurrentPanelTarget, model.canBrowse(graphTarget) {
                                model.releaseHistoryDetails()
                            }
                        }
                        .onChange(of: model.canUseCurrentHistory) { _, verified in
                            if verified, hasCurrentPanelTarget, model.canBrowse(graphTarget) {
                                model.loadExpandedHistoryFiles()
                            }
                        }
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, model.hasMoreRecentCommits ? 8 : Self.scrollEndPadding)
            .frame(width: width, alignment: .leading)
        }
        .accessibilityIdentifier("bailey.git.graph.scroll")
        .onScrollPhaseChange { _, phase, context in
            updateScrollPhase(.graph, phase, context.geometry)
        }
        .onScrollGeometryChange(for: GitScrollFocus.Measurement.self, of: GitScrollFocus.Measurement.init) { _, new in
            updateScrollGeometry(.graph, new)
        }
    }

    private func focusGitChanges() {
        guard isGitActive, hasCurrentPanelTarget else { return }
        let visible = changesDisplay.selections
        if !visible.isEmpty, selectedChange.map({ visible.contains($0) }) != true {
            selectedChange = visible.first
        }
        let prefersGraph = !historyCollapsed && (
            scrollFocus.reading?.region == .graph
                || (scrollFocus.reading == nil && (lastKeyboardRegion == .graph || visible.isEmpty))
        )
        let owner = prefersGraph && graphKeyboardOwner.view?.window != nil
            ? graphKeyboardOwner : keyboardOwner
        if let tree = owner.view, let project {
            manager.registerTreeResponder(tree, for: .git, in: project)
        }
        guard !manager.isCommandPaletteVisible,
              let window = owner.view?.window,
              window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil else {
            return
        }
        // An active native input always owns its field editor.
        if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            return
        }
        owner.focus()
    }

    /// Dock activation changes the selected SCM resource, not its native keyboard owner.
    /// A Git preview updates its own selection in browseGitChange; background previews
    /// must not masquerade as an active editor change.
    private func revealActiveChange() {
        guard hasCurrentPanelTarget, let project,
              project.dock.group(containing: .git)?.selected == .git
        else { return }
        let content = isGitActive ? project.selectedTab?.content : project.focusedContent
        let changes = changesDisplay
        let change: VisibleChange?
        switch content {
        case .diff(let diff):
            guard diff.workspaceIdentity == project.workspaceIdentity,
                  diff.repoRoot == model.repoRoot else { return }
            let kind: GitEntryRow.Kind
            switch diff.source {
            case .staged: kind = .staged
            case .worktree: kind = .unstaged
            case .commit, .revision, .revisionWorktree: return
            }
            change = changes.file(path: diff.path, sections: kind == .unstaged ? [.merge, .unstaged] : [.staged])
        case .file(let file):
            guard file.workspaceIdentity == project.workspaceIdentity else { return }
            let root = model.repoRoot
            let prefix = root.hasSuffix("/") ? root : root + "/"
            guard file.path.hasPrefix(prefix) else { return }
            let path = String(file.path.dropFirst(prefix.count))
            guard let match = changes.file(path: path, sections: [.unstaged, .merge, .staged]),
                  let entry = match.entry, model.absolutePath(for: entry) == file.path else { return }
            change = match
        case .session, .browser, .none:
            return
        }
        guard let change, let entry = change.entry, model.canBrowse(entry) else { return }
        let key = selection(for: change)
        if !model.selectedChanges.contains(key) || model.selectedChanges.count != 1 {
            model.selectChange(key, visible: changes.selections)
        } else if selectedChange != key {
            selectedChange = key
        }
    }

    /// Modifier click changes only Selection; browsing and folder expansion stay explicit.
    @discardableResult
    private func selectGitChangeForPointer(_ key: ChangeSelection) -> Bool {
        let flags = TreePointerSelection.modifiers(event: NSApp.currentEvent, window: keyboardOwner.view?.window)
        let extending = flags.contains(.shift)
        let toggling = flags.contains(.command) && !extending
        model.selectChange(key, visible: changesDisplay.selections,
                           extending: extending, toggling: toggling)
        if isGitActive { keyboardOwner.focus() }
        return extending || toggling
    }

    /// Right-click inside a selection addresses the whole group; outside uses one target.
    private func contextChanges(for target: ChangeSelection) -> [ChangeSelection] {
        guard hasCurrentPanelTarget, model.canUseCurrentStatus,
              target.scope == model.currentScope, target.repository == model.repoRoot
        else { return [] }
        if model.selectedChanges.contains(target) {
            return changesDisplay.selections.ordered(model.selectedChanges) ?? []
        }
        return [target]
    }

    private func isGroupContext(_ target: ChangeSelection) -> Bool {
        model.selectedChanges.count > 1 && model.selectedChanges.contains(target)
    }

    private func canOperateSelectedChanges(_ target: ChangeSelection, kind: GitEntryRow.Kind) -> Bool {
        let keys = contextChanges(for: target)
        return !keys.isEmpty && keys.allSatisfy { $0.section == kind.rawValue }
    }

    private func changeFilePaths(for target: ChangeSelection) -> [String] {
        let display = changesDisplay
        var seen: Set<String> = []
        return contextChanges(for: target).compactMap { key in
            guard let index = display.selections.position(of: key),
                  let entry = display.navigation[index].entry, model.canBrowse(entry) else { return nil }
            let path = model.absolutePath(for: entry)
            if remoteName == nil {
                guard let state = LocalWorkspaceBackend.statSync(path),
                      state.isRegular || state.isSymlink else { return nil }
            } else {
                // Porcelain already reports whether an SSH worktree entry was deleted.
                guard entry.unstaged != "D", entry.staged != "D" else { return nil }
            }
            return seen.insert(path).inserted ? path : nil
        }
    }

    private func revealablePaths(for target: ChangeSelection) -> [String] {
        guard remoteName == nil else { return [] }
        let root = model.repoRoot
        var seen: Set<String> = []
        return contextChanges(for: target).compactMap { key in
            let path = (root as NSString).appendingPathComponent(key.path)
            return FileManager.default.fileExists(atPath: path) && seen.insert(path).inserted ? path : nil
        }
    }

    private func changeFilePathActions(for key: ChangeSelection) -> FocusedPathActions? {
        guard let project else { return nil }
        return .worktree(in: project) { changeFilePaths(for: key) }
    }

    private var focusedChangePathActions: FocusedPathActions {
        func target() -> ChangeSelection? {
            guard isGitActive, hasCurrentPanelTarget, keyboardFocused,
                  keyboardOwner.view?.window?.firstResponder === keyboardOwner.view
            else { return nil }
            let visible = changesDisplay.selections
            return model.selectedChanges.isEmpty ? selectedChange
                : visible.ordered(model.selectedChanges)?.first
        }
        return FocusedPathActions(paths: { absolute in
            guard let key = target() else { return [] }
            return changeFilePathActions(for: key)?.paths(absolute) ?? []
        }, revealablePaths: {
            guard let key = target() else { return [] }
            return revealablePaths(for: key)
        })
    }

    private func revealChangeInFiles(_ key: ChangeSelection) {
        guard let project, !isGroupContext(key), let path = changeFilePaths(for: key).first else { return }
        manager.revealFileInFileManager(path: path, workspace: project.workspaceIdentity, in: project) {
            changeFilePaths(for: key).first == path
        }
    }

    /// A mixed STAGED / CHANGES / MERGE selection must never be partially mutated.
    private func selectedEntries(for target: ChangeSelection, kind: GitEntryRow.Kind) -> [GitStatusModel.Entry] {
        guard canOperateSelectedChanges(target, kind: kind) else { return [] }
        let entries: [GitStatusModel.Entry] = switch kind {
        case .merge: model.mergeEntries
        case .staged: model.stagedEntries
        case .unstaged: model.changedEntries
        }
        return GitStatusModel.entriesUnderSelection(
            entries, selectedPaths: Set(contextChanges(for: target).map(\.path))
        ).filter(matchesFilter)
    }

    private func focusContextChange(_ key: ChangeSelection) {
        guard hasCurrentPanelTarget else { return }
        contextChange = key
    }

    private func dismissContextChange(_ key: ChangeSelection) {
        guard contextChange == key else { return }
        contextChange = nil
    }

    private func browseGitChange(_ change: VisibleChange) {
        guard let entry = change.entry, hasCurrentPanelTarget,
              model.canBrowse(entry) else { return }
        if selectGitChangeForPointer(selection(for: change)) { return }
        var diffEntry = entry
        diffEntry.origPath = entry.diffOriginalPath(staged: change.kind == .staged)
        openDiff(diffEntry, change.kind == .staged)
        if isGitActive, let window = keyboardOwner.view?.window,
           window.isKeyWindow, NSApp.isActive {
            keyboardOwner.focus()
        }
    }

    private func handleGitChangeKey(_ event: NSEvent) -> Bool {
        guard keyboardOwner.view?.window?.firstResponder === keyboardOwner.view,
              isGitActive, hasCurrentPanelTarget,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        else { return false }
        let changes = changesDisplay
        let rows = changes.navigation
        guard !rows.isEmpty else { return false }
        let current = selectedChange.flatMap { changes.selections.position(of: $0) }
        let extending = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 125, 126: // Down / Up: Shift expands or contracts without browsing Diff
            model.moveChangeCursor(visible: changes.selections,
                                   by: event.keyCode == 125 ? 1 : -1, extending: extending)
        case 124: // Right opens the directory; a second press selects its first child.
            guard !extending else { return false }
            guard let current, rows[current].row.isDirectory else { return false }
            let row = rows[current]
            if !row.row.isExpanded {
                model.toggleChangeFolder(row.row.path, section: row.kind)
            } else if current + 1 < rows.count,
                      rows[current + 1].row.path.hasPrefix(row.row.path + "/") {
                selectedChange = selection(for: rows[current + 1])
            }
        case 123: // Left collapses the directory or moves to its parent.
            guard !extending, let current else { return false }
            let row = rows[current]
            if row.row.isDirectory && row.row.isExpanded {
                model.toggleChangeFolder(row.row.path, section: row.kind)
            } else if let parent = rows[..<current].last(where: {
                $0.kind == row.kind && $0.row.isDirectory
                    && row.row.path.hasPrefix($0.row.path + "/")
            }) {
                selectedChange = selection(for: parent)
            } else { return false }
        case 36, 49, 76: // Return / Space / Enter browse the selected change.
            guard !extending, let current else { return false }
            if rows[current].row.isDirectory {
                let row = rows[current]
                model.toggleChangeFolder(row.row.path, section: row.kind)
            } else {
                browseGitChange(rows[current])
            }
        case 53: // Escape clears selection, not focus
            guard !extending else { return false }
            model.clearChangeSelection()
        default: return false
        }
        return true
    }

    @ViewBuilder
    private func changedFileRows(
        _ rows: [VisibleChange], allowsBatchMutation: Bool
    ) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.row.id) { change in
                // One lazy child and one identity per row, including directories.
                VStack(alignment: .leading, spacing: 0) {
                    if change.row.isDirectory {
                        directoryRow(change.row, kind: change.kind,
                                     allowsBatchMutation: allowsBatchMutation)
                    } else if let entry = change.entry {
                        row(entry, kind: change.kind,
                            showDirectory: settings.gitViewMode != .tree,
                            displayRow: change.row, allowsBatchMutation: allowsBatchMutation)
                    }
                }
            }
        }
        // Fixed row heights keep the Changes document geometry exact without
        // measuring offscreen rows.
        .frame(height: CGFloat(rows.count) * TreeRowStyle.rowHeight(panelFontScale),
               alignment: .topLeading)
    }

    private func directoryRow(
        _ item: TreeDisplayModel.Row, kind: GitEntryRow.Kind,
        allowsBatchMutation: Bool
    ) -> some View {
        let stageTrigger = OperationTrigger.entry(path: item.path, operation: .stage)
        let unstageTrigger = OperationTrigger.entry(path: item.path, operation: .unstage)
        let discardTrigger = OperationTrigger.entry(path: item.path, operation: .discard)
        let key = ChangeSelection(scope: model.currentScope, repository: model.repoRoot,
                                  section: kind.rawValue, path: item.path)
        let focused = selectedChange == key && keyboardFocused && isGitActive
            && controlActiveState == .key
        let disabled = model.isBusy || !model.canUseCurrentStatus
            || (isGroupContext(key) && !allowsBatchMutation)
        let actions = kind.inlineActions(
            canDiscard: kind == .unstaged && canDiscardChangeSelection(key),
            isStageLoading: operationIsLoading(stageTrigger),
            isUnstageLoading: operationIsLoading(unstageTrigger),
            isDiscardLoading: operationIsLoading(discardTrigger),
            stage: {
                performOperation(stageTrigger) {
                    model.stageEntries(selectedEntries(for: key, kind: kind))
                }
            },
            unstage: {
                performOperation(unstageTrigger) {
                    model.unstageEntries(selectedEntries(for: key, kind: kind))
                }
            },
            discard: {
                requestDiscard(selectedEntries(for: key, kind: kind), trigger: discardTrigger)
            }
        )
        return TreeFolderRow(
            row: item, scale: panelFontScale,
            focusRing: focused, contextRing: item.compactComponents.contains {
                contextChange == ChangeSelection(scope: model.currentScope, repository: model.repoRoot,
                                               section: kind.rawValue, path: $0.path)
            },
            isSelected: model.selectedChanges.contains(key),
            listActive: keyboardFocused && isGitActive && controlActiveState == .key,
            compactSegment: { component, index in
                directorySegment(component, index: index, row: item, kind: kind,
                                 allowsBatchMutation: allowsBatchMutation)
            },
            toggle: {
                guard hasCurrentPanelTarget else { return }
                if selectGitChangeForPointer(key) { return }
                model.toggleChangeFolder(item.path, section: kind)
                if isGitActive { keyboardOwner.focus() }
            }
        ) { active in
            PanelInlineActions(actions: actions, revealed: active, disabled: disabled, placement: .treeRow)
        }
        .accessibilityActions {
            PanelInlineActions.accessibilityButtons(actions, disabled: disabled)
        }
        .background {
            if hasDirectoryContextMenu(key, allowsBatchMutation: allowsBatchMutation) {
                ContextMenuClickTarget(
                    onContextClick: { focusContextChange(key) },
                    onMenuClosed: { dismissContextChange(key) },
                    accessibilityID: TreeRowStyle.folderAccessibilityID,
                    menuContent: {
                        directoryMenu(path: item.path, target: key, kind: kind,
                                      stageTrigger: stageTrigger, unstageTrigger: unstageTrigger,
                                      allowsBatchMutation: allowsBatchMutation)
                    }
                )
            }
        }
    }

    private func directorySegment(
        _ component: TreeDisplayModel.Row.CompactComponent, index: Int,
        row: TreeDisplayModel.Row, kind: GitEntryRow.Kind, allowsBatchMutation: Bool
    ) -> AnyView {
        let cursor = ChangeSelection(scope: model.currentScope, repository: model.repoRoot,
                                     section: kind.rawValue, path: row.path)
        let context = ChangeSelection(scope: model.currentScope, repository: model.repoRoot,
                                      section: kind.rawValue, path: component.path)
        return AnyView(TreeCompactSegment(component: component, index: index,
            isContextTarget: contextChange == context,
            hasContextMenu: hasDirectoryContextMenu(context, allowsBatchMutation: allowsBatchMutation),
            onClick: {
                guard hasCurrentPanelTarget else { return }
                if selectGitChangeForPointer(cursor) { return }
                model.toggleChangeFolder(row.path, section: kind)
                if isGitActive { keyboardOwner.focus() }
            },
            onContextClick: { focusContextChange(context) },
            onMenuClosed: { dismissContextChange(context) }) {
                directoryMenu(path: component.path, target: context, kind: kind,
                    stageTrigger: .entry(path: component.path, operation: .stage),
                    unstageTrigger: .entry(path: component.path, operation: .unstage),
                    allowsBatchMutation: allowsBatchMutation)
            })
    }

    private func matchesFilter(_ entry: GitStatusModel.Entry) -> Bool {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || entry.path.localizedCaseInsensitiveContains(query)
    }

    private var cleanState: some View {
        inlinePlaceholder(
            icon: model.ahead > 0 || model.behind > 0 ? "arrow.triangle.2.circlepath" : "checkmark.circle",
            text: model.ahead > 0 || model.behind > 0
                ? String(localized: "Working tree clean, sync is pending", table: "Sidebar")
                : String(localized: "Working tree clean", table: "Sidebar")
        )
    }

    private func row(
        _ entry: GitStatusModel.Entry, kind: GitEntryRow.Kind,
        showDirectory: Bool = true, displayRow: TreeDisplayModel.Row? = nil,
        allowsBatchMutation: Bool
    ) -> some View {
        let stageTrigger = OperationTrigger.entry(path: entry.path, operation: .stage)
        let unstageTrigger = OperationTrigger.entry(path: entry.path, operation: .unstage)
        let discardTrigger = OperationTrigger.entry(path: entry.path, operation: .discard)
        let presentation = displayRow ?? TreeDisplayModel.Row(
            name: entry.fileName, path: entry.path, isDirectory: false,
            status: .init(kind.status(entry))
        )
        let key = ChangeSelection(scope: model.currentScope, repository: model.repoRoot,
                                  section: kind.rawValue, path: entry.path)
        return GitEntryRow(
            entry: entry,
            displayRow: presentation,
            kind: kind,
            showDirectory: showDirectory,
            isSelected: model.selectedChanges.contains(key),
            listActive: keyboardFocused && isGitActive && controlActiveState == .key,
            focusRing: selectedChange == key && keyboardFocused && isGitActive
                && controlActiveState == .key,
            contextRing: contextChange == key,
            onContextClick: { focusContextChange(key) },
            onMenuClosed: { dismissContextChange(key) },
            isRemote: remoteName != nil,
            multipleSelection: isGroupContext(key),
            canBatchOperate: allowsBatchMutation,
            canDiscard: kind == .unstaged && (isGroupContext(key)
                ? canDiscardChangeSelection(key) : entry.supportsExplicitDiscard),
            pathActions: changeFilePathActions(for: key),
            revealInFiles: { revealChangeInFiles(key) },
            finderPaths: { revealablePaths(for: key) },
            disabled: model.isBusy || !model.canUseCurrentStatus,
            isStageLoading: operationIsLoading(stageTrigger),
            isUnstageLoading: operationIsLoading(unstageTrigger),
            isDiscardLoading: operationIsLoading(discardTrigger),
            openDiff: {
                browseGitChange(VisibleChange(kind: kind, row: presentation, entry: entry))
            },
            openFile: { openIfPossible(entry) },
            canOpenFile: { model.canOpen(entry, isRemote: remoteName != nil) },
            openHead: kind != .merge && model.hasHead && entry.staged != "A" && !entry.isUntracked ? {
                openHeadFile(entry)
            } : nil,
            ignore: kind == .unstaged && entry.staged == "?"
                ? { ignorePaths([entry.path], isDirectory: false) } : nil,
            stage: {
                performOperation(stageTrigger) {
                    model.stageEntries(selectedEntries(for: key, kind: kind))
                }
            },
            unstage: {
                performOperation(unstageTrigger) {
                    model.unstageEntries(selectedEntries(for: key, kind: kind))
                }
            },
            discard: {
                requestDiscard(selectedEntries(for: key, kind: kind), trigger: discardTrigger)
            },
            absolutePath: model.absolutePath(for: entry)
        )
    }

    private func openIfPossible(_ entry: GitStatusModel.Entry) {
        guard hasCurrentPanelTarget,
              model.canOpen(entry, isRemote: remoteName != nil) else { return }
        openFile(model.absolutePath(for: entry))
    }

    private var uncommittedMenuActions: [PanelSectionHeader.MenuAction] {
        [
            .init(title: String(localized: "Stash…", table: "Git"),
                  disabled: model.isBusy || !model.canUseCurrentStatus || model.totalChangeCount == 0) { presentUncommittedDialog(.stash) },
            .init(title: String(localized: "Reset…", table: "Git"),
                  disabled: model.isBusy || !model.canUseCurrentStatus || !model.hasHead) { presentUncommittedDialog(.reset) },
            .init(title: String(localized: "Clean…", table: "Git"),
                  disabled: model.isBusy || !model.canUseCurrentStatus) { presentUncommittedDialog(.clean) },
        ]
    }

    func presentStashDialog(_ stash: GitStatusModel.Stash, action: GitStatusModel.StashAction) {
        guard !model.isBusy, model.stashes.contains(stash),
              let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity) else { return }
        let target = model.actionTarget()
        let selectedStashes = model.stashes
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: action != .drop)
                && model.stashes.contains(stash)
        }
        let dialog = GitStashDialog(action: action, stash: stash, target: target)
        presentGitForm(dialog.view) {
            guard isCurrent() else { return }
            performOperation(.moreMenu) {
                model.actOnStash(stash, action: action, reinstateIndex: dialog.reinstateIndex,
                    branchName: dialog.name, target: target,
                    expectedStashes: selectedStashes, prepare: {
                        await manager.application.saveBeforeGitAction(repository: target.repository, scope: target.scope, isCurrent: isCurrent)
                    }, isCurrentTarget: {
                        isCurrent() && (action == .drop || manager.application.canRunGitAction(repository: target.repository, scope: target.scope))
                    }, completion: { _ in
                        if action != .drop { manager.application.reloadAfterGitAction(repository: target.repository, scope: target.scope) }
                    })
            }
        }
    }

    func presentUncommittedDialog(_ action: GitUncommittedDialog.Action) {
        guard !model.isBusy, let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity) else { return }
        let target = model.actionTarget()
        let dialog = GitUncommittedDialog(action: action, target: target)
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity) && model.isCurrent(target)
        }
        presentGitForm(dialog.view) {
            guard isCurrent() else { return }
            let mode = dialog.resetMode
            let writesWorktree = action != .reset || mode == .hard
            let prepare: @MainActor () async -> Bool = {
                if !writesWorktree { return true }
                return await manager.application.saveBeforeGitAction(
                    repository: target.repository, scope: target.scope, isCurrent: isCurrent)
            }
            let validate: @MainActor () -> Bool = {
                isCurrent() && (!writesWorktree || manager.application.canRunGitAction(repository: target.repository, scope: target.scope))
            }
            let completion: @MainActor (Bool) -> Void = { _ in
                manager.application.reloadAfterGitAction(repository: target.repository, scope: target.scope)
            }
            performOperation(.moreMenu) {
                switch action {
                case .stash:
                    model.stash(message: dialog.message,
                        includeUntracked: dialog.includeUntracked, target: target,
                        prepare: prepare, isCurrentTarget: validate, completion: completion)
                case .reset:
                    model.resetUncommitted(mode: mode, target: target, prepare: prepare,
                                           isCurrentTarget: validate, completion: completion)
                case .clean:
                    model.cleanUntracked(includeDirectories: dialog.directories,
                        target: target, prepare: prepare, isCurrentTarget: validate, completion: completion)
                }
            }
        }
    }

    private func hasDirectoryContextMenu(_ target: ChangeSelection, allowsBatchMutation: Bool) -> Bool {
        remoteName == nil || !isGroupContext(target)
            || isDirectoryContextValid(target, allowsBatchMutation: allowsBatchMutation)
    }

    private func isDirectoryContextValid(_ target: ChangeSelection, allowsBatchMutation: Bool) -> Bool {
        hasCurrentPanelTarget && model.canUseCurrentStatus
            && target.scope == model.currentScope && target.repository == model.repoRoot
            && (isGroupContext(target) ? allowsBatchMutation : (!model.selectedChanges.contains(target)
                || changesDisplay.selections.uniquelyContains([target])))
    }

    @ViewBuilder
    private func directoryMenu(
        path: String, target: ChangeSelection, kind: GitEntryRow.Kind,
        stageTrigger: OperationTrigger, unstageTrigger: OperationTrigger,
        allowsBatchMutation: Bool
    ) -> some View {
        let multiple = isGroupContext(target)
        let valid = isDirectoryContextValid(target, allowsBatchMutation: allowsBatchMutation)
        let flags = changesDisplay.pathFlags[kind] ?? [:]
        let available = valid && flags[target.path] != nil
        if !multiple || valid {
            if kind == .staged {
                Button(kind.indexActionTitle) {
                    performOperation(unstageTrigger) {
                        model.unstageEntries(selectedEntries(for: target, kind: kind))
                    }
                }.disabled(model.isBusy || !model.canUseCurrentStatus || !available)
            } else {
                Button(kind.indexActionTitle) {
                    performOperation(stageTrigger) {
                        model.stageEntries(selectedEntries(for: target, kind: kind))
                    }
                }.disabled(model.isBusy || !model.canUseCurrentStatus || !available)
                if kind == .unstaged {
                    if canDiscardChangeSelection(target) {
                        Button(String(localized: "Discard Changes…", table: "Sidebar")) {
                            requestDiscard(selectedEntries(for: target, kind: kind),
                                           trigger: .entry(path: path, operation: .discard))
                        }.disabled(model.isBusy || !model.canUseCurrentStatus || !available)
                    }
                    if !multiple && valid && flags[path]?.contains(.untracked) == true {
                        Button(String(localized: "Add to .gitignore", table: "Git")) {
                            ignorePaths([path], isDirectory: true)
                        }.disabled(model.isBusy)
                    }
                }
            }
            if remoteName == nil { Divider() }
        }
        if remoteName == nil {
            Button(String(localized: "Reveal in Finder", table: "Sidebar")) {
                NSWorkspace.shared.activateFileViewerSelecting(
                    revealablePaths(for: target).map { URL(fileURLWithPath: $0) }
                )
            }
            .keyboardShortcut(AppSettings.shared.shortcut(for: .revealInFinder))
        }
    }

    private var canConfirmDiscard: Bool {
        !model.isBusy && hasCurrentPanelTarget && model.canUseCurrentStatus
    }

    private func clearGitPresentation() {
        scrollFocus.reset()
        remoteDiscardPreparation?.cancel()
        remoteDiscardPreparation = nil
        dialogActionAfterDismissal = nil
        gitDialog = nil
        gitNotice = nil
    }

    private func presentReviewedDiscard(
        _ reviews: [GitStatusModel.PendingDiscard], trigger: OperationTrigger
    ) {
        guard !reviews.isEmpty, let project, let window = manager.attachedWindow else { return }
        let context = project.panelContext.identity
        let target = model.actionTarget()
        let canConfirm: @MainActor () -> Bool = {
            canConfirmDiscard && manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context) && model.isCurrent(target)
        }
        let title = reviewedDiscardTitle(reviews, trigger: trigger)
        let action: String
        if trigger == .discardAll {
            action = String(localized: "Discard All Changes", table: "Sidebar")
        } else if reviews.count == 1 {
            action = discardActionTitle(for: reviews[0].entry)
        } else {
            action = String(localized: "Discard Changes", table: "Sidebar")
        }
        presentGitDialog { finish in
            ConfirmationCard(title: title, confirmTitle: action, canConfirm: canConfirm(),
                             cancel: { finish({}) }, confirm: {
                finish {
                    guard canConfirm() else { return }
                    confirmReviewedDiscard(reviews, trigger: trigger)
                }
            })
        }
    }

    private func confirmReviewedDiscard(
        _ reviews: [GitStatusModel.PendingDiscard], trigger: OperationTrigger
    ) {
        guard let window = manager.attachedWindow, let project,
              manager.selectedProject === project else { return }
        let context = project.panelContext
        guard model.matchesPanelTarget(context.identity), !reviews.isEmpty else { return }
        let target = model.actionTarget()
        let relative = reviews.flatMap { review -> [String] in
            let entry = review.entry
            return [entry.path] + (entry.isWorktreeRename ? entry.origPath.map { [$0] } ?? [] : [])
        }
        let paths = Set(relative).map {
            (target.repository as NSString).appendingPathComponent($0)
        }
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target)
        }
        let mayDiscard: @MainActor () -> Bool = {
            isCurrent() && manager.application.canRunGitAction(
                repository: target.repository, scope: target.scope, affectedPaths: paths
            )
        }
        Task {
            guard isCurrent() else { return }
            do {
                try await manager.application.withProtectedFiles(
                    paths: paths, workspace: target.scope == "local" ? nil : target.scope
                ) {
                    guard isCurrent() else { throw CancellationError() }
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let completed: @MainActor (Bool) -> Void = { _ in
                            if isCurrent() {
                                manager.application.reloadAfterGitAction(
                                    repository: target.repository, scope: target.scope, affectedPaths: paths
                                )
                            }
                            continuation.resume()
                        }
                        if remoteName != nil {
                            Task {
                                if await model.confirmRemoteDiscard(
                                    reviews, isCurrentTarget: mayDiscard, completion: completed
                                ), model.isBusy {
                                    operationExpanded = false
                                    operationTrigger = trigger
                                }
                            }
                        } else {
                            performOperation(trigger) {
                                _ = model.confirmLocalDiscard(
                                    reviews, isCurrentTarget: mayDiscard, completion: completed
                                )
                            }
                        }
                    }
                }
            } catch {
                if isCurrent(), !(error is CancellationError) {
                    WorkspaceNativeDialogs.showError(error, in: window)
                }
            }
        }
    }

    private func canDiscardChangeSelection(_ target: ChangeSelection) -> Bool {
        let keys = contextChanges(for: target)
        let flags = changesDisplay.pathFlags[.unstaged] ?? [:]
        return !keys.isEmpty && keys.allSatisfy {
            $0.section == GitEntryRow.Kind.unstaged.rawValue
                && flags[$0.path]?.contains(.undiscardable) == false
        }
    }

    private func requestDiscard(
        _ entries: [GitStatusModel.Entry], trigger: OperationTrigger
    ) {
        guard canPresentGitDialog, hasCurrentPanelTarget, !entries.isEmpty,
              entries.allSatisfy(\.supportsExplicitDiscard) else { return }
        if remoteName != nil {
            prepareRemoteDiscard(entries, trigger: trigger)
        } else {
            let reviews = model.prepareLocalDiscard(entries)
            guard reviews.count == entries.count else {
                model.cancelStaleDiscard()
                return
            }
            presentReviewedDiscard(reviews, trigger: trigger)
        }
    }

    private func ignorePaths(_ paths: [String], isDirectory: Bool) {
        guard !model.isBusy, let window = manager.attachedWindow,
              let project else { return }
        let context = project.panelContext
        let target = model.actionTarget()
        let isCurrent: @MainActor () -> Bool = {
            manager.attachedWindow === window && manager.selectedProject === project
                && project.matchesPanelTarget(context.identity)
                && model.matchesPanelTarget(context.identity)
                && model.isCurrent(target, requiresStableHead: false)
        }
        Task {
            do {
                try await project.ignoreGitPaths(paths, isDirectory: isDirectory,
                    repository: target.repository, context: context, isCurrent: isCurrent)
                if isCurrent() { model.refresh() }
            } catch {
                if isCurrent() { model.lastError = error.localizedDescription }
            }
        }
    }

    private func openHeadFile(_ entry: GitStatusModel.Entry) {
        guard hasCurrentPanelTarget, model.canBrowse(entry),
              let project, let hash = model.headOID else { return }
        project.openHistoricalDiff(repoRoot: model.repoRoot,
            path: (entry.staged == "R" || entry.staged == "C") ? entry.origPath ?? entry.path : entry.path,
            source: .revision(hash: hash), origPath: nil)
    }

    /// The project determines the machine, never the selected terminal.
    private var remoteName: String? { sshHost }

    private func discardTitle(for entry: GitStatusModel.Entry) -> String {
        // There is no Trash on the remote: these files are deleted outright,
        // so the confirmation says so and names the full path.
        if let remoteName {
            if entry.isWorktreeRename, let original = entry.origPath {
                return String(
                    localized: "Undo this rename? \(entry.path) is deleted on \(remoteName) and \(original) is restored.", table: "Sidebar",
                    comment: "Remote rename discard confirmation. The placeholders are the new path, a remote machine as user@host, and the old path."
                )
            }
        }
        if entry.isWorktreeRename, let original = entry.origPath {
            return String(
                localized: "Undo this rename? \(entry.fileName) will move to the Trash and \((original as NSString).lastPathComponent) will be restored.", table: "Sidebar",
                comment: "Rename discard confirmation. The placeholders are the new and old file names."
            )
        }
        if entry.discardRemovesWorkingFile {
            if let remoteName {
                return String(localized: "Discard \(entry.path)? It will be permanently deleted on \(remoteName).", table: "Sidebar")
            }
            return String(localized: "Discard \(entry.path)? It will move to the Trash.", table: "Sidebar")
        }
        return String(
            localized: "Discard changes in \(entry.fileName)?", table: "Sidebar",
            comment: "Discard confirmation. The placeholder is a file name."
        )
    }

    private func discardActionTitle(for entry: GitStatusModel.Entry) -> String {
        if entry.isWorktreeRename { return String(localized: "Undo Rename", table: "Sidebar") }
        return String(localized: "Discard Changes", table: "Sidebar")
    }

    private func reviewedDiscardTitle(
        _ reviews: [GitStatusModel.PendingDiscard], trigger: OperationTrigger
    ) -> String {
        if trigger != .discardAll {
            if reviews.count == 1 { return discardTitle(for: reviews[0].entry) }
            if !reviews.contains(where: { $0.entry.discardRemovesWorkingFile }) {
                return String(localized: "Discard the selected changes?", table: "Sidebar")
            }
            if let remoteName {
                return String(localized: "Discard the selected changes? New files and rename destinations in this selection will be permanently deleted on \(remoteName).", table: "Sidebar")
            }
            return String(localized: "Discard the selected changes? New files and rename destinations in this selection will move to the Trash.", table: "Sidebar")
        }
        guard let remoteName else {
            return String(
                localized: "Discard the \(reviews.count) reviewed changes? New files are kept; undoing a rename moves its new path to the Trash.", table: "Sidebar",
                comment: "Discard-all confirmation. The placeholder is a number of changes."
            )
        }
        return String(
            localized: "Discard the \(reviews.count) reviewed changes? New files are kept. When undoing a rename, its new path is deleted outright on \(remoteName), not moved to the Trash.", table: "Sidebar",
            comment: "Remote discard-all confirmation. The placeholders are a number of changes and a remote machine as user@host."
        )
    }

    private var changeHeaderActions: [PanelInlineActions.Action] {
        let stage = PanelInlineActions.Action(
            systemImage: "plus", help: String(localized: "Stage All Changes", table: "Sidebar"),
            shortcut: AppSettings.shared.shortcutBinding(for: .stageAll),
            isLoading: operationIsLoading(.stageAll)
        ) {
            performOperation(.stageAll, model.stageAll)
        }
        guard model.changedEntries.contains(where: \.supportsDiscardAll) else { return [stage] }
        return [
            .init(systemImage: "arrow.uturn.backward",
                  help: String(localized: "Discard All Changes", table: "Sidebar"),
                  isLoading: operationIsLoading(.discardAll), perform: requestDiscardAll),
            stage,
        ]
    }

    private func requestDiscardAll() {
        guard canPresentGitDialog, hasCurrentPanelTarget else { return }
        let entries = model.changedEntries.filter(\.supportsDiscardAll)
        guard !entries.isEmpty else { return }
        if remoteName != nil {
            prepareRemoteDiscard(entries, trigger: .discardAll)
        } else {
            presentReviewedDiscard(model.prepareLocalDiscard(entries), trigger: .discardAll)
        }
    }

    private func prepareRemoteDiscard(
        _ entries: [GitStatusModel.Entry], trigger: OperationTrigger
    ) {
        guard let window = manager.attachedWindow, hasCurrentPanelTarget,
              !preparingDiscard, !entries.isEmpty, model.canUseCurrentStatus else { return }
        let target = model.actionTarget()
        let ownsReview: @MainActor () -> Bool = {
            manager.attachedWindow === window && hasCurrentPanelTarget && model.canBrowse(target)
        }
        remoteDiscardPreparation = Task {
            let result: Result<[GitStatusModel.PendingDiscard], Error>
            do { result = .success(try await model.prepareRemoteDiscard(entries)) }
            catch { result = .failure(error) }
            guard !Task.isCancelled else { return }
            remoteDiscardPreparation = nil
            guard ownsReview() else { return }
            switch result {
            case .success(let snapshots):
                presentReviewedDiscard(snapshots, trigger: trigger)
            case .failure(let error):
                if let reviewError = error as? GitStatusModel.DiscardReviewError, case .stale = reviewError {
                    model.cancelStaleDiscard()
                    return
                }
                guard window.isVisible, !(error is CancellationError) else { return }
                gitNotice = GitNotice(title: String(localized: "Could not verify remote files", table: "Sidebar"),
                                      message: error.localizedDescription)
            }
        }
    }

    // MARK: Bits

    private func performOperation(_ trigger: OperationTrigger, _ action: () -> Void) {
        guard hasCurrentPanelTarget else { return }
        operationExpanded = false
        operationTrigger = trigger
        action()
        if !model.isBusy { operationTrigger = nil }
    }

    private func operationIsLoading(_ trigger: OperationTrigger) -> Bool {
        model.isBusy && operationTrigger == trigger
    }

    private func operationProgressView() -> some View {
        ProgressView()
            .controlSize(.mini)
            .frame(width: 11, height: 11)
            .accessibilityHidden(true)
    }

    private func placeholder(icon: String, text: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: icon)
                .panelFont(size: 24, weight: .light)
                .foregroundStyle(.quaternary)
            Text(verbatim: text)
                .panelFont(size: 11)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func inlinePlaceholder(icon: String, text: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .panelFont(size: 18, weight: .light)
                .foregroundStyle(.quaternary)
            Text(verbatim: text)
                .panelFont(size: 10.5)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 12)
    }

    private var notRepository: some View {
        VStack(spacing: 9) {
            Spacer()
            Image(systemName: "arrow.triangle.branch")
                .panelFont(size: 24, weight: .light)
                .foregroundStyle(.quaternary)
            VStack(spacing: 2) {
                Text(String(localized: "No Git Repository", table: "Sidebar"))
                    .panelFont(size: 11.5, weight: .medium)
                Text(String(localized: "Initialize the project directory to start tracking changes.", table: "Sidebar"))
                    .panelFont(size: 10)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            Button {
                performOperation(.initializeRepository) {
                    model.initializeRepository()
                }
            } label: {
                HStack(spacing: 5) {
                    if operationIsLoading(.initializeRepository) {
                        operationProgressView()
                    }
                    Text(String(localized: "Initialize Repository", table: "Sidebar"))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(themeAccent)
            .disabled(model.rootPath.isEmpty || model.isBusy)
            Spacer()
        }
        .padding(.horizontal, 18)
    }

    private func statusWarning(_ message: String, isDetail: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                Text(isDetail
                     ? String(localized: "Git Details Unavailable", table: "Sidebar")
                     : String(localized: "Git Status Unavailable", table: "Sidebar"))
                    .panelFont(size: 10.5, weight: .medium)
                Spacer(minLength: 4)
                Button(String(localized: "Retry", table: "Sidebar")) { manager.syncGitStatus(model) }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(!model.canRefresh || model.isRefreshing)
            }
            Text(verbatim: message)
                .panelFont(size: 10)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func statusFailure(_ message: String) -> some View {
        VStack(spacing: 9) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .panelFont(size: 24, weight: .light)
                .foregroundStyle(statusColor(1))
            VStack(spacing: 3) {
                Text(String(localized: "Git Status Unavailable", table: "Sidebar"))
                    .panelFont(size: 11.5, weight: .medium)
                Text(verbatim: message)
                    .panelFont(size: 10, design: .monospaced)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .lineLimit(5)
                    .textSelection(.enabled)
            }
            Button(String(localized: "Retry", table: "Sidebar")) { manager.syncGitStatus(model) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!model.canRefresh || model.isResolvingInitialStatus)
            Spacer()
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    private func badge(_ text: String, label: String) -> some View {
        Text(verbatim: text)
            .panelFont(size: 10, weight: .medium)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.07)))
            .accessibilityLabel(label)
    }

    private func resetRepositoryDrafts() {
        filterText = ""
        showFilter = false
        operationExpanded = false
        operationTrigger = nil
        clearGitPresentation()
        mergeCollapsed = false
        stagedCollapsed = false
        changesCollapsed = false
        historyCollapsed = false
    }
}

private extension GitStatusModel.ChangeSection {
    var indexActionTitle: String {
        switch self {
        case .merge: String(localized: "Mark Resolved (Stage)", table: "Sidebar")
        case .staged: String(localized: "Unstage Changes", table: "Sidebar")
        case .unstaged: String(localized: "Stage Changes", table: "Sidebar")
        }
    }
}

private struct GitEntryRow: View {
    typealias Kind = GitStatusModel.ChangeSection

    let entry: GitStatusModel.Entry
    let displayRow: TreeDisplayModel.Row
    let kind: Kind
    let showDirectory: Bool
    let isSelected: Bool
    let listActive: Bool
    let focusRing: Bool
    let contextRing: Bool
    let onContextClick: () -> Void
    let onMenuClosed: () -> Void
    /// Whether this repository is on another machine, where discarding an
    /// new file deletes it rather than moving it to the Trash.
    let isRemote: Bool
    let multipleSelection: Bool
    let canBatchOperate: Bool
    let canDiscard: Bool
    let pathActions: FocusedPathActions?
    let revealInFiles: () -> Void
    let finderPaths: () -> [String]
    let disabled: Bool
    let isStageLoading: Bool
    let isUnstageLoading: Bool
    let isDiscardLoading: Bool
    let openDiff: () -> Void
    let openFile: () -> Void
    let canOpenFile: () -> Bool
    let openHead: (() -> Void)?
    let ignore: (() -> Void)?
    let stage: () -> Void
    let unstage: () -> Void
    let discard: () -> Void
    let absolutePath: String

    @Environment(\.panelFontScale) private var fontScale

    var body: some View {
        let actionsDisabled = disabled || (multipleSelection && !canBatchOperate)
        let actions = kind.inlineActions(
            canDiscard: canDiscard,
            isStageLoading: isStageLoading, isUnstageLoading: isUnstageLoading,
            isDiscardLoading: isDiscardLoading, stage: stage, unstage: unstage, discard: discard
        )
        TreeFileRow(
            row: displayRow,
            scale: fontScale, iconPath: absolutePath,
            directory: showDirectory ? entry.directory : nil,
            isSelected: isSelected,
            listActive: listActive,
            focusRing: focusRing, contextRing: contextRing,
            accessibilityHint: kind == .merge
                ? String(localized: "Opens conflict changes", table: "Sidebar")
                : String(localized: "Opens changes", table: "Sidebar"),
            open: openDiff
        ) { active in
            PanelInlineActions(actions: actions, revealed: active, disabled: actionsDisabled, placement: .treeRow)
        }
        .accessibilityActions {
            PanelInlineActions.accessibilityButtons(actions, disabled: actionsDisabled)
        }
        .overlay {
            if !isRemote || !multipleSelection || canBatchOperate || pathActions?.paths(true).isEmpty == false {
                ContextMenuClickTarget(
                    onContextClick: onContextClick, onMenuClosed: onMenuClosed,
                    accessibilityID: TreeRowStyle.fileAccessibilityID,
                    menuContent: { menu }
                )
            }
        }
    }

    @ViewBuilder
    private var menu: some View {
        let showOpenFile = !multipleSelection && canOpenFile()
        let hasPath = pathActions?.paths(true).isEmpty == false
        let canRevealInFinder = !finderPaths().isEmpty
        if showOpenFile {
            Button(kind == .merge
                   ? String(localized: "Open Conflicted File", table: "Sidebar")
                   : String(localized: "Open File", table: "Sidebar")) { openFile() }
        }
        if !multipleSelection, let openHead {
            Button(String(localized: "Open HEAD File", table: "Git"), action: openHead)
        }
        if showOpenFile || (!multipleSelection && openHead != nil) {
            Divider()
        }
        if !multipleSelection || canBatchOperate {
            Button(kind.indexActionTitle, action: kind == .staged ? unstage : stage)
                .disabled(disabled)
            if kind == .unstaged {
                if canDiscard {
                    Button(!multipleSelection && entry.isWorktreeRename
                           ? String(localized: "Undo Rename…", table: "Sidebar")
                           : String(localized: "Discard Changes…", table: "Sidebar"), action: discard)
                        .disabled(disabled)
                }
                if !multipleSelection, let ignore {
                    Button(String(localized: "Add to .gitignore", table: "Git"), action: ignore)
                        .disabled(disabled)
                }
            }
            if hasPath || canRevealInFinder { Divider() }
        }
        if let pathActions, hasPath {
            if !multipleSelection {
                Button(String(localized: "Reveal in File Manager", table: "Interface"), action: revealInFiles)
            }
        }
        if canRevealInFinder {
            Button(String(localized: "Reveal in Finder", table: "Sidebar")) {
                let paths = finderPaths()
                guard !paths.isEmpty else { return }
                NSWorkspace.shared.activateFileViewerSelecting(paths.map { URL(fileURLWithPath: $0) })
            }
            .keyboardShortcut(AppSettings.shared.shortcut(for: .revealInFinder))
        }
        if let pathActions, hasPath { pathActions.copyPathMenu(multiple: multipleSelection) }
    }
}

private extension GitEntryRow.Kind {
    func inlineActions(
        canDiscard: Bool,
        isStageLoading: Bool, isUnstageLoading: Bool, isDiscardLoading: Bool,
        stage: @escaping () -> Void, unstage: @escaping () -> Void, discard: @escaping () -> Void
    ) -> [PanelInlineActions.Action] {
        switch self {
        case .merge, .staged:
            return [.init(systemImage: self == .staged ? "minus" : "plus", help: indexActionTitle,
                          isLoading: self == .staged ? isUnstageLoading : isStageLoading,
                          perform: self == .staged ? unstage : stage)]
        case .unstaged:
            let index = PanelInlineActions.Action(systemImage: "plus", help: indexActionTitle,
                                                  isLoading: isStageLoading, perform: stage)
            guard canDiscard else { return [index] }
            return [
                .init(systemImage: "arrow.uturn.backward",
                      help: String(localized: "Discard Changes", table: "Sidebar"),
                      isLoading: isDiscardLoading, perform: discard),
                index,
            ]
        }
    }
}

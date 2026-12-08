import SwiftUI

@Observable
final class GitWorktreeTargetPicker {
    let targets: [GitStatusModel.WorktreeTarget]
    let currentPath: String
    var index = 0

    init(_ targets: [GitStatusModel.WorktreeTarget], currentPath: String) {
        precondition(!targets.isEmpty)
        self.targets = targets
        self.currentPath = currentPath
    }

    var selected: GitStatusModel.WorktreeTarget { targets[index] }
    var solePath: String? {
        guard targets.count == 1 else { return nil }
        return targets[0].worktree?.path ?? currentPath
    }

    func title(for target: GitStatusModel.WorktreeTarget) -> String {
        switch target {
        case .current:
            String(localized: "Current Worktree", table: "Git") + " — " + currentPath
        case .worktree(let location):
            (location.branch ?? String(localized: "Detached HEAD", table: "Git")) + " — " + location.path
        }
    }

    @ViewBuilder var view: some View {
        @Bindable var picker = self
        if targets.count > 1 {
            Picker(selection: $picker.index) {
                ForEach(targets.indices, id: \.self) { index in
                    Text(verbatim: self.title(for: self.targets[index])).tag(index)
                }
            } label: { Text("Target Worktree", tableName: "Git") }
                .accessibilityIdentifier("bailey.git.target-worktree")
        }
    }
}

@Observable
final class GitCommitDialog {
    let action: GitStatusModel.CommitAction
    let worktree: GitWorktreeTargetPicker
    let commit: GitStatusModel.RecentCommit
    let target: GitStatusModel.ActionTarget
    var parent = 1
    var recordOrigin = false
    var noCommit = false
    var noFastForward: Bool
    var squash = false
    var alwaysAccept = false
    var interactive = false
    var ignoreDate = true
    var resetMode: GitStatusModel.ResetMode = .mixed

    init(action: GitStatusModel.CommitAction, commit: GitStatusModel.RecentCommit,
         target: GitStatusModel.ActionTarget, worktrees: [GitStatusModel.WorktreeTarget]) {
        self.action = action
        self.commit = commit
        self.target = target
        worktree = GitWorktreeTargetPicker(worktrees, currentPath: target.repository)
        noFastForward = action == .merge
    }

    var isDestructive: Bool { action == .reset || action == .rebase || action == .drop }
    var detail: String {
        let context = (worktree.solePath.map {
            String(localized: "Repository \(target.scope): \($0)", table: "Git") + "\n"
        } ?? "") + String(localized: "Commit \(commit.shortHash): \(commit.subject)", table: "Git")
        let note: String
        switch action {
        case .checkout: note = String(localized: "Checkout leaves you in detached HEAD. Create a branch to keep new commits.", table: "Git")
        case .merge: note = String(localized: "No Commit does not prevent a fast-forward when that is allowed.", table: "Git")
        case .rebase: note = String(localized: "Ignore Date applies only to non-interactive rebase.", table: "Git")
        case .reset: note = gitHardResetWarning
        case .drop: note = gitHistoryRewriteWarning
        case .cherryPick, .revert: return context
        }
        return context + "\n" + note
    }

    private var confirmTitle: String {
        switch action {
        case .checkout: String(localized: "Yes, Checkout", table: "Git")
        case .cherryPick: String(localized: "Yes, Cherry Pick", table: "Git")
        case .revert: String(localized: "Yes, Revert", table: "Git")
        case .merge: String(localized: "Yes, Merge", table: "Git")
        case .rebase: String(localized: "Yes, Rebase", table: "Git")
        case .reset: String(localized: "Yes, Reset", table: "Git")
        case .drop: String(localized: "Yes, Drop", table: "Git")
        }
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        @Bindable var form = self
        return GitDialogForm(title: action.title, detail: detail) {
            VStack(alignment: .leading, spacing: 8) {
                self.worktree.view
                switch self.action {
                case .checkout:
                    Toggle(isOn: $form.alwaysAccept) { Text("Always Accept", tableName: "Git") }
                case .cherryPick, .revert:
                    if self.commit.parentHashes.count > 1 {
                        Picker(selection: $form.parent) {
                            ForEach(self.commit.parentHashes.indices, id: \.self) { index in
                                Text(verbatim: "\(index + 1): \(self.commit.parentHashes[index].prefix(8))").tag(index + 1)
                            }
                        } label: { Text("Mainline Parent", tableName: "Git") }
                    }
                    if self.action == .cherryPick {
                        GitCherryPickOptions(recordOrigin: $form.recordOrigin, noCommit: $form.noCommit)
                    }
                case .merge:
                    Toggle(isOn: $form.noFastForward) {
                        Text("Create Commit Even If Fast-forward Is Possible", tableName: "Git")
                    }
                    Toggle(isOn: $form.squash) { Text("Squash Commits", tableName: "Git") }
                    Toggle(isOn: $form.noCommit) { Text("No Commit", tableName: "Git") }
                case .rebase:
                    Toggle(isOn: $form.interactive) { Text("Launch Interactive Rebase in New Terminal", tableName: "Git") }
                    Toggle(isOn: $form.ignoreDate) { Text("Ignore Date", tableName: "Git") }
                case .reset:
                    GitResetPicker(mode: $form.resetMode, modes: GitStatusModel.ResetMode.allCases)
                case .drop: EmptyView()
                }
            }
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(self.confirmTitle, kind: self.isDestructive ? .destructive : .confirm) { finish(submit) }
        }
    }
}

@Observable
final class GitBatchCommitDialog {
    let action: GitStatusModel.CommitBatchAction
    let worktree: GitWorktreeTargetPicker
    let detail: String
    var recordOrigin = false
    var noCommit = false

    init(action: GitStatusModel.CommitBatchAction, commits: [GitStatusModel.RecentCommit],
         target: GitStatusModel.ActionTarget, worktrees: [GitStatusModel.WorktreeTarget]) {
        precondition(commits.count >= 2)
        self.action = action
        worktree = GitWorktreeTargetPicker(worktrees, currentPath: target.repository)
        let summary = commits.prefix(5).map { "\($0.shortHash)  \($0.subject)" }.joined(separator: "\n")
        let remaining = commits.count > 5 ? "\n…" : ""
        let repository = worktree.solePath.map {
            String(localized: "Repository \(target.scope): \($0)", table: "Git") + "\n"
        } ?? ""
        detail = repository + String(localized: "Selected \(commits.count) commits", table: "Git")
            + "\n" + summary + remaining + (action == .drop ? "\n" + gitHistoryRewriteWarning : "")
    }

    var isDestructive: Bool { action == .drop }

    private var confirmTitle: String {
        switch action {
        case .cherryPick: String(localized: "Yes, Cherry Pick Selected", table: "Git")
        case .revert: String(localized: "Yes, Revert Selected", table: "Git")
        case .drop: String(localized: "Yes, Drop Selected", table: "Git")
        }
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        @Bindable var form = self
        return GitDialogForm(title: action.title, detail: detail) {
            VStack(alignment: .leading, spacing: 8) {
                self.worktree.view
                if self.action == .cherryPick {
                    GitCherryPickOptions(recordOrigin: $form.recordOrigin, noCommit: $form.noCommit)
                }
            }
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(self.confirmTitle, kind: self.isDestructive ? .destructive : .confirm) { finish(submit) }
        }
    }
}

@Observable
final class GitSquashDialog {
    let worktree: GitWorktreeTargetPicker
    let detail: String
    var message: String

    var commitMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    init(count: Int, suggestedMessage: String,
         target: GitStatusModel.ActionTarget, worktrees: [GitStatusModel.WorktreeTarget]) {
        precondition(count >= 2)
        worktree = GitWorktreeTargetPicker(worktrees, currentPath: target.repository)
        message = suggestedMessage
        let countLabel = String(localized: "Combine \(count) selected commits into one.", table: "Git",
                                comment: "Number of commits to rewrite.")
        detail = (worktree.solePath.map { $0 + "\n" } ?? "") + countLabel + "\n" + gitHistoryRewriteWarning
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        GitSquashForm(form: self, finish: finish, submit: submit)
    }
}

private struct GitSquashForm: View {
    @Bindable var form: GitSquashDialog
    @FocusState private var focused: Bool
    let finish: GitDialog.Finish
    let submit: @MainActor () -> Void

    var body: some View {
        GitDialogForm(title: String(localized: "Squash Selected Commits…", table: "Git"), detail: form.detail) {
            VStack(alignment: .leading, spacing: 8) {
                form.worktree.view
                Text("New Commit Message", tableName: "Git")
                TextEditor(text: $form.message)
                    .font(.system(.body, design: .monospaced))
                    .frame(height: 112)
                    .focused($focused)
                    .defaultFocus($focused, true)
                    .accessibilityLabel(Text("New Commit Message", tableName: "Git"))
                    .accessibilityIdentifier("bailey.git.squash.message")
            }
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(String(localized: "Yes, Squash", table: "Git"), kind: .destructive) {
                finish(submit)
            }
            .disabled(form.commitMessage.isEmpty)
        }
    }
}

private struct GitCherryPickOptions: View {
    @Binding var recordOrigin: Bool
    @Binding var noCommit: Bool

    var body: some View {
        Toggle(isOn: $recordOrigin) { Text("Record Origin", tableName: "Git") }
        Toggle(isOn: $noCommit) { Text("No Commit", tableName: "Git") }
    }
}

struct GitResetPicker: View {
    @Binding var mode: GitStatusModel.ResetMode
    let modes: [GitStatusModel.ResetMode]

    var body: some View {
        Picker(selection: $mode) {
            ForEach(modes, id: \.self) { mode in Text(verbatim: mode.title).tag(mode) }
        } label: { Text("Reset Mode", tableName: "Git") }
    }
}

private var gitHistoryRewriteWarning: String {
    String(localized: "This rewrites local history. Remote branches and tags are not force-pushed.", table: "Git")
}

var gitHardResetWarning: String {
    String(localized: "Hard permanently overwrites tracked files and may delete untracked paths obstructing their restoration. Ordinary untracked files are kept.", table: "Git")
}

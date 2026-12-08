import SwiftUI

@Observable
final class GitBranchDialog {
    enum Kind {
        case create(checkout: Bool)
        case rename
        case delete(remotes: [String])
        case push(remotes: [String], preferred: String?)
        case remoteCheckout
        case remoteFetch
        case remotePull
    }

    let kind: Kind
    let title: String
    let detail: String
    var name: String
    var checkout = false
    var forceDelete = false
    var deleteRemotes = false
    var setUpstream = true
    var forceFetch = false
    var noFastForward = false
    var squash = false
    var pushMode: GitStatusModel.BranchPushMode = .normal
    var remoteSelection: Set<String> = []

    init(kind: Kind, title: String, detail: String, initialName: String = "") {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.name = initialName
        switch kind {
        case .create(let checkout): self.checkout = checkout
        case .push(let remotes, let preferred):
            if let preferred, remotes.contains(preferred) { remoteSelection.insert(preferred) }
        default: break
        }
    }

    var selectedRemotes: [String] {
        guard case .push(let remotes, _) = kind else { return [] }
        return remotes.filter { remoteSelection.contains($0) }
    }

    var canConfirm: Bool {
        switch kind {
        case .create, .rename, .remoteCheckout:
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .push: return !selectedRemotes.isEmpty
        default: return true
        }
    }

    var isDestructive: Bool {
        switch kind {
        case .delete: true
        case .push: pushMode != .normal
        case .remoteFetch: forceFetch
        default: false
        }
    }

    private var confirmTitle: String {
        switch kind {
        case .create: String(localized: "Create Branch", table: "Git")
        case .rename: String(localized: "Rename Branch", table: "Git")
        case .delete: String(localized: "Yes, Delete", table: "Git")
        case .push: String(localized: "Yes, Push", table: "Git")
        case .remoteCheckout: String(localized: "Checkout Branch", table: "Git")
        case .remoteFetch: String(localized: "Yes, Fetch", table: "Git")
        case .remotePull: String(localized: "Yes, Pull", table: "Git")
        }
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        let message = if case .push(let remotes, _) = kind, remotes.isEmpty {
            String(localized: "No Git remote is configured", table: "Git")
        } else { detail }
        return GitDialogForm(title: title, detail: message) {
            self.controls
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(self.confirmTitle, kind: self.isDestructive ? .destructive : .confirm) { finish(submit) }
                .disabled(!self.canConfirm)
        }
    }

    @ViewBuilder private var controls: some View {
        @Bindable var form = self
        VStack(alignment: .leading, spacing: 8) {
            switch kind {
            case .create, .rename, .remoteCheckout:
                let title = String(localized: "Branch name", table: "Sidebar")
                Text(verbatim: title)
                GitDialogField(label: title, text: $form.name)
                if case .create = kind {
                    Toggle(isOn: $form.checkout) { Text("Check out", tableName: "Git") }
                }
            case .remoteFetch:
                Toggle(isOn: $form.forceFetch) { Text("Force Fetch", tableName: "Git") }
            case .remotePull:
                Toggle(isOn: $form.noFastForward) {
                    Text("Create New Commit Even If Fast-Forward", tableName: "Git")
                }
                Toggle(isOn: $form.squash) { Text("Squash", tableName: "Git") }
            case .delete(let remotes):
                Toggle(isOn: $form.forceDelete) { Text("Force Delete", tableName: "Git") }
                if !remotes.isEmpty {
                    Toggle(isOn: $form.deleteRemotes) { Text("Delete on Remote(s)", tableName: "Git") }
                    Text(verbatim: remotes.joined(separator: ", ")).foregroundStyle(.secondary)
                }
            case .push(let remotes, _):
                if !remotes.isEmpty {
                    Toggle(isOn: $form.setUpstream) { Text("Set Upstream", tableName: "Git") }
                    Picker(selection: $form.pushMode) {
                        Text("Normal", tableName: "Git").tag(GitStatusModel.BranchPushMode.normal)
                        Text("Force With Lease", tableName: "Git").tag(GitStatusModel.BranchPushMode.forceWithLease)
                        Text("Force", tableName: "Git").tag(GitStatusModel.BranchPushMode.force)
                    } label: { Text("Push Mode", tableName: "Git") }
                    GitDialogRemoteOptions(remotes: remotes, selected: $form.remoteSelection)
                }
            }
        }
    }
}

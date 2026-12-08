import SwiftUI

@Observable
final class GitStashDialog {
    let action: GitStatusModel.StashAction
    let detail: String
    var reinstateIndex = false
    var name = ""

    init(action: GitStatusModel.StashAction, stash: GitStatusModel.Stash,
         target: GitStatusModel.ActionTarget) {
        self.action = action
        let summary = String(localized: "Repository \(target.scope): \(target.repository)", table: "Git")
            + "\n" + stash.selector + ": " + stash.message + "\n" + stash.oid
        detail = action == .branch ? summary + "\n" + String(localized:
            "Checkout a new branch, restore this stash and remove it on success.", table: "Git") : summary
    }

    var isDestructive: Bool { action != .apply }
    var canConfirm: Bool { action != .branch || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var confirmTitle: String {
        switch action {
        case .apply: String(localized: "Yes, Apply Stash", table: "Git")
        case .pop: String(localized: "Yes, Pop Stash", table: "Git")
        case .branch: String(localized: "Create Branch", table: "Git")
        case .drop: String(localized: "Yes, Drop", table: "Git")
        }
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        @Bindable var form = self
        return GitDialogForm(title: action.title, detail: detail) {
            switch self.action {
            case .apply, .pop:
                Toggle(isOn: $form.reinstateIndex) { Text("Reinstate Index", tableName: "Git") }
            case .branch:
                GitDialogField(label: String(localized: "Branch Name", table: "Git"), text: $form.name)
            case .drop: EmptyView()
            }
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(self.confirmTitle, kind: self.isDestructive ? .destructive : .confirm) { finish(submit) }
                .disabled(!self.canConfirm)
        }
    }
}

import SwiftUI

@Observable
final class GitUncommittedDialog {
    enum Action { case stash, reset, clean }
    let action: Action
    let target: GitStatusModel.ActionTarget
    var message = ""
    var includeUntracked = true
    var directories = true
    var resetMode: GitStatusModel.ResetMode = .mixed

    init(action: Action, target: GitStatusModel.ActionTarget) {
        self.action = action
        self.target = target
    }

    var isDestructive: Bool { action != .stash }

    private var title: String {
        switch action {
        case .stash: String(localized: "Stash…", table: "Git")
        case .reset: String(localized: "Reset…", table: "Git")
        case .clean: String(localized: "Clean…", table: "Git")
        }
    }

    private var confirmTitle: String {
        switch action {
        case .stash: String(localized: "Yes, Stash", table: "Git")
        case .reset: String(localized: "Yes, Reset", table: "Git")
        case .clean: String(localized: "Yes, Clean", table: "Git")
        }
    }

    var detail: String {
        let repository = String(localized: "Repository \(target.scope): \(target.repository)", table: "Git")
        switch action {
        case .stash: return repository
        case .reset: return repository + "\n" + gitHardResetWarning
        case .clean: return repository + "\n" + String(localized:
            "Permanently delete untracked files, including directories when selected. Ignored files are kept. This does not move files to the Trash.", table: "Git")
        }
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        @Bindable var form = self
        return GitDialogForm(title: title, detail: detail) {
            VStack(alignment: .leading, spacing: 8) {
                switch self.action {
                case .stash:
                    GitDialogField(label: String(localized: "Message (optional)", table: "Git"), text: $form.message)
                    Toggle(isOn: $form.includeUntracked) { Text("Include Untracked Files", tableName: "Git") }
                case .reset:
                    GitResetPicker(mode: $form.resetMode, modes: [.mixed, .hard])
                case .clean:
                    Toggle(isOn: $form.directories) { Text("Clean Untracked Directories", tableName: "Git") }
                }
            }
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(self.confirmTitle, kind: self.isDestructive ? .destructive : .confirm) { finish(submit) }
        }
    }
}

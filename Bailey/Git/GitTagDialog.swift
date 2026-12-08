import SwiftUI

@Observable
final class GitTagDialog {
    enum Kind {
        case create(remotes: [String])
        case delete(remotes: [String])
        case push(remotes: [String], preferred: String?)
    }

    let kind: Kind
    let title: String?
    let detail: String?
    var name: String
    var pushOnCreate = false
    var selectedRemote: String?
    var remoteSelection: Set<String> = []

    init(kind: Kind, title: String? = nil, detail: String? = nil,
         initialName: String = "", initialRemote: String? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.name = initialName
        switch kind {
        case .create(let remotes):
            selectedRemote = initialRemote.flatMap { remotes.contains($0) ? $0 : nil }
            pushOnCreate = selectedRemote != nil
        case .push(let remotes, let preferred):
            if let preferred, remotes.contains(preferred) { remoteSelection.insert(preferred) }
        case .delete: break
        }
    }

    var creationRemote: String? {
        guard pushOnCreate, case .create(let remotes) = kind else { return nil }
        if remotes.count == 1 { return remotes.first }
        return selectedRemote.flatMap { remotes.contains($0) ? $0 : nil }
    }

    var selectedPushRemotes: [String] {
        guard case .push(let remotes, _) = kind else { return [] }
        return remotes.count == 1 ? remotes : remotes.filter { remoteSelection.contains($0) }
    }

    var canConfirm: Bool {
        switch kind {
        case .create:
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (!pushOnCreate || creationRemote != nil)
        case .delete: true
        case .push: !selectedPushRemotes.isEmpty
        }
    }

    var isDestructive: Bool {
        if case .delete = kind { true } else { false }
    }

    private var confirmTitle: String {
        switch kind {
        case .create: String(localized: "Add Tag", table: "Git")
        case .delete: String(localized: "Yes, Delete", table: "Git")
        case .push: String(localized: "Yes, Push", table: "Git")
        }
    }

    func view(finish: @escaping GitDialog.Finish, submit: @escaping @MainActor () -> Void) -> some View {
        let detail: String? = if case .push(let remotes, _) = kind, remotes.isEmpty {
            String(localized: "No Git remote is configured", table: "Git")
        } else { self.detail }
        return GitDialogForm(title: title, detail: detail) {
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
            case .create(let remotes):
                let label = String(localized: "Tag name", table: "Git")
                Text(verbatim: label)
                GitDialogField(label: label, text: $form.name)
                if !remotes.isEmpty {
                    Toggle(isOn: $form.pushOnCreate) { Text("Push to Remote", tableName: "Git") }
                    if pushOnCreate && remotes.count > 1 {
                        Picker(selection: $form.selectedRemote) {
                            ForEach(remotes, id: \.self) { remote in
                                Text(verbatim: remote).tag(Optional(remote))
                            }
                        } label: { Text("Remotes", tableName: "Git") }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                    }
                }
            case .delete(let remotes):
                deleteRemoteControl(remotes)
            case .push(let remotes, _):
                if remotes.count > 1 {
                    GitDialogRemoteOptions(remotes: remotes, selected: $form.remoteSelection)
                }
            }
        }
    }

    @ViewBuilder private func deleteRemoteControl(_ remotes: [String]) -> some View {
        @Bindable var form = self
        if remotes.count == 1, let remote = remotes.first {
            Toggle(isOn: Binding(
                get: { self.selectedRemote == remote },
                set: { self.selectedRemote = $0 ? remote : nil }
            )) { Text("Also Delete on Remote", tableName: "Git") }
        } else if remotes.count > 1 {
            Picker(selection: $form.selectedRemote) {
                Text("Don't Delete on Any Remote", tableName: "Git").tag(nil as String?)
                ForEach(remotes, id: \.self) { remote in Text(verbatim: remote).tag(Optional(remote)) }
            } label: { Text("Delete on Remote", tableName: "Git") }
        }
    }
}

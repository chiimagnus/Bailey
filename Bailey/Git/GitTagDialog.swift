import SwiftUI

@Observable
final class GitTagDialog {
    enum Kind {
        case create(remotes: [String])
        case delete(remotes: [String])
        case push(remotes: [String], preferred: String?)
    }

    let kind: Kind
    let title: String
    let detail: String
    var name: String
    var selectedType: GitStatusModel.TagType
    var message: String
    var selectedRemote: String?
    var remoteSelection: Set<String> = []

    init(kind: Kind, title: String, detail: String,
         initialName: String = "", initialType: GitStatusModel.TagType = .annotated,
         initialMessage: String = "", initialRemote: String? = nil) {
        self.kind = kind
        self.title = title
        self.detail = detail
        self.name = initialName
        self.selectedType = initialType
        self.message = initialMessage
        switch kind {
        case .create(let remotes):
            selectedRemote = initialRemote.flatMap { remotes.contains($0) ? $0 : nil }
        case .push(let remotes, let preferred):
            if let preferred, remotes.contains(preferred) { remoteSelection.insert(preferred) }
        case .delete: break
        }
    }

    var selectedPushRemotes: [String] {
        guard case .push(let remotes, _) = kind else { return [] }
        return remotes.count == 1 ? remotes : remotes.filter { remoteSelection.contains($0) }
    }

    var canConfirm: Bool {
        switch kind {
        case .create: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        let detail = if case .push(let remotes, _) = kind, remotes.isEmpty {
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
                Picker(selection: $form.selectedType) {
                    Text("Annotated", tableName: "Git").tag(GitStatusModel.TagType.annotated)
                    Text("Lightweight", tableName: "Git").tag(GitStatusModel.TagType.lightweight)
                } label: { Text("Tag Type", tableName: "Git") }
                Group {
                    Text("Tag Message", tableName: "Git")
                    TextEditor(text: $form.message)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 74)
                        .accessibilityLabel(Text("Tag Message", tableName: "Git"))
                }
                .disabled(self.selectedType != .annotated)
                remoteControl(remotes, label: String(localized: "Push to Remote", table: "Git"),
                              toggle: String(localized: "Push to Remote", table: "Git"),
                              none: String(localized: "Don't Push to Any Remote", table: "Git"))
            case .delete(let remotes):
                remoteControl(remotes, label: String(localized: "Delete on Remote", table: "Git"),
                              toggle: String(localized: "Also Delete on Remote", table: "Git"),
                              none: String(localized: "Don't Delete on Any Remote", table: "Git"))
            case .push(let remotes, _):
                if remotes.count > 1 {
                    GitDialogRemoteOptions(remotes: remotes, selected: $form.remoteSelection)
                }
            }
        }
    }

    @ViewBuilder private func remoteControl(
        _ remotes: [String], label: String, toggle: String, none: String
    ) -> some View {
        @Bindable var form = self
        if remotes.count == 1, let remote = remotes.first {
            Toggle(isOn: Binding(
                get: { self.selectedRemote == remote },
                set: { self.selectedRemote = $0 ? remote : nil }
            )) { Text(verbatim: toggle) }
        } else if remotes.count > 1 {
            Picker(label, selection: $form.selectedRemote) {
                Text(verbatim: none).tag(nil as String?)
                ForEach(remotes, id: \.self) { remote in Text(verbatim: remote).tag(Optional(remote)) }
            }
        }
    }
}

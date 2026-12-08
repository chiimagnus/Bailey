import SwiftUI

/// The Git panel owns presentation and its originating window. Run the chosen action
/// after dismissal so retries or native save panels can use that same window.
struct GitDialog: Identifiable {
    typealias Finish = (@escaping @MainActor () -> Void) -> Void

    let id = UUID()
    let content: (@escaping Finish) -> AnyView

    init<Content: View>(@ViewBuilder content: @escaping (@escaping Finish) -> Content) {
        self.content = { finish in AnyView(content(finish)) }
    }
}

struct GitDialogForm<Controls: View, Actions: View>: View {
    let title: String?
    let detail: String?
    @ViewBuilder let controls: () -> Controls
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let title {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title).font(.headline).accessibilityAddTraits(.isHeader)
                    if let detail {
                        Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            controls()
            ConfirmationActions { actions() }
        }
        .toggleStyle(.checkbox)
        .pickerStyle(.menu)
        .padding(20)
        .frame(idealWidth: 420)
        .presentationSizing(.fitted)
    }
}

struct GitDialogValueForm<Value, Controls: View>: View {
    let title: String
    let detail: String
    let confirmTitle: String
    @State var value: Value
    let finish: GitDialog.Finish
    @ViewBuilder let controls: (Binding<Value>) -> Controls
    let submit: @MainActor (Value) -> Void

    var body: some View {
        GitDialogForm(title: title, detail: detail) {
            controls($value)
        } actions: {
            ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel) { finish({}) }
            ConfirmationButton(confirmTitle, kind: .confirm) {
                let selectedValue = value
                finish { submit(selectedValue) }
            }
        }
    }
}

struct GitDialogField: View {
    let label: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextField(label, text: $text)
            .focused($focused)
            .defaultFocus($focused, true)
    }
}

struct GitDialogRemoteOptions: View {
    let remotes: [String]
    @Binding var selected: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Remotes", tableName: "Git")
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(remotes, id: \.self) { remote in
                        Toggle(isOn: Binding(
                            get: { selected.contains(remote) },
                            set: { if $0 { selected.insert(remote) } else { selected.remove(remote) } }
                        )) { Text(verbatim: remote) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(160, CGFloat(remotes.count) * 23))
        }
    }
}

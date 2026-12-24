import Accessibility
import SwiftUI

struct TunnelSettingsView: View {
    let copyText: (String) -> Void
    @Environment(\.dockMetrics) private var metrics

    @ObservedObject private var manager = TunnelManager.shared
    @State private var selection: UUID?
    @State private var editor: EditorTarget?
    @State private var conflict: String?

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let existing: TunnelDefinition?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Table(manager.tunnels, selection: $selection) {
                TableColumn("") { tunnel in
                    Toggle(String(localized: "Keep \(tunnel.name) open", table: "Workspace"),
                           isOn: Binding(
                            get: { self.tunnel(tunnel.id)?.isEnabled ?? false },
                            set: { setEnabled($0, for: tunnel.id) }
                           ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                }
                .width(30)
                TableColumn(String(localized: "Forward", table: "Workspace")) { tunnel in
                    VStack(alignment: .leading) {
                        Text(tunnel.name)
                        Text(tunnel.routeDescription)
                            .foregroundStyle(.secondary)
                            .panelFont(size: 11)
                    }
                    .lineLimit(1)
                    .tooltip("\(tunnel.name)\n\(tunnel.routeDescription)")
                }
                .width(min: 120, ideal: 240)
                TableColumn(String(localized: "Status", table: "Workspace")) { tunnel in
                    status(for: tunnel)
                }
                .width(min: 88, ideal: 105, max: 132)
            }
            .scrollContentBackground(.hidden)
            .frame(height: 142 * metrics.scale)
            .accessibilityLabel(String(localized: "Saved port forwards", table: "Workspace"))
            .overlay {
                if manager.tunnels.isEmpty {
                    Text(String(localized: "No saved forwards. Click + to add one.", table: "Workspace"))
                        .panelFont(size: 12)
                        .foregroundStyle(.secondary)
                }
            }
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let id = ids.first, let tunnel = tunnel(id) {
                    Button(tunnel.direction == .local
                           ? String(localized: "Copy Local Address", table: "Workspace")
                           : String(localized: "Copy Remote Address", table: "Workspace")) {
                        if let current = self.tunnel(id) { copyText(current.listenAddress) }
                    }
                    if tunnel.isEnabled {
                        Button(String(localized: "Reconnect", table: "Workspace")) { manager.restart(id: id) }
                    }
                    Divider()
                    Button(String(localized: "Edit…", table: "Workspace")) { edit(id) }
                    Button(String(localized: "Delete", table: "Workspace"), role: .destructive) { remove(id) }
                }
            } primaryAction: { ids in
                if let id = ids.first { edit(id) }
            }

            ControlGroup {
                Button {
                    editor = EditorTarget(existing: nil)
                } label: {
                    Label(String(localized: "Add forward", table: "Workspace"), systemImage: "plus")
                }
                .accessibilityIdentifier("bailey.settings.tunnels.add")
                Button {
                    if let selection { remove(selection) }
                } label: {
                    Label(String(localized: "Remove forward", table: "Workspace"), systemImage: "minus")
                }
                .tooltip(String(localized: "Remove selected forward", table: "Workspace"))
                .disabled(selection.flatMap(tunnel) == nil)
            }
            .labelStyle(.iconOnly)

        }
        .sheet(item: $editor) { target in
            TunnelEditor(existing: target.existing, manager: manager) { saved in
                if target.existing == nil { manager.add(saved) }
                else { manager.update(saved) }
                selection = saved.id
                editor = nil
            }
            .systemPresentationTypography()
        }
        .alert(
            conflict ?? "",
            isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(String(localized: "Turn that forward off or give this one a different port.", table: "Workspace"))
        }
    }

    private func tunnel(_ id: UUID) -> TunnelDefinition? {
        manager.tunnels.first { $0.id == id }
    }

    private func edit(_ id: UUID) {
        guard let current = tunnel(id) else { return }
        editor = EditorTarget(existing: current)
    }

    private func remove(_ id: UUID) {
        manager.remove(id: id)
        if selection == id { selection = nil }
    }

    private func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let current = tunnel(id) else { return }
        if enabled, let other = manager.conflict(with: current) {
            conflict = Self.conflictMessage(for: current, with: other)
            return
        }
        manager.setEnabled(enabled, id: id)
    }

    @ViewBuilder
    private func status(for tunnel: TunnelDefinition) -> some View {
        if !tunnel.isEnabled {
            Text(String(localized: "Off", table: "Workspace"))
        } else {
            switch manager.state(for: tunnel.id) {
            case .stopped: Text(String(localized: "Stopped", table: "Workspace"))
            case .connecting: Text(String(localized: "Connecting…", table: "Workspace"))
            case .up: Text(String(localized: "Connected", table: "Workspace"))
            case .failed(let message, let retryAt):
                VStack(alignment: .leading) {
                    Text(String(localized: "Failed", table: "Workspace"))
                    if let retryAt {
                        TimelineView(.periodic(from: .now, by: 1)) { time in
                            let seconds = max(0, Int(retryAt.timeIntervalSince(time.date).rounded(.up)))
                            Text(String(localized: "retrying in \(String(seconds)) s", table: "Workspace"))
                                .panelFont(size: 11)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .tooltip(message)
                .accessibilityElement(children: .combine)
                .accessibilityHint(message)
            }
        }
    }

    fileprivate static func conflictMessage(for tunnel: TunnelDefinition, with other: TunnelDefinition) -> String {
        switch tunnel.direction {
        case .local:
            String(localized: "Local port \(String(tunnel.localPort)) is already used by “\(other.name)”.", table: "Workspace")
        case .remote:
            String(localized: "Port \(String(tunnel.remotePort)) on \(tunnel.host) is already used by “\(other.name)”.", table: "Workspace")
        }
    }
}

private struct TunnelEditor: View {
    let manager: TunnelManager
    let onSave: (TunnelDefinition) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?
    @State private var draft: TunnelDefinition
    @State private var remotePort: String
    @State private var localPort: String
    @State private var localPortEdited: Bool
    @State private var problem: String?
    private let initialFocus: Field

    private enum Field: Hashable { case name, host }

    init(existing: TunnelDefinition?, manager: TunnelManager, onSave: @escaping (TunnelDefinition) -> Void) {
        self.manager = manager
        self.onSave = onSave
        initialFocus = existing == nil ? .host : .name
        _draft = State(initialValue: existing ?? TunnelDefinition(
            name: "", host: "", localPort: 0, remotePort: 0, isEnabled: true))
        _remotePort = State(initialValue: existing.map { String($0.remotePort) } ?? "")
        _localPort = State(initialValue: existing.map { String($0.localPort) } ?? "")
        _localPortEdited = State(initialValue: existing != nil)
    }

    var body: some View {
        Form {
            TextField(String(localized: "Name:", table: "Workspace"), text: $draft.name,
                      prompt: Text(String(localized: "A1 desktop", table: "Workspace")))
                .focused($focus, equals: .name)
            Picker(selection: $draft.direction) {
                Text(String(localized: "Reach a remote port from this Mac", table: "Workspace")).tag(TunnelDirection.local)
                Text(String(localized: "Let the remote machine reach this Mac", table: "Workspace")).tag(TunnelDirection.remote)
            } label: {
                SettingsInfoLabel(
                    String(localized: "Direction:", table: "Workspace"),
                    description: String(localized: "To reach this Mac's own ssh, turn on Remote Login in System Settings → General → Sharing.", table: "Workspace")
                )
            }
            if draft.direction == .remote {
                Text(String(localized: "Anything that can reach that port on the remote machine reaches this Mac through it.", table: "Workspace"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            TextField(String(localized: "SSH host:", table: "Workspace"), text: $draft.host,
                      prompt: Text(String(localized: "oracle or user@host", table: "Workspace")))
                .focused($focus, equals: .host)
                .accessibilityIdentifier("bailey.settings.tunnels.host")
            if draft.direction == .local {
                TextField(String(localized: "Remote host:", table: "Workspace"), text: $draft.remoteHost)
            }
            TextField(String(localized: "Remote port:", table: "Workspace"), text: $remotePort,
                      prompt: Text(draft.direction == .local ? "3389" : "2222"))
                .accessibilityIdentifier("bailey.settings.tunnels.remotePort")
            if draft.direction == .remote {
                TextField(String(localized: "Local host:", table: "Workspace"), text: $draft.localHost)
            }
            TextField(String(localized: "Local port:", table: "Workspace"),
                      text: Binding(get: { localPort }, set: {
                          localPort = $0
                          localPortEdited = !$0.isEmpty
                      }), prompt: Text(draft.direction == .local
                          ? String(localized: "Same as remote", table: "Workspace") : "22"))
            Toggle(String(localized: "Keep this forward open", table: "Workspace"), isOn: $draft.isEnabled)
                .accessibilityIdentifier("bailey.settings.tunnels.enabled")
            if let problem {
                Text(problem)
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel", table: "Workspace"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save", table: "Workspace"), action: save)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .frame(width: 510)
        .defaultFocus($focus, initialFocus)
        .onChange(of: remotePort) { _, value in
            if !localPortEdited, draft.direction == .local, let port = Int(value),
               TunnelDefinition.localPortRange.contains(port) {
                localPort = String(port)
            }
        }
    }

    private func save() {
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespaces) }
        guard let remote = Int(trimmed(remotePort)) else {
            return show(String(localized: "Enter the remote port as a number.", table: "Workspace"))
        }
        let localText = trimmed(localPort)
        guard let local = localText.isEmpty ? remote : Int(localText) else {
            return show(String(localized: "Enter the local port as a number.", table: "Workspace"))
        }
        var saved = draft
        saved.host = trimmed(draft.host)
        saved.name = trimmed(draft.name)
        if saved.name.isEmpty { saved.name = "\(saved.host):\(remote)" }
        saved.localHost = trimmed(draft.localHost)
        saved.remoteHost = trimmed(draft.remoteHost)
        saved.localPort = local
        saved.remotePort = remote
        if let problem = saved.validationProblem { return show(problem) }
        if saved.isEnabled, let other = manager.conflict(with: saved) {
            return show(TunnelSettingsView.conflictMessage(for: saved, with: other))
        }
        onSave(saved)
    }

    private func show(_ problem: String) {
        self.problem = problem
        var announcement = AttributedString(problem)
        announcement.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(announcement).post()
    }
}

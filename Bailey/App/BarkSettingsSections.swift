import Observation
import SwiftUI

@Observable
final class BarkSettingsState {
    var barkURLInput = ""
    private(set) var barkDestinations: [BarkDestination] = []
    private(set) var barkBusy = true
    private var barkLoaded = false
    private(set) var barkStatus: String?

    func loadIfNeeded() async {
        guard !barkLoaded else { return }
        barkLoaded = true
        do {
            barkDestinations = try await Task.detached(priority: .utility) {
                try BarkPushService.destinations()
            }.value
            barkStatus = nil
        } catch {
            barkStatus = String(localized: "Could not access Bark URLs in Keychain", table: "Settings")
        }
        barkBusy = false
    }

    func addBarkDestination() {
        let input = barkURLInput
        barkBusy = true
        barkStatus = nil
        Task {
            do {
                let updated = try await Task.detached(priority: .utility) {
                    try BarkPushService.add(input)
                }.value
                if let updated {
                    barkDestinations = updated
                    barkURLInput = ""
                } else {
                    barkStatus = String(localized: "Bark URL already exists", table: "Settings")
                }
            } catch {
                barkStatus = String(localized: "Could not save Bark URL", table: "Settings")
            }
            barkBusy = false
        }
    }

    func removeBarkDestination(_ destination: BarkDestination) {
        barkBusy = true
        barkStatus = nil
        Task {
            do {
                barkDestinations = try await Task.detached(priority: .utility) {
                    try BarkPushService.remove(destination)
                }.value
            } catch {
                barkStatus = String(localized: "Could not remove Bark URL", table: "Settings")
            }
            barkBusy = false
        }
    }

    func sendBarkTest() {
        barkBusy = true
        barkStatus = nil
        let message = String(localized: "Test notification from Bailey", table: "Settings")
        Task {
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await BarkPushService.sendConfigured(title: "Bailey", message: message)
                }.value
                barkStatus = String(
                    localized: "Bark accepted \(result.accepted) of \(result.total) pushes",
                    table: "Settings"
                )
            } catch {
                barkStatus = String(localized: "Could not send the test notification", table: "Settings")
            }
            barkBusy = false
        }
    }
}

struct BarkSettingsSections: View {
    @Bindable var state: BarkSettingsState

    var body: some View {
        Section {
            Text(String(localized: "Messages may contain sensitive terminal output.", table: "Settings"))
                .panelFont(size: 12)
                .foregroundStyle(.secondary)
            HStack {
                SecureField(String(localized: "Bark push URL or device key", table: "Settings"), text: $state.barkURLInput)
                    .accessibilityIdentifier("bailey.settings.bark.destination")
                Button(String(localized: "Add", table: "Settings")) { state.addBarkDestination() }
                    .disabled(state.barkBusy || BarkDestination(state.barkURLInput) == nil)
            }
            .disabled(BaileyInstanceMode.isIsolated)
            ForEach(state.barkDestinations) { destination in
                HStack {
                    Text(verbatim: destination.displayName)
                    Spacer()
                    Button(String(localized: "Remove", table: "Settings")) {
                        state.removeBarkDestination(destination)
                    }
                    .disabled(state.barkBusy)
                    .accessibilityLabel(
                        String(localized: "Remove \(destination.displayName)", table: "Settings")
                    )
                }
            }
            HStack {
                Spacer()
                Button(String(localized: "Send Test Notification", table: "Settings")) { state.sendBarkTest() }
                    .disabled(state.barkDestinations.isEmpty || state.barkBusy)
            }
            if BaileyInstanceMode.isIsolated {
                Text(String(localized: "Device configuration and delivery are disabled in isolated test sessions.", table: "Settings"))
                    .panelFont(size: 12)
                    .foregroundStyle(.secondary)
            }
            if let status = state.barkStatus {
                Text(verbatim: status).panelFont(size: 12).foregroundStyle(.secondary)
            }
        } header: {
            SettingsInfoLabel(
                String(localized: "Phone Notifications", table: "Settings"),
                description: String(localized: "Codex and other terminal notifications are sent to every Bark destination.", table: "Settings")
            )
        }
        .task {
            await state.loadIfNeeded()
        }
    }
}

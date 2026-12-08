import SwiftUI

/// Shared keyboard badge for an alert button; the button owns the actual shortcut.
struct ConfirmationKeycap: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.primary.opacity(0.65))
            .padding(.horizontal, 3)
            .frame(minWidth: 20, minHeight: 20)
            .background(Color.primary.opacity(0.10), in: .rect(cornerRadius: 5))
            .accessibilityHidden(true)
    }
}

/// A fitted, window-owned SwiftUI sheet for destructive confirmation.
/// SwiftUI's macOS alert bridge drops the keycaps and can make a Command-Return button the default.
struct ConfirmationCard: View {
    let title: String
    var message: String? = nil
    let confirmTitle: String
    var canConfirm: Bool = true
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "trash")
                    .font(.title3)
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    if let message, !message.isEmpty {
                        Text(verbatim: message)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer(minLength: 0)
                Button(role: .cancel, action: cancel) {
                    buttonLabel(String(localized: "Cancel", table: "Sidebar"), keys: AlertShortcuts.cancellationKeys)
                }
                .keyboardShortcut(AlertShortcuts.cancel)
                .accessibilityLabel(String(localized: "Cancel", table: "Sidebar"))
                Button(role: .destructive, action: confirm) {
                    buttonLabel(confirmTitle, keys: AlertShortcuts.destructiveKeys)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(AlertShortcuts.destructive)
                .accessibilityLabel(confirmTitle)
                .disabled(!canConfirm)
            }
            .buttonStyle(.bordered)
        }
        .padding(20)
        .frame(width: 380)
        .presentationSizing(.fitted)
    }

    private func buttonLabel(_ title: String, keys: [String]) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: title)
            HStack(spacing: 2) {
                ForEach(keys, id: \.self) { ConfirmationKeycap(text: $0) }
            }
        }
    }
}

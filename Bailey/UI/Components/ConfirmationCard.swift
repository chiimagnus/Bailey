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

/// Standard confirmation actions stay together at the sheet's bottom trailing edge.
struct ConfirmationActions<Actions: View>: View {
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            actions()
        }
    }
}

struct ConfirmationButton: View {
    enum Kind {
        case cancel, secondary, confirm, destructive
    }

    let title: String
    let kind: Kind
    let action: () -> Void

    init(_ title: String, kind: Kind, action: @escaping () -> Void) {
        self.title = title
        self.kind = kind
        self.action = action
    }

    var body: some View {
        switch kind {
        case .cancel:
            Button(role: .cancel, action: action) { label(AlertShortcuts.cancellationKeys) }
                .buttonStyle(.bordered)
                .tint(Color.primary)
                .keyboardShortcut(AlertShortcuts.cancel)
                .accessibilityLabel(title)
        case .secondary:
            Button(action: action) { Text(verbatim: title) }
                .buttonStyle(.bordered)
                .tint(Color.primary)
        case .confirm:
            Button(action: action) { label(AlertShortcuts.confirmationKeys) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel(title)
        case .destructive:
            Button(role: .destructive, action: action) { label(AlertShortcuts.destructiveKeys) }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut(AlertShortcuts.destructive)
                .accessibilityLabel(title)
        }
    }

    private func label(_ keys: [String]) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: title)
            HStack(spacing: 2) {
                ForEach(keys, id: \.self) { ConfirmationKeycap(text: $0) }
            }
        }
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
            ConfirmationActions {
                ConfirmationButton(String(localized: "Cancel", table: "Sidebar"), kind: .cancel, action: cancel)
                ConfirmationButton(confirmTitle, kind: .destructive, action: confirm)
                    .disabled(!canConfirm)
            }
        }
        .padding(20)
        .frame(width: 380)
        .presentationSizing(.fitted)
    }
}

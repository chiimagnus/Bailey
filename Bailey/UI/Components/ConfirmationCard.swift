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

/// A fitted, window-owned SwiftUI sheet for a confirmation with no editable fields.
struct ConfirmationCard: View {
    let title: String
    var message: String? = nil
    let confirmTitle: String
    let destructive: Bool
    var canConfirm: Bool = true
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: destructive ? "trash" : "checkmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(destructive ? .red : .white)
                    .frame(width: 40, height: 40)
                    .background(.white.opacity(0.08), in: .rect(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title)
                        .font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let message, !message.isEmpty {
                        Text(verbatim: message)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Button(role: .cancel, action: cancel) {
                    buttonLabel(String(localized: "Cancel", table: "Sidebar"), keys: AlertShortcuts.cancellationKeys,
                                fill: .white.opacity(0.08))
                }
                .keyboardShortcut(AlertShortcuts.cancel)
                .accessibilityLabel(String(localized: "Cancel", table: "Sidebar"))
                Button(role: destructive ? .destructive : nil, action: confirm) {
                    buttonLabel(confirmTitle, keys: destructive ? AlertShortcuts.destructiveKeys : AlertShortcuts.confirmationKeys,
                                fill: destructive ? Color(red: 0.53, green: 0.15, blue: 0.12) : .accentColor)
                }
                .keyboardShortcut(destructive ? AlertShortcuts.destructive : AlertShortcuts.confirm)
                .accessibilityLabel(confirmTitle)
                .disabled(!canConfirm)
                .opacity(canConfirm ? 1 : 0.5)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .frame(width: 380)
        .foregroundStyle(.white)
        .background(Color(white: 0.12), in: .rect(cornerRadius: 20))
        .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.12)) }
        .environment(\.colorScheme, .dark)
        .presentationBackground(.clear)
        .presentationSizing(.fitted)
    }

    private func buttonLabel(_ title: String, keys: [String], fill: Color) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: title)
                .font(.system(size: 13, weight: .medium))
            HStack(spacing: 2) {
                ForEach(keys, id: \.self) { ConfirmationKeycap(text: $0) }
            }
        }
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(minHeight: 28)
        .background(fill, in: .rect(cornerRadius: 8))
        .contentShape(.rect(cornerRadius: 8))
    }
}

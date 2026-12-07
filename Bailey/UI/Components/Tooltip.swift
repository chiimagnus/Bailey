import SwiftUI

/// Which side of the anchor view the label hangs off. Controls near the top
/// of a panel use `.below` so the label doesn't run off the window edge.
enum TooltipEdge {
    case above
    case below
}

extension View {
    /// A styled stand-in for `.help()`: same hover-to-reveal behavior, but
    /// themed with the app's materials and quicker than the system's delay.
    ///
    /// Pick the `edge` and `alignment` that keep the label growing *inward*
    /// from whatever panel edge the control sits against — the label is free
    /// to overhang its container, so a trailing button anchored `.leading`
    /// would spill outside the window.
    func tooltip(
        _ text: String,
        edge: TooltipEdge = .above,
        alignment: HorizontalAlignment = .leading
    ) -> some View {
        modifier(TooltipModifier(text: text, edge: edge, alignment: alignment, tracksHover: true, shortcut: nil))
    }

    /// Hosts the bubble outside a clipped scroll view while its rows own hover.
    func tooltip(forHoveredText text: String?, shortcut: KeyboardShortcut?) -> some View {
        modifier(TooltipModifier(text: text, edge: .above, alignment: .center,
                                 tracksHover: false, shortcut: shortcut))
    }
}

private struct TooltipModifier: ViewModifier {
    let text: String?
    let edge: TooltipEdge
    let alignment: HorizontalAlignment
    let tracksHover: Bool
    let shortcut: KeyboardShortcut?

    @State private var isVisible = false
    @State private var revealTask: Task<Void, Never>?

    /// Label height (11pt text plus its padding) and the gap to the control.
    private static let offset: CGFloat = 25

    private var overlayAlignment: Alignment {
        Alignment(horizontal: alignment, vertical: edge == .above ? .top : .bottom)
    }

    func body(content: Content) -> some View {
        anchor(content)
            .onDisappear {
                revealTask?.cancel()
                isVisible = false
            }
            .overlay(alignment: overlayAlignment) {
                if isVisible, let text {
                    bubble(text)
                        .offset(y: edge == .above ? -(tracksHover ? Self.offset : 32) : Self.offset)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
    }

    @ViewBuilder
    private func anchor(_ content: Content) -> some View {
        if tracksHover {
            content.onHover { updateVisibility(for: $0 ? text : nil) }
        } else {
            content.onChange(of: text) { _, text in updateVisibility(for: text) }
        }
    }

    private func updateVisibility(for text: String?) {
        // A quick sweep must not leave a label to flash behind the pointer.
        revealTask?.cancel()
        if !tracksHover || text == nil { isVisible = false }
        guard text != nil else { return }
        revealTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.1)) { isVisible = true }
        }
    }

    @ViewBuilder
    private func bubble(_ text: String) -> some View {
        if tracksHover {
            Text(verbatim: text)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .workspaceFloatingSurface(cornerRadius: 5)
        } else {
            HStack(spacing: 8) {
                Text(verbatim: text)
                    .accessibilityIdentifier("bailey.tooltip")
                if let shortcut {
                    HStack(spacing: 2) {
                        ForEach(keycaps(for: shortcut), id: \.self) { key in
                            Text(verbatim: key)
                                .foregroundStyle(.white.opacity(0.72))
                                .frame(minWidth: 20, minHeight: 20)
                                .background(.white.opacity(0.12), in: .rect(cornerRadius: 6))
                        }
                    }
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .fixedSize()
            .padding(.leading, 8)
            .padding(.trailing, shortcut == nil ? 8 : 4)
            .frame(height: 28)
            .background(.black.opacity(0.45), in: .rect(cornerRadius: 8))
            .workspaceFloatingSurface(cornerRadius: 8)
            .environment(\.colorScheme, .dark)
        }
    }

    private func keycaps(for shortcut: KeyboardShortcut) -> [String] {
        let modifiers: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"),
                                                     (.shift, "⇧"), (.command, "⌘")]
        return modifiers.compactMap { shortcut.modifiers.contains($0.0) ? $0.1 : nil }
            + [String(shortcut.key.character).uppercased()]
    }
}

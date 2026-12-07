import AppKit
import SwiftUI

enum TooltipEdge {
    case above
    case below
}

extension View {
    /// Hover-only help. The noninteractive bubble lives outside scroll and split-view clips.
    func tooltip(
        _ text: String,
        edge: TooltipEdge = .above,
        alignment: HorizontalAlignment = .leading,
        shortcut: KeyboardShortcut? = nil
    ) -> some View {
        background {
            if !text.isEmpty {
                TooltipAnchor(text: text, edge: edge, alignment: alignment, shortcut: shortcut)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityHint(Text(verbatim: text))
    }
}

private struct TooltipAnchor: NSViewRepresentable {
    let text: String
    let edge: TooltipEdge
    let alignment: HorizontalAlignment
    let shortcut: KeyboardShortcut?

    func makeNSView(context: Context) -> TooltipTrackingView { TooltipTrackingView() }

    func updateNSView(_ view: TooltipTrackingView, context: Context) {
        view.update(text, edge: edge, alignment: alignment, shortcut: shortcut)
    }
}

extension NSView {
    /// Native controls use the same anchor without changing their responder or tracking behavior.
    func setBaileyTooltip(_ text: String?) {
        let current = subviews.first { $0 is TooltipTrackingView } as? TooltipTrackingView
        if current?.text != text { setAccessibilityHelp(text) }
        guard let text, !text.isEmpty else {
            current?.removeFromSuperview()
            return
        }
        let anchor = current ?? TooltipTrackingView(frame: bounds)
        anchor.update(text, edge: .above, alignment: .leading, shortcut: nil)
        if current == nil {
            anchor.autoresizingMask = [.width, .height]
            addSubview(anchor)
        }
    }
}

private final class TooltipTrackingView: NSView {
    var text = ""
    var edge: TooltipEdge = .above
    var hintAlignment: HorizontalAlignment = .leading
    var shortcut: KeyboardShortcut?
    private var tracking: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func update(_ text: String, edge: TooltipEdge, alignment: HorizontalAlignment, shortcut: KeyboardShortcut?) {
        let changed = self.text != text || self.shortcut?.key.character != shortcut?.key.character
            || self.shortcut?.modifiers != shortcut?.modifiers || self.edge != edge || hintAlignment != alignment
        self.text = text
        self.edge = edge
        hintAlignment = alignment
        self.shortcut = shortcut
        if changed { TooltipPresenter.shared.refresh(self) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { TooltipPresenter.shared.hover(self) }
    override func mouseMoved(with event: NSEvent) { TooltipPresenter.shared.hover(self) }
    override func mouseExited(with event: NSEvent) { TooltipPresenter.shared.dismiss(self) }
    override func viewDidHide() { TooltipPresenter.shared.dismiss(self) }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { TooltipPresenter.shared.dismiss(self) }
        super.viewWillMove(toWindow: newWindow)
    }
}

@MainActor
private final class TooltipPresenter {
    static let shared = TooltipPresenter()

    private weak var anchor: TooltipTrackingView?
    private var reveal: Task<Void, Never>?
    private var panel: NSPanel?
    private var eventMonitor: Any?
    private var windowObserver: NSObjectProtocol?

    func hover(_ candidate: TooltipTrackingView) {
        guard anchor !== candidate, let window = candidate.window, window.isKeyWindow,
              !candidate.text.isEmpty else { return }
        clear()
        anchor = candidate
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            self?.clear()
            return event
        }
        windowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
        reveal = Task { [weak self, weak candidate] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let candidate else { return }
            self.show(candidate)
        }
    }

    func refresh(_ candidate: TooltipTrackingView) {
        if anchor === candidate, panel != nil { show(candidate) }
    }

    func dismiss(_ candidate: TooltipTrackingView) {
        if anchor === candidate { clear() }
    }

    private func show(_ candidate: TooltipTrackingView) {
        guard anchor === candidate else { return }
        guard let window = candidate.window, window.isKeyWindow, !candidate.isHiddenOrHasHiddenAncestor,
              !candidate.visibleRect.isEmpty, !candidate.text.isEmpty else { clear(); return }
        let visibleBounds = candidate.visibleRect.intersection(candidate.bounds)
        guard !visibleBounds.isEmpty else { clear(); return }
        let rect = window.convertToScreen(candidate.convert(visibleBounds, to: nil))
        guard rect.contains(NSEvent.mouseLocation), let screen = window.screen else { clear(); return }
        let screenFrame = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }?.visibleFrame
            ?? screen.visibleFrame
        let host = NSHostingView(rootView: TooltipBubble(
            text: candidate.text, shortcut: candidate.shortcut, maxWidth: min(360, screenFrame.width - 16)
        ))
        let frame = TooltipGeometry.frame(anchor: rect, size: host.fittingSize, in: screenFrame,
                                          edge: candidate.edge, alignment: candidate.hintAlignment)
        let floating = panel ?? NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        if panel == nil {
            floating.isReleasedWhenClosed = false
            floating.isOpaque = false
            floating.backgroundColor = .clear
            floating.hasShadow = false
            floating.ignoresMouseEvents = true
            floating.hidesOnDeactivate = true
            floating.isExcludedFromWindowsMenu = true
            floating.tabbingMode = .disallowed
            floating.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
            floating.alphaValue = 0
            window.addChildWindow(floating, ordered: .above)
            floating.orderFront(nil)
            panel = floating
        }
        floating.contentView = host
        // AppKit can place a newly ordered panel relative to its parent.
        // Apply the pointer anchor after attachment and ordering, before revealing it.
        floating.setFrame(frame, display: true)
        floating.alphaValue = 1
    }

    private func clear() {
        anchor = nil
        reveal?.cancel()
        reveal = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
    }
}

enum TooltipGeometry {
    static func frame(anchor: CGRect, size: CGSize, in screen: CGRect,
                      edge: TooltipEdge, alignment: HorizontalAlignment) -> CGRect {
        let gap: CGFloat = 4
        let x = alignment == .center ? anchor.midX - size.width / 2
            : alignment == .trailing ? anchor.maxX - size.width : anchor.minX
        let above = anchor.maxY + gap
        let below = anchor.minY - gap - size.height
        let fitsAbove = above + size.height <= screen.maxY
        let fitsBelow = below >= screen.minY
        let y = switch edge {
        case .above: fitsAbove || !fitsBelow ? above : below
        case .below: fitsBelow || !fitsAbove ? below : above
        }
        return CGRect(x: max(screen.minX, min(x, screen.maxX - size.width)),
                      y: max(screen.minY, min(y, screen.maxY - size.height)),
                      width: size.width, height: size.height)
    }
}

private struct TooltipBubble: View {
    let text: String
    let shortcut: KeyboardShortcut?
    let maxWidth: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: text)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("bailey.tooltip")
            if let shortcut {
                HStack(spacing: 2) {
                    ForEach(Array(Self.keycaps(for: shortcut).enumerated()), id: \.offset) { _, key in
                        Text(verbatim: key)
                            .foregroundStyle(.white.opacity(0.72))
                            .frame(minWidth: 20, minHeight: 20)
                            .background(.white.opacity(0.12), in: .rect(cornerRadius: 6))
                    }
                }
                .fixedSize()
            }
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.leading, 8)
        .padding(.trailing, shortcut == nil ? 8 : 4)
        .padding(.vertical, 4)
        .frame(minHeight: 28)
        .frame(maxWidth: maxWidth)
        .background(.black.opacity(0.45), in: .rect(cornerRadius: 8))
        .workspaceFloatingSurface(cornerRadius: 8)
        .environment(\.colorScheme, .dark)
    }

    private static func keycaps(for shortcut: KeyboardShortcut) -> [String] {
        let modifiers: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"),
                                                     (.shift, "⇧"), (.command, "⌘")]
        let key = switch shortcut.key.character {
        case KeyEquivalent.leftArrow.character: "←"
        case KeyEquivalent.rightArrow.character: "→"
        case KeyEquivalent.upArrow.character: "↑"
        case KeyEquivalent.downArrow.character: "↓"
        case KeyEquivalent.return.character: "↩"
        case KeyEquivalent.escape.character: "⎋"
        case KeyEquivalent.tab.character: "⇥"
        case KeyEquivalent.delete.character: "⌫"
        case KeyEquivalent.deleteForward.character: "⌦"
        case KeyEquivalent.space.character: "␣"
        default: String(shortcut.key.character).uppercased()
        }
        return modifiers.compactMap { shortcut.modifiers.contains($0.0) ? $0.1 : nil } + [key]
    }
}

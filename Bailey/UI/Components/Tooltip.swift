import AppKit
import SwiftUI

enum TooltipEdge {
    case above
    case below
}

extension View {
    /// Hover-only help outside scroll/split clips. Disabling the anchor keeps the accessibility hint.
    func tooltip(
        _ text: String,
        edge: TooltipEdge = .above,
        alignment: HorizontalAlignment = .leading,
        shortcut: ShortcutBinding? = nil,
        showsHover: Bool = true
    ) -> some View {
        background {
            if showsHover, !text.isEmpty {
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
    let shortcut: ShortcutBinding?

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
    var shortcut: ShortcutBinding?
    private var tracking: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func update(_ text: String, edge: TooltipEdge, alignment: HorizontalAlignment, shortcut: ShortcutBinding?) {
        let changed = self.text != text || self.shortcut != shortcut || self.edge != edge || hintAlignment != alignment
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
    private var invalidationObservers: [NSObjectProtocol] = []

    func hover(_ candidate: TooltipTrackingView) {
        guard anchor !== candidate, let window = candidate.window, window.isKeyWindow,
              !candidate.text.isEmpty else { return }
        clear()
        anchor = candidate
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel,
                       .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .magnify, .rotate, .swipe]
        ) { [weak self] event in
            self?.clear()
            return event
        }
        // Only the active anchor observes geometry. Scrolling or moving the
        // window invalidates the hit, even when no mouse event is delivered.
        func observe(_ name: Notification.Name, _ object: AnyObject) {
            invalidationObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: object, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.clear() }
            })
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.didMoveNotification,
                     NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification] {
            observe(name, window)
        }
        candidate.postsFrameChangedNotifications = true
        observe(NSView.frameDidChangeNotification, candidate)
        var ancestor = candidate.superview
        while let view = ancestor {
            if let clip = view as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                observe(NSView.boundsDidChangeNotification, clip)
            }
            ancestor = view.superview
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
        let available = TooltipGeometry.availableSize(anchor: rect, in: screenFrame)
        guard available.height >= 28 * AppSettings.shared.interfaceChromeScale else { clear(); return }
        let controller = NSHostingController(rootView: TooltipBubble(
            text: candidate.text, shortcut: candidate.shortcut, maxWidth: available.width,
            onScaleChange: { [weak self, weak candidate] in
                Task { @MainActor in
                    if let candidate { self?.refresh(candidate) }
                }
            }
        ))
        let size = controller.rootView.measuredSize(in: controller, availableHeight: available.height)
        // Disable automatic resizing only after measuring the intrinsic width.
        controller.sizingOptions = []
        guard size.width > 0, size.height > 0, size.width <= available.width,
              size.height <= available.height else { clear(); return }
        let frame = TooltipGeometry.frame(anchor: rect, size: size, in: screenFrame,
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
        floating.contentViewController = controller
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
        invalidationObservers.forEach(NotificationCenter.default.removeObserver)
        invalidationObservers.removeAll()
    }
}

enum TooltipGeometry {
    private static let gap: CGFloat = 4

    static func availableSize(anchor: CGRect, in screen: CGRect) -> CGSize {
        CGSize(width: max(0, screen.width - 16),
               height: max(0, screen.maxY - anchor.maxY - gap, anchor.minY - screen.minY - gap))
    }

    static func frame(anchor: CGRect, size: CGSize, in screen: CGRect,
                      edge: TooltipEdge, alignment: HorizontalAlignment) -> CGRect {
        let size = CGSize(width: min(size.width, screen.width), height: min(size.height, screen.height))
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

struct TooltipBubble: View {
    let text: String
    let shortcut: ShortcutBinding?
    let maxWidth: CGFloat
    var onScaleChange: () -> Void = {}

    /// Measure height with the exact width that the panel will use, not the
    /// hosting view's unconstrained ideal height (which can be one line).
    func measuredSize(in controller: NSHostingController<Self>, availableHeight: CGFloat) -> CGSize {
        let width = min(maxWidth, ceil(controller.view.fittingSize.width))
        let size = controller.sizeThatFits(in: CGSize(width: width, height: availableHeight))
        return CGSize(width: width, height: ceil(size.height))
    }

    var body: some View {
        let scale = AppSettings.shared.interfaceChromeScale
        HStack(spacing: 8 * scale) {
            Text(verbatim: text)
                .lineLimit(8)
                .accessibilityIdentifier("bailey.tooltip")
            if let shortcut {
                HStack(spacing: 2 * scale) {
                    ForEach(Array(shortcut.keycaps.enumerated()), id: \.offset) { _, key in
                        Text(verbatim: key)
                            .foregroundStyle(.white.opacity(0.72))
                            .frame(minWidth: 20 * scale, minHeight: 20 * scale)
                            .background(.white.opacity(0.12), in: .rect(cornerRadius: 6 * scale))
                    }
                }
                .fixedSize()
            }
        }
        .font(.system(size: 12 * scale, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.leading, 8 * scale)
        .padding(.trailing, (shortcut == nil ? 8 : 4) * scale)
        .padding(.vertical, 4 * scale)
        .frame(minHeight: 28 * scale)
        .frame(maxWidth: min(maxWidth, 360 * scale))
        .background(.black.opacity(0.45), in: .rect(cornerRadius: 8 * scale))
        .workspaceFloatingSurface(cornerRadius: 8 * scale)
        .environment(\.colorScheme, .dark)
        .onChange(of: scale) { onScaleChange() }
    }
}

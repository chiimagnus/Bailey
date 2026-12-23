import AppKit
import SwiftUI

enum TooltipEdge {
    case above
    case below
}

enum TooltipContent: Equatable {
    case text(String)
    case path(String)

    var value: String {
        switch self {
        case .text(let text), .path(let text): text
        }
    }

    var pathParts: (filename: String, directory: String)? {
        guard case .path(let path) = self else { return nil }
        let scalars = path.unicodeScalars
        guard let slash = scalars.lastIndex(of: "/") else { return nil }
        let filename = scalars[scalars.index(after: slash)...]
        guard !filename.isEmpty else { return nil }
        let directory = slash == scalars.startIndex ? scalars[...slash] : scalars[..<slash]
        return (String(filename), String(directory))
    }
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
        tooltip(.text(text), edge: edge, alignment: alignment, shortcut: shortcut, showsHover: showsHover)
    }

    func tooltip(
        _ content: TooltipContent,
        edge: TooltipEdge = .above,
        alignment: HorizontalAlignment = .leading,
        shortcut: ShortcutBinding? = nil,
        showsHover: Bool = true
    ) -> some View {
        background {
            if showsHover, !content.value.isEmpty {
                TooltipAnchor(content: content, edge: edge, alignment: alignment, shortcut: shortcut)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityHint(Text(verbatim: content.value))
    }
}

private struct TooltipAnchor: NSViewRepresentable {
    let content: TooltipContent
    let edge: TooltipEdge
    let alignment: HorizontalAlignment
    let shortcut: ShortcutBinding?

    func makeNSView(context: Context) -> TooltipTrackingView { TooltipTrackingView() }

    func updateNSView(_ view: TooltipTrackingView, context: Context) {
        view.update(content, edge: edge, alignment: alignment, shortcut: shortcut)
    }
}

extension NSView {
    /// Native controls use the same anchor without changing their responder or tracking behavior.
    func setBaileyTooltip(_ text: String?) {
        let current = subviews.first { $0 is TooltipTrackingView } as? TooltipTrackingView
        let text = text.flatMap { $0.isEmpty ? nil : $0 }
        if let current, let text, current.content == .text(text) { return }
        if current != nil || accessibilityHelp() != text { setAccessibilityHelp(text) }
        guard let text else {
            current?.removeFromSuperview()
            return
        }
        let anchor = current ?? TooltipTrackingView(frame: bounds)
        anchor.update(.text(text), edge: .above, alignment: .leading, shortcut: nil)
        if current == nil {
            anchor.autoresizingMask = [.width, .height]
            addSubview(anchor)
        }
    }
}

final class TooltipTrackingView: NSView {
    private(set) var content: TooltipContent = .text("")
    private(set) var edge: TooltipEdge = .above
    private(set) var hintAlignment: HorizontalAlignment = .leading
    private(set) var shortcut: ShortcutBinding?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func update(_ content: TooltipContent, edge: TooltipEdge, alignment: HorizontalAlignment, shortcut: ShortcutBinding?) {
        guard self.content != content || self.shortcut != shortcut || self.edge != edge || hintAlignment != alignment else { return }
        self.content = content
        self.edge = edge
        hintAlignment = alignment
        self.shortcut = shortcut
        TooltipPresenter.shared.refresh(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self, userInfo: nil))
    }

    func hit(at point: NSPoint) -> (window: NSWindow, frame: CGRect)? {
        guard let window, window.isKeyWindow, !content.value.isEmpty, !isHiddenOrHasHiddenAncestor else { return nil }
        let rect = visibleRect.intersection(bounds)
        guard rect.contains(convert(point, from: nil)) else { return nil }
        return (window, convert(rect, to: nil))
    }

    override func mouseEntered(with event: NSEvent) { TooltipPresenter.shared.hover(self, at: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { TooltipPresenter.shared.hover(self, at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { TooltipPresenter.shared.dismiss(self) }
    override func viewDidHide() { TooltipPresenter.shared.dismiss(self) }
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if superview !== newSuperview { TooltipPresenter.shared.dismiss(self) }
        super.viewWillMove(toSuperview: newSuperview)
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { TooltipPresenter.shared.dismiss(self) }
        super.viewWillMove(toWindow: newWindow)
    }
}

@MainActor
final class TooltipPresenter: NSObject {
    static let shared = TooltipPresenter()

    private(set) weak var anchor: TooltipTrackingView?
    private var reveal: Task<Void, Never>?
    private var panel: NSPanel?
    private var eventMonitor: Any?
    func hover(_ candidate: TooltipTrackingView, at point: NSPoint) {
        guard let (window, _) = candidate.hit(at: point) else {
            dismiss(candidate)
            return
        }
        guard anchor !== candidate else { return }
        clear()
        anchor = candidate
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel,
                       .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .magnify, .rotate, .swipe]
        ) { [weak self] event in
            self?.clear()
            return event
        }
        let center = NotificationCenter.default
        func observe(_ name: Notification.Name, _ object: AnyObject) {
            center.addObserver(self, selector: #selector(invalidate(_:)), name: name, object: object)
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.didMoveNotification,
                     NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification] {
            observe(name, window)
        }
        var ancestor: NSView? = candidate
        while let view = ancestor {
            observe(NSView.frameDidChangeNotification, view)
            observe(NSView.boundsDidChangeNotification, view)
            ancestor = view.superview
        }
        reveal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.reveal = nil
            if let anchor = self.anchor { self.show(anchor) } else { self.clear() }
        }
    }

    @objc private func invalidate(_ notification: Notification) { clear() }

    func refresh(_ candidate: TooltipTrackingView) {
        if anchor === candidate, panel != nil { show(candidate) }
    }

    func dismiss(_ candidate: TooltipTrackingView) {
        if anchor === candidate { clear() }
    }

    private func show(_ candidate: TooltipTrackingView) {
        guard anchor === candidate else { return }
        let mouse = NSEvent.mouseLocation
        guard let window = candidate.window,
              let (_, hit) = candidate.hit(at: window.convertPoint(fromScreen: mouse)),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
        else { clear(); return }
        let rect = window.convertToScreen(hit)
        let screenFrame = screen.visibleFrame
        let available = TooltipGeometry.availableSize(anchor: rect, in: screenFrame)
        guard available.height >= 28 * AppSettings.shared.interfaceChromeScale else { clear(); return }
        let bubble = TooltipBubble(
            content: candidate.content, shortcut: candidate.shortcut,
            onScaleChange: { [weak self, weak candidate] in
                Task { @MainActor in
                    if let candidate { self?.refresh(candidate) }
                }
            }
        )
        guard let (controller, size) = bubble.makePanelContent(in: available),
              let frame = TooltipGeometry.frame(anchor: rect, size: size, in: screenFrame,
                                                edge: candidate.edge, alignment: candidate.hintAlignment)
        else { clear(); return }
        let floating = panel ?? NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                        backing: .buffered, defer: false)
        if panel == nil {
            floating.isOpaque = false
            floating.backgroundColor = .clear
            floating.hasShadow = true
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
        floating.invalidateShadow()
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
        NotificationCenter.default.removeObserver(self)
    }
}

enum TooltipGeometry {
    private static let gap: CGFloat = 4
    private static let margin: CGFloat = 8

    private struct Placement {
        let anchor: CGRect
        let limits: CGRect
        let above: CGFloat
        let below: CGFloat

        var available: CGSize {
            CGSize(width: floor(limits.width),
                   height: floor(max(0, limits.maxY - above, below - limits.minY)))
        }
    }

    private static func placement(anchor: CGRect, in screen: CGRect) -> Placement? {
        let anchor = anchor.intersection(screen)
        let limits = screen.insetBy(dx: margin, dy: margin)
        guard !anchor.isEmpty, !limits.isEmpty else { return nil }
        return Placement(anchor: anchor, limits: limits, above: max(limits.minY, anchor.maxY + gap),
                         below: min(limits.maxY, anchor.minY - gap))
    }

    static func availableSize(anchor: CGRect, in screen: CGRect) -> CGSize {
        placement(anchor: anchor, in: screen)?.available ?? .zero
    }

    static func frame(anchor: CGRect, size: CGSize, in screen: CGRect,
                      edge: TooltipEdge, alignment: HorizontalAlignment) -> CGRect? {
        guard let placement = placement(anchor: anchor, in: screen), size.width > 0, size.height > 0,
              size.width <= placement.available.width, size.height <= placement.available.height else { return nil }
        let anchor = placement.anchor
        let limits = placement.limits
        let x = alignment == .center ? anchor.midX - size.width / 2
            : alignment == .trailing ? anchor.maxX - size.width : anchor.minX
        let above = placement.above
        let below = placement.below - size.height
        let fitsAbove = above + size.height <= limits.maxY
        let fitsBelow = below >= limits.minY
        let y = switch edge {
        case .above: fitsAbove ? above : below
        case .below: fitsBelow ? below : above
        }
        return CGRect(x: max(limits.minX, min(x, limits.maxX - size.width)),
                      y: y,
                      width: size.width, height: size.height)
    }
}

struct TooltipBubble: View {
    private enum Arrangement: CaseIterable { case inline, keyRow, keyColumn }

    let content: TooltipContent
    let shortcut: ShortcutBinding?
    let onScaleChange: () -> Void
    private var arrangement: Arrangement = .inline
    private var panelWidth: CGFloat?
    private var measuredScale: CGFloat?

    init(content: TooltipContent, shortcut: ShortcutBinding?, onScaleChange: @escaping () -> Void = {}) {
        self.content = content
        self.shortcut = shortcut
        self.onScaleChange = onScaleChange
    }

    /// The panel mounts the chosen arrangement at the same width that was measured.
    func makePanelContent(in available: CGSize) -> (NSViewController, CGSize)? {
        let scale = AppSettings.shared.interfaceChromeScale
        let maxWidth = floor(min(available.width, 360 * scale))
        guard maxWidth > 0, available.height > 0 else { return nil }
        let proposal = CGSize(width: maxWidth, height: .greatestFiniteMagnitude)
        for arrangement in shortcut == nil ? [.inline] : Arrangement.allCases {
            var bubble = self
            bubble.arrangement = arrangement
            bubble.measuredScale = scale
            let controller = NSHostingController(rootView: bubble)
            controller.sizingOptions = []
            let width = ceil(controller.sizeThatFits(in: proposal).width)
            guard width > 0, width <= maxWidth else { continue }
            bubble.panelWidth = width
            controller.rootView = bubble
            let measured = controller.sizeThatFits(in: CGSize(width: width, height: proposal.height))
            let height = ceil(measured.height)
            guard measured.width <= width, height > 0, height <= available.height else { continue }
            let size = CGSize(width: width, height: height)
            let surface = NSViewController()
            surface.view = NSView(frame: CGRect(origin: .zero, size: size))
            surface.addChild(controller)
            controller.view.frame = surface.view.bounds
            controller.view.autoresizingMask = [.width, .height]
            surface.view.addSubview(controller.view)
            return (surface, size)
        }
        return nil
    }

    @ViewBuilder
    private func label(_ path: (filename: String, directory: String)?, scale: CGFloat) -> some View {
        if let path {
            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(verbatim: path.filename)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: path.directory)
                    .font(.system(size: 11 * scale, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: content.value))
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("bailey.tooltip")
        } else {
            Text(verbatim: content.value)
                .lineLimit(8)
                .accessibilityIdentifier("bailey.tooltip")
        }
    }

    private func keycaps(_ shortcut: ShortcutBinding, scale: CGFloat) -> some View {
        ForEach(Array(shortcut.keycaps.enumerated()), id: \.offset) { _, key in
            Text(verbatim: key)
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize()
                .frame(minWidth: 20 * scale, minHeight: 20 * scale)
                .background(.white.opacity(0.12), in: .rect(cornerRadius: 6 * scale))
        }
    }

    var body: some View {
        let interfaceScale = AppSettings.shared.interfaceChromeScale
        let scale = measuredScale ?? interfaceScale
        let path = content.pathParts
        let caption = label(path, scale: scale).fixedSize(horizontal: false, vertical: true)
        Group {
            if let shortcut {
                switch arrangement {
                case .inline:
                    HStack(spacing: 8 * scale) {
                        caption
                        HStack(spacing: 2 * scale) { keycaps(shortcut, scale: scale) }
                    }
                    .fixedSize()
                case .keyRow:
                    VStack(alignment: .leading, spacing: 4 * scale) {
                        caption
                        HStack(spacing: 2 * scale) { keycaps(shortcut, scale: scale) }.fixedSize()
                    }
                case .keyColumn:
                    VStack(alignment: .leading, spacing: 4 * scale) {
                        caption
                        VStack(alignment: .leading, spacing: 2 * scale) { keycaps(shortcut, scale: scale) }
                    }
                }
            } else {
                caption
            }
        }
        .multilineTextAlignment(.leading)
        .font(.system(size: 12 * scale, weight: .medium))
        .foregroundStyle(.white)
        .padding(.leading, 8 * scale)
        .padding(.trailing, (shortcut == nil ? 8 : 4) * scale)
        .padding(.vertical, (path == nil ? 4 : 6) * scale)
        .frame(minHeight: 28 * scale)
        .frame(width: panelWidth, alignment: .leading)
        .background(.black.opacity(0.45), in: .rect(cornerRadius: 8 * scale))
        .workspaceFloatingSurface(cornerRadius: 8 * scale, drawsShadow: false)
        .environment(\.colorScheme, .dark)
        .onChange(of: interfaceScale) { onScaleChange() }
    }
}

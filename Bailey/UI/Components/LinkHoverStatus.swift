import AppKit
import Observation
import SwiftUI

/// Ephemeral state of one visible content surface. Native renderers report their
/// own hit; this never resolves, reads or opens a destination.
@Observable
final class LinkHoverStatus {
    private(set) var target: String?
    private(set) var trailing = false
    private(set) var availableWidth: CGFloat = 0
    var scale: CGFloat = 1 {
        didSet { if scale != oldValue { clear() } }
    }
    @ObservationIgnored weak var anchor: NSView? {
        didSet { if anchor !== oldValue { clear() } }
    }
    @ObservationIgnored private weak var source: NSView?
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var invalidationObservers: [NSObjectProtocol] = []

    func report(_ destination: String?, from view: NSView, at windowPoint: CGPoint? = nil) {
        guard let destination, !destination.isEmpty, let window = anchor?.window else {
            clear(from: view)
            return
        }
        let point = windowPoint ?? window.mouseLocationOutsideOfEventStream
        guard isVisible(view, at: point, in: window),
              updatePlacement(at: point) else {
            clear(from: view)
            return
        }
        if source !== view {
            source = view
            observeInvalidation(from: view, in: window)
        }
        if target != destination { target = destination }
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .mouseMoved, .mouseEntered, .mouseExited, .leftMouseDown, .rightMouseDown,
                .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                .scrollWheel, .magnify, .rotate, .swipe, .keyDown
            ]) { [weak self] event in
                self?.handle(event)
                return event
            }
        }
    }

    private func isVisible(_ view: NSView, at point: CGPoint, in window: NSWindow) -> Bool {
        guard let anchor, window.isKeyWindow, view.window === window,
              !view.isHiddenOrHasHiddenAncestor, !anchor.isHiddenOrHasHiddenAncestor else { return false }
        return view.visibleRect.contains(view.convert(point, from: nil))
            && anchor.visibleRect.contains(anchor.convert(point, from: nil))
    }

    // Only a currently displayed hit observes its actual native viewport. A
    // scroll, reflow or window move invalidates the old hit even without input.
    private func observeInvalidation(from view: NSView, in window: NSWindow) {
        stopObservingInvalidation()
        func observe(_ name: Notification.Name, _ object: AnyObject) {
            invalidationObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: object, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.clear() }
            })
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification,
                     NSWindow.didMoveNotification, NSWindow.didMiniaturizeNotification] {
            observe(name, window)
        }
        if let anchor {
            anchor.postsFrameChangedNotifications = true
            observe(NSView.frameDidChangeNotification, anchor)
        }
        if view !== anchor {
            view.postsFrameChangedNotifications = true
            observe(NSView.frameDidChangeNotification, view)
        }
        var ancestor: NSView? = view
        while let candidate = ancestor {
            if let clip = candidate as? NSClipView {
                clip.postsBoundsChangedNotifications = true
                observe(NSView.boundsDidChangeNotification, clip)
            }
            ancestor = candidate.superview
        }
    }

    private func stopObservingInvalidation() {
        invalidationObservers.forEach(NotificationCenter.default.removeObserver)
        invalidationObservers.removeAll()
    }

    private func handle(_ event: NSEvent) {
        guard let source, let window = anchor?.window else { clear(); return }
        switch event.type {
        case .mouseMoved, .mouseEntered, .mouseExited:
            guard event.window === window,
                  isVisible(source, at: event.locationInWindow, in: window),
                  updatePlacement(at: event.locationInWindow) else { clear(); return }
        default:
            clear()
        }
    }

    @discardableResult
    private func updatePlacement(at windowPoint: CGPoint) -> Bool {
        guard let anchor else { return false }
        let bounds = anchor.bounds
        let point = anchor.convert(windowPoint, from: nil)
        let minimumWidth = 24 * scale
        let margin = 6 * scale
        let clearance = 36 * scale
        guard bounds.contains(point), bounds.width > minimumWidth, bounds.height >= clearance else { return false }
        let bottomDistance = anchor.isFlipped ? bounds.maxY - point.y : point.y - bounds.minY
        let nearBottom = bottomDistance < clearance
        let useTrailing = nearBottom && point.x < bounds.midX
        let room = nearBottom
            ? (useTrailing ? bounds.maxX - point.x : point.x - bounds.minX) - 2 * margin
            : bounds.width - 2 * margin
        let width = max(0, min(bounds.width - 2 * margin, room))
        if trailing != useTrailing { trailing = useTrailing }
        if availableWidth != width { availableWidth = width }
        return width >= minimumWidth
    }

    func clear(from view: NSView) {
        if source === view { clear() }
    }

    func clear() {
        source = nil
        if target != nil { target = nil }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        stopObservingInvalidation()
    }

    isolated deinit { clear() }

    /// Preserve the URL syntax (especially escaped #, ?, and path separators).
    /// A file URL, unlike a Markdown repository-root link, is a filesystem path.
    static func destination(_ url: URL) -> String {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else {
            return url.absoluteString
        }
        return url.path + (url.fragment.map { "#" + $0 } ?? "")
    }
}

extension EnvironmentValues {
    @Entry var linkHoverStatus: LinkHoverStatus? = nil
}

extension View {
    func linkHoverStatus() -> some View {
        modifier(LinkHoverStatusModifier())
    }
}

private struct LinkHoverStatusModifier: ViewModifier {
    @State private var status = LinkHoverStatus()
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.dockMetrics) private var metrics

    func body(content: Content) -> some View {
        content
            .environment(\.linkHoverStatus, status)
            .background { LinkHoverAnchor(status: status).allowsHitTesting(false).accessibilityHidden(true) }
            .overlay(alignment: .bottom) { LinkHoverBadge(status: status) }
            .onChange(of: metrics.scale, initial: true) { _, scale in status.scale = scale }
            .onChange(of: appearsActive) { _, active in if !active { status.clear() } }
            .onDisappear { status.clear() }
    }
}

private struct LinkHoverBadge: View {
    let status: LinkHoverStatus
    var body: some View {
        if let target = status.target {
            Text(verbatim: target)
                .font(.system(size: 11 * status.scale))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 8 * status.scale)
                .padding(.vertical, 5 * status.scale)
                .workspaceFloatingSurface(cornerRadius: 5 * status.scale)
                .accessibilityIdentifier("bailey.linkHoverStatus")
                .frame(maxWidth: status.availableWidth, alignment: status.trailing ? .trailing : .leading)
                .padding(6 * status.scale)
                .frame(maxWidth: .infinity, alignment: status.trailing ? .trailing : .leading)
                .allowsHitTesting(false)
        }
    }
}

private struct LinkHoverAnchor: NSViewRepresentable {
    let status: LinkHoverStatus
    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.status = status
        status.anchor = view
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) {
        if status.anchor !== view {
            view.status = status
            status.anchor = view
        }
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        if let status = view.status, status.anchor === view {
            status.clear()
            status.anchor = nil
        }
    }

    final class Anchor: NSView {
        weak var status: LinkHoverStatus?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window, status?.anchor === self { status?.clear() }
            super.viewWillMove(toWindow: newWindow)
        }
        override func viewDidHide() {
            if status?.anchor === self { status?.clear() }
            super.viewDidHide()
        }
    }
}

import AppKit
import SwiftUI

/// Hosts a session's long-lived terminal surface in SwiftUI, wrapped in a
/// container that insets the terminal content while pinning the session's
/// overlay scrollbar to the container's true trailing edge.
struct TerminalHostView: NSViewRepresentable {
    @Environment(\.linkHoverStatus) private var linkHoverStatus
    let session: TerminalSession
    /// Whether this terminal is visible in the foreground active Dock group.
    var isFocused: Bool = true
    var canFocus: () -> Bool = { true }
    /// Called when the terminal takes focus itself (e.g. a click), so the
    /// selected work tab can follow.
    var onFocused: () -> Void = {}
    var onNewBrowserTab: (String?) -> Void = { _ in }
    var onNewFileTab: (String) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TerminalContainerView {
        let container = TerminalContainerView()
        container.terminal = session.surface
        container.find = session.find
        container.focusOnAppear = isFocused
        container.canFocus = canFocus
        let terminal = session.surface
        terminal.linkHoverStatus?.clear(from: terminal)
        terminal.linkHoverStatus = linkHoverStatus
        terminal.onBecomeFirstResponder = onFocused
        terminal.onNewBrowserTab = onNewBrowserTab
        terminal.onNewFileTab = onNewFileTab
        let scrollbar = session.overlayScrollbar
        // Bailey's visual insets live inside the backend as window padding (see
        // BaileyTerminalView+Ghostty), so that a padding-color of `extend` can
        // flood them with the content's background and padding balance keeps
        // the prompt near the pane's bottom edge. The surface keeps a hairline
        // inset of pane background so a full-screen TUI's fill stops just
        // short of the pane edges.
        let frameInset: CGFloat = 2
        terminal.translatesAutoresizingMaskIntoConstraints = false
        scrollbar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(terminal)
        container.addSubview(scrollbar, positioned: .above, relativeTo: terminal)
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: frameInset),
            terminal.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -frameInset),
            terminal.topAnchor.constraint(equalTo: container.topAnchor, constant: frameInset),
            terminal.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -frameInset),
            scrollbar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollbar.topAnchor.constraint(equalTo: container.topAnchor),
            scrollbar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            scrollbar.widthAnchor.constraint(equalToConstant: OverlayScrollbarView.stripWidth),
        ])
        // A parked Metal surface has discarded its drawable pool. Activate it
        // only after Auto Layout has assigned the real pane geometry, so its
        // first replacement drawable is created at the correct size.
        container.activateSurfaceAfterLayout()
        context.coordinator.isFocused = isFocused
        return container
    }

    func updateNSView(_ container: TerminalContainerView, context: Context) {
        guard session.surface.superview === container else { return }
        if session.surface.linkHoverStatus !== linkHoverStatus { session.surface.linkHoverStatus?.clear(from: session.surface) }
        session.surface.linkHoverStatus = linkHoverStatus
        session.surface.onBecomeFirstResponder = onFocused
        session.surface.onNewBrowserTab = onNewBrowserTab
        session.surface.onNewFileTab = onNewFileTab
        container.activateSurfaceAfterLayout()
        container.focusOnAppear = isFocused
        container.canFocus = canFocus
        // Take focus only on the unfocused→focused edge (keyboard navigation,
        // a tab becoming selected), never on every render — that would fight the
        // user for focus and make sidebar text fields untypable.
        if isFocused, !context.coordinator.isFocused {
            container.requestTerminalFocus()
        }
        context.coordinator.isFocused = isFocused
    }

    static func dismantleNSView(_ container: TerminalContainerView, coordinator: Coordinator) {
        guard let terminal = container.terminal,
              terminal.superview === container
        else { return }
        // These closures originate on PanelContentView and therefore capture its
        // PaneContent, including the same TerminalSession that owns `terminal`.
        // Clear them whenever SwiftUI removes this host so a closed tab cannot
        // leave the session and its renderer in a retain cycle. A parked
        // session gets fresh callbacks when its host is recreated.
        terminal.linkHoverStatus?.clear(from: terminal)
        terminal.linkHoverStatus = nil
        terminal.onBecomeFirstResponder = nil
        terminal.onNewBrowserTab = nil
        terminal.onNewFileTab = nil
        container.terminal = nil
    }

    final class Coordinator {
        var isFocused = false
    }
}

/// Keeps hidden Ghostty surfaces attached so their Shells and callbacks stay live.
struct TerminalParkingView: NSViewRepresentable {
    let sessions: [TerminalSession]

    func makeNSView(context: Context) -> TerminalParkingContainerView {
        TerminalParkingContainerView(frame: .zero)
    }

    func updateNSView(_ view: TerminalParkingContainerView, context: Context) {
        view.mount(sessions)
    }

    static func dismantleNSView(
        _ view: TerminalParkingContainerView, coordinator: ()
    ) {
        view.unmountAll()
    }
}

final class TerminalParkingContainerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        alphaValue = 0
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func mount(_ sessions: [TerminalSession]) {
        let desired = Set(sessions.map { ObjectIdentifier($0.surface) })
        for subview in subviews where !desired.contains(ObjectIdentifier(subview)) {
            subview.removeFromSuperview()
        }

        for session in sessions {
            let terminal = session.surface
            guard terminal.superview !== self else { continue }
            terminal.linkHoverStatus?.clear(from: terminal)
            terminal.linkHoverStatus = nil
            terminal.onBecomeFirstResponder = nil
            terminal.onNewBrowserTab = nil
            terminal.onNewFileTab = nil
            // Parked panes stay attached at full size so the grid survives
            // unparking, but nothing composites them. Marking them occluded
            // lets the backend drop the renderer's pane-sized IOSurfaces
            // (~20 MB each) while its wakeup check — gated on attachment,
            // not visibility — keeps title/bell/exit events draining.
            terminal.setSurfaceVisible(false)
            let parkedSize = terminal.frame.size
            if terminal.window?.firstResponder === terminal {
                terminal.window?.makeFirstResponder(nil)
            }
            terminal.removeFromSuperview()
            terminal.translatesAutoresizingMaskIntoConstraints = true
            let hasUsableSize =
                parkedSize.width.isFinite && parkedSize.height.isFinite
                && parkedSize.width > 0 && parkedSize.height > 0
            terminal.frame = NSRect(
                origin: .zero,
                size: hasUsableSize
                    ? parkedSize
                    : NSSize(width: 800, height: 600)
            )
            addSubview(terminal)
        }
    }

    func unmountAll() {
        for subview in subviews { subview.removeFromSuperview() }
    }
}

/// Focuses the terminal when its pane is the focused one — on first appearance
/// and when navigation moves focus here. `TerminalHostView` drives the edge;
/// this only performs the makeFirstResponder.
final class TerminalContainerView: NSView {
    weak var terminal: BaileyTerminalView?
    weak var find: TerminalFind?
    var canFocus: () -> Bool = { true }
    var focusOnAppear = true {
        didSet {
            if !focusOnAppear { pendingFocusRequest = false }
        }
    }
    private var pendingFocusRequest = false
    private var needsSurfaceActivation = false

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didChangeOcclusionStateNotification,
            object: nil
        )
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidBecomeKey(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowOcclusionDidChange(_:)),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
            if needsSurfaceActivation {
                needsLayout = true
            }
        }
        guard focusOnAppear else { return }
        requestTerminalFocus()
    }

    func activateSurfaceAfterLayout() {
        needsSurfaceActivation = true
        needsLayout = true
    }

    private var mountedSurface: (window: NSWindow, terminal: BaileyTerminalView)? {
        guard let window, let terminal, terminal.superview === self, terminal.window === window else { return nil }
        return (window, terminal)
    }

    override func layout() {
        super.layout()
        guard needsSurfaceActivation, let (window, terminal) = mountedSurface,
              bounds.width > 0, bounds.height > 0,
              terminal.bounds.width > 0, terminal.bounds.height > 0
        else { return }
        needsSurfaceActivation = false
        terminal.setSurfaceVisible(window.occlusionState.contains(.visible))
    }

    @objc private func windowOcclusionDidChange(_ notification: Notification) {
        guard let (window, terminal) = mountedSurface, notification.object as? NSWindow === window else { return }
        if window.occlusionState.contains(.visible) {
            activateSurfaceAfterLayout()
        } else {
            // A hidden window may not lay out again until it returns.
            terminal.setSurfaceVisible(false)
        }
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard focusOnAppear, pendingFocusRequest else { return }
        focusTerminalIfPossible()
    }

    func requestTerminalFocus() {
        pendingFocusRequest = true
        focusTerminalIfPossible()
    }

    private func focusTerminalIfPossible() {
        guard NSApp.isActive, let window, window.isKeyWindow, let terminal else {
            return
        }
        DispatchQueue.main.async { [weak self, weak window, weak terminal] in
            guard
                let self,
                let window,
                let terminal,
                self.focusOnAppear,
                self.canFocus(),
                self.find?.isPresented != true,
                NSApp.isActive,
                window.isKeyWindow,
                terminal.superview === self,
                terminal.window === window
            else { return }
            if window.makeFirstResponder(terminal) {
                self.pendingFocusRequest = false
            }
        }
    }
}

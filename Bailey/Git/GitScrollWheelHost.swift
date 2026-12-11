import AppKit
import SwiftUI

/// Register the document's own vertical scroll view, not a row's nested
/// horizontal scroll view. The marker never participates in hit testing.
struct GitScrollViewportHost: NSViewRepresentable {
    let focus: GitScrollFocus
    let region: GitScrollFocus.Region

    func makeNSView(context: Context) -> GitScrollViewportAnchor {
        let view = GitScrollViewportAnchor()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: GitScrollViewportAnchor, context: Context) {
        view.configure(focus: focus, region: region)
    }

    static func dismantleNSView(_ view: GitScrollViewportAnchor, coordinator: ()) {
        view.detach()
    }
}

final class GitScrollViewportAnchor: NSView {
    private weak var focus: GitScrollFocus?
    private var region: GitScrollFocus.Region?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func configure(focus: GitScrollFocus, region: GitScrollFocus.Region) {
        guard self.focus !== focus || self.region != region else { return }
        detach()
        self.focus = focus
        self.region = region
        focus.registerViewportAnchor(self, for: region)
    }

    func detach() {
        if let region { focus?.unregisterViewportAnchor(self, for: region) }
        focus = nil
        region = nil
    }
}

/// Observe only the wheel events entering this Git panel. SwiftUI's scroll
/// geometry is reported after native scrolling, too late to allocate input.
struct GitScrollWheelHost: NSViewRepresentable {
    let focus: GitScrollFocus
    let split: GitScrollFocus.Split
    let layout: GitScrollFocus.Layout
    let enabled: Bool
    let restoreAnimation: Animation?

    func makeNSView(context: Context) -> GitScrollWheelView {
        let view = GitScrollWheelView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: GitScrollWheelView, context: Context) {
        view.configure(focus: focus, split: split, layout: layout,
                       enabled: enabled, restoreAnimation: restoreAnimation)
    }

    static func dismantleNSView(_ view: GitScrollWheelView, coordinator: ()) {
        view.detach()
    }
}

final class GitScrollWheelView: NSView {
    private weak var focus: GitScrollFocus?
    private var split: GitScrollFocus.Split?
    private var layout: GitScrollFocus.Layout?
    private var enabled = false
    private var restoreAnimation: Animation?
    private var monitor: Any?
    private var tracking: NSTrackingArea?
    private var restoreTask: Task<Void, Never>?

    private weak var latchedScroll: NSScrollView?
    private var latchedRegion: GitScrollFocus.Region?
    private var generation = 0
    private var lastLocation = NSPoint.zero
    private var lastTimestamp: TimeInterval = -.infinity
    private var inside = false
    private static let gestureGap: TimeInterval = 0.15

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }

    func configure(focus: GitScrollFocus, split: GitScrollFocus.Split,
                   layout: GitScrollFocus.Layout, enabled: Bool, restoreAnimation: Animation?) {
        if self.focus !== focus || generation != focus.generation || !enabled {
            clearGesture()
            restoreTask?.cancel()
            restoreTask = nil
        }
        self.focus = focus
        self.split = split
        self.layout = layout
        self.enabled = enabled
        self.restoreAnimation = restoreAnimation
        generation = focus.generation
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let input = WheelEvent(event)
            let result: WheelEvent = assumeMainActor {
                guard let self, let event = input.value else { return input }
                return WheelEvent(self.handle(event))
            }
            return result.value
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        inside = true
        restoreTask?.cancel()
        restoreTask = nil
    }

    override func mouseExited(with event: NSEvent) {
        inside = false
        restoreAfterInput()
    }

    func detach() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        restoreTask?.cancel()
        restoreTask = nil
        clearGesture()
        inside = false
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        restoreTask?.cancel()
    }

    private func clearGesture() {
        latchedScroll = nil
        latchedRegion = nil
        lastTimestamp = -.infinity
    }

    private func restoreAfterInput() {
        restoreTask?.cancel()
        restoreTask = nil
        guard let focus, focus.reading != nil else { return }
        let delay = max(0, Self.gestureGap - (ProcessInfo.processInfo.systemUptime - lastTimestamp))
        if delay == 0 {
            withAnimation(restoreAnimation) { focus.reset() }
            clearGesture()
            return
        }
        let expected = focus.generation
        restoreTask = Task { [weak self, weak focus] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, let focus, !self.inside,
                  focus.generation == expected else { return }
            withAnimation(self.restoreAnimation) { focus.reset() }
            self.clearGesture()
            self.restoreTask = nil
        }
    }

    private func region(at location: NSPoint, layout: GitScrollFocus.Layout) -> GitScrollFocus.Region? {
        let point = convert(location, from: nil)
        guard bounds.contains(point), visibleRect.contains(point) else { return nil }
        let y = isFlipped ? point.y - bounds.minY : bounds.maxY - point.y
        if y < layout.changesVisible, !layout.changesHidden { return .changes }
        if y >= layout.changesVisible + layout.changesHeaderHeight,
           y < layout.available + layout.changesHeaderHeight, !layout.graphHidden { return .graph }
        return nil
    }

    /// Returns the original event for normal native scrolling and consumes
    /// only boundary events whose distance is shared with the split.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard enabled, let focus, let split, let layout, let window,
              event.window === window, window.isKeyWindow, window.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return event }
        if generation != focus.generation {
            clearGesture()
            generation = focus.generation
        }
        guard event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty,
              abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) else { return event }

        let momentum = !event.momentumPhase.isEmpty
        let starts = event.phase.contains(.began) || event.phase.contains(.mayBegin)
        let continuing = !starts && event.timestamp - lastTimestamp <= Self.gestureGap
            && (!event.phase.isEmpty || momentum || event.locationInWindow == lastLocation)
        let hoveredRegion = region(at: event.locationInWindow, layout: layout)
        let hoveredScroll = hoveredRegion.flatMap { focus.viewport(for: $0) }

        let region: GitScrollFocus.Region
        let scroll: NSScrollView
        if continuing, let latchedRegion, let latchedScroll, latchedScroll.window === window {
            region = latchedRegion
            scroll = latchedScroll
        } else {
            // Momentum that began in another component must stay there.
            guard !momentum, let hoveredRegion, let hoveredScroll else { return event }
            region = hoveredRegion
            scroll = hoveredScroll
            latchedRegion = region
            latchedScroll = scroll
        }
        lastTimestamp = event.timestamp
        lastLocation = event.locationInWindow
        let pointer = convert(event.locationInWindow, from: nil)
        inside = bounds.contains(pointer) && visibleRect.contains(pointer)

        defer {
            if !inside { restoreAfterInput() }
            if event.phase.contains(.cancelled) || event.momentumPhase.contains(.ended) {
                clearGesture()
            }
        }

        // Coarse wheels report lines; precise devices report points.
        let scale = event.hasPreciseScrollingDeltas ? 1 : max(1, scroll.verticalLineScroll)
        let distance = -event.scrollingDeltaY * scale
        let offset = Self.offset(in: scroll)
        let viewport = scroll.documentVisibleRect
        let range = max(0, (scroll.documentView?.bounds.height ?? 0) - viewport.height)
        let remainder = inside ? focus.distribute(distance, in: region, offset: offset,
                                                  canScrollDown: offset < range, split: split) : distance
        if remainder != distance {
            Self.move(scroll, by: remainder)
            return nil
        }
        if hoveredScroll !== scroll {
            // The divider can move underneath a stationary pointer. Keep
            // the native gesture with the viewport that received its start.
            scroll.scrollWheel(with: event)
            return nil
        }
        return event
    }

    static func offset(in scroll: NSScrollView) -> CGFloat {
        guard let document = scroll.documentView else { return 0 }
        let visible = scroll.documentVisibleRect
        return max(0, document.isFlipped ? visible.minY - document.bounds.minY
                   : document.bounds.maxY - visible.maxY)
    }

    static func move(_ scroll: NSScrollView, by distance: CGFloat) {
        guard distance != 0, let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let direction: CGFloat = document.isFlipped ? 1 : -1
        let bounds = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: distance * direction))
        clip.scroll(to: bounds.origin)
        scroll.reflectScrolledClipView(clip)
    }
}

// The local AppKit monitor runs synchronously on the main thread. The event
// only crosses the same actor-isolation boundary as the existing tab monitor.
private struct WheelEvent: @unchecked Sendable {
    let value: NSEvent?
    init(_ value: NSEvent?) { self.value = value }
}

import AppKit

/// Geometry is in the unflipped code pane's coordinates.
struct DiffHunkControlsPlacement: Equatable {
    enum Attachment: Equatable { case top, bottom }

    let frame: CGRect
    let attachment: Attachment

    static func resolve(
        hunk: CGRect, viewport: CGRect, size: CGSize,
        occupied: [CGRect], caret: CGRect?
    ) -> Self? {
        guard hunk.intersection(viewport).height > 0,
              size.width > 0, size.height > 0, size.height <= viewport.height else { return nil }
        let x = viewport.maxX - size.width - 10
        guard x >= viewport.minX else { return nil }

        let top = min(hunk.maxY, viewport.maxY) - size.height
        let bottom = max(hunk.minY, viewport.minY)
        let slots: [(CGFloat, Attachment)] = [
            (top, .top), (hunk.maxY, .bottom),
            (bottom, .bottom), (hunk.minY - size.height, .top)
        ]
        func overlapsRow(_ frame: CGRect, _ other: CGRect) -> Bool {
            min(frame.maxY, other.maxY) - max(frame.minY, other.minY) > 0.25
        }
        func slot(_ y: CGFloat, _ edge: Attachment, avoidCaretRow: Bool) -> Self? {
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            guard viewport.contains(frame), !occupied.contains(where: { overlapsRow(frame, $0) })
            else { return nil }
            if let caret, overlapsRow(frame, caret),
               avoidCaretRow || (caret.minX < frame.maxX && frame.minX < caret.maxX) { return nil }
            return Self(frame: frame, attachment: edge)
        }

        if top >= bottom {
            for (y, edge) in slots {
                if let result = slot(y, edge, avoidCaretRow: true) { return result }
            }
        }
        // Keep a partly visible hunk attached to the viewport; don't jump into
        // an adjoining change or paint over the insertion point.
        return slot(max(viewport.minY, top), .top, avoidCaretRow: false)
    }
}

/// A pair of plain native text buttons in one shape, with only the free edge
/// rounded. The attached edge meets the change without a pill border.
final class DiffHunkControlsStrip: NSView {
    private let actions: [GitDiffHunk.Action]
    private var buttons: [(view: DiffHunkActionButton, width: CGFloat)] = []
    let rowHeight: CGFloat
    private let onAction: (GitDiffHunk.Action) -> Void
    var attachment: DiffHunkControlsPlacement.Attachment = .top {
        didSet { if attachment != oldValue { needsDisplay = true } }
    }

    init(actions: [GitDiffHunk.Action], lineHeight: CGFloat, onAction: @escaping (GitDiffHunk.Action) -> Void) {
        self.actions = actions
        rowHeight = lineHeight
        self.onAction = onAction
        super.init(frame: .zero)
        for (index, action) in actions.enumerated() {
            let button = DiffHunkActionButton(title: action.title, target: self, action: #selector(performHunkAction(_:)))
            button.tag = index
            button.isBordered = false
            button.refusesFirstResponder = true
            button.font = NSFont.systemFont(ofSize: min(13, max(8, lineHeight - 5)), weight: .medium)
            button.setBaileyTooltip(action.title)
            button.setAccessibilityIdentifier("bailey.diff.hunk." + action.rawValue)
            buttons.append((button, ceil(button.intrinsicContentSize.width) + 8))
            addSubview(button)
        }
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var contentWidth: CGFloat {
        buttons.reduce(6) { $0 + $1.width } + CGFloat(max(0, buttons.count - 1)) * 2
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 3
        for (button, width) in buttons {
            button.frame = CGRect(x: x, y: 0, width: width, height: bounds.height)
            x += width + 2
        }
    }

    func applyPalette() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = Theme.terminal(dark: dark)
        let foreground = theme.foregroundNSColor
        let hover = theme.backgroundNSColor.blended(withFraction: 0.10, of: foreground) ?? theme.backgroundNSColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        for (button, _) in buttons {
            button.hoverFill = hover
            guard let font = button.font else { continue }
            button.attributedTitle = NSAttributedString(string: actions[button.tag].title, attributes: [
                .font: font, .foregroundColor: foreground, .paragraphStyle: paragraph
            ])
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = Theme.terminal(dark: dark)
        let background = theme.backgroundNSColor
        let border = background.blended(withFraction: 0.20, of: theme.foregroundNSColor) ?? theme.foregroundNSColor
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        guard rect.height > 1, rect.width > 1 else { return }
        let radius = min(6, rect.height / 2, rect.width / 2)
        let path = NSBezierPath()

        // Build the open outline with the attached edge at the top.
        path.move(to: CGPoint(x: rect.minX, y: bounds.maxY))
        path.line(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.curve(to: CGPoint(x: rect.minX + radius, y: rect.minY),
                   controlPoint1: CGPoint(x: rect.minX, y: rect.minY + radius * 0.45),
                   controlPoint2: CGPoint(x: rect.minX + radius * 0.45, y: rect.minY))
        path.line(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.curve(to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                   controlPoint1: CGPoint(x: rect.maxX - radius * 0.45, y: rect.minY),
                   controlPoint2: CGPoint(x: rect.maxX, y: rect.minY + radius * 0.45))
        path.line(to: CGPoint(x: rect.maxX, y: bounds.maxY))
        if attachment == .bottom {
            path.transform(using: AffineTransform(m11: 1, m12: 0, m21: 0, m22: -1,
                                                  tX: 0, tY: bounds.maxY + bounds.minY))
        }
        background.setFill()
        path.fill()
        border.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    func actionCursor(at pointInWindow: CGPoint) -> NSCursor? {
        let point = convert(pointInWindow, from: nil)
        guard bounds.contains(point),
              let button = buttons.first(where: { $0.view.frame.contains(point) })?.view else { return nil }
        return button.isEnabled ? .pointingHand : .operationNotAllowed
    }

    override func scrollWheel(with event: NSEvent) {
        if let pane = superview as? DiffCodePaneView { pane.scrollView.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }

    @objc private func performHunkAction(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        onAction(actions[sender.tag])
    }
}


private final class DiffHunkActionButton: NSButton {
    var hoverFill: NSColor = .clear
    private var pointerTracking: NSTrackingArea?
    private var pointed = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [
            .activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate
        ], owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: isEnabled ? .pointingHand : .operationNotAllowed)
    }

    override func cursorUpdate(with event: NSEvent) { updatePointer() }

    override func mouseEntered(with event: NSEvent) {
        pointed = true
        needsDisplay = true
        updatePointer()
    }

    override func mouseMoved(with event: NSEvent) { updatePointer() }

    private func updatePointer() {
        (isEnabled ? NSCursor.pointingHand : NSCursor.operationNotAllowed).set()
    }

    override func mouseExited(with event: NSEvent) {
        pointed = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if pointed && isEnabled {
            hoverFill.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
        }
        super.draw(dirtyRect)
    }
}

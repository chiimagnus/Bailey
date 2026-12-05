import AppKit
import GhosttyTheme
import SwiftUI

/// The scroll view holds the sheet's logical extent; only the viewport has drawable cells.
@MainActor
final class XLSXGridView: NSView {
    let scrollView = NSScrollView()
    private let document = XLSXScrollDocument()
    private let canvas = XLSXGridCanvas()
    private weak var owner: XLSXDataPreview?
    private var renderedSheet: XLSXWorkbook.Sheet?
    private var lastReveal = 0
    private var lastTheme: GhosttyThemeDefinition?
    private var movingViewport = false

    var canFocus: () -> Bool = { false }
    var isActive: () -> Bool = { false }
    var onFocused: () -> Void = {}
    var onInspect: (String) -> Void = { _ in }
    var pasteboard: () -> NSPasteboard = { .general }

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.documentView = document
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)
        document.addSubview(canvas)
        canvas.grid = self
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.table)
        canvas.setAccessibilityIdentifier("bailey.xlsx.grid")
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    required init?(coder: NSCoder) { nil }

    var currentSheet: XLSXWorksheet? { owner?.sheet }
    var selection: XLSXSelection? { owner?.selection }
    var highlighted: XLSXCoordinate? { owner?.currentMatch }
    var available: Bool { window?.isKeyWindow == true && !isHiddenOrHasHiddenAncestor }

    func update(_ owner: XLSXDataPreview, theme: GhosttyThemeDefinition, fontSize: CGFloat) {
        self.owner = owner
        owner.mountGrid(self)
        if lastTheme != theme {
            lastTheme = theme
            canvas.palette = DelimitedPalette(theme)
        }
        let changedSheet = renderedSheet != owner.sheet?.sheet
        let changedFont = canvas.typography.cell.pointSize != fontSize
        renderedSheet = owner.sheet?.sheet
        if changedFont { canvas.typography = XLSXGridTypography(size: fontSize) }
        if changedSheet || changedFont {
            canvas.gutterWidth = canvas.typography.recordGutterWidth(owner.sheet?.extent.row ?? 1)
            updateExtent()
            if changedSheet {
                setOrigin(owner.gridOffset)
                lastReveal = owner.revealRevision
            }
        }
        if owner.revealRevision != lastReveal, let coordinate = owner.selection?.edge {
            lastReveal = owner.revealRevision
            reveal(coordinate)
        }
        canvas.needsDisplay = true
    }

    func detach() {
        owner?.unmountGrid(self)
        owner = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            if let window { center.removeObserver(self, name: name, object: window) }
            if let newWindow { center.addObserver(self, selector: #selector(windowKeyChanged), name: name, object: newWindow) }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowKeyChanged() {
        owner?.mountGrid(self)
        canvas.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { owner?.unmountGrid(self) }
        else { owner?.mountGrid(self) }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        updateExtent()
    }

    private func updateExtent() {
        let clip = scrollView.contentView
        let extent = currentSheet?.extent ?? XLSXCoordinate(row: 1, column: 1)
        document.frame.size = NSSize(
            width: max(clip.bounds.width, canvas.gutterWidth + CGFloat(extent.column) * canvas.columnWidth),
            height: max(clip.bounds.height, canvas.headerHeight + CGFloat(extent.row) * canvas.rowHeight)
        )
        viewportChanged()
    }

    @objc private func viewportChanged() {
        let viewport = scrollView.contentView.bounds
        canvas.frame = viewport
        canvas.offset = viewport.origin
        canvas.needsDisplay = true
        if !movingViewport { owner?.gridOffset = viewport.origin }
    }

    private func setOrigin(_ point: CGPoint) {
        let clip = scrollView.contentView
        movingViewport = true
        defer { movingViewport = false }
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: point, size: clip.bounds.size)).origin)
        scrollView.reflectScrolledClipView(clip)
        viewportChanged()
        owner?.gridOffset = clip.bounds.origin
    }

    func reveal(_ coordinate: XLSXCoordinate) {
        let visible = scrollView.contentView.bounds
        let cell = canvas.documentRect(for: coordinate)
        var origin = visible.origin
        if cell.minX < visible.minX + canvas.gutterWidth { origin.x = cell.minX - canvas.gutterWidth }
        else if cell.maxX > visible.maxX { origin.x = cell.maxX - visible.width }
        if cell.minY < visible.minY + canvas.headerHeight { origin.y = cell.minY - canvas.headerHeight }
        else if cell.maxY > visible.maxY { origin.y = cell.maxY - visible.height }
        if origin != visible.origin { setOrigin(origin) }
    }

    func focus() {
        guard available, canFocus() else { return }
        window?.makeFirstResponder(canvas)
    }

    func select(_ coordinate: XLSXCoordinate, extending: Bool, bringsFocus: Bool) {
        guard available, canFocus(), let owner else { return }
        if bringsFocus { onFocused(); focus() }
        owner.selectCell(coordinate, extending: extending)
        canvas.needsDisplay = true
    }

    func inspectSelection(at target: XLSXCoordinate? = nil) {
        guard available, isActive(), let coordinate = target ?? selection?.edge,
              let value = currentSheet?.cells[coordinate]?.displayText, !value.isEmpty else { return }
        onInspect(value)
    }

    func copySelection() {
        guard canCopy else { return }
        owner?.copySelection(canPublish: { [weak self] in self?.canCopy == true }) { [weak self] text in
            guard let board = self?.pasteboard() else { return }
            board.clearContents()
            board.setString(text, forType: .string)
        }
    }

    var canCopy: Bool {
        available && isActive() && window?.firstResponder === canvas && selection != nil
    }

    func isMatch(_ coordinate: XLSXCoordinate) -> Bool { owner?.isMatch(coordinate) == true }
}

@MainActor
private final class XLSXScrollDocument: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class XLSXGridCanvas: NSView, NSMenuItemValidation {
    weak var grid: XLSXGridView?
    lazy var palette = DelimitedPalette(Theme.terminal(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua))
    var typography = XLSXGridTypography(size: CGFloat(FontSizeRole.table.defaultSize))
    var offset = CGPoint.zero
    private var accessibilityCells: [XLSXAccessibleCell] = []
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    var rowHeight: CGFloat { typography.rowHeight() }
    var headerHeight: CGFloat { rowHeight }
    lazy var gutterWidth = typography.recordGutterWidth(1)
    var columnWidth: CGFloat { ceil(max(118, typography.cell.pointSize * 8)) }

    func documentRect(for coordinate: XLSXCoordinate) -> NSRect {
        NSRect(x: gutterWidth + CGFloat(coordinate.column - 1) * columnWidth,
               y: headerHeight + CGFloat(coordinate.row - 1) * rowHeight,
               width: columnWidth, height: rowHeight)
    }

    private func localRect(_ coordinate: XLSXCoordinate) -> NSRect {
        documentRect(for: coordinate).offsetBy(dx: -offset.x, dy: -offset.y)
    }

    private var dataArea: NSRect {
        NSRect(x: gutterWidth, y: headerHeight,
               width: max(0, bounds.width - gutterWidth), height: max(0, bounds.height - headerHeight))
    }

    private func visibleCells() -> (ClosedRange<Int>, ClosedRange<Int>)? {
        guard let extent = grid?.currentSheet?.extent, !dataArea.isEmpty else { return nil }
        let startRow = max(1, Int(offset.y / rowHeight) + 1)
        let startColumn = max(1, Int(offset.x / columnWidth) + 1)
        let endRow = min(extent.row, Int(ceil((offset.y + dataArea.height) / rowHeight)))
        let endColumn = min(extent.column, Int(ceil((offset.x + dataArea.width) / columnWidth)))
        guard startRow <= endRow, startColumn <= endColumn else { return nil }
        return (startRow...endRow, startColumn...endColumn)
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = self.palette
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        palette.background.setFill()
        dirtyRect.fill()
        guard let (rows, columns) = visibleCells(), let grid else { return }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: dataArea).addClip()
        for row in rows {
            for column in columns {
                let at = XLSXCoordinate(row: row, column: column)
                let frame = localRect(at)
                guard frame.intersects(dirtyRect) else { continue }
                let selected = grid.selection?.contains(at) == true
                if grid.highlighted == at {
                    NSColor.systemOrange.withAlphaComponent(0.35).setFill(); frame.fill()
                } else if selected {
                    (grid.isActive() ? palette.selection : palette.inactiveSelection).setFill(); frame.fill()
                } else if grid.isMatch(at) {
                    NSColor.systemYellow.withAlphaComponent(0.23).setFill(); frame.fill()
                }
                if let value = grid.currentSheet?.cells[at] {
                    let color = if selected && grid.highlighted != at { palette.selectedText }
                        else if case .number = value { palette.numeric }
                        else { palette.text }
                    drawLabel(value.displayText, font: typography.cell, color: color, in: frame)
                }
                DelimitedCellLayout.drawRules(in: frame, color: palette.grid, pixel: pixel)
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        palette.background.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: headerHeight).fill()
        NSRect(x: 0, y: headerHeight, width: gutterWidth, height: dataArea.height).fill()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: gutterWidth, y: 0, width: dataArea.width, height: headerHeight)).addClip()
        for column in columns {
            let x = gutterWidth + CGFloat(column - 1) * columnWidth - offset.x
            let frame = NSRect(x: x, y: 0, width: columnWidth, height: headerHeight)
            drawLabel(DelimitedCellLayout.columnLabel(column), font: typography.column, color: palette.text, in: frame)
            DelimitedCellLayout.drawRules(in: frame, color: palette.grid, pixel: pixel)
        }
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: 0, y: headerHeight, width: gutterWidth, height: dataArea.height)).addClip()
        for row in rows {
            let y = headerHeight + CGFloat(row - 1) * rowHeight - offset.y
            let frame = NSRect(x: 0, y: y, width: gutterWidth, height: rowHeight)
            DelimitedCellLayout.drawRecordLabel(String(row), font: typography.record, color: palette.recordText,
                                              in: frame, rowHeight: rowHeight, scale: typography.scale)
            DelimitedCellLayout.drawRules(in: frame, color: palette.grid, pixel: pixel)
        }
        NSGraphicsContext.restoreGraphicsState()
        let corner = NSRect(x: 0, y: 0, width: gutterWidth, height: headerHeight)
        DelimitedCellLayout.drawRecordLabel("#", font: typography.record, color: palette.recordText,
                                          in: corner, rowHeight: headerHeight, scale: typography.scale)
        DelimitedCellLayout.drawRules(in: corner, color: palette.grid, pixel: pixel)
    }

    private func drawLabel(_ value: String, font: NSFont, color: NSColor, in frame: NSRect) {
        let firstLine = value.utf16.prefix(512).prefix(while: { $0 != 10 && $0 != 13 })
        DelimitedCellLayout.draw(String(decoding: firstLine, as: UTF16.self), font: font, color: color,
                               in: DelimitedCellLayout.textRect(in: frame, scale: typography.scale),
                               lineHeight: typography.lineHeight)
    }

    private func coordinate(at point: NSPoint, clamped: Bool = false) -> XLSXCoordinate? {
        guard let extent = grid?.currentSheet?.extent, clamped || dataArea.contains(point) else { return nil }
        let row = Int(floor((point.y - headerHeight + offset.y) / rowHeight)) + 1
        let column = Int(floor((point.x - gutterWidth + offset.x) / columnWidth)) + 1
        if !clamped, (row < 1 || row > extent.row || column < 1 || column > extent.column) { return nil }
        return XLSXCoordinate(row: min(max(1, row), extent.row), column: min(max(1, column), extent.column))
    }

    override func mouseDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.control) else { return }
        guard let coordinate = coordinate(at: convert(event.locationInWindow, from: nil)) else { return }
        grid?.select(coordinate, extending: event.modifierFlags.contains(.shift), bringsFocus: true)
        if event.clickCount == 2 { grid?.inspectSelection() }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grid, grid.available, grid.isActive(), grid.window?.firstResponder === self,
              let coordinate = coordinate(at: convert(event.locationInWindow, from: nil), clamped: true) else { return }
        grid.select(coordinate, extending: true, bringsFocus: false)
        grid.reveal(coordinate)
    }

    override func scrollWheel(with event: NSEvent) {
        grid?.scrollView.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let grid, let extent = grid.currentSheet?.extent, grid.isActive(),
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        let current = grid.selection?.edge ?? XLSXCoordinate(row: 1, column: 1)
        let delta: (Int, Int)
        switch event.keyCode {
        case 123: delta = (0, -1)
        case 124: delta = (0, 1)
        case 125: delta = (1, 0)
        case 126: delta = (-1, 0)
        case 36, 76: grid.inspectSelection(); return
        default: super.keyDown(with: event); return
        }
        let target = XLSXCoordinate(row: min(max(1, current.row + delta.0), extent.row),
                                    column: min(max(1, current.column + delta.1), extent.column))
        grid.select(target, extending: event.modifierFlags.contains(.shift), bringsFocus: false)
        grid.reveal(target)
    }

    @objc func copy(_ sender: Any?) { grid?.copySelection() }
    private struct Inspection {
        let cell: XLSXCoordinate
        let sheet: XLSXWorkbook.Sheet
    }

    @objc private func inspect(_ sender: NSMenuItem) {
        guard let inspection = sender.representedObject as? Inspection,
              grid?.currentSheet?.sheet == inspection.sheet else { return }
        grid?.inspectSelection(at: inspection.cell)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return grid?.canCopy == true }
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let grid, grid.available, grid.isActive(),
              let coordinate = coordinate(at: convert(event.locationInWindow, from: nil)) else { return nil }
        if grid.selection?.contains(coordinate) != true {
            grid.select(coordinate, extending: false, bringsFocus: false)
        }
        grid.focus()
        let menu = NSMenu()
        let copy = NSMenuItem(title: String(localized: "Copy", table: "Interface"), action: #selector(copy(_:)), keyEquivalent: "c")
        copy.target = self
        menu.addItem(copy)
        if let sheet = grid.currentSheet, sheet.cells[coordinate]?.displayText.isEmpty == false {
            let inspect = NSMenuItem(title: String(localized: "Show Cell Value", table: "Editor"),
                                    action: #selector(inspect(_:)), keyEquivalent: "")
            inspect.target = self
            inspect.representedObject = Inspection(cell: coordinate, sheet: sheet.sheet)
            menu.addItem(inspect)
        }
        return menu
    }

    override func accessibilityChildren() -> [Any]? {
        guard let (rows, columns) = visibleCells(), let grid else { return [] }
        accessibilityCells = rows.flatMap { row in
            columns.map { column in
                let at = XLSXCoordinate(row: row, column: column)
                let value = grid.currentSheet?.cells[at]?.displayText ?? ""
                let label = DelimitedCellLayout.columnLabel(column) + String(row)
                return XLSXAccessibleCell(coordinate: at, frame: localRect(at).intersection(dataArea),
                                          label: label, value: value, grid: grid, parent: self)
            }
        }
        return accessibilityCells
    }
}

nonisolated private final class XLSXAccessibleCell: NSAccessibilityElement {
    private let press: @MainActor @Sendable () -> Void

    @MainActor init(coordinate: XLSXCoordinate, frame: NSRect, label: String, value: String,
         grid: XLSXGridView, parent: XLSXGridCanvas) {
        press = { [weak grid] in
            grid?.select(coordinate, extending: false, bringsFocus: true)
        }
        super.init()
        setAccessibilityRole(.cell)
        setAccessibilityLabel(label)
        setAccessibilityValue(value)
        setAccessibilityIdentifier("bailey.xlsx.cell.\(coordinate.row).\(coordinate.column)")
        setAccessibilityParent(parent)
        if let window = parent.window {
            setAccessibilityFrame(window.convertToScreen(parent.convert(frame, to: nil)))
        }
    }

    override func accessibilityPerformPress() -> Bool {
        let press = press
        Task { @MainActor in press() }
        return true
    }
}

struct XLSXNativeGrid: NSViewRepresentable {
    let data: XLSXDataPreview
    let theme: GhosttyThemeDefinition
    let fontSize: CGFloat
    let canFocus: () -> Bool
    let isActive: () -> Bool
    let onFocused: () -> Void
    let onInspect: (String) -> Void

    func makeNSView(context: Context) -> XLSXGridView { XLSXGridView(frame: .zero) }

    func updateNSView(_ view: XLSXGridView, context: Context) {
        view.canFocus = canFocus
        view.isActive = isActive
        view.onFocused = onFocused
        view.onInspect = onInspect
        view.update(data, theme: theme, fontSize: fontSize)
    }

    static func dismantleNSView(_ view: XLSXGridView, coordinator: Void) { view.detach() }
}

private struct XLSXGridTypography {
    let cell: NSFont
    let column: NSFont
    let record: NSFont
    let lineHeight: CGFloat
    let scale: CGFloat

    init(size: CGFloat) {
        cell = .monospacedSystemFont(ofSize: size, weight: .regular)
        column = .systemFont(ofSize: size, weight: .medium)
        record = .monospacedSystemFont(ofSize: DelimitedCellLayout.recordNumberSize(for: size), weight: .regular)
        lineHeight = DelimitedCellLayout.lineHeight(font: cell, header: column, records: record)
        scale = DelimitedCellLayout.scale(for: size)
    }

    func rowHeight(lines: Int = 1) -> CGFloat {
        DelimitedCellLayout.rowHeight(lines: lines, lineHeight: lineHeight, scale: scale)
    }

    func recordGutterWidth(_ lastRow: Int) -> CGFloat {
        let attributes: [NSAttributedString.Key: Any] = [.font: record]
        let numberWidth = ("0" as NSString).size(withAttributes: attributes).width * CGFloat(String(lastRow).count)
        let markerWidth = ("#" as NSString).size(withAttributes: attributes).width
        return ceil(max(numberWidth, markerWidth) + 2 * DelimitedCellLayout.horizontalPadding(scale: scale))
    }
}

extension DelimitedCellLayout {
    nonisolated static func columnLabel(_ oneBasedColumn: Int) -> String {
        var value = oneBasedColumn
        var symbols: [UInt8] = []
        while value > 0 {
            value -= 1
            symbols.append(UInt8(value % 26) + 65)
            value /= 26
        }
        return String(decoding: symbols.reversed(), as: UTF8.self)
    }

    fileprivate static func drawRecordLabel(
        _ title: String, font: NSFont, color: NSColor, in rect: NSRect, rowHeight: CGFloat, scale: CGFloat
    ) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let text = title as NSString
        let size = text.size(withAttributes: attributes)
        let padding = horizontalPadding(scale: scale)
        text.draw(at: NSPoint(x: max(rect.minX, rect.maxX - size.width - padding),
                              y: floor(rect.minY + min(rect.height, rowHeight) / 2 - size.height / 2)),
                  withAttributes: attributes)
    }

    fileprivate static func drawRules(in rect: NSRect, color: NSColor, pixel: CGFloat) {
        color.setFill()
        NSRect(x: rect.maxX - pixel, y: rect.minY, width: pixel, height: rect.height).fill()
        NSRect(x: rect.minX, y: rect.maxY - pixel, width: rect.width, height: pixel).fill()
    }
}

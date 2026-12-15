import AppKit

/// Whole-document annotations share the editor's displayed rows, not UTF-16 percentages.
nonisolated struct EditorOverviewMark: Equatable, Sendable {
    enum Kind: Int, CaseIterable, Sendable {
        case added, removed, modified, find, current
        var isSearch: Bool { self == .find || self == .current }
    }
    var start: CGFloat
    var end: CGFloat
    var kind: Kind
}

nonisolated enum EditorOverviewGeometry {
    static let width: CGFloat = 3
    static let minimumMarkHeight: CGFloat = 6

    static func rectangles(_ marks: [EditorOverviewMark], documentHeight: CGFloat,
                           bounds: CGRect) -> [(kind: EditorOverviewMark.Kind, frame: CGRect)] {
        guard bounds.width > 0, bounds.height > 0, documentHeight.isFinite, documentHeight > 0 else { return [] }
        let ratio = bounds.height / documentHeight
        func stripe(for mark: EditorOverviewMark) -> CGRect {
            let height = min(bounds.height, max(minimumMarkHeight, (mark.end - mark.start) * ratio))
            let center = (mark.start + mark.end) * ratio / 2
            let y = min(max(0, center - height / 2), bounds.height - height)
            return CGRect(x: bounds.minX, y: bounds.minY + y, width: bounds.width, height: height)
        }

        let valid = marks.filter { $0.start.isFinite && $0.end.isFinite }
        let active = valid.first { $0.kind == .current }.map(stripe)
        var result: [(kind: EditorOverviewMark.Kind, frame: CGRect)] = []
        func append(_ kind: EditorOverviewMark.Kind, _ rect: CGRect) {
            // Orange owns its pixels; keep the visible parts of nearby yellow marks.
            guard kind == .find, let active, rect.intersects(active) else {
                result.append((kind, rect))
                return
            }
            if rect.minY < active.minY {
                result.append((kind, CGRect(x: rect.minX, y: rect.minY, width: rect.width,
                                            height: active.minY - rect.minY)))
            }
            if rect.maxY > active.maxY {
                result.append((kind, CGRect(x: rect.minX, y: active.maxY, width: rect.width,
                                            height: rect.maxY - active.maxY)))
            }
        }

        for kind in EditorOverviewMark.Kind.allCases {
            let sorted = valid.filter { $0.kind == kind }.map(stripe).sorted { $0.minY < $1.minY }
            var pending: CGRect?
            for rect in sorted {
                if let previous = pending, previous.maxY + 1 >= rect.minY {
                    pending = previous.union(rect)
                } else {
                    if let pending { append(kind, pending) }
                    pending = rect
                }
            }
            if let pending { append(kind, pending) }
        }
        return result
    }

    /// Each screen bin takes the real outer hit positions from the compressed
    /// index, excluding the active hit. Both colors use the same projection.
    @MainActor
    static func searchMarks(find: TextFind?, railHeight: CGFloat, documentHeight: CGFloat,
                            contentBottom: CGFloat, length: Int, lineHeight: CGFloat,
                            offsets: (CGFloat, CGFloat) -> Range<Int>,
                            lineY: (Int) -> CGFloat) -> [EditorOverviewMark] {
        guard let find, find.isPresented, (find.total ?? 0) > 0 else { return [] }
        var marks: [EditorOverviewMark] = []
        func append(_ lower: Int, _ upper: Int, kind: EditorOverviewMark.Kind) {
            let start = lineY(lower)
            marks.append(.init(start: start, end: max(start, lineY(upper)) + lineHeight, kind: kind))
        }
        let bins = max(1, Int(ceil(railHeight / 3)))
        for bin in 0..<bins {
            let firstY = CGFloat(bin) / CGFloat(bins) * documentHeight
            if firstY > contentBottom { break }
            let lastY = CGFloat(bin + 1) / CGFloat(bins) * documentHeight
            let range = offsets(firstY, lastY)
            guard range.lowerBound < length else { continue }
            let visible = NSRange(location: range.lowerBound, length: max(1, range.count))
            if let hits = find.overviewHitEndpoints(in: visible) {
                append(hits.lowerBound, hits.upperBound, kind: .find)
            }
        }
        if let hits = find.overviewHitEndpoints(in: NSRange(location: length, length: 1)) {
            append(hits.lowerBound, hits.upperBound, kind: .find)
        }
        if let current = find.currentMatch {
            append(current.location, current.location + max(0, current.length - 1), kind: .current)
        }
        return marks
    }
}

/// Sparse native anchors refine unlaid-out rows without laying out the whole document.
struct SourceOverviewProjection {
    let editor: NativeCodeTextView
    let rows: Int
    let height: CGFloat
    let contentHeight: CGFloat
    private let lines: NativeTextLineIndex?
    private var anchors: [(position: CGFloat, y: CGFloat)] = []
    private var visualLines: [(range: NSRange, y: CGFloat)] = []

    init(editor: NativeCodeTextView) {
        self.editor = editor
        rows = max(1, editor.totalVisibleSourceRows)
        height = max(1, editor.frame.height)
        lines = editor.sourceNativeLineIndexSnapshot
        let font = editor.gutterNumberFont
        let rowHeight = max(1, ceil(NSLayoutManager().defaultLineHeight(for: font)))
        contentHeight = editor.wrapsLines
            ? min(height, max(rowHeight, editor.nativeLayoutManager.usageBoundsForTextContainer.maxY
                              + editor.textContainerOrigin.y))
            : min(height, CGFloat(rows) * rowHeight)
        anchors = [(0, editor.textContainerOrigin.y), (CGFloat(rows), contentHeight)]
        guard editor.wrapsLines,
              let layout = editor.textLayoutManager, let manager = editor.textContentStorage,
              let viewport = layout.textViewportLayoutController.viewportRange else { return }
        let clip = editor.visibleRect
        layout.enumerateTextLayoutFragments(in: viewport) { fragment in
            guard fragment.state == .layoutAvailable else { return true }
            let start = manager.offset(from: manager.documentRange.location, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments where line.characterRange.length > 0 {
                let y = fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + editor.textContainerOrigin.y
                guard y + line.typographicBounds.height >= clip.minY, y <= clip.maxY else { continue }
                visualLines.append((NSRange(location: start + line.characterRange.location,
                                             length: line.characterRange.length), y))
                anchors.append((position(at: start + line.characterRange.location), y))
                anchors.append((position(at: start + NSMaxRange(line.characterRange)),
                                y + line.typographicBounds.height))
            }
            return true
        }
        anchors.sort { $0.position == $1.position ? $0.y < $1.y : $0.position < $1.position }
        var ordered: [(position: CGFloat, y: CGFloat)] = []
        for anchor in anchors {
            guard anchor.position >= 0, anchor.position <= CGFloat(rows),
                  anchor.y >= 0, anchor.y <= height else { continue }
            if let last = ordered.last {
                guard anchor.position > last.position, anchor.y >= last.y else { continue }
            }
            ordered.append(anchor)
        }
        anchors = ordered
    }

    func position(at offset: Int) -> CGFloat {
        let visible = editor.sourceDisplayRow(forUTF16: offset)
        guard editor.wrapsLines, let lines, (0..<lines.length).contains(offset) else { return CGFloat(visible) }
        let native = lines.row(at: offset)
        let first = lines.offset(atLine: native)
        guard editor.sourceUTF16Offset(forDisplayRow: visible) == first else { return CGFloat(visible) }
        let length = max(1, lines.offset(atLine: native + 1) - first)
        return CGFloat(visible) + CGFloat(offset - first) / CGFloat(length)
    }

    func sourceOffset(at position: CGFloat, roundingUp: Bool) -> Int {
        let row = min(rows, max(0, Int(position.rounded(.down))))
        if row >= rows { return lines?.length ?? editor.textStorage?.length ?? 0 }
        let first = editor.sourceUTF16Offset(forDisplayRow: row)
        guard editor.wrapsLines, let lines else {
            if roundingUp, row + 1 >= rows { return lines?.length ?? editor.textStorage?.length ?? first }
            return roundingUp ? editor.sourceUTF16Offset(forDisplayRow: row + 1) : first
        }
        let native = lines.row(at: first)
        let length = lines.offset(atLine: native + 1) - first
        let fraction = min(1, max(0, position - CGFloat(row)))
        let delta = CGFloat(length) * fraction
        return min(lines.length, first + Int(delta.rounded(roundingUp ? .up : .down)))
    }

    func lineY(atUTF16 offset: Int, preceding: Bool = false) -> CGFloat {
        let length = lines?.length ?? editor.textStorage?.length ?? 0
        let candidate = max(0, preceding && offset > 0 ? offset - 1 : offset)
        if !preceding, candidate == length, let lines,
           lines.offset(atLine: lines.row(at: length)) == length {
            // The document may end in a real, separate blank visual row.
            return y(at: position(at: length))
        }
        let target = min(candidate, max(0, length - 1))
        if let native = visualLines.first(where: { NSLocationInRange(target, $0.range) }) {
            return native.y
        }
        return y(at: position(at: target))
    }

    func y(at position: CGFloat) -> CGFloat { interpolate(position, inverse: false) }
    func position(atY y: CGFloat) -> CGFloat { interpolate(y, inverse: true) }

    private func interpolate(_ value: CGFloat, inverse: Bool) -> CGFloat {
        guard let first = anchors.first, let last = anchors.last else { return 0 }
        func x(_ anchor: (position: CGFloat, y: CGFloat)) -> CGFloat { inverse ? anchor.y : anchor.position }
        func y(_ anchor: (position: CGFloat, y: CGFloat)) -> CGFloat { inverse ? anchor.position : anchor.y }
        if value <= x(first) { return y(first) }
        if value >= x(last) { return y(last) }
        var low = 0, high = anchors.count
        while low < high {
            let mid = (low + high) / 2
            if x(anchors[mid]) <= value { low = mid + 1 } else { high = mid }
        }
        let previous = anchors[max(0, low - 1)], next = anchors[min(anchors.count - 1, low)]
        let width = x(next) - x(previous)
        return width > 0 ? y(previous) + (value - x(previous)) / width * (y(next) - y(previous)) : y(previous)
    }
}

/// AppKit can retile its scrollers independently of the enclosing pane's layout
/// or clip bounds. Synchronize the sibling overview after native geometry settles.
class NativeEditorScrollView: NSScrollView {
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard let ruler = (documentView as? NativeCodeTextView)?.overviewRuler else { return }
        if let superview {
            superview.addSubview(ruler, positioned: .above, relativeTo: self)
            synchronizeOverview()
        } else {
            ruler.removeFromSuperview()
        }
    }

    override func tile() {
        super.tile()
        synchronizeOverview()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        synchronizeOverview()
    }

    private func synchronizeOverview() {
        (documentView as? NativeCodeTextView)?.overviewRuler?.align(with: self)
    }
}

/// The native scroller retains drag, wheel, keyboard and AX ownership.
final class NativeEditorOverviewRuler: NSView {
    private weak var editor: NativeCodeTextView?
    let marks: (CGFloat) -> [EditorOverviewMark]
    override var isFlipped: Bool { true }

    // Marks are decoration; the existing native track/thumb still owns input.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    fileprivate func align(with scroll: NativeEditorScrollView) {
        guard let superview, scroll.superview === superview else { return }
        let clip = scroll.contentView.frame.intersection(scroll.bounds)
        var track = clip
        var right = clip.maxX
        // An autohidden scroller retains its last frame while the viewport resizes.
        // Only the visible native track owns the edge; otherwise use the current clip.
        if let bar = scroll.verticalScroller, !bar.isHidden, bar.isDescendant(of: scroll) {
            let nativeTrack = scroll.convert(bar.bounds, from: bar).intersection(scroll.bounds)
            if !nativeTrack.isEmpty {
                track = nativeTrack
                // The native slot and thumb are inset from their interactive frame.
                right = [NSScroller.Part.knob, .knobSlot].lazy.map {
                    scroll.convert(bar.rect(for: $0), from: bar).intersection(nativeTrack)
                }.first { !$0.isEmpty }?.maxX ?? nativeTrack.maxX
            }
        }
        let width = min(EditorOverviewGeometry.width, right - track.minX)
        let stripe = NSRect(x: right - width, y: clip.minY, width: width, height: clip.height)
            .intersection(track)
        let next = stripe.isEmpty ? .zero : scroll.convert(stripe, to: superview)
        if frame != next { frame = next }
        needsDisplay = true
    }

    init(editor: NativeCodeTextView, marks: @escaping (CGFloat) -> [EditorOverviewMark]) {
        self.editor = editor
        self.marks = marks
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        // AppKit can supply a dirty rect outside this narrow sibling's bounds.
        // A background fill must not cover the editor or adjacent workspace panels.
        let visible = dirtyRect.intersection(bounds)
        guard let editor, !visible.isEmpty else { return }
        let height = max(editor.frame.height, editor.enclosingScrollView?.contentView.bounds.height ?? 0, 1)
        let rectangles = EditorOverviewGeometry.rectangles(marks(bounds.height), documentHeight: height, bounds: bounds)
        guard !rectangles.isEmpty else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = Theme.terminal(dark: dark)
        for (kind, frame) in rectangles {
            let color: NSColor
            switch kind {
            case .added: color = theme.paletteNSColor(2) ?? .systemGreen
            case .removed: color = theme.paletteNSColor(1) ?? .systemRed
            case .modified: color = theme.paletteNSColor(4) ?? .systemBlue
            case .find: color = FindMatchStyle.yellow
            case .current: color = FindMatchStyle.orange
            }
            color.setFill()
            frame.intersection(visible).fill()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

extension SourceOverviewProjection {
    static func marks(for editor: NativeCodeTextView, changes: [SourceGitChanges.SourceMark],
                      railHeight: CGFloat) -> [EditorOverviewMark] {
        let find = editor.findOwner
        guard !changes.isEmpty || (find?.isPresented == true && (find?.total ?? 0) > 0) else { return [] }
        let projection = SourceOverviewProjection(editor: editor)
        let documentHeight = projection.height
        let font = editor.gutterNumberFont
        let lineHeight = max(1, ceil(font.ascender - font.descender + font.leading))
        let gitMarks: [EditorOverviewMark] = changes.map {
            let first = projection.lineY(atUTF16: $0.range.location, preceding: $0.kind == .removed)
            let last = projection.lineY(atUTF16: max($0.range.location, NSMaxRange($0.range) - 1),
                                        preceding: $0.kind == .removed)
            return EditorOverviewMark(start: first, end: last + lineHeight, kind: $0.kind)
        }
        return gitMarks + EditorOverviewGeometry.searchMarks(
            find: find, railHeight: railHeight, documentHeight: documentHeight,
            contentBottom: projection.contentHeight, length: editor.textStorage?.length ?? 0,
            lineHeight: lineHeight, offsets: { firstY, lastY in
                let lower = projection.sourceOffset(at: projection.position(atY: firstY), roundingUp: false)
                let upper = projection.sourceOffset(at: projection.position(atY: lastY), roundingUp: true)
                return lower..<max(lower, upper)
            }, lineY: { projection.lineY(atUTF16: $0) }
        )
    }
}

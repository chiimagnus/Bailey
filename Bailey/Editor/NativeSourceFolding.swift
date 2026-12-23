import AppKit
import TreeSitterClient

/// Folding is local view state over the tab's original source coordinates.
@MainActor
final class NativeSourceFolding {
    private weak var editor: NativeCodeTextView?
    private(set) var regions: [SourceFoldRegion] = []
    private var closed: [Int: SourceFoldRegion] = [:]
    private var edits: [Edit] = []
    private var work: Task<Void, Never>?
    private var generation: UInt = 0
    private var pending = false
    private var suspended = false
    private var markerRects: [Int: NSRect] = [:]
    private var offSide = false
    private var language: SyntaxLanguage?

    var hasCollapsed: Bool { !closed.isEmpty }
    func isCollapsed(_ header: Int) -> Bool { closed[header] != nil }

    private struct Edit {
        let old: NSRange
        let inserted: Int
        var delta: Int { inserted - old.length }

        func oldOffset(for current: Int) -> Int? {
            if current < old.location { return current }
            guard current >= old.location + inserted else { return nil }
            return current - delta
        }

        func apply(to region: SourceFoldRegion) -> SourceFoldRegion? {
            if old.location < region.hidden.upperBound && NSMaxRange(old) >= region.header { return nil }
            let shift = region.header >= NSMaxRange(old) ? delta : 0
            return SourceFoldRegion(header: region.header + shift,
                hidden: (region.hidden.lowerBound + shift)..<(region.hidden.upperBound + shift))
        }
    }

    init(editor: NativeCodeTextView) { self.editor = editor }

    /// Provider selection belongs to the same owner as its accepted ranges.
    func configure(language: SyntaxLanguage?, offSide: Bool) -> Bool {
        guard self.language != language || self.offSide != offSide else { return false }
        self.language = language
        self.offSide = offSide
        // Retain collapsed anchors for the new provider, but never let an
        // old detached plan publish while the new parser is being prepared.
        discardPlan()
        return true
    }

    private func discardPlan() {
        generation &+= 1
        pending = false
        work?.cancel()
        regions = []
        edits = []
    }

    func invalidateUnlocatedEdit() {
        discardPlan()
        closed = [:]
        apply()
    }

    func refresh() {
        generation &+= 1
        pending = true
        work?.cancel()
        startRefresh()
    }

    func suspend() {
        guard !suspended else { return }
        suspended = true
        if work != nil { pending = true }
        generation &+= 1
        work?.cancel()
    }

    func resume() {
        suspended = false
        startRefresh()
    }

    private func startRefresh() {
        guard work == nil, pending, !suspended, let editor else { return }
        pending = false
        let expected = generation
        let client = editor.syntaxCoordinator?.tsClient
        let offSide = offSide, language = language
        work = Task { [weak self, weak editor] in
            defer {
                self?.work = nil
                self?.startRefresh()
            }
            let snapshot = try? await client?.syntaxSnapshot()
            // Borrow after the parser wait, not for the lifetime of the parse.
            guard !Task.isCancelled, self?.generation == expected,
                  let input = editor?.sourceFoldInput() else { return }
            let result: [SourceFoldRegion]
            if input.lines.lineCount > 1 {
                let tree = snapshot?.tree
                let computation = Task.detached(priority: .userInitiated) {
                    SourceFolding.regions(in: input.text, lines: input.lines, tree: tree,
                                          offSide: offSide, language: language)
                }
                result = await withTaskCancellationHandler {
                    await computation.value
                } onCancel: { computation.cancel() }
            } else {
                result = []
            }
            guard !Task.isCancelled, let self, let editor,
                  self.generation == expected else { return }
            self.regions = result
            self.edits = []
            // A reparse must not drag the user's caret into a header. Keep
            // only surviving regions which still leave every selection visible.
            let selections = editor.selectedRanges.map(\.rangeValue)
            self.closed = Dictionary(uniqueKeysWithValues: self.closed.keys.compactMap { header in
                guard let region = self.acceptedRegion(atHeader: header),
                      !selections.contains(where: { Self.coversAnEndpoint(region.hidden, of: $0) })
                else { return nil }
                return (header, region)
            })
            self.apply()
        }
    }

    func retire() {
        suspend()
        pending = false
        regions = []
        closed = [:]
        edits = []
        markerRects = [:]
        if let editor { editor.window?.invalidateCursorRects(for: editor) }
        (editor?.nativeContentManager as? SourceContentStorage)?.hiddenRanges = []
    }

    func region(atHeader offset: Int) -> SourceFoldRegion? {
        if let closed = closed[offset] { return closed }
        var anchor = offset
        for edit in edits.reversed() {
            guard let old = edit.oldOffset(for: anchor) else { return nil }
            anchor = old
        }
        return acceptedRegion(atHeader: anchor).flatMap(relocated)
    }

    private func acceptedRegion(atHeader header: Int) -> SourceFoldRegion? {
        var low = 0, high = regions.count
        while low < high {
            let middle = (low + high) / 2
            if regions[middle].header < header { low = middle + 1 } else { high = middle }
        }
        return regions.indices.contains(low) && regions[low].header == header ? regions[low] : nil
    }

    private func relocated(_ region: SourceFoldRegion) -> SourceFoldRegion? {
        edits.reduce(Optional(region)) { value, edit in value.flatMap(edit.apply) }
    }

    private func currentRegions() -> [SourceFoldRegion] {
        edits.isEmpty ? regions : regions.compactMap(relocated)
    }

    @discardableResult
    func toggle(header: Int, recursive: Bool = false, surrounding: Bool = false) -> Bool {
        guard let region = region(atHeader: header) else { return false }
        let isCollapsed = isCollapsed(region.header)
        let targets: [SourceFoldRegion]
        if surrounding {
            let others = currentRegions().filter {
                !($0.header >= region.header && $0.hidden.upperBound <= region.hidden.upperBound)
                    && !(region.header >= $0.header && region.hidden.upperBound <= $0.hidden.upperBound)
            }
            let folded = others.filter { self.isCollapsed($0.header) }
            targets = folded.isEmpty ? others : folded
        } else if recursive {
            var children = currentRegions().filter {
                $0.header > region.header && $0.hidden.upperBound <= region.hidden.upperBound
                    && self.isCollapsed($0.header) == isCollapsed
            }
            if isCollapsed || children.isEmpty { children.append(region) }
            targets = children
        } else {
            targets = [region]
        }
        for target in targets {
            if closed.removeValue(forKey: target.header) == nil { closed[target.header] = target }
        }
        apply(adjustSelection: true)
        editor?.scrollRangeToVisible(NSRange(location: header, length: 0))
        return true
    }

    private static func coversAnEndpoint(_ hidden: Range<Int>, of range: NSRange) -> Bool {
        hidden.contains(range.location)
            || (range.length > 0 && hidden.contains(NSMaxRange(range) - 1))
    }

    private static func hiddenRange(at offset: Int, in ranges: [Range<Int>]) -> Range<Int>? {
        var low = 0, high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].upperBound <= offset { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count && ranges[low].contains(offset) ? ranges[low] : nil
    }

    func reveal(_ range: NSRange) {
        guard !closed.isEmpty, let content = editor?.nativeContentManager as? SourceContentStorage else { return }
        let hidden = content.hiddenRanges
        guard Self.hiddenRange(at: range.location, in: hidden) != nil
                || (range.length > 0 && Self.hiddenRange(at: NSMaxRange(range) - 1, in: hidden) != nil)
        else { return }
        closed = closed.filter { !Self.coversAnEndpoint($0.value.hidden, of: range) }
        apply()
    }

    func edited(_ old: NSRange, replacementLength: Int) {
        let edit = Edit(old: old, inserted: replacementLength)
        if !regions.isEmpty {
            // Keep unchanged arrows usable during parser catch-up without
            // rebuilding the document's whole range array for a keystroke.
            if edits.count < 64 { edits.append(edit) }
            else { regions = []; edits = [] }
        }
        if let content = editor?.nativeContentManager as? SourceContentStorage,
           let last = content.hiddenRanges.last, old.location < last.upperBound,
           edit.delta != 0 || Self.hiddenRange(at: old.location, in: content.hiddenRanges) != nil
               || closed[old.location] != nil || old.length > 0 {
            closed = Dictionary(uniqueKeysWithValues: closed.values.compactMap {
                edit.apply(to: $0).map { ($0.header, $0) }
            })
            apply()
        }
        refresh()
    }

    func drawMarkers(in dirty: NSRect) {
        let previous = markerRects
        defer {
            if markerRects != previous, let editor { editor.window?.invalidateCursorRects(for: editor) }
        }
        markerRects.removeAll(keepingCapacity: true)
        guard let editor, hasCollapsed,
              let viewport = editor.nativeLayoutManager.textViewportLayoutController.viewportRange else { return }
        let content = editor.nativeContentManager
        let origin = editor.textContainerOrigin
        editor.nativeLayoutManager.enumerateTextLayoutFragments(in: viewport) { fragment in
            let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            guard self.isCollapsed(offset),
                  let line = fragment.textLineFragments.last(where: { $0.characterRange.length > 0 }) else { return true }
            let bounds = line.typographicBounds.offsetBy(dx: fragment.layoutFragmentFrame.minX + origin.x,
                                                        dy: fragment.layoutFragmentFrame.minY + origin.y)
            let rect = NSRect(x: bounds.maxX + 3, y: bounds.minY, width: 20, height: bounds.height)
            self.markerRects[offset] = rect
            if rect.intersects(dirty) {
                NSAttributedString(string: "⋯", attributes: [
                    .font: editor.gutterNumberFont,
                    .foregroundColor: NSColor.secondaryLabelColor
                ]).draw(in: rect)
            }
            return true
        }
    }

    private func markerHeader(at point: NSPoint) -> Int? {
        markerRects.first { isCollapsed($0.key) && $0.value.contains(point) }?.key
    }

    func markerCursor(at point: NSPoint) -> NSCursor? {
        markerHeader(at: point) == nil ? nil : .pointingHand
    }

    func addMarkerCursorRects() {
        guard let editor else { return }
        for (header, rect) in markerRects where isCollapsed(header) {
            let visible = rect.intersection(editor.visibleRect)
            if !visible.isEmpty { editor.addCursorRect(visible, cursor: .pointingHand) }
        }
    }

    func unfoldMarker(at point: NSPoint) -> Bool {
        guard let header = markerHeader(at: point) else { return false }
        return toggle(header: header)
    }

    private func apply(adjustSelection: Bool = false) {
        guard let editor, let content = editor.nativeContentManager as? SourceContentStorage else { return }
        var hidden: [Range<Int>] = []
        var headers: [Int: Int] = [:]
        for region in closed.values.sorted(by: { $0.header < $1.header }) {
            if let outer = hidden.last, outer.upperBound >= region.hidden.upperBound { continue }
            hidden.append(region.hidden)
            if adjustSelection { headers[region.hidden.lowerBound] = region.header }
        }
        if content.hiddenRanges != hidden {
            markerRects.removeAll(keepingCapacity: true)
            editor.window?.invalidateCursorRects(for: editor)
            let selections = adjustSelection ? editor.selectedRanges : []
            content.hiddenRanges = hidden
            if adjustSelection, let text = editor.textStorage?.mutableString {
                func visibleEndpoint(_ offset: Int) -> Int {
                    guard let hiding = Self.hiddenRange(at: offset, in: hidden),
                          let header = headers[hiding.lowerBound] else { return offset }
                    var end = header
                    text.getLineStart(nil, end: nil, contentsEnd: &end,
                                      for: NSRange(location: header, length: 0))
                    return end
                }
                let adjusted = selections.map { selection in
                    let range = selection.rangeValue
                    let start = visibleEndpoint(range.location)
                    let end = visibleEndpoint(NSMaxRange(range))
                    return NSValue(range: NSRange(location: min(start, end), length: abs(end - start)))
                }
                if selections != adjusted {
                    editor.setSelectedRanges(adjusted, affinity: .downstream, stillSelecting: false)
                }
            }
            editor.nativeLayoutManager.invalidateLayout(for: content.documentRange)
            editor.needsLayout = true
            editor.needsDisplay = true
            editor.enclosingScrollView?.needsLayout = true
            if let width = editor.enclosingScrollView?.contentView.bounds.width {
                editor.configureWrapping(editor.wrapsAtViewport, viewportWidth: width)
            }
            editor.overviewRuler?.needsDisplay = true
        }
        editor.updateGutter()
    }
}

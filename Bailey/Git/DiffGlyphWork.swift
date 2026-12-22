import AppKit

/// CoreText can require an entire Unicode paragraph to determine its bidirectional
/// order and glyph joins. The worker owns a separate, viewless graph exclusively.
@globalActor actor DiffGlyphTypesetter {
    static let shared = DiffGlyphTypesetter()
}

/// One completed native graph crosses the worker boundary exactly once.
nonisolated final class DiffGlyphDonor {
    nonisolated struct Styles: Sendable {
        let ranges: [NSRange]
        let archive: Data

        init(_ text: NSAttributedString) throws {
            // Secure-coding still freezes the real AppKit attributes. One sample
            // per run is enough; the request already borrows the exact row text.
            var runs: [NSRange] = []
            let samples = NSMutableAttributedString()
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
                runs.append(range)
                samples.append(NSAttributedString(string: " ", attributes: attributes))
            }
            ranges = runs
            archive = try NSKeyedArchiver.archivedData(withRootObject: samples, requiringSecureCoding: true)
        }
    }

    nonisolated struct Request: Sendable {
        let id: UUID
        let offset: Int
        let text: String
        let styles: Styles

        var length: Int { styles.ranges.last.map(NSMaxRange) ?? 0 }
    }

    let content = NSTextContentStorage()
    let layout = NSTextLayoutManager()
    private var fragments: [Int: NSTextLayoutFragment] = [:]

    private init(storage: NSTextStorage, width: CGFloat, padding: CGFloat) {
        content.textStorage = storage
        content.addTextLayoutManager(layout)
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = padding
        layout.textContainer = container
    }

    func snapshot(at offset: Int) -> DiffGlyphSnapshot? {
        guard let fragment = fragments[offset] else { return nil }
        return DiffGlyphSnapshot(donor: self, fragment: fragment)
    }

    /// The donor uses the real UTF-16 document, not prefix padding or a
    /// paragraph-local location type. TextKit only shapes the requested rows,
    /// and its native selection engine can join these rows to the live ones.
    @DiffGlyphTypesetter static func prepare(_ source: String, requests: [Request], width: CGFloat, padding: CGFloat)
        -> sending DiffGlyphDonor? {
        build(source, requests: requests, width: width, padding: padding)
    }

    /// Pure graph construction is synchronous on the worker caller: there is
    /// no actor state to export, only the new graph created by this call.
    private static func build(_ source: String, requests: [Request], width: CGFloat, padding: CGFloat)
        -> sending DiffGlyphDonor? {
        let original = source as NSString
        var pieces: [(range: NSRange, runs: [NSRange], samples: NSAttributedString)] = []
        for request in requests {
            guard !Task.isCancelled else { return nil }
            let length = request.length
            guard length > 0, request.offset >= 0, request.offset <= original.length - length else { continue }
            let range = NSRange(location: request.offset, length: length)
            guard original.compare(request.text, options: .literal, range: range) == .orderedSame,
                  let samples = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [
                    NSAttributedString.self, NSMutableAttributedString.self, NSString.self, NSDictionary.self,
                    NSArray.self, NSNumber.self, NSFont.self, NSFontDescriptor.self, NSColor.self,
                    NSParagraphStyle.self, NSMutableParagraphStyle.self, NSTextTab.self, NSValue.self, NSData.self
                  ], from: request.styles.archive) as? NSAttributedString,
                  samples.length == request.styles.ranges.count else { continue }
            pieces.append((range, request.styles.ranges, samples))
        }
        guard let first = pieces.first else { return nil }
        let storage = NSTextStorage(string: source, attributes: first.samples.attributes(at: 0, effectiveRange: nil))
        storage.beginEditing()
        for (range, runs, samples) in pieces {
            for (index, run) in runs.enumerated() {
                storage.setAttributes(samples.attributes(at: index, effectiveRange: nil),
                                      range: NSRange(location: range.location + run.location, length: run.length))
            }
        }
        storage.endEditing()
        let result = DiffGlyphDonor(storage: storage, width: width, padding: padding)
        let content = result.content
        let layout = result.layout
        for (range, _, _) in pieces {
            guard !Task.isCancelled else { return nil }
            guard let start = content.location(content.documentRange.location, offsetBy: range.location),
                  let end = content.location(start, offsetBy: range.length) else { continue }
            // A nonempty request also shapes the next paragraph on AppKit.
            // A point anchor prepares exactly this full native paragraph.
            layout.ensureLayout(for: NSTextRange(location: start))
            guard let fragment = layout.textLayoutFragment(for: start), fragment.state == .layoutAvailable,
                  fragment.rangeInElement.location.compare(start) == .orderedSame,
                  fragment.rangeInElement.endLocation.compare(end) == .orderedSame else { continue }
            result.fragments[range.location] = fragment
        }
        return result
    }
}

nonisolated final class DiffGlyphSnapshot {
    let donor: DiffGlyphDonor
    let fragment: NSTextLayoutFragment
    var content: NSTextContentStorage { donor.content }
    var layout: NSTextLayoutManager { donor.layout }
    var hasPaintChanges = false

    init(donor: DiffGlyphDonor, fragment: NSTextLayoutFragment) {
        self.donor = donor
        self.fragment = fragment
    }

    @MainActor
    func updateSyntaxForeground(_ desired: [SyntaxForegroundRun], in coverage: IndexSet) {
        if SyntaxForegroundRun.apply(desired, in: coverage, to: layout) { hasPaintChanges = true }
    }

    func draw(at point: CGPoint, in context: CGContext) {
        if hasPaintChanges {
            hasPaintChanges = false
            layout.ensureLayout(for: NSTextRange(location: fragment.rangeInElement.location))
        }
        NativeGlyphPainter.draw(fragment, at: point, in: context)
    }
}

/// Every reader of a slot belongs to the one main-thread live text system.
/// A detached native graph is published only after ownership is transferred.
nonisolated final class DiffGlyphSlot {
    let width: CGFloat
    let rowHeight: CGFloat
    var ready: DiffGlyphSnapshot?
    var useNativeFallback = false
    var estimatedHeight: CGFloat?
    init(width: CGFloat, rowHeight: CGFloat) { self.width = width; self.rowHeight = rowHeight }
}

/// The real source element and locations always belong to the live storage.
/// A pending paragraph exposes no false caret or glyph; a ready paragraph
/// draws the original native glyphs, not independently re-shaped slices.
nonisolated final class DiffDeferredRowFragment: DiffFixedRowFragment {
    var slot: DiffGlyphSlot!

    override var state: NSTextLayoutFragment.State { slot?.useNativeFallback == true ? super.state : .layoutAvailable }
    override var textLineFragments: [NSTextLineFragment] {
        slot?.useNativeFallback == true ? super.textLineFragments : slot?.ready?.fragment.textLineFragments ?? []
    }
    override var layoutFragmentFrame: CGRect {
        if slot?.useNativeFallback == true { return super.layoutFragmentFrame }
        let placeholder = CGRect(x: 0, y: 0, width: slot?.width ?? 0, height: slot?.estimatedHeight ?? slot?.rowHeight ?? 1)
        let lineCount = slot?.ready == nil ? Int(ceil(placeholder.height / max(1, slot?.rowHeight ?? 1)))
            : textLineFragments.count
        return positioned(slot?.ready?.fragment.layoutFragmentFrame ?? placeholder, visualLines: max(1, lineCount))
    }
    override var renderingSurfaceBounds: CGRect {
        if slot?.useNativeFallback == true { return super.renderingSurfaceBounds }
        return slot?.ready?.fragment.renderingSurfaceBounds ?? CGRect(x: 0, y: 0, width: slot?.width ?? 0,
                                                                      height: slot?.rowHeight ?? 1)
    }
    override func draw(at point: CGPoint, in context: CGContext) {
        if slot?.useNativeFallback == true { super.draw(at: point, in: context) }
        else { slot?.ready?.draw(at: point, in: context) }
    }
    override func textLineFragment(forVerticalOffset offset: CGFloat, requiresExactMatch exact: Bool) -> NSTextLineFragment? {
        if slot?.useNativeFallback == true { return super.textLineFragment(forVerticalOffset: offset, requiresExactMatch: exact) }
        return slot?.ready?.fragment.textLineFragment(forVerticalOffset: offset, requiresExactMatch: exact)
    }
    override func textLineFragment(for location: any NSTextLocation, isUpstreamAffinity upstream: Bool) -> NSTextLineFragment? {
        if slot?.useNativeFallback == true { return super.textLineFragment(for: location, isUpstreamAffinity: upstream) }
        guard let snapshot = slot?.ready, let live = textLayoutManager?.textContentManager else { return nil }
        let offset = live.offset(from: rangeInElement.location, to: location)
        guard offset >= 0, offset != NSNotFound,
              let target = snapshot.content.location(snapshot.fragment.rangeInElement.location, offsetBy: offset) else { return nil }
        return snapshot.fragment.textLineFragment(for: target, isUpstreamAffinity: upstream)
    }
}

/// Only exceptional paragraphs own a job. Resizing within the same native wrap
/// width and publishing downstream Git row heights reuse the existing result.
@MainActor final class DiffGlyphWork {

    private final class Entry {
        let id = UUID()
        var offset: Int
        let text: NSAttributedString
        let styles: DiffGlyphDonor.Styles
        let padding: CGFloat
        let hasFollowing: Bool
        let slot: DiffGlyphSlot
        var needsLayout = true
        weak var displayed: DiffDeferredRowFragment?
        init(at offset: Int, text: NSAttributedString, styles: DiffGlyphDonor.Styles,
             width: CGFloat, padding: CGFloat, rowHeight: CGFloat, hasFollowing: Bool) {
            self.offset = offset
            self.text = text
            self.styles = styles
            self.padding = padding
            self.hasFollowing = hasFollowing
            slot = DiffGlyphSlot(width: width, rowHeight: rowHeight)
        }
        func cancel() {
            needsLayout = false
            slot.ready = nil
        }
        func matches(_ value: NSAttributedString, width: CGFloat, padding: CGFloat, hasFollowing: Bool) -> Bool {
            self.padding == padding && slot.width == width && self.hasFollowing == hasFollowing && text.isEqual(to: value)
                && text.string.utf8.elementsEqual(value.string.utf8)
        }
    }

    /// Moderate printable ASCII in the editor's fixed-pitch font has no tab,
    /// fallback font or contextual shaping. Keep its native synchronous geometry;
    /// very large rows still leave the event loop regardless of their alphabet.
    static func needsWorker(for paragraph: NSAttributedString) -> Bool {
        let limit = SourceContentStorage.paragraphLimit
        guard paragraph.length > limit else { return false }
        if paragraph.length > limit * 2 || (paragraph.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.isFixedPitch != true {
            return true
        }
        return !paragraph.string.utf8.allSatisfy { (32...126).contains($0) || $0 == 10 || $0 == 13 }
    }


    private var entries: [Int: Entry] = [:]
    private weak var liveStorage: NSTextStorage?
    private var frozenSource: String?
    private var batch: Task<Void, Never>?
    private var batchID: UInt64 = 0
    /// Keep at most one recently edited row's scalar estimate, never its glyph storage.
    private var lastEditedHeight: (offset: Int, height: CGFloat)?
    var onChange: (() -> Void)?
    var pending: Bool { entries.values.contains(where: \.needsLayout) }

    func isPending(at offset: Int) -> Bool {
        entries.values.contains { entry in
            guard entry.needsLayout, offset >= entry.offset else { return false }
            let end = entry.offset + entry.text.length
            return offset < end || (!entry.hasFollowing && offset == end)
        }
    }

    func attach(_ fragment: DiffDeferredRowFragment, paragraph: NSTextParagraph, at offset: Int,
                width: CGFloat, padding: CGFloat, rowHeight: CGFloat) -> Bool {
        let attributed = paragraph.attributedString
        guard let storage = (paragraph.textContentManager as? NSTextContentStorage)?.textStorage else { return false }
        if let previous = liveStorage, previous !== storage { retire() }
        let hasFollowing = offset + attributed.length < storage.length
        if let previous = entries[offset],
           previous.matches(attributed, width: width, padding: padding, hasFollowing: hasFollowing) {
            fragment.slot = previous.slot
            previous.displayed = fragment
            return true
        }
        // Freeze this row's style and bytes; do not assemble an entire document
        // per row on the editor thread.
        guard let frozen = attributed.copy() as? NSAttributedString,
              let styles = try? DiffGlyphDonor.Styles(frozen)
        else { return false }
        let previousHeight = entries[offset]?.slot.ready?.fragment.layoutFragmentFrame.height
            ?? entries[offset]?.slot.estimatedHeight ?? (lastEditedHeight?.offset == offset ? lastEditedHeight?.height : nil)
        entries[offset]?.cancel()
        let entry = Entry(at: offset, text: frozen, styles: styles, width: width, padding: padding, rowHeight: rowHeight,
                          hasFollowing: hasFollowing)
        entry.slot.estimatedHeight = previousHeight
        entries[offset] = entry
        entry.displayed = fragment
        fragment.slot = entry.slot
        liveStorage = storage
        schedule()
        return true
    }

    private func cancelBatch() {
        batchID &+= 1
        // Cancellation does not interrupt native shaping already in progress.
        // Keep this handle until the task returns; only then capture the newest
        // source, instead of queuing full stale sources on the worker.
        batch?.cancel()
    }

    private func schedule() {
        guard batch == nil, liveStorage != nil, pending else { return }
        batchID &+= 1
        let id = batchID
        batch = Task { [weak self] in
            defer { self?.finishBatch() }
            guard !Task.isCancelled, let inputs = self?.batchInputs(id) else { return }
            let result = await DiffGlyphDonor.prepare(inputs.source, requests: inputs.requests,
                                                         width: inputs.width, padding: inputs.padding)
            self?.publishBatch(result, inputs: inputs, id: id)
        }
    }

    private func finishBatch() {
        batch = nil
        schedule()
    }

    private struct BatchInputs {
        let source: String
        let requests: [DiffGlyphDonor.Request]
        let width: CGFloat
        let padding: CGFloat
    }

    private func batchInputs(_ id: UInt64) -> BatchInputs? {
        onChange?()
        guard !Task.isCancelled, batchID == id,
              let storage = liveStorage, let first = entries.values.first(where: \.needsLayout) else { return nil }
        let width = first.slot.width, padding = first.padding
        // Coalesce discovery from a single AppKit layout pass. Include the
        // existing rows with the same metrics so the replacement can publish
        // one donor graph, rather than one full backing store per row.
        let requests = entries.values.filter {
            $0.slot.width == width && $0.padding == padding && ($0.needsLayout || $0.slot.ready != nil)
        }.sorted { $0.offset < $1.offset }
         .map { DiffGlyphDonor.Request(id: $0.id, offset: $0.offset, text: $0.text.string, styles: $0.styles) }
        let source = frozenSource ?? storage.string
        frozenSource = source
        return BatchInputs(source: source, requests: requests, width: width, padding: padding)
    }

    private func publishBatch(_ result: DiffGlyphDonor?, inputs: BatchInputs, id: UInt64) {
        guard !Task.isCancelled, batchID == id else { return }
        // No live owner or published graph is retained by the worker request.
        for request in inputs.requests {
            guard let entry = entries[request.offset], entry.id == request.id else { continue }
            entry.needsLayout = false
            // If the old source/width transitioned during layout, only a
            // verified-current live element may consume this completed graph.
            guard let displayed = entry.displayed, let element = displayed.textElement as? NSTextParagraph,
                  let live = displayed.textLayoutManager, let manager = live.textContentManager,
                  let range = element.elementRange,
                  entry.matches(element.attributedString, width: inputs.width, padding: inputs.padding,
                                hasFollowing: entry.offset + element.attributedString.length < manager.length) else {
                entry.cancel()
                entries.removeValue(forKey: entry.offset)
                continue
            }
            let snapshot = result?.snapshot(at: entry.offset)
            entry.slot.ready = snapshot
            entry.slot.useNativeFallback = snapshot == nil
            if let snapshot {
                let raw = NSRange(range, in: manager)
                let coverage = IndexSet(integersIn: raw.location..<NSMaxRange(raw))
                let desired = SyntaxForegroundRun.installed(in: coverage, on: live)
                snapshot.updateSyntaxForeground(desired, in: coverage)
            }
            live.invalidateLayout(for: range)
        }
        onChange?()
    }

    /// The real text system may keep old elements alive after an edit. Apply
    /// that same transaction once per published donor, so unaffected native
    /// glyphs keep their identity while TextKit updates their absolute ranges.
    func reconcileEdit(_ previous: NSRange, replacement: String, text: NSString) {
        cancelBatch()
        frozenSource = nil
        guard !entries.isEmpty else { return }
        let delta = replacement.utf16.count - previous.length
        var synchronized: Set<ObjectIdentifier> = []
        var refreshed: [Int: Entry] = [:]
        for (offset, entry) in entries {
            let oldEnd = offset + entry.text.length
            let nextOffset = NSMaxRange(previous) <= offset ? offset + delta : offset
            let offsets = nextOffset == offset ? [offset] : [nextOffset, offset]
            let accepted = oldEnd < previous.location ? offset : offsets.first { start in
                start >= 0 && start <= text.length - entry.text.length
                    && text.compare(entry.text.string, options: .literal,
                                    range: NSRange(location: start, length: entry.text.length)) == .orderedSame
                    && text.paragraphRange(for: NSRange(location: start, length: 0)).length == entry.text.length
            }
            guard let accepted, refreshed[accepted] == nil,
                  entry.hasFollowing == (accepted + entry.text.length < text.length) else {
                if let height = entry.slot.ready?.fragment.layoutFragmentFrame.height ?? entry.slot.estimatedHeight {
                    lastEditedHeight = (offset, height)
                }
                entry.cancel()
                continue
            }
            entry.offset = accepted
            if let snapshot = entry.slot.ready {
                if synchronized.insert(ObjectIdentifier(snapshot.content)).inserted,
                   let storage = snapshot.content.textStorage,
                   storage.length == text.length - delta, NSMaxRange(previous) <= storage.length {
                    snapshot.content.performEditingTransaction {
                        storage.replaceCharacters(in: previous, with: replacement)
                    }
                }
                // A native notification can invalidate the row without an
                // immediate replacement. Never ensure it on the live thread.
                let expected = NSRange(location: accepted, length: entry.text.length)
                if snapshot.fragment.state != .layoutAvailable ||
                    NSRange(snapshot.fragment.rangeInElement, in: snapshot.content) != expected {
                    entry.slot.estimatedHeight = entry.slot.ready?.fragment.layoutFragmentFrame.height
                        ?? entry.slot.estimatedHeight
                    entry.slot.ready = nil
                    entry.needsLayout = true
                }
            }
            refreshed[accepted] = entry
        }
        entries = refreshed
        schedule()
    }

    func updateSyntaxForeground(_ desired: [SyntaxForegroundRun], in coverage: IndexSet) {
        for entry in entries.values {
            guard let seed = entry.slot.ready, let display = entry.displayed,
                  let manager = display.textLayoutManager?.textContentManager,
                  let range = display.textElement?.elementRange else { continue }
            let source = NSRange(range, in: manager)
            let visible = coverage.intersection(IndexSet(integersIn: source.location..<NSMaxRange(source)))
            guard !visible.isEmpty else { continue }
            // Native live and donor invalidation can differ. Compare against
            // the target's actual colors, not just the other layout's delta.
            let clipped = desired.compactMap { run -> SyntaxForegroundRun? in
                let overlap = NSIntersectionRange(source, run.range)
                return overlap.length > 0 ? SyntaxForegroundRun(range: overlap, color: run.color) : nil
            }
            seed.updateSyntaxForeground(clipped, in: visible)
        }
    }

    func retire(resumeNative: Bool = false) {
        cancelBatch()
        // Switching projection is not a source revision. Retain that one
        // raw source only while this storage still belongs to the editor.
        if !resumeNative {
            liveStorage = nil
            frozenSource = nil
        }
        for entry in entries.values {
            entry.cancel()
            // TextKit can retain a fragment across a change of presentation.
            // A compact view must resume its real truncated layout, not stay blank.
            entry.slot.useNativeFallback = resumeNative
        }
        entries.removeAll()
        lastEditedHeight = nil
    }
}

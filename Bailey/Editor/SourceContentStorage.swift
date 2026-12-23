import AppKit

/// TextKit shapes an entire paragraph on the main thread, even if its tail is
/// truncated. Keep one editable document; give layout real, bounded source
/// ranges instead of letting a single source line allocate gigabytes of glyphs.
nonisolated class SourceContentStorage: NSTextContentStorage, NSTextLayoutManagerDelegate, NSTextStorageDelegate {
    static let paragraphLimit = 65_536
    private static let sliceLength = 8_192

    struct Paragraph: Equatable, Sendable {
        var start, bodyEnd, end: Int
    }

    /// Prepared once off the main actor for the exact decoded document revision.
    /// The editor takes this value on first mount; it isn't a second mutable index.
    struct InitialIndex: Sendable {
        let lines: NativeTextLineIndex
        let hasFormFeed: Bool

        init(_ text: NSString) {
            self.init(text, lines: NativeTextLineIndex(text))
        }

        fileprivate init(_ text: NSString, lines: NativeTextLineIndex) {
            self.lines = lines
            hasFormFeed = text.range(of: "\u{000C}", options: .literal).location != NSNotFound
        }
    }

    private var initialIndex: InitialIndex?
    func takeInitialIndex() -> InitialIndex? {
        defer { initialIndex = nil }
        return initialIndex
    }

    private(set) var paragraphs = [Paragraph]()
    private var pieces = [NSRange: Piece]()
    private var isUpdatingSyntaxForeground = false
    var beforeProjectionChanges: ((IndexSet, IndexSet, IndexSet) -> Void)?
    var usesOnlyVerifiedTruncation: Bool { false }
    var projectsLongParagraphs: Bool { !usesOnlyVerifiedTruncation || !wrapsLongParagraphs }
    var wrapsLongParagraphs = false {
        didSet {
            if oldValue != wrapsLongParagraphs, !paragraphs.isEmpty { invalidatePieces() }
        }
    }

    /// Only a real first-piece width witness for the same whole paragraph
    /// can opt a Diff row into bounded rendering. A native paragraph can
    /// contain more than one visual row when using a non-LF separator.
    func installVerifiedTruncation(ranges: [NSRange]) {
        let next = ranges.compactMap { range -> Paragraph? in
            guard let text = textStorage?.mutableString,
                  range.location < text.length, NSMaxRange(range) <= text.length else { return nil }
            var first = 0, last = 0, bodyEnd = 0
            text.getParagraphStart(&first, end: &last, contentsEnd: &bodyEnd,
                                   for: NSRange(location: range.location, length: 0))
            guard first == range.location, last == NSMaxRange(range) else { return nil }
            return Paragraph(start: first, bodyEnd: bodyEnd, end: last)
        }
        guard next != paragraphs else { return }
        paragraphs = next
        invalidatePieces()
    }

    /// Only retain long AppKit paragraphs. NEL and LS break native rows but not paragraphs.
    static func initialGeometry(in text: NSString) -> (paragraphs: [Paragraph], index: InitialIndex) {
        guard text.length > paragraphLimit else { return ([], InitialIndex(text)) }
        var paragraphs: [Paragraph] = []
        var start = 0
        let lines = NativeTextLineIndex.forSource(text) { bodyEnd, end in
            if end - start > paragraphLimit { paragraphs.append(Paragraph(start: start, bodyEnd: bodyEnd, end: end)) }
            start = end
        }
        return (paragraphs, InitialIndex(text, lines: lines))
    }

    /// Use NSString's paragraph definition (not Swift Character, Git LF, or
    /// visual line count). Only exceptional ranges survive this background read.
    static func longParagraphs(in text: NSString, from start: Int, to end: Int) -> [Paragraph] {
        guard end - start > paragraphLimit else { return [] }
        var result = [Paragraph]()
        var at = start
        while at < end {
            var first = 0, last = 0, bodyEnd = 0
            text.getParagraphStart(&first, end: &last, contentsEnd: &bodyEnd,
                                   for: NSRange(location: at, length: 0))
            if last - first > paragraphLimit { result.append(Paragraph(start: first, bodyEnd: bodyEnd, end: last)) }
            at = last
        }
        return result
    }

    static func boundary(_ slice: Int, in text: NSString, start: Int, end: Int) -> Int {
        let offset = min(end, start + slice * sliceLength)
        guard offset > start, offset < end else { return offset }
        // Printable ASCII pairs cannot belong to the same extended grapheme.
        if (32...126).contains(text.character(at: offset - 1)),
           (32...126).contains(text.character(at: offset)) { return offset }
        return text.rangeOfComposedCharacterSequence(at: offset).location
    }

    func install(_ storage: NSTextStorage, paragraphs: [Paragraph], index: InitialIndex? = nil) {
        if !pieces.isEmpty { invalidatePieces() }
        if self.textStorage?.delegate === self { self.textStorage?.delegate = nil }
        self.textStorage = storage
        if !usesOnlyVerifiedTruncation { storage.delegate = self }
        self.paragraphs = paragraphs
        initialIndex = index
        for manager in textLayoutManagers { configure(manager) }
    }

    private final class Piece: NSTextParagraph {
        var body: NSTextRange?
        var separator: NSTextRange?
        var endOfTruncatedDocument = false
        override var paragraphContentRange: NSTextRange? { body }
        override var paragraphSeparatorRange: NSTextRange? { separator }
    }

    /// The real final LF/CRLF terminates the displayed prefix; it doesn't
    /// introduce another row before TextKit's normal editable empty EOF line.
    private final class EndFragment: NSTextLayoutFragment {
        override var layoutFragmentFrame: CGRect {
            var frame = super.layoutFragmentFrame
            frame.origin.y -= textLineFragments.first?.typographicBounds.height ?? 0
            return frame
        }
    }

    func textLayoutManager(_ manager: NSTextLayoutManager, textLayoutFragmentFor location: any NSTextLocation,
                           in element: NSTextElement) -> NSTextLayoutFragment {
        if (element as? Piece)?.endOfTruncatedDocument == true {
            return EndFragment(textElement: element, range: element.elementRange)
        }
        return NSTextLayoutFragment(textElement: element, range: element.elementRange)
    }

    func configure(_ manager: NSTextLayoutManager) {
        // DiffTextView remains the layout delegate for its fixed Git rows.
        if !usesOnlyVerifiedTruncation { manager.delegate = paragraphs.isEmpty ? nil : self }
    }

    func displayRange(at offset: Int) -> NSTextRange? {
        guard wrapsLongParagraphs, projectsLongParagraphs,
              paragraphs.contains(where: { $0.start <= offset && offset < $0.end }),
              let location = location(documentRange.location, offsetBy: offset) else { return nil }
        var range: NSTextRange?
        _ = enumerateTextElements(from: location, options: []) { range = $0.elementRange; return false }
        return range
    }

    private func invalidatePieces() {
        for manager in textLayoutManagers { manager.invalidateLayout(for: documentRange) }
        pieces.removeAll(keepingCapacity: false)
    }

    /// Attribute-only syntax edits never change the native geometry or source
    /// coordinates. AppKit's actual invalidation still reaches its layout manager.
    func updateSyntaxForeground(_ edit: () -> Void) {
        isUpdatingSyntaxForeground = true
        defer { isUpdatingSyntaxForeground = false }
        edit()
    }

    var projectedSourceOffsets: IndexSet {
        paragraphs.reduce(into: IndexSet()) { $0.insert(integersIn: $1.start..<$1.end) }
    }

    private static func survivingOffsets(_ old: IndexSet, replacing edit: NSRange, delta: Int) -> IndexSet {
        var result = IndexSet()
        for range in old.rangeView {
            let leftEnd = min(range.upperBound, edit.location)
            if range.lowerBound < leftEnd { result.insert(integersIn: range.lowerBound..<leftEnd) }
            let rightStart = max(range.lowerBound, NSMaxRange(edit))
            if rightStart < range.upperBound {
                result.insert(integersIn: (rightStart + delta)..<(range.upperBound + delta))
            }
        }
        return result
    }

    // NSTextStorage allows foreground repair in this callback, before native
    // attribute fixing and before TextKit adopts the new projected paragraphs.
    // The existing will-process notification has already captured the raw edit.
    func textStorage(_ storage: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions,
                     range edit: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters) else { return }
        initialIndex = nil
        let old = NSRange(location: edit.location, length: edit.length - delta)
        if paragraphs.isEmpty, storage.length <= Self.paragraphLimit {
            beforeProjectionChanges?(IndexSet(), IndexSet(integersIn: edit.location..<NSMaxRange(edit)), IndexSet())
            return
        }
        let previous = beforeProjectionChanges == nil ? [] : projectedSourceOffsets
        let text = storage.mutableString
        var next = paragraphs
        if let touched = next.firstIndex(where: {
            $0.start < edit.location && NSMaxRange(old) <= $0.bodyEnd
        }), text.rangeOfCharacter(from: .newlines, options: [], range: edit).location == NSNotFound {
            let paragraph = next[touched]
            if delta != 0 {
                for i in next.indices where next[i].start >= paragraph.end {
                    next[i].start += delta; next[i].bodyEnd += delta; next[i].end += delta
                }
                if paragraph.end + delta - paragraph.start > Self.paragraphLimit {
                    next[touched].bodyEnd += delta; next[touched].end += delta
                } else {
                    next.remove(at: touched)
                }
            }
        } else {
            // A terminator edit may split/join adjacent native paragraphs.
            let left = min(text.length, max(0, edit.location - 1))
            let right = min(text.length, NSMaxRange(edit) + 1)
            var first = 0, firstEnd = 0, firstBodyEnd = 0
            var last = 0
            var replacement = [Paragraph]()
            // Reuse the paragraph information found at each edge. Scanning an
            // edge again to classify it can traverse a whole 32 MiB line twice.
            if text.length > 0 {
                text.getParagraphStart(&first, end: &firstEnd, contentsEnd: &firstBodyEnd,
                                       for: NSRange(location: left, length: 0))
                if firstEnd - first > Self.paragraphLimit {
                    replacement.append(Paragraph(start: first, bodyEnd: firstBodyEnd, end: firstEnd))
                }
                last = firstEnd
                if right > firstEnd {
                    var lastStart = 0, lastBodyEnd = 0
                    text.getParagraphStart(&lastStart, end: &last, contentsEnd: &lastBodyEnd,
                                           for: NSRange(location: right - 1, length: 0))
                    replacement.append(contentsOf: Self.longParagraphs(in: text, from: firstEnd, to: lastStart))
                    if last - lastStart > Self.paragraphLimit {
                        replacement.append(Paragraph(start: lastStart, bodyEnd: lastBodyEnd, end: last))
                    }
                }
            }
            next = next.compactMap { previous in
                if previous.end <= first { return previous }
                guard previous.start >= last - delta else { return nil }
                return Paragraph(start: previous.start + delta, bodyEnd: previous.bodyEnd + delta,
                                 end: previous.end + delta)
            }
            next.append(contentsOf: replacement)
        }
        if let beforeProjectionChanges {
            var upcoming = IndexSet()
            for paragraph in next { upcoming.insert(integersIn: paragraph.start..<paragraph.end) }
            let previousOnNew = Self.survivingOffsets(previous, replacing: old, delta: delta)
            let upcomingOnOld = Self.survivingOffsets(upcoming, replacing: edit, delta: -delta)
            // Backing attributes have already moved with the text; temporary
            // layout attributes still refer to the old layout here.
            let removedProjection = previous.subtracting(upcomingOnOld)
            let changedRoles = previous.symmetricDifference(upcomingOnOld)
            var retireBacking = upcoming.subtracting(previousOnNew)
            if let inserted = Range(edit) { retireBacking.insert(integersIn: inserted) }
            beforeProjectionChanges(removedProjection, retireBacking, changedRoles)
        }
        paragraphs = next
    }

    override func processEditing(for textStorage: NSTextStorage, edited mask: NSTextStorageEditActions,
                                 range edit: NSRange, changeInLength delta: Int,
                                 invalidatedRange invalidated: NSRange) {
        if mask.contains(.editedCharacters) {
            initialIndex = nil
            if !usesOnlyVerifiedTruncation {
                for manager in textLayoutManagers where (manager.delegate === self) == paragraphs.isEmpty {
                    configure(manager)
                }
            }
        }
        if !pieces.isEmpty {
            if isUpdatingSyntaxForeground, mask == .editedAttributes, delta == 0 {
                pieces = pieces.filter { NSIntersectionRange($0.key, invalidated).length == 0 }
            } else {
                invalidatePieces()
            }
        }
        super.processEditing(for: textStorage, edited: mask, range: edit, changeInLength: delta,
                             invalidatedRange: invalidated)
    }

    private(set) var hiddenRangesRevision: UInt = 0
    var hiddenRanges: [Range<Int>] = [] {
        didSet { if oldValue != hiddenRanges { hiddenRangesRevision &+= 1 } }
    }

    override func enumerateTextElements(
        from location: (any NSTextLocation)?,
        options: NSTextContentManager.EnumerationOptions,
        using block: (NSTextElement) -> Bool
    ) -> (any NSTextLocation)? {
        guard !hiddenRanges.isEmpty else {
            return enumerateUnfoldedTextElements(from: location, options: options, using: block)
        }
        let reverse = options.contains(.reverse)
        let base = documentRange.location
        let endOffset = offset(from: base, to: documentRange.endLocation)
        var cursor: any NSTextLocation = location ?? (reverse ? documentRange.endLocation : base)
        while true {
            let position = offset(from: base, to: cursor)
            var low = 0
            var high = hiddenRanges.count
            while low < high {
                let middle = (low + high) / 2
                if reverse ? hiddenRanges[middle].lowerBound < position
                    : hiddenRanges[middle].upperBound <= position {
                    low = middle + 1
                } else {
                    high = middle
                }
            }
            let next = reverse
                ? (low > 0 ? hiddenRanges[low - 1] : nil)
                : (low < hiddenRanges.count ? hiddenRanges[low] : nil)
            if let next {
                let within = reverse
                    ? position > next.lowerBound && position <= next.upperBound
                    : next.contains(position)
                if within {
                    let target = reverse ? next.lowerBound : min(next.upperBound, endOffset)
                    if target == position { return cursor }
                    guard let advanced = self.location(base, offsetBy: target) else { return cursor }
                    cursor = advanced
                    continue
                }
            }
            var skippedTo: Int?
            var stoppedByCaller = false
            let edge = enumerateUnfoldedTextElements(from: cursor, options: options) { element in
                guard let elementRange = element.elementRange else {
                    let proceed = block(element)
                    if !proceed { stoppedByCaller = true }
                    return proceed
                }
                let start = offset(from: base, to: elementRange.location)
                if let next, reverse ? next.contains(start) : start >= next.lowerBound {
                    skippedTo = reverse ? next.lowerBound : min(next.upperBound, endOffset)
                    return false
                }
                let proceed = block(element)
                if !proceed { stoppedByCaller = true }
                return proceed
            }
            if stoppedByCaller { return edge }
            guard let skippedTo else { return edge }
            guard let advanced = self.location(base, offsetBy: skippedTo) else { return edge }
            cursor = advanced
        }
    }

    private func enumerateUnfoldedTextElements(from location: (any NSTextLocation)?,
                                        options: NSTextContentManager.EnumerationOptions,
                                        using block: (NSTextElement) -> Bool) -> (any NSTextLocation)? {
        guard projectsLongParagraphs, !paragraphs.isEmpty, let storage = textStorage else {
            return super.enumerateTextElements(from: location, options: options, using: block)
        }
        let base = documentRange.location, reverse = options.contains(.reverse)
        var cursor = location ?? (reverse ? documentRange.endLocation : base)
        while true {
            let seek = offset(from: base, to: cursor), probe = reverse ? seek - 1 : seek
            guard (0..<storage.length).contains(probe) else { return cursor }
            guard let paragraph = paragraphs.first(where: {
                $0.start <= probe && probe < $0.end && $0.end <= storage.length
            }) else {
                // Never ask the default provider to materialize a known huge
                // paragraph, even as lookahead after a short native paragraph.
                var advance = false
                let edge = super.enumerateTextElements(from: cursor, options: options) {
                    advance = block($0)
                    return false
                }
                guard advance, let edge, edge.compare(cursor) != .orderedSame else { return edge }
                cursor = edge
                continue
            }
            let start = paragraph.start, end = paragraph.end, bodyEnd = paragraph.bodyEnd
            let count = (end - start - 1) / Self.sliceLength + 1
            func boundary(_ index: Int) -> Int {
                Self.boundary(index, in: storage.mutableString, start: start, end: end)
            }
            func emit(_ a: Int, _ b: Int, final: Bool = false) -> (any NSTextLocation)? {
                guard a < b else { return nil }
                let key = NSRange(location: a, length: b - a)
                let piece: Piece
                if let existing = pieces[key] { piece = existing }
                else {
                    guard let first = self.location(base, offsetBy: a),
                          let last = self.location(first, offsetBy: b - a),
                          let sep = self.location(first, offsetBy: min(b, max(a, bodyEnd)) - a) else { return cursor }
                    piece = Piece(attributedString: storage.attributedSubstring(from: key))
                    piece.textContentManager = self
                    piece.elementRange = NSTextRange(location: first, end: last)
                    piece.body = NSTextRange(location: first, end: sep)
                    piece.separator = NSTextRange(location: sep, end: last)
                    piece.endOfTruncatedDocument = final
                    pieces[key] = piece
                }
                guard !block(piece), let range = piece.elementRange else { return nil }
                return reverse ? range.location : range.endLocation
            }

            if wrapsLongParagraphs {
                var i = (probe - start) / Self.sliceLength
                while i + 1 < count && boundary(i + 1) <= probe { i += 1 }
                while i > 0 && boundary(i) > probe { i -= 1 }
                while (0..<count).contains(i) {
                    if let edge = emit(boundary(i), boundary(i + 1)) { return edge }
                    i += reverse ? -1 : 1
                }
            } else {
                let trailing = end == storage.length && bodyEnd < end
                if reverse, trailing, seek > bodyEnd, let edge = emit(bodyEnd, end, final: true) { return edge }
                var i = 1
                while i < count && boundary(i) == start { i += 1 }
                let prefixEnd = boundary(i)
                if reverse ? seek > start : seek < prefixEnd,
                   let edge = emit(start, prefixEnd) { return edge }
                if !reverse, trailing, seek < end, let edge = emit(bodyEnd, end, final: true) { return edge }
            }
            guard let next = self.location(base, offsetBy: reverse ? start : end) else { return cursor }
            cursor = next
        }
    }
}

import AppKit

/// TextKit shapes an entire paragraph on the main thread, even if its tail is
/// truncated. Keep one editable document; give layout real, bounded source
/// ranges instead of letting a single source line allocate gigabytes of glyphs.
nonisolated class SourceContentStorage: NSTextContentStorage, NSTextLayoutManagerDelegate {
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
            lines = NativeTextLineIndex(text)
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
        self.textStorage = storage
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

    override func processEditing(for textStorage: NSTextStorage, edited mask: NSTextStorageEditActions,
                                 range edit: NSRange, changeInLength delta: Int,
                                 invalidatedRange invalidated: NSRange) {
        if mask.contains(.editedCharacters) { initialIndex = nil }
        // The view applies Diff's measured projection from the native edit
        // notification; this content-manager callback can arrive after it.
        let hadLong = !paragraphs.isEmpty
        if !usesOnlyVerifiedTruncation, mask.contains(.editedCharacters), hadLong || textStorage.length > Self.paragraphLimit {
            let text = textStorage.mutableString
            if let touched = paragraphs.firstIndex(where: {
                $0.start < edit.location && NSMaxRange(edit) - delta <= $0.bodyEnd
            }), text.rangeOfCharacter(from: .newlines, options: [], range: edit).location == NSNotFound {
                let old = paragraphs[touched]
                if delta != 0 {
                    for i in paragraphs.indices where paragraphs[i].start >= old.end {
                        paragraphs[i].start += delta; paragraphs[i].bodyEnd += delta; paragraphs[i].end += delta
                    }
                    if old.end + delta - old.start > Self.paragraphLimit {
                        paragraphs[touched].bodyEnd += delta; paragraphs[touched].end += delta
                    } else {
                        paragraphs.remove(at: touched)
                    }
                }
            } else {
                // Expand through the adjacent terminators as inserting/deleting a
                // CR or LF can split/join two paragraphs. All other ranges just shift.
                let left = min(text.length, max(0, edit.location - 1))
                let right = min(text.length, NSMaxRange(edit) + 1)
                var first = 0, last = 0
                if left < right || text.length > 0 {
                    text.getParagraphStart(&first, end: &last, contentsEnd: nil,
                                           for: NSRange(location: left, length: max(0, right - left)))
                }
                let replacement = Self.longParagraphs(in: text, from: first, to: last)
                paragraphs = paragraphs.compactMap { old in
                    if old.end <= first { return old }
                    guard old.start >= last - delta else { return nil }
                    return Paragraph(start: old.start + delta, bodyEnd: old.bodyEnd + delta, end: old.end + delta)
                }
                paragraphs.append(contentsOf: replacement)
            }
            if hadLong != !paragraphs.isEmpty { for manager in textLayoutManagers { configure(manager) } }
        }
        if !pieces.isEmpty { invalidatePieces() }
        super.processEditing(for: textStorage, edited: mask, range: edit, changeInLength: delta,
                             invalidatedRange: invalidated)
    }

    override func enumerateTextElements(from location: (any NSTextLocation)?,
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

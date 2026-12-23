import AppKit
import XCTest
@testable import Bailey

@MainActor
final class DiffGlyphWorkTests: XCTestCase {
    private let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private func waitForGlyphs(in pane: DiffCodePaneView) async throws {
        let clock = ContinuousClock(), startTime = clock.now, deadline = startTime.advanced(by: .seconds(55))
        let view = pane.textView, content = view.nativeContentManager
        let start = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: 9))
        repeat {
            pane.layoutSubtreeIfNeeded()
            if let shown = view.nativeLayoutManager.textLayoutFragment(for: start) as? DiffDeferredRowFragment,
               shown.slot.ready != nil, shown.textLineFragments.count > 5, !view.glyphWork.pending {
                print("LIVE_MIXED exact source current after \(startTime.duration(to: clock.now))")
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        } while clock.now < deadline
        let f = view.nativeLayoutManager.textLayoutFragment(for: start)
        let origin = f.map { NSRange($0.rangeInElement, in: content) } ?? .init(location: NSNotFound, length: 0)
        let row = f as? DiffDeferredRowFragment
        XCTFail("No complete paragraph after \(startTime.duration(to: clock.now)); fragment=\(String(describing: f.map { type(of: $0) })), raw=\(origin), lines=\(f?.textLineFragments.count ?? -1), ready=\(row?.slot.ready != nil), fallback=\(row?.slot.useNativeFallback == true), pending=\(view.glyphWork.pending), wraps=\(view.wrapsLines)")
    }

    func testDetachedGlyphsMatchNativeBidiCaretHitInkAndUndoDuringSupersededEdits() async throws {
        let nested = "\u{2067}עברית " + String(repeating: "العربية 123 [abc]\t e\u{301} 👩🏽‍💻 ", count: 2_700)
            + " نهاية\u{2069} - FINISH\r\n"
        let text = "first\r\n" + nested + "following native line\r\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 260),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { pane.retireNativeDocument(); window.close() }
        let view = pane.textView
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .showAll)
        pane.setEditBufferText(text)
        let rows = DiffLineSplitter.lines(of: text).lines
        pane.decorations = .edit(state: .init(addedLines: [], addedEmphasis: [:], ghosts: []),
                                 lineCount: rows.count,
                                 ghostBlocks: [0, 2, rows.count].map {
            .fixture(anchorLine: $0, firstOldLine: $0 + 1, lines: ["deleted"])
        })
        view.setFixedLayoutRowHeight(style.maximumLineHeight)
        pane.layoutSubtreeIfNeeded()
        let owner = try XCTUnwrap(view.textStorage), undo = try XCTUnwrap(view.undoManager)
        let needle = (text as NSString).range(of: "نهاية", options: .literal)
        view.setSelectedRange(needle)
        view.setMarkedText("pin", selectedRange: .init(location: 3, length: 0), replacementRange: needle)
        XCTAssertTrue(view.hasMarkedText())
        view.insertText("拼", replacementRange: .init(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.string, text.replacingOccurrences(of: "نهاية", with: "拼"))
        view.breakUndoCoalescing()
        undo.undo()
        XCTAssertTrue(view.string.utf8.elementsEqual(text.utf8), "Composition Undo must target the same real document")
        pane.layoutSubtreeIfNeeded()
        view.setSelectedRange(needle)
        view.scrollRangeToVisible(needle)
        if view.glyphWork.isPending(at: needle.location) {
            view.scheduleSyntaxViewport()
            XCTAssertFalse(view.syntaxVisibleRanges().contains(needle.location),
                           "A paragraph without glyphs cannot be visible syntax work")
            var actual = needle
            XCTAssertEqual(view.firstRect(forCharacterRange: needle, actualRange: &actual), .zero)
            XCTAssertEqual(actual.location, NSNotFound)
        }
        try await waitForGlyphs(in: pane)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.selectedRange(), needle)
        XCTAssertGreaterThan(pane.scrollOffset.y, 50, "A pending find/caret reveal must reach the real tail when glyphs arrive")
        view.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        view.scheduleSyntaxViewport()
        let visibleInk = view.syntaxVisibleRanges()
        XCTAssertTrue(visibleInk.contains(needle.location), "Visible tail needs its real syntax colors")
        XCTAssertFalse(visibleInk.contains(12), "Offscreen wrapped lines must not become token requests")
        XCTAssertTrue(view.textStorage === owner && view.undoManager === undo)

        let liveContent = view.nativeContentManager, liveLayout = view.nativeLayoutManager
        let raw = (text as NSString).paragraphRange(for: .init(location: 9, length: 0))
        let liveRange = try XCTUnwrap(NSTextRange(raw, in: liveContent))
        let proxy = try XCTUnwrap(liveLayout.textLayoutFragment(for: liveRange.location) as? DiffDeferredRowFragment)
        let exact = try XCTUnwrap(proxy.slot.ready)
        let reference = NSTextContentStorage()
        reference.textStorage = NSTextStorage(attributedString: owner)
        let layout = NSTextLayoutManager()
        reference.addTextLayoutManager(layout)
        let container = try XCTUnwrap(liveLayout.textContainer)
        layout.textContainer = NSTextContainer(size: container.size)
        layout.textContainer?.lineFragmentPadding = container.lineFragmentPadding
        let range = try XCTUnwrap(NSTextRange(raw, in: reference))
        layout.ensureLayout(for: range)
        let full = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        XCTAssertEqual(proxy.textLineFragments.map(\.characterRange), full.textLineFragments.map(\.characterRange))
        XCTAssertEqual(proxy.textLineFragments.map(\.typographicBounds), full.textLineFragments.map(\.typographicBounds))
        for (a, b) in zip(proxy.textLineFragments, full.textLineFragments) {
            let r = a.characterRange
            for k in [r.location, r.location + r.length / 2, max(r.location, NSMaxRange(r) - 1)] {
                let caret = a.locationForCharacter(at: k)
                XCTAssertEqual(caret, b.locationForCharacter(at: k))
                XCTAssertEqual(a.characterIndex(for: caret), b.characterIndex(for: caret))
                let location = try XCTUnwrap(liveContent.location(liveRange.location, offsetBy: k))
                let original = try XCTUnwrap(reference.location(range.location, offsetBy: k))
                for upstream in [false, true] {
                    XCTAssertEqual(proxy.textLineFragment(for: location, isUpstreamAffinity: upstream)?.characterRange,
                                   full.textLineFragment(for: original, isUpstreamAffinity: upstream)?.characterRange)
                }
            }
        }
        var ink: NSColor?
        let nativeInk = NSColor.systemRed
        let token = NSRange(location: raw.location + 4, length: 3)
        let glyphs = proxy.textLineFragments
        let characterX = try XCTUnwrap(glyphs.first).locationForCharacter(at: 4).x
        func pixels(_ fragment: NSTextLayoutFragment) throws -> Data {
            let width = 360, height = 42, stride = width * 4
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.translateBy(x: 120 - floor(characterX), y: 0)
            fragment.draw(at: .zero, in: context)
            return Data(bytes: try XCTUnwrap(context.data), count: height * stride)
        }
        let uncolored = try pixels(proxy)
        XCTAssertTrue(try uncolored == pixels(full), "The unchanged real glyph pixels must match native TextKit")
        view.updateSyntaxHighlighting(for: "test.swift")
        let coverage = IndexSet(integersIn: token.location..<NSMaxRange(token))
        let foreground = [SyntaxForegroundRun(range: token, color: nativeInk)]
        view.updateSyntaxForeground(foreground, in: coverage)
        layout.addRenderingAttribute(.foregroundColor, value: nativeInk, for: try XCTUnwrap(NSTextRange(token, in: reference)))
        layout.ensureLayout(for: range)
        let repainted = try pixels(proxy)
        XCTAssertFalse(repainted == uncolored, "Temporary syntax color must alter the actual glyph pixels")
        XCTAssertTrue(try repainted == pixels(full), "Mirrored syntax ink must match Apple's native pixels")
        exact.layout.enumerateRenderingAttributes(from: exact.content.documentRange.location, reverse: false) {
            _, attrs, range in
            let r = NSRange(range, in: exact.content)
            if NSLocationInRange(token.location, r) { ink = attrs[.foregroundColor] as? NSColor; return false }
            return true
        }
        XCTAssertEqual(ink, nativeInk, "Syntax colors must reach the published native glyphs without changing the raw source")
        XCTAssertTrue(zip(glyphs, proxy.textLineFragments).allSatisfy { $0 === $1 })
        let donorRange = try XCTUnwrap(NSTextRange(token, in: exact.content))
        exact.layout.removeRenderingAttribute(.foregroundColor, for: donorRange)
        XCTAssertEqual(SyntaxForegroundRun.installed(in: coverage, on: liveLayout), foreground)
        view.updateSyntaxForeground(foreground, in: coverage)
        XCTAssertEqual(SyntaxForegroundRun.installed(in: coverage, on: exact.layout), foreground)
        XCTAssertTrue(try pixels(proxy) == repainted,
                      "A correct live layout must not suppress a real delta in the independently invalidated donor")
        view.installSyntaxHighlighting(nil)
        XCTAssertTrue(try pixels(proxy) == uncolored, "Removing syntax or resetting the palette must clear all old drawn ink")
        XCTAssertTrue(zip(glyphs, proxy.textLineFragments).allSatisfy { $0 === $1 })
        XCTAssertEqual(pane.decorations.positionedGhosts.map(\.block.anchorLine), [0, 2, rows.count])
        let tail = (text as NSString).range(of: "following native line", options: .literal)
        let following = try XCTUnwrap(NSTextRange(tail, in: liveContent))
        liveLayout.ensureLayout(for: following)
        let next = try XCTUnwrap(liveLayout.textLayoutFragment(for: following.location))
        XCTAssertGreaterThanOrEqual(next.layoutFragmentFrame.minY + 1, proxy.layoutFragmentFrame.maxY)
    }

    func testVerticalNativeNavigationCrossesReadyExceptionalParagraphAtTheOriginalColumn() async throws {
        let unit = #"<span>ASCII 日本語 👩🏽‍💻 é שלום</span>"# + "\t"
        let text = "<main>\r\n" + String(repeating: unit, count: 2_400) + "\r\nfollowing\r\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 740, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { pane.retireNativeDocument(); window.close() }
        let view = pane.textView, manager = view.nativeContentManager, layout = view.nativeLayoutManager
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .showAll)
        pane.setEditBufferText(text)
        let rows = DiffLineSplitter.lines(of: text).lines
        pane.decorations = .edit(state: .init(addedLines: [], addedEmphasis: [:], ghosts: []),
                    lineCount: rows.count, ghostBlocks: [
                        .fixture(anchorLine: 0, firstOldLine: 1, lines: ["<main>before</main>"])
                    ])
        view.setFixedLayoutRowHeight(style.maximumLineHeight)
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(view))
        pane.layoutSubtreeIfNeeded()
        try await waitForGlyphs(in: pane)
        pane.layoutSubtreeIfNeeded()
        for column in [0, 2, 4] {
            view.setSelectedRange(NSRange(location: column, length: 0))
            view.moveDown(nil)
            let down = view.selectedRange()
            view.moveRight(nil)
            let right = view.selectedRange()
            XCTAssertEqual(down, NSRange(location: 8 + column, length: 0))
            XCTAssertEqual(right, NSRange(location: 9 + column, length: 0))
        }
        let reference = NSTextContentStorage()
        reference.textStorage = NSTextStorage(attributedString: try XCTUnwrap(view.textStorage))
        let native = NSTextLayoutManager()
        reference.addTextLayoutManager(native)
        let liveContainer = try XCTUnwrap(layout.textContainer)
        let nativeContainer = NSTextContainer(size: liveContainer.size)
        nativeContainer.lineFragmentPadding = liveContainer.lineFragmentPadding
        native.textContainer = nativeContainer
        native.ensureLayout(for: reference.documentRange)
        struct Segment: Equatable {
            let range: NSRange?
            let rect: CGRect
            let baseline: CGFloat
        }
        func segments(_ m: NSTextLayoutManager, _ c: NSTextContentManager, _ r: NSRange,
                      _ type: NSTextLayoutManager.SegmentType, _ opts: NSTextLayoutManager.SegmentOptions) throws -> [Segment] {
            let textRange = try XCTUnwrap(NSTextRange(r, in: c))
            var result: [Segment] = []
            m.enumerateTextSegments(in: textRange, type: type, options: opts) { rr, rect, b, _ in
                result.append(Segment(range: rr.map { NSRange($0, in: c) }, rect: rect, baseline: b))
                return true
            }
            return result
        }
        let end = (text as NSString).range(of: "following").location
        for r in [NSRange(location: 8, length: 0), .init(location: 34, length: 22),
                  .init(location: 3, length: 21), .init(location: end - 20, length: 24),
                  .init(location: 3, length: end + 2 - 3)] {
            for kind: NSTextLayoutManager.SegmentType in [.standard, .selection, .highlight] {
                for flags: NSTextLayoutManager.SegmentOptions in [[], .rangeNotRequired, .middleFragmentsExcluded,
                        [.headSegmentExtended, .tailSegmentExtended], .upstreamAffinity] {
                    let a = try segments(layout, manager, r, kind, flags)
                    let b = try segments(native, reference, r, kind, flags)
                    if a != b {
                        let first = zip(a, b).first { $0 != $1 }
                        print("ARROW_SEGMENT raw=\(r) kind=\(kind.rawValue) flags=\(flags.rawValue) counts=\(a.count)/\(b.count) mismatch=\(String(describing:first))")
                        XCTFail("Selection segments must equal native for \(r), \(kind.rawValue), \(flags.rawValue)")
                    }
                }
            }
        }
        let stops = [0, 7, 8, 9, 3428, end - 1, end, end + 1]
        for n in stops {
            let aLoc = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: n))
            let bLoc = try XCTUnwrap(reference.location(reference.documentRange.location, offsetBy: n))
            let aRange = layout.textRange(for: .line, enclosing: aLoc).map { NSRange($0, in: manager) }
            let bRange = native.textRange(for: .line, enclosing: bLoc).map { NSRange($0, in: reference) }
            XCTAssertEqual(aRange,bRange,"Layout selection data source must own raw line ranges at \(n)")
            for reverse in [false,true] {
                func lines(_ m: NSTextLayoutManager, _ c: NSTextContentManager, _ from: any NSTextLocation) -> [[NSRange?]] {
                    var out: [[NSRange?]] = []
                    var options: NSString.EnumerationOptions = [.byLines,.substringNotRequired]
                    if reverse { options.insert(.reverse) }
                    m.enumerateSubstrings(from: from, options: options) { _, r, e, stop in
                        out.append([NSRange(r, in:c),e.map { NSRange($0, in:c) }])
                        if out.count == 3 { stop.pointee = true }
                    }
                    return out
                }
                let al = lines(layout,manager,aLoc), bl = lines(native,reference,bLoc)
                XCTAssertEqual(al,bl,"Visual-line enumeration at \(n) reverse=\(reverse)")
            }
        }
    }

    func testPendingNavigationAndChineseCompositionCommitOnceToOriginalDocument() async throws {
        try await exercisePendingComposition(detach: false)
    }

    func testPendingCompositionCommitsAndUndoesOnTheSameStorageAfterTabDetach() async throws {
        try await exercisePendingComposition(detach: true)
    }

    func testPendingPlainInputRemainsInOriginalStorageAfterTabDetach() async throws {
        try await exercisePendingComposition(detach: true, ime: false)
    }

    private func exercisePendingComposition(detach: Bool, ime: Bool = true) async throws {
        let mixed = String(repeating: #"<span>ASCII 日本語 👩🏽‍💻 é שלום</span>"# + "\t", count: 2_400)
        let original = "<main>\r\n" + mixed + "\r\nnext"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: .init(x: -950, y: -950, width: 740, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { pane.retireNativeDocument(); window.close() }
        let v = pane.textView, style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .showAll)
        pane.setEditBufferText(original)
        let lines = DiffLineSplitter.lines(of: original).lines
        pane.decorations = .edit(state: .init(addedLines: [], addedEmphasis: [:], ghosts: []),
                                 lineCount: lines.count, ghostBlocks: [])
        v.setFixedLayoutRowHeight(style.maximumLineHeight)
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(v))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(v.glyphWork.pending)
        v.setSelectedRange(.init(location: 0, length: 0))
        v.doCommand(by: #selector(NSResponder.moveDown(_:)))
        v.doCommand(by: #selector(NSResponder.moveRight(_:)))
        let current = NSRange(location: NSNotFound, length: 0)
        if ime {
            v.setMarkedText("p", selectedRange: .init(location: 1,length: 0), replacementRange: current)
            v.setMarkedText("pin", selectedRange: .init(location: 3,length: 0), replacementRange: current)
        }
        let insertion = ime ? "拼" : "x"
        // An input method owns the mutable NSString / attributed string it
        // hands to AppKit. The editor must freeze an accepted deferred commit.
        let transient = NSMutableString(string: insertion)
        v.insertText(transient, replacementRange: current)
        transient.setString("")
        XCTAssertTrue(v.hasQueuedNativeEdit)
        XCTAssertTrue(v.string.utf8.elementsEqual(original.utf8))
        if detach { window.contentView = nil }
        let waiter = Task { await v.awaitAcceptedEdits() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while v.hasQueuedNativeEdit, ContinuousClock.now < deadline {
            pane.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        guard !v.hasQueuedNativeEdit else {
            v.discardPendingInput()
            XCTFail("Accepted composition never drained to the native text storage")
            return
        }
        let completed = await waiter.value
        XCTAssertTrue(completed)
        XCTAssertFalse(v.hasMarkedText())
        XCTAssertFalse(v.hasQueuedNativeEdit)
        XCTAssertTrue(v.string.utf8.elementsEqual(("<main>\r\n<" + insertion + String(mixed.dropFirst()) + "\r\nnext").utf8))
        v.breakUndoCoalescing()
        try XCTUnwrap(v.undoManager).undo()
        XCTAssertTrue(v.string.utf8.elementsEqual(original.utf8))
    }

    func testSeveralExceptionalRowsShareOneNativeDonorAndFollowAnUnrelatedPrefixEdit() async throws {
        let a = String(repeating: "日本語 e\u{301} שלום\t", count: 6_000)
        let b = String(repeating: "עברית 👩🏽‍💻 abc\t", count: 5_500)
        let narrow = String(repeating: "01234567", count: 9_000)
        let original = "prefix\r\n" + a + "\r\n" + narrow + "\n" + b + "\nend"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: .init(x: -900, y: -900, width: 760, height: 290),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { pane.retireNativeDocument(); window.close() }
        let v = pane.textView, layout = v.nativeLayoutManager, c = v.nativeContentManager
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .showAll)
        pane.setEditBufferText(original)
        let rows = DiffLineSplitter.lines(of: original).lines
        pane.decorations = .edit(state: .init(addedLines: [], addedEmphasis: [:], ghosts: []),
                                 lineCount: rows.count, ghostBlocks: [])
        v.setFixedLayoutRowHeight(style.maximumLineHeight)
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(v))
        pane.layoutSubtreeIfNeeded()
        let offsets = [rows[1].utf16Range.location, rows[3].utf16Range.location]
        func sourceFragment(_ n: Int) throws -> NSTextLayoutFragment {
            let p = try XCTUnwrap(c.location(c.documentRange.location, offsetBy: n))
            return try XCTUnwrap(layout.textLayoutFragment(for: p))
        }
        try await waitForGlyphs(in: pane)
        let old = try offsets.map { try XCTUnwrap((try sourceFragment($0) as? DiffDeferredRowFragment)?.slot.ready) }
        XCTAssertTrue(old[0].content === old[1].content, "Two expensive paragraphs must not retain two copies of the whole source")
        XCTAssertFalse(try sourceFragment(rows[2].utf16Range.location) is DiffDeferredRowFragment)
        let lines = try old.map { try XCTUnwrap($0.fragment.textLineFragments.first) }

        v.insertText("QRS", replacementRange: .init(location: 1, length: 0))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(v.string.utf8.elementsEqual(("pQRS" + String(original.dropFirst())).utf8))
        for (i, offset) in offsets.enumerated() {
            let new = try XCTUnwrap((try sourceFragment(offset+3) as? DiffDeferredRowFragment)?.slot.ready)
            XCTAssertTrue(new.content === old[i].content)
            XCTAssertTrue(new.fragment.textLineFragments.first === lines[i],
                          "An edit in another source line must not reshape this unchanged paragraph")
            XCTAssertEqual(NSRange(new.fragment.rangeInElement, in: new.content).location, offset + 3)
        }
    }

    func testNativeDonorPreparesAndRepaintsOnlyTheRequestedParagraph() async throws {
        let first = "日本語 مرحبا 👩🏽‍💻 e\u{301} היי\t" + String(repeating: "אב cd ", count: 35) + "\r\n"
        let raw = "header\n" + first + String(repeating: "large neighbor שפה\t", count: 200) + "\n"
        let start = "header\n".utf16.count
        let attr = NSMutableAttributedString(string: first, attributes: [
            .font: font, .paragraphStyle: DiffTypography.paragraphStyle(for: font), .foregroundColor: NSColor.textColor
        ])
        attr.addAttributes([.font: NSFont.monospacedSystemFont(ofSize: 15, weight: .semibold),
                            .foregroundColor: NSColor.systemTeal],
                           range: (first as NSString).range(of: "مرحبا"))
        let styles = try DiffGlyphDonor.Styles(attr)
        let stale = await DiffGlyphDonor.prepare(raw, requests: [
            .init(id: UUID(), offset: start, text: first.replacingOccurrences(of: "cd ", with: "ef "), styles: styles)
        ], width: 180, padding: 5)
        XCTAssertNil(stale, "The same-sized but superseded row cannot accept archived attributes.")
        let built = await DiffGlyphDonor.prepare(raw, requests: [
            .init(id: UUID(), offset: start, text: first, styles: styles)
        ], width: 180, padding: 5)
        let donor = try XCTUnwrap(built), row = try XCTUnwrap(donor.snapshot(at: start))
        let storage = try XCTUnwrap(donor.content.textStorage)
        let actual = storage.attributedSubstring(from: NSRange(location: start, length: attr.length))
        XCTAssertTrue(actual.string.utf8.elementsEqual(attr.string.utf8))
        // TextKit may substitute fallback fonts while laying out this multilingual row.
        let rtl = (first as NSString).range(of: "مرحبا")
        for offset in [0, rtl.location - 1, rtl.location, NSMaxRange(rtl) - 1, NSMaxRange(rtl)] {
            XCTAssertEqual(actual.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor,
                           attr.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor)
            XCTAssertEqual(actual.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle,
                           attr.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle)
        }
        let following = try XCTUnwrap(donor.content.location(donor.content.documentRange.location,
                                                              offsetBy: start + first.utf16.count))
        let other = try XCTUnwrap(donor.layout.textLayoutFragment(for: following))
        XCTAssertEqual(row.fragment.state, .layoutAvailable)
        XCTAssertGreaterThan(row.fragment.textLineFragments.count, 3)
        XCTAssertEqual(other.state, .none, "An empty native anchor must not synchronously shape the next line")
        let ink = try XCTUnwrap(NSTextRange(NSRange(location: start + 4, length: 3), in: donor.content))
        donor.layout.addRenderingAttribute(.foregroundColor, value: NSColor.systemRed, for: ink)
        row.hasPaintChanges = true
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 40, bitsPerComponent: 8, bytesPerRow: 400,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        row.draw(at: .zero, in: ctx)
        XCTAssertEqual(other.state, .none, "Repainting native syntax must not pull adjacent paragraphs onto the main thread")
    }

    func testGlyphWorkerArchivesStyleRunsRatherThanLargeSourceText() throws {
        let source = String(repeating: "日本語 مرحبا 👩🏽‍💻 e\u{301} היי\t", count: 50_000) + "\r\n"
        let row = NSAttributedString(string: source, attributes: [.font: font])
        let styles = try DiffGlyphDonor.Styles(row)
        XCTAssertGreaterThan(source.utf8.count, 2 << 20)
        XCTAssertEqual(styles.ranges, [NSRange(location: 0, length: row.length)])
        XCTAssertLessThan(styles.archive.count, 16 << 10,
                          "The sealed style transfer must not retain the multi-megabyte paragraph.")
    }

    func testTrueRetirementDropsPublishedGlyphGraphEvenWithRetainedNativePaneAndFragment() async throws {
        let text = "first\r\n" + String(repeating: "日本語 e\u{301} שלום\t", count: 8_000) + "\r\ntail"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 720, height: 260),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { window.close() }
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .showAll)
        pane.setEditBufferText(text)
        pane.textView.setFixedLayoutRowHeight(style.maximumLineHeight)
        pane.layoutSubtreeIfNeeded()
        try await waitForGlyphs(in: pane)
        let manager = pane.textView.nativeContentManager
        let location = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: 9))
        let fragment = try XCTUnwrap(pane.textView.nativeLayoutManager.textLayoutFragment(for: location) as? DiffDeferredRowFragment)
        weak var published = fragment.slot.ready
        weak var detachedContent = published?.content
        weak var detachedLayout = published?.layout
        XCTAssertNotNil(published)
        pane.retireNativeDocument()
        XCTAssertFalse(pane.textView.glyphWork.pending)
        XCTAssertNil(fragment.slot.ready)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (detachedContent != nil || detachedLayout != nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(published, "A retained live fragment must not pin its retired private glyph graph")
        XCTAssertNil(detachedContent)
        XCTAssertNil(detachedLayout)
    }

    func testLiveMixedParagraphModeFontAndInLineEditStayOnOneOwner() async throws {
        let chunk = #"<span>ASCII 日本語 👩🏽‍💻 é שלום</span>"# + "\t"
        let header = "<main>\r\n", tail = "<!--TAIL--></main>\r\n<p>following</p>\r\n"
        let room = 850_000 - header.utf8.count - tail.utf8.count
        let text = header + String(repeating: chunk, count: room / chunk.utf8.count)
            + String(repeating: " ", count: room % chunk.utf8.count) + tail
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 700, height: 260),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        defer { pane.retireNativeDocument(); window.close() }
        let view = pane.textView
        let clock = ContinuousClock()
        let compact = clock.now
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .compact)
        pane.setEditBufferText(text)
        let lines = DiffLineSplitter.lines(of: text).lines
        let decoration = DiffDecorations.edit(state: .init(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: lines.count, ghostBlocks: [])
        pane.decorations = decoration
        view.setFixedLayoutRowHeight(style.maximumLineHeight)
        pane.layoutSubtreeIfNeeded()
        let compactDone = clock.now
        print("LIVE_MIXED 850000 compact_mount=\(compact.duration(to: compactDone))")
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor, longLineDisplayWidth: .showAll)
        let fullSize = clock.now
        pane.layoutSubtreeIfNeeded()
        let fullLayout = clock.now
        print("LIVE_MIXED compact_to_full_widths=\(compactDone.duration(to: fullSize)) layout=\(fullSize.duration(to: fullLayout))")
        XCTAssertLessThan(fullSize.duration(to: fullLayout), .seconds(2))
        try await waitForGlyphs(in: pane)
        let manager = view.nativeContentManager
        let probe = try XCTUnwrap(manager.location(manager.documentRange.location, offsetBy: 9))
        weak var previousGlyphs = (view.nativeLayoutManager.textLayoutFragment(for: probe) as? DiffDeferredRowFragment)?.slot.ready
        XCTAssertNotNil(previousGlyphs)
        let offset = (text as NSString).range(of: "ASCII", options: .literal).location + 3
        let edit = NSRange(location: offset, length: 0)
        view.setSelectedRange(edit)
        let before = clock.now
        view.insertText("A", replacementRange: edit)
        let input = clock.now
        pane.layoutSubtreeIfNeeded()
        let after = clock.now
        XCTAssertNil(previousGlyphs, "A changed paragraph must release the superseded native glyph graph")
        print("LIVE_MIXED edit_in_actual_line=\(before.duration(to: input)) layout=\(input.duration(to: after))")
        XCTAssertLessThan(before.duration(to: after), .seconds(2))
        let expected = NSMutableString(string: text)
        expected.insert("A", at: offset)
        XCTAssertTrue(view.string.utf8.elementsEqual((expected as String).utf8))
        let bigger = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let zoom = clock.now
        pane.applyTypography(font: bigger, paragraphStyle: DiffTypography.paragraphStyle(for: bigger),
                             textColor: .textColor, longLineDisplayWidth: .showAll)
        let fontWidths = clock.now
        pane.layoutSubtreeIfNeeded()
        print("LIVE_MIXED zoom_widths=\(zoom.duration(to: fontWidths)) layout=\(fontWidths.duration(to: clock.now))")
        XCTAssertLessThan(zoom.duration(to: clock.now), .seconds(2))
        try await waitForGlyphs(in: pane)
        view.breakUndoCoalescing()
        view.undoManager?.undo()
        XCTAssertTrue(view.string.utf8.elementsEqual(text.utf8))
        try await waitForGlyphs(in: pane)
        let biggerStyle = DiffTypography.paragraphStyle(for: bigger)
        pane.applyTypography(font: bigger, paragraphStyle: biggerStyle, textColor: .textColor, longLineDisplayWidth: .compact)
        pane.layoutSubtreeIfNeeded()
        let content = view.nativeContentManager, layout = view.nativeLayoutManager
        let position = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: 9))
        let request = try XCTUnwrap(NSTextRange(location: position, end: position))
        layout.ensureLayout(for: request)
        let compactFragment = try XCTUnwrap(layout.textLayoutFragment(for: position))
        XCTAssertFalse(compactFragment.textLineFragments.isEmpty)
        XCTAssertFalse(view.glyphWork.pending)
        XCTAssertTrue(view.string.utf8.elementsEqual(text.utf8))
    }
}

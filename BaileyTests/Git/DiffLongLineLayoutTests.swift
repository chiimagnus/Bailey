import AppKit
import XCTest
@testable import Bailey

@MainActor
final class DiffLongLineLayoutTests: XCTestCase {
    private let needle = "BAILEY_NATIVE_DIFF_TAIL_MARKER"

    private func htmlLine(upTo byteLimit: Int) -> String {
        let sample = #"<span data-id="42">Mixed 日本語 👩🏽‍💻 é RTL שלום</span>"# + "\t"
        let tail = "<!--\(needle)-->"
        return String(repeating: sample, count: (byteLimit - tail.utf8.count) / sample.utf8.count) + tail
    }

    private func makePane(width: LongLineDisplayWidth) -> (DiffCodePaneView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        window.contentView = pane
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor, longLineDisplayWidth: width)
        pane.layoutSubtreeIfNeeded()
        return (pane, window)
    }

    private func awaitNativeGlyphs(at offset: Int, in pane: DiffCodePaneView) async throws {
        let view = pane.textView, content = view.nativeContentManager, layout = view.nativeLayoutManager
        let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1), in: content))
        layout.ensureLayout(for: range)
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while ContinuousClock.now < deadline {
            if let fragment = layout.textLayoutFragment(for: range.location), !fragment.textLineFragments.isEmpty {
                pane.layoutSubtreeIfNeeded()
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("The real native paragraph never produced its glyphs")
    }

    private func findTail(in view: DiffTextView, source: String) async throws -> NSRange {
        let find = TextFind()
        find.attach(to: view)
        defer { find.detach() }
        find.present()
        XCTAssertTrue(find.isPresented)
        find.query = needle
        let expected = (source as NSString).range(of: needle)
        XCTAssertNotEqual(expected.location, NSNotFound)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while find.currentMatch == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(find.total, 1)
        XCTAssertEqual(find.currentMatch, expected)
        XCTAssertEqual(view.selectedRange(), expected)
        return expected
    }

    func testReviewLongHTMLNeverPaintsIntoFollowingRowsAfterReloadAndRestyle() throws {
        let old = htmlLine(upTo: 26_000) + "\nlet followingLine = 7;\n"
        let new = "short replacement\nlet followingLine = 7;\n"
        let projection = DiffComputation.compute(oldText: old, newText: new)
        let font = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        for (document, gutter) in [(projection.unified, DiffGutterLayout.single),
                                   (projection.splitLeft, .oldOnly)] {
            for width in [LongLineDisplayWidth.compact, .standard, .expanded] {
                let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 560, height: 180),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                let pane = DiffCodePaneView(mode: .review, gutterLayout: gutter)
                window.contentView = pane
                defer { pane.retireNativeDocument(); window.close() }

                let id = UUID()
                let view = pane.textView
                let manager = view.nativeLayoutManager
                func install(_ document: DiffSideDocument, id: UUID, color: NSColor) {
                    pane.applyTypography(font: font, paragraphStyle: style, textColor: color,
                                         longLineDisplayWidth: width)
                    pane.presentReview(document, id: id, font: font, color: color)
                    pane.layoutSubtreeIfNeeded()
                    manager.textViewportLayoutController.layoutViewport()
                }
                func assertNoOverlap(in document: DiffSideDocument) throws {
                    XCTAssertTrue(view.truncatesLongLines)
                    XCTAssertFalse(view.wrapsLines)
                    XCTAssertEqual(view.string, document.text)
                    let projected = document.text as NSString
                    let following = projected.range(of: "let followingLine")
                    XCTAssertNotEqual(following.location, NSNotFound)
                    let content = view.nativeContentManager
                    let comparison = try XCTUnwrap(NSTextRange(
                        NSRange(location: 0, length: NSMaxRange(following)), in: content))
                    manager.ensureLayout(for: comparison)
                    let first = try XCTUnwrap(manager.textLayoutFragment(for: comparison.location))
                    let nextLocation = try XCTUnwrap(content.location(comparison.location, offsetBy: following.location))
                    let next = try XCTUnwrap(manager.textLayoutFragment(for: nextLocation))
                    let lines = first.textLineFragments.filter { $0.characterRange.length > 0 }
                    XCTAssertEqual(lines.count, 1,
                                   "A fixed Git row must not paint a wrapped tail after \(gutter)/\(width)")
                    let last = try XCTUnwrap(lines.last)
                    XCTAssertLessThanOrEqual(first.layoutFragmentFrame.minY + last.typographicBounds.maxY,
                                             next.layoutFragmentFrame.minY + 0.5)
                    let paragraph = try XCTUnwrap(view.textStorage?.attribute(
                        .paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
                    XCTAssertEqual(paragraph.lineBreakMode, .byTruncatingTail)
                }

                install(document, id: id, color: .textColor)
                try assertNoOverlap(in: document)
                // Theme changes must not undo clipping on a still-wide document.
                install(document, id: id, color: .systemBlue)
                try assertNoOverlap(in: document)
                let changed = DiffComputation.compute(
                    oldText: old.replacingOccurrences(of: " = 7", with: " = 8"),
                    newText: new.replacingOccurrences(of: " = 7", with: " = 8"))
                let nextDocument = gutter == .single ? changed.unified : changed.splitLeft
                install(nextDocument, id: UUID(), color: .textColor)
                try assertNoOverlap(in: nextDocument)
            }
        }
    }

    func testWorktreeSplitDrawsFoldedChangesInBothPanesAfterResizeAndReattach() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Workspace.swift")
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: root.path)
            guard result.status == 0 else { throw NSError(domain: result.stderr, code: Int(result.status)) }
        }
        let source = ("import AppKit\n" + (2...680).map { "let line\($0) = \($0)\n" }.joined())
        let inserted = (0..<16).map { "let inserted\($0) = \($0)\n" }.joined()
        let edited = source.replacingOccurrences(of: "let line318", with: inserted + "let line318")
        try Data(source.utf8).write(to: file)
        try git(["init", "-q"])
        try git(["add", "Workspace.swift"])
        try git(["-c", "user.name=Bailey Test", "-c", "user.email=test@example.test",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Baseline"])
        try Data(edited.utf8).write(to: file)

        let domain = "bailey-diff-split-rendering-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = .split
        let tab = DiffTab(repoRoot: root.path, path: "Workspace.swift", source: .worktree,
                          untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                          workspaceIdentity: nil, preferences: preferences)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close(); tab.retireContent() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !tab.canPresentNativeContent && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(tab.canPresentNativeContent)
        let surface = tab.mountNativeSurface()
        window.contentView = surface
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
        let left = try XCTUnwrap(panes.first { !$0.textView.isEditable })
        let right = try XCTUnwrap(panes.first { $0.textView.isEditable })

        func visible(_ pane: DiffCodePaneView, where includes: (DiffDecorations.Row) -> Bool) -> DiffVisibleRow? {
            let viewport = pane.scrollView.contentView.bounds
            return DiffRowGeometry.visibleRows(textView: pane.textView, decorations: pane.decorations).first {
                !$0.isContinuation && $0.frame.maxY > viewport.minY && $0.frame.minY < viewport.maxY
                    && pane.decorations.rows.indices.contains($0.index) && includes(pane.decorations.rows[$0.index])
            }
        }

        func scrollBoth(from pane: DiffCodePaneView, to y: CGFloat) {
            let clip = pane.scrollView.contentView
            clip.scroll(to: NSPoint(x: 0, y: y))
            pane.scrollView.reflectScrolledClipView(clip)
            XCTAssertEqual(left.scrollOffset.y, right.scrollOffset.y, accuracy: 1)
        }

        func assertPairedRows(old: Int, new: Int, phase: String) throws {
            for pane in [left, right] { pane.layoutSubtreeIfNeeded() }
            let leftRow = try XCTUnwrap(visible(left) { $0.oldLine == old }, "\(phase): baseline row")
            let rightRow = try XCTUnwrap(visible(right) { $0.newLine == new }, "\(phase): worktree row")
            XCTAssertEqual(leftRow.frame.minY - left.scrollOffset.y,
                           rightRow.frame.minY - right.scrollOffset.y, accuracy: 1,
                           "\(phase): corresponding source must stay on the same screen row")
        }

        try assertPairedRows(old: 317, new: 317, phase: "first display with collapsed prefix")
        scrollBoth(from: right, to: 0)
        for pane in [left, right] {
            let fold = try XCTUnwrap(visible(pane) { $0.collapsed?.hiddenLines == 314 })
            XCTAssertEqual(fold.frame.minY, 0, accuracy: 1, "Both gutters must paint the leading fold")
            let gutter = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffGutterView }.first)
            XCTAssertNotNil(gutter.accessibilityChildren()?.first as? NSAccessibilityElement)
        }
        XCTAssertNotNil(visible(right) { $0.kind == .added })
        XCTAssertFalse(left.textView.string.contains("import AppKit"))
        XCTAssertEqual(right.textView.string, edited)

        scrollBoth(from: left, to: 260)
        try assertPairedRows(old: 318, new: 334, phase: "linked scroll into the tail")
        window.setContentSize(NSSize(width: 460, height: 190))
        surface.layoutSubtreeIfNeeded()
        try assertPairedRows(old: 318, new: 334, phase: "narrow split after resize")
        window.contentView = nil
        window.contentView = surface
        surface.layoutSubtreeIfNeeded()
        try assertPairedRows(old: 318, new: 334, phase: "retained tab remount")
        XCTAssertEqual(try Data(contentsOf: file), Data(edited.utf8))
    }

    func testCompactBoundaryMixedHTMLShapesABoundedNativeElementAndFindsOriginalTail() async throws {
        let source = htmlLine(upTo: (5 << 20) - 1)
        XCTAssertGreaterThan(source.utf8.count, 4 << 20)
        XCTAssertLessThan(source.utf8.count, 5 << 20)
        let (pane, window) = makePane(width: .compact)
        defer { pane.retireNativeDocument(); window.close() }

        let start = ContinuousClock.now
        pane.setEditBufferText(source)
        let native = pane.textView.nativeContentManager
        var firstElementLength: Int?
        _ = native.enumerateTextElements(from: native.documentRange.location, options: []) { element in
            firstElementLength = element.elementRange.map { native.offset(from: $0.location, to: $0.endLocation) }
            return false
        }
        let count = try XCTUnwrap(firstElementLength)
        print("DIFF_LONG_LINE_COMPACT bytes=\(source.utf8.count) installAndFirstElement=\(start.duration(to: .now)) firstUTF16=\(count)")
        guard count <= 16_384 else {
            // Stop before scheduling native drawing of a proved multi-MiB element.
            XCTFail("A compact native view handed TextKit \(count) UTF-16 units as one element")
            return
        }
        XCTAssertLessThan(count, (source as NSString).length)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: 1, ghostBlocks: [])
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.liveGitSourceLineCount, 1)
        XCTAssertEqual(pane.textView.frame.width, CGFloat(LongLineDisplayWidth.compact.rawValue), accuracy: 1)
        XCTAssertTrue(pane.textView.truncatesLongLines)
        let tail = try await findTail(in: pane.textView, source: source)
        let location = try XCTUnwrap(native.location(native.documentRange.location, offsetBy: tail.location))
        let directions: [NSTextContentManager.EnumerationOptions] = [[], .reverse]
        for options in directions {
            _ = native.enumerateTextElements(from: location, options: options) { element in
                if let range = element.elementRange {
                    XCTAssertLessThanOrEqual(native.offset(from: range.location, to: range.endLocation), 16_384)
                }
                return true
            }
        }
        XCTAssertTrue(pane.textView.string.utf8.elementsEqual(source.utf8))
    }

    func testCompactDoesNotOmitAFittingTailOrLaterNativeLine() async throws {
        let fitting = String(repeating: "\u{200B}", count: 71_000) + needle
        let multiline = String(repeating: "word ", count: 15_000) + "\u{2028}" + needle
        for source in [fitting, multiline] {
            let (pane, window) = makePane(width: .compact)
            defer { pane.retireNativeDocument(); window.close() }
            pane.setEditBufferText(source)
            pane.decorations = .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: 1, ghostBlocks: [])
            pane.layoutSubtreeIfNeeded()
            XCTAssertEqual(pane.textView.liveGitSourceLineCount, 1)
            let expected = try await findTail(in: pane.textView, source: source)
            let native = pane.textView.nativeContentManager
            let layout = pane.textView.nativeLayoutManager
            let location = try XCTUnwrap(native.location(native.documentRange.location, offsetBy: expected.location))
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: location),
                                         "A fitting or secondary visual tail must still be materialized in compact mode")
            XCTAssertNotNil(fragment.textElement?.elementRange)
            let actual = NSRange(
                location: native.offset(from: native.documentRange.location, to: fragment.rangeInElement.location),
                length: native.offset(from: fragment.rangeInElement.location, to: fragment.rangeInElement.endLocation))
            XCTAssertEqual(NSIntersectionRange(expected, actual), expected)
            let match = try XCTUnwrap(NSTextRange(expected, in: native))
            let origin = pane.textView.textContainerOrigin
            let viewport = pane.scrollView.contentView.bounds
            var painted = false
            layout.enumerateTextSegments(in: match, type: .standard, options: .rangeNotRequired) { _, frame, _, _ in
                let segment = frame.offsetBy(dx: origin.x, dy: origin.y)
                if !segment.isEmpty, segment.intersects(viewport) { painted = true }
                return !painted
            }
            XCTAssertTrue(painted, "A fitting tail must retain an actual native segment in the viewport")
            XCTAssertTrue(pane.textView.string.utf8.elementsEqual(source.utf8))
        }
    }

    func testCompactCRLFTerminalLineKeepsARealEndOfFileAndDeletionAnchor() throws {
        let source = htmlLine(upTo: 120_000) + "\r\n"
        let (pane, window) = makePane(width: .compact)
        defer { pane.retireNativeDocument(); window.close() }
        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: 1,
            ghostBlocks: [
                .init(anchorLine: 1, firstOldLine: 2, lines: [NSAttributedString(string: "removed EOF row")])
            ])
        pane.layoutSubtreeIfNeeded()
        pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        let visible = DiffRowGeometry.visibleRows(textView: pane.textView, decorations: pane.decorations)
        XCTAssertEqual(pane.textView.liveGitSourceLineCount, 1)
        XCTAssertEqual(visible.filter { $0.index == 0 && !$0.isContinuation }.count, 1)
        XCTAssertEqual(pane.decorations.positionedGhosts.first?.visibleStartRow, 1)
        let end = (source as NSString).length
        XCTAssertEqual(pane.textView.lineNumber(atUTF16Offset: end), 2)
        pane.textView.setSelectedRange(NSRange(location: end, length: 0))
        XCTAssertEqual(pane.textView.selectedRange(), NSRange(location: end, length: 0))
        XCTAssertTrue(pane.textView.string.utf8.elementsEqual(source.utf8))
    }

    func testCompactWidthWitnessTracksSameLengthEditsAndReversibleModeChanges() throws {
        let payload = String(repeating: "0123456789", count: 9_500) + needle
        let (pane, window) = makePane(width: .compact)
        defer { pane.retireNativeDocument(); window.close() }
        pane.setEditBufferText(payload)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: 1, ghostBlocks: [])
        pane.layoutSubtreeIfNeeded()
        let content = pane.textView.nativeContentManager
        func firstLength() throws -> Int {
            var length: Int?
            _ = content.enumerateTextElements(from: content.documentRange.location, options: []) { element in
                length = element.elementRange.map { content.offset(from: $0.location, to: $0.endLocation) }
                return false
            }
            return try XCTUnwrap(length)
        }
        XCTAssertLessThan(try firstLength(), 16_384)
        let font = try XCTUnwrap(pane.textView.font)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .showAll)
        XCTAssertEqual(try firstLength(), (payload as NSString).length)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .compact)
        XCTAssertLessThan(try firstLength(), 16_384,
                          "Returning from an exact full-width cache still needs a real prefix witness")
        let oldPrefix = NSRange(location: 0, length: 8_192)
        let fitting = String(repeating: "\u{200B}", count: oldPrefix.length)
        pane.textView.insertText(fitting, replacementRange: oldPrefix)
        XCTAssertEqual(try firstLength(), (payload as NSString).length,
                       "A same-length edit must not reuse a stale width witness")
        XCTAssertTrue(pane.textView.string.utf8.starts(with: fitting.utf8))
        pane.textView.undoManager?.undo()
        XCTAssertLessThan(try firstLength(), 16_384)
        XCTAssertTrue(pane.textView.string.utf8.elementsEqual(payload.utf8))
    }


    func testShowAllOverviewLocatesSeparateHitsWithinOneWrappedDiffRow() async throws {
        let firstNeedle = "BAILEY_LONG_FIRST"
        let long = firstNeedle + htmlLine(upTo: 150_000)
        let source = "opening\n" + long + "\nclosing"
        let (pane, window) = makePane(width: .showAll)
        defer { pane.retireNativeDocument(); window.close() }
        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: DiffLineSplitter.lines(of: source).lines.count,
            ghostBlocks: [])
        let view = pane.textView, content = view.nativeContentManager, layout = view.nativeLayoutManager
        let longStart = "opening\n".utf16.count
        try await awaitNativeGlyphs(at: longStart, in: pane)
        pane.layoutSubtreeIfNeeded()
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: longStart))
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: location))
        let first = (source as NSString).range(of: firstNeedle)
        let last = (source as NSString).range(of: needle)
        func nativeY(_ match: NSRange) throws -> CGFloat {
            let line = try XCTUnwrap(fragment.textLineFragments.first {
                NSLocationInRange(match.location - longStart, $0.characterRange)
            })
            return fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + view.textContainerInset.height
        }
        let firstY = try nativeY(first), lastY = try nativeY(last)
        XCTAssertGreaterThan(lastY - firstY, 35)
        let find = TextFind()
        find.attach(to: view)
        defer { find.detach() }
        find.present()
        find.options.regex = true
        find.query = "\(firstNeedle)|\(needle)"
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while find.total != 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(find.currentMatch, first)
        let ruler = try XCTUnwrap(view.overviewRuler)
        let initial = ruler.marks(260)
        XCTAssertEqual(try XCTUnwrap(initial.first { $0.kind == .current }).start, firstY, accuracy: 1)
        find.navigate(forward: true)
        XCTAssertEqual(find.currentMatch, last)
        let marks = ruler.marks(260)
        XCTAssertEqual(try XCTUnwrap(marks.first { $0.kind == .current }).start, lastY, accuracy: 1)
        let midpoint = (firstY + lastY) / 2
        XCTAssertFalse(marks.contains { $0.kind == .find && $0.start <= midpoint && midpoint <= $0.end },
                       "The unmatching middle of a soft-wrapped source line must not be painted")
        XCTAssertEqual(view.string, source)
    }

    func testShowAllViewportResizeKeepsShapedNativeLinesAtTheSameContainerWidth() async throws {
        let top = (0..<80).map { "short preceding row \($0)\n" }.joined()
        let long = htmlLine(upTo: 150_000)
        let source = top + long + "\nshort following row"
        let lines = DiffLineSplitter.lines(of: source).lines
        let (pane, window) = makePane(width: .showAll)
        defer { pane.retireNativeDocument(); window.close() }

        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: lines.count,
            ghostBlocks: [])
        pane.layoutSubtreeIfNeeded()
        let textView = pane.textView
        let content = textView.nativeContentManager
        let layout = textView.nativeLayoutManager
        let paragraph = try XCTUnwrap(NSTextRange(
            NSRange(location: top.utf16.count, length: long.utf16.count + 1), in: content
        ))
        func shapedLines() throws -> [NSTextLineFragment] {
            layout.ensureLayout(for: paragraph)
            return try XCTUnwrap(layout.textLayoutFragment(for: paragraph.location))
                .textLineFragments.filter { $0.characterRange.length > 0 }
        }
        try await awaitNativeGlyphs(at: top.utf16.count, in: pane)
        let original = try shapedLines()
        XCTAssertGreaterThan(original.count, 1)
        let container = try XCTUnwrap(textView.textContainer)
        let actualWidth = container.size.width
        let visibleWidth = pane.scrollView.contentView.bounds.width
        let documentHeight = textView.frame.height
        XCTAssertEqual(actualWidth, CGFloat(LongLineDisplayWidth.expanded.rawValue), accuracy: 0.5)

        window.setContentSize(NSSize(width: 1030, height: 260))
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pane.scrollView.contentView.bounds.width, visibleWidth + 100)
        XCTAssertEqual(container.size.width, actualWidth, accuracy: 0.5)
        let after = try shapedLines()
        XCTAssertEqual(after.map(\.characterRange), original.map(\.characterRange))
        XCTAssertTrue(zip(after, original).allSatisfy { $0 === $1 },
                      "Unchanged native width must not discard the already shaped long paragraph")
        XCTAssertEqual(textView.frame.height, documentHeight, accuracy: 0.5)
        XCTAssertTrue(textView.string.utf8.elementsEqual(source.utf8))
    }

    func testShowAllStillMeasuresActualWidthFontFoldsAndDeletionRows() throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        defer { pane.retireNativeDocument() }
        pane.setFrameSize(NSSize(width: 720, height: 260))
        let body = String(repeating: "code0123456789 ", count: 1_000)
        let source = "before\n" + body + "\nafter\n"
        let lines = DiffLineSplitter.lines(of: source).lines
        func decorations(_ ghosts: [DiffDecorations.GhostBlock] = []) -> DiffDecorations {
            .edit(state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                  lineCount: lines.count, ghostBlocks: ghosts)
        }
        func applyFont(_ size: CGFloat) {
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                 textColor: .textColor, longLineDisplayWidth: .showAll)
        }
        applyFont(13)
        pane.setEditBufferText(source)
        pane.setEditingFolds([], baseDecorations: decorations(), revision: 1)
        pane.layoutSubtreeIfNeeded()

        let textView = pane.textView
        let content = textView.nativeContentManager
        let layout = textView.nativeLayoutManager
        let span = try XCTUnwrap(NSTextRange(NSRange(location: 7, length: body.utf16.count + 1),
                                              in: content))
        func visualRows() throws -> Int {
            layout.ensureLayout(for: span)
            return try XCTUnwrap(layout.textLayoutFragment(for: span.location))
                .textLineFragments.filter { $0.characterRange.length > 0 }.count
        }
        let nativeWidth = try XCTUnwrap(textView.textContainer).size.width
        let firstCount = try visualRows()
        XCTAssertGreaterThan(firstCount, 2)
        let initial = try XCTUnwrap(textView.overrideContentHeight)

        // A windowless NSView can test a real container width beyond a display's size.
        pane.setFrameSize(NSSize(width: 33_000, height: 260))
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(try XCTUnwrap(textView.textContainer).size.width, nativeWidth + 1000)
        let wideCount = try visualRows()
        XCTAssertLessThan(wideCount, firstCount)
        XCTAssertLessThan(try XCTUnwrap(textView.overrideContentHeight), initial)

        applyFont(18)
        pane.layoutSubtreeIfNeeded()
        let tallerFontCount = try visualRows()
        XCTAssertGreaterThan(tallerFontCount, wideCount)
        let height = try XCTUnwrap(textView.overrideContentHeight)
        let font = try XCTUnwrap(textView.font)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        let fold = DiffEditFold(range: 0..<2, separator: DiffCollapsedRun(
            baselineRange: 0..<2, direction: .both))
        pane.setEditingFolds([fold], baseDecorations: decorations(), revision: 2)
        pane.layoutSubtreeIfNeeded()
        let folded = try XCTUnwrap(textView.overrideContentHeight)
        XCTAssertEqual(folded, height - CGFloat(tallerFontCount) * rowHeight, accuracy: 1)
        pane.setEditingFolds([fold], baseDecorations: decorations([
            .init(anchorLine: lines.count, firstOldLine: lines.count + 1,
                  lines: [NSAttributedString(string: "removed EOF row")])
        ]), revision: 3)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(try XCTUnwrap(textView.overrideContentHeight), folded + rowHeight, accuracy: 1)
        XCTAssertEqual(pane.decorations.positionedGhosts.first?.block.anchorLine, lines.count)
        XCTAssertTrue(textView.string.utf8.elementsEqual(source.utf8))
    }

    func testPublishingWrapPositionsKeepsFirstParagraphGlyphsAndRefreshesShiftedRows() async throws {
        let head = "first Git row\r\nsecond Git row\nthird Git row\n"
        let body = htmlLine(upTo: 150_000)
        let after = "first shifted Git row\nsecond shifted Git row\n"
        let source = head + body + "\r\n" + after
        let lines = DiffLineSplitter.lines(of: source).lines
        let (pane, window) = makePane(width: .showAll)
        defer { pane.retireNativeDocument(); window.close() }
        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: lines.count,
            ghostBlocks: [0, 3, 4, lines.count].map { anchor in
                .init(anchorLine: anchor, firstOldLine: anchor + 1,
                      lines: [NSAttributedString(string: "deleted row \(anchor)")])
            })
        let view = pane.textView
        let height = DiffTypography.paragraphStyle(for: try XCTUnwrap(view.font)).maximumLineHeight
        view.setFixedLayoutRowHeight(height)
        let manager = view.nativeLayoutManager
        let content = view.nativeContentManager
        func layoutFragment(_ sourceRange: NSRange) throws -> NSTextLayoutFragment {
            let range = try XCTUnwrap(NSTextRange(sourceRange, in: content))
            manager.ensureLayout(for: range)
            return try XCTUnwrap(manager.textLayoutFragment(for: range.location))
        }
        let bodyRange = NSRange(location: head.utf16.count, length: body.utf16.count + 2)
        let nextOffset = NSMaxRange(bodyRange)
        let next = NSRange(location: nextOffset, length: 1)
        let before = try layoutFragment(next)
        let oldY = before.layoutFragmentFrame.minY
        let oldBlock = try XCTUnwrap(before.textLineFragments.first)
        try await awaitNativeGlyphs(at: bodyRange.location, in: pane)
        let shaped = try layoutFragment(bodyRange).textLineFragments.filter { $0.characterRange.length > 0 }
        XCTAssertGreaterThan(shaped.count, 4)

        pane.layoutSubtreeIfNeeded()

        let retained = try layoutFragment(bodyRange).textLineFragments.filter { $0.characterRange.length > 0 }
        XCTAssertEqual(retained.map(\.characterRange), shaped.map(\.characterRange))
        XCTAssertEqual(retained.map(\.typographicBounds), shaped.map(\.typographicBounds))
        XCTAssertTrue(zip(retained, shaped).allSatisfy { $0 === $1 },
                      "Publishing downstream visual positions must not invalidate the first shaped paragraph")
        let shifted = try layoutFragment(next)
        XCTAssertFalse(shifted.textLineFragments.first === oldBlock,
                       "The following realized paragraph must refresh its outdated tiled position")
        let y = shifted.layoutFragmentFrame.minY
        XCTAssertEqual(y - oldY, CGFloat(shaped.count - 1) * height, accuracy: 0.5)
        let hit = try XCTUnwrap(manager.textLayoutFragment(for: CGPoint(x: 8, y: y + height / 2)))
        XCTAssertEqual(content.offset(from: content.documentRange.location, to: hit.rangeInElement.location),
                       nextOffset)
        XCTAssertEqual(pane.decorations.positionedGhosts.map(\.block.anchorLine), [0, 3, 4, lines.count])
        XCTAssertTrue(view.string.utf8.elementsEqual(source.utf8))
    }

    func testShowAllCountsEachNativeParagraphOnceAcrossHardLineSeparators() throws {
        let wideASCII = String(repeating: "first0123 ", count: 1_800)
        let wideMixed = String(repeating: "é\t 日本語 👩🏽‍💻 שלום ", count: 950)
        for separator in ["\n", "\r\n", "\r", "\u{0085}", "\u{2028}", "\u{2029}"] {
            for first in ["short é 中文", wideASCII] {
                let before = "first Git row\r\n"
                let between = first + separator + wideMixed + "\r\n"
                let next = before.utf16.count + between.utf16.count
                let source = before + between + "following Git row\n"
                let lines = DiffLineSplitter.lines(of: source).lines
                let followingGitRow = lines.count - 1
                let (pane, window) = makePane(width: .showAll)
                defer { pane.retireNativeDocument(); window.close() }
                let ghosts: [DiffDecorations.GhostBlock] = [0, followingGitRow, lines.count].map { anchor in
                    .init(anchorLine: anchor, firstOldLine: anchor + 1,
                          lines: [NSAttributedString(string: "deleted row \(anchor)")])
                }
                let decorations = DiffDecorations.edit(
                    state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                    lineCount: lines.count,
                    ghostBlocks: ghosts)
                pane.setEditBufferText(source)
                pane.setEditingFolds([], baseDecorations: decorations, revision: 1)
                pane.layoutSubtreeIfNeeded()

                let view = pane.textView
                let content = view.nativeContentManager
                let layout = view.nativeLayoutManager
                let height = DiffTypography.paragraphStyle(for: try XCTUnwrap(view.font)).maximumLineHeight
                func ensure(_ range: NSRange) throws -> NSTextLayoutFragment {
                    let native = try XCTUnwrap(NSTextRange(range, in: content))
                    layout.ensureLayout(for: native)
                    return try XCTUnwrap(layout.textLayoutFragment(for: native.location))
                }
                XCTAssertTrue(view.wrapsLines)
                let string = source as NSString
                let physicalRanges = Set([before.utf16.count, before.utf16.count + first.utf16.count
                    + separator.utf16.count].map {
                        string.paragraphRange(for: NSRange(location: $0, length: 0))
                    })
                let sameParagraph = separator == "\u{0085}" || separator == "\u{2028}"
                XCTAssertEqual(physicalRanges.count, sameParagraph ? 1 : 2)
                let glyphRows = try physicalRanges.reduce(0) { total, range in
                    try total + ensure(range).textLineFragments.filter { $0.characterRange.length > 0 }.count
                }
                XCTAssertGreaterThan(glyphRows, 3)
                let following = NSRange(location: next, length: 1)
                let expected = CGFloat(1 + glyphRows + 1) * height
                let diagnostic = "separator \(separator.unicodeScalars.map(\.value)), first UTF-16 \(first.utf16.count)"
                XCTAssertEqual(try ensure(following).layoutFragmentFrame.minY, expected, accuracy: 0.5,
                               "No phantom blank rows may be counted after native hard breaks: \(diagnostic)")
                XCTAssertEqual(try XCTUnwrap(view.overrideContentHeight),
                               expected + 4 * height, accuracy: 0.5,
                               "Leading and EOF deleted rows still contribute to the reachable height")
                XCTAssertEqual(view.liveGitOffset(forLine: followingGitRow), next)

                if sameParagraph && first == wideASCII {
                    let run = 0..<followingGitRow
                    let fold = DiffEditFold(range: run, separator: DiffCollapsedRun(
                        baselineRange: run, direction: .both))
                    pane.setEditingFolds([fold], baseDecorations: decorations, revision: 2)
                    pane.layoutSubtreeIfNeeded()
                    XCTAssertEqual(try ensure(following).layoutFragmentFrame.minY, 2 * height, accuracy: 0.5,
                                   "Hiding a whole long Git row must remove its native wraps, not its ghost")
                    XCTAssertEqual(try XCTUnwrap(view.overrideContentHeight), 6 * height, accuracy: 0.5)
                }
                XCTAssertEqual(pane.decorations.positionedGhosts.map(\.block.anchorLine),
                               [0, followingGitRow, lines.count])
                XCTAssertTrue(view.string.utf8.elementsEqual(source.utf8))
            }
        }
    }

    func testFullDisplayFindReachesRealTailWithoutMovingDeletionAnchors() async throws {
        let line = htmlLine(upTo: 850_000)
        let source = line + "\r\nnext Git row\n"
        let (pane, window) = makePane(width: .showAll)
        defer { pane.retireNativeDocument(); window.close() }
        let start = ContinuousClock.now
        pane.setEditBufferText(source)
        let second = (line as NSString).length + 2
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: 2,
            ghostBlocks: [
                .init(anchorLine: 0, firstOldLine: 1, lines: [NSAttributedString(string: "old first")]),
                .init(anchorLine: 1, firstOldLine: 3, lines: [NSAttributedString(string: "old middle")]),
                .init(anchorLine: 2, firstOldLine: 5, lines: [NSAttributedString(string: "old last")])
            ])
        pane.layoutSubtreeIfNeeded()
        let initialHeight = pane.textView.frame.height
        print("DIFF_LONG_LINE_SHOW_ALL bytes=\(source.utf8.count) initialLayout=\(start.duration(to: .now)) initialHeight=\(initialHeight)")
        XCTAssertTrue(pane.textView.wrapsLines)
        XCTAssertFalse(pane.textView.truncatesLongLines)
        XCTAssertEqual(pane.textView.liveGitOffset(forLine: 1), second)
        XCTAssertEqual(pane.decorations.positionedGhosts.map(\.block.anchorLine), [0, 1, 2])
        let match = try await findTail(in: pane.textView, source: source)
        try await awaitNativeGlyphs(at: match.location, in: pane)
        let preparedHeight = pane.textView.frame.height
        let content = pane.textView.nativeContentManager
        let layout = pane.textView.nativeLayoutManager
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: match.location))
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: location))
        let relative = content.offset(from: fragment.rangeInElement.location, to: location)
        let lineFragment = try XCTUnwrap(fragment.textLineFragments.first {
            $0.characterRange.location <= relative && relative < NSMaxRange($0.characterRange)
        })
        let tailY = fragment.layoutFragmentFrame.minY + lineFragment.typographicBounds.midY
            + pane.textView.textContainerInset.height
        XCTAssertTrue((pane.scrollView.contentView.bounds.minY...pane.scrollView.contentView.bounds.maxY).contains(tailY),
                      "The actual matched tail glyphs, not merely the range, must be in the viewport")
        XCTAssertGreaterThanOrEqual(preparedHeight, initialHeight)
        pane.textView.scrollRangeToVisible(match)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.frame.height, preparedHeight, accuracy: 1)
        XCTAssertTrue(pane.textView.string.utf8.elementsEqual(source.utf8))
    }
}

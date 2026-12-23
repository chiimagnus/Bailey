import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class EditorOverviewRulerTests: XCTestCase {
    func testOverviewScalesClampsAndMergesOnOneRightEdge() {
        let marks: [EditorOverviewMark] = [
            .init(start: 0, end: 1, kind: .added),
            .init(start: 10, end: 11, kind: .added),
            .init(start: 9999, end: 10000, kind: .removed),
            .init(start: 5000, end: 5010, kind: .find),
            .init(start: 5000, end: 5010, kind: .current),
        ]
        let bounds = CGRect(x: 0, y: 0, width: EditorOverviewGeometry.width, height: 300)
        let rectangles = EditorOverviewGeometry.rectangles(marks, documentHeight: 10000, bounds: bounds)
        XCTAssertEqual(rectangles.count, 3, "The orange marker replaces an equal yellow extent")
        for stripe in rectangles {
            XCTAssertTrue(bounds.contains(stripe.frame))
            XCTAssertGreaterThanOrEqual(stripe.frame.height, 6)
            XCTAssertEqual(stripe.frame.width, 3)
            XCTAssertEqual(stripe.frame.maxX, bounds.maxX, "Every annotation uses the same outer edge")
        }
        XCTAssertEqual(rectangles.first?.frame.minY, 0)
        XCTAssertEqual(rectangles.first(where: { $0.kind == .removed })?.frame.maxY, 300)
        XCTAssertEqual(rectangles.last?.kind, .current)
        XCTAssertTrue(EditorOverviewGeometry.rectangles(marks, documentHeight: 0, bounds: bounds).isEmpty)
    }


    func testSingleOverviewTrackPaintsSearchAboveGitInLightAndDarkAtBothScales() throws {
        let editor = NativeCodeTextView()
        editor.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        // Deliberately unordered: the shared ruler owns painting precedence.
        let ruler = NativeEditorOverviewRuler(editor: editor) { _ in [
            .init(start: 110, end: 120, kind: .current),
            .init(start: 30, end: 40, kind: .find),
            .init(start: 70, end: 80, kind: .find),
            .init(start: 105, end: 125, kind: .find),
            .init(start: 18, end: 50, kind: .added),
            .init(start: 58, end: 90, kind: .removed),
            .init(start: 98, end: 130, kind: .modified)
        ] }
        ruler.frame = CGRect(x: 0, y: 0, width: EditorOverviewGeometry.width, height: 200)
        let window = NSWindow(contentRect: CGRect(x: -900, y: -900, width: ruler.bounds.width, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = ruler
        defer { window.contentView = nil; window.close(); editor.retireNativeDocument() }
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for scale in [1, 2] {
                let bitmap = try XCTUnwrap(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: Int(ruler.bounds.width) * scale, pixelsHigh: 200 * scale,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
                NSGraphicsContext.saveGraphicsState()
                context.cgContext.translateBy(x: 0, y: CGFloat(bitmap.pixelsHigh))
                context.cgContext.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
                ruler.draw(ruler.bounds)
                NSGraphicsContext.restoreGraphicsState()
                func sample(_ x: Int, _ y: Int) throws -> NSColor {
                    try XCTUnwrap(bitmap.colorAt(x: x, y: y * scale)?.usingColorSpace(.sRGB))
                }
                let edge = bitmap.pixelsWide - 1
                let add = try sample(edge, 24), remove = try sample(edge, 64)
                let modified = try sample(edge, 101)
                let hit = try sample(edge, 35), active = try sample(edge, 114)
                XCTAssertGreaterThan(add.greenComponent - add.redComponent, 0.1)
                XCTAssertGreaterThan(remove.redComponent - remove.greenComponent, 0.1)
                XCTAssertGreaterThan(modified.blueComponent - modified.redComponent, 0.1)
                XCTAssertGreaterThan(hit.redComponent - hit.blueComponent, 0.3)
                XCTAssertGreaterThan(active.redComponent - active.blueComponent, 0.3)
                XCTAssertGreaterThan(hit.greenComponent - active.greenComponent, 0.14)
                for x in 0..<bitmap.pixelsWide {
                    XCTAssertEqual(try sample(x, 24), add, "Git reaches the same outer edge as Find")
                    XCTAssertEqual(try sample(x, 46), add)
                    XCTAssertEqual(try sample(x, 64), remove)
                    XCTAssertEqual(try sample(x, 86), remove)
                    XCTAssertEqual(try sample(x, 101), modified)
                    XCTAssertEqual(try sample(x, 128), modified)
                    for y in [35, 75, 108, 123] {
                        XCTAssertEqual(try sample(x, y), hit, "Yellow paints above every Git kind")
                    }
                    for y in 110..<120 {
                        XCTAssertEqual(try sample(x, y), active, "Current orange replaces yellow, without slivers")
                    }
                }
                XCTAssertEqual(bitmap.pixelsWide, 3 * scale)
                XCTAssertNil(ruler.hitTest(CGPoint(x: 1, y: 24)))
            }
        }
    }

    func testIndexComparisonDistinguishesInsertDeleteReplaceAndPreservesSourceOffsets() async throws {
        let old = "first\nremove\nkeep\nreplace\nlast\n"
        let current = "first\nkeep\nchanged\nlast\nadded😀\n"
        let computed = await SourceGitChanges.compute(old: old, current: current)
        let marks = try XCTUnwrap(computed)
        let string = current as NSString
        XCTAssertTrue(marks.contains { $0.kind == .removed && $0.range.length == 0 })
        let modified = try XCTUnwrap(marks.first { $0.kind == .modified })
        XCTAssertEqual(string.substring(with: modified.range), "changed")
        let added = try XCTUnwrap(marks.first { $0.kind == .added })
        XCTAssertEqual(string.substring(with: added.range), "added😀")
        let sameEOL = await SourceGitChanges.compute(old: "a\nb\n", current: "a\r\nb\r\n")
        let empty = await SourceGitChanges.compute(old: "", current: "")
        XCTAssertEqual(sameEOL, [])
        XCTAssertEqual(empty, [])
        let literalCR = await SourceGitChanges.compute(old: "a", current: "a\r")
        XCTAssertEqual(literalCR, [.init(range: NSRange(location: 0, length: 2), kind: .modified)],
                       "A standalone CR is not a CRLF line ending")
        let changedCRLF = await SourceGitChanges.compute(old: "a\nb\n", current: "a\r\n中😀\r\n")
        XCTAssertEqual(changedCRLF, [.init(range: NSRange(location: 3, length: 4), kind: .modified)],
                       "Comparison normalization must retain the raw CRLF UTF-16 offsets")
        let deletion = await SourceGitChanges.compute(old: "all\n", current: "")
        let deleted = try XCTUnwrap(deletion)
        XCTAssertEqual(deleted, [.init(range: NSRange(location: 0, length: 0), kind: .removed)])
        let trailingValue = await SourceGitChanges.compute(old: "same\n", current: "same")
        let trailing = try XCTUnwrap(trailingValue)
        XCTAssertEqual(trailing, [], "Line-ending-only changes have no separate dirty line stripe")
    }

    private func assertOverviewMatchesNativeTrailingEdge(
        _ ruler: NativeEditorOverviewRuler, in scroll: NSScrollView, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let bar = try XCTUnwrap(scroll.verticalScroller, file: file, line: line)
        let outer = try XCTUnwrap(scroll.superview, file: file, line: line)
        let knob = bar.rect(for: .knob)
        let part = knob.isEmpty ? bar.rect(for: .knobSlot) : knob
        XCTAssertFalse(part.isEmpty, file: file, line: line)
        let edge = outer.convert(part, from: bar).maxX
        XCTAssertEqual(ruler.frame.maxX, edge, accuracy: 0.1,
                       "The native thumb, not the scroller frame, determines the edge",
                       file: file, line: line)
        XCTAssertEqual(ruler.frame.width, EditorOverviewGeometry.width, accuracy: 0.1,
                       file: file, line: line)
    }

    private func settle(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderInvalidValue) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testSourceFindOverviewUsesAllMatchesAndNativeScrollbarWithoutMutatingText() async throws {
        let text = (0..<2000).map { "\($0) needle 中文😀\n" }.joined()
            + String(repeating: "edge", count: 1000)
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        try Data(text.utf8).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 600, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { file.retireContent(); window.contentView = nil; window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return file.textView?.overviewRuler != nil }
        let editor = try XCTUnwrap(file.textView)
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        let ruler = try XCTUnwrap(editor.overviewRuler)
        XCTAssertTrue(scroll.hasVerticalScroller)
        XCTAssertEqual(ruler.frame.width, 3, accuracy: 0.01)
        XCTAssertGreaterThan(ruler.frame.height, 0)
        file.textFind.present()
        file.textFind.query = "needle"
        try await settle { file.textFind.total == 2000 }
        let marks = ruler.marks(300)
        XCTAssertLessThanOrEqual(marks.count, 101, "Ruler work is bounded by pixels, not total matches")
        XCTAssertTrue(marks.contains { $0.kind == .current })
        XCTAssertTrue(marks.contains { $0.kind == .find && $0.start > editor.frame.height * 0.9 })
        let outer = try XCTUnwrap(scroll.superview)
        XCTAssertEqual(scroll.frame.maxX, outer.bounds.maxX, accuracy: 0.1,
                       "An overview must not reserve an editor column")
        for style in [NSScroller.Style.overlay, .legacy] {
            scroll.scrollerStyle = style
            scroll.tile()
            let width = scroll.contentView.bounds.width
            let textWidth = editor.textContainer?.size.width
            ruler.isHidden = true
            outer.layoutSubtreeIfNeeded()
            XCTAssertEqual(scroll.contentView.bounds.width, width, accuracy: 0.1)
            XCTAssertEqual(editor.textContainer?.size.width, textWidth)
            ruler.isHidden = false
            let point = CGPoint(x: ruler.frame.midX, y: ruler.frame.midY)
            XCTAssertNil(ruler.hitTest(point), "Scroll pointer input must pass through the rail")
            try assertOverviewMatchesNativeTrailingEdge(ruler, in: scroll)
            window.setContentSize(NSSize(width: style == .overlay ? 520 : 600, height: 330))
            host.layoutSubtreeIfNeeded()
            scroll.tile()
            try assertOverviewMatchesNativeTrailingEdge(ruler, in: scroll)
            XCTAssertEqual(scroll.frame.maxX, outer.bounds.maxX, accuracy: 0.1)
        }
        let clip = scroll.contentView
        let origin = clip.bounds.origin
        editor.configureWrapping(false, viewportWidth: clip.bounds.width)
        scroll.tile()
        let rightEdge = clip.constrainBoundsRect(NSRect(
            origin: CGPoint(x: editor.frame.width, y: origin.y + 200), size: clip.bounds.size)).origin
        clip.scroll(to: rightEdge)
        scroll.reflectScrolledClipView(clip)
        XCTAssertGreaterThan(clip.bounds.minY, origin.y)
        XCTAssertGreaterThan(clip.bounds.minX, origin.x)
        if let horizontal = scroll.horizontalScroller, !horizontal.isHidden {
            XCTAssertFalse(ruler.frame.intersects(scroll.convert(horizontal.frame, to: outer)),
                           "The rail may not extend across the visible horizontal scroller")
        }
        XCTAssertEqual(file.text, text)
        XCTAssertEqual(try Data(contentsOf: path), Data(text.utf8))
        file.textFind.dismiss()
        XCTAssertFalse(ruler.marks(300).contains { $0.kind.isSearch })
    }


    func testLiveSourceIndexRefreshAndUnsavedEditUseExistingGitStatusEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bailey-ruler-live-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String]) async throws {
            let result = await GitCommandExecution.run(arguments, in: root.path, timeout: 15,
                                                       backend: LocalWorkspaceBackend.shared)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try await git(["init", "-b", "main"])
        try await git(["config", "user.name", "Overview Test"])
        try await git(["config", "user.email", "overview@example.invalid"])
        try await git(["config", "commit.gpgsign", "false"])
        let url = root.appendingPathComponent("live.swift")
        try Data("first\nindex\n".utf8).write(to: url)
        try await git(["add", "."])
        try await git(["commit", "-m", "baseline"])
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 600, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { file.retireContent(); window.contentView = nil; window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return file.textView?.overviewRuler != nil }
        let editor = try XCTUnwrap(file.textView)
        let owner = file.sourceGitChanges
        editor.insertText("unsaved", replacementRange: (editor.string as NSString).range(of: "index"))
        try await settle { owner.marks.count == 1 }
        XCTAssertEqual(owner.marks[0].kind, .modified)
        XCTAssertEqual((editor.string as NSString).substring(with: owner.marks[0].range), "unsaved")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "first\nindex\n")
        XCTAssertTrue(file.isDirty)
        let prior = editor.string
        editor.insertText("header\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(owner.marks.isEmpty, "The prior snapshot's UTF-16 marks cannot appear on the shifted buffer")
        owner.detach()
        owner.attach(to: editor)
        try await settle { owner.marks.count == 2 }
        editor.insertText("", replacementRange: NSRange(location: 0, length: "header\n".utf16.count))
        try await settle { owner.marks.count == 1 }
        XCTAssertEqual(editor.string, prior)
        // Staging the live bytes changes Git's baseline without changing the native document.
        try Data(editor.string.utf8).write(to: url)
        try await git(["add", "."])
        let status = GitStatusModel()
        status.sync(root: root.path)
        try await settle { status.hasResolvedStatus && !status.isRefreshing && owner.marks.isEmpty }
        XCTAssertTrue(file.isDirty, "A Git baseline is not the file's save/Undo baseline")
        XCTAssertEqual(editor.string, "first\nunsaved\n")
        let tail = NSRange(location: file.nativeTextStorage.length, length: 0)
        file.nativeTextStorage.replaceCharacters(in: tail, with: "direct native storage edit\n")
        try await settle { owner.marks.first?.kind == .added }
        XCTAssertEqual(owner.marks[0].range.location, tail.location)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "first\nunsaved\n")
        file.nativeTextStorage.replaceCharacters(
            in: NSRange(location: tail.location, length: "direct native storage edit\n".utf16.count), with: "")
        XCTAssertTrue(owner.marks.isEmpty, "Stale marks clear at the authoritative character revision")
        owner.detach()
        XCTAssertFalse(editor.overviewRuler?.marks(200).contains {
            !$0.kind.isSearch
        } ?? true)
        file.retireContent()
        XCTAssertTrue(owner.marks.isEmpty)
    }

    func testWrappedSourceMarksUseNativeVisualLinesAndEOFSearchIncludesLastLine() async throws {
        let long = String(repeating: "word 中文 ", count: 35) + "tail"
        let text = long + "\nlast needle"
        let storage = NSTextStorage(string: text)
        let content = SourceContentStorage()
        content.install(storage, paragraphs: [])
        content.wrapsLongParagraphs = true
        let editor = NativeCodeTextView(contentStorage: content)
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let scroll = NativeEditorScrollView()
        scroll.documentView = editor
        scroll.hasVerticalScroller = true
        let container = SourceEditorContainer(scrollView: scroll)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 280, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { editor.retireNativeDocument(); window.contentView = nil; window.close() }
        container.layoutSubtreeIfNeeded()
        editor.configureWrapping(true, viewportWidth: scroll.contentView.bounds.width)
        editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
        editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        editor.layoutSubtreeIfNeeded()
        let tail = (text as NSString).range(of: "tail").location
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: tail))
        let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: location))
        let first = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        let nativeLine = try XCTUnwrap(fragment.textLineFragments.first {
            NSLocationInRange(tail - first, $0.characterRange)
        })
        let expectedY = fragment.layoutFragmentFrame.minY + nativeLine.typographicBounds.minY
            + editor.textContainerOrigin.y
        let projection = SourceOverviewProjection(editor: editor)
        XCTAssertLessThan(projection.contentHeight, editor.frame.height * 0.8,
                          "A short wrapped document must not be stretched through empty viewport space")
        XCTAssertGreaterThan(expectedY, 32, "The preceding physical line must really wrap")
        XCTAssertEqual(projection.lineY(atUTF16: tail), expectedY, accuracy: 0.1)
        let removedResult = await SourceGitChanges.compute(old: long + "\nremoved\nlast needle", current: text)
        let deleted = try XCTUnwrap(removedResult)
        let deletion = try XCTUnwrap(deleted.first { $0.kind == .removed })
        XCTAssertEqual(projection.lineY(atUTF16: deletion.range.location, preceding: true),
                       expectedY, accuracy: 0.1, "A deletion belongs to the preceding last wrapped row")
        let topResult = await SourceGitChanges.compute(old: "removed\n" + text, current: text)
        let top = try XCTUnwrap(topResult)
        XCTAssertEqual(top.first?.range.location, 0)
        XCTAssertEqual(projection.lineY(atUTF16: 0, preceding: true), editor.textContainerOrigin.y, accuracy: 0.1)
        let find = TextFind()
        find.attach(to: editor)
        defer { find.detach() }
        find.present()
        find.query = "needle"
        try await settle { find.total == 1 }
        let ruler = try XCTUnwrap(editor.overviewRuler)
        XCTAssertEqual(ruler.marks(300).filter { $0.kind.isSearch }.map(\.kind), [.current],
                       "An isolated active source match may not create a second yellow marker")
        find.options.regex = true
        find.query = "$"
        try await settle { find.total == 2 }
        let endMarkers = ruler.marks(300).filter { $0.kind == .find }
        XCTAssertFalse(endMarkers.isEmpty)
        XCTAssertTrue(endMarkers.allSatisfy { $0.start <= projection.contentHeight },
                      "EOF regex hits cannot smear across the empty viewport below a short file")
        XCTAssertEqual(editor.string, text)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
    }

    func testEOFRegexMarkLivesOnTheRealEmptyTrailingSourceLine() throws {
        let text = "content\n"
        let source = SourceContentStorage()
        source.install(NSTextStorage(string: text), paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: source)
        defer { editor.retireNativeDocument() }
        let frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        editor.frame = frame
        let projection = SourceOverviewProjection(editor: editor)
        let eof = text.utf16.count
        XCTAssertGreaterThan(projection.lineY(atUTF16: eof), projection.lineY(atUTF16: eof - 1) + 5)
        XCTAssertEqual(projection.lineY(atUTF16: eof, preceding: true), projection.lineY(atUTF16: eof - 1))
    }

    func testDiffOverviewUsesDeletedGhostExtentWithoutChangingNativeLayout() throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 600, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { pane.retireNativeDocument(); window.contentView = nil; window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let paragraph = DiffTypography.paragraphStyle(for: font)
        let lineHeight = paragraph.maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: paragraph, textColor: .textColor)
        pane.setEditBufferText("one\ntwo\nthree")
        let blocks = [(0, 2), (1, 3), (3, 4)].map { anchor, count in
            DiffDecorations.GhostBlock.fixture(anchorLine: anchor, firstOldLine: 1,
                lines: (0..<count).map { "deleted \($0)" })
        }
        pane.setEditingFolds([], baseDecorations: .edit(
            state: DiffEditState(addedLines: [1], addedEmphasis: [:], ghosts: []),
            lineCount: 3, ghostBlocks: blocks), revision: 1)
        pane.layoutSubtreeIfNeeded()
        let ruler = try XCTUnwrap(pane.textView.overviewRuler)
        XCTAssertEqual(ruler.frame.width, 3, accuracy: 0.01)
        XCTAssertTrue(pane.scrollView.hasVerticalScroller)
        XCTAssertEqual(pane.scrollView.frame.maxX, pane.bounds.maxX, accuracy: 0.1)
        XCTAssertNil(ruler.hitTest(CGPoint(x: ruler.frame.midX, y: ruler.frame.midY)))
        let height = pane.textView.frame.height
        let marks = ruler.marks(300)
        let deleted = marks.filter { $0.kind == .removed }.sorted { $0.start < $1.start }
        XCTAssertEqual(deleted.count, 3)
        XCTAssertEqual(deleted[0].start, 0, accuracy: 0.1)
        XCTAssertEqual(deleted[0].end - deleted[0].start, lineHeight * 2, accuracy: 0.1)
        XCTAssertEqual(deleted[1].start, lineHeight * 3, accuracy: 0.1)
        XCTAssertEqual(deleted[1].end - deleted[1].start, lineHeight * 3, accuracy: 0.1)
        XCTAssertEqual(deleted[2].end - deleted[2].start, lineHeight * 4, accuracy: 0.1)
        XCTAssertLessThanOrEqual(deleted[2].end, height)
        XCTAssertTrue(marks.contains { $0.kind == .added })
        XCTAssertEqual(pane.textView.frame.height, height, "Painting overview cannot force document layout")
        XCTAssertEqual(pane.textView.string, "one\ntwo\nthree")

        pane.setEditBufferText(String(repeating: "overflowing Diff line\n", count: 120))
        pane.layoutSubtreeIfNeeded()
        for style in [NSScroller.Style.overlay, .legacy] {
            pane.scrollView.scrollerStyle = style
            pane.scrollView.tile()
            try assertOverviewMatchesNativeTrailingEdge(ruler, in: pane.scrollView)
        }
    }


    func testNativeScrollerRetilingUpdatesOverviewWithoutParentLayoutOrScroll() throws {
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 600, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { pane.retireNativeDocument(); window.contentView = nil; window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font), textColor: .textColor)
        let document = DiffComputation.compute(oldText: "", newText: String(repeating: "added line\n", count: 160)).unified
        pane.setReviewDocument(NSAttributedString(string: document.text), decorations: .review(document))
        pane.layoutSubtreeIfNeeded()
        let scroll = pane.scrollView
        let ruler = try XCTUnwrap(pane.textView.overviewRuler)
        for style: NSScroller.Style in [.overlay, .legacy, .overlay] {
            scroll.scrollerStyle = style
            for width: CGFloat in [220, 540, 280, 520] {
                scroll.setFrameSize(NSSize(width: width, height: scroll.frame.height))
                scroll.tile()
                try assertOverviewMatchesNativeTrailingEdge(ruler, in: scroll)
            }
        }
    }

    func testCompactDiffOverviewStaysAtTrailingEdgeWhenNativeScrollerAutohides() throws {
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 340, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { pane.retireNativeDocument(); window.contentView = nil; window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        let scroll = pane.scrollView
        let ruler = try XCTUnwrap(pane.textView.overviewRuler)
        func replace(_ count: Int) {
            let document = DiffComputation.compute(oldText: "", newText:
                (0..<count).map { "added line \($0)\n" }.joined()).unified
            pane.setReviewDocument(NSAttributedString(string: document.text), decorations: .review(document))
            pane.layoutSubtreeIfNeeded()
        }
        for style: NSScroller.Style in [.overlay, .legacy] {
            scroll.scrollerStyle = style
            window.setContentSize(NSSize(width: 340, height: 480))
            replace(160)
            try assertOverviewMatchesNativeTrailingEdge(ruler, in: scroll)
            replace(12)
            XCTAssertLessThanOrEqual(pane.textView.frame.height, scroll.contentView.bounds.height + 1)
            for width: CGFloat in [720, 280, 940, 360] {
                window.setContentSize(NSSize(width: width, height: 480))
                pane.layoutSubtreeIfNeeded()
                XCTAssertTrue(try XCTUnwrap(scroll.verticalScroller).isHidden,
                              "Compact Diff must exercise native scroller autohiding")
                let edge = pane.convert(scroll.contentView.bounds, from: scroll.contentView).maxX
                XCTAssertEqual(ruler.frame.maxX, edge, accuracy: 0.1,
                               "Compact Diff overview follows the visible clip, not a hidden scroller: \(style), width \(width)")
                XCTAssertEqual(ruler.frame.width, 3, accuracy: 0.1)
            }
            replace(160)
            XCTAssertFalse(try XCTUnwrap(scroll.verticalScroller).isHidden)
            try assertOverviewMatchesNativeTrailingEdge(ruler, in: scroll)
        }
    }

    func testSourceRemountKeepsOneOverviewWithTheNativeDocument() throws {
        let text = String(repeating: "source line\n", count: 160)
        let content = SourceContentStorage()
        content.install(NSTextStorage(string: text), paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let scroll = NativeEditorScrollView()
        scroll.documentView = editor
        scroll.hasVerticalScroller = true
        let first = SourceEditorContainer(scrollView: scroll)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 360, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = first
        window.orderFront(nil)
        defer { editor.retireNativeDocument(); window.contentView = nil; window.close() }
        first.layoutSubtreeIfNeeded()
        let oldRuler = try XCTUnwrap(editor.overviewRuler)
        XCTAssertTrue(oldRuler.superview === first)

        scroll.removeFromSuperview()
        XCTAssertNil(oldRuler.superview, "Unmounting must detach the decoration, even if the former container survives")
        XCTAssertTrue(editor.overviewRuler === oldRuler)

        let second = SourceEditorContainer(scrollView: scroll)
        window.contentView = second
        window.setContentSize(NSSize(width: 720, height: 320))
        second.layoutSubtreeIfNeeded()
        scroll.tile()
        let newRuler = try XCTUnwrap(editor.overviewRuler)
        XCTAssertTrue(newRuler === oldRuler, "The native document must reuse its overview")
        XCTAssertTrue(newRuler.superview === second)
        XCTAssertTrue(scroll.superview === second)
        XCTAssertTrue(scroll.documentView === editor)
        XCTAssertEqual(editor.string, text)
        try assertOverviewMatchesNativeTrailingEdge(newRuler, in: scroll)
        XCTAssertFalse(first.subviews.contains { $0 is NativeEditorOverviewRuler })
        editor.retireNativeDocument()
        XCTAssertNil(editor.overviewRuler)
        XCTAssertNil(oldRuler.superview)
    }

    func testReviewOverviewUsesTheSameDiffRowsAndFindIndex() async throws {
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 600, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { pane.retireNativeDocument(); window.contentView = nil; window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        let document = DiffComputation.compute(
            oldText: "old needle\nshared\n", newText: "new needle\nshared\n").unified
        pane.setReviewDocument(NSAttributedString(string: document.text), decorations: .review(document))
        pane.layoutSubtreeIfNeeded()
        let find = TextFind()
        find.attach(to: pane.textView)
        defer { find.detach() }
        find.present()
        find.query = "needle"
        try await settle { find.total == 2 }
        let ruler = try XCTUnwrap(pane.textView.overviewRuler)
        let marks = ruler.marks(300)
        XCTAssertTrue(marks.contains { $0.kind == .added })
        XCTAssertTrue(marks.contains { $0.kind == .removed })
        XCTAssertTrue(marks.contains { $0.kind == .find })
        XCTAssertTrue(marks.contains { $0.kind == .current })
        XCTAssertFalse(pane.textView.isEditable)
        XCTAssertTrue(pane.scrollView.hasVerticalScroller)
        XCTAssertEqual(pane.textView.string, document.text)
        find.query = "new needle"
        try await settle { find.total == 1 }
        let selectedOnly = ruler.marks(300).filter { $0.kind.isSearch }
        XCTAssertEqual(selectedOnly.map(\.kind), [.current],
                       "An isolated active Diff match may not create a second yellow marker")
        find.options.regex = true
        find.query = "$"
        try await settle { (find.total ?? 0) > 0 }
        let endMarks = ruler.marks(300)
        let contentHeight = CGFloat(document.rows.count) * DiffTypography.lineHeight(for: font)
        XCTAssertTrue(endMarks.filter { $0.kind == .find }.allSatisfy { $0.start <= contentHeight },
                      "Review EOF markers cannot fill the empty viewport below short content")
    }


    func testHistoricalSourceOverviewUsesItsOwnRowsWithoutDiffDecorations() async throws {
        let pane = DiffCodePaneView(mode: .revision, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 420, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { pane.retireNativeDocument(); window.contentView = nil; window.close() }

        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        let source = (0..<1000).map { row in
            let prefix = [10, 500, 990].contains(row) ? "needle" : "line"
            return "\(prefix) \(row) " + String(repeating: "wide ", count: row % 7 == 0 ? 30 : 0)
        }.joined(separator: "\n") + "\n"
        pane.setEditBufferText(source)
        pane.layoutSubtreeIfNeeded()
        let find = TextFind()
        find.attach(to: pane.textView)
        defer { find.detach() }
        find.present()
        find.query = "needle"
        try await settle { find.total == 3 }
        let ruler = try XCTUnwrap(pane.textView.overviewRuler)
        for wrap in [false, true] {
            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                                 wrapLines: wrap)
            pane.layoutSubtreeIfNeeded()
            let rectangles = EditorOverviewGeometry.rectangles(
                ruler.marks(300), documentHeight: pane.textView.frame.height,
                bounds: CGRect(x: 0, y: 0, width: EditorOverviewGeometry.width, height: 300))
            XCTAssertEqual(rectangles.count, 3, "All separated hits must have their own painted marker")
            XCTAssertEqual(rectangles.filter { $0.kind == .current }.count, 1)
            XCTAssertEqual(rectangles.filter { $0.kind == .find }.count, 2)
            let starts = rectangles.map(\.frame.minY).sorted()
            XCTAssertLessThan(starts.first ?? 300, 30)
            XCTAssertGreaterThan(starts.last ?? 0, 270)
            XCTAssertTrue(pane.decorations.rows.isEmpty)
            XCTAssertFalse(pane.textView.isEditable)
            XCTAssertEqual(pane.textView.string, source)
        }
    }

    func testIntegratedNativeFoldFindAndGitOverviewPreservesSourcePixels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bailey-native-overview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String]) async throws {
            let result = await GitCommandExecution.run(arguments, in: root.path, timeout: 15,
                                                       backend: LocalWorkspaceBackend.shared)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let prefix = [
            "{", "  \"title\": \"needle - native source\",", "  \"legacy\": \"removed only\",",
            "  \"anchor\": \"stable\",", "  \"profile\": {", "    \"name\": \"index baseline\",",
            "    \"constant\": true", "  },", "  \"settings\": {", "    \"details\": {",
            "      \"mode\": \"needle hidden\",", "      \"enabled\": true", "    },",
            "    \"values\": [", "      1,", "      2,", "      3", "    ]", "  },", "  \"rows\": ["
        ]
        let rows = (0..<80).map {
            "    {\"id\": \($0), \"label\": \"needle row \($0)\"}" + ($0 < 79 ? "," : "")
        }
        let original = (prefix + rows + ["  ]", "}"]).joined(separator: "\n") + "\n"
        var changed = prefix.filter { !$0.contains("\"legacy\"") }.map {
            $0.replacingOccurrences(of: "index baseline", with: "working value")
        } + rows
        changed.insert("    {\"id\": 999, \"label\": \"added row\"},", at: changed.count - 48)
        let current = (changed + ["  ]", "}"]).joined(separator: "\n") + "\n"
        let url = root.appendingPathComponent("NativeOverview.json")
        try Data(original.utf8).write(to: url)
        try await git(["init", "-b", "main"])
        try await git(["config", "user.name", "Native Evidence"])
        try await git(["config", "user.email", "native@example.invalid"])
        try await git(["config", "commit.gpgsign", "false"])
        try await git(["add", "."])
        try await git(["commit", "-m", "index baseline"])
        try Data(current.utf8).write(to: url)
        let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        let window = NSWindow(contentRect: CGRect(x: -1300, y: -1300, width: 720, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Native source: folding, Find and Git overview"
        window.contentView = host
        window.orderFront(nil)
        defer { file.retireContent(); window.contentView = nil; window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return file.textView?.sourceFolding?.regions.isEmpty == false }
        let editor = try XCTUnwrap(file.textView)
        let folding = try XCTUnwrap(editor.sourceFolding)
        let clip = try XCTUnwrap(editor.enclosingScrollView?.contentView)
        func assertSourceInk(in bitmap: NSBitmapImageRep, _ state: String) throws {
            let viewport = host.convert(clip.bounds, from: clip)
            let scaleX = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let scaleY = CGFloat(bitmap.pixelsHigh) / host.bounds.height
            let top = host.isFlipped ? viewport.minY : host.bounds.maxY - viewport.maxY
            let left = Int((viewport.minX + 3) * scaleX)
            let sample = Int((viewport.minX + 327) * scaleX)
            var ink = 0
            for y in stride(from: Int((top + 10) * scaleY), to: Int((top + 110) * scaleY), by: 2) {
                let background = try XCTUnwrap(bitmap.colorAt(x: sample, y: y)?.usingColorSpace(.sRGB))
                for x in stride(from: left, to: Int((viewport.minX + 224) * scaleX), by: 2) {
                    guard let p = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if max(abs(p.redComponent - background.redComponent),
                           abs(p.greenComponent - background.greenComponent),
                           abs(p.blueComponent - background.blueComponent)) > 0.18 {
                        ink += 1
                    }
                }
            }
            XCTAssertGreaterThan(ink, 45, "The assembled native source viewport must contain actual glyphs: \(state)")
        }
        func capture() throws -> NSBitmapImageRep {
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        try assertSourceInk(in: capture(), "first open, before Find or folding")
        try await settle {
            let kinds = file.sourceGitChanges.marks.map(\.kind)
            return kinds.contains(.added) && kinds.contains(.removed) && kinds.contains(.modified)
        }
        file.textFind.present()
        file.textFind.query = "needle"
        try await settle { file.textFind.total == 82 }
        let header = (current as NSString).range(of: "  \"settings\": {").location
        XCTAssertTrue(folding.toggle(header: header))
        XCTAssertFalse(file.nativeContentStorage.hiddenRanges.isEmpty)
        let ruler = try XCTUnwrap(editor.overviewRuler)
        let marks = ruler.marks(500)
        for kind in [EditorOverviewMark.Kind.added, .removed, .modified, .find, .current] {
            XCTAssertTrue(marks.contains { $0.kind == kind })
        }
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: appearance)
            host.layoutSubtreeIfNeeded()
            editor.needsDisplay = true
            ruler.needsDisplay = true
            let bitmap = try capture()
            try assertSourceInk(in: bitmap, "folded with Find and Git in \(name) appearance")
        }
        XCTAssertEqual(editor.string, current)
        XCTAssertEqual(try Data(contentsOf: url), Data(current.utf8))
        XCTAssertFalse(file.isDirty)
    }

    func testMountedSourcesReceiveOneIndexSnapshotWithoutReplacingTheirDocuments() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-IndexBatchEditors-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Editor Index Batch", email: "editor-batch@invalid")
        let startText = "let editing = 0\n"
        let urls = (0..<4).map { root.appendingPathComponent("linked-\($0).swift") }
        for url in urls { try Data(startText.utf8).write(to: url) }
        for args in [["add", "."], ["commit", "-qm", "base"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            guard result.status == 0 else { XCTFail(result.stderr); throw WorkspaceError.notFound }
        }
        let files = urls.map { FileTab(path: $0.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil) }
        for file in files {
            try await file.waitForText()
            file.autoSaveSuspendedForClose = true
        }
        let host = NSHostingView(rootView: HStack(spacing: 3) {
            ForEach(files.indices, id: \.self) { index in
                FileViewerView(file: files[index], isFocused: false)
            }
        })
        let window = NSWindow(contentRect: CGRect(x: -1000, y: -1000, width: 1050, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer {
            for file in files { file.retireContent() }
            window.contentView = nil
            window.close()
        }
        try await settle {
            host.layoutSubtreeIfNeeded()
            return files.allSatisfy { $0.textView?.overviewRuler != nil }
        }
        let editors = try files.map { try XCTUnwrap($0.textView) }
        for (index, editor) in editors.enumerated() {
            editor.insertText("\(index + 2)", replacementRange: (editor.string as NSString).range(of: "0"))
        }
        try await settle {
            files.allSatisfy { $0.isDirty && $0.sourceGitChanges.marks.count == 1 }
        }
        var staging = ""
        for (url, editor) in zip(urls, editors) {
            let blob = GitCommandExecution.runData(
                ["hash-object", "-w", "--stdin"], in: root.path, stdin: Data(editor.string.utf8)
            )
            XCTAssertEqual(blob.status, 0, blob.stderr)
            let oid = String(decoding: blob.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
            staging += "100644 \(oid)\t\(url.lastPathComponent)\n"
        }
        let staged = GitCommandExecution.runData(
            ["update-index", "--index-info"], in: root.path, stdin: Data(staging.utf8))
        XCTAssertEqual(staged.status, 0, staged.stderr)
        let model = GitStatusModel()
        model.setLocalFileEventsForeground(false)
        model.sync(root: root.path)
        try await settle {
            model.stagedEntries.count == files.count && !model.isRefreshing
                && files.allSatisfy { $0.sourceGitChanges.marks.isEmpty }
        }
        for (index, file) in files.enumerated() {
            XCTAssertTrue(file.isDirty)
            XCTAssertTrue(file.textView === editors[index])
            XCTAssertEqual(editors[index].string, "let editing = \(index + 2)\n")
            XCTAssertEqual(try String(contentsOf: urls[index], encoding: .utf8), startText)
        }
    }

    func testBatchedSourceIndexMatchesIndependentReadsAcrossExactPathsAndRepositories() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-IndexBatch-\(UUID())", isDirectory: true)
        let first = folder.appendingPathComponent("outer", isDirectory: true)
        let nested = first.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for root in [first, nested] {
            try initializeGitFixture(in: root, name: "Index Batch", email: "batch@invalid")
        }
        let outer = first.appendingPathComponent("same.swift")
        let unicode = first.appendingPathComponent("真实[?]\n😀.swift")
        let inner = nested.appendingPathComponent("same.swift")
        let untracked = nested.appendingPathComponent("untracked.swift")
        let conflict = first.appendingPathComponent("conflict.swift")
        let link = first.appendingPathComponent("local-link.swift")
        for (url, text) in [(outer, "outer\n"), (unicode, "unicode\n"), (inner, "nested\n"),
                            (untracked, "untracked\n"), (conflict, "conflict\n")] {
            try Data(text.utf8).write(to: url)
        }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outer)
        for (root, names) in [(first, [outer.lastPathComponent, unicode.lastPathComponent]),
                              (nested, [inner.lastPathComponent])] {
            let result = GitCommandExecution.run(["--literal-pathspecs", "add", "--"] + names, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let object = GitCommandExecution.runData(
            ["hash-object", "-w", "--stdin"], in: first.path, stdin: Data("unmerged\n".utf8))
        XCTAssertEqual(object.status, 0, object.stderr)
        let oid = String(decoding: object.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        let stageRecords = (1...3).map { "100644 \(oid) \($0)\t\(conflict.lastPathComponent)\n" }.joined()
        let inserted = GitCommandExecution.runData(
            ["update-index", "--index-info"], in: first.path, stdin: Data(stageRecords.utf8))
        XCTAssertEqual(inserted.status, 0, inserted.stderr)
        let backend = LocalWorkspaceBackend.shared
        let outerOID: String
        switch await DiffTab.sourceIndexBaseline(filePath: outer.path, backend: backend, reusingOID: nil) {
        case .content(let oid, let text, _): outerOID = oid; XCTAssertEqual(text, "outer\n")
        default: throw WorkspaceError.notFound
        }
        let specs: [(URL, String?)] = [(outer,nil),(unicode,nil),(inner,nil),(untracked,nil),
                                      (conflict,nil),(link,nil),(outer,outerOID)]
        let batch = SourceIndexRefreshBatch(backend: backend)
        let inputs = try Dictionary(uniqueKeysWithValues: specs.map { url, previous in
            (UUID(), (path: url.path, reusingOID: previous, ticket: try XCTUnwrap(batch.request(path: url.path))))
        })
        let batched = await withTaskGroup(of: (UUID, DiffTab.SourceIndexBaseline).self) { jobs in
            for (id, input) in inputs {
                jobs.addTask {
                    let result = await DiffTab.sourceIndexBaseline(
                        filePath: input.path, backend: backend, reusingOID: input.reusingOID, shared: input.ticket.read)
                    await input.ticket.cancel()
                    return (id, result)
                }
            }
            var values: [UUID: DiffTab.SourceIndexBaseline] = [:]
            for await (id, result) in jobs { values[id] = result }
            return values
        }
        XCTAssertEqual(Set(batched.keys), Set(inputs.keys))
        for (id, input) in inputs {
            let independent = await DiffTab.sourceIndexBaseline(
                filePath: input.path, backend: backend, reusingOID: input.reusingOID)
            switch batched[id] {
            case .unchanged?: XCTAssertEqual(input.reusingOID, outerOID)
            case .content(_, let text, let actualRoot)?:
                XCTAssertNil(input.reusingOID)
                if input.path == outer.path {
                    XCTAssertEqual(text, "outer\n")
                    XCTAssertEqual(actualRoot, LocalPathScope.physicalPath(first.path))
                } else if input.path == unicode.path {
                    XCTAssertEqual(text, "unicode\n")
                    XCTAssertEqual(actualRoot, LocalPathScope.physicalPath(first.path))
                } else {
                    XCTAssertEqual(input.path, inner.path)
                    XCTAssertEqual(text, "nested\n")
                    XCTAssertEqual(actualRoot, LocalPathScope.physicalPath(nested.path))
                }
            case .unavailable?: XCTAssertTrue([conflict.path, untracked.path, link.path].contains(input.path))
            case nil: XCTFail("The batch lost a source request")
            }
            switch (batched[id], independent) {
            case let (.content(a, b, c)?, .content(d, e, f)):
                XCTAssertEqual(a, d)
                XCTAssertEqual(Data(b.utf8), Data(e.utf8))
                XCTAssertEqual(c, f)
            case (.unchanged?, .unchanged), (.unavailable?, .unavailable): break
            default: XCTFail("The batch changed the verified result for \(input.path)")
            }
        }
    }

    func testIndexCohortLetsOtherSourceCompleteWhileOneBlobIsPending() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-IndexBlobGate-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Source Index Gate", email: "gate@invalid")
        let first = root.appendingPathComponent("first.swift")
        let second = root.appendingPathComponent("second.swift")
        try Data("let first = 1\n".utf8).write(to: first)
        try Data("let second = 2\n".utf8).write(to: second)
        let staged = GitCommandExecution.run(["add", "."], in: root.path)
        XCTAssertEqual(staged.status, 0, staged.stderr)

        let backend = DiscardRemoteWorkspaceFixture()
        await backend.suspendGitRequest(arguments: ["cat-file", "--batch"])
        let cohort = SourceIndexRefreshBatch(backend: backend)
        let tickets = try [first, second].map { ($0, try XCTUnwrap(cohort.request(path: $0.path))) }
        var completed: [String: String] = [:]
        let tasks = tickets.map { (url, ticket) in
            Task { @MainActor in
                let value = await DiffTab.sourceIndexBaseline(
                    filePath: url.path, backend: backend, reusingOID: nil, shared: ticket.read)
                ticket.cancel()
                if case .content(_, let text, _) = value { completed[url.lastPathComponent] = text }
            }
        }
        do {
            try await settle { completed.count == 1 }
            let blocked = await backend.awaitingGit
            XCTAssertTrue(blocked, "One source's real Git blob query is still gated")
            let commands = await backend.commands
            XCTAssertEqual(commands.filter { $0.hasPrefix("git rev-parse --show-toplevel ") }.count, 1)
            let indexQueries = commands.filter { $0.hasPrefix("git --no-literal-pathspecs ls-files --stage -z ") }
            XCTAssertEqual(indexQueries.count, 1)
            let query = try XCTUnwrap(indexQueries.first)
            XCTAssertTrue(query.contains(":(literal)first.swift"))
            XCTAssertTrue(query.contains(":(literal)second.swift"))
        } catch {
            await backend.releaseGitRequest()
            for task in tasks { await task.value }
            throw error
        }
        await backend.releaseGitRequest()
        for task in tasks { await task.value }
        XCTAssertEqual(completed, ["first.swift": "let first = 1\n", "second.swift": "let second = 2\n"])
    }

    func testSourceBaselineUsesIndexNotHEADAndIgnoresNonTrackedSymlinkAndConflict() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bailey-overview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) async throws -> String {
            let result = await GitCommandExecution.run(args, in: root.path, timeout: 15,
                                                       backend: LocalWorkspaceBackend.shared)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout
        }
        _ = try await git(["init", "-b", "main"])
        _ = try await git(["config", "user.name", "Overview Test"])
        _ = try await git(["config", "user.email", "overview@example.invalid"])
        _ = try await git(["config", "commit.gpgsign", "false"])
        let file = root.appendingPathComponent("中文 with spaces.txt")
        try Data("HEAD baseline\n".utf8).write(to: file)
        _ = try await git(["add", "--", file.lastPathComponent])
        _ = try await git(["commit", "-m", "baseline"])
        try Data("index baseline\n".utf8).write(to: file)
        _ = try await git(["add", "--", file.lastPathComponent])
        try Data("working buffer\n".utf8).write(to: file)
        let value = await DiffTab.sourceIndexBaseline(filePath: file.path, backend: LocalWorkspaceBackend.shared, reusingOID: nil)
        guard case let .content(oid, text, _) = value else { return XCTFail("Tracked index source must load") }
        XCTAssertEqual(text, "index baseline\n")
        let same = await DiffTab.sourceIndexBaseline(filePath: file.path, backend: LocalWorkspaceBackend.shared, reusingOID: oid)
        guard case .unchanged = same else { return XCTFail("Same immutable index OID must be reused") }
        let untracked = root.appendingPathComponent("new.txt")
        try Data("new\n".utf8).write(to: untracked)
        guard case .unavailable = await DiffTab.sourceIndexBaseline(
            filePath: untracked.path, backend: LocalWorkspaceBackend.shared, reusingOID: nil
        ) else { return XCTFail("Untracked files have no Git baseline") }
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        _ = try await git(["add", "--", link.lastPathComponent])
        guard case .unavailable = await DiffTab.sourceIndexBaseline(
            filePath: link.path, backend: LocalWorkspaceBackend.shared, reusingOID: nil
        ) else { return XCTFail("Symlink target text must never be compared to link Git bytes") }
        _ = try await git(["rm", "--cached", "-f", "--", file.lastPathComponent])
        guard case .unavailable = await DiffTab.sourceIndexBaseline(
            filePath: file.path, backend: LocalWorkspaceBackend.shared, reusingOID: nil
        ) else { return XCTFail("Removed index entry must clear old annotations") }
        let headOID = try await git(["rev-parse", "HEAD:" + file.lastPathComponent])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let conflict = "100644 \(headOID) 1\t\(file.lastPathComponent)\n"
            + "100644 \(oid) 2\t\(file.lastPathComponent)\n"
            + "100644 \(headOID) 3\t\(file.lastPathComponent)\n"
        let conflicted = await GitCommandExecution.runData(
            ["update-index", "--index-info"], in: root.path, timeout: 15, stdin: Data(conflict.utf8),
            backend: LocalWorkspaceBackend.shared)
        XCTAssertEqual(conflicted.status, 0, conflicted.stderr)
        guard case .unavailable = await DiffTab.sourceIndexBaseline(
            filePath: file.path, backend: LocalWorkspaceBackend.shared, reusingOID: nil
        ) else { return XCTFail("A genuine conflict has no unambiguous index baseline") }
    }
}

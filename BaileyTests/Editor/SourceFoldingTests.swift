import AppKit
import XCTest
import TreeSitterClient
@testable import Bailey

@MainActor
final class SourceFoldingTests: XCTestCase {
    func testIndentationProviderPreservesHeaderClosingLineAndSourceCoordinates() {
        let text = "{\r\n  \"nested\": {\r\n    \"value\": 1\r\n  },\r\n  \"list\": [\r\n    1,\r\n    2\r\n  ]\r\n}\r\n"
        let regions = SourceFolding.regions(in: text)
        let lines = NativeTextLineIndex(text as NSString)
        XCTAssertEqual(regions.map { lines.row(at: $0.header) }, [0, 1, 4])
        XCTAssertEqual(regions.map { lines.row(at: $0.hidden.upperBound - 1) }, [7, 2, 6])
        let source = text as NSString
        XCTAssertEqual(source.substring(with: NSRange(regions[1].hidden)), "    \"value\": 1\r\n")
        XCTAssertEqual(SourceFolding.regions(in: "{\"x\":1}").count, 0)
        XCTAssertEqual(SourceFolding.regions(in: "😀\n  child\nend").count, 1)
    }

    func testNativeFoldSkipsLayoutWithoutChangingTextOrUndoAndRevealsFindTarget() async throws {
        let original = "root\n" + (0..<30).map { "  value \($0)\n" }.joined() + "end\n"
        let buffer = NSTextStorage(string: original)
        let content = SourceContentStorage()
        content.install(buffer, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        scroll.documentView = editor
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.contentView = nil; window.close(); editor.retireNativeDocument() }
        editor.updateSyntaxHighlighting(for: "plain.txt")
        let folding = try XCTUnwrap(editor.sourceFolding)
        let deadline = ContinuousClock.now + .seconds(5)
        while folding.regions.isEmpty && ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertFalse(folding.regions.isEmpty)
        editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
        editor.layoutSubtreeIfNeeded()
        let last = (original as NSString).range(of: "end").location
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: last))
        let before = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: location)).layoutFragmentFrame.minY
        XCTAssertTrue(folding.toggle(header: 0))
        editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
        editor.layoutSubtreeIfNeeded()
        let after = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: location)).layoutFragmentFrame.minY
        XCTAssertLessThan(after, before / 2)
        XCTAssertEqual(Data(buffer.string.utf8), Data(original.utf8))
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
        XCTAssertEqual(editor.totalVisibleSourceRows, 3)
        XCTAssertEqual(editor.sourceDisplayRow(forUTF16: last), 1)
        editor.scrollRangeToVisible(NSRange(location: 10, length: 3))
        XCTAssertTrue(content.hiddenRanges.isEmpty)
        XCTAssertEqual(Data(buffer.string.utf8), Data(original.utf8))
    }
    func testSupersededNativeFoldUsesOneCurrentTextAndCoordinateSnapshot() async throws {
        let storage = NSTextStorage(string: "root\r\n  stale\r\nend\r\n")
        let content = SourceContentStorage()
        content.install(storage, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        editor.updateSyntaxHighlighting(for: "plain.txt")
        let folding = try XCTUnwrap(editor.sourceFolding)
        let latest = "🌱\r\nroot\r\n \tchild\r\nend\r\n"
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: latest)
        let text = latest as NSString
        let header = text.range(of: "root").location
        let child = text.range(of: " \tchild").location
        let end = text.range(of: "end").location
        let expected = [SourceFoldRegion(header: header, hidden: child..<end)]
        await waitUntil { folding.regions == expected }
        XCTAssertEqual(folding.regions, expected)
        XCTAssertEqual(Data(storage.string.utf8), Data(latest.utf8))
    }

    func testChangingProviderCannotPublishOldFoldsWhileCoordinatesArePending() async throws {
        let source = "{\r\n  \"open\": 1\r\n"
        let content = SourceContentStorage()
        content.install(NSTextStorage(string: source), paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        editor.updateSyntaxHighlighting(for: "plain.txt")
        let folding = try XCTUnwrap(editor.sourceFolding)
        XCTAssertTrue(folding.regions.isEmpty)

        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var preparation = SyntaxSourcePreparation(language: .bundled(.json), text: source)
        preparation.coordinates = .pending(Task {
            for await _ in gate.stream { return NativeTextLineIndex(gitLF: source) }
            return nil
        })
        editor.updateSyntaxHighlighting(for: "pending.json", preparation: preparation)
        // The plain provider can finish immediately but the JSON provider is
        // still waiting for its coordinates. No old plan may fill this gap.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(editor.syntaxCoordinator)
        XCTAssertTrue(folding.regions.isEmpty)
        gate.continuation.yield(())
        await waitUntil { editor.syntaxCoordinator != nil }
        XCTAssertTrue(folding.regions.isEmpty)
    }

    func testAcceptedJSONSyntaxIgnoresStringBracesAndKeepsClosingDelimitersVisible() async throws {
        let source = "{\n\"text\": \"[not a fold] \\\" }\",\n\"values\": [\n1,\n{\n\"name\": \"中👋\"\n}\n]\n}\n"
        let parser = SyntaxSourcePreparation(language: .bundled(.json), text: source).root
        defer { parser.retire() }
        let snapshot = try await parser.syntaxSnapshot()
        let regions = SourceFolding.regions(in: source, tree: snapshot.tree, language: .bundled(.json))
        let lines = NativeTextLineIndex(source as NSString)
        XCTAssertEqual(regions.map { lines.row(at: $0.header) }, [0, 2, 4])
        XCTAssertEqual(regions.map { lines.row(at: $0.hidden.upperBound - 1) }, [7, 6, 5])
        let crlf = source.replacingOccurrences(of: "\n", with: "\r\n")
        let crlfParser = SyntaxSourcePreparation(language: .bundled(.json), text: crlf).root
        defer { crlfParser.retire() }
        let crlfTree = try await crlfParser.syntaxSnapshot()
        let crlfLines = NativeTextLineIndex(crlf as NSString)
        let crlfRegions = SourceFolding.regions(in: crlf, tree: crlfTree.tree, language: .bundled(.json))
        XCTAssertEqual(crlfRegions.map { crlfLines.row(at: $0.header) }, [0, 2, 4])
        XCTAssertEqual(crlfRegions.map { crlfLines.row(at: $0.hidden.upperBound - 1) }, [7, 6, 5])
        let malformed = "{\n  \"open\": 1\n"
        XCTAssertEqual(SourceFolding.regions(in: malformed, language: .bundled(.json)).count, 1,
                       "Without a syntax snapshot, retain the indentation fallback")
        let incomplete = SyntaxSourcePreparation(language: .bundled(.json), text: malformed).root
        defer { incomplete.retire() }
        let incompleteTree = try await incomplete.syntaxSnapshot()
        XCTAssertTrue(SourceFolding.regions(in: malformed, tree: incompleteTree.tree,
                                            language: .bundled(.json)).isEmpty)
    }

    func testStructuralTraversalKeepsLateFoldAfterManySingleLineSiblings() async throws {
        let flatItems = (0..<1_024).map { "  \"item\($0)\": \($0)" }
        let parts = ["{"] + flatItems.map { $0 + "," } + [
            "  \"tail\": [",
            "    \"🌱\",",
            "    2",
            "  ]",
            "}"
        ]
        for newline in ["\n", "\r\n", "\r"] {
            let source = parts.joined(separator: newline) + newline
            let nativeText = source as NSString
            let lines = NativeTextLineIndex(nativeText)
            let prepare = SyntaxSourcePreparation(language: .bundled(.json), text: source)
            let parser = prepare.root
            defer { parser.retire() }
            let snapshot = try await parser.syntaxSnapshot()
            let regions = SourceFolding.regions(in: source, tree: snapshot.tree, language: .bundled(.json))
            let tail = flatItems.count + 1
            XCTAssertEqual(regions.map { lines.row(at: $0.header) }, [0, tail])
            let collapsedTail = try XCTUnwrap(regions.last)
            let expected = "    \"🌱\"," + newline + "    2" + newline
            XCTAssertEqual(nativeText.substring(with: NSRange(collapsedTail.hidden)), expected)
            XCTAssertEqual(lines.row(at: collapsedTail.hidden.upperBound), tail + 3)
        }
    }

    func testStructuralAndIndentationProvidersCoverSwiftPythonMarkdownAndPlainText() async throws {
        for (language, source) in [
            (SyntaxLanguage.bundled(.swift), "func first() {\nlet a = 1\nlet b = 2\n}\n"),
            (.bundled(.html), "<main>\n<p>first</p>\n<p>second</p>\n</main>\n"),
            (.bundled(.markdown), "# Title\nbody\nmore\n## Child\nchild body\n")
        ] {
            let parser = SyntaxSourcePreparation(language: language, text: source).root
            let snapshot = try await parser.syntaxSnapshot()
            let regions = SourceFolding.regions(in: source, tree: snapshot.tree, language: language)
            parser.retire()
            XCTAssertFalse(regions.isEmpty, "\(language)")
        }
        let python = "def outer():\n\tif True:\n\t\tprint('中')\n\nnext_call()\n"
        let regions = SourceFolding.regions(in: python, offSide: true)
        let lines = NativeTextLineIndex(python as NSString)
        XCTAssertEqual(regions.map { lines.row(at: $0.header) }, [0, 1])
        XCTAssertEqual(regions.map { lines.row(at: $0.hidden.upperBound - 1) }, [2, 2])
        for ending in ["\n", "\r\n", "\r", "\u{2029}"] {
            let text = ["header", "  nested", "    content", "tail"].joined(separator: ending)
            let ranges = SourceFolding.regions(in: text)
            let lines = NativeTextLineIndex(text as NSString)
            XCTAssertEqual(ranges.map { lines.row(at: $0.header) }, [0, 1], "\(ending.debugDescription)")
            XCTAssertTrue(ranges.allSatisfy { NSMaxRange(NSRange($0.hidden)) <= (text as NSString).length })
        }
    }

    func testStructuralAndIndentationRangesCannotCrossEachOther() async throws {
        let source = "root\n  func first() {\n    let x = 1\nx\nx\n}\ntail\n"
        let parser = SyntaxSourcePreparation(language: .bundled(.swift), text: source).root
        defer { parser.retire() }
        let snapshot = try await parser.syntaxSnapshot()
        let regions = SourceFolding.regions(in: source, tree: snapshot.tree, language: .bundled(.swift))
        XCTAssertTrue(regions.contains { $0.header == 0 })
        for (position, outer) in regions.enumerated() {
            for inner in regions.dropFirst(position + 1) where inner.header < outer.hidden.upperBound {
                XCTAssertLessThanOrEqual(inner.hidden.upperBound, outer.hidden.upperBound,
                    "Like VS Code sanitization, folded ranges must nest or remain disjoint")
            }
        }
    }

    func testRejectsFoldsThatWouldHideOnlyPartOfANativeParagraph() throws {
        for separator in ["\u{85}", "\u{2028}"] {
            for source in ["root\(separator)  child\ntail", "root\n  child\(separator)tail"] {
                let storage = NSTextStorage(string: source)
                let content = SourceContentStorage()
                content.install(storage, paragraphs: [])
                let editor = NativeCodeTextView(contentStorage: content)
                defer { editor.retireNativeDocument() }
                XCTAssertTrue(SourceFolding.regions(in: source).isEmpty)
                editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
                let tail = (source as NSString).range(of: "tail")
                let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: tail.location))
                XCTAssertNotNil(editor.nativeLayoutManager.textLayoutFragment(for: location))
                XCTAssertEqual(Data(editor.string.utf8), Data(source.utf8))
            }
        }
    }

    func testNativeNestedStateRecursiveSurroundingAndEditingUseOnlySourceBytes() async throws {
        let original = "outer\n  inner\n    value\n  sibling\n    another\ntail\n"
        let buffer = NSTextStorage(string: original)
        let content = SourceContentStorage()
        content.install(buffer, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        editor.updateSyntaxHighlighting(for: "plain.txt")
        let folding = try XCTUnwrap(editor.sourceFolding)
        await waitUntil { folding.regions.count == 3 }
        let inner = (original as NSString).range(of: "  inner").location
        let sibling = (original as NSString).range(of: "  sibling").location
        XCTAssertTrue(folding.toggle(header: inner))
        XCTAssertTrue(folding.toggle(header: 0))
        XCTAssertTrue(folding.toggle(header: 0))
        XCTAssertTrue(folding.isCollapsed(inner), "Unfolding an ancestor retains the nested choice")
        XCTAssertTrue(folding.toggle(header: inner))
        XCTAssertTrue(folding.toggle(header: 0, recursive: true))
        XCTAssertFalse(folding.isCollapsed(0), "VS Code recursively folds children before the parent")
        XCTAssertEqual(folding.regions.map(\.header).filter { folding.isCollapsed($0) }, [inner, sibling])
        XCTAssertTrue(folding.toggle(header: inner, surrounding: true))
        XCTAssertFalse(folding.isCollapsed(sibling))
        XCTAssertTrue(folding.isCollapsed(inner))
        editor.setSelectedRange(NSRange(location: (original as NSString).range(of: "value").location, length: 0))
        XCTAssertFalse(folding.isCollapsed(inner), "A source-coordinate selection reveals its ancestors")
        XCTAssertTrue(folding.toggle(header: 0))
        editor.selectAll(nil)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: buffer.length))
        XCTAssertEqual(Data(buffer.string.utf8), Data(original.utf8))
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
        XCTAssertTrue(folding.toggle(header: 0))
        editor.insertText("new\n", replacementRange: NSRange(location: 0, length: 0))
        editor.undoManager?.undo()
        XCTAssertEqual(Data(buffer.string.utf8), Data(original.utf8))
    }

    func testLargeIndentedAndMinifiedContentProduceBoundedLayoutWithoutChangingDocument() async throws {
        let minified = "{\"v\":\"" + String(repeating: "x", count: 1_000_000) + "\"}"
        XCTAssertTrue(SourceFolding.regions(in: minified).isEmpty)
        let source = "root\n" + String(repeating: "  value\n", count: 100_000) + "tail\n"
        let regions = SourceFolding.regions(in: source)
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].hidden.upperBound, (source as NSString).range(of: "tail").location)
        let cancelled = Task.detached { SourceFolding.regions(in: source) }
        cancelled.cancel()
        let result = await cancelled.value
        XCTAssertTrue(result.isEmpty)
    }

    func testNativeFoldingGeometryNavigationAndWidthAcrossFontAndWrapSettings() async throws {
        let original = "root\n  " + String(repeating: "word ", count: 80) + "\n  second\nend\n"
        for size in [CGFloat(9), 24] {
            for wrap in [false, true] {
                let buffer = NSTextStorage(string: original)
                let content = SourceContentStorage()
                content.install(buffer, paragraphs: [])
                let editor = NativeCodeTextView(contentStorage: content)
                editor.font = .monospacedSystemFont(ofSize: size, weight: .regular)
                editor.appearance = NSAppearance(named: wrap ? .darkAqua : .aqua)
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 250))
                scroll.documentView = editor
                let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 400, height: 250),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = scroll
                defer { window.contentView = nil; window.close(); editor.retireNativeDocument() }
                editor.updateSyntaxHighlighting(for: "plain.txt")
                let folding = try XCTUnwrap(editor.sourceFolding)
                await waitUntil { folding.regions.count == 1 }
                editor.configureWrapping(wrap, viewportWidth: 400)
                editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
                let wide = editor.frame.width
                XCTAssertTrue(folding.toggle(header: 0))
                editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
                editor.layoutSubtreeIfNeeded()
                XCTAssertEqual(editor.frame.width, 400, accuracy: 1)
                if !wrap { XCTAssertGreaterThan(wide, editor.frame.width) }
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                editor.moveDown(nil)
                XCTAssertTrue(folding.isCollapsed(0), "Down skips hidden rows like the native layout")
                XCTAssertEqual(editor.lineNumber(atUTF16Offset: editor.selectedRange().location), 4)
                XCTAssertEqual(Data(buffer.string.utf8), Data(original.utf8))
                XCTAssertFalse(editor.undoManager?.canUndo ?? true)
            }
        }
    }


    func testLargeMountedDocumentRelocatesCandidateWithoutRebuildingItDuringInput() async throws {
        let original = (0..<12_000).map { "row \($0)\n  detail\n" }.joined()
        let storage = NSTextStorage(string: original)
        let content = SourceContentStorage()
        content.install(storage, paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        editor.updateSyntaxHighlighting(for: "plain.txt")
        let folding = try XCTUnwrap(editor.sourceFolding)
        await waitUntil { folding.regions.count == 12_000 }
        let oldHeader = try XCTUnwrap(folding.regions.last?.header)
        let prefix = "# inserted\n"
        editor.insertText(prefix, replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(folding.regions.last?.header, oldHeader,
                       "The accepted full catalog must not be copied and rewritten on the input stack")
        let shifted = oldHeader + prefix.utf16.count
        XCTAssertEqual(folding.region(atHeader: shifted)?.header, shifted)
        XCTAssertTrue(folding.toggle(header: shifted))
        XCTAssertTrue(folding.isCollapsed(shifted))
        XCTAssertEqual(content.hiddenRanges.count, 1)
        await waitUntil { folding.regions.last?.header == shifted }
        XCTAssertTrue(folding.isCollapsed(shifted), "A coherent reparse preserves the edited anchor")
        XCTAssertEqual(content.hiddenRanges.count, 1)
        XCTAssertEqual(editor.string, prefix + original)
    }

    func testDeliberateFoldRelocatesBothSelectionEndpointsBeforeCRLF() async throws {
        let original = "header\r\n  body text\r\nnext\r\n"
        let content = SourceContentStorage()
        content.install(NSTextStorage(string: original), paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        defer { editor.retireNativeDocument() }
        editor.updateSyntaxHighlighting(for: "plain.txt")
        let folding = try XCTUnwrap(editor.sourceFolding)
        await waitUntil { folding.regions.count == 1 }
        let body = (original as NSString).range(of: "body").location
        editor.setSelectedRange(NSRange(location: 1, length: body + 2 - 1))
        XCTAssertTrue(folding.toggle(header: 0))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 5))
        XCTAssertEqual((original as NSString).character(at: NSMaxRange(editor.selectedRange())), 13)
        XCTAssertFalse(content.hiddenRanges.isEmpty)
        editor.setSelectedRange(NSRange(location: body, length: 0))
        XCTAssertTrue(content.hiddenRanges.isEmpty)
        XCTAssertEqual(editor.selectedRange().location, body)
        XCTAssertEqual(editor.string, original)
    }

    func testRenamingProviderAndHidingEditorRefreshesOnlyWhenMounted() async throws {
        let original = "{\n\"value\": {\n\"x\": 2\n}\n}\n"
        let content = SourceContentStorage()
        content.install(NSTextStorage(string: original), paragraphs: [])
        let editor = NativeCodeTextView(contentStorage: content)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 420, height: 240))
        scroll.documentView = editor
        let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { editor.retireNativeDocument(); window.contentView = nil; window.close() }
        editor.updateSyntaxHighlighting(for: "structured.json")
        let folding = try XCTUnwrap(editor.sourceFolding)
        await waitUntil { folding.regions.count == 2 }
        XCTAssertTrue(folding.toggle(header: 0))
        editor.updateSyntaxHighlighting(for: "structured.txt")
        await waitUntil { content.hiddenRanges.isEmpty }
        XCTAssertTrue(folding.regions.isEmpty)
        editor.isHidden = true
        editor.updateSyntaxHighlighting(for: "structured.json")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(folding.regions.isEmpty, "A hidden editor must not publish folding work")
        editor.isHidden = false
        await waitUntil { folding.regions.count == 2 }
        XCTAssertEqual(editor.string, original)
    }

    func testFoldMarkerPointerUsesOnlyItsCurrentHitRectAndPreservesTextInput() async throws {
        let previousCursor = NSCursor.current
        defer { previousCursor.set() }
        let original = "root\n  body\nend\n"
        for size: CGFloat in [9, 24] {
            for wrap in [false, true] {
                let content = SourceContentStorage()
                content.install(NSTextStorage(string: original), paragraphs: [])
                let editor = FocusReportingTextView(contentStorage: content)
                editor.font = .monospacedSystemFont(ofSize: size, weight: .regular)
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 220))
                scroll.documentView = editor
                let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 420, height: 220),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = scroll
                defer { editor.retireNativeDocument(); window.contentView = nil; window.close() }
                editor.updateSyntaxHighlighting(for: "plain.txt")
                let folding = try XCTUnwrap(editor.sourceFolding)
                await waitUntil { folding.regions.count == 1 }
                editor.configureWrapping(wrap, viewportWidth: 420)
                XCTAssertTrue(folding.toggle(header: 0))
                editor.nativeLayoutManager.ensureLayout(for: content.documentRange)
                editor.layoutSubtreeIfNeeded()
                editor.nativeLayoutManager.textViewportLayoutController.layoutViewport()
                let bitmap = try XCTUnwrap(editor.bitmapImageRepForCachingDisplay(in: editor.visibleRect))
                editor.cacheDisplay(in: editor.visibleRect, to: bitmap)
                let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(
                    for: content.documentRange.location))
                let line = try XCTUnwrap(fragment.textLineFragments.last { $0.characterRange.length > 0 })
                let rect = line.typographicBounds.offsetBy(
                    dx: fragment.layoutFragmentFrame.minX + editor.textContainerOrigin.x,
                    dy: fragment.layoutFragmentFrame.minY + editor.textContainerOrigin.y)
                let marker = CGPoint(x: rect.maxX + 13, y: rect.midY)
                let text = CGPoint(x: rect.minX + 1, y: rect.midY)
                func event(at point: CGPoint, type: NSEvent.EventType = .mouseMoved,
                           flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: type,
                        location: editor.convert(point, to: nil), modifierFlags: flags, timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                for flags: NSEvent.ModifierFlags in [[], .command, .option, .shift] {
                    NSCursor.iBeam.set()
                    editor.cursorUpdate(with: try event(at: marker, flags: flags))
                    XCTAssertEqual(NSCursor.current, .pointingHand)
                    NSCursor.iBeam.set()
                    editor.mouseMoved(with: try event(at: marker, flags: flags))
                    XCTAssertEqual(NSCursor.current, .pointingHand)
                }
                XCTAssertNil(folding.markerCursor(at: text))
                XCTAssertNil(folding.markerCursor(at: CGPoint(x: rect.maxX + 24, y: rect.midY)))
                let selection = editor.selectedRange()
                editor.mouseDown(with: try event(at: marker, type: .leftMouseDown))
                XCTAssertFalse(folding.hasCollapsed)
                XCTAssertTrue(content.hiddenRanges.isEmpty)
                XCTAssertNil(folding.markerCursor(at: marker), "Unfolding invalidates the old hit before redraw")
                XCTAssertEqual(editor.selectedRange(), selection)
                XCTAssertEqual(editor.string, original)
                XCTAssertFalse(editor.undoManager?.canUndo ?? true)
                editor.setSelectedRange(NSRange(location: original.utf16.count, length: 0))
                editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                                     replacementRange: NSRange(location: NSNotFound, length: 0))
                XCTAssertTrue(editor.hasMarkedText())
                editor.insertText("拼音", replacementRange: editor.markedRange())
                XCTAssertEqual(editor.string, original + "拼音")
            }
        }
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(condition())
    }

}

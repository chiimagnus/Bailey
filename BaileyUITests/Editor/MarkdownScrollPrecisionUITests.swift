import AppKit
import XCTest

@MainActor
final class MarkdownScrollPrecisionUITests: XCTestCase {
    func testSourceCommandClickOpensInlineLinkAndExactDestinationCaret() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "[Open guide](Guide.md:2:3)\n"
        let guide = "first\n🧪second\nlast\n"
        let index = try fixture.file("SourceNavigation.md", text: source)
        let destination = try fixture.file("Guide.md", text: guide)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, source)
        editor.click()
        app.typeKey(.upArrow, modifierFlags: .command)
        let start = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: 20, dy: 7))
        let end = start.withOffset(CGVector(dx: 32, dy: 0))
        start.click()
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(destination, in: window).exists)
        XCUIElement.perform(withKeyModifiers: .command) {
            start.click(forDuration: 0.1, thenDragTo: end)
        }
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(destination, in: window).exists,
                       "Command-drag must remain an editing gesture")
        XCUIElement.perform(withKeyModifiers: .command) { start.click() }
        guard WorkspaceUITestSupport.fileTab(destination, in: window).waitForExistence(timeout: 10) else {
            return XCTFail("Command-click on a standard Markdown link must open its actual target")
        }
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == guide
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 10), .completed)
        app.typeKey("X", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "first\n🧪Xsecond\nlast\n",
                       "Native destination focus and UTF-16 line/column position must both be correct")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, guide)
        XCTAssertEqual(try Data(contentsOf: index), Data(source.utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data(guide.utf8))
    }

    func testSourceCommandClickOpensBareFilePath() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "Guide.txt:2:3\n"
        let guide = "first\n🧪second\nlast\n"
        let index = try fixture.file("BareNavigation.md", text: source)
        let destination = try fixture.file("Guide.txt", text: guide)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let point = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: 20, dy: 7))
        XCUIElement.perform(withKeyModifiers: .command) { point.click() }
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(destination, in: window).waitForExistence(timeout: 10))
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == guide
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 10), .completed)
        app.typeKey("X", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "first\n🧪Xsecond\nlast\n")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, guide)
        XCTAssertEqual(try Data(contentsOf: index), Data(source.utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data(guide.utf8))
    }

    func testSourceCommandHoverOnlyOffersLinksAndExistingBarePaths() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "[Open guide](Guide.md)     Missing.txt     Guide.md\n"
        let index = try fixture.file("Hover.md", text: source)
        let destination = try fixture.file("Guide.md", text: "# Guide\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.font-size = 13\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey(.upArrow, modifierFlags: .command)
        let origin = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        let link = origin.withOffset(CGVector(dx: 20, dy: 7))
        let missing = origin.withOffset(CGVector(dx: 260, dy: 7))
        let existing = origin.withOffset(CGVector(dx: 370, dy: 7))
        let hand = NSCursor.pointingHand
        func waitForHand(_ expected: Bool) {
            let condition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let cursor = NSCursor.currentSystem else { return false }
                let isHand = cursor.hotSpot == hand.hotSpot
                    && cursor.image.tiffRepresentation == hand.image.tiffRepresentation
                return isHand == expected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 5), .completed)
        }
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        link.hover()
        waitForHand(false)
        XCTAssertFalse(status.exists)
        XCUIElement.perform(withKeyModifiers: .command) {
            link.hover()
            waitForHand(true)
            XCTAssertTrue(status.waitForExistence(timeout: 5))
            XCTAssertEqual(status.value as? String ?? status.label, "Guide.md")
            missing.hover()
            waitForHand(false)
            XCTAssertTrue(status.waitForNonExistence(timeout: 5))
            missing.click()
            XCTAssertFalse(WorkspaceUITestSupport.fileTab(destination, in: window).exists)
            XCTAssertEqual(editor.value as? String, source)
            existing.hover()
            waitForHand(true)
            XCTAssertTrue(status.waitForExistence(timeout: 5))
            XCTAssertEqual(status.value as? String ?? status.label, "Guide.md")
        }
        waitForHand(false)
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: index), Data(source.utf8))
    }

    func testSourceCommandClickNestedLinkUsesInnerTargetAfterOuterHover() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "[![inner](Inner.md)](Outer.md)\n"
        let index = try fixture.file("Nested.md", text: source)
        let inner = try fixture.file("Inner.md", text: "# Inner\n")
        let outer = try fixture.file("Outer.md", text: "# Outer\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, source)
        editor.click()
        app.typeKey(.upArrow, modifierFlags: .command)
        let origin = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        let outside = origin.withOffset(CGVector(dx: 192, dy: 7))
        let inside = origin.withOffset(CGVector(dx: 64, dy: 7))
        XCUIElement.perform(withKeyModifiers: .command) {
            outside.hover()
            let hand = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                NSCursor.currentSystem?.hotSpot == NSCursor.pointingHand.hotSpot
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [hand], timeout: 5), .completed)
            inside.hover()
            inside.click()
        }
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(inner, in: window).waitForExistence(timeout: 10))
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(outer, in: window).exists)
        XCTAssertEqual(try Data(contentsOf: index), Data(source.utf8))
    }

    func testReaderLinkTransfersToNativeTextAtExactLocation() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "[Open exact location](Guide.txt:2:3)\n"
        let guide = "first\n🧪second\nlast\n"
        let index = try fixture.file("workspace/ReaderNavigation.md", text: source)
        let destination = try fixture.file("workspace/Guide.txt", text: guide)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.wrap-mode = \"all\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
            project: index.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(index, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let link = preview.links["Open exact location"]
        XCTAssertTrue(link.waitForExistence(timeout: 15))
        link.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(destination, in: window).waitForExistence(timeout: 10))
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == guide
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 10), .completed)
        app.typeKey("X", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "first\n🧪Xsecond\nlast\n")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, guide)
        XCTAssertEqual(try Data(contentsOf: index), Data(source.utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data(guide.utf8))
    }

    func testSourceCommandClickSameDocumentAnchorKeepsNativeEditor() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "[Jump](#target-heading)\n\n# Intro\n\n"
            + String(repeating: "Body with text.\n", count: 80)
            + "\n## Target heading\n"
        let file = try fixture.file("SourceAnchor.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey(.upArrow, modifierFlags: .command)
        let point = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: 20, dy: 7))
        XCUIElement.perform(withKeyModifiers: .command) { point.click() }
        let scroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        let reached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            scroll.scrollBars.allElementsBoundByIndex.contains { bar in
                bar.frame.height > bar.frame.width
                    && (Double(String(describing: bar.value ?? "")) ?? 0) > 0.5
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reached], timeout: 10), .completed)
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.markdown.preview", in: app).exists)
        app.typeKey("X", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, source.replacingOccurrences(of: "## Target heading", with: "X## Target heading"))
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testScrolledReaderDragShiftSelectionAndDoubleClickUseVisibleGlyphs() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let body = (0..<45).map { index in
            "## Reader heading \(index)\r\n\r\nText for navigation, 中文 and 🧪.\r\n"
        }.joined(separator: "\r\n")
        let source = "[Jump to reader test](#reader-heading-30)\r\n\r\n" + body
        let file = try fixture.file("ScrolledGlyphs.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let jump = preview.links["Jump to reader test"]
        XCTAssertTrue(jump.waitForExistence(timeout: 15))
        jump.click()
        let title = "Reader heading 30"
        let heading = preview.staticTexts["bailey.markdown.heading.reader-heading-30"]
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            heading.exists && preview.frame.contains(heading.frame)
        }, object: nil)
        guard XCTWaiter.wait(for: [shown], timeout: 10) == .completed else {
            return XCTFail("The internal link must scroll the heading fully into the actual viewport")
        }
        XCTAssertTrue(!jump.exists || jump.frame.intersection(preview.frame).height < 1)
        let start = heading.coordinate(withNormalizedOffset: CGVector(dx: 0.008, dy: 0.5))
        let end = heading.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.5))
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString("Untouched clipboard", forType: .string))
        start.click(forDuration: 0.15, thenDragTo: end)
        app.typeKey("c", modifierFlags: .command)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), title,
                       "Dragging must select the visible heading, not an off-screen range")
        start.click()
        XCUIElement.perform(withKeyModifiers: .shift) { end.click() }
        app.typeKey("c", modifierFlags: .command)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), title,
                       "Shift selection must use the same scrolled coordinates")
        start.doubleClick()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 10))
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        app.typeKey("x", modifierFlags: [])
        let headingRange = try XCTUnwrap(source.range(of: "## " + title + "\r\n"))
        XCTAssertTrue(editor.value as? String == source.replacingCharacters(in: headingRange,
                                                                              with: "## x" + title + "\r\n"))
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testBidirectionalScrollingWithinOneMarkdownParagraphTracksActualSourceLines() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = (0..<180).map { index in
            "Sequence line \(index) with selectable words, 中文 and emoji 🛰️ in one paragraph."
        }.joined(separator: "\n")
        let file = try fixture.file("SingleParagraphScroll.md", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        app.activate()
        row.doubleClick()

        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }

        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let paragraph = preview.staticTexts.matching(
            NSPredicate(format: "value BEGINSWITH %@", "Sequence line 0")
        ).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 10), preview.debugDescription)
        let sourceScroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        let sourceBar = sourceScroll.scrollBars.element(boundBy: 1)
        XCTAssertTrue(sourceBar.waitForExistence(timeout: 10))
        func sourcePosition() -> Double {
            Double(String(describing: sourceBar.value ?? "")) ?? -1
        }

        let originalSourcePosition = sourcePosition()
        let originalReaderY = paragraph.frame.minY
        for _ in 0..<6 { preview.swipeUp() }

        let readerDrivesSource = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            sourcePosition() > originalSourcePosition + 0.08
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [readerDrivesSource], timeout: 4), .completed,
                       "A reader scroll inside one AST block must advance the actual source scrollbar")
        let readerY = paragraph.frame.minY
        XCTAssertLessThan(readerY, originalReaderY - 30)
        let readerDrivenSourcePosition = sourcePosition()

        for _ in 0..<4 { editor.swipeDown() }
        let sourceReverses = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            sourcePosition() < readerDrivenSourcePosition - 0.08
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [sourceReverses], timeout: 5), .completed,
                       "Source scrolling must reverse from the end without resetting the source")
        let sourceDrivesReader = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            paragraph.frame.minY > readerY + 35
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [sourceDrivesReader], timeout: 5), .completed,
                       "New source lines inside the same AST block must reverse the reader viewport")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source,
                       "Synchronization must not alter the original source bytes")
    }
}

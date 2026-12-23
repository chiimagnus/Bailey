import AppKit
import Foundation
import XCTest

@MainActor
final class FindWidgetUITests: XCTestCase {
    func testFindResizeHandleAndEnabledActionsUseDistinctPointers() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Cursor.swift", text: "let value = 1\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        let toggle = window.buttons["bailey.find.replace-toggle"]
        XCTAssertTrue(query.waitForExistence(timeout: 6))
        XCTAssertTrue(toggle.exists)

        let windowFrame = window.frame
        let startX = toggle.frame.minX
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let grip = origin.withOffset(CGVector(dx: startX - windowFrame.minX + 2,
                                              dy: query.frame.midY - windowFrame.minY))
        func expect(_ cursor: NSCursor, at point: XCUICoordinate) {
            point.hover()
            let pointer = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let actual = NSCursor.currentSystem else { return false }
                return actual.hotSpot == cursor.hotSpot && actual.image.size == cursor.image.size
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [pointer], timeout: 4), .completed,
                           "Expected cursor at \(point), actual hotspot \(String(describing: NSCursor.currentSystem?.hotSpot))")
        }
        expect(.columnResize, at: grip)
        grip.click(forDuration: 0.2, thenDragTo: grip.withOffset(CGVector(dx: -24, dy: 0)))
        XCTAssertLessThan(toggle.frame.minX, startX - 12)

        let center = CGVector(dx: 0.5, dy: 0.5)
        expect(.pointingHand, at: window.buttons["bailey.find.close"].coordinate(withNormalizedOffset: center))
        XCTAssertEqual(query.value as? String, "")
        let next = window.buttons["bailey.find.next"]
        XCTAssertFalse(next.isEnabled)
        next.coordinate(withNormalizedOffset: center).hover()
        XCTAssertNotEqual(NSCursor.currentSystem?.hotSpot, NSCursor.pointingHand.hotSpot)
        XCTAssertEqual(editor.value as? String, "let value = 1\n")
    }

    func testComprehensiveMarkdownFindFollowsDisclosureAndActualLink() throws {
        guard let samplePath = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let samples = URL(fileURLWithPath: samplePath, isDirectory: true)
        let name = "Markdown 综合验收.md"
        for entry in [name, "graphics", "images", "media", "styles", "tables",
                      "HTML 综合验收.html", "路径 #100% 中文"] {
            try FileManager.default.copyItem(at: samples.appending(path: entry),
                                             to: fixture.root.appending(path: entry))
        }
        let file = fixture.root.appending(path: name)
        let target = fixture.root.appending(path: "graphics/复杂科研图.svg")
        let original = try Data(contentsOf: file)
        let originalSVG = try Data(contentsOf: target)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let heading = preview.descendants(matching: .any)
            .matching(identifier: "bailey.markdown.heading.bailey-跨格式预览综合测试").firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        heading.click()
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        let count = window.staticTexts["bailey.find.count"]
        func expect(_ value: String) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (count.value as? String ?? count.label) == value
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, value)
        }
        func search(_ value: String) throws {
            try WorkspaceUITestSupport.selectASCIIInputSource()
            query.click()
            query.typeKey("a", modifierFlags: .command)
            query.typeText(value)
        }
        try search("BaileyPreviewTarget")
        expect("1 of 49")
        window.buttons["bailey.find.previous"].click()
        expect("49 of 49")
        let last = preview.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                  "BaileyPreviewTarget-48", "BaileyPreviewTarget-48")).firstMatch
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.exists && last.frame.intersects(preview.frame)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 15), .completed)
        window.buttons["bailey.find.next"].click()
        expect("1 of 49")
        try search("不消失")
        expect("1 of 1")
        let details = preview.buttons["bailey.markdown.details"].firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        XCTAssertTrue(details.frame.intersects(preview.frame))
        details.click()
        expect("No matches")
        details.click()
        expect("1 of 1")
        query.click()
        query.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        let link = preview.links["复杂 SVG"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(target, in: window).waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try Data(contentsOf: target), originalSVG)
    }

    func testMarkdownFindUsesActualReaderFocusAndNavigatesRenderedMatches() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let filler = (0..<100).map { "Ordinary paragraph \($0)." }.joined(separator: "\n\n")
        let original = "# Before\n\n> needle\n\n" + filler + "\n\n# After\n\n> NEEDLE\n\n[link](hidden-needle-target)"
        let file = try fixture.file("ReadFind.md", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        let first = preview.staticTexts["needle"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.001, dy: 0.5)).click()
        for _ in 0..<4 { app.typeKey(.rightArrow, modifierFlags: .shift) }
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "need", "Find seeds the user's actual visible selection")
        XCTAssertFalse(window.buttons["bailey.find.replace-toggle"].exists)
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText("needle")
        let count = window.staticTexts["bailey.find.count"]
        func expectCount(_ value: String) {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (count.value as? String ?? count.label) == value
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 10), .completed)
        }
        expectCount("1 of 2")
        app.typeKey("f", modifierFlags: .command)
        XCTAssertEqual(query.value as? String, "needle", "Repeated Find in the query field must not overwrite the query")
        let before = preview.screenshot()
        query.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        expectCount("2 of 2")
        let last = preview.staticTexts["NEEDLE"].firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        XCTAssertTrue(last.frame.intersects(preview.frame))
        window.buttons["bailey.find.next"].click()
        expectCount("1 of 2")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.frame.intersects(preview.frame))
        query.click()
        query.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        expectCount("2 of 2")
        query.typeKey("a", modifierFlags: .command)
        query.typeText("not-present")
        expectCount("No matches")
        query.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !query.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString("Unchanged clipboard sentinel", forType: .string))
        app.typeKey("c", modifierFlags: .command)
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            NSPasteboard.general.string(forType: .string) == "need"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 5), .completed,
                       "Closing Find restores the reader and its original selection, not a search hit")
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        let attachment = XCTAttachment(screenshot: before)
        attachment.name = "MarkdownFindFirstVisibleMatch"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testSideBySideReaderFindTracksSourceTypingAndUndoWithoutTakingFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        // Source Find would count the link destination too: 3→4→3, never the reader's 2→3→2.
        let original = "# First needle\n\n> Second needle\n\n[Guide](hidden-needle.md)\n\n## Tail needl"
        let file = try fixture.file("LiveFind.md", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.matching(NSPredicate(format: "value BEGINSWITH %@", "# First needle")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        WorkspaceUITestSupport.fileTab(file, in: window).rightClick()
        let sideBySide = window.menuItems["Show Side by Side"]
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(sideBySide.waitForExistence(timeout: 5))
            sideBySide.click()
        }
        let reader = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(reader.waitForExistence(timeout: 10))
        // The compact Find layout hides its result count below 326pt of reader width.
        // Make room in this fixture with the same Dock dividers the user can drag.
        if reader.frame.width < 326 {
            func dragDivider(nextTo x: CGFloat, to targetX: CGFloat) throws {
                let divider = try XCTUnwrap(window.otherElements.matching(identifier: "bailey.dock.divider")
                    .allElementsBoundByIndex.min { abs($0.frame.midX - x) < abs($1.frame.midX - x) })
                let frame = divider.frame
                XCTAssertEqual(frame.midX, x, accuracy: 3, "Resize the divider bordering the reader")
                let target = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                    dx: targetX - window.frame.minX, dy: frame.midY - window.frame.minY))
                divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .click(forDuration: 0.1, thenDragTo: target)
            }
            try dragDivider(nextTo: reader.frame.maxX, to: window.frame.maxX - 158)
            try dragDivider(nextTo: reader.frame.minX, to: reader.frame.maxX - 344)
        }
        XCTAssertGreaterThanOrEqual(reader.frame.width, 326, "The real reader must show its Find count")
        func heading(_ slug: String) -> XCUIElement {
            reader.descendants(matching: .any).matching(identifier: "bailey.markdown.heading." + slug).firstMatch
        }
        let first = heading("first-needle")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.click()
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText("needle")
        let count = window.staticTexts["bailey.find.count"]
        func expect(_ total: Int, tail: String, text: String, line: UInt = #line) throws {
            let parsed = heading("tail-" + tail)
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                count.exists && (count.value as? String ?? count.label) == "1 of \(total)"
                    && query.value as? String == "needle" && editor.value as? String == text
                    && parsed.exists && parsed.frame.intersects(reader.frame)
            }, object: nil)
            guard XCTWaiter.wait(for: [ready], timeout: 12) == .completed else {
                let actualCount = count.exists ? (count.value as? String ?? count.label) : "<missing>"
                let actualHeading = parsed.exists ? String(describing: parsed.frame) : "<missing>"
                return XCTFail("Expected reader 1 of \(total), got \(actualCount); query=\(query.value ?? "<missing>"); "
                    + "source=\(editor.value ?? "<missing>"); heading tail-\(tail)=\(actualHeading); viewport=\(reader.frame)",
                    line: line)
            }
            XCTAssertTrue(reader.frame.contains(CGPoint(x: count.frame.midX, y: count.frame.midY)), line: line)
            XCTAssertFalse(window.buttons["bailey.find.replace-toggle"].exists, line: line)
            XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8), line: line)
        }
        try expect(2, tail: "needl", text: original)
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeKey("e", modifierFlags: [])
        try expect(3, tail: "needle", text: original + "e")
        // Read-only AX checks above cannot re-focus the editor to make Undo pass.
        app.typeKey("z", modifierFlags: .command)
        try expect(2, tail: "needl", text: original)
    }

    func testChineseFindOptionsKeepCompactAlignedControlsAndLocalizedActions() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "开发 alpha\n开发 ALPHA\n开发 alphabet\n"
        let file = try fixture.file("Find.txt", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "zh-Hans", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        let documentFrame = editor.frame
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.click()
        query.typeKey("a", modifierFlags: .command)
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.typeText("alpha")
        let count = window.staticTexts["bailey.find.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let toggle = window.buttons["bailey.find.replace-toggle"]
        toggle.click()
        let replacement = window.textFields["bailey.find.replacement"]
        XCTAssertTrue(replacement.waitForExistence(timeout: 5))
        let labels = [
            ("case", "区分大小写"), ("word", "全词匹配"),
            ("regex", "使用正则表达式"), ("preserve-case", "保留大小写")
        ]
        for (id, label) in labels {
            let button = window.buttons["bailey.find." + id]
            XCTAssertTrue(button.exists)
            XCTAssertEqual(button.label, label)
        }
        let close = window.buttons["bailey.find.close"]
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "FindChineseExpanded"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertLessThanOrEqual(close.frame.maxX - toggle.frame.minX, 355,
                                 "The complete find widget must be compact, not the old 419pt layout")
        let firstRow = [toggle, query] + ["case", "word", "regex"].map {
            window.buttons["bailey.find." + $0]
        } + [count] + ["previous", "next", "selection", "close"].map {
            window.buttons["bailey.find." + $0]
        }
        for (left, right) in zip(firstRow, firstRow.dropFirst()) {
            XCTAssertLessThanOrEqual(left.frame.maxX, right.frame.minX + 1,
                                     "\(left.identifier) overlaps \(right.identifier)")
        }
        XCTAssertEqual(query.frame.minX, replacement.frame.minX, accuracy: 1)
        XCTAssertLessThanOrEqual(replacement.frame.minY - query.frame.minY, 26)
        XCTAssertEqual(editor.frame.minY, documentFrame.minY, accuracy: 1)
        XCTAssertEqual(editor.frame.height, documentFrame.height, accuracy: 1)
        let matchCase = window.buttons["bailey.find.case"]
        matchCase.click()
        window.buttons["bailey.find.word"].click()
        let one = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label) == "1 / 1"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [one], timeout: 5), .completed)
        window.buttons["bailey.find.regex"].click()
        query.click()
        query.typeKey("a", modifierFlags: .command)
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.typeText("alpha")
        replacement.click()
        try WorkspaceUITestSupport.selectASCIIInputSource()
        replacement.typeText("beta")
        window.buttons["bailey.find.preserve-case"].click()
        let replaceAll = window.buttons["bailey.find.replace-all"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: replaceAll)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        replaceAll.click()
        let expected = original.replacingOccurrences(of: "alpha", with: "beta", options: .literal,
                                                     range: original.range(of: "alpha"))
        let edited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in editor.value as? String == expected }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [edited], timeout: 5), .completed)
        close.click()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(expected.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
    }

    func testSourceFindUsesOneShortcutAndFloatingWidgetWithoutChangingDocumentGeometry() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "let first = \"alpha\"\nlet second = \"alpha\"\nlet third = \"ALPHA\"\n"
        let file = try fixture.file("Find.swift", text: original)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, original)
        editor.click()
        let frame = editor.frame
        let query = window.textFields["bailey.find.query"]
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: .command)
        for _ in 0..<3 { app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: .shift) }
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "let")
        editor.click()
        app.typeKey(XCUIKeyboardKey.upArrow.rawValue, modifierFlags: .command)
        for _ in 0..<4 { app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: []) }
        for _ in 0..<5 { app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: .shift) }
        app.typeKey("f", modifierFlags: .command)
        XCTAssertEqual(query.value as? String, "first")
        app.typeKey("f", modifierFlags: .command)
        XCTAssertEqual(query.value as? String, "first")
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.typeText("alpha")
        XCTAssertEqual(query.value as? String, "alpha")
        let count = window.staticTexts["bailey.find.count"]
        let matchCase = window.buttons["bailey.find.case"]
        XCTAssertTrue(matchCase.exists)
        matchCase.click()
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        let total = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label).hasSuffix(" of 2")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [total], timeout: 5), .completed)
        let next = window.buttons["bailey.find.next"]
        let previous = window.buttons["bailey.find.previous"]
        XCTAssertTrue(next.isEnabled && previous.isEnabled)
        next.click()
        let afterNext = count.value as? String ?? count.label
        previous.click()
        let beforeKeyboard = count.value as? String ?? count.label
        XCTAssertNotEqual(beforeKeyboard, afterNext)
        query.click()
        query.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        let keyboardNext = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label) != beforeKeyboard
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardNext], timeout: 5), .completed)
        query.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        let keyboardPrevious = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label) == beforeKeyboard
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [keyboardPrevious], timeout: 5), .completed)
        XCTAssertEqual(editor.frame.minY, frame.minY, accuracy: 2)
        XCTAssertEqual(editor.frame.height, frame.height, accuracy: 2)
        XCTAssertGreaterThanOrEqual(query.frame.minX, frame.maxX - 350 - 12)
        XCTAssertLessThan(query.frame.minY - frame.minY, 70)
        let closed = XCTAttachment(screenshot: window.screenshot())
        closed.name = "FindCollapsedNativeSymbols"
        closed.lifetime = .keepAlways
        add(closed)
        // The menu must contain one Find command; no duplicate navigation or replace shortcuts.
        let edit = app.menuBars.menuBarItems["Edit"]
        XCTAssertTrue(edit.exists)
        edit.click()
        XCTAssertTrue(edit.menuItems["Find…"].exists)
        for title in ["Find Next", "Find Previous", "Use Selection for Find", "Find and Replace…"] {
            XCTAssertFalse(edit.menuItems[title].exists)
        }
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(query.exists)
        // Repeated Cmd-F selects the current query without opening another field.
        XCTAssertEqual(window.textFields.matching(identifier: "bailey.find.query").count, 1)
        window.buttons["bailey.find.replace-toggle"].click()
        let replacement = window.textFields["bailey.find.replacement"]
        XCTAssertTrue(replacement.waitForExistence(timeout: 5))
        XCTAssertEqual(query.frame.minX, replacement.frame.minX, accuracy: 2)
        XCTAssertEqual(replacement.frame.minY - query.frame.minY, 25, accuracy: 2)
        XCTAssertTrue(window.buttons["bailey.find.selection"].exists)
        XCTAssertTrue(window.buttons["bailey.find.preserve-case"].exists)
        replacement.click()
        try WorkspaceUITestSupport.selectASCIIInputSource()
        replacement.typeText("beta")
        let replaceAll = window.buttons["bailey.find.replace-all"]
        XCTAssertTrue(replaceAll.isEnabled)
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "FloatingFindReplace"
        attachment.lifetime = .keepAlways
        add(attachment)
        replaceAll.click()
        let changed = original.replacingOccurrences(of: "alpha", with: "beta")
        let edited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in editor.value as? String == changed }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [edited], timeout: 5), .completed)
        window.buttons["bailey.find.close"].click()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(changed.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        app.typeKey("z", modifierFlags: .command)
        let undone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in editor.value as? String == original }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [undone], timeout: 5), .completed)
    }
}

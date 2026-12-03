import AppKit
import Foundation
import XCTest

@MainActor
final class GitDiffHunkUITests: XCTestCase {
    func testLongInsertedLineKeepsTheZedStyleActionsAtTheHunkEdge() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let baseline = "original tail\n"
        let file = try fixture.file("wide.txt", text: baseline)
        try fixture.initializeGit()
        let insertion = String(repeating: "long inserted text ", count: 36) + "\n"
        let source = insertion + baseline + "another insertion\n"
        try Data(source.utf8).write(to: file, options: .atomic)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"light\"\ntheme-light = \"Rose Pine Dawn\"\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root,
            project: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 20))
        change.click()
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, source)
        let frame = editor.frame
        let origin = window.coordinate(withNormalizedOffset: .zero)
        origin.withOffset(CGVector(dx: frame.minX - window.frame.minX + 38,
                                   dy: frame.minY - window.frame.minY + 13)).hover()
        let stage = window.buttons["bailey.diff.hunk.stage"]
        let restore = window.buttons["bailey.diff.hunk.restore"]
        XCTAssertTrue(stage.waitForExistence(timeout: 5), "Long text must not suppress hunk controls")
        XCTAssertTrue(restore.exists)
        XCTAssertEqual(stage.frame.midY, restore.frame.midY, accuracy: 1)
        XCTAssertLessThan(stage.frame.midX, restore.frame.midX)
        let hand = NSCursor.pointingHand
        func isHand() -> Bool {
            guard let cursor = NSCursor.currentSystem else { return false }
            return cursor.hotSpot == hand.hotSpot
                && cursor.image.size == hand.image.size
        }
        func expectHand(_ expected: Bool, at target: XCUICoordinate) {
            target.hover()
            let pointer = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in isHand() == expected }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [pointer], timeout: 3), .completed,
                           "Expected hand: \(expected), at \(target), actual cursor origin: \(String(describing: NSCursor.currentSystem?.hotSpot)), mouse: \(NSEvent.mouseLocation)")
        }
        let textPoint = origin.withOffset(CGVector(dx: frame.minX - window.frame.minX + 38,
                                                   dy: frame.minY - window.frame.minY + 13))
        let center = CGVector(dx: 0.5, dy: 0.5)
        let stagePoint = stage.coordinate(withNormalizedOffset: center)
        expectHand(false, at: textPoint)
        expectHand(true, at: stagePoint)
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "Rose Pine Dawn hunk actions with Stage hovered"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        expectHand(true, at: restore.coordinate(withNormalizedOffset: center))
        expectHand(false, at: textPoint)
        stagePoint.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":wide.txt"])) == Data((insertion + baseline).utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testWheelOverTheHunkActionsScrollsTheDiffWithoutDetachingTheControls() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("scroll.txt", text: "original tail\n")
        try fixture.initializeGit()
        let insertion = (1...120).map { "inserted line \($0)\n" }.joined()
        try Data((insertion + "original tail\n").utf8).write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true, showScrollBars: "Always"
        )
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 20))
        change.click()
        let scroll = window.scrollViews.containing(.textView, identifier: "bailey.diff.worktree").firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 12))
        let bar = try XCTUnwrap(scroll.scrollBars.allElementsBoundByIndex.first { $0.frame.height > $0.frame.width * 3 })
        let originalPosition = String(describing: bar.value)
        let viewport = scroll.frame
        let windowFrame = window.frame
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: viewport.minX - windowFrame.minX + 40,
                                 dy: viewport.minY - windowFrame.minY + 13)).hover()
        let stage = window.buttons["bailey.diff.hunk.stage"]
        XCTAssertTrue(stage.waitForExistence(timeout: 6))
        let originalX = stage.frame.midX
        stage.scroll(byDeltaX: 0, deltaY: -440)
        let didScroll = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: bar.value) != originalPosition
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [didScroll], timeout: 8), .completed)
        XCTAssertTrue(stage.waitForExistence(timeout: 6))
        XCTAssertEqual(stage.frame.midX, originalX, accuracy: 2)
        XCTAssertEqual(stage.frame.minY, viewport.minY, accuracy: 24)
        XCTAssertEqual(try fixture.git(["show", ":scroll.txt"]), Data("original tail\n".utf8))
    }

    func testUnifiedRestoreAndSplitStageUseTheSelectedChangeWithoutTouchingOtherEdits() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\ntheme-dark = \"Dracula\"\n")
        let context = (1...17).map { "unchanged \($0)\n" }.joined()
        let head = "HEAD original\n" + context + "keep in HEAD\n"
        let index = "index original\n" + context + "keep in HEAD\n"
        let working = "working change\n" + context + "another unstaged change\n"
        let file = try fixture.file("changes.txt", text: head)
        try fixture.initializeGit()
        try Data(index.utf8).write(to: file, options: .atomic)
        try fixture.git(["add", "--", "changes.txt"])
        try Data(working.utf8).write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: home.root,
                                                      project: fixture.root, clipboardIsReadOnly: true)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let editor = window.textViews["bailey.diff.worktree"]
        let changeRows = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", changes.txt"))
        XCTAssertTrue(changeRows.element(boundBy: 1).waitForExistence(timeout: 20))
        for index in 0...1 {
            changeRows.element(boundBy: index).click()
            if editor.waitForExistence(timeout: 3) { break }
        }
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, working)
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 12))
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let restore = window.buttons["bailey.diff.hunk.restore"]
        let stage = window.buttons["bailey.diff.hunk.stage"]

        func hoverFirstChange(button: XCUIElement) {
            let origin = window.coordinate(withNormalizedOffset: .zero)
            let position = editor.frame
            origin.withOffset(CGVector(dx: position.minX - window.frame.minX + 45,
                                       dy: position.minY - window.frame.minY + 13)).hover()
            XCTAssertTrue(button.waitForExistence(timeout: 6), window.debugDescription)
            XCTAssertGreaterThan(button.frame.minX, position.minX + position.width / 2)
        }

        hoverFirstChange(button: restore)
        restore.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let restored = "index original\n" + context + "another unstaged change\n"
        func expectBuffer(_ text: String) {
            let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (editor.value as? String) == text
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 12), .completed)
            XCTAssertFalse(window.sheets.firstMatch.exists)
            XCTAssertEqual(try? Data(contentsOf: file), Data(working.utf8))
            XCTAssertEqual(try? fixture.git(["show", ":changes.txt"]), Data(index.utf8))
        }
        expectBuffer(restored)
        app.typeKey("z", modifierFlags: .command)
        expectBuffer(working)
        app.typeKey("z", modifierFlags: [.command, .shift])
        expectBuffer(restored)
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(restored.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 12), .completed)

        // The other change is still unstaged. In split view the caret on
        // the new side should reveal only that hunk's action strip.
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 12))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        XCTAssertTrue(window.textViews["bailey.diff.baseline"].waitForExistence(timeout: 10))
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(stage.waitForExistence(timeout: 6))
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.diff.hunk.stage").count, 1)
        let screenshot = XCTAttachment(screenshot: window.screenshot())
        screenshot.name = "Diff hunk actions in split view with Dracula"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        stage.click()
        let expectedIndex = restored
        let didStage = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":changes.txt"])) == Data(expectedIndex.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [didStage], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: file), Data(restored.utf8))
        XCTAssertEqual(try fixture.git(["show", "HEAD:changes.txt"]), Data(head.utf8))
    }
}

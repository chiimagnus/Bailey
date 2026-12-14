import AppKit
import XCTest

@MainActor
final class DiffPendingNativeInputUITests: XCTestCase {
    func testRealArrowMovesFromHeaderToTheOriginalByteInGiantParagraph() throws {
        try assertNativeArrowTrajectory(waitForGlyphs: true)
    }

    func testInputDuringPendingNativeNavigationIsAppliedAtItsIntendedByte() throws {
        try assertNativeArrowTrajectory(waitForGlyphs: false)
    }

    func testClosingPendingDiffSavesTheAcceptedEditToItsOriginalByte() throws {
        try assertNativeArrowTrajectory(waitForGlyphs: false, closing: true)
    }

    /// Allows an external profiler to identify exactly this Dev process.
    /// The signed XCUI runner cannot read another process's kernel footprint.
    private func recordReopenCheckpoint() throws {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev")
        XCTAssertEqual(apps.count, 1)
        let pid = try XCTUnwrap(apps.first?.processIdentifier)
        print("LONG_DIFF_REOPEN pid=\(pid) epoch=\(Date().timeIntervalSince1970)")
    }

    private func assertNativeArrowTrajectory(waitForGlyphs: Bool, closing: Bool = false) throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("live-mixed.html", text: "<main>before</main>\n")
        let controlText = "let unaffected = 42\n"
        let control = try fixture.file("neighbor.swift", text: controlText)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.long-line-width = -1\neditor.font-size = 13\n")
        try fixture.initializeGit()
        let original = WorkspaceUITestFixture.longDiffWorktreeBytes()
        try original.write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                     project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let controlRow = WorkspaceUITestSupport.fileRow(control, in: window)
        XCTAssertTrue(controlRow.waitForExistence(timeout: 20))
        controlRow.doubleClick()
        let neighbor = WorkspaceUITestSupport.fileTab(control, in: window)
        XCTAssertTrue(neighbor.waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        try WorkspaceUITestSupport.clickVisible(row, in: window,
                                                viewport: window.scrollViews["bailey.git.changes.scroll"])
        // Split keeps both columns aligned without wrapping: it has no Show All
        // typesetting to await. Select the real control instead of relying on
        // which layout the last user or test left selected.
        let layout = window.buttons["bailey.diff.layout"]
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let editor = window.textViews["bailey.diff.worktree"]
        let diffTab = window.buttons[file.lastPathComponent]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let preparing = WorkspaceUITestSupport.element("bailey.diff.preparing", in: app)
        if waitForGlyphs {
            XCTAssertTrue(preparing.waitForNonExistence(timeout: 48))
        } else {
            XCTAssertTrue(preparing.waitForExistence(timeout: 14), "Exercise genuine pending native typesetting")
        }
        editor.click()
        app.typeKey(.upArrow, modifierFlags: .command)
        if !waitForGlyphs { XCTAssertTrue(preparing.exists, "Actually exercise navigation during native shaping") }
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        let clock = ContinuousClock(), start = clock.now
        app.typeKey("x", modifierFlags: [])
        if closing { app.typeKey("w", modifierFlags: .command) }
        try WorkspaceUITestSupport.clickVisible(neighbor, in: window)
        XCTAssertTrue(neighbor.isSelected)
        XCTAssertEqual(window.textViews.firstMatch.value as? String, controlText)
        let leave = start.duration(to: clock.now)
        print("LIVE_MIXED_GUI real keystroke inside 850k paragraph + neighbor ready: \(leave)")
        if !waitForGlyphs {
            var expected = original
            expected.insert(Character("x").asciiValue!, at: 9)
            let exactBytes = expected
            let savedWhileHidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let written = try? Data(contentsOf: file) else { return false }
                return written != original
            }, object: nil)
            let outcome = XCTWaiter.wait(for: [savedWhileHidden], timeout: 55)
            let actualDisk = try Data(contentsOf: file)
            var firstMismatch = 0
            while firstMismatch < min(actualDisk.count, original.count), actualDisk[firstMismatch] == original[firstMismatch] { firstMismatch += 1 }
            print("PENDING_DISK outcome=\(outcome.rawValue) count=\(actualDisk.count) firstMismatch=\(firstMismatch) expected=9")
            XCTAssertEqual(outcome, .completed, "The original document was not autosaved after its accepted edit")
            XCTAssertTrue(actualDisk == exactBytes, "Disk must contain exactly the original bytes and x at 9; first change \(firstMismatch)")
            XCTAssertTrue(neighbor.isSelected)
            XCTAssertEqual(window.textViews.firstMatch.value as? String, controlText)
            if closing {
                XCTAssertTrue(diffTab.waitForNonExistence(timeout: 15),
                              "A saved close must actually retire the original document")
                return
            }
        }
        try WorkspaceUITestSupport.clickVisible(diffTab, in: window)
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 48))
        let changed = try XCTUnwrap(editor.value as? String)
        let originalString = try XCTUnwrap(String(data: original, encoding: .utf8))
        let expected = Array(originalString.utf8), actual = Array(changed.utf8)
        XCTAssertEqual(actual.count, expected.count + 1)
        var offset = 0
        while offset < expected.count, expected[offset] == actual[offset] { offset += 1 }
        XCTAssertEqual(actual[offset], Character("x").asciiValue)
        XCTAssertTrue(actual.dropFirst(offset + 1).elementsEqual(expected.dropFirst(offset)))
        XCTAssertEqual(offset, 9, "The same native editing commands must address the original source bytes")
        if !waitForGlyphs {
            try recordReopenCheckpoint()
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(diffTab.waitForNonExistence(timeout: 12))
            XCTAssertEqual(window.textViews.firstMatch.value as? String, controlText)
        }
    }
}

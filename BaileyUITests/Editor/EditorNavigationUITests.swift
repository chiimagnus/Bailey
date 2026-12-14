import CryptoKit
import Foundation
import XCTest

@MainActor
final class EditorNavigationUITests: XCTestCase {
    func testDistantNavigationKeepsBothEndsEditableAndPersistsBytes() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "header\n" + String(repeating: "let value = \"中文 👋\"\n", count: 10_000)
            + "footer\n"
        let file = try fixture.file("navigation.swift", text: original)
        let app = try WorkspaceUITestSupport.launch(
            in: self, project: fixture.root, clipboardIsReadOnly: true
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15))

        let editor = app.windows.firstMatch.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        editor.click()
        for jump in 0..<17 {
            app.typeKey(jump.isMultiple(of: 2) ? .downArrow : .upArrow,
                        modifierFlags: .command)
        }
        editor.typeText("__TAIL_MARKER__")
        app.typeKey(.upArrow, modifierFlags: .command)
        editor.typeText("__HEAD_MARKER__")
        app.typeKey("s", modifierFlags: .command)

        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let value = try? String(contentsOf: file, encoding: .utf8) else { return false }
            return value == "__HEAD_MARKER__" + original + "__TAIL_MARKER__"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 20), .completed,
                       "A large document must preserve both far-away edits and all intervening bytes")
    }

    func testUnicodeReplacementUndoRedoAndRealSave() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "before 👩🏽‍💻 after\n"
        let file = try fixture.file("unicode.swift", text: original)
        let app = try WorkspaceUITestSupport.launch(
            in: self, project: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey("e", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15))
        let editor = app.windows.firstMatch.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        editor.typeKey("x", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "x")
        editor.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, original,
                       "Undo must restore the actual native text view before saving")
        editor.typeKey("s", modifierFlags: .command)
        let undone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == original
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [undone], timeout: 10), .completed,
                       "Undo must restore original Unicode bytes")
        editor.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(editor.value as? String, "x",
                       "Redo must update the native editor")
        editor.typeKey("s", modifierFlags: .command)
        let redone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "x"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [redone], timeout: 10), .completed,
                       "Redo must persist the exact replacement bytes")

        editor.typeKey("a", modifierFlags: .command)
        editor.typeText("中文👋")
        XCTAssertEqual(editor.value as? String, "中文👋")
        editor.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, "x",
                       "Unicode insertion must participate in native Undo")
        editor.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(editor.value as? String, "中文👋",
                       "Redo must restore inserted Unicode text")
        editor.typeKey("s", modifierFlags: .command)
        let unicodeSaved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "中文👋"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [unicodeSaved], timeout: 10), .completed)
    }

    func testMaximumPlainTextPreservesNativeInputSaveUndoAndReopen() throws {
        guard ProcessInfo.processInfo.environment["BAILEY_LARGE_EDITOR_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BAILEY_LARGE_EDITOR_BENCHMARK=1 to exercise the 32 MiB editor limit")
        }
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("large.txt", text: "")
        let neighbor = try fixture.file("neighbor.txt", text: "unchanged neighbor\n")
        let limit = 32 << 20
        let header = Data("header\n".utf8)
        let footer = Data("\nfooter".utf8)
        let block = Data(repeating: 0x61, count: 64 << 10)
        var expected = SHA256()
        let writer = try FileHandle(forWritingTo: file)
        func append(_ data: Data) throws {
            try writer.write(contentsOf: data)
            expected.update(data: data)
        }
        try append(header)
        var remaining = limit - 1 - header.count - footer.count
        while remaining >= block.count {
            try append(block)
            remaining -= block.count
        }
        try append(Data(block.prefix(remaining)))
        try append(footer)
        try writer.close()

        func announce(_ phase: String) {
            print("BAILEY_LARGE_EDITOR \(phase) \(Date().timeIntervalSince1970)")
        }

        func checkSave(suffix: String, phase: String, in app: XCUIApplication,
                       fileLine: UInt = #line) throws {
            announce("\(phase)-begin")
            app.typeKey("s", modifierFlags: .command)
            let suffixBytes = Data(suffix.utf8)
            let size = limit - 1 + suffixBytes.count
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) == size
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 20), .completed, line: fileLine)
            announce("\(phase)-written")
            var checksum = expected
            checksum.update(data: suffixBytes)
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            var actual = SHA256()
            while let data = try reader.read(upToCount: block.count), !data.isEmpty {
                actual.update(data: data)
            }
            XCTAssertEqual(actual.finalize(), checksum.finalize(), line: fileLine)
        }

        announce("launch-begin")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let editor = window.textViews.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        func open(_ url: URL) {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 20))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(url, in: window).waitForExistence(timeout: 10))
            XCTAssertTrue(editor.waitForExistence(timeout: 30))
        }
        open(neighbor)
        for pass in 0..<2 {
            announce("open-\(pass)-begin")
            open(file)
            announce("open-\(pass)-ready")
            editor.click()
            app.typeKey(.downArrow, modifierFlags: .command)
            announce("edit-\(pass)-begin")
            let newByte = pass == 0 ? "x" : "y"
            app.typeKey(newByte, modifierFlags: [])
            try checkSave(suffix: newByte, phase: "save-\(pass)", in: app)
            announce("undo-\(pass)-begin")
            app.typeKey("z", modifierFlags: .command)
            try checkSave(suffix: "", phase: "save-undo-\(pass)", in: app)
            announce("close-\(pass)-begin")
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForNonExistence(timeout: 10))
            XCTAssertEqual(editor.value as? String, "unchanged neighbor\n")
            announce("close-\(pass)-complete")
        }
        XCTAssertEqual(try String(contentsOf: neighbor, encoding: .utf8), "unchanged neighbor\n")
    }

    func testSourceWindowResizeTabSwitchAndCloseKeepTheReaderAndOriginalBytes() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "start-of-document\r\n" + String(repeating: "let line = \"中文 👋\"\r\n", count: 2_800)
            + "tail-of-document"
        let first = try fixture.file("resize.swift", text: original)
        let neighborBytes = "let neighbor = \"untouched\"\n"
        let second = try fixture.file("neighbor.swift", text: neighborBytes)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let editor = window.textViews.firstMatch
        func open(_ file: URL) -> XCUIElement {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            let tab = WorkspaceUITestSupport.fileTab(file, in: window)
            XCTAssertTrue(tab.waitForExistence(timeout: 15))
            return tab
        }
        func verifySource(_ expected: String, line: UInt = #line) {
            XCTAssertTrue(editor.waitForExistence(timeout: 15), line: line)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                editor.value as? String == expected
            }, object: nil)
            if XCTWaiter.wait(for: [changed], timeout: 8) != .completed {
                let actual = editor.value as? String ?? ""
                XCTFail("Expected `\(expected.suffix(32))` (\(expected.utf8.count) bytes), saw "
                        + "`\(actual.suffix(32))` (\(actual.utf8.count) bytes).", line: line)
            }
        }
        app.typeKey("e", modifierFlags: [.command, .shift])
        let neighbor = open(second)
        let source = open(first)
        verifySource(original)
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        let before = window.frame
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: -1, dy: -1))
        corner.click(forDuration: 0.25, thenDragTo: corner.withOffset(CGVector(dx: -100, dy: -65)))
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            before.width - window.frame.width > 60 && before.height - window.frame.height > 35
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 12), .completed,
                       "The actual window must change both size axes")
        app.typeKey("x", modifierFlags: [])
        verifySource(original + "x")
        app.typeKey("z", modifierFlags: .command)
        verifySource(original)
        try WorkspaceUITestSupport.clickVisible(neighbor, in: window)
        verifySource(neighborBytes)
        try WorkspaceUITestSupport.clickVisible(source, in: window)
        verifySource(original)
        app.typeKey("z", modifierFlags: [.command, .shift])
        verifySource(original + "x")
        app.typeKey("z", modifierFlags: .command)
        verifySource(original)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(source.waitForNonExistence(timeout: 10))
        XCTAssertTrue(neighbor.exists)
        verifySource(neighborBytes)
        XCTAssertEqual(try Data(contentsOf: first), Data(original.utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data(neighborBytes.utf8))
    }
}

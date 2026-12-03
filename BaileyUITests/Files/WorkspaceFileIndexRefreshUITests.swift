import Foundation
import XCTest

@MainActor
final class WorkspaceFileIndexRefreshUITests: XCTestCase {
    func testCommandPaletteDoesNotScanAnIsolatedHomeProject() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let path = "private/qxhome-scope.txt"
        let file = try fixture.file(path, text: "account boundary fixture\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText(path)
        XCTAssertTrue(app.staticTexts["No matches"].waitForExistence(timeout: 10),
                      "A restricted index must finish without scanning or spinning indefinitely")
        let result = app.buttons.matching(identifier: "bailey.commandPalette.result")
            .matching(NSPredicate(format: "value == %@", "file-" + file.path)).firstMatch
        XCTAssertFalse(result.exists, "An exact relative path must not lift the account boundary")
    }

    func testCommandPaletteMovesThroughLargeFileResultsAndOpensTheHighlightedFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let directory = fixture.root.appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func url(_ index: Int) -> URL {
            directory.appendingPathComponent(String(format: "qzxwv%05d.swift", index))
        }
        let body = "let marker = \"selected actual file\"\n"
        let bytes = Data(body.utf8)
        for index in 0..<10_000 { try bytes.write(to: url(index)) }

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        let start = ProcessInfo.processInfo.systemUptime
        search.typeText("qzxwv")
        func result(_ index: Int) -> XCUIElement {
            app.buttons.matching(identifier: "bailey.commandPalette.result")
                .matching(NSPredicate(format: "value == %@", "file-" + url(index).path)).firstMatch
        }
        XCTAssertTrue(result(0).waitForExistence(timeout: 20))
        let initial = ProcessInfo.processInfo.systemUptime
        var intervals: [TimeInterval] = []
        for _ in 0..<30 {
            let pressed = ProcessInfo.processInfo.systemUptime
            app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
            intervals.append((ProcessInfo.processInfo.systemUptime - pressed) * 1_000)
        }
        let end = ProcessInfo.processInfo.systemUptime
        let sorted = intervals.sorted()
        print("PALETTE_NAV start=\(initial) end=\(end) query_driver_ms=\((initial - start) * 1_000)"
              + " key_driver_p50_p95_max=\((sorted[14] + sorted[15]) / 2)/\(sorted[28])/\(sorted[29])")
        XCTAssertTrue(result(30).waitForExistence(timeout: 10),
                      "Arrow navigation must reveal the actual highlighted result")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let opened = url(30)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(opened, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15), "Return must open the same file as the highlighted row")
        XCTAssertEqual(try Data(contentsOf: opened), bytes)

        app.typeKey("p", modifierFlags: .command)
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText("qzxwv")
        XCTAssertTrue(result(0).waitForExistence(timeout: 15))
        search.typeKey("a", modifierFlags: .command)
        search.typeText("qzxwvnoresult")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(search.exists, "A new query without matches must not submit a previous result")
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(url(0), in: app.windows.firstMatch).exists)
    }

    func testCommandPaletteTracksExternalFilesAndGitScopeWithoutOpeningFilesPanel() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("p4watch-original.swift", text: "original byte marker\n")
        let ignored = try fixture.file("p4ignored.tmp", text: "tracked only when explicitly staged\n")
        let rules = try fixture.file(".gitignore", text: "# initially unignored\n")
        try fixture.git(["init", "-q", "-b", "main"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)

        let gitPanel = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(gitPanel.waitForExistence(timeout: 15))
        gitPanel.click() // Files is not mounted: Cmd+P must still observe its root.
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText("p4watch")
        func result(_ file: URL) -> XCUIElement {
            app.buttons.matching(identifier: "bailey.commandPalette.result")
                .matching(NSPredicate(format: "value == %@", "file-" + file.path)).firstMatch
        }
        let oldResult = result(original)
        XCTAssertTrue(oldResult.waitForExistence(timeout: 15))

        let added = try fixture.file("p4watch-new.swift", text: "external creation byte marker\n")
        let newResult = result(added)
        XCTAssertTrue(newResult.waitForExistence(timeout: 15),
                      "A non-Files ⌘P must see a real new file while already open")
        try FileManager.default.removeItem(at: original)
        let removed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: oldResult
        )
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 15), .completed,
                       "Cmd+P must remove externally deleted files without switching to Files")

        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeText("p4ignored")
        let ignoredResult = result(ignored)
        XCTAssertTrue(ignoredResult.waitForExistence(timeout: 15),
                      "Untracked and non-ignored files must initially be searchable")

        try Data("*.tmp\n".utf8).write(to: rules)
        let excluded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: ignoredResult
        )
        XCTAssertEqual(XCTWaiter.wait(for: [excluded], timeout: 15), .completed,
                       "Editing the same .gitignore file must invalidate already-open results")
        try fixture.git(["add", "-f", "--", ignored.lastPathComponent])
        XCTAssertTrue(ignoredResult.waitForExistence(timeout: 15),
                      "Staging an ignored file must update search results without a tree change")

        search.click()
        search.typeKey("a", modifierFlags: .command)
        search.typeText("p4watch-new")
        XCTAssertTrue(newResult.waitForExistence(timeout: 15))
        newResult.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(added, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15),
            "The refreshed search result must open the actual file, not merely display a row")
        XCTAssertEqual(try String(contentsOf: added, encoding: .utf8), "external creation byte marker\n")
    }
}

import XCTest

@MainActor
final class ReopenClosedUITests: XCTestCase {
    func testCommandShiftTReopensATabClosedFromItsContext() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Reopen/notes.txt", text: "keep me\n")
        let other = try fixture.file("Reopen/visible.txt", text: "stay open\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: file.deletingLastPathComponent(),
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let otherRow = WorkspaceUITestSupport.fileRow(other, in: window)
        XCTAssertTrue(otherRow.waitForExistence(timeout: 10))
        otherRow.doubleClick()
        let otherTab = WorkspaceUITestSupport.fileTab(other, in: window)
        XCTAssertTrue(otherTab.waitForExistence(timeout: 8))
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let tabMenu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Close Tab", in: tabMenu).waitForExistence(timeout: 8))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 8))
        XCTAssertTrue(otherTab.exists && window.exists)
        app.typeKey("t", modifierFlags: [.command, .shift])
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep me\n")
    }
}

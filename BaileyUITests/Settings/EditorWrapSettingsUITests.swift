import XCTest

@MainActor
final class EditorWrapSettingsUITests: XCTestCase {
    func testNativePickerPersistsThreeWrapModes() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: "editor.font-size = 19\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let row = window.outlines.firstMatch.staticTexts.matching(
            NSPredicate(format: "value == %@", "Text Editor")
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let picker = window.popUpButtons["bailey.settings.editorWrapMode"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertEqual(picker.value as? String, "Documents Only")
        for (title, mode) in [("All Text Files", "all"), ("Off", "off"), ("Documents Only", "documents")] {
            picker.click()
            let option = picker.menuItems[title]
            XCTAssertTrue(option.waitForExistence(timeout: 5), app.debugDescription)
            option.click()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", title), object: picker
            )], timeout: 5), .completed)
            let saved = try String(contentsOf: config, encoding: .utf8)
            if mode == "documents" {
                XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("editor.wrap-mode", in: saved))
            } else {
                XCTAssertTrue(saved.contains("editor.wrap-mode = \"\(mode)\""))
            }
            XCTAssertTrue(saved.contains("editor.font-size = 19"))
        }
    }
}

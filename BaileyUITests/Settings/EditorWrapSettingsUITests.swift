import XCTest

@MainActor
final class EditorWrapSettingsUITests: XCTestCase {
    func testNativePickerPersistsThreeWrapModes() throws {
        try verifyPicker(language: "en", page: "Text Editor",
                         titles: ["Documents Only", "All Text Files", "Off"])
    }

    func testChinesePickerPersistsThreeWrapModes() throws {
        try verifyPicker(language: "zh-Hans", page: "文本编辑器",
                         titles: ["仅文档类文件", "所有文件", "关闭"])
    }

    private func verifyPicker(language: String, page: String, titles: [String]) throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: "editor.font-size = 19\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: language, configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let row = window.outlines.firstMatch.staticTexts.matching(
            NSPredicate(format: "value == %@", page)
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.click()
        let picker = window.popUpButtons["bailey.settings.editorWrapMode"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertEqual(picker.value as? String, titles[0])
        for (title, mode) in [(titles[1], "all"), (titles[2], "off"), (titles[0], "documents")] {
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

    func testChangingWrapModeChangesRealKeyboardNavigationInAlreadyOpenFileTabs() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = String(repeating: "readable words 中文 ", count: 120) + "\nlast line\n"
        let document = try fixture.file("workspace/notes.txt", text: original)
        let code = try fixture.file("workspace/source.swift", text: original)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.font-size = 19\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                   project: document.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let editor = window.textViews.firstMatch
        let firstLineEnd = (original as NSString).range(of: "\n").location
        func verify(_ file: URL, wraps: Bool) throws {
            let tab = WorkspaceUITestSupport.fileTab(file, in: window)
            if tab.exists { tab.click() } else {
                let row = WorkspaceUITestSupport.fileRow(file, in: window)
                XCTAssertTrue(row.waitForExistence(timeout: 10))
                row.doubleClick()
            }
            XCTAssertTrue(tab.waitForExistence(timeout: 10))
            XCTAssertTrue(editor.waitForExistence(timeout: 10))
            XCTAssertEqual(editor.value as? String, original)
            editor.click()
            editor.typeKey(.upArrow, modifierFlags: .command)
            editor.typeKey(.downArrow, modifierFlags: [])
            editor.typeKey("X", modifierFlags: [])
            let text = try XCTUnwrap(editor.value as? String)
            let marker = (text as NSString).range(of: "X").location
            if wraps {
                XCTAssertLessThan(marker, firstLineEnd, "Down arrow must enter the second visual row")
            } else {
                XCTAssertEqual(marker, firstLineEnd + 1, "Down arrow must enter the next logical source line")
            }
            XCTAssertEqual(text.replacingOccurrences(of: "X", with: ""), original)
            editor.typeKey("z", modifierFlags: .command)
            XCTAssertEqual(editor.value as? String, original)
            editor.typeKey("s", modifierFlags: .command)
            XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        }
        func selectMode(_ title: String) {
            app.typeKey(",", modifierFlags: .command)
            let settings = WorkspaceUITestSupport.settingsContent(in: app)
            XCTAssertTrue(settings.waitForExistence(timeout: 10))
            let row = settings.outlines.firstMatch.staticTexts.matching(
                NSPredicate(format: "value == %@", "Text Editor")
            ).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            row.click()
            let picker = settings.popUpButtons["bailey.settings.editorWrapMode"]
            XCTAssertTrue(picker.waitForExistence(timeout: 5))
            picker.click()
            let item = picker.menuItems[title]
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.click()
            XCTAssertEqual(picker.value as? String, title)
            app.typeKey("w", modifierFlags: .command)
            XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        }
        try verify(document, wraps: true)
        try verify(code, wraps: false)
        selectMode("All Text Files")
        try verify(code, wraps: true)
        try verify(document, wraps: true)
        selectMode("Off")
        try verify(document, wraps: false)
        try verify(code, wraps: false)
        selectMode("Documents Only")
        try verify(code, wraps: false)
        try verify(document, wraps: true)
    }
}

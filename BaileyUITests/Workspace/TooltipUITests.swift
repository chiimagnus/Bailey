import XCTest

@MainActor
final class TooltipUITests: XCTestCase {
    func testFileRowHasNoDuplicateTooltipAndStillOffersCopyPath() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Project/quiet.txt", text: "fixture\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: file.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.55)).hover()
        row.hover()
        let tip = app.descendants(matching: .any).matching(identifier: "bailey.tooltip").firstMatch
        XCTAssertFalse(tip.waitForExistence(timeout: 1))
        row.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 5))
    }

    func testLongFilePathTooltipWrapsAndDismissesOnLeavingTab() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("RecitalVolumeStageView.swift", text: "let example = 1\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let away = window.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.65))
        away.hover()
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        let tip = app.descendants(matching: .any).matching(identifier: "bailey.tooltip").firstMatch
        XCTAssertTrue(tip.waitForExistence(timeout: 8))
        XCTAssertEqual(tip.value as? String ?? tip.label, file.standardizedFileURL.path)
        XCTAssertGreaterThan(tip.frame.height, 28, "The visible path must occupy multiple lines")
        let panel = app.windows.allElementsBoundByIndex.first {
            $0.identifier != window.identifier && $0.descendants(matching: .any)
                .matching(identifier: "bailey.tooltip").firstMatch.exists
        }
        if let panel {
            XCTAssertTrue(panel.frame.insetBy(dx: -1, dy: -1).contains(tip.frame),
                          "All text must be contained inside the actual floating panel")
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Wrapped file path tooltip"
        shot.lifetime = .keepAlways
        add(shot)
        away.hover()
        XCTAssertTrue(tip.waitForNonExistence(timeout: 3))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let example = 1\n")
    }

    func testSpaceHintUsesKeyboardCapsAndDoesNotTakeFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let switcher = WorkspaceUITestSupport.spacePicker(in: window)
        let space = WorkspaceUITestSupport.spaceTab("Dog Face", in: window)
        XCTAssertTrue(space.waitForExistence(timeout: 8))
        // A previous test or the real pointer can already be at the button's position.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.55)).hover()
        space.hover()

        let tip = app.descendants(matching: .any).matching(identifier: "bailey.tooltip").firstMatch
        XCTAssertTrue(tip.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(tip.value as? String ?? tip.label, "Dog Face")
        let gap = switcher.frame.minY - tip.frame.maxY
        XCTAssertGreaterThanOrEqual(gap, 0)
        XCTAssertLessThan(gap, 22, "The tooltip must stay next to the hovered control, not the title bar")
        var contents = tip.frame
        // Space positions use Control + digit; Option + Command belongs to projects.
        for key in ["⌃", "1"] {
            let keycap = app.staticTexts.matching(
                NSPredicate(format: "value == %@ OR label == %@", key, key)
            ).firstMatch
            XCTAssertTrue(keycap.exists)
            contents = contents.union(keycap.frame)
        }
        XCTAssertEqual(contents.midX, space.frame.midX, accuracy: 8)
        space.click()
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(space))
        XCTAssertTrue(tip.waitForNonExistence(timeout: 3))
    }
}

import XCTest

@MainActor
final class SettingsNavigationUITests: XCTestCase {
    func testUnifiedSettingsToolbarTracksWindowLocalHistory() throws {
        continueAfterFailure = false
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let main = app.windows["main-AppWindow-1"]
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10), app.debugDescription)

        let initial = XCTAttachment(screenshot: window.screenshot())
        initial.name = "Settings native toolbar"
        initial.lifetime = .keepAlways
        add(initial)

        let back = window.buttons["bailey.settings.back"]
        let forward = window.buttons["bailey.settings.forward"]
        XCTAssertTrue(back.waitForExistence(timeout: 5), window.debugDescription)
        XCTAssertTrue(forward.exists)
        XCTAssertEqual(window.title, "Common")
        XCTAssertFalse(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        XCTAssertEqual(back.frame.midY, forward.frame.midY, accuracy: 1)
        XCTAssertLessThan(back.frame.midX, forward.frame.midX)
        XCTAssertLessThan(back.frame.midY - window.frame.minY, 36)

        let initialFrame = window.frame
        func resize(dx: CGFloat, dy: CGFloat) {
            let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 0.995, dy: 0.995))
            corner.click(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: dx, dy: dy)))
        }
        resize(dx: -170, dy: -100)
        let reduced = window.frame
        XCTAssertLessThan(reduced.width, initialFrame.width - 90)
        XCTAssertLessThan(reduced.height, initialFrame.height - 55)
        resize(dx: 220, dy: 135)
        let enlarged = window.frame
        XCTAssertGreaterThan(enlarged.width, initialFrame.width + 25)
        XCTAssertGreaterThan(enlarged.height, initialFrame.height + 15)
        XCTAssertEqual(back.frame.midY - enlarged.minY, 26, accuracy: 6)

        let browserControl = window.descendants(matching: .any)["bailey.settings.externalBrowser"].firstMatch
        let filesControl = window.textViews["Excluded file patterns"].firstMatch
        func choose(_ page: String) {
            let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", page)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
            let titleChanged = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "title == %@", page), object: window
            )
            XCTAssertEqual(XCTWaiter.wait(for: [titleChanged], timeout: 5), .completed)
        }

        choose("Browser")
        XCTAssertTrue(browserControl.waitForExistence(timeout: 5))
        XCTAssertEqual(window.title, "Browser")
        XCTAssertTrue(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        choose("File Manager")
        XCTAssertTrue(filesControl.waitForExistence(timeout: 5))
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(browserControl.waitForExistence(timeout: 5))
        XCTAssertTrue(forward.isEnabled)
        app.typeKey("]", modifierFlags: .command)
        XCTAssertTrue(filesControl.waitForExistence(timeout: 5))
        back.click()
        XCTAssertTrue(browserControl.waitForExistence(timeout: 5))
        choose("Git Manager")
        XCTAssertFalse(forward.isEnabled)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertEqual(app.windows.count, 2)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        XCTAssertTrue(main.exists)
        app.typeKey("[", modifierFlags: .command)

        app.menuBarItems["Bailey Dev"].click()
        app.menuBarItems["Bailey Dev"].menuItems["Settings…"].click()
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertEqual(window.title, "Git Manager", "The workspace shortcut does not navigate Settings")
        XCTAssertTrue(back.isEnabled, "Reopening the same settings window preserves its history")
        choose("Common")
        let dark = if #available(macOS 27.0, *) {
            window.descendants(matching: .tab)["Dark"].firstMatch
        } else {
            window.radioButtons["Dark"].firstMatch
        }
        XCTAssertTrue(dark.waitForExistence(timeout: 5))
        dark.click()
        choose("Browser")
        XCTAssertTrue(browserControl.waitForExistence(timeout: 5))
        let darkShot = XCTAttachment(screenshot: window.screenshot())
        darkShot.name = "Settings native toolbar in dark mode"
        darkShot.lifetime = .keepAlways
        add(darkShot)
    }

    func testProjectsAndPaletteOpenTheSameSettingsWindow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let main = app.windows["main-AppWindow-1"]
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
        let projectSettings = main.buttons["Settings"].firstMatch
        XCTAssertTrue(projectSettings.waitForExistence(timeout: 5))
        projectSettings.click()
        XCTAssertTrue(window.waitForExistence(timeout: 5))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5))
        app.typeKey("p", modifierFlags: .command)
        let palette = main.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        palette.typeText("Settings")
        let result = main.buttons.matching(identifier: "bailey.commandPalette.result")
            .matching(NSPredicate(format: "value == %@", "settings")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.click()
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.count, 2)
    }
}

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
        XCTAssertEqual(window.title, "General")
        XCTAssertFalse(back.isEnabled)
        XCTAssertFalse(forward.isEnabled)
        XCTAssertEqual(back.frame.midY, forward.frame.midY, accuracy: 1)
        XCTAssertLessThan(back.frame.midX, forward.frame.midX)
        XCTAssertLessThan(back.frame.midY - window.frame.minY, 36)

        let initialFrame = window.frame
        XCTAssertEqual(initialFrame.width, 640, accuracy: 1)
        func resize(dx: CGFloat, dy: CGFloat) {
            let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 0.995, dy: 0.995))
            corner.click(forDuration: 0.3, thenDragTo: corner.withOffset(CGVector(dx: dx, dy: dy)))
        }
        resize(dx: -170, dy: -100)
        let reduced = window.frame
        XCTAssertEqual(reduced.width, initialFrame.width, accuracy: 1)
        XCTAssertLessThan(reduced.height, initialFrame.height - 55)
        resize(dx: 220, dy: 135)
        let enlarged = window.frame
        XCTAssertEqual(enlarged.width, initialFrame.width, accuracy: 1)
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

        // The same native Settings command can be invoked by its key equivalent
        // without relying on XCTest's AppKit menu-bar hit testing.
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        XCTAssertEqual(window.title, "Git Manager", "The workspace shortcut does not navigate Settings")
        XCTAssertTrue(back.isEnabled, "Reopening the same settings window preserves its history")
        choose("General")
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

    func testSpacesSettingsShowsLiveProjectMembershipInNativeForm() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("WorkspaceAlpha/README.md", text: "# Settings fixture\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                   project: file.deletingLastPathComponent())
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Spaces")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let title = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "title == %@", "Spaces"), object: window
        )
        XCTAssertEqual(XCTWaiter.wait(for: [title], timeout: 6), .completed)
        XCTAssertFalse(window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Projects")).firstMatch.exists)
        let defaultSpace = window.buttons["bailey.settings.spaceRow"].firstMatch
        XCTAssertTrue(defaultSpace.waitForExistence(timeout: 5))
        XCTAssertFalse(window.staticTexts["WorkspaceAlpha"].exists)
        defaultSpace.click()
        XCTAssertTrue(window.staticTexts["WorkspaceAlpha"].firstMatch.waitForExistence(timeout: 5),
                      "The detail page lists the projects in this Space")
        window.buttons["Cancel"].click()
        let addSpace = window.buttons["bailey.settings.addSpace"]
        XCTAssertTrue(addSpace.waitForExistence(timeout: 5))
        addSpace.click()
        let name = window.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.click()
        name.typeText("Settings Space")
        let icon = window.buttons["bailey.projects.space.iconPicker"]
        XCTAssertTrue(icon.exists)
        icon.click()
        let search = app.textFields["bailey.projects.space.emojiSearch"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let icons = app.radioButtons["Icon"].firstMatch
        let otherIcons = app.buttons["Icon"].firstMatch
        if icons.exists { icons.click() } else { otherIcons.click() }
        let folder = app.buttons["bailey.projects.space.icon.folder"].firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        folder.click()
        XCTAssertEqual(icon.value as? String, "Folder")
        window.buttons["Create Space"].click()
        let rows = window.buttons.matching(identifier: "bailey.settings.spaceRow")
        let created = rows.matching(NSPredicate(format: "label CONTAINS %@", "Settings Space")).firstMatch
        XCTAssertTrue(created.waitForExistence(timeout: 5), window.debugDescription)
        let listShot = XCTAttachment(screenshot: window.screenshot())
        listShot.name = "Native Spaces overview before reordering"
        listShot.lifetime = .keepAlways
        add(listShot)
        created.rightClick()
        let moveUp = app.menuItems["Move Up"].firstMatch
        XCTAssertTrue(moveUp.waitForExistence(timeout: 5))
        moveUp.click()
        XCTAssertTrue(rows.firstMatch.label.contains("Settings Space"))
        created.click()
        let remove = window.buttons["Remove Empty Space"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.click()
        XCTAssertFalse(created.exists)
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Native Spaces settings"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testPortForwardingSwiftUIEditorValidatesAndSavesADisabledRule() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let portForwarding = window.outlines.staticTexts.matching(
            NSPredicate(format: "value == %@", "Port Forwarding")).firstMatch
        XCTAssertTrue(portForwarding.waitForExistence(timeout: 5), window.debugDescription)
        portForwarding.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let addForward = window.buttons["bailey.settings.tunnels.add"]
        XCTAssertTrue(addForward.waitForExistence(timeout: 5), window.debugDescription)
        addForward.click()

        let sheet = window.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        sheet.buttons["Save"].click()
        XCTAssertTrue(sheet.staticTexts["Enter the remote port as a number."].waitForExistence(timeout: 5))
        let host = sheet.textFields["bailey.settings.tunnels.host"]
        host.click()
        host.typeText("127.0.0.1")
        let port = sheet.textFields["bailey.settings.tunnels.remotePort"]
        port.click()
        port.typeText("3389")
        let enabled = sheet.descendants(matching: .any)["bailey.settings.tunnels.enabled"].firstMatch
        enabled.click()
        XCTAssertEqual((enabled.value as? NSNumber)?.intValue ?? (enabled.value as? String).flatMap(Int.init), 0)
        sheet.buttons["Save"].click()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["127.0.0.1:3389"].waitForExistence(timeout: 5))
        XCTAssertTrue(window.staticTexts["Off"].exists)
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/tunnels.toml")
        let text = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(text.contains("local-port = 3389"))
        XCTAssertTrue(text.contains("enabled = false"))
    }

    func testPaletteOpensSettingsWindow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let main = app.windows["main-AppWindow-1"]
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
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

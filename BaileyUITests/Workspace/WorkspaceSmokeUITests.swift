import AppKit
import XCTest

@MainActor
final class WorkspaceSmokeUITests: XCTestCase {
    func testDevelopmentAppNameMatchesFinderDockAndMenuBar() throws {
        let app = try WorkspaceUITestSupport.launch(in: self)
        let running = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev"
        ).first)
        XCTAssertEqual(running.bundleURL?.lastPathComponent, "Bailey Dev.app")
        XCTAssertEqual(running.localizedName, "Bailey Dev")
        XCTAssertTrue(app.menuBars.menuBarItems["Bailey Dev"].waitForExistence(timeout: 12))
    }

    func testSpacePanelContextMenusOpenLocalAndSSHPickers() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root, project: fixture.root)
        let panel = WorkspaceUITestSupport.element("bailey.space.panel.list", in: app)
        XCTAssertTrue(panel.waitForExistence(timeout: 15))
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.projects.addPicker", in: app).exists)
        XCTAssertFalse(app.windows.firstMatch.buttons["Settings"].exists)
        panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).rightClick()
        let newSpace = app.menuItems["New Space…"].firstMatch
        XCTAssertTrue(newSpace.waitForExistence(timeout: 5), "The empty area must open the Projects context menu")
        let local = try XCTUnwrap(app.menuItems.matching(identifier: "Add Projects…")
            .allElementsBoundByIndex.first(where: \.isHittable))
        local.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 15))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 10))

        let project = app.buttons.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        project.rightClick()
        XCTAssertTrue(app.menuItems["Close Project"].firstMatch.waitForExistence(timeout: 5))
        let ssh = try XCTUnwrap(app.menuItems.matching(identifier: "Add SSH Files or Projects…")
            .allElementsBoundByIndex.first(where: \.isHittable))
        ssh.click()
        let dismiss = WorkspaceUITestSupport.element("bailey.sshFolderPicker.dismiss", in: app)
        XCTAssertTrue(dismiss.waitForExistence(timeout: 15),
                      "SSH item selection must open the in-window picker, not a native file sheet")
        XCTAssertTrue(app.buttons["Cancel"].exists,
                      "Even with no configured SSH hosts, the picker must expose Cancel")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 10),
                      "Escape must dismiss the SSH overlay without leaving a native sheet")
        XCTAssertEqual(app.windows.count, 1)

        let help = app.menuBars.menuBarItems["Help"]
        XCTAssertTrue(help.waitForExistence(timeout: 5))
        help.click()
        let baileyHelp = help.menuItems["Bailey Help"]
        XCTAssertTrue(baileyHelp.exists)
        XCTAssertTrue(baileyHelp.isEnabled)
        XCTAssertFalse(help.menuItems["Bailey Dev Help"].exists)
    }

    func testRepeatedLaunchDoesNotResetTheCurrentTestProject() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let marker = try fixture.file("marker.txt", text: "test-owned bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self)
        XCTAssertTrue(app.buttons["bailey.emptyState.addFolder"].waitForExistence(timeout: 12))
        try WorkspaceUITestSupport.addFolder(fixture.root, to: app)
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(marker, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15))

        let reused = try WorkspaceUITestSupport.launch(in: self)
        XCTAssertTrue(reused === app, "Repeated launch requests must reuse the running Dev app")
        XCTAssertEqual(reused.windows.count, 1)
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(marker, in: reused.windows.firstMatch).exists,
                      "Repeated access in one test must not reset the project")
    }

    func testIsolatedLaunchAndPaletteKeyboardFocus() throws {
        let app = try WorkspaceUITestSupport.launch(in: self, clipboardIsReadOnly: true)
        try WorkspaceUITestSupport.selectASCIIInputSource()

        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["bailey.emptyState.addFolder"].waitForExistence(timeout: 15))

        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        app.typeKey("z", modifierFlags: [])
        XCTAssertEqual(search.value as? String, "z", "The palette must receive actual keyboard input")

        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(search.exists)
        XCTAssertEqual(search.value as? String, "",
                       "First Escape must clear the native search field")

        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: search
        )
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 10), .completed)
        XCTAssertTrue(app.buttons["bailey.emptyState.addFolder"].exists)
    }
}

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
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            workspace.spaces-enabled = true
            shortcuts.add-ssh-items = "control+command+j"
            shortcuts.show-files = "control+command+u"
            """)
        let marker = try fixture.file("project/README.md", text: "test project")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root, project: marker.deletingLastPathComponent())
        let panel = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        XCTAssertTrue(panel.waitForExistence(timeout: 15))
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        app.typeKey("j", modifierFlags: [.control, .command])
        let shortcutPicker = WorkspaceUITestSupport.element("bailey.sshFolderPicker.dismiss", in: app)
        XCTAssertTrue(shortcutPicker.waitForExistence(timeout: 15))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(shortcutPicker.waitForNonExistence(timeout: 10))
        app.typeKey("u", modifierFlags: [.control, .command])
        if !panel.exists {
            app.typeKey("u", modifierFlags: [.control, .command])
        }
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.projects.addPicker", in: app).exists)
        XCTAssertFalse(app.windows.firstMatch.buttons["Settings"].exists)
        panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).rightClick()
        let blankMenu = app.menus.matching(identifier: "bailey.files.blank.menu").firstMatch
        let local = blankMenu.menuItems["Add Projects…"]
        XCTAssertTrue(local.waitForExistence(timeout: 5), "The empty area must open the Projects context menu")
        XCTAssertFalse(blankMenu.menuItems["New Space…"].exists)
        local.click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 15))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(app.sheets.firstMatch.waitForNonExistence(timeout: 10))

        let project = app.buttons.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        project.rightClick()
        XCTAssertTrue(app.menuItems["Close Project"].firstMatch.waitForExistence(timeout: 5))
        let rootMenu = app.menus.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertFalse(rootMenu.menuItems["Add SSH Files or Projects…"].exists)
        XCTAssertFalse(rootMenu.menuItems["Add Projects…"].exists)
        XCTAssertFalse(rootMenu.menuItems["New Space…"].exists)
        app.typeKey(.escape, modifierFlags: [])
        panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).rightClick()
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

    func testFilesBlankAreaMenuCoversBottomClearanceWithoutStealingRowMenus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let file = try fixture.file("project/README.md", text: "unchanged")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let panel = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        let root = window.buttons.matching(identifier: "bailey.project.row").firstMatch
        let switcher = WorkspaceUITestSupport.spacePicker(in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertTrue(switcher.waitForExistence(timeout: 5))
        let disclosure = window.buttons.matching(identifier: "bailey.project.disclosure").firstMatch
        disclosure.click()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertGreaterThan(panel.frame.maxY - root.frame.maxY, 40)
        let y = switcher.frame.midY
        let x = (panel.frame.minX + switcher.frame.minX) / 2
        XCTAssertGreaterThan(x - panel.frame.minX, 8)
        let bottom = window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: x - window.frame.minX, dy: y - window.frame.minY))
        func assertBlankMenu(_ coordinate: XCUICoordinate, controlClick: Bool = false,
                             file: StaticString = #filePath, line: UInt = #line) {
            if controlClick { XCUIElement.perform(withKeyModifiers: .control) { coordinate.click() } }
            else { coordinate.rightClick() }
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                app.menuItems.matching(identifier: "Add Projects…").allElementsBoundByIndex.contains(where: \.isHittable)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed,
                "Visible blank area must show project creation menu", file: file, line: line)
            let blankMenu = app.menus.matching(identifier: "bailey.files.blank.menu").firstMatch
            XCTAssertTrue(blankMenu.menuItems["Add SSH Files or Projects…"].exists)
            XCTAssertFalse(blankMenu.menuItems["New Space…"].exists)
            XCTAssertFalse(blankMenu.menuItems["Edit Space…"].exists)
            XCTAssertFalse(app.menuItems.matching(identifier: "Close Project").allElementsBoundByIndex.contains(where: \.isHittable))
            app.typeKey(.escape, modifierFlags: [])
        }
        assertBlankMenu(bottom)
        assertBlankMenu(panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)), controlClick: true)
        root.rightClick()
        XCTAssertTrue(app.menus.matching(identifier: "bailey.project.row").firstMatch.menuItems["Close Project"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuItems.matching(identifier: "New Space…").allElementsBoundByIndex.contains(where: \.isHittable))
        app.typeKey(.escape, modifierFlags: [])
        disclosure.click()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in Finder"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuItems.matching(identifier: "New Space…").allElementsBoundByIndex.contains(where: \.isHittable))
        app.typeKey(.escape, modifierFlags: [])
        let space = WorkspaceUITestSupport.spaceOptions(in: window).firstMatch
        space.rightClick()
        XCTAssertTrue(app.menuItems["Edit Space…"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.menuItems.matching(identifier: "New Space…").allElementsBoundByIndex.contains(where: \.isHittable))
        XCTAssertFalse(app.menuItems.matching(identifier: "Add Projects…").allElementsBoundByIndex.contains(where: \.isHittable))
        XCTAssertFalse(app.menuItems.matching(identifier: "Add SSH Files or Projects…").allElementsBoundByIndex.contains(where: \.isHittable))
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(space))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "unchanged")
    }

    func testFilesBlankMenuWorksInAnEmptyWindowWithoutSpaces() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = false\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                   clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let panel = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        XCTAssertFalse(window.buttons.matching(identifier: "bailey.project.row").firstMatch.exists)
        XCTAssertFalse(WorkspaceUITestSupport.spacePicker(in: window).exists)
        let menu = app.menus.matching(identifier: "bailey.files.blank.menu").firstMatch
        for point in [CGVector(dx: 0.1, dy: 0.1), CGVector(dx: 0.9, dy: 0.95)] {
            panel.coordinate(withNormalizedOffset: point).rightClick()
            XCTAssertTrue(menu.menuItems["Add Projects…"].waitForExistence(timeout: 5))
            XCTAssertTrue(menu.menuItems["Add SSH Files or Projects…"].exists)
            XCTAssertFalse(menu.menuItems["New Space…"].exists)
            app.typeKey(.escape, modifierFlags: [])
        }
        panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).rightClick()
        XCTAssertTrue(menu.menuItems["Add Projects…"].waitForExistence(timeout: 5))
        menu.menuItems["Add Projects…"].click()
        XCTAssertTrue(window.sheets.firstMatch.waitForExistence(timeout: 10))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(window.sheets.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(window.buttons.matching(identifier: "bailey.project.row").firstMatch.exists)
    }

    func testFilesBlankMenuRemainsReachableAfterScrollingLongFileTree() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let files = try (1...100).map { try fixture.file(String(format: "project/file-%03d.txt", $0), text: "fixture") }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
            project: files[0].deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let panel = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        let switcher = WorkspaceUITestSupport.spacePicker(in: window)
        let first = WorkspaceUITestSupport.fileRow(files[0], in: window)
        let last = WorkspaceUITestSupport.fileRow(files[99], in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(switcher.waitForExistence(timeout: 5))
        first.click()
        panel.scroll(byDeltaX: 0, deltaY: -10000)
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.exists && last.isHittable && last.frame.maxY <= switcher.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 10), .completed)
        let x = (panel.frame.minX + switcher.frame.minX) / 2
        let y = (last.frame.maxY + switcher.frame.minY) / 2
        XCTAssertGreaterThan(y - last.frame.maxY, 1)
        let menu = app.menus.matching(identifier: "bailey.files.blank.menu").firstMatch
        window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: x - window.frame.minX, dy: y - window.frame.minY)).rightClick()
        XCTAssertTrue(menu.menuItems["Add Projects…"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        last.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in Finder"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(menu.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(try String(contentsOf: files[99], encoding: .utf8), "fixture")
    }

    func testMoveProjectBetweenSpacesFromBothNativeContextMenus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("alpha/README.md", text: "unchanged\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                   project: file.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let workspace = app.windows.firstMatch
        let project = workspace.buttons.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        func visibleMenuItem(_ title: String) -> XCUIElement? {
            app.menuItems.matching(identifier: title).allElementsBoundByIndex.first(where: \.isHittable)
        }
        func destination(_ title: String, evidence: String) throws -> XCUIElement {
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                visibleMenuItem(title) != nil
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
            let item = try XCTUnwrap(visibleMenuItem(title))
            let screenshot = XCTAttachment(screenshot: item.screenshot())
            screenshot.name = evidence
            screenshot.lifetime = .keepAlways
            add(screenshot)
            return item
        }
        let original = WorkspaceUITestSupport.spaceOptions(in: workspace).firstMatch
        let originalName = original.label
        XCTAssertFalse(originalName.isEmpty)

        original.rightClick()
        let create = app.menuItems["New Space…"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.click()
        let settings = WorkspaceUITestSupport.settingsWindow(in: app)
        let name = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Dog Park")
        app.typeKey(.return, modifierFlags: [])
        settings.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(original))
        XCTAssertTrue(project.exists)

        project.rightClick()
        let move = app.menuItems["Move to Space"].firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        move.hover()
        let park = try destination("Dog Park", evidence: "Move to Space icon from Projects")
        XCTAssertNil(visibleMenuItem(originalName))
        park.click()
        let parkTab = WorkspaceUITestSupport.spaceTab("Dog Park", in: workspace)
        XCTAssertTrue(parkTab.waitForExistence(timeout: 5))
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(parkTab))
        XCTAssertTrue(project.exists)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        if !name.exists {
            let parkRow = settings.buttons.matching(identifier: "bailey.settings.spaceRow")
                .matching(NSPredicate(format: "label CONTAINS %@", "Dog Park")).firstMatch
            XCTAssertTrue(parkRow.waitForExistence(timeout: 5))
            parkRow.click()
        }
        let membership = settings.descendants(matching: .any)
            .matching(identifier: "bailey.settings.spaceProject").firstMatch
        XCTAssertTrue(membership.waitForExistence(timeout: 5))
        membership.rightClick()
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        move.hover()
        let originalTarget = try destination(originalName, evidence: "Move to Space icon from Settings")
        XCTAssertNil(visibleMenuItem("Dog Park"))
        originalTarget.click()
        XCTAssertTrue(membership.waitForNonExistence(timeout: 5))
        settings.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(project.waitForExistence(timeout: 5))
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(
            WorkspaceUITestSupport.spaceTab(originalName, in: workspace)))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "unchanged\n")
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

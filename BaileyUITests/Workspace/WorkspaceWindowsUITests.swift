import AppKit
import XCTest

@MainActor
final class WorkspaceWindowsUITests: XCTestCase {
    func testWindowAndFixedOpenFileShortcutsPreserveSheetOwnership() throws {
        continueAfterFailure = false
        let project = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let file = try project.file("configured-open-file.txt", text: "open in owning window\n")
        _ = try home.file(".config/bailey-dev/config.toml", text: """
            shortcuts.new-window = "control+command+n"
            shortcuts.open-file = "control+command+i"
            shortcuts.add-projects = "control+command+j"
            shortcuts.new-terminal = "control+command+t"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root, project: project.root
        )
        let first = app.windows.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let firstIdentifier = first.identifier
        app.typeKey("n", modifierFlags: [.shift, .command])
        XCTAssertEqual(app.windows.count, 1)
        app.typeKey("n", modifierFlags: [.control, .command])
        let created = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == 2"), object: app.windows
        )
        XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 12), .completed)
        let second = app.windows.firstMatch
        XCTAssertTrue(second.buttons["bailey.emptyState.addFolder"].waitForExistence(timeout: 12))

        app.typeKey("j", modifierFlags: [.control, .command])
        XCTAssertTrue(second.sheets.firstMatch.waitForExistence(timeout: 12))
        XCTAssertFalse(app.windows.element(boundBy: 1).sheets.firstMatch.exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(second.sheets.firstMatch.waitForNonExistence(timeout: 10))

        // The retired override cannot open a picker in either window.
        app.typeKey("i", modifierFlags: [.control, .command])
        XCTAssertFalse(second.sheets.firstMatch.waitForExistence(timeout: 1))
        let owner = app.windows.matching(identifier: firstIdentifier).allElementsBoundByIndex
            .first { !$0.buttons["bailey.emptyState.addFolder"].exists }
        let projectWindow = try XCTUnwrap(owner ?? app.windows.allElementsBoundByIndex
            .first { !$0.buttons["bailey.emptyState.addFolder"].exists })
        projectWindow.click()
        let row = projectWindow.buttons.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        projectWindow.descendants(matching: .any).matching(identifier: "bailey.files.projects").firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).rightClick()
        XCTAssertTrue(app.menuItems["Add Projects…"].firstMatch.waitForExistence(timeout: 8))
        app.typeKey("j", modifierFlags: [.control, .command])
        XCTAssertTrue(projectWindow.sheets.firstMatch.waitForExistence(timeout: 12))
        XCTAssertEqual(app.windows.allElementsBoundByIndex.filter { $0.sheets.firstMatch.exists }.count, 1)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(projectWindow.sheets.firstMatch.waitForNonExistence(timeout: 10))
        app.typeKey("i", modifierFlags: [.control, .command])
        XCTAssertFalse(projectWindow.sheets.firstMatch.waitForExistence(timeout: 1))
        app.typeKey("o", modifierFlags: .command)
        try WorkspaceUITestSupport.choose(file, in: app, window: projectWindow)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: projectWindow).waitForExistence(timeout: 15))
        XCTAssertFalse(app.windows.allElementsBoundByIndex.contains { $0.sheets.firstMatch.exists })

        let terminals = projectWindow.buttons.matching(identifier: "bailey.tab.terminal")
        let previousCount = terminals.count
        app.typeKey("t", modifierFlags: .command)
        XCTAssertEqual(terminals.count, previousCount)
        app.typeKey("t", modifierFlags: [.control, .command])
        let openedTerminal = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == %d", previousCount + 1), object: terminals
        )
        XCTAssertEqual(XCTWaiter.wait(for: [openedTerminal], timeout: 12), .completed)
        let marker = project.root.appendingPathComponent("custom-terminal-marker")
        app.typeText("printf bailey > '\(marker.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let shellReceivedInput = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: marker, encoding: .utf8)) == "bailey"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shellReceivedInput], timeout: 15), .completed)
    }

    func testTwoEmptyWindowsHaveIndependentNativeLifecycle() throws {
        let app = try WorkspaceUITestSupport.launch(in: self)

        XCTAssertTrue(app.buttons["bailey.emptyState.addFolder"].exists)
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.windows.element(boundBy: 1).waitForExistence(timeout: 15),
                      "Command-Shift-N must open a second real application window")
        XCTAssertEqual(app.windows.count, 2)
        XCTAssertTrue(app.buttons.matching(identifier: "bailey.emptyState.addFolder").count >= 2)

        app.windows.firstMatch.buttons["_XCUI:CloseWindow"].click()
        let oneWindow = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == 1"), object: app.windows
        )
        XCTAssertEqual(XCTWaiter.wait(for: [oneWindow], timeout: 10), .completed)
        XCTAssertTrue(app.buttons["bailey.emptyState.addFolder"].exists)
    }

    func testNativeFileCloseUsesKeyWindowAndKeepsTabUndo() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("owner/keep-in-owner.txt", text: "original bytes\n")
        let folder = file.deletingLastPathComponent()
        let original = try Data(contentsOf: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: folder)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let owner = app.windows.matching(identifier: window.identifier).firstMatch
        owner.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: owner)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: owner)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        try WorkspaceUITestSupport.clickVisible(tab, in: owner)

        // Neither an open panel nor Settings can send Close to the background editor.
        app.typeKey("o", modifierFlags: .command)
        let sheet = owner.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 12))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.exists && owner.exists)
        if sheet.exists { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.state, .runningForeground, "Bailey Dev must own the keyboard after dismissing its sheet")

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12), owner.debugDescription)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        XCTAssertTrue(tab.exists && owner.exists)

        app.typeKey("n", modifierFlags: [.command, .shift])
        let empty = app.windows.containing(.button, identifier: "bailey.emptyState.addFolder").firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 12))
        let emptyWindow = app.windows.matching(identifier: empty.identifier).firstMatch
        let blank = emptyWindow.buttons["bailey.tab.blank"]
        XCTAssertTrue(blank.waitForExistence(timeout: 10))
        app.typeKey("o", modifierFlags: .command)
        let emptyPicker = emptyWindow.sheets.firstMatch
        XCTAssertTrue(emptyPicker.waitForExistence(timeout: 10), "Open File must work without a project")
        XCTAssertFalse(owner.sheets.firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(emptyPicker.waitForNonExistence(timeout: 10))
        try WorkspaceUITestSupport.visibleDockTabPoint(blank, id: "bailey.tab.blank", in: emptyWindow).click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(blank.waitForNonExistence(timeout: 10))
        XCTAssertTrue(emptyWindow.exists, "Close acts on the active Dock target before the window")
        emptyWindow.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(emptyWindow.waitForNonExistence(timeout: 10))
        XCTAssertTrue(tab.exists && owner.exists)

        try WorkspaceUITestSupport.clickVisible(tab, in: owner)
        let editor = owner.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let directoryMode = try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: folder.path)[.posixPermissions])
        defer { try? FileManager.default.setAttributes([.posixPermissions: directoryMode], ofItemAtPath: folder.path) }
        // Protect only this isolated fixture, forcing the existing atomic save to fail.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        editor.click()
        editor.typeText("DIRTY_CLOSE")
        app.typeKey("w", modifierFlags: .command)
        let decision = owner.sheets.firstMatch
        XCTAssertTrue(decision.buttons["Cancel"].waitForExistence(timeout: 12))
        decision.buttons["Cancel"].click()
        XCTAssertTrue(decision.waitForNonExistence(timeout: 10))
        XCTAssertTrue(tab.exists && ((editor.value as? String)?.contains("DIRTY_CLOSE") == true))
        XCTAssertEqual(try Data(contentsOf: file), original)

        try FileManager.default.setAttributes([.posixPermissions: directoryMode], ofItemAtPath: folder.path)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 12))
        XCTAssertTrue(owner.exists, "The same native item closes a Dock tab before the window")
        let saved = try Data(contentsOf: file)
        XCTAssertTrue(String(decoding: saved, as: UTF8.self).contains("DIRTY_CLOSE"))
        app.typeKey("t", modifierFlags: [.command, .shift])
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        XCTAssertEqual(try Data(contentsOf: file), saved)

        owner.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(owner.waitForNonExistence(timeout: 12),
                      "The standard red button still closes the whole window")
    }

    func testNativeWindowMenuRetainsArrangementAcrossWindowChanges() throws {
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)

        for step in 0..<3 {
            app.menuBarItems["Window"].click()
            let menu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
                $0.menuItems["Bring All to Front"].exists
            })
            let originalCount = menu.menuItems.count
            for _ in 0..<10 {
                menu.menuItems["Bring All to Front"].hover()
                XCTAssertEqual(menu.menuItems.count, originalCount,
                               "Native Window menu must not change size while tracking")
                XCTAssertTrue(menu.menuItems["Move & Resize"].exists,
                              "The Window menu must retain macOS arrangement commands while open")
                XCTAssertTrue(menu.menuItems["Full Screen Tile"].exists,
                              "Window arrangement items must not disappear during menu tracking")
            }
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

            if step == 0 {
                app.typeKey("n", modifierFlags: [.command, .shift])
                XCTAssertTrue(app.windows.element(boundBy: 1).waitForExistence(timeout: 15),
                              "Creating a native window is asynchronous")
                XCTAssertEqual(app.windows.count, 2)
            } else if step == 1 {
                app.typeKey("`", modifierFlags: .command)
            }
        }
    }

    func testNativeWindowListNamesAllProjectsAndSwitchesTheActualWindow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("Alpha/readme.txt", text: "alpha\n").deletingLastPathComponent()
        let bravo = try fixture.file("Bravo 中文/readme.txt", text: "bravo\n").deletingLastPathComponent()
        let charlie = try fixture.file("Charlie/readme.txt", text: "charlie\n").deletingLastPathComponent()
        let delta = try fixture.file("Delta/readme.txt", text: "delta\n").deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: alpha,
                                                    clipboardIsReadOnly: true)
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        XCTAssertTrue(bundle.path.contains("DerivedData-Dev/Build/Products/Debug/"))
        func openProjects(_ urls: [URL]) {
            let opened = expectation(description: "Native folder-open event")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.open(urls, withApplicationAt: bundle, configuration: configuration) { _, error in
                XCTAssertNil(error)
                opened.fulfill()
            }
            XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)
        }
        let firstTitle = "Alpha · Bravo 中文"
        let secondTitle = "Charlie · Delta"
        openProjects([bravo])
        XCTAssertTrue(app.windows[firstTitle].waitForExistence(timeout: 15))
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.windows.element(boundBy: 1).waitForExistence(timeout: 15))
        openProjects([charlie, delta])
        XCTAssertTrue(app.windows[secondTitle].waitForExistence(timeout: 15))
        XCTAssertEqual(app.windows.count, 2)
        func openWindowMenu() throws -> XCUIElement {
            app.menuBarItems["Window"].click()
            let menu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
                $0.menuItems["Bring All to Front"].exists
            })
            XCTAssertTrue(menu.menuItems["Move & Resize"].exists)
            XCTAssertTrue(menu.menuItems["Full Screen Tile"].exists)
            XCTAssertTrue(menu.menuItems[firstTitle].exists)
            XCTAssertTrue(menu.menuItems[secondTitle].exists)
            return menu
        }
        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
        let secondMenu = try openWindowMenu()
        capture("Window menu - second selected")
        secondMenu.menuItems[firstTitle].click()
        XCTAssertEqual(app.windows.firstMatch.title, firstTitle)
        app.typeKey("1", modifierFlags: [.command, .option])
        let firstMenu = try openWindowMenu()
        capture("Window menu - first selected after project switch")
        firstMenu.menuItems[secondTitle].click()
        XCTAssertEqual(app.windows.firstMatch.title, secondTitle)
        let reopened = try openWindowMenu()
        reopened.menuItems[firstTitle].click()
        XCTAssertEqual(app.windows.firstMatch.title, firstTitle)
        XCTAssertEqual(app.windows.count, 2)
        app.windows[firstTitle].buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(app.windows[firstTitle].waitForNonExistence(timeout: 12))
        app.menuBarItems["Window"].click()
        XCTAssertFalse(app.menuItems[firstTitle].exists)
        XCTAssertTrue(app.menuItems[secondTitle].exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
    }

    func testCancelingFolderPickerDoesNotCreateAnEmptyProject() throws {
        let app = try WorkspaceUITestSupport.launch(in: self)

        app.buttons["bailey.emptyState.addFolder"].click()
        XCTAssertTrue(app.sheets.firstMatch.waitForExistence(timeout: 15))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(app.buttons["bailey.emptyState.addFolder"].waitForExistence(timeout: 10),
                      "Cancel must leave the original empty workspace unchanged")
    }

    func testLaunchServicesOpensAndReusesFilesInTheExistingDevWindow() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("incoming.swift", text: "let external = true\n")
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/document.docx")
        let word = fixture.root.appendingPathComponent("中文 🧪.DOCX")
        try FileManager.default.copyItem(at: source, to: word)
        let nested = try fixture.file("nested/deep.md", text: "# hello\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        WorkspaceUITestSupport.element("bailey.dock.git", in: app).click()
        let originalWindowCount = app.windows.count
        let bundle = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev")
                .compactMap(\.bundleURL).first,
            "Only the isolated Bailey Dev instance may receive system file-open events"
        )
        XCTAssertTrue(bundle.path.contains("DerivedData-Dev/Build/Products/Debug/"),
                      "A Launch Services test may never target the installed Bailey")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([file], withApplicationAt: bundle, configuration: config) {
            _, error in XCTAssertNil(error, "Launch Services should deliver an actual file URL")
        }
        let window = app.windows.firstMatch
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window)
            .waitForExistence(timeout: 20),
            "An Apple Event must create a real file tab in the current project")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, "let external = true\n")

        // The narrow Dock strip can scroll Git outside the AX viewport.
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 10))
        NSWorkspace.shared.open([file], withApplicationAt: bundle, configuration: config) {
            _, error in XCTAssertNil(error, "A repeated system open must reach the same Dev app")
        }
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1,
                       "Repeated system opens must reuse the existing buffer")
        NSWorkspace.shared.open([nested, word], withApplicationAt: bundle, configuration: config) {
            _, error in XCTAssertNil(error, "System batch-open must deliver both file URLs")
        }
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(word, in: window)
            .waitForExistence(timeout: 15))
        let reader = window.descendants(matching: .any).matching(identifier: "bailey.word.preview").firstMatch
        XCTAssertTrue(reader.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "PAGE-1-START", "PAGE-1-START"
        )).firstMatch.waitForExistence(timeout: 15), "The system batch must open the Word body inside Bailey")
        XCTAssertFalse(window.buttons["Open in Another Application"].exists)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(nested, in: window)
            .waitForExistence(timeout: 15))
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 3,
                       "One system batch must open each new file exactly once")
        XCTAssertEqual(app.windows.count, originalWindowCount,
                       "External document opening must not create an additional workspace window")
        XCTAssertEqual(try Data(contentsOf: file), Data("let external = true\n".utf8))
        XCTAssertEqual(try Data(contentsOf: word), try Data(contentsOf: source))
        XCTAssertEqual(try Data(contentsOf: nested), Data("# hello\n".utf8))
    }

    func testLaunchServicesReusesTheOriginalFileOwnerAcrossWindows() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let a = try fixture.file("owner-a/shared.swift", text: "file A\n")
        let b = try fixture.file("owner-b/other.swift", text: "file B\n")
        let folderA = fixture.root.appendingPathComponent("owner-a", isDirectory: true)
        let folderB = fixture.root.appendingPathComponent("owner-b", isDirectory: true)
        let app = try WorkspaceUITestSupport.launch(in: self, project: folderA)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let ownerWindow = try XCTUnwrap(window(containing: a, in: app))
        let rowA = WorkspaceUITestSupport.fileRow(a, in: ownerWindow)
        XCTAssertTrue(rowA.waitForExistence(timeout: 20))
        rowA.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(a, in: ownerWindow)
            .waitForExistence(timeout: 15))

        app.typeKey("n", modifierFlags: [.command, .shift])
        let emptyWindow = try XCTUnwrap(app.windows.allElementsBoundByIndex.first {
            $0.buttons["bailey.emptyState.addFolder"].exists
        })
        let receiverWindow = app.windows.matching(identifier: emptyWindow.identifier).firstMatch
        try WorkspaceUITestSupport.addFolder(folderB, to: app, in: receiverWindow)
        let rowB = WorkspaceUITestSupport.fileRow(b, in: receiverWindow)
        XCTAssertTrue(rowB.waitForExistence(timeout: 20))
        rowB.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(b, in: receiverWindow).waitForExistence(timeout: 10))
        let receiverTabCount = receiverWindow.buttons.matching(identifier: "bailey.tab.file").count
        XCTAssertNotEqual(ownerWindow.identifier, receiverWindow.identifier,
                          "The fixture must establish distinct windows before the Apple Event")

        let bundle = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev")
                .compactMap(\.bundleURL).first
        )
        XCTAssertTrue(bundle.path.contains("DerivedData-Dev/Build/Products/Debug/"))
        let eventDelivered = expectation(description: "Launch Services delivered the existing file")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([a], withApplicationAt: bundle, configuration: config) {
            _, error in
            XCTAssertNil(error)
            eventDelivered.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [eventDelivered], timeout: 15), .completed)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(a, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15),
            "System file-open must reactivate the owning window, not the receiving project")
        // Keep both windows pinned by AX identifier: index queries change when
        // Launch Services raises the owning window.
        XCTAssertNotEqual(ownerWindow.identifier, receiverWindow.identifier)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(a, in: ownerWindow).exists)
        XCTAssertEqual(ownerWindow.buttons.matching(identifier: "bailey.tab.file").count, 1)
        XCTAssertEqual(receiverWindow.buttons.matching(identifier: "bailey.tab.file").count,
                       receiverTabCount, "The receiving window must not gain the other window's file")
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(a, in: receiverWindow).exists)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(b, in: receiverWindow).exists)
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "file A\n")
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "file B\n")
    }

    func testNativeFolderPickersStayInsideTheirOwningWindows() throws {
        let app = try WorkspaceUITestSupport.launch(in: self)
        let firstID = app.windows.firstMatch.identifier
        let first = app.windows.matching(identifier: firstID).firstMatch

        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertEqual(app.windows.count, 2)
        let newID = try XCTUnwrap(app.windows.allElementsBoundByIndex
            .first(where: { $0.identifier != firstID })?.identifier)
        let second = app.windows.matching(identifier: newID).firstMatch
        XCTAssertNotEqual(first.identifier, second.identifier)

        for (owner, other) in [(second, first), (first, second)] {
            activate(owner, in: app)
            let add = owner.buttons["bailey.emptyState.addFolder"]
            XCTAssertTrue(add.waitForExistence(timeout: 15))
            add.click()
            XCTAssertTrue(owner.sheets.firstMatch.waitForExistence(timeout: 15))
            XCTAssertFalse(other.sheets.firstMatch.exists,
                           "Native folder picker must never attach to another workspace window")
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            XCTAssertTrue(owner.sheets.firstMatch.waitForNonExistence(timeout: 10))
            XCTAssertTrue(add.exists, "Cancel must not add a project")
        }
        XCTAssertEqual(app.windows.count, 2)
    }

    func testNativeWindowCloseAndRelaunchRestoreTheSameFileAndBytes() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("restored/sample.swift", text: "let restored = true\n")
        let folder = fixture.root.appendingPathComponent("restored", isDirectory: true)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: folder
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let ownerID = app.windows.firstMatch.identifier
        let owner = app.windows.matching(identifier: ownerID).firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: owner)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.doubleClick()
        let editor = owner.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let originalBytes = try Data(contentsOf: file)
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertEqual(app.windows.count, 2)
        let otherID = try XCTUnwrap(app.windows.allElementsBoundByIndex
            .first(where: { $0.identifier != owner.identifier })?.identifier)
        let other = app.windows.matching(identifier: otherID).firstMatch
        try WorkspaceUITestSupport.addFolder(folder, to: app, in: other)
        other.descendants(matching: .any)
            .matching(identifier: "bailey.dock.files").firstMatch.click()
        let otherRow = WorkspaceUITestSupport.fileRow(file, in: other)
        XCTAssertTrue(otherRow.waitForExistence(timeout: 15))
        otherRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: other).waitForExistence(timeout: 15))

        app.typeKey("`", modifierFlags: .command)
        editor.click()
        editor.typeText("RESTORED_MARKER")
        XCTAssertTrue((editor.value as? String)?.contains("RESTORED_MARKER") == true)
        XCTAssertEqual(try Data(contentsOf: file), originalBytes,
                       "The native edit must still be unsaved before window closure")

        // A native close must save pending edits and the Bailey session snapshot;
        // terminate() alone is not a normal Quit.
        let close = owner.buttons["_XCUI:CloseWindow"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        close.click()
        XCTAssertTrue(owner.waitForNonExistence(timeout: 12))
        XCTAssertEqual(app.windows.count, 1)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: other).exists)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8))?.contains("RESTORED_MARKER") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                       "Closing a dirty native window must persist the new disk bytes")
        let savedBytes = try Data(contentsOf: file)
        other.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(other.waitForNonExistence(timeout: 12))
        XCTAssertEqual(app.windows.count, 0)
        app.terminate()
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15),
                      "Relaunch must restore the native window without a test-created fallback")
        XCTAssertEqual(app.windows.count, 1)
        let restoredWindow = app.windows.firstMatch
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: restoredWindow)
            .waitForExistence(timeout: 20), "The restored session must retain its file tab")
        XCTAssertTrue(restoredWindow.textViews.firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue((restoredWindow.textViews.firstMatch.value as? String)?
            .contains("RESTORED_MARKER") == true)
        XCTAssertEqual(try Data(contentsOf: file), savedBytes)

        // A restored window must keep native titlebar behavior, not only its tabs.
        let separators = restoredWindow.otherElements
            .matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.sorted { $0.frame.midX < $1.frame.midX }
        XCTAssertEqual(separators.count, 2)
        let middleX = (separators[0].frame.midX + separators[1].frame.midX) / 2
        WorkspaceUITestSupport.fileTab(file, in: restoredWindow).hover()
        let beforeZoom = restoredWindow.frame
        restoredWindow.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: middleX - beforeZoom.minX, dy: 19)
        ).doubleClick()
        let zoomed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = restoredWindow.frame
            return abs(frame.width - beforeZoom.width) > 40
                || abs(frame.height - beforeZoom.height) > 40
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [zoomed], timeout: 10), .completed,
                       "Restored Dock blank header must still perform the native double-click")
    }

    func testSystemPanelMenuUsesOnlyTheActualKeyWindow() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("window-a/panel-a.txt", text: "window A bytes\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: file.deletingLastPathComponent(),
            clipboardIsReadOnly: true
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let firstID = app.windows.firstMatch.identifier
        let windowA = app.windows.matching(identifier: firstID).firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: windowA)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: windowA)
            .waitForExistence(timeout: 12))

        app.typeKey("n", modifierFlags: [.command, .shift])
        let secondID = try XCTUnwrap(app.windows.allElementsBoundByIndex
            .first(where: { $0.identifier != firstID })?.identifier)
        let windowB = app.windows.matching(identifier: secondID).firstMatch
        XCTAssertNotEqual(windowA.identifier, windowB.identifier)
        activate(windowB, in: app)
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Tabs"].hover()
        let emptyMenu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems["Next Tab"].exists
        })
        XCTAssertFalse(emptyMenu.menuItems[file.lastPathComponent].exists,
                       "An empty key window must not expose another window's tab")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        activate(windowA, in: app)
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Tabs"].hover()
        let menu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems[file.lastPathComponent].exists
        })
        menu.menuItems[file.lastPathComponent].click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: windowA).isSelected)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "window A bytes\n")
    }

    func testKeyboardFocusAndPaletteRestorationStayWithTheOwningWindow() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let firstA = try fixture.file("window-a/a-first.swift", text: "first A\n")
        let secondA = try fixture.file("window-a/b-second.swift", text: "second A\n")
        let firstB = try fixture.file("window-b/a-first.swift", text: "first B\n")
        let secondB = try fixture.file("window-b/b-second.swift", text: "second B\n")
        let folderA = fixture.root.appendingPathComponent("window-a", isDirectory: true)
        let folderB = fixture.root.appendingPathComponent("window-b", isDirectory: true)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en")

        try WorkspaceUITestSupport.addFolder(folderA, to: app)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let windowA = try XCTUnwrap(window(containing: secondA, in: app))
        let rowA = WorkspaceUITestSupport.fileRow(secondA, in: windowA)
        XCTAssertTrue(rowA.waitForExistence(timeout: 20))
        rowA.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(secondA, in: windowA)
            .waitForExistence(timeout: 15))
        var editorA = windowA.textViews.firstMatch
        XCTAssertTrue(editorA.waitForExistence(timeout: 15))
        editorA.click()
        editorA.typeText("WINDOW_A_MARKER")
        XCTAssertTrue((editorA.value as? String)?.contains("WINDOW_A_MARKER") == true)
        let firstABytes = try Data(contentsOf: firstA)

        // Creating a second window makes A resign key status and autosave its buffer.
        app.typeKey("n", modifierFlags: [.command, .shift])
        waitForMarker("WINDOW_A_MARKER", in: secondA)
        let savedA = try Data(contentsOf: secondA)
        XCTAssertEqual(workspaceWindowCount(in: app), 2)
        let unboundEmpty = try XCTUnwrap(app.windows.allElementsBoundByIndex.first {
            $0.buttons["bailey.emptyState.addFolder"].exists
        })
        let emptyWindow = app.windows.matching(identifier: unboundEmpty.identifier).firstMatch
        try WorkspaceUITestSupport.addFolder(folderB, to: app, in: emptyWindow)
        emptyWindow.descendants(matching: .any)
            .matching(identifier: "bailey.dock.files").firstMatch.click()

        let windowB = try XCTUnwrap(window(containing: secondB, in: app))
        XCTAssertNotEqual(windowA.identifier, windowB.identifier,
                          "A and B must be separate native windows")
        let rowB = WorkspaceUITestSupport.fileRow(secondB, in: windowB)
        XCTAssertTrue(rowB.waitForExistence(timeout: 20))
        rowB.doubleClick()
        var editorB = windowB.textViews.firstMatch
        XCTAssertTrue(editorB.waitForExistence(timeout: 15))
        editorB.click()
        editorB.typeText("WINDOW_B_MARKER")
        XCTAssertTrue((editorB.value as? String)?.contains("WINDOW_B_MARKER") == true)
        XCTAssertEqual(try Data(contentsOf: secondA), savedA,
                       "Typing in the second window must not edit the background window")
        XCTAssertEqual(try Data(contentsOf: firstA), firstABytes)

        editorB = windowB.textViews.firstMatch
        editorB.click()
        app.typeKey("p", modifierFlags: .command)
        let searchB = windowB.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(searchB.waitForExistence(timeout: 10))
        searchB.typeText("File Manager")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertFalse(windowB.textFields["bailey.commandPalette.search"].waitForExistence(timeout: 5),
                       "Selecting File Manager must close the palette in this window")
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(firstB, in: windowB)
            .waitForExistence(timeout: 15),
            "The second window's restored Files focus must open its own first file")
        waitForMarker("WINDOW_B_MARKER", in: secondB)
        let savedB = try Data(contentsOf: secondB)
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(firstA, in: windowA).exists,
                       "Keyboard navigation in the second window must not open a file in the first")
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(secondA, in: windowA).exists)
        XCTAssertEqual(try Data(contentsOf: secondA), savedA)

        // A is behind B. Cycle native windows until A is actually frontmost.
        activate(windowA, in: app)
        editorA = windowA.textViews.firstMatch
        XCTAssertTrue((editorA.value as? String)?.contains("WINDOW_A_MARKER") == true)
        editorA.click()
        editorA = windowA.textViews.firstMatch
        app.typeKey("p", modifierFlags: .command)
        let searchA = windowA.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(searchA.waitForExistence(timeout: 10))
        searchA.typeText("File Manager")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertFalse(windowA.textFields["bailey.commandPalette.search"].waitForExistence(timeout: 5),
                       "Selecting File Manager must close the palette in this window")
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(firstA, in: windowA)
            .waitForExistence(timeout: 15),
            "The first window must regain its own Files keyboard focus")
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(firstB, in: windowB).exists)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(secondB, in: windowB).exists)
        XCTAssertEqual(try Data(contentsOf: secondB), savedB,
                       "Keyboard navigation in the first window must not change the second")
        XCTAssertEqual(try Data(contentsOf: firstB), Data("first B\n".utf8))
        XCTAssertEqual(workspaceWindowCount(in: app), 2)
    }

    func testBrowserAddressCommandsFollowTheNativeKeyWindow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let fileA = try fixture.file("browser-a/unchanged.txt", text: "window A bytes\n")
        let fileB = try fixture.file("browser-b/unchanged.txt", text: "window B bytes\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fileA.deletingLastPathComponent(),
            clipboardIsReadOnly: true
        )
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let firstWindow = app.windows.firstMatch
        let windowA = app.windows.matching(identifier: firstWindow.identifier).firstMatch
        let browserMenu = app.menuItems["New Browser Tab"]
        XCTAssertTrue(browserMenu.waitForExistence(timeout: 10))
        browserMenu.click()
        let addressA = windowA.textFields["Search or enter website name"]
        XCTAssertTrue(addressA.waitForExistence(timeout: 15))

        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertEqual(app.windows.count, 2)
        let empty = try XCTUnwrap(app.windows.allElementsBoundByIndex.first {
            $0.buttons["bailey.emptyState.addFolder"].exists
        })
        let emptyWindow = app.windows.matching(identifier: empty.identifier).firstMatch
        XCTAssertEqual(app.windows.firstMatch.identifier, emptyWindow.identifier)

        // Browser address focus does not depend on the folder picker. Deliver
        // only the fixture folder to the already-running isolated Dev process.
        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev"
        )
        XCTAssertEqual(running.count, 1)
        let dev = try XCTUnwrap(running.first)
        let bundle = try XCTUnwrap(dev.bundleURL)
        let expectedPID = dev.processIdentifier
        let opened = expectation(description: "Deliver project B to the isolated key window")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.arguments = app.launchArguments
        configuration.environment = app.launchEnvironment
        NSWorkspace.shared.open([fileB.deletingLastPathComponent()], withApplicationAt: bundle,
                                configuration: configuration) { delivered, error in
            XCTAssertNil(error)
            XCTAssertEqual(delivered?.processIdentifier, expectedPID)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(fileB, in: emptyWindow).waitForExistence(timeout: 15))
        let windowB = try XCTUnwrap(window(containing: fileB, in: app))
        XCTAssertEqual(windowB.identifier, emptyWindow.identifier)
        XCTAssertNotEqual(windowA.identifier, windowB.identifier)

        browserMenu.click()
        let addressB = windowB.textFields["Search or enter website name"]
        XCTAssertTrue(addressB.waitForExistence(timeout: 15))
        app.typeKey("l", modifierFlags: .command)
        app.typeText("window B browser marker")
        XCTAssertEqual(addressB.value as? String, "window B browser marker")
        let preservedB = addressB.value as? String

        activate(windowA, in: app)
        app.typeKey("l", modifierFlags: .command)
        app.typeText("window A browser marker")
        XCTAssertEqual(addressA.value as? String, "window A browser marker")
        XCTAssertEqual(addressB.value as? String, preservedB,
                       "Focus requests in A must never type into B's background address")

        app.typeKey("`", modifierFlags: .command)
        addressB.click()
        app.typeKey("l", modifierFlags: .command)
        app.typeText("window B second marker")
        XCTAssertEqual(addressB.value as? String, "window B second marker")
        XCTAssertEqual(addressA.value as? String, "window A browser marker")
        XCTAssertEqual(try Data(contentsOf: fileA), Data("window A bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: fileB), Data("window B bytes\n".utf8))
    }

    private func activate(_ window: XCUIElement, in app: XCUIApplication) {
        XCTAssertEqual(app.windows.count, 2, "The native window cycle must have two owners")
        XCTAssertTrue(window.waitForExistence(timeout: 5))
        window.click()
    }

    private func workspaceWindowCount(in app: XCUIApplication) -> Int {
        app.windows.allElementsBoundByIndex.filter {
            $0.descendants(matching: .any)
                .matching(identifier: "bailey.dock.files").firstMatch.exists
        }.count
    }

    private func window(containing file: URL, in app: XCUIApplication) -> XCUIElement? {
        // Resolve each candidate by its stable ID before testing file identity.
        // A query built with element(boundBy:) can retarget when window order changes.
        for candidate in app.windows.allElementsBoundByIndex {
            let window = app.windows.matching(identifier: candidate.identifier).firstMatch
            if WorkspaceUITestSupport.fileTab(file, in: window).exists
                || WorkspaceUITestSupport.fileRow(file, in: window).exists {
                return window
            }
        }
        return nil
    }

    private func waitForMarker(_ marker: String, in file: URL) {
        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                (try? String(contentsOf: file, encoding: .utf8))?.contains(marker) == true
            }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                       "The active window must save the marker to its own file")
    }
}

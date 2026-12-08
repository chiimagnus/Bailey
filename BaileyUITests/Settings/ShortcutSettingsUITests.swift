import CoreGraphics
import XCTest

@MainActor
final class ShortcutSettingsUITests: XCTestCase {
    func testRecorderSuppressesMenuEquivalentsAndSearchesFromTheToolbar() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let newFile = shortcut("new-file", in: window)
        let folder = shortcut("new-folder", in: window)
        let recording = recorder(in: window)
        let issue = window.staticTexts["bailey.settings.shortcuts.issue"]
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)

        newFile.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), window.debugDescription)
        app.typeKey("u", modifierFlags: [])
        XCTAssertTrue(issue.waitForExistence(timeout: 5))
        XCTAssertTrue((issue.value as? String ?? issue.label).contains("at least one modifier"))
        XCTAssertEqual(try Data(contentsOf: config), initial)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.exists, "Recording must take precedence over Close Window.")
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(recording.exists)
        XCTAssertTrue((issue.value as? String ?? issue.label).contains("already used by macOS"))
        XCTAssertTrue(app.state == .runningForeground, "Recording must take precedence over Quit.")
        app.typeKey("n", modifierFlags: [.command, .option])
        let conflict = issue.value as? String ?? issue.label
        XCTAssertTrue(conflict.contains("New Folder"), issue.debugDescription)
        XCTAssertEqual(try Data(contentsOf: config), initial)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertTrue(newFile.exists)
        XCTAssertFalse(issue.exists)
        XCTAssertEqual(try Data(contentsOf: config), initial)

        newFile.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), window.debugDescription)
        app.typeKey("4", modifierFlags: [.control, .command])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertEqual(newFile.value as? String, "⌃⌘4")
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
            .contains("shortcuts.new-file = \"control+command+4\""))

        let representative: [(XCUIElement.KeyModifierFlags, String, String)] = [
            (.option, "⌥J", "option+j"),
            (.shift, "⇧J", "shift+j"),
            ([.control, .shift], "⌃⇧J", "control+shift+j"),
        ]
        for (modifiers, display, stored) in representative {
            newFile.click()
            XCTAssertTrue(recording.waitForExistence(timeout: 5))
            app.typeKey("j", modifierFlags: modifiers)
            XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
            XCTAssertEqual(newFile.value as? String, display)
            XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
                .contains("shortcuts.new-file = \"\(stored)\""))
        }
        newFile.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        app.typeKey("a", modifierFlags: [.control])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertEqual(newFile.value as? String, "⌃A")
        folder.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        app.typeKey("0", modifierFlags: [.control])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertEqual(folder.value as? String, "⌃0")
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(saved.contains("shortcuts.new-file = \"control+a\""))
        XCTAssertTrue(saved.contains("shortcuts.new-folder = \"control+0\""))

        let search = window.toolbars.firstMatch.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), window.debugDescription)
        search.click()
        search.typeText("nwfldr")
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        XCTAssertTrue(newFile.waitForNonExistence(timeout: 5))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5), "After recording ends, Close Window works normally.")
    }

    func testToolbarKeySearchIsExactAndReadOnlyAndPreservesCommandText() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let file = shortcut("new-file", in: window)
        let folder = shortcut("new-folder", in: window)
        let query = window.toolbars.firstMatch.searchFields.firstMatch
        let keySearch = window.buttons["bailey.settings.shortcuts.keySearch"]
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("n", modifierFlags: [.option, .command])
        assertValue("⌥⌘N", of: keySearch)
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        XCTAssertTrue(file.waitForNonExistence(timeout: 5), "An extra modifier must not match ⌘N.")

        query.click()
        query.typeText("file")
        XCTAssertTrue(window.staticTexts["No Matching Shortcuts"].waitForExistence(timeout: 5))
        keySearch.click()
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertTrue(folder.waitForNonExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "file")

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey(.escape, modifierFlags: [])
        assertValue("", of: keySearch)
        XCTAssertTrue(file.exists)
        XCTAssertEqual(query.value as? String, "file")

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("w", modifierFlags: .command)
        assertValue("⌘W", of: keySearch)
        XCTAssertTrue(window.exists, "Searching for Close Window must not close Settings.")
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        keySearch.click()
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "file")
        XCTAssertEqual(try Data(contentsOf: config), initial)

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        let general = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "General")).firstMatch
        general.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(keySearch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5), "Leaving Shortcuts must release the recorder.")
        XCTAssertEqual(try Data(contentsOf: config), initial)
    }

    func testToolbarSearchFindsTheBuiltInControlNumberWithoutWriting() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app, revealFileCommands: false)
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)
        let keySearch = window.buttons["bailey.settings.shortcuts.keySearch"]
        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("1", modifierFlags: [.control])
        assertValue("⌃1", of: keySearch)
        XCTAssertTrue(shortcut("tab-position-1", in: window).waitForExistence(timeout: 5))
        XCTAssertFalse(shortcut("tab-position-2", in: window).exists)
        XCTAssertEqual(try Data(contentsOf: config), initial)
    }

    private func assertValue(_ value: String, of view: XCUIElement) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { object, _ in
            guard let element = object as? XCUIElement, element.exists else { return false }
            return (element.value as? String ?? "") == value
        }, object: view)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, view.debugDescription)
    }

    func testLiveBindingAndKeycapSurviveSettingsAndApplicationReopening() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let existing = try fixture.file("Project/inside/existing.txt", text: "original")
        let project = fixture.root.appendingPathComponent("Project")
        func launch() throws -> XCUIApplication {
            try WorkspaceUITestSupport.launch(in: self, language: "en",
                                              configurationHome: fixture.root, project: project,
                                              clipboardIsReadOnly: true)
        }

        let app = try launch()
        let settings = openShortcuts(in: app)
        let newFile = shortcut("new-file", in: settings)
        newFile.click()
        XCTAssertTrue(recorder(in: settings).waitForExistence(timeout: 5), settings.debugDescription)
        let modifiers: XCUIElement.KeyModifierFlags = [.shift, .command]
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(recorder(in: settings).waitForNonExistence(timeout: 5))
        XCTAssertEqual(newFile.value as? String, "⇧⌘J")
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.new-file = \"shift+command+j\""))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        let workspace = app.windows["main-AppWindow-1"]
        workspace.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch.click()
        let folder = workspace.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "inside")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        folder.click()
        let name = workspace.textFields.matching(NSPredicate(format: "placeholderValue == %@", "File name")).firstMatch
        app.typeKey("n", modifierFlags: .command)
        XCTAssertFalse(name.exists, "The old key equivalent must stop working before restart.")
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The system menu must use the new binding immediately.")
        name.typeText("from-main-menu.txt\n")
        let menuFile = existing.deletingLastPathComponent().appendingPathComponent("from-main-menu.txt")
        assertCreated(menuFile)

        folder.rightClick()
        let popup = app.menus.matching(identifier: "bailey.tree.folder").firstMatch
        XCTAssertTrue(popup.waitForExistence(timeout: 5))
        XCTAssertTrue(popup.menuItems["New File…"].exists)
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The open Files menu must use the same updated key equivalent.")
        name.typeText("from-context-menu.txt\n")
        assertCreated(existing.deletingLastPathComponent().appendingPathComponent("from-context-menu.txt"))
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "original")

        XCTAssertEqual(shortcut("new-file", in: openShortcuts(in: app)).value as? String, "⇧⌘J")
        WorkspaceUITestSupport.finishSession()
        let relaunched = try launch()
        XCTAssertEqual(shortcut("new-file", in: openShortcuts(in: relaunched)).value as? String, "⇧⌘J")
    }

    func testControlOnlyReachesTheActualFilesTreeButNotItsEditor() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "let value = 42\n"
        let source = try fixture.file("Project/source.swift", text: original)
        let existing = try fixture.file("Project/inside/existing.txt", text: "unchanged")
        let project = source.deletingLastPathComponent()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.new-file = "control+a"
            shortcuts.new-folder = "control+0"
            """ + "\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, project: project,
                                                    clipboardIsReadOnly: true)
        let window = app.windows["main-AppWindow-1"]
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let folder = window.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "inside")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        let child = WorkspaceUITestSupport.fileRow(existing, in: window)
        let fileName = window.textFields.matching(NSPredicate(format: "placeholderValue == %@", "File name")).firstMatch
        let folderName = window.textFields.matching(NSPredicate(format: "placeholderValue == %@", "Folder name")).firstMatch

        folder.click()
        editor.click()
        app.typeKey(.rightArrow, modifierFlags: [.command])
        app.typeKey("a", modifierFlags: [.control])
        app.typeKey("q", modifierFlags: [.shift])
        XCTAssertEqual(editor.value as? String, "Q" + original, "Control-A remains native beginning-of-line.")
        app.typeKey("0", modifierFlags: [.control])
        XCTAssertFalse(fileName.exists)
        XCTAssertFalse(folderName.exists)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), original)

        folder.click()
        if !child.exists { app.typeKey(.rightArrow, modifierFlags: []) }
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(child.waitForNonExistence(timeout: 5), "Native tree navigation proves real keyboard focus.")
        app.typeKey("a", modifierFlags: [.control])
        XCTAssertTrue(fileName.waitForExistence(timeout: 5))
        fileName.typeText("from-control.txt\n")
        assertCreated(existing.deletingLastPathComponent().appendingPathComponent("from-control.txt"))

        folder.click()
        app.typeKey("0", modifierFlags: [.control])
        XCTAssertTrue(folderName.waitForExistence(timeout: 5))
        folderName.typeText("control-zero\n")
        var isDirectory: ObjCBool = false
        let created = existing.deletingLastPathComponent().appendingPathComponent("control-zero")
        assertCreated(created)
        XCTAssertTrue(FileManager.default.fileExists(atPath: created.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "unchanged")
    }

    func testControlOnlyDoesNotStealRealGhosttyLineEditing() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = try fixture.file("Project/probe.swift", text: "let marker = true\n")
        let mark = fixture.root.appendingPathComponent("terminal-control-marker")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: #"shortcuts.new-file = "control+a""# + "\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: source.deletingLastPathComponent(), clipboardIsReadOnly: true)
        let window = app.windows["main-AppWindow-1"]
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(source, in: window).waitForExistence(timeout: 10))
        app.typeKey("t", modifierFlags: [.command])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.tab.terminal", in: app).waitForExistence(timeout: 10))
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.58)).click()
        app.typeText("cho native_control_a > '\(mark.path)'")
        app.typeKey("a", modifierFlags: [.control])
        app.typeText("e\n")
        assertCreated(mark)
        XCTAssertEqual(try String(contentsOf: mark, encoding: .utf8), "native_control_a\n")
        XCTAssertFalse(window.textFields.matching(NSPredicate(format: "placeholderValue == %@", "File name")).firstMatch.exists)
    }

    func testShiftOnlyShortcutKeepsTypingAndFollowsTheNativeFilesFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "let value = 42\n"
        let source = try fixture.file("Project/source.swift", text: original)
        let existing = try fixture.file("Project/inside/existing.txt", text: "unchanged")
        let project = source.deletingLastPathComponent()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: #"shortcuts.new-file = "shift+j""# + "\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, project: project,
                                                    clipboardIsReadOnly: true)
        let workspace = app.windows["main-AppWindow-1"]
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(source, in: workspace)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = workspace.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let folder = workspace.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "inside")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 10))
        let name = workspace.textFields.matching(NSPredicate(format: "placeholderValue == %@", "File name")).firstMatch

        // Move from Files to the editor; the scoped binding cannot consume typing.
        folder.click()
        editor.click()
        app.typeKey("j", modifierFlags: .shift)
        let edited = try XCTUnwrap(editor.value as? String)
        XCTAssertEqual(edited.filter { $0 == "J" }.count, 1)
        XCTAssertEqual(edited.replacingOccurrences(of: "J", with: ""), original)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), original)
        XCTAssertFalse(name.exists, "The native editor must receive Shift-J instead of opening a Files draft.")

        folder.click()
        let child = WorkspaceUITestSupport.fileRow(existing, in: workspace)
        if !child.exists { app.typeKey(.rightArrow, modifierFlags: []) }
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(child.waitForNonExistence(timeout: 5), "Native tree navigation proves real keyboard focus.")
        app.typeKey("n", modifierFlags: [.command])
        XCTAssertFalse(name.exists, "The previous default must not run.")
        app.typeKey("j", modifierFlags: .shift)
        XCTAssertTrue(name.waitForExistence(timeout: 5), "The actual Files focus uses the saved binding.")
        name.typeText("from-focused-tree.txt\n")
        assertCreated(existing.deletingLastPathComponent().appendingPathComponent("from-focused-tree.txt"))
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "unchanged")
        let window = openShortcuts(in: app)
        XCTAssertEqual(shortcut("new-file", in: window).value as? String, "⇧J")
        XCTAssertEqual(try String(contentsOf: configURL(in: fixture), encoding: .utf8),
                       #"shortcuts.new-file = "shift+j""# + "\n")
    }

    func testFailedWriteAndSwitchingWindowsDiscardCaptureWithoutChangingBinding() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let newFile = shortcut("new-file", in: window)
        let recording = recorder(in: window)
        let config = configURL(in: fixture)
        let saved = fixture.root.appendingPathComponent("saved-config.toml")
        try FileManager.default.moveItem(at: config, to: saved)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)

        newFile.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), window.debugDescription)
        app.typeKey("u", modifierFlags: [.control, .command])
        let issue = window.staticTexts["bailey.settings.shortcuts.issue"]
        XCTAssertTrue(issue.waitForExistence(timeout: 5))
        let message = issue.value as? String ?? issue.label
        XCTAssertTrue(message.contains("Couldn’t save the shortcut"), issue.debugDescription)

        let workspace = app.windows["main-AppWindow-1"]
        let leading = CGPoint(x: workspace.frame.minX + 8, y: workspace.frame.midY)
        let trailing = CGPoint(x: workspace.frame.maxX - 8, y: workspace.frame.midY)
        let exposed = try XCTUnwrap([leading, trailing].first { !window.frame.contains($0) })
        workspace.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: exposed.x - workspace.frame.minX, dy: exposed.y - workspace.frame.minY)
        ).click()
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        try FileManager.default.removeItem(at: config)
        try FileManager.default.moveItem(at: saved, to: config)
        XCTAssertFalse(try String(contentsOf: config, encoding: .utf8).contains("shortcuts.new-file"))
        XCTAssertEqual(shortcut("new-file", in: openShortcuts(in: app)).value as? String, "⌘N")
    }

    func testManualConflictsStayVisibleAndCanBeResolvedByRowActions() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.new-file = "control+command+u"
            shortcuts.new-folder = "control+command+u"
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let file = shortcut("new-file", in: window)
        let folder = shortcut("new-folder", in: window)
        XCTAssertEqual(file.value as? String, "⌘N")
        XCTAssertEqual(folder.value as? String, "⌥⌘N")
        let issues = window.staticTexts.matching(identifier: "bailey.settings.shortcuts.issue")
        XCTAssertEqual(issues.count, 2)

        let resetFile = restoreShortcut("new-file", in: window)
        let resetFolder = restoreShortcut("new-folder", in: window)
        XCTAssertTrue(resetFile.waitForExistence(timeout: 5))
        XCTAssertTrue(resetFile.isEnabled, "A stored conflict must be removable even when the default is already shown.")
        resetFile.click()
        XCTAssertFalse(resetFile.isEnabled)
        XCTAssertTrue(resetFolder.isEnabled)
        XCTAssertTrue(file.exists)
        XCTAssertEqual(folder.value as? String, "⌃⌘U")
        XCTAssertEqual(issues.count, 0)

        contextualAction("Remove Shortcut", target: file, in: app)
        XCTAssertEqual(file.value as? String, "Unassigned")
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.new-file = false"))
        XCTAssertTrue(resetFile.isEnabled)
        resetFile.click()
        XCTAssertFalse(resetFile.isEnabled)
        XCTAssertEqual(file.value as? String, "⌘N")
        XCTAssertFalse(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.new-file"))
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.new-folder = \"control+command+u\""))
    }

    func testRestoreShortcutKeepsSearchAndEndsRecordingForTheResetRow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.new-file = "j"
            shortcuts.new-folder = "control+command+u"
            """)
        let initial = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let file = shortcut("new-file", in: window)
        let folder = shortcut("new-folder", in: window)
        let search = window.toolbars.firstMatch.searchFields.firstMatch
        search.click()
        search.typeText("file")
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertTrue(folder.waitForNonExistence(timeout: 5))
        let reset = restoreShortcut("new-file", in: window)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertEqual(reset.label, "Restore the default shortcut for New File…")
        XCTAssertTrue(reset.isHittable)
        XCTAssertTrue(reset.isEnabled, "An inactive stored override must be removable.")
        XCTAssertEqual(file.value as? String, "⌘N", "A bare key falls back before any reset.")
        let issue = window.staticTexts["bailey.settings.shortcuts.issue"]
        XCTAssertTrue(issue.waitForExistence(timeout: 5))
        XCTAssertTrue((issue.value as? String ?? issue.label).contains("using the default shortcut"))
        XCTAssertEqual(try Data(contentsOf: config), initial, "Loading the fallback must preserve the stored override.")
        XCTAssertLessThan(file.frame.maxX, reset.frame.minX)
        XCTAssertTrue(window.frame.contains(reset.frame))

        file.click()
        XCTAssertTrue(recorder(in: window).waitForExistence(timeout: 5))
        reset.click()
        XCTAssertTrue(recorder(in: window).waitForNonExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "file")
        XCTAssertFalse(reset.isEnabled)
        XCTAssertEqual(file.value as? String, "⌘N")
        XCTAssertFalse(issue.exists)
        XCTAssertFalse(folder.exists)
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertFalse(saved.contains("shortcuts.new-file"))
        XCTAssertTrue(saved.contains("shortcuts.new-folder = \"control+command+u\""))
    }

    func testAllCategoryFiltersAreVisibleAndSelectableAtTheTrailingDisplayEdge() throws {
        continueAfterFailure = false
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let window = openShortcuts(in: app, revealFileCommands: false)
        let display = CGDisplayBounds(CGMainDisplayID())
        let original = window.frame
        XCTAssertTrue(display.contains(original), "The fixture must start on the primary display.")
        let move = CGVector(dx: display.maxX - original.maxX - 12, dy: 30)
        let titlebar = window.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.035))
        titlebar.click(forDuration: 0.2, thenDragTo: titlebar.withOffset(move))
        let moved = window.frame
        XCTAssertEqual(moved.maxX, display.maxX - 12, accuracy: 22)

        let filter = window.buttons["bailey.settings.shortcuts.filters"]
        filter.click()
        let workspace = category("workspace", in: app)
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(workspace.frame.minY, filter.frame.maxY - 4)
        for id in ["workspace", "files", "git", "terminal", "browser", "window"] {
            let option = category(id, in: app)
            XCTAssertTrue(option.isHittable, "\(id) must be visible without scrolling.")
            XCTAssertTrue(display.contains(option.frame), "\(id) must fit in the visible display.")
            XCTAssertGreaterThan(option.frame.midX, moved.midX, "\(id) must stay anchored to the toolbar.")
        }
        XCTAssertFalse(element("bailey.settings.shortcuts.filterQuery", in: app).exists)
        for id in ["defaults", "customized", "unassigned", "conflicts"] {
            XCTAssertFalse(category(id, in: app).exists)
        }

        let terminal = category("terminal", in: app)
        let browser = category("browser", in: app)
        terminal.click()
        browser.click()
        app.typeKey(.escape, modifierFlags: [])
        let newTerminal = shortcut("new-terminal", in: window)
        let reloadPage = shortcut("reload-page", in: window)
        let newWindow = shortcut("new-window", in: window)
        XCTAssertTrue(newTerminal.waitForExistence(timeout: 5))
        XCTAssertTrue(reloadPage.exists)
        XCTAssertFalse(newWindow.exists)

        filter.click()
        XCTAssertTrue(browser.waitForExistence(timeout: 5))
        terminal.click()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(newTerminal.waitForNonExistence(timeout: 5))
        XCTAssertTrue(reloadPage.exists)
    }

    private func contextualAction(_ title: String, target: XCUIElement, in app: XCUIApplication) {
        target.rightClick()
        let action = app.menuItems[title].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5), app.debugDescription)
        action.click()
    }

    private func openShortcuts(in app: XCUIApplication, revealFileCommands: Bool = true) -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Shortcuts")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let filters = window.buttons["bailey.settings.shortcuts.filters"]
        XCTAssertTrue(filters.waitForExistence(timeout: 5), window.debugDescription)
        guard revealFileCommands else { return window }
        let file = shortcut("new-file", in: window)
        if !file.isHittable {
            // In the full catalog the leading Workspace section can fill the viewport.
            filters.click()
            let files = category("files", in: app)
            XCTAssertTrue(files.waitForExistence(timeout: 5))
            files.click()
            app.typeKey(.escape, modifierFlags: [])
        }
        XCTAssertTrue(file.waitForExistence(timeout: 5), window.debugDescription)
        return window
    }

    private func recorder(in window: XCUIElement) -> XCUIElement {
        window.buttons.matching(NSPredicate(format: "value == %@", "Press Shortcut")).firstMatch
    }

    private func shortcut(_ id: String, in window: XCUIElement) -> XCUIElement {
        window.buttons["bailey.settings.shortcuts." + id]
    }

    private func restoreShortcut(_ id: String, in window: XCUIElement) -> XCUIElement {
        window.buttons["bailey.settings.shortcuts.restore." + id]
    }

    private func category(_ id: String, in app: XCUIApplication) -> XCUIElement {
        element("bailey.settings.shortcuts.filter." + id, in: app)
    }

    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func configURL(in fixture: WorkspaceUITestFixture) -> URL {
        fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
    }

    private func assertCreated(_ url: URL) {
        let created = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: url.path) }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 8), .completed)
    }
}

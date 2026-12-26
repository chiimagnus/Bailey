import AppKit
import CoreGraphics
import XCTest

@MainActor
final class ShortcutSettingsUITests: XCTestCase {
    func testPluginCenterShortcutCanBeChangedAndUnboundWithoutRemovingTheMenuItem() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows["main-AppWindow-1"]
        let tabs = window.buttons.matching(identifier: "bailey.dock.plugins")
        let detail = window.descendants(matching: .any)["bailey.plugins.detail"].firstMatch
        let modifiers: XCUIElement.KeyModifierFlags = [.command, .shift]

        XCTAssertEqual(tabs.count, 0)
        app.typeKey("x", modifierFlags: modifiers)
        XCTAssertTrue(detail.waitForExistence(timeout: 5), "The default native shortcut must open Plugin Center.")
        app.typeKey("x", modifierFlags: modifiers)
        XCTAssertEqual(tabs.count, 1)
        XCTAssertEqual(app.windows.count, 1)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tabs.firstMatch.waitForNonExistence(timeout: 5))

        let settings = openShortcuts(in: app)
        searchShortcuts("Plugin Center", in: app)
        let row = shortcut("plugin-center", in: settings)
        assertValue("⇧⌘X", of: row)
        row.click()
        XCTAssertTrue(recorder(in: settings).waitForExistence(timeout: 5))
        app.typeKey("j", modifierFlags: modifiers)
        assertValue("⇧⌘J", of: row)
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.plugin-center = \"shift+command+j\""))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))

        app.typeKey("x", modifierFlags: modifiers)
        XCTAssertEqual(tabs.count, 0, "The old equivalent must stop working without a restart.")
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tabs.firstMatch.waitForNonExistence(timeout: 5))

        let reopenedSettings = openShortcuts(in: app)
        searchShortcuts("Plugin Center", in: app)
        let reopenedRow = shortcut("plugin-center", in: reopenedSettings)
        assertValue("⇧⌘J", of: reopenedRow)
        reopenedRow.click()
        XCTAssertTrue(recorder(in: reopenedSettings).waitForExistence(timeout: 5))
        app.typeKey(.delete, modifierFlags: [])
        assertValue("Unassigned", of: reopenedRow)
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.plugin-center = false"))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(reopenedSettings.waitForNonExistence(timeout: 5))
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertEqual(tabs.count, 0)

        let appMenu = app.menuBars.menuBarItems["Bailey Dev"]
        appMenu.click()
        appMenu.menuItems["Plugin Center"].click()
        XCTAssertTrue(detail.waitForExistence(timeout: 5))
        XCTAssertEqual(tabs.count, 1)
    }

    func testLiveRecordingAndSearchUseEitherCommandKey() throws {
        continueAfterFailure = false
        try WorkspaceUITestSupport.requirePhysicalKeyboardAccess()
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        searchShortcuts("toggle left panels", in: app)
        let row = shortcut("toggle-left-panels", in: window)
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)
        let command = NSEvent.ModifierFlags.command.rawValue
        func post(_ key: UInt16, _ bits: UInt, down: Bool) throws {
            try WorkspaceUITestSupport.postPhysicalKey(in: app, key: key,
                flags: NSEvent.ModifierFlags(rawValue: bits), down: down)
        }
        row.click()
        assertValue("Press Shortcut", of: row)
        try post(55, command | 8, down: true)
        assertValue("⌘", of: row)
        try post(54, command | 24, down: true)
        assertValue("⌘", of: row)
        try post(55, command | 16, down: false)
        assertValue("⌘", of: row)
        try post(11, command | 16, down: true)
        assertValue("⌘B", of: row)
        XCTAssertEqual(try Data(contentsOf: config), initial, "Preview must not persist before release")
        try post(11, command | 16, down: false)
        try post(54, 0, down: false)
        assertValue("⌘B", of: row)
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(saved.contains("shortcuts.toggle-left-panels = \"command+b\""))
        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        try post(55, command | 8, down: true)
        assertValue("⌘", of: keySearch)
        try post(11, command | 8, down: true)
        assertValue("⌘B", of: keySearch)
        XCTAssertTrue(row.exists)
        try post(11, command | 8, down: false)
        try post(55, 0, down: false)
        assertValue("⌘B", of: keySearch)
        XCTAssertTrue(row.exists)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), saved)
    }

    func testRecorderSuppressesMenuEquivalentsAndSearchesFromTheToolbar() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        searchShortcuts("tab", in: app)
        let nextTab = shortcut("next-tab", in: window)
        let previousTab = shortcut("previous-tab", in: window)
        let recording = recorder(in: window)
        let issue = window.staticTexts["bailey.settings.shortcuts.issue"]
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)

        nextTab.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), window.debugDescription)
        app.typeKey("u", modifierFlags: [])
        XCTAssertTrue(issue.waitForExistence(timeout: 5))
        XCTAssertTrue((issue.value as? String ?? issue.label).contains("at least one modifier"))
        XCTAssertEqual(try Data(contentsOf: config), initial)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.exists, "Recording must take precedence over Close Tab.")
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
        XCTAssertTrue(nextTab.exists)
        XCTAssertFalse(issue.exists)
        XCTAssertEqual(try Data(contentsOf: config), initial)

        nextTab.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5), window.debugDescription)
        app.typeKey("4", modifierFlags: [.control, .command])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertEqual(nextTab.value as? String, "⌃⌘4")
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
            .contains("shortcuts.next-tab = \"control+command+4\""))

        let representative: [(XCUIElement.KeyModifierFlags, String, String)] = [
            (.option, "⌥J", "option+j"),
            (.shift, "⇧J", "shift+j"),
            ([.control, .shift], "⌃⇧J", "control+shift+j"),
        ]
        for (modifiers, display, stored) in representative {
            nextTab.click()
            XCTAssertTrue(recording.waitForExistence(timeout: 5))
            app.typeKey("j", modifierFlags: modifiers)
            XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
            XCTAssertEqual(nextTab.value as? String, display)
            XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
                .contains("shortcuts.next-tab = \"\(stored)\""))
        }
        nextTab.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        app.typeKey("a", modifierFlags: [.control])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertEqual(nextTab.value as? String, "⌃A")
        previousTab.click()
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        app.typeKey("0", modifierFlags: [.control])
        XCTAssertTrue(recording.waitForNonExistence(timeout: 5))
        XCTAssertEqual(previousTab.value as? String, "⌃0")
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertTrue(saved.contains("shortcuts.next-tab = \"control+a\""))
        XCTAssertTrue(saved.contains("shortcuts.previous-tab = \"control+0\""))

        searchShortcuts("prvtb", in: app)
        XCTAssertTrue(previousTab.waitForExistence(timeout: 5))
        XCTAssertTrue(nextTab.waitForNonExistence(timeout: 5))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(window.waitForNonExistence(timeout: 5), "After recording ends, Close Tab works normally.")
    }

    func testToolbarKeySearchIsExactAndReadOnlyAndPreservesCommandText() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let terminal = shortcut("new-terminal", in: window)
        let reopen = shortcut("restore-closed-item", in: window)
        let query = WorkspaceUITestSupport.element("bailey.settings.shortcuts.search", in: app)
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("t", modifierFlags: [.shift, .command])
        assertValue("⇧⌘T", of: keySearch)
        XCTAssertTrue(reopen.waitForExistence(timeout: 5))
        XCTAssertTrue(terminal.waitForNonExistence(timeout: 5), "An extra modifier must not match ⌘T.")

        query.click()
        query.typeText("new terminal")
        XCTAssertTrue(window.staticTexts["No Matching Shortcuts"].waitForExistence(timeout: 5))
        keySearch.click()
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        XCTAssertTrue(reopen.waitForNonExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "new terminal")

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey(.escape, modifierFlags: [])
        assertValue("", of: keySearch)
        XCTAssertTrue(terminal.exists)
        XCTAssertEqual(query.value as? String, "new terminal")

        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("w", modifierFlags: .command)
        assertValue("⌘W", of: keySearch)
        XCTAssertTrue(window.exists, "Searching for Close Tab must not close Settings.")
        XCTAssertTrue(terminal.waitForNonExistence(timeout: 5))
        keySearch.click()
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        XCTAssertEqual(query.value as? String, "new terminal")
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

    func testToolbarSearchFindsSectionTitlesAndIntersectsRecordedShortcut() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.commit = "option+command+j"
            """)
        let initial = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("j", modifierFlags: [.option, .command])
        assertValue("⌥⌘J", of: keySearch)
        let commit = shortcut("commit", in: window)
        XCTAssertTrue(commit.waitForExistence(timeout: 5))
        XCTAssertFalse(shortcut("diff-layout", in: window).exists)

        searchShortcuts("File Manager", in: app)
        XCTAssertTrue(window.staticTexts["No Matching Shortcuts"].waitForExistence(timeout: 5))
        XCTAssertFalse(commit.exists)

        searchShortcuts("git", in: app)
        XCTAssertTrue(commit.waitForExistence(timeout: 5))
        XCTAssertFalse(shortcut("diff-layout", in: window).exists)
        XCTAssertEqual(try Data(contentsOf: config), initial)
    }

    func testFunctionalShortcutSectionsAreSearchableAndReadOnly() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)
        for (category, command) in [
            ("Space", "space-positions"), ("Space", "next-space"), ("Space", "previous-space"),
            ("Project", "project-positions"),
            ("Tabs", "restore-closed-item"), ("Layout", "toggle-left-panels"),
            ("Editor", "toggle-preview")
        ] {
            searchShortcuts(category, in: app)
            XCTAssertTrue(shortcut(command, in: window).waitForExistence(timeout: 5), category)
            XCTAssertTrue(window.staticTexts[category].exists, category)
            if command == "next-space" || command == "previous-space" {
                XCTAssertEqual(shortcut(command, in: window).value as? String, "Unassigned")
            }
        }
        XCTAssertEqual(try Data(contentsOf: config), initial)
    }

    func testFixedCommandsHaveNoRowsButEditableCommandsRemainAvailable() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.new-file = "control+command+u"
            shortcuts.save-file = false
            shortcuts.new-terminal = "option+command+j"
            """)
        let initial = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let fixedCommands = [
            ("new-file", "New File…"), ("new-folder", "New Folder…"), ("open-file", "Open File…"),
            ("copy-absolute-path", "Copy Path"), ("copy-relative-path", "Copy Relative Path"),
            ("reveal-in-finder", "Reveal in Finder"), ("move-files-here", "Move Here"), ("deselect", "Deselect"),
            ("save-file", "Save"), ("find", "Find…"), ("settings", "Settings…"),
        ]
        for (id, label) in fixedCommands {
            searchShortcuts(id, in: app)
            XCTAssertTrue(window.staticTexts["No Matching Shortcuts"].waitForExistence(timeout: 5), id)
            XCTAssertFalse(shortcut(id, in: window).exists, id)
            XCTAssertFalse(restoreShortcut(id, in: window).exists, id)
            XCTAssertFalse(window.staticTexts[label].exists, "A fixed command must not be a grayed-out row: \(label)")
        }

        searchShortcuts("new terminal", in: app)
        let terminal = shortcut("new-terminal", in: window)
        XCTAssertTrue(terminal.waitForExistence(timeout: 5))
        XCTAssertTrue(terminal.isEnabled)
        XCTAssertEqual(terminal.value as? String, "⌥⌘J")
        XCTAssertTrue(restoreShortcut("new-terminal", in: window).isEnabled)
        XCTAssertEqual(try Data(contentsOf: config), initial)
    }

    func testToolbarSearchFindsTheBuiltInControlNumberWithoutWriting() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey("1", modifierFlags: [.control, .shift])
        assertValue("⌃⇧1", of: keySearch)
        let family = shortcut("space-positions", in: window)
        XCTAssertTrue(family.waitForExistence(timeout: 5))
        XCTAssertEqual(family.value as? String, "⌃⇧1–9")
        XCTAssertFalse(shortcut("space-position-1", in: window).exists)
        XCTAssertFalse(shortcut("space-position-2", in: window).exists)
        XCTAssertFalse(shortcut("next-space", in: window).exists)
        XCTAssertFalse(shortcut("previous-space", in: window).exists)
        XCTAssertEqual(try Data(contentsOf: config), initial)
    }

    func testNumberFamilyIgnoresOrdinaryKeysAndRestoresTogether() throws {
        continueAfterFailure = false
        try WorkspaceUITestSupport.requirePhysicalKeyboardAccess()
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let config = configURL(in: fixture)
        let initial = try Data(contentsOf: config)
        searchShortcuts("tab-positions", in: app)
        let row = shortcut("tab-positions", in: window)
        assertValue("⌃1–9", of: row)
        row.click()
        assertValue("Press Modifiers", of: row)
        let command = NSEvent.ModifierFlags.command.rawValue
        let control = NSEvent.ModifierFlags.control.rawValue
        func post(_ key: UInt16, _ bits: UInt, down: Bool) throws {
            try WorkspaceUITestSupport.postPhysicalKey(in: app, key: key,
                flags: NSEvent.ModifierFlags(rawValue: bits), down: down)
        }
        try post(59, control | 1, down: true)
        assertValue("⌃1–9", of: row)
        let both = control | command | 1 | 8
        try post(55, both, down: true)
        assertValue("⌃⌘1–9", of: row)
        try post(0, both, down: true)
        try post(0, both, down: false)
        try post(25, both, down: true)
        try post(25, both, down: false)
        assertValue("⌃⌘1–9", of: row)
        try post(55, control | 1, down: false)
        XCTAssertEqual(try Data(contentsOf: config), initial)
        try post(59, 0, down: false)
        assertValue("⌃⌘1–9", of: row)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
            .contains("shortcuts.tab-positions = \"control+command\""))
        restoreShortcut("tab-positions", in: window).click()
        assertValue("⌃1–9", of: row)
        row.click()
        assertValue("Press Modifiers", of: row)
        app.typeKey(.delete, modifierFlags: [])
        assertValue("Unassigned", of: row)
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
            .contains("shortcuts.tab-positions = false"))
    }

    func testDeleteKeysOnlyUnassignTheActivelyRecordedShortcut() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text:
            #"shortcuts.show-files = "control+command+u""# + "\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        let window = openShortcuts(in: app)
        let original = try Data(contentsOf: config)
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        keySearch.click()
        assertValue("Press Shortcut", of: keySearch)
        app.typeKey(.forwardDelete, modifierFlags: [])
        assertValue("⌦", of: keySearch)
        XCTAssertEqual(try Data(contentsOf: config), original, "Key search never edits a binding.")
        keySearch.click()

        searchShortcuts("show-files", in: app)
        let action = shortcut("show-files", in: window)
        assertValue("⌃⌘U", of: action)
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertEqual(try Data(contentsOf: config), original)
        searchShortcuts("show-files", in: app)

        action.click()
        assertValue("Press Shortcut", of: action)
        app.typeKey(.escape, modifierFlags: [])
        assertValue("⌃⌘U", of: action)
        XCTAssertEqual(try Data(contentsOf: config), original)

        for key in [XCUIKeyboardKey.delete, .forwardDelete] {
            action.click()
            assertValue("Press Shortcut", of: action)
            app.typeKey(key, modifierFlags: [])
            assertValue("Unassigned", of: action)
            XCTAssertTrue(try String(contentsOf: config, encoding: .utf8)
                .contains("shortcuts.show-files = false"))
            let cleared = try Data(contentsOf: config)

            action.click()
            assertValue("Press Shortcut", of: action)
            app.typeKey(key, modifierFlags: [])
            assertValue("Unassigned", of: action)
            XCTAssertEqual(try Data(contentsOf: config), cleared, "Unassigning twice need not write.")

            restoreShortcut("show-files", in: window).click()
            assertValue("⇧⌘E", of: action)
        }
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
        let file = try fixture.file("Project/existing.txt", text: "original")
        let project = file.deletingLastPathComponent()
        func launch() throws -> XCUIApplication {
            try WorkspaceUITestSupport.launch(in: self, language: "en",
                                              configurationHome: fixture.root, project: project,
                                              clipboardIsReadOnly: true)
        }

        let app = try launch()
        let settings = openShortcuts(in: app)
        searchShortcuts("new terminal", in: app)
        let terminal = shortcut("new-terminal", in: settings)
        terminal.click()
        XCTAssertTrue(recorder(in: settings).waitForExistence(timeout: 5), settings.debugDescription)
        let modifiers: XCUIElement.KeyModifierFlags = [.shift, .command]
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(recorder(in: settings).waitForNonExistence(timeout: 5))
        XCTAssertEqual(terminal.value as? String, "⇧⌘J")
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.new-terminal = \"shift+command+j\""))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        let workspace = app.windows["main-AppWindow-1"]
        let tab = terminalTab(in: workspace)
        XCTAssertFalse(tab.exists)
        app.typeKey("t", modifierFlags: .command)
        XCTAssertFalse(tab.exists, "The old key equivalent must stop working before restart.")
        app.typeKey("j", modifierFlags: modifiers)
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "The reconfigured native shortcut must open a terminal.")
        let reopenedSettings = openShortcuts(in: app)
        searchShortcuts("new terminal", in: app)
        XCTAssertEqual(shortcut("new-terminal", in: reopenedSettings).value as? String, "⇧⌘J")

        WorkspaceUITestSupport.finishSession()
        let relaunched = try launch()
        let relaunchedSettings = openShortcuts(in: relaunched)
        searchShortcuts("new terminal", in: relaunched)
        XCTAssertEqual(shortcut("new-terminal", in: relaunchedSettings).value as? String, "⇧⌘J")
    }

    func testControlOnlyReachesTheActualFilesTreeButNotItsEditor() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "let value = 42\n"
        let source = try fixture.file("Project/source.swift", text: original)
        let existing = try fixture.file("Project/inside/existing.txt", text: "unchanged")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: #"shortcuts.new-terminal = "control+a""# + "\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: source.deletingLastPathComponent(), clipboardIsReadOnly: true)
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
        let tab = terminalTab(in: window)
        XCTAssertFalse(tab.exists)

        folder.click()
        editor.click()
        app.typeKey(.rightArrow, modifierFlags: [.command])
        app.typeKey("a", modifierFlags: [.control])
        app.typeKey("q", modifierFlags: [.shift])
        XCTAssertEqual(editor.value as? String, "Q" + original, "Control-A remains native beginning-of-line.")
        XCTAssertFalse(tab.exists, "The editor must not invoke the Files-scoped shortcut.")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), original)

        folder.click()
        if !child.exists { app.typeKey(.rightArrow, modifierFlags: []) }
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(child.waitForNonExistence(timeout: 5), "Native tree navigation proves real keyboard focus.")
        app.typeKey("a", modifierFlags: [.control])
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "The same shortcut must open a terminal from the Files tree.")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "unchanged")
    }

    func testControlOnlyDoesNotStealRealGhosttyLineEditing() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = try fixture.file("Project/probe.swift", text: "let marker = true\n")
        let mark = fixture.root.appendingPathComponent("terminal-control-marker")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: #"shortcuts.show-files = "control+a""# + "\n")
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
    }

    func testShiftOnlyShortcutKeepsTypingAndFollowsTheNativeFilesFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "let value = 42\n"
        let source = try fixture.file("Project/source.swift", text: original)
        let existing = try fixture.file("Project/inside/existing.txt", text: "unchanged")
        let project = source.deletingLastPathComponent()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: #"shortcuts.new-terminal = "shift+j""# + "\n")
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
        let tab = terminalTab(in: workspace)
        XCTAssertFalse(tab.exists)

        // Move from Files to the editor; the scoped binding cannot consume typing.
        folder.click()
        editor.click()
        app.typeKey("j", modifierFlags: .shift)
        let edited = try XCTUnwrap(editor.value as? String)
        XCTAssertEqual(edited.filter { $0 == "J" }.count, 1)
        XCTAssertEqual(edited.replacingOccurrences(of: "J", with: ""), original)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), original)
        XCTAssertFalse(tab.exists, "The native editor must receive Shift-J instead of opening a terminal.")

        folder.click()
        let child = WorkspaceUITestSupport.fileRow(existing, in: workspace)
        if !child.exists { app.typeKey(.rightArrow, modifierFlags: []) }
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(child.waitForNonExistence(timeout: 5), "Native tree navigation proves real keyboard focus.")
        app.typeKey("t", modifierFlags: .command)
        XCTAssertFalse(tab.exists, "The previous default must not run.")
        app.typeKey("j", modifierFlags: .shift)
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "The actual Files focus uses the saved binding.")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "unchanged")
        let window = openShortcuts(in: app)
        searchShortcuts("new terminal", in: app)
        XCTAssertEqual(shortcut("new-terminal", in: window).value as? String, "⇧J")
        XCTAssertEqual(try String(contentsOf: configURL(in: fixture), encoding: .utf8),
                       #"shortcuts.new-terminal = "shift+j""# + "\n")
    }

    func testFailedWriteAndSwitchingWindowsDiscardCaptureWithoutChangingBinding() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        searchShortcuts("next tab", in: app)
        let nextTab = shortcut("next-tab", in: window)
        let recording = recorder(in: window)
        let config = configURL(in: fixture)
        let saved = fixture.root.appendingPathComponent("saved-config.toml")
        try FileManager.default.moveItem(at: config, to: saved)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)

        nextTab.click()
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
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("shortcuts.next-tab",
            in: try String(contentsOf: config, encoding: .utf8)))
        let reopened = openShortcuts(in: app)
        searchShortcuts("next tab", in: app)
        XCTAssertEqual(shortcut("next-tab", in: reopened).value as? String, "⌃]")
    }

    func testManualConflictsStayVisibleAndCanBeResolvedByRowActions() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.next-tab = "control+command+u"
            shortcuts.previous-tab = "control+command+u"
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        searchShortcuts("tab", in: app)
        let nextTab = shortcut("next-tab", in: window)
        let previousTab = shortcut("previous-tab", in: window)
        XCTAssertEqual(nextTab.value as? String, "⌃]")
        XCTAssertEqual(previousTab.value as? String, "⌃[")
        let issues = window.staticTexts.matching(identifier: "bailey.settings.shortcuts.issue")
        XCTAssertEqual(issues.count, 2)

        let resetNext = restoreShortcut("next-tab", in: window)
        let resetPrevious = restoreShortcut("previous-tab", in: window)
        XCTAssertTrue(resetNext.waitForExistence(timeout: 5))
        XCTAssertTrue(resetNext.isEnabled, "A stored conflict must be removable even when the default is already shown.")
        resetNext.click()
        XCTAssertFalse(resetNext.isEnabled)
        XCTAssertTrue(resetPrevious.isEnabled)
        XCTAssertTrue(nextTab.exists)
        XCTAssertEqual(previousTab.value as? String, "⌃⌘U")
        XCTAssertEqual(issues.count, 0)

        contextualAction("Remove Shortcut", target: nextTab, in: app)
        XCTAssertEqual(nextTab.value as? String, "Unassigned")
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.next-tab = false"))
        XCTAssertTrue(resetNext.isEnabled)
        resetNext.click()
        XCTAssertFalse(resetNext.isEnabled)
        XCTAssertEqual(nextTab.value as? String, "⌃]")
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("shortcuts.next-tab",
            in: try String(contentsOf: configURL(in: fixture), encoding: .utf8)))
        XCTAssertTrue(try String(contentsOf: configURL(in: fixture), encoding: .utf8)
            .contains("shortcuts.previous-tab = \"control+command+u\""))
    }

    func testRestoreShortcutKeepsSearchAndEndsRecordingForTheResetRow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.next-tab = "j"
            shortcuts.previous-tab = "control+command+u"
            """)
        let initial = try Data(contentsOf: config)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, clipboardIsReadOnly: true)
        let window = openShortcuts(in: app)
        let nextTab = shortcut("next-tab", in: window)
        let previousTab = shortcut("previous-tab", in: window)
        let search = searchShortcuts("next tab", in: app)
        XCTAssertTrue(nextTab.waitForExistence(timeout: 5))
        XCTAssertTrue(previousTab.waitForNonExistence(timeout: 5))
        let reset = restoreShortcut("next-tab", in: window)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        XCTAssertEqual(reset.label, "Restore the default shortcut for Next Tab")
        XCTAssertTrue(reset.isHittable)
        XCTAssertTrue(reset.isEnabled, "An inactive stored override must be removable.")
        XCTAssertEqual(nextTab.value as? String, "⌃]", "A bare key falls back before any reset.")
        let issue = window.staticTexts["bailey.settings.shortcuts.issue"]
        XCTAssertTrue(issue.waitForExistence(timeout: 5))
        XCTAssertTrue((issue.value as? String ?? issue.label).contains("using the default shortcut"))
        XCTAssertEqual(try Data(contentsOf: config), initial, "Loading the fallback must preserve the stored override.")
        XCTAssertLessThan(nextTab.frame.maxX, reset.frame.minX)
        XCTAssertTrue(window.frame.contains(reset.frame))

        nextTab.click()
        XCTAssertTrue(recorder(in: window).waitForExistence(timeout: 5))
        reset.click()
        XCTAssertTrue(recorder(in: window).waitForNonExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "next tab")
        XCTAssertFalse(reset.isEnabled)
        XCTAssertEqual(nextTab.value as? String, "⌃]")
        XCTAssertFalse(issue.exists)
        XCTAssertFalse(previousTab.exists)
        let saved = try String(contentsOf: config, encoding: .utf8)
        XCTAssertFalse(WorkspaceUITestSupport.hasConfigAssignment("shortcuts.next-tab", in: saved))
        XCTAssertTrue(saved.contains("shortcuts.previous-tab = \"control+command+u\""))
    }

    func testNativeSearchControlsStayVisibleAtTheTrailingDisplayEdge() throws {
        continueAfterFailure = false
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let settings = openShortcuts(in: app)
        let window = app.windows.firstMatch
        let display = CGDisplayBounds(CGMainDisplayID())
        let original = window.frame
        XCTAssertTrue(display.contains(original), "The fixture must start on the primary display.")
        let move = CGVector(dx: display.maxX - original.maxX - 12, dy: 30)
        let titlebar = window.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.035))
        titlebar.click(forDuration: 0.2, thenDragTo: titlebar.withOffset(move))
        let moved = window.frame
        XCTAssertEqual(moved.maxX, display.maxX - 12, accuracy: 22)

        let textSearch = WorkspaceUITestSupport.element("bailey.settings.shortcuts.search", in: app)
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        let settingsTab = window.buttons["bailey.dock.settings"]
        XCTAssertTrue(settingsTab.isHittable)
        XCTAssertLessThan(settingsTab.frame.midX, textSearch.frame.midX)
        XCTAssertLessThan(textSearch.frame.midX, keySearch.frame.midX)
        for control in [textSearch, keySearch] {
            XCTAssertTrue(control.isHittable)
            XCTAssertTrue(display.contains(control.frame))
            XCTAssertEqual(control.frame.midY, settingsTab.frame.midY, accuracy: 2)
            XCTAssertLessThan(control.frame.maxY, settings.frame.minY)
        }
    }

    private func contextualAction(_ title: String, target: XCUIElement, in app: XCUIApplication) {
        target.rightClick()
        let action = app.menuItems[title].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5), app.debugDescription)
        action.click()
    }

    private func openShortcuts(in app: XCUIApplication) -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let window = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let row = window.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Shortcuts")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), window.debugDescription)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let keySearch = app.windows.firstMatch.buttons["bailey.settings.shortcuts.keySearch"]
        XCTAssertTrue(keySearch.waitForExistence(timeout: 5), window.debugDescription)
        return window
    }

    @discardableResult
    private func searchShortcuts(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let field = WorkspaceUITestSupport.element("bailey.settings.shortcuts.search", in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        field.typeText(text)
        assertValue(text, of: field)
        return field
    }

    private func terminalTab(in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: "bailey.tab.terminal").firstMatch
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

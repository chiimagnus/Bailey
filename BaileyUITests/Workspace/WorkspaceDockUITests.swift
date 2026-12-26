import AppKit
import XCTest

@MainActor
final class WorkspaceDockUITests: XCTestCase {
    func testNewTerminalFromSettingsStaysInTheSettingsTabGroup() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let settingsTab = window.buttons["bailey.dock.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        XCTAssertTrue(settingsTab.isSelected)
        app.typeKey("t", modifierFlags: .command)
        let terminal = window.buttons["bailey.tab.terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        XCTAssertTrue(terminal.isSelected)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5), "The new terminal should replace Settings in the same group.")
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.dock.settings").count, 1)

        app.typeKey("x", modifierFlags: [.command, .shift])
        let plugins = window.buttons["bailey.dock.plugins"]
        let pluginList = window.descendants(matching: .any)["bailey.plugins.list"].firstMatch
        XCTAssertTrue(plugins.waitForExistence(timeout: 8))
        XCTAssertTrue(plugins.isSelected)
        app.typeKey("x", modifierFlags: [.command, .shift])
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.dock.plugins").count, 1)
        XCTAssertTrue(pluginList.waitForExistence(timeout: 5))
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(pluginList.waitForNonExistence(timeout: 5), "A terminal opened from Plugin Center must use its group.")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.terminal").count, 2)
    }

    func testSettingsAndPluginTabsFollowTheSelectedProject() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("alpha/example.txt", text: "Alpha").deletingLastPathComponent()
        let bravo = try fixture.file("bravo/example.txt", text: "Bravo").deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: alpha, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let settingsTab = window.buttons["bailey.dock.settings"]
        let pluginsTab = window.buttons["bailey.dock.plugins"]
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let git = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Git")).firstMatch
        XCTAssertTrue(git.waitForExistence(timeout: 5))
        git.click()
        XCTAssertEqual(settings.label, "Git")
        app.typeKey("x", modifierFlags: [.command, .shift])
        XCTAssertTrue(pluginsTab.waitForExistence(timeout: 5))

        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Open a second fixture project")
        NSWorkspace.shared.open([bravo], withApplicationAt: bundle, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            added.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        func projectRow(_ name: String) -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        let bravoRow = projectRow("bravo")
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            bravoRow.exists && bravoRow.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 10), .completed)
        XCTAssertFalse(settingsTab.exists)
        XCTAssertFalse(pluginsTab.exists)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(settings.label, "General")
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.buttons["bailey.tab.terminal"].isSelected)
        app.typeKey("x", modifierFlags: [.command, .shift])
        XCTAssertTrue(pluginsTab.waitForExistence(timeout: 5))
        XCTAssertTrue(pluginsTab.isSelected)

        projectRow("alpha").click()
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 5))
        XCTAssertTrue(pluginsTab.exists)
        XCTAssertFalse(window.buttons["bailey.tab.terminal"].exists)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(settings.label, "Git")

        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning },
                                                object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 15), .completed)
        app.launchEnvironment["BAILEY_UI_TEST_PROJECT"] = nil
        app.launch()
        app.activate()
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10))
        XCTAssertTrue(pluginsTab.exists)
        XCTAssertTrue(settingsTab.isSelected)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        XCTAssertEqual(settings.label, "General", "Restoring the tab does not restore its temporary page history")
        XCTAssertFalse(window.buttons["bailey.tab.terminal"].exists)

        let restoredBravo = projectRow("bravo")
        XCTAssertTrue(restoredBravo.waitForExistence(timeout: 5))
        restoredBravo.click()
        XCTAssertTrue(window.buttons["bailey.tab.terminal"].waitForExistence(timeout: 8))
        XCTAssertTrue(settingsTab.exists)
        XCTAssertTrue(pluginsTab.isSelected)
        app.typeKey("x", modifierFlags: [.command, .shift])
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.dock.plugins").count, 1)
    }

    func testOrderedTabShortcutsIncludeSettingsAndPluginCenterInTheForegroundWindow() throws {
        continueAfterFailure = false
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", clipboardIsReadOnly: true)
        let window = app.windows["main-AppWindow-1"]
        let settingsTab = window.buttons["bailey.dock.settings"]
        let pluginsTab = window.buttons["bailey.dock.plugins"]
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let plugins = window.descendants(matching: .any)["bailey.plugins.detail"].firstMatch
        func waitForSelection(_ tab: XCUIElement) {
            let active = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in tab.exists && tab.isSelected },
                                                    object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [active], timeout: 5), .completed, tab.debugDescription)
        }

        app.typeKey("t", modifierFlags: .command)
        let terminalTab = window.buttons["bailey.tab.terminal"]
        waitForSelection(terminalTab)
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        let git = settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", "Git")).firstMatch
        XCTAssertTrue(git.waitForExistence(timeout: 5))
        git.click()
        XCTAssertEqual(settings.label, "Git")
        app.typeKey("x", modifierFlags: [.command, .shift])
        XCTAssertTrue(plugins.waitForExistence(timeout: 5))
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5), "Both tools must share the terminal's tab strip.")

        app.typeKey("[", modifierFlags: .control)
        waitForSelection(settingsTab)
        XCTAssertEqual(settings.label, "Git")
        XCTAssertTrue(plugins.waitForNonExistence(timeout: 5))
        app.typeKey("]", modifierFlags: .control)
        waitForSelection(pluginsTab)
        XCTAssertTrue(plugins.exists)

        app.typeKey("1", modifierFlags: .control)
        waitForSelection(terminalTab)
        let order = [settingsTab, pluginsTab, terminalTab].sorted { $0.frame.midX < $1.frame.midX }
        let start = try XCTUnwrap(order.firstIndex(of: terminalTab))
        for (index, tab) in order.enumerated() {
            app.typeKey(String(index + 1), modifierFlags: .control)
            waitForSelection(tab)
        }
        app.typeKey("1", modifierFlags: .control)
        waitForSelection(terminalTab)
        for offset in 1...order.count {
            app.typeKey("]", modifierFlags: .control)
            waitForSelection(order[(start + offset) % order.count])
        }
        app.typeKey("1", modifierFlags: .control)
        waitForSelection(terminalTab)

        app.typeKey("p", modifierFlags: .command)
        let palette = window.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(palette.waitForExistence(timeout: 5))
        palette.typeText("previous tab")
        let previous = window.buttons.matching(identifier: "bailey.commandPalette.result")
            .matching(NSPredicate(format: "value == %@", "previous-tab")).firstMatch
        XCTAssertTrue(previous.waitForExistence(timeout: 5))
        previous.click()
        waitForSelection(order[(start + order.count - 1) % order.count])

        app.typeKey("x", modifierFlags: [.command, .shift])
        waitForSelection(pluginsTab)
        app.typeKey("n", modifierFlags: [.command, .shift])
        let other = app.windows.containing(.button, identifier: "bailey.blankTab.addProject").firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 8))
        XCTAssertNotEqual(other.identifier, window.identifier)
        app.typeKey("]", modifierFlags: .control)
        XCTAssertTrue(other.buttons["bailey.blankTab.addProject"].exists)
        XCTAssertTrue(pluginsTab.isSelected, "The foreground window cannot advance tabs in the background window.")
    }

    func testWorkCompositionKeepsNativeInputAndRestoresItsThreeMembersAfterQuit() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("composition-source.txt", text: "source before native edits\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        if git.waitForExistence(timeout: 8) {
            try WorkspaceUITestSupport.visibleDockTabPoint(git, id: "bailey.dock.git", in: window).rightClick()
            let close = app.menuItems["Close Tab"]
            XCTAssertTrue(close.waitForExistence(timeout: 8))
            close.click()
            XCTAssertTrue(git.waitForNonExistence(timeout: 8))
        }
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 12))
        files.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let editorTab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(editorTab.waitForExistence(timeout: 12))
        try WorkspaceUITestSupport.visibleDockTabPoint(editorTab, id: "bailey.tab.file", in: window).click()
        XCTAssertTrue(editorTab.isSelected)
        try WorkspaceUITestSupport.dragTabToStack(files, on: editorTab, in: window)
        let outer = WorkspaceUITestSupport.element("bailey.dock.composition", in: app)
        XCTAssertTrue(outer.waitForExistence(timeout: 12))
        let filesMember = WorkspaceUITestSupport.element("bailey.dock.composition.member.files", in: app)
        XCTAssertTrue(filesMember.exists)
        app.typeKey("t", modifierFlags: .command)
        let terminalTab = WorkspaceUITestSupport.element("bailey.tab.terminal", in: app)
        XCTAssertTrue(terminalTab.waitForExistence(timeout: 10))

        func shell(_ marker: URL) throws -> String {
            try WorkspaceUITestSupport.selectASCIIInputSource()
            app.typeText("printf '%s' $$ > '\(marker.path)'")
            app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
            let result = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? String(contentsOf: marker, encoding: .utf8).isEmpty) == false
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [result], timeout: 12), .completed,
                           "Input must reach the actual terminal, not the editor or a parked surface")
            return try String(contentsOf: marker, encoding: .utf8)
        }
        let before = try shell(fixture.root.appendingPathComponent("dock-before.pid"))
        try WorkspaceUITestSupport.visibleDockTabPoint(outer, id: "bailey.dock.composition", in: window).click()
        try WorkspaceUITestSupport.dragTabToStack(terminalTab, on: outer, in: window)
        XCTAssertTrue(terminalTab.waitForNonExistence(timeout: 10))

        func terminalBody(in owner: XCUIElement) throws -> XCUICoordinate {
            let header = owner.buttons.matching(NSPredicate(
                format: "identifier BEGINSWITH %@ AND identifier != %@ AND label != %@",
                "bailey.dock.composition.member.", "bailey.dock.composition.member.files", file.lastPathComponent
            )).firstMatch
            XCTAssertTrue(header.waitForExistence(timeout: 10))
            XCTAssertEqual(header.value as? String, "Expanded")
            let y = header.frame.maxY + 32
            XCTAssertLessThan(y, owner.frame.maxY)
            return owner.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: header.frame.midX - owner.frame.minX, dy: y - owner.frame.minY))
        }
        let editor = window.textViews.matching(NSPredicate(format: "value CONTAINS %@", "source before native edits")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        editor.typeText("Dock composite native edit")
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "Dock composite native edit"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 12), .completed)
        try terminalBody(in: window).click()
        XCTAssertEqual(try shell(fixture.root.appendingPathComponent("dock-rejoined.pid")), before)

        app.typeKey("q", modifierFlags: .command)
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 15), .completed)
        app.launch()
        app.activate()
        let reopened = app.windows.firstMatch
        XCTAssertTrue(reopened.waitForExistence(timeout: 15))
        XCTAssertTrue(outer.waitForExistence(timeout: 15))
        XCTAssertTrue(filesMember.exists)
        XCTAssertTrue(reopened.textViews.matching(NSPredicate(
            format: "value CONTAINS %@", "Dock composite native edit")).firstMatch.waitForExistence(timeout: 12))
        try terminalBody(in: reopened).click()
        XCTAssertNotEqual(try shell(fixture.root.appendingPathComponent("dock-restored.pid")), before)
    }

    func testClickingWorkCompositionRestoresItsFoldedEditorAndNativeInput() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let initial = "original stack document\n"
        let file = try fixture.file("stack-source.txt", text: initial)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let fileTab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(fileTab.waitForExistence(timeout: 12))
        try WorkspaceUITestSupport.dragTabToStack(files, on: fileTab, in: window)
        let stack = WorkspaceUITestSupport.element("bailey.dock.composition", in: app)
        XCTAssertTrue(stack.waitForExistence(timeout: 12))
        let header = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@",
            "bailey.dock.composition.member.", file.lastPathComponent)).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 8))
        XCTAssertEqual(header.value as? String, "Expanded")
        header.click()
        XCTAssertEqual(header.value as? String, "Collapsed")

        try WorkspaceUITestSupport.visibleDockTabPoint(git, id: "bailey.dock.git", in: window).click()
        try WorkspaceUITestSupport.visibleDockTabPoint(stack, id: "bailey.dock.composition", in: window).click()
        let expanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            header.value as? String == "Expanded"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 8), .completed,
                       "Entering the stack by clicking its tab must restore its work member")
        let editor = window.textViews.matching(NSPredicate(format: "value CONTAINS %@", initial)).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 8))
        func typeAndSave(_ text: String) {
            app.typeKey("a", modifierFlags: .command)
            app.typeText(text)
            app.typeKey("s", modifierFlags: .command)
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? String(contentsOf: file, encoding: .utf8)) == text
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 8), .completed)
        }
        typeAndSave("The reopened stack received native input")

        header.click()
        XCTAssertEqual(header.value as? String, "Collapsed")
        try WorkspaceUITestSupport.visibleDockTabPoint(stack, id: "bailey.dock.composition", in: window).click()
        XCTAssertEqual(header.value as? String, "Collapsed", "Reselecting the active stack must not steal Files input")
        app.typeKey("1", modifierFlags: .control)
        let restoredByCommand = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            header.value as? String == "Expanded"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restoredByCommand], timeout: 8), .completed)
        typeAndSave("The work-tab shortcut received native input")
    }

    func testToolCompositionShortcutRestoresHiddenGitAndClosesOuterTab() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("composition-original.txt", text: "original commit\n")
        try fixture.initializeGit()
        let latest = try fixture.file("composition-latest.txt", text: "second commit\n")
        try fixture.git(["add", "--", latest.lastPathComponent])
        try fixture.git(["commit", "-qm", "Composition latest"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        XCTAssertTrue(git.waitForExistence(timeout: 15))

        try WorkspaceUITestSupport.dragTabToStack(files, on: git, in: window)
        let outer = WorkspaceUITestSupport.element("bailey.dock.composition", in: app)
        let filesFold = WorkspaceUITestSupport.element("bailey.dock.composition.member.files", in: app)
        let gitFold = WorkspaceUITestSupport.element("bailey.dock.composition.member.git", in: app)
        XCTAssertTrue(outer.waitForExistence(timeout: 15))
        XCTAssertTrue(files.waitForNonExistence(timeout: 8))
        XCTAssertFalse(git.exists, "An embedded tool has a disclosure, not another Dock tab")
        XCTAssertTrue(filesFold.isHittable && gitFold.isHittable)

        let latestCommit = app.buttons["Composition latest"]
        XCTAssertTrue(latestCommit.waitForExistence(timeout: 20))
        XCTAssertTrue(latestCommit.isHittable)
        latestCommit.click()
        latestCommit.click()
        let initialGraphSelection = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            latestCommit.exists && latestCommit.isSelected && latestCommit.value as? String == "Collapsed"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [initialGraphSelection], timeout: 8), .completed)
        app.typeKey("e", modifierFlags: [.command, .shift])
        gitFold.click()
        let folded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            gitFold.value as? String == "Collapsed"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [folded], timeout: 8), .completed)

        app.typeKey("g", modifierFlags: [.command, .shift])
        let graph = WorkspaceUITestSupport.element("bailey.git.graph.scroll", in: app)
        let revealed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            gitFold.value as? String == "Expanded" && graph.exists && latestCommit.exists
        }, object: nil)
        // AppKit may report a visible compact row as not hittable. Verify
        // disclosure here, and require the real key events below to reach Graph.
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 12), .completed)
        XCTAssertTrue(outer.isSelected)
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.space, modifierFlags: [])
        let previousCommit = app.buttons["E2E fixture history"]
        let previousExpanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            previousCommit.exists && previousCommit.isSelected && previousCommit.value as? String == "Expanded"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [previousExpanded], timeout: 10), .completed,
                       "The real keys must select and expand the previous commit, without a pointer click")

        let historical = window.descendants(matching: .any)
            .matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", " + original.lastPathComponent)).firstMatch
        func visibleHistoryFile() -> Bool {
            guard historical.exists else { return false }
            return historical.frame.intersection(graph.frame).height > 4
        }
        // The compact composition can virtualize the file below the expanded
        // commit. Enter its first child to let the graph scroll it into view.
        for _ in 0..<3 where !visibleHistoryFile() {
            app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: [])
            let childVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in visibleHistoryFile() }, object: nil)
            if XCTWaiter.wait(for: [childVisible], timeout: 2) == .completed { break }
        }
        XCTAssertTrue(visibleHistoryFile(), "Graph keyboard navigation must reveal the original commit's file")

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(outer.waitForNonExistence(timeout: 12))
        XCTAssertFalse(filesFold.exists || gitFold.exists)
        XCTAssertTrue(window.exists)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testDraggingToVisibleCompositionMarkerAndResizingItsNativeDivider() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("dock-drag.txt", text: "kept by docking\n")
        try fixture.initializeGit()
        let initialHead = try fixture.git(["rev-parse", "HEAD"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        XCTAssertTrue(git.waitForExistence(timeout: 15))
        let frame = window.frame
        try WorkspaceUITestSupport.dragTabToStack(files, on: git, in: window)

        let outer = WorkspaceUITestSupport.element("bailey.dock.composition", in: app)
        let divider = WorkspaceUITestSupport.element("bailey.dock.composition.divider", in: app)
        let gitFold = WorkspaceUITestSupport.element("bailey.dock.composition.member.git", in: app)
        let filesFold = WorkspaceUITestSupport.element("bailey.dock.composition.member.files", in: app)
        XCTAssertTrue(outer.waitForExistence(timeout: 12))
        try WorkspaceUITestSupport.visibleDockTabPoint(outer, id: "bailey.dock.composition", in: window).rightClick()
        XCTAssertTrue(app.menuItems["Disband Panel Group"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.menuItems["Arrange Side by Side"].exists)
        XCTAssertTrue(app.menuItems["Detach Git Manager"].exists)
        XCTAssertTrue(app.menuItems["Close Tab"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(divider.waitForExistence(timeout: 12))
        XCTAssertFalse(files.exists || git.exists)
        XCTAssertTrue(gitFold.isHittable && filesFold.isHittable)
        let before = divider.frame.midY
        let filesBefore = filesFold.frame.midY
        let drag = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        drag.click(forDuration: 0.25, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: 45)))
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            divider.frame.midY > before + 22 && filesFold.frame.midY > filesBefore + 22
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 8), .completed)

        let afterDrag = divider.frame.midY
        let filesAfterDrag = filesFold.frame.midY
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        let resizedByKeyboard = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            divider.frame.midY < afterDrag - 4 && filesFold.frame.midY < filesAfterDrag - 4
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resizedByKeyboard], timeout: 5), .completed,
                       "A true Up Arrow must move a focused vertical divider and its adjacent panel")
        XCTAssertEqual(window.frame, frame, "Resizing a composition must not move or resize its window")
        XCTAssertTrue(outer.exists && gitFold.isHittable && filesFold.isHittable)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), initialHead)
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "kept by docking\n")
    }

    func testSettingsCanStackWithAnEditorAndReopenItsCollapsedMember() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("settings-stack.txt", text: "Editor stays in the stack\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let fileTab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(fileTab.waitForExistence(timeout: 10))

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let settingsTab = window.buttons["bailey.dock.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertTrue(settingsTab.exists)
        try WorkspaceUITestSupport.visibleDockTabPoint(fileTab, id: "bailey.tab.file", in: window).click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5), "The editor must be the displayed target before dragging")
        try WorkspaceUITestSupport.dragTabToStack(settingsTab, on: fileTab, in: window)

        let member = window.buttons["bailey.dock.composition.member.settings"]
        XCTAssertTrue(member.waitForExistence(timeout: 10), window.debugDescription)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertFalse(settingsTab.exists)
        member.click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertEqual(member.value as? String, "Collapsed")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertEqual(member.value as? String, "Expanded")
        XCTAssertFalse(settingsTab.exists, "Opening Settings must reuse the leaf inside the stack")
        XCTAssertTrue(window.textViews.matching(
            NSPredicate(format: "value CONTAINS %@", "Editor stays in the stack")
        ).firstMatch.exists)
        XCTAssertEqual(app.windows.count, 1)
    }

    func testProjectlessDockCreatesTerminalAndReusesSettingsInsideItsStack() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let title = window.title
        let projects = window.buttons.matching(identifier: "bailey.project.row")
        XCTAssertEqual(projects.count, 0)
        XCTAssertFalse(window.staticTexts["Finding repository…"].exists)

        app.typeKey(",", modifierFlags: .command)
        let settingsTab = window.buttons["bailey.dock.settings"]
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        try WorkspaceUITestSupport.visibleDockTabPoint(settingsTab, id: "bailey.dock.settings", in: window).hover()
        let add = window.buttons.matching(identifier: "bailey.dock.newTab").firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.click()
        let newTerminal = app.popovers.firstMatch.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "New Terminal")
        ).firstMatch
        XCTAssertTrue(newTerminal.waitForExistence(timeout: 8))
        newTerminal.click()
        let terminalTab = window.buttons["bailey.tab.terminal"]
        XCTAssertTrue(terminalTab.waitForExistence(timeout: 10))
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertEqual(projects.count, 0, "Creating a shell must not require a project")
        try WorkspaceUITestSupport.selectASCIIInputSource()

        func shellPID(_ name: String) throws -> Int {
            let marker = fixture.root.appendingPathComponent(name)
            app.typeText("printf '%s' $$ > '\(marker.path)'")
            app.typeKey(.return, modifierFlags: [])
            let wrotePID = NSPredicate { _, _ in
                guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return false }
                return Int(text) != nil
            }
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: wrotePID, object: nil)],
                                          timeout: 10), .completed)
            return try XCTUnwrap(Int(String(contentsOf: marker, encoding: .utf8)))
        }
        let before = try shellPID("before-stacking.pid")
        let frameBeforeDrag = window.frame
        try WorkspaceUITestSupport.dragTabToStack(settingsTab, on: terminalTab, in: window)
        XCTAssertEqual(window.frame, frameBeforeDrag, "Dragging a Dock tab must not drag the native window")
        let settingsMember = window.buttons["bailey.dock.composition.member.settings"]
        let terminalMember = window.buttons["bailey.dock.composition.member.tab"]
        XCTAssertTrue(settingsMember.waitForExistence(timeout: 10), window.debugDescription)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertTrue(terminalMember.exists)
        settingsMember.click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        XCTAssertEqual(settingsMember.value as? String, "Collapsed")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        XCTAssertEqual(settingsMember.value as? String, "Expanded")
        XCTAssertFalse(settingsTab.exists, "Settings must stay in the existing stack")
        terminalMember.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1))
            .withOffset(CGVector(dx: 0, dy: 28)).click()
        XCTAssertEqual(try shellPID("after-stacking.pid"), before, "Moving tabs must retain the same shell")
        terminalMember.hover()
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.click()
        let newBrowser = app.popovers.firstMatch.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "New Browser Tab")
        ).firstMatch
        XCTAssertTrue(newBrowser.waitForExistence(timeout: 8))
        newBrowser.click()
        let browser = window.buttons["bailey.tab.browser"]
        XCTAssertTrue(browser.waitForExistence(timeout: 10))
        XCTAssertEqual(projects.count, 0)
        XCTAssertEqual(window.title, title)
        XCTAssertEqual(app.windows.count, 1)

        let browserTitle = browser.label
        let workspaceMenu = try WorkspaceUITestSupport.openMenuBarItem("Workspace", in: app, window: window)
        workspaceMenu.menuItems["Tabs"].hover()
        let browserCommand = WorkspaceUITestSupport.menuItem(browserTitle, in: app)
        XCTAssertTrue(browserCommand.waitForExistence(timeout: 5),
                      "Native menu tracking must keep tabs from a projectless workspace")
        browserCommand.click()
        XCTAssertTrue(browser.exists)
    }

    func testFullScreenReclaimsTrafficLightSpaceAndRestoresItOnExit() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let left = window.buttons["bailey.dock.sidebar.left"]
        let right = window.buttons["bailey.dock.sidebar.right"]
        let projects = window.buttons["bailey.dock.files"]
        let strip = window.scrollViews.containing(.button, identifier: "bailey.dock.files").firstMatch
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        XCTAssertTrue(right.exists && projects.exists && strip.exists)
        let windowedInset = left.frame.minX - window.frame.minX
        XCTAssertEqual(windowedInset, 80, accuracy: 3)
        // A narrow strip may scroll its leading content inset out of view.
        // The gap to the viewport, not the scrolling tab, must stay fixed.
        let windowedGap = strip.frame.minX - left.frame.maxX
        XCTAssertEqual(windowedGap, 4, accuracy: 2)
        func expect(_ label: String, _ predicate: @escaping () -> Bool) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 15), .completed, label)
        }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        app.typeKey("f", modifierFlags: [.control, .command])
        expect("Native fullscreen removes the traffic-light reservation") {
            left.exists && abs(left.frame.minX - window.frame.minX - 4) < 3
                && projects.exists && strip.exists
                && abs(strip.frame.minX - left.frame.maxX - windowedGap) < 3
        }
        XCTAssertEqual(left.frame.midY, projects.frame.midY, accuracy: 2)
        XCTAssertTrue(strip.frame.contains(projects.frame))
        left.click()
        expect("Fullscreen left side folds without moving its button") {
            !projects.exists && left.label == "Show Left Panels" && abs(left.frame.minX - window.frame.minX - 4) < 3
        }
        left.click()
        expect("Fullscreen left side restores") { projects.exists && left.label == "Hide Left Panels" }
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).hover()
        app.typeKey("f", modifierFlags: [.control, .command])
        expect("Windowed traffic-light reservation restored") {
            left.exists && projects.exists && abs(left.frame.minX - window.frame.minX - windowedInset) < 3
        }
        XCTAssertEqual(strip.frame.minX - left.frame.maxX, windowedGap, accuracy: 3)
        XCTAssertTrue(strip.frame.intersects(projects.frame))
    }

    func testCustomSideToggleShortcutsReachTheRealDock() throws {
        try verifySideToggleShortcuts(physicalPunctuation: false)
    }

    func testPhysicalOptionCommandBackslashReachesTheRealDock() throws {
        try WorkspaceUITestSupport.requirePhysicalKeyboardAccess()
        try verifySideToggleShortcuts(physicalPunctuation: true)
    }

    private func verifySideToggleShortcuts(physicalPunctuation: Bool) throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: #"""
            shortcuts.toggle-left-panels = "command+b"
            shortcuts.toggle-right-panels = "option+command+\\"
            """# + "\n")
        let project = try fixture.file("Project/readme.txt", text: "original\n").deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, project: project,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let left = window.buttons["bailey.dock.sidebar.left"]
        let right = window.buttons["bailey.dock.sidebar.right"]
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        XCTAssertTrue(right.waitForExistence(timeout: 10))
        func expect(_ button: XCUIElement, _ label: String) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                button.exists && button.label == label
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 5), .completed, label)
        }
        expect(left, "Hide Left Panels")
        expect(right, "Hide Right Panels")
        if physicalPunctuation {
            try WorkspaceUITestSupport.pressPhysicalShortcut(in: app, key: 42, flags: [.command, .option])
            expect(right, "Show Right Panels")
            expect(left, "Hide Left Panels")
            try WorkspaceUITestSupport.pressPhysicalShortcut(in: app, key: 42, flags: [.command, .option])
            expect(right, "Hide Right Panels")
        } else {
            app.typeKey("b", modifierFlags: .command)
            expect(left, "Show Left Panels")
            expect(right, "Hide Right Panels")
            app.typeKey("b", modifierFlags: .command)
            expect(left, "Hide Left Panels")
        }
    }

    func testEitherCommandKeyTriggersTheSameDockAction() throws {
        continueAfterFailure = false
        try WorkspaceUITestSupport.requirePhysicalKeyboardAccess()
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.toggle-left-panels = "command+b"
            """ + "\n")
        let project = try fixture.file("Project/readme.txt", text: "original\n").deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    configurationHome: fixture.root, project: project,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let left = window.buttons["bailey.dock.sidebar.left"]
        let right = window.buttons["bailey.dock.sidebar.right"]
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        func press(_ bits: UInt) throws {
            try WorkspaceUITestSupport.pressPhysicalShortcut(in: app, key: 11,
                flags: NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | bits))
        }
        func expect(_ button: XCUIElement, _ label: String) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                button.exists && button.label == label
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 5), .completed, label)
        }
        try press(8)
        expect(left, "Show Left Panels")
        expect(right, "Hide Right Panels")
        try press(16)
        expect(left, "Hide Left Panels")
        expect(right, "Hide Right Panels")
        try press(24)
        expect(left, "Show Left Panels")
        try press(16)
        expect(left, "Hide Left Panels")
        expect(right, "Hide Right Panels")
    }

    func testSideButtonsFoldAndRestoreExistingDockWithoutClosingTabs() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "let restoredAfterFolding = true\n"
        let file = try fixture.file("fold.swift", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let left = window.buttons["bailey.dock.sidebar.left"]
        let right = window.buttons["bailey.dock.sidebar.right"]
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        XCTAssertTrue(right.waitForExistence(timeout: 10))
        files.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        let originalWindow = window.frame
        let originalEditor = editor.frame
        let originalDividers = dividers.allElementsBoundByIndex.map(\.frame.midX).sorted()
        XCTAssertEqual(originalDividers.count, 2)
        XCTAssertEqual(left.frame.midY, tab.frame.midY, accuracy: 2)
        XCTAssertEqual(right.frame.midY, tab.frame.midY, accuracy: 2)
        let leftX = left.frame.midX, rightX = right.frame.midX

        func expect(_ label: String, _ predicate: @escaping () -> Bool) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 10), .completed, label)
        }
        let workspace = app.menuBarItems["Workspace"]
        workspace.click()
        XCTAssertTrue(workspace.menuItems["Hide Left Panels"].exists)
        workspace.menuItems["Hide Right Panels"].click()
        expect("Right tools hidden, work expands, left unchanged") {
            !git.exists && files.exists && dividers.count == 1
                && editor.frame.width > originalEditor.width + 20 && right.label == "Show Right Panels"
        }
        XCTAssertEqual(dividers.firstMatch.frame.midX, originalDividers[0], accuracy: 2)
        XCTAssertEqual(right.frame.midX, rightX, accuracy: 3)
        workspace.click()
        XCTAssertTrue(workspace.menuItems["Show Right Panels"].exists)
        XCTAssertFalse(workspace.menuItems["Hide Right Panels"].exists)
        workspace.menuItems["Hide Left Panels"].click()
        expect("Both sides hidden, one full-width work area") {
            !git.exists && !files.exists && dividers.count == 0
                && left.label == "Show Left Panels" && editor.frame.width > originalEditor.width + 50
        }
        XCTAssertEqual(left.frame.midX, leftX, accuracy: 3)
        XCTAssertEqual(right.frame.midX, rightX, accuracy: 3)
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertTrue(tab.exists)
        right.click()
        expect("Original right side restored") {
            git.exists && !row.exists && dividers.count == 1 && right.label == "Hide Right Panels"
        }
        XCTAssertEqual(dividers.firstMatch.frame.midX, originalDividers[1], accuracy: 2)
        left.click()
        expect("Original left side restored") { files.exists && row.exists && dividers.count == 2 && left.label == "Hide Left Panels" }
        let restored = dividers.allElementsBoundByIndex.map(\.frame.midX).sorted()
        XCTAssertEqual(restored[0], originalDividers[0], accuracy: 2)
        XCTAssertEqual(restored[1], originalDividers[1], accuracy: 2)
        XCTAssertEqual(editor.frame.width, originalEditor.width, accuracy: 2)
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(window.frame.origin.x, originalWindow.origin.x, accuracy: 2)
        XCTAssertEqual(window.frame.origin.y, originalWindow.origin.y, accuracy: 2)

        // A tab's AX frame can extend past the scroll viewport. Exercise its
        // actually visible portion (the same clipped range used for dragging).
        func clickVisibleTool(_ id: String) {
            let tab = window.buttons[id]
            let strip = window.scrollViews.containing(.button, identifier: id).firstMatch
            XCTAssertTrue(tab.exists && strip.exists)
            let viewport = strip.frame.insetBy(dx: 4, dy: 0)
            let visible = tab.frame.intersection(viewport)
            XCTAssertGreaterThan(visible.width, 8)
            window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: visible.midX - window.frame.minX, dy: visible.midY - window.frame.minY
            )).click()
        }
        clickVisibleTool("bailey.dock.git")
        expect("Restored Git tab accepts a click") { row.exists && git.isSelected }
        clickVisibleTool("bailey.dock.files")
        expect("Restored Files tab accepts a click") { row.exists }
        left.click()
        expect("Active left panel hidden") { !files.exists && left.label == "Show Left Panels" }
        app.typeKey("a", modifierFlags: .command)
        app.typeText(source + "// retained\n")
        expect("Keyboard focus handed to the work pane") { (editor.value as? String)?.contains("// retained") == true }
        left.click()
        expect("Same tools reopen without a duplicate tab") { files.exists && row.exists }
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1)
    }

    func testSideButtonsFollowMixedGroupsAndNewIndependentEdges() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("mixed.swift", text: "let mixed = true\n")
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: """
            shortcuts.toggle-left-panels = "control+command+j"
            shortcuts.toggle-right-panels = "control+command+u"
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: home.root, project: fixture.root)
        let window = app.windows.firstMatch
        let left = window.buttons["bailey.dock.sidebar.left"]
        let right = window.buttons["bailey.dock.sidebar.right"]
        let files = window.buttons["bailey.dock.files"]
        XCTAssertTrue(files.waitForExistence(timeout: 10))
        files.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let work = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(work.waitForExistence(timeout: 10))
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        func expect(_ label: String, _ predicate: @escaping () -> Bool) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 10), .completed, label)
        }
        func dragTool(_ id: String, to destination: CGVector) {
            let tab = window.buttons[id]
            let strip = window.scrollViews.containing(.button, identifier: id).firstMatch
            XCTAssertTrue(tab.exists && strip.exists)
            let visible = tab.frame.intersection(strip.frame.insetBy(dx: 4, dy: 0))
            XCTAssertGreaterThan(visible.width, 8)
            let origin = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: visible.midX - window.frame.minX, dy: visible.midY - window.frame.minY
            ))
            // Let the existing tab hover rule distinguish a tab drag from
            // dragging the native window after leaving a system menu.
            origin.hover()
            let frame = window.frame
            origin.click(forDuration: 0.25, thenDragTo: window.coordinate(withNormalizedOffset: destination))
            XCTAssertEqual(window.frame.origin.x, frame.origin.x, accuracy: 2)
            XCTAssertEqual(window.frame.origin.y, frame.origin.y, accuracy: 2)
        }
        let workspace = app.menuBarItems["Workspace"]
        app.typeKey("j", modifierFlags: [.control, .command])
        expect("Customized left shortcut folds the existing side") { left.label == "Show Left Panels" && dividers.count == 1 }
        app.typeKey("j", modifierFlags: [.control, .command])
        expect("Customized left shortcut restores the existing side") { left.label == "Hide Left Panels" && dividers.count == 2 }
        dragTool("bailey.dock.files", to: CGVector(dx: 0.5, dy: 0.5))
        expect("Merging Files into work removes only the left toggle") { !left.exists && right.exists && dividers.count == 1 }
        workspace.click()
        XCTAssertFalse(workspace.menuItems["Hide Left Panels"].exists || workspace.menuItems["Show Left Panels"].exists)
        XCTAssertTrue(workspace.menuItems["Hide Right Panels"].exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("j", modifierFlags: [.control, .command])
        XCTAssertFalse(left.exists)
        XCTAssertEqual(dividers.count, 1)
        dragTool("bailey.dock.git", to: CGVector(dx: 0.5, dy: 0.5))
        expect("All tools are now ordinary tabs, no side buttons") {
            !left.exists && !right.exists && dividers.count == 0 && work.exists && files.exists
        }
        files.click()
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertFalse(left.exists || right.exists, "Selecting a tool inside a mixed group must not add a side toggle")
        workspace.click()
        for title in ["Hide Left Panels", "Show Left Panels", "Hide Right Panels", "Show Right Panels"] {
            XCTAssertFalse(workspace.menuItems[title].exists, title)
        }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("u", modifierFlags: [.control, .command])
        XCTAssertTrue(files.exists)
        XCTAssertEqual(dividers.count, 0)
        dragTool("bailey.dock.files", to: CGVector(dx: 0.98, dy: 0.5))
        expect("Splitting Files to a real right side creates the toggle") { right.exists && !left.exists && dividers.count == 1 }
        workspace.click()
        XCTAssertTrue(workspace.menuItems["Hide Right Panels"].exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("u", modifierFlags: [.control, .command])
        expect("The new independent side folds, the mixed work group remains") {
            !files.exists && work.exists && dividers.count == 0 && right.label == "Show Right Panels"
        }
        app.typeKey("u", modifierFlags: [.control, .command])
        expect("Files restores to its original group") { files.exists && dividers.count == 1 && right.label == "Hide Right Panels" }
    }

    func testEnabledHoverCloseUsesItsOwnHitTargetAndPreservesTheActiveFile() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("First.swift", text: "let first = 1\n")
        let second = try fixture.file("Second.swift", text: "let second = 2\n")
        let home = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 10))
        files.click()
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 10))
        firstRow.doubleClick()
        XCTAssertTrue(secondRow.waitForExistence(timeout: 10))
        secondRow.doubleClick()
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        let secondTab = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 10))
        XCTAssertTrue(secondTab.waitForExistence(timeout: 10))
        let close = window.buttons.matching(identifier: "bailey.tab.close").firstMatch
        firstTab.hover()
        XCTAssertFalse(close.exists)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        let general = settings.outlines.staticTexts["General"].firstMatch
        XCTAssertTrue(general.waitForExistence(timeout: 5))
        general.click()
        let toggle = settings.descendants(matching: .any)["bailey.settings.showTabCloseOnHover"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(String(describing: toggle.value ?? ""), "0")
        toggle.click()
        XCTAssertEqual(String(describing: toggle.value ?? ""), "1")
        let config = home.root.appendingPathComponent(".config/bailey-dev/config.toml")
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("workspace.show-tab-close-on-hover = true"))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))

        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.hover()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        let frame = firstTab.frame
        firstTab.hover()
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        XCTAssertEqual(close.label, "Close Tab")
        XCTAssertEqual(firstTab.frame.width, frame.width, accuracy: 1)
        let closeFrame = close.frame
        XCTAssertLessThan(closeFrame.midX, frame.midX)
        XCTAssertTrue(frame.contains(CGPoint(x: closeFrame.midX, y: closeFrame.midY)))
        // A hover-only control disappears if XCTest scrolls it into view before clicking.
        // Click its measured on-screen position directly without automatic scrolling.
        let windowFrame = window.frame
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: closeFrame.midX - windowFrame.minX, dy: closeFrame.midY - windowFrame.minY)).click()
        XCTAssertTrue(firstTab.waitForNonExistence(timeout: 10))
        XCTAssertTrue(secondTab.exists)
        XCTAssertEqual(editor.value as? String, "let second = 2\n")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "let first = 1\n")
        XCTAssertTrue(files.exists)
    }

    func testDockTabIconsStayVisibleAndSelectWithoutClosingWhenHovered() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "let iconRemainsVisible = true\n"
        let file = try fixture.file("Icon.swift", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 10))
        files.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)

        func iconPixels(_ element: XCUIElement) throws -> [NSColor] {
            let screenshot = try XCTUnwrap(element.screenshot().image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot))
            let scale = CGFloat(bitmap.pixelsWide) / element.frame.width
            let halfHeight = Int(6 * scale), midY = bitmap.pixelsHigh / 2
            return ((midY - halfHeight)..<(midY + halfHeight)).flatMap { y in
                (Int(4 * scale)..<Int(18 * scale)).compactMap { x in
                    bitmap.colorAt(x: x, y: y)
                }
            }
        }
        for item in [files, tab] {
            editor.hover()
            let initial = try iconPixels(item)
            XCTAssertGreaterThan(Set(initial).count, 3, "The icon slot must contain a rendered glyph")
            let leftIcon = item.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                .withOffset(CGVector(dx: 11, dy: 0))
            leftIcon.hover()
            XCTAssertTrue(try iconPixels(item) == initial, "Hover must not replace the Dock tab's leading icon")
            leftIcon.click()
            XCTAssertTrue(item.exists, "Clicking the formerly close-only slot must leave the tab open")
        }
        XCTAssertEqual(editor.value as? String, source)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 10), "The icon selects the file for the native shortcut")
        XCTAssertTrue(files.exists)
        row.doubleClick()
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let close = WorkspaceUITestSupport.menuItem("Close Tab", in: menu)
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.click()
        XCTAssertTrue(tab.waitForNonExistence(timeout: 10), "The tab context menu still closes the file")
        XCTAssertTrue(files.exists && window.exists)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testHoveringPaneContentRevealsHeaderActionsWithoutTakingEditorFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("hover.swift", text: "let initial = 1\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        let filesTarget = files.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        filesTarget.click()
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.map(\.frame.midX).sorted()
        XCTAssertEqual(dividers.count, 2)
        let emptyRange = dividers[0]..<dividers[1]
        let emptyBody = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: (dividers[0] + dividers[1]) / 2 - window.frame.minX, dy: window.frame.height * 0.65
        ))
        func expectEmptyAction(_ visible: Bool) {
            let state = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (WorkspaceUITestSupport.dockNewTabButton(in: window, within: emptyRange) != nil) == visible
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 5), .completed)
        }
        filesTarget.hover()
        expectEmptyAction(false)
        emptyBody.hover()
        expectEmptyAction(true)
        emptyBody.click()
        filesTarget.hover()
        expectEmptyAction(true)
        filesTarget.click()
        expectEmptyAction(false)

        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        editor.click()
        let edge = dividers[1]
        let rightRange = edge..<window.frame.maxX
        XCTAssertNil(WorkspaceUITestSupport.dockNewTabButton(in: window, within: rightRange))
        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: (edge + window.frame.maxX) / 2 - window.frame.minX,
            dy: window.frame.height * 0.65
        )).hover()
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            WorkspaceUITestSupport.dockNewTabButton(in: window, within: rightRange) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed,
                       "Hovering the pane body, not just its header, must reveal New Tab")
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("z", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "z",
                       "Hover must leave real keyboard input in the editor")
        editor.hover()
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            WorkspaceUITestSupport.dockNewTabButton(in: window, within: rightRange) == nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 5), .completed)
        XCTAssertEqual(try Data(contentsOf: file), Data("let initial = 1\n".utf8))
    }

    func testNewTabPopoverPreservesEditorFocusAndGlobalShortcuts() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("new-tab-menu.swift", text: "let value = 1\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        let filesTarget = files.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        filesTarget.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        editor.click()
        filesTarget.hover()
        let boundary = try XCTUnwrap(window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.map(\.frame.midX).min())
        let addControl = try XCTUnwrap(WorkspaceUITestSupport.dockNewTabButton(
            in: window, within: window.frame.minX..<boundary
        ))
        XCTAssertEqual(addControl.label, "New Tab")
        XCTAssertEqual(boundary - addControl.frame.maxX, 4, accuracy: 2)
        addControl.click()
        let popup = app.popovers.firstMatch
        XCTAssertTrue(popup.waitForExistence(timeout: 8))
        let labels = popup.buttons.allElementsBoundByIndex.map(\.label)
        for (title, shortcut) in [("Open File", "⌘O"), ("New File", "⌘N"),
                                  ("New Folder", "⌥⌘N"), ("New Terminal", "⌘T")] {
            XCTAssertTrue(labels.contains { $0.hasPrefix(title) && $0.contains(shortcut) },
                          "Missing action or shortcut hint for \(title): \(labels)")
        }
        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
        XCTAssertEqual(editor.value as? String, "let value = 1\n")
        // Closed popovers in hovered panes must not override the active group's system shortcut.
        let editorRange = editor.frame.minX..<editor.frame.maxX
        filesTarget.hover()
        app.typeKey("t", modifierFlags: .command)
        let terminal = WorkspaceUITestSupport.element("bailey.tab.terminal", in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 12))
        XCTAssertTrue(editorRange.contains(terminal.frame.midX),
                      "The system New Terminal shortcut must target the active editor group")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(terminal.waitForNonExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), Data("let value = 1\n".utf8))
    }

    func testDockHeaderActionsAppearOnlyInTheHoveredOrFocusedPaneAndKeepTheirPositions() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Controls.swift", text: "let answer = 42\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 10))
        let filesTarget = files.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        XCTAssertTrue(git.waitForExistence(timeout: 10))
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.map(\.frame.midX).sorted()
        XCTAssertEqual(dividers.count, 2)
        let ranges = zip([window.frame.minX] + dividers, dividers + [window.frame.maxX])
            .map { $0.0..<$0.1 }

        func action(in column: Int) -> XCUIElement? {
            WorkspaceUITestSupport.dockNewTabButton(in: window, within: ranges[column])
        }
        func expectAction(in column: Int, visible: Bool) throws -> XCUIElement? {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (action(in: column) != nil) == visible
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 6), .completed,
                           "Incorrect New Tab visibility in column \(column)")
            return action(in: column)
        }

        // Hover is not activation: explicitly establish the Files group as active.
        filesTarget.click()
        _ = try expectAction(in: 0, visible: true)
        filesTarget.hover()
        _ = try expectAction(in: 1, visible: false)
        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: (ranges[1].lowerBound + ranges[1].upperBound) / 2 - window.frame.minX,
            dy: window.frame.height * 0.6
        )).hover()
        let empty = try XCTUnwrap(try expectAction(in: 1, visible: true),
                                  "An unfocused empty split reveals New Tab only while hovered")
        let emptyControlFrame = empty.frame
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        editor.click()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        let tabFrame = tab.frame
        let editorFrame = editor.frame
        _ = try expectAction(in: 0, visible: false)
        _ = try expectAction(in: 2, visible: false)
        let middle = try XCTUnwrap(try expectAction(in: 1, visible: true))
        XCTAssertEqual(middle.frame.midY, emptyControlFrame.midY, accuracy: 0.5)
        XCTAssertEqual(middle.frame.maxX, emptyControlFrame.maxX, accuracy: 0.5,
                       "Opening the first tab must not move the trailing New Tab button")
        XCTAssertEqual(ranges[1].upperBound - middle.frame.maxX, 4, accuracy: 2)

        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: (ranges[2].lowerBound + ranges[2].upperBound) / 2 - window.frame.minX,
            dy: window.frame.height * 0.6
        )).hover()
        let right = try XCTUnwrap(try expectAction(in: 2, visible: true))
        let rightFrame = right.frame
        _ = try expectAction(in: 0, visible: false)
        right.click()
        let popup = app.popovers.firstMatch
        XCTAssertTrue(popup.waitForExistence(timeout: 8))
        let terminal = popup.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Terminal")).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 8))
        terminal.hover()
        XCTAssertTrue(terminal.isHittable, "Moving into the popover must keep it usable")
        _ = try expectAction(in: 2, visible: true)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(popup.waitForNonExistence(timeout: 8))
        editor.click()
        _ = try expectAction(in: 2, visible: false)

        app.typeKey("g", modifierFlags: [.command, .shift])
        let focused = try XCTUnwrap(try expectAction(in: 2, visible: true))
        XCTAssertEqual(focused.frame, rightFrame, "Keyboard focus reveals the same native control in place")
        _ = try expectAction(in: 0, visible: false)
        XCTAssertEqual(tab.frame, tabFrame, "Showing another pane's actions must not move the tab")
        XCTAssertEqual(editor.frame, editorFrame, "The body does not reflow when the header actions appear")
        XCTAssertEqual(try Data(contentsOf: file), Data("let answer = 42\n".utf8))
    }

    func testBlankWindowDragAndDividerDragHaveSeparateOwners() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let original = window.frame
        let blank = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: original.width * 0.52, dy: 19))
        let destination = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: original.width * 0.52 + 80, dy: 79))
        blank.click(forDuration: 0.2, thenDragTo: destination)
        let firstMove = window.frame
        XCTAssertGreaterThan(firstMove.origin.x - original.origin.x, 40,
                             "The blank Dock header must still move the native window")
        XCTAssertGreaterThan(abs(firstMove.origin.y - original.origin.y), 30)

        let moved = window.frame
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(dividers.count, 2)
        let first = try XCTUnwrap(dividers.first)
        XCTAssertGreaterThan(first.frame.minX - moved.minX, 160,
                             "Narrow windows need a usable Projects panel")
        let last = try XCTUnwrap(dividers.last)
        XCTAssertGreaterThan(moved.maxX - last.frame.minX, 160,
                             "Narrow windows need a usable Files/Git panel")
        let dividerX = first.frame.midX
        let dividerY = first.frame.midY
        let dividerStart = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: dividerX - moved.minX, dy: dividerY - moved.minY))
        let dividerEnd = window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: dividerX - moved.minX + 70, dy: dividerY - moved.minY))
        dividerStart.click(forDuration: 0.2, thenDragTo: dividerEnd)
        XCTAssertEqual(window.frame.origin.x, moved.origin.x, accuracy: 2,
                       "Resizing a Dock pane must never move the window")
        XCTAssertEqual(window.frame.origin.y, moved.origin.y, accuracy: 2)
        XCTAssertGreaterThan(first.frame.midX - dividerX, 25,
                             "Divider drag must resize the actual Dock columns")
    }

    func testDraggingFileTabIntoAnotherGroupDoesNotMoveWindow() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("tab-a.swift", text: "let a = 1\n")
        let second = try fixture.file("tab-b.swift", text: "let b = 2\n")
        let next = try fixture.file("tab-c.swift", text: "let c = 3\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15))
        firstRow.doubleClick()
        WorkspaceUITestSupport.fileRow(second, in: window).click()
        let tab = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let original = window.frame.origin
        let source = try WorkspaceUITestSupport.visibleDockTabPoint(tab, id: "bailey.tab.file", in: window)
        source.hover()
        source.click(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91)))
        XCTAssertEqual(window.frame.origin.x, original.x, accuracy: 2)
        XCTAssertEqual(window.frame.origin.y, original.y, accuracy: 2)
        XCTAssertEqual(window.otherElements.matching(identifier: "bailey.dock.divider").count, 3)
        let menu = try WorkspaceUITestSupport.openMenuBarItem("Window", in: app, window: window)
        XCTAssertTrue(menu.isEnabled, "Dock gestures must not disable the native Window menu")
        let minimize = menu.menuItems["performMiniaturize:"]
        XCTAssertTrue(minimize.waitForExistence(timeout: 8))
        XCTAssertTrue(minimize.isEnabled, "Dock gestures must not disable native window actions")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        WorkspaceUITestSupport.fileRow(next, in: window).click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(next, in: window).waitForExistence(timeout: 15))
        XCTAssertTrue(tab.exists, "Dragging a temporary tab to another pane must keep it")
        XCTAssertEqual(try Data(contentsOf: second), Data("let b = 2\n".utf8))
    }

    func testBlankDockTitlebarDoubleClickUsesNativeZoom() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let before = window.frame
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.sorted { $0.frame.midX < $1.frame.midX }
        XCTAssertEqual(dividers.count, 2)
        let middle = (dividers[0].frame.midX + dividers[1].frame.midX) / 2
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: middle - window.frame.minX, dy: 19)).doubleClick()
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        if action == "None" { return }
        if action == "Minimize" {
            XCTAssertFalse(window.isHittable, "Titlebar double-click must honor system minimization")
        } else {
            let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let frame = window.frame
                return abs(frame.width - before.width) > 40
                    || abs(frame.height - before.height) > 40
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 10), .completed,
                           "Double-clicking blank Dock titlebar must invoke native window zoom")
            XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.files", in: app).exists,
                          "Zooming must preserve the original panel and its content")
        }
    }

    func testAllThreeDockGroupsSupportBlankHeaderDoubleClick() throws {
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")
        if action == "None" || action == "Minimize" {
            throw XCTSkip("Zoom cycle requires the system double-click action to be Zoom")
        }

        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))

        func dividers() throws -> [XCUIElement] {
            let elements = window.otherElements.matching(identifier: "bailey.dock.divider")
                .allElementsBoundByIndex.sorted { $0.frame.midX < $1.frame.midX }
            XCTAssertEqual(elements.count, 2)
            return elements
        }

        func doubleClickBlank(at screenX: CGFloat) {
            window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: screenX - window.frame.minX, dy: 19)).doubleClick()
        }

        func expectResize(from previous: CGRect, label: String) {
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let frame = window.frame
                return abs(frame.width - previous.width) > 40
                    || abs(frame.height - previous.height) > 40
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed,
                           "\(label) blank header must perform the native double-click action")
        }

        let initial = window.frame
        let initialDividers = try dividers()
        doubleClickBlank(at: (initialDividers[0].frame.midX + initialDividers[1].frame.midX) / 2)
        expectResize(from: initial, label: "Middle")
        let expanded = window.frame

        // Hover the pane before reading the stable New Tab slot.
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        git.hover()
        let rightBoundary = try XCTUnwrap(try dividers().last).frame.midX
        let rightPlus = try XCTUnwrap(WorkspaceUITestSupport.dockNewTabButton(
            in: window, within: rightBoundary..<expanded.maxX
        ))
        let rightSidebar = window.buttons["bailey.dock.sidebar.right"]
        XCTAssertTrue(rightSidebar.exists)
        XCTAssertEqual(rightSidebar.frame.minX - rightPlus.frame.maxX, 4, accuracy: 2)
        let rightGap = rightPlus.frame.minX - git.frame.maxX
        XCTAssertGreaterThan(rightGap, 8, "The right group must retain a hittable blank header")
        doubleClickBlank(at: git.frame.maxX + rightGap / 2)
        expectResize(from: expanded, label: "Right")
        let restored = window.frame
        let restoredDividers = try dividers()

        doubleClickBlank(at: (restoredDividers[0].frame.midX + restoredDividers[1].frame.midX) / 2)
        expectResize(from: restored, label: "Middle")
        let expandedAgain = window.frame
        let projects = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        projects.hover()
        let leftBoundary = try XCTUnwrap(try dividers().first).frame.midX
        let leftPlus = try XCTUnwrap(WorkspaceUITestSupport.dockNewTabButton(
            in: window, within: expandedAgain.minX..<leftBoundary
        ))
        XCTAssertEqual(leftBoundary - leftPlus.frame.maxX, 4, accuracy: 2)
        let leftGap = leftPlus.frame.minX - projects.frame.maxX
        XCTAssertGreaterThan(leftGap, 8, "The left group must retain a hittable blank header")
        doubleClickBlank(at: projects.frame.maxX + leftGap / 2)
        expectResize(from: expandedAgain, label: "Left")
    }

    func testDockCommandAndShiftTabSelectionHasNativeAccessibilityState() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<3).map {
            try fixture.file("tab-\($0).txt", text: "original \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open three tabs in a single real Dock")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: bundle, configuration: configuration) {
            _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let window = app.windows.firstMatch
        let tabs = files.map { WorkspaceUITestSupport.fileTab($0, in: window) }
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 15)) }

        tabs[0].click()
        XCTAssertTrue(tabs[0].isSelected)
        XCUIElement.perform(withKeyModifiers: .command) { tabs[2].click() }
        XCTAssertTrue(tabs[0].isSelected,
                      "Command-click must keep the previously selected tab in the same group")
        XCTAssertFalse(tabs[1].isSelected)
        XCTAssertTrue(tabs[2].isSelected)

        XCUIElement.perform(withKeyModifiers: .shift) { tabs[1].click() }
        XCTAssertTrue(tabs[0].isSelected)
        XCTAssertTrue(tabs[1].isSelected)
        XCTAssertTrue(tabs[2].isSelected)
        tabs[1].click()
        XCTAssertFalse(tabs[0].isSelected, "Ordinary release must collapse the selected set")
        XCTAssertTrue(tabs[1].isSelected)
        XCTAssertFalse(tabs[2].isSelected)
        for (index, file) in files.enumerated() {
            XCTAssertEqual(try Data(contentsOf: file), Data("original \(index)\n".utf8))
        }
    }

    func testDockCommandSelectedTabsCloseTogetherWithoutClosingUnselectedFiles() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<3).map {
            try fixture.file("close-\($0).swift", text: "let value = \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open three isolated file tabs")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: bundle, configuration: config) {
            _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let window = app.windows.firstMatch
        let tabs = files.map { WorkspaceUITestSupport.fileTab($0, in: window) }
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 15)) }

        tabs[0].click()
        XCUIElement.perform(withKeyModifiers: .command) { tabs[2].click() }
        XCTAssertTrue(tabs[0].isSelected && tabs[2].isSelected)
        XCTAssertFalse(tabs[1].isSelected)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tabs[0].waitForNonExistence(timeout: 15))
        XCTAssertTrue(tabs[2].waitForNonExistence(timeout: 15))
        XCTAssertTrue(tabs[1].exists,
                      "Closing a multi-selection must leave unselected tabs open")
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.files", in: app).exists,
                      "Closing work tabs must not remove the Files tool")
        for (index, file) in files.enumerated() {
            XCTAssertEqual(try Data(contentsOf: file), Data("let value = \(index)\n".utf8))
        }
    }

    func testSelectedTabContextMenuCommandWClosesSelectionOnlyOnce() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<3).map {
            try fixture.file("s-\($0).swift", text: "let selected = \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open selected Dock close fixtures")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: bundle, configuration: config) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let window = app.windows.firstMatch
        let tabs = files.map { WorkspaceUITestSupport.fileTab($0, in: window) }
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 15)) }

        tabs[0].click()
        XCUIElement.perform(withKeyModifiers: .command) { tabs[2].click() }
        XCTAssertTrue(tabs[0].isSelected && tabs[2].isSelected)
        XCTAssertFalse(tabs[1].isSelected)
        tabs[2].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        XCTAssertTrue(app.menus.allElementsBoundByIndex.contains {
            $0.menuItems["Close Selected Tabs"].exists
        }, "A selected multi-tab right-click must reveal the actual batch action")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tabs[0].waitForNonExistence(timeout: 15))
        XCTAssertTrue(tabs[2].waitForNonExistence(timeout: 15))
        XCTAssertTrue(tabs[1].exists, "Context-menu Command-W must not close an unselected tab")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1,
                       "The native menu and system shortcut must not both execute a close")
        for (index, file) in files.enumerated() {
            XCTAssertEqual(try Data(contentsOf: file), Data("let selected = \(index)\n".utf8))
        }
    }

    func testHoveringSystemPanelMenuRetainsEveryOpenTabCommand() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<3).map {
            try fixture.file("panel-hover-\($0).swift", text: "let panel = \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        for file in files {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window)
                .waitForExistence(timeout: 12))
        }
        let panel = app.menuBarItems["Workspace"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        panel.click()
        panel.menuItems["Tabs"].hover()
        let menu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems[files[0].lastPathComponent].exists
        })
        let originalCount = menu.menuItems.count
        let initialAppearance = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        initialAppearance.name = "Workspace → Tabs - current file accent"
        initialAppearance.lifetime = .keepAlways
        add(initialAppearance)
        for file in files + Array(files.reversed()) {
            let item = menu.menuItems[file.lastPathComponent]
            XCTAssertTrue(item.exists)
            item.hover()
            XCTAssertTrue(item.isHittable, "Panel entries must remain hittable while hovering")
            XCTAssertEqual(menu.menuItems.count, originalCount)
            for open in files {
                XCTAssertTrue(menu.menuItems[open.lastPathComponent].exists)
            }
        }
        let highlighted = menu.menuItems[files[0].lastPathComponent]
        highlighted.hover()
        let menuFrame = menu.frame
        let itemFrame = highlighted.frame
        let sampleX = (itemFrame.minX + itemFrame.width * 0.57 - menuFrame.minX) / menuFrame.width
        let sampleY = (itemFrame.midY - menuFrame.minY) / menuFrame.height
        var colors: [String] = []
        for _ in 0..<12 {
            let screenshot = menu.screenshot().image
            let data = try XCTUnwrap(screenshot.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
            let x = min(bitmap.pixelsWide - 1, max(0, Int(sampleX * CGFloat(bitmap.pixelsWide))))
            let y = min(bitmap.pixelsHigh - 1, max(0, Int(sampleY * CGFloat(bitmap.pixelsHigh))))
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            colors.append(String(format: "%.2f,%.2f,%.2f", color.redComponent,
                                 color.greenComponent, color.blueComponent))
            Thread.sleep(forTimeInterval: 0.12)
        }
        print("PANEL_HOVER_SAMPLES=\(colors.joined(separator: " | "))")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Workspace → Tabs while hovering an open tab"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        for file in files {
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).exists)
        }
        app.typeKey("1", modifierFlags: .control)
        panel.click()
        panel.menuItems["Tabs"].hover()
        XCTAssertTrue(menu.menuItems[files[0].lastPathComponent].exists)
        let changedAppearance = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        changedAppearance.name = "Workspace → Tabs - after Command-1"
        changedAppearance.lifetime = .keepAlways
        add(changedAppearance)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        panel.click()
        XCTAssertTrue(panel.menuItems["File Manager"].waitForExistence(timeout: 5))
        XCTAssertFalse(panel.menuItems["Projects Tab"].exists)
        XCTAssertTrue(panel.menuItems["Git Manager"].exists)
        let toolAppearance = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        toolAppearance.name = "Workspace - active File Manager"
        toolAppearance.lifetime = .keepAlways
        add(toolAppearance)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
    }

    func testSystemPanelMenuRemainsStableWhileTerminalTitleAnimates() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<10).map {
            try fixture.file("panel-long-diff-title-\($0)-context.swift", text: "let value = \($0)\n")
        }
        let marker = fixture.root.appendingPathComponent("spinner-started.txt")
        let stop = fixture.root.appendingPathComponent("spinner-stop.txt")
        let finished = fixture.root.appendingPathComponent("spinner-finished.txt")
        let script = try fixture.file("terminal-spinner.py", text: """
        import pathlib, sys, time
        pathlib.Path(r"\(marker.path)").write_text("running")
        for _ in range(800):
            if pathlib.Path(r"\(stop.path)").exists(): break
            for frame in "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏":
                sys.stdout.write("\\x1b]0;" + frame + " Panel Hover Test\\x07")
                sys.stdout.flush()
                time.sleep(0.008)
        sys.stdout.write("\\x1b]0;Panel Hover Test\\x07")
        sys.stdout.flush()
        pathlib.Path(r"\(finished.path)").write_text("done")
        """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open ten real work tabs")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: bundle, configuration: configuration) {
            _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let window = app.windows.firstMatch
        for file in files {
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window)
                .waitForExistence(timeout: 15))
        }
        app.typeKey("t", modifierFlags: .command)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.57)).click()
        app.typeText("/usr/bin/python3 '\(script.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let started = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: marker.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [started], timeout: 15), .completed)

        app.menuBarItems["Window"].click()
        let windowMenu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems["Bring All to Front"].exists
        })
        let windowItemCount = windowMenu.menuItems.count
        for _ in 0..<6 {
            windowMenu.menuItems["Bring All to Front"].hover()
            XCTAssertEqual(windowMenu.menuItems.count, windowItemCount)
            XCTAssertTrue(windowMenu.menuItems["Move & Resize"].exists)
            XCTAssertTrue(windowMenu.menuItems["Full Screen Tile"].exists)
        }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Tabs"].hover()
        let menu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems.matching(NSPredicate(format: "title CONTAINS %@", "Panel Hover Test"))
                .firstMatch.exists
        })
        let terminalItem = menu.menuItems.matching(NSPredicate(
            format: "title CONTAINS %@", "Panel Hover Test"
        )).firstMatch
        XCTAssertTrue(terminalItem.waitForExistence(timeout: 5))
        let displayedTitle = terminalItem.title
        XCTAssertTrue(displayedTitle.contains("Panel Hover Test"))
        let expectedCount = menu.menuItems.count
        let first = menu.menuItems.matching(NSPredicate(
            format: "title == %@", files[0].lastPathComponent
        )).firstMatch
        for _ in 0..<12 {
            first.hover()
            XCTAssertTrue(first.isHittable,
                          "Command-1 menu item must remain hittable throughout title animation")
            XCTAssertEqual(terminalItem.title, displayedTitle,
                           "A tracking system menu must preserve its displayed title")
            XCTAssertEqual(menu.menuItems.count, expectedCount)
            XCTAssertTrue(menu.menuItems.matching(NSPredicate(
                format: "title == %@", files[0].lastPathComponent
            )).firstMatch.exists)
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Workspace → Tabs remains stable during terminal title animation"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        try Data().write(to: stop)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: finished.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 10), .completed)
        XCTAssertEqual(terminalItem.title, displayedTitle,
                       "Finishing the terminal command must not alter the open Tabs submenu")

        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Tabs"].hover()
        let reopened = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems["Panel Hover Test"].exists
        })
        XCTAssertTrue(reopened.menuItems["Panel Hover Test"].waitForExistence(timeout: 5),
                      "A reopened menu must display the terminal's latest title")
        reopened.menuItems[files[0].lastPathComponent].click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(files[0], in: window).isSelected,
                      "A pinned menu entry must still select its real tab")
        app.typeKey("2", modifierFlags: .control)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(files[1], in: window).isSelected,
                      "Command-2 must retain the native tab shortcut after tracking ends")
        for (index, file) in files.enumerated() {
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),
                           "let value = \(index)\n")
        }
    }

    func testNativeFileMenuAlternateShortcutClosesOnlyOtherWorkTabs() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("keep.txt", text: "keep\n")
        let second = try fixture.file("close.txt", text: "close\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.click()
        for file in [first, second] {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 15))
        }
        let keep = WorkspaceUITestSupport.fileTab(first, in: window)
        let other = WorkspaceUITestSupport.fileTab(second, in: window)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)

        files.click()
        app.typeKey("w", modifierFlags: [.option, .command])
        XCTAssertTrue(keep.exists && other.exists && files.exists && window.exists,
                      "An active tool must not borrow a previous document or close a window")

        keep.click()
        app.typeKey("w", modifierFlags: [.option, .command])
        XCTAssertTrue(other.waitForNonExistence(timeout: 15),
                      "The native alternate shortcut must close only other work tabs")
        XCTAssertTrue(keep.exists && keep.isSelected && files.exists && git.exists && window.exists)

        app.typeKey("w", modifierFlags: [.option, .command])
        XCTAssertTrue(keep.exists && window.exists, "No other work tab means no close action")
        XCTAssertEqual(try Data(contentsOf: first), Data("keep\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("close\n".utf8))
    }

    func testNativeFileCloseAlternateRendersEnglishTitle() throws {
        try assertNativeFileCloseAlternate(language: "en", expected: "Close Other Tabs")
    }

    func testNativeFileCloseAlternateRendersChineseTitle() throws {
        try assertNativeFileCloseAlternate(language: "zh-Hans", expected: "关闭其他标签页")
    }

    private func assertNativeFileCloseAlternate(language: String, expected: String) throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("kept.txt", text: "keep\n")
        let second = try fixture.file("other.txt", text: "other\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: language, project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open two isolated work tabs")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([first, second], withApplicationAt: bundle,
                                configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)

        let window = app.windows.firstMatch
        let keep = WorkspaceUITestSupport.fileTab(first, in: window)
        let other = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(keep.waitForExistence(timeout: 15))
        XCTAssertTrue(other.waitForExistence(timeout: 15))
        keep.click()

        let fileMenu = app.menuBarItems.matching(NSPredicate(format: "title IN %@", ["File", "文件"])).firstMatch
        func trackCloseSlot(click: Bool) {
            XCUIElement.perform(withKeyModifiers: .option) {
                // A real Option-modified click opens the system's alternate.
                fileMenu.click()
                let alternate = WorkspaceUITestSupport.menuItem(expected, in: fileMenu)
                XCTAssertTrue(alternate.waitForExistence(timeout: 6), fileMenu.debugDescription)
                let proof = XCTAttachment(screenshot: alternate.screenshot())
                proof.name = "Visible File Close row: \(language), \(click ? "after Settings" : "initial")"
                proof.lifetime = .keepAlways
                add(proof)
                if click { alternate.click() }
            }
            if !click { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        }

        trackCloseSlot(click: false)
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        XCTAssertTrue(keep.exists && other.exists && window.exists)

        trackCloseSlot(click: true)
        XCTAssertTrue(other.waitForNonExistence(timeout: 12))
        XCTAssertTrue(keep.exists && window.exists, "The visible alternate must never close the window or active file")
        if language == "en" {
            app.typeKey("t", modifierFlags: [.shift, .command])
            XCTAssertTrue(other.waitForExistence(timeout: 12))
            keep.click()
            app.typeKey("w", modifierFlags: [.option, .command])
            XCTAssertTrue(other.waitForNonExistence(timeout: 12))
            XCTAssertTrue(keep.exists && window.exists, "The alternate shortcut must target the same other-tab action")
        }
        XCTAssertEqual(try Data(contentsOf: first), Data("keep\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("other\n".utf8))
    }

    private func menuRowPixels(_ row: XCUIElement, named name: String) -> Data? {
        let screenshot = row.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let tiff = screenshot.image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    func testTabCloseMenuReplacesCloseWhileOptionIsHeld() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("a.txt", text: "first\n")
        let second = try fixture.file("b.txt", text: "second\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        for file in [first, second] {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 15))
        }
        let keep = WorkspaceUITestSupport.fileTab(first, in: window)
        let other = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(keep.isHittable)
        XCTAssertTrue(other.isSelected)

        keep.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        let close = WorkspaceUITestSupport.menuItem("Close Tab", in: menu)
        let others = WorkspaceUITestSupport.menuItem("Close Other Tabs", in: menu)
        // AppKit exposes both alternate items through AX even though they
        // occupy one visible row. Compare the actual pixels in that row.
        XCTAssertTrue(close.exists && others.exists)
        XCTAssertFalse(menu.menuItems["Close All"].exists)
        XCTAssertFalse(menu.menuItems["Close Tabs to the Right"].exists)
        let slot = close.frame
        XCTAssertEqual(others.frame.midY, slot.midY, accuracy: 2)
        let normal = try XCTUnwrap(menuRowPixels(close, named: "Close Tab"))
        var alternate: Data?
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertEqual(others.frame.midY, slot.midY, accuracy: 2)
            alternate = menuRowPixels(close, named: "Option: Close Other Tabs")
        }
        let held = try XCTUnwrap(alternate)
        XCTAssertNotEqual(held, normal, "Holding Option must repaint the native menu row")
        let restored = try XCTUnwrap(menuRowPixels(close, named: "Release Option: Close"))
        XCTAssertEqual(restored, normal, "Releasing Option must restore the original row")
        XCTAssertTrue(other.isSelected, "Modifier keys must not select the context target")
        XCUIElement.perform(withKeyModifiers: .option) {
            others.click()
        }
        XCTAssertTrue(other.waitForNonExistence(timeout: 15))
        XCTAssertTrue(keep.exists, "Close Other Tabs must preserve the context target")
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.files", in: app).exists)
        XCTAssertEqual(try Data(contentsOf: first), Data("first\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second\n".utf8))
    }

    func testTabContextMenuFitsContentsWithoutWideShortcutColumn() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("menu-width.md", text: "Content remains untouched\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Close Tab", in: menu).exists,
                      "The Close menu item and its native keyboard shortcut must coexist")
        print("NATIVE_TAB_MENU_WIDTH=\(menu.frame.width)")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Native file-tab context menu width"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertLessThan(menu.frame.width, 260,
                          "A short tab context menu should not reserve a 250pt shortcut column")
        XCTAssertFalse(menu.menuItems["Close Tabs to the Right"].exists)
        XCTAssertFalse(menu.menuItems["Close All"].exists)
        for old in ["Rename…", "Use Automatic Title", "Close Files", "Close Diffs"] {
            XCTAssertFalse(menu.menuItems[old].exists)
        }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(tab.exists)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Content remains untouched\n")
    }

    func testChineseTabContextMenuUsesNaturalWidth() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("menu-width.md", text: "内容保持不变\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "zh-Hans", project: fixture.root
        )
        let window = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "在文件管理器中显示").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("关闭标签页", in: menu).exists,
                      "The native close action must remain available with its shortcut")
        print("CHINESE_NATIVE_TAB_MENU_WIDTH=\(menu.frame.width)")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Chinese native file-tab context menu width"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertLessThan(menu.frame.width, 260)
        XCTAssertFalse(menu.menuItems["关闭右侧标签页"].exists)
        XCTAssertFalse(menu.menuItems["全部关闭"].exists)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 12),
                      "Cmd-W while the native menu is open must close its target exactly once")
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.files", in: app).exists)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "内容保持不变\n")
    }

    func testRightClickOutsideTabSelectionClosesOnlyItsOwnTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<3).map {
            try fixture.file("u-\($0).swift", text: "let untouched = \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open context selection fixtures")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: bundle, configuration: config) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let window = app.windows.firstMatch
        let tabs = files.map { WorkspaceUITestSupport.fileTab($0, in: window) }
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 15)) }

        tabs[0].click()
        XCUIElement.perform(withKeyModifiers: .command) { tabs[2].click() }
        XCTAssertTrue(tabs[0].isSelected && tabs[2].isSelected)
        tabs[1].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8),
                      "An unselected tab must have a single-item Close action")
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Close Tab", in: menu).exists)
        XCTAssertFalse(menu.menuItems["Close Selected Tabs"].exists)
        XCTAssertTrue(tabs[0].isSelected && tabs[2].isSelected,
                      "Right-clicking outside the selection cannot select or activate its target")
        WorkspaceUITestSupport.menuItem("Close Tab", in: menu).click()
        XCTAssertTrue(tabs[1].waitForNonExistence(timeout: 15))
        XCTAssertTrue(tabs[0].exists && tabs[2].exists)
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 2)
        for (index, file) in files.enumerated() {
            XCTAssertEqual(try Data(contentsOf: file), Data("let untouched = \(index)\n".utf8))
        }
    }

    func testDockMultiSelectionDragMovesBothTabsToAnotherGroupWithoutCloning() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<3).map {
            try fixture.file("d-\($0).swift", text: "let item = \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Create three original native editors")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(files, withApplicationAt: bundle, configuration: config) {
            _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let window = app.windows.firstMatch
        let tabs = files.map { WorkspaceUITestSupport.fileTab($0, in: window) }
        let filesTool = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 15)) }
        XCTAssertTrue(filesTool.waitForExistence(timeout: 15))

        tabs[0].click()
        XCUIElement.perform(withKeyModifiers: .command) { tabs[2].click() }
        XCTAssertTrue(tabs[0].isSelected && tabs[2].isSelected)
        XCTAssertFalse(tabs[1].isSelected)
        let originalSourceX = tabs[0].frame.midX
        let originalTargetX = filesTool.frame.midX
        XCTAssertGreaterThan(abs(originalTargetX - originalSourceX), 80,
                             "This fixture must actually span two independent Dock groups")
        tabs[0].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.3, thenDragTo:
                filesTool.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            )
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            tabs[0].exists && tabs[2].exists
                && abs(tabs[0].frame.midX - originalTargetX)
                    < abs(originalSourceX - originalTargetX)
                && abs(tabs[2].frame.midX - originalTargetX)
                    < abs(originalSourceX - originalTargetX)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 12), .completed,
                       "One actual drag must move the whole selection into the destination group")
        XCTAssertTrue(tabs[1].exists, "Unselected native editor must remain in the origin group")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 3,
                       "Moving must not clone or drop any file tab")
        for (index, file) in files.enumerated() {
            XCTAssertEqual(try Data(contentsOf: file), Data("let item = \(index)\n".utf8))
        }
    }

    func testRepeatedDockSplitAndMergeKeepEveryGroupDroppable() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("a.swift", text: "let a = 1\n")
        let second = try fixture.file("b.swift", text: "let b = 2\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        for url in [first, second] {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(url, in: window).waitForExistence(timeout: 15))
        }
        let a = WorkspaceUITestSupport.fileTab(first, in: window)
        let b = WorkspaceUITestSupport.fileTab(second, in: window)
        let origin = window.frame.origin
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        XCTAssertEqual(dividers.count, 2)
        for iteration in 0..<4 {
            // Exercise the same two live tabs, not freshly launched fixtures.
            b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .click(forDuration: 0.25, thenDragTo:
                    window.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91)))
            let split = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                dividers.count == 3 && a.exists && b.exists && abs(a.frame.midY - b.frame.midY) > 100
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [split], timeout: 10), .completed,
                           "Split cycle \(iteration)")
            XCTAssertEqual(window.frame.origin.x, origin.x, accuracy: 2)
            XCTAssertEqual(window.frame.origin.y, origin.y, accuracy: 2)
            a.click()
            b.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .click(forDuration: 0.25, thenDragTo:
                    a.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)))
            let merged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                dividers.count == 2 && a.exists && b.exists && abs(a.frame.midY - b.frame.midY) < 4
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [merged], timeout: 10), .completed,
                           "Merge cycle \(iteration)")
            XCTAssertEqual(window.frame.origin.x, origin.x, accuracy: 2)
            XCTAssertEqual(window.frame.origin.y, origin.y, accuracy: 2)
            XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 2)
        }
        XCTAssertEqual(try Data(contentsOf: first), Data("let a = 1\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("let b = 2\n".utf8))
    }

    func testNestedDockSplitRepaintsEveryPaneAcrossPaletteChanges() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("a.swift", text: "let top = 1\n")
        let second = try fixture.file("b.swift", text: "let bottom = 2\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev"
        ).compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open two real editors in one Dock group")
        NSWorkspace.shared.open([first, second], withApplicationAt: bundle,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 20), .completed)
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        let upper = WorkspaceUITestSupport.fileTab(first, in: main)
        let lower = WorkspaceUITestSupport.fileTab(second, in: main)
        XCTAssertTrue(upper.waitForExistence(timeout: 15))
        XCTAssertTrue(lower.waitForExistence(timeout: 15))
        let initialDividers = main.otherElements.matching(identifier: "bailey.dock.divider").count
        XCTAssertEqual(initialDividers, 2, "Fixture starts in the three-column layout")

        let originalWindowOrigin = main.frame.origin
        lower.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.3, thenDragTo:
                main.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91))
            )
        XCTAssertEqual(main.frame.origin.x, originalWindowOrigin.x, accuracy: 2,
                       "Dragging a Dock tab must never move the native window")
        XCTAssertEqual(main.frame.origin.y, originalWindowOrigin.y, accuracy: 2,
                       "The tab header cannot act as the native window titlebar")
        let nested = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            main.otherElements.matching(identifier: "bailey.dock.divider").count == 3
                && upper.exists && lower.exists && abs(upper.frame.midY - lower.frame.midY) > 110
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [nested], timeout: 15), .completed,
                       "An actual tab drag must create a fourth group and a vertical nested split")

        func capture(_ name: String) throws -> (projects: NSColor, top: NSColor, bottom: NSColor, files: NSColor) {
            let screenshot = main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(screenshot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(x * scale), y: Int(y * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (
                color(50, 250), color(350, 150), color(350, 430), color(780, 250)
            )
        }
        func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let originalFrames = (upper.frame, lower.frame)
        let light = try capture("Nested Dock with four groups, Ayu Light")
        XCTAssertLessThan(difference(light.projects, light.top), 0.035)
        XCTAssertLessThan(difference(light.bottom, light.top), 0.035)
        XCTAssertLessThan(difference(light.files, light.top), 0.035)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let darkTab = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(darkTab.waitForExistence(timeout: 12))
        darkTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let dark = try capture("Nested Dock after dark appearance")
        XCTAssertGreaterThan(difference(light.top, dark.top), 0.5)
        XCTAssertLessThan(difference(dark.projects, dark.top), 0.035)
        XCTAssertLessThan(difference(dark.bottom, dark.top), 0.035)
        XCTAssertLessThan(difference(dark.files, dark.top), 0.035)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let picker = settings.popUpButtons.element(boundBy: 1)
        XCTAssertTrue(picker.waitForExistence(timeout: 12))
        picker.click()
        let ayuDark = picker.menuItems["Ayu"]
        XCTAssertTrue(ayuDark.waitForExistence(timeout: 12))
        ayuDark.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let alternate = try capture("Nested Dock after dark-only palette change")
        XCTAssertGreaterThan(difference(dark.top, alternate.top), 0.03)
        XCTAssertLessThan(difference(alternate.projects, alternate.top), 0.035)
        XCTAssertLessThan(difference(alternate.bottom, alternate.top), 0.035)
        XCTAssertLessThan(difference(alternate.files, alternate.top), 0.035)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let lightTab = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(lightTab.waitForExistence(timeout: 12))
        lightTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restored = try capture("Nested Dock restored Ayu Light without redocking")
        XCTAssertLessThan(difference(restored.top, light.top), 0.025)
        XCTAssertLessThan(difference(restored.bottom, light.bottom), 0.025)
        XCTAssertLessThan(difference(restored.projects, light.projects), 0.025)
        XCTAssertEqual(main.otherElements.matching(identifier: "bailey.dock.divider").count, 3)
        XCTAssertEqual(upper.frame.midY, originalFrames.0.midY, accuracy: 3)
        XCTAssertEqual(lower.frame.midY, originalFrames.1.midY, accuracy: 3)

        upper.click()
        lower.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.25, thenDragTo:
                upper.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)))
        let merged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            main.otherElements.matching(identifier: "bailey.dock.divider").count == 2
                && upper.exists && lower.exists && abs(upper.frame.midY - lower.frame.midY) < 4
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [merged], timeout: 10), .completed)
        XCTAssertEqual(main.frame.origin.x, originalWindowOrigin.x, accuracy: 2)
        XCTAssertEqual(main.frame.origin.y, originalWindowOrigin.y, accuracy: 2)
        XCTAssertEqual(main.buttons.matching(identifier: "bailey.tab.file").count, 2)
        XCTAssertEqual(try Data(contentsOf: first), Data("let top = 1\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("let bottom = 2\n".utf8))
    }

    func testDockFileTabSwitchRevealsOneSelectedExplorerRow() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("one.swift", text: "let one = 1\n")
        let second = try fixture.file("two.swift", text: "let two = 2\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 15))

        firstRow.doubleClick()
        secondRow.doubleClick()
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        let secondTab = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 10))
        XCTAssertTrue(secondTab.waitForExistence(timeout: 10))

        for (tab, selected, other) in [
            (firstTab, firstRow, secondRow),
            (secondTab, secondRow, firstRow),
            (firstTab, firstRow, secondRow)
        ] {
            tab.click()
            let expected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "selected == true"), object: selected
            )
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 8), .completed)
            XCTAssertFalse(other.isSelected, "The previous Explorer row must not remain selected")
        }
        XCTAssertEqual(try Data(contentsOf: first), Data("let one = 1\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("let two = 2\n".utf8))
    }

    func testThirtyRealDockSwitchesKeepExplorerSelectionAndMeasureEndToEndResponse() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("switch-a.swift", text: "original A\n")
        let second = try fixture.file("switch-b.swift", text: "original B\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 15))
        firstRow.doubleClick()
        secondRow.doubleClick()
        let tabs = [WorkspaceUITestSupport.fileTab(first, in: window),
                    WorkspaceUITestSupport.fileTab(second, in: window)]
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 15)) }
        let rows = [firstRow, secondRow]
        var seconds: [Double] = []
        for index in 0..<30 {
            let target = index % 2
            let start = ProcessInfo.processInfo.systemUptime
            try WorkspaceUITestSupport.visibleDockTabPoint(tabs[target], id: "bailey.tab.file", in: window).click()
            XCTAssertTrue(rows[target].isSelected,
                          "The real Explorer selection must follow the latest Dock tab")
            XCTAssertFalse(rows[1 - target].isSelected,
                           "The previous file must not retain a second selection")
            seconds.append(ProcessInfo.processInfo.systemUptime - start)
        }
        let sorted = seconds.sorted()
        print(String(format: "P5_DOCK_UI_SWITCH n=30 median=%.3fs p95=%.3fs max=%.3fs",
                     (sorted[14] + sorted[15]) / 2, sorted[28], sorted[29]))
        XCTAssertEqual(try Data(contentsOf: first), Data("original A\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("original B\n".utf8))
    }

    func testCrossGroupDragReleaseCannotSelectDestinationButRealClickCan() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("unchanged.swift", text: "original bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        let window = app.windows.firstMatch
        let projects = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let files = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        projects.click()

        let origin = window.coordinate(withNormalizedOffset: .zero)
        let source = origin.withOffset(CGVector(
            dx: window.frame.width * 0.06, dy: window.frame.height * 0.72))
        let destination = origin.withOffset(CGVector(
            dx: window.frame.width * 0.92, dy: window.frame.height * 0.72))
        source.click(forDuration: 0.12, thenDragTo: destination)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(projects.waitForNonExistence(timeout: 12),
                      "The first Cmd-W after a cross-group drag must close its original Files panel")
        XCTAssertTrue(files.exists, "Drag release must not activate or close the Git target")

        files.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(files.waitForNonExistence(timeout: 12),
                      "A genuine Git click must route Cmd-W to the destination group")
        XCTAssertTrue(window.exists, "Closing two tool panes must not destroy the project window")
        XCTAssertEqual(try Data(contentsOf: file), Data("original bytes\n".utf8))
    }

    func testOpenToolContextMenuCommandWClosesOnlyRightClickedPanel() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("do-not-close-git.txt", text: "keep original\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)

        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        XCTAssertTrue(git.waitForExistence(timeout: 15))
        let strip = window.scrollViews.containing(
            .button, identifier: "bailey.dock.git"
        ).firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 5))
        let rightDivider = try XCTUnwrap(window.otherElements
            .matching(identifier: "bailey.dock.divider")
            .allElementsBoundByIndex.max { $0.frame.midX < $1.frame.midX })
        XCTAssertGreaterThan(strip.frame.width, 0)
        XCTAssertGreaterThan(strip.frame.minX, rightDivider.frame.midX,
                             "The right Dock tab strip must stay inside its own group")
        XCTAssertLessThan(strip.frame.maxX, window.frame.maxX,
                          "The tab strip must not overflow the window's trailing edge")
        strip.swipeLeft()
        XCTAssertTrue(strip.frame.contains(CGPoint(x: git.frame.midX, y: git.frame.midY)),
                      "The active Git target must be inside the visible tab-strip viewport")
        git.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        XCTAssertTrue(git.isSelected, "Real Git tab click must select and activate Git")
        let before = try contextOutlinePixels(of: files)
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).rightClick()
        XCTAssertTrue(app.menuItems["Close Tab"].waitForExistence(timeout: 8))
        XCTAssertNotEqual(try contextOutlinePixels(of: files), before,
                          "The inactive Files panel must become the visible native context target")
        let embeddingActions = app.menuItems.matching(NSPredicate(
            format: "title BEGINSWITH %@ OR title == %@ OR title == %@",
            "Embed ", "Add to Panel Group", "Disband Panel Group"
        ))
        XCTAssertEqual(embeddingActions.count, 0, "Standalone tabs retain Close Tab but no stack actions")
        app.typeKey("w", modifierFlags: .command)

        XCTAssertTrue(files.waitForNonExistence(timeout: 12),
                      "Cmd-W in the context menu must close Files only")
        XCTAssertTrue(git.exists && window.exists,
                      "The active Git group must remain after closing the inactive Files panel")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(git.waitForNonExistence(timeout: 12),
                      "After the menu closes, Cmd-W must return to the active Dock group")
        XCTAssertTrue(window.exists)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep original\n")
    }

    func testCancelledFileTabMenuDoesNotCloseItsFormerTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("keep-left.txt", text: "left original\n")
        let second = try fixture.file("close-right.txt", text: "right original\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open both isolated file tabs")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([first, second], withApplicationAt: bundle,
                                configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)

        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileTab(first, in: window)
        let b = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        b.click()
        let before = try contextOutlinePixels(of: a)
        a.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        XCTAssertNotEqual(try contextOutlinePixels(of: a), before,
                          "An inactive file tab must visibly become the transient context target")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(a.exists && b.exists)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(b.waitForNonExistence(timeout: 12),
                      "Escape must clear the transient menu target before the next Cmd-W")
        XCTAssertTrue(a.exists && window.exists)
        XCTAssertEqual(try Data(contentsOf: first), Data("left original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("right original\n".utf8))
    }

    func testRightClickEditedFileTabCommandWSavesItsContents() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("edited-before-close.txt", text: "original\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        editor.typeText("SAVED_BY_CONTEXT_CLOSE\n")
        XCTAssertTrue((editor.value as? String)?.contains("SAVED_BY_CONTEXT_CLOSE") == true)

        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        XCTAssertTrue(app.menuItems["Close Tab"].waitForExistence(timeout: 8))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 15))
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "SAVED_BY_CONTEXT_CLOSE\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                       "Context Command-W must persist the real edited file before closing")
        XCTAssertTrue(window.exists)
    }

    func testControlClickAndFileMenuRespectTheCurrentCloseTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("background.txt", text: "background bytes\n")
        let second = try fixture.file("active.txt", text: "active bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        func open(_ file: URL) throws {
            let done = expectation(description: "Open an isolated file tab")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([file], withApplicationAt: bundle, configuration: config) {
                _, error in
                XCTAssertNil(error)
                done.fulfill()
            }
            XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 20), .completed)
        }
        try open(first)
        try open(second)
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileTab(first, in: window)
        let b = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        b.click()

        XCUIElement.perform(withKeyModifiers: .control) { a.click() }
        let tabMenu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let contextClose = WorkspaceUITestSupport.menuItem("Close Tab", in: tabMenu)
        XCTAssertTrue(contextClose.waitForExistence(timeout: 8),
                      "Control-click must use the native Dock context menu")
        XCTAssertTrue(b.isSelected && !a.isSelected)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(a.waitForNonExistence(timeout: 12))
        XCTAssertTrue(b.exists && window.exists)

        try open(first)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        b.click()
        a.rightClick()
        XCTAssertTrue(contextClose.waitForExistence(timeout: 8))
        app.menuBarItems["File"].click()
        let close = app.menuBarItems["File"].menuItems["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.click()
        XCTAssertTrue(b.waitForNonExistence(timeout: 12),
                      "Switching to the system menu must cancel the old right-click target")
        XCTAssertTrue(a.exists && window.exists)
        XCTAssertEqual(try Data(contentsOf: first), Data("background bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("active bytes\n".utf8))
    }

    func testOpenFileTabContextMenuCommandWClosesOnlyRightClickedTab() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("left.txt", text: "first\n")
        let second = try fixture.file("right.txt", text: "second\n")
        let config = try WorkspaceUITestFixture(in: self)
        _ = try config.file(".config/bailey-dev/config.toml", text: """
        shortcuts.copy-relative-path = "control+command+u"
        """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: config.root, project: fixture.root
        )
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        XCTAssertTrue(bundle.path.contains("DerivedData-Dev/Build/Products/Debug/"))
        let opened = expectation(description: "Open two fixture files")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([first, second], withApplicationAt: bundle,
                                configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)

        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileTab(first, in: window)
        let b = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        b.click()
        let before = try contextOutlinePixels(of: a)
        a.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        XCTAssertNotEqual(try contextOutlinePixels(of: a), before,
                          "The inactive tab must visibly become the native context target")
        XCTAssertTrue(app.menuItems["Copy Path"].firstMatch.waitForExistence(timeout: 8))
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        let copiedContextPath = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            NSPasteboard.general.string(forType: .string) == "left.txt"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copiedContextPath], timeout: 5), .completed,
                       "The right-click menu must use the inactive target, not the active tab")
        XCTAssertTrue(a.exists && b.isSelected)
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        let copiedActivePath = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            NSPasteboard.general.string(forType: .string) == "right.txt"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copiedActivePath], timeout: 5), .completed,
                       "The same shortcut outside the right-click menu must target the active tab")
        a.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(a.waitForNonExistence(timeout: 12))
        XCTAssertTrue(b.exists && window.exists,
                      "Only the right-clicked inactive file tab may close")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first\n")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second\n")
    }

    func testCommandPaletteClosePanelUsesTheActiveTool() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("persist.txt", text: "not edited\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        XCTAssertTrue(git.waitForExistence(timeout: 15))
        files.click()
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText("Close Tab")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(files.waitForNonExistence(timeout: 12))
        XCTAssertTrue(git.exists)
        XCTAssertTrue(app.windows.firstMatch.exists)
        XCTAssertEqual(try Data(contentsOf: file), Data("not edited\n".utf8))
    }

    func testRightClickInactiveFileTabClosesOnlyThatTab() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first-tab.txt", text: "first\n")
        let second = try fixture.file("second-tab.txt", text: "second\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15))
        firstRow.doubleClick()
        XCTAssertTrue(secondRow.waitForExistence(timeout: 15))
        secondRow.doubleClick()
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        let secondTab = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 12))
        XCTAssertTrue(secondTab.waitForExistence(timeout: 12))

        firstTab.hover()
        let before = try contextOutlinePixels(of: firstTab)
        firstTab.rightClick()
        let contextMenu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        XCTAssertTrue(contextMenu.waitForExistence(timeout: 8))
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Close Tab", in: contextMenu).exists)
        XCTAssertNotEqual(try contextOutlinePixels(of: firstTab), before,
                          "The inactive tab must show a context outline while its menu is open")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        firstTab.hover()
        XCTAssertEqual(try contextOutlinePixels(of: firstTab), before,
                       "Dismissal must remove the temporary context outline")
        firstTab.rightClick()
        XCTAssertTrue(contextMenu.waitForExistence(timeout: 8),
                      "Only the real tab popup can close this inactive tab")
        WorkspaceUITestSupport.menuItem("Close Tab", in: contextMenu).click()
        XCTAssertTrue(firstTab.waitForNonExistence(timeout: 12))
        XCTAssertTrue(secondTab.exists, "Right-clicking an inactive tab must not replace the active one")
        XCTAssertEqual(try Data(contentsOf: first), Data("first\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second\n".utf8))
    }

    func testCustomTabNumberFamilyUsesCurrentWindowAndMenuEntriesStillOpen() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let firstSource = "let firstShortcutTarget = 1\n"
        let secondSource = "let secondShortcutTarget = 2\n"
        let firstFile = try fixture.file("alpha/first.swift", text: firstSource)
        let secondFile = try fixture.file("alpha/second.swift", text: secondSource)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.tab-positions = "control+command"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: firstFile.deletingLastPathComponent(), clipboardIsReadOnly: true
        )
        let ownerID = app.windows.firstMatch.identifier
        XCTAssertFalse(ownerID.isEmpty)
        let window = app.windows.matching(identifier: ownerID).firstMatch
        let filesTab = window.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch
        for file in [firstFile, secondFile] {
            filesTab.click()
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 12))
        }
        func waitForSource(_ source: String) {
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                window.textViews.firstMatch.value as? String == source
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 8), .completed)
        }
        waitForSource(secondSource)
        app.typeKey("1", modifierFlags: .control)
        XCTAssertEqual(window.textViews.firstMatch.value as? String, secondSource)
        app.typeKey("1", modifierFlags: [.control, .command])
        waitForSource(firstSource)
        app.typeKey("2", modifierFlags: .control)
        XCTAssertEqual(window.textViews.firstMatch.value as? String, firstSource)
        app.typeKey("2", modifierFlags: [.control, .command])
        waitForSource(secondSource)
        app.typeKey("[", modifierFlags: .control)
        waitForSource(firstSource)

        let workspace = app.menuBarItems["Workspace"]
        workspace.click()
        workspace.menuItems["Tabs"].hover()
        let secondItem = app.menuItems[secondFile.lastPathComponent].firstMatch
        XCTAssertTrue(secondItem.waitForExistence(timeout: 8))
        secondItem.click()
        waitForSource(secondSource)

        app.typeKey("n", modifierFlags: [.shift, .command])
        let empty = app.windows.containing(.button, identifier: "bailey.blankTab.addProject").firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 12))
        XCTAssertNotEqual(empty.identifier, ownerID)
        app.typeKey("1", modifierFlags: [.control, .command])
        XCTAssertTrue(empty.buttons["bailey.blankTab.addProject"].exists)
        XCTAssertEqual(window.textViews.firstMatch.value as? String, secondSource,
                       "A shortcut in an empty foreground window must not activate a background tab")
        XCTAssertEqual(try String(contentsOf: firstFile, encoding: .utf8), firstSource)
        XCTAssertEqual(try String(contentsOf: secondFile, encoding: .utf8), secondSource)
    }

    func testClickingProjectRootsPreservesExpansionWhenAutoExpandIsOff() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let firstFile = try fixture.file("Alpha/first.txt", text: "alpha")
        let secondFile = try fixture.file("Beta/second.txt", text: "beta")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            files.auto-expand-selected-project = false
            files.toggle-current-project-on-repeat = false
            files.project-collapse-scope = "none"
            """)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
            project: firstFile.deletingLastPathComponent())
        let window = app.windows.firstMatch
        let roots = window.buttons.matching(identifier: "bailey.project.row")
        let alpha = roots.matching(NSPredicate(format: "label BEGINSWITH %@", "Alpha")).firstMatch
        let beta = roots.matching(NSPredicate(format: "label BEGINSWITH %@", "Beta")).firstMatch
        let first = WorkspaceUITestSupport.fileRow(firstFile, in: window)
        let second = WorkspaceUITestSupport.fileRow(secondFile, in: window)
        XCTAssertTrue(alpha.waitForExistence(timeout: 15))
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Add the collapsed Beta project")
        NSWorkspace.shared.open([secondFile.deletingLastPathComponent()], withApplicationAt: bundle,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            added.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        XCTAssertTrue(beta.waitForExistence(timeout: 10))
        XCTAssertFalse(first.exists)
        XCTAssertFalse(second.exists)

        alpha.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.5)).click()
        XCTAssertTrue(alpha.isSelected)
        XCTAssertFalse(first.waitForExistence(timeout: 2), "Switching by mouse must not expand Alpha")
        alpha.click()
        XCTAssertFalse(first.waitForExistence(timeout: 2), "Repeat selection is disabled")
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(first.waitForExistence(timeout: 10), "Explicit keyboard expansion still works")
        beta.click()
        XCTAssertTrue(beta.isSelected)
        XCTAssertFalse(second.waitForExistence(timeout: 2), "Switching by mouse must not expand Beta")
        alpha.click()
        XCTAssertTrue(first.exists, "Switching to an already expanded root must not collapse it")
        XCTAssertFalse(window.buttons["bailey.project.disclosure"].exists)
    }

    func testProjectRootUsesFileTreePointerAndKeyboardNavigation() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Alpha/first.txt", text: "alpha file\n")
        let other = try fixture.file("Beta/second.txt", text: "beta file\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "files.project-collapse-scope = \"none\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
            project: file.deletingLastPathComponent())
        let window = app.windows.firstMatch
        let roots = window.buttons.matching(identifier: "bailey.project.row")
        let alpha = roots.matching(NSPredicate(format: "label BEGINSWITH %@", "Alpha")).firstMatch
        let beta = roots.matching(NSPredicate(format: "label BEGINSWITH %@", "Beta")).firstMatch
        let first = WorkspaceUITestSupport.fileRow(file, in: window)
        let second = WorkspaceUITestSupport.fileRow(other, in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        alpha.click()
        XCTAssertTrue(first.waitForNonExistence(timeout: 5), "Repeat click collapses the current root")
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(first.waitForNonExistence(timeout: 5), "Left from a top-level file returns to its root, then collapses it")
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(first.waitForExistence(timeout: 10), "Space repeats project selection and expands the root")
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 10))
        alpha.click()
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(first.waitForNonExistence(timeout: 5))
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Add second project")
        NSWorkspace.shared.open([other.deletingLastPathComponent()], withApplicationAt: bundle,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            added.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        alpha.click()
        XCTAssertTrue(first.waitForExistence(timeout: 10), "Switching projects expands a collapsed destination by default")
        alpha.click()
        XCTAssertTrue(first.waitForNonExistence(timeout: 5), "Repeat click collapses the automatically expanded root")
        alpha.click()
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(alpha.isSelected, "Moving to the next root does not switch projects")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(beta.isSelected, "Return switches to the project at the keyboard cursor")
        XCTAssertTrue(second.exists, "Switching to an expanded root does not collapse it")
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(other, in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(other, in: window).exists)
        beta.hover()
        XCTAssertFalse(window.buttons["bailey.project.close"].exists)
        XCTAssertTrue(beta.label.contains("⌥⌘2"), "The shortcut stays visible on hover")
        beta.rightClick()
        XCTAssertTrue(app.menuItems["Close Project"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    func testLastWorkTabIsReplacedByAClosableBlankTabInItsOwnProject() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("Alpha/first.txt", text: "alpha")
        let beta = try fixture.file("Beta/second.txt", text: "beta")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: alpha.deletingLastPathComponent(),
            clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let blank = window.descendants(matching: .any)["bailey.tab.blank"].firstMatch
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        func open(_ file: URL) -> XCUIElement {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.doubleClick()
            let tab = WorkspaceUITestSupport.fileTab(file, in: window)
            XCTAssertTrue(tab.waitForExistence(timeout: 10))
            return tab
        }
        let tab = open(alpha)
        let originalDividerCount = dividers.count
        tab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 10))
        XCTAssertTrue(blank.waitForExistence(timeout: 10), window.debugDescription)
        XCTAssertEqual(blank.label, "Blank Tab")
        XCTAssertEqual(window.staticTexts["bailey.blankTab.title"].label, "Alpha")
        XCTAssertEqual(window.staticTexts["bailey.blankTab.title"].value as? String, "⌥⌘1")
        XCTAssertFalse(window.buttons["bailey.blankTab.newTab"].exists)
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Add a second project")
        NSWorkspace.shared.open([beta.deletingLastPathComponent()], withApplicationAt: bundle,
            configuration: NSWorkspace.OpenConfiguration()) { _, error in
                XCTAssertNil(error)
                added.fulfill()
            }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        let other = open(beta)
        XCTAssertFalse(blank.exists)
        let alphaRoot = window.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Alpha")).firstMatch
        alphaRoot.click()
        XCTAssertTrue(blank.waitForExistence(timeout: 10))
        XCTAssertFalse(other.exists)
        blank.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(blank.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.exists)
        XCTAssertEqual(dividers.count, originalDividerCount - 1)
        XCTAssertEqual(try String(contentsOf: alpha, encoding: .utf8), "alpha")
        XCTAssertEqual(try String(contentsOf: beta, encoding: .utf8), "beta")
    }

    func testProjectSwitchPreservesWindowSplitsAndIndependentFiles() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let a = try fixture.file("alpha/a.swift", text: "let a = 1\n")
        let b = try fixture.file("alpha/b.swift", text: "let b = 2\n")
        let c = try fixture.file("bravo/c.swift", text: "let c = 3\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "files.project-collapse-scope = \"none\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
            project: a.deletingLastPathComponent())
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        func frames() -> [CGRect] {
            dividers.allElementsBoundByIndex.map(\.frame).sorted {
                ($0.minX, $0.minY) < ($1.minX, $1.minY)
            }
        }
        func open(_ file: URL) {
            WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 15))
        }
        func projectRow(_ name: String) -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        open(a)
        open(b)
        let first = WorkspaceUITestSupport.fileTab(a, in: window)
        let second = WorkspaceUITestSupport.fileTab(b, in: window)
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.3, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91)))
        let split = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            dividers.count == 3 && abs(first.frame.midY - second.frame.midY) > 100
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [split], timeout: 10), .completed)
        let original = frames()
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Add a real project after changing the window layout")
        NSWorkspace.shared.open([c.deletingLastPathComponent()], withApplicationAt: bundle,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            added.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        let bravo = projectRow("bravo")
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            bravo.exists && bravo.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 15), .completed,
                       "The asynchronously opened project must become selected")
        XCTAssertEqual(frames(), original)
        XCTAssertFalse(first.exists)
        XCTAssertFalse(second.exists)
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(a, in: window).exists,
                      "The expanded inactive project remains in the unified explorer")
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(c, in: window).waitForExistence(timeout: 15))
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.dock.projects", in: app).exists)
        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.files.showExcludedMenu", in: app).exists)
        open(c)
        let third = WorkspaceUITestSupport.fileTab(c, in: window)
        let inactiveFile = WorkspaceUITestSupport.fileRow(a, in: window)
        XCTAssertTrue(inactiveFile.waitForExistence(timeout: 10))
        inactiveFile.doubleClick()
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.exists, "Opening a file activates its owning project")
        XCTAssertFalse(third.exists)
        for _ in 0..<2 {
            projectRow("alpha").click()
            XCTAssertTrue(first.waitForExistence(timeout: 15))
            XCTAssertTrue(second.exists)
            XCTAssertFalse(third.exists)
            XCTAssertEqual(frames(), original)
            projectRow("bravo").click()
            XCTAssertTrue(third.waitForExistence(timeout: 15))
            XCTAssertFalse(first.exists)
            XCTAssertEqual(frames(), original)
        }
        projectRow("alpha").click()
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.3, thenDragTo:
                first.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)))
        let merged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            dividers.count == 2 && abs(first.frame.midY - second.frame.midY) < 4
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [merged], timeout: 10), .completed)
        projectRow("bravo").click()
        XCTAssertTrue(third.waitForExistence(timeout: 15))
        XCTAssertEqual(dividers.count, 2)
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "let a = 1\n")
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "let b = 2\n")
        XCTAssertEqual(try String(contentsOf: c, encoding: .utf8), "let c = 3\n")
    }

    func testSystemProjectMenuRetainsCurrentProjectWithoutPicker() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("菜单测试项目/readme.md", text: "menu contents stay unchanged\n")
        let folder = file.deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "zh-Hans", project: folder, clipboardIsReadOnly: true
        )

        let workspace = app.menuBarItems["工作区"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
        XCTAssertFalse(app.menuBarItems["空间"].exists)
        XCTAssertFalse(app.menuBarItems["面板"].exists)
        for _ in 0..<2 {
            workspace.click()
            XCTAssertFalse(workspace.menuItems["空间"].exists)
            XCTAssertTrue(workspace.menuItems["标签页"].exists)
            let commands = workspace.children(matching: .menu).firstMatch.children(matching: .menuItem)
            XCTAssertFalse(commands["显示面板"].exists)
            XCTAssertFalse(commands["项目标签页"].exists)
            XCTAssertTrue(commands["文件管理器"].exists)
            XCTAssertTrue(commands["Git 管理器"].exists)
            let projectMenu = commands["项目"]
            XCTAssertTrue(projectMenu.waitForExistence(timeout: 5))
            projectMenu.hover()
            let item = projectMenu.menuItems[folder.lastPathComponent]
            XCTAssertTrue(item.waitForExistence(timeout: 5))
            item.hover()
            XCTAssertTrue(item.isHittable)
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        }
        app.typeKey("1", modifierFlags: [.command, .option])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.files", in: app).exists)
        workspace.click()
        let commands = workspace.children(matching: .menu).firstMatch.children(matching: .menuItem)
        commands["文件管理器"].click()
        let selectedFiles = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(selectedFiles.isSelected)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "menu contents stay unchanged\n")
    }

    func testFloatingSpaceButtonsSwitchBetweenTwoOpenEditors() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("Alpha/alpha.txt", text: "Alpha original\n")
        let beta = try fixture.file("Beta/beta.txt", text: "Beta original\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: alpha.deletingLastPathComponent(),
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        func row(_ name: String) -> XCUIElement {
            window.buttons.matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        }
        func open(_ file: URL) {
            let fileRow = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(fileRow.waitForExistence(timeout: 10))
            fileRow.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 10))
        }
        open(alpha)
        WorkspaceUITestSupport.spaceOptions(in: window).firstMatch.rightClick()
        let create = app.menuItems["New Space…"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 8))
        create.click()
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        let name = settings.textFields["bailey.projects.space.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Dog Park")
        app.typeKey(.return, modifierFlags: [])
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))
        app.activate()

        let spaces = ["Dog Face", "Dog Park"].map { WorkspaceUITestSupport.spaceTab($0, in: window) }
        XCTAssertTrue(spaces[1].waitForExistence(timeout: 8))
        let switcher = WorkspaceUITestSupport.spacePicker(in: window)
        let buttonBounds = spaces[0].frame.union(spaces[1].frame)
        XCTAssertEqual(switcher.frame.minX, buttonBounds.minX, accuracy: 1)
        XCTAssertEqual(switcher.frame.maxX, buttonBounds.maxX, accuracy: 1)
        spaces[1].click()
        XCTAssertTrue(window.buttons["bailey.blankTab.addProject"].waitForExistence(timeout: 8))
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Add a project to the second selected Space")
        NSWorkspace.shared.open([beta.deletingLastPathComponent()], withApplicationAt: bundle,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            added.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        XCTAssertTrue(row("Beta").waitForExistence(timeout: 10))
        open(beta)

        let files = [alpha, beta]
        for turn in 0..<8 {
            let target = turn % 2
            spaces[target].click()
            XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(spaces[target]))
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(files[target], in: window).exists)
            XCTAssertTrue(WorkspaceUITestSupport.fileRow(files[target], in: window).isSelected)
            XCTAssertFalse(WorkspaceUITestSupport.fileTab(files[1 - target], in: window).exists)
        }
        spaces[0].rightClick()
        XCTAssertTrue(app.menuItems["Edit Space…"].firstMatch.waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(spaces[1]))
        app.typeKey("1", modifierFlags: .control)
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(spaces[1]), "The tab number must not change Space")
        app.typeKey("1", modifierFlags: [.control, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(spaces[0]))
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(alpha, in: window).exists)
        app.typeKey("2", modifierFlags: [.control, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.isSpaceTabSelected(spaces[1]))
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(beta, in: window).exists)
        XCTAssertEqual(try String(contentsOf: alpha, encoding: .utf8), "Alpha original\n")
        XCTAssertEqual(try String(contentsOf: beta, encoding: .utf8), "Beta original\n")
    }

    func testFloatingSpaceSwitcherLeavesTheLastProjectReachable() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\nworkspace.spaces-enabled = true\n")
        let folders = try (1...24).map { index in
            try fixture.file(String(format: "Workspace %02d Floating Controls/README.md", index),
                             text: "Test project\n").deletingLastPathComponent()
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: folders[0], clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Add the long list through native application delivery")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(Array(folders.dropFirst()), withApplicationAt: bundle, configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)

        func row(_ index: Int) -> XCUIElement {
            window.buttons.matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label CONTAINS %@", folders[index].lastPathComponent))
                .firstMatch
        }
        app.typeKey("1", modifierFlags: [.command, .option])
        let first = row(0)
        let indicator = WorkspaceUITestSupport.spacePicker(in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(indicator.isHittable)
        first.click()
        let appearance = XCTAttachment(screenshot: window.screenshot())
        appearance.name = "Floating Space switcher over a populated Projects list"
        appearance.lifetime = .keepAlways
        add(appearance)
        for _ in folders.dropFirst() {
            app.typeKey(.downArrow, modifierFlags: [])
        }
        let last = row(folders.count - 1)
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.exists && last.isHittable && last.frame.maxY < indicator.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 12), .completed,
                       "The last project must fully clear the floating switcher: row=\(last.frame), switcher=\(indicator.frame)")
        app.typeKey(.return, modifierFlags: [])
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.exists && last.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
    }

    func testProjectPaletteShowsEffectivePositionShortcutWithoutChangingItsTarget() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let folders = try (1...11).map { number in
            try fixture.file("PaletteTarget\(number)/README.md", text: "Project \(number)\n")
                .deletingLastPathComponent()
        }
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.project-positions = "control+command"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: folders[0], clipboardIsReadOnly: true
        )
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let window = app.windows.firstMatch
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open the ordered project list through native delivery")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(Array(folders.dropFirst()), withApplicationAt: bundle,
                                configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)
        func projectRow(_ number: Int) -> XCUIElement {
            window.buttons.matching(identifier: "bailey.project.row").matching(
                NSPredicate(format: "label MATCHES %@", ".*PaletteTarget\(number)([^0-9].*|$)")
            ).firstMatch
        }
        let last = projectRow(11)
        let selectedLast = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.exists && last.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selectedLast], timeout: 12), .completed)

        app.typeKey("p", modifierFlags: .command)
        let search = window.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        func filter(_ number: Int) -> XCUIElement {
            search.typeKey("a", modifierFlags: .command)
            search.typeText("Switch to Project: PaletteTarget\(number)")
            let result = window.buttons.matching(identifier: "bailey.commandPalette.result").matching(
                NSPredicate(format: "label MATCHES %@", ".*PaletteTarget\(number)([^0-9].*|$)")
            ).firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 8))
            return result
        }
        func displayedText(_ result: XCUIElement) -> String {
            ([result.label] + result.staticTexts.allElementsBoundByIndex.map(\.label)).joined(separator: " ")
        }
        let first = displayedText(filter(1))
        XCTAssertTrue(first.contains("⌃⌘1"), first)
        XCTAssertFalse(first.contains("⌥⌘1"), first)
        let ninth = displayedText(filter(9))
        XCTAssertTrue(ninth.contains("⌃⌘9"), ninth)
        let tenth = displayedText(filter(10))
        XCTAssertFalse(tenth.contains("⌘"), tenth)
        let second = filter(2)
        XCTAssertTrue(displayedText(second).contains("⌃⌘2"))
        second.click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 8))
        let target = projectRow(2)
        let switched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            target.exists && target.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [switched], timeout: 8), .completed,
                       "A group binding must not change the original project action")
        app.typeKey("1", modifierFlags: [.command, .option])
        XCTAssertTrue(target.isSelected, "The replaced native binding must not change projects")
        app.typeKey("1", modifierFlags: [.control, .command])
        let firstTarget = projectRow(1)
        let switchedByKey = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            firstTarget.exists && firstTarget.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [switchedByKey], timeout: 8), .completed)
        app.typeKey("2", modifierFlags: [.command, .option])
        XCTAssertTrue(firstTarget.isSelected, "The old position binding must not remain active")
        app.typeKey("2", modifierFlags: [.control, .command])
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            target.exists && target.isSelected
        }, object: nil)], timeout: 8), .completed)
    }

    func testSystemProjectMenuSelectsCurrentProjectAndOptionCommandTwo() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("alpha-project/readme.txt", text: "alpha stays intact\n")
        let second = try fixture.file("bravo-project/readme.txt", text: "bravo stays intact\n")
        let folders = [first, second].map { $0.deletingLastPathComponent() }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: folders[0],
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let opened = expectation(description: "Open second folder through native application event")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([folders[1]], withApplicationAt: bundle, configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)

        func row(_ index: Int) -> XCUIElement {
            window.descendants(matching: .any)
                .matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label CONTAINS %@", folders[index].lastPathComponent))
                .firstMatch
        }
        XCTAssertTrue(row(0).waitForExistence(timeout: 12))
        XCTAssertTrue(row(1).waitForExistence(timeout: 12))
        let firstFile = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondFile = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(secondFile.waitForExistence(timeout: 10))
        XCTAssertTrue(firstFile.waitForNonExistence(timeout: 5))

        row(0).click()
        XCTAssertTrue(firstFile.waitForExistence(timeout: 10))
        XCTAssertTrue(secondFile.waitForNonExistence(timeout: 5))
        row(1).click()
        XCTAssertTrue(secondFile.waitForExistence(timeout: 10))
        XCTAssertTrue(firstFile.waitForNonExistence(timeout: 5))

        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Project"].hover()
        let menu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
            $0.menuItems[folders[0].lastPathComponent].exists
                && $0.menuItems[folders[1].lastPathComponent].exists
        })
        let initialAppearance = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        initialAppearance.name = "Project menu - current second project"
        initialAppearance.lifetime = .keepAlways
        add(initialAppearance)
        let firstEntry = menu.menuItems[folders[0].lastPathComponent]
        firstEntry.hover()
        XCTAssertTrue(firstEntry.isHittable)
        firstEntry.click()
        XCTAssertTrue(row(0).isSelected, "Project command must resolve the actual project ID")
        XCTAssertTrue(firstFile.waitForExistence(timeout: 10))
        XCTAssertTrue(secondFile.waitForNonExistence(timeout: 5))
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Project"].hover()
        XCTAssertTrue(menu.menuItems[folders[0].lastPathComponent].exists)
        let changedAppearance = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        changedAppearance.name = "Project menu - after selecting first project"
        changedAppearance.lifetime = .keepAlways
        add(changedAppearance)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !firstEntry.exists || !firstEntry.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
        app.typeKey("2", modifierFlags: [.command, .option])
        let switched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            row(1).exists && row(1).isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [switched], timeout: 5), .completed,
                       "Option-Command-2 must select the second project")
        XCTAssertTrue(secondFile.waitForExistence(timeout: 10))
        XCTAssertTrue(firstFile.waitForNonExistence(timeout: 5))
        app.typeKey("2", modifierFlags: [.command, .option])
        XCTAssertTrue(secondFile.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row(0).exists)
        XCTAssertTrue(row(1).isSelected, "Collapsing the active root must not switch projects")
        app.typeKey("2", modifierFlags: [.command, .option])
        XCTAssertTrue(secondFile.waitForExistence(timeout: 10))
        XCTAssertTrue(row(1).isSelected)
        app.typeKey("[", modifierFlags: [.command, .option])
        XCTAssertTrue(row(0).isSelected, "The previous-project shortcut also works from the submenu")
        app.typeKey("]", modifierFlags: [.command, .option])
        XCTAssertTrue(row(1).isSelected, "Project navigation wraps independently from Space navigation")

        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Project"].hover()
        let closeProject = app.menuItems["Close Project"]
        XCTAssertTrue(closeProject.waitForExistence(timeout: 5))
        closeProject.click()
        XCTAssertTrue(row(1).waitForNonExistence(timeout: 10))
        XCTAssertTrue(row(0).exists)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "alpha stays intact\n")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "bravo stays intact\n")
    }

    func testProjectsTabCommitsOnlyInsideItsProjectList() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("ReorderAlpha/README.md", text: "Alpha\n").deletingLastPathComponent()
        let second = try fixture.file("ReorderBeta/README.md", text: "Beta\n").deletingLastPathComponent()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "workspace.spaces-enabled = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: first, clipboardIsReadOnly: true)
        let main = app.windows["main-AppWindow-1"]
        let rows = main.buttons.matching(identifier: "bailey.project.row")
        func row(_ name: String) -> XCUIElement {
            rows.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        let alpha = row(first.lastPathComponent), beta = row(second.lastPathComponent)
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev"
        ).compactMap(\.bundleURL).first)
        let opened = expectation(description: "Register the second temporary project")
        NSWorkspace.shared.open([second], withApplicationAt: bundle, configuration: NSWorkspace.OpenConfiguration()) {
            _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 8), .completed)
        XCTAssertTrue(beta.waitForExistence(timeout: 8))
        alpha.click()
        XCTAssertTrue(alpha.isSelected)
        XCTAssertLessThan(alpha.frame.midY, beta.frame.midY)

        func center(_ element: XCUIElement) -> XCUICoordinate {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.5))
        }
        let list = main.descendants(matching: .any).matching(identifier: "bailey.files.projects").firstMatch
        XCTAssertTrue(list.exists)
        let outside = main.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: list.frame.maxX - main.frame.minX + 15, dy: alpha.frame.midY - main.frame.minY)
        )
        center(beta).click(forDuration: 0.16, thenDragTo: outside)
        XCTAssertLessThan(alpha.frame.midY, beta.frame.midY, "Releasing outside the list must cancel")
        XCTAssertEqual(main.title, "ReorderAlpha · ReorderBeta")
        center(beta).click(forDuration: 0.16, thenDragTo: center(alpha))
        let swapped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            beta.frame.midY < alpha.frame.midY && beta.frame.height > 0 &&
                main.title == "ReorderBeta · ReorderAlpha"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [swapped], timeout: 5), .completed)
        XCTAssertTrue(alpha.isSelected, "Reorder must not change the active project")
    }

    func testProjectKeyboardCursorAndContextSurviveBackgroundDeletion() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let firstFile = try fixture.file("alpha-workspace/unchanged.txt", text: "alpha bytes\n")
        let secondFile = try fixture.file("bravo-workspace/unchanged.txt", text: "bravo bytes\n")
        let thirdFile = try fixture.file("charlie-workspace/unchanged.txt", text: "charlie bytes\n")
        let folders = [firstFile, secondFile, thirdFile].map { $0.deletingLastPathComponent() }

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: folders[0]
        )
        let window = app.windows.firstMatch
        func row(_ index: Int) -> XCUIElement {
            window.descendants(matching: .any)
                .matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label CONTAINS %@", folders[index].lastPathComponent))
                .firstMatch
        }
        for index in 1..<folders.count {
            app.typeKey("a", modifierFlags: [.command, .shift])
            try WorkspaceUITestSupport.choose(folders[index], in: app, window: window)
            XCTAssertTrue(row(index).waitForExistence(timeout: 15))
        }
        XCTAssertEqual(window.descendants(matching: .any)
            .matching(identifier: "bailey.project.row").count, 3)

        let projects = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let projectContextMenu = app.menus.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        projects.click()
        row(0).click()
        XCTAssertTrue(row(0).isSelected)
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        XCTAssertTrue(row(0).isSelected, "Arrow keys must not activate the cursor project")
        XCTAssertFalse(row(1).isSelected)
        row(2).rightClick()
        XCTAssertTrue(projectContextMenu.menuItems["Close Project"].waitForExistence(timeout: 10))
        XCTAssertTrue(row(0).isSelected, "Right-clicking a third project cannot activate it")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let committedCursor = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            row(1).isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [committedCursor], timeout: 8), .completed,
                       "Return must commit the keyboard cursor, not the menu target")

        row(0).click()
        XCTAssertTrue(row(0).isSelected)
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        row(1).rightClick()
        XCTAssertTrue(projectContextMenu.menuItems["Close Project"].waitForExistence(timeout: 10))
        projectContextMenu.menuItems["Close Project"].click()
        XCTAssertTrue(row(1).waitForNonExistence(timeout: 12))
        XCTAssertTrue(row(0).isSelected, "Closing a background cursor project cannot activate another")
        XCTAssertTrue(row(2).exists)
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(row(0).isSelected, "Return cannot select the deleted project UUID")
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(row(2).isSelected,
                      "After removal, the arrow cursor must follow the remaining project order")

        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        XCTAssertTrue(row(2).isSelected, "Arrow alone cannot activate another project")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(row(0).isSelected, "Space must activate the keyboard cursor project")
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertTrue(row(2).isSelected)

        row(0).click(forDuration: 0.12, thenDragTo: row(2))
        let ordered = window.descendants(matching: .any)
            .matching(identifier: "bailey.project.row").allElementsBoundByIndex
        XCTAssertEqual(ordered.count, 2)
        XCTAssertTrue(ordered[0].label.contains(folders[2].lastPathComponent),
                      "Dragging A onto C must reorder the projects, not change their identities")
        XCTAssertTrue(ordered[1].label.contains(folders[0].lastPathComponent))
        XCTAssertTrue(row(2).isSelected, "Reordering a background row cannot switch projects")

        row(0).rightClick()
        XCTAssertTrue(projectContextMenu.menuItems["Close Project"].waitForExistence(timeout: 10))
        projectContextMenu.menuItems["Close Project"].click()
        XCTAssertTrue(row(0).waitForNonExistence(timeout: 12))
        XCTAssertTrue(row(2).isSelected, "Closing the last background project cannot switch context")
        row(2).rightClick()
        XCTAssertTrue(projectContextMenu.menuItems["Close Project"].waitForExistence(timeout: 10))
        projectContextMenu.menuItems["Close Project"].click()
        XCTAssertTrue(window.buttons["bailey.blankTab.addProject"].waitForExistence(timeout: 12))
        XCTAssertEqual(window.descendants(matching: .any)
            .matching(identifier: "bailey.project.row").count, 0)
        XCTAssertEqual(try Data(contentsOf: firstFile), Data("alpha bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: secondFile), Data("bravo bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: thirdFile), Data("charlie bytes\n".utf8))
    }

    func testProjectRootMultiSelectionAndContextCreation() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try ["Alpha", "Beta", "Gamma"].map { try fixture.file($0 + "/keep.txt", text: "keep") }
        let folders = files.map { $0.deletingLastPathComponent() }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: folders[0])
        let window = app.windows.firstMatch
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        let added = expectation(description: "Add two real projects")
        NSWorkspace.shared.open(Array(folders.dropFirst()), withApplicationAt: bundle,
            configuration: NSWorkspace.OpenConfiguration()) { _, error in
                XCTAssertNil(error)
                added.fulfill()
            }
        XCTAssertEqual(XCTWaiter.wait(for: [added], timeout: 15), .completed)
        func row(_ name: String) -> XCUIElement {
            window.buttons.matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        }
        let a = row("Alpha"), b = row("Beta"), c = row("Gamma")
        XCTAssertTrue(c.waitForExistence(timeout: 10))
        a.click()
        XCTAssertTrue(a.isSelected && !b.isSelected && !c.isSelected)
        let original = WorkspaceUITestSupport.fileRow(files[0], in: window)
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .command) { c.click() }
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected)
        XCTAssertTrue(original.exists, "Modifier selection must not activate another project")
        let menu = app.menus.matching(identifier: "bailey.project.row").firstMatch
        let background = WorkspaceUITestSupport.fileRow(files[1], in: window)
        let gammaFile = WorkspaceUITestSupport.fileRow(files[2], in: window)
        let backgroundWasVisible = background.exists
        app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertTrue(original.waitForNonExistence(timeout: 5))
        XCTAssertTrue(gammaFile.waitForNonExistence(timeout: 5))
        app.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCTAssertTrue(gammaFile.waitForExistence(timeout: 10))
        XCTAssertEqual(background.exists, backgroundWasVisible)
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected,
                      "Batch disclosure must preserve the project selection")
        b.rightClick()
        XCTAssertTrue(menu.menuItems["Close Project"].waitForExistence(timeout: 5))
        XCTAssertFalse(menu.menuItems["Expand Project"].exists)
        XCTAssertFalse(menu.menuItems["Collapse Project"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected)
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        XCTAssertTrue(a.isSelected && b.isSelected && c.isSelected)
        b.rightClick()
        XCTAssertTrue(menu.menuItems["Copy Paths"].waitForExistence(timeout: 5))
        XCTAssertTrue(menu.menuItems["Close Projects"].exists)
        XCTAssertFalse(menu.menuItems["Expand Selected"].exists)
        XCTAssertFalse(menu.menuItems["Collapse Selected"].exists)
        XCTAssertFalse(menu.menuItems["New File…"].exists)
        XCTAssertFalse(menu.menuItems["Delete"].exists)
        menu.menuItems["Copy Paths"].click()
        WorkspaceUITestSupport.assertClipboard(folders.map(\.path).joined(separator: "\n"))
        XCTAssertTrue(a.isSelected && b.isSelected && c.isSelected)
        XCUIElement.perform(withKeyModifiers: .command) { b.click() }
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected)
        b.rightClick()
        XCTAssertTrue(menu.menuItems["New File…"].waitForExistence(timeout: 5))
        XCTAssertFalse(menu.menuItems["Close Projects"].exists)
        menu.menuItems["New File…"].click()
        let field = window.textFields.matching(NSPredicate(format: "placeholderValue == %@", "File name")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.typeText("from-root.txt\n")
        let created = folders[1].appendingPathComponent("from-root.txt")
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: created.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 15), .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folders[0].appendingPathComponent("from-root.txt").path))
        b.rightClick()
        XCTAssertTrue(menu.menuItems["Copy Path"].waitForExistence(timeout: 5))
        menu.menuItems["Copy Path"].click()
        WorkspaceUITestSupport.assertClipboard(folders[1].path)
        for file in files { XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep") }
    }

    func testProjectContextMenuExposesFolderActionsAndUsesFolderName() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("folder-first.txt", text: "project contents\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let projects = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        projects.click()

        let row = app.descendants(matching: .any)
            .matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertTrue(row.label.contains(fixture.root.lastPathComponent),
                      "The project name must be derived from its directory")
        let blankBody = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.75))
        blankBody.hover()
        let before = try contextOutlinePixels(of: row)
        row.rightClick()
        XCTAssertTrue(app.menuItems["Close Project"].waitForExistence(timeout: 10))
        let menu = app.menus.matching(identifier: "bailey.project.row").firstMatch
        for expected in ["New File…", "New Folder…", "Reveal in Finder", "Copy Path", "Close Project"] {
            XCTAssertTrue(menu.menuItems[expected].exists, "Missing root action: \(expected)")
        }
        for removed in ["Rename…", "Use Automatic Title", "Set Project Directory…",
                        "Use Automatic Directory", "Cut", "Delete", "Add Projects…", "New Space…"] {
            XCTAssertFalse(menu.menuItems[removed].exists,
                           "Project menu must not expose removed action \(removed)")
        }
        XCTAssertNotEqual(try contextOutlinePixels(of: row), before,
                          "The project context outline must be visible only during menu tracking")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        blankBody.hover()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? self.contextOutlinePixels(of: row)) == before
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed,
                       "Dismissal must remove the project context outline")
    }

    private func contextOutlinePixels(of element: XCUIElement) throws -> Data {
        let tiff = try XCTUnwrap(element.screenshot().image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let height = bitmap.pixelsHigh
        let width = bitmap.pixelsWide
        var rgb: [UInt8] = []
        for y in (height / 3)..<(2 * height / 3) {
            for x in [1, 2, 3, max(0, width - 4), max(0, width - 3), max(0, width - 2)] {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                else { continue }
                rgb += [color.redComponent, color.greenComponent, color.blueComponent].map {
                    UInt8(max(0, min(255, Int($0 * 255))))
                }
            }
        }
        return Data(rgb)
    }

    func testNewTabPopoverOpensTerminalAndRestoresMissingTool() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        XCTAssertEqual(dividers.count, 2)
        let initialBoundaries = dividers.allElementsBoundByIndex.map(\.frame.midX).sorted()
        let initialWorkPane = initialBoundaries[0]..<initialBoundaries[1]
        window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
            dx: (initialWorkPane.lowerBound + initialWorkPane.upperBound) / 2 - window.frame.minX,
            dy: window.frame.height * 0.65
        )).hover()
        let initialButton = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            WorkspaceUITestSupport.dockNewTabButton(in: window, within: initialWorkPane) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [initialButton], timeout: 6), .completed)
        let emptyGroupButton = try XCTUnwrap(WorkspaceUITestSupport.dockNewTabButton(in: window, within: initialWorkPane))
        emptyGroupButton.click()
        let popup = app.popovers.firstMatch
        XCTAssertTrue(popup.waitForExistence(timeout: 8))
        let terminalAction = popup.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "New Terminal")).firstMatch
        XCTAssertTrue(terminalAction.waitForExistence(timeout: 10))
        XCTAssertTrue(popup.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Open File")).firstMatch.exists)
        terminalAction.click()
        let terminal = WorkspaceUITestSupport.element("bailey.tab.terminal", in: app)
        XCTAssertTrue(terminal.waitForExistence(timeout: 15))
        try WorkspaceUITestSupport.selectASCIIInputSource()
        let marker = fixture.root.appendingPathComponent("popover-terminal-input")
        app.typeText("printf '%s' focused > '\(marker.path)'")
        app.typeKey(.return, modifierFlags: [])
        let shellInput = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: marker, encoding: .utf8)) == "focused"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shellInput], timeout: 12), .completed,
                       "The new shell must accept input without a click in its body")
        let boundaries = dividers.allElementsBoundByIndex.map(\.frame.midX).sorted()
        XCTAssertGreaterThan(terminal.frame.midX, boundaries[0])
        XCTAssertLessThan(terminal.frame.midX, boundaries[1])
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        git.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(git.waitForNonExistence(timeout: 10))
        XCTAssertEqual(dividers.count, 2)
        let blank = WorkspaceUITestSupport.element("bailey.tab.blank", in: app)
        XCTAssertTrue(blank.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(blank.frame.midX, boundaries[1])
        blank.click()
        let restoredPane = boundaries[1]..<window.frame.maxX
        let restoredButton = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            WorkspaceUITestSupport.dockNewTabButton(in: window, within: restoredPane) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restoredButton], timeout: 6), .completed)
        let newTab = try XCTUnwrap(WorkspaceUITestSupport.dockNewTabButton(in: window, within: restoredPane))
        newTab.click()
        XCTAssertTrue(popup.waitForExistence(timeout: 8))
        let addGit = popup.buttons["Git Manager"].firstMatch
        XCTAssertTrue(addGit.waitForExistence(timeout: 10))
        addGit.click()
        XCTAssertTrue(git.waitForExistence(timeout: 10))
        XCTAssertTrue(blank.waitForNonExistence(timeout: 5))
        XCTAssertGreaterThan(git.frame.midX, boundaries[1])
        XCTAssertEqual(dividers.count, 2)
    }

    func testClosingExplicitlyActivatedFilesKeepsGitWithoutDragging() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("unchanged.swift", text: "original bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        let projects = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let files = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(projects.waitForExistence(timeout: 15))
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        XCTAssertTrue(projects.isHittable,
                      "The default narrow Files group must expose a clickable header tab")
        projects.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.exists,
                      "Closing an active tool must not close the main app window")
        XCTAssertTrue(projects.waitForNonExistence(timeout: 12))
        XCTAssertTrue(files.exists, "Closing Files alone must preserve the Git panel")
        XCTAssertTrue(app.windows.firstMatch.exists)
    }

    func testActiveDockAccentRestoresAcrossNativeInputAndWindows() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let csv = try fixture.file("Accent workspace/table.csv", text: "Name,Value\nAlpha,25\nBeta,30\n")
        let source = try fixture.file("Accent workspace/source.swift", text: "let value = 1\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\ntheme-dark = \"Adwaita Dark\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: csv.deletingLastPathComponent(), clipboardIsReadOnly: true)
        // Pin the actual workspace, not the first window (which changes when a
        // second workspace or the Settings scene becomes key).
        let window = app.windows["Accent workspace"]
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let csvTab = WorkspaceUITestSupport.fileTab(csv, in: window)
        let sourceTab = WorkspaceUITestSupport.fileTab(source, in: window)
        let files = window.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch
        let projects = window.descendants(matching: .any).matching(identifier: "bailey.dock.git").firstMatch
        func open(_ url: URL) {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
        }
        func tint(_ tab: XCUIElement) -> Double? {
            guard tab.exists, tab.frame.width > 14, tab.frame.height > 8,
                  let data = tab.screenshot().image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: data) else { return nil }
            let y = bitmap.pixelsHigh - max(4, Int(2.5 * CGFloat(bitmap.pixelsHigh) / tab.frame.height))
            let samples = (bitmap.pixelsWide / 3..<2 * bitmap.pixelsWide / 3).compactMap { x -> Double? in
                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
                return Double(c.blueComponent - c.redComponent)
            }.sorted()
            return samples.dropFirst(samples.count / 2).first
        }
        func expect(_ tab: XCUIElement, inactive: [XCUIElement], _ name: String) {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let color = tint(tab), color > 0.14 else { return false }
                return inactive.allSatisfy { (tint($0) ?? 1) < color - 0.08 }
            }, object: nil)
            let result = XCTWaiter.wait(for: [settled], timeout: 5)
            print("DOCK_ACCENT \(name) active=\(String(describing: tint(tab))) others=\(inactive.map(tint))")
            XCTAssertEqual(result, .completed, name)
        }
        open(source)
        open(csv)
        let table = WorkspaceUITestSupport.element("bailey.csv.table", in: app)
        let cell = table.staticTexts["Alpha"]
        XCTAssertTrue(cell.waitForExistence(timeout: 15))
        cell.click()
        expect(csvTab, inactive: [files, projects], "CSV native cell input")
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).click()
        expect(files, inactive: [csvTab, projects], "Files is the only active group")
        try WorkspaceUITestSupport.visibleDockTabPoint(projects, id: "bailey.dock.git", in: window).click()
        expect(projects, inactive: [files, csvTab], "Git is the only active group")
        try WorkspaceUITestSupport.visibleDockTabPoint(sourceTab, id: "bailey.tab.file", in: window).click()
        expect(sourceTab, inactive: [files, projects], "Source uses the shared Dock appearance")
        try WorkspaceUITestSupport.visibleDockTabPoint(csvTab, id: "bailey.tab.file", in: window).click()
        cell.doubleClick()
        expect(csvTab, inactive: [files, projects], "Native field editing retains active CSV")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let outline = try contextOutlinePixels(of: sourceTab)
        sourceTab.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in File Manager"].waitForExistence(timeout: 8))
        XCTAssertNotEqual(try contextOutlinePixels(of: sourceTab), outline)
        XCTAssertTrue(csvTab.isSelected)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        expect(csvTab, inactive: [files, projects], "Context menu dismissed")
        app.typeKey("n", modifierFlags: [.command, .shift])
        let other = app.windows.matching(NSPredicate(format: "title != %@", "Accent workspace")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 12))
        app.typeKey(",", modifierFlags: .command)
        let otherSettings = other.buttons["bailey.dock.settings"]
        XCTAssertTrue(otherSettings.waitForExistence(timeout: 10))
        let originalWindow = app.windows["Accent workspace"]
        XCTAssertFalse(originalWindow.buttons["bailey.dock.settings"].exists)
        XCTAssertEqual(app.windows.count, 2)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(otherSettings.waitForNonExistence(timeout: 5))
        XCTAssertTrue(other.exists, "Closing the empty workspace's Settings tab must not close its window")

        app.menuBarItems["Window"].click()
        let original = app.menuItems["Accent workspace"]
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        original.click()
        XCTAssertEqual(app.windows.firstMatch.title, "Accent workspace")
        expect(csvTab, inactive: [files, projects], "Restored via native Window menu without clicking a tab")
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.windows.firstMatch.title, "Accent workspace",
                       "Closing Settings must leave the same workspace focused")
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.8)).hover()
        expect(csvTab, inactive: [files, projects], "Restored from Settings without clicking a tab")
        XCTAssertEqual(try String(contentsOf: csv, encoding: .utf8), "Name,Value\nAlpha,25\nBeta,30\n")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "let value = 1\n")
    }

    func testClickingBrowsedMarkdownSourceAndPreviewTransfersCommandsFromFiles() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = "# Markdown source\n\nClick inside the TextKit view.\n"
        let file = try fixture.file("source.md", text: source)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.click()

        let sourceTab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(sourceTab.waitForExistence(timeout: 12))
        let editor = window.textViews.matching(NSPredicate(format: "value CONTAINS %@", "Markdown source")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        let find = window.textFields["bailey.find.query"]
        app.typeKey("f", modifierFlags: .command)
        XCTAssertFalse(find.exists, "Browsing must leave the command target with Files")
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.24, dy: 0.3)).click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("# Source received keyboard input")
        XCTAssertEqual(window.textViews.firstMatch.value as? String,
                       "# Source received keyboard input", "The click must first transfer actual TextKit input")
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == "# Source received keyboard input"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 8), .completed,
                       "The same body click must transfer both TextKit input and Dock commands to the source")

        app.typeKey("v", modifierFlags: [.command, .shift])
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 12))
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).click()
        app.typeKey("f", modifierFlags: .command)
        XCTAssertFalse(find.exists, "Clicking Files must not leave Markdown as the command target")
        let readerFrame = preview.frame
        XCTAssertTrue(window.frame.contains(CGPoint(x: readerFrame.midX, y: readerFrame.midY)))
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(find.waitForExistence(timeout: 8), "Clicking the preview must route Find to the reader")
    }

    func testDockFocusHandoffNeverSendsKeysToHiddenEditor() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("project/a-first.swift", text: "first file\n")
        let file = try fixture.file("project/b-focused.swift", text: "do not change this file\n")
        let projectRoot = fixture.root.appendingPathComponent("project", isDirectory: true)
        let app = try WorkspaceUITestSupport.launch(in: self, project: projectRoot)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, "do not change this file\n")
        editor.click()

        let filesBody = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        XCTAssertTrue(filesBody.exists)
        filesBody.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).click()
        app.typeKey("z", modifierFlags: [])
        XCTAssertEqual(editor.value as? String, "do not change this file\n",
                       "After clicking an empty tool pane, typing must not reach the old editor")

        try WorkspaceUITestSupport.visibleDockTabPoint(git, id: "bailey.dock.git", in: window).click()
        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).click()
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(first, in: window)
            .waitForExistence(timeout: 15),
            "Returning from Git to Files must restore the visible tree's keyboard navigation")
        XCTAssertEqual(try Data(contentsOf: file), Data("do not change this file\n".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("first file\n".utf8))
    }
}

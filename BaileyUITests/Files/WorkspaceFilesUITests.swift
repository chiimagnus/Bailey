import AppKit
import XCTest

@MainActor
final class WorkspaceFilesUITests: XCTestCase {
    func testSystemFileMenuSwitchesShowAndHideExcludedFilesWithoutChangingSettings() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let visible = try fixture.file("visible.swift", text: "visible bytes\n")
        try fixture.initializeGit()
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "shortcuts.toggle-excluded-files = \"control+command+j\"\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: fixture.root
        )
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let originalConfig = try? Data(contentsOf: config)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(visible, in: window)
            .waitForExistence(timeout: 15))
        let excluded = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", ".git")).firstMatch
        XCTAssertFalse(excluded.exists)
        app.typeKey("j", modifierFlags: [.control, .command])
        XCTAssertTrue(excluded.waitForExistence(timeout: 12), "Customized shortcut reveals excluded files")
        app.typeKey("j", modifierFlags: [.control, .command])
        XCTAssertTrue(excluded.waitForNonExistence(timeout: 12), "The same shortcut hides excluded files")

        app.menuBarItems["File"].click()
        let show = app.menuItems["Show Excluded Files"]
        XCTAssertTrue(show.waitForExistence(timeout: 8))
        XCTAssertTrue(show.isEnabled)
        show.click()
        XCTAssertTrue(excluded.waitForExistence(timeout: 12),
                      "The native File menu must reveal excluded folders in Files")

        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Hide Excluded Files"].waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        XCTAssertFalse(WorkspaceUITestSupport.element("bailey.files.showExcludedMenu", in: app).exists)
        app.menuBarItems["File"].click()
        app.menuItems["Hide Excluded Files"].click()
        let hidden = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: excluded
        )
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 12), .completed,
                       "The system menu must restore the original visibility state")
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(visible, in: window).exists)
        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Show Excluded Files"].waitForExistence(timeout: 8))
        app.menuItems["Show Excluded Files"].click()
        XCTAssertTrue(excluded.waitForExistence(timeout: 12))
        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Hide Excluded Files"].waitForExistence(timeout: 8))
        app.menuItems["Hide Excluded Files"].click()
        let hiddenAgain = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: excluded
        )
        XCTAssertEqual(XCTWaiter.wait(for: [hiddenAgain], timeout: 12), .completed)

        XCTAssertEqual(try String(contentsOf: visible, encoding: .utf8), "visible bytes\n")
        XCTAssertEqual(try? Data(contentsOf: config), originalConfig,
                       "Temporary excluded-file visibility must not alter saved settings")
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Git Manager"].click()
        app.menuBarItems["File"].click()
        let showWhileGitActive = app.menuItems["Show Excluded Files"]
        XCTAssertTrue(showWhileGitActive.isEnabled,
                      "The current project's Files visibility must not depend on panel focus")
        showWhileGitActive.click()
        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Hide Excluded Files"].waitForExistence(timeout: 8))
        app.menuItems["Hide Excluded Files"].click()
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let backInFiles = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: excluded
        )
        XCTAssertEqual(XCTWaiter.wait(for: [backInFiles], timeout: 12), .completed)

        WorkspaceUITestSupport.fileRow(visible, in: window).doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(visible, in: window)
            .waitForExistence(timeout: 12))
        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Show Excluded Files"].isEnabled,
                      "An active Editor must not disable the project's Files visibility")
        app.menuItems["Show Excluded Files"].click()
        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Hide Excluded Files"].waitForExistence(timeout: 8))
        app.menuItems["Hide Excluded Files"].click()
    }

    func testSingleClickAndSpaceReuseOneFileBrowsingTabWithoutTakingFilesFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("01 first.txt", text: "first file contents\n")
        let second = try fixture.file("02 second.txt", text: "second file contents\n")
        let third = try fixture.file("03 third.txt", text: "third file contents\n")
        let extra = try fixture.file("04 fourth.txt", text: "fourth file contents\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        let thirdRow = WorkspaceUITestSupport.fileRow(third, in: window)
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        let secondTab = WorkspaceUITestSupport.fileTab(second, in: window)
        let thirdTab = WorkspaceUITestSupport.fileTab(third, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 12))
        firstRow.click()
        XCTAssertTrue(firstTab.waitForExistence(timeout: 10))
        secondRow.click()
        XCTAssertTrue(secondTab.waitForExistence(timeout: 10))
        XCTAssertFalse(firstTab.exists, "A second file browse replaces the clean temporary tab")
        let visibleSource = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.firstMatch.value as? String == "second file contents\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visibleSource], timeout: 10), .completed)

        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertFalse(thirdTab.exists, "Moving the cursor in Files is not an open action")
        XCTAssertTrue(secondTab.exists)
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(thirdTab.waitForExistence(timeout: 10))
        XCTAssertFalse(secondTab.exists, "Space previews through the same slot")
        XCTAssertTrue(thirdRow.isSelected, "Files retains its real selection and keyboard input")
        app.typeKey(.return, modifierFlags: [])
        firstRow.click()
        XCTAssertTrue(firstTab.waitForExistence(timeout: 10))
        XCTAssertTrue(thirdTab.exists, "Return promotes the browsed document instead of duplicating it")
        thirdTab.click()
        let switchedBack = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.firstMatch.value as? String == "third file contents\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [switchedBack], timeout: 10), .completed)
        XCTAssertTrue(firstTab.exists, "Selecting a permanent tab must not close the preview")
        firstRow.doubleClick()
        let matchingFirst = window.buttons.matching(identifier: "bailey.tab.file")
            .matching(NSPredicate(format: "value == %@", first.standardizedFileURL.path))
        XCTAssertEqual(matchingFirst.count, 1, "A permanent open must reuse the exact existing preview")
        secondRow.click()
        XCTAssertTrue(secondTab.waitForExistence(timeout: 10))
        XCTAssertTrue(firstTab.exists, "Double-clicking a file keeps it")
        secondTab.doubleClick()
        let extraRow = WorkspaceUITestSupport.fileRow(extra, in: window)
        XCTAssertTrue(extraRow.waitForExistence(timeout: 10))
        extraRow.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(extra, in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(secondTab.exists, "Double-clicking the temporary tab itself keeps it")
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first file contents\n")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second file contents\n")
    }

    func testRealSettingsExcludeAndFileTabRevealHiddenRow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let hidden = try fixture.file("workspace/node_modules/qxexclude-hidden.swift", text: "real hidden editor bytes\n")
        let sibling = try fixture.file("workspace/node_modules/qxexclude-other.swift", text: "excluded sibling\n")
        let visible = try fixture.file("workspace/qxexclude-visible.swift", text: "visible\n")
        let metadata = try fixture.file("workspace/.DS_Store", text: "default metadata exclusion\n")
        let workspace = fixture.root.appendingPathComponent("workspace", isDirectory: true)
        let config = fixture.root.appendingPathComponent(".config/bailey-dev/config.toml")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: workspace
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "node_modules")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 20))
        folder.click()
        let hiddenRow = WorkspaceUITestSupport.fileRow(hidden, in: window)
        XCTAssertTrue(hiddenRow.waitForExistence(timeout: 15))
        let siblingRow = WorkspaceUITestSupport.fileRow(sibling, in: window)
        XCTAssertTrue(siblingRow.exists)
        XCTAssertFalse(WorkspaceUITestSupport.fileRow(metadata, in: window).exists)
        hiddenRow.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(hidden, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))

        app.typeKey(",", modifierFlags: .command)
        let settingsWindow = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(settingsWindow.waitForExistence(timeout: 12))
        let fileManagerPage = settingsWindow.staticTexts.matching(
            NSPredicate(format: "value == %@", "File Manager")
        ).firstMatch
        XCTAssertTrue(fileManagerPage.waitForExistence(timeout: 12))
        fileManagerPage.click()
        let excluded = settingsWindow.textViews["Excluded file patterns"].firstMatch
        XCTAssertTrue(excluded.waitForExistence(timeout: 12),
                      "The native File Manager Settings page must expose a real pattern editor")
        XCTAssertEqual((excluded.value as? String)?.split(separator: "\n").map(String.init),
                       ["**/.git", "**/.svn", "**/.hg", "**/.jj", "**/.DS_Store", "**/Thumbs.db"])
        excluded.click()
        excluded.typeKey("a", modifierFlags: .command)
        excluded.typeText("**/.git\n**/node_modules")
        XCTAssertFalse(settingsWindow.buttons["Apply"].exists)
        let generalPage = settingsWindow.outlines.staticTexts["General"].firstMatch
        generalPage.click()
        let persisted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                (try? String(contentsOf: config, encoding: .utf8))?
                    .contains("**/node_modules") == true
            }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [persisted], timeout: 10), .completed,
                       "Applying the native Exclude editor must write real isolated TOML")

        fileManagerPage.click()
        XCTAssertTrue(excluded.waitForExistence(timeout: 5))
        excluded.click()
        excluded.typeKey("a", modifierFlags: .command)
        excluded.typeText("../invalid")
        generalPage.click()
        fileManagerPage.click()
        let ruleError = settingsWindow.descendants(matching: .any).matching(identifier: "bailey.settings.rulesError").firstMatch
        XCTAssertTrue(ruleError.waitForExistence(timeout: 5))
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("**/node_modules"),
                      "Invalid patterns must preserve the last valid saved configuration")

        app.typeKey("w", modifierFlags: .command)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        XCTAssertTrue(siblingRow.waitForNonExistence(timeout: 12),
                      "Applying Exclude must hide an unopened sibling")
        XCTAssertTrue(hiddenRow.waitForExistence(timeout: 12),
                      "An excluded document that is still displayed must retain its own Files row")
        XCTAssertTrue(folder.exists)
        let savedExclusions = try Data(contentsOf: config)

        func checkQuickOpen(hiddenIsSearchable: Bool) {
            app.typeKey("p", modifierFlags: .command)
            let search = app.textFields["bailey.commandPalette.search"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.typeText("qxexclude")
            func result(_ file: URL) -> XCUIElement {
                app.buttons.matching(identifier: "bailey.commandPalette.result")
                    .matching(NSPredicate(format: "value == %@", "file-" + file.path)).firstMatch
            }
            XCTAssertTrue(result(visible).waitForExistence(timeout: 15),
                          "A visible sibling proves Quick Open has finished indexing this query")
            if hiddenIsSearchable {
                XCTAssertTrue(result(hidden).waitForExistence(timeout: 10))
            } else {
                XCTAssertFalse(result(hidden).exists, "Quick Open must use the same saved exclude rules")
            }
            app.typeKey(.escape, modifierFlags: [])
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(search.waitForNonExistence(timeout: 5))
        }
        checkQuickOpen(hiddenIsSearchable: false)

        WorkspaceUITestSupport.fileRow(visible, in: window).doubleClick()
        let visibleContents = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.firstMatch.value as? String == "visible\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [visibleContents], timeout: 10), .completed)
        let visibleTab = WorkspaceUITestSupport.fileTab(visible, in: window)
        XCTAssertTrue(visibleTab.exists)
        XCTAssertTrue(folder.waitForNonExistence(timeout: 10),
                      "A background tab must no longer affect Files")
        XCTAssertTrue(tab.exists, "Switching away must not close the original editor")
        app.typeKey("p", modifierFlags: .command)
        let exactSearch = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(exactSearch.waitForExistence(timeout: 10))
        exactSearch.typeText("node_modules/qxexclude-hidden.swift")
        let exactResult = app.buttons.matching(identifier: "bailey.commandPalette.result")
            .matching(NSPredicate(format: "value == %@", "file-" + hidden.path)).firstMatch
        XCTAssertTrue(exactResult.waitForExistence(timeout: 15),
                      "Like VS Code, an exact project-relative path must open an excluded file")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(exactSearch.waitForNonExistence(timeout: 8))
        let exactContents = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.firstMatch.value as? String == "real hidden editor bytes\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [exactContents], timeout: 10), .completed)
        XCTAssertTrue(hiddenRow.waitForExistence(timeout: 12),
                      "Opening the exact excluded path must reveal the displayed file, not its siblings")
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"),
                                                  object: hiddenRow)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 8), .completed)
        XCTAssertTrue(folder.exists)
        XCTAssertFalse(siblingRow.exists)
        app.typeKey("f", modifierFlags: .command)
        let find = window.textFields["bailey.find.query"]
        XCTAssertTrue(find.waitForExistence(timeout: 8), "Files auto-reveal must leave the editor keyboard active")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(find.waitForNonExistence(timeout: 5))
        checkQuickOpen(hiddenIsSearchable: false)
        visibleTab.click()
        XCTAssertTrue(folder.waitForNonExistence(timeout: 10))
        XCTAssertTrue(tab.exists)

        tab.rightClick()
        let reveal = app.menuItems["Reveal in File Manager"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 8))
        XCTAssertTrue(app.menuItems["Reveal in Finder"].exists,
                      "The same local file must retain its native Finder action")
        reveal.click()
        XCTAssertTrue(hiddenRow.waitForExistence(timeout: 15),
                      "Reveal must expand the excluded ancestor and scroll to the real row")
        XCTAssertTrue(hiddenRow.isSelected, "Reveal must select the actual hidden file row")
        XCTAssertTrue(visibleTab.isSelected, "Explicit reveal must not switch the displayed editor")
        XCTAssertFalse(siblingRow.exists, "Explicit reveal must not reveal unrelated files")
        XCTAssertEqual(try String(contentsOf: hidden, encoding: .utf8),
                       "real hidden editor bytes\n")
        checkQuickOpen(hiddenIsSearchable: false)

        app.menuBarItems["File"].click()
        app.menuItems["Show Excluded Files"].click()
        XCTAssertTrue(siblingRow.waitForExistence(timeout: 10))
        app.menuBarItems["File"].click()
        app.menuItems["Hide Excluded Files"].click()
        let hiddenAgain = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: folder
        )
        XCTAssertEqual(XCTWaiter.wait(for: [hiddenAgain], timeout: 10), .completed,
                       "Turning off temporary visibility must restore saved Exclude rules")
        XCTAssertEqual(try Data(contentsOf: config), savedExclusions,
                       "Temporary visibility must not write configuration")

        app.typeKey(",", modifierFlags: .command)
        let restoredSettings = WorkspaceUITestSupport.settingsWindow(in: app)
        let restoredFileManager = restoredSettings.staticTexts.matching(
            NSPredicate(format: "value == %@", "File Manager")
        ).firstMatch
        XCTAssertTrue(restoredFileManager.waitForExistence(timeout: 10))
        restoredFileManager.click()
        restoredSettings.buttons["Restore Default Exclusions"].click()
        let restored = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                guard let text = try? String(contentsOf: config, encoding: .utf8) else { return false }
                return !WorkspaceUITestSupport.hasConfigAssignment("files.exclude", in: text)
            }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 12), .completed,
                       "Restoring defaults must omit an explicit replacement list")
        app.typeKey("w", modifierFlags: .command)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        XCTAssertTrue(folder.waitForExistence(timeout: 12))
        XCTAssertFalse(WorkspaceUITestSupport.fileRow(metadata, in: window).exists)
        checkQuickOpen(hiddenIsSearchable: true)
        XCTAssertEqual(try String(contentsOf: hidden, encoding: .utf8),
                       "real hidden editor bytes\n")
    }

    func testExcludedFilesFollowTheDisplayedDocumentInEachSplit() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("workspace/generated/first.swift", text: "let first = 1\n")
        let second = try fixture.file("workspace/generated/second.swift", text: "let second = 2\n")
        let sibling = try fixture.file("workspace/generated/unopened.swift", text: "let unopened = 3\n")
        let kept = try fixture.file("workspace/first-ordinary.swift", text: "let ordinary = 4\n")
        let next = try fixture.file("workspace/ordinary-browse.swift", text: "let browse = 5\n")
        let workspace = fixture.root.appendingPathComponent("workspace", isDirectory: true)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: workspace
        )
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        files.click()
        let keptRow = WorkspaceUITestSupport.fileRow(kept, in: window)
        let nextRow = WorkspaceUITestSupport.fileRow(next, in: window)
        let generated = window.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "generated")).firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(keptRow.waitForExistence(timeout: 15))
        keptRow.doubleClick()
        XCTAssertTrue(generated.waitForExistence(timeout: 10))
        generated.click()
        XCTAssertTrue(firstRow.waitForExistence(timeout: 10))
        firstRow.doubleClick()
        secondRow.click()
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        let secondTab = WorkspaceUITestSupport.fileTab(second, in: window)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 10))
        XCTAssertTrue(secondTab.waitForExistence(timeout: 10))

        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        // XCTest and Quartz both put screen coordinates' origin at the top left.
        let screen = CGDisplayBounds(CGMainDisplayID())
        let safeScreen = screen.insetBy(dx: 16, dy: 48)
        let beforeDrag = window.frame
        if !safeScreen.contains(beforeDrag) {
            let paneBoundaries = [beforeDrag.minX]
                + dividers.allElementsBoundByIndex.map(\.frame.midX).sorted() + [beforeDrag.maxX]
            let titleY = beforeDrag.minY + 19
            let tabs = [files, WorkspaceUITestSupport.element("bailey.dock.git", in: app), firstTab, secondTab]
            var blanks: [(start: CGFloat, length: CGFloat)] = []
            for (left, right) in zip(paneBoundaries, paneBoundaries.dropFirst()) {
                let safeLeft = max(left + 2, safeScreen.minX)
                let safeRight = min(right - 2, safeScreen.maxX)
                guard safeLeft < safeRight, (safeScreen.minY...safeScreen.maxY).contains(titleY) else { continue }
                window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: (safeLeft + safeRight) / 2 - beforeDrag.minX, dy: 19)).hover()
                guard let add = WorkspaceUITestSupport.dockNewTabButton(in: window, within: left..<right) else { continue }
                let tabEnd = tabs.filter { $0.exists && (left..<right).contains($0.frame.midX) }
                    .map(\.frame.maxX).max() ?? left
                let start = max(tabEnd, safeLeft)
                let end = min(add.frame.minX, safeRight)
                if end > start { blanks.append((start, end - start)) }
            }
            let blank = try XCTUnwrap(blanks.max { $0.length < $1.length })
            XCTAssertGreaterThan(blank.length, 8)
            let titleBar = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: blank.start + blank.length / 2 - beforeDrag.minX, dy: 19
            ))
            let offset = CGVector(dx: safeScreen.midX - beforeDrag.midX, dy: safeScreen.midY - beforeDrag.midY)
            XCTAssertTrue(safeScreen.contains(titleBar.screenPoint))
            titleBar.click(forDuration: 0.3, thenDragTo: titleBar.withOffset(offset))
            let onDisplay = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                safeScreen.contains(window.frame)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [onDisplay], timeout: 8), .completed,
                           "Fit the isolated window immediately before the drop: \(window.frame) in \(safeScreen)")
        }
        let bottom = window.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91))
        XCTAssertTrue(safeScreen.contains(window.frame), "The complete isolated window must be visible for this drag")
        XCTAssertTrue(safeScreen.contains(bottom.screenPoint), "The split target must be on the display")
        secondTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.3, thenDragTo: bottom)
        let split = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            dividers.count == 3 && secondTab.frame.minY > firstTab.frame.minY + 100
        }, object: nil)
        let splitResult = XCTWaiter.wait(for: [split], timeout: 10)
        XCTAssertEqual(splitResult, .completed,
                       "Real split geometry: window \(window.frame), dividers \(dividers.count), first \(firstTab.frame), second \(secondTab.frame)")
        firstTab.click()
        func expectBothDisplayedDocuments() {
            let visibleDocuments = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let text = window.textViews.allElementsBoundByIndex.filter(\.isHittable)
                guard let first = text.first(where: { ($0.value as? String) == "let first = 1\n" }),
                      let second = text.first(where: { ($0.value as? String) == "let second = 2\n" }) else {
                    return false
                }
                return !first.frame.intersects(second.frame)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visibleDocuments], timeout: 12), .completed)
        }
        expectBothDisplayedDocuments()
        let siblingRow = WorkspaceUITestSupport.fileRow(sibling, in: window)
        XCTAssertTrue(siblingRow.exists)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsWindow(in: app)
        let fileManager = settings.staticTexts.matching(NSPredicate(format: "value == %@", "File Manager")).firstMatch
        XCTAssertTrue(fileManager.waitForExistence(timeout: 12))
        fileManager.click()
        let patterns = settings.textViews["Excluded file patterns"].firstMatch
        XCTAssertTrue(patterns.waitForExistence(timeout: 12))
        patterns.click()
        patterns.typeKey("a", modifierFlags: .command)
        patterns.typeText("generated")
        XCTAssertFalse(settings.buttons["Apply"].exists)
        settings.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 8))
        XCTAssertTrue(siblingRow.waitForNonExistence(timeout: 12))
        XCTAssertTrue(firstRow.exists && secondRow.exists,
                      "Changing settings must preserve both displayed split documents, not their sibling")

        firstTab.click()
        files.click()
        nextRow.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(next, in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(firstRow.waitForNonExistence(timeout: 8),
                      "Browsing in a pane without activating it must remove its old visibility exception")
        XCTAssertTrue(secondRow.exists && firstTab.exists)
        XCTAssertTrue(files.isSelected, "The preview must not steal the Files pane's keyboard")
        firstTab.click()
        XCTAssertTrue(firstRow.waitForExistence(timeout: 8))
        XCTAssertTrue(secondRow.exists)

        try WorkspaceUITestSupport.visibleDockTabPoint(files, id: "bailey.dock.files", in: window).rightClick()
        let filesMenu = window.menus["bailey.dock.context.files"]
        let verticalTargets = filesMenu.menuItems["Embed Vertically"]
        XCTAssertTrue(verticalTargets.waitForExistence(timeout: 8))
        verticalTargets.hover()
        let embed = WorkspaceUITestSupport.menuItem(first.lastPathComponent, in: verticalTargets)
        XCTAssertTrue(embed.waitForExistence(timeout: 8))
        embed.click()
        let memberPrefix = "bailey.dock.composition.member."
        let firstMember = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@",
                                                                memberPrefix, first.lastPathComponent)).firstMatch
        XCTAssertTrue(firstMember.waitForExistence(timeout: 10))
        XCTAssertEqual(firstMember.value as? String, "Expanded")

        app.typeKey("t", modifierFlags: .command)
        let terminalTab = WorkspaceUITestSupport.element("bailey.tab.terminal", in: app)
        XCTAssertTrue(terminalTab.waitForExistence(timeout: 10))
        try WorkspaceUITestSupport.visibleDockTabPoint(terminalTab, id: "bailey.tab.terminal", in: window).rightClick()
        let add = WorkspaceUITestSupport.menuItem("Add to " + first.lastPathComponent + " · Files", in: window)
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.click()
        XCTAssertTrue(terminalTab.waitForNonExistence(timeout: 10))
        let terminalMember = window.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier != %@ AND label != %@",
            memberPrefix, memberPrefix + "files", first.lastPathComponent
        )).firstMatch
        XCTAssertTrue(terminalMember.waitForExistence(timeout: 10))
        XCTAssertEqual(terminalMember.value as? String, "Expanded")
        XCTAssertTrue(terminalMember.isHittable)
        expectBothDisplayedDocuments()
        let body = CGPoint(x: terminalMember.frame.midX, y: terminalMember.frame.maxY + 25)
        XCTAssertTrue(safeScreen.contains(body) && window.frame.contains(body))
        window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: body.x - window.frame.minX, dy: body.y - window.frame.minY)).click()
        let marker = fixture.root.appendingPathComponent("dock-exclusion-terminal.txt")
        try WorkspaceUITestSupport.selectASCIIInputSource()
        app.typeText("echo reached > '\(marker.path)'")
        app.typeKey(.return, modifierFlags: [])
        let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: marker, encoding: .utf8)) == "reached\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 10), .completed,
                       "Keystrokes reached the real terminal while both source panes were visible")
        XCTAssertTrue(firstRow.waitForExistence(timeout: 8) && secondRow.exists)
        XCTAssertFalse(siblingRow.exists)

        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText("first")
        func result(_ file: URL) -> XCUIElement {
            app.buttons.matching(identifier: "bailey.commandPalette.result")
                .matching(NSPredicate(format: "value == %@", "file-" + file.path)).firstMatch
        }
        XCTAssertTrue(result(kept).waitForExistence(timeout: 15), "Quick Open completed the same query")
        XCTAssertFalse(result(first).exists, "Files visibility exceptions must not change Quick Open")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonExistence(timeout: 5))

        firstMember.click()
        XCTAssertTrue(firstRow.waitForNonExistence(timeout: 8))
        XCTAssertEqual(firstMember.value as? String, "Collapsed")
        XCTAssertTrue(secondRow.exists && !siblingRow.exists)
        firstMember.click()
        XCTAssertTrue(firstRow.waitForExistence(timeout: 8) && secondRow.exists)
        XCTAssertEqual(firstMember.value as? String, "Expanded")
        XCTAssertEqual(try Data(contentsOf: kept), Data("let ordinary = 4\n".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("let first = 1\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("let second = 2\n".utf8))
        XCTAssertEqual(try Data(contentsOf: sibling), Data("let unopened = 3\n".utf8))
    }

    func testRealSSHPanelAndEditorRepaintAcrossPaletteChanges() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_THEME_TEST_SSH_HOST"],
              let remoteRoot = ProcessInfo.processInfo.environment["BAILEY_THEME_TEST_SSH_ROOT"] else {
            throw XCTSkip("Real SSH theme test requires an explicitly authorized test host and fixture")
        }
        XCTAssertFalse(host.isEmpty || host.hasPrefix("-"))
        XCTAssertFalse(host.contains(where: { $0.isWhitespace || $0.isNewline }))
        XCTAssertTrue(remoteRoot.hasPrefix("/tmp/bailey-theme-ui-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteRoot),
                       "Real SSH fixture must not be mistaken for a local file")

        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.includeAuthorizedSSHHost(host)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            clipboardIsReadOnly: true
        )
        addSSHFolder(remoteRoot, host: host, in: app)
        let main = app.windows.matching(identifier: "main-AppWindow-1").firstMatch

        let remoteProject = main.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "value BEGINSWITH %@", host + ":")).firstMatch
        XCTAssertTrue(remoteProject.waitForExistence(timeout: 20),
                      "Real isolated SSH project must be added through its window picker")
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 20))
        files.click()
        let file = URL(fileURLWithPath: remoteRoot + "/remote-theme.swift")
        let row = WorkspaceUITestSupport.fileRow(file, in: main)
        XCTAssertTrue(row.waitForExistence(timeout: 35),
                      "SSH Files must actually receive the remote directory listing")
        row.doubleClick()
        let remoteFile = WorkspaceUITestSupport.fileTab(file, in: main)
        XCTAssertTrue(remoteFile.waitForExistence(timeout: 25))
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (main.textViews.firstMatch.value as? String)?.contains("let remoteColor = true") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 30), .completed,
                       "Real SSH editor must display bytes fetched from the remote host")

        func capture(_ name: String) throws -> (projects: NSColor, editor: NSColor, files: NSColor) {
            let screenshot = main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(screenshot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / main.frame.width
            func color(_ x: CGFloat) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(x * scale), y: Int(250 * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (color(50), color(350), color(780))
        }
        func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }

        let light = try capture("Real SSH Files and editor, Ayu Light")
        XCTAssertLessThan(difference(light.projects, light.editor), 0.035)
        XCTAssertLessThan(difference(light.files, light.editor), 0.035)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsWindow(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let darkTab = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(darkTab.waitForExistence(timeout: 12))
        darkTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let dark = try capture("Real SSH Files and editor, Adwaita Dark")
        XCTAssertGreaterThan(difference(light.editor, dark.editor), 0.5)
        XCTAssertLessThan(difference(dark.projects, dark.editor), 0.035)
        XCTAssertLessThan(difference(dark.files, dark.editor), 0.035)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let picker = settings.popUpButtons.element(boundBy: 1)
        XCTAssertTrue(picker.waitForExistence(timeout: 12))
        picker.click()
        let ayu = picker.menuItems["Ayu"]
        XCTAssertTrue(ayu.waitForExistence(timeout: 12))
        ayu.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let darkVariant = try capture("Real SSH Files and editor, Ayu dark palette")
        XCTAssertGreaterThan(difference(dark.editor, darkVariant.editor), 0.03)
        XCTAssertLessThan(difference(darkVariant.projects, darkVariant.editor), 0.035)
        XCTAssertLessThan(difference(darkVariant.files, darkVariant.editor), 0.035)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let lightTab = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(lightTab.waitForExistence(timeout: 12))
        lightTab.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restored = try capture("Real SSH Files and editor, restored Ayu Light")
        XCTAssertLessThan(difference(light.projects, restored.projects), 0.025)
        XCTAssertLessThan(difference(light.editor, restored.editor), 0.025)
        XCTAssertLessThan(difference(light.files, restored.files), 0.025)
        XCTAssertTrue(remoteProject.exists && remoteFile.exists && row.exists)
        XCTAssertEqual(main.textViews.firstMatch.value as? String, "let remoteColor = true\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteRoot))
    }

    func testAuthorizedWindowsSSHExternalFilesRefreshInRealApp() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty, !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw XCTSkip("Requires an explicitly authorized isolated Windows SSH host")
        }
        let remoteRoot = try runSSH(
            host: host, command: "mktemp -d /tmp/bailey-p2-ui-XXXXXX"
        ).trimmingCharacters(in: .newlines)
        guard let match = remoteRoot.range(
            of: #"^/tmp/bailey-p2-ui-[A-Za-z0-9]{6}$"#, options: .regularExpression
        ), match.lowerBound == remoteRoot.startIndex, match.upperBound == remoteRoot.endIndex else {
            throw NSError(domain: "BaileyP2UI", code: 1)
        }
        addTeardownBlock { @MainActor in
            XCTAssertEqual(try self.runSSH(host: host,
                command: "rm -r -- '\(remoteRoot)' && test ! -e '\(remoteRoot)' && printf cleaned"),
                "cleaned", "Only this SSH GUI test directory may be deleted")
        }
        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.includeAuthorizedSSHHost(host)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        addSSHFolder(remoteRoot, host: host, in: app)

        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 25))
        files.click()
        let created = remoteRoot + "/external-中文.txt"
        let renamed = remoteRoot + "/renamed-中文.txt"
        XCTAssertEqual(try runSSH(host: host,
            command: "printf 'REMOTE_P2_CONTENT\\n' > '\(created)' && printf made"), "made")
        let createdRow = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: created), in: window)
        XCTAssertTrue(createdRow.waitForExistence(timeout: 25),
                      "Remote independent CLI create must appear without UI Refresh")
        XCTAssertEqual(try runSSH(host: host,
            command: "mv -- '\(created)' '\(renamed)' && printf moved"), "moved")
        let renamedRow = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: renamed), in: window)
        XCTAssertTrue(renamedRow.waitForExistence(timeout: 25))
        XCTAssertTrue(createdRow.waitForNonExistence(timeout: 15))
        XCTAssertEqual(try runSSH(host: host,
            command: "rm -- '\(renamed)' && printf removed"), "removed")
        XCTAssertTrue(renamedRow.waitForNonExistence(timeout: 20))

        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(git.waitForExistence(timeout: 15))
        git.click()
        let hidden = remoteRoot + "/while-hidden.txt"
        XCTAssertEqual(try runSSH(host: host,
            command: "printf 'HIDDEN_REMOTE_BYTES\\n' > '\(hidden)' && printf made"), "made")
        files.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: hidden), in: window
        ).waitForExistence(timeout: 25), "Reopening Files must reconcile missed remote changes")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(hidden)'"),
                       "HIDDEN_REMOTE_BYTES\n")
    }

    func testAuthorizedWindowsSSHRejectsRealFinderDropWithoutAffectingLocalCopy() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty, !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline })
        else { throw XCTSkip("Requires an explicitly authorized Windows SSH host") }

        let remoteRoot = try runSSH(
            host: host, command: "mktemp -d /tmp/bailey-p2-ui-XXXXXX"
        ).trimmingCharacters(in: .newlines)
        guard let match = remoteRoot.range(
            of: #"^/tmp/bailey-p2-ui-[A-Za-z0-9]{6}$"#, options: .regularExpression
        ), match.lowerBound == remoteRoot.startIndex, match.upperBound == remoteRoot.endIndex
        else { throw NSError(domain: "BaileyP2UI", code: 3) }
        addTeardownBlock { @MainActor in
            XCTAssertEqual(try self.runSSH(host: host,
                command: "rm -r -- '\(remoteRoot)' && test ! -e '\(remoteRoot)' && printf cleaned"),
                "cleaned", "Only the isolated remote test directory may be deleted")
        }
        XCTAssertEqual(try runSSH(host: host, command:
            "mkdir -p -- '\(remoteRoot)/drop-zone' && "
            + "printf 'REMOTE_UNCHANGED\n' > '\(remoteRoot)/drop-zone/protected.txt' && printf ready"),
            "ready")

        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.includeAuthorizedSSHHost(host)
        let source = try fixture.file(
            "finder-source/local-only.txt", text: "MAC_FINDER_SOURCE_UNIQUE_BYTES\n"
        )
        let localAnchor = try fixture.file(
            "local-workspace/drop-zone/existing.txt", text: "LOCAL_DESTINATION_ANCHOR\n"
        )
        let localWorkspace = fixture.root.appendingPathComponent("local-workspace")
        let copied = localWorkspace.appendingPathComponent("drop-zone/local-only.txt")
        let sourceBytes = try Data(contentsOf: source)

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: localWorkspace, clipboardIsReadOnly: true
        )
        addSSHFolder(remoteRoot, host: host, in: app)
        let remoteWindow = app.windows.firstMatch

        let remoteProject = remoteWindow.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "value BEGINSWITH %@", host + ":")).firstMatch
        XCTAssertTrue(remoteProject.waitForExistence(timeout: 20))
        remoteProject.click()
        XCTAssertTrue(remoteProject.isSelected, "The Finder rejection must target Windows SSH")
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 25))
        files.click()
        let remoteFolder = remoteWindow.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label CONTAINS %@", "drop-zone"))
            .firstMatch
        XCTAssertTrue(remoteFolder.waitForExistence(timeout: 25))
        if remoteFolder.value as? String == "Collapsed" { remoteFolder.click() }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Expanded"), object: remoteFolder
        )], timeout: 12), .completed, "The Windows SSH folder must actually expand")
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: remoteRoot + "/drop-zone/protected.txt"), in: remoteWindow
        ).waitForExistence(timeout: 25), "The drag target must belong to Windows SSH")
        let finder = WorkspaceUITestSupport.finderDragSource(for: source)
        defer { WorkspaceUITestSupport.closeFinderDragWindow(finder.window) }
        let remotePoint = remoteFolder.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
        )
        guard WorkspaceUITestSupport.positionFinderDragWindow(finder.window, awayFrom: remotePoint)
        else { return }
        finder.source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.4, thenDragTo: remotePoint)

        XCTAssertEqual(try runSSH(host: host, command:
            "test ! -e '\(remoteRoot)/drop-zone/local-only.txt' && "
            + "cat '\(remoteRoot)/drop-zone/protected.txt'"),
            "REMOTE_UNCHANGED\n", "Finder must not upload a Mac file into Windows Files")
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        // The same genuine Finder fileURL must be accepted by local Files;
        // otherwise a missed drag could falsely make the SSH rejection pass.
        // The local fixture is preloaded; switching projects avoids changing
        // an unsnapshotable Universal Clipboard through the native picker.
        app.activate()
        app.typeKey("1", modifierFlags: [.command, .option])
        let localFiles = remoteWindow.descendants(matching: .any)
            .matching(identifier: "bailey.dock.files").firstMatch
        XCTAssertTrue(localFiles.waitForExistence(timeout: 15))
        localFiles.click()
        let localFolder = remoteWindow.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label CONTAINS %@", "drop-zone"))
            .firstMatch
        XCTAssertTrue(localFolder.waitForExistence(timeout: 20))
        if localFolder.value as? String == "Collapsed" { localFolder.click() }
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(localAnchor, in: remoteWindow)
            .waitForExistence(timeout: 20), "The positive control must use the Mac project")
        let localPoint = localFolder.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
        )
        guard WorkspaceUITestSupport.positionFinderDragWindow(finder.window, awayFrom: localPoint)
        else { return }
        finder.source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.4, thenDragTo: localPoint)

        let arrived = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: copied.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [arrived], timeout: 20), .completed,
                       "The same Finder drag must actually copy into local Files")
        XCTAssertEqual(try Data(contentsOf: copied), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)
        XCTAssertEqual(try String(contentsOf: localAnchor, encoding: .utf8),
                       "LOCAL_DESTINATION_ANCHOR\n")
        XCTAssertEqual(try runSSH(host: host, command:
            "test ! -e '\(remoteRoot)/drop-zone/local-only.txt' && "
            + "cat '\(remoteRoot)/drop-zone/protected.txt'"), "REMOTE_UNCHANGED\n")
    }

    func testAuthorizedWindowsSSHCommandPaletteOpensRealRemoteFiles() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty else {
            throw XCTSkip("Set BAILEY_P4_TEST_SSH_HOST for the isolated Windows SSH E2E")
        }
        let remoteRoot = try runSSH(
            host: host, command: "mktemp -d /tmp/bailey-p3-ui-XXXXXX"
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = remoteRoot.range(
            of: #"^/tmp/bailey-p3-ui-[A-Za-z0-9]{6}$"#, options: .regularExpression
        ), match.lowerBound == remoteRoot.startIndex, match.upperBound == remoteRoot.endIndex else {
            throw NSError(domain: "BaileyP3E2E", code: 1)
        }
        addTeardownBlock { @MainActor in
            XCTAssertEqual(try self.runSSH(host: host,
                command: "rm -r -- '\(remoteRoot)' && test ! -e '\(remoteRoot)' && printf cleaned"),
                "cleaned", "Only the dedicated remote test directory may be deleted")
        }

        let gitRoot = remoteRoot + "/git"
        let plainRoot = remoteRoot + "/plain"
        let gitFile = gitRoot + "/p3-git-中文.swift"
        let plainFile = plainRoot + "/p3-plain-中文.swift"
        _ = try runSSH(host: host, command:
            "mkdir -p -- '\(gitRoot)' '\(plainRoot)' && "
            + "git -C '\(gitRoot)' init -q -b main && "
            + "printf 'WINDOWS_GIT_UNIQUE_BYTES\\n' > '\(gitFile)' && "
            + "printf 'WINDOWS_UNTRACKED\\n' > '\(gitRoot)/p3-new.swift' && "
            + "printf '*.log\\n' > '\(gitRoot)/.gitignore' && "
            + "printf 'WINDOWS_IGNORED\\n' > '\(gitRoot)/p3-ignored.log' && "
            + "git -C '\(gitRoot)' add -- 'p3-git-中文.swift' '.gitignore' && "
            + "printf 'WINDOWS_PLAIN_UNIQUE_BYTES\\n' > '\(plainFile)'")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(gitFile)'"),
                       "WINDOWS_GIT_UNIQUE_BYTES\n")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(plainFile)'"),
                       "WINDOWS_PLAIN_UNIQUE_BYTES\n")

        // A same-named local file must remain untouched by remote lookup.
        // UI tests may only write inside their sandboxed temporary fixture.
        let fixture = try WorkspaceUITestFixture(in: self)
        let localTwin = try fixture.file("p3-git-中文.swift", text: "MAC_WRONG_MACHINE_BYTES\n")
        try fixture.includeAuthorizedSSHHost(host)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            clipboardIsReadOnly: true
        )
        func quickOpen(_ name: String, at path: String, content: String) {
            app.typeKey("p", modifierFlags: .command)
            let search = app.textFields["bailey.commandPalette.search"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.typeText(name)
            let result = app.buttons.matching(identifier: "bailey.commandPalette.result")
                .matching(NSPredicate(format: "value == %@", "file-" + path)).firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 30),
                          "The real Windows SSH index must produce the exact target file")
            search.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
            let tab = WorkspaceUITestSupport.fileTab(
                URL(fileURLWithPath: path), in: app.windows.firstMatch
            )
            XCTAssertTrue(tab.waitForExistence(timeout: 25),
                          "Return must open the remote FileTab with its exact path")
            let editor = app.textViews.firstMatch
            let loaded = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", content), object: editor
            )
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 20), .completed,
                           "The opened editor must contain real Windows bytes")
        }

        addSSHFolder(gitRoot, host: host, in: app)
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 25))
        files.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: gitFile), in: app.windows.firstMatch
        ).waitForExistence(timeout: 25))
        quickOpen("p3-git", at: gitFile, content: "WINDOWS_GIT_UNIQUE_BYTES\n")
        XCTAssertEqual(try String(contentsOf: localTwin, encoding: .utf8),
                       "MAC_WRONG_MACHINE_BYTES\n")
        let gitTab = WorkspaceUITestSupport.fileTab(
            URL(fileURLWithPath: gitFile), in: app.windows.firstMatch
        )
        gitTab.rightClick()
        let reveal = app.menuItems["Reveal in File Manager"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 10))
        XCTAssertFalse(app.menuItems["Reveal in Finder"].exists,
                       "Remote file tabs may not ask Finder to reveal the same Mac path")
        reveal.click()
        let gitRow = WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: gitFile), in: app.windows.firstMatch
        )
        XCTAssertTrue(gitRow.waitForExistence(timeout: 20))
        let revealedSelection = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == YES"), object: gitRow
        )
        XCTAssertEqual(XCTWaiter.wait(for: [revealedSelection], timeout: 12), .completed,
                       "Remote reveal must select its own machine's row")

        if ProcessInfo.processInfo.environment["BAILEY_P3_EXTERNAL_DISCONNECT"] == "1" {
            // XCTest cannot access another App process's SSH socket (EPERM).
            // The authorized Mac-side test invocation closes only this Dev PID's master.
            let devApplications = NSRunningApplication.runningApplications(
                withBundleIdentifier: "chiimagnus.bailey.dev"
            )
            XCTAssertEqual(devApplications.count, 1)
            let devPID = try XCTUnwrap(devApplications.first?.processIdentifier)
            let ready = fixture.root.appendingPathComponent("p3-disconnect.ready")
            let completed = fixture.root.appendingPathComponent("p3-disconnect.done")
            try "\(devPID)\n".write(to: ready, atomically: true, encoding: .utf8)
            NSLog("P3_DISCONNECT_READY_PATH=%@", ready.path)
            let disconnected = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in
                    FileManager.default.fileExists(atPath: completed.path)
                }, object: nil
            )
            XCTAssertEqual(XCTWaiter.wait(for: [disconnected], timeout: 60), .completed,
                           "The Mac-side controller must close only this test Dev SSH master")
            XCTAssertEqual(try String(contentsOf: completed, encoding: .utf8), "master-closed\n")
            _ = try runSSH(host: host, command:
                "printf 'WINDOWS_AFTER_RECONNECT\\n' > '\(gitRoot)/p3-new.swift'")
            let localOther = try fixture.file(
                "p3-new.swift", text: "MAC_UNTRACKED_DIFFERENT_BYTES\n"
            )
            quickOpen("p3-new", at: gitRoot + "/p3-new.swift",
                      content: "WINDOWS_AFTER_RECONNECT\n")
            XCTAssertTrue(gitTab.exists, "Reconnecting must keep the original Windows file tab")
            gitTab.click()
            let originalEditor = app.textViews.firstMatch
            let originalContent = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", "WINDOWS_GIT_UNIQUE_BYTES\n"),
                object: originalEditor
            )
            XCTAssertEqual(XCTWaiter.wait(for: [originalContent], timeout: 20), .completed)
            XCTAssertEqual(try String(contentsOf: localOther, encoding: .utf8),
                           "MAC_UNTRACKED_DIFFERENT_BYTES\n")
            XCTAssertEqual(try String(contentsOf: localTwin, encoding: .utf8),
                           "MAC_WRONG_MACHINE_BYTES\n")
        }

        addSSHFolder(plainRoot, host: host, in: app)
        files.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: plainFile), in: app.windows.firstMatch
        ).waitForExistence(timeout: 25), "Switching projects must show the new remote root")
        quickOpen("p3-plain", at: plainFile, content: "WINDOWS_PLAIN_UNIQUE_BYTES\n")
        XCTAssertEqual(try String(contentsOf: localTwin, encoding: .utf8),
                       "MAC_WRONG_MACHINE_BYTES\n")
    }

    func testNativeFolderPickerRestoresMultipleClipboardItemsAndTypes() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let folderName = "剪贴板 空格 é 👋"
        let file = try fixture.file(folderName + "/clipboard.txt", text: "correct native picker target\n")
        let folder = fixture.root.appendingPathComponent(folderName, isDirectory: true)
        let pasteboard = NSPasteboard.general
        let original = try WorkspaceUITestSupport.clipboardItems()
        defer {
            pasteboard.clearContents()
            if !original.isEmpty { XCTAssertTrue(pasteboard.writeObjects(original)) }
        }
        let first = NSPasteboardItem()
        XCTAssertTrue(first.setString("original clipboard text", forType: .string))
        XCTAssertTrue(first.setData(Data([0, 255, 10, 127]),
            forType: NSPasteboard.PasteboardType("chiimagnus.bailey.uitest.clipboard-marker")))
        let second = NSPasteboardItem()
        XCTAssertTrue(second.setString("<b>second clipboard item</b>", forType: .html))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([first, second]))
        func contents() throws -> [[NSPasteboard.PasteboardType: Data]] {
            try (pasteboard.pasteboardItems ?? []).map { item in
                try Dictionary(uniqueKeysWithValues: item.types.map { type in
                    (type, try XCTUnwrap(item.data(forType: type)))
                })
            }
        }
        let expected = try contents()
        let app = try WorkspaceUITestSupport.launch(in: self)
        try WorkspaceUITestSupport.addFolder(folder, to: app)
        XCTAssertEqual(try contents(), expected,
                       "Native path entry must restore every clipboard item and byte type")
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15))
        XCTAssertEqual(app.windows.firstMatch.textViews.firstMatch.value as? String,
                       "correct native picker target\n")
        XCTAssertEqual(try Data(contentsOf: file), Data("correct native picker target\n".utf8))
    }

    func testAddFolderAndOpenFileThroughRealFileTree() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("a-first.swift", text: "let first = 1\n")
        let second = try fixture.file("b-second.swift", text: "let second = 2\n")
        let app = try WorkspaceUITestSupport.launch(in: self)
        try WorkspaceUITestSupport.addFolder(fixture.root, to: app)
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 20))
        files.click()

        let firstRow = WorkspaceUITestSupport.fileRow(first, in: app.windows.firstMatch)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: app.windows.firstMatch)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 20))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 20))
        firstRow.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(first, in: app.windows.firstMatch)
        XCTAssertTrue(tab.waitForExistence(timeout: 15),
                      "Double-clicking a file in the real File Manager must open its editor tab")

        files.click()
        secondRow.click()
        let preview = WorkspaceUITestSupport.fileTab(second, in: app.windows.firstMatch)
        XCTAssertTrue(preview.waitForExistence(timeout: 15),
                      "Clicking another file should open a preview tab without dropping the File Manager")
    }

    func testRapidCommandWCloseAllThenFilesCanOpenAnotherFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<6).map { index in
            try fixture.file("rapid-\(index).swift", text: "let rapid = \(index)\n")
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let filesTab = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(filesTab.waitForExistence(timeout: 20))

        for path in files {
            filesTab.click()
            let row = WorkspaceUITestSupport.fileRow(path, in: app.windows.firstMatch)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(path, in: app.windows.firstMatch)
                .waitForExistence(timeout: 15))
        }

        for _ in files { app.typeKey("w", modifierFlags: .command) }
        XCTAssertTrue(files.allSatisfy {
            !WorkspaceUITestSupport.fileTab($0, in: app.windows.firstMatch).exists
        }, "Command-W must close all work tabs before the Files click")

        let currentFilesTab = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(currentFilesTab.waitForExistence(timeout: 15))
        currentFilesTab.click()
        let first = try XCTUnwrap(files.first)
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: app.windows.firstMatch)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 15))
        firstRow.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(first, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15),
            "Files must actually open a new tab after the last work tab is closed")
        XCTAssertEqual(app.windows.firstMatch.textViews.firstMatch.value as? String, "let rapid = 0\n")
    }

    func testFileManagerClipboardCopyCutPasteAndTrashAgainstRealDisk() throws {
        let volume = ProcessInfo.processInfo.environment["BAILEY_P2_TEST_TRASH_VOLUME"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let fixture = try WorkspaceUITestFixture(in: self, baseDirectory: volume)
        let alpha = try fixture.file("alpha.txt", text: "alpha original\n")
        let beta = try fixture.file("beta.txt", text: "beta original\n")
        let placeholder = try fixture.file("target/.keep", text: "")
        let target = placeholder.deletingLastPathComponent()
        let copiedAlpha = target.appendingPathComponent(alpha.lastPathComponent)
        let movedBeta = target.appendingPathComponent(beta.lastPathComponent)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let alphaRow = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let betaRow = WorkspaceUITestSupport.fileRow(beta, in: window)
        let targetRow = app.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "target")).firstMatch
        XCTAssertTrue(alphaRow.waitForExistence(timeout: 20))
        XCTAssertTrue(betaRow.waitForExistence(timeout: 20))
        XCTAssertTrue(targetRow.waitForExistence(timeout: 20))

        alphaRow.click()
        let copyMenu = try fileContextMenu(for: alphaRow, in: app)
        let copy = WorkspaceUITestSupport.menuItem("Copy", in: copyMenu)
        XCTAssertTrue(copy.exists)
        copy.click()
        let privateTransfer = NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")
        XCTAssertNotNil(NSPasteboard.general.data(forType: privateTransfer),
                        "The Copy menu must publish a Bailey Files clipboard record")
        targetRow.click()
        XCTAssertNotNil(NSPasteboard.general.data(forType: privateTransfer),
                        "Selecting a destination must not erase clipboard data")
        app.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(app.sheets.count, 0, "Copy+Paste should not show an error sheet")
        let copied = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: copiedAlpha.path) },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 20), .completed,
                       "Copy+Paste from Files should create bytes in the chosen folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.path), "Copy cannot remove source")
        XCTAssertEqual(try Data(contentsOf: copiedAlpha), Data("alpha original\n".utf8))

        betaRow.click()
        app.typeKey("x", modifierFlags: .command)
        XCTAssertNotNil(NSPasteboard.general.data(forType: privateTransfer),
                        "Command+X must write a Files clipboard record")
        XCTAssertTrue(FileManager.default.fileExists(atPath: beta.path), "Cut must be deferred")
        targetRow.click()
        app.typeKey("v", modifierFlags: .command)
        let moved = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: movedBeta.path) },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 20), .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: beta.path),
                       "Cut+Paste must move rather than create another copy")
        XCTAssertEqual(try Data(contentsOf: movedBeta), Data("beta original\n".utf8))

        let trashMenu = try fileContextMenu(for: alphaRow, in: app)
        let trash = WorkspaceUITestSupport.menuItem("Move to Trash", in: trashMenu)
        XCTAssertTrue(trash.exists)
        trash.click()
        let deleted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !FileManager.default.fileExists(atPath: alpha.path) },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [deleted], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: copiedAlpha), Data("alpha original\n".utf8))
    }

    func testFocusedFilesKeyboardCopyPasteAndEditorCopyIsolation() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = try fixture.file("alpha.txt", text: "editor copy must stay text\n")
        let duplicate = fixture.root.appendingPathComponent("alpha copy.txt")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let sourceRow = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(sourceRow.waitForExistence(timeout: 15))
        sourceRow.click()
        app.typeKey("c", modifierFlags: .command)
        let privateTransfer = NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")
        XCTAssertNotNil(NSPasteboard.general.data(forType: privateTransfer),
                        "Command+C with actual Files focus must copy files, not editor text")

        app.typeKey("v", modifierFlags: .command)
        let created = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: duplicate.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: source), Data("editor copy must stay text\n".utf8))
        XCTAssertEqual(try Data(contentsOf: duplicate), Data("editor copy must stay text\n".utf8))
        app.typeKey("v", modifierFlags: .command)
        let secondCopy = fixture.root.appendingPathComponent("alpha copy 2.txt")
        let repeated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: secondCopy.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [repeated], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: secondCopy), Data("editor copy must stay text\n".utf8))

        sourceRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(source, in: window)
            .waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("c", modifierFlags: .command)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "editor copy must stay text\n",
                       "Editor Command+C must copy selected text")
        XCTAssertNil(NSPasteboard.general.data(forType: privateTransfer),
                     "Editor Command+C must replace the Files clipboard record")
    }

    func testSystemEditMenuCopyPasteFollowsFileManagerFocus() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = try fixture.file("alpha.txt", text: "menu copy bytes\n")
        let duplicate = fixture.root.appendingPathComponent("alpha copy.txt")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let sourceRow = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(sourceRow.waitForExistence(timeout: 15))
        sourceRow.click()

        app.menuBarItems["Edit"].click()
        let copy = app.menuItems["Copy"]
        XCTAssertTrue(copy.isEnabled)
        copy.click()
        let fileClipboard = NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")
        XCTAssertNotNil(NSPasteboard.general.data(forType: fileClipboard))

        app.menuBarItems["Edit"].click()
        let paste = app.menuItems["Paste"]
        XCTAssertTrue(paste.isEnabled)
        paste.click()
        let copied = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: duplicate.path) },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: duplicate), Data("menu copy bytes\n".utf8))

        sourceRow.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        app.menuBarItems["Edit"].click()
        app.menuItems["Copy"].click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "menu copy bytes\n")
        XCTAssertNil(NSPasteboard.general.data(forType: fileClipboard))
    }

    func testEditDeleteBackspaceShortcutUsesFocusedFileTree() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let doomed = try fixture.file("delete-with-backspace.txt", text: "remove me")
        let survivor = try fixture.file("keep-with-backspace.txt", text: "keep me")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(doomed, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.click()

        app.menuBarItems["Edit"].click()
        XCTAssertTrue(app.menuItems["Delete"].isEnabled)
        row.click()
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])

        let deleted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                !FileManager.default.fileExists(atPath: doomed.path)
            }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [deleted], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: survivor), Data("keep me".utf8))
    }

    func testFilePathShortcutsFollowFocusedSelectionAndRightClickTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first.txt", text: "first\n")
        let second = try fixture.file("second.txt", text: "second\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(first, in: window)
        let b = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        a.click()

        app.typeKey("c", modifierFlags: [.command, .option])
        WorkspaceUITestSupport.assertClipboard(first.path)
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("first.txt")

        b.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        app.typeKey("c", modifierFlags: [.command, .option])
        WorkspaceUITestSupport.assertClipboard(second.path,
            "The context key equivalent must copy its right-clicked file")
        XCTAssertTrue(a.isSelected && !b.isSelected)
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("first.txt",
                       "After the context menu closes, focus returns to the original Files row")

        let editMenu = app.menuBars.menuBarItems["Edit"]
        let finder = WorkspaceUITestSupport.menuItem("Reveal in Finder", in: editMenu)
        editMenu.click()
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Copy Path", in: editMenu).isEnabled)
        XCTAssertTrue(pathVariant("Relative Path", in: editMenu).isEnabled)
        XCTAssertTrue(pathVariant("Absolute Path", in: editMenu).isEnabled)
        XCTAssertTrue(finder.exists && finder.isEnabled)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeKey("t", modifierFlags: .command)
        editMenu.click()
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Copy Path", in: editMenu).isEnabled)
        XCTAssertTrue(finder.exists && !finder.isEnabled)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        a.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey("c", modifierFlags: [.command, .option])
        WorkspaceUITestSupport.assertClipboard(first.path,
                       "An actively edited file must also provide its path")
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("first.txt")
        XCTAssertEqual(editor.value as? String, "first\n",
                       "Path shortcuts must not mutate the active editor")
        let tab = window.buttons.matching(identifier: "bailey.tab.file").firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        app.typeKey("c", modifierFlags: [.command, .option])
        WorkspaceUITestSupport.assertClipboard(first.path,
            "The tab context key equivalent must copy the right-clicked file")
    }

    func testNativePathAlternatesIgnoreOldOverridesAndKeepTheirMenuTargets() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("Project/first.txt", text: "first\n")
        let second = try fixture.file("Project/second.txt", text: "second\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            shortcuts.copy-absolute-path = "control+command+j"
            shortcuts.copy-relative-path = false
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            project: fixture.root.appendingPathComponent("Project")
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(first, in: window)
        let b = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15) && b.waitForExistence(timeout: 15))
        a.click()

        app.typeKey("c", modifierFlags: [.command, .option])
        WorkspaceUITestSupport.assertClipboard(first.path, "Old overrides do not replace native Copy Path")
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("first.txt", "Old unbinding does not remove Copy Relative Path")

        let menu = try fileContextMenu(for: b, in: app)
        let copy = WorkspaceUITestSupport.menuItem("Copy", in: menu)
        try WorkspaceUITestSupport.assertOptionAlternate(
            copy, pathVariant("Absolute Path", in: menu), leadingLabelOnly: true
        )
        try WorkspaceUITestSupport.assertOptionAlternate(
            copy, pathVariant("Relative Path", in: menu), leadingLabelOnly: true, includeShift: true
        )
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("second.txt", "The popup uses the right-clicked file")
        XCTAssertTrue(a.isSelected && !b.isSelected)
        XCTAssertEqual(try Data(contentsOf: first), Data("first\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second\n".utf8))
    }

    func testTerminalFocusedRightClickPreservesFilesSelectionAndInput() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let selectedFile = try fixture.file("a-selected.txt", text: "selected\n")
        let contextFile = try fixture.file("b-context.txt", text: "context\n")
        let marker = fixture.root.appendingPathComponent("terminal-input.txt")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(selectedFile, in: window)
        let b = WorkspaceUITestSupport.fileRow(contextFile, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        a.click()

        app.typeKey("t", modifierFlags: .command)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.6)).click()
        b.rightClick()
        XCTAssertTrue(a.isSelected && !b.isSelected,
                      "Context-click B must not mutate the existing A selection")
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8),
                      "Files should display its context menu while Terminal owns input")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeText("printf terminal > '\(marker.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: marker.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 12), .completed,
                       "Closing the Files menu must preserve Terminal keyboard input")
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "terminal")
    }

    func testControlClickKeepsNativeFilesContextMenuAndSingleTarget() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first.txt", text: "first bytes\n")
        let second = try fixture.file("second.txt", text: "second bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(first, in: window)
        let b = WorkspaceUITestSupport.fileRow(second, in: window)
        if !a.isHittable {
            let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
            XCTAssertTrue(files.waitForExistence(timeout: 15))
            files.click()
        }
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        a.click()
        XCUIElement.perform(withKeyModifiers: .control) { b.click() }
        let menu = app.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8),
                      "Control-click must open the clicked Files row's native context menu")
        XCTAssertTrue(menu.menuItems["Copy Path"].exists)
        XCTAssertTrue(a.isSelected)
        XCTAssertFalse(b.isSelected)
        XCUIElement.perform(withKeyModifiers: .option) {
            pathVariant("Absolute Path", in: menu).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), second.path)
        XCTAssertEqual(try Data(contentsOf: first), Data("first bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second bytes\n".utf8))
    }

    func testNativeDragCompressedFolderSegmentMovesItsRealAncestor() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let leaf = try fixture.file("a1/b1/c1/leaf.swift", text: "original leaf bytes\n")
        let marker = try fixture.file("target/.keep", text: "keep target\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let folder = { (name: String) in
            window.descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label == %@", name)).firstMatch
        }
        if !folder("a1").isHittable {
            WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        }
        for name in ["a1", "b1", "c1"] {
            let row = folder(name)
            XCTAssertTrue(row.waitForExistence(timeout: 15), "Folder \(name) must be revealed")
            row.click()
        }
        let compact = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label CONTAINS %@", "a1 / b1")).firstMatch
        XCTAssertTrue(compact.waitForExistence(timeout: 15))
        let ancestor = compact.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder.component.0").firstMatch
        let destination = folder("target")
        XCTAssertTrue(ancestor.waitForExistence(timeout: 15))
        XCTAssertTrue(destination.waitForExistence(timeout: 15))
        ancestor.click(forDuration: 0.2, thenDragTo: destination)
        let moved = fixture.root.appendingPathComponent("target/a1/b1/c1/leaf.swift")
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: moved.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 15), .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaf.path),
                       "Dragging compact ancestor a1 must move the whole a1 tree, not only c1")
        XCTAssertEqual(try Data(contentsOf: moved), Data("original leaf bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: marker), Data("keep target\n".utf8))
    }

    func testNativeDragOptionCopiesSelectionAndUnselectedRowMovesOnlyItself() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("a.txt", text: "alpha original\n")
        let beta = try fixture.file("b.txt", text: "beta original\n")
        let gamma = try fixture.file("c.txt", text: "gamma original\n")
        let copyFolder = try fixture.file("target/.keep", text: "").deletingLastPathComponent()
        let moveFolder = try fixture.file("moved/.keep", text: "").deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let b = WorkspaceUITestSupport.fileRow(beta, in: window)
        let c = WorkspaceUITestSupport.fileRow(gamma, in: window)
        let target = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "target")).firstMatch
        let moved = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "moved")).firstMatch
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(c.waitForExistence(timeout: 15))
        XCTAssertTrue(target.waitForExistence(timeout: 15))
        XCTAssertTrue(moved.waitForExistence(timeout: 15))
        a.click()
        XCUIElement.perform(withKeyModifiers: .command) { c.click() }
        XCTAssertTrue(a.isSelected && c.isSelected && !b.isSelected)
        XCUIElement.perform(withKeyModifiers: .option) {
            a.click(forDuration: 0.2, thenDragTo: target)
        }
        let copiedA = copyFolder.appendingPathComponent("a.txt")
        let copiedC = copyFolder.appendingPathComponent("c.txt")
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: copiedA.path)
                && FileManager.default.fileExists(atPath: copiedC.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: copiedA), Data("alpha original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: copiedC), Data("gamma original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: alpha), Data("alpha original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: gamma), Data("gamma original\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copyFolder.appendingPathComponent("b.txt").path))

        b.click(forDuration: 0.2, thenDragTo: moved)
        let movedB = moveFolder.appendingPathComponent("b.txt")
        let movedOnlyB = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: movedB.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [movedOnlyB], timeout: 15), .completed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: beta.path))
        XCTAssertEqual(try Data(contentsOf: movedB), Data("beta original\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moveFolder.appendingPathComponent("a.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moveFolder.appendingPathComponent("c.txt").path))
    }

    func testNativeMultiFileDragMovesOnlySelectedFilesAndPreservesBytes() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("a.txt", text: "alpha original\n")
        let beta = try fixture.file("b.txt", text: "beta original\n")
        let gamma = try fixture.file("c.txt", text: "gamma original\n")
        let destination = try fixture.file("target/.keep", text: "")
            .deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let b = WorkspaceUITestSupport.fileRow(beta, in: window)
        let c = WorkspaceUITestSupport.fileRow(gamma, in: window)
        let target = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "target")).firstMatch
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(c.waitForExistence(timeout: 15))
        XCTAssertTrue(target.waitForExistence(timeout: 15))
        a.click()
        XCUIElement.perform(withKeyModifiers: .command) { c.click() }
        XCTAssertTrue(a.isSelected && c.isSelected && !b.isSelected)
        a.click(forDuration: 0.2, thenDragTo: target)
        let movedA = destination.appendingPathComponent("a.txt")
        let movedC = destination.appendingPathComponent("c.txt")
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: movedA.path)
                && FileManager.default.fileExists(atPath: movedC.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: movedA), Data("alpha original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: movedC), Data("gamma original\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: alpha.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: gamma.path))
        XCTAssertEqual(try Data(contentsOf: beta), Data("beta original\n".utf8))
    }

    func testMultiSelectContextTargetsAndBulkTrashAgainstRealDisk() throws {
        let volume = ProcessInfo.processInfo.environment["BAILEY_P2_TEST_TRASH_VOLUME"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let fixture = try WorkspaceUITestFixture(in: self, baseDirectory: volume)
        let alpha = try fixture.file("a.txt", text: "a bytes\n")
        let beta = try fixture.file("b.txt", text: "b bytes\n")
        let gamma = try fixture.file("c.txt", text: "c bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let b = WorkspaceUITestSupport.fileRow(beta, in: window)
        let c = WorkspaceUITestSupport.fileRow(gamma, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(c.waitForExistence(timeout: 15))
        a.click()
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        XCTAssertTrue(a.isSelected && b.isSelected && !c.isSelected)

        let otherMenu = try fileContextMenu(for: c, in: app)
        XCUIElement.perform(withKeyModifiers: .option) {
            pathVariant("Absolute Path", in: otherMenu).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), gamma.path,
                       "Context-clicking an unselected row must act on that row only")
        XCTAssertTrue(a.isSelected && b.isSelected && !c.isSelected,
                      "Context click outside Selection targets C without changing A/B")
        a.click()
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        XCTAssertTrue(a.isSelected && b.isSelected && !c.isSelected)

        let selectedMenu = try fileContextMenu(for: a, in: app)
        XCTAssertTrue(a.isSelected && b.isSelected && !c.isSelected,
                      "Context-clicking inside the selection must preserve all selected rows")
        XCTAssertFalse(selectedMenu.menuItems["Rename"].exists,
                       "Multi-selection must not expose single-file Rename")
        XCTAssertFalse(selectedMenu.menuItems["Open"].exists,
                       "Multi-selection must not silently open only one file")
        XCTAssertFalse(selectedMenu.menuItems["Open in Default App"].exists)
        XCTAssertFalse(selectedMenu.menuItems["Paste"].exists)
        XCTAssertFalse(selectedMenu.menuItems["New File…"].exists)
        XCTAssertFalse(selectedMenu.menuItems["New Folder…"].exists)
        XCTAssertTrue(selectedMenu.menuItems["Copy"].exists,
                      "Copy transfers the selected files, not just their paths")
        XCTAssertTrue(selectedMenu.menuItems["Copy Paths"].exists)
        let relative = pathVariant("Relative Path", in: selectedMenu, multiple: true)
        XCTAssertTrue(pathVariant("Absolute Path", in: selectedMenu, multiple: true).isEnabled)
        XCUIElement.perform(withKeyModifiers: [.option, .shift]) { relative.click() }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "a.txt\nb.txt",
                       "Context-clicking a selected row must copy the selected relative paths")
        let pathMenu = try fileContextMenu(for: a, in: app)
        XCUIElement.perform(withKeyModifiers: .option) {
            pathVariant("Absolute Path", in: pathMenu, multiple: true).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string),
                       alpha.path + "\n" + beta.path)
        XCTAssertTrue(a.isSelected && b.isSelected && !c.isSelected)
        let deleteMenu = try fileContextMenu(for: a, in: app)
        WorkspaceUITestSupport.menuItem("Move to Trash", in: deleteMenu).click()
        let deleted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: alpha.path)
                && !FileManager.default.fileExists(atPath: beta.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [deleted], timeout: 15), .completed,
                       "Bulk Trash must remove both selected originals")
        XCTAssertEqual(try Data(contentsOf: gamma), Data("c bytes\n".utf8))
    }

    func testMultiSelectKeyboardCopyCutPasteWithoutMoveDialog() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("a.txt", text: "a original\n")
        let beta = try fixture.file("b.txt", text: "b original\n")
        let target = try fixture.file("target/.keep", text: "")
        let moved = try fixture.file("moved/.keep", text: "")
        let copyFolder = target.deletingLastPathComponent()
        let moveFolder = moved.deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let b = WorkspaceUITestSupport.fileRow(beta, in: window)
        let targetRow = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "target")).firstMatch
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(targetRow.waitForExistence(timeout: 15))
        a.click()
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        XCTAssertTrue(a.isSelected && b.isSelected)
        app.typeKey("c", modifierFlags: .command)
        XCTAssertNotNil(NSPasteboard.general.data(forType:
            NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")))
        targetRow.click()
        app.typeKey("v", modifierFlags: .command)
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: copyFolder.appendingPathComponent("a.txt").path)
                && FileManager.default.fileExists(atPath: copyFolder.appendingPathComponent("b.txt").path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: copyFolder.appendingPathComponent("a.txt")),
                       Data("a original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: copyFolder.appendingPathComponent("b.txt")),
                       Data("b original\n".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: beta.path))

        a.click()
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        app.typeKey("x", modifierFlags: .command)
        XCTAssertTrue(FileManager.default.fileExists(atPath: alpha.path),
                      "Cut must not delete the source before a successful paste")
        let moveRow = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "moved")).firstMatch
        XCTAssertTrue(moveRow.waitForExistence(timeout: 15))
        moveRow.click()
        app.typeKey("v", modifierFlags: .command)
        let movedFiles = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: alpha.path)
                && !FileManager.default.fileExists(atPath: beta.path)
                && FileManager.default.fileExists(atPath: moveFolder.appendingPathComponent("a.txt").path)
                && FileManager.default.fileExists(atPath: moveFolder.appendingPathComponent("b.txt").path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [movedFiles], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: moveFolder.appendingPathComponent("a.txt")),
                       Data("a original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: moveFolder.appendingPathComponent("b.txt")),
                       Data("b original\n".utf8))
    }

    func testAuthorizedSSHMarkdownPreviewOpensOnlyScopedNativeAssets() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty, !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace }) else {
            throw XCTSkip("Markdown GUI requires an explicitly authorized SSH test host")
        }
        let root = "/tmp/bailey-md-ui-" + UUID().uuidString.lowercased()
        let project = root + "/Project"
        let markdown = project + "/Readme.md"
        let asset = project + "/badge.svg"
        _ = try runSSH(host: host, command: "mkdir -- '\(root)'")
        addTeardownBlock { @MainActor in
            XCTAssertEqual(try self.runSSH(host: host, command:
                "rm -r -- '\(root)' && test ! -e '\(root)' && printf cleaned"), "cleaned")
        }
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"80\" height=\"35\"><rect width=\"80\" height=\"35\" fill=\"#0969da\"/></svg>"
        let sections = (0..<40).map { index in
            "printf '%s\\r\\n' '## Section \(index)' '' 'Paragraph with Unicode 中文 🛰️.' ''"
        }.joined(separator: "\n")
        _ = try runSSH(host: host, command: """
            set -e
            mkdir -- '\(project)'
            {
                printf '%s\\r\\n' '# Remote Markdown' '' '![Scoped badge](badge.svg)' '' '![Outside badge](../outside.svg)' ''
                \(sections)
                printf '%s\\r\\n' '## Destination'
            } > '\(markdown)'
            printf '%s' '\(svg)' > '\(asset)'
            cp -- '\(asset)' '\(root)/outside.svg'
            """)
        let original = try runSSH(host: host, command: "sha256sum -- '\(markdown)'")
        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.includeAuthorizedSSHHost(host)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        addSSHFolder(project, host: host, in: app)
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 25))
        files.click()
        let entry = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: markdown), in: window)
        XCTAssertTrue(entry.waitForExistence(timeout: 40))
        entry.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 25))
        let source = try XCTUnwrap(editor.value as? String)
        XCTAssertTrue(source.contains("Paragraph with Unicode 中文 🛰️."))
        let tab = WorkspaceUITestSupport.fileTab(URL(fileURLWithPath: markdown), in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.rightClick()
        let sideBySide = app.menuItems["Show Side by Side"]
        XCTAssertTrue(sideBySide.waitForExistence(timeout: 10))
        XCUIElement.perform(withKeyModifiers: .option) { sideBySide.click() }
        let preview = WorkspaceUITestSupport.element("bailey.markdown.preview", in: app)
        let badge = preview.buttons["Scoped badge"]
        XCTAssertTrue(badge.waitForExistence(timeout: 25), "The real SSH image must decode")
        XCTAssertFalse(preview.buttons["Outside badge"].exists)

        let first = preview.staticTexts["Remote Markdown"]
        XCTAssertGreaterThan(first.frame.intersection(preview.frame).height, 1)
        let sourceScroll = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        let bar = try XCTUnwrap(sourceScroll.scrollBars.allElementsBoundByIndex.first {
            $0.frame.height > $0.frame.width
        })
        func fraction() -> Double { Double(String(describing: bar.value ?? "")) ?? -1 }
        func visibleHeading() -> XCUIElement? {
            let viewport = preview.frame
            return preview.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                               "bailey.markdown.heading.section-"))
                .allElementsBoundByIndex.first { text in
                    let frame = text.frame
                    return frame.width > 0 && frame.height > 0 && viewport.contains(frame)
                }
        }
        for _ in 0..<5 { editor.swipeUp() }
        let atSection = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            fraction() > 0.04 && (!first.exists || first.frame.intersection(preview.frame).height < 1)
                && visibleHeading() != nil
        }, object: nil)
        guard XCTWaiter.wait(for: [atSection], timeout: 10) == .completed else {
            return XCTFail("Scrolling the remote TextKit buffer did not expose the corresponding preview heading")
        }
        let destination = try XCTUnwrap(visibleHeading())
        let title = destination.label
        XCTAssertTrue(source.contains("## " + title))
        destination.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).doubleClick()
        app.typeKey("x", modifierFlags: [])
        let range = try XCTUnwrap(source.range(of: "## " + title + "\r\n"))
        let expected = source.replacingCharacters(in: range, with: "## x" + title + "\r\n")
        let edited = try XCTUnwrap(editor.value as? String)
        let editOffset = zip(source.utf16, edited.utf16).prefix(while: ==).count
        XCTAssertTrue(edited == expected,
                      "Double-click must locate \(title): edited UTF-16 offset \(editOffset), expected \((expected as NSString).range(of: "x" + title).location)")
        XCTAssertTrue(preview.exists)
        editor.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, source)
        for _ in 0..<10 { preview.swipeDown() }
        let atStart = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            fraction() >= 0 && fraction() < 0.04
                && badge.exists && badge.frame.intersection(preview.frame).height > 1
        }, object: nil)
        guard XCTWaiter.wait(for: [atStart], timeout: 10) == .completed else {
            return XCTFail("Scrolling the real remote preview back to the start did not move TextKit")
        }
        badge.click()
        let imageTab = WorkspaceUITestSupport.fileTab(URL(fileURLWithPath: asset), in: window)
        XCTAssertTrue(imageTab.waitForExistence(timeout: 25),
                      "Click opens the authorized SVG in a remote file tab")
        XCTAssertEqual(try runSSH(host: host, command: "sha256sum -- '\(markdown)'"), original)
    }

    func testAuthorizedSSHRemoteBulkDeleteRequiresNativeConfirmation() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty, !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw XCTSkip("Set BAILEY_P4_TEST_SSH_HOST to an explicitly authorized SSH test host")
        }
        let remoteRoot = "/tmp/bailey-p1-ui-" + UUID().uuidString.lowercased()
        let firstPath = remoteRoot + "/alpha.txt"
        let secondPath = remoteRoot + "/beta.txt"
        addTeardownBlock { @MainActor in
            XCTAssertEqual(try self.runSSH(host: host,
                command: "rm -r -- '\(remoteRoot)' && test ! -e '\(remoteRoot)' && printf cleaned"),
                "cleaned", "Remote bulk-delete fixture must be removed")
        }
        _ = try runSSH(host: host, command:
            "mkdir -p -- '\(remoteRoot)' && "
            + "printf 'alpha remote\\n' > '\(firstPath)' && "
            + "printf 'beta remote\\n' > '\(secondPath)'")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(firstPath)'"), "alpha remote\n")

        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.includeAuthorizedSSHHost(host)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root,
            clipboardIsReadOnly: true
        )
        addSSHFolder(remoteRoot, host: host, in: app)
        let window = app.windows.firstMatch

        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 25))
        files.click()
        let alpha = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: firstPath), in: window)
        let beta = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: secondPath), in: window)
        XCTAssertTrue(alpha.waitForExistence(timeout: 25), "Real SSH Files tree must show alpha")
        XCTAssertTrue(beta.waitForExistence(timeout: 25), "Real SSH Files tree must show beta")
        alpha.click()
        XCUIElement.perform(withKeyModifiers: .shift) { beta.click() }
        XCTAssertTrue(alpha.isSelected && beta.isSelected)

        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        let warning = window.sheets.firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 10),
                      "Remote Delete must show a window-owned native confirmation")
        XCTAssertTrue(warning.buttons["Cancel"].exists)
        XCTAssertTrue(warning.buttons["Delete"].exists,
                      "Remote deletion must require an explicit destructive confirmation")
        warning.buttons["Cancel"].click()
        XCTAssertEqual(try runSSH(host: host, command:
            "test -f '\(firstPath)' && test -f '\(secondPath)' && printf preserved"),
            "preserved", "Cancel must not remove any remote bytes")

        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        let confirmed = window.sheets.firstMatch
        XCTAssertTrue(confirmed.waitForExistence(timeout: 10))
        confirmed.buttons["Delete"].click()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                             object: alpha)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 25), .completed)
        XCTAssertEqual(try runSSH(host: host, command:
            "test ! -e '\(firstPath)' && test ! -e '\(secondPath)' && printf deleted"),
            "deleted", "Confirm must permanently remove only the remote fixture files")
    }

    func testAuthorizedWindowsSSHTwoWindowsKeepTargetsAfterIsolatedMasterExit() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty, !host.hasPrefix("-"),
              !host.contains(where: { $0.isWhitespace || $0.isNewline }),
              ProcessInfo.processInfo.environment["BAILEY_P2_EXTERNAL_DISCONNECT"] == "1"
        else { throw XCTSkip("Requires a test-only Windows SSH host and Dev-master controller") }
        let remoteRoot = try runSSH(
            host: host, command: "mktemp -d /tmp/bailey-p2-ui-XXXXXX"
        ).trimmingCharacters(in: .newlines)
        guard let match = remoteRoot.range(
            of: #"^/tmp/bailey-p2-ui-[A-Za-z0-9]{6}$"#, options: .regularExpression
        ), match.lowerBound == remoteRoot.startIndex, match.upperBound == remoteRoot.endIndex
        else { throw NSError(domain: "BaileyP2UI", code: 2) }
        addTeardownBlock { @MainActor in
            XCTAssertEqual(try self.runSSH(host: host,
                command: "rm -r -- '\(remoteRoot)' && test ! -e '\(remoteRoot)' && printf cleaned"),
                "cleaned", "Clean only this isolated Windows SSH test directory")
        }
        let remoteA = remoteRoot + "/a-remote.txt"
        let remoteB = remoteRoot + "/b-remote.txt"
        let remoteNew = remoteRoot + "/after-reconnect.txt"
        _ = try runSSH(host: host, command:
            "printf 'REMOTE_A\\n' > '\(remoteA)' && "
            + "printf 'REMOTE_B\\n' > '\(remoteB)' && "
            + "git -C '\(remoteRoot)' init -q -b main")
        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.includeAuthorizedSSHHost(host)
        let localTwin = try fixture.file("local-window/a-remote.txt", text: "LOCAL_ONLY\n")
        let localFolder = localTwin.deletingLastPathComponent()
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root
        )
        addSSHFolder(remoteRoot, host: host, in: app)
        let remoteWindowID = app.windows.firstMatch.identifier
        let remoteWindow = app.windows.matching(identifier: remoteWindowID).firstMatch
        let filesA = remoteWindow.descendants(matching: .any)
            .matching(identifier: "bailey.dock.files").firstMatch
        XCTAssertTrue(filesA.waitForExistence(timeout: 25))
        filesA.click()
        let a = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: remoteA), in: remoteWindow)
        let b = WorkspaceUITestSupport.fileRow(URL(fileURLWithPath: remoteB), in: remoteWindow)
        XCTAssertTrue(a.waitForExistence(timeout: 25))
        XCTAssertTrue(b.waitForExistence(timeout: 25))
        a.click()
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        XCTAssertTrue(a.isSelected && b.isSelected)
        let remoteMenu = try fileContextMenu(for: a, in: app)
        XCUIElement.perform(withKeyModifiers: [.option, .shift]) {
            pathVariant("Relative Path", in: remoteMenu, multiple: true).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "a-remote.txt\nb-remote.txt")

        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertTrue(app.windows.element(boundBy: 1).waitForExistence(timeout: 15))
        let emptyWindow = try XCTUnwrap(app.windows.allElementsBoundByIndex.first {
            $0.buttons["bailey.emptyState.addFolder"].exists
        })
        let newWindow = app.windows.matching(identifier: emptyWindow.identifier).firstMatch
        try WorkspaceUITestSupport.addFolder(localFolder, to: app, in: newWindow)
        let filesB = newWindow.descendants(matching: .any)
            .matching(identifier: "bailey.dock.files").firstMatch
        XCTAssertTrue(filesB.waitForExistence(timeout: 15))
        filesB.click()
        let localRow = WorkspaceUITestSupport.fileRow(localTwin, in: newWindow)
        XCTAssertTrue(localRow.waitForExistence(timeout: 20))
        localRow.click()
        let localMenu = try fileContextMenu(for: localRow, in: app)
        XCUIElement.perform(withKeyModifiers: .option) {
            pathVariant("Absolute Path", in: localMenu).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), localTwin.path)
        XCTAssertTrue(a.isSelected && b.isSelected,
                      "The background Windows Files selection belongs to its own window")

        for _ in 0..<app.windows.count {
            if app.windows.firstMatch.identifier == remoteWindowID { break }
            app.typeKey("`", modifierFlags: .command)
        }
        XCTAssertEqual(app.windows.firstMatch.identifier, remoteWindowID)
        let dev = NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev")
        XCTAssertEqual(dev.count, 1)
        let devPID = try XCTUnwrap(dev.first?.processIdentifier)
        let ready = fixture.root.appendingPathComponent("p2-disconnect.ready")
        let done = fixture.root.appendingPathComponent("p2-disconnect.done")
        try "\(devPID)\n".write(to: ready, atomically: true, encoding: .utf8)
        NSLog("P2_DISCONNECT_READY_PATH=%@", ready.path)
        let disconnected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: done.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [disconnected], timeout: 65), .completed,
                       "Controller must close only this isolated Bailey Dev SSH master")
        XCTAssertEqual(try String(contentsOf: done, encoding: .utf8), "master-closed\n")

        XCTAssertEqual(try runSSH(host: host, command:
            "printf 'AFTER_RECONNECT\\n' > '\(remoteNew)' && printf created"), "created")
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: remoteNew), in: remoteWindow
        ).waitForExistence(timeout: 30), "Remote Files must recover the fresh Windows listing")
        XCTAssertTrue(a.isSelected && b.isSelected,
                      "Reconnect must not silently retarget the old remote selection")
        let reconnectedMenu = try fileContextMenu(for: a, in: app)
        XCUIElement.perform(withKeyModifiers: [.option, .shift]) {
            pathVariant("Relative Path", in: reconnectedMenu, multiple: true).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "a-remote.txt\nb-remote.txt")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(remoteA)'"), "REMOTE_A\n")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(remoteB)'"), "REMOTE_B\n")
        XCTAssertEqual(try runSSH(host: host, command: "cat '\(remoteNew)'"), "AFTER_RECONNECT\n")
        XCTAssertTrue(try runSSH(host: host, command:
            "git -C '\(remoteRoot)' status --porcelain=v1").contains("after-reconnect.txt"))
        XCTAssertEqual(try Data(contentsOf: localTwin), Data("LOCAL_ONLY\n".utf8))
        XCTAssertFalse(WorkspaceUITestSupport.fileRow(
            URL(fileURLWithPath: remoteNew), in: newWindow
        ).exists, "The local window must not display an unrelated Windows file")
    }

    private func addSSHFolder(_ root: String, host: String, in app: XCUIApplication) {
        app.menuBarItems["Workspace"].click()
        app.menuBarItems["Workspace"].menuItems["Project"].hover()
        let add = app.menuItems["Add SSH Files or Projects…"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.click()
        WorkspaceUITestSupport.selectSSHFolder(root, host: host, in: app)
    }

    private func runSSH(host: String, command: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-o", "BatchMode=yes", "-o", "ControlMaster=no",
                             "-o", "ControlPath=none", "-o", "StrictHostKeyChecking=yes",
                             "-o", "ConnectTimeout=30", "-T", "--", host, command]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let reason = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "BaileyRemoteUITest", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: reason])
        }
        return text
    }

    private func fileContextMenu(for row: XCUIElement, in app: XCUIApplication) throws -> XCUIElement {
        row.rightClick()
        // The live popup moves within app.menus while tracking; unlike
        // its row-kind identifier, a snapshot boundBy index is not stable.
        let popup = app.menus.matching(NSPredicate(
            format: "identifier IN %@", ["bailey.tree.file", "bailey.tree.folder"]
        )).firstMatch
        XCTAssertTrue(popup.waitForExistence(timeout: 5),
                      "Files must expose the clicked row's actual context menu")
        XCTAssertGreaterThan(popup.frame.width, 50,
                             "The context menu must have a visible frame")
        let copyPath = popup.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Copy Path", "Copy Paths"]
        )).firstMatch
        XCTAssertTrue(copyPath.exists,
                      "The live Files popup must expose its single-file or batch operations")
        return popup
    }

    private func pathVariant(_ title: String, in menu: XCUIElement,
                             multiple: Bool = false) -> XCUIElement {
        let name = title == "Relative Path"
            ? (multiple ? "Copy Relative Paths" : "Copy Relative Path")
            : (multiple ? "Copy Paths" : "Copy Path")
        let item = WorkspaceUITestSupport.menuItem(name, in: menu)
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        return item
    }

    func testSystemNewItemShortcutsUseFocusedFileManagerFolder() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let existing = try fixture.file("inside/existing.txt", text: "existing")
        let newFile = fixture.root.appendingPathComponent("inside/from-shortcut.txt")
        let newFolder = fixture.root.appendingPathComponent("inside/from-shortcut-folder")

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "inside")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        folder.click()
        app.typeKey("n", modifierFlags: .command)

        let fileName = window.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "File name")
        ).firstMatch
        XCTAssertTrue(fileName.waitForExistence(timeout: 15))
        fileName.typeText("from-shortcut.txt\n")
        let createdFile = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: newFile.path) },
            object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [createdFile], timeout: 15), .completed)

        let existingRow = WorkspaceUITestSupport.fileRow(existing, in: window)
        XCTAssertTrue(existingRow.waitForExistence(timeout: 15))
        existingRow.click()
        app.typeKey("n", modifierFlags: [.command, .option])

        let folderName = window.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "Folder name")
        ).firstMatch
        XCTAssertTrue(folderName.waitForExistence(timeout: 15))
        folderName.typeText("from-shortcut-folder\n")
        let createdFolder = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                var isDirectory = ObjCBool(false)
                return FileManager.default.fileExists(
                    atPath: newFolder.path, isDirectory: &isDirectory
                ) && isDirectory.boolValue
            }, object: nil
        )
        XCTAssertEqual(XCTWaiter.wait(for: [createdFolder], timeout: 15), .completed)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("from-shortcut.txt").path
        ))
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing".utf8))
    }

    func testExplorerMenuKeepsDistinctFileAndDirectoryActions() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let nested = try fixture.file("folder/leaf.txt", text: "menu bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "folder")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        let folderMenu = try fileContextMenu(for: folder, in: app)
        let folderActions = Set(folderMenu.menuItems.allElementsBoundByIndex.map(\.title))
        for title in ["New File…", "New Folder…", "Cut", "Copy", "Paste",
                      "Copy Path", "Rename", "Move to Trash"] {
            XCTAssertTrue(folderActions.contains(title), "Missing VS Code folder action: \(title)")
        }
        for title in ["Move To…", "Duplicate", "cd Here", "Open in Integrated Terminal",
                      "Open to the Side", "Unfold Directory", "Fold Directory"] {
            XCTAssertFalse(folderActions.contains(title), "Removed action: \(title)")
        }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        folder.click()
        app.typeKey("c", modifierFlags: .command)
        let copiedFolder = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (NSPasteboard.general.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL])?.contains(where: {
                $0.standardizedFileURL.path == nested.deletingLastPathComponent().standardizedFileURL.path
            }) == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copiedFolder], timeout: 5), .completed,
                       "Copy must publish the real selected folder URL before Paste")
        app.typeKey("v", modifierFlags: .command)
        let folderCopy = fixture.root.appendingPathComponent("folder copy/leaf.txt")
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: folderCopy.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 15), .completed,
                       "Copy+Paste on the selected folder must create a sibling, not recurse")
        XCTAssertEqual(try Data(contentsOf: folderCopy), Data("menu bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: nested), Data("menu bytes\n".utf8))

        let row = WorkspaceUITestSupport.fileRow(nested, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        let fileMenu = try fileContextMenu(for: row, in: app)
        let fileActions = Set(fileMenu.menuItems.allElementsBoundByIndex.map(\.title))
        for title in ["New File…", "New Folder…", "Open in Default App", "Reveal in Finder", "Cut",
                      "Copy", "Copy Path", "Rename", "Move to Trash"] {
            XCTAssertTrue(fileActions.contains(title), "Missing file action: \(title)")
        }
        for title in ["Open", "Move To…", "Duplicate", "Paste", "Open to the Side",
                      "cd Here", "Unfold Directory", "Fold Directory"] {
            XCTAssertFalse(fileActions.contains(title), "Redundant file action: \(title)")
        }
        XCUIElement.perform(withKeyModifiers: [.option, .shift]) {
            pathVariant("Relative Path", in: fileMenu).click()
        }
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "folder/leaf.txt")

        let otherFolder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "folder copy")).firstMatch
        XCTAssertTrue(otherFolder.waitForExistence(timeout: 10))
        otherFolder.click()

        let parent = nested.deletingLastPathComponent()
        for (title, placeholder, name, isFolder) in [
            ("New File…", "File name", "same level file.txt", false),
            ("New Folder…", "Folder name", "same level folder", true)
        ] {
            let menu = try fileContextMenu(for: row, in: app)
            let action = WorkspaceUITestSupport.menuItem(title, in: menu)
            XCTAssertTrue(action.isEnabled)
            action.click()

            let field = window.textFields.matching(
                NSPredicate(format: "placeholderValue == %@", placeholder)
            ).firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.typeText(name + "\n")
            let created = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                var actualFolder = ObjCBool(false)
                return FileManager.default.fileExists(
                    atPath: parent.appendingPathComponent(name).path, isDirectory: &actualFolder
                ) && actualFolder.boolValue == isFolder
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 15), .completed)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(name).path
            ))
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: folderCopy.deletingLastPathComponent().appendingPathComponent(name).path
            ))
            otherFolder.click()
        }
        XCTAssertEqual(try Data(contentsOf: parent.appendingPathComponent("same level file.txt")), Data())
        XCTAssertEqual(try Data(contentsOf: nested), Data("menu bytes\n".utf8))
    }

    func testSpacePreviewSelectsFocusedFileWithoutSelectionDuringNavigation() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let aURL = try fixture.file("a-space.txt", text: "first body\n")
        let bURL = try fixture.file("b-space.txt", text: "second body\n")
        let cURL = try fixture.file("c-space.txt", text: "third body\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let a = WorkspaceUITestSupport.fileRow(aURL, in: window)
        let b = WorkspaceUITestSupport.fileRow(bURL, in: window)
        let c = WorkspaceUITestSupport.fileRow(cURL, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(c.waitForExistence(timeout: 15))

        a.click()
        XCTAssertTrue(a.isSelected)
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        XCTAssertTrue(a.isSelected && !b.isSelected && !c.isSelected,
                      "Normal arrow navigation only moves the focus outline")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(!a.isSelected && b.isSelected && !c.isSelected,
                      "Space must select the same file that becomes visible in the editor")
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(bURL, in: window).waitForExistence(timeout: 15))

        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        XCTAssertTrue(b.isSelected && !c.isSelected,
                      "The next arrow key must not implicitly change Selection")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(!b.isSelected && c.isSelected)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(cURL, in: window).waitForExistence(timeout: 15))
        XCTAssertEqual(try Data(contentsOf: aURL), Data("first body\n".utf8))
        XCTAssertEqual(try Data(contentsOf: bURL), Data("second body\n".utf8))
        XCTAssertEqual(try Data(contentsOf: cURL), Data("third body\n".utf8))
    }

    func testHomeEndAndPageKeysScrollFocusedFilesWithoutOpeningOrSelectingThem() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        var files: [URL] = []
        for index in 0..<80 {
            files.append(try fixture.file(String(format: "%03d.txt", index), text: "real page row \(index)\n"))
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "zh-Hans", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let first = WorkspaceUITestSupport.fileRow(files[0], in: window)
        let last = WorkspaceUITestSupport.fileRow(files[79], in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        app.typeKey(XCUIKeyboardKey.end, modifierFlags: [])
        XCTAssertTrue(last.waitForExistence(timeout: 15))
        XCTAssertTrue(last.isHittable)
        XCTAssertFalse(last.isSelected)
        app.typeKey(XCUIKeyboardKey.home, modifierFlags: [])
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            first.exists && first.isHittable
        }, object: nil)], timeout: 5), .completed)
        let initialFrame = first.frame
        app.typeKey(XCUIKeyboardKey.pageDown, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.pageDown, modifierFlags: [])
        let scrolled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !first.exists || first.frame.minY < initialFrame.minY - 100
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [scrolled], timeout: 5), .completed,
                       "Repeated Page Down must actually scroll by more than a few rows")
        app.typeKey(XCUIKeyboardKey.pageUp, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.pageUp, modifierFlags: [])
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            first.exists && first.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 5), .completed)
        XCTAssertFalse(first.isSelected)
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0)
        // Home and two Page Up keys return to the project root, not the first file.
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(files[0], in: window).waitForExistence(timeout: 15))
        XCTAssertTrue(first.isSelected,
                      "Space must select the focused row when it explicitly previews that file")
        let content = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains { ($0.value as? String) == "real page row 0\n" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [content], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: files[0]), Data("real page row 0\n".utf8))
    }

    func testRepeatedSmallWheelScrollsAdvanceAndReturnThroughFilesWithoutOpeningRows() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let files = try (0..<120).map {
            try fixture.file(String(format: "project/row-%03d.txt", $0), text: "wheel fixture \($0)\n")
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: files[0].deletingLastPathComponent(),
                                                    clipboardIsReadOnly: true)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let panel = WorkspaceUITestSupport.element("bailey.files.projects", in: app)
        let first = WorkspaceUITestSupport.fileRow(files[0], in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let visibleFiles = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
        let indicesByPath = Dictionary(uniqueKeysWithValues: files.enumerated().map {
            ($0.element.standardizedFileURL.path, $0.offset)
        })
        func firstHittableIndex() -> Int? {
            visibleFiles.allElementsBoundByIndex.compactMap { row -> Int? in
                guard row.isHittable, let path = row.label.components(separatedBy: ", ").last else { return nil }
                return indicesByPath[path]
            }.min()
        }

        XCTAssertTrue(first.isHittable)
        var previousFirstIndex = try XCTUnwrap(firstHittableIndex())
        for _ in 1...8 {
            panel.scroll(byDeltaX: 0, deltaY: -180)
            let previous = previousFirstIndex
            let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                firstHittableIndex().map { $0 > previous } ?? false
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 3), .completed,
                           "Each small wheel input must advance the real file tree")
            previousFirstIndex = try XCTUnwrap(firstHittableIndex())
        }

        for _ in 1...8 {
            panel.scroll(byDeltaX: 0, deltaY: 180)
        }
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            first.exists && first.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 5), .completed,
                       "Reverse scrolling must return to the original row")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0,
                       "Scrolling the Files tree must not open editor tabs")
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), "wheel fixture 0\n")
    }

    func testModifierMultiSelectionDoesNotOpenOrCollapseFiles() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("a.swift", text: "a\n")
        let beta = try fixture.file("b.swift", text: "b\n")
        let gamma = try fixture.file("c.swift", text: "c\n")
        let delta = try fixture.file("d.swift", text: "d\n")
        let epsilon = try fixture.file("e.swift", text: "e\n")
        let last = try fixture.file("f.swift", text: "f\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let b = WorkspaceUITestSupport.fileRow(beta, in: window)
        let c = WorkspaceUITestSupport.fileRow(gamma, in: window)
        let deltaRow = WorkspaceUITestSupport.fileRow(delta, in: window)
        let epsilonRow = WorkspaceUITestSupport.fileRow(epsilon, in: window)
        let lastRow = WorkspaceUITestSupport.fileRow(last, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(c.waitForExistence(timeout: 15))

        a.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(alpha, in: window)
            .waitForExistence(timeout: 15))
        let baselineTabs = window.buttons.matching(identifier: "bailey.tab.file").count
        XCUIElement.perform(withKeyModifiers: .shift) { c.click() }
        XCTAssertTrue(a.isSelected && b.isSelected && c.isSelected,
                      "Shift-click must select the range between visible rows")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, baselineTabs,
                       "Shift selection must not preview or activate another file")
        XCUIElement.perform(withKeyModifiers: .command) { b.click() }
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected,
                      "Command-click selection: a=\(a.isSelected), b=\(b.isSelected), c=\(c.isSelected)")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, baselineTabs)
        a.click()
        XCUIElement.perform(withKeyModifiers: .command) { c.click() }
        XCUIElement.perform(withKeyModifiers: .shift) { epsilonRow.click() }
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected
                      && deltaRow.isSelected && epsilonRow.isSelected && !lastRow.isSelected)
        XCUIElement.perform(withKeyModifiers: .shift) { deltaRow.click() }
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected
                      && deltaRow.isSelected && !epsilonRow.isSelected)
        XCUIElement.perform(withKeyModifiers: .shift) { b.click() }
        XCTAssertTrue(a.isSelected && b.isSelected && c.isSelected && !deltaRow.isSelected)
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .shift)
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected && !deltaRow.isSelected)
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .shift)
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected && deltaRow.isSelected)
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: .shift)
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected && !deltaRow.isSelected)
        c.rightClick()
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected)
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, baselineTabs,
                       "Modifier selection and context menus must not open more files")
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(a.isSelected && b.isSelected && c.isSelected,
                      "Command+A in focused Files must select every visible row")
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .shift)
        XCTAssertTrue(a.isSelected && b.isSelected && !c.isSelected
                      && deltaRow.isSelected && epsilonRow.isSelected && lastRow.isSelected,
                      "Shift+Down onto a selected row removes the previous Focus, not the other islands")
        XCTAssertEqual(try String(contentsOf: beta, encoding: .utf8), "b\n")
        XCTAssertEqual(try String(contentsOf: gamma, encoding: .utf8), "c\n")
    }

    func testCommandPaletteRestoresFileTreeKeyboardAfterDismissal() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("a-first.swift", text: "let first = 1\n")
        let second = try fixture.file("b-second.swift", text: "let second = 2\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 20))
        files.click()
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: app.windows.firstMatch)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 20))
        firstRow.click()

        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertFalse(search.waitForExistence(timeout: 5),
                       "Escape without a query must dismiss the command palette")

        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(
            WorkspaceUITestSupport.fileTab(second, in: app.windows.firstMatch)
                .waitForExistence(timeout: 15),
            "After closing the palette, Down+Space must act on the real Files selection"
        )
    }

    func testFileTreeRenameAndDraftCancellationRestoreKeyboardNavigation() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("project/a-first.swift", text: "first original\n")
        let second = try fixture.file("project/b-second.swift", text: "second original\n")
        let projectRoot = fixture.root.appendingPathComponent("project", isDirectory: true)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let projectFolder = app.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "project")).firstMatch
        XCTAssertTrue(projectFolder.waitForExistence(timeout: 15))
        projectFolder.click()
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 20))
        firstRow.click()
        firstRow.rightClick()
        let rename = app.menuItems.matching(NSPredicate(format: "title IN %@", ["Rename", "重命名"]))
            .firstMatch
        XCTAssertTrue(rename.waitForExistence(timeout: 8))
        rename.click()
        let renameField = window.textFields["Name"]
        XCTAssertTrue(renameField.waitForExistence(timeout: 8))
        renameField.typeKey("a", modifierFlags: .command)
        renameField.typeText("renamed.swift")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(renameField.waitForNonExistence(timeout: 5))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: projectRoot.appendingPathComponent("renamed.swift").path))

        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(second, in: window)
            .waitForExistence(timeout: 15),
            "Canceling rename must return keyboard navigation to the real Files tree")
        projectFolder.rightClick()
        let newFile = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["New File…", "New File...", "新建文件…"]
        )).firstMatch
        XCTAssertTrue(newFile.waitForExistence(timeout: 8))
        newFile.click()
        let draftField = window.textFields["File name"]
        XCTAssertTrue(draftField.waitForExistence(timeout: 10),
                      "The folder context menu must create the native inline file draft")
        draftField.typeText("discard-me.swift")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(draftField.waitForNonExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(first, in: window)
            .waitForExistence(timeout: 15),
            "Canceling a new-file draft must return keyboard navigation to the Files tree")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: projectRoot.path)),
                       Set(["a-first.swift", "b-second.swift"]))
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "first original\n")
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second original\n")
    }

    func testPaletteFileManagerCommandRestoresKeyboardFocusFromEditor() throws {
        try verifyFileManagerPaletteFocus(language: "en", commandName: "File Manager")
    }

    func testPaletteFileManagerCommandRestoresKeyboardFocusFromEditorInChinese() throws {
        try verifyFileManagerPaletteFocus(language: "zh-Hans", commandName: "文件管理器")
    }

    private func verifyFileManagerPaletteFocus(language: String, commandName: String) throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("alpha.swift", text: "original\n")
        let second = try fixture.file("beta.swift", text: "original\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: language, project: fixture.root
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let betaRow = WorkspaceUITestSupport.fileRow(second, in: app.windows.firstMatch)
        XCTAssertTrue(betaRow.waitForExistence(timeout: 20))
        betaRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(second, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15))
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.click()

        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.typeText(commandName)
        XCTAssertEqual(search.value as? String, commandName)
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        XCTAssertFalse(search.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "bailey.tab.file").count, 1,
                       "Switching tools through the palette must not create a file tab")

        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(first, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15),
            "Palette File Manager must return keyboard focus to the selected file tree")
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(second, in: app.windows.firstMatch).exists)
        XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "original\n")
    }

    func testSameNamedFilesInSeparateFoldersSaveToTheirOwnPaths() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("alpha/shared.swift", text: "let value = 1\n")
        let beta = try fixture.file("beta/shared.swift", text: "let value = 2\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))

        for (folderName, path, replacement) in [
            ("alpha", alpha, "let value = 101\n"),
            ("beta", beta, "let value = 202\n"),
        ] {
            files.click()
            let folder = window.descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label == %@", folderName)).firstMatch
            XCTAssertTrue(folder.waitForExistence(timeout: 15))
            folder.click()
            let row = WorkspaceUITestSupport.fileRow(path, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(path, in: window)
                .waitForExistence(timeout: 15))
            let editor = window.textViews.firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 15))
            editor.click()
            app.typeKey("a", modifierFlags: .command)
            editor.typeText(replacement)
            if path == beta {
                files.rightClick()
                XCTAssertTrue(app.menuItems["Close Tab"].waitForExistence(timeout: 8))
            }
            app.typeKey("s", modifierFlags: .command)
            let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? String(contentsOf: path, encoding: .utf8)) == replacement
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                           "Editing one same-named tab must write only its own file")
        }

        let alphaTab = WorkspaceUITestSupport.fileTab(alpha, in: window)
        let betaTab = WorkspaceUITestSupport.fileTab(beta, in: window)
        XCTAssertTrue(alphaTab.exists && betaTab.exists)
        alphaTab.click()
        XCTAssertEqual(window.textViews.firstMatch.value as? String, "let value = 101\n")
        betaTab.click()
        XCTAssertEqual(window.textViews.firstMatch.value as? String, "let value = 202\n")
        XCTAssertEqual(try String(contentsOf: alpha, encoding: .utf8), "let value = 101\n")
        XCTAssertEqual(try String(contentsOf: beta, encoding: .utf8), "let value = 202\n")
    }

    func testChinesePickerOpensFileWithLongUnicodePath() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let folderName = "中文目录-" + String(repeating: "深", count: 50)
        let file = try fixture.file(folderName + "/文件-测试.swift", text: "let 中文 = true\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "zh-Hans")
        let window = app.windows.firstMatch
        let add = window.buttons["bailey.emptyState.addFolder"]
        XCTAssertTrue(add.waitForExistence(timeout: 15))
        XCTAssertEqual(add.label, "添加项目…", "The test must actually launch the Chinese UI")

        try WorkspaceUITestSupport.addFolder(fixture.root, to: app, in: window)
        let files = window.descendants(matching: .any)
            .matching(identifier: "bailey.dock.files").firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 20))
        files.click()
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", folderName)).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 20))
        folder.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 20),
                      "Long Unicode paths must remain uniquely addressable in the AX tree")
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window)
            .waitForExistence(timeout: 15))
    }

    func testOpeningTheSameFileFromMenuReusesItsExistingTab() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("deduplicate.swift", text: "let one = 1\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
        XCTAssertTrue(tab.waitForExistence(timeout: 15))

        app.typeKey("o", modifierFlags: .command)
        try WorkspaceUITestSupport.choose(file, in: app)
        XCTAssertEqual(app.buttons.matching(identifier: "bailey.tab.file")
            .matching(NSPredicate(format: "label CONTAINS %@", file.lastPathComponent)).count, 1,
                       "Reopening an existing file through Open File must reuse its editor tab")
    }
}

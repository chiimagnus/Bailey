import AppKit
import Carbon
import XCTest

@MainActor
final class SharedTreeUITests: XCTestCase {
    private func expectFilesClipboard(_ path: String) {
        let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            NSPasteboard.general.string(forType: .string) == path
                && NSPasteboard.general.data(forType:
                    NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 5), .completed,
                       "The real Files copy must publish both its path and transfer record")
    }

    func testFileSelectionAlternatesWithoutClaimingSourceEditorShortcuts() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first.txt", text: "Files selection must not capture this text\n")
        let second = try fixture.file("second.txt", text: "unchanged\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(first, in: window)
        let b = WorkspaceUITestSupport.fileRow(second, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15) && b.waitForExistence(timeout: 15))
        a.click()
        XCTAssertTrue(a.isSelected && !b.isSelected)
        b.rightClick()
        let menu = window.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8), window.debugDescription)
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Select All", in: menu).exists)
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Deselect", in: menu).exists)
        XCTAssertTrue(a.isSelected && !b.isSelected, "Right-click must leave selection alone")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(a.isSelected && b.isSelected, "Files still owns keyboard focus after deselection")
        func assertNativeDeselect(_ context: String) {
            app.typeKey("a", modifierFlags: [.command, .option])
            let deselected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !a.isSelected && !b.isSelected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [deselected], timeout: 3), .completed, context)
        }
        assertNativeDeselect("The Files-native Edit shortcut works without opening the main menu")

        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(a.isSelected && b.isSelected)
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        let deselect = WorkspaceUITestSupport.menuItem("Deselect", in: edit)
        XCTAssertTrue(deselect.isEnabled)
        try WorkspaceUITestSupport.assertOptionAlternate(
            WorkspaceUITestSupport.menuItem("Select All", in: edit), deselect, leadingLabelOnly: true
        )
        app.typeKey(.escape, modifierFlags: [])
        let editDismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard deselect.exists else { return true }
            let frame = deselect.frame
            return frame.width <= 0 || frame.height <= 0 || !frame.midX.isFinite || !frame.midY.isFinite
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [editDismissed], timeout: 5), .completed,
                       "The actual Edit menu must finish dismissing before testing off-menu input")
        XCTAssertTrue(a.isSelected && b.isSelected, "Closing Edit must leave the selection alone")
        assertNativeDeselect("The Files-native shortcut works again after the real Edit menu closes")
        app.typeKey(XCUIKeyboardKey.space, modifierFlags: [])
        XCTAssertTrue(!a.isSelected && b.isSelected, "Edit Deselect preserves the Files cursor")

        a.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("a", modifierFlags: [.command, .option])
        app.typeKey("c", modifierFlags: .command)
        WorkspaceUITestSupport.assertClipboard("Files selection must not capture this text\n")
        XCTAssertEqual(try Data(contentsOf: first), Data("Files selection must not capture this text\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("unchanged\n".utf8))
    }

    func testFinderAndBaileyCopyFilesBothWaysThroughNativeClipboard() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = try fixture.file("original-来自访达.txt", text: "exact Finder bytes 中文\n")
        _ = try fixture.file("into-Bailey/anchor.txt", text: "leave unchanged\n")
        let finderAnchor = try fixture.file("into-Finder/anchor.txt", text: "leave unchanged\n")
        let baileyCopy = fixture.root.appendingPathComponent(
            "into-Bailey/" + source.lastPathComponent
        )
        let finderCopy = finderAnchor.deletingLastPathComponent()
            .appendingPathComponent(source.lastPathComponent)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)

        // This is Finder's own Command-C, not an NSPasteboard fixture.
        let (_, finderSource) = WorkspaceUITestSupport.finderDragSource(for: source)
        finderSource.click()
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.typeKey("c", modifierFlags: .command)
        let received = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        XCTAssertTrue(received.contains(where: { $0.standardizedFileURL == source.standardizedFileURL }),
                      "Finder must publish an actual file URL")
        app.activate()
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let destinationFolder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "into-Bailey")).firstMatch
        XCTAssertTrue(destinationFolder.waitForExistence(timeout: 15))
        destinationFolder.rightClick()
        XCTAssertTrue(app.menuItems["Paste"].waitForExistence(timeout: 8))
        app.typeKey("v", modifierFlags: .command)
        let firstCopied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: baileyCopy.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [firstCopied], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: baileyCopy), try Data(contentsOf: source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))

        // Bailey's own Command-C must in turn be accepted by real Finder.
        app.activate()
        let sourceRow = WorkspaceUITestSupport.fileRow(source, in: window)
        XCTAssertTrue(sourceRow.waitForExistence(timeout: 15))
        sourceRow.click()
        app.typeKey("c", modifierFlags: .command)
        let baileyItems = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        XCTAssertTrue(baileyItems.contains(where: {
            $0.standardizedFileURL == source.standardizedFileURL
        }), "Bailey must publish file items Finder can consume")
        let (_, finderDestination) = WorkspaceUITestSupport.finderDragSource(for: finderAnchor)
        finderDestination.click()
        finder.typeKey("v", modifierFlags: .command)
        let secondCopied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: finderCopy.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [secondCopied], timeout: 20), .completed,
                       "Finder must create a real file from Bailey's file URL")
        XCTAssertEqual(try Data(contentsOf: finderCopy), try Data(contentsOf: source))
        XCTAssertEqual(try String(contentsOf: finderAnchor, encoding: .utf8),
                       "leave unchanged\n")
    }

    func testFinderFileUsesNativeMoveHereShortcutWithoutAClipboardCutToken() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = try fixture.file("external-source.txt", text: "move these real bytes\n")
        _ = try fixture.file("move-target/anchor.txt", text: "untouched\n")
        let destination = fixture.root.appendingPathComponent("move-target/external-source.txt")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)

        let (_, selected) = WorkspaceUITestSupport.finderDragSource(for: source)
        XCTAssertTrue(selected.exists, "Finder should already select the revealed file")
        XCUIApplication(bundleIdentifier: "com.apple.finder")
            .typeKey("c", modifierFlags: .command)
        let fileURLs = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        XCTAssertTrue(fileURLs.contains(where: {
            $0.standardizedFileURL == source.standardizedFileURL
        }), "Finder must publish the selected file, not only path text")
        app.activate()
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let target = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "move-target")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 15))
        target.rightClick()
        let menu = app.windows.firstMatch.menus.matching(identifier: "bailey.tree.folder").firstMatch
        let command = WorkspaceUITestSupport.menuItem("Move Here", in: menu)
        let paste = WorkspaceUITestSupport.menuItem("Paste", in: menu)
        XCTAssertTrue(paste.exists && command.exists)
        try WorkspaceUITestSupport.assertOptionAlternate(paste, command, leadingLabelOnly: true)
        XCTAssertTrue(command.isEnabled, "Public Finder file URLs are eligible for explicit move")
        app.typeKey("v", modifierFlags: [.command, .option])
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: destination.path)
                && !FileManager.default.fileExists(atPath: source.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: destination), Data("move these real bytes\n".utf8))
        XCTAssertFalse((NSPasteboard.general.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []).contains { $0.standardizedFileURL == source.standardizedFileURL },
        "Completed move must remove obsolete file URLs from the clipboard")
    }

    func testFileContextPasteAndMoveUseTheClickedFilesParent() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let anchor = try fixture.file("destination/anchor.txt", text: "untouched anchor\n")
        let selected = try fixture.file("selected.txt", text: "existing keyboard target\n")
        let copiedSource = try fixture.file("sources/copy-中文.txt", text: "exact copy bytes\n")
        let movedSource = try fixture.file("sources/move-中文.txt", text: "exact move bytes\n")
        let parent = anchor.deletingLastPathComponent()
        let copied = parent.appendingPathComponent(copiedSource.lastPathComponent)
        let moved = parent.appendingPathComponent(movedSource.lastPathComponent)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "destination")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        folder.click()
        let anchorRow = WorkspaceUITestSupport.fileRow(anchor, in: window)
        let selectedRow = WorkspaceUITestSupport.fileRow(selected, in: window)
        XCTAssertTrue(anchorRow.waitForExistence(timeout: 15) && selectedRow.exists)
        selectedRow.click()
        XCTAssertTrue(selectedRow.isSelected && !anchorRow.isSelected)

        let board = NSPasteboard.general
        func fileContextMenu() -> XCUIElement {
            anchorRow.rightClick()
            let menu = window.menus.matching(identifier: "bailey.tree.file").firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 8))
            XCTAssertTrue(selectedRow.isSelected && !anchorRow.isSelected,
                          "Right-click must not reroute by changing the keyboard selection")
            return menu
        }
        func putFinderTypeURL(_ url: URL) {
            board.clearContents()
            XCTAssertTrue(board.writeObjects([url as NSURL]))
            XCTAssertNotNil(board.availableType(from: [.fileURL]))
            XCTAssertNil(board.availableType(from: [
                NSPasteboard.PasteboardType("com.chiimagnus.bailey.files.transfer")
            ]), "Explicit Move must not depend on a private cut token")
        }
        func waitForTransfer(_ destination: URL, from source: URL, removesSource: Bool) {
            let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: destination.path)
                    && FileManager.default.fileExists(atPath: source.path) != removesSource
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [done], timeout: 20), .completed)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.root.appendingPathComponent(source.lastPathComponent).path
            ), "An open right-click menu must use the clicked file, not the keyboard target")
        }

        board.clearContents()
        XCTAssertTrue(board.setString("Text is not a file", forType: .string))
        let emptyMenu = fileContextMenu()
        let disabledPaste = WorkspaceUITestSupport.menuItem("Paste", in: emptyMenu)
        XCTAssertTrue(disabledPaste.exists, "A single file should expose Paste just like a folder")
        XCTAssertFalse(disabledPaste.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(emptyMenu.waitForNonExistence(timeout: 5))

        putFinderTypeURL(copiedSource)
        let menu = fileContextMenu()
        let paste = WorkspaceUITestSupport.menuItem("Paste", in: menu)
        let moveHere = WorkspaceUITestSupport.menuItem("Move Here", in: menu)
        XCTAssertTrue(paste.isEnabled && moveHere.isEnabled)
        try WorkspaceUITestSupport.assertOptionAlternate(paste, moveHere, leadingLabelOnly: true)
        app.typeKey("v", modifierFlags: .command)
        waitForTransfer(copied, from: copiedSource, removesSource: false)
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: copiedSource))

        putFinderTypeURL(movedSource)
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Move Here", in: fileContextMenu()).isEnabled)
        app.typeKey("v", modifierFlags: [.command, .option])
        waitForTransfer(moved, from: movedSource, removesSource: true)
        XCTAssertEqual(try Data(contentsOf: moved), Data("exact move bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: anchor), Data("untouched anchor\n".utf8))
        XCTAssertEqual(try Data(contentsOf: selected), Data("existing keyboard target\n".utf8))

        putFinderTypeURL(copiedSource)
        XCUIElement.perform(withKeyModifiers: .command) { anchorRow.click() }
        XCTAssertTrue(anchorRow.isSelected && selectedRow.isSelected)
        anchorRow.rightClick()
        let multi = window.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(multi.waitForExistence(timeout: 8))
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Paste", in: multi).exists)
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Move Here", in: multi).exists)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testFileAndFolderContextMenusDoNotBrowseOrOpen() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let nested = try fixture.file("folder/real-file.swift", text: "original file bytes\n")
        let another = try fixture.file("root-file.swift", text: "untouched\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "folder")).firstMatch
        guard folder.waitForExistence(timeout: 20) else {
            XCTFail("The native Files tree must expose the fixture folder")
            return
        }
        let nestedRow = WorkspaceUITestSupport.fileRow(nested, in: window)
        XCTAssertFalse(nestedRow.exists)
        folder.rightClick()
        let copyFolder = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Copy Path", "复制路径"])).firstMatch
        XCTAssertTrue(copyFolder.waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertFalse(nestedRow.exists, "Right-click must not toggle a folder")
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0)

        folder.click()
        XCTAssertTrue(nestedRow.waitForExistence(timeout: 12))
        nestedRow.rightClick()
        let open = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Open", "打开"])).firstMatch
        XCTAssertFalse(open.exists, "File opening is already available by double-click or Return")
        XCTAssertTrue(app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Open in Default App", "用默认应用打开"])).firstMatch.exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 0,
                       "Context-click must not execute the file's primary browse action")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: nested), Data("original file bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: another), Data("untouched\n".utf8))
    }

    func testRightClickUnselectedFileRestoresOriginalKeyboardTargetAfterEscape() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("a-active.txt", text: "active\n")
        let clicked = try fixture.file("b-context.txt", text: "context\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let first = WorkspaceUITestSupport.fileRow(original, in: window)
        let target = WorkspaceUITestSupport.fileRow(clicked, in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertTrue(target.waitForExistence(timeout: 15))
        first.click()
        target.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8),
                      "Context target must expose its own menu")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(first.isSelected && !target.isSelected,
                      "Esc must not turn a temporary right-click target into a selection")
        app.activate()
        app.typeKey("c", modifierFlags: .command)
        expectFilesClipboard(original.path)
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1,
                       "Right click must not open another editor tab")
    }

    func testContextMenuCommandCCopiesRightClickedFileWhileFilesOwnsFocus() throws {
        guard (try? WorkspaceUITestSupport.clipboardItems()) != nil else {
            throw XCTSkip("The current clipboard cannot be backed up without losing data")
        }
        let fixture = try WorkspaceUITestFixture(in: self)
        let selected = try fixture.file("a-selected.txt", text: "alpha\n")
        let target = try fixture.file("b-context.txt", text: "beta\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(selected, in: window)
        let b = WorkspaceUITestSupport.fileRow(target, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        a.click()
        b.rightClick()
        XCTAssertTrue(a.isSelected && !b.isSelected,
                      "Right click must preserve Selection while targeting B temporarily")
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8),
                      "Right-click menu must remain open when Cmd-C is sent")
        app.typeKey("c", modifierFlags: .command)

        expectFilesClipboard(target.path)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "beta\n")
        XCTAssertEqual(try String(contentsOf: selected, encoding: .utf8), "alpha\n")
    }

    func testContextMenuCommandCCopiesFileWithoutStealingTerminalFocus() throws {
        guard (try? WorkspaceUITestSupport.clipboardItems()) != nil else {
            throw XCTSkip("The current clipboard cannot be backed up without losing data")
        }
        let fixture = try WorkspaceUITestFixture(in: self)
        let target = try fixture.file("a-context.txt", text: "context\n")
        let selected = try fixture.file("b-selected.txt", text: "selected\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(selected, in: window)
        let b = WorkspaceUITestSupport.fileRow(target, in: window)
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        a.click()
        app.typeKey("t", modifierFlags: .command)
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.60)).click()
        b.rightClick()
        XCTAssertTrue(a.isSelected && !b.isSelected,
                      "Right click must preserve Selection while targeting B temporarily")
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        app.typeKey("c", modifierFlags: .command)

        expectFilesClipboard(target.path)
        // Cmd-C already performs the native Files action and cancels menu tracking.
        // A second Escape reaches Bash and turns the next 'p' into Meta-p.
        let marker = fixture.root.appendingPathComponent("terminal-owns-focus.txt")
        app.typeText("printf terminal > '\(marker.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: marker.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 12), .completed)
    }

    func testFilesContextNativeCutPasteAndDeleteKeepOriginalSelection() throws {
        guard (try? WorkspaceUITestSupport.clipboardItems()) != nil else {
            throw XCTSkip("The current clipboard cannot be backed up without losing data")
        }
        let fixture = try WorkspaceUITestFixture(in: self)
        let selected = try fixture.file("a-selected.txt", text: "keep\n")
        let cut = try fixture.file("b-cut.txt", text: "move\n")
        let deleted = try fixture.file("c-delete.txt", text: "remove\n")
        _ = try fixture.file("destination/keep.txt", text: "keep inside\n")
        let destination = fixture.root.appendingPathComponent("destination/b-cut.txt")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let selectedRow = WorkspaceUITestSupport.fileRow(selected, in: window)
        let cutRow = WorkspaceUITestSupport.fileRow(cut, in: window)
        let deletedRow = WorkspaceUITestSupport.fileRow(deleted, in: window)
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "destination")).firstMatch
        XCTAssertTrue(selectedRow.waitForExistence(timeout: 15))
        XCTAssertTrue(cutRow.waitForExistence(timeout: 15))
        XCTAssertTrue(deletedRow.waitForExistence(timeout: 15))
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        selectedRow.click()

        cutRow.rightClick()
        XCTAssertTrue(app.menuItems["Cut"].waitForExistence(timeout: 8))
        XCTAssertTrue(selectedRow.isSelected && !cutRow.isSelected)
        app.typeKey("x", modifierFlags: .command)
        expectFilesClipboard(cut.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cut.path),
                      "Cut must not move the source until Paste")

        folder.rightClick()
        XCTAssertTrue(app.menuItems["Paste"].waitForExistence(timeout: 8))
        app.typeKey("v", modifierFlags: .command)
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: destination.path)
                && !FileManager.default.fileExists(atPath: cut.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: destination), Data("move\n".utf8))

        deletedRow.rightClick()
        XCTAssertTrue(app.menuItems["Move to Trash"].waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.delete, modifierFlags: [])
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: deleted.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 20), .completed)
        XCTAssertEqual(try Data(contentsOf: selected), Data("keep\n".utf8))
        XCTAssertTrue(selectedRow.isSelected,
                      "Context menu editing must not change the original Files selection")
    }

    func testContextMenuNewItemShortcutsCreateOnlyInsideRightClickedFolder() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("inside/original.txt", text: "unchanged\n")
        let unrelated = try fixture.file("a-unrelated/keep.txt", text: "other\n")
        let newFile = fixture.root.appendingPathComponent("inside/context-created.txt")
        let newFolder = fixture.root.appendingPathComponent("inside/context-folder")

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root, project: fixture.root
        )
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.click()

        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label == %@", "inside")).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        let rowText = window.staticTexts["inside"]
        XCTAssertTrue(rowText.waitForExistence(timeout: 5), "The row must expose its exact text")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.root.appendingPathComponent(".config").path))
        let clipboardVersion = NSPasteboard.general.changeCount

        rowText.rightClick()
        let firstMenu = app.menus.matching(identifier: "bailey.tree.folder").firstMatch
        XCTAssertTrue(firstMenu.waitForExistence(timeout: 10))
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("New File…", in: firstMenu).exists)
        XCTAssertTrue(firstMenu.menuItems["Copy Path"].exists)
        firstMenu.typeKey("n", modifierFlags: .command)
        let fileName = window.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "File name")
        ).firstMatch
        XCTAssertTrue(fileName.waitForExistence(timeout: 15))
        fileName.click()
        fileName.typeText("context-created.txt")
        XCTAssertEqual(fileName.value as? String, "context-created.txt")
        fileName.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let createdFile = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: newFile.path)
        }, object: nil)
        guard XCTWaiter.wait(for: [createdFile], timeout: 8) == .completed else {
            XCTFail("The new file must exist after the menu's Cmd-N action")
            return
        }

        rowText.rightClick()
        let secondMenu = app.menus.matching(identifier: "bailey.tree.folder").firstMatch
        XCTAssertTrue(secondMenu.waitForExistence(timeout: 10))
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("New Folder…", in: secondMenu).exists)
        XCTAssertTrue(secondMenu.menuItems["Copy Path"].exists)
        secondMenu.typeKey("n", modifierFlags: [.option, .command])
        let folderName = window.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "Folder name")
        ).firstMatch
        XCTAssertTrue(folderName.waitForExistence(timeout: 15))
        folderName.click()
        folderName.typeText("context-folder")
        XCTAssertEqual(folderName.value as? String, "context-folder")
        folderName.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let createdFolder = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            var directory = ObjCBool(false)
            return FileManager.default.fileExists(atPath: newFolder.path,
                                                  isDirectory: &directory) && directory.boolValue
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [createdFolder], timeout: 15), .completed)

        XCTAssertEqual(NSPasteboard.general.changeCount, clipboardVersion,
                       "New-item shortcuts must not modify the user's clipboard")
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "unchanged\n")
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "other\n")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("context-created.txt").path))
    }

    func testFixedNewItemBindingsReachOnlyTheActiveNativeMenuTarget() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("a-context/original.txt", text: "context bytes\n")
        let focused = try fixture.file("z-focused/keep.txt", text: "focused bytes\n")
        let config = try home.file(".config/bailey-dev/config.toml", text: """
            shortcuts.new-file = "control+command+u"
            shortcuts.new-folder = "control+command+i"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root, project: fixture.root,
            clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.click()
        let contextRow = window.staticTexts["a-context"]
        let focusedRow = window.staticTexts["z-focused"]
        XCTAssertTrue(contextRow.waitForExistence(timeout: 15))
        XCTAssertTrue(focusedRow.waitForExistence(timeout: 15))
        let fileName = window.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "File name")
        ).firstMatch
        let folderName = window.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "Folder name")
        ).firstMatch

        focusedRow.click()
        app.typeKey("u", modifierFlags: [.control, .command])
        app.typeKey("i", modifierFlags: [.control, .command])
        XCTAssertFalse(fileName.waitForExistence(timeout: 1))
        XCTAssertFalse(folderName.waitForExistence(timeout: 1))

        contextRow.rightClick()
        let menu = app.menus.matching(identifier: "bailey.tree.folder").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("New File…", in: menu).exists)
        menu.typeKey("n", modifierFlags: .command)
        XCTAssertTrue(fileName.waitForExistence(timeout: 12))
        fileName.click()
        fileName.typeText("custom-context.txt\n")
        let newFile = fixture.root.appendingPathComponent("a-context/custom-context.txt")
        let createdFile = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: newFile.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [createdFile], timeout: 10), .completed)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("z-focused/custom-context.txt").path))

        // Dismiss a second popup without repairing focus by clicking a different target.
        focusedRow.click()
        contextRow.rightClick()
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(menu.waitForNonExistence(timeout: 8))
        app.typeKey("n", modifierFlags: [.command, .option])
        XCTAssertTrue(folderName.waitForExistence(timeout: 12))
        folderName.click()
        folderName.typeText("custom-focused\n")
        let newFolder = fixture.root.appendingPathComponent("z-focused/custom-focused")
        let createdFolder = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            var directory = ObjCBool(false)
            return FileManager.default.fileExists(atPath: newFolder.path,
                                                 isDirectory: &directory) && directory.boolValue
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [createdFolder], timeout: 10), .completed)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("a-context/custom-focused").path))
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "context bytes\n")
        XCTAssertEqual(try String(contentsOf: focused, encoding: .utf8), "focused bytes\n")

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 12))
        let reloaded = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root, project: fixture.root,
            clipboardIsReadOnly: true
        )
        XCTAssertTrue(reloaded.windows.firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(try String(contentsOf: config, encoding: .utf8).contains("control+command+u"))
        let relaunchedFiles = WorkspaceUITestSupport.element("bailey.dock.files", in: reloaded)
        XCTAssertTrue(relaunchedFiles.waitForExistence(timeout: 15))
        relaunchedFiles.click()
        let folder = reloaded.windows.firstMatch.staticTexts["z-focused"]
        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        folder.click()
        reloaded.typeKey("n", modifierFlags: .command)
        let relaunchedFileName = reloaded.windows.firstMatch.textFields.matching(
            NSPredicate(format: "placeholderValue == %@", "File name")
        ).firstMatch
        XCTAssertTrue(relaunchedFileName.waitForExistence(timeout: 12))
        relaunchedFileName.click()
        relaunchedFileName.typeText("custom-restarted.txt\n")
        let reopenedFile = fixture.root.appendingPathComponent("z-focused/custom-restarted.txt")
        let reopened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: reopenedFile.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reopened], timeout: 10), .completed)
    }

    func testSystemShortcutsKeepTheirTargetsDuringFilesContextTracking() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let target = try fixture.file("target.txt", text: "untouched\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(target, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))

        func openFileMenu() {
            row.rightClick()
            XCTAssertTrue(app.menuItems["Rename"].waitForExistence(timeout: 8))
        }

        openFileMenu()
        app.typeKey("p", modifierFlags: .command)
        let palette = window.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(palette.waitForExistence(timeout: 8), "A second palette toggle would close it")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(palette.waitForNonExistence(timeout: 8))

        openFileMenu()
        app.typeKey("t", modifierFlags: .command)
        let marker = fixture.root.appendingPathComponent("terminal-context-marker")
        app.typeText("printf terminal > '\(marker.path)'")
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: marker, encoding: .utf8)) == "terminal"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 12), .completed)

        row.doubleClick()
        let fileTab = WorkspaceUITestSupport.fileTab(target, in: window)
        XCTAssertTrue(fileTab.waitForExistence(timeout: 12))
        XCTAssertTrue(fileTab.isSelected)
        openFileMenu()
        app.typeKey(XCUIKeyboardKey.tab, modifierFlags: .control)
        let switched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !fileTab.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [switched], timeout: 8), .completed,
                       "Control release must commit the preview after a right-click")

        openFileMenu()
        app.typeKey("n", modifierFlags: [.command, .shift])
        XCTAssertEqual(app.windows.count, 2)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "untouched\n")
    }

    func testContextClickKeepsSelectionWhenMenuIsCancelled() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("a-selected.txt", text: "a\n")
        let second = try fixture.file("b-context.txt", text: "b\n")
        let third = try fixture.file("c-context.txt", text: "c\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(first, in: window)
        let b = WorkspaceUITestSupport.fileRow(second, in: window)
        let c = WorkspaceUITestSupport.fileRow(third, in: window)
        if !a.isHittable {
            let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
            XCTAssertTrue(files.waitForExistence(timeout: 15))
            files.click()
        }
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        XCTAssertTrue(c.waitForExistence(timeout: 15))
        a.click()
        b.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        XCTAssertTrue(a.isSelected && !b.isSelected && !c.isSelected)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        c.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        XCTAssertTrue(a.isSelected && !b.isSelected && !c.isSelected)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(a.isSelected && !b.isSelected && !c.isSelected)
    }

    func testCompactFoldersContextMenuCreatesInEachClickedPathComponent() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let nested = try fixture.file("a1/b1/c1/existing.swift", text: "existing\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch

        for (name, path) in [
            ("a1", "a1"), ("b1", "a1/b1"), ("c1", "a1/b1/c1")
        ] {
            let row = window.descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label == %@", name)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), "Missing folder \(path)")
            row.click()
        }
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(nested, in: window)
            .waitForExistence(timeout: 12))
        for (index, directory, name) in [
            (2, "a1/b1/c1", "child.swift"),
            (1, "a1/b1", "middle.swift"),
            (0, "a1", "parent.swift")
        ] {
            let compact = window.descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label CONTAINS %@", "a1 / b1")).firstMatch
            XCTAssertTrue(compact.waitForExistence(timeout: 15))
            let component = compact.descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder.component.\(index)").firstMatch
            XCTAssertTrue(component.waitForExistence(timeout: 10),
                          "Compact component \(index) must be independently accessible")
            component.rightClick()
            let contextMenu = try XCTUnwrap(app.menus.allElementsBoundByIndex.first {
                $0.frame.width > 50 && $0.frame.height > 50
            }, "The clicked compact segment must open its own visible context menu")
            let create = contextMenu.menuItems.matching(NSPredicate(
                format: "title IN %@", ["New File…", "New File..."]
            )).firstMatch
            XCTAssertTrue(create.waitForExistence(timeout: 8))
            create.click()
            let field = window.textFields["File name"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.typeText(name)
            field.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
            let target = fixture.root.appendingPathComponent("\(directory)/\(name)")
            let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: target.path)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 12), .completed,
                           "\(name) must be created directly within \(directory)")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("a1/b1/c1/parent.swift").path))
    }

    func testCompactFoldersStayCompactedWithAccessibleComponentActions() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("a1/b1/c1/leaf.swift", text: "leaf\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        func folder(_ label: String) -> XCUIElement {
            window.descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        for name in ["a1", "b1", "c1"] {
            let row = folder(name)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.click()
        }
        let compact = folder("a1 / b1 / c1")
        XCTAssertTrue(compact.waitForExistence(timeout: 12))
        let leaf = WorkspaceUITestSupport.fileRow(
            fixture.root.appendingPathComponent("a1/b1/c1/leaf.swift"), in: window
        )
        XCTAssertTrue(leaf.waitForExistence(timeout: 12))
        let middle = compact.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder.component.1").firstMatch
        XCTAssertTrue(middle.waitForExistence(timeout: 8))
        middle.click()
        XCTAssertTrue(leaf.waitForNonExistence(timeout: 12),
                      "Clicking the middle segment must toggle the compact folder")
        middle.click()
        XCTAssertTrue(leaf.waitForExistence(timeout: 12))
        let component = compact.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder.component.0").firstMatch
        XCTAssertTrue(component.waitForExistence(timeout: 10))
        component.rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.menuItems["Unfold Directory"].exists)
        XCTAssertFalse(app.menuItems["Fold Directory"].exists)
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        let copiedSegment = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            NSPasteboard.general.string(forType: .string) == "a1"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copiedSegment], timeout: 5), .completed,
                       "The compact folder menu must copy the targeted component, not the full chain")
        XCTAssertTrue(folder("a1 / b1 / c1").waitForExistence(timeout: 12))
        XCTAssertTrue(leaf.exists)
    }

    func testGitChangesCompactSegmentsRemainTargetedAndGraphFoldersStayNavigable() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let tracked = try fixture.file("a1/b1/c1/base.txt", text: "committed\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        _ = try fixture.file("a1/b1/c1/untracked.txt", text: "untracked\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        func compact() -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label BEGINSWITH %@", "a1 / b1 / c1")).firstMatch
        }
        XCTAssertTrue(compact().waitForExistence(timeout: 20))
        let middle = compact().descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder.component.1").firstMatch
        guard middle.waitForExistence(timeout: 8) else {
            XCTFail("Git Changes must expose each real directory in a compressed row")
            return
        }
        XCTAssertEqual(middle.value as? String, "a1/b1")
        middle.rightClick()
        let ignore = app.menuItems["Add to .gitignore"]
        XCTAssertTrue(ignore.waitForExistence(timeout: 8))
        ignore.click()
        let ignored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: fixture.root.appendingPathComponent(".gitignore"), encoding: .utf8))?
                .contains("/a1/b1/") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ignored], timeout: 15), .completed)
        XCTAssertFalse(try String(contentsOf: fixture.root.appendingPathComponent(".gitignore"),
                                  encoding: .utf8).contains("/a1/b1/c1/"))

        app.typeKey("g", modifierFlags: [.command, .shift])
        let changesHeader = window.buttons["CHANGES"].firstMatch
        XCTAssertTrue(changesHeader.waitForExistence(timeout: 10))
        changesHeader.click()
        let commit = window.buttons["E2E fixture history"].firstMatch
        XCTAssertTrue(commit.waitForExistence(timeout: 20))
        commit.click()
        func verifyGraphFolder() {
            XCTAssertTrue(compact().waitForExistence(timeout: 15))
            XCTAssertFalse(compact().descendants(matching: .any)
                .matching(identifier: "bailey.tree.folder.component.1").firstMatch.exists,
                "Git Graph must not retain path-copy context targets on compact segments")
            compact().rightClick()
            XCTAssertFalse(window.menuItems["Copy Path"].exists)
            XCTAssertFalse(window.menuItems["Copy Paths"].exists)
            let before = compact().value as? String
            compact().click()
            XCTAssertNotEqual(compact().value as? String, before)
            compact().click()
            XCTAssertEqual(compact().value as? String, before)
        }
        verifyGraphFolder()
        commit.click()
        try "modified\n".write(to: tracked, atomically: true, encoding: .utf8)
        let working = window.buttons["Uncommitted Changes"].firstMatch
        XCTAssertTrue(working.waitForExistence(timeout: 15))
        working.click()
        verifyGraphFolder()
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["show", ":a1/b1/c1/base.txt"]), Data("committed\n".utf8))
        XCTAssertEqual(try Data(contentsOf: tracked), Data("modified\n".utf8))
    }

    func testSharedTreeHitAreasOpenExactFileWithoutDuplicateTabs() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let nested = try fixture.file("folder/target.swift", text: "correct file\n")
        let unrelated = try fixture.file("unrelated.swift", text: "never opened\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "folder")).firstMatch
        guard folder.waitForExistence(timeout: 20) else {
            XCTFail("The native Files tree must expose the fixture folder")
            return
        }
        let target = WorkspaceUITestSupport.fileRow(nested, in: window)
        for fraction: CGFloat in [0.12, 0.66, 0.92] {
            folder.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5)).click()
            XCTAssertTrue(target.waitForExistence(timeout: 10),
                          "Folder must open across its full real row width")
            folder.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5)).click()
            XCTAssertTrue(target.waitForNonExistence(timeout: 10),
                          "Folder must close across its full real row width")
        }
        folder.click()
        XCTAssertTrue(target.waitForExistence(timeout: 10))
        for fraction: CGFloat in [0.12, 0.66, 0.92] {
            target.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5)).click()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(nested, in: window)
                .waitForExistence(timeout: 15), "Every file row hit area must browse its own file")
            XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1)
            XCTAssertFalse(WorkspaceUITestSupport.fileTab(unrelated, in: window).exists)
        }
        target.doubleClick()
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1,
                       "Double-click must activate without creating a duplicate editor")
        XCTAssertEqual(window.textViews.firstMatch.value as? String, "correct file\n")
        XCTAssertEqual(try Data(contentsOf: nested), Data("correct file\n".utf8))
    }

    func testSharedTreeLongLabelsScrollButShortLabelsRemainStableAcrossRealDockResize() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let longName = String(repeating: "wide-", count: 12) + "target.swift"
        let longFile = try fixture.file(longName, text: "long name contents\n")
        let shortFile = try fixture.file("tiny.swift", text: "short name contents\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let longRow = WorkspaceUITestSupport.fileRow(longFile, in: window)
        let shortRow = WorkspaceUITestSupport.fileRow(shortFile, in: window)
        XCTAssertTrue(longRow.waitForExistence(timeout: 20))
        XCTAssertTrue(shortRow.waitForExistence(timeout: 20))

        longRow.click()
        let narrowStart = try rowPixels(longRow)
        longRow.scroll(byDeltaX: -360, deltaY: 0)
        let narrowMoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let pixels = try? self.rowPixels(longRow) else { return false }
            return pixels != narrowStart
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [narrowMoved], timeout: 5), .completed,
                       "A real long file name must scroll inside its narrow Files row")

        shortRow.doubleClick()
        let shortStart = try rowPixels(shortRow)
        shortRow.scroll(byDeltaX: -360, deltaY: 0)
        XCTAssertEqual(try rowPixels(shortRow), shortStart,
                       "A short filename must not bounce under a horizontal wheel input")

        let divider = try XCTUnwrap(window.descendants(matching: .any)
            .matching(identifier: "bailey.dock.divider").allElementsBoundByIndex
            .filter { $0.frame.height > $0.frame.width }
            .max { $0.frame.minX < $1.frame.minX })
        let origin = window.coordinate(withNormalizedOffset: .zero)
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(
                dx: window.frame.width - 560, dy: window.frame.height / 2)))
        XCTAssertTrue(longRow.waitForExistence(timeout: 12))
        longRow.click()
        let wideStart = try rowPixels(longRow)
        longRow.scroll(byDeltaX: -360, deltaY: 0)
        XCTAssertEqual(try rowPixels(longRow), wideStart,
                       "Widening Files enough for the full name must stop unnecessary horizontal scrolling")
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(shortFile, in: window).exists)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(longFile, in: window).exists)
        XCTAssertEqual(try Data(contentsOf: longFile), Data("long name contents\n".utf8))
    }

    private func rowPixels(_ row: XCUIElement) throws -> Data {
        let tiff = try XCTUnwrap(row.screenshot().image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        return Data(bytes: bytes, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    func testLongGitChangeScrollDoesNotMoveItsRealStageButton() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let name = String(repeating: "overflow-", count: 12) + "change.swift"
        let modified = try fixture.file(name, text: "old contents\n")
        let unchanged = try fixture.file("unrelated.swift", text: "keep this\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "new contents\n".write(to: modified, atomically: true, encoding: .utf8)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml",
            text: "theme = \"dark\"\npanel.font-size = 18\n")
        let app = try WorkspaceUITestSupport.launch(in: self, configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(modified, in: window, relativeTo: fixture.root)
        guard row.waitForExistence(timeout: 25) else {
            XCTFail("The actual modified Git entry must appear in the narrow Changes pane")
            return
        }
        row.hover()
        func stageButton() -> XCUIElement? {
            window.buttons.matching(NSPredicate(format: "label IN %@",
                ["Stage Changes", "暂存更改"])).allElementsBoundByIndex.first {
                abs($0.frame.midY - row.frame.midY) < 5
            }
        }
        let stage = try XCTUnwrap(stageButton(),
                                  "The modified Git file must retain its own inline Stage action")
        let stageX = stage.frame.minX
        let rowX = row.frame.minX
        let before = try rowPixels(row)
        row.scroll(byDeltaX: -420, deltaY: 0)
        XCTAssertNotEqual(try rowPixels(row), before,
                          "A long Git Changes filename must really scroll inside its row")
        XCTAssertEqual(stage.frame.minX, stageX, accuracy: 1,
                       "Horizontal name scrolling must not move its separate Git Stage action")
        XCTAssertEqual(row.frame.minX, rowX, accuracy: 1)
        stage.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":" + name])) == Data("new contents\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try Data(contentsOf: modified), Data("new contents\n".utf8))
        XCTAssertEqual(try Data(contentsOf: unchanged), Data("keep this\n".utf8))
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(modified, in: window).exists,
                       "Using Stage must not accidentally open the file")
    }

    func testGitFolderShortNameDoesNotBounceAndInlineStageKeepsTheExactDirectory() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let a = try fixture.file("small/a.swift", text: "first old\n")
        let b = try fixture.file("small/b.swift", text: "second old\n")
        let other = try fixture.file("outside.swift", text: "untouched\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "first new\n".write(to: a, atomically: true, encoding: .utf8)
        try "second new\n".write(to: b, atomically: true, encoding: .utf8)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml",
            text: "theme = \"dark\"\npanel.font-size = 18\n")
        let app = try WorkspaceUITestSupport.launch(in: self, configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "small,")).firstMatch
        guard folder.waitForExistence(timeout: 25) else {
            XCTFail("A modified Git folder must have its own real row")
            return
        }
        folder.hover()
        let stage = try XCTUnwrap(window.buttons.matching(NSPredicate(
            format: "label IN %@", ["Stage Changes", "暂存更改"])).allElementsBoundByIndex.first {
            abs($0.frame.midY - folder.frame.midY) < 5
        })
        let before = try rowPixels(folder)
        let stageX = stage.frame.minX
        folder.scroll(byDeltaX: -420, deltaY: 0)
        XCTAssertEqual(try rowPixels(folder), before,
                       "Short Git folder names must not bounce under horizontal scrolling")
        XCTAssertEqual(stage.frame.minX, stageX, accuracy: 1)
        stage.click()
        let correctIndex = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":small/a.swift"])) == Data("first new\n".utf8)
                && (try? fixture.git(["show", ":small/b.swift"])) == Data("second new\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [correctIndex], timeout: 25), .completed)
        XCTAssertEqual(try fixture.git(["show", ":outside.swift"]), Data("untouched\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try Data(contentsOf: other), Data("untouched\n".utf8))
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(a, in: window).exists)
        XCTAssertFalse(WorkspaceUITestSupport.fileTab(b, in: window).exists)
    }

    func testLightFileSelectionFillRemainsAfterCommandPaletteTakesFocus() throws {
        try verifySelectionAndFocus(appearance: "light")
    }

    func testDarkFileSelectionFillRemainsAfterCommandPaletteTakesFocus() throws {
        try verifySelectionAndFocus(appearance: "dark")
    }

    private func verifySelectionAndFocus(appearance: String) throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("alpha.swift", text: "alpha bytes\n")
        let beta = try fixture.file("beta.swift", text: "beta bytes\n")
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml",
            text: "theme = \"\(appearance)\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, configurationHome: home.root, project: fixture.root)
        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let window = app.windows.firstMatch
        let first = WorkspaceUITestSupport.fileRow(alpha, in: window)
        let second = WorkspaceUITestSupport.fileRow(beta, in: window)
        XCTAssertTrue(first.waitForExistence(timeout: 20))
        XCTAssertTrue(second.waitForExistence(timeout: 20))
        first.click()
        XCTAssertTrue(first.isSelected,
                      "The focused Files row must expose its native selected AX trait")
        let selected = try backgroundPixel(in: first)
        let unselected = try backgroundPixel(in: second)
        XCTAssertGreaterThan(rgbDifference(selected, unselected), 0.045,
                             "Only the actual current file should retain selection fill")
        app.typeKey("p", modifierFlags: .command)
        let search = app.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        XCTAssertTrue(first.isSelected,
                      "Command Palette must not clear the file's selection when keyboard focus moves")
        let focusChanged = try backgroundPixel(in: first)
        let neutralWhileSearching = try backgroundPixel(in: second)
        XCTAssertGreaterThan(rgbDifference(focusChanged, neutralWhileSearching), 0.045,
                             "The selected row must retain its own fill while search owns the keyboard; selected=\(focusChanged), neutral=\(neutralWhileSearching)")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(beta, in: window).waitForExistence(timeout: 15))
        XCTAssertEqual(try Data(contentsOf: alpha), Data("alpha bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: beta), Data("beta bytes\n".utf8))
    }

    private func backgroundPixel(in row: XCUIElement) throws -> NSColor {
        let tiff = try XCTUnwrap(row.screenshot().image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        return try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide * 9 / 10,
                                             y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB))
    }

    private func rgbDifference(_ a: NSColor, _ b: NSColor) -> CGFloat {
        abs(a.redComponent - b.redComponent)
            + abs(a.greenComponent - b.greenComponent)
            + abs(a.blueComponent - b.blueComponent)
    }

    func testRealOpenFileMenuHasSingleItemAndCommandOUsesNativePicker() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("menu-target.swift", text: "menu target bytes\n")
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        let fileMenu = app.menuBars.menuBarItems.matching(NSPredicate(
            format: "title IN %@", ["File", "文件"])).firstMatch
        XCTAssertTrue(fileMenu.waitForExistence(timeout: 10))
        fileMenu.click()
        let open = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Open File…", "打开文件…"]))
        XCTAssertEqual(open.count, 1, "File menu must contain exactly one localized Open File action")
        XCTAssertTrue(open.firstMatch.isEnabled)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("o", modifierFlags: .command)
        try WorkspaceUITestSupport.choose(file, in: app)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: app.windows.firstMatch)
            .waitForExistence(timeout: 15))
        XCTAssertEqual(try Data(contentsOf: file), Data("menu target bytes\n".utf8))
    }
}

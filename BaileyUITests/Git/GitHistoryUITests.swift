import AppKit
import Foundation
import XCTest

@MainActor
final class GitHistoryUITests: XCTestCase {
    func testHistoricalMultilineTOMLColorsAllVisibleRowsBeforeAndAfterScrolling() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\n")
        // Three separated hunks of a multiline string, including context whose
        // opening quote is folded away, replacement rows and inserted rows.
        func revision(revised: Bool) -> Data {
            var lines: [String] = []
            for block in 0..<16 {
                lines += ["[[tasks]]", "id = \"task-\(block)\"", "note = \"\"\""]
                for row in 0..<12 {
                    let changed = (block == 4 && row == 4) || (block == 8 && (2...6).contains(row))
                        || (block == 12 && (2...7).contains(row))
                    let side = changed ? (revised ? "NEW" : "OLD") : "CONTEXT"
                    lines.append("STRING_ROW_\(block)_\(row) \(side) 中文 continuation of a multiline string with sufficient visible glyphs \\")
                    if revised && changed && row == 4 {
                        lines.append("STRING_ROW_\(block)_insert NEW 中文 additional multiline string content for this replacement \\")
                    }
                }
                lines += ["\"\"\"", ""]
            }
            return Data(lines.joined(separator: "\n").utf8)
        }
        let old = revision(revised: false), new = revision(revised: true)
        let path = ".github/features/example/todo.toml"
        let file = try fixture.file(path, text: String(decoding: old, as: UTF8.self))
        try fixture.initializeGit()
        try new.write(to: file, options: .atomic)
        try fixture.git(["add", "--", path])
        try fixture.git(["commit", "-qm", "Historical TOML change"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        try showHistoricalFile(file, commit: "Historical TOML change", fixture: fixture, app: app)
        historicalFileRow(file, fixture: fixture, window: window).click()
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let editor = window.textViews["bailey.diff.canonical"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (editor.value as? String)?.contains("STRING_ROW_4_4 OLD") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        var nativeRowHeight: CGFloat?
        func capture(_ name: String, identifiers: [String] = ["bailey.diff.canonical"],
                     dark: Bool = true, atBottom: Bool? = false, requireBothSides: Bool = true) throws {
            var lastShot: XCUIScreenshot?
            var report = "No stable visible string rows"
            func sample() -> Bool {
                let windowFrame = window.frame
                let editors = identifiers.map { window.textViews[$0] }
                guard editors.allSatisfy({ $0.exists && !$0.frame.isEmpty }) else { return false }
                let frames = editors.map(\.frame)
                let viewports = identifiers.map {
                    window.scrollViews.containing(.textView, identifier: $0)
                        .firstMatch.frame.intersection(windowFrame)
                }
                let texts = editors.map { ($0.value as? String ?? "").components(separatedBy: "\n").dropLast() }
                let shot = window.screenshot()
                lastShot = shot
                guard editors.map(\.frame) == frames,
                      let bitmap = NSBitmapImageRep(data: shot.pngRepresentation) else { return false }
                let sx = CGFloat(bitmap.pixelsWide) / windowFrame.width
                let sy = CGFloat(bitmap.pixelsHigh) / windowFrame.height
                var checked = 0, oldRows = 0, newRows = 0
                var failures: [String] = []
                var positionError: CGFloat = 0
                for (index, identifier) in identifiers.enumerated() {
                    let editorFrame = frames[index]
                    let viewport = viewports[index]
                    let rows = texts[index]
                    guard !rows.isEmpty, !viewport.isEmpty else { return false }
                    if nativeRowHeight == nil { nativeRowHeight = editorFrame.height / CGFloat(rows.count) }
                    guard let rowHeight = nativeRowHeight, rowHeight > 0 else { return false }
                    let x0 = Int((editorFrame.minX + 10 - windowFrame.minX) * sx)
                    let x1 = Int((min(editorFrame.minX + 200, viewport.maxX - 16) - windowFrame.minX) * sx)
                    var paneRows = 0
                    for (index, row) in rows.enumerated() where row.hasPrefix("STRING_ROW_") {
                        let top = editorFrame.minY + CGFloat(index) * rowHeight
                        let bottom = top + rowHeight
                        guard top >= viewport.minY, bottom <= viewport.maxY else { continue }
                        let y0 = Int((top + 2 - windowFrame.minY) * sy)
                        let y1 = Int((bottom - 2 - windowFrame.minY) * sy)
                        guard x0 >= 0, x1 <= bitmap.pixelsWide, x1 > x0,
                              y0 >= 0, y1 <= bitmap.pixelsHigh, y1 > y0 else { continue }
                        var ink = 0, colored = 0
                        for y in stride(from: y0, to: y1, by: 2) {
                            for x in stride(from: x0, to: x1, by: 2) {
                                guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                                if dark {
                                    let brightness = min(c.greenComponent, c.blueComponent)
                                    if brightness > 0.55 {
                                        ink += 1
                                        if brightness - c.redComponent > 0.15 { colored += 1 }
                                    }
                                // Count glyph cores, excluding the lighter anti-aliased
                                // transition through the word-level diff background.
                                } else if max(c.redComponent, c.greenComponent, c.blueComponent) < 0.65 {
                                    ink += 1
                                    if c.redComponent - max(c.greenComponent, c.blueComponent) > 0.23 { colored += 1 }
                                }
                            }
                        }
                        if ink <= 40 || Double(colored) / Double(max(ink, 1)) <= 0.7 {
                            failures.append("\(identifier) row \(index): \(colored)/\(ink)")
                        }
                        paneRows += 1
                        if row.contains(" OLD ") { oldRows += 1 }
                        if row.contains(" NEW ") { newRows += 1 }
                    }
                    if paneRows < 5 { failures.append("\(identifier): only \(paneRows) visible rows") }
                    checked += paneRows
                    if identifier != "bailey.diff.worktree", let atBottom {
                        positionError = max(positionError, atBottom ? abs(editorFrame.maxY - viewport.maxY)
                                            : abs(editorFrame.minY - viewport.minY))
                    }
                }
                report = "\(name): \(checked) rows, old=\(oldRows), new=\(newRows); position error=\(positionError); failures=\(failures)"
                return checked > 10 && (!requireBothSides || (oldRows > 0 && newRows > 0))
                    && failures.isEmpty && positionError <= 3
            }
            // AX snapshot calls must not execute inside a cancellable XCTWaiter
            // predicate: timeout can interrupt a remote element query mid-call.
            let deadline = Date().addingTimeInterval(20)
            var painted = sample()
            while !painted, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
                painted = sample()
            }
            if let shot = lastShot {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            print("TOML_NATIVE_FRAME \(report)")
            XCTAssertTrue(painted, report)
        }
        // Opening a comparison can intentionally locate its first change.
        try capture("historical-unified-dark-initial", atBottom: nil)
        editor.scroll(byDeltaX: 0, deltaY: 1300)
        try capture("historical-unified-dark-top")
        editor.scroll(byDeltaX: 0, deltaY: -1300)
        try capture("historical-unified-dark-bottom", atBottom: true)
        editor.scroll(byDeltaX: 0, deltaY: 1300)
        try capture("historical-unified-dark-return")

        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        let split = ["bailey.diff.baseline", "bailey.diff.readonly-new"]
        let right = window.textViews[split[1]]
        XCTAssertTrue(right.waitForExistence(timeout: 15))
        right.scroll(byDeltaX: 0, deltaY: 1300)
        try capture("historical-split-dark-top", identifiers: split)
        right.scroll(byDeltaX: 0, deltaY: -1300)
        try capture("historical-split-dark-bottom", identifiers: split, atBottom: true)
        right.scroll(byDeltaX: 0, deltaY: 1300)
        try capture("historical-split-dark-return", identifiers: split)

        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let light = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(light.waitForExistence(timeout: 12))
        light.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        try capture("historical-split-light-top", identifiers: split, dark: false)
        right.scroll(byDeltaX: 0, deltaY: -1300)
        try capture("historical-split-light-bottom", identifiers: split, dark: false, atBottom: true)
        right.scroll(byDeltaX: 0, deltaY: 1300)
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        editor.scroll(byDeltaX: 0, deltaY: 1300)
        try capture("historical-unified-light-top", dark: false)

        openHistoricalMenu(file, fixture: fixture, window: window)
        activateHistoricalMenu(.viewRevision, in: app)
        let revisionEditor = window.textViews["bailey.diff.worktree"]
        let revisionReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            revisionEditor.value as? String == String(decoding: new, as: UTF8.self)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [revisionReady], timeout: 15), .completed)
        try capture("historical-source-light-top", identifiers: ["bailey.diff.worktree"],
                    dark: false, requireBothSides: false)
        XCTAssertEqual(try Data(contentsOf: file), new)
    }

    func testRealLFSHistoryStagedAndWorktreeShowCSVAcrossNativeDiffTabs() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let lfsBin = "/opt/homebrew/bin"
        guard FileManager.default.isExecutableFile(atPath: lfsBin + "/git-lfs") else {
            throw XCTSkip("Real Git LFS is not installed")
        }
        // The XCTest Runner's PATH omits Homebrew, even when Git LFS is installed.
        let previousPath = ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", lfsBin + ":" + (previousPath ?? "/usr/bin:/bin"), 1)
        defer {
            if let previousPath { setenv("PATH", previousPath, 1) }
            else { unsetenv("PATH") }
        }
        try fixture.git(["lfs", "version"])
        try fixture.git(["init", "-q", "-b", "main"])
        for arguments in [
            ["config", "user.name", "BaileyUITest"],
            ["config", "user.email", "tests@example.invalid"],
            ["config", "commit.gpgsign", "false"],
            ["config", "filter.lfs.clean", "git-lfs clean -- %f"],
            ["config", "filter.lfs.smudge", "git-lfs smudge -- %f"],
            ["config", "filter.lfs.process", "git-lfs filter-process"],
            ["config", "filter.lfs.required", "true"],
        ] { try fixture.git(arguments) }
        _ = try fixture.file(".gitattributes", text: "*.csv filter=lfs diff=lfs merge=lfs -text\n")
        let path = "循环冲击.csv"
        let initial = "strain,stress\n0,1\n1,3\n"
        let revised = "strain,stress\n0,1\n1,9\n"
        let staged = "strain,stress\n0,1\n1,15\n"
        let worktree = "strain,stress\n0,1\n1,25\n"
        let file = try fixture.file(path, text: initial)
        try fixture.git(["add", "-A"])
        try fixture.git(["commit", "-qm", "LFS baseline"])
        let oldOID = try fixture.git(["rev-parse", "HEAD"])
        try revised.write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", path])
        try fixture.git(["commit", "-qm", "LFS revised CSV"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        let pointer = try fixture.git(["show", "HEAD:" + path])
        XCTAssertTrue(String(decoding: pointer, as: UTF8.self)
            .hasPrefix("version https://git-lfs.github.com/spec/v1\n"),
            "The fixture must store an actual LFS pointer, not an ordinary CSV blob")
        XCTAssertNotEqual(oldOID, head)
        try staged.write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", path])
        let stagedOID = try fixture.git(["rev-parse", ":" + path])
        try worktree.write(to: file, atomically: true, encoding: .utf8)
        let gitStatus = try fixture.git(["-c", "core.quotePath=false", "status", "--porcelain=v1"])
        XCTAssertEqual(gitStatus, Data("MM ".utf8) + Data(path.utf8)
            + Data("\n".utf8), "The fixture needs both staged and unstaged LFS changes")

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        try showHistoricalFile(file, commit: "LFS revised CSV", fixture: fixture, app: app)
        let history = historicalFileRow(file, fixture: fixture, window: window)
        history.click()
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        func expectReadonlyDiff(_ old: String, _ new: String) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let values = Set(window.textViews.allElementsBoundByIndex
                    .compactMap { $0.value as? String })
                return values.contains(old) && values.contains(new)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed,
                           "Real Git LFS Diff must display CSV bodies, never pointers")
        }
        expectReadonlyDiff(initial, revised)
        XCTAssertTrue(app.buttons["LFS revised CSV"].exists,
                      "Opening a historical LFS Diff must not hide the Git Graph")
        openHistoricalMenu(file, fixture: fixture, window: window)
        activateHistoricalMenu(.viewRevision, in: app)
        let readable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains { ($0.value as? String) == revised }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [readable], timeout: 15), .completed,
                       "Viewing an immutable LFS revision must show the full CSV body")

        let changes = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", " + path))
        XCTAssertTrue(changes.element(boundBy: 1).waitForExistence(timeout: 25),
                      "Git Graph must keep distinct Staged and Worktree LFS file rows")
        changes.element(boundBy: 0).click()
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        expectReadonlyDiff(revised, staged)
        changes.element(boundBy: 1).click()
        let editor = window.textViews["bailey.diff.worktree"]
        let editable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (editor.value as? String) == worktree
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [editable], timeout: 15), .completed,
                       "Worktree must show real editable CSV bytes, not the stored pointer")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["rev-parse", ":" + path]), stagedOID)
        XCTAssertEqual(try fixture.git(["-c", "core.quotePath=false", "status", "--porcelain=v1"]), gitStatus)
        XCTAssertEqual(try Data(contentsOf: file), Data(worktree.utf8))
    }

    func testRealCommitHistoryOpensImmutableRevisionWithoutChangingWorkingFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let historical = "first revision 中文 👋\n"
        let current = "second revision\n"
        let file = try fixture.file("history.txt", text: historical)
        try fixture.initializeGit()
        let rootHash = try revision(in: fixture)
        try current.write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["-c", "user.name=BaileyUITest", "-c", "user.email=tests@example.invalid",
                         "commit", "-qam", "Second revision"])
        let headHash = try revision(in: fixture)
        XCTAssertNotEqual(rootHash, headHash)
        XCTAssertEqual(try fixture.git(["show", ":history.txt"]), Data(current.utf8))

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        try showHistoricalFile(file, commit: "E2E fixture history", fixture: fixture, app: app)
        let historicalRow = historicalFileRow(file, fixture: fixture, window: window)
        historicalRow.click()
        let graphCommit = app.buttons.matching(NSPredicate(
            format: "label == %@", "E2E fixture history"
        )).firstMatch
        XCTAssertTrue(graphCommit.isHittable,
                      "Previewing the Git historical Diff must keep Git Graph active")
        openHistoricalMenu(file, fixture: fixture, window: window)
        activateHistoricalMenu(.viewRevision, in: app)
        let revisionTabs = window.buttons.matching(NSPredicate(
            format: "label == %@", "history.txt (\(rootHash.prefix(7)))"
        ))
        XCTAssertTrue(revisionTabs.firstMatch.waitForExistence(timeout: 15),
                      "View Revision must open the immutable revision, not Worktree comparison")

        let native = window.textViews.firstMatch
        XCTAssertTrue(native.waitForExistence(timeout: 15))
        let loaded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", historical), object: native
        )
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 15), .completed,
                       "Historical revision must display actual immutable Git blob content")
        native.click()
        native.typeKey("x", modifierFlags: [])
        XCTAssertEqual(native.value as? String, historical,
                       "Typing must not modify a selected historical revision")
        XCTAssertEqual(try Data(contentsOf: file), Data(current.utf8))
        XCTAssertEqual(try fixture.git(["show", ":history.txt"]), Data(current.utf8))
        XCTAssertEqual(try revision(in: fixture), headHash)
    }

    func testRenamedHistoricalFileComparesAndOpensActualWorkingFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let historical = "original named file\n"
        let working = "renamed working file 中文 👋\n"
        let old = try fixture.file("original.txt", text: historical)
        try fixture.initializeGit()
        let rootHash = try revision(in: fixture)
        try fixture.git(["mv", "original.txt", "renamed.txt"])
        try fixture.git(["-c", "user.name=BaileyUITest", "-c",
                         "user.email=tests@example.invalid", "commit", "-qm", "Rename revision"])
        let renamed = fixture.root.appendingPathComponent("renamed.txt")
        try working.write(to: renamed, atomically: true, encoding: .utf8)
        let headHash = try revision(in: fixture)
        XCTAssertNotEqual(rootHash, headHash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        try showHistoricalFile(old, commit: "E2E fixture history", fixture: fixture, app: app)
        openHistoricalMenu(old, fixture: fixture, window: window)
        activateHistoricalMenu(.compareWorktree, in: app)
        let comparisonTabs = window.buttons.matching(NSPredicate(
            format: "label == %@", "original.txt (\(rootHash.prefix(7))) ↔ Worktree"
        ))
        XCTAssertTrue(comparisonTabs.firstMatch.waitForExistence(timeout: 15),
                      "Compare must open the historical-versus-worktree Diff tab")
        let comparison = window.textViews.firstMatch
        XCTAssertTrue(comparison.waitForExistence(timeout: 15))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let contents = window.textViews.allElementsBoundByIndex
                .compactMap { $0.value as? String }.joined(separator: "\n")
            return contents.contains("original named file")
                && contents.contains("renamed working file")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed,
                       "Unified and split historical Diff must read both renamed file versions")

        openHistoricalMenu(old, fixture: fixture, window: window)
        activateHistoricalMenu(.openWorkingFile, in: app)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(renamed, in: window)
            .waitForExistence(timeout: 15), "Git history must open the renamed path, not a nonexistent old path")
        let live = window.textViews.firstMatch
        let fileLoaded = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "value == %@", working), object: live)
        XCTAssertEqual(XCTWaiter.wait(for: [fileLoaded], timeout: 15), .completed)
        XCTAssertEqual(try fixture.git(["show", rootHash + ":original.txt"]), Data(historical.utf8))
        XCTAssertEqual(try Data(contentsOf: renamed), Data(working.utf8))
        XCTAssertEqual(try revision(in: fixture), headHash)
    }

    func testHistoryAndMarkdownOutlineAttachToTheSameTabWithTheSameWidth() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("Guide.md", text: "# First\n\nBody.\n\n## Second\n")
        try fixture.initializeGit()
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 12))
        editor.click()

        func popup(_ title: String, whenVisible marker: XCUIElement) -> CGRect {
            tab.rightClick()
            let action = app.menuItems[title]
            XCTAssertTrue(action.waitForExistence(timeout: 10))
            XCTAssertTrue(action.isEnabled)
            action.click()
            XCTAssertTrue(marker.waitForExistence(timeout: 15))
            let popup = app.popovers.firstMatch
            XCTAssertTrue(popup.exists)
            let frame = popup.frame
            let attachment = XCTAttachment(screenshot: popup.screenshot())
            attachment.name = title + " system popover"
            attachment.lifetime = .keepAlways
            add(attachment)
            let anchor = tab.frame
            XCTAssertLessThan(min(abs(frame.minY - anchor.maxY), abs(frame.maxY - anchor.minY)), 22)
            XCTAssertTrue(frame.minX <= anchor.midX && frame.maxX >= anchor.midX)
            app.typeKey(.escape, modifierFlags: [])
            XCTAssertTrue(marker.waitForNonExistence(timeout: 8))
            return frame
        }

        let outline = popup("Outline…", whenVisible: app.buttons["bailey.markdown.outline.second"])
        let history = popup("Show File History",
                            whenVisible: app.buttons.matching(identifier: "bailey.file-history.entry").firstMatch)
        XCTAssertEqual(history.width, outline.width, accuracy: 3)
        XCTAssertEqual(history.midX, outline.midX, accuracy: 3)
    }

    func testFileHistoryPopoverFromFilesAndEditorOpensOnlyTheSelectedDiff() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let old = try fixture.file("before.txt", text: "committed first version\n")
        let sibling = try fixture.file("sibling.txt", text: "unrelated sibling first version\n")
        try fixture.initializeGit()
        let initial = try revision(in: fixture)
        try fixture.git(["mv", "before.txt", "after.txt"])
        try "unrelated sibling change\n".write(to: sibling, atomically: true, encoding: .utf8)
        try fixture.git(["add", "."])
        try fixture.git(["commit", "-qm", "Rename file and add sibling"])
        let current = fixture.root.appendingPathComponent("after.txt")
        try "uncommitted working content\n".write(to: current, atomically: true, encoding: .utf8)
        try "different newly created file\n".write(to: old, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(current, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        let menu = app.menuItems["Show File History"]
        func openFromFiles(_ row: XCUIElement) {
            row.rightClick()
            XCTAssertTrue(menu.waitForExistence(timeout: 8))
            // The native tree popup can lose its AX menu item during hover synthesis.
            app.typeKey("s", modifierFlags: [])
            app.typeKey(.return, modifierFlags: [])
        }
        openFromFiles(row)
        let entries = app.buttons.matching(identifier: "bailey.file-history.entry")
        let first = entries.matching(NSPredicate(format: "label CONTAINS %@", "E2E fixture history")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(window.sheets.count, 0, "File History must be a popover, not a modal sheet")
        XCTAssertFalse(window.buttons.matching(identifier: "bailey.tab.diff").firstMatch.exists)
        first.click()
        XCTAssertTrue(first.waitForNonExistence(timeout: 10))
        let historical = window.buttons.matching(identifier: "bailey.tab.diff")
            .matching(NSPredicate(format: "label CONTAINS %@", String(initial.prefix(7)))).firstMatch
        XCTAssertTrue(historical.waitForExistence(timeout: 15))
        let immutable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let text = window.textViews.allElementsBoundByIndex.map { $0.value as? String ?? "" }.joined()
            return text.contains("committed first version") && !text.contains("uncommitted working content")
                && !text.contains("unrelated sibling")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [immutable], timeout: 15), .completed)

        let untracked = WorkspaceUITestSupport.fileRow(old, in: window)
        XCTAssertTrue(untracked.waitForExistence(timeout: 10))
        openFromFiles(untracked)
        XCTAssertTrue(app.staticTexts["No commits for this file"].waitForExistence(timeout: 12))
        XCTAssertEqual(entries.count, 0)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["No commits for this file"].waitForNonExistence(timeout: 8))

        app.activate()
        row.doubleClick()
        let file = WorkspaceUITestSupport.fileTab(current, in: window)
        XCTAssertTrue(file.waitForExistence(timeout: 12))
        file.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).click()
        let editor = app.textViews.matching(
            NSPredicate(format: "value CONTAINS %@", "uncommitted working content")).firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25)).rightClick()
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        menu.click()
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertEqual(entries.count, 2)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(first.waitForNonExistence(timeout: 8))
        file.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).rightClick()
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        menu.click()
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(try Data(contentsOf: current), Data("uncommitted working content\n".utf8))
        XCTAssertEqual(try fixture.git(["show", "HEAD:after.txt"]), Data("committed first version\n".utf8))
    }

    func testGraphAndHistoricalDiffCopyAndRevealRenamedCurrentFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = try fixture.file("menu-old-name.txt", text: "committed bytes\n")
        try fixture.initializeGit()
        let oldRevision = try revision(in: fixture)
        try fixture.git(["mv", "menu-old-name.txt", "menu-new-name.txt"])
        try fixture.git(["commit", "-qm", "Rename the file"])
        let current = fixture.root.appendingPathComponent("menu-new-name.txt")
        try "working bytes\n".write(to: current, atomically: true, encoding: .utf8)
        try "unrelated replacement\n".write(to: original, atomically: true, encoding: .utf8)
        try fixture.git(["add", "menu-old-name.txt"])
        try fixture.git(["commit", "-qm", "Reuse the old name"])

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        try showHistoricalFile(original, commit: "E2E fixture history", fixture: fixture, app: app)
        let row = historicalFileRow(original, fixture: fixture, window: window)
        openHistoricalMenu(original, fixture: fixture, window: window)
        app.typeKey("c", modifierFlags: [.command, .option])
        assertCopiedPath(current.path)
        row.click()
        let diff = window.buttons["menu-old-name.txt (\(oldRevision.prefix(7)))"]
        XCTAssertTrue(diff.waitForExistence(timeout: 15))
        diff.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).rightClick()
        XCTAssertTrue(app.menuItems["Open File"].waitForExistence(timeout: 8))
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        assertCopiedPath("menu-new-name.txt")
        diff.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).rightClick()
        let reveal = app.menuItems["Reveal in File Manager"]
        XCTAssertTrue(reveal.waitForExistence(timeout: 8))
        reveal.click()
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 8))
        let revealedFile = WorkspaceUITestSupport.fileRow(current, in: window)
        XCTAssertTrue(revealedFile.waitForExistence(timeout: 10))
        XCTAssertTrue(revealedFile.isSelected, "Reveal must select the renamed file in the Files tree")
        diff.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).rightClick()
        app.menuItems["Open File"].click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(current, in: window).waitForExistence(timeout: 15))
        XCTAssertEqual(try Data(contentsOf: original), Data("unrelated replacement\n".utf8))
        XCTAssertEqual(try Data(contentsOf: current), Data("working bytes\n".utf8))
        XCTAssertEqual(try fixture.git(["show", oldRevision + ":menu-old-name.txt"]),
                       Data("committed bytes\n".utf8))
    }

    private func assertCopiedPath(_ path: String, file: StaticString = #filePath, line: UInt = #line) {
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            NSPasteboard.general.string(forType: .string) == path
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 5), .completed,
                       "Must copy the current file's path: \(path)", file: file, line: line)
        XCTAssertNil(NSPasteboard.general.string(forType: .fileURL), file: file, line: line)
    }

    func testBinaryAndOversizeHistoricalRevisionsShowNativeReadRestrictions() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let binary = try fixture.file("binary.bin", text: "")
        let binaryBytes = Data([0, 0xFF, 1, 2, 3])
        try binaryBytes.write(to: binary)
        let large = try fixture.file("large.txt", text: "")
        let largeBytes = Data(repeating: 65, count: (5 << 20) + 1)
        try largeBytes.write(to: large)
        try fixture.initializeGit()
        let headHash = try revision(in: fixture)
        XCTAssertEqual(try fixture.git(["show", ":binary.bin"]), binaryBytes)
        XCTAssertEqual(try fixture.git(["cat-file", "-s", "HEAD:large.txt"]),
                       Data("\(largeBytes.count)\n".utf8))

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        try showHistoricalFile(binary, commit: "E2E fixture history", fixture: fixture, app: app)
        // This XCTest Runner cannot enumerate native context-menu items.
        // Open the actual binary Git Diff and assert a visible read restriction,
        // rather than incorrectly treating the missing AX item as disabled.
        historicalFileRow(binary, fixture: fixture, window: window).click()
        let binaryErrors = ["Binary file", "二进制文件"]
        let binaryError = window.staticTexts.matching(NSPredicate(
            format: "label IN %@ OR value IN %@", binaryErrors, binaryErrors
        )).firstMatch
        XCTAssertTrue(binaryError.waitForExistence(timeout: 15),
                      "Binary Git revisions must display a read restriction instead of editable text")

        openHistoricalMenu(large, fixture: fixture, window: window)
        activateHistoricalMenu(.viewRevision, in: app)
        let errors = ["File is too large to diff", "文件过大，无法显示 diff"]
        let tooLarge = window.staticTexts.matching(NSPredicate(
            format: "label IN %@ OR value IN %@", errors, errors)).firstMatch
        XCTAssertTrue(tooLarge.waitForExistence(timeout: 15),
                      "Over-limit historical blobs must display an explicit error instead of empty text")
        XCTAssertEqual(try Data(contentsOf: binary), binaryBytes)
        XCTAssertEqual(try Data(contentsOf: large), largeBytes)
        XCTAssertEqual(try revision(in: fixture), headHash)
    }

    func testHistoricalResetRejectsExternalEditAfterConfirmationOpens() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = "first committed revision\n"
        let current = "second committed revision\n"
        let external = "EXTERNAL edit after alert appeared 👋\n"
        let file = try fixture.file("history.txt", text: original)
        try fixture.initializeGit()
        try current.write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["-c", "user.name=BaileyUITest", "-c", "user.email=tests@example.invalid",
                         "commit", "-qam", "Second revision"])
        let headHash = try revision(in: fixture)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        try showHistoricalFile(file, commit: "E2E fixture history", fixture: fixture, app: app)
        openHistoricalMenu(file, fixture: fixture, window: window)
        activateHistoricalMenu(.resetFile, in: app)
        let alert = window.sheets.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 15))
        let confirm = alert.buttons.matching(NSPredicate(format: "label IN %@",
            ["Yes, Reset File", "确认恢复文件"])).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        try external.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try Data(contentsOf: file), Data(external.utf8))
        confirm.click()
        // Unchanged disk/index bytes are true before the asynchronous Git
        // preflight has finished. Wait for its visible failed result first.
        let failure = window.staticTexts.matching(NSPredicate(
            format: "value CONTAINS %@ OR value CONTAINS %@",
            "Reset File to Revision", "恢复文件到指定版本"
        )).firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 30),
                      "The rejected historical reset must visibly report its failed operation")
        let rejected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(external.utf8)
                && (try? fixture.git(["show", ":history.txt"])) == Data(current.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rejected], timeout: 15), .completed,
                       "Rejected reset must not change worktree bytes or Git index")
        XCTAssertEqual(try Data(contentsOf: file), Data(external.utf8),
                       "Stale confirmation must never overwrite externally modified bytes")
        XCTAssertEqual(try fixture.git(["show", ":history.txt"]), Data(current.utf8),
                       "Stale reset must not change the index")
        XCTAssertEqual(try revision(in: fixture), headHash)
        XCTAssertTrue(String(decoding: try fixture.git(["status", "--porcelain=v1"]),
                             as: UTF8.self).contains(" M history.txt"))
        let dismiss = window.descendants(matching: .any)
            .matching(identifier: "xmark")
            .matching(NSPredicate(format: "label IN %@",
                ["Dismiss Git Error", "关闭 Git 错误"])).firstMatch
        XCTAssertTrue(dismiss.waitForExistence(timeout: 10),
                      "Git must expose the error's dismiss action in the same window")
        XCTAssertTrue(dismiss.isHittable,
                      "A stale Git reset must report an actionable failure in the Git panel")
    }

    func testHistoricalResetConfirmationCancellationAndActualGitBytes() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let history = "old saved revision\n"
        let current = "new committed revision\n"
        let local = "unsaved worktree revision\n"
        let file = try fixture.file("history.txt", text: history)
        let sibling = try fixture.file("other.txt", text: "unrelated file\n")
        try fixture.initializeGit()
        try current.write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["-c", "user.name=BaileyUITest", "-c", "user.email=tests@example.invalid",
                         "commit", "-qam", "Second revision"])
        let headHash = try revision(in: fixture)
        try local.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try fixture.git(["show", ":history.txt"]), Data(current.utf8))

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        try showHistoricalFile(file, commit: "E2E fixture history", fixture: fixture, app: app)
        // Keep both sections present. historicalFileRow uses the history-only
        // accessibility identifier, even when Changes shows the same path.

        func confirm(reset: Bool) throws {
            openHistoricalMenu(file, fixture: fixture, window: window)
            activateHistoricalMenu(.resetFile, in: app)
            let alert = window.sheets.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 15),
                          "Reset requires a native, window-owned confirmation sheet")
            let names = reset ? ["Yes, Reset File", "确认恢复文件"] : ["Cancel", "取消"]
            let button = alert.buttons.matching(NSPredicate(format: "label IN %@", names)).firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 8),
                          "The sheet exposes localized action names without embedded key badges")
            button.click()
        }

        try confirm(reset: false)
        XCTAssertEqual(try Data(contentsOf: file), Data(local.utf8),
                       "Cancel must preserve all uncommitted worktree bytes")
        XCTAssertEqual(try fixture.git(["show", ":history.txt"]), Data(current.utf8),
                       "Cancel must preserve the index")
        XCTAssertEqual(try revision(in: fixture), headHash)

        try confirm(reset: true)
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(history.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 25), .completed,
                       "Confirmed reset must replace real worktree bytes")
        XCTAssertEqual(try fixture.git(["show", ":history.txt"]), Data(history.utf8),
                       "Confirmed reset must replace the Git index with the chosen blob")
        XCTAssertEqual(try revision(in: fixture), headHash,
                       "Historical file reset must not move HEAD")
        XCTAssertEqual(try Data(contentsOf: sibling), Data("unrelated file\n".utf8),
                       "Historical reset must not touch other tracked files")
    }

    private enum HistoricalMenuAction: String {
        case viewRevision = "View File at Revision"
        case compareWorktree = "Compare with Working File"
        case openWorkingFile = "Open File"
        case resetFile = "Reset File to Revision…"
    }

    private func activateHistoricalMenu(_ action: HistoricalMenuAction, in app: XCUIApplication) {
        let item = app.menuItems[action.rawValue].firstMatch
        if item.exists { item.click(); return }
        // AppKit may omit transient menu items from XCTest's tree. Type a
        // distinguishing prefix instead of cycling an ambiguous first letter.
        app.typeText(String(action.rawValue.prefix(4)))
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
    }

    private func revision(in fixture: WorkspaceUITestFixture) throws -> String {
        String(decoding: try fixture.git(["rev-parse", "HEAD"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func showHistoricalFile(
        _ file: URL, commit: String, fixture: WorkspaceUITestFixture, app: XCUIApplication
    ) throws {
        XCTAssertTrue(fixture.root.lastPathComponent.hasPrefix("Bailey-UITest-"))
        XCTAssertTrue(fixture.root.standardizedFileURL.path.hasPrefix(
            FileManager.default.temporaryDirectory.standardizedFileURL.path))
        let project = app.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "value == %@", fixture.root.path)).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 15))
        if project.isHittable { project.click() }
        app.typeKey("g", modifierFlags: [.command, .shift])
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        XCTAssertTrue(git.isSelected, "The Git Manager must be displayed before opening its commit")
        let commitRow = app.buttons.matching(NSPredicate(format: "label == %@", commit)).firstMatch
        XCTAssertTrue(commitRow.waitForExistence(timeout: 20),
                      "Git Graph must show the old revision from real fixture commits")
        commitRow.click()
        XCTAssertTrue(historicalFileRow(file, fixture: fixture, window: app.windows.firstMatch)
            .waitForExistence(timeout: 15),
            "Git Graph must expose the selected commit's file, not the Git Changes row")
    }

    private func historicalFileRow(
        _ file: URL, fixture: WorkspaceUITestFixture, window: XCUIElement
    ) -> XCUIElement {
        let prefix = fixture.root.standardizedFileURL.path + "/"
        let absolute = file.standardizedFileURL.path
        precondition(absolute.hasPrefix(prefix), "Historical test file must belong to fixture")
        let relative = String(absolute.dropFirst(prefix.count))
        return window.descendants(matching: .any)
            .matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", " + relative))
            .firstMatch
    }

    private func openHistoricalMenu(
        _ file: URL, fixture: WorkspaceUITestFixture, window: XCUIElement
    ) {
        let row = historicalFileRow(file, fixture: fixture, window: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        XCTAssertTrue(row.isHittable, "The historical file must be visible before opening its menu")
        row.rightClick()
    }
}

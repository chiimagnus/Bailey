import AppKit
import Darwin
import XCTest

@MainActor
final class WorkspaceGitUITests: XCTestCase {
    func testGitChangesAreScopedToTheOpenedRepository() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let changed = try fixture.file("changed-file.swift", text: "let saved = 1\n")
        let other = try WorkspaceUITestFixture(in: self)
        _ = try other.file("outside.swift", text: "let outside = true\n")
        try other.initializeGit()
        let otherHead = try other.git(["rev-parse", "HEAD"])
        let originalGitDir = ProcessInfo.processInfo.environment["GIT_DIR"]
        let originalWorkTree = ProcessInfo.processInfo.environment["GIT_WORK_TREE"]
        do {
            defer {
                if let originalGitDir { setenv("GIT_DIR", originalGitDir, 1) }
                else { unsetenv("GIT_DIR") }
                if let originalWorkTree { setenv("GIT_WORK_TREE", originalWorkTree, 1) }
                else { unsetenv("GIT_WORK_TREE") }
            }
            setenv("GIT_DIR", other.root.appendingPathComponent(".git").path, 1)
            setenv("GIT_WORK_TREE", other.root.path, 1)
            try fixture.initializeGit()
            let actualRoot = String(decoding: try fixture.git(["rev-parse", "--show-toplevel"]), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(URL(fileURLWithPath: actualRoot).resolvingSymlinksInPath(),
                           fixture.root.resolvingSymlinksInPath(),
                           "Inherited Git routing must never escape the UI fixture")
        }
        XCTAssertEqual(try other.git(["rev-parse", "HEAD"]), otherHead,
                       "The unrelated repository must not be changed by fixture setup")
        try "let saved = 2\n".write(to: changed, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        XCTAssertTrue(git.isHittable, "The native Git Manager shortcut must reveal a visible Git tab")

        let change = WorkspaceUITestSupport.fileRow(changed, in: app.windows.firstMatch, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25),
                      "Git Changes must expose the modified file in the selected repository")
        change.click()
        let diff = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "changed-file.swift")
        ).firstMatch
        XCTAssertTrue(diff.waitForExistence(timeout: 15),
                      "The real Git Changes row must open a diff tab")
    }

    func testGitReviewShowsOnlyRealChangeForCRLFCheckout() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let name = "windows-eol.md"
        let file = try fixture.file(name, text: "alpha\nbeta\nlast\n")
        try fixture.initializeGit()
        try fixture.git(["config", "core.autocrlf", "true"])
        let pureEOL = "alpha\r\nbeta\r\nlast\r\n"
        try Data(pureEOL.utf8).write(to: file)
        XCTAssertTrue(try fixture.git(["diff", "--numstat", "HEAD", "--", name]).isEmpty,
                      "Git must see no change from checkout line endings")
        let modified = "alpha\r\nbeta edited\r\nlast\r\n"
        try Data(modified.utf8).write(to: file)
        XCTAssertEqual(String(decoding: try fixture.git(["diff", "--numstat", "HEAD", "--", name]),
                              as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                       "1\t1\t" + name)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        change.click()
        XCTAssertFalse(window.radioGroups["bailey.diff.mode"].exists)
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let rendered = try XCTUnwrap(editor.value as? String)
        XCTAssertEqual(rendered.components(separatedBy: "alpha").count - 1, 1,
                       "Unchanged first line must not be removed and re-added")
        XCTAssertEqual(rendered.components(separatedBy: "last").count - 1, 1)
        XCTAssertTrue(rendered.contains("beta edited"))
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Git Review with one real edit and Windows CRLF"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))
    }

    func testAuthorizedWindowsSSHGitReviewThroughRealUI() throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Windows SSH GUI requires explicitly authorized host")
        }
        func ssh(_ script: String) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            // The sandboxed UI Runner cannot bind an OpenSSH master socket.
            process.arguments = [
                "-T", "-o", "ControlMaster=no", "-o", "ControlPath=none",
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=30", "--", host, "sh -s",
            ]
            let input = Pipe()
            let output = Pipe()
            let errors = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            input.fileHandleForWriting.write(Data(script.utf8))
            try? input.fileHandleForWriting.close()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let stderr = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "WindowsSSHGuiFixture", code: Int(process.terminationStatus),
                              userInfo: [
                                NSLocalizedDescriptionKey: String(decoding: stderr, as: UTF8.self)
                              ])
            }
            return String(decoding: stdout, as: UTF8.self)
        }
        let root = try ssh("mktemp -d /tmp/bailey-git-ui-XXXXXX\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // The remote output is reused in shell commands, including cleanup.
        // Accept only the exact mktemp name so it cannot become shell input.
        guard let match = root.range(of: #"^/tmp/bailey-git-ui-[A-Za-z0-9]{6}$"#,
                                     options: .regularExpression),
              match.lowerBound == root.startIndex, match.upperBound == root.endIndex else {
            throw NSError(domain: "WindowsSSHGuiFixture", code: 1)
        }
        addTeardownBlock { @MainActor in
            do { _ = try ssh("rm -r -- '\(root)'\n") }
            catch { XCTFail("Could not delete test-owned SSH fixture: \(error)") }
        }

        let status = try ssh("""
        set -eu
        cd '\(root)'
        git init -q -b main
        git config user.name 'Bailey Windows UI Test'
        git config user.email fixture@invalid
        git config commit.gpgsign false
        git config core.autocrlf true
        git config filter.drop.clean "sed '/^TRANSIENT/d'"
        printf 'filtered.txt filter=drop\\n' > .gitattributes
        printf 'keep\\n' > filtered.txt
        git add -- .
        git commit -qm baseline
        printf 'changed\\nTRANSIENT\\n' > filtered.txt
        git diff --numstat -- filtered.txt
        """)
        XCTAssertEqual(status.trimmingCharacters(in: .whitespacesAndNewlines),
                       "1\t1\tfiltered.txt")
        let local = try WorkspaceUITestFixture(in: self)
        _ = try local.file("local.txt", text: "UI anchor\n")
        try local.initializeGit()
        try local.includeAuthorizedSSHHost(host)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: local.root, project: local.root,
            clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        let localProject = app.buttons.matching(identifier: "bailey.project.row").firstMatch
        XCTAssertTrue(localProject.waitForExistence(timeout: 15))
        WorkspaceUITestSupport.element("bailey.files.projects", in: app)
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).rightClick()
        let openSSH = app.menuItems["Add SSH Files or Projects…"].firstMatch
        XCTAssertTrue(openSSH.waitForExistence(timeout: 10))
        openSSH.click()
        WorkspaceUITestSupport.selectSSHFolder(root, host: host, in: app)

        let projectLabel = (root as NSString).lastPathComponent + ", SSH · " + host
        let project = window.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "label BEGINSWITH %@", projectLabel))
            .firstMatch
        let projectSelected = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in project.exists && project.isSelected }, object: nil
        )
        guard XCTWaiter.wait(for: [projectSelected], timeout: 40) == .completed else {
            return XCTFail("The authorized SSH project must be selected")
        }
        app.typeKey("g", modifierFlags: [.command, .shift])
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        let gitSelected = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in git.exists && git.isSelected }, object: nil
        )
        guard XCTWaiter.wait(for: [gitSelected], timeout: 40) == .completed else {
            return XCTFail("The Git Manager must be selected before browsing changes")
        }
        let remoteURL = URL(fileURLWithPath: root + "/filtered.txt")
        let rootURL = URL(fileURLWithPath: root)
        let change = WorkspaceUITestSupport.fileRow(
            remoteURL, in: window, relativeTo: rootURL
        )
        guard change.waitForExistence(timeout: 90) else {
            return XCTFail("Actual Windows SSH project must show its changed file")
        }
        change.click()
        let review = window.textViews["bailey.diff.canonical"]
        XCTAssertTrue(review.waitForExistence(timeout: 40))
        let visible = try XCTUnwrap(review.value as? String)
        XCTAssertTrue(visible.contains("keep") && visible.contains("changed"))
        XCTAssertFalse(visible.contains("TRANSIENT"))
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Real Windows SSH Git Review with noninvertible clean filter"
        shot.lifetime = .keepAlways
        add(shot)

        let edit = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(edit.waitForExistence(timeout: 30))
        XCTAssertEqual(edit.value as? String, "changed\nTRANSIENT\n")
        edit.click()
        app.typeKey("a", modifierFlags: .command)
        edit.typeText("updated\nTRANSIENT\n")
        app.typeKey("s", modifierFlags: .command)
        let rawSave = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? ssh("cat -- '\(root)/filtered.txt'\n")) == "updated\nTRANSIENT\n"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rawSave], timeout: 65), .completed)
        let refreshed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (review.value as? String)?.contains("updated") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [refreshed], timeout: 65), .completed)
        XCTAssertFalse((review.value as? String ?? "").contains("TRANSIENT"))
    }

    func testGitCleanFilteredReviewAndRawEditRemainDistinct() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("filter-lines.txt", text: "keep\n")
        _ = try fixture.file(".gitattributes", text: "filter-lines.txt filter=drop\n")
        try fixture.initializeGit()
        try fixture.git(["config", "filter.drop.clean", "sed '/^TRANSIENT/d'"])
        let raw = "changed\nTRANSIENT\n"
        try Data(raw.utf8).write(to: file)
        XCTAssertEqual(
            String(decoding: try fixture.git(["diff", "--numstat", "--", "filter-lines.txt"]),
                   as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            "1\t1\tfilter-lines.txt"
        )

        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.click()
        let review = window.textViews["bailey.diff.canonical"]
        XCTAssertTrue(review.waitForExistence(timeout: 15))
        let visible = try XCTUnwrap(review.value as? String)
        XCTAssertTrue(visible.contains("keep") && visible.contains("changed"))
        XCTAssertFalse(visible.contains("TRANSIENT"),
                       "Review must display the Git-cleaned content, not invented raw lines")
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Git clean filter changes line count without losing real Review"
        shot.lifetime = .keepAlways
        add(shot)

        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, raw,
                       "The editor must expose the original bytes hidden by a clean filter")
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        let next = "changed again\nTRANSIENT\n"
        editor.typeText(next)
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(next.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                       "Command-S must write raw source text without reapplying the clean filter")
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (review.value as? String)?.contains("changed again") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 20), .completed)
        XCTAssertFalse((review.value as? String ?? "").contains("TRANSIENT"))
        XCTAssertEqual(try Data(contentsOf: file), Data(next.utf8))
    }

    func testLargeSwiftEditableDiffRendersAllSourceLinesAround595() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let old = (0..<900).map { "    let line\($0) = \($0)" }
        var changed = old
        changed[594] = "    let line594 = 2026 // altered"
        changed[617] = "    let line617 = 2027 // altered"
        let file = try fixture.file("FileTreeModel.swift", text: old.joined(separator: "\n") + "\n")
        try fixture.initializeGit()
        try (changed.joined(separator: "\n") + "\n").write(to: file, atomically: true,
                                                           encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        change.click()
        XCTAssertFalse(window.radioGroups["bailey.diff.mode"].exists)
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let displayed = try XCTUnwrap(editor.value as? String)
        XCTAssertTrue(displayed.contains("line594 = 2026"))
        XCTAssertTrue(displayed.contains("line617 = 2027"))
        XCTAssertTrue(displayed.contains("let line0 = 0"))
        XCTAssertTrue(displayed.contains("let line899 = 899"),
                      "The single editable NSTextView must retain every original source line")
        let foldButtons = window.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "unmodified lines")
        )
        XCTAssertTrue(foldButtons.firstMatch.waitForExistence(timeout: 15),
                      "Visible unchanged code must be collapsed inside the actual editable surface")
        let fold = foldButtons.firstMatch
        let body = editor.frame.intersection(window.frame)
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let textX = body.minX - window.frame.minX + 24
        let foldBody = origin.withOffset(CGVector(dx: textX, dy: fold.frame.midY - window.frame.minY))
        let initialFold = fold.label
        let foldFrames = foldButtons.allElementsBoundByIndex.map(\.frame)
        // Target real text near the gutter, not the AX center of the full document
        // (which can be off-screen or on another folded separator).
        let ordinaryY = try XCTUnwrap((1...8).map {
            fold.frame.maxY + CGFloat($0) * max(2, fold.frame.height / 2)
        }.first { y in
            y < body.maxY && !foldFrames.contains { $0.minY <= y && y < $0.maxY }
        })
        let code = origin.withOffset(CGVector(dx: textX, dy: ordinaryY - window.frame.minY))
        code.hover()
        WorkspaceUITestSupport.assertPointingHand(false)
        fold.hover()
        WorkspaceUITestSupport.assertPointingHand()
        code.hover()
        WorkspaceUITestSupport.assertPointingHand(false)
        foldBody.hover()
        WorkspaceUITestSupport.assertPointingHand()
        code.hover()
        WorkspaceUITestSupport.assertPointingHand(false)
        code.click()
        XCTAssertEqual(foldButtons.firstMatch.label, initialFold,
                       "Clicking editable code must not unfold the hidden source lines")
        XCTAssertTrue(foldButtons.firstMatch.isHittable)
        foldButtons.firstMatch.click()
        // Revealing the lines below the leading fold moves its button above
        // the viewport; verify the remaining hidden count at the top rather
        // than assuming the original AX element stays on screen.
        editor.scroll(byDeltaX: 0, deltaY: -4_000)
        let expanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            foldButtons.allElementsBoundByIndex.contains { $0.label != initialFold }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 15), .completed,
                       "Only the explicit unmodified-lines expander may reveal source lines")
        XCTAssertEqual(editor.value as? String, displayed,
                       "Folding and unfolding must not replace or alter the edit buffer")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),
                       changed.joined(separator: "\n") + "\n")
    }

    func testNativeDiffChromeRepaintsDuringAppearanceSwitchWithoutRedocking() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("theme-diff.swift", text: "let theme = 1\n")
        try fixture.initializeGit()
        try "let theme = 2\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "theme-diff.swift"])
        let configuration = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            theme-light = "Ayu Light"
            theme-dark = "Adwaita Dark"
            """)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, project: fixture.root,
            clipboardIsReadOnly: true
        )
        let window = app.windows.matching(identifier: "main-AppWindow-1").firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        try WorkspaceUITestSupport.clickVisible(change, in: window,
                                                viewport: window.scrollViews["bailey.git.changes.scroll"])
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertFalse(window.radioGroups["bailey.diff.mode"].exists)
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        XCTAssertGreaterThanOrEqual(window.textViews.count, 2)

        let nativeCanvas = window.scrollViews.containing(.textView, identifier: nil).firstMatch
        XCTAssertTrue(nativeCanvas.waitForExistence(timeout: 10))
        XCTAssertLessThan(nativeCanvas.frame.minY - layout.frame.midY, 30,
                          "The native Diff starts directly beneath its Dock icon, without another controls row")

        func capture(_ title: String) throws -> (body: NSColor, splitDivider: NSColor) {
            let shot = window.screenshot()
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = title
            attachment.lifetime = .keepAlways
            add(attachment)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                data: try XCTUnwrap(shot.image.tiffRepresentation)
            ))
            let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
            func color(_ x: CGFloat, _ y: CGFloat) throws -> NSColor {
                let pixel = try XCTUnwrap(bitmap.colorAt(
                    x: Int(x * scale), y: Int(y * scale)
                ))
                return try XCTUnwrap(pixel.usingColorSpace(.deviceRGB))
            }
            return try (color(350, 350), color(419, 350))
        }
        func difference(_ a: NSColor, _ b: NSColor) -> CGFloat {
            max(abs(a.redComponent - b.redComponent),
                abs(a.greenComponent - b.greenComponent),
                abs(a.blueComponent - b.blueComponent))
        }
        let before = try capture("Native split diff, Ayu Light")
        app.typeKey(",", modifierFlags: .command)
        let settings = WorkspaceUITestSupport.settingsContent(in: app)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let dark = settings.descendants(matching: .tab)["Dark"].firstMatch
        XCTAssertTrue(dark.waitForExistence(timeout: 12))
        dark.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))

        let after = try capture("Native split diff, Adwaita Dark")
        XCTAssertGreaterThan(difference(before.body, after.body), 0.25,
                             "Retained native diff text background must change with appearance")
        XCTAssertGreaterThan(difference(before.splitDivider, after.splitDivider), 0.25,
                             "Diff divider must change color with the selected appearance")
        XCTAssertLessThan(difference(after.splitDivider, after.body), 0.2,
                          "Retained Diff split divider must not keep the original light CGColor")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let darkPicker = settings.popUpButtons.matching(
            NSPredicate(format: "value == %@", "Adwaita Dark")
        ).firstMatch
        XCTAssertTrue(darkPicker.waitForExistence(timeout: 12))
        darkPicker.click()
        let ayuDark = darkPicker.menuItems["Ayu"]
        XCTAssertTrue(ayuDark.waitForExistence(timeout: 12))
        ayuDark.click()
        let changedTheme = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let config = try? String(contentsOf: configuration, encoding: .utf8) else { return false }
            return config.contains("theme-dark = \"Ayu\"")
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changedTheme], timeout: 8), .completed,
                       "The real native Picker must have saved Ayu in the isolated fixture")
        let chosenTheme = settings.popUpButtons.matching(NSPredicate(format: "value == %@", "Ayu")).firstMatch
        XCTAssertTrue(chosenTheme.exists, "The real native Picker must display the chosen palette")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let changedDark = try capture("Native split diff, Ayu Dark without appearance change")
        XCTAssertGreaterThan(difference(changedDark.body, after.body), 0.03,
                             "Native diff must apply a new dark palette without changing appearance")
        XCTAssertLessThan(difference(changedDark.splitDivider, changedDark.body), 0.2,
                          "Native split divider must also update for dark-to-dark palette changes")

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(settings.waitForExistence(timeout: 12))
        let light = settings.descendants(matching: .tab)["Light"].firstMatch
        XCTAssertTrue(light.waitForExistence(timeout: 12))
        light.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(settings.waitForNonExistence(timeout: 12))
        let restored = try capture("Native split diff, restored Ayu Light")
        XCTAssertLessThan(difference(restored.splitDivider, before.splitDivider), 0.04,
                          "Split divider must restore its light color after dark-to-light")
    }

    func testClosedWorktreeDiffReopensWithFreshOriginalDocument() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("reopen-diff.swift",
                                    text: "let original = 1\nlet emoji = \"中文 🪨\"\n")
        try fixture.initializeGit()
        let updated = "let original = 2\nlet emoji = \"中文 🪨\"\n"
        try updated.write(to: file, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let gitDock = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(gitDock.waitForExistence(timeout: 20))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            gitDock.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.click()
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        XCTAssertEqual(editor.value as? String, updated)
        editor.click()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(editor.waitForNonExistence(timeout: 15),
                      "Closing the actual Diff tab must retire the editable native surface")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), updated)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        XCTAssertEqual(editor.value as? String, updated,
                       "Reopening must read a new clean original document, not a retired buffer")
        editor.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, updated,
                       "The closed tab's Undo stack must never become the reopened tab's history")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), updated)
    }

    func testCompactWorktreeDiffFindReplacesLongHTMLTailWithoutLosingOriginalBytes() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let block = #"<span data-k="10">ASCII 日本語 👩🏽‍💻 é שלום</span>"# + "\t"
        let marker = "BAILEY_DIFF_ORIGINAL_TAIL"
        let body = String(repeating: block, count: 4_000) + "<!--\(marker)-->\n"
        let original = "<html>\n" + body + "<p>deleted before saving</p>\n</html>\n"
        let changed = "<html>\n" + body + "</html>\n"
        let expected = changed.replacingOccurrences(of: marker, with: "BAILEY_DIFF_SAVED_TAIL")
        let file = try fixture.file("minified.html", text: original)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.long-line-width = 8192\n")
        try fixture.initializeGit()
        try Data(changed.utf8).write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let gitDock = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(gitDock.waitForExistence(timeout: 20))
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.click()
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        XCTAssertTrue(window.textViews["bailey.diff.baseline"].waitForExistence(timeout: 15))
        XCTAssertTrue(editor.isHittable)
        editor.click()
        app.typeKey("f", modifierFlags: .command)
        let find = window.textFields["bailey.find.query"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        find.click()
        find.typeKey("a", modifierFlags: .command)
        find.typeText(marker)
        let next = window.buttons["bailey.find.next"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: next)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
        next.click()

        window.buttons["bailey.find.replace-toggle"].click()
        let replace = window.textFields["bailey.find.replacement"]
        XCTAssertTrue(replace.waitForExistence(timeout: 10))
        replace.click()
        replace.typeText("BAILEY_DIFF_SAVED_TAIL")
        window.buttons["bailey.find.replace-all"].click()
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(expected.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 25), .completed,
                       "Replace and save must change only the original tail bytes, even when clipped")
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertFalse(window.textViews["bailey.diff.baseline"].exists)
        XCTAssertEqual(try Data(contentsOf: file), Data(expected.utf8))
    }

    func testUnifiedDeletedGlyphsAlignWithNativeSplitAndLiveText() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let removed = "MMMM deleted\n"
        let current = "MMMM retained\n    MMMM indented\n"
        let file = try fixture.file("glyph-origin.txt", text: removed + current)
        try fixture.initializeGit()
        let expected = Data(current.utf8)
        try expected.write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        try WorkspaceUITestSupport.clickVisible(change, in: window,
                                                viewport: window.scrollViews["bailey.git.changes.scroll"])
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let live = window.textViews["bailey.diff.worktree"]
        let baseline = window.textViews["bailey.diff.baseline"]
        XCTAssertTrue(live.waitForExistence(timeout: 15))
        XCTAssertFalse(baseline.exists)
        XCTAssertEqual(live.value as? String, current, "Deleted text is visible but never part of the editor buffer")

        let unified = try renderedStarts(live, named: "Unified: native source and virtual deletion")
        XCTAssertEqual(unified.count, 3, "Visible content must include the real deleted glyphs and both live lines")
        XCTAssertEqual(unified[0], unified[1], accuracy: 1, "The deleted row must not start left of live ink")
        XCTAssertGreaterThan(unified[2], unified[1] + 12, "Four actual leading spaces must still indent")

        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        XCTAssertTrue(baseline.waitForExistence(timeout: 15))
        let split = try renderedStarts(baseline, named: "Split: native Git baseline")
        XCTAssertEqual(split.count, 3)
        XCTAssertEqual(split[0], split[1], accuracy: 1, "Split uses the same native starting x as before")
        XCTAssertEqual(unified[0], split[0], accuracy: 1)
        XCTAssertEqual(try Data(contentsOf: file), expected)
    }

    func testShortUnifiedTOMLDiffDrawsSeparateOldAndNewRows() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let original = """
            version = 1
            current_task_id = "P1-T43"

            [[tasks]]
            id = "P1-T1"

            """
        let url = try fixture.file("todo.toml", text: original)
        try fixture.initializeGit()
        let current = original.replacingOccurrences(of: "T43", with: "T13")
        try Data(current.utf8).write(to: url, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(url, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.click()
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let editor = window.textViews["bailey.diff.worktree"]
        let baseline = window.textViews["bailey.diff.baseline"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertFalse(baseline.exists)
        XCTAssertEqual(editor.value as? String, current)
        let starts = try renderedStarts(editor, named: "Unified TOML: old and current digits on distinct rows",
                                        visibleHeight: 160)
        XCTAssertEqual(starts.count, 5, "Version, deleted/current assignment, heading and id must each paint distinct glyphs")
        XCTAssertEqual(starts[1], starts[2], accuracy: 1)
        XCTAssertEqual(try Data(contentsOf: url), Data(current.utf8))
    }

    func testCompactDiffOverviewRemainsAtRightEdgeAfterSplitToUnified() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\n")
        let file = try fixture.file("compact.txt", text: "old\n")
        try fixture.initializeGit()
        let long = (0..<160).map { "added \($0)\n" }.joined()
        try Data(long.utf8).write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root, clipboardIsReadOnly: true,
            showScrollBars: "WhenScrolling")
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        try WorkspaceUITestSupport.clickVisible(row, in: window,
                                                viewport: window.scrollViews["bailey.git.changes.scroll"])
        let layout = window.buttons["bailey.diff.layout"]
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        let editor = window.textViews["bailey.diff.worktree"]
        let baseline = window.textViews["bailey.diff.baseline"]
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertTrue(baseline.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, long)
        let scroll = window.scrollViews.containing(.textView, identifier: "bailey.diff.worktree").firstMatch
        XCTAssertTrue(scroll.exists)
        XCTAssertNotNil(scroll.scrollBars.allElementsBoundByIndex.first {
            $0.frame.height > $0.frame.width * 3
        }, "The initial long Diff needs a native vertical scroller")

        let compact = (0..<12).map { "new \($0)\n" }.joined()
        try Data(compact.utf8).write(to: file, options: .atomic)
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.value as? String == compact
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 20), .completed)
        let narrow = scroll.frame.width
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let expanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !baseline.exists && scroll.frame.width > narrow + 100
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 15), .completed)
        XCTAssertEqual(editor.value as? String, compact)

        let shot = window.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "Compact Diff after hidden scroller and split-to-unified resize"
        attachment.lifetime = .keepAlways
        add(attachment)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / window.frame.width
        let viewport = scroll.frame.intersection(window.frame)
            .offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        let left = Int((viewport.minX + 70) * scale)
        let right = min(bitmap.pixelsWide, Int(viewport.maxX * scale))
        let top = max(0, Int((viewport.minY + 5) * scale))
        let bottom = min(bitmap.pixelsHigh, Int((viewport.maxY - 20) * scale))
        XCTAssertGreaterThan(right - left, Int(100 * scale))
        XCTAssertGreaterThan(bottom, top)
        var markerColumns: [Int] = []
        for x in left..<right {
            var colored = 0
            for y in top..<bottom {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let red = pixel.redComponent > 0.45 && pixel.redComponent - pixel.greenComponent > 0.20
                let green = pixel.greenComponent > 0.45 && pixel.greenComponent - pixel.redComponent > 0.20
                if red || green { colored += 1 }
            }
            if CGFloat(colored) >= 6 * scale { markerColumns.append(x) }
        }
        let first = try XCTUnwrap(markerColumns.first, "The actual Git overview must remain visible")
        let last = try XCTUnwrap(markerColumns.last)
        print("COMPACT_DIFF_RAIL viewport=\(viewport) first=\(CGFloat(first)/scale) last=\(CGFloat(last)/scale)")
        XCTAssertGreaterThanOrEqual(first, right - Int(20 * scale),
                                    "No bright Git overview stripe may remain in the document interior")
        XCTAssertLessThanOrEqual(last - first + 1, Int(4 * scale), "Only one narrow rail may be painted")
        XCTAssertEqual(try Data(contentsOf: file), Data(compact.utf8))
    }

    private func renderedStarts(_ editor: XCUIElement, named name: String,
                                visibleHeight: CGFloat = 110) throws -> [CGFloat] {
        let shot = editor.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: shot.pngRepresentation))
        let scale = CGFloat(bitmap.pixelsWide) / editor.frame.width
        let width = min(Int(120 * scale), bitmap.pixelsWide / 3)
        let height = min(Int(visibleHeight * scale), bitmap.pixelsHigh)
        var ranges: [(start: Int, height: Int)] = []
        var inkStart: Int?
        var inkRows = 0
        for y in 0..<height {
            let background = try XCTUnwrap(
                bitmap.colorAt(x: 2 * width, y: y)?.usingColorSpace(.sRGB)
            )
            func hasInk(_ x: Int) -> Bool {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return max(abs(pixel.redComponent - background.redComponent),
                           abs(pixel.greenComponent - background.greenComponent),
                           abs(pixel.blueComponent - background.blueComponent)) > 0.30
            }
            if let first = (0..<width).first(where: hasInk),
               let last = (0..<width).reversed().first(where: hasInk),
               CGFloat(last - first) > 8 * scale { // The native caret is not text ink.
                inkStart = min(inkStart ?? first, first)
                inkRows += 1
            } else if let start = inkStart {
                ranges.append((start, inkRows))
                inkStart = nil
                inkRows = 0
            }
        }
        return ranges.filter { CGFloat($0.height) >= 4 * scale }.map { CGFloat($0.start) / scale }
    }

    func testUnifiedShowAllDiffKeepsVisibleLongLineWhenWindowWidens() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let marker = "WARM_SHOW_ALL_TAIL"
        let fragment = #"<span>ASCII 日本語 👩🏽‍💻 é שלום</span>"# + "\t"
        let contents = "<main>\n" + String(repeating: fragment, count: 1_800)
            + "<!--\(marker)--></main>\n<p>following Git row</p>\n"
        let file = try fixture.file("warm-wrap.html", text: "<main>before</main>\n<p>removed row</p>\n")
        _ = try fixture.file(".config/bailey-dev/config.toml", text: """
            theme = "light"
            editor.long-line-width = -1
            """)
        try fixture.initializeGit()
        let expected = Data(contents.utf8)
        try expected.write(to: file, options: .atomic)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        change.click()
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 20))
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        XCTAssertFalse(window.textViews["bailey.diff.baseline"].exists)
        XCTAssertEqual(editor.value as? String, contents)

        editor.click()
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 10))
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText(marker)
        let count = window.staticTexts["bailey.find.count"]
        let found = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (count.value as? String ?? count.label) == "1 of 1"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [found], timeout: 15), .completed)
        window.buttons["bailey.find.next"].click()

        func capture(_ title: String) {
            let shot = XCTAttachment(screenshot: window.screenshot())
            shot.name = title
            shot.lifetime = .keepAlways
            add(shot)
        }
        let before = window.frame
        capture("Unified Show All Diff, matched tail before window resize")
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 0.004, dy: 0.995))
        corner.click(forDuration: 0.25,
                     thenDragTo: corner.withOffset(CGVector(dx: -135, dy: 0)))
        let widened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.frame.width > before.width + 75
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [widened], timeout: 12), .completed,
                       "A real window resize must change the allocated Diff viewport width")
        print("DIFF_SHOW_ALL_WINDOW before=\(before.size) after=\(window.frame.size)")
        XCTAssertEqual(window.frame.height, before.height, accuracy: 8)
        XCTAssertEqual(query.value as? String, marker)
        XCTAssertEqual(count.value as? String ?? count.label, "1 of 1")
        XCTAssertEqual(editor.value as? String, contents)
        capture("Unified Show All Diff, matched tail after window resize")
        XCTAssertEqual(try Data(contentsOf: file), expected)
    }

    func testLongWorktreeDiffLeavesAnotherSourceTabUsableDuringSwitchAndClose() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let filename = "rapid-long.html"
        let file = try fixture.file(filename, text: "<main>before</main>\r\n<p>deleted</p>\r\n")
        let controlText = "let independent = \"中文 👩🏽‍💻\"\n"
        let control = try fixture.file("independent.swift", text: controlText)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.long-line-width = -1\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        let index = try fixture.git(["write-tree"])
        let payload = WorkspaceUITestFixture.longDiffWorktreeBytes()
        XCTAssertEqual(payload.count, 850_000)
        try payload.write(to: file, options: .atomic)
        XCTAssertEqual(try fixture.git(["status", "--porcelain", "--", filename, control.lastPathComponent]),
                       Data(" M \(filename)\n".utf8))

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let controlRow = WorkspaceUITestSupport.fileRow(control, in: window)
        XCTAssertTrue(controlRow.waitForExistence(timeout: 20))
        controlRow.doubleClick()
        let controlTab = WorkspaceUITestSupport.fileTab(control, in: window)
        let diffTab = window.buttons[filename]
        let diffEditor = window.textViews["bailey.diff.worktree"]
        let clock = ContinuousClock()

        // Gate on the real editable surface after dismissal, never read the large AX value in a timing path.
        func expectControl() {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard controlTab.exists, controlTab.isSelected, !diffEditor.exists else { return false }
                let editor = window.textViews.firstMatch
                return editor.exists && editor.isHittable && (editor.value as? String) == controlText
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed,
                           "The independent, already open native source must be usable")
        }
        expectControl()
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let cold = clock.now
        row.click()
        XCTAssertTrue(diffTab.waitForExistence(timeout: 8))
        controlTab.click()
        expectControl()
        let switched = cold.duration(to: clock.now)
        print("LONG_DIFF_ROUTE cold open + source switch (including XCTest IPC): \(switched)")

        // Force real glyph publication before timing close; the canonical
        // editable surface itself mounts even while a long paragraph prepares.
        diffTab.click()
        XCTAssertTrue(diffEditor.waitForExistence(timeout: 20))
        let preparing = WorkspaceUITestSupport.element("bailey.diff.preparing", in: app)
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 55))
        diffEditor.click()
        let close = clock.now
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(diffTab.waitForNonExistence(timeout: 8))
        expectControl()
        let closed = close.duration(to: clock.now)
        print("LONG_DIFF_ROUTE loaded Diff close + source usable (including XCTest IPC): \(closed)")

        // Prove keyboard input reaches the native source after close and Undo
        // does not touch the closed Diff's bytes or consume its history.
        let editor = window.textViews.firstMatch
        editor.click()
        app.typeKey("x", modifierFlags: [])
        XCTAssertNotEqual(editor.value as? String, controlText)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, controlText)

        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.click()
        XCTAssertTrue(diffEditor.waitForExistence(timeout: 20))
        XCTAssertTrue((diffEditor.value as? String)?.utf8.elementsEqual(payload) == true,
                      "Reopen must display the complete original byte sequence, not a clipped projection")
        XCTAssertEqual(try Data(contentsOf: file), payload)
        XCTAssertEqual(try Data(contentsOf: control), Data(controlText.utf8))
        XCTAssertEqual(try fixture.git(["write-tree"]), index)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        // Check the gross UI stalls after the independent durability assertions
        // so a slow cohort still records what happened on close and reopen.
        XCTAssertLessThan(switched, .seconds(8), "Opening Diff must not block a switch to another tab")
        XCTAssertLessThan(closed, .seconds(8), "Closing the loaded Diff must not block the next tab")
    }


    func testClosingPendingShowAllThenSwitchingLayoutNeverStealsEditableSourceInput() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("pending.html", text: "<p>old line</p>\r\n")
        let controlText = "let independent = 123\n"
        let control = try fixture.file("control.swift", text: controlText)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "editor.long-line-width = -1\n")
        try fixture.initializeGit()
        let bytes = WorkspaceUITestFixture.longDiffWorktreeBytes(), tree = try fixture.git(["write-tree"])
        try bytes.write(to: file, options: .atomic)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: fixture.root, project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let controlRow = WorkspaceUITestSupport.fileRow(control, in: window)
        XCTAssertTrue(controlRow.waitForExistence(timeout: 20))
        controlRow.doubleClick()
        let neighbor = WorkspaceUITestSupport.fileTab(control, in: window)
        XCTAssertTrue(neighbor.waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let tab = window.buttons[file.lastPathComponent]
        let preparing = WorkspaceUITestSupport.element("bailey.diff.preparing", in: app)
        let edit = window.textViews["bailey.diff.worktree"]
        let layout = window.buttons["bailey.diff.layout"]
        func openPendingUnifiedDiff() {
            row.click()
            // A previous test (or session) can leave Split selected. Its native
            // rows must stay aligned, so Show All does not defer glyph work there.
            WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
            XCTAssertTrue(preparing.exists || preparing.waitForExistence(timeout: 10),
                          "Exercise an actual pending native layout")
        }
        openPendingUnifiedDiff()
        XCTAssertTrue(edit.exists, "The real source editor remains mounted while only its heavy paragraph prepares")
        // Single-click in the changes list deliberately leaves keyboard focus with Git.
        // Activate the actual document tab before sending its Close shortcut.
        tab.click()
        XCTAssertTrue(tab.isSelected)
        XCTAssertTrue(preparing.exists, "Close the foreground tab before its layout completes")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 8))
        XCTAssertTrue(neighbor.isSelected)
        let controlEdit = window.textViews.firstMatch
        XCTAssertEqual(controlEdit.value as? String, controlText)
        controlEdit.click()
        app.typeKey("x", modifierFlags: [])
        XCTAssertNotEqual(controlEdit.value as? String, controlText)
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(controlEdit.value as? String, controlText)
        app.typeKey("f", modifierFlags: .command)
        let find = window.textFields["bailey.find.query"]
        XCTAssertTrue(find.waitForExistence(timeout: 8))
        find.click()
        find.typeKey("a", modifierFlags: .command)
        find.typeText("independent")
        let count = WorkspaceUITestSupport.element("bailey.find.count", in: app)
        let matched = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            count.exists && (count.value as? String ?? count.label) == "1 of 1"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [matched], timeout: 8), .completed)
        app.typeKey(.escape, modifierFlags: [])

        // Reopen and supersede the new native graph with the split layout.
        // Its stale completion must not replace the live, user-edited split pane.
        openPendingUnifiedDiff()
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        XCTAssertTrue(window.textViews["bailey.diff.baseline"].waitForExistence(timeout: 22))
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertTrue((edit.value as? String)?.utf8.elementsEqual(bytes) == true)
        edit.click()
        edit.typeKey(.downArrow, modifierFlags: .command)
        edit.typeText("DRAFT")
        let changed = try XCTUnwrap(edit.value as? String)
        XCTAssertNotEqual(Data(changed.utf8), bytes)
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        XCTAssertTrue(window.textViews["bailey.diff.baseline"].waitForNonExistence(timeout: 24))
        XCTAssertEqual(edit.value as? String, changed, "A layout change must preserve the dirty real document")
        edit.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue((edit.value as? String)?.utf8.elementsEqual(bytes) == true)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(tab.waitForNonExistence(timeout: 8))
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: control), Data(controlText.utf8))
        XCTAssertEqual(try fixture.git(["write-tree"]), tree)
    }


    func testTypingWithin850kMixedDiffAndZoomNeverBlocksAnAlreadyOpenNeighbor() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("live-mixed.html", text: "<main>before</main>\n")
        let controlText = "let unaffected = 42\n"
        let control = try fixture.file("neighbor.swift", text: controlText)
        let config = try fixture.file(".config/bailey-dev/config.toml", text: "editor.long-line-width = -1\neditor.font-size = 13\n")
        try fixture.initializeGit()
        let tree = try fixture.git(["write-tree"])
        let original = WorkspaceUITestFixture.longDiffWorktreeBytes()
        try original.write(to: file, options: .atomic)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                     project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("e", modifierFlags: [.command, .shift])
        let controlRow = WorkspaceUITestSupport.fileRow(control, in: window)
        XCTAssertTrue(controlRow.waitForExistence(timeout: 20))
        controlRow.doubleClick()
        let neighbor = WorkspaceUITestSupport.fileTab(control, in: window)
        XCTAssertTrue(neighbor.waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.click()
        let preparing = WorkspaceUITestSupport.element("bailey.diff.preparing", in: app)
        let editor = window.textViews["bailey.diff.worktree"]
        let diffTab = window.buttons[file.lastPathComponent]
        XCTAssertTrue(editor.waitForExistence(timeout: 35))
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 48))
        // A unique real range makes the same edit reproducible in baseline and candidate.
        let marker = "BAILEY_LONG_CLOSE_TAIL"
        let markerBytes = try XCTUnwrap(original.range(of: Data(marker.utf8)))
        var expected = original
        expected.replaceSubrange(markerBytes, with: "x".utf8)
        XCTAssertGreaterThan(markerBytes.lowerBound, 800_000)
        editor.click()
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 10))
        query.click()
        query.typeKey("a", modifierFlags: .command)
        query.typeText(marker)
        let count = WorkspaceUITestSupport.element("bailey.find.count", in: app)
        let found = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            count.exists && (count.value as? String ?? count.label) == "1 of 1"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [found], timeout: 18), .completed)
        window.buttons["bailey.find.next"].click()
        window.buttons["bailey.find.close"].click()
        XCTAssertTrue(query.waitForNonExistence(timeout: 8))
        print("LIVE_MIXED_GUI unique in-paragraph selection bytes=\(markerBytes) mappedUTF16=\((String(decoding: original, as: UTF8.self) as NSString).range(of: marker))")
        let clock = ContinuousClock(), start = clock.now
        app.typeKey("x", modifierFlags: [])
        neighbor.click()
        XCTAssertTrue(neighbor.isSelected)
        XCTAssertEqual(window.textViews.firstMatch.value as? String, controlText)
        let leave = start.duration(to: clock.now)
        print("LIVE_MIXED_GUI real keystroke inside 850k paragraph + neighbor ready: \(leave)")
        diffTab.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        let changed = try XCTUnwrap(editor.value as? String)
        XCTAssertTrue(changed.utf8.elementsEqual(expected),
                      "The real key must replace exactly the unique marker's raw bytes, not edit a short neighboring line")
        print("LIVE_MIXED_GUI verified replacement: \(markerBytes) -> 1 byte; all other \(original.count - markerBytes.count) bytes unchanged")
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 48))
        editor.click()
        let zoom = clock.now
        app.typeKey("+", modifierFlags: .command)
        neighbor.click()
        XCTAssertTrue(neighbor.isSelected)
        XCTAssertEqual(window.textViews.firstMatch.value as? String, controlText)
        let zoomLeave = zoom.duration(to: clock.now)
        print("LIVE_MIXED_GUI real zoom of dirty paragraph + neighbor ready: \(zoomLeave)")
        let persistedZoom = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: config, encoding: .utf8))?.split(separator: "\n")
                .contains("editor.font-size = 14") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [persistedZoom], timeout: 5), .completed,
                       "The real editable Diff, not a neighboring panel, must receive the zoom")
        diffTab.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 48))
        XCTAssertEqual(editor.value as? String, changed)
        editor.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue((editor.value as? String)?.utf8.elementsEqual(original) == true)
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == original
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
        XCTAssertEqual(try fixture.git(["write-tree"]), tree)
        XCTAssertLessThan(leave, .seconds(8))
        XCTAssertLessThan(zoomLeave, .seconds(8))
    }

    func testFoldedWorktreeFindNextReplacesHiddenMatchWithoutChangingOtherLines() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        var lines = (0..<320).map { "line \($0)\n" }
        lines[20] = "line 20 UNIQUE_HIDDEN_FINDER\n"
        let original = lines.joined()
        let changed = original.replacingOccurrences(of: "line 160\n", with: "changed 160\n")
        let file = try fixture.file("folded-find.txt", text: original)
        try fixture.initializeGit()
        try changed.write(to: file, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let gitDock = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(gitDock.waitForExistence(timeout: 20))
        let gitHittable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            gitDock.exists && gitDock.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [gitHittable], timeout: 12), .completed,
                       "Wait for the Git Manager panel layout before querying Changes")
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.click()
        let editor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(editor.waitForExistence(timeout: 20))
        XCTAssertEqual(editor.value as? String, changed)
        let folded = window.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "unmodified lines")
        )
        XCTAssertTrue(folded.firstMatch.waitForExistence(timeout: 15))
        editor.click()
        app.typeKey("f", modifierFlags: .command)
        let find = window.textFields["bailey.find.query"]
        XCTAssertTrue(find.waitForExistence(timeout: 10))
        find.click()
        find.typeKey("a", modifierFlags: .command)
        find.typeText("UNIQUE_HIDDEN_FINDER")
        XCTAssertEqual(find.value as? String, "UNIQUE_HIDDEN_FINDER",
                       "Native Find can inherit the user's prior search; the fixture must replace it")
        let next = window.buttons["bailey.find.next"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: next)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        next.click()
        window.buttons["bailey.find.replace-toggle"].click()
        let replace = window.textFields["bailey.find.replacement"]
        XCTAssertTrue(replace.waitForExistence(timeout: 10),
                      "Native Replace must be available without leaving the folded editor")
        replace.click()
        replace.typeKey("a", modifierFlags: .command)
        replace.typeText("FOUND20")
        let replaceAll = window.buttons["bailey.find.replace-all"]
        XCTAssertTrue(replaceAll.waitForExistence(timeout: 10))
        replaceAll.click()
        let expected = changed.replacingOccurrences(of: "UNIQUE_HIDDEN_FINDER", with: "FOUND20")
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.exists && (editor.value as? String) == expected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 10), .completed,
                       "Find Next must select the hidden original text without replacing other lines")
        XCTAssertTrue(folded.firstMatch.exists,
                      "Replacing one hidden match must keep other unchanged context folded")
        app.typeKey("s", modifierFlags: .command)
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: file, encoding: .utf8)) == expected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                       "The real file must contain precisely the Find replacement")
        XCTAssertEqual(editor.value as? String, expected)
    }

    func testWorktreeDiffEditsAndPersistsRealGitFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("diff-edit.swift", text: "let value = 1\n")
        try fixture.initializeGit()
        let original = "let value = 2\n"
        let updated = "let value = 3 // 中文 👋\n"
        try original.write(to: file, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true
        )

        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let git = WorkspaceUITestSupport.element("bailey.dock.git", in: app)
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        XCTAssertTrue(git.isSelected, "Git Manager must be displayed before selecting changes")
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        change.click()

        XCTAssertFalse(window.radioGroups["bailey.diff.mode"].exists,
                       "Worktree Diff must open directly into its editable native surface")
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        let editor = window.textViews["bailey.diff.worktree"]
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        let baseline = window.textViews["bailey.diff.baseline"]
        XCTAssertTrue(baseline.waitForExistence(timeout: 15))
        XCTAssertTrue((baseline.value as? String ?? "").contains("let value = 1"))
        XCTAssertEqual(window.textViews.count, 2,
                       "Split must retain the old readonly side and the current editable side")
        XCTAssertEqual(editor.value as? String, original)
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        editor.typeText("7")
        XCTAssertEqual(editor.value as? String, "7", "A normal edit must reach the right-hand editor")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, original, "One ASCII edit must undo in Split without Find")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(editor.value as? String, "7")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, original)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8),
                       "Typing and Undo in the focused editor must not save")
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, original,
                       "Worktree Diff must expose the live worktree content, not the old Git revision")
        let firstFrame = XCTAttachment(screenshot: window.screenshot())
        firstFrame.name = "Worktree editor with first-line deletion ghost"
        firstFrame.lifetime = .keepAlways
        add(firstFrame)
        app.typeKey("f", modifierFlags: .command)
        let find = window.textFields["bailey.find.query"]
        XCTAssertTrue(find.waitForExistence(timeout: 10),
                      "Command-F must open the native Find bar in the actual Worktree Diff")
        XCTAssertEqual(find.value as? String, "")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(find.waitForNonExistence(timeout: 10), "Escape must dismiss the empty Find bar")
        XCTAssertEqual(editor.value as? String, original)
        editor.click()
        app.typeKey("a", modifierFlags: .command)
        editor.typeText(updated)
        XCTAssertEqual(editor.value as? String, updated)
        app.typeKey("z", modifierFlags: .command)
        let undone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.exists && (editor.value as? String) != updated
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [undone], timeout: 10), .completed,
                       "Actual Command-Z must change the worktree editor buffer")
        let beforeRedo = try XCTUnwrap(editor.value as? String)
        app.typeKey("z", modifierFlags: [.command, .shift])
        let redone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            editor.exists && (editor.value as? String) == updated
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [redone], timeout: 10), .completed,
                       "Actual Command-Shift-Z must restore the original edit")
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
        app.typeKey("s", modifierFlags: .command)

        let saved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: file)) == Data(updated.utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 15), .completed,
                       "Diff Command-S must persist exact native bytes in the selected Git worktree")

        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        XCTAssertTrue(baseline.waitForExistence(timeout: 15))
        baseline.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, updated,
                       "The read-only left-hand pane cannot undo the writable right-hand text")
        XCTAssertTrue((baseline.value as? String ?? "").contains("let value = 1"))
        XCTAssertEqual(try Data(contentsOf: file), Data(updated.utf8))
        editor.click()
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, beforeRedo,
                       "Saving unchanged document identity and switching sides must retain Undo")
        app.typeKey("z", modifierFlags: [.command, .shift])
        XCTAssertEqual(editor.value as? String, updated)
        XCTAssertEqual(try Data(contentsOf: file), Data(updated.utf8))
    }
}

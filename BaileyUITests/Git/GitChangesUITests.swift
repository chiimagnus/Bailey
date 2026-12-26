import Foundation
import XCTest

@MainActor
final class GitChangesUITests: XCTestCase {
    private func refreshGit(in app: XCUIApplication) {
        let file = app.menuBars.menuBarItems["File"]
        file.click()
        let git = file.menuItems["Git"]
        git.hover()
        let refresh = git.menuItems["Refresh Git Status"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 8))
        XCTAssertTrue(refresh.isEnabled)
        refresh.click()
    }

    func testSectionDisclosureSurvivesProjectSwitchAndGitPanelRemount() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let conflict = try fixture.file("conflicted.txt", text: "base\n")
        let nested = try fixture.file("subproject/anchor.txt", text: "same repository\n")
            .deletingLastPathComponent()
        try fixture.initializeGit()
        try fixture.git(["switch", "-c", "topic"])
        try Data("topic\n".utf8).write(to: conflict)
        try fixture.git(["commit", "-qam", "topic"])
        try fixture.git(["switch", "main"])
        try Data("main\n".utf8).write(to: conflict)
        try fixture.git(["commit", "-qam", "main"])
        XCTAssertThrowsError(try fixture.git(["merge", "--no-commit", "topic"]))
        let stages = try fixture.git(["ls-files", "-u"])
        XCTAssertEqual(String(decoding: stages, as: UTF8.self).split(separator: "\n").count, 3)
        let staged = try fixture.file("staged.txt", text: "index\n")
        try fixture.git(["add", "--", "staged.txt"])
        let changed = try fixture.file("changed.txt", text: "worktree\n")
        let head = try fixture.git(["rev-parse", "HEAD"])
        let status = try fixture.git(["status", "--porcelain=v1"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let titles = ["MERGE CHANGES", "STAGED CHANGES", "CHANGES", "GIT GRAPH"]
        func header(_ title: String) -> XCUIElement { window.buttons[title].firstMatch }
        func check(_ title: String, collapsed: Bool) {
            let item = header(title)
            let state = collapsed ? "Collapsed" : "Expanded"
            let match = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                item.exists && item.value as? String == state
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 15), .completed,
                           "\(title) should be \(state): " + window.debugDescription)
        }
        func toggle(_ title: String, collapsed: Bool) {
            check(title, collapsed: !collapsed)
            header(title).click()
            check(title, collapsed: collapsed)
        }
        func projectRow(_ path: URL) -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "value == %@", path.path)).firstMatch
        }
        func select(_ path: URL) {
            let row = projectRow(path)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.click()
            let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                row.exists && row.isSelected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 10), .completed)
            app.typeKey("g", modifierFlags: [.command, .shift])
        }

        for title in titles { toggle(title, collapsed: true) }
        toggle("Current branch, main", collapsed: true)
        XCTAssertTrue(header("CHANGES").waitForNonExistence(timeout: 5))
        app.typeKey("a", modifierFlags: [.command, .shift])
        try WorkspaceUITestSupport.choose(nested, in: app)
        select(nested)
        // A second project in the same repository starts independently.
        check("Current branch, main", collapsed: false)
        for title in titles { check(title, collapsed: false) }
        toggle("CHANGES", collapsed: true)

        select(fixture.root)
        check("Current branch, main", collapsed: true)
        check("GIT GRAPH", collapsed: true)
        select(nested)
        check("Current branch, main", collapsed: false)
        for title in titles { check(title, collapsed: title == "CHANGES") }
        select(fixture.root)
        check("Current branch, main", collapsed: true)
        check("GIT GRAPH", collapsed: true)

        // Hiding/remounting Git must not erase manual section choices.
        app.typeKey("e", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.files", in: app).waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        check("Current branch, main", collapsed: true)
        toggle("Current branch, main", collapsed: false)
        for title in titles { check(title, collapsed: true) }

        // A group that vanishes and later returns retains its project choice.
        try FileManager.default.removeItem(at: changed)
        XCTAssertTrue(header("CHANGES").waitForNonExistence(timeout: 25))
        try Data("worktree\n".utf8).write(to: changed)
        check("CHANGES", collapsed: true)
        refreshGit(in: app)
        for title in titles { check(title, collapsed: true) }

        // Reopening each group still reveals its real content.
        for title in titles { toggle(title, collapsed: false) }
        for file in [conflict, staged, changed] {
            XCTAssertTrue(WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
                .waitForExistence(timeout: 15))
        }
        XCTAssertTrue(window.scrollViews["bailey.git.graph.scroll"].waitForExistence(timeout: 15))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["ls-files", "-u"]), stages)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), status)
    }

    func testChangesHeadersShowFileCountsThenLineStatisticsAndKeepThemWhenCollapsed() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("dual.swift", text: "old\nkeep\n")
        try fixture.initializeGit()
        try Data("new-a\nnew-b\nkeep\n".utf8).write(to: file)
        try fixture.git(["add", "--", "dual.swift"])
        try Data("new-a\nnew-b\nkeep\nmore\n".utf8).write(to: file)
        _ = try fixture.file("new.txt", text: "one\ntwo\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        func element(_ section: String, _ suffix: String) -> XCUIElement {
            window.descendants(matching: .any)["bailey.git.changes." + section + "." + suffix].firstMatch
        }
        func check(_ section: String, title: String, files: Int, added: Int, removed: Int) {
            let count = element(section, "files")
            let plus = element(section, "insertions")
            let minus = element(section, "deletions")
            XCTAssertTrue(plus.waitForExistence(timeout: 15), window.debugDescription)
            XCTAssertTrue(minus.exists)
            XCTAssertTrue(count.exists)
            XCTAssertTrue([count.label, count.value as? String ?? ""].contains(String(files)))
            XCTAssertFalse(Set([plus.label, plus.value as? String ?? ""]).isDisjoint(with: ["+\(added)", "\(added) insertions", "\(added) insertion"]), plus.debugDescription)
            XCTAssertFalse(Set([minus.label, minus.value as? String ?? ""]).isDisjoint(with: ["−\(removed)", "\(removed) deletions", "\(removed) deletion"]), minus.debugDescription)
            let header = window.buttons[title].firstMatch
            XCTAssertTrue(header.exists)
            XCTAssertLessThanOrEqual(header.frame.maxX, count.frame.minX + 1)
            XCTAssertLessThanOrEqual(count.frame.minX - header.frame.maxX, 12,
                                     "The file count must stay next to the section title")
            XCTAssertLessThanOrEqual(count.frame.maxX, plus.frame.minX + 1)
            XCTAssertLessThanOrEqual(plus.frame.maxX, minus.frame.minX + 1)
            let viewport = window.scrollViews["bailey.git.changes.scroll"]
            XCTAssertLessThanOrEqual(viewport.frame.maxX - minus.frame.maxX, 32,
                                     "The deletion count must stay at the trailing edge")
            XCTAssertEqual(header.frame.midY, minus.frame.midY, accuracy: 3)
        }
        check("staged", title: "STAGED CHANGES", files: 1, added: 2, removed: 1)
        check("unstaged", title: "CHANGES", files: 2, added: 3, removed: 0)
        XCTAssertFalse(window.buttons["Filter Changed Files"].exists)
        XCTAssertFalse(window.textFields["Filter changed files"].exists)
        XCTAssertFalse(window.buttons["Refresh Git Status"].exists)
        XCTAssertFalse(window.descendants(matching: .any)["bailey.git.more-actions"].firstMatch.exists)
        let branch = window.descendants(matching: .any)["bailey.git.branch-menu"].firstMatch
        XCTAssertTrue(branch.exists, window.debugDescription)
        let pathLabels = window.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", fixture.root.path, fixture.root.path))
        XCTAssertFalse(pathLabels.allElementsBoundByIndex.contains { $0.frame.intersects(branch.frame) },
                       "The Git branch heading must not repeat the project path")
        window.buttons["CHANGES"].firstMatch.click()
        check("unstaged", title: "CHANGES", files: 2, added: 3, removed: 0)
        try Data("new-a\nnew-b\nkeep\nmore\nlast\n".utf8).write(to: file)
        let plus = element("unstaged", "insertions")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            plus.exists && !Set([plus.label, plus.value as? String ?? ""]).isDisjoint(with: ["+4", "4 insertions"])
        }, object: nil)], timeout: 15), .completed)
        check("staged", title: "STAGED CHANGES", files: 1, added: 2, removed: 1)
        check("unstaged", title: "CHANGES", files: 2, added: 4, removed: 0)
    }

    func testCommitAreaKeepsLocalCommitAndExplicitRemoteActionsSeparate() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("tracked.txt", text: "initial\n")
        try fixture.initializeGit()
        let remote = try WorkspaceUITestFixture(in: self)
        try fixture.git(["init", "-q", "--bare", "-b", "main", remote.root.path])
        try fixture.git(["remote", "add", "origin", remote.root.path])
        try fixture.git(["push", "-q", "-u", "origin", "main"])
        _ = try fixture.file("outgoing.txt", text: "one outgoing commit\n")
        try fixture.git(["add", "--", "outgoing.txt"])
        try fixture.git(["commit", "-qm", "Local outgoing commit"])
        let outgoing = try fixture.git(["rev-parse", "HEAD"])
        let initial = try fixture.git(["--git-dir", remote.root.path, "rev-parse", "refs/heads/main"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let branch = window.descendants(matching: .any)["bailey.git.branch-menu"].firstMatch
        let tracking = window.descendants(matching: .any)["bailey.git.tracking"].firstMatch
        let ahead = window.descendants(matching: .any)["bailey.git.tracking.ahead"].firstMatch
        let sync = window.buttons["Sync Changes"]
        XCTAssertTrue(branch.waitForExistence(timeout: 20))
        XCTAssertTrue(tracking.waitForExistence(timeout: 20))
        let input = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        let commit = window.buttons["Commit"]
        XCTAssertTrue(commit.waitForExistence(timeout: 20))
        XCTAssertTrue(input.exists)
        XCTAssertFalse(commit.isEnabled)
        XCTAssertFalse(sync.exists, "A clean worktree must not expose a remote-write button")
        let originalFrame = commit.frame
        XCTAssertEqual(branch.frame.midY, tracking.frame.midY, accuracy: 3)
        XCTAssertTrue([tracking.label, tracking.value as? String ?? ""].contains("origin/main"), tracking.debugDescription)
        XCTAssertTrue(ahead.waitForExistence(timeout: 10))
        XCTAssertEqual(branch.frame.midY, ahead.frame.midY, accuracy: 3)
        XCTAssertFalse(Set([ahead.label, ahead.value as? String ?? ""]).isDisjoint(with: ["1 outgoing commit", "1 outgoing commits", "↑1"]), ahead.debugDescription)
        XCTAssertFalse(window.buttons["Sync Changes 1↑"].exists)
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = "Compact Git branch and upstream"
        attachment.lifetime = .keepAlways
        add(attachment)
        branch.rightClick()
        for name in ["Fetch", "Pull (Fast-forward Only)", "Push", "Reset…", "Clean…"] {
            let option = app.menuItems[name]
            XCTAssertTrue(option.waitForExistence(timeout: 5), name)
            XCTAssertTrue(option.isEnabled, name)
        }
        for name in ["Sync Changes", "Stash…", "Pop Latest Stash…", "Reveal Repository in Finder", "Publish Branch"] {
            XCTAssertFalse(app.menuItems[name].exists, name)
        }
        app.typeKey(.escape, modifierFlags: [])
        _ = try fixture.file("local.txt", text: "local only\n")
        let smartCommit = window.buttons["Commit All Changes"]
        XCTAssertTrue(smartCommit.waitForExistence(timeout: 15))
        XCTAssertFalse(sync.exists)
        branch.rightClick()
        XCTAssertFalse(app.menuItems["Sync Changes"].exists)
        XCTAssertTrue(app.menuItems["Push"].exists)
        let fetch = app.menuItems["Fetch"]
        XCTAssertTrue(fetch.isEnabled)
        fetch.click()
        XCTAssertTrue(fetch.waitForNonExistence(timeout: 8))
        input.click()
        input.typeText("Local only")
        XCTAssertEqual(input.value as? String, "Local only")
        smartCommit.rightClick()
        XCTAssertTrue(window.menuItems["Commit All Changes"].waitForExistence(timeout: 8))
        XCTAssertTrue(window.menuItems["Amend Last Commit"].exists)
        for name in ["Sync Changes", "Push", "Fetch", "Pull (Fast-forward Only)", "Publish Branch"] {
            XCTAssertFalse(window.menuItems[name].exists, name)
        }
        app.typeKey(.return, modifierFlags: .command)
        let committed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["log", "-1", "--format=%s"])) == Data("Local only\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [committed], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD^"]), outgoing)
        XCTAssertEqual(try fixture.git(["show", "HEAD:local.txt"]), Data("local only\n".utf8))
        XCTAssertEqual(try fixture.git(["--git-dir", remote.root.path, "rev-parse", "refs/heads/main"]), initial,
                       "Local commit must not publish any commit")
        XCTAssertTrue(commit.waitForExistence(timeout: 15))
        XCTAssertEqual(commit.frame.midX, originalFrame.midX, accuracy: 1)
        XCTAssertEqual(commit.frame.midY, originalFrame.midY, accuracy: 1)
        XCTAssertFalse(sync.exists)
        let expected = try fixture.git(["rev-parse", "HEAD"])
        branch.rightClick()
        let push = app.menuItems["Push"]
        XCTAssertTrue(push.waitForExistence(timeout: 8))
        XCTAssertFalse(app.menuItems["Sync Changes"].exists)
        push.click()
        let delivered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["--git-dir", remote.root.path, "rev-parse", "refs/heads/main"])) == expected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 25), .completed)
        XCTAssertEqual(try fixture.git(["rev-parse", "refs/remotes/origin/main"]), expected)
        XCTAssertTrue(sync.waitForNonExistence(timeout: 20), window.debugDescription)
        XCTAssertTrue(ahead.waitForNonExistence(timeout: 10), window.debugDescription)
        XCTAssertTrue(tracking.exists, window.debugDescription)
        XCTAssertTrue([tracking.label, tracking.value as? String ?? ""].contains("origin/main"), tracking.debugDescription)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), expected)
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testBranchMenuPublishesExplicitlyAndPullsWithoutPushing() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("tracked.txt", text: "initial\n")
        try fixture.initializeGit()
        let remote = try WorkspaceUITestFixture(in: self)
        try fixture.git(["init", "-q", "--bare", "-b", "main", remote.root.path])
        try fixture.git(["remote", "add", "origin", remote.root.path])
        let initial = try fixture.git(["rev-parse", "HEAD"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let branch = window.descendants(matching: .any)["bailey.git.branch-menu"].firstMatch
        let tracking = window.descendants(matching: .any)["bailey.git.tracking"].firstMatch
        let behind = window.descendants(matching: .any)["bailey.git.tracking.behind"].firstMatch
        let sync = window.buttons["Sync Changes"]
        let commit = window.buttons["Commit"]
        XCTAssertTrue(branch.waitForExistence(timeout: 20))
        XCTAssertTrue(commit.waitForExistence(timeout: 20))
        XCTAssertFalse(commit.isEnabled)
        XCTAssertFalse(sync.exists)
        XCTAssertEqual(try fixture.git(["ls-remote", "--heads", "origin"]), Data())
        branch.rightClick()
        let publish = app.menuItems["Publish Branch"]
        XCTAssertTrue(publish.waitForExistence(timeout: 8))
        XCTAssertFalse(app.menuItems["Push"].exists)
        XCTAssertFalse(app.menuItems["Sync Changes"].exists)
        publish.click()
        XCTAssertTrue(tracking.waitForExistence(timeout: 20))
        XCTAssertEqual(try fixture.git(["--git-dir", remote.root.path, "rev-parse", "refs/heads/main"]), initial)

        // Advance the bare remote independently, while retaining the local HEAD.
        let upstream = try fixture.git(["clone", "-q", remote.root.path, fixture.root
            .appendingPathComponent(".git/upstream-fixture").path])
        XCTAssertEqual(upstream, Data())
        let upstreamPath = fixture.root.appendingPathComponent(".git/upstream-fixture").path
        try fixture.git(["-C", upstreamPath, "-c", "user.name=Branch Test", "-c", "user.email=branch@invalid",
                         "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                         "commit", "--allow-empty", "-qm", "Remote incoming commit"])
        try fixture.git(["-C", upstreamPath, "push", "-q", "origin", "main"])
        let incoming = try fixture.git(["--git-dir", remote.root.path, "rev-parse", "refs/heads/main"])
        XCTAssertNotEqual(incoming, initial)
        branch.rightClick()
        let fetch = app.menuItems["Fetch"]
        XCTAssertTrue(fetch.waitForExistence(timeout: 8))
        fetch.click()
        XCTAssertTrue(behind.waitForExistence(timeout: 20))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), initial)
        XCTAssertFalse(sync.exists)
        XCTAssertFalse(commit.isEnabled)
        branch.rightClick()
        let pull = app.menuItems["Pull (Fast-forward Only)"]
        XCTAssertTrue(pull.waitForExistence(timeout: 8))
        XCTAssertFalse(app.menuItems["Publish Branch"].exists)
        XCTAssertFalse(app.menuItems["Sync Changes"].exists)
        pull.click()
        let pulled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["rev-parse", "HEAD"])) == incoming
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pulled], timeout: 25), .completed)
        XCTAssertTrue(behind.waitForNonExistence(timeout: 20))
        XCTAssertEqual(try fixture.git(["--git-dir", remote.root.path, "rev-parse", "refs/heads/main"]), incoming)
        XCTAssertFalse(sync.exists)
        XCTAssertTrue(commit.exists)
        XCTAssertFalse(commit.isEnabled)
    }

    func testDeliberateScrollingTemporarilyExpandsEachGitRegionAndRestoresTheSplit() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("seed.txt", text: "root\n")
        try fixture.initializeGit()
        func gitText(_ args: [String]) throws -> String {
            String(decoding: try fixture.git(args), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let tree = try gitText(["rev-parse", "HEAD^{tree}"])
        var tip = try gitText(["rev-parse", "HEAD"])
        for index in 0..<25 {
            tip = try gitText(["commit-tree", tree, "-p", tip, "-m", "Reading history \(index)"])
        }
        _ = try fixture.git(["update-ref", "HEAD", tip])
        let home = try WorkspaceUITestFixture(in: self)
        let config = try home.file(".config/bailey-dev/config.toml", text: "git.view-mode = \"list\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: home.root,
                                                    project: fixture.root, clipboardIsReadOnly: true,
                                                    showScrollBars: "Always")
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let changes = window.scrollViews["bailey.git.changes.scroll"]
        let graph = window.scrollViews["bailey.git.graph.scroll"]
        let graphTitle = window.buttons["GIT GRAPH"].firstMatch
        let changesTitle = window.buttons["bailey.git.branch-menu"].firstMatch
        func wait(_ message: String, _ predicate: @escaping () -> Bool) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in predicate() }, object: nil
            )], timeout: 10), .completed, message)
        }
        func scrollValue(_ viewport: XCUIElement) -> Double? {
            viewport.scrollBars.allElementsBoundByIndex.first { $0.frame.height > $0.frame.width * 3 }
                .flatMap { Double(String(describing: $0.value ?? "")) }
        }
        func checkReverseScroll(_ viewport: XCUIElement, peerTitle: XCUIElement, name: String) throws {
            viewport.scroll(byDeltaX: 0, deltaY: -640)
            let height = viewport.frame.height
            let start = try XCTUnwrap(scrollValue(viewport), name + " must expose a native vertical scrollbar")
            XCTAssertGreaterThan(start, 0.005, name + " must not jump back to the previous keyboard cursor")
            viewport.scroll(byDeltaX: 0, deltaY: 160)
            wait(name + " must immediately respond to reverse scrolling") {
                (scrollValue(viewport) ?? 2) < start - 0.005
            }
            let reversed = try XCTUnwrap(scrollValue(viewport))
            XCTAssertGreaterThan(reversed, 0.005, "This gesture must stay inside the content")
            XCTAssertEqual(peerTitle.value as? String, "Collapsed")
            XCTAssertEqual(viewport.frame.height, height, accuracy: 3)
            viewport.scroll(byDeltaX: 0, deltaY: -160)
            wait(name + " must scroll forward again without changing the reading layout") {
                (scrollValue(viewport) ?? -1) > reversed + 0.005
            }
            XCTAssertLessThanOrEqual(try XCTUnwrap(scrollValue(viewport)), 1.001)
        }
        func setSmartScroll(_ enabled: Bool) throws {
            app.typeKey(",", modifierFlags: .command)
            let settings = WorkspaceUITestSupport.settingsContent(in: app)
            XCTAssertTrue(settings.waitForExistence(timeout: 10))
            let git = settings.outlines.firstMatch.staticTexts.matching(NSPredicate(format: "value == %@", "Git")).firstMatch
            XCTAssertTrue(git.waitForExistence(timeout: 5))
            git.click()
            let toggle = settings.descendants(matching: .any)["bailey.settings.git.smartScroll"].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            XCTAssertEqual(String(describing: toggle.value ?? ""), enabled ? "0" : "1")
            toggle.click()
            XCTAssertEqual(String(describing: toggle.value ?? ""), enabled ? "1" : "0")
            let source = try String(contentsOf: config, encoding: .utf8)
            if enabled {
                XCTAssertFalse(source.split(separator: "\n").contains("git.smart-scroll = false"))
            } else {
                XCTAssertTrue(source.split(separator: "\n").contains("git.smart-scroll = false"))
            }
            settings.buttons[XCUIIdentifierCloseWindow].click()
            XCTAssertTrue(settings.waitForNonExistence(timeout: 5))
        }
        let clean = changes.staticTexts["Working tree clean"]
        wait("The clean working tree and its history must be visible") {
            clean.exists && graph.exists && graphTitle.exists && graph.frame.height > 40
                && graph.buttons["Reading history 24"].firstMatch.exists && scrollValue(graph) != nil
        }
        let cleanChangesHeight = changes.frame.height
        let cleanGraphHeight = graph.frame.height
        // Start at the top of a clean repository's history, so this scroll moves content.
        graph.scroll(byDeltaX: 0, deltaY: -320)
        wait("A clean working tree must not disable reading history") {
            changesTitle.exists && changesTitle.value as? String == "Collapsed"
        }
        // A background status refresh must not take over history reading.
        let readingGraphHeight = graph.frame.height
        // A dirty worktree adds a real Graph row above HEAD. Normalized
        // scrollbar values can legitimately change as the document grows.
        let readingGraphOffset = try XCTUnwrap(scrollValue(graph))
        XCTAssertGreaterThan(readingGraphOffset, 0.005)
        let visibleHistory = Array((0..<25).reversed().lazy.map {
            graph.buttons["Reading history \($0)"].firstMatch
        }.filter { $0.exists && graph.frame.contains($0.frame) }.prefix(2))
        let readingAnchor = try XCTUnwrap(visibleHistory.first)
        let nextHistory = try XCTUnwrap(visibleHistory.dropFirst().first)
        let rowPitch = nextHistory.frame.minY - readingAnchor.frame.minY
        XCTAssertGreaterThan(rowPitch, 0)
        let readingAnchorY = readingAnchor.frame.minY - graph.frame.minY
        func assertHistoryReadingSurvivesRefresh() throws {
            XCTAssertEqual(graph.frame.height, readingGraphHeight, accuracy: 3)
            XCTAssertGreaterThan(try XCTUnwrap(scrollValue(graph)), 0.005)
            XCTAssertTrue(readingAnchor.exists)
            // Inserting/removing one worktree row may move the same commit
            // by one row, but must not jump to an unrelated cursor.
            XCTAssertEqual(readingAnchor.frame.minY - graph.frame.minY, readingAnchorY,
                           accuracy: rowPitch + 1, "The anchor may move by at most one rendered history row")
        }
        _ = try fixture.file("background-change.txt", text: "new file\n")
        func collapsedChanges(count: Int) -> Bool {
            let label = "main, \(count) " + (count == 1 ? "item" : "items")
            return changesTitle.exists && changesTitle.value as? String == "Collapsed"
                && window.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch.exists
        }
        wait("The collapsed Changes heading reflects an added file") {
            collapsedChanges(count: 1)
        }
        try assertHistoryReadingSurvivesRefresh()
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("background-change.txt"))
        wait("A removed change is reflected without ending history reading") {
            collapsedChanges(count: 0)
        }
        try assertHistoryReadingSurvivesRefresh()
        changesTitle.click()
        wait("Restore the clean working tree and its original allocation") {
            changesTitle.value as? String == "Expanded" && clean.exists && abs(changes.frame.height - cleanChangesHeight) < 3
                && abs(graph.frame.height - cleanGraphHeight) < 3
        }

        for index in 0..<100 {
            _ = try fixture.file("change-\(index).txt", text: "working change\n")
        }
        wait("Both native viewports must mount") {
            changes.exists && graph.exists && graphTitle.exists
                && changes.frame.height > 100 && graph.frame.height > 40
                && scrollValue(changes) != nil
        }
        let initialChanges = changes.frame.height
        let initialGraph = graph.frame.height
        let beforeChangesScroll = try XCTUnwrap(scrollValue(changes))
        changes.scroll(byDeltaX: 0, deltaY: -48)
        wait("A small scroll enlarges Changes without collapsing Graph in one jump") {
            changes.frame.height > initialChanges + 3
                && graphTitle.value as? String == "Expanded"
                && graph.frame.height > 12
        }
        let partialHeight = changes.frame.height
        XCTAssertEqual(try XCTUnwrap(scrollValue(changes)), beforeChangesScroll, accuracy: 0.002,
                       "The first input must be consumed by the split, not the document")
        changes.scroll(byDeltaX: 0, deltaY: 24)
        wait("Reverse before content scroll immediately restores part of Graph") {
            changes.frame.height < partialHeight - 3 && changes.frame.height > initialChanges + 3
        }
        changes.scroll(byDeltaX: 0, deltaY: -max(320, initialGraph + 240))
        wait("Changes receives actual vertical input") {
            (scrollValue(changes) ?? -1) > beforeChangesScroll + 0.005
                && changes.frame.height > partialHeight + 3
        }
        wait("Scrolling Changes gives the reader the available space") {
            graphTitle.value as? String == "Collapsed" && changes.frame.height > initialChanges + 30
        }
        try checkReverseScroll(changes, peerTitle: graphTitle, name: "Changes")
        // The scrollbar must remain in range at the end, and the first upward gesture must move it.
        changes.scroll(byDeltaX: 0, deltaY: -8000)
        wait("Changes reaches the true end") {
            (scrollValue(changes) ?? -1) >= 0.98
        }
        changes.scroll(byDeltaX: 0, deltaY: 160)
        wait("Changes must leave the bottom immediately on reversal") {
            (scrollValue(changes) ?? 2) < 0.98
        }
        changes.scroll(byDeltaX: 0, deltaY: 8000)
        wait("Only after scrolling to its own top does Changes restore Graph") {
            graphTitle.value as? String == "Expanded" && abs(changes.frame.height - initialChanges) < 3
                && abs(graph.frame.height - initialGraph) < 3 && (scrollValue(changes) ?? 1) < 0.005
        }
        changes.scroll(byDeltaX: 0, deltaY: -max(320, initialGraph + 240))
        wait("Changes folds Graph again") { graphTitle.value as? String == "Collapsed" }
        graphTitle.click()
        wait("Clicking the temporarily collapsed heading restores the prior allocation") {
            graph.exists && graphTitle.value as? String == "Expanded"
                && abs(changes.frame.height - initialChanges) < 3
                && abs(graph.frame.height - initialGraph) < 3
        }
        // Reading history must work directly, without first clicking a commit.
        // Use the original history top, so the first input changes only the split.
        graph.scroll(byDeltaX: 0, deltaY: 8000)
        wait("Graph returns to its native top") { (scrollValue(graph) ?? 1) < 0.005 }
        graph.scroll(byDeltaX: 0, deltaY: -48)
        wait("A small history scroll expands Graph progressively") {
            graph.frame.height > initialGraph + 3 && changesTitle.value as? String == "Expanded"
        }
        let partialGraphHeight = graph.frame.height
        XCTAssertEqual(try XCTUnwrap(scrollValue(graph)), 0, accuracy: 0.002)
        graph.scroll(byDeltaX: 0, deltaY: -max(320, initialChanges + 240))
        wait("Further history scrolling temporarily collapses Changes") {
            changesTitle.exists && changesTitle.value as? String == "Collapsed"
                && graph.frame.height > partialGraphHeight + 3
                && graph.frame.height > initialGraph + 30
        }
        try checkReverseScroll(graph, peerTitle: changesTitle, name: "Graph")
        graph.scroll(byDeltaX: 0, deltaY: 8000)
        wait("Only after returning to the history top does Graph restore Changes") {
            changesTitle.value as? String == "Expanded" && abs(graph.frame.height - initialGraph) < 3
                && abs(changes.frame.height - initialChanges) < 3 && (scrollValue(graph) ?? 1) < 0.005
        }
        graph.scroll(byDeltaX: 0, deltaY: -max(320, initialChanges + 240))
        wait("Graph folds Changes again") { changesTitle.value as? String == "Collapsed" }
        changesTitle.click()
        wait("Clicking the working-tree title restores the user's original split") {
            changesTitle.value as? String == "Expanded" && changes.exists && graph.exists
                && abs(changes.frame.height - initialChanges) < 3
                && abs(graph.frame.height - initialGraph) < 3
        }
        XCTAssertEqual(graphTitle.value as? String, "Expanded")

        let handle = window.descendants(matching: .any).matching(identifier: "bailey.git.graph.resize").firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        let drag = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        drag.click(forDuration: 0.1, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: -60)))
        wait("Manual split must differ from automatic allocation") {
            graph.frame.height > initialGraph + 30
        }
        let manualChanges = changes.frame.height
        let manualGraph = graph.frame.height
        graph.scroll(byDeltaX: 0, deltaY: 8000)
        wait("History is at its top before a new reading gesture") { (scrollValue(graph) ?? 1) < 0.005 }
        graph.scroll(byDeltaX: 0, deltaY: -max(320, manualChanges + 240))
        wait("Manual allocation must not prevent temporary reading space") {
            changesTitle.value as? String == "Collapsed" && graph.frame.height > manualGraph + 30
        }
        changesTitle.click()
        wait("Restore the manual split instead of the automatic allocation") {
            graph.exists && changes.exists && abs(changes.frame.height - manualChanges) < 3
                && abs(graph.frame.height - manualGraph) < 3
        }

        func scrollAwayFromNearestEnd(_ viewport: XCUIElement) throws {
            let start = try XCTUnwrap(scrollValue(viewport))
            viewport.scroll(byDeltaX: 0, deltaY: start > 0.5 ? 320 : -320)
            wait("The viewport must actually scroll") {
                guard let value = scrollValue(viewport) else { return false }
                return abs(value - start) > 0.005
            }
        }

        try setSmartScroll(false)
        try scrollAwayFromNearestEnd(changes)
        XCTAssertEqual(changes.frame.height, manualChanges, accuracy: 3)
        XCTAssertEqual(graph.frame.height, manualGraph, accuracy: 3)
        XCTAssertEqual(graphTitle.value as? String, "Expanded")
        try scrollAwayFromNearestEnd(graph)
        XCTAssertEqual(changesTitle.value as? String, "Expanded")
        XCTAssertEqual(graph.frame.height, manualGraph, accuracy: 3)

        try setSmartScroll(true)
        let reenabledOffset = try XCTUnwrap(scrollValue(changes))
        XCTAssertGreaterThan(reenabledOffset, 0.005)
        XCTAssertLessThan(reenabledOffset, 0.95)
        changes.scroll(byDeltaX: 0, deltaY: 48)
        wait("Reenabled smart scrolling preserves native upward input at the baseline split") {
            (scrollValue(changes) ?? 2) < reenabledOffset - 0.005
        }
        XCTAssertEqual(changes.frame.height, manualChanges, accuracy: 3)
        XCTAssertEqual(graph.frame.height, manualGraph, accuracy: 3)
        changes.scroll(byDeltaX: 0, deltaY: -48)
        wait("Turning the setting back on restores progressive smart scrolling without restarting") {
            changes.frame.height > manualChanges + 3
        }
    }

    func testGraphBoundaryDoubleClickRestoresAutomaticHeight() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("working.txt", text: "base\n")
        try fixture.initializeGit()
        try Data("changed\n".utf8).write(to: file)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let changes = window.scrollViews["bailey.git.changes.scroll"]
        let graph = window.scrollViews["bailey.git.graph.scroll"]
        let handle = window.descendants(matching: .any).matching(identifier: "bailey.git.graph.resize").firstMatch
        let disclosure = window.buttons["CHANGES"]
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        func wait(_ message: String, condition: @escaping () -> Bool) {
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                condition()
            }, object: nil)], timeout: 10), .completed, message)
        }
        wait("The real change and history must be visible") {
            changes.exists && graph.exists && handle.exists && row.exists
                && changes.frame.intersects(row.frame) && changes.frame.height > 20
        }
        func coordinate(_ element: XCUIElement) -> XCUICoordinate {
            let frame = element.frame
            let origin = window.frame.origin
            return window.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: frame.midX - origin.x, dy: frame.midY - origin.y)
            )
        }
        let automaticHeight = changes.frame.height
        let automaticGraphHeight = graph.frame.height
        let drag = coordinate(handle)
        drag.click(forDuration: 0.1, thenDragTo: drag.withOffset(CGVector(dx: 0, dy: 100)))
        wait("Dragging must enlarge Changes") {
            changes.exists && changes.frame.height > automaticHeight + 60
        }
        let manualHeight = changes.frame.height
        coordinate(handle).click()
        XCTAssertEqual(changes.frame.height, manualHeight, accuracy: 1)
        coordinate(handle).doubleClick()
        wait("Double-click restores automatic allocation") {
            changes.exists && graph.exists && abs(changes.frame.height - automaticHeight) < 2
                && abs(graph.frame.height - automaticGraphHeight) < 2
        }
        coordinate(disclosure).click()
        wait("Automatic mode follows the collapsed Changes content") {
            changes.exists && changes.frame.height < automaticHeight - 10
        }
        coordinate(disclosure).click()
        wait("Automatic mode follows expanded Changes content") {
            changes.exists && abs(changes.frame.height - automaticHeight) < 2
        }
        let secondDrag = coordinate(handle)
        secondDrag.click(forDuration: 0.1, thenDragTo: secondDrag.withOffset(CGVector(dx: 0, dy: 100)))
        wait("Manual resizing must remain available after reset") {
            changes.exists && changes.frame.height > automaticHeight + 60
        }
    }

    func testExpandedChangesRemainsVisibleWhileBrowsingHistoryAndRefreshing() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let working = try fixture.file("working-anchor.txt", text: "working base\n")
        let historic = try fixture.file("review.txt", text: "old history bytes\n")
        try fixture.initializeGit()
        try Data("new history bytes\n".utf8).write(to: historic)
        try fixture.git(["add", "--", "review.txt"])
        try fixture.git(["commit", "-qm", "Viewport history"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        try Data("working current\n".utf8).write(to: working)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])

        func waitForAction(_ item: XCUIElement, _ message: String, in viewport: XCUIElement? = nil) {
            let match = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard item.exists else { return false }
                if let viewport {
                    let visible = item.frame.intersection(viewport.frame)
                    return !visible.isNull && visible.width > 0 && visible.height > 0
                }
                return item.isHittable
            }, object: nil)
            guard XCTWaiter.wait(for: [match], timeout: 15) == .completed else {
                XCTFail(message + "\n" + window.debugDescription)
                return
            }
        }
        let disclosure = window.buttons["CHANGES"]
        waitForAction(disclosure, "The native Changes disclosure is the test entry.")
        let gitScroll = window.scrollViews["bailey.git.changes.scroll"]
        XCTAssertTrue(gitScroll.exists, "Changes must own its native scroll view.")
        let existing = WorkspaceUITestSupport.fileRow(working, in: window, relativeTo: fixture.root)
        waitForAction(existing, "Initially, Changes must contain the one modified file.", in: gitScroll)
        disclosure.click()
        XCTAssertTrue(existing.waitForNonExistence(timeout: 8))
        disclosure.click()
        waitForAction(existing, "Keep Changes expanded before opening history.", in: gitScroll)
        let graphScroll = window.scrollViews["bailey.git.graph.scroll"]
        XCTAssertTrue(graphScroll.waitForExistence(timeout: 15), "Graph must own a separate native scroll view.")
        XCTAssertFalse(gitScroll.frame.intersects(graphScroll.frame), "The native viewports must not overlap.")
        let handle = window.descendants(matching: .any).matching(identifier: "bailey.git.graph.resize").firstMatch
        waitForAction(handle, "The Graph boundary must expose a real resize handle.", in: window)
        let initialChangesHeight = gitScroll.frame.height
        let initialGraphHeight = graphScroll.frame.height
        let downward = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        downward.click(forDuration: 0.1, thenDragTo: downward.withOffset(CGVector(dx: 0, dy: 100)))
        let largerChanges = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            gitScroll.frame.height > initialChangesHeight + 60
                && graphScroll.frame.height < initialGraphHeight - 60
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [largerChanges], timeout: 8), .completed)
        let upward = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        upward.click(forDuration: 0.1, thenDragTo: upward.withOffset(CGVector(dx: 0, dy: -60)))
        let restoredHistory = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            graphScroll.frame.height > initialGraphHeight - 80
                && gitScroll.frame.height < initialChangesHeight + 80
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restoredHistory], timeout: 8), .completed)
        let commit = window.buttons["Viewport history"]
        waitForAction(commit, "The real history row must be reachable before the refresh.", in: graphScroll)
        if commit.value as? String != "Expanded" { commit.click() }
        let historical = window.descendants(matching: .any).matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", review.txt")).firstMatch
        waitForAction(historical, "Open a committed file rather than any working-tree file.", in: graphScroll)
        XCTAssertFalse(window.buttons["Filter Changed Files"].exists)
        XCTAssertFalse(window.textFields["Filter changed files"].exists)
        waitForAction(existing, "Changes must remain visible while browsing history.", in: gitScroll)
        historical.click()
        let displayedHistory = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains {
                ($0.value as? String)?.contains("new history bytes") == true
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [displayedHistory], timeout: 15), .completed)

        let added = try (0..<18).map { index in
            try fixture.file("incoming/\(index).txt", text: "untracked \(index)\n")
        }
        refreshGit(in: app)
        let header = window.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "CHANGES, 19 items")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 25), "The real status snapshot must report 19 files.")
        let first = WorkspaceUITestSupport.fileRow(try XCTUnwrap(added.first), in: window,
                                                  relativeTo: fixture.root)
        waitForAction(first, "An expanded Changes header must have visible rows after the external refresh.",
                      in: gitScroll)
        // A manually shortened viewport can leave the first file partially clipped.
        // Resize it through the actual user control before clicking the full row.
        let beforeRefreshResize = gitScroll.frame.height
        let grip = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.click(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: 0, dy: 80)))
        let rowVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            first.exists && gitScroll.frame.height > beforeRefreshResize + 40
                && gitScroll.frame.contains(first.frame)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rowVisible], timeout: 8), .completed,
                       "Resizing after refresh must reveal the complete file row.")
        let rowFrame = first.frame
        let windowFrame = window.frame
        window.coordinate(withNormalizedOffset: .zero).withOffset(
            CGVector(dx: rowFrame.minX - windowFrame.minX + rowFrame.width * 0.3,
                     dy: rowFrame.midY - windowFrame.minY)
        ).click()
        let changedBody = window.textViews.matching(NSPredicate(format: "value == %@", "untracked 0\n")).firstMatch
        XCTAssertTrue(changedBody.waitForExistence(timeout: 15),
                      "The visible row must open the newly published file, not old content.")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["diff", "--cached"]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: added[0]), Data("untracked 0\n".utf8))
    }

    func testCoreTimeoutKeepsFileDiffAndKeyboardBrowsingWhileGitWritesStayDisabled() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("nested/first.txt", text: "first HEAD\n")
        let second = try fixture.file("nested/second.txt", text: "second HEAD\n")
        try fixture.initializeGit()
        try "first INDEX\n".write(to: first, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "nested/first.txt"])
        try "first WORKTREE\n".write(to: first, atomically: true, encoding: .utf8)
        try "second WORKTREE\n".write(to: second, atomically: true, encoding: .utf8)
        let head = try fixture.git(["rev-parse", "HEAD"])
        let status = try fixture.git(["--no-optional-locks", "status", "--porcelain=v1"])
        let failure = home.root.appendingPathComponent("fail-status")
        let quotedFailure = "'" + failure.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        try fixture.git(["config", "core.fsmonitor",
                         "if test -f \(quotedFailure); then /bin/rm -f \(quotedFailure); /bin/sleep 20; fi; false"])
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root, project: fixture.root
        )
        let projectRow = app.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "value == %@", fixture.root.path)).firstMatch
        XCTAssertTrue(projectRow.waitForExistence(timeout: 15))
        projectRow.click()
        let projectWindow = app.windows.containing(NSPredicate(
            format: "identifier == %@ AND value == %@", "bailey.project.row", fixture.root.path
        )).firstMatch
        let window = app.windows.matching(identifier: projectWindow.identifier).firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(window.descendants(matching: .any)["bailey.git.branch-menu"].firstMatch.waitForExistence(timeout: 15))
        let viewport = window.scrollViews["bailey.git.changes.scroll"]
        XCTAssertTrue(viewport.waitForExistence(timeout: 15))
        let firstRows = viewport.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", nested/first.txt"))
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: viewport, relativeTo: fixture.root)
        guard firstRows.element(boundBy: 1).waitForExistence(timeout: 25),
              secondRow.waitForExistence(timeout: 25) else {
            return XCTFail("The real Git snapshot must load before injecting failure:\n\(window.debugDescription)")
        }
        try Data("one-shot core timeout\n".utf8).write(to: failure)
        refreshGit(in: app)
        let warning = window.staticTexts["Git Status Unavailable"]
        XCTAssertTrue(warning.waitForExistence(timeout: 25), "A real core command timeout is the prerequisite")
        XCTAssertTrue(window.staticTexts["Git did not respond in time."].exists)
        let changedFolder = viewport.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "nested,")).element(boundBy: 1)
        XCTAssertTrue(changedFolder.exists)
        changedFolder.click()
        let collapsed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !secondRow.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 5), .completed)
        changedFolder.click()
        XCTAssertTrue(secondRow.waitForExistence(timeout: 5))
        app.typeKey("a", modifierFlags: [.command])
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            firstRows.element(boundBy: 0).isSelected && firstRows.element(boundBy: 1).isSelected
                && secondRow.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 5), .completed)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertFalse(secondRow.isSelected)

        func expectSplit(old: String, new: String, worktree: Bool = false) {
            if worktree {
                XCTAssertFalse(window.radioGroups["bailey.diff.mode"].exists)
                let editor = window.textViews["bailey.diff.worktree"]
                let actual = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    editor.exists && (editor.value as? String) == new
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [actual], timeout: 15), .completed,
                               "Worktree must expose its exact editable contents without a mode switch")
                return
            }
            let layout = window.buttons["bailey.diff.layout"]
            XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
            guard layout.exists else { return }
            WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let values = Set(window.textViews.allElementsBoundByIndex.compactMap { $0.value as? String })
                return values.contains(old) && values.contains(new)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 15), .completed,
                           "Expected \(old) → \(new); actual native text: \(window.textViews.allElementsBoundByIndex.compactMap { $0.value as? String })")
        }

        // Click the visible native row, including when XCTest cannot resolve
        // a semantic hit point for a read-only SwiftUI change row.
        func rowPoint(_ row: XCUIElement) throws -> XCUICoordinate {
            if !viewport.frame.contains(row.frame) {
                viewport.scroll(byDeltaX: 0, deltaY: row.frame.midY < viewport.frame.midY ? 8000 : -8000)
            }
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                row.exists && viewport.frame.contains(row.frame)
            }, object: nil)
            guard XCTWaiter.wait(for: [visible], timeout: 8) == .completed else {
                XCTFail("The requested change row must be reachable in Changes: " + window.debugDescription)
                throw CocoaError(.fileReadUnknown)
            }
            let frame = row.frame
            let origin = window.frame
            return window.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: frame.minX - origin.minX + frame.width * 0.3,
                         dy: frame.midY - origin.minY)
            )
        }
        try rowPoint(firstRows.element(boundBy: 0)).click()
        expectSplit(old: "first HEAD\n", new: "first INDEX\n")
        try rowPoint(firstRows.element(boundBy: 1)).click()
        expectSplit(old: "first INDEX\n", new: "first WORKTREE\n", worktree: true)
        try rowPoint(firstRows.element(boundBy: 1)).click()
        try rowPoint(secondRow).rightClick()
        let stage = app.menuItems["Stage Changes"]
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        XCTAssertFalse(stage.isEnabled, "A readable snapshot must not authorize writes")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        expectSplit(old: "first INDEX\n", new: "first WORKTREE\n", worktree: true)
        try rowPoint(secondRow).click()
        expectSplit(old: "second HEAD\n", new: "second WORKTREE\n", worktree: true)
        try rowPoint(secondRow).rightClick()
        let openHead = app.menuItems["Open HEAD File"]
        XCTAssertTrue(openHead.waitForExistence(timeout: 8))
        openHead.click()
        let historical = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains { ($0.value as? String) == "second HEAD\n" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [historical], timeout: 15), .completed)
        try rowPoint(secondRow).rightClick()
        let openFile = app.menuItems["Open File"]
        XCTAssertTrue(openFile.waitForExistence(timeout: 8))
        XCTAssertTrue(openFile.isEnabled)
        openFile.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(second, in: window).waitForExistence(timeout: 15))
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains { ($0.value as? String) == "second WORKTREE\n" }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["--no-optional-locks", "status", "--porcelain=v1"]), status)
        XCTAssertEqual(try fixture.git(["show", ":nested/first.txt"]), Data("first INDEX\n".utf8))

        XCTAssertFalse(FileManager.default.fileExists(atPath: failure.path),
                       "The one-shot hook must have entered its controlled timeout")
        window.buttons["Retry"].click()
        let recovered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !warning.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [recovered], timeout: 20), .completed)
        try rowPoint(secondRow).rightClick()
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        XCTAssertTrue(stage.isEnabled)
        stage.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":nested/second.txt"])) == Data("second WORKTREE\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: first), Data("first WORKTREE\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second WORKTREE\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
    }

    func testRightClickAnotherGitChangePreservesKeyboardCursorWithoutOpeningDiff() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("alpha.txt", text: "first old\n")
        let second = try fixture.file("beta.txt", text: "second old\n")
        try fixture.initializeGit()
        try "first new\n".write(to: first, atomically: true, encoding: .utf8)
        try "second new\n".write(to: second, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window, relativeTo: fixture.root)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 25))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 25))
        firstRow.click()
        secondRow.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in Finder"].waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let tab = window.buttons.matching(NSPredicate(
            format: "label CONTAINS %@", "alpha.txt"
        )).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15),
                      "Return after context-click must browse the previously focused Git change")
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M alpha.txt\n M beta.txt\n".utf8))
    }

    func testClicksAndSpaceReuseTheSameGitAndFilesBrowsingSlot() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let permanent = try fixture.file("keep-original.txt", text: "ordinary kept bytes\n")
        let first = try fixture.file("one-browse.txt", text: "first baseline\n")
        let second = try fixture.file("two-browse.txt", text: "second baseline\n")
        try fixture.initializeGit()
        let originalIndex = try fixture.git(["ls-files", "--stage", "-z"])
        try Data("first working bytes\n".utf8).write(to: first)
        try Data("second working bytes\n".utf8).write(to: second)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let keptRow = WorkspaceUITestSupport.fileRow(permanent, in: window)
        XCTAssertTrue(keptRow.waitForExistence(timeout: 15))
        keptRow.doubleClick()
        let keptTab = WorkspaceUITestSupport.fileTab(permanent, in: window)
        XCTAssertTrue(keptTab.waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window, relativeTo: fixture.root)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 25))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 15))
        func diffTab(_ file: URL) -> XCUIElement {
            window.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@",
                                                  file.lastPathComponent, "bailey.tree.file")).firstMatch
        }

        firstRow.click()
        let firstTab = diffTab(first)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 10))
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertFalse(diffTab(second).exists, "Arrow navigation must not open the focused change")
        app.typeKey(.space, modifierFlags: [])
        let secondTab = diffTab(second)
        XCTAssertTrue(secondTab.waitForExistence(timeout: 12))
        XCTAssertTrue(firstTab.waitForNonExistence(timeout: 6),
                      "A new Git preview must replace the first clean preview in the same pane")
        XCTAssertTrue(secondRow.isSelected, "Space must still belong to the actual Git tree")
        let workingText = window.textViews.matching(NSPredicate(format: "value == %@", "second working bytes\n"))
            .firstMatch
        XCTAssertTrue(workingText.waitForExistence(timeout: 12))

        WorkspaceUITestSupport.element("bailey.dock.files", in: app).click()
        let ordinary = WorkspaceUITestSupport.fileRow(first, in: window)
        XCTAssertTrue(ordinary.waitForExistence(timeout: 12))
        ordinary.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(first, in: window).waitForExistence(timeout: 12))
        XCTAssertTrue(secondTab.waitForNonExistence(timeout: 6), "Files and Git share one temporary slot")
        XCTAssertTrue(keptTab.exists)
        XCTAssertEqual(try fixture.git(["ls-files", "--stage", "-z"]), originalIndex)
        XCTAssertEqual(try Data(contentsOf: first), Data("first working bytes\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second working bytes\n".utf8))
    }

    func testSwitchingActiveDiffTabsRevealsOnlyMatchingGitChange() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("reveal-one.txt", text: "one before\n")
        let second = try fixture.file("reveal-two.txt", text: "two before\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "one after\n".write(to: first, atomically: true, encoding: .utf8)
        try "two after\n".write(to: second, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window, relativeTo: fixture.root)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 25))
        XCTAssertTrue(secondRow.waitForExistence(timeout: 25))
        firstRow.click()
        let firstTab = window.buttons["reveal-one.txt"]
        XCTAssertTrue(firstTab.waitForExistence(timeout: 15))
        firstTab.doubleClick()
        secondRow.click()
        let secondTab = window.buttons["reveal-two.txt"]
        XCTAssertTrue(secondTab.waitForExistence(timeout: 15))

        for (tab, selected, other) in [
            (firstTab, firstRow, secondRow),
            (secondTab, secondRow, firstRow),
            (firstTab, firstRow, secondRow)
        ] {
            tab.click()
            let expected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "selected == true"), object: selected
            )
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 8), .completed,
                           "The selected Git row must follow the explicitly active Diff tab")
            XCTAssertFalse(other.isSelected,
                           "The former Diff must not retain an independent SCM selection")
        }
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M reveal-one.txt\n M reveal-two.txt\n".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("one after\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("two after\n".utf8))
    }

    func testFilesGitGraphDockAndPaletteKeepOneRealTargetThroughSwitches() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("chain-first.txt", text: "first committed\n")
        let middle = try fixture.file("chain-middle.txt", text: "middle committed\n")
        let last = try fixture.file("chain-last.txt", text: "last committed\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "first changed\n".write(to: first, atomically: true, encoding: .utf8)
        try "last changed\n".write(to: last, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let fileFirst = WorkspaceUITestSupport.fileRow(first, in: window)
        let fileMiddle = WorkspaceUITestSupport.fileRow(middle, in: window)
        let fileLast = WorkspaceUITestSupport.fileRow(last, in: window)
        XCTAssertTrue(fileLast.waitForExistence(timeout: 20))
        fileFirst.click()
        XCUIElement.perform(withKeyModifiers: .command) { fileLast.click() }
        XCTAssertTrue(fileFirst.isSelected && fileLast.isSelected && !fileMiddle.isSelected,
                      "Modifier click must retain the prior Files selection")
        fileMiddle.rightClick()
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(fileFirst.isSelected && fileLast.isSelected && !fileMiddle.isSelected,
                      "Context cancellation must preserve the Files selection")

        fileFirst.doubleClick()
        let firstTab = WorkspaceUITestSupport.fileTab(first, in: window)
        XCTAssertTrue(firstTab.waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let gitFirst = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        let gitLast = WorkspaceUITestSupport.fileRow(last, in: window, relativeTo: fixture.root)
        XCTAssertTrue(gitLast.waitForExistence(timeout: 25))
        gitLast.click()
        gitFirst.click()
        XCTAssertTrue(gitFirst.isSelected && !gitLast.isSelected,
                      "The selected Git resource must follow the active Diff")

        let gitPanel = window.buttons["bailey.dock.git"]
        XCTAssertTrue(gitPanel.isSelected)
        let headBadge = window.buttons["main, Worktree"]
        XCTAssertTrue(headBadge.waitForExistence(timeout: 20))
        headBadge.click()
        let historyFirst = window.descendants(matching: .any)
            .matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", chain-first.txt"))
            .firstMatch
        guard historyFirst.waitForExistence(timeout: 15) else {
            return XCTFail("Expanding the checked-out commit should display its historical file row")
        }
        historyFirst.click()
        let shortHead = String(String(decoding: head, as: UTF8.self).prefix(7))
        XCTAssertTrue(window.buttons["chain-first.txt (\(shortHead))"].waitForExistence(timeout: 15))
        let historicalContent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains {
                ($0.value as? String)?.contains("first committed\n") == true
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [historicalContent], timeout: 15), .completed,
                       "Graph history must display the committed file, not its changed working copy")
        XCTAssertTrue(historyFirst.isSelected,
                      "Clicking a historical row explicitly selects that Graph resource")
        app.typeKey("p", modifierFlags: .command)
        let palette = window.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(palette.waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(palette.waitForNonExistence(timeout: 5),
                      "Escape must close the empty palette rather than reach the underlying editor")

        app.typeKey("e", modifierFlags: [.command, .shift])
        firstTab.click()
        XCTAssertTrue(fileFirst.isSelected && !fileMiddle.isSelected && !fileLast.isSelected,
                      "Returning to the active editor must reveal only its real Files row")
        app.typeKey("g", modifierFlags: [.command, .shift])
        let revealed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == true"), object: gitFirst
        )
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 8), .completed)
        XCTAssertFalse(gitLast.isSelected)

        gitFirst.rightClick()
        let stage = app.menuItems["Stage Changes"]
        XCTAssertTrue(stage.waitForExistence(timeout: 10))
        stage.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":chain-first.txt"])) == Data("first changed\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 20), .completed,
                       "Stage must update the real index of the revealed file")
        XCTAssertEqual(try fixture.git(["show", ":chain-last.txt"]),
                       Data("last committed\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)

        let stagedFirst = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        XCTAssertTrue(stagedFirst.waitForExistence(timeout: 15))
        stagedFirst.rightClick()
        let unstage = app.menuItems["Unstage Changes"]
        XCTAssertTrue(unstage.waitForExistence(timeout: 10))
        unstage.click()
        let unstaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["diff", "--cached", "--name-only"]))?.isEmpty == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [unstaged], timeout: 20), .completed,
                       "Unstage must restore only the original index contents")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M chain-first.txt\n M chain-last.txt\n".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("first changed\n".utf8))
        XCTAssertEqual(try Data(contentsOf: middle), Data("middle committed\n".utf8))
        XCTAssertEqual(try Data(contentsOf: last), Data("last changed\n".utf8))
    }

    func testReturningToGitAfterOpeningOrdinaryFileRevealsOnlyMatchingChange() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("ordinary-match.txt", text: "first original\n")
        let second = try fixture.file("ordinary-other.txt", text: "second original\n")
        let unchanged = try fixture.file("ordinary-clean.txt", text: "untouched\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "first edited\n".write(to: first, atomically: true, encoding: .utf8)
        try "second edited\n".write(to: second, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let secondChange = WorkspaceUITestSupport.fileRow(second, in: window, relativeTo: fixture.root)
        XCTAssertTrue(secondChange.waitForExistence(timeout: 20))
        secondChange.click()

        app.typeKey("e", modifierFlags: [.command, .shift])
        let firstFile = WorkspaceUITestSupport.fileRow(first, in: window)
        XCTAssertTrue(firstFile.waitForExistence(timeout: 15))
        firstFile.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(first, in: window).waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let firstChange = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        XCTAssertTrue(firstChange.waitForExistence(timeout: 15))
        let revealed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == true"), object: firstChange
        )
        XCTAssertEqual(XCTWaiter.wait(for: [revealed], timeout: 8), .completed,
                       "Returning to Git must reveal the last explicitly opened ordinary file")
        XCTAssertFalse(secondChange.isSelected)

        app.typeKey("e", modifierFlags: [.command, .shift])
        let cleanFile = WorkspaceUITestSupport.fileRow(unchanged, in: window)
        XCTAssertTrue(cleanFile.waitForExistence(timeout: 15))
        cleanFile.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(unchanged, in: window).waitForExistence(timeout: 15))
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(firstChange.isSelected,
                      "An unchanged file must not clear the last valid Git selection")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M ordinary-match.txt\n M ordinary-other.txt\n".utf8))
    }

    func testActiveStagedAndWorktreeDiffTabsChooseDifferentRowsForOnePath() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("same-path.txt", text: "HEAD\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "INDEX\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "same-path.txt"])
        try "WORKTREE\n".write(to: file, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let rows = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", same-path.txt"))
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 25))
        rows.element(boundBy: 0).click()

        let stagedTab = window.buttons.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "same-path.txt", "Staged"
        )).firstMatch
        XCTAssertTrue(stagedTab.waitForExistence(timeout: 15))
        stagedTab.doubleClick()
        rows.element(boundBy: 1).click()
        let workingTab = window.buttons["same-path.txt"]
        XCTAssertTrue(workingTab.waitForExistence(timeout: 15))

        for (tab, selected, other) in [
            (stagedTab, rows.element(boundBy: 0), rows.element(boundBy: 1)),
            (workingTab, rows.element(boundBy: 1), rows.element(boundBy: 0))
        ] {
            tab.click()
            let expected = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "selected == true"), object: selected
            )
            XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 8), .completed)
            XCTAssertFalse(other.isSelected, "The other side of the same path must not be selected")
        }
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["show", ":same-path.txt"]), Data("INDEX\n".utf8))
        XCTAssertEqual(try Data(contentsOf: file), Data("WORKTREE\n".utf8))
    }

    func testFileGitMenuSingleDiffLayoutShortcutTracksRecentDiffAcrossPanelFocus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("layout.txt", text: "before\n")
        try fixture.initializeGit()
        try "after\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "layout.txt"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let fileMenu = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(fileMenu.waitForExistence(timeout: 10))
        let gitMenu = fileMenu.menuItems["Git"]
        func openGitMenu() {
            fileMenu.click()
            gitMenu.hover()
        }
        openGitMenu()
        let unavailable = gitMenu.menuItems["Diff Layout"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 8))
        XCTAssertFalse(unavailable.isEnabled)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeKey("g", modifierFlags: [.command, .shift])
        let change = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(change.waitForExistence(timeout: 25))
        change.click()
        let diff = window.textViews.matching(NSPredicate(
            format: "identifier IN %@", ["bailey.diff.canonical", "bailey.diff.readonly-new"]
        )).firstMatch
        XCTAssertTrue(diff.waitForExistence(timeout: 25), "Git browsing must display a real Diff")
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertFalse(layout.exists, "Browsing leaves the Diff group dormant while Git owns the focus")
        func expectLayout(split: Bool) {
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let values = window.textViews.allElementsBoundByIndex.compactMap { $0.value as? String }
                if split { return values.contains("before\n") && values.contains("after\n") }
                return values.contains { $0.contains("before") && $0.contains("after") }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 10), .completed)
        }
        let toSplit = gitMenu.menuItems["Switch to Split"]
        let toUnified = gitMenu.menuItems["Switch to Unified"]
        @discardableResult
        func expectMenu(split: Bool) -> XCUIElement {
            let action = split ? toUnified : toSplit
            XCTAssertTrue(action.waitForExistence(timeout: 8))
            XCTAssertTrue(action.isEnabled)
            XCTAssertFalse((split ? toSplit : toUnified).exists)
            return action
        }

        openGitMenu()
        // Read the live menu rather than assuming which layout a UI launch restores.
        let initialAction = gitMenu.menuItems.matching(NSPredicate(
            format: "label IN %@", ["Switch to Split", "Switch to Unified"]
        )).firstMatch
        XCTAssertTrue(initialAction.waitForExistence(timeout: 8))
        let startedSplit = initialAction.label == "Switch to Unified"
        expectMenu(split: startedSplit)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        expectLayout(split: startedSplit)

        change.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in Finder"].waitForExistence(timeout: 8))
        app.typeKey("u", modifierFlags: [.command, .option])
        expectLayout(split: !startedSplit)
        openGitMenu()
        expectMenu(split: !startedSplit)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeKey("u", modifierFlags: [.command, .option])
        expectLayout(split: startedSplit)
        openGitMenu()
        expectMenu(split: startedSplit).click()
        expectLayout(split: !startedSplit)

        app.typeKey("e", modifierFlags: [.command, .shift])
        openGitMenu()
        expectMenu(split: !startedSplit)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("u", modifierFlags: [.command, .option])
        app.typeKey("g", modifierFlags: [.command, .shift])
        expectLayout(split: startedSplit)
        XCTAssertEqual(try Data(contentsOf: file), Data("after\n".utf8))
    }

    func testFileMenuStageAllShortcutStagesEntireRepositoryNotJustSelectedRow() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let edited = try fixture.file("edited.txt", text: "original\n")
        let deleted = try fixture.file("deleted.txt", text: "to delete\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "modified\n".write(to: edited, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: deleted)
        let added = try fixture.file("untracked.txt", text: "new\n")

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let fileMenu = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(fileMenu.waitForExistence(timeout: 10))
        app.typeKey("g", modifierFlags: [.command, .shift])
        let row = WorkspaceUITestSupport.fileRow(edited, in: app.windows.firstMatch,
                                                   relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.click()
        let changesHeader = app.windows.firstMatch.buttons["CHANGES"]
        XCTAssertTrue(changesHeader.waitForExistence(timeout: 10))
        changesHeader.rightClick()
        XCTAssertTrue(app.menuItems["Stage All Changes"].waitForExistence(timeout: 8),
                      "The CHANGES header context menu must also expose Stage All")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeKey("e", modifierFlags: [.command, .shift])
        fileMenu.click()
        let gitMenu = fileMenu.menuItems["Git"]
        gitMenu.hover()
        let stageAll = gitMenu.menuItems["Stage All Changes"]
        XCTAssertTrue(stageAll.waitForExistence(timeout: 10))
        XCTAssertTrue(stageAll.isEnabled,
                      "The current project's changes can be staged while Files has focus")
        XCTAssertFalse(app.menuItems["Stage Changes"].exists,
                       "A row-scoped Stage must not be registered in the File menu")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeKey("y", modifierFlags: [.command, .shift])
        let allStaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let output = try? fixture.git(["diff", "--cached", "--name-status"])
            return output == Data("D\tdeleted.txt\nM\tedited.txt\nA\tuntracked.txt\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [allStaged], timeout: 25), .completed,
                       "The shortcut must stage the deletion, modification and untracked file")
        XCTAssertTrue((try fixture.git(["diff", "--name-only"])).isEmpty)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try Data(contentsOf: edited), Data("modified\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deleted.path))
        XCTAssertEqual(try Data(contentsOf: added), Data("new\n".utf8))

        app.typeKey("g", modifierFlags: [.command, .shift])
        let changesSection = app.windows.firstMatch.buttons["CHANGES"]
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: changesSection
        )
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 15), .completed,
                       "Git Changes must refresh after the entire repository is staged")
        fileMenu.click()
        fileMenu.menuItems["Git"].hover()
        XCTAssertTrue(stageAll.waitForExistence(timeout: 10))
        XCTAssertFalse(stageAll.isEnabled,
                       "Stage All should become unavailable after every change is staged")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
    }

    func testCustomStageAllStagesEntireIndexFromHeaderAndSystemMenuWithoutCommitting() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let edited = try fixture.file("edited.txt", text: "original\n")
        let deleted = try fixture.file("deleted.txt", text: "to delete\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "modified\n".write(to: edited, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: deleted)
        _ = try fixture.file("untracked.txt", text: "new\n")
        _ = try home.file(".config/bailey-dev/config.toml",
                          text: #"shortcuts.stage-all = "control+command+g""# + "\n")
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: home.root, project: fixture.root
        )
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let header = window.buttons["CHANGES"]
        XCTAssertTrue(header.waitForExistence(timeout: 25))
        let row = WorkspaceUITestSupport.fileRow(edited, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.click()
        app.typeKey("y", modifierFlags: [.command, .shift])
        XCTAssertTrue((try fixture.git(["diff", "--cached", "--name-only"])).isEmpty)

        func assertWholeIndex() throws {
            let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? fixture.git(["diff", "--cached", "--name-status"])) ==
                    Data("D\tdeleted.txt\nM\tedited.txt\nA\tuntracked.txt\n".utf8)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 25), .completed)
            XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        }

        header.rightClick()
        XCTAssertTrue(app.menuItems["Stage All Changes"].waitForExistence(timeout: 8))
        app.typeKey("g", modifierFlags: [.control, .command])
        try assertWholeIndex()
        XCTAssertTrue(header.waitForNonExistence(timeout: 15))
        try fixture.git(["reset", "--mixed", "HEAD"])
        XCTAssertTrue(header.waitForExistence(timeout: 20))
        app.typeKey("e", modifierFlags: [.command, .shift])
        app.typeKey("g", modifierFlags: [.control, .command])
        try assertWholeIndex()
        XCTAssertEqual(try Data(contentsOf: edited), Data("modified\n".utf8))
    }

    func testStockCommitChordReachesFocusedTerminalWithEligibleGitDraft() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let marker = home.root.appendingPathComponent("ghostty-command-return-marker")
        let file = try fixture.file("staged.txt", text: "before\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "new index content\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "staged.txt"])

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root, clipboardIsReadOnly: true)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let draft = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        XCTAssertTrue(draft.waitForExistence(timeout: 25))
        draft.click()
        draft.typeText("this draft must not commit from the shell")
        let commit = app.windows.firstMatch.buttons["Commit 1 Staged File"]
        XCTAssertTrue(commit.waitForExistence(timeout: 10))
        XCTAssertTrue(commit.isEnabled)
        let terminalTabs = app.windows.firstMatch.buttons.matching(identifier: "bailey.tab.terminal")
        let previousCount = terminalTabs.count
        app.typeKey("t", modifierFlags: .command)
        let created = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "count == %d", previousCount + 1), object: terminalTabs
        )
        XCTAssertEqual(XCTWaiter.wait(for: [created], timeout: 12), .completed)
        app.typeText("printf from-ghostty > '\(marker.path)'")
        app.typeKey(.return, modifierFlags: .command)
        let shellReceivedInput = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? String(contentsOf: marker, encoding: .utf8)) == "from-ghostty"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [shellReceivedInput], timeout: 15), .completed,
                       "Ghostty must receive Command-Return rather than submit a background Git draft")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["show", ":staged.txt"]), Data("new index content\n".utf8))
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertEqual(draft.value as? String, "this draft must not commit from the shell")
        XCTAssertTrue(commit.isEnabled)
    }

    func testReboundCommitUsesMessageFocusAndLeavesDefaultReturnInactive() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let staged = try fixture.file("staged.txt", text: "before\n")
        let unstaged = try fixture.file("unstaged.txt", text: "unchanged in HEAD\n")
        try fixture.initializeGit()
        let original = try fixture.git(["rev-parse", "HEAD"])
        try "staged change\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "staged.txt"])
        try "working tree only\n".write(to: unstaged, atomically: true, encoding: .utf8)
        _ = try home.file(".config/bailey-dev/config.toml",
                          text: #"shortcuts.commit = "control+command+j""# + "\n")

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let input = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 25))
        input.click()
        input.typeText("custom shortcut")
        input.typeKey(XCUIKeyboardKey.return, modifierFlags: .command)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), original)

        input.typeKey("j", modifierFlags: [.control, .command])
        let submitted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["log", "-1", "--format=%s"])) == Data("custom shortcut\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [submitted], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["show", "HEAD:staged.txt"]), Data("staged change\n".utf8))
        XCTAssertEqual(try fixture.git(["show", "HEAD:unstaged.txt"]), Data("unchanged in HEAD\n".utf8))
        XCTAssertEqual(try Data(contentsOf: unstaged), Data("working tree only\n".utf8))
    }

    func testFileMenuCommitStagedUsesLatestDraftAndWritesOnlyStagedChanges() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let staged = try fixture.file("staged.txt", text: "before\n")
        let unstaged = try fixture.file("unstaged.txt", text: "stay\n")
        try fixture.initializeGit()
        try "staged change\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "staged.txt"])
        try "unstaged change\n".write(to: unstaged, atomically: true, encoding: .utf8)
        let before = try fixture.git(["rev-parse", "HEAD"])

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let fileMenu = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(fileMenu.waitForExistence(timeout: 10))
        fileMenu.click()
        let gitMenu = fileMenu.menuItems["Git"]
        gitMenu.hover()
        let commit = gitMenu.menuItems["Commit Staged"]
        XCTAssertTrue(commit.waitForExistence(timeout: 10), "File must offer Commit Staged when the index has changes")
        XCTAssertFalse(commit.isEnabled, "Commit requires staged files and a nonempty draft")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: .command)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), before,
                       "The shortcut with an empty draft must leave HEAD unchanged")

        let workspace = app.menuBars.menuBarItems["Workspace"]
        workspace.click()
        XCTAssertFalse(workspace.menuItems["Commit Staged"].exists, "Workspace must not retain Commit Staged")
        XCTAssertFalse(workspace.menuItems["Space"].exists, "Spaces default to disabled in this fixture")
        let projectMenu = workspace.menuItems["Project"]
        projectMenu.hover()
        XCTAssertTrue(projectMenu.menuItems["Close Project"].waitForExistence(timeout: 5))
        XCTAssertFalse(projectMenu.menuItems["Commit Staged"].exists, "Project must not retain Commit Staged")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        app.typeKey("g", modifierFlags: [.command, .shift])
        let input = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 25))
        input.click()
        input.typeText("outdated message")
        input.typeKey("a", modifierFlags: .command)
        input.typeText("latest focused commit message")
        XCTAssertEqual(input.value as? String, "latest focused commit message")

        app.typeKey("e", modifierFlags: [.command, .shift])
        fileMenu.click()
        gitMenu.hover()
        XCTAssertTrue(commit.waitForExistence(timeout: 10))
        XCTAssertTrue(commit.isEnabled,
                      "A valid Git draft must remain committable while Files has focus")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: .command)
        let complete = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["log", "-1", "--format=%s"])) ==
                Data("latest focused commit message\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [complete], timeout: 20), .completed,
                       "The File menu must execute the currently focused Git panel's live commit action")
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(window.buttons["Commit All Changes"].waitForExistence(timeout: 15))
        fileMenu.click()
        let commitAll = app.menuItems["Commit All Changes"]
        XCTAssertTrue(commitAll.waitForExistence(timeout: 10))
        XCTAssertFalse(commitAll.isEnabled, "The remaining working tree changes need a new draft")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertNotEqual(try fixture.git(["rev-parse", "HEAD"]), before)
        XCTAssertEqual(try fixture.git(["show", "HEAD:staged.txt"]), Data("staged change\n".utf8))
        XCTAssertEqual(try fixture.git(["show", "HEAD:unstaged.txt"]), Data("stay\n".utf8))
        XCTAssertEqual(try Data(contentsOf: unstaged), Data("unstaged change\n".utf8))
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"]), Data())
    }

    func testCommitButtonCommitsWorkingTreeAndNewFilesWithoutStagingThemFirst() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("modified.txt", text: "before\n")
        try fixture.initializeGit()
        try "after\n".write(to: file, atomically: true, encoding: .utf8)
        _ = try fixture.file("new.txt", text: "new\n")
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"]), Data())

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let input = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        let button = window.buttons["Commit All Changes"]
        XCTAssertTrue(input.waitForExistence(timeout: 25))
        XCTAssertTrue(button.waitForExistence(timeout: 25))
        XCTAssertFalse(button.isEnabled)
        button.hover()
        WorkspaceUITestSupport.assertPointingHand(false)
        input.click()
        input.typeText("commit without staging")
        XCTAssertTrue(button.isEnabled)
        button.hover()
        WorkspaceUITestSupport.assertPointingHand()
        button.click()

        let committed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["log", "-1", "--format=%s"])) == Data("commit without staging\n".utf8)
        }, object: nil)
        let result = XCTWaiter.wait(for: [committed], timeout: 20)
        if result != .completed {
            XCTFail("Commit click did not submit: HEAD=\(String(decoding: try fixture.git(["log", "-1", "--format=%s"]), as: UTF8.self)); status=\(String(decoding: try fixture.git(["status", "--porcelain"]), as: UTF8.self)); draft=\(String(describing: input.value)); \(window.debugDescription)")
        }
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(try fixture.git(["show", "HEAD:modified.txt"]), Data("after\n".utf8))
        XCTAssertEqual(try fixture.git(["show", "HEAD:new.txt"]), Data("new\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain"]), Data())
    }

    func testCompactCommitContextMenuUsesCurrentIndexAndNativeShortcut() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let staged = try fixture.file("staged.txt", text: "before\n")
        try fixture.initializeGit()
        try "staged amendment\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "staged.txt"])
        _ = try fixture.file("new.txt", text: "untracked\n")
        let before = try fixture.git(["rev-parse", "HEAD"])
        let count = try fixture.git(["rev-list", "--count", "HEAD"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let input = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        let button = window.buttons["Commit 1 Staged File"]
        XCTAssertTrue(input.waitForExistence(timeout: 25))
        XCTAssertTrue(button.waitForExistence(timeout: 25))
        XCTAssertGreaterThanOrEqual(button.frame.minX, input.frame.maxX)
        XCTAssertLessThan(abs(button.frame.midY - input.frame.midY), 5)
        XCTAssertFalse(window.menuButtons["Commit Options"].exists)

        input.click()
        input.typeText("amended staged content")
        button.rightClick()
        let amend = app.menuItems["Amend Last Commit"]
        XCTAssertTrue(amend.waitForExistence(timeout: 8))
        XCTAssertTrue(app.menuItems["Commit Staged"].exists)
        XCTAssertFalse(app.menuItems["Stage All & Commit"].exists)
        XCTAssertFalse(app.menuItems["Stage All & Amend"].exists)
        amend.click()
        func waitForSubject(_ subject: String) {
            let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (try? fixture.git(["log", "-1", "--format=%s"])) == Data((subject + "\n").utf8)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [completed], timeout: 20), .completed)
        }
        waitForSubject("amended staged content")
        XCTAssertNotEqual(try fixture.git(["rev-parse", "HEAD"]), before)
        XCTAssertEqual(try fixture.git(["rev-list", "--count", "HEAD"]), count)
        XCTAssertEqual(try fixture.git(["show", "HEAD:staged.txt"]), Data("staged amendment\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain"]), Data("?? new.txt\n".utf8))

        let all = window.buttons["Commit All Changes"]
        XCTAssertTrue(all.waitForExistence(timeout: 15))
        input.click()
        input.typeText("commit remaining changes")
        all.rightClick()
        XCTAssertTrue(app.menuItems["Commit All Changes"].waitForExistence(timeout: 8))
        app.typeKey(.return, modifierFlags: .command)
        waitForSubject("commit remaining changes")
        XCTAssertEqual(try fixture.git(["show", "HEAD:new.txt"]), Data("untracked\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain"]), Data())

        let clean = window.buttons["Commit"]
        XCTAssertTrue(clean.waitForExistence(timeout: 15))
        input.click()
        input.typeText("message only amendment")
        XCTAssertFalse(clean.isEnabled)
        clean.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).rightClick()
        XCTAssertTrue(amend.waitForExistence(timeout: 8))
        XCTAssertTrue(amend.isEnabled)
        XCTAssertFalse(window.menuItems["Commit"].isEnabled)
        amend.click()
        waitForSubject("message only amendment")
        XCTAssertEqual(try fixture.git(["show", "HEAD:new.txt"]), Data("untracked\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain"]), Data())
    }

    func testRealBaileySourceHistoryDiffLoadsAcrossIndexWorktreeAndOtherSource() throws {
        // This is the Bailey source repository's actual history and source bytes,
        // not a synthetic Git snapshot. All mutations stay in a temporary clone.
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try WorkspaceUITestFixture(in: self)
        try fixture.git(["clone", "--local", "--no-hardlinks", "--single-branch", source.path, "."])
        let relativeDiff = "Bailey/Git/DiffViewerView.swift"
        let relativeTree = "Bailey/Shared/Tree/TreeRowStyle.swift"
        let diff = fixture.root.appendingPathComponent(relativeDiff)
        let tree = fixture.root.appendingPathComponent(relativeTree)
        func priorSource(_ path: String) throws -> Data {
            let history = String(decoding: try fixture.git(["log", "-2", "--format=%H", "--", path]),
                                 as: UTF8.self).split(separator: "\n")
            let previous = try XCTUnwrap(history.dropFirst().first,
                                        "An actual earlier Bailey source revision is required")
            return try fixture.git(["show", "\(previous):\(path)"])
        }
        let currentDiff = try Data(contentsOf: diff)
        let previousDiff = try priorSource(relativeDiff)
        let currentTree = try Data(contentsOf: tree)
        let previousTree = try priorSource(relativeTree)
        XCTAssertNotEqual(currentDiff, previousDiff)
        XCTAssertNotEqual(currentTree, previousTree)
        let head = try fixture.git(["rev-parse", "HEAD"])

        try previousDiff.write(to: diff)
        try fixture.git(["add", "--", relativeDiff])
        try currentDiff.write(to: diff)
        try previousTree.write(to: tree)
        let status = try fixture.git(["status", "--porcelain=v1"])
        XCTAssertEqual(String(decoding: status, as: UTF8.self),
                       "MM " + relativeDiff + "\n M " + relativeTree + "\n")
        func stagedChangeMarker() throws -> String {
            let patch = String(decoding: try fixture.git(["diff", "--cached", "--unified=0", "--", relativeDiff]),
                               as: UTF8.self)
            let lines = patch.split(separator: "\n")
            let candidate = lines.first { line in
                line.hasPrefix("+") && !line.hasPrefix("+++")
                    && line.dropFirst().trimmingCharacters(in: .whitespaces).count > 18
            } ?? lines.first { line in
                line.hasPrefix("-") && !line.hasPrefix("---")
                    && line.dropFirst().trimmingCharacters(in: .whitespaces).count > 18
            }
            return try XCTUnwrap(candidate.map { String($0.dropFirst())
                .trimmingCharacters(in: .whitespaces) },
                "A real source change needs an identifiable added or removed line")
        }
        let stagedMarker = try stagedChangeMarker()

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let all = window.descendants(matching: .any).matching(identifier: "bailey.tree.file")
        let first = all.matching(NSPredicate(format: "label ENDSWITH %@",
                                            ", " + relativeDiff))
        let staged = first.element(boundBy: 0)
        let worktree = first.element(boundBy: 1)
        let other = all.matching(NSPredicate(format: "label ENDSWITH %@",
                                            ", " + relativeTree)).firstMatch
        XCTAssertTrue(worktree.waitForExistence(timeout: 35),
                      "The real Bailey source must expose both index and worktree changes")
        XCTAssertTrue(other.waitForExistence(timeout: 20))

        staged.click()
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 25))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        let stageReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains {
                ($0.value as? String)?.contains(stagedMarker) == true
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stageReady], timeout: 25), .completed,
                       "Actual prior Bailey source must be visible as a staged native Diff")

        let editor = window.textViews["bailey.diff.worktree"]
        func showsSourceBytes(_ text: Data) -> Bool {
            (editor.value as? String)?.utf8.elementsEqual(text) == true
        }
        func verifyEditableSource(after clicking: XCUIElement, text: Data) {
            clicking.click()
            XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 25))
            WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                showsSourceBytes(text)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 25), .completed,
                           "The same folded editable TextKit document owns all real Bailey bytes")
            let folds = window.buttons.matching(
                NSPredicate(format: "label CONTAINS %@", "unmodified lines")
            )
            let folded = folds.firstMatch
            // Real source history can put an entire changed block on screen.
            // Reveal its leading fold through the editor's native scroll command.
            if !folded.exists {
                editor.typeKey(XCUIKeyboardKey.home, modifierFlags: [])
            }
            guard folded.waitForExistence(timeout: 15) else {
                return XCTFail("A real source Diff must expose a fold when its separator is on screen")
            }
            let label = folded.label
            let windowFrame = window.frame
            let visible = editor.frame.intersection(windowFrame)
            let foldFrames = folds.allElementsBoundByIndex.map(\.frame)
            let candidates = [0.25, 0.50, 0.75].map {
                CGPoint(x: visible.midX, y: visible.minY + visible.height * $0)
            }
            guard !visible.isEmpty, let click = candidates.first(where: { point in
                !foldFrames.contains { $0.contains(point) }
            }) else {
                return XCTFail("A normal text click must target a visible point outside every fold button")
            }
            window.coordinate(withNormalizedOffset: CGVector(
                dx: (click.x - windowFrame.minX) / windowFrame.width,
                dy: (click.y - windowFrame.minY) / windowFrame.height
            )).click()
            XCTAssertEqual(folded.label, label,
                           "Ordinary clicking in a real source Diff must not expand any fold")
        }
        verifyEditableSource(after: worktree, text: currentDiff)
        verifyEditableSource(after: other, text: previousTree)

        staged.click()
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 25))
        worktree.click()
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            showsSourceBytes(currentDiff)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 25), .completed)
        XCTAssertEqual(try Data(contentsOf: diff), currentDiff)
        XCTAssertEqual(try Data(contentsOf: tree), previousTree)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), status)
        XCTAssertEqual(try fixture.git(["show", ":" + relativeDiff]), previousDiff)
    }

    func testRapidStagedWorktreeAndOtherDiffSwitchesFinishAtLatestSelectedFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let baseline = (0..<18_000).map { "let value\($0) = \($0)\n" }
        let first = try fixture.file("src/First.swift", text: baseline.joined())
        let second = try fixture.file("src/Second.swift", text: baseline.joined())
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])

        var index = baseline
        index[9_000] = "let value9000 = 9001 // INDEX_ONLY\n"
        try Data(index.joined().utf8).write(to: first)
        try fixture.git(["add", "--", "src/First.swift"])

        var worktree = index
        worktree[14_000] = "let value14000 = 14002 // WORKTREE_ONLY\n"
        let worktreeBytes = Data(worktree.joined().utf8)
        try worktreeBytes.write(to: first)
        var other = baseline
        other[12_000] = "let value12000 = 12003 // SECOND_ONLY\n"
        let otherBytes = Data(other.joined().utf8)
        try otherBytes.write(to: second)
        let status = try fixture.git(["status", "--porcelain=v1"])
        XCTAssertEqual(String(decoding: status, as: UTF8.self),
                       "MM src/First.swift\n M src/Second.swift\n")

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
                                                    project: fixture.root)
        let window = app.windows.firstMatch
        app.typeKey("g", modifierFlags: [.command, .shift])
        let rows = window.descendants(matching: .any).matching(identifier: "bailey.tree.file")
        let firstRows = rows.matching(NSPredicate(format: "label ENDSWITH %@",
                                                 ", src/First.swift"))
        let staged = firstRows.element(boundBy: 0)
        let unstaged = firstRows.element(boundBy: 1)
        let independent = rows.matching(NSPredicate(format: "label ENDSWITH %@",
                                                   ", src/Second.swift")).firstMatch
        XCTAssertTrue(unstaged.waitForExistence(timeout: 30))
        XCTAssertTrue(independent.waitForExistence(timeout: 20))

        // Deliberately do not await any Diff display between these clicks.
        for target in [staged, independent, unstaged, independent, staged, unstaged] {
            target.click()
        }
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 25))
        WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
        func expect(_ marker: String, not previous: String, staged: Bool = false) {
            let pane = staged ? window.textViews["bailey.diff.canonical"]
                              : window.textViews["bailey.diff.worktree"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let text = pane.value as? String else { return false }
                return pane.exists && text.contains(marker) && !text.contains(previous)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed,
                           "Rapid navigation must resolve the most recently selected Diff: \(marker)")
            XCTAssertTrue(pane.isHittable,
                          "Correct content in an invisible or stale tab does not count")
        }
        expect("WORKTREE_ONLY", not: "SECOND_ONLY")
        XCTAssertTrue(window.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "unmodified lines")
        ).firstMatch.waitForExistence(timeout: 15),
                      "The 18k-line editable worktree must still have explicit fold controls")

        independent.click()
        expect("SECOND_ONLY", not: "WORKTREE_ONLY")
        staged.click()
        expect("INDEX_ONLY", not: "WORKTREE_ONLY", staged: true)
        unstaged.click()
        expect("WORKTREE_ONLY", not: "SECOND_ONLY")
        XCTAssertTrue((window.textViews["bailey.diff.worktree"].value as? String ?? "")
            .contains("INDEX_ONLY"),
            "The worktree contains both the staged change and its own later unstaged edit")
        XCTAssertEqual(try Data(contentsOf: first), worktreeBytes)
        XCTAssertEqual(try Data(contentsOf: second), otherBytes)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), status,
                       "Fast browsing must not mutate Git or either source file")
    }

    func testComplexGitChangesPreserveEachRealDiffAcrossRepeatedBrowsing() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let baseline = (0..<3_600).map { "let line\($0) = \($0)\n" }
        let dense = try fixture.file("src/Multihunk.swift", text: baseline.joined())
        _ = try fixture.file("src/BeforeRename.swift", text: "let renamed = \"original\"\n")
        let removed = try fixture.file("src/Removed.swift", text: "let deleted = \"GONE_ONLY\"\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])

        var staged = baseline
        for row in stride(from: 30, to: 3_540, by: 180) {
            staged[row] = "let line\(row) = \(row) + 1 // INDEX_ONLY_\(row)\n"
        }
        try Data(staged.joined().utf8).write(to: dense)
        try fixture.git(["add", "--", "src/Multihunk.swift"])

        var worktree = staged
        for row in stride(from: 85, to: 3_550, by: 180) {
            worktree[row] = "let line\(row) = \(row) + 2 // WORKTREE_ONLY_\(row)\n"
        }
        worktree.removeSubrange(1_500..<1_507)
        worktree.insert("let inserted = \"INSERT_ONLY\"\n", at: 2_500)
        let rawWorktree = worktree.joined()
        try Data(rawWorktree.utf8).write(to: dense)

        try fixture.git(["mv", "src/BeforeRename.swift", "src/AfterRename.swift"])
        let renamed = fixture.root.appendingPathComponent("src/AfterRename.swift")
        try "let renamed = \"RENAMED_WORKTREE_ONLY\"\n".write(to: renamed, atomically: true,
                                                        encoding: .utf8)
        try FileManager.default.removeItem(at: removed)
        let untracked = try fixture.file("src/Untracked.swift", text: "let brandNew = \"UNTRACKED_ONLY\"\n")
        let status = try fixture.git(["status", "--porcelain=v1"])
        let statusText = String(decoding: status, as: UTF8.self)
        XCTAssertTrue(statusText.contains("MM src/Multihunk.swift"), statusText)
        XCTAssertTrue(statusText.contains("RM src/BeforeRename.swift -> src/AfterRename.swift"), statusText)
        XCTAssertTrue(statusText.contains(" D src/Removed.swift"), statusText)
        XCTAssertTrue(statusText.contains("?? src/Untracked.swift"), statusText)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en")
        let window = app.windows.firstMatch
        try WorkspaceUITestSupport.addFolder(fixture.root, to: app, in: window)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let denseRows = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@",
                                  ", src/Multihunk.swift"))
        let stagedRow = denseRows.element(boundBy: 0)
        let worktreeRow = denseRows.element(boundBy: 1)
        XCTAssertTrue(worktreeRow.waitForExistence(timeout: 30),
                      "A partially staged file must have independent staged and unstaged rows")
        let layout = window.buttons["bailey.diff.layout"]
        let review = window.textViews["bailey.diff.canonical"]
        let editor = window.textViews["bailey.diff.worktree"]

        func expectStaged(after clicking: XCUIElement, contains marker: String,
                          excludes other: String) {
            clicking.click()
            XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 25))
            WorkspaceUITestSupport.selectDiffLayout(.unified, using: layout, in: window)
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let visible = review.value as? String else { return false }
                return review.exists && visible.contains(marker) && !visible.contains(other)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed,
                           "Staged Diff must show \(marker), not an unstaged change")
            XCTAssertTrue(review.isHittable)
        }

        expectStaged(after: stagedRow, contains: "INDEX_ONLY_30",
                     excludes: "WORKTREE_ONLY_85")
        let stagePreview = try XCTUnwrap(review.value as? String)
        XCTAssertFalse(stagePreview.contains("let line0 = 0"),
                       "Staged multi-hunk Diff must collapse distant unchanged context")

        worktreeRow.click()
        let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (editor.value as? String) == rawWorktree
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 30), .completed,
                       "Editable Diff must own exactly the complete staged+unstaged source")
        let fold = window.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "unmodified lines")
        ).firstMatch
        XCTAssertTrue(fold.waitForExistence(timeout: 15))
        let originalLabel = fold.label
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)).click()
        XCTAssertEqual(fold.label, originalLabel,
                       "A code click must not unfold a complex multi-hunk Diff")

        expectStaged(after: stagedRow, contains: "INDEX_ONLY_30",
                     excludes: "WORKTREE_ONLY_85")
        let renameRows = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", src/AfterRename.swift"))
        let renamedStaged = renameRows.element(boundBy: 0)
        let renamedWorktree = renameRows.element(boundBy: 1)
        XCTAssertTrue(renamedWorktree.waitForExistence(timeout: 15),
                      "A staged rename with further edits must expose both stage sides")
        renamedStaged.click()
        renamedWorktree.click()
        let renamedVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains {
                ($0.value as? String)?.contains("RENAMED_WORKTREE_ONLY") == true
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [renamedVisible], timeout: 20), .completed,
                       "The renamed worktree file must use its actual new path")

        let removedRow = WorkspaceUITestSupport.fileRow(removed, in: window, relativeTo: fixture.root)
        XCTAssertTrue(removedRow.waitForExistence(timeout: 15))
        removedRow.click()
        let removedVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (review.value as? String)?.contains("GONE_ONLY") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [removedVisible], timeout: 20), .completed,
                       "A deleted file must still show its old text instead of a blank Diff")
        XCTAssertTrue(review.isHittable)
        removedRow.rightClick()
        XCTAssertTrue(app.menuItems["Open HEAD File"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.menuItems["Open File"].exists,
                       "A deleted file must not offer an action that cannot open it")
        XCTAssertTrue(app.menuItems["Stage Changes"].exists)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])

        let untrackedRow = WorkspaceUITestSupport.fileRow(untracked, in: window,
                                                           relativeTo: fixture.root)
        XCTAssertTrue(untrackedRow.waitForExistence(timeout: 15))
        untrackedRow.click()
        let untrackedVisible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (editor.value as? String)?.contains("UNTRACKED_ONLY") == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [untrackedVisible], timeout: 20), .completed,
                       "An untracked source must not retain a previous file's document")
        XCTAssertTrue(editor.isHittable)

        worktreeRow.click()
        XCTAssertEqual(editor.value as? String, rawWorktree)
        XCTAssertEqual(try Data(contentsOf: dense), Data(rawWorktree.utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), status,
                       "Preview browsing must never stage, discard or write Git changes")
    }

    func testStagedAndUnstagedRowsPreviewTheirDistinctGitBaselines() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("index-side.txt", text: "HEAD contents\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "INDEX contents\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "index-side.txt"])
        try "WORKTREE contents\n".write(to: file, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let rows = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", index-side.txt"))
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 25),
                      "A path with index and worktree edits must have two distinct Git Changes rows")

        func contents() -> Set<String> {
            Set(window.textViews.allElementsBoundByIndex.compactMap { $0.value as? String })
        }
        func expectSplit(old: String, new: String) {
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let values = contents()
                return values.contains(old) && values.contains(new)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 20), .completed,
                           "The native Split Diff must show the actual baseline and selected Git side")
        }
        rows.element(boundBy: 0).click()
        // Staged revisions are intentionally read-only and have no Edit/Review
        // control. They do expose the native Split/Unified layout selector.
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        expectSplit(old: "HEAD contents\n", new: "INDEX contents\n")

        rows.element(boundBy: 1).click()
        // The worktree is editable; its immutable index baseline stays in Git.
        XCTAssertFalse(window.radioGroups["bailey.diff.mode"].exists)
        let worktreeEditor = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(worktreeEditor.waitForExistence(timeout: 15))
        XCTAssertEqual(worktreeEditor.value as? String, "WORKTREE contents\n")
        XCTAssertEqual(try fixture.git(["show", ":index-side.txt"]),
                       Data("INDEX contents\n".utf8))
        XCTAssertEqual(try Data(contentsOf: file), Data("WORKTREE contents\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data("MM index-side.txt\n".utf8))
    }

    func testGitGraphSpaceExpandsCommitWhenChangesListIsEmpty() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("only-committed.txt", text: "committed\n")
        _ = try fixture.file("nested/history.txt", text: "nested committed\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))
        let graphCommit = app.buttons.matching(NSPredicate(
            format: "label == %@", "E2E fixture history"
        )).firstMatch
        XCTAssertTrue(graphCommit.waitForExistence(timeout: 20))
        let historicalFile = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", " + file.lastPathComponent))
            .firstMatch
        XCTAssertFalse(historicalFile.exists, "A clean Graph starts with history collapsed")
        app.typeKey(" ", modifierFlags: [])
        XCTAssertTrue(historicalFile.waitForExistence(timeout: 15),
                      "With no Changes rows, Space must activate the focused Git Graph commit")
        let folder = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "nested")).firstMatch
        guard folder.waitForExistence(timeout: 10) else {
            return XCTFail("The historical directory must be rendered before checking its Focus")
        }
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        XCTAssertFalse(folder.isSelected, "Graph directory Focus must not manufacture AX Selection")
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        let nested = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", nested/history.txt")).firstMatch
        XCTAssertTrue(nested.waitForExistence(timeout: 10))
        XCTAssertFalse(nested.isSelected, "A focused historical file is not a selected resource")
        app.typeKey(" ", modifierFlags: [])
        let displayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.windows.firstMatch.textViews.allElementsBoundByIndex.contains {
                ($0.value as? String)?.contains("nested committed") == true
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [displayed], timeout: 15), .completed,
                       "Space must reach the focused file's real historical Diff before checking its AX state")
        XCTAssertTrue(nested.isSelected,
                      "Space explicitly selects the focused Graph file when opening its Diff")
        nested.rightClick()
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(nested.isSelected,
                      "Canceling the context menu must preserve the explicit Selection")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testNestedGitChangesTreeSupportsArrowSpaceReturnAndCollapseWithoutWritingIndex() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let alpha = try fixture.file("nested/alpha.txt", text: "alpha old\n")
        let beta = try fixture.file("nested/beta.txt", text: "beta old\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "alpha new\n".write(to: alpha, atomically: true, encoding: .utf8)
        try "beta new\n".write(to: beta, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "nested,"))
            .firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 25))
        // A direct tree-row click puts the keyboard receiver in the Git list.
        folder.click()
        folder.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(alpha, in: window,
            relativeTo: fixture.root).waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        let firstTab = window.buttons.matching(NSPredicate(
            format: "label CONTAINS %@", "alpha.txt"
        )).firstMatch
        XCTAssertTrue(firstTab.waitForExistence(timeout: 15),
                      "Right+Space must browse the first nested Git Changes file")
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.return, modifierFlags: [])
        let secondTab = window.buttons.matching(NSPredicate(
            format: "label CONTAINS %@", "beta.txt"
        )).firstMatch
        XCTAssertTrue(secondTab.waitForExistence(timeout: 15),
                      "Down+Return must browse the next nested file using the Git keyboard receiver")
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
        XCTAssertFalse(WorkspaceUITestSupport.fileRow(alpha, in: window,
            relativeTo: fixture.root).exists,
            "Left from the nested file must select and then collapse its parent")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M nested/alpha.txt\n M nested/beta.txt\n".utf8))
    }

    func testCommandPaletteCancellationRestoresGitChangesKeyboardNavigation() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("alpha.txt", text: "alpha old\n")
        let second = try fixture.file("beta.txt", text: "beta old\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "alpha new\n".write(to: first, atomically: true, encoding: .utf8)
        try "beta new\n".write(to: second, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 25))
        firstRow.click()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        app.typeKey("p", modifierFlags: .command)
        let search = window.textFields["bailey.commandPalette.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonExistence(timeout: 5),
                      "Escape must dismiss an empty palette before Git keyboard navigation resumes")
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        let pane = window.textViews["bailey.diff.worktree"]
        XCTAssertTrue(pane.waitForExistence(timeout: 15))
        XCTAssertEqual(pane.value as? String, "beta new\n",
                       "Down+Space must browse the next Git Changes file without moving focus to Diff")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M alpha.txt\n M beta.txt\n".utf8))
    }

    func testSlowFetchKeepsCurrentReadsAndAnotherProjectsStageAvailable() throws {
        try exerciseSlowGitTransfer(push: false)
    }

    func testSlowPushKeepsCurrentReadsAndAnotherProjectsStageAvailable() throws {
        try exerciseSlowGitTransfer(push: true)
    }

    private func exerciseSlowGitTransfer(push: Bool) throws {
        let first = try WorkspaceUITestFixture(in: self)
        let second = try WorkspaceUITestFixture(in: self)
        let firstFile = try first.file("first-transfer.txt", text: "A committed\n")
        let secondFile = try second.file("second-transfer.txt", text: "B committed\n")
        try first.initializeGit()
        try second.initializeGit()
        let transport = try WorkspaceUITestFixture(in: self, baseDirectory: first.root.appendingPathComponent(".git"))
        try transport.git(["init", "--bare", "-q", "-b", "main"])
        try first.git(["remote", "add", "origin", transport.root.path])
        try first.git(["push", "-qu", "origin", "main"])
        let action = push ? "Push" : "Fetch"
        let receivedReference: URL
        if push {
            try Data("A pushed baseline\n".utf8).write(to: firstFile)
            try first.git(["add", "first-transfer.txt"])
            try first.git(["commit", "-qm", "Push fixture target"])
            try transport.git(["config", "core.filesRefLockTimeout", "90000"])
            receivedReference = transport.root.appendingPathComponent("refs/heads/main")
        } else {
            let original = String(decoding: try transport.git(["rev-parse", "refs/heads/main"]),
                                  as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            try transport.git(["update-ref", "refs/heads/received-during-transfer", original])
            try first.git(["config", "core.filesRefLockTimeout", "90000"])
            receivedReference = first.root.appendingPathComponent(".git/refs/remotes/origin/received-during-transfer")
        }
        // Use Git's real native, bounded ref-lock wait; no executable test
        // scripts or alternate transports are allowed in the GUI sandbox.
        let lock = receivedReference.appendingPathExtension("lock")
        try FileManager.default.createDirectory(at: lock.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let upstreamBefore = try? Data(contentsOf: receivedReference)
        try Data().write(to: lock, options: .withoutOverwriting)
        var fixtureOwnsLock = true
        defer { if fixtureOwnsLock { try? FileManager.default.removeItem(at: lock) } }
        try Data("A changed\n".utf8).write(to: firstFile)
        try Data("B changed\n".utf8).write(to: secondFile)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: first.root)
        let window = app.windows.firstMatch
        let projectDock = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        func select(_ fixture: WorkspaceUITestFixture) throws {
            guard app.state == .runningForeground else {
                throw NSError(domain: "GitTransferUITest", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Bailey Dev must own the foreground before selecting a project"
                ])
            }
            projectDock.click()
            let row = window.descendants(matching: .any).matching(identifier: "bailey.project.row")
                .matching(NSPredicate(format: "label CONTAINS %@", fixture.root.lastPathComponent)).firstMatch
            guard row.waitForExistence(timeout: 10) else {
                throw NSError(domain: "GitTransferUITest", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "The exact fixture project row did not appear"
                ])
            }
            row.click()
            guard awaitGit(12, { row.isSelected && app.state == .runningForeground }) else {
                throw NSError(domain: "GitTransferUITest", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "The exact fixture project was not selected in the foreground"
                ])
            }
            let gitDock = window.buttons["bailey.dock.git"]
            if !gitDock.isSelected { app.typeKey("g", modifierFlags: [.command, .shift]) }
        }
        func awaitGit(_ timeout: TimeInterval = 12, _ condition: @escaping () -> Bool) -> Bool {
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
            return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
        }
        app.typeKey("a", modifierFlags: [.command, .shift])
        try WorkspaceUITestSupport.choose(second.root, in: app, window: window)
        try select(first)
        let rowA = WorkspaceUITestSupport.fileRow(firstFile, in: window, relativeTo: first.root)
        let rowB = WorkspaceUITestSupport.fileRow(secondFile, in: window, relativeTo: second.root)
        guard rowA.waitForExistence(timeout: 20) else { return XCTFail("Missing first Git change") }
        let more = window.descendants(matching: .any).matching(identifier: "bailey.git.branch-menu").firstMatch
        guard more.waitForExistence(timeout: 10) else { return XCTFail("Missing Git transfer menu") }
        let fileMenu = app.menuBars.menuBarItems["File"]
        let stageAll = fileMenu.menuItems["Git"].menuItems["Stage All Changes"]
        fileMenu.click()
        fileMenu.menuItems["Git"].hover()
        XCTAssertTrue(stageAll.waitForExistence(timeout: 8))
        XCTAssertTrue(stageAll.isEnabled)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        more.rightClick()
        let transfer = app.menuItems[action]
        guard transfer.waitForExistence(timeout: 6), transfer.isEnabled else {
            return XCTFail("Git \(action) must be available before the transfer starts")
        }
        transfer.click()
        fileMenu.click()
        fileMenu.menuItems["Git"].hover()
        XCTAssertTrue(stageAll.waitForExistence(timeout: 8))
        XCTAssertFalse(stageAll.isEnabled, "A conflicting write in A must stay disabled")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertFalse(window.buttons["Show Git Output"].exists, "The native transfer must be waiting, not failed")
        XCTAssertEqual(try? Data(contentsOf: receivedReference), upstreamBefore)
        let during = try first.file("during-transfer.txt", text: "A watcher refresh\n")
        XCTAssertTrue(WorkspaceUITestSupport.fileRow(during, in: window, relativeTo: first.root)
            .waitForExistence(timeout: 10), "Git Changes should refresh while the transfer is held")
        XCTAssertTrue((try first.git(["diff", "--cached", "--name-only"])).isEmpty)
        let headBadge = window.buttons["main, Worktree"]
        if headBadge.waitForExistence(timeout: 8) {
            headBadge.click()
            let historicalRow = window.descendants(matching: .any)
                .matching(identifier: "bailey.git.history.file")
                .matching(NSPredicate(format: "label ENDSWITH %@", ", first-transfer.txt")).firstMatch
            XCTAssertTrue(historicalRow.waitForExistence(timeout: 10),
                          "Committed file details remain navigable while the ref update waits")
        } else {
            XCTFail("Missing Graph head while the transfer is running")
        }

        try select(second)
        guard rowB.waitForExistence(timeout: 15) else {
            return XCTFail("Independent project did not show its own Git change before A finished")
        }
        XCTAssertFalse(rowA.exists)
        app.typeKey("e", modifierFlags: [.command, .shift])
        fileMenu.click()
        fileMenu.menuItems["Git"].hover()
        XCTAssertTrue(stageAll.waitForExistence(timeout: 8))
        XCTAssertTrue(stageAll.isEnabled, "B's File menu must not inherit A's busy state")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        app.typeKey("y", modifierFlags: [.command, .shift])
        XCTAssertTrue(awaitGit { (try? second.git(["show", ":second-transfer.txt"])) == Data("B changed\n".utf8) })
        XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertEqual(try? Data(contentsOf: receivedReference), upstreamBefore)
        XCTAssertFalse(window.buttons["Show Git Output"].exists)
        XCTAssertTrue((try first.git(["diff", "--cached", "--name-only"])).isEmpty)

        try FileManager.default.removeItem(at: lock)
        fixtureOwnsLock = false
        let firstHead = try first.git(["rev-parse", "HEAD"])
        XCTAssertTrue(awaitGit {
            let ref = push
                ? try? transport.git(["rev-parse", "refs/heads/main"])
                : try? first.git(["rev-parse", "refs/remotes/origin/received-during-transfer"])
            return ref == firstHead
        }, "Wait for the real transport result, not just the release marker")
        XCTAssertEqual(try second.git(["show", ":second-transfer.txt"]), Data("B changed\n".utf8))
        try select(first)
        XCTAssertTrue(rowA.waitForExistence(timeout: 12))
        XCTAssertFalse(rowB.exists)
        fileMenu.click()
        fileMenu.menuItems["Git"].hover()
        XCTAssertTrue(stageAll.waitForExistence(timeout: 8))
        XCTAssertTrue(stageAll.isEnabled)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
    }

    func testChangingProjectsCannotDisplayOrWriteTheFormerGitRepository() throws {
        let firstFixture = try WorkspaceUITestFixture(in: self)
        let first = try firstFixture.file("first-change.txt", text: "first committed\n")
        try firstFixture.initializeGit()
        try "first modified\n".write(to: first, atomically: true, encoding: .utf8)
        let secondFixture = try WorkspaceUITestFixture(in: self)
        let second = try secondFixture.file("second-change.txt", text: "second committed\n")
        try secondFixture.initializeGit()
        try "second modified\n".write(to: second, atomically: true, encoding: .utf8)
        let headA = try firstFixture.git(["rev-parse", "HEAD"])
        let headB = try secondFixture.git(["rev-parse", "HEAD"])

        let app = try WorkspaceUITestSupport.launch(in: self, project: firstFixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let firstRow = WorkspaceUITestSupport.fileRow(first, in: window,
                                                      relativeTo: firstFixture.root)
        XCTAssertTrue(firstRow.waitForExistence(timeout: 25))
        firstRow.click()

        app.typeKey("a", modifierFlags: [.command, .shift])
        try WorkspaceUITestSupport.choose(secondFixture.root, in: app)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let secondRow = WorkspaceUITestSupport.fileRow(second, in: window,
                                                       relativeTo: secondFixture.root)
        XCTAssertTrue(secondRow.waitForExistence(timeout: 25))
        XCTAssertFalse(firstRow.exists,
                       "Changing the selected project must remove the former Git Changes rows")
        secondRow.click()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(try firstFixture.git(["rev-parse", "HEAD"]), headA)
        XCTAssertEqual(try secondFixture.git(["rev-parse", "HEAD"]), headB)
        XCTAssertTrue(try firstFixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertTrue(try secondFixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: first), Data("first modified\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second modified\n".utf8))
    }

    func testExternalGitInitializationAppearsWithoutManualRefresh() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("initialized-externally.txt", text: "initial content\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            fixture.root.appendingPathComponent(".git").path))

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))

        // Git is initialized by another process after the panel has mounted.
        // Neither user activation nor an explicit refresh is sent to the app.
        try fixture.initializeGit()
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "label == %@", "E2E fixture history"
        )).firstMatch.waitForExistence(timeout: 25),
          "Creating .git externally must make the real Git Graph discover the repository")
        XCTAssertEqual(try fixture.git(["show", "HEAD:initialized-externally.txt"]),
                       try Data(contentsOf: file))
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testExternalWorktreeIndexAndCommitRefreshTheRealGitPanel() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("external.txt", text: "baseline\n")
        try fixture.initializeGit()
        let headBefore = try fixture.git(["rev-parse", "HEAD"])

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))
        let window = app.windows.firstMatch
        let changed = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertFalse(changed.exists, "Unmodified fixture must have no Git Changes row")

        try "external edit 中文\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertTrue(changed.waitForExistence(timeout: 25),
                      "FSEvents must refresh the visible Git Changes without a manual refresh")
        changed.click()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 15),
                      "A real Git Changes click must open its native editable Diff")

        let latest = "second external edit 中文\nwith additional lines\n"
        try latest.write(to: file, atomically: true, encoding: .utf8)
        let updatedDiff = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textViews.allElementsBoundByIndex.contains {
                ($0.value as? String)?.contains("with additional lines") == true
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [updatedDiff], timeout: 12), .completed,
                       "The open Diff must refresh even when the Git Changes row stays the same")
        try fixture.git(["add", "--", "external.txt"])
        XCTAssertEqual(try fixture.git(["show", ":external.txt"]), Data(latest.utf8))
        try fixture.git(["-c", "user.name=BaileyUITest", "-c",
                         "user.email=tests@example.invalid", "commit", "-qm", "E2E external commit"])
        XCTAssertTrue(app.buttons.matching(
            NSPredicate(format: "label == %@", "E2E external commit")
        ).firstMatch.waitForExistence(timeout: 25),
          "External commit must appear in Git Graph through real file events")
        XCTAssertNotEqual(try fixture.git(["rev-parse", "HEAD"]), headBefore)
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data(latest.utf8))
    }

    func testIgnoreMenuRejectsTrackedChangesAndWritesLiteralUntrackedRule() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let tracked = try fixture.file("tracked.txt", text: "baseline\n")
        try fixture.initializeGit()
        let originalHead = try fixture.git(["rev-parse", "HEAD"])
        try "changed tracked content\n".write(to: tracked, atomically: true, encoding: .utf8)
        let ignored = try fixture.file("literal?.txt", text: "new file\n")
        let intent = try fixture.file("intent-added.txt", text: "index intent\n")
        try fixture.git(["add", "-N", "--", "intent-added.txt"])

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))
        let window = app.windows.firstMatch
        let trackedRow = WorkspaceUITestSupport.fileRow(tracked, in: window,
                                                        relativeTo: fixture.root)
        let ignoredRow = WorkspaceUITestSupport.fileRow(ignored, in: window,
                                                        relativeTo: fixture.root)
        let intentRow = WorkspaceUITestSupport.fileRow(intent, in: window,
                                                       relativeTo: fixture.root)
        XCTAssertTrue(trackedRow.waitForExistence(timeout: 25))
        XCTAssertTrue(intentRow.waitForExistence(timeout: 25))
        XCTAssertTrue(ignoredRow.waitForExistence(timeout: 25))
        let ignoreOption = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Add to .gitignore", "添加到 .gitignore"]
        )).firstMatch
        trackedRow.rightClick()
        XCTAssertFalse(ignoreOption.exists,
                       "Git ignore must not be offered for a tracked modification")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        intentRow.rightClick()
        XCTAssertFalse(ignoreOption.exists,
                       "Intent-to-add files are already in the index and cannot be ignored")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        ignoredRow.rightClick()
        XCTAssertTrue(ignoreOption.waitForExistence(timeout: 8),
                      "Only an untracked Git Changes row may offer Add to .gitignore")
        ignoreOption.click()

        let rule = fixture.root.appendingPathComponent(".gitignore")
        let ruleWritten = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: rule.path)
                && (try? fixture.git(["check-ignore", "--no-index", "--", "literal?.txt"])) != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ruleWritten], timeout: 20), .completed)
        XCTAssertNil(try? fixture.git(["check-ignore", "--no-index", "--", "literalX.txt"]),
                     "The literal question mark must not become a wildcard")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), originalHead)
        XCTAssertEqual(try Data(contentsOf: tracked), Data("changed tracked content\n".utf8))
        XCTAssertEqual(try Data(contentsOf: ignored), Data("new file\n".utf8))
        let status = String(decoding: try fixture.git(["status", "--porcelain=v1"]), as: UTF8.self)
        XCTAssertFalse(status.contains("literal?.txt"), "Ignored paths must leave Git Changes")
        XCTAssertTrue(status.contains("tracked.txt"), "Ignoring one path must not hide tracked edits")
        XCTAssertTrue(status.contains("intent-added.txt"), "Ignoring one path must not erase intent-to-add")
    }

    func testMergeConflictMarkResolvedStagesOnlyTheActualConflictedPath() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("conflicted.txt", text: "baseline\n")
        let sibling = try fixture.file("untouched.txt", text: "keep\n")
        try fixture.initializeGit()
        try fixture.git(["config", "user.name", "BaileyUIFixture"])
        try fixture.git(["config", "user.email", "fixture@example.invalid"])
        try fixture.git(["switch", "-c", "topic"])
        try "topic edit\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "conflicted.txt"])
        try fixture.git(["commit", "-qm", "topic edit"])
        try fixture.git(["switch", "main"])
        try "main edit\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "conflicted.txt"])
        try fixture.git(["commit", "-qm", "main edit"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        XCTAssertThrowsError(try fixture.git(["merge", "--no-commit", "topic"]))
        let stages = String(decoding: try fixture.git(["ls-files", "-u", "--", "conflicted.txt"]),
                            as: UTF8.self)
        XCTAssertTrue(stages.contains(" 1\tconflicted.txt"))
        XCTAssertTrue(stages.contains(" 2\tconflicted.txt"))
        XCTAssertTrue(stages.contains(" 3\tconflicted.txt"))
        let conflictBytes = try Data(contentsOf: file)
        XCTAssertTrue(String(decoding: conflictBytes, as: UTF8.self).contains("<<<<<<<"))

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.rightClick()
        let resolve = app.menuItems.matching(NSPredicate(
            format: "title CONTAINS[cd] %@ OR title CONTAINS[cd] %@",
            "Mark Resolved", "标记为已解决"
        )).firstMatch
        XCTAssertTrue(resolve.waitForExistence(timeout: 8))
        XCTAssertTrue(resolve.isEnabled)
        resolve.click()

        let stageZero = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let result = try? fixture.git(["ls-files", "-u", "--", "conflicted.txt"]),
                  result.isEmpty else { return false }
            return (try? fixture.git(["show", ":conflicted.txt"])) == conflictBytes
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stageZero], timeout: 25), .completed,
                       "Mark Resolved must replace conflict stages with exactly the current worktree bytes")
        XCTAssertEqual(try Data(contentsOf: file), conflictBytes)
        XCTAssertEqual(try Data(contentsOf: sibling), Data("keep\n".utf8))
        XCTAssertEqual(try fixture.git(["show", ":untouched.txt"]), Data("keep\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent(".git/MERGE_HEAD").path),
            "Mark Resolved must not silently commit or cancel the ongoing merge")
    }

    func testStagedMarkdownSourceCommandLinkUsesTheSelectedDiffColumn() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let note = try fixture.file("note.md", text: "[Old source](guide.md#part)\n")
        let guide = try fixture.file("guide.md", text: "# Part\n\nBASE_GUIDE_SOURCE\n")
        try fixture.initializeGit()
        try "[New source](guide.md#part)\n".write(to: note, atomically: true, encoding: .utf8)
        try "# Part\n\nINDEX_GUIDE_SOURCE\n".write(to: guide, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "note.md", "guide.md"])
        try "# Part\n\nWORKTREE_GUIDE_SOURCE\n".write(to: guide, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let row = window.descendants(matching: .any).matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", note.md")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let tab = window.buttons.matching(identifier: "bailey.tab.diff").matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "note.md", "Staged")).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let layout = window.buttons["bailey.diff.layout"]
        XCTAssertTrue(WorkspaceUITestSupport.revealDiffLayout(layout, in: window, timeout: 15))
        WorkspaceUITestSupport.selectDiffLayout(.split, using: layout, in: window)
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        for (identifier, marker) in [("bailey.diff.baseline", "BASE_GUIDE_SOURCE"),
                                     ("bailey.diff.readonly-new", "INDEX_GUIDE_SOURCE")] {
            let editor = window.textViews.matching(identifier: identifier).firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 10))
            editor.click()
            app.typeKey(.upArrow, modifierFlags: .command)
            let point = editor.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
                .withOffset(CGVector(dx: 20, dy: 7))
            XCUIElement.perform(withKeyModifiers: .command) {
                point.hover()
                XCTAssertTrue(status.waitForExistence(timeout: 8), window.debugDescription)
                XCTAssertEqual(status.value as? String ?? status.label, "guide.md#part")
                point.click()
            }
            let target = window.textViews.matching(identifier: "bailey.diff.worktree")
                .matching(NSPredicate(format: "value CONTAINS %@", marker)).firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 10), window.debugDescription)
            XCTAssertFalse((target.value as? String ?? "").contains("WORKTREE_GUIDE_SOURCE"))
            // Return to the original comparison to exercise its other column.
            // After opening the second target, the previous tab is the first target.
            if identifier == "bailey.diff.baseline" {
                app.typeKey("[", modifierFlags: .control)
                XCTAssertTrue(editor.waitForExistence(timeout: 10))
            }
        }
        XCTAssertEqual(try String(contentsOf: guide, encoding: .utf8), "# Part\n\nWORKTREE_GUIDE_SOURCE\n")
    }

    func testGitPreviewRendersBothStagedMarkdownVersionsAndReturnsToSource() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let note = try fixture.file("note.md", text: "# Committed preview\n\nBASE_VERSION_BODY\n\n[Committed jump](#committed-preview)\n\n[Committed web](https://example.invalid/history)\n\n[Committed destination](guide.md#part)\n")
        let guide = try fixture.file("guide.md", text: "# Part\n\nCOMMITTED_GUIDE_BODY\n")
        try fixture.initializeGit()
        try "# Indexed preview\n\nINDEX_VERSION_BODY\n\n[Indexed jump](#indexed-preview)\n\n[Indexed web](https://example.invalid/index)\n\n[Indexed destination](guide.md#part)\n".write(to: note, atomically: true, encoding: .utf8)
        try "# Part\n\nINDEX_GUIDE_BODY\n".write(to: guide, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "note.md", "guide.md"])
        try "# Part\n\nWORKTREE_GUIDE_BODY\n".write(to: guide, atomically: true, encoding: .utf8)
        try "# Saved worktree\n\nUNSTAGED_VERSION_BODY\n".write(to: note, atomically: true, encoding: .utf8)
        let expectedIndex = try fixture.git(["show", ":note.md"])

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let rows = window.descendants(matching: .any).matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", note.md"))
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 25))
        let stagedRow = rows.element(boundBy: 0)
        XCTAssertTrue(window.frame.contains(CGPoint(x: stagedRow.frame.midX, y: stagedRow.frame.midY)))
        stagedRow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let diffTab = window.buttons.matching(identifier: "bailey.tab.diff").matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "note.md", "Staged"
        )).firstMatch
        XCTAssertTrue(diffTab.waitForExistence(timeout: 15))
        let tabFrame = diffTab.frame
        XCTAssertFalse(tabFrame.isEmpty)
        XCTAssertTrue(window.frame.contains(CGPoint(x: tabFrame.midX, y: tabFrame.midY)))
        let tabPoint = diffTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        tabPoint.click()
        // The user may have either Unified or Split as the default source layout.
        let unified = window.scrollViews.containing(.textView, identifier: "bailey.diff.canonical").firstMatch
        let split = window.scrollViews.containing(.textView, identifier: "bailey.diff.readonly-new").firstMatch
        let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in unified.exists || split.exists }, object: nil)
        guard XCTWaiter.wait(for: [rendered], timeout: 10) == .completed else {
            return XCTFail("The staged Diff must show a native source pane before opening its preview.")
        }
        let source = unified.exists ? unified : split
        let sourceViewport = source.frame
        tabPoint.rightClick()
        let tabMenu = app.menus.matching(identifier: "bailey.tab.diff").firstMatch
        XCTAssertTrue(tabMenu.waitForExistence(timeout: 8))
        XCTAssertFalse(tabMenu.frame.isEmpty, "Only the visible Diff tab popup owns this action")
        let showPreview = WorkspaceUITestSupport.menuItem("Show Preview", in: tabMenu)
        XCTAssertTrue(showPreview.waitForExistence(timeout: 8))
        XCTAssertTrue(showPreview.isEnabled)
        XCTAssertFalse(showPreview.frame.isEmpty)
        XCTAssertTrue(tabMenu.frame.contains(CGPoint(x: showPreview.frame.midX, y: showPreview.frame.midY)))
        showPreview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        func renderedText(_ value: String) -> XCUIElement {
            window.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", value, value)).firstMatch
        }
        XCTAssertTrue(renderedText("BASE_VERSION_BODY").waitForExistence(timeout: 15), window.debugDescription)
        let indexed = renderedText("INDEX_VERSION_BODY")
        XCTAssertTrue(indexed.waitForExistence(timeout: 15), window.debugDescription)
        XCTAssertFalse(renderedText("UNSTAGED_VERSION_BODY").exists)
        let reader = window.descendants(matching: .any).matching(identifier: "bailey.markdown.preview").firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 10))
        XCTAssertEqual(reader.frame.minY, sourceViewport.minY, accuracy: 1, "No header may take space from the document")
        XCTAssertEqual(reader.frame.maxY, sourceViewport.maxY, accuracy: 1, "No footer may take space from the document")
        XCTAssertFalse(window.buttons["bailey.diff.version-preview"].exists)
        let statuses = window.staticTexts.matching(identifier: "bailey.linkHoverStatus")
        let readers = window.descendants(matching: .any).matching(identifier: "bailey.markdown.preview").allElementsBoundByIndex
        XCTAssertEqual(readers.count, 2)
        for (label, expected) in [("Committed jump", "#committed-preview"), ("Indexed jump", "#indexed-preview")] {
            let link = window.links[label]
            XCTAssertTrue(link.waitForExistence(timeout: 5))
            link.hover()
            let update = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                statuses.count == 1 && (statuses.firstMatch.value as? String ?? statuses.firstMatch.label) == expected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [update], timeout: 5), .completed)
            let owner = try XCTUnwrap(readers.first { $0.frame.contains(CGPoint(x: link.frame.midX, y: link.frame.midY)) })
            XCTAssertTrue(owner.frame.insetBy(dx: -2, dy: -2).contains(statuses.firstMatch.frame),
                          "Historical targets belong to the matching rendered column")
        }
        let web = window.links["Indexed web"]
        XCTAssertTrue(web.waitForExistence(timeout: 5))
        web.hover()
        let webHover = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            statuses.count == 1 && (statuses.firstMatch.value as? String ?? statuses.firstMatch.label) == "https://example.invalid/index"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [webHover], timeout: 5), .completed)
        XCTAssertFalse(window.textFields["Search or enter website name"].exists)
        let destination = window.links["Indexed destination"]
        XCTAssertTrue(destination.waitForExistence(timeout: 5))
        destination.hover()
        let targetHover = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            statuses.count == 1 && (statuses.firstMatch.value as? String ?? statuses.firstMatch.label) == "guide.md#part"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [targetHover], timeout: 5), .completed)
        destination.click()
        XCTAssertTrue(renderedText("INDEX_GUIDE_BODY").waitForExistence(timeout: 10), window.debugDescription)
        XCTAssertFalse(renderedText("WORKTREE_GUIDE_BODY").exists)
        app.typeKey("[", modifierFlags: .control)
        XCTAssertTrue(indexed.waitForExistence(timeout: 10))
        indexed.click()
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let showSource = WorkspaceUITestSupport.menuItem("Show Source", in: fileMenu)
        XCTAssertTrue(showSource.waitForExistence(timeout: 8))
        XCTAssertTrue(showSource.isEnabled)
        showSource.click()
        XCTAssertTrue(reader.waitForNonExistence(timeout: 10))
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        let bytes = try fixture.git(["show", ":note.md"])
        XCTAssertEqual(bytes, expectedIndex)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "# Saved worktree\n\nUNSTAGED_VERSION_BODY\n")
    }

    func testStagedMarkdownFindFollowsRenderedSideViaFileMenu() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let note = try fixture.file("note.md", text: "# Committed\n\nBASE_VERSION_BODY\n")
        try fixture.initializeGit()
        try "## Indexed\n\nINDEX_VERSION_BODY\n".write(to: note, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "note.md"])
        let index = try fixture.git(["show", ":note.md"])
        let worktree = try Data(contentsOf: note)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let row = window.descendants(matching: .any).matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", note.md")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.click()
        let staged = window.buttons.matching(identifier: "bailey.tab.diff")
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "note.md", "Staged")).firstMatch
        XCTAssertTrue(staged.waitForExistence(timeout: 15))
        // Selecting the Git tree row does not transfer keyboard focus to the
        // comparison. Focus its source before toggling the presentation.
        let canonical = window.textViews.matching(identifier: "bailey.diff.canonical").firstMatch
        let split = window.textViews.matching(identifier: "bailey.diff.readonly-new").firstMatch
        let mounted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            canonical.exists || split.exists
        }, object: nil)
        guard XCTWaiter.wait(for: [mounted], timeout: 15) == .completed else {
            return XCTFail("The staged source must be mounted")
        }
        let source = canonical.exists ? canonical : split
        XCTAssertTrue(source.isHittable)
        source.click()
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let showPreview = WorkspaceUITestSupport.menuItem("Show Preview", in: fileMenu)
        XCTAssertTrue(showPreview.waitForExistence(timeout: 8))
        XCTAssertTrue(showPreview.isEnabled)
        showPreview.click()

        let before = window.staticTexts["BASE_VERSION_BODY"].firstMatch
        let after = window.staticTexts["INDEX_VERSION_BODY"].firstMatch
        XCTAssertTrue(before.waitForExistence(timeout: 15))
        XCTAssertTrue(after.waitForExistence(timeout: 15))
        func verifyFind(in text: XCUIElement) throws {
            let reader = try XCTUnwrap(window.scrollViews.matching(identifier: "bailey.markdown.preview")
                .allElementsBoundByIndex.first {
                    $0.frame.contains(CGPoint(x: text.frame.midX, y: text.frame.midY))
                })
            app.typeKey("f", modifierFlags: .command)
            let query = window.textFields["bailey.find.query"].firstMatch
            guard query.waitForExistence(timeout: 10) else {
                return XCTFail("Find did not open in the focused comparison")
            }
            XCTAssertTrue(reader.frame.contains(CGPoint(x: query.frame.midX, y: query.frame.midY)))
            window.buttons["bailey.find.close"].firstMatch.click()
        }
        // Opening the preview through the File menu must default to After,
        // then follow a deliberate change of the rendered side.
        try verifyFind(in: after)
        before.click()
        try verifyFind(in: before)
        XCTAssertEqual(try fixture.git(["show", ":note.md"]), index)
        XCTAssertEqual(try Data(contentsOf: note), worktree)
    }

    func testFolderInlineStageAndUnstageAreScopedToThatDirectory() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let insideA = try fixture.file("selected/a.txt", text: "A old\n")
        let insideB = try fixture.file("selected/b.txt", text: "B old\n")
        let outside = try fixture.file("outside/c.txt", text: "C old\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "A new\n".write(to: insideA, atomically: true, encoding: .utf8)
        try "B new\n".write(to: insideB, atomically: true, encoding: .utf8)
        try "C new\n".write(to: outside, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "selected,"))
            .firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 25))

        func buttons(_ titles: [String]) -> XCUIElementQuery {
            window.buttons.matching(NSPredicate(format: "label IN %@", titles))
        }
        func inlineAction(_ titles: [String], on row: XCUIElement) -> XCUIElement? {
            let y = row.frame.midY
            return buttons(titles).allElementsBoundByIndex.first { abs($0.frame.midY - y) < 5 }
        }
        let commit = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        XCTAssertTrue(commit.waitForExistence(timeout: 10))
        commit.click()
        let stageTitles = ["Stage Changes", "暂存更改"]
        let discardTitles = ["Discard Changes", "丢弃更改"]
        let stageAll = buttons(["Stage All Changes", "暂存所有更改"]).firstMatch
        let discardAll = buttons(["Discard All Changes", "丢弃所有更改"]).firstMatch
        XCTAssertFalse(stageAll.exists || discardAll.exists)
        XCTAssertFalse(buttons(stageTitles).firstMatch.exists || buttons(discardTitles).firstMatch.exists)

        let header = buttons(["CHANGES", "更改"]).firstMatch
        XCTAssertTrue(header.exists)
        header.hover()
        XCTAssertTrue(stageAll.waitForExistence(timeout: 5))
        XCTAssertTrue(discardAll.exists)
        XCTAssertFalse(buttons(stageTitles).firstMatch.exists)

        let outsideRow = WorkspaceUITestSupport.fileRow(outside, in: window, relativeTo: fixture.root)
        XCTAssertTrue(outsideRow.waitForExistence(timeout: 10))
        outsideRow.click()
        commit.hover() // Move the pointer without moving the native keyboard cursor.
        XCTAssertNotNil(inlineAction(stageTitles, on: outsideRow))
        XCTAssertNil(inlineAction(stageTitles, on: folder))
        commit.click()
        XCTAssertFalse(buttons(stageTitles).firstMatch.exists)

        let child = WorkspaceUITestSupport.fileRow(insideA, in: window, relativeTo: fixture.root)
        XCTAssertTrue(child.waitForExistence(timeout: 10))
        folder.click()
        XCTAssertTrue(child.waitForNonExistence(timeout: 5), "The user can fold the unstaged folder")
        folder.hover()
        XCTAssertTrue(buttons(stageTitles).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(stageAll.exists || discardAll.exists)
        XCTAssertNil(inlineAction(stageTitles, on: outsideRow))
        XCTAssertNotNil(inlineAction(discardTitles, on: folder))
        let stage = try XCTUnwrap(inlineAction(stageTitles, on: folder),
                                  "Only the hovered folder should expose its inline Stage button")
        XCTAssertTrue(stage.isHittable)
        stage.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":selected/a.txt"])) == Data("A new\n".utf8)
                && (try? fixture.git(["show", ":selected/b.txt"])) == Data("B new\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 25), .completed)
        XCTAssertEqual(try fixture.git(["show", ":outside/c.txt"]), Data("C old\n".utf8))

        XCTAssertTrue(folder.waitForExistence(timeout: 20))
        folder.hover()
        let unstageTitles = ["Unstage Changes", "取消暂存更改"]
        XCTAssertTrue(buttons(unstageTitles).firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(child.exists, "The staged folder must not reopen after a real index write")
        let unstage = try XCTUnwrap(inlineAction(unstageTitles, on: folder),
                                    "The hovered staged folder must offer inline Unstage after the index changes")
        XCTAssertTrue(unstage.isHittable)
        unstage.click()
        let unstaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":selected/a.txt"])) == Data("A old\n".utf8)
                && (try? fixture.git(["show", ":selected/b.txt"])) == Data("B old\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [unstaged], timeout: 25), .completed)
        let returnedFolder = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            folder.hover()
            return inlineAction(stageTitles, on: folder)?.exists == true
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [returnedFolder], timeout: 15), .completed)
        XCTAssertFalse(child.exists, "Unstage must preserve the same disclosure")
        folder.click()
        XCTAssertTrue(child.waitForExistence(timeout: 10), "The user can still reopen the folder")
        XCTAssertEqual(try fixture.git(["show", ":outside/c.txt"]), Data("C old\n".utf8))
        XCTAssertEqual(try Data(contentsOf: outside), Data("C new\n".utf8))
        XCTAssertEqual(try Data(contentsOf: insideA), Data("A new\n".utf8))
        XCTAssertEqual(try Data(contentsOf: insideB), Data("B new\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M outside/c.txt\n M selected/a.txt\n M selected/b.txt\n".utf8))
    }

    func testSameFolderDisclosureRemainsIndependentAcrossSections() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let staged = try fixture.file("shared/staged.txt", text: "base\n")
        let unstaged = try fixture.file("shared/working.txt", text: "base\n")
        try fixture.initializeGit()
        try "staged\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "shared/staged.txt"])
        try "working\n".write(to: unstaged, atomically: true, encoding: .utf8)
        let index = try fixture.git(["diff", "--cached"])
        let working = try fixture.git(["diff"])

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let folders = window.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "shared,"))
        let stagedFolder = folders.element(boundBy: 0)
        let worktreeFolder = folders.element(boundBy: 1)
        let stagedChild = WorkspaceUITestSupport.fileRow(staged, in: window, relativeTo: fixture.root)
        let worktreeChild = WorkspaceUITestSupport.fileRow(unstaged, in: window, relativeTo: fixture.root)
        XCTAssertTrue(stagedChild.waitForExistence(timeout: 25))
        XCTAssertTrue(worktreeChild.waitForExistence(timeout: 10))
        XCTAssertTrue(worktreeFolder.exists)

        stagedFolder.click()
        XCTAssertTrue(stagedChild.waitForNonExistence(timeout: 5))
        XCTAssertTrue(worktreeChild.exists)
        worktreeFolder.click()
        XCTAssertTrue(worktreeChild.waitForNonExistence(timeout: 5))
        XCTAssertFalse(stagedChild.exists)
        app.typeKey(XCUIKeyboardKey.rightArrow.rawValue, modifierFlags: [])
        XCTAssertTrue(worktreeChild.waitForExistence(timeout: 5))
        XCTAssertFalse(stagedChild.exists, "Keyboard disclosure in Changes must not affect Staged")
        stagedFolder.click()
        XCTAssertTrue(stagedChild.waitForExistence(timeout: 5))
        XCTAssertTrue(worktreeChild.exists)
        XCTAssertEqual(try fixture.git(["diff", "--cached"]), index)
        XCTAssertEqual(try fixture.git(["diff"]), working)
    }

    func testGitFolderDisclosureSurvivesLastWindowReopenAndNormalQuit() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let staged = try fixture.file("shared/staged.txt", text: "base\n")
        let working = try fixture.file("shared/working.txt", text: "base\n")
        try fixture.initializeGit()
        try "staged\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "shared/staged.txt"])
        try "working\n".write(to: working, atomically: true, encoding: .utf8)
        let index = try fixture.git(["diff", "--cached"])
        let disk = try fixture.git(["diff"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.launchEnvironment.removeValue(forKey: "BAILEY_UI_TEST_PROJECT")

        func showGit() -> XCUIElement {
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 20))
            window.buttons["bailey.dock.git"].firstMatch.click()
            return window
        }
        func folders(_ window: XCUIElement) -> [XCUIElement] {
            let query = window.descendants(matching: .any).matching(identifier: "bailey.tree.folder")
                .matching(NSPredicate(format: "label BEGINSWITH %@", "shared,"))
            XCTAssertTrue(query.element(boundBy: 1).waitForExistence(timeout: 25))
            return query.allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }
        }
        func child(_ url: URL, in window: XCUIElement) -> XCUIElement {
            WorkspaceUITestSupport.fileRow(url, in: window, relativeTo: fixture.root)
        }

        let first = showGit()
        XCTAssertTrue(child(staged, in: first).waitForExistence(timeout: 25))
        try XCTUnwrap(folders(first).first).click()
        XCTAssertTrue(child(staged, in: first).waitForNonExistence(timeout: 8))
        XCTAssertTrue(child(working, in: first).exists)

        first.buttons["_XCUI:CloseWindow"].click()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.windows.count == 0 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 15), .completed)
        app.typeKey("n", modifierFlags: [.command, .shift])
        let reopened = showGit()
        _ = folders(reopened)
        XCTAssertTrue(child(working, in: reopened).waitForExistence(timeout: 15))
        XCTAssertFalse(child(staged, in: reopened).exists, "Reopening the last native window restores its Staged fold")

        try XCTUnwrap(folders(reopened).first).click()
        XCTAssertTrue(child(staged, in: reopened).waitForExistence(timeout: 8))
        try XCTUnwrap(folders(reopened).last).click()
        XCTAssertTrue(child(working, in: reopened).waitForNonExistence(timeout: 8))
        app.typeKey("q", modifierFlags: .command)
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in app.state == .notRunning }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stopped], timeout: 20), .completed)
        app.launch()
        app.activate()
        let restarted = showGit()
        _ = folders(restarted)
        XCTAssertTrue(child(staged, in: restarted).waitForExistence(timeout: 15))
        XCTAssertFalse(child(working, in: restarted).exists, "Normal relaunch restores the latest independent Changes fold")
        XCTAssertEqual(try fixture.git(["diff", "--cached"]), index)
        XCTAssertEqual(try fixture.git(["diff"]), disk)
    }

    func testFolderStageAndUnstageTouchesOnlyNestedSelectedDirectory() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("selected/a.txt", text: "A original\n")
        let second = try fixture.file("selected/b.txt", text: "B original\n")
        let sibling = try fixture.file("untouched/c.txt", text: "C original\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "A changed\n".write(to: first, atomically: true, encoding: .utf8)
        try "B changed\n".write(to: second, atomically: true, encoding: .utf8)
        try "C changed\n".write(to: sibling, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))
        let folder = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "selected,"))
            .firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 25),
                      "The default Git Changes tree must expose the selected directory")
        folder.rightClick()
        let stage = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Stage Changes", "暂存更改"]
        )).firstMatch
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        stage.click()
        let folderStaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":selected/a.txt"])) == Data("A changed\n".utf8)
                && (try? fixture.git(["show", ":selected/b.txt"])) == Data("B changed\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [folderStaged], timeout: 25), .completed)
        XCTAssertEqual(try fixture.git(["show", ":untouched/c.txt"]), Data("C original\n".utf8),
                       "Staging a directory must not accidentally stage its sibling")

        XCTAssertTrue(folder.waitForExistence(timeout: 15))
        folder.rightClick()
        let unstage = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Unstage Changes", "取消暂存更改"]
        )).firstMatch
        XCTAssertTrue(unstage.waitForExistence(timeout: 8))
        unstage.click()
        let folderUnstaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":selected/a.txt"])) == Data("A original\n".utf8)
                && (try? fixture.git(["show", ":selected/b.txt"])) == Data("B original\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [folderUnstaged], timeout: 25), .completed)
        XCTAssertEqual(try fixture.git(["show", ":untouched/c.txt"]), Data("C original\n".utf8))
        XCTAssertEqual(try Data(contentsOf: sibling), Data("C changed\n".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("A changed\n".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("B changed\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M selected/a.txt\n M selected/b.txt\n M untouched/c.txt\n".utf8))
    }

    func testGitMultiSelectCommandShiftAndContextBatchStageRealIndex() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let names = ["a", "b", "c", "d", "e"]
        let files = try names.map { name in
            try fixture.file("select-\(name).txt", text: "\(name) before\n")
        }
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        for (name, file) in zip(names, files) {
            try "\(name) after\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let rows = files.map {
            WorkspaceUITestSupport.fileRow($0, in: window, relativeTo: fixture.root)
        }
        XCTAssertTrue(rows[4].waitForExistence(timeout: 25))
        rows[0].click()
        XCUIElement.perform(withKeyModifiers: .command) { rows[2].click() }
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected)
        XCTAssertFalse(rows[1].isSelected, "Cmd-click must toggle only the clicked Git resource")
        XCUIElement.perform(withKeyModifiers: .shift) { rows[4].click() }
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected
            && rows[3].isSelected && rows[4].isSelected)
        XCUIElement.perform(withKeyModifiers: .shift) { rows[3].click() }
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected && rows[3].isSelected)
        XCTAssertFalse(rows[1].isSelected || rows[4].isSelected)

        rows[2].rightClick()
        let stage = app.menuItems["Stage Changes"]
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        stage.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            ["a", "c", "d"].allSatisfy { name in
                (try? fixture.git(["show", ":select-\(name).txt"]))
                    == Data("\(name) after\n".utf8)
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 25), .completed,
                       "Selected SCM resources must be staged in one actual index operation")
        for name in ["b", "e"] {
            XCTAssertEqual(try fixture.git(["show", ":select-\(name).txt"]),
                           Data("\(name) before\n".utf8))
        }
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        for (name, file) in zip(names, files) {
            XCTAssertEqual(try Data(contentsOf: file), Data("\(name) after\n".utf8))
        }
    }

    func testGitChangesMenusCopyRightClickedPathsWithoutChangingSelection() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("first.txt", text: "before\n")
        let second = try fixture.file("second.txt", text: "before\n")
        try fixture.initializeGit()
        try "after first\n".write(to: first, atomically: true, encoding: .utf8)
        try "after second\n".write(to: second, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let a = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        let b = WorkspaceUITestSupport.fileRow(second, in: window, relativeTo: fixture.root)
        XCTAssertTrue(a.waitForExistence(timeout: 25))
        XCTAssertTrue(b.waitForExistence(timeout: 25))
        a.click()

        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        XCTAssertFalse(WorkspaceUITestSupport.menuItem("Copy", in: edit).isEnabled)
        let editCopyPath = WorkspaceUITestSupport.menuItem("Copy Path", in: edit)
        XCTAssertTrue(editCopyPath.isEnabled)
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Copy Relative Path", in: edit).isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        b.rightClick()
        let menu = app.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(menu.menuItems["Open File"].exists)
        XCTAssertFalse(menu.menuItems["Open Changes"].exists)
        XCTAssertFalse(menu.menuItems["Copy"].exists)
        let copyPath = menu.menuItems["Copy Path"]
        XCTAssertTrue(copyPath.exists)
        XCTAssertLessThan(menu.menuItems["Open File"].frame.midY, copyPath.frame.midY)
        XCTAssertFalse(menu.menuItems["Copy Paths"].exists,
                       "A single changed file must use a single path submenu")
        XCTAssertFalse(menu.menuItems["Select All"].exists)
        XCTAssertFalse(menu.menuItems["Deselect"].exists)
        app.typeKey("c", modifierFlags: [.command, .option])
        WorkspaceUITestSupport.assertClipboard(second.path, "Context copy targets the right-clicked file")
        XCTAssertTrue(a.isSelected && !b.isSelected)
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("first.txt", "After menu close, the shortcut uses the active selection")
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(a.isSelected && b.isSelected)
        app.typeKey("a", modifierFlags: [.command, .option])
        XCTAssertFalse(a.isSelected || b.isSelected)
    }

    func testUntrackedGitChangesFileCanBeDiscardedExplicitlyButNotByDiscardAll() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let tracked = try fixture.file("tracked.txt", text: "original\n")
        try fixture.initializeGit()
        let newFile = try fixture.file("untracked-menu.txt", text: "discard only on confirmation\n")
        let other = try fixture.file("untracked-neighbor.txt", text: "keep these bytes\n")
        try "edited\n".write(to: tracked, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let git = window.buttons["bailey.dock.git"]
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        git.click()
        let row = WorkspaceUITestSupport.fileRow(newFile, in: window, relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.rightClick()
        let menu = app.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(menu.menuItems["Stage Changes"].exists)
        XCTAssertFalse(menu.menuItems["Move to Trash…"].exists)
        XCTAssertTrue(menu.menuItems["Discard Changes…"].exists)
        app.typeKey(.escape, modifierFlags: [])
        let trackedRow = WorkspaceUITestSupport.fileRow(tracked, in: window, relativeTo: fixture.root)
        XCTAssertTrue(trackedRow.waitForExistence(timeout: 15))
        trackedRow.rightClick()
        XCTAssertTrue(menu.menuItems["Discard Changes…"].waitForExistence(timeout: 8))
        app.typeKey(.escape, modifierFlags: [])

        let header = window.buttons.matching(NSPredicate(format: "label == %@", "CHANGES")).firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        header.hover()
        let discardAll = window.buttons["Discard All Changes"].firstMatch
        XCTAssertTrue(discardAll.waitForExistence(timeout: 8))
        discardAll.click()
        let confirm = window.sheets.firstMatch.buttons["Discard All Changes"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        confirm.click()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: tracked)) == Data("original\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: newFile), Data("discard only on confirmation\n".utf8))
        XCTAssertEqual(try Data(contentsOf: other), Data("keep these bytes\n".utf8))

        func requestNewFileDiscard() -> XCUIElement {
            row.rightClick()
            let action = menu.menuItems["Discard Changes…"]
            XCTAssertTrue(action.waitForExistence(timeout: 8))
            action.click()
            let confirm = window.sheets.firstMatch.buttons["Discard Changes"]
            XCTAssertTrue(confirm.waitForExistence(timeout: 8))
            return confirm
        }
        let cancelled = requestNewFileDiscard()
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(cancelled.waitForNonExistence(timeout: 5))
        XCTAssertEqual(try Data(contentsOf: newFile), Data("discard only on confirmation\n".utf8))

        let explicitConfirm = requestNewFileDiscard()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(explicitConfirm.exists, "Unmodified Return must not discard a new file")
        XCTAssertEqual(try Data(contentsOf: newFile), Data("discard only on confirmation\n".utf8))
        app.typeKey(.return, modifierFlags: .command)
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: newFile.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [removed], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: other), Data("keep these bytes\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), Data("?? untracked-neighbor.txt\n".utf8))
    }

    func testGitChangesBatchMenuCopiesPathsWithoutFileObjectOrSingleFileActions() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("copy-first.txt", text: "first before\n")
        let second = try fixture.file("copy-second.txt", text: "second before\n")
        try fixture.initializeGit()
        try "first after\n".write(to: first, atomically: true, encoding: .utf8)
        try "second after\n".write(to: second, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let one = WorkspaceUITestSupport.fileRow(first, in: window, relativeTo: fixture.root)
        let two = WorkspaceUITestSupport.fileRow(second, in: window, relativeTo: fixture.root)
        XCTAssertTrue(one.waitForExistence(timeout: 25))
        XCTAssertTrue(two.waitForExistence(timeout: 25))
        one.click()
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(one.isSelected && two.isSelected, "The two Changes rows must be selected before opening the batch menu")
        one.rightClick()
        let menu = app.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        let menuTitles = Set(app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Stage Changes", "Open File", "Open Changes"]
        )).allElementsBoundByIndex.map(\.title))
        XCTAssertTrue(menuTitles.contains("Stage Changes"))
        for forbidden in ["Open File", "Open Changes", "Copy"] {
            XCTAssertFalse(menu.menuItems[forbidden].exists, "Batch menu unexpectedly includes \(forbidden)")
        }
        XCTAssertTrue(menu.menuItems["Reveal in Finder"].exists)
        XCTAssertTrue(menu.menuItems["Copy Paths"].exists)
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        let copiedBoth = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let text = NSPasteboard.general.string(forType: .string) ?? ""
            return text.split(separator: "\n").map(String.init).sorted() == ["copy-first.txt", "copy-second.txt"]
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copiedBoth], timeout: 5), .completed)
        XCTAssertTrue(one.isSelected && two.isSelected)
        XCTAssertEqual(try fixture.git(["show", ":copy-first.txt"]), Data("first before\n".utf8))
        XCTAssertEqual(try fixture.git(["show", ":copy-second.txt"]), Data("second before\n".utf8))
    }

    func testDiffTabMenuCopiesAndOpensAnExistingFileButNotADeletedFile() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let existing = try fixture.file("menu-existing.txt", text: "original\n")
        let deleted = try fixture.file("menu-deleted.txt", text: "deleted baseline\n")
        try fixture.initializeGit()
        try "current bytes\n".write(to: existing, atomically: true, encoding: .utf8)
        try fixture.git(["add", "menu-existing.txt"])
        try FileManager.default.removeItem(at: deleted)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" D menu-deleted.txt\nM  menu-existing.txt\n".utf8))

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let git = window.buttons["bailey.dock.git"]
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        git.click()
        let existingRow = WorkspaceUITestSupport.fileRow(existing, in: window, relativeTo: fixture.root)
        let deletedRow = WorkspaceUITestSupport.fileRow(deleted, in: window, relativeTo: fixture.root)
        XCTAssertTrue(existingRow.waitForExistence(timeout: 25))
        XCTAssertTrue(deletedRow.waitForExistence(timeout: 25))

        deletedRow.rightClick()
        let changesMenu = app.menus.matching(identifier: "bailey.tree.file").firstMatch
        XCTAssertTrue(changesMenu.waitForExistence(timeout: 8))
        for title in ["Open File", "Copy Path", "Copy Paths", "Reveal in Finder"] {
            XCTAssertFalse(changesMenu.menuItems[title].exists)
        }
        app.typeKey(.escape, modifierFlags: [])

        existingRow.click()
        let existingDiff = window.buttons.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "menu-existing.txt", "Staged"
        )).firstMatch
        XCTAssertTrue(existingDiff.waitForExistence(timeout: 15))

        existingDiff.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).rightClick()
        XCTAssertTrue(app.menuItems["Copy Path"].waitForExistence(timeout: 8))
        app.typeKey("c", modifierFlags: [.command, .option, .shift])
        WorkspaceUITestSupport.assertClipboard("menu-existing.txt", "The Staged Diff tab supplies the path")
        XCTAssertTrue(existingDiff.isSelected, "Copy must keep the Staged Diff in view")

        existingDiff.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).rightClick()
        let open = app.menuItems["Open File"]
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        open.click()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(existing, in: window).waitForExistence(timeout: 15))
        XCTAssertEqual(try Data(contentsOf: existing), Data("current bytes\n".utf8))
        XCTAssertEqual(try fixture.git(["show", ":menu-existing.txt"]), Data("current bytes\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: deleted.path))
    }

    func testGitChangesMixedStagedAndWorktreeSelectionCannotPartiallyMutate() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let staged = try fixture.file("mixed-staged.txt", text: "before staged\n")
        let unstaged = try fixture.file("mixed-unstaged.txt", text: "before unstaged\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "after staged\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "mixed-staged.txt"])
        try "after unstaged\n".write(to: unstaged, atomically: true, encoding: .utf8)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let one = WorkspaceUITestSupport.fileRow(staged, in: window, relativeTo: fixture.root)
        let two = WorkspaceUITestSupport.fileRow(unstaged, in: window, relativeTo: fixture.root)
        XCTAssertTrue(one.waitForExistence(timeout: 25))
        XCTAssertTrue(two.waitForExistence(timeout: 25))
        one.click()
        XCUIElement.perform(withKeyModifiers: .command) { two.click() }
        XCTAssertTrue(one.isSelected && two.isSelected)
        two.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in Finder"].waitForExistence(timeout: 8))
        let forbiddenTitles = ["Stage Changes", "Unstage Changes", "Discard Changes…", "Open File"]
        let menuTitles = Set(app.menuItems.matching(NSPredicate(
            format: "title IN %@", forbiddenTitles
        )).allElementsBoundByIndex.map(\.title))
        for forbidden in forbiddenTitles {
            XCTAssertFalse(menuTitles.contains(forbidden),
                           "Mixed selection must not offer \(forbidden)")
        }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(one.isSelected && two.isSelected)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data("M  mixed-staged.txt\n M mixed-unstaged.txt\n".utf8))
    }

    func testGitMultiSelectContextOutsideSetChangesOnlyClickedIndexPath() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let names = ["alpha", "beta", "gamma"]
        let files = try names.map { try fixture.file("group-\($0).txt", text: "\($0) old\n") }
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        for (name, file) in zip(names, files) {
            try "\(name) new\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let rows = files.map {
            WorkspaceUITestSupport.fileRow($0, in: app.windows.firstMatch, relativeTo: fixture.root)
        }
        XCTAssertTrue(rows[2].waitForExistence(timeout: 25))
        rows[0].click()
        XCUIElement.perform(withKeyModifiers: .command) { rows[2].click() }
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected)

        rows[1].rightClick()
        let stage = app.menuItems["Stage Changes"]
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        stage.click()
        let onlyContext = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":group-beta.txt"])) == Data("beta new\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [onlyContext], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["show", ":group-alpha.txt"]), Data("alpha old\n".utf8))
        XCTAssertEqual(try fixture.git(["show", ":group-gamma.txt"]), Data("gamma old\n".utf8))
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected,
                      "SCM context-click outside Selection must not replace the prior set")

        rows[2].rightClick()
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        stage.click()
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":group-alpha.txt"])) == Data("alpha new\n".utf8)
                && (try? fixture.git(["show", ":group-gamma.txt"])) == Data("gamma new\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        for (name, file) in zip(names, files) {
            XCTAssertEqual(try Data(contentsOf: file), Data("\(name) new\n".utf8))
        }
    }

    func testGitSelectAllEscapeAndKeyboardShiftRangeDoNotChangeGitIndex() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let names = ["a", "b", "c"]
        let files = try names.map { try fixture.file("keys-\($0).txt", text: "\($0) old\n") }
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        for (name, file) in zip(names, files) {
            try "\(name) new\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let rows = files.map {
            WorkspaceUITestSupport.fileRow($0, in: app.windows.firstMatch, relativeTo: fixture.root)
        }
        XCTAssertTrue(rows[2].waitForExistence(timeout: 25))
        rows[0].click()
        app.typeKey("a", modifierFlags: .command)
        XCTAssertTrue(rows.allSatisfy(\.isSelected), "Cmd-A must select only Git resource rows")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertFalse(rows.contains(where: \.isSelected), "Escape must only clear Git Selection")

        rows[0].click()
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .shift)
        XCTAssertTrue(rows[0].isSelected && rows[1].isSelected && !rows[2].isSelected)
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: .shift)
        XCTAssertTrue(rows.allSatisfy(\.isSelected))
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: .shift)
        XCTAssertTrue(rows[0].isSelected && rows[1].isSelected && !rows[2].isSelected)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        for (name, file) in zip(names, files) {
            XCTAssertEqual(try fixture.git(["show", ":keys-\(name).txt"]), Data("\(name) old\n".utf8))
            XCTAssertEqual(try Data(contentsOf: file), Data("\(name) new\n".utf8))
        }
    }

    func testGitMultiSelectedDiscardCancelAndConfirmPreservesUnselectedWorkingFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let home = try WorkspaceUITestFixture(in: self)
        let names = ["discard-a", "discard-b", "discard-c"]
        let staged = try fixture.file("draft-index.txt", text: "original index content\n")
        let files = try names.map { try fixture.file("\($0).txt", text: "\($0) before\n") }
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        for (name, file) in zip(names, files) {
            try "\(name) after\n".write(to: file, atomically: true, encoding: .utf8)
        }
        try "pending commit content\n".write(to: staged, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "draft-index.txt"])
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root, clipboardIsReadOnly: true)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let draft = WorkspaceUITestSupport.element("bailey.git.commit.message", in: app)
        XCTAssertTrue(draft.waitForExistence(timeout: 25))
        draft.click()
        draft.typeText("do not submit while confirming")
        let commit = app.windows.firstMatch.buttons["Commit 1 Staged File"]
        XCTAssertTrue(commit.waitForExistence(timeout: 10))
        XCTAssertTrue(commit.isEnabled)
        let rows = files.map {
            WorkspaceUITestSupport.fileRow($0, in: app.windows.firstMatch, relativeTo: fixture.root)
        }
        XCTAssertTrue(rows[2].waitForExistence(timeout: 25))
        XCUIElement.perform(withKeyModifiers: .command) { rows[0].click() }
        XCUIElement.perform(withKeyModifiers: .command) { rows[2].click() }
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected)

        func requestDiscard() {
            rows[0].rightClick()
            let action = app.menuItems["Discard Changes…"]
            XCTAssertTrue(action.waitForExistence(timeout: 8))
            action.click()
        }
        requestDiscard()
        let cancel = app.windows.firstMatch.sheets.firstMatch.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10),
                      "The multi-resource destructive action must open native confirmation")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        for (name, file) in zip(names, files) {
            XCTAssertEqual(try Data(contentsOf: file), Data("\(name) after\n".utf8))
            XCTAssertEqual(try fixture.git(["show", ":\(name).txt"]), Data("\(name) before\n".utf8))
        }
        XCTAssertTrue(rows[0].isSelected && rows[2].isSelected,
                      "Cancel must preserve the selected resources without changing bytes")

        requestDiscard()
        let confirm = app.windows.firstMatch.sheets.firstMatch.buttons["Discard Changes"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        app.typeKey(.return, modifierFlags: [])
        for (name, file) in zip(names, files) {
            XCTAssertEqual(try Data(contentsOf: file), Data("\(name) after\n".utf8),
                           "Unmodified Return must not discard changes")
        }
        if !confirm.exists { requestDiscard() }
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        app.typeKey(.return, modifierFlags: .command)
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? Data(contentsOf: files[0])) == Data("discard-a before\n".utf8)
                && (try? Data(contentsOf: files[2])) == Data("discard-c before\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 25), .completed)
        XCTAssertEqual(try Data(contentsOf: files[1]), Data("discard-b after\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head,
                       "The confirmation chord must not submit the live Git draft")
        XCTAssertEqual(try fixture.git(["show", ":draft-index.txt"]), Data("pending commit content\n".utf8))
        XCTAssertEqual(try Data(contentsOf: staged), Data("pending commit content\n".utf8))
        XCTAssertEqual(draft.value as? String, "do not submit while confirming")
        XCTAssertTrue(commit.isEnabled)
        for name in names {
            XCTAssertEqual(try fixture.git(["show", ":\(name).txt"]),
                           Data("\(name) before\n".utf8))
        }
    }

    func testGitMultiSelectSamePathAcrossStagedAndChangesKeepsActionSectionsDistinct() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("both-sides.txt", text: "HEAD\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        try "INDEX\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["add", "--", "both-sides.txt"])
        try "WORKTREE\n".write(to: file, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let rows = app.windows.firstMatch.descendants(matching: .any)
            .matching(identifier: "bailey.tree.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", both-sides.txt"))
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 25))
        let staged = rows.element(boundBy: 0)
        let changes = rows.element(boundBy: 1)
        staged.click()
        XCUIElement.perform(withKeyModifiers: .command) { changes.click() }
        XCTAssertTrue(staged.isSelected && changes.isSelected,
                      "Same path in STAGED and CHANGES must remain two selectable resources")

        changes.rightClick()
        XCTAssertTrue(app.menuItems["Reveal in Finder"].waitForExistence(timeout: 8))
        let dangerous = ["Stage Changes", "Unstage Changes", "Discard Changes…"]
        let menuTitles = Set(app.menuItems.matching(NSPredicate(
            format: "title IN %@", dangerous
        )).allElementsBoundByIndex.map(\.title))
        XCTAssertTrue(menuTitles.isEmpty,
                      "Selecting staged and unstaged versions must never mutate only one section")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertEqual(try fixture.git(["show", ":both-sides.txt"]), Data("INDEX\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data("MM both-sides.txt\n".utf8))

        changes.click()
        XCTAssertTrue(changes.isSelected && !staged.isSelected,
                      "A plain click must select only the unstaged version")
        changes.rightClick()
        let stage = app.menuItems["Stage Changes"]
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        stage.click()
        let stagedNew = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":both-sides.txt"])) == Data("WORKTREE\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stagedNew], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data("M  both-sides.txt\n".utf8))

        let refreshed = rows.element(boundBy: 0)
        XCTAssertTrue(refreshed.waitForExistence(timeout: 15))
        refreshed.rightClick()
        let unstage = app.menuItems["Unstage Changes"]
        XCTAssertTrue(unstage.waitForExistence(timeout: 8))
        unstage.click()
        let restoredIndex = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":both-sides.txt"])) == Data("HEAD\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restoredIndex], timeout: 20), .completed)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try Data(contentsOf: file), Data("WORKTREE\n".utf8))
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]),
                       Data(" M both-sides.txt\n".utf8))
    }

    func testGitMultiSelectDirectoryAndSeparateFileStagesOnlyExpandedPathspecs() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let first = try fixture.file("bundle/a.txt", text: "A old\n")
        let second = try fixture.file("bundle/b.txt", text: "B old\n")
        let outside = try fixture.file("outside.txt", text: "outside old\n")
        let untouched = try fixture.file("untouched.txt", text: "untouched old\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        for (url, text) in [(first, "A"), (second, "B"), (outside, "outside"),
                            (untouched, "untouched")] {
            try "\(text) new\n".write(to: url, atomically: true, encoding: .utf8)
        }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let folder = window.descendants(matching: .any)
            .matching(identifier: "bailey.tree.folder")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "bundle,"))
            .firstMatch
        let outsideRow = WorkspaceUITestSupport.fileRow(outside, in: window, relativeTo: fixture.root)
        XCTAssertTrue(folder.waitForExistence(timeout: 25))
        XCTAssertTrue(outsideRow.waitForExistence(timeout: 25))
        folder.click()
        XCUIElement.perform(withKeyModifiers: .command) { outsideRow.click() }
        XCTAssertTrue(folder.isSelected && outsideRow.isSelected,
                      "A directory and a leaf from another path must coexist in SCM Selection")
        folder.rightClick()
        let stage = app.menuItems["Stage Changes"]
        XCTAssertTrue(stage.waitForExistence(timeout: 8))
        stage.click()
        let staged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":bundle/a.txt"])) == Data("A new\n".utf8)
                && (try? fixture.git(["show", ":bundle/b.txt"])) == Data("B new\n".utf8)
                && (try? fixture.git(["show", ":outside.txt"])) == Data("outside new\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [staged], timeout: 25), .completed)
        XCTAssertEqual(try fixture.git(["show", ":untouched.txt"]), Data("untouched old\n".utf8))
        XCTAssertEqual(try Data(contentsOf: untouched), Data("untouched new\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
    }

    func testStageAndUnstageContextMenuChangeOnlyTheSelectedFixtureIndex() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("stage.txt", text: "committed version\n")
        let untouched = try fixture.file("untouched.txt", text: "unchanged sibling\n")
        try fixture.initializeGit()
        let headBefore = try fixture.git(["rev-parse", "HEAD"])
        try "new worktree version\n".write(to: file, atomically: true, encoding: .utf8)

        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        XCTAssertTrue(WorkspaceUITestSupport.element("bailey.dock.git", in: app)
            .waitForExistence(timeout: 20))
        let row = WorkspaceUITestSupport.fileRow(file, in: app.windows.firstMatch,
                                                 relativeTo: fixture.root)
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.rightClick()
        let stage = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Stage Changes", "暂存更改"]
        )).firstMatch
        XCTAssertTrue(stage.waitForExistence(timeout: 8), "Stage menu must be reachable from the real file row")
        stage.click()
        let indexStaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":stage.txt"])) == Data("new worktree version\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [indexStaged], timeout: 15), .completed)

        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.hover()
        let unstage = app.buttons.matching(NSPredicate(
            format: "label IN %@", ["Unstage Changes", "取消暂存更改"]
        )).firstMatch
        XCTAssertTrue(unstage.waitForExistence(timeout: 20),
                      "The hovered staged row must expose an inline Unstage button after Git refresh")
        unstage.click()
        let indexUnstaged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (try? fixture.git(["show", ":stage.txt"])) == Data("committed version\n".utf8)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [indexUnstaged], timeout: 15), .completed)
        XCTAssertEqual(try Data(contentsOf: file), Data("new worktree version\n".utf8))
        XCTAssertEqual(try Data(contentsOf: untouched), Data("unchanged sibling\n".utf8))
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), headBefore)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), Data(" M stage.txt\n".utf8))
    }
}

import AppKit
import Foundation
import XCTest

@MainActor
final class GitGraphGeometryUITests: XCTestCase {
    func testRealDividerResizePreservesCompactBranchMenuAndWholeCommitHitArea() throws {
        try verifyDivider(widths: [420, 260, 150, 320, 150])
    }

    func testDarkGraphAtMinimumPanelFontRetainsMenusAndFullRowHitArea() throws {
        try verifyDivider(theme: "dark", fontSize: 9)
    }

    func testMaximumPanelFontWithTwelveSharedWorktreesRetainsMenusAndFullRowHitArea() throws {
        try verifyDivider(theme: "light", fontSize: 18, additionalWorktrees: 11)
    }

    func testLightLongPrimaryBranchAtMinimumPanelFontRetainsItsMenuAndCommitTitle() throws {
        try verifyDivider(theme: "light", fontSize: 9, longBranch: true)
    }

    func testDarkLongPrimaryBranchAtMaximumPanelFontRetainsItsMenuAndCommitTitle() throws {
        try verifyDivider(theme: "dark", fontSize: 18, longBranch: true, language: "zh-Hans")
    }

    private func verifyDivider(
        theme: String? = nil, fontSize: CGFloat = 14, additionalWorktrees: Int = 0,
        longBranch: Bool = false, language: String? = nil,
        widths: [CGFloat] = [420, 150]
    ) throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("hit-area.txt", text: "unchanged history\n")
        try fixture.initializeGit()
        let branchName = longBranch ? "feature/很长的分支名称-" + String(repeating: "long-", count: 12) : "main"
        if longBranch { try fixture.git(["branch", "-m", branchName]) }
        try fixture.git(["branch", "topic/overflow"])
        try fixture.git(["tag", "v-resize"])
        for _ in 0..<additionalWorktrees {
            let linked = FileManager.default.temporaryDirectory
                .appendingPathComponent("Bailey-UITest-Compact-" + UUID().uuidString)
            addTeardownBlock {
                _ = try? fixture.git(["worktree", "remove", "--force", linked.path])
                try? FileManager.default.removeItem(at: linked)
            }
            try fixture.git(["worktree", "add", "-q", "--detach", linked.path, "HEAD"])
        }
        XCTAssertEqual(String(decoding: try fixture.git(["worktree", "list", "--porcelain"]),
                              as: UTF8.self).components(separatedBy: "worktree ").count - 1,
                       additionalWorktrees + 1)
        let head = try fixture.git(["rev-parse", "HEAD"])
        let oid = String(decoding: head, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var home: URL?
        if let theme {
            let configuration = try WorkspaceUITestFixture(in: self)
            _ = try configuration.file(".config/bailey-dev/config.toml",
                text: "theme = \"\(theme)\"\npanel.font-size = \(Int(fontSize))\n")
            home = configuration.root
        }
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: language, configurationHome: home, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let node = app.buttons.matching(NSPredicate(format: "value == %@", oid)).firstMatch
        let title = app.buttons.matching(NSPredicate(
            format: "label == %@", "E2E fixture history")).firstMatch
        let branch = app.buttons.matching(NSPredicate(
            format: "label IN %@", [branchName + ", Worktree", branchName + ", 工作树"])).firstMatch
        let file = window.descendants(matching: .any)
            .matching(identifier: "bailey.git.history.file")
            .matching(NSPredicate(format: "label ENDSWITH %@", ", hit-area.txt")).firstMatch
        XCTAssertTrue(node.waitForExistence(timeout: 25))
        XCTAssertTrue(title.waitForExistence(timeout: 12))
        XCTAssertTrue(branch.waitForExistence(timeout: 12))
        let origin = window.coordinate(withNormalizedOffset: .zero)
        let scale = node.frame.width / 14
        let branchLabelWidth = (branchName as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 9 * scale, weight: .semibold)
        ]).width
        let countWidth = additionalWorktrees > 0 ? (String(additionalWorktrees + 1) as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 9 * scale, weight: .medium)
        ]).width : 0
        let maximumCompactBranchWidth = branchLabelWidth + countWidth + (16 + 8 + 12 + 4) * scale + 2
        XCTAssertEqual(scale, fontSize / 14, accuracy: 0.04,
                       "The App must actually load the isolated panel font setting")
        if let theme {
            let screenshot = try XCTUnwrap(window.screenshot().image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot))
            let background = try XCTUnwrap(bitmap.colorAt(
                x: bitmap.pixelsWide * 2 / 5, y: bitmap.pixelsHigh * 3 / 4
            )?.usingColorSpace(.sRGB))
            let brightness = (background.redComponent + background.greenComponent
                              + background.blueComponent) / 3
            if theme == "light" {
                XCTAssertGreaterThan(brightness, 0.65)
            } else {
                XCTAssertLessThan(brightness, 0.45)
            }
            let attachment = XCTAttachment(screenshot: window.screenshot())
            attachment.name = "Git Graph \(theme) \(Int(fontSize))pt"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        for requestedWidth in widths {
            let dividers = window.descendants(matching: .any)
                .matching(identifier: "bailey.dock.divider")
            guard let divider = dividers.allElementsBoundByIndex
                .filter({ $0.frame.height > $0.frame.width })
                .max(by: { $0.frame.minX < $1.frame.minX }) else {
                XCTFail("The real Dock divider must expose its resize hit target: \(window.debugDescription)")
                return
            }
            let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let end = origin.withOffset(CGVector(
                dx: window.frame.width - requestedWidth, dy: window.frame.height / 2))
            start.click(forDuration: 0.1, thenDragTo: end)
            let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                abs(window.frame.maxX - node.frame.minX + scale + 6 - requestedWidth) < 5
            }, object: nil)
            guard XCTWaiter.wait(for: [resized], timeout: 8) == .completed else {
                XCTFail("The Dock divider did not reach \(requestedWidth)pt; divider=\(divider.frame), node=\(node.frame), window=\(window.frame)")
                return
            }
            XCTAssertLessThanOrEqual(branch.frame.width, maximumCompactBranchWidth,
                              "A short branch badge must not stretch when its panel widens")
            guard title.isHittable else {
                XCTFail("The commit title is outside its \(requestedWidth)pt panel at \(fontSize)pt; title=\(title.frame), branch=\(branch.frame), node=\(node.frame)\n\(window.debugDescription)")
                return
            }
            branch.rightClick()
            let rename = app.menuItems.matching(NSPredicate(
                format: "title IN %@", ["Rename Branch…", "重命名分支…"])).firstMatch
            let copy = app.menuItems.matching(NSPredicate(
                format: "title IN %@", ["Copy Branch Name", "复制分支名称"])).firstMatch
            XCTAssertTrue(rename.waitForExistence(timeout: 8))
            XCTAssertTrue(copy.waitForExistence(timeout: 8))
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            let rowLeft = node.frame.minX - scale
            let height = max(36, ceil(38 * scale))
            let rowTop = node.frame.midY - height / 2
            let width = window.frame.maxX - rowLeft
            for point in [
                CGPoint(x: 10 * scale, y: height / 2), CGPoint(x: 28 * scale, y: height / 2),
                CGPoint(x: min(142 * scale, width - 18), y: height * 0.79),
                CGPoint(x: width - 8, y: height * 0.34),
                CGPoint(x: 18 * scale, y: 1)
            ] {
                let wasExpanded = file.exists
                origin.withOffset(CGVector(
                    dx: rowLeft + point.x - window.frame.minX,
                    dy: rowTop + point.y - window.frame.minY)).click()
                let toggled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    file.exists != wasExpanded
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [toggled], timeout: 8), .completed,
                               "The commit row must toggle once at \(point), width \(requestedWidth)")
            }
            // The bottom-left row contains a deliberate Copy Commit Hash
            // button, not a second commit-toggle target. Verify its own action.
            let copyHash = app.buttons.matching(identifier: "bailey.git.history.copyHash").firstMatch
            XCTAssertTrue(copyHash.isHittable,
                          "The commit hash action must remain reachable at \(requestedWidth)pt")
            let expandedBeforeCopy = file.exists
            copyHash.click()
            XCTAssertEqual(NSPasteboard.general.string(forType: .string), oid,
                           "The visible hash button must copy the actual commit OID")
            XCTAssertEqual(file.exists, expandedBeforeCopy,
                           "Copy Commit Hash cannot accidentally toggle the commit")
        }
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["status", "--porcelain=v1"]), Data())
        XCTAssertEqual(try fixture.git(["show", "HEAD:hit-area.txt"]),
                       Data("unchanged history\n".utf8))
    }

    func testLightGraphPaintsTagStashDetachedAndUnreferencedWorktreeIconsLikeTheirNodes() throws {
        try verifySpecialGraphColors(theme: "light")
    }

    func testDarkGraphPaintsTagStashDetachedAndUnreferencedWorktreeIconsLikeTheirNodes() throws {
        try verifySpecialGraphColors(theme: "dark")
    }

    private func verifySpecialGraphColors(theme: String) throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let tracked = try fixture.file("tagged.txt", text: "tagged contents\n")
        try fixture.initializeGit()
        let taggedOID = String(decoding: try fixture.git(["rev-parse", "HEAD"]), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.git(["tag", "v-glyphs"])
        _ = try fixture.file("head.txt", text: "current HEAD\n")
        try fixture.git(["add", "."])
        try fixture.git(["commit", "-qm", "Detached head history"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        let headOID = String(decoding: head, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.git(["remote", "add", "origin", fixture.root.path])
        try fixture.git(["update-ref", "refs/remotes/origin/main", "HEAD"])
        try fixture.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        let linked = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-UITest-Glyphs-" + UUID().uuidString)
        addTeardownBlock {
            _ = try? fixture.git(["worktree", "remove", "--force", linked.path])
            try? FileManager.default.removeItem(at: linked)
        }
        try fixture.git(["worktree", "add", "-q", "--detach", linked.path, "HEAD"])
        try "unreferenced checkout\n".write(to: linked.appendingPathComponent("standalone.txt"),
                                           atomically: true, encoding: .utf8)
        try fixture.git(["-C", linked.path, "add", "."])
        try fixture.git(["-C", linked.path, "commit", "-qm", "Unreferenced colored worktree"])
        let linkedOID = String(decoding: try fixture.git(["-C", linked.path, "rev-parse", "HEAD"]),
                               as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(try fixture.git(["for-each-ref", "--contains", linkedOID]).isEmpty)
        try "stashed changes\n".write(to: tracked, atomically: true, encoding: .utf8)
        try fixture.git(["stash", "push", "-m", "colored stash"])
        let stash = try fixture.git(["rev-parse", "stash@{0}"])
        let stashOID = String(decoding: stash, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.git(["checkout", "-q", "--detach", "HEAD"])
        XCTAssertThrowsError(try fixture.git(["symbolic-ref", "-q", "HEAD"]))
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"\(theme)\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let current = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", fixture.root.lastPathComponent + " · ")).firstMatch
        let standalone = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", linked.lastPathComponent + " · ")).firstMatch
        let tag = app.buttons.matching(NSPredicate(format: "label == %@", "v-glyphs")).firstMatch
        let stashBadge = app.buttons.matching(NSPredicate(format: "label == %@", "stash@{0}")).firstMatch
        for (badge, oid, path) in [
            (tag, taggedOID, "tagged.txt"), (stashBadge, stashOID, "tagged.txt"),
            (current, headOID, "head.txt"), (standalone, linkedOID, "standalone.txt")
        ] {
            XCTAssertTrue(badge.waitForExistence(timeout: 25))
            let node = app.buttons.matching(NSPredicate(format: "value == %@", oid)).firstMatch
            XCTAssertTrue(node.waitForExistence(timeout: 15))
            let badgeColors = try coloredPixels(in: badge, leftFraction: 0.25)
            let nodeColors = try coloredPixels(in: node, leftFraction: 1)
            XCTAssertFalse(badgeColors.isEmpty)
            XCTAssertFalse(nodeColors.isEmpty)
            var nearestHue = CGFloat.infinity
            for first in badgeColors {
                for second in nodeColors {
                    let delta = abs(first.hueComponent - second.hueComponent)
                    nearestHue = min(nearestHue, min(delta, 1 - delta))
                }
            }
            XCTAssertLessThan(nearestHue, 0.08,
                              "\(badge.label) icon must match its actual DAG node in \(theme)")
            let file = app.windows.firstMatch.descendants(matching: .any)
                .matching(identifier: "bailey.git.history.file")
                .matching(NSPredicate(format: "label ENDSWITH %@", ", " + path)).firstMatch
            XCTAssertFalse(file.exists)
            node.click()
            XCTAssertTrue(file.waitForExistence(timeout: 15))
            badge.click()
            XCTAssertTrue(file.waitForNonExistence(timeout: 12))
        }
        current.rightClick()
        let copy = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Copy Commit Hash", "复制提交哈希"])).firstMatch
        let checkout = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Checkout (Detached)", "检出（游离 HEAD）"])).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 8))
        XCTAssertFalse(checkout.exists)
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), headOID,
                       "Detached HEAD must copy its real commit hash without changing the selected checkout")
        current.rightClick()
        let worktree = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["Worktree", "工作树"])).firstMatch
        XCTAssertTrue(worktree.waitForExistence(timeout: 8))
        worktree.click()
        let removal = worktree.descendants(matching: .menuItem).matching(NSPredicate(
            format: "title IN %@", ["Remove Worktree…", "移除工作树…"])).firstMatch
        XCTAssertTrue(removal.waitForExistence(timeout: 8))
        XCTAssertFalse(removal.isEnabled, "The detached main checkout must not become removable")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["rev-parse", "stash@{0}"]), stash)
        XCTAssertEqual(try fixture.git(["symbolic-ref", "refs/remotes/origin/HEAD"]),
                       Data("refs/remotes/origin/main\n".utf8))
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: tracked), Data("tagged contents\n".utf8))
    }

    private func coloredPixels(in element: XCUIElement, leftFraction: CGFloat) throws -> [NSColor] {
        let data = try XCTUnwrap(element.screenshot().image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        var colors: [NSColor] = []
        for x in 0..<max(1, Int(CGFloat(bitmap.pixelsWide) * leftFraction)) {
            for y in 0..<bitmap.pixelsHigh {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let channels = [color.redComponent, color.greenComponent, color.blueComponent]
                if channels.max()! - channels.min()! > 0.12 { colors.append(color) }
            }
        }
        return colors
    }

    func testDirtyLinkedCheckoutDoesNotBendTheRealParentRail() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("story.txt", text: "root\n")
        try fixture.initializeGit()
        _ = try fixture.file("story.txt", text: "common\n")
        try fixture.git(["add", "--", "story.txt"])
        try fixture.git(["commit", "-qm", "Common parent"])
        func oid(_ args: [String]) throws -> String {
            String(decoding: try fixture.git(args), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let main = try oid(["rev-parse", "HEAD"])
        let tree = try oid(["rev-parse", "HEAD^{tree}"])
        let detached = try oid(["commit-tree", tree, "-p", main, "-m", "Detached continuation"])
        let side = try oid(["commit-tree", tree, "-p", main, "-m", "Real topic join"])
        try fixture.git(["update-ref", "refs/heads/topic/join", side])
        let detachedCheckout = try WorkspaceUITestFixture(in: self)
        let dirtyCheckout = try WorkspaceUITestFixture(in: self)
        for (checkout, tip) in [(detachedCheckout, detached), (dirtyCheckout, main)] {
            try fixture.git(["worktree", "add", "-q", "--detach", checkout.root.path, tip])
            addTeardownBlock {
                _ = try? fixture.git(["worktree", "remove", "--force", checkout.root.path])
            }
        }
        let dirtyFile = try dirtyCheckout.file("story.txt", text: "unsaved in the linked checkout\n")
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        func node(_ value: String) -> XCUIElement {
            window.buttons.matching(NSPredicate(format: "value == %@", value)).firstMatch
        }
        let a = node(detached), b = node(side), parent = node(main), dirty = node(dirtyCheckout.root.path)
        for item in [a, b, parent, dirty] {
            guard item.waitForExistence(timeout: 15) else {
                XCTFail("Missing real Graph row: \(item)"); return
            }
        }
        let (first, second) = a.frame.midY < b.frame.midY ? (a, b) : (b, a)
        XCTAssertLessThan(second.frame.midY, dirty.frame.midY)
        XCTAssertLessThan(dirty.frame.midY, parent.frame.midY)
        XCTAssertEqual(first.frame.midX, parent.frame.midX, accuracy: 0.8)
        XCTAssertNotEqual(dirty.frame.midX, parent.frame.midX,
                          "The worktree must yield the ongoing real parent rail")
        XCTAssertNotEqual(dirty.frame.midX, second.frame.midX,
                          "The genuine sibling branch must still have its own path")

        let screenshot = window.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "真实 Git Graph：共享父节点、独立脏工作树与直线父边"
        attachment.lifetime = .keepAlways
        add(attachment)
        try verifyGraphRailPixels([
            (first, [-8, 0, 8].map { dirty.frame.midY + $0 } + [parent.frame.midY - 10],
             "The real first-parent rail stays straight through the dirty row and into the parent"),
            (second, [-8, 0, 8].map { dirty.frame.midY + $0 },
             "The second real branch remains visible until its join"),
        ], in: window, screenshot: screenshot)
        XCTAssertEqual(try oid(["rev-parse", "HEAD"]), main)
        XCTAssertEqual(try oid(["-C", dirtyCheckout.root.path, "rev-parse", "HEAD"]), main)
        XCTAssertEqual(try Data(contentsOf: dirtyFile), Data("unsaved in the linked checkout\n".utf8))
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)

        try fixture.git(["-C", dirtyCheckout.root.path, "restore", "--", "story.txt"])
        XCTAssertTrue(dirty.waitForNonExistence(timeout: 15))
        XCTAssertEqual(first.frame.midX, parent.frame.midX, accuracy: 0.8,
                       "A worktree status refresh must not move real Git nodes")
    }

    func testSecondAndThirdGitRailsStayStraightAcrossDirtyCheckouts() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("shared.txt", text: "original\n")
        try fixture.initializeGit()
        func git(_ args: [String], date: String? = nil) throws -> String {
            String(decoding: try fixture.git(args, date: date), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let common = try git(["rev-parse", "HEAD"])
        let tree = try git(["rev-parse", "HEAD^{tree}"])
        func commit(_ title: String, parent: String, hour: Int) throws -> String {
            try git(["commit-tree", tree, "-p", parent, "-m", title],
                    date: String(format: "2026-01-02T%02d:00:00+0000", hour))
        }
        let secondParent = try commit("Second lane parent", parent: common, hour: 2)
        let thirdParent = try commit("Third lane parent", parent: common, hour: 1)
        let first = try commit("First lane control", parent: common, hour: 6)
        let second = try commit("Second lane tip", parent: secondParent, hour: 5)
        let third = try commit("Third lane tip", parent: thirdParent, hour: 4)
        for (name, hash) in [("first", first), ("second", second), ("third", third)] {
            try fixture.git(["update-ref", "refs/heads/" + name, hash])
        }
        XCTAssertEqual(try git(["rev-list", "--date-order", "--all"]).split(separator: "\n").map(String.init),
                       [first, second, third, secondParent, thirdParent, common])
        let dirtySecond = try WorkspaceUITestFixture(in: self)
        let dirtyThird = try WorkspaceUITestFixture(in: self)
        for (checkout, hash) in [(dirtySecond, secondParent), (dirtyThird, thirdParent)] {
            try fixture.git(["worktree", "add", "-q", "--detach", checkout.root.path, hash])
            addTeardownBlock { _ = try? fixture.git(["worktree", "remove", "--force", checkout.root.path]) }
            _ = try checkout.file("shared.txt", text: "unsaved \(hash)\n")
        }
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\npanel.font-size = 9\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        func node(_ value: String) throws -> XCUIElement {
            let target = window.buttons.matching(NSPredicate(format: "value == %@", value)).firstMatch
            guard target.waitForExistence(timeout: 15) else {
                throw NSError(domain: "BaileyUITestGitGraphRowMissing", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Actual Graph row is missing: " + value])
            }
            return target
        }
        let control = try node(first), base = try node(common)
        let secondTip = try node(second), thirdTip = try node(third)
        let secondHead = try node(secondParent), thirdHead = try node(thirdParent)
        let b = try node(dirtySecond.root.path), c = try node(dirtyThird.root.path)
        let distance = secondTip.frame.midX - control.frame.midX
        XCTAssertGreaterThan(distance, 3)
        XCTAssertEqual(thirdTip.frame.midX - secondTip.frame.midX, distance, accuracy: 0.8)
        XCTAssertEqual(base.frame.midX, control.frame.midX, accuracy: 0.8)
        XCTAssertEqual(secondTip.frame.midX, secondHead.frame.midX, accuracy: 0.8)
        XCTAssertEqual(thirdTip.frame.midX, thirdHead.frame.midX, accuracy: 0.8)
        XCTAssertEqual(b.frame.midX, c.frame.midX, accuracy: 0.8)
        XCTAssertGreaterThan(b.frame.midX, thirdTip.frame.midX)
        XCTAssertTrue(control.frame.midY < secondTip.frame.midY && secondTip.frame.midY < thirdTip.frame.midY)
        XCTAssertTrue(thirdTip.frame.midY < b.frame.midY && b.frame.midY < secondHead.frame.midY)
        XCTAssertTrue(secondHead.frame.midY < c.frame.midY && c.frame.midY < thirdHead.frame.midY)
        XCTAssertLessThan(thirdHead.frame.midY, base.frame.midY)
        let screenshot = window.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "真实 Git Graph：第二与第三车道及合法汇合"
        attachment.lifetime = .keepAlways
        add(attachment)
        let finalJoinY = (thirdHead.frame.midY + base.frame.midY) / 2 - 2
        try verifyGraphRailPixels([
            (control, [b.frame.midY, c.frame.midY, base.frame.midY - 9],
             "First lane control reaches the common parent"),
            (secondTip, [b.frame.midY - 6, b.frame.midY, b.frame.midY + 6, secondHead.frame.midY - 8, finalJoinY],
             "Second lane passes the dirty row and remains visible before its real join"),
            (thirdTip, [c.frame.midY - 6, c.frame.midY, c.frame.midY + 6, thirdHead.frame.midY - 8, finalJoinY],
             "Third lane passes the dirty row and remains visible before its real join"),
        ], in: window, screenshot: screenshot)
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), common)
        for (checkout, hash) in [(dirtySecond, secondParent), (dirtyThird, thirdParent)] {
            XCTAssertEqual(try git(["-C", checkout.root.path, "rev-parse", "HEAD"]), hash)
            XCTAssertEqual(try Data(contentsOf: checkout.root.appendingPathComponent("shared.txt")),
                           Data("unsaved \(hash)\n".utf8))
        }
    }

    func testOpenGraphFollowsNewLocalAndLinkedCommitsThenARealMerge() throws {
        let repo = try WorkspaceUITestFixture(in: self)
        _ = try repo.file("base.txt", text: "shared ancestry\n")
        try repo.initializeGit()
        let base = try gitGraphOID(repo, ["rev-parse", "HEAD"])
        let second = try WorkspaceUITestFixture(in: self)
        let third = try WorkspaceUITestFixture(in: self)
        for (branch, checkout) in [("second", second), ("third", third)] {
            try repo.git(["worktree", "add", "-q", "-b", branch, checkout.root.path, base])
            addTeardownBlock { _ = try? repo.git(["worktree", "remove", "--force", checkout.root.path]) }
        }
        func record(_ checkout: WorkspaceUITestFixture, file: String, title: String, hour: Int) throws -> String {
            _ = try checkout.file(file, text: title + "\n")
            try checkout.git(["add", "--", file])
            try checkout.git(["commit", "-qm", title], date: liveGraphDate(hour))
            return try gitGraphOID(checkout, ["rev-parse", "HEAD"])
        }
        let a0 = try record(repo, file: "main.txt", title: "Main original", hour: 6)
        let b0 = try record(second, file: "second.txt", title: "Second original", hour: 5)
        let c0 = try record(third, file: "third.txt", title: "Third original", hour: 4)
        let app = try launchLiveGraph(repo)
        let window = app.windows.firstMatch
        func row(_ oid: String) throws -> XCUIElement { try requireGraphNode(oid, in: window) }

        let original = try [a0, b0, c0].map(row)
        let originalX = original.map { $0.frame.midX }
        XCTAssertLessThan(originalX[0], originalX[1])
        XCTAssertLessThan(originalX[1], originalX[2])
        let originalParent = try row(base)
        XCTAssertEqual(original[0].frame.midX, originalParent.frame.midX, accuracy: 0.8)
        _ = try second.file("second.txt", text: "unsaved in second worktree\n")
        let dirty = try row(second.root.path)
        for (index, hash) in [a0, b0, c0].enumerated() {
            XCTAssertEqual(try row(hash).frame.midX, originalX[index], accuracy: 0.8,
                           "Uncommitted content alone must not move an existing rail")
        }
        XCTAssertEqual(dirty.frame.midX, original[1].frame.midX, accuracy: 0.8)

        let a1 = try record(repo, file: "main.txt", title: "Main advances", hour: 7)
        let newMain = try row(a1)
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "HEAD^"]), a0)
        XCTAssertEqual(newMain.frame.midX, original[0].frame.midX, accuracy: 0.8)
        try verifyGraphRailPixels([(newMain, [(newMain.frame.midY + original[0].frame.midY) / 2],
                                    "New main commit connects to the already visible main parent")],
                                  in: window, screenshot: window.screenshot())

        let b1 = try record(second, file: "second.txt", title: "Second advances", hour: 8)
        let newSecond = try row(b1)
        XCTAssertTrue(dirty.waitForNonExistence(timeout: 15), "A real commit replaces the dirty diamond")
        XCTAssertEqual(try gitGraphOID(second, ["rev-parse", "HEAD^"]), b0)
        XCTAssertLessThan(newSecond.frame.midY, newMain.frame.midY)
        XCTAssertEqual(newSecond.frame.midX, original[1].frame.midX, accuracy: 0.8)
        try verifyGraphRailPixels([(newSecond, [newMain.frame.midY, original[1].frame.midY - 9],
                                    "Reordered second branch still reaches its own parent")],
                                  in: window, screenshot: window.screenshot())

        let c1 = try record(third, file: "third.txt", title: "Third advances", hour: 9)
        let newThird = try row(c1)
        XCTAssertEqual(try gitGraphOID(third, ["rev-parse", "HEAD^"]), c0)
        XCTAssertLessThan(newThird.frame.midY, newSecond.frame.midY)
        XCTAssertEqual(newThird.frame.midX, original[2].frame.midX, accuracy: 0.8)
        try verifyGraphRailPixels([(newThird, [newSecond.frame.midY, newMain.frame.midY, original[2].frame.midY - 9],
                                    "The newly leading third branch retains its continuous real edge")],
                                  in: window, screenshot: window.screenshot())

        try repo.git(["merge", "--no-ff", "-m", "Two actual parents", "second"], date: liveGraphDate(10))
        let mergeOID = try gitGraphOID(repo, ["rev-parse", "HEAD"])
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "HEAD^1", "HEAD^2"]), a1 + "\n" + b1)
        let merge = try row(mergeOID)
        XCTAssertEqual(merge.frame.midX, newMain.frame.midX, accuracy: 0.8)
        XCTAssertLessThan(merge.frame.midY, newThird.frame.midY)
        let screenshot = window.screenshot()
        try verifyGraphRailPixels([
            (merge, [newThird.frame.midY, newSecond.frame.midY, newMain.frame.midY - 9],
             "The new merge still connects to its real first parent"),
            (newSecond, [newThird.frame.midY, newSecond.frame.midY - 9],
             "The real second-parent edge remains visible across the intervening branch"),
        ], in: window, screenshot: screenshot)
        let image = XCTAttachment(screenshot: screenshot)
        image.name = "实时 Git 图谱：主分支、两条工作树与真实合并"
        image.lifetime = .keepAlways
        add(image)
        _ = try row(base)
        XCTAssertEqual(app.windows.count, 1, "No reopening or switching the Git Graph was required")
        XCTAssertTrue(try repo.git(["status", "--porcelain=v1"]).isEmpty)
        XCTAssertEqual(try Data(contentsOf: third.root.appendingPathComponent("third.txt")), Data("Third advances\n".utf8))
    }

    func testOpenGraphFollowsActualFetchAndThenKeepsRailsWhenHeadLabelChanges() throws {
        let repo = try WorkspaceUITestFixture(in: self)
        _ = try repo.file("remote.txt", text: "base\n")
        try repo.initializeGit()
        let base = try gitGraphOID(repo, ["rev-parse", "HEAD"])
        let remote = try WorkspaceUITestFixture(in: self)
        try repo.git(["init", "-q", "--bare", "-b", "main", remote.root.path])
        try repo.git(["remote", "add", "origin", remote.root.path])
        try repo.git(["push", "-q", "-u", "origin", "main"])
        let writer = try WorkspaceUITestFixture(in: self)
        try repo.git(["clone", "-q", "--no-local", remote.root.path, writer.root.path])
        try writer.git(["config", "user.name", "BaileyUITest"])
        try writer.git(["config", "user.email", "tests@example.invalid"])

        let app = try launchLiveGraph(repo)
        let window = app.windows.firstMatch
        let original = try requireGraphNode(base, in: window)
        _ = try writer.file("remote.txt", text: "now on origin\n")
        try writer.git(["add", "--", "remote.txt"])
        try writer.git(["commit", "-qm", "Remote advances independently"], date: liveGraphDate(10))
        try writer.git(["push", "-q", "origin", "main"])
        let fetched = try gitGraphOID(writer, ["rev-parse", "HEAD"])
        let remoteRow = window.buttons.matching(NSPredicate(format: "value == %@", fetched)).firstMatch
        XCTAssertFalse(remoteRow.exists, "An upstream push is not already present in the local DAG")
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "refs/remotes/origin/main"]), base)

        let more = app.descendants(matching: .any).matching(identifier: "bailey.git.more-actions").firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 12))
        more.click()
        let fetch = app.menuItems["Fetch"]
        XCTAssertTrue(fetch.waitForExistence(timeout: 8))
        XCTAssertTrue(fetch.isEnabled)
        fetch.click()
        _ = try requireGraphNode(fetched, in: window)
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "refs/remotes/origin/main"]), fetched)
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "HEAD"]), base, "Fetch cannot advance local HEAD")
        XCTAssertEqual(remoteRow.frame.midX, original.frame.midX, accuracy: 0.8)
        let previousCoordinates = [remoteRow.frame, original.frame]
        try verifyGraphRailPixels([(remoteRow, [(remoteRow.frame.midY + original.frame.midY) / 2],
                                    "The new remote node connects to the existing local commit")],
                                  in: window, screenshot: window.screenshot())

        try repo.git(["switch", "-qc", "follow-fetched", fetched])
        let branch = window.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "follow-fetched")).firstMatch
        XCTAssertTrue(branch.waitForExistence(timeout: 15))
        XCTAssertLessThan(abs(branch.frame.midY - remoteRow.frame.midY), 16,
                          "The current branch badge must belong to the fetched commit")
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "HEAD"]), fetched)
        XCTAssertEqual(try gitGraphOID(repo, ["rev-parse", "main"]), base)
        for (index, row) in [remoteRow, original].enumerated() {
            XCTAssertEqual(row.frame.midX, previousCoordinates[index].midX, accuracy: 0.8)
        }
        // The status header may change height when the newly checked-out
        // branch has no upstream. Compare the graph's own row separation.
        XCTAssertEqual(original.frame.midY - remoteRow.frame.midY,
                       previousCoordinates[1].midY - previousCoordinates[0].midY, accuracy: 1)
        try verifyGraphRailPixels([(remoteRow, [(remoteRow.frame.midY + original.frame.midY) / 2],
                                    "Moving the checkout label keeps the parent rail painted")],
                                  in: window, screenshot: window.screenshot())
        XCTAssertTrue(try repo.git(["status", "--porcelain=v1"]).isEmpty)
    }

    private func gitGraphOID(_ repo: WorkspaceUITestFixture, _ args: [String]) throws -> String {
        String(decoding: try repo.git(args), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func liveGraphDate(_ hour: Int) -> String {
        String(format: "2026-02-02T%02d:00:00+0000", hour)
    }

    private func launchLiveGraph(_ repo: WorkspaceUITestFixture) throws -> XCUIApplication {
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml", text: "theme = \"dark\"\npanel.font-size = 9\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en",
            configurationHome: home.root, project: repo.root, clipboardIsReadOnly: true)
        app.typeKey("g", modifierFlags: [.command, .shift])
        return app
    }

    private func requireGraphNode(_ identity: String, in window: XCUIElement) throws -> XCUIElement {
        let node = window.buttons.matching(NSPredicate(format: "value == %@", identity)).firstMatch
        return try XCTUnwrap(node.waitForExistence(timeout: 15) ? node : nil,
                             "Missing live Git Graph row for \(identity)")
    }

    private func verifyGraphRailPixels(
        _ checks: [(node: XCUIElement, rows: [CGFloat], message: String)],
        in window: XCUIElement, screenshot: XCUIScreenshot
    ) throws {
        let tiff = try XCTUnwrap(screenshot.image.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let frame = window.frame
        let scale = CGFloat(bitmap.pixelsWide) / frame.width
        for (node, rows, message) in checks {
            let colors = try coloredPixels(in: node, leftFraction: 1)
            XCTAssertFalse(colors.isEmpty, message)
            let px = Int(((node.frame.midX - frame.minX) * scale).rounded())
            for y in rows {
                let py = Int(((y - frame.minY) * scale).rounded())
                guard py >= 0, py < bitmap.pixelsHigh, px > 0, px + 1 < bitmap.pixelsWide else {
                    XCTFail("\(message): pixel outside the actual window at \(px), \(py)"); continue
                }
                let matches = ((px - 1)...(px + 1)).contains { column in
                    guard let color = bitmap.colorAt(x: column, y: py)?.usingColorSpace(.sRGB),
                          max(color.redComponent, color.greenComponent, color.blueComponent)
                          - min(color.redComponent, color.greenComponent, color.blueComponent) > 0.12
                    else { return false }
                    return colors.contains { candidate in
                        let distance = abs(candidate.hueComponent - color.hueComponent)
                        return min(distance, 1 - distance) < 0.06
                    }
                }
                XCTAssertTrue(matches, "\(message): no matching ink at \(px), \(py)")
            }
        }
    }

    func testDirtyWorktreeDiamondsAlignWithHeadsAndShowExplicitSelection() throws {
        try verifyHeaderSelection(theme: "light", mode: "tree")
    }

    func testDarkTreeHistoryAndWorktreeHeadersShowExplicitSelection() throws {
        try verifyHeaderSelection(theme: "dark", mode: "tree")
    }

    func testLightListHistoryAndWorktreeHeadersShowExplicitSelection() throws {
        try verifyHeaderSelection(theme: "light", mode: "list")
    }

    func testDarkListHistoryAndWorktreeHeadersShowExplicitSelection() throws {
        try verifyHeaderSelection(theme: "dark", mode: "list")
    }

    private func verifyHeaderSelection(theme: String, mode: String) throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let mainFile = try fixture.file("main.txt", text: "base main\n")
        _ = try fixture.file("feature.txt", text: "base feature\n")
        try fixture.initializeGit()
        let linked = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-UITest-Diamonds-" + UUID().uuidString)
        addTeardownBlock {
            _ = try? fixture.git(["worktree", "remove", "--force", linked.path])
            try? FileManager.default.removeItem(at: linked)
        }
        try fixture.git(["worktree", "add", "-q", "-b", "topic/diamond", linked.path, "HEAD"])
        let featureFile = linked.appendingPathComponent("feature.txt")
        try "feature revision\n".write(to: featureFile, atomically: true, encoding: .utf8)
        try fixture.git(["-C", linked.path, "add", "."])
        try fixture.git(["-C", linked.path, "commit", "-qm", "Feature diamond HEAD"])
        try "main revision\n".write(to: mainFile, atomically: true, encoding: .utf8)
        try fixture.git(["add", "."])
        try fixture.git(["commit", "-qm", "Main diamond HEAD"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        let feature = try fixture.git(["-C", linked.path, "rev-parse", "HEAD"])
        XCTAssertNotEqual(head, feature)
        try "dirty main\n".write(to: mainFile, atomically: true, encoding: .utf8)
        try "dirty feature\n".write(to: featureFile, atomically: true, encoding: .utf8)
        let home = try WorkspaceUITestFixture(in: self)
        _ = try home.file(".config/bailey-dev/config.toml",
                          text: "theme = \"\(theme)\"\ngit.view-mode = \"\(mode)\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, configurationHome: home.root, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        func headerColors(_ node: XCUIElement) throws -> [NSColor] {
            let screenshot = try XCTUnwrap(window.screenshot().image.tiffRepresentation)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: screenshot))
            let factor = CGFloat(bitmap.pixelsWide) / window.frame.width
            var colors: [NSColor] = []
            for inset: CGFloat in [12, 16, 20] {
                for offset: CGFloat in [-4, 0, 4] {
                    let x = Int((window.frame.width - inset) * factor)
                    let y = Int((node.frame.midY + offset - window.frame.minY) * factor)
                    colors.append(try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)))
                }
            }
            return colors
        }
        func changedPixels(_ first: [NSColor], _ second: [NSColor], threshold: CGFloat) -> Int {
            var count = 0
            for (before, after) in zip(first, second) {
                let difference = abs(before.redComponent - after.redComponent)
                    + abs(before.greenComponent - after.greenComponent)
                    + abs(before.blueComponent - after.blueComponent)
                if difference > threshold { count += 1 }
            }
            return count
        }
        for (checkout, oid, path) in [(fixture.root, head, "main.txt"), (linked, feature, "feature.txt")] {
            let node = app.buttons.matching(NSPredicate(format: "value == %@", checkout.path)).firstMatch
            let hash = String(decoding: oid, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = app.buttons.matching(NSPredicate(format: "value == %@", hash)).firstMatch
            XCTAssertTrue(node.waitForExistence(timeout: 25))
            XCTAssertTrue(parent.waitForExistence(timeout: 15))
            XCTAssertEqual(node.frame.midX, parent.frame.midX, accuracy: 1)
            let files = window.descendants(matching: .any).matching(identifier: "bailey.tree.file")
                .matching(NSPredicate(format: "label ENDSWITH %@", ", " + path))
            let count = files.count
            node.hover()
            let collapsed = try headerColors(node)
            node.click()
            let expanded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                files.count == count + 1
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [expanded], timeout: 12), .completed)
            let selected = try headerColors(node)
            XCTAssertGreaterThan(changedPixels(collapsed, selected, threshold: 0.06), 4,
                                 "Clicking a Worktree must paint the shared selection fill")
            node.click()
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in files.count == count },
                                                  object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 12), .completed)
            let stillSelected = try headerColors(node)
            XCTAssertLessThan(changedPixels(selected, stillSelected, threshold: 0.04), 3,
                              "Collapsing the same Worktree must preserve its Selection fill")
            let historical = window.descendants(matching: .any)
                .matching(identifier: "bailey.git.history.file")
                .matching(NSPredicate(format: "label ENDSWITH %@", ", " + path)).firstMatch
            parent.hover()
            let unselectedHistory = try headerColors(parent)
            parent.click()
            XCTAssertTrue(historical.waitForExistence(timeout: 12))
            let expandedHistory = try headerColors(parent)
            XCTAssertGreaterThan(changedPixels(unselectedHistory, expandedHistory, threshold: 0.06), 4,
                                 "Clicking a historical commit must paint Selection independently of disclosure")
            parent.click()
            XCTAssertTrue(historical.waitForNonExistence(timeout: 12))
            let collapsedHistory = try headerColors(parent)
            XCTAssertLessThan(changedPixels(collapsedHistory, expandedHistory, threshold: 0.035), 3,
                              "Collapsing a selected commit must not remove its Selection fill")
        }
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["-C", linked.path, "rev-parse", "HEAD"]), feature)
        XCTAssertEqual(try Data(contentsOf: mainFile), Data("dirty main\n".utf8))
        XCTAssertEqual(try Data(contentsOf: featureFile), Data("dirty feature\n".utf8))
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertTrue(try fixture.git(["-C", linked.path, "diff", "--cached", "--name-only"]).isEmpty)
    }

    func testOverflowBranchWorktreeActionRebindsAfterExternalRefresh() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        let tracked = try fixture.file("menu.txt", text: "stable menu target\n")
        try fixture.initializeGit()
        try fixture.git(["tag", "v-before-refresh"])
        let head = try fixture.git(["rev-parse", "HEAD"])
        let common = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-UITest-Menu-" + UUID().uuidString)
        let first = common.appendingPathComponent("a904/Bailey")
        let second = common.appendingPathComponent("b905/Bailey")
        addTeardownBlock {
            for checkout in [first, second] {
                _ = try? fixture.git(["worktree", "remove", "--force", checkout.path])
            }
            try? FileManager.default.removeItem(at: common)
        }
        for checkout in [first, second] {
            try FileManager.default.createDirectory(at: checkout.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        try fixture.git(["worktree", "add", "-q", "-b", "topic/menu", first.path, "HEAD"])
        try fixture.git(["worktree", "add", "-q", "--force", second.path, "topic/menu"])
        let locations = try fixture.git(["worktree", "list", "--porcelain"])
        XCTAssertEqual(String(decoding: locations, as: UTF8.self)
            .components(separatedBy: "branch refs/heads/topic/menu").count - 1, 2)
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        func openSelectedWorktreeAction() -> XCUIElement {
            let overflow = app.menuButtons.matching(NSPredicate(
                format: "title CONTAINS %@ AND title CONTAINS %@", "topic/menu", "v-before-refresh"))
                .firstMatch
            XCTAssertTrue(overflow.waitForExistence(timeout: 25))
            overflow.click()
            let branch = app.menuItems.matching(NSPredicate(format: "title == %@", "topic/menu"))
                .firstMatch
            XCTAssertTrue(branch.waitForExistence(timeout: 8))
            branch.hover()
            let worktrees = branch.descendants(matching: .menuItem).matching(NSPredicate(
                format: "title IN %@", ["Worktree", "工作树"])).firstMatch
            XCTAssertTrue(worktrees.waitForExistence(timeout: 8))
            worktrees.hover()
            let selected = worktrees.descendants(matching: .menuItem)
                .matching(NSPredicate(format: "title == %@", "a904/Bailey")).firstMatch
            XCTAssertTrue(selected.waitForExistence(timeout: 8))
            selected.hover()
            let open = selected.descendants(matching: .menuItem).matching(NSPredicate(
                format: "title IN %@", ["Open Worktree", "在 Bailey 中打开工作树"])).firstMatch
            XCTAssertTrue(open.waitForExistence(timeout: 8))
            XCTAssertGreaterThan(open.frame.width, 0)
            return open
        }
        let open = openSelectedWorktreeAction()
        XCTAssertTrue(open.isHittable, "The original Worktree action must be a real native menu target")
        let began = Date()
        try "stable menu target\n".write(to: tracked, atomically: true, encoding: .utf8)
        try fixture.git(["tag", "v-external-refresh"])
        let updated = app.menuButtons.matching(NSPredicate(
            format: "title CONTAINS %@", "v-external-refresh")).firstMatch
        let observed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            updated.exists && Date().timeIntervalSince(began) >= 10
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [observed], timeout: 20), .completed,
                       "External file and Ref events must really refresh the graph during the dwell")
        XCTAssertEqual(try fixture.git(["worktree", "list", "--porcelain"]), locations,
                       "A menu invalidated by refresh must not run its stale Worktree action")
        // The reference refresh invalidates the native nested menu. XCTest
        // can still report its old AX element as hittable after it has closed;
        // the recording shows that clicking it then hits the empty Dock pane.
        // Dismiss the old menu and resolve the checkout from the current refs.
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let actionable = openSelectedWorktreeAction()
        XCTAssertTrue(actionable.isHittable,
                      "The selected checkout must have a physically hittable current menu action")
        actionable.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        let openedProject = app.buttons.matching(identifier: "bailey.project.row")
            .matching(NSPredicate(format: "label CONTAINS %@", first.path)).firstMatch
        XCTAssertTrue(openedProject.waitForExistence(timeout: 15),
                      "Only the refreshed Worktree menu can open the selected checkout")
        let selectedProject = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            openedProject.isSelected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selectedProject], timeout: 8), .completed,
                       "The Worktree action must select the exact requested checkout")
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.click()
        let chosen = first.appendingPathComponent("menu.txt")
        let row = WorkspaceUITestSupport.fileRow(chosen, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(chosen, in: window).waitForExistence(timeout: 15))
        XCTAssertEqual(window.textViews.firstMatch.value as? String, "stable menu target\n")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try fixture.git(["rev-parse", "refs/tags/v-external-refresh"]), head)
        XCTAssertEqual(try fixture.git(["worktree", "list", "--porcelain"]), locations)
        for checkout in [fixture.root, first, second] {
            XCTAssertTrue(try fixture.git(["-C", checkout.path, "status", "--porcelain=v1"]).isEmpty)
        }
    }

    func testAllThirtyThreeRemoteReferencesRemainInTheNativeOverflowMenu() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("many-refs.txt", text: "same immutable object\n")
        try fixture.initializeGit()
        let head = try fixture.git(["rev-parse", "HEAD"])
        for index in 0..<33 {
            let remote = "remote-\(index)"
            try fixture.git(["remote", "add", remote, fixture.root.path])
            try fixture.git(["update-ref", "refs/remotes/" + remote + "/main", "HEAD"])
        }
        let references = try fixture.git(["for-each-ref", "--format=%(refname)"])
        XCTAssertEqual(references.split(separator: 0x0A).count, 34)
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let overflow = app.menuButtons.matching(NSPredicate(
            format: "title CONTAINS %@ AND title CONTAINS %@", "remote-0/main", "remote-32/main"))
            .firstMatch
        XCTAssertTrue(overflow.waitForExistence(timeout: 25))
        let window = app.windows.firstMatch
        let divider = try XCTUnwrap(window.descendants(matching: .any)
            .matching(identifier: "bailey.dock.divider").allElementsBoundByIndex
            .filter { $0.frame.height > $0.frame.width }
            .max { $0.frame.minX < $1.frame.minX })
        let origin = window.coordinate(withNormalizedOffset: .zero)
        divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(
                dx: window.frame.width - 150, dy: window.frame.height / 2)))
        XCTAssertTrue(overflow.isHittable,
                      "All 33 remote references must remain reachable in a real 150pt Git panel")
        overflow.click()
        // Limit the AX snapshot to actual remote references, not every menu
        // in the app and its nested menus.
        let visibleReferences = Set(app.menuItems.matching(NSPredicate(
            format: "title BEGINSWITH %@", "remote-"
        )).allElementsBoundByIndex.map(\.title))
        for index in 0..<33 {
            XCTAssertTrue(visibleReferences.contains("remote-\(index)/main"),
                          "Every configured remote must keep its own native menu target")
        }
        let last = app.menuItems.matching(NSPredicate(
            format: "title == %@", "remote-32/main")).firstMatch
        last.hover()
        let copy = last.descendants(matching: .menuItem).matching(NSPredicate(
            format: "title IN %@", ["Copy Remote Branch Name", "复制远端分支名称"])).firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 8))
        copy.click()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "remote-32/main")
        XCTAssertEqual(try fixture.git(["for-each-ref", "--format=%(refname)"]), references)
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), head)
        XCTAssertTrue(try fixture.git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testUnreferencedSharedWorktreeMenuOpensTheSelectedCheckoutAndActualFile() throws {
        let fixture = try WorkspaceUITestFixture(in: self)
        _ = try fixture.file("main-only.txt", text: "main checkout\n")
        try fixture.initializeGit()
        let base = try fixture.git(["rev-parse", "HEAD"])
        let common = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-UITest-Unreferenced-" + UUID().uuidString)
        let first = common.appendingPathComponent("a904/Bailey")
        let second = common.appendingPathComponent("b905/Bailey")
        addTeardownBlock {
            for linked in [first, second] {
                _ = try? fixture.git(["worktree", "remove", "--force", linked.path])
            }
            try? FileManager.default.removeItem(at: common)
        }
        for linked in [first, second] {
            try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        try fixture.git(["worktree", "add", "-q", "--detach", first.path, "HEAD"])
        let file = first.appendingPathComponent("detached-only.txt")
        try "selected detached checkout\n".write(to: file, atomically: true, encoding: .utf8)
        try fixture.git(["-C", first.path, "add", "."])
        try fixture.git(["-C", first.path, "-c", "user.name=BaileyUITest", "-c",
                         "user.email=tests@example.invalid", "commit", "-qm", "Unreferenced checkout"])
        let tip = String(decoding: try fixture.git(["-C", first.path, "rev-parse", "HEAD"]),
                         as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try fixture.git(["worktree", "add", "-q", "--detach", second.path, tip])
        XCTAssertTrue(try fixture.git(["for-each-ref", "--contains", tip]).isEmpty)
        let before = try fixture.git(["worktree", "list", "--porcelain"])
        let app = try WorkspaceUITestSupport.launch(in: self, project: fixture.root)
        app.typeKey("g", modifierFlags: [.command, .shift])
        let window = app.windows.firstMatch
        let badge = app.buttons.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "a904/Bailey", "b905/Bailey"))
            .firstMatch
        XCTAssertTrue(badge.waitForExistence(timeout: 25))
        badge.rightClick()
        let selectedPath = app.menuItems.matching(NSPredicate(format: "title == %@", "a904/Bailey"))
            .firstMatch
        XCTAssertTrue(selectedPath.waitForExistence(timeout: 8))
        selectedPath.click()
        let open = selectedPath.descendants(matching: .menuItem).matching(NSPredicate(
            format: "title IN %@", ["Open Worktree", "在 Bailey 中打开工作树"])).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertGreaterThan(open.frame.width, 0)
        open.click()
        let files = WorkspaceUITestSupport.element("bailey.dock.files", in: app)
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.click()
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 20),
                      "Open Worktree must select the requested checkout, not its same-name sibling")
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 15))
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 15))
        XCTAssertEqual(editor.value as? String, "selected detached checkout\n")
        XCTAssertEqual(try fixture.git(["rev-parse", "HEAD"]), base)
        XCTAssertEqual(try fixture.git(["worktree", "list", "--porcelain"]), before)
        for checkout in [fixture.root, first, second] {
            XCTAssertTrue(try fixture.git(["-C", checkout.path, "status", "--porcelain=v1"]).isEmpty)
        }
    }
}

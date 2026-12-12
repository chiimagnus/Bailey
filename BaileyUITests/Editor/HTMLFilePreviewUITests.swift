import AppKit
import XCTest

@MainActor
final class HTMLFilePreviewUITests: XCTestCase {
    func testHTMLShortcutRunsProjectPageInItsFileTab() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            <!doctype html><link rel="stylesheet" href="/assets/preview.css?v=2">
            <h1 id="title">Script not yet run</h1><p class="sentinel">Missing project stylesheet</p>
            <script src="relative.js"></script><script src="/assets/root.js?v=2"></script>
            """
        let file = try fixture.file("项目预览.HTM", text: source)
        _ = try fixture.file("relative.js", text: "document.getElementById('title').textContent = 'Relative JS';")
        _ = try fixture.file("assets/root.js", text: "document.getElementById('title').textContent += ' and project-root JS';")
        _ = try fixture.file("assets/preview.css", text: ".sentinel { display: none; }")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), window.debugDescription)
        editor.click()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.exists)
        let page = window.webViews.firstMatch
        XCTAssertFalse(page.exists)
        app.typeKey("v", modifierFlags: [.command, .shift])
        let heading = page.staticTexts["Relative JS and project-root JS"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        XCTAssertTrue(page.staticTexts["Missing project stylesheet"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(tab.exists)
        XCTAssertEqual(window.buttons.matching(identifier: "bailey.tab.file").count, 1)
        heading.click()
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(page.waitForNonExistence(timeout: 10))
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }

    func testLinkHoverShowsRealTargetsWithoutNavigationOrViewportChanges() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("hover.html", text: """
            <!doctype html><style>body {margin: 16px} a,p {display:block;margin:20px 0}</style>
            <a href="/guide%20page.md#part">Local destination</a>
            <a href="https://example.invalid/a?q=one#two">Web destination</a>
            <a href="#here">Internal destination</a>
            <p id="here">Ordinary paragraph</p>
            """)
        let destination = try fixture.file("guide page.md", text: "# Part")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let page = window.webViews.firstMatch
        let local = page.links["Local destination"]
        XCTAssertTrue(local.waitForExistence(timeout: 15))
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        let initialFrame = page.frame
        func hover(_ link: XCUIElement, target: String) {
            link.hover()
            let update = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                status.exists && (status.value as? String ?? status.label) == target
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [update], timeout: 5), .completed, window.debugDescription)
            XCTAssertEqual(page.frame, initialFrame)
            XCTAssertFalse(WorkspaceUITestSupport.fileTab(destination, in: window).exists)
        }
        hover(local, target: destination.path + "#part")
        hover(page.links["Web destination"], target: "https://example.invalid/a?q=one#two")
        hover(page.links["Internal destination"], target: "#here")
        page.staticTexts["Ordinary paragraph"].hover()
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        hover(local, target: destination.path + "#part")
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
    }

    func testLinkHoverAtBottomCornersWithLargeInterfaceFontAndLongURL() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let address = "https://example.invalid/" + String(repeating: "long-segment/", count: 256) + "?q=one#end"
        let file = try fixture.file("corners.html", text: """
            <!doctype html><style>body {height:1600px;margin:16px} a {display:inline-block}
            .bottom {position:fixed;bottom:8px} #left {left:8px} #right {right:8px}</style>
            <p>Ordinary content</p><a href="javascript:void(0)">No destination</a>
            <a class="bottom" id="left" href="\(address)">Left link</a>
            <a class="bottom" id="right" href="https://example.invalid/right">Right link</a>
            """)
        _ = try fixture.file(".config/bailey-dev/config.toml", text: "panel.font-size = 32\ntheme = \"dark\"\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let page = window.webViews.firstMatch
        let left = page.links["Left link"]
        let right = page.links["Right link"]
        XCTAssertTrue(left.waitForExistence(timeout: 15))
        XCTAssertTrue(right.waitForExistence(timeout: 5))
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        let scrollViewport = window.scrollViews.containing(.webView, identifier: nil).firstMatch
        XCTAssertTrue(scrollViewport.exists)
        let viewport = scrollViewport.frame
        XCTAssertLessThan(viewport.height, page.frame.height, "The fixture must extend beyond the visible viewport")
        func check(_ link: XCUIElement, destination: String, trailing: Bool) {
            link.hover()
            let update = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                status.exists && (status.value as? String ?? status.label) == destination
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [update], timeout: 5), .completed)
            let frame = status.frame
            XCTAssertTrue(viewport.insetBy(dx: -2, dy: -2).contains(frame), "The actual badge must stay inside the viewport")
            XCTAssertGreaterThan(frame.height, 16, "Interface font scaling applies to the badge")
            if trailing { XCTAssertGreaterThan(frame.minX, link.frame.midX) }
            else { XCTAssertLessThan(frame.maxX, link.frame.midX) }
            XCTAssertEqual(scrollViewport.frame, viewport)
        }
        check(left, destination: address, trailing: true)
        check(right, destination: "https://example.invalid/right", trailing: false)
        page.scroll(byDeltaX: 0, deltaY: -300)
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        // The fixed link is still present after scrolling. Its same target must
        // be shown again on a new physical hover, rather than a stale JS cache.
        check(right, destination: "https://example.invalid/right", trailing: false)
        page.scroll(byDeltaX: 0, deltaY: 1000)
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        let blocked = page.links["No destination"]
        XCTAssertTrue(blocked.waitForExistence(timeout: 5))
        blocked.hover()
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertEqual(scrollViewport.frame, viewport)
    }

    func testBackgroundTabMenuAndSystemShortcutKeepTheirOwnWindowTargets() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let backgroundSource = "<!doctype html><h1>Background HTML</h1>"
        let foregroundSource = "<!doctype html><h1>Foreground HTML</h1>"
        let otherSource = "<!doctype html><h1>Other window HTML</h1>"
        let backgroundFile = try fixture.file("one/shared.html", text: backgroundSource)
        let foregroundFile = try fixture.file("one/visible.html", text: foregroundSource)
        let otherFile = try fixture.file("two/shared.html", text: otherSource)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: backgroundFile.deletingLastPathComponent()
        )
        let firstID = app.windows.firstMatch.identifier
        let first = app.windows.matching(identifier: firstID).firstMatch
        func open(_ file: URL, in window: XCUIElement) {
            let row = WorkspaceUITestSupport.fileRow(file, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 15))
            row.doubleClick()
        }
        func heading(_ title: String, in window: XCUIElement) -> XCUIElement {
            window.webViews.firstMatch.staticTexts.matching(identifier: title).firstMatch
        }

        open(backgroundFile, in: first)
        let background = WorkspaceUITestSupport.fileTab(backgroundFile, in: first)
        XCTAssertTrue(background.waitForExistence(timeout: 10))
        open(foregroundFile, in: first)
        XCTAssertTrue(first.textViews.firstMatch.waitForExistence(timeout: 10))
        app.typeKey("v", modifierFlags: [.command, .shift])
        let foregroundHeading = heading("Foreground HTML", in: first)
        XCTAssertTrue(foregroundHeading.waitForExistence(timeout: 10))
        XCTAssertFalse(background.isSelected)

        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let showPreview = WorkspaceUITestSupport.menuItem("Show Preview", in: menu)
        let showSource = WorkspaceUITestSupport.menuItem("Show Source", in: menu)
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: menu)
        background.rightClick()
        XCTAssertTrue(showPreview.waitForExistence(timeout: 5))
        XCTAssertFalse(showPreview.isEnabled)
        XCTAssertFalse(showSource.exists, "The context menu offers only the other presentation")
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(split.exists)
            XCTAssertFalse(split.isEnabled)
        }
        XCTAssertTrue(WorkspaceUITestSupport.menuItem("Open HTML in Browser", in: menu).isEnabled,
                      "Other HTML commands may still act on the unfocused right-click target")
        app.typeKey("v", modifierFlags: [.command, .shift])
        if menu.exists { app.typeKey(.escape, modifierFlags: []) }
        XCTAssertTrue(foregroundHeading.exists)
        XCTAssertFalse(background.isSelected)
        background.click()
        let editorInFirst = first.textViews.firstMatch
        XCTAssertTrue(editorInFirst.waitForExistence(timeout: 10))
        XCTAssertEqual(editorInFirst.value as? String, backgroundSource)
        background.rightClick()
        XCTAssertTrue(showPreview.waitForExistence(timeout: 5))
        XCTAssertTrue(showPreview.isEnabled)
        let attachment = XCTAttachment(screenshot: menu.screenshot())
        attachment.name = "HTML 源码标签：显示预览及原生快捷键"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        let backgroundHeading = heading("Background HTML", in: first)
        XCTAssertTrue(backgroundHeading.waitForExistence(timeout: 10))

        background.rightClick()
        XCTAssertTrue(showSource.waitForExistence(timeout: 5))
        XCTAssertFalse(showPreview.exists)
        showSource.click()
        XCTAssertTrue(backgroundHeading.waitForNonExistence(timeout: 10))
        XCTAssertEqual(first.textViews.firstMatch.value as? String, backgroundSource)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(backgroundHeading.waitForExistence(timeout: 10),
                      "The regular File shortcut resumes when the context menu closes")

        app.typeKey("n", modifierFlags: [.command, .shift])
        let second = app.windows.matching(NSPredicate(format: "identifier != %@", firstID)).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        try WorkspaceUITestSupport.addFolder(otherFile.deletingLastPathComponent(), to: app, in: second)
        second.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch.click()
        open(otherFile, in: second)
        let editor = second.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, otherSource)
        app.typeKey("v", modifierFlags: [.command, .shift])
        let otherHeading = heading("Other window HTML", in: second)
        XCTAssertTrue(otherHeading.waitForExistence(timeout: 10))
        XCTAssertTrue(backgroundHeading.exists)
        otherHeading.click()
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(second.webViews.firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, otherSource)

        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(otherHeading.waitForExistence(timeout: 10))
        otherHeading.click()
        let otherTab = WorkspaceUITestSupport.fileTab(otherFile, in: second)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(otherTab.waitForNonExistence(timeout: 10))
        XCTAssertTrue(second.webViews.firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertTrue(backgroundHeading.exists, "Closing the loaded page must not disturb the first window")
        XCTAssertEqual(try Data(contentsOf: backgroundFile), Data(backgroundSource.utf8))
        XCTAssertEqual(try Data(contentsOf: foregroundFile), Data(foregroundSource.utf8))
        XCTAssertEqual(try Data(contentsOf: otherFile), Data(otherSource.utf8))
    }

    func testHTMLUsesSystemMenuAndSharedDockWithoutSaving() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = """
            <!doctype html>
            <style>body { background: #dbe8fa; } h1 { color: #143558; }</style>
            <h1>WebKit layout acceptance</h1>
            <script>document.querySelector('h1').dataset.executed = 'yes';</script>
            """
        let file = try fixture.file("布局.HTM", text: source)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", project: fixture.root
        )
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        let webView = window.webViews.firstMatch
        XCTAssertFalse(webView.exists)
        editor.click()
        let initialFieldCount = window.textFields.count + window.searchFields.count
        app.typeKey("f", modifierFlags: .command)
        let nativeFind = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.textFields.count + window.searchFields.count > initialFieldCount
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [nativeFind], timeout: 5), .completed)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(webView.waitForExistence(timeout: 10), window.debugDescription)
        let heading = webView.staticTexts.matching(identifier: "WebKit layout acceptance").firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 10), webView.debugDescription)
        XCTAssertFalse(editor.exists)

        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        tab.rightClick()
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: app)
        XCUIElement.perform(withKeyModifiers: .option) {
            XCTAssertTrue(split.waitForExistence(timeout: 5))
            XCTAssertTrue(split.isEnabled)
        }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(split.waitForNonExistence(timeout: 5))
        heading.click()
        app.typeKey("v", modifierFlags: [.command, .shift, .option])
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        heading.click()
        let clipboard = NSPasteboard.general
        let initialClipboardVersion = clipboard.changeCount
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("c", modifierFlags: .command)
        let copied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            clipboard.changeCount != initialClipboardVersion
                && clipboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    == "WebKit layout acceptance"
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [copied], timeout: 5), .completed)
        app.typeKey("v", modifierFlags: [.command, .shift])
        XCTAssertTrue(webView.waitForNonExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, source)
        XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8))
    }
}

import AppKit
import XCTest

@MainActor
final class HTMLExplicitBrowserUITests: XCTestCase {
    func testBrowserLinkHoverUsesTheRealPageDestinationAndClearsOnTabSwitch() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let file = try fixture.file("BrowserHover.html", text: """
            <!doctype html><style>body {margin: 16px} a,p {display:block;margin:20px 0}</style>
            <a href="https://example.invalid/a?q=one#two">First link</a>
            <a href="guide%20page.html#part">Second link</a>
            <p>Ordinary paragraph</p>
            <iframe srcdoc='<a href="https://example.invalid/frame">Frame link</a>'></iframe>
            """)
        let target = try fixture.file("guide page.html", text: "<p id='part'>Guide</p>")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let run = WorkspaceUITestSupport.menuItem("Open HTML in Browser", in: menu)
        XCTAssertTrue(run.waitForExistence(timeout: 5))
        run.click()
        let page = window.webViews.firstMatch
        let first = page.links["First link"]
        XCTAssertTrue(first.waitForExistence(timeout: 15))
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        func hover(_ link: XCUIElement, _ expected: String) {
            XCTAssertTrue(link.waitForExistence(timeout: 5))
            link.hover()
            let update = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                status.exists && (status.value as? String ?? status.label) == expected
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [update], timeout: 5), .completed, window.debugDescription)
        }
        let viewport = page.frame
        hover(first, "https://example.invalid/a?q=one#two")
        hover(page.links["Second link"], target.path + "#part")
        hover(page.descendants(matching: .link).matching(identifier: "Frame link").firstMatch, "https://example.invalid/frame")
        XCTAssertEqual(page.frame, viewport)
        page.staticTexts["Ordinary paragraph"].hover()
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        hover(first, "https://example.invalid/a?q=one#two")
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).click()
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        XCTAssertTrue(window.textViews.firstMatch.waitForExistence(timeout: 5))
    }

    func testOpenSavedThenSaveAndOpenUsesOnlyTheExplicitlyChosenDiskVersion() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let saved = #"<!doctype html><h1>Saved revision</h1><script src="assets/run.js"></script>"#
        let draft = saved.replacingOccurrences(of: "Saved revision", with: "Draft revision")
        let file = try fixture.file("Run.html", text: saved)
        let script = "document.querySelector('h1').textContent += ' executed';"
        let scriptFile = try fixture.file("assets/run.js", text: script)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(file, in: window)
        let editor = window.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        tab.rightClick()
        let menu = app.menus.containing(.menuItem, identifier: "Reveal in File Manager").firstMatch
        let split = WorkspaceUITestSupport.menuItem("Show Side by Side", in: menu)
        XCTAssertTrue(split.waitForExistence(timeout: 5))
        XCUIElement.perform(withKeyModifiers: .option) { split.click() }
        func heading(_ text: String) -> XCUIElement {
            window.webViews.firstMatch.staticTexts.matching(identifier: text).firstMatch
        }
        XCTAssertTrue(heading("Saved revision executed").waitForExistence(timeout: 10))

        editor.click()
        editor.typeKey("a", modifierFlags: .command)
        NSPasteboard.general.clearContents()
        XCTAssertTrue(NSPasteboard.general.setString(draft, forType: .string))
        editor.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(editor.value as? String, draft)
        XCTAssertTrue(heading("Draft revision executed").waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), Data(saved.utf8),
                       "Refreshing the preview while editing must not publish the draft")

        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).rightClick()
        let runSaved = WorkspaceUITestSupport.menuItem("Open Saved HTML in Browser", in: menu)
        XCTAssertTrue(runSaved.waitForExistence(timeout: 5))
        runSaved.click()
        XCTAssertTrue(heading("Saved revision executed").waitForExistence(timeout: 20),
                      "The normal Browser must load the actual saved file and its relative script")
        XCTAssertFalse(heading("Draft revision executed").exists)
        XCTAssertEqual(try Data(contentsOf: file), Data(saved.utf8))

        tab.click()
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, draft)
        XCTAssertTrue(heading("Draft revision executed").waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: file), Data(saved.utf8))
        tab.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).rightClick()
        let saveAndRun = WorkspaceUITestSupport.menuItem("Save and Open HTML in Browser", in: menu)
        XCTAssertTrue(saveAndRun.waitForExistence(timeout: 5))
        saveAndRun.click()
        XCTAssertTrue(heading("Draft revision executed").waitForExistence(timeout: 20))
        XCTAssertEqual(try Data(contentsOf: file), Data(draft.utf8))
        XCTAssertEqual(try Data(contentsOf: scriptFile), Data(script.utf8))
    }
}

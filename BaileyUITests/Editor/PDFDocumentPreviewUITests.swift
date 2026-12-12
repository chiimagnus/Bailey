import AppKit
import CoreGraphics
import Foundation
import XCTest

@MainActor final class PDFDocumentPreviewUITests: XCTestCase {
    private func copy(_ name: String, into fixture: WorkspaceUITestFixture) throws -> URL {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/" + name)
        let destination = fixture.root.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    private func open(_ file: URL, in window: XCUIElement) {
        let row = WorkspaceUITestSupport.fileRow(file, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(file, in: window).waitForExistence(timeout: 12))
    }

    private func deliver(_ fileOrFolder: URL) throws {
        let bundle = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "chiimagnus.bailey.dev").compactMap(\.bundleURL).first)
        XCTAssertTrue(bundle.path.contains("DerivedData-Dev/Build/Products/Debug/"))
        let opened = expectation(description: "Native open event for the test-owned Bailey Dev")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([fileOrFolder], withApplicationAt: bundle, configuration: configuration) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 15), .completed)
    }

    private func waitValue(_ expected: String, in element: XCUIElement,
                           file: StaticString = #filePath, line: UInt = #line) {
        let match = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            element.exists && (element.value as? String ?? element.label) == expected
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 10), .completed, file: file, line: line)
    }

    func testPDFReadPagesSearchZoomAndLockedFallback() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let pdf = try copy("document.pdf", into: fixture)
        let locked = try copy("locked.pdf", into: fixture)
        let original = try Data(contentsOf: pdf)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        try deliver(pdf)
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(pdf, in: window).waitForExistence(timeout: 12))

        let page = window.staticTexts["bailey.pdf.page"]
        waitValue("1 / 3", in: page)
        let realText = window.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "PAGE-1-SEARCH-NEEDLE", "PAGE-1-SEARCH-NEEDLE")).firstMatch
        XCTAssertTrue(realText.waitForExistence(timeout: 10))
        let shot = XCTAttachment(screenshot: window.screenshot())
        shot.name = "Actual PDF page in Bailey"
        shot.lifetime = .keepAlways
        add(shot)
        window.buttons["bailey.pdf.nextPage"].click()
        waitValue("2 / 3", in: page)
        window.buttons["bailey.pdf.previousPage"].click()
        waitValue("1 / 3", in: page)
        window.buttons["bailey.pdf.zoomIn"].click()
        window.buttons["bailey.pdf.fitWidth"].click()
        let form = window.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ OR value == %@", "FORM-ORIGINAL", "FORM-ORIGINAL")).firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 10))
        clickCenter(of: form, in: window)
        app.typeKey(XCUIKeyboardKey.tab.rawValue, modifierFlags: [])
        app.typeKey("X", modifierFlags: [])
        XCTAssertTrue(form.exists, "Pointing and keyboard input must not edit the visible field")
        clickCenter(of: realText, in: window)

        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        XCTAssertTrue(edit.menuItems["Find…"].isEnabled)
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 8))
        try WorkspaceUITestSupport.selectASCIIInputSource()
        query.typeText("SEARCH-NEEDLE")
        let count = window.staticTexts["bailey.find.count"]
        waitValue("0/3", in: count)
        query.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: .shift)
        waitValue("3/3", in: count)
        query.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
        waitValue("1/3", in: count)

        open(locked, in: window)
        XCTAssertTrue(window.staticTexts["This PDF is password protected."].waitForExistence(timeout: 10))
        XCTAssertTrue(window.buttons["Open in Another Application"].exists)
        XCTAssertFalse(page.exists)
        XCTAssertFalse(query.exists)
        XCTAssertEqual(try Data(contentsOf: pdf), original)
    }

    func testPDFStateAndFindFollowTheActivePaneAndWindow() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let short = try copy("document.pdf", into: fixture)
        let long = try copy("PDF/race.pdf", into: fixture)
        let otherRoot = try fixture.file("Independent/.keep", text: "").deletingLastPathComponent()
        let independent = otherRoot.appendingPathComponent("independent.pdf")
        try FileManager.default.copyItem(at: short, to: independent)
        let originals = try [short, long, independent].map { try Data(contentsOf: $0) }
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let firstID = app.windows.firstMatch.identifier
        let window = app.windows.matching(identifier: firstID).firstMatch
        let shortTab = WorkspaceUITestSupport.fileTab(short, in: window)
        let longTab = WorkspaceUITestSupport.fileTab(long, in: window)
        let pages = window.staticTexts.matching(identifier: "bailey.pdf.page")
        func page(_ expected: String, in window: XCUIElement) -> XCUIElement {
            window.staticTexts.matching(identifier: "bailey.pdf.page")
                .matching(NSPredicate(format: "value == %@ OR label == %@", expected, expected)).firstMatch
        }
        func find(_ text: String, count: String, in window: XCUIElement) throws {
            app.typeKey("f", modifierFlags: .command)
            let query = window.textFields["bailey.find.query"]
            XCTAssertTrue(query.waitForExistence(timeout: 8))
            try WorkspaceUITestSupport.selectASCIIInputSource()
            query.typeText(text)
            waitValue(count, in: window.staticTexts["bailey.find.count"])
        }

        open(short, in: window)
        XCTAssertTrue(page("1 / 3", in: window).waitForExistence(timeout: 10))
        window.buttons["bailey.pdf.nextPage"].click()
        XCTAssertTrue(page("2 / 3", in: window).waitForExistence(timeout: 10))
        open(long, in: window)
        XCTAssertTrue(page("1 / 180", in: window).waitForExistence(timeout: 10))
        shortTab.click()
        XCTAssertTrue(page("2 / 3", in: window).waitForExistence(timeout: 10))
        XCTAssertEqual(pages.count, 1)

        let dividers = window.otherElements.matching(identifier: "bailey.dock.divider")
        let originalDividerCount = dividers.count
        longTab.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .click(forDuration: 0.25, thenDragTo:
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.91)))
        let split = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            dividers.count == originalDividerCount + 1 && pages.count == 2
                && abs(shortTab.frame.midY - longTab.frame.midY) > 100
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [split], timeout: 12), .completed)
        XCTAssertTrue(page("2 / 3", in: window).exists)
        XCTAssertTrue(page("1 / 180", in: window).exists)
        shortTab.click()
        try find("SEARCH-NEEDLE", count: "0/3", in: window)
        let longPageText = window.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "001-PAGE-ALPHA-NEEDLE", "001-PAGE-ALPHA-NEEDLE")).firstMatch
        XCTAssertTrue(longPageText.waitForExistence(timeout: 10))
        clickCenter(of: longPageText, in: window)
        XCTAssertTrue(window.textFields["bailey.find.query"].waitForNonExistence(timeout: 5))
        try find("BETA-NEEDLE", count: "0/180", in: window)

        app.typeKey("n", modifierFlags: [.command, .shift])
        let other = app.windows.matching(NSPredicate(format: "identifier != %@", firstID)).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 15))
        try deliver(otherRoot)
        other.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch.click()
        open(independent, in: other)
        XCTAssertTrue(page("1 / 3", in: other).waitForExistence(timeout: 10))
        try find("SEARCH-NEEDLE", count: "0/3", in: other)
        XCTAssertFalse(window.textFields["bailey.find.query"].exists)
        other.buttons["_XCUI:CloseWindow"].click()
        XCTAssertTrue(other.waitForNonExistence(timeout: 10))
        XCTAssertTrue(page("2 / 3", in: window).exists)
        XCTAssertTrue(page("1 / 180", in: window).exists)
        XCTAssertEqual(try [short, long, independent].map { try Data(contentsOf: $0) }, originals)
    }

    func testNativePDFLinkActivatesOnlyAfterAClick() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let url = try copy("PDF/link-controls.pdf", into: fixture)
        _ = try fixture.file(".config/bailey-dev/config.toml",
                             text: "browser.open-web-links-in-default-browser = false\n")
        let original = try Data(contentsOf: url)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", configurationHome: fixture.root,
                                                    project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        open(url, in: window)
        let page = window.staticTexts["bailey.pdf.page"]
        waitValue("1 / 3", in: page)
        let address = window.textFields["Search or enter website name"]
        XCTAssertFalse(address.exists, "Mounting a PDF must not activate its link")
        XCTAssertTrue(window.links.firstMatch.waitForExistence(timeout: 10))
        let links = window.links.allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(links.count, 2, "The fixture has a web link above an unlabeled local destination")
        let status = window.staticTexts.matching(identifier: "bailey.linkHoverStatus").firstMatch
        XCTAssertFalse(status.exists)
        let localLink = try XCTUnwrap(links.last)
        localLink.hover()
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertEqual(status.value as? String ?? status.label, "Page 2")
        XCTAssertEqual(page.value as? String ?? page.label, "1 / 3")
        XCTAssertFalse(address.exists)
        clickCenter(of: localLink, in: window)
        waitValue("2 / 3", in: page)
        window.buttons["bailey.pdf.previousPage"].click()
        waitValue("1 / 3", in: page)
        let web = try XCTUnwrap(window.links.allElementsBoundByIndex.min { $0.frame.minY < $1.frame.minY })
        web.hover()
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        XCTAssertTrue((status.value as? String ?? status.label).hasPrefix("http://"))
        XCTAssertFalse(address.exists)
        clickCenter(of: web, in: window)
        XCTAssertTrue(address.waitForExistence(timeout: 12))
        XCTAssertTrue(window.buttons["Try Again"].waitForExistence(timeout: 12),
                      "The loopback navigation must reach Bailey's embedded browser")
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    private func clickCenter(of element: XCUIElement, in window: XCUIElement) {
        let frame = element.frame
        let origin = window.frame.origin
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.midX - origin.x, dy: frame.midY - origin.y)).click()
    }
}

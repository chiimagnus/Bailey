import AppKit
import Foundation
import XCTest

@MainActor
final class OfficeDocumentPreviewUITests: XCTestCase {
    func testFirstPresentationContentClickReceivesNativePageKeys() throws {
        try verifyFirstPresentationContentClick(scrollBars: "Always")
    }

    func testPresentationKeysWithAutomaticSystemScrollBars() throws {
        try verifyFirstPresentationContentClick(scrollBars: "Automatic")
    }

    func testPresentationKeysWithScrollingOnlySystemScrollBars() throws {
        try verifyFirstPresentationContentClick(scrollBars: "WhenScrolling")
    }

    private func verifyFirstPresentationContentClick(scrollBars: String) throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/deck.pptx")
        let deck = fixture.root.appendingPathComponent("deck.pptx")
        try FileManager.default.copyItem(at: source, to: deck)
        _ = try fixture.file("other.txt", text: "An unrelated file tree item")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true, showScrollBars: scrollBars)
        let window = app.windows.firstMatch
        window.buttons["bailey.dock.files"].click()
        let row = WorkspaceUITestSupport.fileRow(deck, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(deck, in: window).waitForExistence(timeout: 15))
        XCTAssertTrue(window.staticTexts["Page 1"].waitForExistence(timeout: 15))
        let preview = window.otherElements["PDF Preview"]
        XCTAssertTrue(preview.exists)
        app.activate()
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        app.typeKey(XCUIKeyboardKey.pageDown, modifierFlags: [])
        let moved = window.staticTexts["Page 2"].waitForExistence(timeout: 8)
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = "Native presentation after first content click and Page Down"
        capture.lifetime = .keepAlways
        add(capture)
        let hierarchy = XCTAttachment(string: window.debugDescription)
        hierarchy.name = "Native presentation focus hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
        XCTAssertTrue(moved, "The first content click must hand page navigation to the native preview, not the file tree")
        let second = window.staticTexts["Page 2"]
        let secondY = second.frame.minY
        app.typeKey(XCUIKeyboardKey.downArrow, modifierFlags: [])
        let down = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.staticTexts["Page 3"].exists || (second.exists && second.frame.minY < secondY - 1)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [down], timeout: 4), .completed)
        app.typeKey(XCUIKeyboardKey.upArrow, modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.pageUp, modifierFlags: [])
        XCTAssertTrue(window.staticTexts["Page 1"].waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.pageUp, modifierFlags: [])
        XCTAssertTrue(window.staticTexts["Page 1"].exists)
        XCTAssertTrue(row.isSelected, "Native page keys must not change the file tree selection")
        XCTAssertEqual(try Data(contentsOf: deck), try Data(contentsOf: source))
    }

    func testFirstPresentationScrollbarDragReachesBothEndsAndSurvivesRemountAndResize() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/deck.pptx")
        let deck = fixture.root.appendingPathComponent("deck.pptx")
        try FileManager.default.copyItem(at: source, to: deck)
        let other = try fixture.file("other.txt", text: "Another document")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true, showScrollBars: "Always")
        let window = app.windows.firstMatch
        app.activate()
        XCTAssertEqual(app.state, .runningForeground)
        window.buttons["bailey.dock.files"].click()
        let row = WorkspaceUITestSupport.fileRow(deck, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        XCTAssertTrue(window.staticTexts["Page 1"].waitForExistence(timeout: 15))
        let preview = window.otherElements["PDF Preview"]
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            let frame = preview.frame
            let origin = window.frame.origin
            return window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.minX + frame.width * x - origin.x,
                                     dy: frame.minY + frame.height * y - origin.y))
        }
        app.activate()
        point(0.985, 0.08).click(forDuration: 0.25, thenDragTo: point(0.985, 0.93))
        XCTAssertTrue(window.staticTexts["Page 3"].waitForExistence(timeout: 10), "The first thumb drag must reach the actual last slide")
        WorkspaceUITestSupport.fileRow(other, in: window).doubleClick()
        let tab = WorkspaceUITestSupport.fileTab(deck, in: window)
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.click()
        XCTAssertTrue(window.staticTexts["Page 3"].waitForExistence(timeout: 10), "Remounting a retained preview must not reset its page")
        let originalWidth = preview.frame.width
        app.activate()
        XCTAssertEqual(app.state, .runningForeground)
        window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -1, dy: -1))
            .click(forDuration: 0.25, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.88)))
        let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            window.exists && preview.exists && preview.frame.width < originalWidth - 20
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 8), .completed)
        XCTAssertTrue(window.staticTexts["Page 3"].exists)
        point(0.985, 0.90).click(forDuration: 0.25, thenDragTo: point(0.985, 0.05))
        XCTAssertTrue(window.staticTexts["Page 1"].waitForExistence(timeout: 10))
        let capture = XCTAttachment(screenshot: window.screenshot())
        capture.name = "System presentation scrollbar after resize and return to first slide"
        capture.lifetime = .keepAlways
        add(capture)
        point(0.5, 0.5).scroll(byDeltaX: 0, deltaY: -3000)
        XCTAssertTrue(window.staticTexts["Page 3"].waitForExistence(timeout: 8))
        app.typeKey(XCUIKeyboardKey.pageDown, modifierFlags: [])
        XCTAssertTrue(window.staticTexts["Page 3"].exists)
        XCTAssertEqual(try Data(contentsOf: deck), try Data(contentsOf: source))
    }

    func testFirstNativeWordAndPDFClicksPreserveTheirOwnKeysAndContextMenus() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents")
        func copy(_ name: String) throws -> URL {
            let url = fixture.root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: sources.appendingPathComponent(name), to: url)
            return url
        }
        let word = try copy("document.docx")
        let pdf = try copy("document.pdf")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        window.buttons["bailey.dock.files"].click()
        func open(_ url: URL) {
            let row = WorkspaceUITestSupport.fileRow(url, in: window)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            XCTAssertTrue(WorkspaceUITestSupport.fileTab(url, in: window).waitForExistence(timeout: 12))
        }
        func point(_ element: XCUIElement) -> XCUICoordinate {
            let frame = element.frame
            let origin = window.frame.origin
            return window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX - origin.x, dy: frame.midY - origin.y))
        }
        open(word)
        let reader = window.descendants(matching: .any).matching(identifier: "bailey.word.preview").firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 15))
        let last = reader.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                                          "PAGE-3-END", "PAGE-3-END")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 15))
        let oldY = last.frame.minY
        point(reader).click()
        app.typeKey(XCUIKeyboardKey.pageDown, modifierFlags: [])
        let wordMoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            last.frame.minY < oldY - 20
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [wordMoved], timeout: 8), .completed)

        open(pdf)
        let text = window.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "PAGE-1-SEARCH-NEEDLE", "PAGE-1-SEARCH-NEEDLE")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 15))
        window.buttons["bailey.dock.files"].click()
        func findIsEnabled() -> Bool {
            let edit = app.menuBars.menuBarItems["Edit"]
            edit.click()
            let enabled = edit.menuItems["Find…"].isEnabled
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            return enabled
        }
        XCTAssertFalse(findIsEnabled())
        XCUIElement.perform(withKeyModifiers: .control) { point(text).click() }
        let context = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.menus.allElementsBoundByIndex.contains { $0.frame.width > 0 && $0.frame.height > 0 }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [context], timeout: 4), .completed)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertFalse(findIsEnabled(), "Control-click must not activate a background document group")
        let before = text.frame.minY
        point(text).click()
        XCTAssertTrue(findIsEnabled(), "One ordinary content click activates the PDF's existing command target")
        app.typeKey(XCUIKeyboardKey.pageDown, modifierFlags: [])
        let pdfMoved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !text.exists || text.frame.minY < before - 20
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [pdfMoved], timeout: 8), .completed)
        for file in [word, pdf] {
            XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: sources.appendingPathComponent(file.lastPathComponent)))
        }
    }

    func testPPTXWorkbookAndWordUseTheirOwnPresentationRoutes() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents")
        func copy(_ name: String) throws -> URL {
            let url = fixture.root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: sources.appendingPathComponent(name), to: url)
            return url
        }
        let deck = try copy("deck.pptx")
        let workbook = try copy("workbook.xlsx")
        let word = try copy("document.docx")
        let csv = try fixture.file("comparison.csv", text: "Text,Value,C\nFIRST-SHEET,17,\nSECOND,24,\n")
        let broken = try fixture.file("not-a-workbook.xlsx", text: "This is not an Excel document\n")
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch

        let deckRow = WorkspaceUITestSupport.fileRow(deck, in: window)
        XCTAssertTrue(deckRow.waitForExistence(timeout: 12))
        deckRow.doubleClick()
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(deck, in: window).waitForExistence(timeout: 15))
        let firstSlide = window.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "SLIDE-1-END")).firstMatch
        XCTAssertTrue(firstSlide.waitForExistence(timeout: 15), "Quick Look must expose actual slide content")
        let slide = XCTAttachment(screenshot: window.screenshot())
        slide.name = "PPTX actual content in Bailey Dev"
        slide.lifetime = .keepAlways
        add(slide)

        let workbookRow = WorkspaceUITestSupport.fileRow(workbook, in: window)
        XCTAssertTrue(workbookRow.waitForExistence(timeout: 12))
        workbookRow.doubleClick()
        let workbookGrid = window.descendants(matching: .any).matching(identifier: "bailey.xlsx.grid").firstMatch
        let firstSheet = workbookGrid.descendants(matching: .any).matching(identifier: "bailey.xlsx.cell.2.1").firstMatch
        XCTAssertTrue(firstSheet.waitForExistence(timeout: 15), "The view must display a real workbook cell without a mode switch")
        XCTAssertEqual(firstSheet.value as? String, "FIRST-SHEET")
        let a1 = workbookGrid.descendants(matching: .any).matching(identifier: "bailey.xlsx.cell.1.1").firstMatch
        XCTAssertLessThan(a1.frame.midY, firstSheet.frame.midY, "Accessibility cell positions follow the top-down rows")
        XCTAssertFalse(window.staticTexts["Show Workbook Layout"].exists)
        let sheet = XCTAttachment(screenshot: window.screenshot())
        sheet.name = "XLSX actual content in Bailey Dev"
        sheet.lifetime = .keepAlways
        add(sheet)

        let csvRow = WorkspaceUITestSupport.fileRow(csv, in: window)
        XCTAssertTrue(csvRow.waitForExistence(timeout: 12))
        csvRow.doubleClick()
        XCTAssertTrue(window.descendants(matching: .any).matching(identifier: "bailey.csv.table").firstMatch
            .staticTexts["FIRST-SHEET"].waitForExistence(timeout: 10))
        let csvAppearance = XCTAttachment(screenshot: window.screenshot())
        csvAppearance.name = "CSV comparison in the same Bailey Dev window"
        csvAppearance.lifetime = .keepAlways
        add(csvAppearance)

        let brokenRow = WorkspaceUITestSupport.fileRow(broken, in: window)
        XCTAssertTrue(brokenRow.waitForExistence(timeout: 12))
        brokenRow.doubleClick()
        XCTAssertTrue(window.buttons["Open in Another Application"].waitForExistence(timeout: 12))
        XCTAssertTrue(window.staticTexts["Could not read file"].exists)
        XCTAssertFalse(workbookGrid.exists)

        let wordRow = WorkspaceUITestSupport.fileRow(word, in: window)
        XCTAssertTrue(wordRow.waitForExistence(timeout: 12))
        wordRow.doubleClick()
        let reader = window.descendants(matching: .any).matching(identifier: "bailey.word.preview").firstMatch
        XCTAssertTrue(reader.waitForExistence(timeout: 15), "A real Word document must open inside Bailey")
        let finalParagraph = reader.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ OR value CONTAINS %@", "PAGE-3-END", "PAGE-3-END"
        )).firstMatch
        XCTAssertTrue(finalParagraph.waitForExistence(timeout: 15), "Display actual Word body through the last page")
        XCTAssertFalse(window.buttons["Open in Another Application"].exists)
        XCTAssertFalse(firstSheet.exists, "A new file must not inherit the last sheet's render surface")

        let workbookTab = WorkspaceUITestSupport.fileTab(workbook, in: window)
        workbookTab.click()
        XCTAssertTrue(firstSheet.waitForExistence(timeout: 12), "Switching back keeps the original worksheet and values")
        for file in [deck, workbook, word] {
            XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: sources.appendingPathComponent(file.lastPathComponent)))
        }
    }

    func testWorksheetDataSwitchAndFindScrollsToActualOffscreenCellInTheSameTab() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/workbook-data.xlsx")
        let workbook = fixture.root.appendingPathComponent("workbook-data.xlsx")
        try FileManager.default.copyItem(at: source, to: workbook)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let fileRow = WorkspaceUITestSupport.fileRow(workbook, in: window)
        XCTAssertTrue(fileRow.waitForExistence(timeout: 12))
        fileRow.doubleClick()

        let originalTab = WorkspaceUITestSupport.fileTab(workbook, in: window)
        let grid = window.descendants(matching: .any).matching(identifier: "bailey.xlsx.grid").firstMatch
        let first = grid.descendants(matching: .any).matching(identifier: "bailey.xlsx.cell.1.1").firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertEqual(first.value as? String, "ALPHA-FIRST")

        let picker = window.descendants(matching: .any).matching(identifier: "bailey.xlsx.sheetPicker").firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.label, "Worksheet")
        let pickerPosition = picker.frame
        XCTAssertGreaterThanOrEqual(pickerPosition.minY, grid.frame.maxY - 1)
        XCTAssertLessThan(abs(pickerPosition.minX - grid.frame.minX), 20)
        picker.click()
        let second = app.menuItems["Second"].firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 6))
        second.click()
        let secondCell = grid.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND value == %@", "bailey.xlsx.cell.1.1", "SECOND-ONLY")).firstMatch
        XCTAssertTrue(secondCell.waitForExistence(timeout: 12))
        let far = grid.descendants(matching: .any).matching(identifier: "bailey.xlsx.cell.240.20").firstMatch
        XCTAssertFalse(far.exists, "The target starts outside both axes of the viewport")
        let edit = app.menuBars.menuBarItems["Edit"]
        edit.click()
        XCTAssertTrue(edit.menuItems["Find…"].isEnabled, "The mounted data grid enables the real Edit menu")
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        app.typeKey("f", modifierFlags: .command)
        let query = window.textFields["bailey.find.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 8))
        try WorkspaceUITestSupport.selectASCIIInputSource()
        for key in "alpha" { query.typeKey(String(key), modifierFlags: []) }
        let noMatches = window.staticTexts.matching(identifier: "bailey.find.count")
            .matching(NSPredicate(format: "label == %@ OR value == %@", "No matches", "No matches")).firstMatch
        XCTAssertTrue(noMatches.waitForExistence(timeout: 8))
        query.typeKey("a", modifierFlags: .command)
        for key in "outside" { query.typeKey(String(key), modifierFlags: []) }
        XCTAssertTrue(far.waitForExistence(timeout: 12))
        XCTAssertEqual(far.value as? String, "OUTSIDE-SECOND")
        XCTAssertEqual(picker.frame, pickerPosition, "The bottom-left sheet picker does not scroll with the worksheet")
        let result = XCTAttachment(screenshot: window.screenshot())
        result.name = "Second worksheet with fixed bottom-left selector"
        result.lifetime = .keepAlways
        add(result)
        XCTAssertTrue(originalTab.exists)
        XCTAssertFalse(window.buttons["bailey.find.replace-toggle"].exists)
        window.buttons["bailey.find.close"].click()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))

        XCTAssertTrue(grid.exists)
        XCTAssertFalse(window.buttons["bailey.xlsx.showLayout"].exists)
        XCTAssertTrue(originalTab.exists)
        XCTAssertEqual(try Data(contentsOf: workbook), try Data(contentsOf: source))
    }

    func testWorkbookFindDoesNotCrossWindows() async throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/workbook-data.xlsx")
        let original = fixture.root.appendingPathComponent("original.xlsx")
        let secondRoot = try fixture.file("Independent/.keep", text: "").deletingLastPathComponent()
        let independent = secondRoot.appendingPathComponent("other.xlsx")
        try FileManager.default.copyItem(at: source, to: original)
        try FileManager.default.copyItem(at: source, to: independent)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                     clipboardIsReadOnly: true)
        let firstID = app.windows.firstMatch.identifier
        let first = app.windows.matching(identifier: firstID).firstMatch
        func open(_ file: URL, in target: XCUIElement) {
            let row = WorkspaceUITestSupport.fileRow(file, in: target)
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.doubleClick()
            XCTAssertTrue(target.descendants(matching: .any).matching(identifier: "bailey.xlsx.grid").firstMatch.waitForExistence(timeout: 12))
        }
        func find(_ text: String, in target: XCUIElement) throws {
            app.activate()
            XCTAssertEqual(app.state, .runningForeground)
            let menu = app.menuBars.menuBarItems["Edit"]
            menu.click()
            XCTAssertTrue(menu.menuItems["Find…"].isEnabled, "The active worksheet in this window must accept Find")
            app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
            app.typeKey("f", modifierFlags: .command)
            let query = target.textFields["bailey.find.query"]
            XCTAssertTrue(query.waitForExistence(timeout: 8))
            try WorkspaceUITestSupport.selectASCIIInputSource()
            for key in text { query.typeKey(String(key), modifierFlags: []) }
            let count = target.staticTexts.matching(identifier: "bailey.find.count")
                .matching(NSPredicate(format: "value == %@ OR label == %@", "1 of 1", "1 of 1")).firstMatch
            XCTAssertTrue(count.waitForExistence(timeout: 8))
        }

        open(original, in: first)
        try find("first", in: first)
        app.typeKey("n", modifierFlags: [.command, .shift])
        let second = app.windows.matching(NSPredicate(format: "identifier != %@", firstID)).firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        let active = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev").first)
        let bundle = try XCTUnwrap(active.bundleURL)
        let config = NSWorkspace.OpenConfiguration()
        config.allowsRunningApplicationSubstitution = false
        let recipient = try await NSWorkspace.shared.open([secondRoot], withApplicationAt: bundle, configuration: config)
        XCTAssertEqual(recipient.processIdentifier, active.processIdentifier)
        second.descendants(matching: .any).matching(identifier: "bailey.dock.files").firstMatch.click()
        open(independent, in: second)

        XCTAssertFalse(second.textFields["bailey.find.query"].exists, "Do not reuse a search from another window")
        XCTAssertFalse(first.textFields["bailey.find.query"].exists, "Do not route to a background window")
        try find("first", in: second)
        XCTAssertFalse(first.textFields["bailey.find.query"].exists)
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: independent))
    }

    private func worksheetExportPanel(_ app: XCUIApplication, in window: XCUIElement,
                                      folder: URL, name: String) throws -> XCUIElement {
        let file = app.menuBars.menuBarItems["File"]
        file.click()
        let item = file.menuItems["Export Worksheet as CSV…"]
        XCTAssertTrue(item.isEnabled)
        item.click()
        let panel = window.sheets.firstMatch
        XCTAssertTrue(panel.buttons["OKButton"].waitForExistence(timeout: 12))
        XCTAssertEqual(panel.popUpButtons["where popup"].value as? String, folder.lastPathComponent,
                       "Do not confirm a test save outside its isolated project")
        let candidates = [name, (name as NSString).deletingPathExtension]
        XCTAssertTrue(panel.textFields.matching(NSPredicate(format: "value IN %@", candidates)).firstMatch.exists)
        return panel
    }

    func testExportSelectedWorksheetCancelsThenCreatesOnlyCSVAndReopensIt() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/workbook-data.xlsx")
        let workbook = fixture.root.appendingPathComponent("workbook-data.xlsx")
        let original = try Data(contentsOf: source)
        try original.write(to: workbook)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(workbook, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let picker = window.popUpButtons["bailey.xlsx.sheetPicker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 12))
        picker.click()
        let second = app.menuItems["Second"].firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 8))
        second.click()
        let a1 = window.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND value == %@", "bailey.xlsx.cell.1.1", "SECOND-ONLY"))
            .firstMatch
        XCTAssertTrue(a1.waitForExistence(timeout: 12))

        let export = fixture.root.appendingPathComponent("workbook-data-Second.csv")
        let cancel = try worksheetExportPanel(app, in: window, folder: fixture.root, name: export.lastPathComponent)
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: export.path))

        let save = try worksheetExportPanel(app, in: window, folder: fixture.root, name: export.lastPathComponent)
        save.buttons["OKButton"].click()
        let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            FileManager.default.fileExists(atPath: export.path)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
        let csv = try String(contentsOf: export, encoding: .utf8)
        let rows = csv.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(rows.count, 240)
        XCTAssertEqual(rows.first?.split(separator: ",", omittingEmptySubsequences: false).first, "SECOND-ONLY")
        XCTAssertEqual(rows.last?.split(separator: ",", omittingEmptySubsequences: false).last, "OUTSIDE-SECOND")
        XCTAssertFalse(csv.contains("ALPHA-FIRST"))
        XCTAssertEqual(try Data(contentsOf: workbook), original)

        let csvRow = WorkspaceUITestSupport.fileRow(export, in: window)
        XCTAssertTrue(csvRow.waitForExistence(timeout: 12))
        csvRow.doubleClick()
        XCTAssertTrue(window.tables["bailey.csv.table"].waitForExistence(timeout: 12))
        XCTAssertTrue(WorkspaceUITestSupport.fileTab(export, in: window).exists)
    }

    func testOpenWorksheetExportCannotPublishAfterWorkbookReplacement() throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents")
        let workbook = fixture.root.appendingPathComponent("changing.xlsx")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("workbook-data.xlsx"), to: workbook)
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root, clipboardIsReadOnly: true)
        let window = app.windows.firstMatch
        let row = WorkspaceUITestSupport.fileRow(workbook, in: window)
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.doubleClick()
        let first = window.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND value == %@", "bailey.xlsx.cell.1.1", "ALPHA-FIRST")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 12))

        let output = fixture.root.appendingPathComponent("changing-First 中文.csv")
        let panel = try worksheetExportPanel(app, in: window, folder: fixture.root, name: output.lastPathComponent)
        let newBytes = try Data(contentsOf: fixtures.appendingPathComponent("workbook.xlsx"))
        try newBytes.write(to: workbook, options: .atomic)
        XCTAssertTrue(panel.waitForNonExistence(timeout: 12), "A replaced workbook invalidates and dismisses its pending export")
        let newFirst = window.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND value == %@", "bailey.xlsx.cell.1.1", "KEY")).firstMatch
        XCTAssertTrue(newFirst.waitForExistence(timeout: 12))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: workbook), newBytes)
    }

    func testSystemFileDeliveryAndColdRestoreOpenNativeWorkbookDirectly() async throws {
        continueAfterFailure = false
        let fixture = try WorkspaceUITestFixture(in: self)
        let project = try fixture.file("Project/.keep", text: "").deletingLastPathComponent()
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("TestFixtures/Documents/workbook-data.xlsx")
        let workbook = fixture.root.appendingPathComponent("workbook-data.xlsx")
        try FileManager.default.copyItem(at: source, to: workbook)
        let app = try WorkspaceUITestSupport.launch(
            in: self, language: "en", configurationHome: fixture.root, clipboardIsReadOnly: true
        )
        let owner = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev").first)
        let bundle = try XCTUnwrap(owner.bundleURL)
        let config = NSWorkspace.OpenConfiguration()
        config.allowsRunningApplicationSubstitution = false
        config.arguments = app.launchArguments
        config.environment = app.launchEnvironment
        // A file delivered to an empty Bailey window needs a project. Send a
        // real folder and workbook in the same Finder-style batch, without
        // preloading a project that could mask cold-restore failures.
        let recipient = try await NSWorkspace.shared.open([project, workbook], withApplicationAt: bundle, configuration: config)
        XCTAssertEqual(recipient.processIdentifier, owner.processIdentifier)
        let window = app.windows.firstMatch
        let tab = WorkspaceUITestSupport.fileTab(workbook, in: window)
        let first = window.descendants(matching: .any).matching(identifier: "bailey.xlsx.cell.1.1").firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertEqual(first.value as? String, "ALPHA-FIRST")

        let close = window.buttons["_XCUI:CloseWindow"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.click()
        XCTAssertTrue(window.waitForNonExistence(timeout: 12))
        app.terminate()
        app.launch()
        app.activate()
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        XCTAssertTrue(first.waitForExistence(timeout: 12))
        XCTAssertEqual(first.value as? String, "ALPHA-FIRST")
        XCTAssertEqual(try Data(contentsOf: workbook), try Data(contentsOf: source))
    }
}

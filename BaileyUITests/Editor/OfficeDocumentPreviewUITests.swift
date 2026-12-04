import AppKit
import Foundation
import XCTest

@MainActor
final class OfficeDocumentPreviewUITests: XCTestCase {
    func testNativePresentationWorkbookAndWordExternalEntry() async throws {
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
        let app = try WorkspaceUITestSupport.launch(in: self, language: "en", project: fixture.root,
                                                    clipboardIsReadOnly: true)
        let window = app.windows.firstMatch

        let instance = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "chiimagnus.bailey.dev").first)
        let bundle = try XCTUnwrap(instance.bundleURL)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.arguments = app.launchArguments
        configuration.environment = app.launchEnvironment
        let recipient = try await NSWorkspace.shared.open([deck], withApplicationAt: bundle, configuration: configuration)
        XCTAssertEqual(recipient.processIdentifier, instance.processIdentifier)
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
        let firstSheet = window.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", "LAST-CELL-FIRST", "LAST-CELL-FIRST")).firstMatch
        XCTAssertTrue(firstSheet.waitForExistence(timeout: 15), "The view must display a real workbook cell")
        let sheet = XCTAttachment(screenshot: window.screenshot())
        sheet.name = "XLSX actual content in Bailey Dev"
        sheet.lifetime = .keepAlways
        add(sheet)

        let wordRow = WorkspaceUITestSupport.fileRow(word, in: window)
        XCTAssertTrue(wordRow.waitForExistence(timeout: 12))
        wordRow.doubleClick()
        XCTAssertTrue(window.buttons["Open in Default Application"].waitForExistence(timeout: 12))
        XCTAssertTrue(window.staticTexts["This Office document opens in its default application."].exists)
        XCTAssertFalse(firstSheet.exists, "A new file must not inherit the last sheet's render surface")

        let deckTab = WorkspaceUITestSupport.fileTab(deck, in: window)
        deckTab.click()
        XCTAssertTrue(firstSlide.waitForExistence(timeout: 12), "Switching back keeps native reading attached to the original tab")
        for file in [deck, workbook, word] {
            XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: sources.appendingPathComponent(file.lastPathComponent)))
        }
    }
}

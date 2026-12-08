import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class ShortcutSearchTests: XCTestCase {
    func testSearchMatchesCommandNamesAndIdentifiersWithMissingOrDifferentDelimiters() {
        let folder = entry(.newFolder)
        XCTAssertTrue(folder.matches("  nEw-FOLDER… "))
        XCTAssertTrue(folder.matches("newfolder"))
        XCTAssertTrue(folder.matches("nwfldr"))
        XCTAssertFalse(folder.matches("folder new"))
        XCTAssertFalse(folder.matches("++?"))
        XCTAssertFalse(entry(.newFile).matches("newfolder"))
        XCTAssertTrue(entry(.focusAddressBar).matches("focus.address_bar"))
    }

    func testSearchRetainsDisplayedKeycapAndWhitespaceBehavior() {
        let folder = entry(.newFolder)
        XCTAssertTrue(folder.matches(" \t\n "))
        XCTAssertTrue(folder.matches(ShortcutCommand.newFolder.defaultBinding.displayText))
        XCTAssertFalse(folder.matches("⌃N"), "Pasted keycaps must not fall back to the base letter.")
    }

    func testKeySearchUsesFullEffectiveBindingAndIntersectsText() {
        let file = entry(.newFile)
        let fallbackFolder = ShortcutSettingsEntry(command: .newFolder,
                                                   binding: ShortcutCommand.newFolder.defaultBinding,
                                                   hasOverride: true, conflict: .newFile)
        let unassigned = ShortcutSettingsEntry(command: .newFolder, binding: nil, hasOverride: true)
        var search = ShortcutSettingsSearch()
        search.keyQuery = ShortcutCommand.newFile.defaultBinding
        XCTAssertTrue(search.includes(file))
        XCTAssertFalse(search.includes(fallbackFolder), "Different modifiers must not match the same base key.")
        XCTAssertFalse(search.includes(unassigned))
        search.query = "folder"
        XCTAssertFalse(search.includes(file))
        search.keyQuery = ShortcutCommand.newFolder.defaultBinding
        XCTAssertTrue(search.includes(fallbackFolder), "Search the active fallback, not the conflicting override.")
        search.keyQuery = nil
        XCTAssertEqual(search.query, "folder")
        XCTAssertTrue(search.includes(unassigned))
    }

    func testCommandTextNormalizesWidthCaseDiacriticsAndRetainsOrderedCJK() {
        XCTAssertTrue(ShortcutCommandSearch.matches("ｏＰｅｎ", title: "Öpen…", identifier: "open-file", shortcut: nil))
        XCTAssertTrue(ShortcutCommandSearch.matches("访显", title: "在访达中显示", identifier: "reveal-in-finder", shortcut: nil))
        XCTAssertFalse(ShortcutCommandSearch.matches("显访", title: "在访达中显示", identifier: "reveal-in-finder", shortcut: nil))
    }

    private func entry(_ command: ShortcutCommand) -> ShortcutSettingsEntry {
        ShortcutSettingsEntry(command: command, binding: command.defaultBinding, hasOverride: false)
    }
}

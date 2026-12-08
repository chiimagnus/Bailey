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

    func testKeySearchUsesFullEffectiveBindingAndIntersectsTextAndCategory() {
        let file = entry(.newFile)
        let fallbackFolder = ShortcutSettingsEntry(command: .newFolder,
                                                   binding: ShortcutCommand.newFolder.defaultBinding,
                                                   hasOverride: true, conflict: .newFile)
        let unassigned = ShortcutSettingsEntry(command: .newFolder, binding: nil, hasOverride: true)
        var filter = ShortcutSettingsFilter()
        filter.keyQuery = ShortcutCommand.newFile.defaultBinding
        XCTAssertTrue(filter.includes(file))
        XCTAssertFalse(filter.includes(fallbackFolder), "Different modifiers must not match the same base key.")
        XCTAssertFalse(filter.includes(unassigned))
        filter.query = "folder"
        XCTAssertFalse(filter.includes(file))
        filter.keyQuery = ShortcutCommand.newFolder.defaultBinding
        XCTAssertTrue(filter.includes(fallbackFolder), "Search the active fallback, not the conflicting override.")
        filter.categories = [.terminal]
        XCTAssertFalse(filter.includes(fallbackFolder))
        filter.categories = []
        filter.keyQuery = nil
        XCTAssertEqual(filter.query, "folder")
        XCTAssertTrue(filter.includes(unassigned))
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

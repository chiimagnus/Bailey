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

    func testCommitShortcutUsesAnExplicitLocalizedActionName() throws {
        var title = ShortcutCommand.commit.title
        title.locale = Locale(identifier: "en")
        XCTAssertEqual(String(localized: title), "Commit Changes")
        title.locale = Locale(identifier: "zh-Hans")
        XCTAssertEqual(String(localized: title), "提交更改")
        XCTAssertEqual(ShortcutCommand.commit.rawValue, "commit")
        XCTAssertEqual(ShortcutCommand.commit.defaultBinding, ShortcutBinding(key: KeyEquivalent.return.character, modifiers: .command))
        XCTAssertTrue(entry(.commit).matches("commit"))
    }

    func testSearchRetainsDisplayedKeycapAndWhitespaceBehavior() throws {
        let folder = entry(.newFolder)
        XCTAssertTrue(folder.matches(" \t\n "))
        XCTAssertTrue(folder.matches(try XCTUnwrap(ShortcutCommand.newFolder.defaultBinding).displayText))
        XCTAssertFalse(folder.matches("⌃N"), "Pasted keycaps must not fall back to the base letter.")
    }

    func testKeySearchUsesFullEffectiveBindingAndIntersectsText() {
        let file = entry(.newFile)
        let fallbackFolder = ShortcutSettingsEntry(command: .newFolder,
                                                   binding: ShortcutCommand.newFolder.defaultBinding,
                                                   hasOverride: true, issue: .conflict(.newFile))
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

    func testTextSearchIncludesEachDisplayedSectionAndIntersectsRecordedKey() {
        let commands: [ShortcutCommand] = [
            .commandPalette, .nextSpace, .nextProject, .restoreClosedItem, .toggleLeftPanels,
            .toggleExcludedFiles, .togglePreview, .commit, .clearTerminal, .reloadPage, .zoomIn
        ]
        let entries = commands.map { entry($0) }
        for entry in entries {
            let sectionTitle = String(localized: entry.category.title)
            var search = ShortcutSettingsSearch(query: "  \(sectionTitle.uppercased())  ")
            XCTAssertTrue(search.includes(entry), sectionTitle)
            if let binding = entry.binding {
                search.keyQuery = binding
                XCTAssertEqual(entries.filter(search.includes).map(\.id), [entry.id], sectionTitle)
            }
            search.keyQuery = ShortcutBinding(key: "8", modifiers: [.command, .shift])
            XCTAssertTrue(entries.filter(search.includes).isEmpty, sectionTitle)
        }

        // Git matches both commands whose name contains it and commands under its section.
        let search = ShortcutSettingsSearch(query: "git")
        XCTAssertEqual((entries + [entry(.showGit)]).filter(search.includes).map(\.id), [.commit, .showGit])
        XCTAssertFalse(entry(.commit).matches("G-T"), "Category titles do not use command abbreviations.")
    }

    func testSearchUsesBothCatalogLanguagesWithoutRequiringTheCommandTitle() {
        let examples: [(ShortcutCommand, String, String)] = [
            (.commandPalette, "Workspace", "工作区"),
            (.nextSpace, "Space", "空间"),
            (.nextProject, "Project", "项目"),
            (.restoreClosedItem, "Tabs", "标签页"),
            (.toggleLeftPanels, "Layout", "布局"),
            (.toggleExcludedFiles, "File Manager", "文件管理器"),
            (.togglePreview, "Editor", "编辑器"),
            (.commit, "Git", "Git"),
            (.clearTerminal, "Terminal", "终端"),
            (.reloadPage, "Browser", "浏览器"),
            (.zoomIn, "Window", "窗口"),
        ]
        for (command, english, chinese) in examples {
            for (language, expected) in [("en", english), ("zh-Hans", chinese)] {
                let locale = Locale(identifier: language)
                var category = command.category.title
                var title = command.title
                category.locale = locale
                title.locale = locale
                let categoryTitle = String(localized: category)
                let commandTitle = String(localized: title)
                XCTAssertEqual(categoryTitle, expected)
                XCTAssertTrue(ShortcutCommandSearch.matches(
                    expected, title: commandTitle, identifier: command.rawValue, shortcut: nil, sectionTitle: categoryTitle
                ))
                // Space and Project are also command names. Terminal's English
                // command includes the category; its Chinese name is "清屏".
                if command != .nextSpace && command != .nextProject && (language != "en" || command != .clearTerminal) {
                    XCTAssertFalse(ShortcutCommandSearch.matches(
                        expected, title: commandTitle, identifier: command.rawValue, shortcut: nil
                    ), "\(language): \(command)")
                }
            }
        }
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

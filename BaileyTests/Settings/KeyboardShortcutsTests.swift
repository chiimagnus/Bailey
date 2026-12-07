import AppKit
import Observation
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class KeyboardShortcutsTests: XCTestCase {
    private var directory: URL!
    private var configURL: URL!
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        configURL = directory.appendingPathComponent("config.toml")
        suite = "bailey.shortcuts.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    private func load() -> AppSettings {
        AppSettings(configURL: configURL, languageDefaults: defaults, languageDomain: suite)
    }

    func testMissingOverridesUseNativeDefaultsWithoutWritingShortcutEntries() throws {
        let settings = load()
        XCTAssertFalse(settings.hasShortcutOverrides)
        XCTAssertEqual(settings.shortcut(for: .newFile)?.keycaps, ["⌘", "N"])
        XCTAssertEqual(settings.shortcut(for: .newFolder)?.keycaps, ["⌥", "⌘", "N"])
        XCTAssertTrue(try XCTUnwrap(TOML.parse(at: configURL)).keys.allSatisfy {
            !$0.hasPrefix("shortcuts.")
        })
    }

    func testApplyNotifiesAndReloadsFromDiskWhilePreservingOtherPreferences() throws {
        try """
        editor.font-size = 19
        [shortcuts]
        future-command = ["alpha", 3, [false, "beta"]]
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        let change = expectation(description: "The effective read for native menus is observable")
        withObservationTracking({
            _ = settings.shortcut(for: .newFile)
        }, onChange: { change.fulfill() })
        let replaced = ShortcutBinding(key: "U", modifiers: [.command, .control])
        try settings.setShortcut(replaced, for: .newFile)
        wait(for: [change], timeout: 1)
        XCTAssertTrue(settings.hasShortcutOverride(for: .newFile))
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), replaced)
        XCTAssertEqual(settings.shortcut(for: .newFile)?.key.character, "u")
        XCTAssertEqual(settings.shortcut(for: .newFile)?.modifiers, [.control, .command])
        XCTAssertEqual(settings.shortcutBinding(for: .newFile)?.displayText, "⌃⌘U")
        XCTAssertEqual(load().shortcutBinding(for: .newFile), replaced)
        XCTAssertEqual(load().shortcut(for: .newFolder)?.keycaps, ["⌥", "⌘", "N"])
        XCTAssertEqual(load().editorFontSize, 19)
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-file"]?.string, "control+command+u")
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.future-command"],
                       .array([.string("alpha"), .number(3), .array([.bool(false), .string("beta")])]))

        settings.editorFontSize = 20
        XCTAssertEqual(load().shortcutBinding(for: .newFile), replaced)
        XCTAssertEqual(load().editorFontSize, 20)
    }

    func testClearOneRestoresDefaultButUnbindAndUnsetAreDistinctAcrossReload() throws {
        let settings = load()
        let replacement = ShortcutBinding(key: "z", modifiers: [.control, .command])
        try settings.setShortcut(nil, for: .newFile)
        try settings.setShortcut(replacement, for: .newFolder)
        XCTAssertNil(settings.shortcut(for: .newFile))
        XCTAssertNil(load().shortcut(for: .newFile))
        XCTAssertTrue(load().hasShortcutOverride(for: .newFile))
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-file"]?.bool, false)

        try settings.resetShortcut(for: .newFile)
        XCTAssertFalse(load().hasShortcutOverride(for: .newFile))
        XCTAssertEqual(load().shortcut(for: .newFile)?.keycaps, ["⌘", "N"])
        XCTAssertNil(TOML.parse(at: configURL)?["shortcuts.new-file"])
        XCTAssertEqual(load().shortcutBinding(for: .newFolder), replacement)

        settings.resetToDefaults()
        XCTAssertFalse(load().hasShortcutOverrides)
        XCTAssertEqual(load().shortcut(for: .newFolder)?.keycaps, ["⌥", "⌘", "N"])
    }

    func testLiveConflictAndUnavailableChordsDoNotWriteOrChangeWorkingBindings() throws {
        let settings = load()
        let occupied = ShortcutBinding(key: "a", modifiers: [.command, .control])
        try settings.setShortcut(occupied, for: .newFile)
        let bytes = try Data(contentsOf: configURL)
        XCTAssertThrowsError(try settings.setShortcut(occupied, for: .newFolder)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newFile))
        }
        try settings.resetShortcut(for: .newFile)
        XCTAssertThrowsError(try settings.setShortcut(ShortcutCommand.newFile.defaultBinding, for: .newFolder)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newFile))
        }
        try settings.setShortcut(occupied, for: .newFile)
        XCTAssertThrowsError(try settings.setShortcut(.init(key: "p", modifiers: .command), for: .newFolder)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.commandPalette))
        }
        for invalid in [
            ShortcutBinding(key: "d", modifiers: [.control, .command]), // Look Up
            ShortcutBinding(key: "f", modifiers: [.control, .command]), // Full Screen
            ShortcutBinding(key: "q", modifiers: [.control, .command]), // Lock Screen
            ShortcutBinding(key: "u", modifiers: .shift), // Native text input
            ShortcutBinding(key: "u", modifiers: [.command, .control, .numericPad]),
            ShortcutBinding(key: "é", modifiers: [.command, .control]),
            ShortcutBinding(key: "4", modifiers: [.command, .control]),
        ] {
            XCTAssertThrowsError(try settings.setShortcut(invalid, for: .newFolder)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupported)
            }
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), occupied)
        XCTAssertEqual(settings.shortcutBinding(for: .newFolder), ShortcutCommand.newFolder.defaultBinding)

        try settings.setShortcut(nil, for: .newFile)
        try settings.setShortcut(occupied, for: .newFolder)
        XCTAssertNil(load().shortcutBinding(for: .newFile))
        XCTAssertEqual(load().shortcutBinding(for: .newFolder), occupied)
    }

    func testBadHandEditsFallbackIndependentlyAndKeepTheParseableSource() throws {
        for invalid in ["true", "42", "[]", "\"n\"", "\"shift+u\"", "\"control+control+command+u\"", "\"control+command+uu\"", "\"command+control+\""] {
            let contents = """
            shortcuts.new-file = \(invalid)
            shortcuts.new-folder = "command+control+X"
            """
            try contents.write(to: configURL, atomically: true, encoding: .utf8)
            let settings = load()
            XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutCommand.newFile.defaultBinding, invalid)
            XCTAssertEqual(settings.shortcut(for: .newFolder)?.keycaps, ["⌃", "⌘", "X"], invalid)
            XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), contents)
            let original = TOML.parse(at: configURL)?["shortcuts.new-file"]
            settings.editorFontSize = 21
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-file"], original)
        }
    }

    func testConflictingHandEditsFallbackForBothAndCanBeRepaired() throws {
        try """
        shortcuts.new-file = "control+command+x"
        shortcuts.new-folder = "command+control+X"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutCommand.newFile.defaultBinding)
        XCTAssertEqual(settings.shortcutBinding(for: .newFolder), ShortcutCommand.newFolder.defaultBinding)
        XCTAssertEqual(settings.shortcutConflict(for: .newFile), .newFolder)
        XCTAssertEqual(settings.shortcutConflict(for: .newFolder), .newFile)
        try settings.resetShortcut(for: .newFile)
        XCTAssertNil(settings.shortcutConflict(for: .newFolder))
        XCTAssertEqual(settings.shortcut(for: .newFolder)?.keycaps, ["⌃", "⌘", "X"])
        XCTAssertEqual(load().shortcut(for: .newFolder)?.keycaps, ["⌃", "⌘", "X"])
        XCTAssertNil(TOML.parse(at: configURL)?["shortcuts.new-file"])
    }

    func testFailedWriteDoesNotPublishOrReplacePreviousBytes() throws {
        let settings = load()
        let replacement = ShortcutBinding(key: "z", modifiers: [.control, .command])
        try settings.setShortcut(replacement, for: .newFile)
        let saved = directory.appendingPathComponent("previous.toml")
        try FileManager.default.moveItem(at: configURL, to: saved)
        let bytes = try Data(contentsOf: saved)
        try FileManager.default.createDirectory(at: configURL, withIntermediateDirectories: false)
        let unexpected = expectation(description: "A failed write must not invalidate menu reads")
        unexpected.isInverted = true
        withObservationTracking({
            _ = settings.shortcut(for: .newFile)
        }, onChange: { unexpected.fulfill() })
        XCTAssertThrowsError(try settings.resetShortcut(for: .newFile))
        XCTAssertThrowsError(try settings.setShortcut(nil, for: .newFile))
        wait(for: [unexpected], timeout: 0.05)
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), replacement)
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testNativeMenuUsesCustomKeyEquivalentAndUnboundItemRemainsClickable() throws {
        let settings = load()
        try settings.setShortcut(.init(key: "i", modifiers: [.control, .command]), for: .newFile)
        try settings.setShortcut(nil, for: .newFolder)
        let menu = NSHostingMenu(rootView: VStack {
            Button("New File", action: {}).keyboardShortcut(settings.shortcut(for: .newFile))
            Button("New Folder", action: {}).keyboardShortcut(settings.shortcut(for: .newFolder))
        })
        menu.update()
        let newFile = try XCTUnwrap(menu.items.first { $0.title == "New File" })
        let newFolder = try XCTUnwrap(menu.items.first { $0.title == "New Folder" })
        XCTAssertEqual(newFile.keyEquivalent, "i")
        XCTAssertEqual(newFile.keyEquivalentModifierMask, [.control, .command])
        XCTAssertNil(newFile.badge)
        XCTAssertTrue(newFolder.keyEquivalent.isEmpty)
        XCTAssertTrue(newFolder.isEnabled)
        XCTAssertNil(newFolder.badge)
    }

    func testEveryCurrentlyAvailableLetterRoundTripsAsALogicalKey() throws {
        let settings = load()
        for key in "abceghijklmnoprstuvwxyz" {
            let binding = ShortcutBinding(key: key, modifiers: [.command, .control])
            try settings.setShortcut(binding, for: .newFile)
            XCTAssertEqual(load().shortcutBinding(for: .newFile), binding, String(key))
        }
    }

    func testOrdinaryCommandCatalogPreservesUniqueNativeDefaults() throws {
        let settings = load()
        let evidence: [(ShortcutCommand, Character, EventModifiers)] = [
            (.settings, ",", .command), (.saveFile, "s", .command),
            (.find, "f", .command), (.commandPalette, "p", .command),
            (.restoreClosedItem, "t", [.shift, .command]),
            (.nextSpace, KeyEquivalent.rightArrow.character, [.option, .command]),
            (.previousSpace, KeyEquivalent.leftArrow.character, [.option, .command]),
            (.addProjects, "a", [.shift, .command]),
            (.nextProject, "]", [.option, .command]), (.previousProject, "[", [.option, .command]),
            (.nextTab, "]", [.shift, .command]), (.previousTab, "[", [.shift, .command]),
            (.showFiles, "e", [.shift, .command]), (.showGit, "g", [.shift, .command]),
            (.newFile, "n", .command), (.newFolder, "n", [.option, .command]),
            (.openFile, "o", .command), (.stageAll, "y", [.shift, .command]),
            (.diffLayout, "u", [.option, .command]), (.newTerminal, "t", .command),
            (.clearTerminal, "k", .command), (.focusAddressBar, "l", .command),
            (.reloadPage, "r", .command), (.newWindow, "n", [.shift, .command]),
            (.zoomIn, "+", .command), (.zoomOut, "-", .command), (.resetZoom, "0", .command),
        ]
        XCTAssertEqual(Set(evidence.map(\.0)), Set(ShortcutCommand.allCases))
        XCTAssertEqual(Set(ShortcutCommand.allCases.map(\.category)), Set(ShortcutCommand.Category.allCases))
        XCTAssertEqual(Set(ShortcutCommand.allCases.map(\.defaultBinding.configValue)).count,
                       ShortcutCommand.allCases.count)

        for (command, key, modifiers) in evidence {
            let shortcut = try XCTUnwrap(settings.shortcut(for: command))
            XCTAssertEqual(shortcut.key.character, key, command.rawValue)
            XCTAssertEqual(shortcut.modifiers, modifiers, command.rawValue)
            XCTAssertEqual(ShortcutBinding(configValue: command.defaultBinding.configValue), command.defaultBinding,
                           "Default punctuation and arrow keys must preserve their semantic key: \(command.rawValue)")
        }
    }

    func testOrdinaryCommandOverridesShareConflictAndResetAcrossCategories() throws {
        let settings = load()
        let customized: [ShortcutCommand: Character] = [
            .addProjects: "j", .stageAll: "g", .restoreClosedItem: "t", .diffLayout: "o",
            .openFile: "i", .clearTerminal: "k", .reloadPage: "r", .newWindow: "n",
        ]
        for (command, key) in customized {
            try settings.setShortcut(.init(key: key, modifiers: [.control, .command]), for: command)
        }
        let reloaded = load()
        for (command, key) in customized {
            XCTAssertEqual(reloaded.shortcut(for: command)?.key.character, key, command.rawValue)
            XCTAssertEqual(reloaded.shortcut(for: command)?.modifiers, [.control, .command], command.rawValue)
            XCTAssertEqual(reloaded.shortcutBinding(for: command)?.displayText, "⌃⌘\(key.uppercased())")
        }
        let before = try Data(contentsOf: configURL)
        XCTAssertThrowsError(try settings.setShortcut(.init(key: "g", modifiers: [.control, .command]), for: .saveFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.stageAll))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)
        try settings.setShortcut(nil, for: .stageAll)
        XCTAssertNil(load().shortcut(for: .stageAll))
        XCTAssertNil(load().shortcutBinding(for: .stageAll)?.displayText)
        try settings.resetShortcut(for: .stageAll)
        XCTAssertEqual(load().shortcut(for: .stageAll)?.keycaps, ["⇧", "⌘", "Y"])
        XCTAssertEqual(load().shortcut(for: .addProjects)?.keycaps, ["⌃", "⌘", "J"])
    }
}

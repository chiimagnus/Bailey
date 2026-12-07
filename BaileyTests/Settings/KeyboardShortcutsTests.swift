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
            ShortcutBinding(key: "u", modifiers: .shift), // Native text input
            ShortcutBinding(key: "u", modifiers: [.command, .control, .numericPad]),
            ShortcutBinding(key: "é", modifiers: [.command, .control]),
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
        let positions: [(ShortcutCommand.PositionFamily, EventModifiers)] = [
            (.space, [.option, .command]), (.project, .command), (.tab, .control),
        ]
        var nativeDefaults = evidence
        for (family, modifiers) in positions {
            for index in 0..<9 {
                let command = try XCTUnwrap(family.command(at: index))
                let key = String(index + 1)
                XCTAssertEqual(command.rawValue, "\(family.rawValue)-position-\(key)")
                nativeDefaults.append((command, Character(key), modifiers))
            }
            XCTAssertNil(family.command(at: -1))
            XCTAssertNil(family.command(at: 9))
        }
        XCTAssertEqual(Set(nativeDefaults.map(\.0)), Set(ShortcutCommand.allCases))
        XCTAssertEqual(Set(ShortcutCommand.allCases.map(\.category)), Set(ShortcutCommand.Category.allCases))
        XCTAssertEqual(Set(ShortcutCommand.allCases.map(\.defaultBinding.configValue)).count,
                       ShortcutCommand.allCases.count)

        for (command, key, modifiers) in nativeDefaults {
            let shortcut = try XCTUnwrap(settings.shortcut(for: command))
            XCTAssertEqual(shortcut.key.character, key, command.rawValue)
            XCTAssertEqual(shortcut.modifiers, modifiers, command.rawValue)
            XCTAssertEqual(ShortcutBinding(configValue: command.defaultBinding.configValue), command.defaultBinding,
                           "Default punctuation and arrow keys must preserve their semantic key: \(command.rawValue)")
        }
    }

    func testPositionBindingsReloadWithoutCapturingWindowOrItemIdentity() throws {
        let settings = load()
        let projectOne = try XCTUnwrap(ShortcutCommand.PositionFamily.project.command(at: 0))
        let tabNine = try XCTUnwrap(ShortcutCommand.PositionFamily.tab.command(at: 8))
        let replacement = ShortcutBinding(key: "u", modifiers: [.control, .command])
        try settings.setShortcut(replacement, for: projectOne)
        try settings.setShortcut(nil, for: tabNine)

        let reloaded = load()
        XCTAssertEqual(reloaded.positionShortcut(.project, at: 0)?.keycaps, ["⌃", "⌘", "U"])
        XCTAssertEqual(reloaded.positionShortcut(.space, at: 0)?.keycaps, ["⌥", "⌘", "1"])
        XCTAssertEqual(reloaded.positionShortcut(.tab, at: 0)?.keycaps, ["⌃", "1"])
        XCTAssertNil(reloaded.positionShortcut(.tab, at: 8))
        XCTAssertNil(reloaded.positionShortcut(.tab, at: 9))
        let stored = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(stored["shortcuts.project-position-1"]?.string, "control+command+u")
        XCTAssertEqual(stored["shortcuts.tab-position-9"]?.bool, false)

        try reloaded.resetShortcut(for: projectOne)
        try reloaded.resetShortcut(for: tabNine)
        XCTAssertEqual(load().positionShortcut(.project, at: 0)?.keycaps, ["⌘", "1"])
        XCTAssertEqual(load().positionShortcut(.tab, at: 8)?.keycaps, ["⌃", "9"])
    }

    func testPositionDefaultsHaveARealOwnerAndCommandDigitsAreReusableWhenReleased() throws {
        let settings = load()
        for (owner, wire) in [
            (ShortcutCommand.projectPosition1, "command+1"),
            (.spacePosition2, "option+command+2"),
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(owner))
            }
            try settings.setShortcut(nil, for: owner)
            try settings.setShortcut(binding, for: .newFile)
            XCTAssertEqual(load().shortcutBinding(for: .newFile), binding)
            XCTAssertThrowsError(try settings.resetShortcut(for: owner)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newFile))
            }
            try settings.resetShortcut(for: .newFile)
            try settings.resetShortcut(for: owner)
        }

        let bareControlDigit = ShortcutCommand.tabPosition1.defaultBinding
        XCTAssertThrowsError(try settings.setShortcut(bareControlDigit, for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.tabPosition1))
        }
        try settings.setShortcut(nil, for: .tabPosition1)
        XCTAssertThrowsError(try settings.setShortcut(bareControlDigit, for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .unsupported)
        }
        try settings.resetShortcut(for: .tabPosition1)
        XCTAssertEqual(load().shortcutBinding(for: .tabPosition1), bareControlDigit)
    }

    func testNativePositionMenuDisplaysUpdatedBindingAndKeepsUnboundEntriesClickable() throws {
        let settings = load()
        let first = try XCTUnwrap(ShortcutCommand.PositionFamily.project.command(at: 0))
        let ninth = try XCTUnwrap(ShortcutCommand.PositionFamily.project.command(at: 8))
        try settings.setShortcut(.init(key: "u", modifiers: [.control, .command]), for: first)
        try settings.setShortcut(nil, for: ninth)

        var selected: Int?
        let menu = NSHostingMenu(rootView: VStack {
            ForEach([0, 8, 9], id: \.self) { index in
                Button("Project \(index + 1)") { selected = index }
                    .keyboardShortcut(settings.positionShortcut(.project, at: index))
            }
        })
        menu.update()
        let nativeFirst = try XCTUnwrap(menu.items.first { $0.title == "Project 1" })
        XCTAssertEqual(nativeFirst.keyEquivalent, "u")
        XCTAssertEqual(nativeFirst.keyEquivalentModifierMask, [.control, .command])
        for index in [8, 9] {
            let itemIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == "Project \(index + 1)" })
            XCTAssertTrue(menu.items[itemIndex].keyEquivalent.isEmpty)
            XCTAssertTrue(menu.items[itemIndex].isEnabled)
            menu.performActionForItem(at: itemIndex)
            XCTAssertEqual(selected, index, "Pointer accessibility must not depend on a binding")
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

    func testConflictingHandOverridesFallbackAsOneTableEvenThroughACascade() throws {
        try """
        shortcuts.new-file = "control+command+j"
        shortcuts.new-terminal = "command+control+J"
        shortcuts.clear-terminal = "command+n"
        shortcuts.reload-page = "command+k"
        shortcuts.new-folder = false
        shortcuts.future-field = ["retained"]
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let bytes = try Data(contentsOf: configURL)
        let settings = load()
        for command in [ShortcutCommand.newFile, .newTerminal, .clearTerminal, .reloadPage] {
            XCTAssertEqual(settings.shortcutBinding(for: command), command.defaultBinding, command.rawValue)
        }
        XCTAssertEqual(settings.shortcutConflict(for: .newFile), .newTerminal)
        XCTAssertEqual(settings.shortcutConflict(for: .newTerminal), .newFile)
        XCTAssertEqual(settings.shortcutConflict(for: .clearTerminal), .newFile)
        XCTAssertEqual(settings.shortcutConflict(for: .reloadPage), .clearTerminal)
        XCTAssertNil(settings.shortcutBinding(for: .newFolder))
        let active = ShortcutCommand.allCases.compactMap { settings.shortcutBinding(for: $0) }
        XCTAssertEqual(Set(active).count, active.count)
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)

        // Changing one member releases the valid remaining entries as a group.
        try settings.setShortcut(.init(key: "j", modifiers: [.shift, .command]), for: .newFile)
        let reloaded = load()
        XCTAssertEqual(reloaded.shortcut(for: .newFile)?.keycaps, ["⇧", "⌘", "J"])
        XCTAssertEqual(reloaded.shortcut(for: .newTerminal)?.keycaps, ["⌃", "⌘", "J"])
        XCTAssertEqual(reloaded.shortcut(for: .clearTerminal)?.keycaps, ["⌘", "N"])
        XCTAssertEqual(reloaded.shortcut(for: .reloadPage)?.keycaps, ["⌘", "K"])
        XCTAssertNil(reloaded.shortcutConflict(for: .reloadPage))
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.future-field"]?.strings, ["retained"])
    }

    func testSwappingTwoStockBindingsInOneFileAndRestoringRequiresAnAvailableKey() throws {
        try """
        shortcuts.new-file = "command+t"
        shortcuts.new-terminal = "command+n"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        let bytes = try Data(contentsOf: configURL)
        XCTAssertEqual(settings.shortcut(for: .newFile)?.keycaps, ["⌘", "T"])
        XCTAssertEqual(settings.shortcut(for: .newTerminal)?.keycaps, ["⌘", "N"])
        XCTAssertThrowsError(try settings.resetShortcut(for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newTerminal))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        XCTAssertEqual(settings.shortcut(for: .newFile)?.keycaps, ["⌘", "T"])

        try settings.setShortcut(nil, for: .newTerminal)
        try settings.resetShortcut(for: .newFile)
        XCTAssertEqual(load().shortcut(for: .newFile)?.keycaps, ["⌘", "N"])
        XCTAssertNil(load().shortcut(for: .newTerminal))
        try settings.resetShortcut(for: .newTerminal)
        XCTAssertEqual(load().shortcut(for: .newTerminal)?.keycaps, ["⌘", "T"])
    }

    func testAStockOwnerWinsOverHandEditedOverrideForItsKey() throws {
        try """
        shortcuts.new-file = "command+n"
        shortcuts.new-terminal = "command+n"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(settings.shortcut(for: .newFile)?.keycaps, ["⌘", "N"])
        XCTAssertEqual(settings.shortcut(for: .newTerminal)?.keycaps, ["⌘", "T"])
        XCTAssertNil(settings.shortcutConflict(for: .newFile))
        XCTAssertEqual(settings.shortcutConflict(for: .newTerminal), .newFile)
        try settings.setShortcut(nil, for: .newFile)
        XCTAssertEqual(load().shortcut(for: .newTerminal)?.keycaps, ["⌘", "N"])
    }

    func testRejectedCandidateDoesNotDisplaceActiveBindingOrPublish() throws {
        let settings = load()
        try settings.setShortcut(nil, for: .newTerminal)
        try settings.setShortcut(.init(key: "t", modifiers: .command), for: .newFile)
        let bytes = try Data(contentsOf: configURL)
        let unexpected = expectation(description: "Rejected transactions do not invalidate the effective snapshot")
        unexpected.isInverted = true
        withObservationTracking({
            _ = settings.shortcutBinding(for: .newFile)
            _ = settings.shortcutBinding(for: .newTerminal)
        }, onChange: { unexpected.fulfill() })
        XCTAssertThrowsError(try settings.resetShortcut(for: .newTerminal)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newFile))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        XCTAssertNil(load().shortcut(for: .newTerminal))
        XCTAssertEqual(load().shortcut(for: .newFile)?.keycaps, ["⌘", "T"])
        wait(for: [unexpected], timeout: 0.05)
    }

    func testSupportedLogicalKeysRoundTripAndReserveNativeInputs() throws {
        let settings = load()
        let valid: [(String, [String])] = [
            ("command+j", ["⌘", "J"]),
            ("shift+option+command+j", ["⌥", "⇧", "⌘", "J"]),
            ("control+command+4", ["⌃", "⌘", "4"]),
            ("control+command+=", ["⌃", "⌘", "="]),
            ("option+command+/", ["⌥", "⌘", "/"]),
        ]
        for (wire, glyphs) in valid {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            try settings.setShortcut(binding, for: .newFile)
            XCTAssertEqual(load().shortcut(for: .newFile)?.keycaps, glyphs, wire)
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-file"]?.string, binding.configValue)
        }

        let before = try Data(contentsOf: configURL)
        for wire in [
            "command+space", "control+command+space", "option+command+space", "shift+command+space",
            "command+left", "command+right", "command+up", "shift+command+down",
            "command+c", "command+x", "command+v", "command+a", "command+e", "command+.", "shift+command+z",
            "command+q", "control+command+q", "option+command+q", "shift+option+command+q",
            "command+w", "option+command+w",
            "command+[", "command+]",
            "option+command+c", "shift+option+command+c", "option+command+r",
            "option+command+a", "option+command+v", "shift+command+?", "command+?",
            "shift+command+3", "shift+command+#", "control+command+d", "control+command+f",
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .reserved, wire)
            }
        }
        for wire in ["control+j", "command+é", "command+K", "shift+command+=", "shift+command+plus", "command+!"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupported, wire)
            }
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)

        let arrow = try XCTUnwrap(ShortcutBinding(configValue: "option+command+left"))
        XCTAssertThrowsError(try settings.setShortcut(arrow, for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.previousSpace))
        }
        try settings.setShortcut(nil, for: .previousSpace)
        try settings.setShortcut(arrow, for: .newFile)
        XCTAssertEqual(load().shortcut(for: .newFile)?.keycaps, ["⌥", "⌘", "←"])
    }

    func testNamedKeysAndShiftPunctuationRoundTripWithoutGuessingPhysicalAliases() throws {
        for wire in [
            "command+plus", "command+space", "option+command+left", "option+command+right",
            "command+up", "command+down", "shift+command+=", "shift+command+[",
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertEqual(binding.configValue, wire)
        }
        let plus = try XCTUnwrap(ShortcutBinding(configValue: "command+plus"))
        let shiftedEqual = try XCTUnwrap(ShortcutBinding(configValue: "shift+command+="))
        XCTAssertNotEqual(plus, shiftedEqual, "Do not assume an ANSI physical key when loading a logical value")
        let settings = load()
        XCTAssertEqual(settings.shortcut(for: .zoomIn)?.keycaps, ["⌘", "+"])
        try settings.setShortcut(.init(key: "j", modifiers: .command), for: .zoomIn)
        XCTAssertEqual(load().shortcut(for: .zoomIn)?.keycaps, ["⌘", "J"])
        try settings.resetShortcut(for: .zoomIn)
        XCTAssertEqual(load().shortcut(for: .zoomIn)?.keycaps, ["⌘", "+"])
    }

    func testNativeMenuDispatchesRegisteredKeyEquivalentsWithSyntheticEvents() throws {
        let fixtures: [(String, String, NSEvent.ModifierFlags, UInt16)] = [
            ("command+j", "j", .command, 38),
            ("shift+command+j", "J", [.shift, .command], 38),
            ("control+command+4", "4", [.control, .command], 21),
            ("control+command+=", "=", [.control, .command], 24),
            ("option+command+left", String(KeyEquivalent.leftArrow.character), [.option, .command, .function], 123),
        ]
        for (wire, characters, flags, keyCode) in fixtures {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            var calls = 0
            let menu = NSHostingMenu(rootView: Button("Run") { calls += 1 }.keyboardShortcut(binding.keyboardShortcut))
            menu.update()
            let item = try XCTUnwrap(menu.items.first)
            if flags.contains(.shift) {
                let stock = NSHostingMenu(rootView: Button("Stock") {}
                    .keyboardShortcut("j", modifiers: [.shift, .command]))
                stock.update()
                let stockItem = try XCTUnwrap(stock.items.first)
                XCTAssertEqual(item.keyEquivalent, stockItem.keyEquivalent)
                XCTAssertEqual(item.keyEquivalentModifierMask, [.shift, .command])
                XCTAssertEqual(item.keyEquivalentModifierMask, stockItem.keyEquivalentModifierMask)
            }
            // The synthetic AppKit event needs the raw primary for this probe.
            // Real Shift input is a separate GUI acceptance condition.
            let rawPrimary = flags.contains(.shift) ? characters.lowercased() : characters
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: rawPrimary, isARepeat: false, keyCode: keyCode
            ))
            XCTAssertTrue(menu.performKeyEquivalent(with: event), wire)
            XCTAssertEqual(calls, 1, wire)
        }
    }

    func testCurrentNativeZoomPlusAndShiftedEqualAreNotBothAdvertisedAsAvailable() throws {
        let settings = load()
        let shortcut = try XCTUnwrap(settings.shortcut(for: .zoomIn))
        var calls = 0
        let menu = NSHostingMenu(rootView: Button("Zoom") { calls += 1 }.keyboardShortcut(shortcut))
        menu.update()
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(item.keyEquivalent, "+")
        let observed = try [NSEvent.ModifierFlags.command, [.shift, .command]].map { flags in
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: "+", charactersIgnoringModifiers: "+",
                isARepeat: false, keyCode: 24
            ))
            return menu.performKeyEquivalent(with: event)
        }
        print("AppKit plus with Command / Shift-Command and logical '+': \(observed)")
        XCTAssertTrue(observed.contains(true))
        XCTAssertEqual(calls, observed.filter { $0 }.count)
        for wire in ["shift+command+=", "shift+command+plus"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupported)
            }
        }
    }

    func testSyntacticallyDamagedShortcutDoesNotActivateOrRewriteOnRead() throws {
        let source = """
        shortcuts.new-file = "command+j" trailing-invalid-toml
        shortcuts.new-folder = "command+control+i" # a valid inline comment
        """
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(settings.shortcut(for: .newFile)?.keycaps, ["⌘", "N"])
        XCTAssertEqual(settings.shortcut(for: .newFolder)?.keycaps, ["⌃", "⌘", "I"])
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
    }
}

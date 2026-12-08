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

    func testEveryModifierCombinationCanBeAssignedAndUsesTheProperMenuScope() throws {
        let settings = load()
        for wire in [
            "control+a", "control+0", "option+2", "shift+j", "control+option+j",
            "control+shift+f8", "option+shift+é", "control+option+shift+j",
            "command+j", "control+command+4", "option+command+j", "shift+command+j",
            "control+option+command+j", "control+shift+command+j", "option+shift+command+j",
            "control+option+shift+command+j",
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            try settings.setShortcut(binding, for: .newFile)
            XCTAssertEqual(load().shortcutBinding(for: .newFile), binding, wire)
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-file"]?.string, wire)
            XCTAssertEqual(settings.shortcut(for: .newFile)?.key.character,
                           binding.modifiers.contains(.command) ? binding.key : nil, wire)
            XCTAssertEqual(settings.shortcut(for: .newFile, allowingScopedOverrides: true)?.key.character,
                           binding.key, wire)
        }
    }

    func testSavedControlOnlyBindingRecoversWithoutRewritingConfiguration() throws {
        let bytes = Data("""
        # This assignment was saved before Control-only support.
        shortcuts.new-file = "control+e"
        shortcuts.open-file = false
        """.utf8)
        try bytes.write(to: configURL)
        let settings = load()
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutBinding(configValue: "control+e"))
        XCTAssertNil(settings.shortcutBinding(for: .openFile))
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
    }

    func testBareKeysAndNonCommandInputOnlyActionsAreRejectedWithoutWriting() throws {
        let settings = load()
        let original = try Data(contentsOf: configURL)
        for wire in ["j", "0", "f8"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupportedModifiers, wire)
            }
        }
        let inputCommands: [ShortcutCommand] = [.saveFile, .find, .clearTerminal, .focusAddressBar, .reloadPage]
        for command in inputCommands {
            for wire in ["control+0", "option+2", "shift+j", "control+option+shift+j"] {
                let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
                XCTAssertThrowsError(try settings.setShortcut(binding, for: command), "\(command.rawValue): \(wire)") {
                    XCTAssertEqual($0 as? ShortcutBindingError, .unsupportedModifiers)
                }
            }
        }
        XCTAssertThrowsError(try settings.setShortcut(ShortcutBinding(configValue: "option+left"), for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved)
        }
        XCTAssertThrowsError(try settings.setShortcut(ShortcutBinding(configValue: "control+tab"), for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved, "The built-in recent-tab shortcut still owns Ctrl-Tab.")
        }
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutCommand.newFile.defaultBinding)
    }

    func testValidLegacyOverridesReactivateWithoutRewritingAndInvalidOnesFallBack() throws {
        let original = Data("""
        # Keep my shortcut choices for later review.
        shortcuts.new-file = "shift+j"
        shortcuts.tab-position-1 = "option+2"
        shortcuts.new-folder = "control+command+u"
        shortcuts.open-file = false
        shortcuts.show-git = "b"
        shortcuts.find = "option+f"
        """.utf8)
        try original.write(to: configURL)
        let settings = load()
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutBinding(configValue: "shift+j"))
        XCTAssertEqual(settings.shortcutBinding(for: .tabPosition1), ShortcutBinding(configValue: "option+2"))
        XCTAssertNil(settings.shortcut(for: .tabPosition1))
        XCTAssertEqual(settings.shortcut(for: .newFolder)?.keycaps, ["⌃", "⌘", "U"])
        XCTAssertEqual(settings.shortcutBinding(for: .showGit), ShortcutCommand.showGit.defaultBinding)
        XCTAssertEqual(settings.shortcutBinding(for: .find), ShortcutCommand.find.defaultBinding)
        XCTAssertNil(settings.shortcutBinding(for: .openFile))
        XCTAssertTrue(settings.hasShortcutOverride(for: .newFile))
        XCTAssertTrue(settings.hasShortcutOverride(for: .tabPosition1))
        let entries = ShortcutSettingsEntry.entries(in: settings)
        let file = try XCTUnwrap(entries.first { $0.command == .newFile })
        let tab = try XCTUnwrap(entries.first { $0.command == .tabPosition1 })
        XCTAssertFalse(file.overrideHasUnsupportedModifiers)
        XCTAssertFalse(tab.overrideHasUnsupportedModifiers)
        XCTAssertTrue(try XCTUnwrap(entries.first { $0.command == .showGit }).overrideHasUnsupportedModifiers)
        XCTAssertTrue(try XCTUnwrap(entries.first { $0.command == .find }).overrideHasUnsupportedModifiers)
        XCTAssertFalse(try XCTUnwrap(entries.first { $0.command == .openFile }).overrideHasUnsupportedModifiers)
        var search = ShortcutSettingsSearch()
        search.keyQuery = try XCTUnwrap(ShortcutBinding(configValue: "shift+j"))
        XCTAssertTrue(search.includes(file))
        search.keyQuery = ShortcutCommand.tabPosition1.defaultBinding
        XCTAssertFalse(search.includes(tab))

        try settings.setShortcut(.init(key: "j", modifiers: [.shift, .command]), for: .newFolder)
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-file"]?.string, "shift+j")
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.tab-position-1"]?.string, "option+2")
        XCTAssertEqual(load().shortcut(for: .newFolder)?.keycaps, ["⇧", "⌘", "J"])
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
            ShortcutBinding(key: "u", modifiers: [.command, .control, .numericPad]),
            ShortcutBinding(key: "\u{E000}", modifiers: [.command, .control]),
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
        for invalid in ["true", "42", "[]", "\"n\"", "\"shift+u+u\"", "\"control+control+command+u\"", "\"control+command+uu\"", "\"command+control+\""] {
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

    func testCopyPathCommandsShareOneNativeRowAndKeepDistinctActions() throws {
        var copied: [Bool] = []
        let menu = NSHostingMenu(rootView: FocusedPathActions.copyPathMenu(
            canCopyRelative: true
        ) { copied.append($0) })
        menu.update()
        let absolute = try XCTUnwrap(menu.items.first {
            $0.title == String(localized: "Copy Path", table: "Sidebar")
        })
        let relative = try XCTUnwrap(menu.items.first {
            $0.title == String(localized: "Copy Relative Path", table: "Sidebar")
        })
        XCTAssertNil(absolute.submenu)
        XCTAssertNil(relative.submenu)
        XCTAssertFalse(absolute.isAlternate)
        XCTAssertTrue(relative.isAlternate)
        XCTAssertEqual(menu.index(of: relative), menu.index(of: absolute) + 1)
        XCTAssertEqual(absolute.keyEquivalent, "c")
        XCTAssertEqual(absolute.keyEquivalentModifierMask, [.command, .option])
        XCTAssertEqual(relative.keyEquivalent, "c")
        XCTAssertEqual(relative.keyEquivalentModifierMask, [.command, .option, .shift])
        XCTAssertTrue(menu.performKeyEquivalent(with: try keyDown("c", modifiers: [.command, .option], keyCode: 8)))
        menu.performActionForItem(at: menu.index(of: relative))
        XCTAssertEqual(copied, [true, false])
    }

    func testCopyPathAlternatesKeepAvailablePathTypesIndependent() throws {
        let menu = NSHostingMenu(rootView: FocusedPathActions.copyPathMenu(
            canCopyRelative: false
        ) { _ in XCTFail("An availability check must not copy anything") })
        menu.update()
        let relative = try XCTUnwrap(menu.items.first { $0.isAlternate })
        XCTAssertFalse(relative.isEnabled)
        XCTAssertEqual(menu.items.filter(\.isEnabled).map(\.title),
                       [String(localized: "Copy Path", table: "Sidebar")])
    }

    func testHistoricalFinderMenuUsesItsOwnBindingAndKeepsUnboundActionAvailable() throws {
        let settings = load()
        let title = String(localized: "Reveal in Finder", table: "Interface")
        var reveals = 0
        func makeMenu(_ settings: AppSettings, isLocal: Bool) -> NSMenu {
            let menu = NSHostingMenu(rootView: HistoricalWorkingFileAction.pathMenu(
                isLocal: isLocal, settings: settings
            ) { action in
                if case .revealInFinder = action { reveals += 1 }
            })
            menu.update()
            return menu
        }
        let stock = makeMenu(settings, isLocal: true)
        let original = try XCTUnwrap(stock.items.first { $0.title == title })
        XCTAssertEqual(original.keyEquivalent, "r")
        XCTAssertEqual(original.keyEquivalentModifierMask, [.command, .option])
        XCTAssertFalse(makeMenu(settings, isLocal: false).items.contains { $0.title == title })

        try settings.setShortcut(.init(key: "k", modifiers: [.command, .control]), for: .revealInFinder)
        let reloaded = load()
        XCTAssertEqual(reloaded.shortcutBinding(for: .reloadPage), ShortcutCommand.reloadPage.defaultBinding)
        let rebound = makeMenu(reloaded, isLocal: true)
        let reassigned = try keyDown("k", modifiers: [.command, .control], keyCode: 40)
        let old = try keyDown("r", modifiers: [.command, .option], keyCode: 15)
        let reload = try keyDown("r", modifiers: .command, keyCode: 15)
        XCTAssertFalse(rebound.performKeyEquivalent(with: old))
        XCTAssertFalse(rebound.performKeyEquivalent(with: reload))
        XCTAssertTrue(rebound.performKeyEquivalent(with: reassigned))
        XCTAssertEqual(reveals, 1)

        try settings.setShortcut(nil, for: .revealInFinder)
        let unbound = makeMenu(load(), isLocal: true)
        let item = try XCTUnwrap(unbound.items.first { $0.title == title })
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(item.keyEquivalent.isEmpty)
        XCTAssertFalse(unbound.performKeyEquivalent(with: old))
        XCTAssertFalse(unbound.performKeyEquivalent(with: reassigned))
        unbound.performActionForItem(at: unbound.index(of: item))
        XCTAssertEqual(reveals, 2, "Unbinding must not remove the explicit Finder action")
    }

    private func keyDown(_ character: String, modifiers: NSEvent.ModifierFlags, keyCode: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: keyCode
        ))
    }

    func testEditMenuDefaultsCanBeReassignedOnlyAfterTheirOwnersReleaseThem() throws {
        let settings = load()
        let commands: [ShortcutCommand] = [.revealInFinder]
        for command in commands {
            let binding = command.defaultBinding
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(command))
            }
            try settings.setShortcut(nil, for: command)
            try settings.setShortcut(binding, for: .newFile)
            XCTAssertEqual(load().shortcutBinding(for: .newFile), binding)
            XCTAssertNil(load().shortcutBinding(for: command))
            try settings.resetShortcut(for: .newFile)
            try settings.resetShortcut(for: command)
        }
    }

    func testFixedNativeAlternatesIgnoreOldOverridesAndKeepOwnership() throws {
        let fixed: [ShortcutCommand] = [.copyAbsolutePath, .copyRelativePath, .moveFilesHere, .deselect]
        let overrides = fixed.enumerated().map {
            "shortcuts.\($0.element.rawValue) = \($0.offset.isMultiple(of: 2) ? "false" : "\"control+command+j\"")"
        }.joined(separator: "\n")
        let original = Data((overrides + "\nshortcuts.new-terminal = \"control+command+k\"\n").utf8)
        try original.write(to: configURL)
        let settings = load()
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        let entries = ShortcutSettingsEntry.entries(in: settings)
        for command in fixed {
            XCTAssertEqual(settings.shortcutBinding(for: command), command.defaultBinding)
            XCTAssertFalse(settings.hasShortcutOverride(for: command))
            XCTAssertFalse(entries.contains { $0.command == command })
            XCTAssertThrowsError(try settings.setShortcut(nil, for: command))
            XCTAssertThrowsError(try settings.setShortcut(command.defaultBinding, for: .newTerminal)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(command))
            }
        }
        let unrelated = try XCTUnwrap(ShortcutBinding(configValue: "control+command+k"))
        XCTAssertEqual(settings.shortcutBinding(for: .newTerminal), unrelated)
        try settings.setShortcut(.init(key: "g", modifiers: [.control, .command]), for: .stageAll)
        let saved = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertTrue(fixed.allSatisfy { saved["shortcuts.\($0.rawValue)"] == nil })
        XCTAssertEqual(saved["shortcuts.new-terminal"]?.string, "control+command+k")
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
            (.copyAbsolutePath, "c", [.command, .option]),
            (.copyRelativePath, "c", [.command, .option, .shift]),
            (.revealInFinder, "r", [.command, .option]),
            (.moveFilesHere, "v", [.command, .option]), (.deselect, "a", [.command, .option]),
            (.diffLayout, "u", [.option, .command]), (.newTerminal, "t", .command),
            (.clearTerminal, "k", .command), (.focusAddressBar, "l", .command),
            (.reloadPage, "r", .command), (.newWindow, "n", [.shift, .command]),
            (.togglePreview, "v", [.command, .shift]),
            (.sideBySidePreview, "v", [.command, .shift, .option]),
            (.commit, KeyEquivalent.return.character, .command),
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

    func testPositionDefaultsHaveARealOwnerAndDigitsAreReusableWhenReleased() throws {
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

        let builtInControlDigit = ShortcutCommand.tabPosition1.defaultBinding
        XCTAssertEqual(load().shortcutBinding(for: .tabPosition1), builtInControlDigit)
        XCTAssertThrowsError(try settings.setShortcut(builtInControlDigit, for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.tabPosition1))
        }
        try settings.setShortcut(nil, for: .tabPosition1)
        XCTAssertNil(load().shortcut(for: .tabPosition1))
        try settings.setShortcut(builtInControlDigit, for: .newFile)
        XCTAssertNil(load().shortcut(for: .newFile))
        XCTAssertEqual(load().shortcut(for: .newFile, allowingScopedOverrides: true)?.keycaps, ["⌃", "1"])
        XCTAssertThrowsError(try settings.resetShortcut(for: .tabPosition1)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newFile))
        }
        try settings.resetShortcut(for: .newFile)
        try settings.resetShortcut(for: .tabPosition1)
        XCTAssertEqual(load().shortcutBinding(for: .tabPosition1), builtInControlDigit)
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

    func testDefaultPreviewAlternateRequiresBothStockBindings() throws {
        let settings = load()
        let replacement = ShortcutBinding(key: "j", modifiers: [.command, .control])
        XCTAssertTrue(settings.usesDefaultPreviewAlternate)
        try settings.setShortcut(nil, for: .sideBySidePreview)
        XCTAssertFalse(load().usesDefaultPreviewAlternate)
        XCTAssertNil(load().shortcut(for: .sideBySidePreview))
        XCTAssertThrowsError(try settings.setShortcut(ShortcutCommand.sideBySidePreview.defaultBinding, for: .find)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved)
        }
        try settings.resetShortcut(for: .sideBySidePreview)
        try settings.setShortcut(replacement, for: .togglePreview)
        XCTAssertFalse(load().usesDefaultPreviewAlternate)
        XCTAssertEqual(load().shortcutBinding(for: .sideBySidePreview), ShortcutCommand.sideBySidePreview.defaultBinding)
        try settings.resetShortcut(for: .togglePreview)
        XCTAssertTrue(load().usesDefaultPreviewAlternate)
    }

    func testGitPanelUsesInjectedCommitShortcutRatherThanSharedSettings() throws {
        let customized = load()
        let unbound = AppSettings(
            configURL: directory.appendingPathComponent("unbound.toml"),
            languageDefaults: defaults, languageDomain: suite
        )
        let replacement = ShortcutBinding(key: "j", modifiers: [.command, .control])
        try customized.setShortcut(replacement, for: .commit)
        try unbound.setShortcut(nil, for: .commit)

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        func panel(_ settings: AppSettings) -> GitPanel {
            GitPanel(
                settings: settings, model: GitStatusModel(), manager: manager, project: nil, sshHost: nil,
                openFile: { _ in }, openDiff: { _, _ in }, openCommitDiff: { _, _ in }
            )
        }
        let first = panel(customized)
        let second = panel(unbound)
        XCTAssertEqual(first.commitShortcut?.keycaps, ["⌃", "⌘", "J"])
        XCTAssertNil(second.commitShortcut)
        try unbound.resetShortcut(for: .commit)
        XCTAssertEqual(second.commitShortcut?.keycaps, ["⌘", "↩"])
        XCTAssertEqual(first.commitShortcut?.keycaps, ["⌃", "⌘", "J"])
    }

    func testCommitReturnIsPersistedWithoutReassigningNativeConfirmation() throws {
        let settings = load()
        let original = ShortcutCommand.commit.defaultBinding
        XCTAssertEqual(original.configValue, "command+return")
        XCTAssertEqual(ShortcutBinding(configValue: original.configValue), original)
        XCTAssertEqual(settings.shortcut(for: .commit)?.keycaps, ["⌘", "↩"])
        try settings.setShortcut(nil, for: .commit)
        XCTAssertNil(load().shortcut(for: .commit))
        XCTAssertThrowsError(try settings.setShortcut(original, for: .find))
        try settings.setShortcut(original, for: .commit)
        XCTAssertEqual(load().shortcutBinding(for: .commit), original)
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

    func testImageLayerDuplicateIsNotAvailableToAnApplicationMenuCommand() throws {
        let settings = load()
        let before = try Data(contentsOf: configURL)
        let duplicate = ShortcutBinding(key: "d", modifiers: .command)
        XCTAssertThrowsError(try settings.setShortcut(duplicate, for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved)
        }
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutCommand.newFile.defaultBinding)
        XCTAssertEqual(try Data(contentsOf: configURL), before)
    }

    func testSupportedLogicalKeysRoundTripAndReserveNativeInputs() throws {
        let settings = load()
        let valid: [(String, [String])] = [
            ("command+j", ["⌘", "J"]),
            ("shift+option+command+j", ["⌥", "⇧", "⌘", "J"]),
            ("control+command+4", ["⌃", "⌘", "4"]),
            ("control+command+=", ["⌃", "⌘", "="]),
            ("option+command+/", ["⌥", "⌘", "/"]),
            ("control+option+command+j", ["⌃", "⌥", "⌘", "J"]),
            ("shift+option+command+é", ["⌥", "⇧", "⌘", "É"]),
            ("option+command+¡", ["⌥", "⌘", "¡"]),
            ("option+command+f8", ["⌥", "⌘", "F8"]),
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
            "shift+command+?", "command+?",
            "shift+command+3", "shift+command+#", "control+command+d", "control+command+f",
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .reserved, wire)
            }
        }
        let occupiedNativePairs: [ShortcutCommand] = [
            .togglePreview, .sideBySidePreview, .commit,
        ]
        for owner in occupiedNativePairs {
            XCTAssertThrowsError(try settings.setShortcut(owner.defaultBinding, for: .newFile)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(owner), owner.rawValue)
            }
        }
        for wire in ["shift+command+=", "shift+command+plus", "command+!"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newFile), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupported, wire)
            }
        }
        let kelvin = try XCTUnwrap(ShortcutBinding(configValue: "command+K"))
        XCTAssertThrowsError(try settings.setShortcut(kelvin, for: .newFile)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.clearTerminal))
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

    func testNativeScopedMenuOnlyRegistersForAnActualTreeResponder() throws {
        let settings = load()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let content = try XCTUnwrap(window.contentView)
        let editor = NSTextView(frame: .zero)
        let tree = TreeKeyboardView(frame: .zero)
        let owner = TreeKeyboardOwner()
        owner.view = tree
        let unscopedTree = TreeKeyboardView(frame: .zero)
        content.addSubview(editor)
        content.addSubview(tree)
        content.addSubview(unscopedTree)
        var calls = 0
        let strokes: [(CGEventFlags, EventModifiers)] = [
            (.maskControl, .control), (.maskShift, .shift), (.maskAlternate, .option),
            ([.maskControl, .maskAlternate], [.control, .option]),
        ]
        for (flags, modifiers) in strokes {
            // AppKit's matcher also uses the event's real keyboard-layout metadata.
            let raw = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 38, keyDown: true))
            raw.flags = flags
            let event = try XCTUnwrap(NSEvent(cgEvent: raw))
            let logicalKey = try XCTUnwrap(event.characters(byApplyingModifiers: [])?.first)
            let binding = ShortcutBinding(key: logicalKey, modifiers: modifiers)
            let wire = binding.configValue
            try settings.setShortcut(binding, for: .newFile)
            func dispatch() -> Bool {
                let shortcut = settings.shortcut(for: .newFile,
                    allowingScopedOverrides: owner.ownsKeyboard(in: window))
                let menu = NSHostingMenu(rootView: Button("Create") { calls += 1 }.keyboardShortcut(shortcut))
                menu.update()
                return menu.performKeyEquivalent(with: event)
            }
            tree.isHidden = false
            XCTAssertTrue(window.makeFirstResponder(tree))
            XCTAssertTrue(dispatch(), wire)
            XCTAssertTrue(window.makeFirstResponder(editor))
            XCTAssertFalse(dispatch(), wire)
            XCTAssertTrue(window.makeFirstResponder(unscopedTree))
            XCTAssertFalse(dispatch(), "A different native tree cannot borrow this owner's scoped binding")
            XCTAssertTrue(window.makeFirstResponder(tree))
            tree.isHidden = true
            XCTAssertFalse(dispatch(), wire)
        }
        XCTAssertEqual(calls, strokes.count)
    }

    func testNativeMenuStillDispatchesTheBuiltInControlNumber() throws {
        let settings = load()
        var calls = 0
        let menu = NSHostingMenu(rootView: Button("Tab 1") { calls += 1 }
            .keyboardShortcut(settings.positionShortcut(.tab, at: 0)))
        menu.update()
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(item.keyEquivalent, "1")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.control])
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
            windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
            isARepeat: false, keyCode: 18
        ))
        XCTAssertTrue(menu.performKeyEquivalent(with: event))
        XCTAssertEqual(calls, 1)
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

    func testSpecialKeyNamesRoundTripWithVisibleKeycaps() throws {
        let fixtures: [(String, String)] = [
            ("up", "↑"), ("down", "↓"), ("left", "←"), ("right", "→"),
            ("home", "↖"), ("end", "↘"), ("page-up", "⇞"), ("page-down", "⇟"),
            ("return", "↩"), ("keypad-enter", "⌤"), ("tab", "⇥"), ("escape", "⎋"),
            ("delete", "⌫"), ("delete-forward", "⌦"), ("space", "␣"), ("plus", "+"),
        ] + (1...20).map { ("f\($0)", "F\($0)") }
        for (key, keycap) in fixtures {
            let wire = "control+option+\(key)"
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire), wire)
            XCTAssertEqual(binding.configValue, wire)
            XCTAssertEqual(binding.keyboardShortcut.keycaps, ["⌃", "⌥", keycap], wire)
        }
        XCTAssertNotEqual(ShortcutBinding(configValue: "return"), ShortcutBinding(configValue: "keypad-enter"))
        XCTAssertNotEqual(ShortcutBinding(configValue: "delete"), ShortcutBinding(configValue: "delete-forward"))
        XCTAssertNil(ShortcutBinding(configValue: "f0"))
        XCTAssertNil(ShortcutBinding(configValue: "f21"))
        XCTAssertEqual(ShortcutBinding(configValue: "option+E\u{301}")?.configValue, "option+é")
        XCTAssertEqual(ShortcutBinding(configValue: "option+É")?.keyboardShortcut.keycaps, ["⌥", "É"])
        XCTAssertEqual(ShortcutBinding(configValue: "option+ß")?.keyboardShortcut.keycaps, ["⌥", "ß"])
        XCTAssertEqual(ShortcutBinding(configValue: "option+İ")?.configValue, "option+İ")
        XCTAssertEqual(ShortcutBinding(configValue: "option+K"), ShortcutBinding(configValue: "option+k"))
        let f8 = try XCTUnwrap(ShortcutBinding(configValue: "option+f8"))
        XCTAssertTrue(f8.isFunctionKey)
        XCTAssertFalse(ShortcutBinding(key: "f", modifiers: .option).isFunctionKey)
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 100, keyDown: true))
        cg.flags = .maskAlternate
        let native = try XCTUnwrap(NSEvent(cgEvent: cg))
        var calls = 0
        let menu = NSHostingMenu(rootView: Button("Run") { calls += 1 }.keyboardShortcut(f8.keyboardShortcut))
        menu.update()
        XCTAssertTrue(menu.performKeyEquivalent(with: native))
        XCTAssertEqual(calls, 1)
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

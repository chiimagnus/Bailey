import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class ShortcutSettingsTests: XCTestCase {
    func testCategorySelectionIncludesEveryShortcutRegardlessOfBindingState() {
        let defaultFile = ShortcutSettingsEntry(command: .newFile, binding: ShortcutCommand.newFile.defaultBinding,
                                                 hasOverride: false)
        let custom = ShortcutBinding(key: "u", modifiers: [.control, .command])
        let customFolder = ShortcutSettingsEntry(command: .newFolder, binding: custom, hasOverride: true)
        let unassigned = ShortcutSettingsEntry(command: .copyAbsolutePath, binding: nil, hasOverride: true)
        let conflicted = ShortcutSettingsEntry(command: .saveFile, binding: ShortcutCommand.saveFile.defaultBinding,
                                               hasOverride: true, conflict: .newFolder)
        let entries = [defaultFile, customFolder, unassigned, conflicted]
        var filter = ShortcutSettingsFilter()
        filter.categories = [.files]
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), [.newFile, .newFolder, .copyAbsolutePath, .saveFile])
        XCTAssertEqual(entries.filter(filter.includes).compactMap(\.conflict), [.newFolder])

        filter.query = "  nEw FOLDER "
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), [.newFolder])
        filter.query = custom.displayText
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), [.newFolder])
        filter.query = "no such command"
        XCTAssertTrue(entries.filter(filter.includes).isEmpty)
    }

    func testEveryCategoryCanBeSelectedAndCombinesWithOtherCategoriesAndSearch() {
        let commands: [ShortcutCommand] = [.commandPalette, .newFile, .showGit, .newTerminal, .reloadPage, .newWindow]
        let entries = commands.map { ShortcutSettingsEntry(command: $0, binding: $0.defaultBinding, hasOverride: false) }
        let categories: [ShortcutCommand.Category] = [.workspace, .files, .git, .terminal, .browser, .window]
        XCTAssertEqual(ShortcutCommand.Category.allCases, categories)
        XCTAssertEqual(entries.map(\.category), categories)

        var filter = ShortcutSettingsFilter()
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), commands)
        for (command, category) in zip(commands, categories) {
            filter.categories = [category]
            XCTAssertEqual(entries.filter(filter.includes).map(\.id), [command])
        }
        filter.categories = [.files, .terminal]
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), [.newFile, .newTerminal])
        filter.query = "New"
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), [.newFile, .newTerminal])
        filter.query = "new window"
        XCTAssertTrue(entries.filter(filter.includes).isEmpty)
        filter.categories.removeAll()
        XCTAssertEqual(entries.filter(filter.includes).map(\.id), [.newWindow])
    }

    func testFilterButtonActiveStateTracksCategoriesInsteadOfSearch() {
        var filter = ShortcutSettingsFilter()
        XCTAssertFalse(filter.hasSelectedCategories)
        filter.query = "file"
        XCTAssertFalse(filter.hasSelectedCategories)
        filter.categories = [.files, .git]
        XCTAssertTrue(filter.hasSelectedCategories)
        filter.categories.remove(.git)
        XCTAssertTrue(filter.hasSelectedCategories)
        filter.categories.remove(.files)
        XCTAssertFalse(filter.hasSelectedCategories)
    }

    func testScopeHintDescribesTheEffectiveBindingRatherThanTheStoredOverride() {
        let position = ShortcutCommand.tabPosition1
        let fallback = ShortcutSettingsEntry(command: position, binding: position.defaultBinding,
                                             hasOverride: true, conflict: .newFile)
        let scoped: [EventModifiers] = [.control, .option, .shift, [.control, .option, .shift]]
        for flags in scoped {
            let custom = ShortcutSettingsEntry(command: .newFile, binding: .init(key: "j", modifiers: flags),
                                               hasOverride: true)
            XCTAssertTrue(custom.hasScopedShortcut)
        }
        let command = ShortcutSettingsEntry(command: .newFile,
                                           binding: .init(key: "j", modifiers: [.command, .shift]), hasOverride: true)
        let unbound = ShortcutSettingsEntry(command: position, binding: nil, hasOverride: true)
        XCTAssertFalse(fallback.hasScopedShortcut)
        XCTAssertFalse(command.hasScopedShortcut)
        XCTAssertFalse(unbound.hasScopedShortcut)
    }

    func testRecorderCommitsOnceAfterHeldKeysRelease() throws {
        var stroke = ShortcutCaptureStroke()
        let command: NSEvent.ModifierFlags = [.command, .control]
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "u", code: 32, flags: command)))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "u", code: 32, flags: command, repeats: true)))
        XCTAssertNil(stroke.receive(try event(.keyUp, key: "n", code: 45)))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "w", code: 13, flags: [.command])))
        XCTAssertNil(stroke.receive(try event(.keyUp, key: "u", code: 32)),
                     "The held secondary key must not repeat into the main menu.")
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "w", code: 13)),
                       .binding(ShortcutBinding(key: "u", modifiers: [.control, .command])))
        XCTAssertNil(stroke.receive(try event(.keyUp, key: "w", code: 13)))
    }

    func testEscapeCancelsBeforeAnEarlierChordCanSaveAndNoRepeatStartsRecording() throws {
        var stroke = ShortcutCaptureStroke()
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "q", code: 12, flags: [.command], repeats: true)))
        XCTAssertNil(stroke.receive(try event(.keyUp, key: "q", code: 12)))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "u", code: 32, flags: [.control, .command])))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "\u{1b}", code: 53)))
        XCTAssertNil(stroke.receive(try event(.keyUp, key: "u", code: 32)))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "\u{1b}", code: 53)), .cancel)
    }

    func testPlainNonPrintableAndShiftedEventsDoNotInventModifiers() throws {
        var stroke = ShortcutCaptureStroke()
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "", code: 0)))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "", code: 0)), .unsupported)
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "Q", code: 12, flags: [.shift, .command, .capsLock])))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "Q", code: 12)),
                       .binding(ShortcutBinding(key: "q", modifiers: [.shift, .command])))
    }

    func testAppKitArrowCanMatchARegisteredDefaultDespiteItsFunctionFlag() throws {
        var stroke = ShortcutCaptureStroke()
        let command = ShortcutCommand.previousSpace
        let arrow = String(command.defaultBinding.key)
        XCTAssertNil(stroke.receive(try event(.keyDown, key: arrow, code: 123, flags: [.option, .command, .function])))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: arrow, code: 123)), .binding(command.defaultBinding))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "u", code: 32, flags: [.control, .command, .function])))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "u", code: 32)), .unsupported,
                       "A real Fn modifier cannot silently become a different binding.")
    }

    func testCaptureUsesTheCurrentLayoutBaseKeyForShiftedPunctuation() throws {
        // The system, not a synthetic character table, translates both event strings.
        let cases: [(UInt16, CGEventFlags, NSEvent.ModifierFlags, EventModifiers)] = [
            (18, [.maskControl, .maskShift], [], [.control, .shift]),
            (24, [.maskControl, .maskShift], [], [.control, .shift]),
            (33, [.maskControl, .maskShift], [], [.control, .shift]),
            (33, [.maskCommand, .maskShift], .command, [.command, .shift]),
        ]
        for (code, flags, menuFlags, modifiers) in cases {
            let cgDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            cgDown.flags = flags
            let cgUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false))
            let down = try XCTUnwrap(NSEvent(cgEvent: cgDown))
            let up = try XCTUnwrap(NSEvent(cgEvent: cgUp))
            let unshifted = try XCTUnwrap(down.characters(byApplyingModifiers: menuFlags))
            let primary = try XCTUnwrap(unshifted.first)
            var stroke = ShortcutCaptureStroke()
            XCTAssertNil(stroke.receive(down))
            let expected = ShortcutBinding(key: primary, modifiers: modifiers)
            XCTAssertEqual(stroke.receive(up), .binding(expected))
            var calls = 0
            let menu = NSHostingMenu(rootView: Button("Run") { calls += 1 }
                .keyboardShortcut(expected.keyboardShortcut))
            menu.update()
            XCTAssertTrue(menu.performKeyEquivalent(with: down), expected.configValue)
            XCTAssertEqual(calls, 1)
        }
    }

    func testCaptureDistinguishesEditingKeysAndGenuineFunctionKeys() throws {
        let fixtures: [(raw: String, code: UInt16, flags: NSEvent.ModifierFlags, wire: String)] = [
            ("\u{7f}", 51, .control, "control+delete"),
            ("\u{19}", 48, [.control, .shift], "control+shift+tab"),
            ("\u{f728}", 117, [.control, .function], "control+delete-forward"),
            ("\u{3}", 76, .option, "option+keypad-enter"),
            ("\u{f729}", 115, [.option, .function], "option+home"),
            ("\u{f702}", 123, [.option, .numericPad, .function], "option+left"),
            ("\u{f704}", 122, .function, "f1"),
            ("\u{f70f}", 111, [.shift, .function], "shift+f12"),
            ("\u{f717}", 90, [.control, .function], "control+f20"),
        ]
        var stroke = ShortcutCaptureStroke()
        for (raw, code, flags, wire) in fixtures {
            XCTAssertNil(stroke.receive(try event(.keyDown, key: raw, code: code, flags: flags)))
            guard case .binding(let binding)? = stroke.receive(try event(.keyUp, key: raw, code: code)) else {
                XCTFail("Expected a binding: \(wire)")
                continue
            }
            XCTAssertEqual(binding.configValue, wire)
        }
    }

    func testCaptureRejectsUnresolvedCompositionAndNonKeyboardEvents() throws {
        var stroke = ShortcutCaptureStroke()
        let fixtures: [(String, String, UInt16, NSEvent.ModifierFlags)] = [
            ("", "e", 65, .option), // The keypad decimal is not this alleged dead key.
            ("中", "中", 46, .control),
            ("ab", "ab", 0, .control),
            ("a", "a", 0, [.control, .function]),
            ("\u{f733}", "\u{f733}", 130, .function), // Not an F1–F20 or navigation key.
            ("\u{f718}", "\u{f718}", 130, .function), // F21 is outside the supported range.
        ]
        for (raw, ignoring, code, flags) in fixtures {
            let down = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: raw, charactersIgnoringModifiers: ignoring,
                isARepeat: false, keyCode: code))
            XCTAssertNil(stroke.receive(down))
            XCTAssertEqual(stroke.receive(try event(.keyUp, key: raw, code: code)), .unsupported)
        }
        let modifier = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true))
        let modifierEvent = try XCTUnwrap(NSEvent(cgEvent: modifier))
        XCTAssertEqual(modifierEvent.type, .flagsChanged)
        XCTAssertNil(stroke.receive(modifierEvent))
        let systemEvent = try XCTUnwrap(NSEvent.otherEvent(
            with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, subtype: 8, data1: 0, data2: 0))
        XCTAssertNil(stroke.receive(systemEvent))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "j", code: 38, flags: .option)))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "j", code: 38)),
                       .binding(.init(key: "j", modifiers: .option)))
    }

    func testCaptureOfPhysicalOptionKeyMatchesNativeMenuEvenWhenItIsADeadKey() throws {
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 14, keyDown: true))
        cg.flags = .maskAlternate
        let down = try XCTUnwrap(NSEvent(cgEvent: cg))
        let plain = try XCTUnwrap(down.characters(byApplyingModifiers: []))
        let key = try XCTUnwrap(plain.first)
        var stroke = ShortcutCaptureStroke()
        XCTAssertNil(stroke.receive(down))
        let binding = ShortcutBinding(key: key, modifiers: .option)
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: plain, code: 14)), .binding(binding))
        let menu = NSHostingMenu(rootView: Button("Run") {}.keyboardShortcut(binding.keyboardShortcut))
        menu.update()
        XCTAssertTrue(menu.performKeyEquivalent(with: down))
    }

    private func event(_ type: NSEvent.EventType, key: String, code: UInt16,
                       flags: NSEvent.ModifierFlags = [], repeats: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: key,
                                      charactersIgnoringModifiers: key, isARepeat: repeats, keyCode: code))
    }
}

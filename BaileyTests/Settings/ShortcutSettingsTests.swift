import AppKit
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class ShortcutSettingsTests: XCTestCase {
    func testTextSearchIncludesEveryShortcutRegardlessOfBindingState() {
        let defaultFile = ShortcutSettingsEntry(command: .showFiles, binding: ShortcutCommand.showFiles.defaultBinding,
                                                 hasOverride: false)
        let custom = ShortcutBinding(key: "u", modifiers: [.control, .command])
        let customFolder = ShortcutSettingsEntry(command: .newWindow, binding: custom, hasOverride: true)
        let unassigned = ShortcutSettingsEntry(command: .commandPalette, binding: nil, hasOverride: true)
        let conflicted = ShortcutSettingsEntry(command: .focusAddressBar, binding: ShortcutCommand.focusAddressBar.defaultBinding,
                                               hasOverride: true, issue: .conflict(.newWindow))
        let entries = [defaultFile, customFolder, unassigned, conflicted]
        var search = ShortcutSettingsSearch()
        XCTAssertEqual(entries.filter(search.includes).map(\.id), [.showFiles, .newWindow, .commandPalette, .focusAddressBar])
        XCTAssertEqual(entries.filter(search.includes).compactMap(\.issue), [.conflict(.newWindow)])

        search.query = "  nEw WINDOW "
        XCTAssertEqual(entries.filter(search.includes).map(\.id), [.newWindow])
        search.query = custom.displayText
        XCTAssertEqual(entries.filter(search.includes).map(\.id), [.newWindow])
        search.query = "no such command"
        XCTAssertTrue(entries.filter(search.includes).isEmpty)
    }

    func testShortcutRowsKeepTheirDisplayGroupsWithoutRestrictingSearch() {
        let groups: [(String, [ShortcutCommand])] = [
            ("workspace", [.pluginCenter, .commandPalette, .navigateBack, .navigateForward]),
            ("space", [.nextSpace, .previousSpace, .spacePosition1]),
            ("project", [.addProjects, .addSSHItems, .closeProject, .nextProject, .previousProject, .projectPosition1]),
            ("tabs", [.restoreClosedItem, .nextTab, .previousTab, .tabPosition1]),
            ("layout", [.toggleLeftPanels, .toggleRightPanels]),
            ("files", [.showFiles, .toggleExcludedFiles]),
            ("editor", [.togglePreview, .sideBySidePreview]),
            ("git", [.showGit, .commit, .stageAll, .diffLayout]),
            ("terminal", [.newTerminal, .clearTerminal]),
            ("browser", [.newBrowserTab, .focusAddressBar, .reloadPage, .stopLoading, .openInDefaultBrowser]),
            ("window", [.newWindow, .zoomIn, .zoomOut, .resetZoom])
        ]
        XCTAssertEqual(ShortcutCommand.Category.allCases.map(\.rawValue), groups.map(\.0))
        let editable = ShortcutCommand.allCases.filter(\.isSettingsEntry)
        XCTAssertEqual(Set(groups.flatMap(\.1)), Set(editable))
        XCTAssertEqual(groups.flatMap(\.1).count, editable.count)
        for (category, commands) in groups {
            XCTAssertEqual(editable.filter { $0.category.rawValue == category }, commands, category)
        }

        let entries = editable.map { ShortcutSettingsEntry(command: $0, binding: $0.defaultBinding, hasOverride: false) }
        var search = ShortcutSettingsSearch()
        XCTAssertEqual(entries.filter(search.includes).map(\.id), editable)
        search.query = "new terminal"
        XCTAssertEqual(entries.filter(search.includes).map(\.id), [.newTerminal])
    }

    func testConflictMessagesNameTheEntireNumberFamily() {
        for family in ShortcutCommand.PositionFamily.allCases {
            let name = String(localized: family.title)
            for command in family.commands {
                let row = ShortcutSettingsEntry(command: command, binding: command.defaultBinding, hasOverride: false)
                XCTAssertEqual(String(localized: row.title), name)
                XCTAssertEqual(String(localized: ShortcutSettingsSections.conflictMessage(for: command, usingDefault: false)),
                               String(localized: "Already used by \(name)", table: "Settings"), command.rawValue)
                XCTAssertEqual(String(localized: ShortcutSettingsSections.conflictMessage(for: command, usingDefault: true)),
                               String(localized: "Conflicts with \(name); using the default shortcut.", table: "Settings"),
                               command.rawValue)
            }
        }
        let name = String(localized: ShortcutCommand.newWindow.title)
        XCTAssertEqual(String(localized: ShortcutSettingsSections.conflictMessage(for: .newWindow, usingDefault: false)),
                       String(localized: "Already used by \(name)", table: "Settings"))
        XCTAssertEqual(String(localized: ShortcutSettingsSections.conflictMessage(for: .newWindow, usingDefault: true)),
                       String(localized: "Conflicts with \(name); using the default shortcut.", table: "Settings"))
    }

    func testScopeHintDescribesTheEffectiveBindingRatherThanTheStoredOverride() {
        let position = ShortcutCommand.tabPosition1
        let fallback = ShortcutSettingsEntry(command: position, binding: position.defaultBinding,
                                             hasOverride: true, issue: .conflict(.showFiles))
        let scoped: [EventModifiers] = [.control, .option, .shift, [.control, .option, .shift]]
        for flags in scoped {
            let custom = ShortcutSettingsEntry(command: .showFiles, binding: .init(key: "j", modifiers: flags),
                                               hasOverride: true)
            XCTAssertTrue(custom.hasScopedShortcut)
        }
        let command = ShortcutSettingsEntry(command: .showFiles,
                                           binding: .init(key: "j", modifiers: [.command, .shift]), hasOverride: true)
        let unbound = ShortcutSettingsEntry(command: position, binding: nil, hasOverride: true)
        XCTAssertFalse(fallback.hasScopedShortcut)
        XCTAssertFalse(command.hasScopedShortcut)
        XCTAssertFalse(unbound.hasScopedShortcut)
    }

    func testRecordingPreviewsEachModifierAndChordBeforeKeyUp() throws {
        var stroke = ShortcutCaptureStroke()
        func flags(_ bits: UInt, _ code: UInt16) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(bits))
            return try XCTUnwrap(NSEvent(cgEvent: cg))
        }
        let command = NSEvent.ModifierFlags.command.rawValue
        let option = NSEvent.ModifierFlags.option.rawValue
        XCTAssertNil(stroke.receive(try flags(command | 8, 55)))
        XCTAssertEqual(stroke.previewKeycaps, ["⌘"])
        XCTAssertNil(stroke.receive(try flags(command | 24, 54)))
        XCTAssertEqual(stroke.previewKeycaps, ["⌘"])
        XCTAssertNil(stroke.receive(try flags(command | 16, 55)))
        XCTAssertEqual(stroke.previewKeycaps, ["⌘"])
        XCTAssertNil(stroke.receive(try flags(command | option | 16 | 32, 58)))
        XCTAssertEqual(stroke.previewKeycaps, ["⌥", "⌘"])
        let chordFlags = NSEvent.ModifierFlags(rawValue: command | option | 16 | 32)
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "b", code: 11, flags: chordFlags)))
        XCTAssertEqual(stroke.previewKeycaps, ["⌥", "⌘", "B"])
        XCTAssertNil(stroke.receive(try flags(command | 16, 58)))
        XCTAssertEqual(stroke.previewKeycaps, ["⌥", "⌘", "B"], "Keep the recognized chord until release")
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "b", code: 11,
            flags: NSEvent.ModifierFlags(rawValue: command | 16))),
            .binding(.init(key: "b", modifiers: [.option, .command])))
        XCTAssertEqual(stroke.previewKeycaps, ["⌘"])
        XCTAssertNil(stroke.receive(try flags(0, 54)))
        XCTAssertTrue(stroke.previewKeycaps.isEmpty)
    }

    func testNumberFamilyRecordsModifiersRegardlessOfOrdinaryKeys() throws {
        var stroke = ShortcutCaptureStroke(modifierOnly: true)
        func flags(_ bits: UInt, _ code: UInt16) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(bits))
            return try XCTUnwrap(NSEvent(cgEvent: cg))
        }
        let command = NSEvent.ModifierFlags.command.rawValue
        let option = NSEvent.ModifierFlags.option.rawValue
        let control = NSEvent.ModifierFlags.control.rawValue
        let combined = command | option | control | 8 | 16 | 32 | 1
        let expected = ShortcutBinding(key: "1", modifiers: [.command, .option, .control])
        let keys: [(String, UInt16)] = [("a", 0), ("9", 25), ("/", 44), ("]", 30)]
        for (key, code) in keys {
            XCTAssertNil(stroke.receive(try flags(command | 8, 55)))
            XCTAssertEqual(stroke.previewKeycaps, ["⌘"])
            XCTAssertNil(stroke.receive(try flags(command | 8 | 16, 54)))
            XCTAssertEqual(stroke.previewKeycaps, ["⌘"])
            XCTAssertNil(stroke.receive(try flags(command | option | 8 | 16 | 32, 58)))
            XCTAssertNil(stroke.receive(try flags(combined, 59)))
            XCTAssertEqual(stroke.previewKeycaps, ["⌃", "⌥", "⌘"])
            let active = NSEvent.ModifierFlags(rawValue: combined)
            XCTAssertNil(stroke.receive(try event(.keyDown, key: key, code: code, flags: active)))
            XCTAssertEqual(stroke.previewKeycaps, ["⌃", "⌥", "⌘"])
            XCTAssertNil(stroke.receive(try event(.keyDown, key: key, code: code, flags: active, repeats: true)))
            XCTAssertNil(stroke.receive(try flags(command | option | 8 | 16 | 32, 59)))
            XCTAssertNil(stroke.receive(try flags(command | option | 16 | 32, 55)))
            XCTAssertNil(stroke.receive(try flags(command | 16, 58)))
            XCTAssertNil(stroke.receive(try flags(command | 8 | 16, 55)))
            XCTAssertEqual(stroke.previewKeycaps, ["⌃", "⌥", "⌘"])
            XCTAssertNil(stroke.receive(try flags(command | 16, 55)))
            XCTAssertNil(stroke.receive(try flags(0, 54)))
            XCTAssertEqual(stroke.receive(try event(.keyUp, key: key, code: code)), .binding(expected))
            XCTAssertTrue(stroke.previewKeycaps.isEmpty)
        }

        XCTAssertNil(stroke.receive(try event(.keyDown, key: "a", code: 0)))
        XCTAssertNil(stroke.receive(try event(.keyUp, key: "a", code: 0)))
        XCTAssertNil(stroke.receive(try flags(command | 8, 55)))
        XCTAssertEqual(stroke.receive(try flags(0, 55)), .binding(.init(key: "1", modifiers: .command)))
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "\u{1b}", code: 53)))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: "\u{1b}", code: 53)), .cancel)
        XCTAssertNil(stroke.receive(try event(.keyDown, key: "\u{7f}", code: 51)))
        guard case .binding(let clear)? = stroke.receive(try event(.keyUp, key: "\u{7f}", code: 51)) else {
            return XCTFail("Plain Delete should unbind the entire family")
        }
        XCTAssertTrue(clear.clearsShortcutWhenRecording)
    }

    func testRecordingStartsWithTheActualHeldModifiers() throws {
        let flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 8)
        let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false))
        cg.flags = []
        let release = try XCTUnwrap(NSEvent(cgEvent: cg))

        var ordinary = ShortcutCaptureStroke(heldFlags: flags)
        XCTAssertEqual(ordinary.previewKeycaps, ["⌘"])
        XCTAssertNil(ordinary.receive(release))
        XCTAssertTrue(ordinary.previewKeycaps.isEmpty)

        var family = ShortcutCaptureStroke(modifierOnly: true, heldFlags: flags)
        XCTAssertEqual(family.previewKeycaps, ["⌘"])
        XCTAssertEqual(family.receive(release),
                       .binding(.init(key: "1", modifiers: .command)))
        XCTAssertTrue(family.previewKeycaps.isEmpty)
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

    func testAppKitArrowCanBeRecordedDespiteItsFunctionFlag() throws {
        var stroke = ShortcutCaptureStroke()
        let binding = try XCTUnwrap(ShortcutBinding(configValue: "option+command+left"))
        let arrow = String(binding.key)
        XCTAssertNil(stroke.receive(try event(.keyDown, key: arrow, code: 123, flags: [.option, .command, .function])))
        XCTAssertEqual(stroke.receive(try event(.keyUp, key: arrow, code: 123)), .binding(binding))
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

    func testBothPlainDeleteKeysClearOnlyInBindingRecorder() throws {
        let inputs: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("\u{7f}", 51, []),
            ("\u{f728}", 117, .function),
        ]
        var stroke = ShortcutCaptureStroke()
        for (character, code, flags) in inputs {
            XCTAssertNil(stroke.receive(try event(.keyDown, key: character, code: code, flags: flags)))
            XCTAssertNil(stroke.receive(try event(.keyDown, key: character, code: code, flags: flags, repeats: true)))
            guard case let .binding(plain)? = stroke.receive(try event(.keyUp, key: character, code: code)) else {
                return XCTFail("Search must still receive the recorded key, not an edit action.")
            }
            XCTAssertTrue(plain.clearsShortcutWhenRecording)
            XCTAssertNil(stroke.receive(try event(.keyDown, key: character, code: code, flags: flags.union(.command))))
            guard case let .binding(modified)? = stroke.receive(try event(.keyUp, key: character, code: code)) else {
                return XCTFail("Modified Delete must remain a normal captured key, not clear the binding.")
            }
            XCTAssertEqual(plain.key, modified.key)
            XCTAssertFalse(modified.clearsShortcutWhenRecording)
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

    func testPhysicalSpecialKeysAreCapturedWithoutACharacterTranslation() throws {
        let functions: [UInt16] = [
            122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90
        ]
        var fixtures: [(UInt16, String, NSEvent.ModifierFlags)] = [
            (123, "control+left", [.control, .function]),
            (124, "control+right", [.control, .function]),
            (125, "control+down", [.control, .function]),
            (126, "control+up", [.control, .function]),
            (115, "control+home", [.control, .function]),
            (119, "control+end", [.control, .function]),
            (116, "control+page-up", [.control, .function]),
            (121, "control+page-down", [.control, .function]),
            (114, "control+help", [.control, .function]),
            (71, "control+keypad-clear", .control),
            (36, "control+return", .control),
            (48, "control+tab", .control),
            (49, "control+space", .control),
            (53, "control+escape", .control),
            (76, "control+keypad-enter", .control),
            (67, "control+*", [.control, .numericPad]),
            (69, "control+plus", [.control, .numericPad]),
            (78, "control+-", [.control, .numericPad]),
            (75, "control+/", [.control, .numericPad]),
            (81, "control+=", [.control, .numericPad]),
            (51, "delete", []),
            (117, "delete-forward", .function),
        ]
        for (index, code) in functions.enumerated() {
            fixtures.append((code, "f\(index + 1)", .function))
        }
        for (code, wire, flags) in fixtures {
            var stroke = ShortcutCaptureStroke()
            let down = try event(.keyDown, key: "", code: code, flags: flags)
            XCTAssertNil(stroke.receive(down))
            XCTAssertEqual(stroke.receive(try event(.keyUp, key: "", code: code)),
                           .binding(try XCTUnwrap(ShortcutBinding(configValue: wire))), wire)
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

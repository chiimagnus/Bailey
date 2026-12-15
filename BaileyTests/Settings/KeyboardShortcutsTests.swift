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
        XCTAssertEqual(settings.shortcut(for: .newFile)?.keycaps, ["⌘", "N"])
        XCTAssertEqual(settings.shortcut(for: .newFolder)?.keycaps, ["⌥", "⌘", "N"])
        XCTAssertTrue(try XCTUnwrap(TOML.parse(at: configURL)).keys.allSatisfy {
            !$0.hasPrefix("shortcuts.")
        })
    }

    func testSideTogglesHaveNoDefaultAndUseExistingCustomizationAndReset() throws {
        let settings = load()
        let commands: [ShortcutCommand] = [.toggleLeftPanels, .toggleRightPanels]
        for command in commands {
            XCTAssertNil(command.defaultBinding)
            XCTAssertNil(settings.shortcut(for: command))
            XCTAssertFalse(settings.hasShortcutOverride(for: command))
            XCTAssertTrue(command.isCustomizable)
            XCTAssertEqual(command.category, .layout)
        }
        let left = try XCTUnwrap(ShortcutBinding(configValue: "control+command+["))
        let right = try XCTUnwrap(ShortcutBinding(configValue: "control+command+]"))
        try settings.setShortcut(left, for: .toggleLeftPanels)
        XCTAssertThrowsError(try settings.setShortcut(left, for: .toggleRightPanels)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.toggleLeftPanels))
        }
        try settings.setShortcut(right, for: .toggleRightPanels)
        XCTAssertEqual(load().shortcutBinding(for: .toggleLeftPanels), left)
        XCTAssertEqual(load().shortcutBinding(for: .toggleRightPanels), right)
        try settings.setShortcut(nil, for: .toggleLeftPanels)
        try settings.resetShortcut(for: .toggleRightPanels)
        for command in commands {
            XCTAssertNil(load().shortcutBinding(for: command))
            XCTAssertFalse(settings.hasShortcutOverride(for: command))
        }
        try """
        shortcuts.toggle-left-panels = "command+t"
        shortcuts.toggle-right-panels = "control+command+]"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let conflict = load()
        XCTAssertNil(conflict.shortcutBinding(for: .toggleLeftPanels))
        XCTAssertEqual(conflict.shortcutIssue(for: .toggleLeftPanels), .conflict(.newTerminal))
        XCTAssertEqual(conflict.shortcutBinding(for: .toggleRightPanels), right)
    }

    func testNativeAvailableKeysCanBeAssignedWithoutStaleReservations() throws {
        let settings = load()
        let fixtures: [(String, UInt16, NSEvent.ModifierFlags)] = [
            ("command+b", 11, .command),
            ("command+i", 34, .command),
            ("command+u", 32, .command),
            ("option+command+\\", 42, [.command, .option]),
            ("option+command+`", 50, [.command, .option]),
            ("control+command+return", 36, [.control, .command]),
            ("control+command+up", 126, [.control, .command]),
            ("control+option+command+space", 49, [.control, .option, .command]),
            ("control+option+command+escape", 53, [.control, .option, .command]),
        ]
        for (wire, code, flags) in fixtures {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            do {
                try settings.setShortcut(binding, for: .toggleLeftPanels)
            } catch {
                XCTFail("A native available chord must not be blocked: \(wire): \(error)")
                continue
            }
            XCTAssertEqual(load().shortcutBinding(for: .toggleLeftPanels), binding)
            var calls = 0
            let menu = NSHostingMenu(rootView: Button("Toggle") { calls += 1 }
                .keyboardShortcut(settings.shortcut(for: .toggleLeftPanels)))
            menu.update()
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            // On a different layout, the physical key may not produce this logical key.
            let base = event.characters(byApplyingModifiers: .command)
            if ShortcutBinding.isNamedSpecialKey(binding.key)
                || base == String(binding.key) || binding.key == .init(" ") {
                XCTAssertTrue(menu.performKeyEquivalent(with: event), wire)
                XCTAssertEqual(calls, 1, wire)
            }
        }
        try settings.resetShortcut(for: .toggleLeftPanels)
        try settings.setShortcut(nil, for: .showGit)
        let formerGit = try XCTUnwrap(ShortcutCommand.showGit.defaultBinding)
        XCTAssertNoThrow(try settings.setShortcut(formerGit, for: .toggleLeftPanels))
        XCTAssertEqual(load().shortcutBinding(for: .toggleLeftPanels), formerGit)
        XCTAssertNil(load().shortcutBinding(for: .showGit))
    }

    func testOptionCommandSlashKeysSurviveRecordingAndPersistence() throws {
        let settings = load()
        try settings.setShortcut(.init(configValue: "command+\\"), for: .toggleLeftPanels)
        try settings.setShortcut(.init(configValue: "shift+command+\\"), for: .toggleRightPanels)

        // Translate both physical punctuation keys using the actual AppKit keyboard layout.
        // A layout that does not put these symbols at the ANSI key positions needs
        // its own physical fixture; never silently count it as a passing test.
        let punctuation: [(UInt16, Character)] = [(42, "\\"), (44, "/")]
        for (code, key) in punctuation {
            let base = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            base.flags = .maskCommand
            let baseEvent = try XCTUnwrap(NSEvent(cgEvent: base))
            guard baseEvent.characters(byApplyingModifiers: .command) == String(key) else {
                throw XCTSkip("The active Command layout does not place \(key) at ANSI key \(code)")
            }
            let cases: [(UInt, EventModifiers, EventModifiers)] = [
                (0, [], []),
                (8 | 32, [.command, .option], []),
                (16 | 64, [], [.command, .option]),
                (8 | 16 | 32 | 64, [], []),
            ]
            for (bits, left, right) in cases {
                let flags = NSEvent.ModifierFlags.command.union(.option).rawValue | bits
                func event(down: Bool) throws -> NSEvent {
                    let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
                    cg.flags = CGEventFlags(rawValue: UInt64(flags))
                    return try XCTUnwrap(NSEvent(cgEvent: cg))
                }
                let down = try event(down: true)
                let expected = ShortcutBinding(key: key, modifiers: [.command, .option],
                                               left: left, right: right)
                var stroke = ShortcutCaptureStroke()
                XCTAssertNil(stroke.receive(down))
                XCTAssertEqual(stroke.previewKeycaps, expected.keycaps)
                guard case .binding(let captured)? = stroke.receive(try event(down: false)) else {
                    XCTFail("Failed to record \(expected.configValue)")
                    continue
                }
                XCTAssertEqual(captured, expected)
                try settings.setShortcut(captured, for: .toggleRightPanels)
                let restored = load()
                XCTAssertEqual(restored.shortcutBinding(for: .toggleLeftPanels), .init(configValue: "command+\\"))
                XCTAssertEqual(restored.shortcutBinding(for: .toggleRightPanels), expected)
                XCTAssertNil(restored.shortcutIssue(for: .toggleRightPanels))
                if expected.hasSideRestrictions {
                    XCTAssertEqual(restored.sidedShortcut(matching: down)?.0, .toggleRightPanels)
                    XCTAssertNil(restored.shortcut(for: .toggleRightPanels))
                } else {
                    var calls = 0
                    let menu = NSHostingMenu(rootView: Button("Toggle") { calls += 1 }
                        .keyboardShortcut(restored.shortcut(for: .toggleRightPanels)))
                    menu.update()
                    XCTAssertTrue(menu.performKeyEquivalent(with: down), expected.configValue)
                    XCTAssertEqual(calls, 1)
                }
            }
        }
    }

    func testSideQualifiedBindingsRoundTripAndMatchOnlyTheirSide() throws {
        let settings = load()
        let left = try XCTUnwrap(ShortcutBinding(configValue: "left-command+b"))
        let right = try XCTUnwrap(ShortcutBinding(configValue: "right-command+b"))
        let either = try XCTUnwrap(ShortcutBinding(configValue: "command+b"))
        XCTAssertEqual(ShortcutBinding(configValue: "left-command+right-command+b"), either)
        XCTAssertEqual(left.displayText, "L⌘B")
        XCTAssertEqual(right.displayText, "R⌘B")
        XCTAssertEqual(either.displayText, "⌘B")
        XCTAssertFalse(left.overlaps(right))
        XCTAssertTrue(either.overlaps(left) && either.overlaps(right))
        XCTAssertTrue(either.matches(left) && either.matches(right) && either.matches(either))
        XCTAssertFalse(left.matches(either) || right.matches(either) || left.matches(right))
        XCTAssertNil(ShortcutBinding(configValue: "command+left-command+b"))
        XCTAssertNil(ShortcutBinding(configValue: "right-command+right-command+b"))
        try settings.setShortcut(left, for: .toggleLeftPanels)
        try settings.setShortcut(right, for: .toggleRightPanels)
        let restored = load()
        XCTAssertEqual(restored.shortcutBinding(for: .toggleLeftPanels), left)
        XCTAssertEqual(restored.shortcutBinding(for: .toggleRightPanels), right)
        XCTAssertNil(restored.shortcut(for: .toggleLeftPanels, allowingScopedOverrides: true))
        XCTAssertThrowsError(try settings.setShortcut(either, for: .toggleLeftPanels)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.toggleRightPanels))
        }
        for (bits, expected) in ([(UInt(8), ShortcutCommand.toggleLeftPanels),
                                 (UInt(16), ShortcutCommand.toggleRightPanels),
                                 (UInt(24), nil), (UInt(0), nil)] as [(UInt, ShortcutCommand?)]) {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 11, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(NSEvent.ModifierFlags.command.rawValue | bits))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            XCTAssertEqual(restored.sidedShortcut(matching: event)?.0, expected)
            if case .binding(let captured) = ShortcutCaptureStroke.input(for: event) {
                XCTAssertEqual(captured, bits == 8 ? left : bits == 16 ? right : either)
            } else { XCTFail("Expected a recorded chord") }
        }
        try settings.setShortcut(nil, for: .toggleRightPanels)
        try settings.setShortcut(either, for: .toggleLeftPanels)
        XCTAssertEqual(settings.shortcutBinding(for: .toggleLeftPanels), either)
        XCTAssertNotNil(settings.shortcut(for: .toggleLeftPanels))
    }

    func testSideAwareDispatchUsesCurrentWindowAndRealDockState() throws {
        let settings = load()
        let application = WorkspaceApplication()
        let presentation = MainMenuPresentation()
        let root = directory.appendingPathComponent("First")
        let otherRoot = directory.appendingPathComponent("Second")
        for folder in [root, otherRoot] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "document".write(to: folder.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        }
        let first = application.makeWindow()
        let second = application.makeWindow()
        let windows = [first, second].map { owner -> NSWindow in
            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 700, height: 500),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            owner.attach(to: window)
            return window
        }
        defer {
            first.windowClosed()
            second.windowClosed()
            windows.forEach { $0.close() }
        }
        first.addLocalFolders([root])
        second.addLocalFolders([otherRoot])
        first.openFile(root.appendingPathComponent("readme.txt").path)
        second.openFile(otherRoot.appendingPathComponent("readme.txt").path)
        let project = try XCTUnwrap(first.selectedProject)
        let otherProject = try XCTUnwrap(second.selectedProject)
        let left = project.dock.root.sideGroups(.left)
        let right = project.dock.root.sideGroups(.right)
        XCTAssertFalse(left.isEmpty)
        XCTAssertFalse(right.isEmpty)

        try settings.setShortcut(.init(configValue: "left-command+b"), for: .toggleLeftPanels)
        try settings.setShortcut(.init(configValue: "right-command+b"), for: .toggleRightPanels)
        func press(_ bits: UInt, in window: NSWindow, modifier: NSEvent.ModifierFlags = .command) throws -> Bool {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 11, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(modifier.rawValue | bits))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            return presentation.performSidedShortcut(event, settings: settings, application: application, in: window)
        }
        XCTAssertTrue(try press(8, in: windows[0]))
        XCTAssertEqual(project.dock.hiddenGroupIDs, left)
        XCTAssertTrue(otherProject.dock.hiddenGroupIDs.isEmpty)
        XCTAssertTrue(try press(16, in: windows[0]))
        XCTAssertEqual(project.dock.hiddenGroupIDs, left.union(right))
        XCTAssertFalse(try press(24, in: windows[0]))
        XCTAssertFalse(try press(0, in: windows[0]))
        XCTAssertEqual(project.dock.hiddenGroupIDs, left.union(right))

        // No tracked menu or cached first-window command may receive a key
        // when a different actual workspace window receives the event.
        presentation.beginTracking(project: project, projects: [project], windowID: first.settingsIdentity)
        XCTAssertFalse(try press(8, in: windows[0]))
        presentation.endTracking()
        XCTAssertTrue(try press(8, in: windows[1]))
        XCTAssertEqual(otherProject.dock.hiddenGroupIDs, otherProject.dock.root.sideGroups(.left))
        XCTAssertEqual(project.dock.hiddenGroupIDs, left.union(right))
        XCTAssertTrue(try press(16, in: windows[0]))
        XCTAssertEqual(project.dock.hiddenGroupIDs, left)

        // Non-Command overrides must still respect the real scoped tree responder.
        try settings.setShortcut(.init(configValue: "left-control+b"), for: .toggleRightPanels)
        let content = try XCTUnwrap(windows[0].contentView)
        let tree = TreeKeyboardView()
        let editor = NSTextField(string: "")
        content.addSubview(tree)
        content.addSubview(editor)
        let keyboard = TreeKeyboardOwner()
        keyboard.view = tree
        presentation.updateShortcutFocus(in: windows[0], keyboardOwner: keyboard, reopenOwner: nil)
        XCTAssertTrue(windows[0].makeFirstResponder(editor))
        XCTAssertFalse(try press(1, in: windows[0], modifier: .control))
        XCTAssertTrue(windows[0].makeFirstResponder(tree))
        XCTAssertFalse(try press(1, in: windows[1], modifier: .control))
        XCTAssertTrue(try press(1, in: windows[0], modifier: .control))
        XCTAssertEqual(project.dock.hiddenGroupIDs, left.union(right))
    }

    func testProjectPositionShortcutPreservesTabsAndNestedDisclosure() async throws {
        try "shortcuts.project-positions = \"left-option+command\"".write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        let shared = AppSettings.shared
        let original = (shared.filesProjectCollapseScope,
                        shared.filesAutoExpandSelectedProject, shared.filesToggleCurrentProjectOnRepeat)
        defer {
            (shared.filesProjectCollapseScope,
             shared.filesAutoExpandSelectedProject, shared.filesToggleCurrentProjectOnRepeat) = original
        }
        shared.filesProjectCollapseScope = .previous
        shared.filesAutoExpandSelectedProject = true
        shared.filesToggleCurrentProjectOnRepeat = true
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 700, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        defer { manager.windowClosed(); window.close() }
        let roots = ["Alpha", "Bravo"].map { directory.appendingPathComponent($0) }
        for root in roots {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("nested"),
                                                    withIntermediateDirectories: true)
            try "document".write(to: root.appendingPathComponent("nested/readme.txt"),
                                 atomically: true, encoding: .utf8)
        }
        manager.addLocalFolders(roots)
        let projects = manager.displayedProjects
        XCTAssertEqual(projects.count, 2)
        let first = projects[0], second = projects[1]
        manager.selectProject(id: first.id)
        let synced = await first.syncFiles(isCurrent: { true })
        XCTAssertNotNil(synced)
        let folder = try XCTUnwrap(first.fileTree.items.first { $0.isDirectory })
        await first.fileTree.toggle(folder)
        XCTAssertTrue(first.fileTree.isExpanded(folder))
        manager.openFile(roots[0].appendingPathComponent("nested/readme.txt").path)
        let tabs = first.tabs.map(\.id)
        let selectedTab = first.selectedTabID
        XCTAssertFalse(tabs.isEmpty)

        let presentation = MainMenuPresentation()
        func press(_ key: UInt16) throws -> Bool {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(NSEvent.ModifierFlags.command.rawValue
                | NSEvent.ModifierFlags.option.rawValue | 32))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            return presentation.performSidedShortcut(event, settings: settings, application: application, in: window)
        }
        XCTAssertTrue(try press(18))
        XCTAssertEqual(manager.selectedProjectID, first.id)
        XCTAssertEqual(first.filesRootExpanded, false)
        XCTAssertTrue(first.fileTree.isExpanded(folder))
        XCTAssertEqual(first.tabs.map(\.id), tabs)
        XCTAssertEqual(first.selectedTabID, selectedTab)
        XCTAssertTrue(try press(18))
        XCTAssertEqual(first.filesRootExpanded, true)
        XCTAssertTrue(first.fileTree.isExpanded(folder))
        shared.filesAutoExpandSelectedProject = false
        second.filesRootExpanded = false
        XCTAssertTrue(try press(19))
        XCTAssertEqual(manager.selectedProjectID, second.id)
        XCTAssertEqual(first.filesRootExpanded, false)
        XCTAssertEqual(second.filesRootExpanded, false)
        XCTAssertTrue(try press(19))
        XCTAssertEqual(second.filesRootExpanded, true)
        shared.filesToggleCurrentProjectOnRepeat = false
        XCTAssertTrue(try press(19))
        XCTAssertEqual(second.filesRootExpanded, true)
        XCTAssertFalse(try press(20))
        XCTAssertEqual(manager.selectedProjectID, second.id)
    }

    func testEachModifierCanBeQualifiedIndependently() throws {
        let cases: [(String, EventModifiers, NSEvent.ModifierFlags, UInt, UInt)] = [
            ("command", .command, .command, 8, 16),
            ("option", .option, .option, 32, 64),
            ("shift", .shift, .shift, 2, 4),
            ("control", .control, .control, 1, 8192),
        ]
        for (name, semantic, flag, left, right) in cases {
            for (bits, prefix) in [(left, "left-"), (right, "right-"), (left | right, ""), (0, "")] {
                let binding = ShortcutBinding(key: "b", modifiers: semantic,
                                              eventFlags: NSEvent.ModifierFlags(rawValue: flag.rawValue | bits))
                XCTAssertEqual(binding.configValue, prefix + name + "+b")
                XCTAssertEqual(ShortcutBinding(configValue: binding.configValue), binding)
            }
        }
        let mixed = try XCTUnwrap(ShortcutBinding(configValue: "left-control+right-option+left-shift+right-command+b"))
        XCTAssertEqual(mixed.keycaps, ["L⌃", "R⌥", "L⇧", "R⌘", "B"])
    }

    func testAdditionalUnboundCommandsUseExistingSettingsAndConflictResolution() throws {
        let settings = load()
        let commands: [(ShortcutCommand, ShortcutCommand.Category)] = [
            (.toggleExcludedFiles, .files), (.addSSHItems, .project),
            (.closeProject, .project), (.newBrowserTab, .browser), (.stopLoading, .browser),
            (.openInDefaultBrowser, .browser)
        ]
        let binding = try XCTUnwrap(ShortcutBinding(configValue: "control+command+j"))
        let occupied = try XCTUnwrap(ShortcutCommand.newTerminal.defaultBinding)
        for (command, category) in commands {
            let entry = try XCTUnwrap(ShortcutSettingsEntry.entries(in: settings).first { $0.command == command })
            XCTAssertEqual(entry.category, category)
            XCTAssertNil(command.defaultBinding)
            XCTAssertNil(entry.binding)
            XCTAssertFalse(entry.hasOverride)
            XCTAssertThrowsError(try settings.setShortcut(occupied, for: command)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newTerminal))
            }
            try settings.setShortcut(binding, for: command)
            XCTAssertEqual(load().shortcutBinding(for: command), binding)
            XCTAssertEqual(load().shortcut(for: command)?.keycaps, ["⌃", "⌘", "J"])
            try settings.resetShortcut(for: command)
            XCTAssertNil(load().shortcutBinding(for: command))
            XCTAssertFalse(load().hasShortcutOverride(for: command))
        }
        for command in [ShortcutCommand.stopLoading, .openInDefaultBrowser] {
            XCTAssertThrowsError(try settings.setShortcut(.init(key: "j", modifiers: .control), for: command)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupportedModifiers)
            }
        }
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
            try settings.setShortcut(binding, for: .newWindow)
            XCTAssertEqual(load().shortcutBinding(for: .newWindow), binding, wire)
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-window"]?.string, wire)
            XCTAssertEqual(settings.shortcut(for: .newWindow)?.key.character,
                           binding.modifiers.contains(.command) ? binding.key : nil, wire)
            XCTAssertEqual(settings.shortcut(for: .newWindow, allowingScopedOverrides: true)?.key.character,
                           binding.key, wire)
        }
    }

    func testFunctionKeysAndKeypadMultiplyCanBeAssignedWithoutStealingTextInput() throws {
        let settings = load()
        for wire in ["f8", "f20", "control+*", "control+help"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            try settings.setShortcut(binding, for: .newWindow)
            XCTAssertEqual(load().shortcutBinding(for: .newWindow), binding, wire)
            XCTAssertNil(settings.shortcut(for: .newWindow), wire)
            XCTAssertEqual(settings.shortcut(for: .newWindow, allowingScopedOverrides: true)?.key.character,
                           binding.key, wire)
        }
        XCTAssertThrowsError(try settings.setShortcut(ShortcutBinding(configValue: "f8"), for: .reloadPage)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .unsupportedModifiers)
        }
    }

    func testSavedControlOnlyBindingRecoversWithoutRewritingConfiguration() throws {
        let bytes = Data("""
        # This assignment was saved before Control-only support.
        shortcuts.new-window = "control+e"
        shortcuts.add-projects = false
        """.utf8)
        try bytes.write(to: configURL)
        let settings = load()
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), ShortcutBinding(configValue: "control+e"))
        XCTAssertNil(settings.shortcutBinding(for: .addProjects))
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
    }

    func testBareKeysAndNonCommandInputOnlyActionsAreRejectedWithoutWriting() throws {
        let settings = load()
        let original = try Data(contentsOf: configURL)
        for wire in ["j", "0"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newWindow), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupportedModifiers, wire)
            }
        }
        let inputCommands: [ShortcutCommand] = [.clearTerminal, .focusAddressBar, .reloadPage]
        for command in inputCommands {
            for wire in ["control+0", "option+2", "shift+j", "control+option+shift+j"] {
                let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
                XCTAssertThrowsError(try settings.setShortcut(binding, for: command), "\(command.rawValue): \(wire)") {
                    XCTAssertEqual($0 as? ShortcutBindingError, .unsupportedModifiers)
                }
            }
        }
        XCTAssertThrowsError(try settings.setShortcut(ShortcutBinding(configValue: "option+left"), for: .newWindow)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved)
        }
        XCTAssertThrowsError(try settings.setShortcut(ShortcutBinding(configValue: "control+tab"), for: .newWindow)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved, "The built-in recent-tab shortcut still owns Ctrl-Tab.")
        }
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), ShortcutCommand.newWindow.defaultBinding)
    }

    func testOnlyCurrentShortcutConfigurationKeysAreLoadedAndSaved() throws {
        let families = ShortcutCommand.PositionFamily.allCases
        let obsolete = families.flatMap(\.commands).map {
            "shortcuts.\($0.rawValue) = false"
        }.joined(separator: "\n")
        let source = obsolete + "\n" + """
        shortcuts.new-window = "control+command+j"
        shortcuts.future-command = ["unused"]
        shortcuts.new-file = false
        """
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
        for family in families {
            for command in family.commands {
                XCTAssertEqual(settings.shortcutBinding(for: command), command.defaultBinding)
                XCTAssertFalse(settings.hasShortcutOverride(for: command))
                XCTAssertNil(settings.shortcutIssue(for: command))
            }
        }
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), .init(configValue: "control+command+j"))
        XCTAssertEqual(settings.shortcutBinding(for: .newFile), ShortcutCommand.newFile.defaultBinding)

        try settings.setShortcut(.init(configValue: "control+command+a"), for: .tabPosition1)
        let stored = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(stored["shortcuts.tab-positions"]?.string, "control+command")
        XCTAssertNil(stored["shortcuts.future-command"])
        XCTAssertNil(stored["shortcuts.new-file"])
        let restored = load()
        for family in families {
            for command in family.commands {
                XCTAssertNil(stored["shortcuts.\(command.rawValue)"])
                let expected = family == .tab
                    ? ShortcutBinding(key: Character(command.positionLabel), modifiers: [.control, .command])
                    : command.defaultBinding
                XCTAssertEqual(restored.shortcutBinding(for: command), expected)
            }
        }
    }

    func testCurrentOverridesLoadWithoutRewritingAndInvalidValuesFallBack() throws {
        let original = Data("""
        # Keep my shortcut choices for later review.
        shortcuts.new-window = "shift+j"
        shortcuts.tab-positions = "option"
        shortcuts.show-files = "control+command+u"
        shortcuts.add-projects = false
        shortcuts.show-git = "b"
        shortcuts.reload-page = "option+f"
        """.utf8)
        try original.write(to: configURL)
        let settings = load()
        XCTAssertEqual(try Data(contentsOf: configURL), original)
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), ShortcutBinding(configValue: "shift+j"))
        XCTAssertEqual(settings.shortcutBinding(for: .tabPosition1), ShortcutBinding(configValue: "option+1"))
        XCTAssertNil(settings.shortcut(for: .tabPosition1))
        XCTAssertEqual(settings.shortcut(for: .showFiles)?.keycaps, ["⌃", "⌘", "U"])
        XCTAssertEqual(settings.shortcutBinding(for: .showGit), ShortcutCommand.showGit.defaultBinding)
        XCTAssertEqual(settings.shortcutBinding(for: .reloadPage), ShortcutCommand.reloadPage.defaultBinding)
        XCTAssertNil(settings.shortcutBinding(for: .addProjects))
        XCTAssertTrue(settings.hasShortcutOverride(for: .newWindow))
        XCTAssertTrue(settings.hasShortcutOverride(for: .tabPosition1))
        let entries = ShortcutSettingsEntry.entries(in: settings)
        let file = try XCTUnwrap(entries.first { $0.command == .newWindow })
        let tab = try XCTUnwrap(entries.first { $0.command == .tabPosition1 })
        XCTAssertNil(file.issue)
        XCTAssertNil(tab.issue)
        XCTAssertEqual(tab.keycaps, ["⌥", "1–9"])
        XCTAssertEqual(try XCTUnwrap(entries.first { $0.command == .showGit }).issue, .unsupportedModifiers)
        XCTAssertEqual(try XCTUnwrap(entries.first { $0.command == .reloadPage }).issue, .unsupportedModifiers)
        XCTAssertNil(try XCTUnwrap(entries.first { $0.command == .addProjects }).issue)
        var search = ShortcutSettingsSearch()
        search.keyQuery = try XCTUnwrap(ShortcutBinding(configValue: "shift+j"))
        XCTAssertTrue(search.includes(file))
        search.keyQuery = ShortcutCommand.tabPosition1.defaultBinding
        XCTAssertFalse(search.includes(tab))
        search.keyQuery = .init(configValue: "option+2")
        XCTAssertTrue(search.includes(tab))
        search.keyQuery = ShortcutCommand.tabPosition9.defaultBinding
        XCTAssertFalse(search.includes(tab))
        for digit in "123456789" {
            search.keyQuery = .init(key: digit, modifiers: .option)
            XCTAssertTrue(search.includes(tab))
            XCTAssertTrue(tab.matches("⌥\(digit)"))
        }
        search.keyQuery = .init(key: "0", modifiers: .option)
        XCTAssertFalse(search.includes(tab))
        search.keyQuery = .init(key: "j", modifiers: .option)
        XCTAssertFalse(search.includes(tab))

        try settings.setShortcut(.init(key: "j", modifiers: [.shift, .command]), for: .showFiles)
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-window"]?.string, "shift+j")
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.tab-positions"]?.string, "option")
        XCTAssertEqual(load().shortcut(for: .showFiles)?.keycaps, ["⇧", "⌘", "J"])
        try settings.setShortcut(.init(configValue: "control+command+a"), for: .tabPosition1)
        XCTAssertNil(TOML.parse(at: configURL)?["shortcuts.tab-position-1"])
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.tab-positions"]?.string, "control+command")
        XCTAssertEqual(try XCTUnwrap(ShortcutSettingsEntry.entries(in: load()).first { $0.command == .tabPosition1 }).keycaps, ["⌃", "⌘", "1–9"])
    }

    func testApplyNotifiesAndReloadsFromDiskWhilePreservingOtherPreferences() throws {
        try """
        editor.font-size = 19
        [shortcuts]
        show-git = ["alpha", 3, [false, "beta"]]
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        let change = expectation(description: "The effective read for native menus is observable")
        withObservationTracking({
            _ = settings.shortcut(for: .newWindow)
        }, onChange: { change.fulfill() })
        let replaced = ShortcutBinding(key: "U", modifiers: [.command, .control])
        try settings.setShortcut(replaced, for: .newWindow)
        wait(for: [change], timeout: 1)
        XCTAssertTrue(settings.hasShortcutOverride(for: .newWindow))
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), replaced)
        XCTAssertEqual(settings.shortcut(for: .newWindow)?.key.character, "u")
        XCTAssertEqual(settings.shortcut(for: .newWindow)?.modifiers, [.control, .command])
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow)?.displayText, "⌃⌘U")
        XCTAssertEqual(load().shortcutBinding(for: .newWindow), replaced)
        XCTAssertEqual(load().shortcut(for: .showFiles)?.keycaps, ["⇧", "⌘", "E"])
        XCTAssertEqual(load().editorFontSize, 19)
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-window"]?.string, "control+command+u")
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.show-git"],
                       .array([.string("alpha"), .number(3), .array([.bool(false), .string("beta")])]))
        XCTAssertEqual(load().shortcutIssue(for: .showGit), .unsupported)

        settings.editorFontSize = 20
        XCTAssertEqual(load().shortcutBinding(for: .newWindow), replaced)
        XCTAssertEqual(load().editorFontSize, 20)
    }

    func testClearOneRestoresDefaultButUnbindAndUnsetAreDistinctAcrossReload() throws {
        let settings = load()
        let replacement = ShortcutBinding(key: "z", modifiers: [.control, .command])
        try settings.setShortcut(nil, for: .newWindow)
        try settings.setShortcut(replacement, for: .showFiles)
        XCTAssertNil(settings.shortcut(for: .newWindow))
        XCTAssertNil(load().shortcut(for: .newWindow))
        XCTAssertTrue(load().hasShortcutOverride(for: .newWindow))
        XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-window"]?.bool, false)

        try settings.resetShortcut(for: .newWindow)
        XCTAssertFalse(load().hasShortcutOverride(for: .newWindow))
        XCTAssertEqual(load().shortcut(for: .newWindow)?.keycaps, ["⇧", "⌘", "N"])
        XCTAssertNil(TOML.parse(at: configURL)?["shortcuts.new-window"])
        XCTAssertEqual(load().shortcutBinding(for: .showFiles), replacement)
    }

    func testLiveConflictAndUnavailableChordsDoNotWriteOrChangeWorkingBindings() throws {
        let settings = load()
        let occupied = ShortcutBinding(key: "a", modifiers: [.command, .control])
        try settings.setShortcut(occupied, for: .newWindow)
        let bytes = try Data(contentsOf: configURL)
        XCTAssertThrowsError(try settings.setShortcut(occupied, for: .showFiles)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newWindow))
        }
        try settings.resetShortcut(for: .newWindow)
        XCTAssertThrowsError(try settings.setShortcut(ShortcutCommand.newWindow.defaultBinding, for: .showFiles)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newWindow))
        }
        try settings.setShortcut(occupied, for: .newWindow)
        XCTAssertThrowsError(try settings.setShortcut(.init(key: "p", modifiers: .command), for: .showFiles)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.commandPalette))
        }
        for invalid in [
            ShortcutBinding(key: "u", modifiers: [.command, .control, .numericPad]),
            ShortcutBinding(key: "\u{E000}", modifiers: [.command, .control]),
        ] {
            XCTAssertThrowsError(try settings.setShortcut(invalid, for: .showFiles)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupported)
            }
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), occupied)
        XCTAssertEqual(settings.shortcutBinding(for: .showFiles), ShortcutCommand.showFiles.defaultBinding)

        try settings.setShortcut(nil, for: .newWindow)
        try settings.setShortcut(occupied, for: .showFiles)
        XCTAssertNil(load().shortcutBinding(for: .newWindow))
        XCTAssertEqual(load().shortcutBinding(for: .showFiles), occupied)
    }

    func testBadHandEditsFallbackIndependentlyAndKeepTheParseableSource() throws {
        for invalid in ["true", "42", "[]", "\"n\"", "\"shift+u+u\"", "\"control+control+command+u\"", "\"control+command+uu\"", "\"command+control+\""] {
            let contents = """
            shortcuts.new-window = \(invalid)
            shortcuts.show-files = "command+control+X"
            """
            try contents.write(to: configURL, atomically: true, encoding: .utf8)
            let settings = load()
            XCTAssertEqual(settings.shortcutBinding(for: .newWindow), ShortcutCommand.newWindow.defaultBinding, invalid)
            XCTAssertEqual(settings.shortcut(for: .showFiles)?.keycaps, ["⌃", "⌘", "X"], invalid)
            XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), contents)
            let original = TOML.parse(at: configURL)?["shortcuts.new-window"]
            settings.editorFontSize = 21
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-window"], original)
        }
    }

    func testEveryRejectedOverrideReportsTheSameValidationIssueAsTheRecorder() throws {
        let fixtures: [(String, ShortcutBindingError)] = [
            ("true", .unsupported), ("42", .unsupported), ("[]", .unsupported),
            (#""command+c""#, .reserved), (#""command+!""#, .unsupported),
            (#""j""#, .unsupportedModifiers), (#""command+t""#, .conflict(.newTerminal)),
        ]
        for (raw, issue) in fixtures {
            let source = "shortcuts.toggle-left-panels = \(raw)\n"
            try source.write(to: configURL, atomically: true, encoding: .utf8)
            let settings = load()
            XCTAssertNil(settings.shortcutBinding(for: .toggleLeftPanels), raw)
            XCTAssertEqual(settings.shortcutIssue(for: .toggleLeftPanels), issue, raw)
            XCTAssertEqual(ShortcutSettingsEntry.entries(in: settings)
                .first { $0.command == .toggleLeftPanels }?.issue, issue, raw)
            XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
        }
    }

    func testConflictingHandEditsFallbackForBothAndCanBeRepaired() throws {
        try """
        shortcuts.new-window = "control+command+x"
        shortcuts.show-files = "command+control+X"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), ShortcutCommand.newWindow.defaultBinding)
        XCTAssertEqual(settings.shortcutBinding(for: .showFiles), ShortcutCommand.showFiles.defaultBinding)
        XCTAssertEqual(settings.shortcutIssue(for: .newWindow), .conflict(.showFiles))
        XCTAssertEqual(settings.shortcutIssue(for: .showFiles), .conflict(.newWindow))
        try settings.resetShortcut(for: .newWindow)
        XCTAssertNil(settings.shortcutIssue(for: .showFiles))
        XCTAssertEqual(settings.shortcut(for: .showFiles)?.keycaps, ["⌃", "⌘", "X"])
        XCTAssertEqual(load().shortcut(for: .showFiles)?.keycaps, ["⌃", "⌘", "X"])
        XCTAssertNil(TOML.parse(at: configURL)?["shortcuts.new-window"])
    }

    func testFailedWriteDoesNotPublishOrReplacePreviousBytes() throws {
        let settings = load()
        let replacement = ShortcutBinding(key: "z", modifiers: [.control, .command])
        try settings.setShortcut(replacement, for: .newWindow)
        let saved = directory.appendingPathComponent("previous.toml")
        try FileManager.default.moveItem(at: configURL, to: saved)
        let bytes = try Data(contentsOf: saved)
        try FileManager.default.createDirectory(at: configURL, withIntermediateDirectories: false)
        let unexpected = expectation(description: "A failed write must not invalidate menu reads")
        unexpected.isInverted = true
        withObservationTracking({
            _ = settings.shortcut(for: .newWindow)
        }, onChange: { unexpected.fulfill() })
        XCTAssertThrowsError(try settings.resetShortcut(for: .newWindow))
        XCTAssertThrowsError(try settings.setShortcut(nil, for: .newWindow))
        wait(for: [unexpected], timeout: 0.05)
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), replacement)
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testNativeMenuUsesCustomKeyEquivalentAndUnboundItemRemainsClickable() throws {
        let settings = load()
        try settings.setShortcut(.init(key: "i", modifiers: [.control, .command]), for: .newWindow)
        try settings.setShortcut(nil, for: .showFiles)
        let menu = NSHostingMenu(rootView: VStack {
            Button("New Window", action: {}).keyboardShortcut(settings.shortcut(for: .newWindow))
            Button("Files", action: {}).keyboardShortcut(settings.shortcut(for: .showFiles))
        })
        menu.update()
        let newFile = try XCTUnwrap(menu.items.first { $0.title == "New Window" })
        let newFolder = try XCTUnwrap(menu.items.first { $0.title == "Files" })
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

    func testHistoricalFinderMenuRetainsTheFixedLocalBinding() throws {
        let legacy = #"shortcuts.reveal-in-finder = false"#
        try legacy.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        let title = String(localized: "Reveal in Finder", table: "Interface")
        var reveals = 0
        func makeMenu(isLocal: Bool) -> NSMenu {
            let menu = NSHostingMenu(rootView: HistoricalWorkingFileAction.pathMenu(
                isLocal: isLocal, settings: settings
            ) { action in
                if case .revealInFinder = action { reveals += 1 }
            })
            menu.update()
            return menu
        }
        let menu = makeMenu(isLocal: true)
        let item = try XCTUnwrap(menu.items.first { $0.title == title })
        XCTAssertEqual(item.keyEquivalent, "r")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option])
        XCTAssertFalse(makeMenu(isLocal: false).items.contains { $0.title == title })
        XCTAssertTrue(menu.performKeyEquivalent(with: try keyDown("r", modifiers: [.command, .option], keyCode: 15)))
        XCTAssertFalse(menu.performKeyEquivalent(with: try keyDown("r", modifiers: .command, keyCode: 15)))
        XCTAssertEqual(reveals, 1)
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), legacy)
    }

    private func keyDown(_ character: String, modifiers: NSEvent.ModifierFlags, keyCode: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: keyCode
        ))
    }

    func testFixedCommandsIgnoreOldOverridesAndKeepOwnership() throws {
        let fixed: [ShortcutCommand] = [
            .copyAbsolutePath, .copyRelativePath, .moveFilesHere, .deselect,
            .newFile, .newFolder, .openFile, .revealInFinder, .saveFile, .find, .settings,
        ]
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

        let conflicting = "shortcuts.new-file = false\nshortcuts.new-terminal = \"command+n\"\n"
        try conflicting.write(to: configURL, atomically: true, encoding: .utf8)
        let conflict = load()
        XCTAssertEqual(conflict.shortcutBinding(for: .newFile), ShortcutCommand.newFile.defaultBinding)
        XCTAssertEqual(conflict.shortcutBinding(for: .newTerminal), ShortcutCommand.newTerminal.defaultBinding)
        XCTAssertEqual(conflict.shortcutIssue(for: .newTerminal), .conflict(.newFile))
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), conflicting)
    }

    func testEveryCurrentlyAvailableLetterRoundTripsAsALogicalKey() throws {
        let settings = load()
        for key in "abceghijklmnoprstuvwxyz" {
            let binding = ShortcutBinding(key: key, modifiers: [.command, .control])
            try settings.setShortcut(binding, for: .newWindow)
            XCTAssertEqual(load().shortcutBinding(for: .newWindow), binding, String(key))
        }
    }

    func testOrdinaryCommandCatalogPreservesUniqueNativeDefaults() throws {
        let settings = load()
        let evidence: [(ShortcutCommand, Character, EventModifiers)] = [
            (.settings, ",", .command), (.saveFile, "s", .command),
            (.find, "f", .command), (.commandPalette, "p", .command),
            (.restoreClosedItem, "t", [.shift, .command]),
            (.addProjects, "a", [.shift, .command]),
            (.nextProject, "]", [.option, .command]), (.previousProject, "[", [.option, .command]),
            (.nextTab, "]", .command), (.previousTab, "[", .command),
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
            (.space, .control), (.project, [.option, .command]), (.tab, .command),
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
        XCTAssertEqual(Set(nativeDefaults.map(\.0)), Set(ShortcutCommand.allCases.filter { $0.defaultBinding != nil }))
        XCTAssertEqual(Set(ShortcutCommand.allCases.map(\.category)), Set(ShortcutCommand.Category.allCases))
        XCTAssertEqual(Set(ShortcutCommand.allCases.compactMap { $0.defaultBinding?.configValue }).count,
                       nativeDefaults.count)

        for (command, key, modifiers) in nativeDefaults {
            let shortcut = try XCTUnwrap(settings.shortcut(for: command))
            XCTAssertEqual(shortcut.key.character, key, command.rawValue)
            XCTAssertEqual(shortcut.modifiers, modifiers, command.rawValue)
            XCTAssertEqual(ShortcutBinding(configValue: try XCTUnwrap(command.defaultBinding).configValue), command.defaultBinding,
                           "Default punctuation and arrow keys must preserve their semantic key: \(command.rawValue)")
        }
    }

    func testAdjacentSpaceShortcutsAreOptionalAndCanBeCustomizedAndReset() throws {
        let settings = load()
        for (command, key) in [(ShortcutCommand.nextSpace, "right"), (.previousSpace, "left")] {
            XCTAssertNil(command.defaultBinding)
            XCTAssertNil(settings.shortcutBinding(for: command))
            XCTAssertFalse(settings.hasShortcutOverride(for: command))
            let binding = try XCTUnwrap(ShortcutBinding(configValue: "option+command+" + key))
            try settings.setShortcut(binding, for: command)
            XCTAssertEqual(load().shortcutBinding(for: command), binding)
            XCTAssertTrue(settings.hasShortcutOverride(for: command))
            try settings.resetShortcut(for: command)
            XCTAssertNil(load().shortcutBinding(for: command))
            XCTAssertFalse(settings.hasShortcutOverride(for: command))
        }
        let rows = ShortcutSettingsEntry.entries(in: settings)
        for command in [ShortcutCommand.nextSpace, .previousSpace] {
            let row = try XCTUnwrap(rows.first { $0.command == command })
            XCTAssertNil(row.binding)
            XCTAssertFalse(row.hasOverride)
        }
    }

    func testNumberFamilyConfigurationAndSettingsRowsAreAtomic() throws {
        try """
        shortcuts.tab-positions = "control+command"
        shortcuts.project-positions = "left-option+command"
        shortcuts.space-positions = false
        shortcuts.next-space = "control+command+a"
        shortcuts.previous-space = "control+command+b"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        for index in 0..<9 {
            let number = index + 1
            let tab = try XCTUnwrap(ShortcutCommand.PositionFamily.tab.command(at: index))
            let project = try XCTUnwrap(ShortcutCommand.PositionFamily.project.command(at: index))
            let space = try XCTUnwrap(ShortcutCommand.PositionFamily.space.command(at: index))
            XCTAssertEqual(settings.shortcutBinding(for: tab), .init(configValue: "control+command+\(number)"))
            XCTAssertEqual(settings.shortcutBinding(for: project), .init(configValue: "left-option+command+\(number)"))
            XCTAssertNil(settings.shortcutBinding(for: space))
        }
        let rows = ShortcutSettingsEntry.entries(in: settings)
        XCTAssertEqual(rows.filter { $0.command.category == .tabs }.count, 4)
        XCTAssertEqual(rows.filter { $0.command.category == .space }.count, 3)
        XCTAssertEqual(rows.filter { $0.command.category == .project }.count, 6)
        let tab = try XCTUnwrap(rows.first { $0.command == .tabPosition1 })
        XCTAssertEqual(tab.keycaps, ["⌃", "⌘", "1–9"])
        var search = ShortcutSettingsSearch()
        search.keyQuery = .init(configValue: "control+command+9")
        XCTAssertTrue(search.includes(tab))

        try settings.setShortcut(.init(configValue: "control+command+a"), for: .tabPosition1)
        try settings.resetShortcut(for: .projectPosition1)
        let restored = load()
        for index in 0..<9 {
            XCTAssertEqual(restored.positionShortcut(.tab, at: index)?.modifiers, [.control, .command])
            XCTAssertEqual(restored.positionShortcut(.project, at: index)?.modifiers, [.option, .command])
            XCTAssertNil(restored.positionShortcut(.space, at: index))
        }
        let stored = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(stored["shortcuts.tab-positions"]?.string, "control+command")
        XCTAssertNil(stored["shortcuts.project-positions"])
        XCTAssertEqual(stored["shortcuts.space-positions"]?.bool, false)
        XCTAssertEqual(stored["shortcuts.next-space"]?.string, "control+command+a")
        XCTAssertEqual(stored["shortcuts.previous-space"]?.string, "control+command+b")
        XCTAssertFalse(stored.keys.contains { $0.contains("-position-") })
    }

    func testNumberFamilyRejectsEntireChangeWhenAnyDigitConflictsOrIsReserved() throws {
        let settings = load()
        let family = ShortcutCommand.PositionFamily.tab
        try settings.setShortcut(.init(configValue: "control+command+9"), for: .newWindow)
        let before = try Data(contentsOf: configURL)
        XCTAssertThrowsError(try settings.setShortcut(.init(configValue: "control+command+a"), for: .tabPosition1)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newWindow))
        }
        XCTAssertThrowsError(try settings.setShortcut(.init(configValue: "shift+command+a"), for: .tabPosition1)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved)
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)
        for command in family.commands {
            XCTAssertEqual(settings.shortcutBinding(for: command), command.defaultBinding)
        }
        try """
        shortcuts.tab-positions = "control+command"
        shortcuts.new-window = "control+command+9"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let restored = load()
        for command in family.commands {
            XCTAssertEqual(restored.shortcutBinding(for: command), command.defaultBinding)
            XCTAssertEqual(restored.shortcutIssue(for: command), .conflict(.newWindow))
        }
        XCTAssertEqual(restored.shortcutBinding(for: .newWindow), ShortcutCommand.newWindow.defaultBinding)
        try """
        shortcuts.tab-positions = "shift+command"
        shortcuts.tab-position-2 = "control+command+u"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let invalid = load()
        for command in family.commands {
            XCTAssertEqual(invalid.shortcutBinding(for: command), command.defaultBinding)
            XCTAssertEqual(invalid.shortcutIssue(for: command), .reserved)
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
        for index in 0..<9 {
            XCTAssertEqual(reloaded.positionShortcut(.project, at: index)?.keycaps, ["⌃", "⌘", String(index + 1)])
            XCTAssertEqual(reloaded.positionShortcut(.space, at: index)?.keycaps, ["⌃", String(index + 1)])
            XCTAssertNil(reloaded.positionShortcut(.tab, at: index))
        }
        XCTAssertNil(reloaded.positionShortcut(.tab, at: 9))
        let stored = try XCTUnwrap(TOML.parse(at: configURL))
        XCTAssertEqual(stored["shortcuts.project-positions"]?.string, "control+command")
        XCTAssertEqual(stored["shortcuts.tab-positions"]?.bool, false)
        XCTAssertFalse(stored.keys.contains { $0.contains("-position-") })

        try reloaded.resetShortcut(for: projectOne)
        try reloaded.resetShortcut(for: tabNine)
        XCTAssertEqual(load().positionShortcut(.project, at: 0)?.keycaps, ["⌥", "⌘", "1"])
        XCTAssertEqual(load().positionShortcut(.tab, at: 8)?.keycaps, ["⌘", "9"])
    }

    func testPositionDefaultsHaveARealOwnerAndDigitsAreReusableWhenReleased() throws {
        let settings = load()
        for (owner, wire) in [
            (ShortcutCommand.tabPosition1, "command+1"),
            (.projectPosition2, "option+command+2"),
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newWindow)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(owner))
            }
            try settings.setShortcut(nil, for: owner)
            try settings.setShortcut(binding, for: .newWindow)
            XCTAssertEqual(load().shortcutBinding(for: .newWindow), binding)
            XCTAssertThrowsError(try settings.resetShortcut(for: owner)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newWindow))
            }
            try settings.resetShortcut(for: .newWindow)
            try settings.resetShortcut(for: owner)
        }

        let builtInControlDigit = ShortcutCommand.spacePosition1.defaultBinding
        XCTAssertEqual(load().shortcutBinding(for: .spacePosition1), builtInControlDigit)
        XCTAssertThrowsError(try settings.setShortcut(builtInControlDigit, for: .newWindow)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.spacePosition1))
        }
        try settings.setShortcut(nil, for: .spacePosition1)
        XCTAssertNil(load().shortcut(for: .spacePosition1))
        try settings.setShortcut(builtInControlDigit, for: .newWindow)
        XCTAssertNil(load().shortcut(for: .newWindow))
        XCTAssertEqual(load().shortcut(for: .newWindow, allowingScopedOverrides: true)?.keycaps, ["⌃", "1"])
        XCTAssertThrowsError(try settings.resetShortcut(for: .spacePosition1)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newWindow))
        }
        try settings.resetShortcut(for: .newWindow)
        try settings.resetShortcut(for: .spacePosition1)
        XCTAssertEqual(load().shortcutBinding(for: .spacePosition1), builtInControlDigit)
    }

    func testNativePositionMenuDisplaysUpdatedBindingAndKeepsUnboundEntriesClickable() throws {
        let settings = load()
        let first = try XCTUnwrap(ShortcutCommand.PositionFamily.project.command(at: 0))
        try settings.setShortcut(.init(key: "u", modifiers: [.control, .command]), for: first)

        var selected: Int?
        let menu = NSHostingMenu(rootView: VStack {
            ForEach([0, 8, 9], id: \.self) { index in
                Button("Project \(index + 1)") { selected = index }
                    .keyboardShortcut(settings.positionShortcut(.project, at: index))
            }
        })
        menu.update()
        let nativeFirst = try XCTUnwrap(menu.items.first { $0.title == "Project 1" })
        XCTAssertEqual(nativeFirst.keyEquivalent, "1")
        XCTAssertEqual(nativeFirst.keyEquivalentModifierMask, [.control, .command])
        let nativeNinth = try XCTUnwrap(menu.items.first { $0.title == "Project 9" })
        XCTAssertEqual(nativeNinth.keyEquivalent, "9")
        XCTAssertEqual(nativeNinth.keyEquivalentModifierMask, [.control, .command])
        try settings.setShortcut(nil, for: first)
        let disabledMenu = NSHostingMenu(rootView: VStack {
            ForEach([0, 8, 9], id: \.self) { index in
                Button("Project \(index + 1)") { selected = index }
                    .keyboardShortcut(settings.positionShortcut(.project, at: index))
            }
        })
        disabledMenu.update()
        for index in [0, 8, 9] {
            let itemIndex = try XCTUnwrap(disabledMenu.items.firstIndex { $0.title == "Project \(index + 1)" })
            XCTAssertTrue(disabledMenu.items[itemIndex].keyEquivalent.isEmpty)
            XCTAssertTrue(disabledMenu.items[itemIndex].isEnabled)
            disabledMenu.performActionForItem(at: itemIndex)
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
        XCTAssertThrowsError(try settings.setShortcut(ShortcutCommand.sideBySidePreview.defaultBinding, for: .reloadPage)) {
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
        let original = try XCTUnwrap(ShortcutCommand.commit.defaultBinding)
        XCTAssertEqual(original.configValue, "command+return")
        XCTAssertEqual(ShortcutBinding(configValue: original.configValue), original)
        XCTAssertEqual(settings.shortcut(for: .commit)?.keycaps, ["⌘", "↩"])
        try settings.setShortcut(nil, for: .commit)
        XCTAssertNil(load().shortcut(for: .commit))
        XCTAssertThrowsError(try settings.setShortcut(original, for: .reloadPage))
        try settings.setShortcut(original, for: .commit)
        XCTAssertEqual(load().shortcutBinding(for: .commit), original)
    }

    func testOrdinaryCommandOverridesShareConflictAndResetAcrossCategories() throws {
        let settings = load()
        let customized: [ShortcutCommand: Character] = [
            .addProjects: "j", .stageAll: "g", .restoreClosedItem: "t", .diffLayout: "o",
            .showGit: "i", .clearTerminal: "k", .reloadPage: "r", .showFiles: "n",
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
        XCTAssertThrowsError(try settings.setShortcut(.init(key: "g", modifiers: [.control, .command]), for: .focusAddressBar)) {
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
        shortcuts.new-window = "control+command+j"
        shortcuts.new-terminal = "command+control+J"
        shortcuts.clear-terminal = "shift+command+n"
        shortcuts.reload-page = "command+k"
        shortcuts.show-files = false
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let bytes = try Data(contentsOf: configURL)
        let settings = load()
        for command in [ShortcutCommand.newWindow, .newTerminal, .clearTerminal, .reloadPage] {
            XCTAssertEqual(settings.shortcutBinding(for: command), command.defaultBinding, command.rawValue)
        }
        XCTAssertEqual(settings.shortcutIssue(for: .newWindow), .conflict(.newTerminal))
        XCTAssertEqual(settings.shortcutIssue(for: .newTerminal), .conflict(.newWindow))
        XCTAssertEqual(settings.shortcutIssue(for: .clearTerminal), .conflict(.newWindow))
        XCTAssertEqual(settings.shortcutIssue(for: .reloadPage), .conflict(.clearTerminal))
        XCTAssertNil(settings.shortcutBinding(for: .showFiles))
        let active = ShortcutCommand.allCases.compactMap { settings.shortcutBinding(for: $0) }
        for (index, binding) in active.enumerated() {
            XCTAssertFalse(active.dropFirst(index + 1).contains { $0.overlaps(binding) }, binding.configValue)
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)

        // Changing one member releases the valid remaining entries as a group.
        try settings.setShortcut(.init(key: "j", modifiers: [.shift, .command]), for: .newWindow)
        let reloaded = load()
        XCTAssertEqual(reloaded.shortcut(for: .newWindow)?.keycaps, ["⇧", "⌘", "J"])
        XCTAssertEqual(reloaded.shortcut(for: .newTerminal)?.keycaps, ["⌃", "⌘", "J"])
        XCTAssertEqual(reloaded.shortcut(for: .clearTerminal)?.keycaps, ["⇧", "⌘", "N"])
        XCTAssertEqual(reloaded.shortcut(for: .reloadPage)?.keycaps, ["⌘", "K"])
        XCTAssertNil(reloaded.shortcutIssue(for: .reloadPage))
    }

    func testSwappingTwoStockBindingsInOneFileAndRestoringRequiresAnAvailableKey() throws {
        try """
        shortcuts.new-window = "command+t"
        shortcuts.new-terminal = "shift+command+n"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        let bytes = try Data(contentsOf: configURL)
        XCTAssertEqual(settings.shortcut(for: .newWindow)?.keycaps, ["⌘", "T"])
        XCTAssertEqual(settings.shortcut(for: .newTerminal)?.keycaps, ["⇧", "⌘", "N"])
        XCTAssertThrowsError(try settings.resetShortcut(for: .newWindow)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newTerminal))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        XCTAssertEqual(settings.shortcut(for: .newWindow)?.keycaps, ["⌘", "T"])

        try settings.setShortcut(nil, for: .newTerminal)
        try settings.resetShortcut(for: .newWindow)
        XCTAssertEqual(load().shortcut(for: .newWindow)?.keycaps, ["⇧", "⌘", "N"])
        XCTAssertNil(load().shortcut(for: .newTerminal))
        try settings.resetShortcut(for: .newTerminal)
        XCTAssertEqual(load().shortcut(for: .newTerminal)?.keycaps, ["⌘", "T"])
    }

    func testAStockOwnerWinsOverHandEditedOverrideForItsKey() throws {
        try """
        shortcuts.new-window = "shift+command+n"
        shortcuts.new-terminal = "shift+command+n"
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(settings.shortcut(for: .newWindow)?.keycaps, ["⇧", "⌘", "N"])
        XCTAssertEqual(settings.shortcut(for: .newTerminal)?.keycaps, ["⌘", "T"])
        XCTAssertNil(settings.shortcutIssue(for: .newWindow))
        XCTAssertEqual(settings.shortcutIssue(for: .newTerminal), .conflict(.newWindow))
        try settings.setShortcut(nil, for: .newWindow)
        XCTAssertEqual(load().shortcut(for: .newTerminal)?.keycaps, ["⇧", "⌘", "N"])
    }

    func testRejectedCandidateDoesNotDisplaceActiveBindingOrPublish() throws {
        let settings = load()
        try settings.setShortcut(nil, for: .newTerminal)
        try settings.setShortcut(.init(key: "t", modifiers: .command), for: .newWindow)
        let bytes = try Data(contentsOf: configURL)
        let unexpected = expectation(description: "Rejected transactions do not invalidate the effective snapshot")
        unexpected.isInverted = true
        withObservationTracking({
            _ = settings.shortcutBinding(for: .newWindow)
            _ = settings.shortcutBinding(for: .newTerminal)
        }, onChange: { unexpected.fulfill() })
        XCTAssertThrowsError(try settings.resetShortcut(for: .newTerminal)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.newWindow))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), bytes)
        XCTAssertNil(load().shortcut(for: .newTerminal))
        XCTAssertEqual(load().shortcut(for: .newWindow)?.keycaps, ["⌘", "T"])
        wait(for: [unexpected], timeout: 0.05)
    }

    func testImageLayerDuplicateIsNotAvailableToAnApplicationMenuCommand() throws {
        let settings = load()
        let before = try Data(contentsOf: configURL)
        let duplicate = ShortcutBinding(key: "d", modifiers: .command)
        XCTAssertThrowsError(try settings.setShortcut(duplicate, for: .newWindow)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .reserved)
        }
        XCTAssertEqual(settings.shortcutBinding(for: .newWindow), ShortcutCommand.newWindow.defaultBinding)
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
            try settings.setShortcut(binding, for: .newWindow)
            XCTAssertEqual(load().shortcut(for: .newWindow)?.keycaps, glyphs, wire)
            XCTAssertEqual(TOML.parse(at: configURL)?["shortcuts.new-window"]?.string, binding.configValue)
        }

        let before = try Data(contentsOf: configURL)
        for wire in [
            "command+space", "control+command+space", "option+command+space", "shift+command+space",
            "command+left", "command+right", "command+up", "shift+command+down",
            "command+c", "command+x", "command+v", "command+a", "command+e", "command+.", "shift+command+z",
            "command+q", "control+command+q", "option+command+q", "shift+option+command+q",
            "command+w", "option+command+w",
            "shift+command+?", "command+?",
            "shift+command+3", "shift+command+#", "control+command+d", "control+command+f",
        ] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newWindow), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .reserved, wire)
            }
        }
        let occupiedNativePairs: [ShortcutCommand] = [
            .togglePreview, .sideBySidePreview, .commit, .nextTab, .previousTab,
        ]
        for owner in occupiedNativePairs {
            XCTAssertThrowsError(try settings.setShortcut(owner.defaultBinding, for: .newWindow)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(owner), owner.rawValue)
            }
        }
        for wire in ["shift+command+=", "shift+command+plus"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newWindow), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.zoomIn), wire)
            }
        }
        for wire in ["command+!"] {
            let binding = try XCTUnwrap(ShortcutBinding(configValue: wire))
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newWindow), wire) {
                XCTAssertEqual($0 as? ShortcutBindingError, .unsupported, wire)
            }
        }
        let kelvin = try XCTUnwrap(ShortcutBinding(configValue: "command+K"))
        XCTAssertThrowsError(try settings.setShortcut(kelvin, for: .newWindow)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.clearTerminal))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)

        let arrow = try XCTUnwrap(ShortcutBinding(configValue: "option+command+left"))
        try settings.setShortcut(arrow, for: .newWindow)
        XCTAssertEqual(load().shortcut(for: .newWindow)?.keycaps, ["⌥", "⌘", "←"])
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
            try settings.setShortcut(binding, for: .newWindow)
            func dispatch() -> Bool {
                let shortcut = settings.shortcut(for: .newWindow,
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
        let menu = NSHostingMenu(rootView: Button("Space 1") { calls += 1 }
            .keyboardShortcut(settings.positionShortcut(.space, at: 0)))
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

    func testShiftedEqualCanBeRecordedAndReassignedAfterZoomIsUnbound() throws {
        let settings = load()
        let expected = try XCTUnwrap(ShortcutBinding(configValue: "shift+command+="))
        func event(down: Bool, code: UInt16 = 24, bits: UInt = 0, shift: Bool = true) throws -> NSEvent {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
            let flags = shift ? NSEvent.ModifierFlags.command.union(.shift) : .command
            cg.flags = CGEventFlags(rawValue: UInt64(flags.rawValue | bits))
            return try XCTUnwrap(NSEvent(cgEvent: cg))
        }
        let down = try event(down: true)
        guard down.characters(byApplyingModifiers: .command) == "=",
              down.characters(byApplyingModifiers: [.command, .shift]) == "+" else {
            throw XCTSkip("The active Command layout does not produce + from Shift-Equal")
        }
        var recorder = ShortcutCaptureStroke()
        XCTAssertNil(recorder.receive(down))
        XCTAssertEqual(recorder.previewKeycaps, expected.keycaps)
        XCTAssertEqual(recorder.receive(try event(down: false)), .binding(expected))
        let before = try Data(contentsOf: configURL)
        XCTAssertThrowsError(try settings.setShortcut(expected, for: .toggleLeftPanels)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.zoomIn))
        }
        XCTAssertEqual(try Data(contentsOf: configURL), before)
        try settings.setShortcut(nil, for: .zoomIn)
        try settings.setShortcut(expected, for: .toggleLeftPanels)
        let restored = load()
        XCTAssertEqual(restored.shortcutBinding(for: .toggleLeftPanels), expected)
        XCTAssertNil(restored.shortcutBinding(for: .zoomIn))
        var calls = 0
        let menu = NSHostingMenu(rootView: Button("Run") { calls += 1 }
            .keyboardShortcut(restored.shortcut(for: .toggleLeftPanels)))
        menu.update()
        XCTAssertTrue(menu.performKeyEquivalent(with: down))
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(menu.performKeyEquivalent(with: try event(down: true, shift: false)))
        XCTAssertFalse(menu.performKeyEquivalent(with: try event(down: true, code: 69, shift: false)))
        XCTAssertThrowsError(try restored.resetShortcut(for: .zoomIn)) {
            XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.toggleLeftPanels))
        }
        try restored.setShortcut(nil, for: .toggleLeftPanels)
        try restored.resetShortcut(for: .zoomIn)
        XCTAssertEqual(restored.shortcutBinding(for: .zoomIn), ShortcutCommand.zoomIn.defaultBinding)
    }

    func testPlusEquivalentConflictsAndSidedMatching() throws {
        let settings = load()
        let plus = try XCTUnwrap(ShortcutBinding(configValue: "command+plus"))
        let shifted = try XCTUnwrap(ShortcutBinding(configValue: "shift+command+="))
        let shiftedPlus = try XCTUnwrap(ShortcutBinding(configValue: "shift+command+plus"))
        XCTAssertTrue(plus.overlaps(shifted))
        XCTAssertTrue(shifted.overlaps(plus))
        XCTAssertTrue(plus.overlaps(shiftedPlus))
        XCTAssertTrue(shiftedPlus.overlaps(shifted))
        XCTAssertTrue(plus.matches(shifted))
        XCTAssertFalse(shifted.matches(plus))
        XCTAssertFalse(plus.overlaps(.init(key: "=", modifiers: .command)))
        XCTAssertFalse(plus.matches(shiftedPlus))
        let controlPlus = try XCTUnwrap(ShortcutBinding(configValue: "control+command+plus"))
        let controlEqual = try XCTUnwrap(ShortcutBinding(configValue: "control+shift+command+="))
        XCTAssertTrue(controlPlus.overlaps(controlEqual))
        XCTAssertFalse(plus.overlaps(controlEqual))
        let leftPlus = try XCTUnwrap(ShortcutBinding(configValue: "left-command+plus"))
        let rightEqual = try XCTUnwrap(ShortcutBinding(configValue: "shift+right-command+="))
        XCTAssertFalse(leftPlus.overlaps(rightEqual))
        XCTAssertFalse(leftPlus.matches(rightEqual))
        let leftEqual = try XCTUnwrap(ShortcutBinding(configValue: "left-shift+left-command+="))
        XCTAssertTrue(leftPlus.overlaps(leftEqual))
        XCTAssertTrue(leftPlus.matches(leftEqual))
        try settings.setShortcut(nil, for: .zoomIn)
        try settings.setShortcut(leftPlus, for: .toggleLeftPanels)
        try settings.setShortcut(rightEqual, for: .toggleRightPanels)
        let restored = load()
        XCTAssertEqual(restored.shortcutBinding(for: .toggleLeftPanels), leftPlus)
        XCTAssertEqual(restored.shortcutBinding(for: .toggleRightPanels), rightEqual)
        for (code, flags, expected) in [
            (UInt16(24), NSEvent.ModifierFlags.command.rawValue | NSEvent.ModifierFlags.shift.rawValue | 8 | 2, ShortcutCommand.toggleLeftPanels),
            (UInt16(24), NSEvent.ModifierFlags.command.rawValue | NSEvent.ModifierFlags.shift.rawValue | 16 | 2, ShortcutCommand.toggleRightPanels),
            (UInt16(69), NSEvent.ModifierFlags.command.rawValue | 8, ShortcutCommand.toggleLeftPanels),
        ] {
            let cg = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            cg.flags = CGEventFlags(rawValue: UInt64(flags))
            let event = try XCTUnwrap(NSEvent(cgEvent: cg))
            if code == 24 && event.characters(byApplyingModifiers: [.command, .shift]) != "+" {
                throw XCTSkip("The active Command layout does not produce + from Shift-Equal")
            }
            XCTAssertEqual(restored.sidedShortcut(matching: event)?.0, expected)
        }

        try """
        shortcuts.zoom-in = "command+plus"
        shortcuts.toggle-left-panels = "shift+command+="
        """.write(to: configURL, atomically: true, encoding: .utf8)
        let conflict = load()
        XCTAssertEqual(conflict.shortcutIssue(for: .toggleLeftPanels), .conflict(.zoomIn))
        XCTAssertNil(conflict.shortcutBinding(for: .toggleLeftPanels))
        XCTAssertEqual(conflict.shortcutBinding(for: .zoomIn), plus)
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
            XCTAssertThrowsError(try settings.setShortcut(binding, for: .newWindow)) {
                XCTAssertEqual($0 as? ShortcutBindingError, .conflict(.zoomIn))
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
        shortcuts.new-window = "command+j" trailing-invalid-toml
        shortcuts.show-files = "command+control+i" # a valid inline comment
        """
        try source.write(to: configURL, atomically: true, encoding: .utf8)
        let settings = load()
        XCTAssertEqual(settings.shortcut(for: .newWindow)?.keycaps, ["⇧", "⌘", "N"])
        XCTAssertEqual(settings.shortcut(for: .showFiles)?.keycaps, ["⌃", "⌘", "I"])
        XCTAssertEqual(try String(contentsOf: configURL, encoding: .utf8), source)
    }
}

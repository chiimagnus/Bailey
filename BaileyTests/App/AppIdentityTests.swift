import AppKit
import ApplicationServices
import Foundation
import Observation
import SwiftUI
import Synchronization
import XCTest
@testable import Bailey

final class AppIdentityTests: XCTestCase {
    @MainActor
    func testMoveToSpaceNativeMenuKeepsIconsAndRoutesDuplicateTitlesByID() throws {
        let emoji = WorkspaceWindowModel.Space(id: UUID(), name: "Studio", icon: "🐶")
        let symbol = WorkspaceWindowModel.Space(id: UUID(), name: "Studio", icon: "folder")
        let defaultSpace = WorkspaceWindowModel.Space(id: UUID(), name: "Default")
        var destinations: [UUID] = []
        let menu = NSHostingMenu(rootView: MoveProjectToSpaceMenu(destinations: [emoji, symbol, defaultSpace]) {
            destinations.append($0)
        })
        menu.update()
        let submenu = try XCTUnwrap(menu.items.first?.submenu)
        submenu.update()
        XCTAssertEqual(submenu.items.map(\.title), ["Studio", "Studio", "Default"])
        let icons = try submenu.items.map { try XCTUnwrap($0.image, "Visible menu icon for \($0.title)") }
        XCTAssertFalse(icons[0].isTemplate, "Configured emoji stays multicolor")
        XCTAssertTrue(submenu.items.allSatisfy { $0.state == .off }, "Destinations are not selected choices")
        for index in submenu.items.indices { submenu.performActionForItem(at: index) }
        XCTAssertEqual(destinations, [emoji.id, symbol.id, defaultSpace.id])

        let empty = NSHostingMenu(rootView: MoveProjectToSpaceMenu(destinations: []) { _ in
            XCTFail("No space is eligible")
        })
        empty.update()
        XCTAssertTrue(empty.items.isEmpty)
    }

    func testNeonLicenseIsIncludedInApplicationResources() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "LICENSE-neon", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("BSD 3-Clause License"))
        XCTAssertTrue(text.contains("Copyright (c) 2022, Chime"))
    }

    func testFinderDocumentRegistrationRemainsAnAlternateHandler() throws {
        let declarations = try XCTUnwrap(Bundle.main.object(
            forInfoDictionaryKey: "CFBundleDocumentTypes"
        ) as? [[String: Any]])
        var types = Set<String>()
        var viewers = Set<String>()
        for entry in declarations {
            XCTAssertEqual(entry["LSHandlerRank"] as? String,
                           AppIdentity.isDevelopment ? "None" : "Alternate",
                           "The test app must not become a Finder file handler")
            XCTAssertNotNil(entry["CFBundleTypeRole"] as? String)
            XCTAssertNil(entry["CFBundleTypeOSTypes"])
            XCTAssertNil(entry["CFBundleTypeExtensions"])
            let utis = try XCTUnwrap(entry["LSItemContentTypes"] as? [String])
            XCTAssertFalse(utis.isEmpty)
            if entry["CFBundleTypeRole"] as? String == "Viewer" { viewers.formUnion(utis) }
            types.formUnion(utis)
        }
        XCTAssertTrue(types.contains("public.text"))
        XCTAssertTrue(types.contains("public.image"))
        XCTAssertTrue(types.contains("public.audio"))
        XCTAssertTrue(types.contains("public.movie"))
        XCTAssertTrue(types.contains("public.folder"))
        let officeFormatViewers: Set<String> = [
            "com.adobe.pdf",
            "com.microsoft.word.doc", "com.microsoft.word.dot",
            "org.openxmlformats.wordprocessingml.document", "org.openxmlformats.wordprocessingml.document.macroenabled",
            "org.openxmlformats.wordprocessingml.template", "org.openxmlformats.wordprocessingml.template.macroenabled",
            "com.microsoft.powerpoint.ppt", "com.microsoft.powerpoint.pps", "com.microsoft.powerpoint.pot",
            "org.openxmlformats.presentationml.presentation", "org.openxmlformats.presentationml.presentation.macroenabled",
            "org.openxmlformats.presentationml.slideshow", "org.openxmlformats.presentationml.slideshow.macroenabled",
            "org.openxmlformats.presentationml.template", "org.openxmlformats.presentationml.template.macroenabled",
            "com.microsoft.excel.xls", "com.microsoft.excel.xlt", "com.microsoft.excel.sheet.binary.macroenabled",
            "org.openxmlformats.spreadsheetml.sheet", "org.openxmlformats.spreadsheetml.sheet.macroenabled",
            "org.openxmlformats.spreadsheetml.template", "org.openxmlformats.spreadsheetml.template.macroenabled",
        ]
        XCTAssertEqual(viewers, officeFormatViewers.union(["public.image", "public.audio", "public.movie", "public.folder"]))
        XCTAssertEqual(types.subtracting(viewers), ["public.text"],
                       "Binary and document families must not claim an editor role")
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleIdentifier") as? String,
                       AppIdentity.bundleIdentifier)
        let services = try XCTUnwrap(Bundle.main.object(
            forInfoDictionaryKey: "NSServices"
        ) as? [[String: Any]])
        XCTAssertEqual(services.count, 1)
        XCTAssertEqual(services[0]["NSMessage"] as? String, "openInBailey")
    }

    @MainActor
    func testSystemDocumentBatchUsesAllAppleEventFileURLs() {
        let first = URL(fileURLWithPath: "/tmp/bailey one.swift")
        let second = URL(fileURLWithPath: "/tmp/中文 B.md")
        let third = URL(fileURLWithPath: "/tmp/dir", isDirectory: true)
        let fileList = NSAppleEventDescriptor.list()
        fileList.insert(NSAppleEventDescriptor(fileURL: first), at: 1)
        fileList.insert(NSAppleEventDescriptor(fileURL: second), at: 2)
        fileList.insert(NSAppleEventDescriptor(fileURL: third), at: 3)
        XCTAssertEqual(
            BaileyApplicationDelegate.documentURLs(from: fileList),
            [first, second, third],
            "One kAEOpenDocuments event must preserve every file and its original order"
        )
        XCTAssertEqual(
            BaileyApplicationDelegate.documentURLs(from: nil),
            []
        )
        XCTAssertEqual(
            BaileyApplicationDelegate.documentURLs(
                from: NSAppleEventDescriptor.list()
            ),
            []
        )
    }

    func testApplicationIdentityMatchesBuildVariant() {
        let suffix = AppIdentity.isDevelopment ? ".dev" : ""
        XCTAssertEqual(AppIdentity.bundleIdentifier, "chiimagnus.bailey" + suffix)
        XCTAssertEqual(AppIdentity.displayName, AppIdentity.isDevelopment ? "Bailey Dev" : "Bailey")
        XCTAssertEqual(Bundle.main.bundleIdentifier, AppIdentity.bundleIdentifier)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                       AppIdentity.displayName)
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String,
                       AppIdentity.displayName)
        XCTAssertEqual(Bundle.main.bundleURL.lastPathComponent, AppIdentity.displayName + ".app",
                       "App bundle filename must match its macOS-visible identity")
        XCTAssertTrue(BaileyInstanceMode.isIsolated)
    }

    @MainActor
    func testWindowChromePreservesNativeWindowArrangement() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.isMovable = true
        let chrome = WindowChromeAccessor.Coordinator(
            onAttach: { _ in }, needsPreparation: { false },
            hasUnsavedEdits: { false }, saveBeforeClose: { true }
        )
        chrome.attach(window)
        XCTAssertTrue(window.isMovable,
                      "Window menu arrangement requires a movable native window")

        for event in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification,
                      NSWindow.didResignMainNotification, NSWindow.didExitFullScreenNotification] {
            NotificationCenter.default.post(name: event, object: window)
            XCTAssertTrue(window.isMovable,
                          "Window chrome must not disable macOS window management on \(event.rawValue)")
        }
    }

    @MainActor
    func testMenuEntryConstructionDoesNotObserveDynamicTitles() {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let tab = PaneTab(content: .session(terminal))
        let project = Project(customDirectory: "/fixture/Original", layout: .init())
        project.append(tab)
        let changes = Mutex<Int>(0)

        withObservationTracking {
            XCTAssertEqual(PanelMenuEntry.entries(for: project).map(\.id), [.tab(tab.id)])
            XCTAssertEqual(ProjectMenuEntry.entries(for: [project]).map(\.id), [project.id])
        } onChange: {
            changes.withLock { $0 += 1 }
        }

        terminal.terminalDidChangeTitle("Updated Terminal Title")
        XCTAssertEqual(PanelMenuEntry.entries(for: project).first?.title, "Updated Terminal Title")
        project.customDirectory = "/tmp/updated-project"
        XCTAssertEqual(ProjectMenuEntry.entries(for: [project]).first?.title, "updated-project")
        XCTAssertEqual(changes.withLock { $0 }, 0,
                       "Dynamic names must not invalidate the entire SwiftUI Commands hierarchy")
    }

    @MainActor
    func testWindowCommandsStayInNativeWindowMenu() throws {
        let menu = try XCTUnwrap(NSApp.windowsMenu)
        let newWindow = menu.items.filter {
            $0.title == String(localized: "New Window", table: "Interface")
        }
        XCTAssertEqual(newWindow.count, 1)
        XCTAssertEqual(newWindow.first?.keyEquivalent, "n")
        XCTAssertEqual(newWindow.first?.keyEquivalentModifierMask, [.command, .shift])
        let all = try XCTUnwrap(NSApp.mainMenu).items.compactMap(\.submenu).flatMap(\.items)
        for (title, key) in [("Zoom In", "+"), ("Zoom Out", "-"), ("Reset Zoom", "0")] {
            let name = String(localized: String.LocalizationValue(title), table: "Interface")
            let item = try XCTUnwrap(menu.items.first { $0.title == name })
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, .command)
            XCTAssertEqual(all.filter { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }.count, 1)
        }
        XCTAssertEqual(menu.items.filter {
            $0.title == String(localized: "Enter Full Screen", table: "Interface")
                || $0.title == String(localized: "Exit Full Screen", table: "Interface")
        }.count, 1)
    }

    @MainActor
    func testNativeWindowMenuPresentsEveryProjectAndKeepsWindowActions() async throws {
        let delegate = try XCTUnwrap(NSApp.servicesProvider as? BaileyApplicationDelegate)
        let application = delegate.workspace
        await application.finishLoadingRestoration()
        let menu = try XCTUnwrap(NSApp.windowsMenu)
        let savedSnapshots = SessionStore.load()
        let savedHistories = TerminalHistoryStore.load()
        let first = application.makeWindow()
        let second = application.makeWindow()
        let alpha = Project(customDirectory: "/fixture/Alpha 🌷", layout: first.dockLayout)
        let duplicate = Project(customDirectory: "/fixture/Alpha 🌷", layout: first.dockLayout)
        let bravo = Project(customDirectory: "/fixture/Bravo 中文", layout: first.dockLayout)
        first.projects = [alpha, duplicate, bravo]
        first.selectedProjectID = duplicate.id
        let charlie = Project(customDirectory: "/fixture/Charlie", layout: second.dockLayout)
        second.projects = [charlie]
        second.selectedProjectID = charlie.id
        func window(_ owner: WorkspaceWindowModel, title: String) -> NSWindow {
            let window = NSWindow(contentRect: .init(x: -800, y: -800, width: 360, height: 240),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = title
            owner.attach(to: window)
            window.orderBack(nil)
            NSApp.addWindowsItem(window, title: title, filename: false)
            return window
        }
        let a = window(first, title: "Window menu test A")
        let b = window(second, title: "Window menu test B")
        addTeardownBlock { @MainActor in
            NSApp.removeWindowsItem(a)
            NSApp.removeWindowsItem(b)
            a.close(); b.close()
            first.windowClosed(); second.windowClosed()
            let saved = await application.finishPendingSnapshotWrite()
            XCTAssertTrue(saved)
            SessionStore.save(savedSnapshots)
            TerminalHistoryStore.save(savedHistories)
        }
        XCTAssertTrue(application.owner(of: a) === first)
        XCTAssertTrue(application.owner(of: b) === second)
        let rowA = try XCTUnwrap(menu.items.first { ($0.target as? NSWindow) === a })
        let rowB = try XCTUnwrap(menu.items.first { ($0.target as? NSWindow) === b })
        let actionA = rowA.action
        let actionB = rowB.action
        let originalImageA = rowA.image
        let originalImageB = rowB.image
        let originalStateImageA = rowA.onStateImage
        let originalStateImageB = rowB.onStateImage
        let count = menu.items.count
        func inspect(_ current: WorkspaceWindowModel, row: NSMenuItem, colorRange: NSRange,
                     inactiveOffset: Int? = nil) throws {
            let title = try XCTUnwrap(row.attributedTitle)
            let expected = current.projects.map(\.name).joined(separator: " · ")
            XCTAssertEqual(title.string, expected)
            var actualRange = NSRange()
            let accent = title.attribute(.foregroundColor, at: colorRange.location, effectiveRange: &actualRange) as? NSColor
            XCTAssertEqual(accent, .controlAccentColor)
            XCTAssertEqual(actualRange, colorRange)
            if let inactiveOffset {
                XCTAssertNotEqual(title.attribute(.foregroundColor, at: inactiveOffset, effectiveRange: nil) as? NSColor,
                                  .controlAccentColor)
            }
        }
        // Host tests do not own desktop focus. Exercise the same native menu
        // decoration with an explicit current-window identity; the UI test
        // verifies that AppKit supplies it when the actual menu is opened.
        func track(current: NSWindow?, spacesEnabled: Bool = false, _ body: () throws -> Void) rethrows {
            let restore = delegate.decorateWindowMenu(menu.items, currentWindow: current, spacesEnabled: spacesEnabled)
            defer { restore() }
            try body()
        }
        try track(current: a) {
            try inspect(first, row: rowA, colorRange: NSRange(location: ("Alpha 🌷 · " as NSString).length,
                                                             length: ("Alpha 🌷" as NSString).length), inactiveOffset: 0)
            try inspect(second, row: rowB, colorRange: NSRange(location: 0, length: 7))
            XCTAssertEqual(rowA.action, actionA)
            XCTAssertEqual(rowB.action, actionB)
            XCTAssertTrue(rowA.target === a)
            XCTAssertTrue(rowB.target === b)
            XCTAssertEqual(menu.items.count, count)
            XCTAssertTrue(rowA.image === originalImageA)
            XCTAssertTrue(rowA.onStateImage === originalStateImageA)
            XCTAssertTrue(rowB.image === originalImageB)
        }
        XCTAssertTrue(rowA.image === originalImageA)
        XCTAssertTrue(rowB.image === originalImageB)
        XCTAssertEqual(rowA.title, "Window menu test A")
        XCTAssertEqual(rowB.title, "Window menu test B")
        first.selectedProjectID = bravo.id
        first.moveProject(bravo.id, to: alpha.id)
        try track(current: b) {
            try inspect(first, row: rowA, colorRange: NSRange(location: 0, length: ("Bravo 中文" as NSString).length),
                        inactiveOffset: ("Bravo 中文 · " as NSString).length)
            try inspect(second, row: rowB, colorRange: NSRange(location: 0, length: 7))
            XCTAssertTrue(rowA.image === originalImageA)
            XCTAssertTrue(rowB.image === originalImageB)
            XCTAssertTrue(rowB.onStateImage === originalStateImageB)
        }
        try track(current: nil) {
            XCTAssertTrue(rowA.image === originalImageA)
            XCTAssertTrue(rowB.image === originalImageB)
        }
        let initial = first.selectedSpaceID
        let research = try XCTUnwrap(first.addSpace(named: "Research"))
        first.updateSpace(research, icon: "🇸🇬")
        first.moveProject(bravo.id, toSpace: research)
        first.selectProject(id: bravo.id)
        try track(current: a, spacesEnabled: true) {
            XCTAssertEqual(rowA.attributedTitle?.string, "Bravo 中文")
            let icon = try XCTUnwrap(rowA.image)
            XCTAssertFalse(icon.isTemplate)
            XCTAssertEqual(try XCTUnwrap(icon.tiffRepresentation),
                           try XCTUnwrap(NSImage.menuEmoji("🇸🇬")?.tiffRepresentation))
            XCTAssertEqual(rowA.onStateImage.size, NSSize(width: 1, height: 1))
            XCTAssertTrue(rowB.image === originalImageB)
            XCTAssertEqual(rowB.attributedTitle?.string, "Charlie")
            XCTAssertTrue(rowA.target === a)
            XCTAssertEqual(rowA.action, actionA)
            XCTAssertEqual(menu.items.count, count)
        }
        first.updateSpace(research, icon: "👩🏽‍💻")
        try track(current: a, spacesEnabled: true) {
            XCTAssertEqual(try XCTUnwrap(rowA.image?.tiffRepresentation),
                           try XCTUnwrap(NSImage.menuEmoji("👩🏽‍💻")?.tiffRepresentation))
        }
        XCTAssertTrue(rowA.image === originalImageA)
        XCTAssertTrue(rowA.onStateImage === originalStateImageA)
        first.selectSpace(initial)
        try track(current: a, spacesEnabled: true) {
            XCTAssertEqual(rowA.attributedTitle?.string, "Alpha 🌷 · Alpha 🌷")
            let icon = try XCTUnwrap(rowA.image)
            XCTAssertFalse(icon.isTemplate)
            XCTAssertEqual(try XCTUnwrap(icon.tiffRepresentation),
                           try XCTUnwrap(NSImage.menuEmoji("🐶")?.tiffRepresentation))
        }
        let empty = try XCTUnwrap(first.addSpace(named: "Empty"))
        first.selectSpace(empty)
        try track(current: a, spacesEnabled: true) {
            XCTAssertEqual(rowA.attributedTitle?.string, AppIdentity.displayName)
            XCTAssertEqual(rowB.attributedTitle?.string, "Charlie")
        }
        try track(current: a) {
            XCTAssertEqual(rowA.attributedTitle?.string, "Bravo 中文 · Alpha 🌷 · Alpha 🌷")
        }
        second.close(charlie)
        try track(current: b) {
            XCTAssertEqual(rowB.attributedTitle?.string, AppIdentity.displayName)
            XCTAssertTrue(rowB.image === originalImageB)
        }
    }

    @MainActor
    func testNativeEditKeepsStandardRespondersAndIndependentUniqueShortcuts() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let edit = try XCTUnwrap(main.items.compactMap(\.submenu).first { menu in
            menu.items.contains { $0.action == #selector(TreeKeyboardView.copy(_:)) }
                && menu.items.contains { $0.action == #selector(TreeKeyboardView.paste(_:)) }
        })
        let standard: [(Selector, String, NSEvent.ModifierFlags)] = [
            (#selector(TreeKeyboardView.cut(_:)), "x", .command),
            (#selector(TreeKeyboardView.copy(_:)), "c", .command),
            (#selector(TreeKeyboardView.paste(_:)), "v", .command),
            (#selector(TreeKeyboardView.selectAll(_:)), "a", .command),
            (#selector(TreeKeyboardView.delete(_:)), String(UnicodeScalar(NSBackspaceCharacter)!), [])
        ]
        for (action, key, modifiers) in standard {
            let matches = edit.items.filter { $0.action == action }
            XCTAssertEqual(matches.count, 1)
            let item = try XCTUnwrap(matches.first)
            XCTAssertNil(item.target, "Standard Edit items must resolve the active responder")
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, modifiers)
            XCTAssertFalse(item.isAlternate)
        }

        let copy = try XCTUnwrap(edit.items.first { $0.action == #selector(TreeKeyboardView.copy(_:)) })
        let absolute = try XCTUnwrap(edit.items.first { $0.title == String(localized: "Copy Path", table: "Sidebar") })
        let relative = try XCTUnwrap(edit.items.first { $0.title == String(localized: "Copy Relative Path", table: "Sidebar") })
        XCTAssertNil(absolute.submenu)
        XCTAssertNil(relative.submenu)
        XCTAssertTrue(absolute.isAlternate)
        XCTAssertTrue(relative.isAlternate)
        XCTAssertEqual(edit.index(of: absolute), edit.index(of: copy) + 1)
        XCTAssertEqual(edit.index(of: relative), edit.index(of: absolute) + 1)
        let file = try XCTUnwrap(main.items.first {
            $0.title == String(localized: "File", table: "Interface")
        }?.submenu)
        let finderTitle = String(localized: "Reveal in Finder", table: "Sidebar")
        let reveal = try XCTUnwrap(edit.items.first { $0.title == finderTitle })
        XCTAssertEqual(edit.index(of: reveal), edit.index(of: relative) + 1)
        XCTAssertFalse(file.items.contains { $0.title == finderTitle })
        let defaults: [(NSMenu, String, String, NSEvent.ModifierFlags)] = [
            (edit, "Copy Path", "c", [.command, .option]),
            (edit, "Copy Relative Path", "c", [.command, .option, .shift]),
            (edit, "Move Here", "v", [.command, .option]),
            (edit, "Deselect", "a", [.command, .option]),
            (edit, "Reveal in Finder", "r", [.command, .option])
        ]
        let items = systemMenuItems(in: main)
        for (menu, title, key, modifiers) in defaults {
            let item = try XCTUnwrap(menu.items.first {
                $0.title == String(localized: String.LocalizationValue(title), table: "Sidebar")
            })
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, modifiers)
            XCTAssertEqual(item.isAlternate, key != "r")
            if key == "a" || key == "v" {
                let selector = key == "a" ? #selector(TreeKeyboardView.selectAll(_:)) : #selector(TreeKeyboardView.paste(_:))
                let primary = try XCTUnwrap(edit.items.first { $0.action == selector })
                XCTAssertEqual(edit.index(of: item), edit.index(of: primary) + 1)
            }
            XCTAssertEqual(items.filter {
                $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers
            }.count, 1, "Each action has exactly one native system menu entry")
        }
    }

    @MainActor
    func testExcludedFilesCommandBelongsToFileMenuAndDefaultsUnbound() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let file = try XCTUnwrap(main.items.first {
            $0.title == String(localized: "File", table: "Interface")
        }?.submenu)
        let panel = try XCTUnwrap(main.items.first {
            $0.title == WorkspaceMenuTitles.workspace
        }?.submenu)
        let title = String(localized: "Show Excluded Files", table: "Sidebar")
        let show = try XCTUnwrap(file.items.first { $0.title == title })
        XCTAssertTrue(show.keyEquivalent.isEmpty,
                      "Excluded-file visibility must not have a default keyboard shortcut")
        XCTAssertFalse(panel.items.contains { $0.title == title },
                       "Excluded-file visibility belongs in File, not Panel")
    }

    @MainActor
    func testAdditionalWorkspaceAndBrowserMenuCommandsDefaultUnbound() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let workspace = try XCTUnwrap(main.items.first { $0.title == WorkspaceMenuTitles.workspace }?.submenu)
        let project = try XCTUnwrap(workspace.items.first { $0.title == WorkspaceMenuTitles.project }?.submenu)
        let browser = try XCTUnwrap(main.items.first { $0.title == String(localized: "Browser", table: "Browser") }?.submenu)
        let commands: [(NSMenu, ShortcutCommand)] = [
            (project, .addSSHItems), (project, .closeProject),
            (browser, .newBrowserTab), (browser, .stopLoading), (browser, .openInDefaultBrowser)
        ]
        for (menu, command) in commands {
            let title = String(localized: command.title)
            let item = try XCTUnwrap(menu.items.first { $0.title == title }, command.rawValue)
            XCTAssertTrue(item.keyEquivalent.isEmpty, command.rawValue)
        }
    }

    @MainActor
    func testFileMenuUsesNativeCloseSlotWithoutDuplicatingShortcuts() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let fileMenus = main.items.filter {
            $0.title == String(localized: "File", table: "Interface")
        }
        XCTAssertEqual(fileMenus.count, 1, "File commands must extend the system File menu")
        let file = try XCTUnwrap(fileMenus.first?.submenu)
        let workspace = try XCTUnwrap(main.items.first { $0.title == WorkspaceMenuTitles.workspace }?.submenu)
        let close = try XCTUnwrap(file.items.first { $0.action == NSSelectorFromString("closeFromFileMenu:") })
        let alternate = try XCTUnwrap(file.items.first { $0.action == NSSelectorFromString("closeOtherTabsFromFileMenu:") })
        let items = systemMenuItems(in: main)
        XCTAssertEqual(close.keyEquivalent, "w")
        XCTAssertEqual(close.keyEquivalentModifierMask, .command)
        XCTAssertFalse(close.isAlternate)
        XCTAssertEqual(alternate.keyEquivalent, "w")
        XCTAssertEqual(alternate.keyEquivalentModifierMask, [.command, .option])
        XCTAssertTrue(alternate.isAlternate)
        XCTAssertTrue(close.target === alternate.target)
        XCTAssertNotEqual(close.title, String(localized: "Close Tab", table: "Interface"))
        XCTAssertEqual(alternate.title, String(localized: "Close Other Tabs", table: "Interface"))
        XCTAssertEqual(file.index(of: alternate), file.index(of: close) + 1)
        XCTAssertFalse(workspace.items.contains { $0.keyEquivalent == "w" })
        for modifiers: NSEvent.ModifierFlags in [.command, [.command, .option]] {
            XCTAssertEqual(items.filter {
                $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == modifiers
            }.count, 1)
        }
        XCTAssertFalse(items.contains { $0.action == NSSelectorFromString("closeAll:") },
                       "The default alternate must not escape Bailey's tab close scope")
        XCTAssertEqual(items.filter {
            $0.keyEquivalent == "s" && $0.keyEquivalentModifierMask == .command
        }.count, 1, "Restoring File Close must not add a duplicate Save command")
        // SwiftUI can reinsert its own Close All during scene menu regeneration.
        let regenerated = NSMenuItem(title: "Close All", action: NSSelectorFromString("closeAll:"),
                                     keyEquivalent: "w")
        regenerated.keyEquivalentModifierMask = [.command, .option]
        regenerated.isAlternate = true
        file.insertItem(regenerated, at: file.index(of: alternate) + 1)
        defer { if regenerated.menu === file { file.removeItem(regenerated) } }
        XCTAssertFalse(file.items.contains { $0 === regenerated },
                       "Do not leave a system-owned alternate that can redraw Close All")
        XCTAssertEqual(file.items.filter { $0.keyEquivalent == "w" && $0.isAlternate }.count, 1)
        XCTAssertEqual(file.index(of: alternate), file.index(of: close) + 1)
        let context = NSHostingMenu(rootView:
            Button("Close Tab", action: {}).keyboardShortcut("w", modifiers: .command)
        )
        context.update()
        let item = try XCTUnwrap(context.items.first)
        XCTAssertEqual(item.keyEquivalent, "w")
        XCTAssertEqual(item.keyEquivalentModifierMask, .command)
        XCTAssertNil(item.badge, "A native shortcut must not use a display-only badge")
    }

    @MainActor
    func testGitCommandsHaveUniqueShortcutsInFileGitMenu() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let file = try XCTUnwrap(main.items.first {
            $0.title == String(localized: "File", table: "Interface")
        }?.submenu)
        let git = try XCTUnwrap(file.items.first { $0.title == "Git" }?.submenu)
        let stageAll = try XCTUnwrap(git.items.first {
            $0.title == String(localized: "Stage All Changes", table: "Sidebar")
        })
        XCTAssertEqual(stageAll.keyEquivalent, "y")
        XCTAssertEqual(stageAll.keyEquivalentModifierMask, [.command, .shift])
        let commit = try XCTUnwrap(git.items.first {
            $0.keyEquivalent == "\r" && $0.keyEquivalentModifierMask == .command
        })
        let refresh = try XCTUnwrap(git.items.first {
            $0.title == String(localized: "Refresh Git Status", table: "Sidebar")
        })
        XCTAssertTrue(refresh.keyEquivalent.isEmpty)
        let layout = try XCTUnwrap(git.items.first {
            $0.title == String(localized: "Diff Layout", table: "Git")
        })
        XCTAssertEqual(layout.keyEquivalent, "u")
        XCTAssertEqual(layout.keyEquivalentModifierMask, [.command, .option])
        XCTAssertFalse(layout.isEnabled, "Without a valid Diff the layout command must be disabled")

        let items = systemMenuItems(in: main)
        for action in [stageAll, commit, layout] {
            XCTAssertEqual(items.filter {
                $0.keyEquivalent == action.keyEquivalent
                    && $0.keyEquivalentModifierMask == action.keyEquivalentModifierMask
            }.count, 1)
        }
        let gitTitles = [stageAll.title, commit.title, refresh.title, layout.title]
        XCTAssertEqual(git.items.filter { !$0.isSeparatorItem }.map(\.title), gitTitles)
        XCTAssertFalse(main.items.contains { $0.title == "Git" })
        XCTAssertFalse(file.items.contains { gitTitles.contains($0.title) })
        XCTAssertFalse(items.contains {
            ["1", "2"].contains($0.keyEquivalent)
                && $0.keyEquivalentModifierMask == [.command, .option]
        }, "Remove both obsolete layout shortcuts")
    }

    @MainActor
    private func systemMenuItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in
            [item] + (item.submenu.map { systemMenuItems(in: $0) } ?? [])
        }
    }

    @MainActor
    func testWorkspaceOwnsProjectTabAndToolCommandsWithoutDuplicatingTopLevelMenus() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let workspace = try XCTUnwrap(main.items.first { $0.title == WorkspaceMenuTitles.workspace }?.submenu)
        let project = try XCTUnwrap(workspace.items.first { $0.title == WorkspaceMenuTitles.project }?.submenu)
        let tabs = try XCTUnwrap(workspace.items.first { $0.title == WorkspaceMenuTitles.tabs }?.submenu)
        let retiredProjectTools = ["Projects Tab", "项目标签页"]
        let filesTool = String(localized: "File Manager", table: "Sidebar")
        let gitTool = String(localized: "Git Manager", table: "Sidebar")
        for (menu, title, key, modifiers): (NSMenu, String, String, NSEvent.ModifierFlags) in [
            (workspace, "Command Palette…", "p", .command),
            (project, "Add Projects…", "a", [.command, .shift]),
            (project, "Next Project", "]", [.command, .option]),
            (tabs, "Switch Recent Tab", "\t", .control)
        ] {
            let localized = String(localized: String.LocalizationValue(title), table: "Interface")
            let item = try XCTUnwrap(menu.items.first { $0.title == localized })
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, modifiers)
            XCTAssertEqual(systemMenuItems(in: main).filter {
                $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers
            }.count, 1)
        }
        for (title, command, key): (String, ShortcutCommand, Character) in [
            ("Next Tab", .nextTab, "]"), ("Previous Tab", .previousTab, "[")
        ] {
            let localized = String(localized: String.LocalizationValue(title), table: "Interface")
            let item = try XCTUnwrap(tabs.items.first { $0.title == localized })
            XCTAssertEqual(command.defaultBinding, ShortcutBinding(key: key, modifiers: .control))
            XCTAssertTrue(item.keyEquivalent.isEmpty, "Without a focused workspace, the tab shortcut is not registered.")
            XCTAssertFalse(item.isEnabled)
        }
        let tools = Array(workspace.items.suffix(2))
        XCTAssertEqual(tools.map(\.title), [filesTool, gitTool])
        XCTAssertFalse(workspace.items.contains { retiredProjectTools.contains($0.title) })
        XCTAssertTrue(tools.allSatisfy { !$0.hasSubmenu })
        for (title, key) in [(filesTool, "e"), (gitTool, "g")] {
            let item = try XCTUnwrap(tools.first { $0.title == title })
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
            XCTAssertEqual(systemMenuItems(in: main).filter {
                $0.keyEquivalent == key && $0.keyEquivalentModifierMask == [.command, .shift]
            }.count, 1)
        }
        XCTAssertFalse(workspace.items.contains { ["Show Panels", "显示面板"].contains($0.title) })
        let nonTopLevelTitles = ["Panel", "面板", "View", "显示", WorkspaceMenuTitles.space,
                                 WorkspaceMenuTitles.project, WorkspaceMenuTitles.tabs, filesTool, gitTool] + retiredProjectTools
        XCTAssertFalse(main.items.contains { nonTopLevelTitles.contains($0.title) })
        let unchangedTopLevelTitles = [
            String(localized: "File", table: "Interface"),
            String(localized: "Terminal", table: "Terminal"),
            String(localized: "Browser", table: "Browser")
        ]
        for title in unchangedTopLevelTitles {
            XCTAssertEqual(main.items.filter { $0.title == title && $0.hasSubmenu }.count, 1)
        }
    }

    @MainActor
    func testUnusedStockViewRecognitionDoesNotRemoveUnrelatedOrUsefulMenus() {
        func item(_ title: String, row: NSMenuItem? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            if let row { submenu.addItem(row) }
            item.submenu = submenu
            return item
        }
        XCTAssertTrue(BaileyApplicationDelegate.isUnusedViewMenu(item("View")))
        XCTAssertTrue(BaileyApplicationDelegate.isUnusedViewMenu(item("显示")))
        XCTAssertFalse(BaileyApplicationDelegate.isUnusedViewMenu(item("File")))
        let customAction = NSMenuItem(title: "Custom Action", action: nil, keyEquivalent: "")
        XCTAssertFalse(BaileyApplicationDelegate.isUnusedViewMenu(item("View", row: customAction)))
    }

    @MainActor
    func testMarkdownPreviewInFileAndSaveInEditHaveUniqueNativeShortcuts() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let edit = try XCTUnwrap(main.items.compactMap(\.submenu).first { submenu in
            submenu.items.contains { $0.action == #selector(TreeKeyboardView.copy(_:)) }
                && submenu.items.contains { $0.action == #selector(TreeKeyboardView.paste(_:)) }
        })
        let file = try XCTUnwrap(main.items.first {
            $0.title == String(localized: "File", table: "Interface")
        }?.submenu)
        let save = try XCTUnwrap(edit.items.first {
            $0.title == String(localized: "Save", table: "Interface")
        })
        XCTAssertEqual(save.keyEquivalent, "s")
        XCTAssertEqual(save.keyEquivalentModifierMask, .command)
        XCTAssertFalse(file.items.contains { $0.title == save.title })

        let preview = try XCTUnwrap(file.items.first {
            $0.title == String(localized: "Show Preview", table: "Editor")
        })
        XCTAssertEqual(preview.keyEquivalent, "v")
        XCTAssertEqual(preview.keyEquivalentModifierMask, [.command, .shift])
        XCTAssertFalse(preview.isEnabled)
        let openIndex = try XCTUnwrap(file.items.firstIndex {
            $0.title == String(localized: "Open File…", table: "Interface")
        })
        let previewIndex = try XCTUnwrap(file.items.firstIndex { $0 === preview })
        let splitIndex = try XCTUnwrap(file.items.firstIndex {
            $0.title == String(localized: "Show Side by Side", table: "Editor")
        })
        let split = file.items[splitIndex]
        XCTAssertTrue(split.isAlternate)
        XCTAssertEqual(split.keyEquivalent, "v")
        XCTAssertEqual(split.keyEquivalentModifierMask, [.command, .shift, .option])
        XCTAssertFalse(split.isEnabled, "There is no focused previewable file")
        XCTAssertLessThan(openIndex, previewIndex)
        XCTAssertEqual(splitIndex, previewIndex + 1, "Option must replace the neighboring default item")
        let allItems = main.items.compactMap(\.submenu).flatMap(\.items)
        for (key, modifiers) in [("s", NSEvent.ModifierFlags.command),
                                 ("v", [.command, .shift]), ("v", [.command, .shift, .option])] {
            XCTAssertEqual(allItems.filter {
                $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers
            }.count, 1, "Each command must have one native shortcut")
        }
        XCTAssertFalse(edit.items.contains {
            [String(localized: "Unified", table: "Git"),
             String(localized: "Split", table: "Git")].contains($0.title)
        }, "Edit must no longer contain Diff layout commands")
    }

    @MainActor
    func testEditDeleteUsesNativeMenuShortcut() throws {
        let menu = try XCTUnwrap(NSApp.mainMenu)
        let editMenu = try XCTUnwrap(menu.items.compactMap(\.submenu).first(where: { submenu in
            submenu.items.contains { $0.action == #selector(TreeKeyboardView.copy(_:)) }
                && submenu.items.contains { $0.action == #selector(TreeKeyboardView.paste(_:)) }
        }))
        let matches = editMenu.items.filter {
            $0.action == #selector(TreeKeyboardView.delete(_:))
        }
        XCTAssertEqual(matches.count, 1)
        let delete = try XCTUnwrap(matches.first)
        XCTAssertEqual(delete.keyEquivalent, String(UnicodeScalar(NSBackspaceCharacter)!))
        XCTAssertTrue(delete.keyEquivalentModifierMask.isEmpty)
    }

    @MainActor
    func testPanelItemsDoNotReconfigureUnrelatedEditShortcut() throws {
        let main = try XCTUnwrap(NSApp.mainMenu)
        let panel = try XCTUnwrap(main.items.first {
            $0.title == WorkspaceMenuTitles.workspace
        }?.submenu)
        let edit = try XCTUnwrap(main.items.compactMap(\.submenu).first { menu in
            menu.items.contains { $0.action == #selector(TreeKeyboardView.copy(_:)) }
                && menu.items.contains { $0.action == #selector(TreeKeyboardView.paste(_:)) }
        })
        let delete = try XCTUnwrap(edit.items.first {
            $0.action == #selector(TreeKeyboardView.delete(_:))
        })
        let originalKey = delete.keyEquivalent
        let originalMask = delete.keyEquivalentModifierMask
        defer {
            delete.keyEquivalent = originalKey
            delete.keyEquivalentModifierMask = originalMask
        }
        delete.keyEquivalentModifierMask = .command
        XCTAssertEqual(delete.keyEquivalentModifierMask, .command)

        let unrelated = NSMenuItem(title: "Panel Probe", action: nil, keyEquivalent: "")
        panel.addItem(unrelated)
        defer { panel.removeItem(unrelated) }
        XCTAssertEqual(delete.keyEquivalentModifierMask, .command,
                       "Adding a Panel row must not reconfigure the unrelated Edit menu")

        let deleteIndex = edit.index(of: delete)
        XCTAssertGreaterThanOrEqual(deleteIndex, 0)
        edit.removeItem(delete)
        edit.insertItem(delete, at: deleteIndex)
        XCTAssertEqual(delete.keyEquivalent, originalKey,
                       "Re-registering the actual native Delete item must restore its shortcut")
        XCTAssertTrue(delete.keyEquivalentModifierMask.isEmpty)
    }

    @MainActor
    func testSystemMenuTrackingPinsPresentationUntilEndNotification() throws {
        let appDelegate = try XCTUnwrap(NSApp.servicesProvider as? BaileyApplicationDelegate)
        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        let workspace = try XCTUnwrap(mainMenu.items.first {
            $0.title == WorkspaceMenuTitles.workspace
        }?.submenu)
        let tabs = try XCTUnwrap(workspace.items.first { $0.title == WorkspaceMenuTitles.tabs }?.submenu)
        XCTAssertTrue(workspace.supermenu === mainMenu)
        XCTAssertTrue(tabs.supermenu === workspace)
        let presentation = appDelegate.menuPresentation
        let changes = Mutex<Int>(0)
        withObservationTracking {
            _ = presentation.panelEntries(for: nil)
            _ = presentation.projectEntries(for: [])
        } onChange: {
            changes.withLock { $0 += 1 }
        }

        XCTAssertNil(presentation.tracked)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: tabs)
        XCTAssertNil(presentation.tracked, "A submenu does not own native menu-bar tracking")
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: mainMenu)
        XCTAssertNotNil(presentation.tracked)
        XCTAssertEqual(changes.withLock { $0 }, 0,
                       "Opening a menu must not invalidate native Window commands")

        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: NSMenu())
        XCTAssertNotNil(presentation.tracked,
                        "Unrelated popup tracking must not release the system menu snapshot")
        XCTAssertEqual(changes.withLock { $0 }, 0)

        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: tabs)
        XCTAssertNotNil(presentation.tracked)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: mainMenu)
        XCTAssertNil(presentation.tracked)
        XCTAssertEqual(changes.withLock { $0 }, 1,
                       "Refresh the snapshot only after AppKit ends menu tracking")
    }

    @MainActor
    func testSwiftUIContextMenuShortcutsRegisterNativeKeyEquivalents() throws {
        let menu = NSHostingMenu(rootView: VStack {
            Button("Cut", action: {}).keyboardShortcut("x", modifiers: .command)
            Button("Copy", action: {}).keyboardShortcut("c", modifiers: .command)
            Button("Paste", action: {}).keyboardShortcut("v", modifiers: .command).disabled(true)
            Button("Move to Trash", role: .destructive, action: {})
                .keyboardShortcut(.delete, modifiers: [])
            Button("Close", action: {}).keyboardShortcut("w", modifiers: .command)
                .modifierKeyAlternate(.option) {
                    Button("Close Other Tabs", action: {})
                }
            Button("Stage All Changes", action: {})
                .keyboardShortcut("y", modifiers: [.command, .shift])
        })
        menu.update()
        let expected: [(String, String, NSEvent.ModifierFlags)] = [
            ("Cut", "x", .command), ("Copy", "c", .command),
            ("Paste", "v", .command), ("Close", "w", .command),
            ("Stage All Changes", "y", [.command, .shift]),
        ]
        for (title, key, flags) in expected {
            let item = try XCTUnwrap(menu.items.first { $0.title == title })
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, flags)
            XCTAssertNil(item.badge)
            XCTAssertTrue(item.accessibilityLabel()?.contains(title) == true)
        }
        let delete = try XCTUnwrap(menu.items.first { $0.title == "Move to Trash" })
        XCTAssertFalse(delete.keyEquivalent.isEmpty)
        XCTAssertTrue(delete.keyEquivalentModifierMask.isEmpty)
        XCTAssertFalse(try XCTUnwrap(menu.items.first { $0.title == "Paste" }).isEnabled)
        let closeIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == "Close" })
        let alternate = try XCTUnwrap(menu.items.first { $0.title == "Close Other Tabs" })
        XCTAssertTrue(alternate.isAlternate)
        XCTAssertTrue(alternate.keyEquivalentModifierMask.contains(.option))
        XCTAssertTrue(menu.items[closeIndex + 1] === alternate)
    }

    @MainActor
    func testNativeContextShortcutCanBeConditionalAndLocalized() throws {
        let menu = NSHostingMenu(rootView: VStack {
            Button("Commit Staged", action: {}).keyboardShortcut(nil as KeyboardShortcut?)
            Button("Commit Staged", action: {}).keyboardShortcut(.return, modifiers: .command)
            Button("新建文件夹…", action: {})
                .keyboardShortcut("n", modifiers: [.command, .option])
        })
        menu.update()
        XCTAssertTrue(menu.items[0].keyEquivalent.isEmpty)
        XCTAssertFalse(menu.items[1].keyEquivalent.isEmpty)
        XCTAssertEqual(menu.items[1].keyEquivalentModifierMask, .command)
        XCTAssertEqual(menu.items[2].keyEquivalent, "n")
        XCTAssertEqual(menu.items[2].keyEquivalentModifierMask, [.command, .option])
        XCTAssertEqual(menu.items[2].title, "新建文件夹…")
        XCTAssertTrue(menu.items.allSatisfy { $0.badge == nil })
    }

    @MainActor
    func testOwnedTreeContextUsesExactNativeMenuAfterResolvingTheClick() throws {
        let view = ContextMenuClickView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
        var clicked: Int?
        var nextTarget = 0
        var closed = 0
        var performed: [Int] = []
        view.onContextClick = { nextTarget += 1; clicked = nextTarget }
        let close = { clicked = nil; closed += 1 }
        view.makeOwnedMenu = {
            let capturedTarget = clicked
            return NSHostingMenu(rootView:
                Button("Same title", action: {
                    if let capturedTarget { performed.append(capturedTarget) }
                })
                .keyboardShortcut(capturedTarget == 1 ? KeyboardShortcut("j") : nil)
            )
        }
        let unrelated = NSHostingMenu(rootView:
            Button("Same title", action: {}).keyboardShortcut(KeyboardShortcut("j"))
        )

        for (index, eventType) in [NSEvent.EventType.rightMouseDown, .leftMouseDown].enumerated() {
            view.onMenuClosed = close
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: eventType, location: .zero, modifierFlags: index == 0 ? [] : .control,
                timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: index + 1, clickCount: 1, pressure: 1
            ))
            let menu = try XCTUnwrap(view.menu(for: event))
            XCTAssertTrue(menu === view.menu(for: event), "Only one menu and snapshot per click")
            XCTAssertEqual(clicked, index + 1)
            XCTAssertEqual(menu.items.map(\.keyEquivalent), [index == 0 ? "j" : ""])
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: unrelated)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: unrelated)
            XCTAssertEqual(clicked, index + 1)
            menu.performActionForItem(at: 0)
            XCTAssertEqual(performed, Array(1...(index + 1)))
            view.onMenuClosed = { XCTFail("A recycled view must not replace the open menu's close action") }
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
            XCTAssertNil(clicked)
            XCTAssertEqual(closed, index + 1)
        }
    }

    @MainActor
    func testOwnedTreeContextMatchesNativeAccessibilityMenuEntry() async throws {
        let model = TreeDisplayModel.Row(
            name: "fixture.txt", path: "/fixture/fixture.txt", isDirectory: false
        )
        let row = TreeFileRow(row: model, scale: 1, open: {}) { _ in EmptyView() }
        let legacy = NSHostingView(rootView: row.overlay {
            ContextMenuClickTarget(onContextClick: {}, onMenuClosed: {})
                .contextMenu { Button("Copy Path", action: {}) }
        })
        let candidate = NSHostingView(rootView: row.overlay {
            ContextMenuClickTarget(onContextClick: {}, onMenuClosed: {},
                                   accessibilityID: TreeRowStyle.fileAccessibilityID,
                                   menuContent: { Button("Copy Path", action: {}) })
        })
        let window = NSWindow(contentRect: .init(x: -1500, y: -1500, width: 300, height: 85),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func attribute(_ object: NSObject, _ key: String) -> Any? {
            guard object.responds(to: NSSelectorFromString(key)) else { return nil }
            return object.value(forKey: key)
        }
        func descendants(_ object: NSObject) -> [NSObject] {
            let children = attribute(object, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(object, "accessibilityChildren") as? [NSObject] ?? []
            return [object] + children.flatMap(descendants)
        }
        func inspect(_ host: NSView) async throws -> (row: [String], showMenu: Bool) {
            window.contentView = host
            window.orderFront(nil)
            let pid = ProcessInfo.processInfo.processIdentifier
            let ax = await Task.detached {
                var windows: CFTypeRef?
                return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                    kAXWindowsAttribute as CFString, &windows).rawValue
            }.value
            XCTAssertEqual(ax, AXError.success.rawValue)
            host.layoutSubtreeIfNeeded()
            let elements = (host.accessibilityChildren() as? [NSObject] ?? [])
                .flatMap(descendants)
            let file = try XCTUnwrap(elements.first {
                attribute($0, "accessibilityIdentifier") as? String == "bailey.tree.file"
            })
            XCTAssertEqual(attribute(file, "accessibilityRole") as? String, "AXButton")
            func actions(_ object: NSObject) -> [String] {
                attribute(object, "accessibilityActionNames") as? [String] ?? []
            }
            return (actions(file), elements.contains { actions($0).contains("AXShowMenu") })
        }

        let before = try await inspect(legacy)
        let after = try await inspect(candidate)
        XCTAssertEqual(after.row, before.row)
        XCTAssertEqual(after.showMenu, before.showMenu)

        func presenter(_ view: NSView) -> ContextMenuClickView? {
            view as? ContextMenuClickView ?? view.subviews.lazy.compactMap(presenter).first
        }
        let view = try XCTUnwrap(presenter(candidate))
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: .control,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let menu = try XCTUnwrap(view.menu(for: click))
        XCTAssertEqual(menu.accessibilityIdentifier(), TreeRowStyle.fileAccessibilityID,
                       "The native popup keeps the originating row's AX identifier")
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
    }

    @MainActor
    func testTreeContextClickTracksOnlyItsMenuAndClearsOnEnd() throws {
        let view = ContextMenuClickView(frame: CGRect(x: 0, y: 0, width: 120, height: 24))
        var contextClicks = 0
        var closed = 0
        view.onContextClick = { contextClicks += 1 }
        view.onMenuClosed = { closed += 1 }
        view.isExpectedMenu = { $0.title == "Files" }

        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1
        ))
        _ = view.menu(for: event)
        XCTAssertEqual(contextClicks, 1)
        let other = NSMenu(title: "Unrelated")
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: other)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: other)
        XCTAssertEqual(closed, 0, "An unrelated tracking menu must not consume the Files context")
        let menu = NSMenu(title: "Files")
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: NSMenu())
        XCTAssertEqual(closed, 0, "Unrelated menus cannot dismiss the Files context target")
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(closed, 1)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        XCTAssertEqual(closed, 1, "A menu can only close the same context once")
        view.stopObservingMenu()
    }

    func testStableStorageLocations() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertEqual(
            AppIdentity.configDirectory(),
            home.appendingPathComponent(AppIdentity.isDevelopment
                ? ".config/bailey-dev" : ".config/bailey", isDirectory: true)
        )
        XCTAssertEqual(AppIdentity.configURL(for: "chiimagnus.bailey"),
                       home.appendingPathComponent(".config/bailey/config.toml"))
        XCTAssertEqual(AppIdentity.configURL(for: "chiimagnus.bailey.dev"),
                       home.appendingPathComponent(".config/bailey-dev/config.toml"))
        XCTAssertEqual(AppIdentity.configURL(), AppIdentity.configURL(for: AppIdentity.bundleIdentifier))
        XCTAssertEqual(AppIdentity.historyDirectory.lastPathComponent,
                       AppIdentity.isDevelopment ? "bailey-dev" : "bailey")
        if AppIdentity.isDevelopment {
            XCTAssertNotEqual(AppIdentity.configDirectory(),
                              home.appendingPathComponent(".config/bailey"))
            XCTAssertNotEqual(AppIdentity.historyDirectory.lastPathComponent, "bailey")
        }
    }

    @MainActor
    func testHostSettingsStayWithinTheTestHome() throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try XCTUnwrap(environment["CFFIXED_USER_HOME"], "Run hosted tests with make test")
        XCTAssertEqual(environment["HOME"], path)
        let home = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        XCTAssertEqual(FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath(), home)
        let config = home.appendingPathComponent(".config/bailey-dev/config.toml")
        XCTAssertEqual(AppIdentity.configURL().resolvingSymlinksInPath(), config)
        _ = AppSettings.shared
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.path))
    }
}

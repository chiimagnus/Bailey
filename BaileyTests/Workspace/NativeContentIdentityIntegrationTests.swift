import AppKit
import ApplicationServices
import Observation
import SwiftUI
import WebKit
import XCTest
@testable import Bailey

/// Retained native File/Diff/Browser surfaces across the real pane component.
@MainActor
final class NativeContentIdentityIntegrationTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testSpaceSwitchMountCostWithOpenProjects() async throws {
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let other = try XCTUnwrap(manager.addSpace(named: "Other"))
        let first = manager.selectedSpaceID
        let projects = try (0...1).map { index -> Project in
            let root = fixture.appendingPathComponent("Project-\(index)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return Project(customDirectory: root.path, layout: manager.dockLayout)
        }
        manager.projects = projects
        manager.moveProject(projects[1].id, toSpace: other)
        manager.selectSpace(other)
        manager.selectSpace(first)

        let clock = ContinuousClock()
        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }

        for count in [8, 100] {
            var visible: [FileTab] = []
            for (index, project) in projects.enumerated() {
                let tabs = try (0..<count).map { tabIndex -> PaneTab in
                    let url = URL(fileURLWithPath: project.customDirectory)
                        .appendingPathComponent("file-\(tabIndex).txt")
                    try "Project \(index) tab \(tabIndex)\n".write(to: url, atomically: true, encoding: .utf8)
                    return PaneTab(content: .file(FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                                                          workspaceIdentity: nil)))
                }
                project.tabs = tabs
                let last = try XCTUnwrap(tabs.last)
                project.selectTab(last.id)
                guard case let .file(file) = last.content else { return XCTFail("Missing file fixture") }
                try await file.waitForText()
                visible.append(file)
            }
            func tabStripIDs(_ view: NSView) -> Set<ObjectIdentifier> {
                var ids = view.subviews.reduce(into: Set<ObjectIdentifier>()) { $0.formUnion(tabStripIDs($1)) }
                if let strip = view as? TreeKeyboardView, strip.accessibilityIdentifier() == "bailey.dock.tabstrip" {
                    ids.insert(ObjectIdentifier(strip))
                }
                return ids
            }
            var action: [Double] = []
            var mounted: [Double] = []
            var stableStrips: Set<ObjectIdentifier> = []
            var editors: [UUID: ObjectIdentifier] = [:]
            for turn in 0..<32 {
                let index = (turn + 1) % projects.count
                let target = visible[index]
                let start = clock.now
                manager.selectSpace(index == 0 ? first : other)
                let selected = start.duration(to: clock.now)
                try await wait {
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    return target.editorView?.window === window
                }
                let end = start.duration(to: clock.now)
                XCTAssertTrue(manager.selectedProject === projects[index])
                let strips = tabStripIDs(host)
                if turn == 0 {
                    XCTAssertFalse(strips.isEmpty)
                    stableStrips = strips
                } else {
                    XCTAssertEqual(strips, stableStrips, "Switching Spaces must not recreate the window's Dock strips")
                }
                let editor = ObjectIdentifier(try XCTUnwrap(target.editorView))
                if let previous = editors.updateValue(editor, forKey: target.id) {
                    XCTAssertEqual(editor, previous, "Returning to a project must reuse its editor")
                }
                if turn > 1 {
                    func milliseconds(_ elapsed: Duration) -> Double {
                        let parts = elapsed.components
                        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1.0e15
                    }
                    action.append(milliseconds(selected))
                    mounted.append(milliseconds(end))
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            func report(_ values: [Double]) -> String {
                let sorted = values.sorted()
                return String(format: "p50=%.2f p95=%.2f max=%.2f", sorted[15], sorted[28], sorted[29])
            }
            print("SPACE_SWITCH tabs=\(count) n=30 action_ms \(report(action)) mount_ms \(report(mounted))")
        }
    }

    func testMiddleMouseHitsRealDockTabAndClosesOnlyResolvedGroupTargets() async throws {
        for multiple in [false, true] {
            let application = WorkspaceApplication()
            let manager = application.makeWindow()
            defer { manager.windowClosed() }
            let project = Project(customDirectory: "/fixture/middle click", layout: manager.dockLayout)
            manager.projects = [project]
            manager.selectedProjectID = project.id
            let toolGroup = try XCTUnwrap(project.dock.group(containing: .git))
            XCTAssertTrue(project.dock.move(.files, into: toolGroup.id, index: 0))
            let empty = try XCTUnwrap(project.dock.root.groups.first { $0.isVacant })
            project.dock.activate(empty.id)
            project.dock.select(.files, activating: false)
            if multiple { project.dock.select(.git, activating: false, extending: .toggle) }
            let group = try XCTUnwrap(project.dock.group(containing: .git))
            let active = project.dock.activeGroupID
            let host = NSHostingView(rootView: DockTabGroupView(
                group: group, project: project, manager: manager,
                git: GitStatusModel(), dragging: DockTabDragCoordinator()
            ))
            let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 380, height: 180),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            manager.attach(to: window)
            window.orderFront(nil)
            defer { window.close() }
            func pointers(_ view: NSView) -> [ContextMenuClickView] {
                (view as? ContextMenuClickView).flatMap {
                    $0.onMiddleClick != nil ? [$0] : nil
                } ?? view.subviews.flatMap(pointers)
            }
            try await wait { host.layoutSubtreeIfNeeded(); return pointers(host).count == 2 }
            let tabs = pointers(host).sorted {
                $0.convert($0.bounds, to: host).minX < $1.convert($1.bounds, to: host).minX
            }
            let firstFrame = tabs[0].convert(tabs[0].bounds, to: host)
            let secondFrame = tabs[1].convert(tabs[1].bounds, to: host)
            XCTAssertEqual(firstFrame.minX - host.bounds.minX, 4, accuracy: 0.5)
            XCTAssertEqual(secondFrame.minX - firstFrame.maxX, 4, accuracy: 0.5)
            for frame in [firstFrame, secondFrame] {
                XCTAssertEqual(frame.height, 24, accuracy: 0.5)
                let top = host.isFlipped ? frame.minY - host.bounds.minY : host.bounds.maxY - frame.maxY
                XCTAssertEqual(top, 4, accuracy: 0.5)
                XCTAssertEqual(DockMetrics.standard.headerHeight - top - frame.height, 4, accuracy: 0.5)
            }
            let target = try XCTUnwrap(tabs.last)
            XCTAssertGreaterThan(target.bounds.width, 24,
                                 "A Dock tab must mount a nonempty native middle-click hit target")
            XCTAssertGreaterThan(target.bounds.height, 12)
            let point = target.convert(
                NSPoint(x: target.bounds.midX, y: target.bounds.midY), to: nil
            )
            let template = try XCTUnwrap(NSEvent.mouseEvent(
                with: .otherMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 917,
                clickCount: 1, pressure: 1
            ))
            let nativeEvent = try XCTUnwrap(template.cgEvent)
            nativeEvent.setIntegerValueField(.mouseEventButtonNumber, value: 2)
            let event = try XCTUnwrap(NSEvent(cgEvent: nativeEvent))
            XCTAssertEqual(event.buttonNumber, 2)
            XCTAssertEqual(event.windowNumber, window.windowNumber)
            target.otherMouseDown(with: event)
            try await wait { project.dock.group(containing: .git) == nil }
            XCTAssertNil(project.dock.group(containing: .git))
            XCTAssertEqual(project.dock.group(containing: .files) == nil, multiple)
            XCTAssertEqual(project.dock.activeGroupID, active, "Middle close never activates the clicked background group")
        }
    }

    func testStackMenuHidesAndRestoresTitleRowsWithoutRemountingTheEditor() async throws {
        final class MenuWindow: NSWindow {
            var permitsMenu = true
            override var isKeyWindow: Bool { permitsMenu }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("2026-12-24 01.36.40.txt")
        try "retained native editor".write(to: url, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        project.openFile(url.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected a source file") }
        try await file.waitForText()
        XCTAssertTrue(project.dock.compose(.files, with: .tab(tab.id)))
        let stack = try XCTUnwrap(project.dock.composition(containing: .files))
        XCTAssertTrue(project.dock.compose(.git, with: stack.item))
        project.selectTab(tab.id)

        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        let window = MenuWindow(contentRect: .init(x: -2200, y: -2200, width: 1100, height: 840),
                                styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        func target(in view: NSView) -> ContextMenuClickView? {
            if let pointer = view as? ContextMenuClickView, pointer.onMiddleClick != nil { return pointer }
            return view.subviews.lazy.compactMap { target(in: $0) }.first
        }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return file.editorView?.window === window && target(in: host) != nil
        }
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? FocusReportingTextView)
        let originalHeight = scroll.bounds.height
        XCTAssertGreaterThan(originalHeight, 0)
        XCTAssertTrue(window.makeFirstResponder(editor))

        func toggle(_ title: String, expecting state: NSControl.StateValue, authorized: Bool = true) throws {
            let pointer = try XCTUnwrap(target(in: host))
            let point = pointer.convert(CGPoint(x: pointer.bounds.midX, y: pointer.bounds.midY), to: nil)
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            let menu = try XCTUnwrap(pointer.menu(for: event))
            defer { NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu) }
            let label = String(localized: "Panel Title Rows", table: "Sidebar")
            let submenu = try XCTUnwrap(menu.item(withTitle: label)?.submenu)
            submenu.update()
            XCTAssertEqual(submenu.items.count, 3)
            let entry = try XCTUnwrap(submenu.item(withTitle: title))
            XCTAssertEqual(entry.state, state)
            window.permitsMenu = authorized
            defer { window.permitsMenu = true }
            submenu.performActionForItem(at: submenu.index(of: entry))
        }

        try toggle(url.lastPathComponent, expecting: .on)
        try await wait { host.layoutSubtreeIfNeeded(); return scroll.bounds.height > originalHeight + 4 }
        XCTAssertTrue(file.editorView === scroll && scroll.documentView === editor)
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(project.dock.activeMember, .tab(tab.id))
        XCTAssertTrue(project.dock.composition(containing: .tab(tab.id))?.isTitleHidden(.tab(tab.id)) == true)
        XCTAssertTrue(project.dock.isMemberVisible(.files) && project.dock.isMemberVisible(.git))

        try toggle(url.lastPathComponent, expecting: .off, authorized: false)
        XCTAssertTrue(project.dock.composition(containing: .tab(tab.id))?.isTitleHidden(.tab(tab.id)) == true)
        let tools: [DockItem] = [.files, .git]
        for tool in tools {
            try toggle(tool.label(project: project), expecting: .on)
            XCTAssertTrue(project.dock.isMemberVisible(tool))
            XCTAssertTrue(project.dock.composition(containing: tool)?.isTitleHidden(tool) == true)
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(project.dock.composition(containing: .tab(tab.id))?.hiddenTitles, [.tab(tab.id), .files, .git])
        try toggle(url.lastPathComponent, expecting: .off)
        for tool in tools {
            host.layoutSubtreeIfNeeded()
            try toggle(tool.label(project: project), expecting: .off)
        }
        try await wait { host.layoutSubtreeIfNeeded(); return abs(scroll.bounds.height - originalHeight) < 1 }
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertNil(project.dock.composition(containing: .tab(tab.id))?.hiddenTitles)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "retained native editor")
    }

    func testScopedShortcutChecksItsExactNativeResponderWithoutRequiringAFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config.toml")
        try Data("shortcuts.previous-tab = \"shift+j\"\n".utf8).write(to: config)
        let settings = AppSettings(configURL: config)
        let strip = TreeKeyboardView()
        let owner = TreeKeyboardOwner()
        owner.view = strip
        let unrelated = TreeKeyboardView()
        let anotherOwner = TreeKeyboardOwner()
        anotherOwner.view = unrelated
        let input = NSTextField(string: "")
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 100))
        [strip, unrelated, input].forEach { view.addSubview($0) }
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 220, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        let otherWindow = NSWindow(contentRect: window.frame,
                                   styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer { otherWindow.close() }

        XCTAssertTrue(window.makeFirstResponder(strip))
        XCTAssertTrue(owner.ownsKeyboard(in: window))
        XCTAssertFalse(anotherOwner.ownsKeyboard(in: window))
        XCTAssertFalse(owner.ownsKeyboard(in: otherWindow))
        XCTAssertEqual(settings.shortcut(for: .previousTab, allowingScopedOverrides: owner.ownsKeyboard(in: window))?.keycaps,
                       ["⇧", "J"])
        owner.view = unrelated
        XCTAssertFalse(owner.ownsKeyboard(in: window), "A remounted owner must not recognize its retired view")
        XCTAssertTrue(window.makeFirstResponder(unrelated))
        XCTAssertTrue(owner.ownsKeyboard(in: window))
        owner.view = strip
        XCTAssertTrue(window.makeFirstResponder(strip))
        strip.isHidden = true
        XCTAssertFalse(owner.ownsKeyboard(in: window))
        strip.isHidden = false
        XCTAssertTrue(window.makeFirstResponder(input))
        XCTAssertFalse(owner.ownsKeyboard(in: window))
        XCTAssertNotEqual(settings.shortcut(for: .previousTab, allowingScopedOverrides: owner.ownsKeyboard(in: window))?.keycaps,
                          ["⇧", "J"])
    }

    func testTabStripNativeKeyboardNavigatesWithoutDisplayingUntilReturn() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/keyboard", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let group = try XCTUnwrap(project.dock.group(containing: .files))
        let host = NSHostingView(rootView: DockTabGroupView(
            group: group, project: project, manager: manager, git: GitStatusModel(),
            dragging: DockTabDragCoordinator()
        ))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 360, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func strip(_ view: NSView) -> TreeKeyboardView? {
            if let keyboard = view as? TreeKeyboardView,
               keyboard.accessibilityIdentifier() == "bailey.dock.tabstrip" { return keyboard }
            return view.subviews.lazy.compactMap(strip).first
        }
        try await wait { host.layoutSubtreeIfNeeded(); return strip(host) != nil }
        let keyboard = try XCTUnwrap(strip(host))
        XCTAssertTrue(window.makeFirstResponder(keyboard))
        func key(_ code: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
            keyboard.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
            )))
            host.layoutSubtreeIfNeeded()
        }
        try key(119)
        XCTAssertEqual(project.dock.group(containing: .files)?.selected, .files)
        try key(36)
        XCTAssertEqual(project.dock.group(containing: .git)?.selected, .git)
        try key(115)
        try key(49)
        XCTAssertEqual(project.dock.group(containing: .files)?.selected, .files)
        XCTAssertTrue(window.firstResponder === keyboard)
    }

    func testPaneTabChromeTracksContentDirtyAndAutomaticTitleDirectly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("label.swift")
        try "original\n".write(to: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        let chrome = PaneTabItem(
            tab: tab, isDisplayed: true, isPaneFocused: true, isContextTarget: false,
            select: {}
        )
        let dirty = expectation(description: "The real tab chrome observes the file's dirty state")
        withObservationTracking({ _ = chrome.body }) { dirty.fulfill() }
        file.replaceFixtureText("unsaved\n")
        file.refreshDirtyState()
        await fulfillment(of: [dirty], timeout: 1)
        XCTAssertTrue(file.isDirty)

        XCTAssertEqual(tab.displayTitle, "label.swift",
                       "The tab title follows its file instead of an editable alias")
    }

    func testRetainedTabChromeDoesNotOwnClosedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("closed.swift")
        try "let value = 1\n".write(to: path, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.openFile(path.path)
        weak var retainedTab: PaneTab?
        weak var retainedFile: FileTab?
        let chrome: PaneTabItem
        do {
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else { return XCTFail("Expected file tab") }
            try await file.waitForText()
            retainedTab = tab
            retainedFile = file
            chrome = PaneTabItem(tab: tab, isDisplayed: true, isPaneFocused: true,
                                 isContextTarget: false, select: {})
        }
        let host = NSHostingView(rootView: chrome)
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 320, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        manager.close(project)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertNil(retainedTab, "A cached tab strip must not own a closed tab")
        XCTAssertNil(retainedFile, "A cached tab strip must not own the closed document")
        XCTAssertTrue(window.contentView === host)
        withExtendedLifetime(chrome) {}
    }

    func testCommandPaletteBackdropCanDismissThroughAccessibility() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.toggleCommandPalette()
        XCTAssertTrue(manager.isCommandPaletteVisible)

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 900, height: 650),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: CommandPaletteView(manager: manager))
        host.frame = window.contentView?.bounds ?? .zero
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
        window.displayIfNeeded()

        func attribute(_ element: NSObject, _ name: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(name)) else { return nil }
            return element.value(forKey: name)
        }
        func descendants(_ element: NSObject) -> [NSObject] {
            let children = attribute(element, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(element, "accessibilityChildren") as? [NSObject] ?? []
            return [element] + children.flatMap(descendants)
        }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let scroll = try XCTUnwrap(scrolls(host).first {
            ($0.documentView?.frame.height ?? 0) > $0.contentSize.height
        })
        let initialHeight = try XCTUnwrap(scroll.documentView?.frame.height)
        for fraction in [0.5, 1.0, 0.0] {
            let offset = max(0, initialHeight - scroll.contentSize.height) * fraction
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(scroll.contentView)
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let height = try XCTUnwrap(scroll.documentView?.frame.height)
            print("PALETTE_EXTENT fraction=\(fraction) initial=\(initialHeight) height=\(height)")
            XCTAssertEqual(height, initialHeight, accuracy: 1,
                           "Materializing command rows cannot change the scroll extent")
        }
        let accessibility = (host.accessibilityChildren() as? [NSObject] ?? [])
            .flatMap(descendants)
        let dismiss = try XCTUnwrap(accessibility.first {
            attribute($0, "accessibilityIdentifier") as? String == "bailey.commandPalette.dismiss"
        }, "A tappable modal backdrop needs a keyboard-independent accessibility close action")
        XCTAssertEqual(attribute(dismiss, "accessibilityRole") as? String, "AXButton")
        let selector = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(dismiss.responds(to: selector))
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let invoke = unsafeBitCast(dismiss.method(for: selector), to: Action.self)
        XCTAssertTrue(invoke(dismiss, selector))
        XCTAssertFalse(manager.isCommandPaletteVisible)
    }

    func testCommandPaletteViewportFitsLiveInterfaceFontAndWindowSize() async throws {
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        defer { settings.panelFontSize = original }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.toggleCommandPalette()
        let host = NSHostingView(rootView: CommandPaletteView(manager: manager))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 900, height: 650),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        try await wait { host.layoutSubtreeIfNeeded(); return !scrolls(host).isEmpty }
        let scroll = try XCTUnwrap(scrolls(host).first)
        for font in [8.0, 17, 32] {
            settings.panelFontSize = font
            for size in [CGSize(width: 340, height: 220), CGSize(width: 900, height: 650), CGSize(width: 1600, height: 1000)] {
                window.setContentSize(size)
                for _ in 0..<4 {
                    host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertTrue(scrolls(host).contains { $0 === scroll })
                let frame = scroll.convert(scroll.bounds, to: host)
                XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "font=\(font) size=\(size) viewport=\(frame)")
                XCTAssertGreaterThan(frame.height, 0)
            }
        }
    }

    func testSSHFolderPickerBackdropExposesNativeCancelPress() async throws {
        var canceled = 0
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 900, height: 650),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: SSHFolderPickerView(
            hosts: ["test-server"],
            onCancel: { canceled += 1 },
            onChoose: { _, _ in }
        ))
        host.frame = window.contentView?.bounds ?? .zero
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
        window.displayIfNeeded()

        func attribute(_ element: NSObject, _ name: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(name)) else { return nil }
            return element.value(forKey: name)
        }
        func descendants(_ element: NSObject) -> [NSObject] {
            let children = attribute(element, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(element, "accessibilityChildren") as? [NSObject] ?? []
            return [element] + children.flatMap(descendants)
        }
        let elements = (host.accessibilityChildren() as? [NSObject] ?? [])
            .flatMap(descendants)
        let dismiss = try XCTUnwrap(elements.first {
            attribute($0, "accessibilityIdentifier") as? String == "bailey.sshFolderPicker.dismiss"
        }, "The tappable SSH picker backdrop must expose its own cancel action")
        XCTAssertEqual(attribute(dismiss, "accessibilityRole") as? String, "AXButton")
        let selector = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(dismiss.responds(to: selector))
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let invoke = unsafeBitCast(dismiss.method(for: selector), to: Action.self)
        XCTAssertTrue(invoke(dismiss, selector))
        XCTAssertEqual(canceled, 1)
    }

    func testTerminalOverlayScrollbarOffersNativeAccessibleScrollActions() {
        let scroll = OverlayScrollbarView(frame: CGRect(x: 0, y: 0, width: 14, height: 250))
        var requests: [Double] = []
        scroll.onScroll = { requests.append($0) }
        scroll.update(position: 0.4, proportion: 0.2, active: true)
        XCTAssertTrue(scroll.isAccessibilityElement())
        XCTAssertEqual(scroll.accessibilityRole(), .scrollBar)
        XCTAssertEqual(scroll.accessibilityOrientation(), .vertical)
        XCTAssertEqual(scroll.accessibilityValue() as? Double, 0.4)
        XCTAssertEqual(scroll.accessibilityMinValue() as? Double, 0)
        XCTAssertEqual(scroll.accessibilityMaxValue() as? Double, 1)

        XCTAssertTrue(scroll.accessibilityPerformIncrement())
        XCTAssertEqual(requests.last ?? -1, 0.6, accuracy: 0.0001)
        XCTAssertTrue(scroll.accessibilityPerformDecrement())
        XCTAssertEqual(requests.last ?? -1, 0.4, accuracy: 0.0001)
        scroll.setAccessibilityValue(NSNumber(value: 0.9))
        XCTAssertEqual(requests.last ?? -1, 0.9, accuracy: 0.0001)
        scroll.update(position: 0.9, proportion: 0.2, active: false)
        XCTAssertFalse(scroll.isAccessibilityElement(),
                       "A terminal without scrollback must not expose an inert scrollbar")
    }

    func testTabSwitcherOwnsInputAboveNativeDockGroups() async throws {
        final class FocusWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let tabs = (0..<2).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        for tab in tabs { project.append(tab) }
        let filesGroup = try XCTUnwrap(project.dock.group(containing: .files))
        let originalGroup = try XCTUnwrap(project.dock.activeGroupID)
        XCTAssertNotEqual(originalGroup, filesGroup.id)
        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        let window = FocusWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.find(DockPressView.self, in: host)?.preparePress != nil
        }
        let reader = try XCTUnwrap(find(DockPressView.self, in: host))
        let filesFrame = try XCTUnwrap(DockLayout(project.dock.root, in: reader.bounds).panes
            .first(where: { $0.id == filesGroup.id })?.frame)
        let point = CGPoint(x: filesFrame.midX, y: filesFrame.midY)
        XCTAssertTrue(manager.tabSwitcher.cycle(in: manager, reverse: false, holdingControl: true))
        // The native reader also observes events over the floating switcher.
        XCTAssertNil(reader.preparePress?(point, window))
        XCTAssertEqual(project.dock.activeGroupID, originalGroup)
        XCTAssertEqual(project.selectedTabID, tabs.last?.id)
        XCTAssertTrue(manager.tabSwitcher.isPresented)
        manager.tabSwitcher.finish()
        XCTAssertEqual(project.selectedTabID, tabs.first?.id)
        XCTAssertFalse(manager.tabSwitcher.isPresented)
        try XCTUnwrap(reader.preparePress?(point, window))()
        XCTAssertEqual(project.dock.activeGroupID, filesGroup.id)
    }

    func testTabSwitcherCardsAndViewportFollowInterfaceFont() async throws {
        let settings = AppSettings.shared
        let previous = settings.panelFontSize
        defer { settings.panelFontSize = previous }
        settings.panelFontSize = 17
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher Scale", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let tabs = (0..<8).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        for tab in tabs { project.append(tab) }
        let selected = project.selectedTabID
        XCTAssertTrue(manager.tabSwitcher.cycle(in: manager, reverse: false, holdingControl: true))
        let highlighted = manager.tabSwitcher.highlightedTabID
        let host = NSHostingView(rootView: TabSwitcherOverlay(project: project, controller: manager.tabSwitcher))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1200, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }
        try await wait { host.layoutSubtreeIfNeeded(); return views(host).contains { $0 is NSScrollView } }
        let scroll = try XCTUnwrap(views(host).compactMap { $0 as? NSScrollView }.first)
        func cardSize() throws -> CGSize {
            try XCTUnwrap(views(host).first { String(describing: type(of: $0)) == "TabSwitcherInteractionNSView" }).bounds.size
        }
        try await wait { host.layoutSubtreeIfNeeded(); return (try? cardSize()) != nil }
        let normal = try cardSize()
        for font in [8.0, 13, 17, 23, 32, 17] {
            settings.panelFontSize = font
            for size in [CGSize(width: 1200, height: 800), CGSize(width: 260, height: 190)] {
                window.setContentSize(size)
                for _ in 0..<5 {
                    host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    try await Task.sleep(for: .milliseconds(30))
                }
                XCTAssertTrue(views(host).contains { $0 === scroll })
                let frame = scroll.convert(scroll.bounds, to: host)
                XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), "font=\(font) size=\(size) viewport=\(frame)")
                let card = try cardSize()
                XCTAssertGreaterThan(card.height, 0)
                XCTAssertLessThanOrEqual(card.width, scroll.bounds.width + 1)
                XCTAssertLessThanOrEqual(card.height, scroll.bounds.height + 1,
                                         "The title and thumbnail should fit together in this viewport")
                if size.width == 1200 {
                    XCTAssertEqual(card.width, normal.width * settings.interfaceChromeScale, accuracy: 1)
                    XCTAssertEqual(card.height, normal.height * settings.interfaceChromeScale, accuracy: 1)
                }
                XCTAssertEqual(project.selectedTabID, selected)
                XCTAssertEqual(manager.tabSwitcher.highlightedTabID, highlighted)
            }
        }
    }

    func testTabSwitcherCardsExposeNativePressToSelectTheirRealTabs() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher AX", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let target = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        let other = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(target)
        project.append(other)
        XCTAssertEqual(project.selectedTabID, other.id)
        XCTAssertTrue(manager.tabSwitcher.cycle(in: manager, reverse: false, holdingControl: true))

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1000, height: 650),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: TabSwitcherOverlay(project: project,
                                                               controller: manager.tabSwitcher))
        host.frame = window.contentView?.bounds ?? .zero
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
        window.displayIfNeeded()

        func attribute(_ node: NSObject, _ name: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(name)) else { return nil }
            return node.value(forKey: name)
        }
        func all(_ node: NSObject) -> [NSObject] {
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return [node] + children.flatMap(all)
        }
        let buttons = (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(all)
        let targetLabel = String(
            localized: "Tab \(1), \(target.displayTitle)", table: "Workspace",
            comment: "Accessibility label for a tab. The placeholders are its position and title."
        )
        let candidate = try XCTUnwrap(buttons.first { node in
            attribute(node, "accessibilityLabel") as? String == targetLabel
        })
        XCTAssertEqual(attribute(candidate, "accessibilityRole") as? String, "AXButton")
        let press = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(candidate.responds(to: press))
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let invoke = unsafeBitCast(candidate.method(for: press), to: Action.self)
        XCTAssertTrue(invoke(candidate, press))
        XCTAssertEqual(project.selectedTabID, target.id,
                       "Native accessibility must select the same tab as the pointer")
    }

    func testDockAccentUsesReactiveWindowAppearanceWithoutGrantingNativeInput() async throws {
        let (root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("table.csv")
        try "Name,Value\nAlpha,25\n".write(to: url, atomically: true, encoding: .utf8)
        let settings = AppSettings.shared
        let previousTheme = settings.themeDark
        defer { settings.themeDark = previousTheme }
        settings.themeDark = "Adwaita Dark"
        XCTAssertEqual(Theme.terminal(dark: true).name, "Adwaita Dark")
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(url.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        let item = DockItem.tab(tab.id)
        let group = try XCTUnwrap(project.dock.group(containing: item))
        let git = GitStatusModel()
        let dragging = DockTabDragCoordinator()
        func view(_ state: ControlActiveState, appearsActive: Bool) -> some View {
            DockTabGroupView(group: group, project: project, manager: manager,
                             git: git, dragging: dragging)
                .environment(\.colorScheme, .dark)
                .environment(\.controlActiveState, state)
                .environment(\.appearsActive, appearsActive)
                .background(Color(nsColor: Theme.terminal(dark: true).backgroundNSColor))
        }
        let host = NSHostingView(rootView: view(.key, appearsActive: true))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 480, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        func pointers(_ view: NSView) -> [ContextMenuClickView] {
            (view as? ContextMenuClickView).flatMap { $0.onMiddleClick != nil ? [$0] : nil }
                ?? view.subviews.flatMap(pointers)
        }
        func layout() {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
        try await wait { layout(); return pointers(host).count == 1 }
        let focus = try XCTUnwrap(find(DockGroupFocusView.self, in: host))
        XCTAssertFalse(window.isKeyWindow, "Host test must not claim desktop key focus")
        XCTAssertFalse(focus.canFocus?() ?? true, "An appearance override must not authorize native keyboard input")
        func tint() throws -> Double {
            layout()
            let pointer = try XCTUnwrap(pointers(host).first)
            let frame = pointer.convert(pointer.bounds, to: host)
            XCTAssertGreaterThan(frame.height, 10)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let sx = CGFloat(bitmap.pixelsWide) / host.bounds.width
            let sy = CGFloat(bitmap.pixelsHigh) / host.bounds.height
            let y = host.isFlipped ? frame.maxY - 2.5 : host.bounds.height - frame.minY - 2.5
            let row = Int(y * sy)
            let samples = (Int((frame.minX + frame.width / 3) * sx)..<Int((frame.maxX - frame.width / 3) * sx)).compactMap { x -> Double? in
                guard let c = bitmap.colorAt(x: x, y: row)?.usingColorSpace(.sRGB) else { return nil }
                return Double(c.blueComponent - c.redComponent)
            }.sorted()
            return try XCTUnwrap(samples.dropFirst(samples.count / 2).first)
        }
        // A SwiftUI window appearance update and the native focus gate are
        // separate inputs. Simulate both agreeing and arriving independently.
        let initiallyActive = try tint()
        print("DOCK_VISUAL initial=\(initiallyActive) native=\(window.isKeyWindow)")
        XCTAssertGreaterThan(initiallyActive, 0.14, "The displayed CSV tab must have an accent fill")
        host.rootView = view(.inactive, appearsActive: false)
        try await wait { (try? tint()).map { $0 < initiallyActive - 0.08 } == true }
        let inactive = try tint()
        XCTAssertLessThan(inactive, initiallyActive - 0.08)
        host.rootView = view(.key, appearsActive: false)
        try await wait { (try? tint()).map { $0 > inactive + 0.08 } == true }
        let restored = try tint()
        XCTAssertGreaterThan(restored, inactive + 0.08)
        XCTAssertEqual(restored, initiallyActive, accuracy: 0.04)
        XCTAssertFalse(focus.canFocus?() ?? true)
        project.dock.select(.files)
        try await wait { (try? tint()).map { $0 < restored - 0.08 } == true }
        XCTAssertLessThan(try tint(), restored - 0.08)
        project.selectTab(tab.id)
        try await wait { (try? tint()).map { abs($0 - restored) < 0.04 } == true }
        XCTAssertEqual(try tint(), restored, accuracy: 0.04)
        XCTAssertEqual(project.dock.activeGroupID, group.id)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Name,Value\nAlpha,25\n")
    }

    func testSettingsControlsUseTheDockHeaderAtBothPaneWidths() async throws {
        let manager = workspaceApplication.makeWindow()
        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close(); manager.windowClosed() }
        let presentation = try XCTUnwrap(manager.openSettings())

        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)

        func attribute(_ element: NSObject, _ name: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(name)) else { return nil }
            return element.value(forKey: name)
        }
        func element(_ identifier: String, in node: NSObject) -> NSObject? {
            if attribute(node, "accessibilityIdentifier") as? String == identifier { return node }
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return children.lazy.compactMap { element(identifier, in: $0) }.first
        }
        func mounted(_ identifier: String) async throws -> NSObject {
            try await wait {
                host.layoutSubtreeIfNeeded()
                return element(identifier, in: host) != nil
            }
            return try XCTUnwrap(element(identifier, in: host))
        }
        func frame(_ element: NSObject) throws -> CGRect {
            try XCTUnwrap(attribute(element, "accessibilityFrame") as? CGRect)
        }

        let content = try await mounted("bailey.settings.content")
        let back = try await mounted("bailey.dock.history.back")
        let tab = try await mounted("bailey.dock.settings")
        XCTAssertEqual(try frame(back).midY, try frame(tab).midY, accuracy: 2)
        XCTAssertGreaterThan(try frame(back).minY, try frame(content).maxY)
        XCTAssertEqual(attribute(content, "accessibilityLabel") as? String, SettingsPage.general.title)
        XCTAssertNil(element("bailey.settings.pageTitle", in: host))

        presentation.navigate(to: .spaces)
        let toggle = try await mounted("bailey.settings.spacesEnabled")
        XCTAssertEqual(try frame(toggle).midY, try frame(tab).midY, accuracy: 2)

        presentation.navigate(to: .shortcuts)
        let search = try await mounted("bailey.settings.shortcuts.search")
        let keySearch = try await mounted("bailey.settings.shortcuts.keySearch")
        XCTAssertNil(element("bailey.settings.spacesEnabled", in: host))
        XCTAssertEqual(try frame(search).midY, try frame(tab).midY, accuracy: 2)
        XCTAssertLessThan(try frame(search).maxX, try frame(keySearch).minX)

        presentation.shortcutSearch.query = "new-terminal"
        _ = try await mounted("bailey.settings.shortcuts.new-terminal")
        window.setContentSize(NSSize(width: 430, height: 650))
        let compactSearch = try await mounted("bailey.settings.shortcuts.openSearch")
        XCTAssertNil(element("bailey.settings.shortcuts.search", in: host))
        XCTAssertGreaterThan(try frame(compactSearch).minY, try frame(content).maxY)
        XCTAssertNotNil(element("bailey.settings.shortcuts.new-terminal", in: host))
    }

    func testPluginCenterSearchUsesTheDockHeaderAboveTwoColumns() async throws {
        let manager = workspaceApplication.makeWindow()
        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close(); manager.windowClosed() }
        let plugins = DockItem.tab(try XCTUnwrap(manager.openPluginCenter()).id)

        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)

        func attribute(_ element: NSObject, _ name: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(name)) else { return nil }
            return element.value(forKey: name)
        }
        func element(_ identifier: String, in node: NSObject) -> NSObject? {
            if attribute(node, "accessibilityIdentifier") as? String == identifier { return node }
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return children.lazy.compactMap { element(identifier, in: $0) }.first
        }
        func mounted(_ identifier: String) async throws -> NSObject {
            try await wait {
                host.layoutSubtreeIfNeeded()
                return element(identifier, in: host) != nil
            }
            return try XCTUnwrap(element(identifier, in: host))
        }
        func bounds(_ element: NSObject) throws -> CGRect {
            try XCTUnwrap(attribute(element, "accessibilityFrame") as? CGRect)
        }

        let header = try await bounds(mounted("bailey.dock.plugins"))
        let field = try await bounds(mounted("bailey.plugins.search"))
        let category = try await bounds(mounted("bailey.plugins.category"))
        XCTAssertEqual(field.midY, header.midY, accuracy: 2)
        XCTAssertEqual(category.midY, header.midY, accuracy: 2)
        XCTAssertLessThan(field.maxX, category.midX)
        let list = try await bounds(mounted("bailey.plugins.list"))
        let detail = try await bounds(mounted("bailey.plugins.detail"))
        XCTAssertLessThanOrEqual(list.maxX, detail.minX)
        XCTAssertGreaterThan(field.minY, list.maxY)
        XCTAssertGreaterThan(field.minY, detail.maxY)

        window.setContentSize(NSSize(width: 430, height: 650))
        let compact = try await bounds(mounted("bailey.plugins.openFilters"))
        XCTAssertNil(element("bailey.plugins.search", in: host))
        XCTAssertGreaterThan(compact.minY, list.maxY)
        XCTAssertNotNil(element("bailey.plugins.list", in: host))
        XCTAssertNotNil(element("bailey.plugins.detail", in: host))

        manager.openSettings()
        let settings = DockItem.tab(try XCTUnwrap(manager.activeTabWorkspace.builtinTab(.settings)).id)
        let dock = manager.activeTabWorkspace.dock
        XCTAssertTrue(dock.compose(settings, with: plugins))
        dock.select(settings)
        _ = try await mounted("bailey.dock.history.back")
        XCTAssertNil(element("bailey.plugins.openFilters", in: host))
        dock.select(plugins)
        _ = try await mounted("bailey.plugins.openFilters")
        XCTAssertNotNil(element("bailey.dock.history.back", in: host), "The shared controls stay in the window chrome")
    }

    func testDisplayedTabExposesRealAccessibilitySelection() async throws {
        let host = NSHostingView(rootView: TabItemChrome(
            systemImage: "doc", title: "Selected document", isDisplayed: true,
            isPaneFocused: false, isContextTarget: false, select: {}
        ))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 300, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)
        func attribute(_ element: NSObject, _ key: String) -> Any? {
            let selector = NSSelectorFromString(key == "accessibilitySelected" ? "isAccessibilitySelected" : key)
            guard element.responds(to: selector) else { return nil }
            return element.value(forKey: key)
        }
        func elements(_ element: NSObject) -> [NSObject] {
            let children = attribute(element, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(element, "accessibilityChildren") as? [NSObject] ?? []
            return [element] + children.flatMap(elements)
        }
        func tabs() -> [NSObject] {
            (host.accessibilityChildren() as? [NSObject] ?? []).flatMap(elements)
        }
        try await wait {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            return tabs().contains {
                (attribute($0, "accessibilityLabel") as? String ?? attribute($0, "accessibilityTitle") as? String) == "Selected document"
            }
        }
        XCTAssertTrue(tabs().contains {
            (attribute($0, "accessibilityLabel") as? String ?? attribute($0, "accessibilityTitle") as? String) == "Selected document"
                && attribute($0, "accessibilitySelected") as? Bool == true
        }, "The displayed tab must be AX selected, not just painted as selected")
        for displayed in [false, true] {
            for selected in [false, true] {
                for focused in [false, true] {
                    host.rootView = TabItemChrome(
                        systemImage: "doc", title: "Selected document", isDisplayed: displayed,
                        isSelected: selected, isPaneFocused: focused, isContextTarget: true,
                        select: {}
                    )
                    try await wait {
                        host.layoutSubtreeIfNeeded()
                        return tabs().contains {
                            attribute($0, "accessibilityLabel") as? String == "Selected document"
                                && attribute($0, "accessibilitySelected") as? Bool == (displayed || selected)
                        }
                    }
                }
            }
        }
    }

    // Host only the actual pane component, never a complete ContentView or Dock.
    private func panel(for tab: PaneTab) -> some View {
        PanelContentView(tab: tab, isFocused: false,
                         onFocused: {}, onNewBrowserTab: { _ in }, onNewFileTab: { _ in })
            .id(tab.id)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let matching = view as? T { return matching }
        return view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func wait(
        _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Workspace view did not settle", file: file, line: line)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func fixture() throws -> (URL, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("identity.swift")
        try "let identity = \"original A\"\n".write(to: file, atomically: true, encoding: .utf8)
        for args in [
            ["init", "-q"], ["config", "user.name", "Bailey Identity Test"],
            ["config", "user.email", "test@invalid"], ["config", "commit.gpgsign", "false"],
            ["config", "core.hooksPath", "/dev/null"], ["add", "."],
            ["commit", "-qm", "baseline"],
        ] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        return (root, file)
    }

    func testEveryDockHeaderExposesARealBlankWindowSurface() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-blank-header-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)

        func dragAreas(in view: NSView) -> [WindowDragAreaView] {
            let own = (view as? WindowDragAreaView).map { [$0] } ?? []
            return own + view.subviews.flatMap(dragAreas)
        }

        for (index, group) in project.dock.root.groups.enumerated() {
            let window = NSWindow(
                contentRect: NSRect(x: -2000, y: -2000, width: 420, height: 280),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: DockTabGroupView(
                group: group, project: project, manager: manager, git: GitStatusModel(),
                dragging: DockTabDragCoordinator(),
                leadingInset: DockMetrics.standard.itemSpacing + (index == 0 ? WindowChromeAccessor.leadingReserve : 0)
            ))
            window.contentView = host
            window.orderFront(nil)
            defer { window.close() }
            try await wait {
                host.layoutSubtreeIfNeeded()
                return dragAreas(in: host).contains { $0.bounds.width > 60 }
            }
            let blankAreas = dragAreas(in: host).map(\.bounds)
            XCTAssertTrue(blankAreas.contains { $0.width > 100 && abs($0.height - DockMetrics.standard.headerHeight) < 0.5 },
                          "Every Dock group must retain its full-height blank window drag surface")
        }
    }

    func testDockLayoutButtonUsesDisplayedTargetWithoutNativeKeyFocus() async throws {
        let (root, file) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try "changed\n".write(to: file, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.openDiff(repoRoot: root.path, path: file.lastPathComponent,
                         staged: false, untracked: false, origPath: nil)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .diff(let diff) = tab.content else { return XCTFail("Missing Diff") }
        try await wait { diff.canChangeLayout }
        let previous = diff.preferences.diffStyle
        defer { diff.preferences.diffStyle = previous }
        let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        let host = NSHostingView(rootView: DockTabGroupView(
            group: group, project: project, manager: manager, git: GitStatusModel(),
            dragging: DockTabDragCoordinator(), leadingInset: 80
        ).environment(\.controlActiveState, .key))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 480, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)
        XCTAssertFalse(window.isKeyWindow)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return dockAccessibilityElement(in: host, identifier: "bailey.diff.layout") != nil
                && dockAccessibilityElement(in: host, identifier: "bailey.dock.newTab") != nil
                && (dockTabViewport(in: host)?.bounds.width ?? 340) < 340
        }
        let button = try XCTUnwrap(dockAccessibilityElement(in: host, identifier: "bailey.diff.layout"))
        let add = try XCTUnwrap(dockAccessibilityElement(in: host, identifier: "bailey.dock.newTab"))
        let diffFrame = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSRect)
        let addFrame = try XCTUnwrap(add.value(forKey: "accessibilityFrame") as? NSRect)
        let strip = try XCTUnwrap(dockTabViewport(in: host))
        let viewport = window.convertToScreen(strip.convert(strip.bounds, to: nil))
        let header = window.convertToScreen(host.convert(host.bounds, to: nil))
        for frame in [diffFrame, addFrame] {
            XCTAssertEqual(frame.width, 24, accuracy: 0.5)
            XCTAssertEqual(frame.height, 24, accuracy: 0.5)
            XCTAssertEqual(frame.maxY, header.maxY - 4, accuracy: 0.5)
            XCTAssertEqual(frame.midY, viewport.midY, accuracy: 0.5)
        }
        let tabElement = try XCTUnwrap(dockAccessibilityElement(in: host, identifier: "bailey.tab.diff"))
        let tabFrame = try XCTUnwrap(tabElement.value(forKey: "accessibilityFrame") as? NSRect)
        XCTAssertEqual(viewport.maxX, tabFrame.maxX, accuracy: 0.5)
        XCTAssertEqual(header.maxX - addFrame.maxX, 4, accuracy: 0.5)
        XCTAssertEqual(addFrame.minX - diffFrame.maxX, 4, accuracy: 0.5)
        XCTAssertGreaterThan(diffFrame.minX - viewport.maxX, 40,
                             "Short tab strips leave the blank window drag surface before the trailing actions")
        let wideTabWidth = strip.bounds.width
        let press = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(button.responds(to: press))
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        let invoke = unsafeBitCast(button.method(for: press), to: Press.self)
        XCTAssertTrue(invoke(button, press))
        XCTAssertEqual(diff.preferences.diffStyle, previous.otherLayout,
                       "An explicit action on the displayed Diff is not a keyboard-focus request")
        XCTAssertFalse(window.isKeyWindow, "Changing layout must not take native input focus")
        // Cross both action-fit boundaries in each direction without replacing the native strip.
        let widths: [(CGFloat, CGFloat, Bool, Bool)] = [
            (162, 22, true, true), (161, 49, false, true), (134, 22, false, true),
            (133, 49, false, false), (110, 26, false, false), (134, 22, false, true),
            (162, 22, true, true), (480, wideTabWidth, true, true)
        ]
        for (width, tabWidth, hasDiff, hasAdd) in widths {
            window.setContentSize(NSSize(width: width, height: 280))
            try await wait {
                host.layoutSubtreeIfNeeded()
                return abs(host.bounds.width - width) < 0.5 && abs(strip.bounds.width - tabWidth) < 0.5
            }
            XCTAssertTrue(dockTabViewport(in: host) === strip)
            let layout = dockAccessibilityElement(in: host, identifier: "bailey.diff.layout")
            let newTab = dockAccessibilityElement(in: host, identifier: "bailey.dock.newTab")
            XCTAssertEqual(layout != nil, hasDiff)
            XCTAssertEqual(newTab != nil, hasAdd)
            if let newTab {
                let frame = try XCTUnwrap(newTab.value(forKey: "accessibilityFrame") as? NSRect)
                let header = window.convertToScreen(host.convert(host.bounds, to: nil))
                XCTAssertEqual(header.maxX - frame.maxX, 4, accuracy: 0.5)
                if let layout {
                    let diff = try XCTUnwrap(layout.value(forKey: "accessibilityFrame") as? NSRect)
                    XCTAssertEqual(frame.minX - diff.maxX, 4, accuracy: 0.5)
                }
            }
        }
        // Inactive comparisons are still real AX buttons. The accessible
        // press must activate the existing document, not merely its paint.
        let gitGroup = try XCTUnwrap(project.dock.root.groups.first { $0.items.contains(.git) })
        project.dock.select(.git)
        XCTAssertEqual(project.dock.activeGroupID, gitGroup.id)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return dockAccessibilityElement(in: host, identifier: "bailey.tab.diff") != nil
        }
        let comparison = try XCTUnwrap(dockAccessibilityElement(in: host, identifier: "bailey.tab.diff"))
        XCTAssertEqual(comparison.value(forKey: "accessibilityRole") as? String, "AXButton")
        let comparisonFrame = try XCTUnwrap(comparison.value(forKey: "accessibilityFrame") as? NSRect)
        let visibleStrip = window.convertToScreen(strip.convert(strip.bounds, to: nil))
        XCTAssertFalse(comparisonFrame.intersection(visibleStrip).isEmpty)
        XCTAssertTrue(comparison.responds(to: press))
        let selectComparison = unsafeBitCast(comparison.method(for: press), to: Press.self)
        XCTAssertTrue(selectComparison(comparison, press))
        XCTAssertEqual(project.dock.activeGroupID, group.id)
        XCTAssertTrue(project.focusedTab === tab)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertEqual(try Data(contentsOf: file), Data("changed\n".utf8))
    }

    private func dockAccessibilityElement(in node: NSObject, identifier: String) -> NSObject? {
        if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
           node.value(forKey: "accessibilityIdentifier") as? String == identifier { return node }
        guard node.responds(to: NSSelectorFromString("accessibilityChildren")) else { return nil }
        return (node.value(forKey: "accessibilityChildren") as? [NSObject] ?? [])
            .lazy.compactMap { self.dockAccessibilityElement(in: $0, identifier: identifier) }.first
    }

    private func dockTabViewport(in root: NSView) -> NSScrollView? {
        func scrolls(in view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrolls)
        }
        // The native viewport fits the tab content, not the taller outer header.
        return scrolls(in: root)
            .filter { (10..<30).contains($0.bounds.height) }
            .max { ($0.documentView?.frame.width ?? 0) < ($1.documentView?.frame.width ?? 0) }
    }

    func testStackedMarkdownSourceAndPreviewTransferOnlyThePressedVisibleMember() async throws {
        final class FocusWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        let (folder, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let markdown = folder.appendingPathComponent("stack.md")
        try "# Heading\n".write(to: markdown, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([folder])
        let project = try XCTUnwrap(manager.selectedProject)
        project.openFile(markdown.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected Markdown") }
        try await file.waitForText()
        project.setFilePreviewMode(.sideBySide, for: tab)
        let source = DockItem.tab(tab.id)
        let preview = DockItem.filePreview(tab.id)
        XCTAssertTrue(project.dock.compose(preview, with: source))
        let group = try XCTUnwrap(project.dock.group(containing: source))
        let composition = try XCTUnwrap(group.composition(containing: source))
        project.dock.select(.git)
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = FocusWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await wait {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return (self.find(DockPressView.self, in: host)?.bounds.height ?? 0) > 100
        }
        let reader = try XCTUnwrap(find(DockPressView.self, in: host))
        let frame = try XCTUnwrap(DockLayout(project.dock.root, in: reader.bounds).panes
            .first(where: { $0.id == group.id })?.frame)
        let metrics = DockMetrics.standard
        let body = frame.divided(atDistance: metrics.headerHeight, from: .minYEdge).remainder
        let layout = DockCompositionLayout(composition, in: CGRect(origin: .zero, size: body.size),
                                           metrics: metrics, collapsed: [])
        let sourceSection = try XCTUnwrap(layout.members.first { $0.id == source })
        let previewSection = try XCTUnwrap(layout.members.first { $0.id == preview })
        func point(_ rect: CGRect) -> CGPoint { CGPoint(x: body.minX + rect.midX, y: body.minY + rect.midY) }
        XCTAssertNil(reader.preparePress?(point(sourceSection.header), window))
        let divider = try XCTUnwrap(layout.dividers.first)
        XCTAssertNil(reader.preparePress?(point(divider.frame), window))
        XCTAssertEqual(project.dock.activeMember, .git)
        let sourcePress = try XCTUnwrap(reader.preparePress?(point(sourceSection.body), window))
        sourcePress()
        XCTAssertEqual(project.dock.activeMember, source)
        try XCTUnwrap(reader.preparePress?(point(previewSection.body), window))()
        XCTAssertEqual(project.dock.activeMember, preview)
        XCTAssertTrue(project.focusedTab === tab)
        XCTAssertTrue(project.dock.setMemberCollapsed(source, in: composition.id, collapsed: true))
        sourcePress()
        XCTAssertEqual(project.dock.activeMember, preview)
        XCTAssertFalse(project.dock.isMemberVisible(source))
    }

    func testDockBlankBodiesShowActionsForTheirWorkspaceAndDisappearWhenFilled() async throws {
        final class FocusWindow: NSWindow {
            override var isKeyWindow: Bool { true }
        }
        let (folder, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = FocusWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)

        func element(_ id: String) -> NSObject? {
            dockAccessibilityElement(in: host, identifier: id)
        }
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        let blankID = "bailey.tab.blank"
        let addProjectID = "bailey.blankTab.addProject"
        let terminalID = "bailey.blankTab.newTerminal"
        let openFileID = "bailey.blankTab.openFile"
        let browserID = "bailey.blankTab.openBrowser"
        XCTAssertNil(manager.selectedProject)
        try await wait { layout(); return element(addProjectID) != nil }
        XCTAssertNotNil(element(terminalID))
        XCTAssertNil(element(openFileID))
        XCTAssertNotNil(element(browserID))

        let settings = AppSettings.shared
        let previousSpacesEnabled = settings.spacesEnabled
        defer { settings.spacesEnabled = previousSpacesEnabled }
        let defaultSpace = manager.selectedSpaceID
        let scratchSpace = try XCTUnwrap(manager.addSpace(named: "Scratch", icon: "flask"))
        func showsContext(_ name: String) -> Bool {
            layout()
            let context = element("bailey.blankTab.context")
            return ["accessibilityValue", "accessibilityLabel"].contains { attribute in
                context?.value(forKey: attribute) as? String == name
            }
        }
        settings.spacesEnabled = true
        manager.selectSpace(scratchSpace)
        try await wait { showsContext("Scratch") }
        manager.updateSpace(scratchSpace, name: "Sketches", icon: "🎨")
        try await wait { showsContext("Sketches") }
        manager.selectSpace(defaultSpace)
        let defaultName = try XCTUnwrap(manager.selectedSpace?.displayName)
        try await wait { showsContext(defaultName) }
        settings.spacesEnabled = false
        try await wait { showsContext(String(localized: "Workspace", table: "Interface")) }

        manager.addLocalFolders([folder])
        let project = try XCTUnwrap(manager.selectedProject)
        let work = try XCTUnwrap(project.dock.root.groups.first(where: \.isVacant))
        XCTAssertTrue(project.dock.compose(.git, with: .files))
        XCTAssertEqual(project.dock.root.group(id: work.id)?.selected, .workspaceBlank(work.id))
        try await wait { layout(); return element(blankID) != nil }
        let blank = try XCTUnwrap(element(blankID))
        let blankFrame = try XCTUnwrap((blank.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue)
        let pane = try XCTUnwrap(DockLayout(project.dock.root, in: host.bounds).panes.first { $0.id == work.id })
        let horizontal = window.convertToScreen(host.convert(pane.frame, to: nil))
        XCTAssertTrue((horizontal.minX..<horizontal.maxX).contains(blankFrame.midX))
        XCTAssertNil(element(addProjectID))
        XCTAssertNotNil(element(terminalID))
        XCTAssertNotNil(element(openFileID))
        XCTAssertNotNil(element(browserID))
        XCTAssertNil(element("bailey.blankTab.newTab"))
        XCTAssertTrue(project.tabs.isEmpty)

        project.dock.select(.git)
        XCTAssertNotEqual(project.dock.activeGroupID, work.id)
        let browserAction = try XCTUnwrap(element(browserID))
        let press = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(browserAction.responds(to: press))
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        let invoke = unsafeBitCast(browserAction.method(for: press), to: Press.self)
        XCTAssertTrue(invoke(browserAction, press))
        let browser = try XCTUnwrap(project.selectedTab)
        guard case .browser = browser.content else { return XCTFail("Expected a browser tab") }
        XCTAssertEqual(project.dock.group(containing: .tab(browser.id))?.id, work.id)
        _ = invoke(browserAction, press)
        XCTAssertEqual(project.tabs.map(\.id), [browser.id], "A stale start-page action must not reopen content")
        manager.closePanel(.tab(browser.id), in: project)
        try await wait { layout(); return element(openFileID) != nil }

        project.openFile(url.path, inGroup: work.id)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected the newly opened source") }
        try await wait { layout(); return file.editorView?.window === window && element(blankID) == nil }
        XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.id, work.id)
        XCTAssertNil(element(openFileID))
        XCTAssertNil(element(terminalID))
        XCTAssertNil(element(browserID))
        manager.closePanel(.tab(tab.id), in: project)
        try await wait { layout(); return element(openFileID) != nil }
        XCTAssertNotNil(element(blankID))
        XCTAssertNil(element("bailey.blankTab.newTab"))
        XCTAssertTrue(project.tabs.isEmpty)
    }

    func testDockHeaderActionsPreserveNativeTabViewportAndExposeOnlyAvailableButtons() async throws {
        let (root, url) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let empty = try XCTUnwrap(project.dock.root.groups.first(where: { $0.isVacant }))
        let git = GitStatusModel()
        let dragging = DockTabDragCoordinator()
        func groupView(_ group: DockGroup, state: ControlActiveState) -> some View {
            DockTabGroupView(group: group, project: project, manager: manager, git: git, dragging: dragging)
                .environment(\.controlActiveState, state)
        }
        let host = NSHostingView(rootView: groupView(empty, state: .inactive))
        // Keep this non-key host outside every connected display. A fixed negative
        // origin can be a real display and activate the group's hover behavior.
        let leftEdge = NSScreen.screens.map { $0.frame.minX }.min() ?? 0
        let bottomEdge = NSScreen.screens.map { $0.frame.minY }.min() ?? 0
        let origin = CGPoint(x: leftEdge - 580, y: bottomEdge - 380)
        let window = NSWindow(contentRect: CGRect(origin: origin, size: CGSize(width: 480, height: 280)),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        window.setFrameOrigin(origin)
        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })

        func hasNewTabMenu() -> Bool {
            dockAccessibilityElement(in: host, identifier: "bailey.dock.newTab") != nil
        }
        func layout() { host.layoutSubtreeIfNeeded(); host.displayIfNeeded() }

        try await wait { layout(); return !hasNewTabMenu() }
        manager.openFile(url.path)
        let tab = try XCTUnwrap(project.selectedTab)
        let populated = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        XCTAssertEqual(project.dock.activeGroupID, populated.id)
        host.rootView = groupView(populated, state: .key)
        try await wait { layout(); return dockTabViewport(in: host) != nil }
        try await wait {
            layout()
            guard hasNewTabMenu(), let strip = dockTabViewport(in: host),
                  let document = strip.documentView else { return false }
            return abs(strip.contentView.bounds.width - document.frame.width) <= 1
        }
        let activeWidth = try XCTUnwrap(dockTabViewport(in: host)).bounds.width
        host.rootView = groupView(populated, state: .inactive)
        try await wait { layout(); return !hasNewTabMenu() }
        XCTAssertEqual(try XCTUnwrap(dockTabViewport(in: host)).bounds.width, activeWidth, accuracy: 0.1)

        host.rootView = groupView(populated, state: .key)
        try await wait { layout(); return hasNewTabMenu() }
        let filesGroup = try XCTUnwrap(project.dock.group(containing: .files))
        XCTAssertNotEqual(filesGroup.id, populated.id)
        project.dock.select(.files)
        XCTAssertEqual(project.dock.activeGroupID, filesGroup.id)
        XCTAssertFalse(window.frame.contains(NSEvent.mouseLocation), "This offscreen fixture must not be hovered")
        try await wait { layout(); return !hasNewTabMenu() }
        XCTAssertEqual(try XCTUnwrap(dockTabViewport(in: host)).bounds.width, activeWidth, accuracy: 0.1)
        project.selectTab(tab.id)
        try await wait { layout(); return hasNewTabMenu() }
        XCTAssertEqual(try XCTUnwrap(dockTabViewport(in: host)).bounds.width, activeWidth, accuracy: 0.1)
    }

    // Native scroll elasticity requires observing the actual Dock component,
    // not a hand-built replacement or a full ContentView host.
    func testDockTabStripOnlyBouncesWhenTabsOverflowAfterResizing() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-tab-bounce-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer { SessionStore.save(snapshots); TerminalHistoryStore.save(histories) }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let file = root.appendingPathComponent("a.swift")
        try "let value = 1\n".write(to: file, atomically: true, encoding: .utf8)
        manager.openFile(file.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let pane = try XCTUnwrap(project.selectedTab)
        let sourceGroup = try XCTUnwrap(project.dock.group(containing: .tab(pane.id)))
        let destinationGroup = try XCTUnwrap(project.dock.group(containing: .git))
        XCTAssertTrue(project.dock.move(.files, into: sourceGroup.id))
        XCTAssertTrue(project.dock.move(.tab(pane.id), into: destinationGroup.id))
        let tabGroup = try XCTUnwrap(project.dock.group(containing: .tab(pane.id)))
        XCTAssertTrue(tabGroup.items.contains(.git))
        XCTAssertTrue(tabGroup.items.contains(.tab(pane.id)))

        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: 1700, height: 440),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        // Mount the actual production group/tab strip, not the entire Dock
        // tree or a separate test implementation of scroll behavior.
        let host = NSHostingView(rootView: DockTabGroupView(
            group: tabGroup, project: project, manager: manager,
            git: GitStatusModel(), dragging: DockTabDragCoordinator(),
            leadingInset: WindowChromeAccessor.leadingReserve + DockMetrics.standard.itemSpacing
        ))
        window.contentView = host
        window.orderFront(nil)

        try await wait {
            host.layoutSubtreeIfNeeded()
            guard let scroll = dockTabViewport(in: host) else { return false }
            return (scroll.documentView?.frame.width ?? 0) > 100
                && abs((scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width) <= 1
        }
        let wide = try XCTUnwrap(dockTabViewport(in: host))
        XCTAssertLessThanOrEqual(
            (wide.documentView?.frame.width ?? 0) - wide.contentView.bounds.width, 1
        )
        XCTAssertEqual(wide.horizontalScrollElasticity, .none,
                       "Short tab strips must not bounce horizontally")

        window.setContentSize(NSSize(width: 180, height: 440))
        try await wait {
            host.layoutSubtreeIfNeeded()
            guard let scroll = dockTabViewport(in: host) else { return false }
            return (scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width > 50
        }
        let narrow = try XCTUnwrap(dockTabViewport(in: host))
        let before = narrow.contentView.bounds.minX
        narrow.contentView.scroll(to: NSPoint(x: before + 35, y: 0))
        narrow.reflectScrolledClipView(narrow.contentView)
        XCTAssertGreaterThan(narrow.contentView.bounds.minX, before + 15,
                             "Overflowing tabs must remain horizontally scrollable")

        window.setContentSize(NSSize(width: 1700, height: 440))
        try await wait {
            host.layoutSubtreeIfNeeded()
            guard let scroll = dockTabViewport(in: host) else { return false }
            return (scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width <= 1
        }
        XCTAssertEqual(try XCTUnwrap(dockTabViewport(in: host)).horizontalScrollElasticity, .none,
                       "Tabs must stop bouncing when the panel widens again")
    }

    func testMarkdownPreviewRespectsDockHeaderBoundary() async throws {
        let settings = AppSettings.shared
        let previousSize = settings.panelFontSize
        defer { settings.panelFontSize = previousSize }
        settings.panelFontSize = 17
        let (root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("reader.md")
        let source = (0..<80).map { "# Heading \($0)\n\nA paragraph of readable text with a long enough line.\n" }.joined(separator: "\n")
        try source.write(to: url, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(url.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected Markdown file") }
        XCTAssertTrue(file.setFilePreview(false))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1100, height: 650),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        func layout() { host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            let own = (view as? NSScrollView).map { [$0] } ?? []
            return own + view.subviews.flatMap(scrolls)
        }
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: host) }
        try await wait { layout(); return file.editorView?.window === window }
        let editor = try XCTUnwrap(file.editorView as? NSScrollView)
        let editorFrame = frame(editor)
        let editorClip = frame(editor.contentView)
        XCTAssertEqual(editorFrame.minY, DockMetrics.standard.headerHeight, accuracy: 1)
        XCTAssertTrue(file.setFilePreview(true))
        try await wait { layout(); return file.markdownFind?.window === window }
        let reader = try XCTUnwrap(scrolls(host).first {
            let rect = frame($0)
            return rect.height > 200 && rect.midX > editorFrame.minX && rect.midX < editorFrame.maxX
                && ($0.documentView?.frame.height ?? 0) > rect.height
        })
        let readerFrame = frame(reader)
        let readerClip = frame(reader.contentView)

        reader.contentView.scroll(to: NSPoint(x: 0, y: 170))
        reader.reflectScrolledClipView(reader.contentView)
        layout()

        XCTAssertEqual(readerFrame.minY, editorFrame.minY, accuracy: 1)
        XCTAssertEqual(readerClip.minY, editorClip.minY, accuracy: 1)
        XCTAssertEqual(reader.contentInsets.top, 0, accuracy: 1)
        XCTAssertEqual(readerFrame.maxY, editorFrame.maxY, accuracy: 1)
        XCTAssertEqual(readerClip.maxY, editorClip.maxY, accuracy: 1)
        XCTAssertGreaterThan(reader.contentView.bounds.minY, 0)

        // The native window layout, not a fixed titlebar height, determines the
        // inset. Changing the native titlebar must not move the Dock boundary.
        for fullSize in [false, true] {
            if fullSize { window.styleMask.insert(.fullSizeContentView) }
            else { window.styleMask.remove(.fullSizeContentView) }
            window.setContentSize(NSSize(width: fullSize ? 1100 : 850, height: fullSize ? 650 : 530))
            try await wait {
                layout()
                return reader.window === window && abs(frame(reader).minY - DockMetrics.standard.headerHeight) < 1
                    && abs(frame(reader).maxY - host.bounds.maxY) < 1
                    && abs(host.safeAreaInsets.top) < 1
            }
            XCTAssertEqual(frame(reader.contentView).minY, DockMetrics.standard.headerHeight, accuracy: 1)
            XCTAssertEqual(frame(reader.contentView).maxY, host.bounds.maxY, accuracy: 1)
            XCTAssertEqual(reader.contentInsets.top, 0, accuracy: 1)
            if !fullSize { XCTAssertEqual(host.additionalSafeAreaInsets.top, 0, accuracy: 1) }
        }
        let independentSizes = [settings.editorFontSize, settings.readerFontSize, settings.tableFontSize, settings.fontSize]
        for size in [23.0, 8, 13, 32, 17] {
            settings.panelFontSize = size
            let scale = CGFloat(max(0.75, size / 17))
            let headerHeight = 32 * scale
            try await wait {
                layout()
                return reader.window === window && abs(frame(reader).minY - headerHeight) < 1
            }
            XCTAssertEqual(frame(reader.contentView).minY, headerHeight, accuracy: 1)
            XCTAssertEqual(reader.contentInsets.top, 0, accuracy: 1)
            XCTAssertEqual(frame(reader).maxY, host.bounds.maxY, accuracy: 1)
            let close = try XCTUnwrap(window.standardWindowButton(.closeButton))
            XCTAssertEqual(close.convert(close.bounds, to: nil).midY, window.frame.height - headerHeight / 2, accuracy: 1)
            XCTAssertEqual([settings.editorFontSize, settings.readerFontSize, settings.tableFontSize, settings.fontSize], independentSizes)
        }
        XCTAssertTrue(file.setFilePreview(false))
        try await wait { layout(); return file.editorView?.window === window }
        XCTAssertTrue(file.editorView === editor)
        XCTAssertEqual(frame(editor).minY, DockMetrics.standard.headerHeight, accuracy: 1)
    }

    func testFoldingPreservesNativeStripsAndEditorWhileParkingTools() async throws {
        let settings = AppSettings.shared
        let previousSize = settings.panelFontSize
        defer { settings.panelFontSize = previousSize }
        settings.panelFontSize = 17
        let (root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("fold.txt")
        try "Retained document\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(fileURL.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected file") }
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1200, height: 700),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: ContentView(manager: manager))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)
        func strips(_ view: NSView) -> [TreeKeyboardView] {
            if let keyboard = view as? TreeKeyboardView,
               keyboard.accessibilityIdentifier() == "bailey.dock.tabstrip" { return [keyboard] }
            return view.subviews.flatMap(strips)
        }
        func readers(_ view: NSView) -> [DockGroupFocusView] {
            (view as? DockGroupFocusView).map { [$0] } ?? view.subviews.flatMap(readers)
        }
        func layout() { host.layoutSubtreeIfNeeded(); window.displayIfNeeded() }
        try await wait { layout(); return strips(host).count == 3 && readers(host).count == 3 && file.editorView?.window === window }
        let originalStrips = strips(host)
        let originalEditor = try XCTUnwrap(file.editorView)
        let originalRoot = project.dock.root
        let originalPanes = DockLayout(originalRoot, in: host.bounds).panes.sorted { $0.frame.midX < $1.frame.midX }
        let originalReaders = readers(host).sorted {
            $0.convert($0.bounds, to: host).midX < $1.convert($1.bounds, to: host).midX
        }
        XCTAssertEqual(originalPanes.count, originalReaders.count)
        func showsOnlyUnfoldedGroups(_ hidden: Set<UUID>) -> Bool {
            let expected = zip(originalPanes, originalReaders).compactMap { pane, reader in
                hidden.contains(pane.id) ? nil : ObjectIdentifier(reader)
            }
            let visible = readers(host).filter { $0.convert($0.bounds, to: host).intersects(host.bounds) }
            return Set(visible.map(ObjectIdentifier.init)) == Set(expected)
        }
        func verifyHeaderGeometry() throws {
            let metrics = DockMetrics(scale: settings.interfaceChromeScale)
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            let left = try XCTUnwrap(dockAccessibilityElement(in: host, identifier: "bailey.dock.sidebar.left"))
            let right = try XCTUnwrap(dockAccessibilityElement(in: host, identifier: "bailey.dock.sidebar.right"))
            let leftFrame = try XCTUnwrap(left.value(forKey: "accessibilityFrame") as? NSRect)
            let rightFrame = try XCTUnwrap(right.value(forKey: "accessibilityFrame") as? NSRect)
            XCTAssertEqual(leftFrame.minX - bounds.minX, WindowChromeAccessor.leadingReserve + metrics.itemSpacing, accuracy: 1)
            XCTAssertEqual(bounds.maxX - rightFrame.maxX, metrics.itemSpacing, accuracy: 1)
            for button in [leftFrame, rightFrame] {
                XCTAssertEqual(button.width, metrics.itemHeight, accuracy: 1)
                XCTAssertEqual(button.height, metrics.itemHeight, accuracy: 1)
                XCTAssertEqual(bounds.maxY - button.maxY, metrics.itemSpacing, accuracy: 1)
            }
            let visibleStrips = strips(host).map { window.convertToScreen($0.convert($0.bounds, to: nil)) }
                .filter { $0.width > 0.5 && $0.intersects(bounds) }
            XCTAssertFalse(visibleStrips.isEmpty)
            for strip in visibleStrips where abs(strip.midY - leftFrame.midY) < 1 {
                XCTAssertGreaterThanOrEqual(strip.minX - leftFrame.maxX, metrics.itemSpacing - 1, "Window-edge control must not overlap any tab strip")
                XCTAssertGreaterThanOrEqual(rightFrame.minX - strip.maxX, metrics.itemSpacing - 1, "Window-edge control must not overlap any tab strip")
            }
        }
        try await wait {
            layout()
            return dockAccessibilityElement(in: host, identifier: "bailey.dock.sidebar.left") != nil
                && dockAccessibilityElement(in: host, identifier: "bailey.dock.sidebar.right") != nil
        }
        try verifyHeaderGeometry()
        for side in [DockSide.right, .left, .right, .left] {
            project.dock.toggleSide(side)
            let hidden = project.dock.hiddenGroupIDs
            try await wait {
                layout()
                return showsOnlyUnfoldedGroups(hidden) && strips(host).count == originalStrips.count
            }
            XCTAssertTrue(originalStrips.allSatisfy { original in strips(host).contains { $0 === original } })
            XCTAssertTrue(file.editorView === originalEditor)
            XCTAssertTrue(originalEditor.window === window)
            XCTAssertEqual(file.nativeTextStorage.string, "Retained document\n")
            XCTAssertEqual(project.dock.root, originalRoot)
            try verifyHeaderGeometry()
        }
        XCTAssertTrue(project.dock.hiddenGroupIDs.isEmpty)
        for font in [8.0, 13, 17, 23, 32, 17] {
            settings.panelFontSize = font
            let metrics = DockMetrics(scale: settings.interfaceChromeScale)
            let widths: [CGFloat] = [340, 700, 1200]
            for width in widths {
                window.setContentSize(NSSize(width: width, height: 700))
                try await wait {
                    layout()
                    let left = dockAccessibilityElement(in: host, identifier: "bailey.dock.sidebar.left")
                    guard let frame = left?.value(forKey: "accessibilityFrame") as? NSRect else { return false }
                    return abs(host.bounds.width - width) < 1 && abs(frame.width - metrics.itemHeight) < 1
                }
                try verifyHeaderGeometry()
                for side in [DockSide.left, .right, .left, .right] {
                    project.dock.toggleSide(side)
                    let hidden = project.dock.hiddenGroupIDs
                    try await wait {
                        layout()
                        return showsOnlyUnfoldedGroups(hidden)
                    }
                    try verifyHeaderGeometry()
                    XCTAssertTrue(originalStrips.allSatisfy { original in strips(host).contains { $0 === original } })
                    XCTAssertTrue(file.editorView === originalEditor)
                    XCTAssertTrue(originalEditor.window === window)
                    XCTAssertEqual(project.dock.root, originalRoot)
                }
            }
        }
    }

    func testSplitAndMergePreserveUnchangedGroupsNativeTabStrips() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let paths = ["a.txt", "b.txt"].map { root.appendingPathComponent($0) }
        for (index, path) in paths.enumerated() {
            try "File \(index)\n".write(to: path, atomically: true, encoding: .utf8)
            project.openFile(path.path)
        }
        let a = try XCTUnwrap(project.tabs.first)
        let b = try XCTUnwrap(project.tabs.last)
        XCTAssertNotEqual(a.id, b.id)
        guard case .file(let file) = a.content else { return XCTFail("Expected file") }
        project.selectTab(a.id)
        let source = try XCTUnwrap(project.dock.group(containing: .tab(a.id)))

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1200, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: GitStatusModel()))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        func strips(_ view: NSView) -> [TreeKeyboardView] {
            if let keyboard = view as? TreeKeyboardView,
               keyboard.accessibilityIdentifier() == "bailey.dock.tabstrip" { return [keyboard] }
            return view.subviews.flatMap(strips)
        }
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try await wait { layout(); return strips(host).count == 3 && file.editorView?.window === window }
        let originalStrips = strips(host)
        let originalEditor = try XCTUnwrap(file.editorView)
        for _ in 0..<3 {
            XCTAssertTrue(project.movePanels(.tab(b.id), into: source.id, edge: .bottom))
            try await wait { layout(); return strips(host).count == 4 && file.editorView?.window === window }
            XCTAssertTrue(originalStrips.allSatisfy { original in strips(host).contains { $0 === original } })
            XCTAssertTrue(file.editorView === originalEditor)
            XCTAssertTrue(project.movePanels(.tab(b.id), into: source.id))
            try await wait { layout(); return strips(host).count == 3 }
            XCTAssertTrue(originalStrips.allSatisfy { original in strips(host).contains { $0 === original } })
            project.selectTab(a.id)
            try await wait { layout(); return file.editorView?.window === window }
            XCTAssertTrue(file.editorView === originalEditor)
            XCTAssertEqual(file.nativeTextStorage.string, "File 0\n")
        }
        XCTAssertEqual(project.tabs.count, 2)
    }

    func testOverflowingTabStripMountsOnlyViewportTabsAndReachesBothEnds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: root.path, layout: manager.dockLayout)
        manager.projects.append(project)
        manager.selectProject(id: project.id)
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)
        for index in 0..<120 {
            let prefix = index.isMultiple(of: 3) ? String(repeating: "長い名前-", count: 5) : "file-"
            let path = root.appendingPathComponent(prefix + String(index) + ".swift")
            try source.write(to: path, atomically: true, encoding: .utf8)
            project.openFile(path.path)
        }
        let selected = try XCTUnwrap(project.selectedTab)
        let group = try XCTUnwrap(project.dock.group(containing: .tab(selected.id)))
        let ordered = group.items.compactMap(\.tabID)
        XCTAssertEqual(ordered.count, 120)
        let first = try XCTUnwrap(project.tabs.first { $0.id == ordered.first })
        let last = try XCTUnwrap(project.tabs.first { $0.id == ordered.last })
        XCTAssertEqual(project.tabs.count, 120)

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1200, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: GitStatusModel()))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        func strip() -> NSScrollView? {
            descendants(host).compactMap { $0 as? NSScrollView }.filter {
                $0.bounds.height > 10 && $0.bounds.height < 30
            }.max { ($0.documentView?.frame.width ?? 0) < ($1.documentView?.frame.width ?? 0) }
        }
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        do {
            try await wait {
                layout()
                return (strip()?.documentView?.frame.width ?? 0) > 5_000
            }
        } catch {
            print("TAB_STRIP_SCROLLS", descendants(host).compactMap { $0 as? NSScrollView }.map {
                "\($0.bounds.size) -> \($0.documentView?.frame.size ?? .zero)"
            })
            throw error
        }
        func mountedCount() -> Int {
            descendants(host).compactMap { $0 as? ContextMenuClickView }.filter { $0.onMiddleClick != nil }.count
        }
        try await wait {
            layout()
            return mountedCount() > 3
        }
        let tooltipAnchors = descendants(host).filter { String(describing: type(of: $0)) == "TooltipTrackingView" }.count
        print("TAB_STRIP_SCALE tabs=120 mounted=\(mountedCount()) tooltip_anchors=\(tooltipAnchors)")
        XCTAssertLessThan(mountedCount(), 45, "Offscreen tabs must not mount native menu/drag surfaces")
        XCTAssertGreaterThan(tooltipAnchors, 0, "Visible tabs must not lose their hover help")
        XCTAssertLessThan(tooltipAnchors, 45, "Offscreen tabs must not install AppKit tooltip tracking")

        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)

        func selectAndReveal(_ tab: PaneTab, atEnd: Bool) async throws {
            guard case .file(let file) = tab.content else { return XCTFail("Expected file") }
            project.selectTab(tab.id)
            func attribute(_ node: NSObject, _ key: String) -> Any? {
                guard node.responds(to: NSSelectorFromString(key)) else { return nil }
                return node.value(forKey: key)
            }
            func findTab(_ node: NSObject) -> NSObject? {
                if attribute(node, "accessibilityValue") as? String == file.path,
                   attribute(node, "accessibilityIdentifier") as? String == "bailey.tab.file" {
                    return node
                }
                let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                    ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
                return children.lazy.compactMap(findTab).first
            }
            var measured = CGRect.zero
            var viewport = CGRect.zero
            defer { print("TAB_STRIP_REVEAL end=\(atEnd) frame=\(measured) viewport=\(viewport)") }
            try await wait {
                layout()
                guard let scroll = strip(),
                      let element = findTab(host),
                      let frame = attribute(element, "accessibilityFrame") as? NSRect else { return false }
                measured = frame
                viewport = window.convertToScreen(scroll.contentView.convert(scroll.contentView.bounds, to: nil))
                return frame.width >= TabItemChrome.minimumWidth(for: .standard)
                    && frame.intersection(viewport).width >= min(frame.width, viewport.width) - 2
            }
            XCTAssertEqual(project.selectedTabID, tab.id)
            try await wait {
                layout()
                return file.editorView?.window === window && descendants(host).contains { view in
                    guard let anchor = view as? TooltipTrackingView else { return false }
                    return anchor.content == .path(file.path) && !anchor.visibleRect.isEmpty
                }
            }
            XCTAssertEqual(file.nativeTextStorage.string, source)
        }
        try await selectAndReveal(first, atEnd: false)
        try await selectAndReveal(last, atEnd: true)
        for width: CGFloat in [700, 340, 1700, 1200] {
            window.setContentSize(NSSize(width: width, height: 500))
            try await selectAndReveal(first, atEnd: false)
            try await selectAndReveal(last, atEnd: true)
        }
        XCTAssertEqual(project.tabs.count, 120)
    }

    func testRenderedGitRowsAndFileTabsPressTheirExactDocuments() async throws {
        let (root, changedURL) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let stagedURL = root.appendingPathComponent("staged 中文.txt")
        try "staged text\n".write(to: stagedURL, atomically: true, encoding: .utf8)
        let stage = GitCommandExecution.run(["add", "--", stagedURL.lastPathComponent], in: root.path)
        XCTAssertEqual(stage.status, 0, stage.stderr)
        try "worktree change\n".write(to: changedURL, atomically: true, encoding: .utf8)

        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let fileTabs = try [changedURL, stagedURL].map { url -> PaneTab in
            manager.openFile(url.path)
            return try XCTUnwrap(project.selectedTab)
        }
        project.dock.select(.git)
        let model = GitStatusModel()
        defer { model.sync(root: "") }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: model))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1200, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.syncGitStatus(model)
        try await wait {
            model.hasResolvedStatus && !model.isRefreshing
                && model.stagedEntries.count == 1 && model.changedEntries.count == 1
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let access = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(access, AXError.success.rawValue)

        func attribute(_ node: NSObject, _ key: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(key)) else { return nil }
            return node.value(forKey: key)
        }
        func matching(_ node: NSObject, id: String, matches: (NSObject) -> Bool) -> NSObject? {
            if attribute(node, "accessibilityIdentifier") as? String == id, matches(node) { return node }
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            for child in children {
                if let found = matching(child, id: id, matches: matches) { return found }
            }
            return nil
        }
        func press(_ id: String, matches: (NSObject) -> Bool) async throws {
            var element: NSObject?
            try await wait {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                element = matching(host, id: id, matches: matches)
                return element != nil
            }
            let target = try XCTUnwrap(element)
            XCTAssertEqual(attribute(target, "accessibilityRole") as? String, "AXButton")
            let frame = try XCTUnwrap(attribute(target, "accessibilityFrame") as? NSRect)
            let point = window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
            XCTAssertTrue(host.bounds.contains(host.convert(point, from: nil)))
            let selector = NSSelectorFromString("accessibilityPerformPress")
            XCTAssertTrue(target.responds(to: selector))
            typealias Press = @convention(c) (AnyObject, Selector) -> Bool
            let invoke = unsafeBitCast(target.method(for: selector), to: Press.self)
            XCTAssertTrue(invoke(target, selector))
        }
        for (url, source) in [(changedURL, DiffTab.Source.worktree), (stagedURL, .staged)] {
            let path = url.lastPathComponent
            try await press("bailey.tree.file") {
                (attribute($0, "accessibilityLabel") as? String)?.hasSuffix(", " + path) == true
            }
            try await wait {
                guard case .diff(let diff)? = project.selectedTab?.content else { return false }
                return diff.path == path && diff.source == source && diff.display != nil
            }
        }
        for tab in fileTabs {
            guard case .file(let file) = tab.content else { return XCTFail("Expected source tab") }
            try await press("bailey.tab.file") {
                attribute($0, "accessibilityValue") as? String == file.path
            }
            try await wait {
                host.layoutSubtreeIfNeeded()
                return project.selectedTabID == tab.id && file.editorView?.window === window
            }
            XCTAssertEqual(file.text, try String(contentsOfFile: file.path, encoding: .utf8))
        }
        XCTAssertEqual(try Data(contentsOf: changedURL), Data("worktree change\n".utf8))
        XCTAssertEqual(try Data(contentsOf: stagedURL), Data("staged text\n".utf8))
    }

    func testFileDiffFileReturnsToSameEditorAndDiffDocument() async throws {
        let (root, fileURL) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer { SessionStore.save(snapshots); TerminalHistoryStore.save(histories) }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1080, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        // Create a worktree change before mounting a clean file editor. An
        // external edit afterward would rightly reload the clean document.
        try "let identity = \"worktree A\"\n".write(to: fileURL, atomically: true, encoding: .utf8)
        manager.openFile(fileURL.path)
        let host = NSHostingView(rootView: panel(for: try XCTUnwrap(project.selectedTab)))
        window.contentView = host
        window.orderFront(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.find(FocusReportingTextView.self, in: host) != nil
        }
        let editor = try XCTUnwrap(find(FocusReportingTextView.self, in: host))
        XCTAssertEqual(editor.string, "let identity = \"worktree A\"\n")
        manager.openDiff(repoRoot: root.path, path: fileURL.lastPathComponent,
                         staged: false, untracked: false, origPath: nil)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        let diff = try XCTUnwrap(project.tabs.compactMap {
            if case .diff(let candidate) = $0.content { return candidate }
            return nil
        }.first)
        try await wait {
            host.layoutSubtreeIfNeeded()
            guard diff.display != nil, let surface = diff.nativeSurface else { return false }
            return self.find(DiffNativeSurface.self, in: host) === surface
        }
        let originalDiffSurface = try XCTUnwrap(diff.nativeSurface)
        XCTAssertEqual(diff.newContent, "let identity = \"worktree A\"\n")
        XCTAssertNil(find(FocusReportingTextView.self, in: host))

        manager.openFile(fileURL.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.find(FocusReportingTextView.self, in: host) === editor
        }
        XCTAssertEqual(editor.string, "let identity = \"worktree A\"\n")
        XCTAssertNil(find(DiffNativeSurface.self, in: host))

        manager.openDiff(repoRoot: root.path, path: fileURL.lastPathComponent,
                         staged: false, untracked: false, origPath: nil)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.find(DiffNativeSurface.self, in: host) === originalDiffSurface
        }
    }

    func testBrowserTabBetweenTwoFilesDoesNotStealTheirNativeEditors() async throws {
        let (root, aURL) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let bURL = root.appendingPathComponent("second.swift")
        try "let second = \"B\"\n".write(to: bURL, atomically: true, encoding: .utf8)
        let snapshots = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer { SessionStore.save(snapshots); TerminalHistoryStore.save(histories) }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        manager.openFile(aURL.path)
        let host = NSHostingView(rootView: panel(for: try XCTUnwrap(project.selectedTab)))
        window.contentView = host
        window.orderFront(nil)
        try await wait { host.layoutSubtreeIfNeeded(); return self.find(FocusReportingTextView.self, in: host) != nil }
        let a = try XCTUnwrap(find(FocusReportingTextView.self, in: host))
        let browser = project.newBrowserTab(initialURL: "about:blank", initialFocus: .none)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.find(WKWebView.self, in: host) === browser.webView
        }
        XCTAssertNil(find(FocusReportingTextView.self, in: host))
        manager.openFile(bURL.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.find(FocusReportingTextView.self, in: host)?.string == "let second = \"B\"\n"
        }
        let b = try XCTUnwrap(find(FocusReportingTextView.self, in: host))
        XCTAssertFalse(a === b)
        manager.openFile(aURL.path)
        host.rootView = panel(for: try XCTUnwrap(project.selectedTab))
        try await wait { host.layoutSubtreeIfNeeded(); return self.find(FocusReportingTextView.self, in: host) === a }
        XCTAssertEqual(a.string, "let identity = \"original A\"\n")
        XCTAssertEqual(b.string, "let second = \"B\"\n")
        XCTAssertNil(find(WKWebView.self, in: host))
    }
}

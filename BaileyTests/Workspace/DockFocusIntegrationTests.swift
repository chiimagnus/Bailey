import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import Bailey

@MainActor
final class DockFocusIntegrationTests: XCTestCase {
    func testNativeTrackedPressActivatesDisplayedMarkdownWithoutAnotherResponderTransition() async throws {
        final class TrackingEditor: NSTextView {
            var receivedPress = false
            var trackedRelease: NSEvent?

            override func mouseDown(with event: NSEvent) {
                receivedPress = true
                trackedRelease = window?.nextEvent(matching: .leftMouseUp, until: .distantPast,
                                                   inMode: .eventTracking, dequeue: true)
            }
        }

        final class TrackingWindow: NSWindow {
            weak var editor: TrackingEditor?
            override var isKeyWindow: Bool { true }

            override func sendEvent(_ event: NSEvent) {
                if event.type == .leftMouseDown, let editor {
                    editor.mouseDown(with: event)
                } else {
                    super.sendEvent(event)
                }
            }
        }

        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("focus.md")
        try "# Markdown source\n".write(to: path, atomically: true, encoding: .utf8)
        manager.addLocalFolders([folder])
        let project = try XCTUnwrap(manager.selectedProject)
        XCTAssertTrue(project.dock.compose(.git, with: .files))
        project.dock.select(.files)
        project.browseFile(path.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected the browsed Markdown document") }
        try await file.waitForText()
        let workGroup = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
        XCTAssertTrue(project.dock.isMemberVisible(.tab(tab.id)))
        let bounds = NSRect(x: 0, y: 0, width: 640, height: 420)
        let window = TrackingWindow(contentRect: bounds.offsetBy(dx: -2200, dy: -1800),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: bounds)
        let reader = DockGroupFocusView(groupID: workGroup.id)
        reader.frame = NSRect(x: 250, y: 0, width: 390, height: 420)
        reader.focusesEmptySpace = false
        reader.bodyPress = { _, window in
            { manager.activateDockBody(.tab(tab.id), in: workGroup.id, project: project,
                                       window: window, fromPress: true) }
        }
        root.addSubview(reader)
        let editor = TrackingEditor(frame: reader.frame)
        editor.string = file.text
        window.editor = editor
        root.addSubview(editor)
        window.contentView = root
        manager.attach(to: window)
        window.orderBack(nil)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(project.dock.activeMember, .files)

        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 370, y: 210),
                                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let release = try event(.leftMouseUp)
        NSApp.postEvent(release, atStart: true)
        NSApp.sendEvent(try event(.leftMouseDown))
        if editor.trackedRelease == nil {
            _ = window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true)
        }
        XCTAssertTrue(editor.receivedPress, "AppKit must dispatch the press to the native editor")
        XCTAssertEqual(editor.trackedRelease?.windowNumber, window.windowNumber,
                       "AppKit must dequeue the release during native tracking, without normal dispatch")
        try await waitForCondition("The body press must be reported even when native tracking consumes mouse-up") {
            project.dock.activeMember == .tab(tab.id)
        }
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertEqual(project.dock.activeGroupID, workGroup.id)
        XCTAssertTrue(project.focusedTab === tab)
    }

    func testCompositionAllowsOnlyTheActiveVisibleMemberToRestoreTreeInput() throws {
        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/composition focus", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let dock = project.dock
        XCTAssertTrue(dock.compose(.git, with: .files))
        let composition = try XCTUnwrap(dock.composition(containing: .files))
        let bounds = NSRect(x: 0, y: 0, width: 640, height: 420)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSView(frame: bounds)
        let filesTree = TreeKeyboardView(frame: .init(x: 8, y: 240, width: 300, height: 140))
        let gitTree = TreeKeyboardView(frame: .init(x: 8, y: 18, width: 300, height: 140))
        host.addSubview(filesTree)
        host.addSubview(gitTree)
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        manager.registerTreeResponder(filesTree, for: .files, in: project)
        manager.registerTreeResponder(gitTree, for: .git, in: project)

        manager.showPanel(.files)
        XCTAssertTrue(manager.registeredToolResponder(in: window) === filesTree)
        XCTAssertTrue(manager.ownsActiveResponder(filesTree))
        XCTAssertFalse(manager.ownsActiveResponder(gitTree))

        XCTAssertTrue(dock.setMemberCollapsed(.git, in: composition.id, collapsed: true))
        XCTAssertTrue(manager.registeredToolResponder(in: window) === filesTree)
        manager.showPanel(.git)
        XCTAssertTrue(dock.isMemberVisible(.git))
        XCTAssertTrue(manager.registeredToolResponder(in: window) === gitTree)
        XCTAssertFalse(manager.ownsActiveResponder(filesTree))

        gitTree.isHidden = true
        XCTAssertNil(manager.registeredToolResponder(in: window))
        XCTAssertFalse(manager.ownsActiveResponder(gitTree))
        XCTAssertTrue(dock.setMemberCollapsed(.git, in: composition.id, collapsed: true))
        XCTAssertTrue(manager.registeredToolResponder(in: window) === filesTree)
    }

    func testCompositionDividerActivationRoutesOnlyItsNativeArrowAxis() async throws {
        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/divider focus", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let dock = project.dock
        XCTAssertTrue(dock.compose(.files, with: .git))
        let composition = try XCTUnwrap(dock.composition(containing: .git))
        let window = NSWindow(contentRect: CGRect(x: -2200, y: -1800, width: 900, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: WorkspaceDockView(manager: manager, git: manager.git))
        host.sizingOptions = []
        window.contentView = host
        manager.attach(to: window)
        window.orderBack(nil)

        func attribute(_ node: NSObject, _ name: String) -> Any? {
            guard node.responds(to: NSSelectorFromString(name)) else { return nil }
            return node.value(forKey: name)
        }
        func divider(from node: NSObject) -> NSObject? {
            if attribute(node, "accessibilityIdentifier") as? String == "bailey.dock.composition.divider" {
                return node
            }
            let children = attribute(node, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(node, "accessibilityChildren") as? [NSObject] ?? []
            return children.lazy.compactMap { divider(from: $0) }.first
        }
        func layout() {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        let axStatus = await Task.detached {
            var values: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier),
                                                 kAXWindowsAttribute as CFString, &values).rawValue
        }.value
        XCTAssertEqual(axStatus, AXError.success.rawValue)
        layout()
        let control = try XCTUnwrap(divider(from: host))
        let frame = try XCTUnwrap((attribute(control, "accessibilityFrame") as? NSValue)?.rectValue)
        func nativeKeyboard(in view: NSView) -> TreeKeyboardView? {
            if let tree = view as? TreeKeyboardView,
               tree.accessibilityIdentifier() == "bailey.dock.composition.divider.keyboard" { return tree }
            return view.subviews.lazy.compactMap { nativeKeyboard(in: $0) }.first
        }
        let receiver = try XCTUnwrap(nativeKeyboard(in: host))
        XCTAssertFalse(receiver.visibleRect.isEmpty)
        // The offscreen window cannot receive desktop pointer activation.
        // Trigger the mounted control's real accessibility activation, which
        // deliberately uses the same focused-input action as a short click.
        let action = NSSelectorFromString("accessibilityPerformPress")
        XCTAssertTrue(control.responds(to: action))
        guard control.responds(to: action) else { return }
        typealias AXPress = @convention(c) (AnyObject, Selector) -> Bool
        let activate = unsafeBitCast(control.method(for: action), to: AXPress.self)
        XCTAssertTrue(activate(control, action))
        await Task.yield()
        layout()
        XCTAssertTrue(window.firstResponder === receiver, "Activating the native divider must give it keyboard input")
        guard window.firstResponder === receiver else { return }

        func press(_ key: String, code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code
            ))
            try XCTUnwrap(window.firstResponder).keyDown(with: event)
        }
        try press("\u{F702}", code: 123)
        XCTAssertEqual(dock.composition(containing: .git)?.fraction, composition.fraction,
                       "Left cannot resize a vertical split")
        // Native key repeat need not wait for SwiftUI to present the first change.
        try press("\u{F700}", code: 126)
        try press("\u{F700}", code: 126)
        let adjusted = try XCTUnwrap(dock.composition(containing: .git)?.fraction)
        XCTAssertEqual(adjusted, composition.fraction - 0.10, accuracy: 0.0001)
        for _ in 0..<4 { await Task.yield(); layout() }
        let moved = try XCTUnwrap(divider(from: host))
        let movedFrame = try XCTUnwrap((attribute(moved, "accessibilityFrame") as? NSValue)?.rectValue)
        XCTAssertNotEqual(movedFrame, frame, "The native divider must follow the model's new position")
    }

    func testOnlyActiveMountedEditorOwnsNativeResponder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("owner.swift")
        try "let value = 1\n".write(to: path, atomically: true, encoding: .utf8)

        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        manager.openFile(path.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else {
            return XCTFail("Expected a file tab")
        }

        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 680, height: 440),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        try await waitForCondition("The native editor must mount in its owning window") {
            host.layoutSubtreeIfNeeded()
            return file.editorView?.window === window
        }
        let scroll = try XCTUnwrap(file.editorView)
        let editor = try XCTUnwrap((scroll as? NSScrollView)?.documentView)
        XCTAssertTrue(manager.ownsActiveResponder(editor))
        project.dock.select(.files)
        XCTAssertFalse(manager.ownsActiveResponder(editor),
                       "A hidden tab must not keep ownership of native keyboard input")
        project.selectTab(tab.id)
        XCTAssertTrue(manager.ownsActiveResponder(editor))
        manager.selectedProjectID = nil
        XCTAssertFalse(manager.ownsActiveResponder(editor),
                       "An inactive project must not own the keyboard")
        manager.selectedProjectID = project.id
        XCTAssertTrue(manager.ownsActiveResponder(editor))
        scroll.isHidden = true
        XCTAssertFalse(manager.ownsActiveResponder(editor))
        scroll.isHidden = false
        host.removeFromSuperview()
        XCTAssertFalse(manager.ownsActiveResponder(editor),
                       "A detached editor must not receive keyboard input")
    }

    func testRetainedPathActionsDoNotOwnClosedFileOrAuthorizeStalePaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("owner.swift")
        try "let value = 1\n".write(to: path, atomically: true, encoding: .utf8)

        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        weak var releasedFile: FileTab?
        let actions: FocusedPathActions
        do {
            manager.openFile(path.path)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = tab.content else { return XCTFail("Expected file tab") }
            try await file.waitForText()
            releasedFile = file
            actions = FocusedPathActions.file(file, in: project, isValid: { true })
            XCTAssertEqual(actions.paths(true), [file.path])
            XCTAssertEqual(actions.paths(false), ["owner.swift"])
            XCTAssertEqual(actions.revealablePaths(), [file.path])
            project.close(tab)
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertTrue(actions.paths(true).isEmpty)
            XCTAssertTrue(actions.paths(false).isEmpty)
            XCTAssertTrue(actions.revealablePaths().isEmpty)
        }
        try await waitForCondition("An obsolete focused value must not retain a closed file") {
            releasedFile == nil
        }
        XCTAssertNil(releasedFile)
    }

    private func waitForCondition(
        _ description: String,
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(description)
    }

    func testNativeFieldEditorWinsUntilDockFocusIsRequestedForEmptySpace() async throws {
        let bounds = NSRect(x: 0, y: 0, width: 560, height: 280)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: bounds)
        let oldEditor = NSTextView(frame: NSRect(x: 12, y: 200, width: 140, height: 45))
        let group = DockGroupFocusView(groupID: UUID())
        group.frame = NSRect(x: 180, y: 0, width: 380, height: 280)
        group.canFocus = { true }
        group.isActive = true
        let input = NSTextField(frame: NSRect(x: 20, y: 190, width: 260, height: 28))
        group.addSubview(input)
        root.addSubview(oldEditor)
        root.addSubview(group)
        window.contentView = root
        window.orderFront(nil)

        XCTAssertTrue(window.makeFirstResponder(oldEditor))
        group.requestFocusAfterClick()
        XCTAssertTrue(window.firstResponder === oldEditor,
                      "A focus request before native dispatch must not steal the editor responder")
        input.selectText(nil)
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(fieldEditor.isFieldEditor)
        try await waitForCondition("The native field editor should remain first responder") {
            window.firstResponder === fieldEditor
        }
        XCTAssertTrue(window.firstResponder === fieldEditor,
                      "The focused control must win over the background Dock focus reader")

        XCTAssertTrue(window.makeFirstResponder(oldEditor))
        group.requestFocusAfterClick()
        try await waitForCondition("An empty-pane focus request should release the previous editor") {
            window.firstResponder === group
        }
        XCTAssertTrue(window.firstResponder === group)
    }

    func testPaletteCannotRestoreAnUnregisteredTreeFromAnotherDockGroup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = WorkspaceApplication().makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        project.dock.select(.files)
        let filesGroup = try XCTUnwrap(project.dock.group(containing: .files))

        let bounds = NSRect(x: 0, y: 0, width: 640, height: 420)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: bounds)
        let otherGroup = DockGroupFocusView(groupID: UUID())
        otherGroup.frame = bounds
        let unrelatedTree = TreeKeyboardView(frame: .init(x: 20, y: 20, width: 50, height: 50))
        otherGroup.addSubview(unrelatedTree)
        content.addSubview(otherGroup)
        let activeGroup = DockGroupFocusView(groupID: filesGroup.id)
        activeGroup.frame = bounds
        content.addSubview(activeGroup)
        window.contentView = content
        manager.attach(to: window)
        window.orderFront(nil)
        XCTAssertNil(manager.registeredToolResponder(in: window),
                     "A tree belonging to a different Dock group must never be restored by geometry")
        XCTAssertFalse(manager.ownsActiveResponder(unrelatedTree))
        let filesTree = TreeKeyboardView(frame: .init(x: 90, y: 60, width: 40, height: 40))
        activeGroup.addSubview(filesTree)
        manager.registerTreeResponder(filesTree, for: .files, in: project)
        XCTAssertTrue(manager.registeredToolResponder(in: window) === filesTree)
        XCTAssertTrue(manager.ownsActiveResponder(filesTree))
        XCTAssertFalse(manager.ownsActiveResponder(unrelatedTree))
        manager.selectedProjectID = nil
        XCTAssertNil(manager.registeredToolResponder(in: window))
        XCTAssertFalse(manager.ownsActiveResponder(filesTree))
    }

    func testTerminalFindFieldEditorBelongsOnlyToItsDockGroup() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let bounds = NSRect(x: 0, y: 0, width: 1800, height: 700)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: bounds)
        let targetID = UUID()
        let target = DockGroupFocusView(groupID: targetID)
        target.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        target.isActive = true
        target.focusesEmptySpace = false
        target.canFocus = { false }
        let other = DockGroupFocusView(groupID: UUID())
        other.frame = NSRect(x: 900, y: 0, width: 900, height: 700)
        other.isActive = false
        other.focusesEmptySpace = false
        other.canFocus = { false }
        let host = NSHostingView(rootView: TerminalFindBar(find: terminal.find))
        host.frame = NSRect(x: 0, y: 620, width: 900, height: 80)
        target.addSubview(host)
        root.addSubview(target)
        root.addSubview(other)
        window.contentView = root
        window.orderFront(nil)
        terminal.find.present()

        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable,
               !field.isHiddenOrHasHiddenAncestor { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        try await waitForCondition("The terminal find field should be mounted") {
            host.layoutSubtreeIfNeeded()
            return field(in: host) != nil
        }
        let input = try XCTUnwrap(field(in: host))
        input.selectText(nil)
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(fieldEditor.isFieldEditor)
        fieldEditor.insertText("owner check 中文", replacementRange: NSRange(location: 0, length: 0))
        try await waitForCondition("The terminal find query should receive the field editor input") {
            terminal.find.query == "owner check 中文"
        }
        XCTAssertTrue(target.containsResponder(fieldEditor))
        XCTAssertFalse(other.containsResponder(fieldEditor))
    }
}

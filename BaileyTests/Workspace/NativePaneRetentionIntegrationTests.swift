import AppKit
import ApplicationServices
import AVFoundation
import AVKit
import IOSurface
import Observation
import SwiftUI
import WebKit
import XCTest
@testable import Bailey

@MainActor
private final class TerminalOcclusionTestWindow: NSWindow {
    var exposesTerminal = true {
        didSet {
            guard exposesTerminal != oldValue else { return }
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    override var occlusionState: NSWindow.OcclusionState {
        exposesTerminal ? .visible : []
    }
}

/// Minimal component compositions for lifecycle assertions. No full Dock or
/// ContentView is assembled inside the host Test Target.
private struct NativeRetainedFiles: View {
    let project: Project

    var body: some View {
        HStack(spacing: 0) {
            ForEach(project.tabs, id: \.id) { tab in
                if case .file(let file) = tab.content {
                    FileViewerView(file: file)
                        .id(tab.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

private struct NativeSelectedFile: View {
    let project: Project

    var body: some View {
        Group {
            if let tab = project.selectedTab, case .file(let file) = tab.content {
                FileViewerView(file: file).id(tab.id)
            }
        }
    }
}

private struct NativeSwitcherFixture: View {
    let project: Project
    let controller: TabSwitcherController

    var body: some View {
        if controller.isPreviewing(project) {
            TabSwitcherOverlay(project: project, controller: controller)
        } else {
            Color.clear
        }
    }
}

@MainActor
final class NativePaneRetentionIntegrationTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testDockWorkCompositionKeepsActualEditorAndPTYAcrossFoldDetachAndRejoin() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("retained-editor.txt")
        try (0..<600).map { "Line \($0) 中文" }.joined(separator: "\n")
            .write(to: path, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let terminal = TerminalSession(initialDirectory: directory.path, launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let shell = PaneTab(content: .session(terminal))
        let secondTerminal = TerminalSession(initialDirectory: directory.path, launchCommand: "exec /bin/sh -i")
        defer { secondTerminal.terminate() }
        let secondShell = PaneTab(content: .session(secondTerminal))
        project.append(shell)
        project.append(secondShell)
        project.openFile(path.path)
        let document = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = document.content else { return XCTFail("Expected editable source file") }
        try await file.waitForText()
        let originalItem = DockItem.tab(document.id)

        let window = NSWindow(contentRect: .init(x: -2200, y: -2200, width: 1240, height: 860),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        let host = NSHostingView(rootView: ContentView(manager: manager))
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return file.editorView != nil }
        let originalScroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let originalText = try XCTUnwrap(originalScroll.documentView as? FocusReportingTextView)
        let originalStorage = try XCTUnwrap(originalText.textStorage)
        file.autoSaveSuspendedForClose = true
        originalText.insertText("edited ", replacementRange: NSRange(location: 22, length: 0))
        let draft = file.text
        XCTAssertTrue(draft.contains("edited "))
        XCTAssertTrue(originalText.undoManager?.canUndo == true)
        originalText.setSelectedRange(NSRange(location: 29, length: 3))

        XCTAssertTrue(project.dock.compose(.tab(shell.id), with: originalItem))
        let composition = try XCTUnwrap(project.dock.composition(containing: originalItem))
        XCTAssertTrue(project.dock.compose(.files, with: composition.item))
        XCTAssertTrue(project.dock.compose(.tab(secondShell.id), with: composition.item))
        try await settle {
            host.layoutSubtreeIfNeeded()
            return file.editorView?.window === window && terminal.surface.superview is TerminalContainerView
                && secondTerminal.surface.superview is TerminalContainerView && terminal.shellPid != nil && secondTerminal.shellPid != nil
        }
        let secondPID = try XCTUnwrap(secondTerminal.shellPid)
        XCTAssertTrue(manager.setDockMemberCollapsed(.tab(secondShell.id), in: composition.id, collapsed: true, project: project))
        try await settle { host.layoutSubtreeIfNeeded(); return secondTerminal.surface.superview is TerminalParkingContainerView }
        XCTAssertTrue(terminal.surface.superview is TerminalContainerView)
        XCTAssertEqual(secondTerminal.shellPid, secondPID)
        XCTAssertTrue(manager.setDockMemberCollapsed(.tab(secondShell.id), in: composition.id, collapsed: false, project: project))
        try await settle { host.layoutSubtreeIfNeeded(); return secondTerminal.surface.superview is TerminalContainerView }
        XCTAssertEqual(secondTerminal.shellPid, secondPID)
        let pid = try XCTUnwrap(terminal.shellPid)
        let originalTerminal = terminal.surface

        XCTAssertTrue(manager.setDockMemberCollapsed(originalItem, in: composition.id, collapsed: true, project: project))
        XCTAssertFalse(project.dock.isMemberVisible(originalItem))
        XCTAssertTrue(manager.setDockMemberCollapsed(originalItem, in: composition.id, collapsed: false, project: project))
        try await settle { host.layoutSubtreeIfNeeded(); return file.editorView?.window === window }
        XCTAssertTrue(file.editorView === originalScroll)
        XCTAssertTrue(originalScroll.documentView === originalText)
        XCTAssertTrue(originalText.textStorage === originalStorage)
        XCTAssertEqual(file.text, draft)
        XCTAssertEqual(originalText.selectedRange(), NSRange(location: 29, length: 3))
        XCTAssertTrue(originalText.undoManager?.canUndo == true)

        XCTAssertTrue(project.dock.detach(.tab(shell.id), from: composition.id))
        try await settle {
            host.layoutSubtreeIfNeeded()
            return project.dock.composition(containing: .tab(shell.id)) == nil
                && terminal.surface.superview is TerminalContainerView
        }
        XCTAssertTrue(terminal.surface === originalTerminal)
        XCTAssertEqual(terminal.shellPid, pid)
        XCTAssertTrue(project.dock.compose(.tab(shell.id), with: composition.item))
        try await settle { host.layoutSubtreeIfNeeded(); return terminal.surface.superview is TerminalContainerView }
        XCTAssertEqual(project.dock.composition(containing: .tab(shell.id))?.id, composition.id)
        XCTAssertEqual(terminal.shellPid, pid)
        XCTAssertTrue(file.editorView === originalScroll)
        let marker = directory.appendingPathComponent("same-shell")
        terminal.surface.paste(text: "printf '%s' $$ > '\(marker.path)'\r")
        try await settle { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), String(pid))
        XCTAssertNotEqual(try String(contentsOf: path, encoding: .utf8), draft)
        // A fixture ends without committing its unsaved text.
        file.autoSaveSuspendedForClose = false
    }

    func testWorkGroupIsOneMenuAndMRUCandidateAndAStaleGestureCannotFocusDetachedContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("work.txt")
        try "test".write(to: path, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let shell = PaneTab(content: .session(TerminalSession(launchCommand: "exec /bin/sh -i")))
        project.append(shell)
        project.openFile(path.path)
        let document = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = document.content else { return XCTFail("Expected source editor") }
        try await file.waitForText()
        XCTAssertTrue(project.dock.compose(.tab(shell.id), with: .tab(document.id)))
        let work = try XCTUnwrap(project.dock.composition(containing: .tab(document.id)))
        XCTAssertTrue(project.dock.compose(.files, with: work.item))
        let outside = PaneTab(content: .browser(BrowserTab(initialFocus: .none, deferNativeCreation: true)))
        project.append(outside)
        XCTAssertEqual(PanelMenuEntry.entries(for: project).map(\.id), project.dock.workEntries.map(\.id))
        XCTAssertEqual(project.dock.workEntries.count, 2)
        project.selectTab(document.id)
        project.selectTab(outside.id)
        let switcher = manager.tabSwitcher
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        XCTAssertEqual(switcher.orderedItems, [.tab(outside.id), work.item])
        XCTAssertEqual(switcher.highlightedItem, work.item)
        XCTAssertEqual(switcher.highlightedTabID, document.id)
        XCTAssertTrue(project.focusedTab === outside)
        let oldGesture = try XCTUnwrap(switcher.presentationID)
        switcher.finish()
        XCTAssertTrue(project.focusedTab === document)
        XCTAssertEqual(project.dock.activeGroup?.selected, work.item)

        project.selectTab(outside.id)
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        XCTAssertTrue(project.dock.detach(.tab(shell.id), from: work.id))
        switcher.select(work.item, in: project, presentationID: oldGesture)
        switcher.finish()
        XCTAssertTrue(project.focusedTab === outside)
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.dock.workEntries.count, 3)
    }

    func testParkingDropsObsoleteHostActionsBeforeDelayedDismantle() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let container = NSView(frame: .init(x: 0, y: 0, width: 600, height: 400))
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = container
        let host = NSHostingView(rootView: TerminalHostView(
            session: terminal, isFocused: false, onFocused: {},
            onNewBrowserTab: { _ in }, onNewFileTab: { _ in }
        ))
        host.frame = container.bounds
        container.addSubview(host)
        window.orderFront(nil)
        try await settle {
            host.layoutSubtreeIfNeeded()
            return terminal.surface.superview is TerminalContainerView
        }
        let previous = try XCTUnwrap(terminal.surface.superview as? TerminalContainerView)
        XCTAssertNotNil(terminal.surface.onBecomeFirstResponder)
        XCTAssertNotNil(terminal.surface.onNewBrowserTab)
        let parking = TerminalParkingContainerView(frame: .zero)
        container.addSubview(parking)
        parking.mount([terminal])
        XCTAssertTrue(terminal.surface.superview === parking)
        XCTAssertTrue(terminal.surface.window === window)
        XCTAssertNil(terminal.surface.onBecomeFirstResponder)
        XCTAssertNil(terminal.surface.onNewBrowserTab)
        XCTAssertNil(terminal.surface.onNewFileTab)
        TerminalHostView.dismantleNSView(previous, coordinator: TerminalHostView.Coordinator())
        XCTAssertTrue(terminal.surface.superview === parking)
    }

    func testTerminalFindFieldStaysInsideNarrowAndWidePanes() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let host = NSHostingView(rootView: TerminalFindBar(find: terminal.find))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable,
               field.window === window, !field.isHiddenOrHasHiddenAncestor { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            for width in [150.0, 210.0, 400.0, 900.0] {
                window.setContentSize(NSSize(width: width, height: 100))
                try await settle {
                    host.layoutSubtreeIfNeeded()
                    return field(in: host) != nil && abs(host.bounds.width - width) < 1
                }
                let input = try XCTUnwrap(field(in: host))
                let frame = host.convert(input.bounds, from: input)
                XCTAssertGreaterThanOrEqual(frame.minX, 0)
                XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
                XCTAssertGreaterThan(frame.width, 20)
            }
        }
    }

    private func settle(
        _ predicate: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() {
            guard Date() < deadline else {
                XCTFail("Native panel did not settle", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    func testProjectAndPaneTabObservationsReplacePublisherRelays() async throws {
        let project = Project(customDirectory: "/fixture/observation", layout: .init())
        let tab = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(tab)
        XCTAssertEqual(project.tabs.first?.displayTitle, tab.content.title)
        var snapshots = 0
        project.onSnapshotChange = { snapshots += 1 }

        let other = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(other)
        XCTAssertGreaterThan(snapshots, 0)
        let selected = expectation(description: "Project selection is directly observed")
        withObservationTracking({ _ = project.selectedTabID }) { selected.fulfill() }
        project.selectTab(tab.id)
        await fulfillment(of: [selected], timeout: 1)
        XCTAssertTrue(project.selectedTab === tab)
        XCTAssertEqual(project.dock.group(containing: .tab(tab.id))?.selected, .tab(tab.id))
        project.close(other)
        XCTAssertEqual(project.tabs.map(\.id), [tab.id])
        XCTAssertTrue(project.tabs.first === tab)
        project.close(tab)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertTrue(project.dock.workEntries.compactMap { $0.id.tabID }.isEmpty)
        XCTAssertNil(project.selectedTabID)
    }

    func testNativeUnsavedConfirmationPreservesSheetAndButtonSemantics() async throws {
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let dialogs = WorkspaceDialogs()
        mountWorkspaceDialogs(dialogs, in: window)
        window.orderFront(nil)
        defer { dialogs.cancelAll(); window.close() }
        let response = Task { await dialogs.confirmClose("draft.txt", isCurrent: { true }) }
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await settle { window.attachedSheet == nil && dialogs.sheet == nil }
        let result = await response.value
        XCTAssertEqual(result, .cancel)
        try await settle { window.attachedSheet == nil }
    }

    func testSSHFolderPickerStartsAtWindowsDrivesWithoutChangingUnixHome() {
        let windows = SSHFolderPickerModel.startupLocation(Data(
            "/c/Users/Administrator\nDRIVE:d\nDRIVE:c\nDRIVE:d\n".utf8
        ))
        XCTAssertEqual(windows?.home, "/c/Users/Administrator")
        XCTAssertEqual(windows?.drives, ["c", "d"])

        let unix = SSHFolderPickerModel.startupLocation(Data("/home/username\n".utf8))
        XCTAssertEqual(unix?.home, "/home/username")
        XCTAssertEqual(unix?.drives, [])
        XCTAssertNil(SSHFolderPickerModel.startupLocation(Data("invalid\nDRIVE:c\n".utf8)))
        XCTAssertEqual(
            SSHFolderPickerModel.startupLocation(Data("/home/user\nDRIVE:../\n".utf8))?.drives,
            []
        )
    }

    func testNativeFileAndSSHChoosersStayOnOwningWindow() async throws {
        let local = WorkspaceNativeDialogs.folderPanel()
        XCTAssertFalse(local.canChooseFiles, "Add Projects must select directories only")
        XCTAssertTrue(local.canChooseDirectories)
        XCTAssertTrue(local.allowsMultipleSelection)
        XCTAssertEqual(local.prompt, String(localized: "Add", table: "Terminal"))
        XCTAssertEqual(local.message, String(localized: "Add projects to Bailey", table: "Terminal"))
        let files = WorkspaceNativeDialogs.filePanel()
        XCTAssertTrue(files.canChooseFiles)
        XCTAssertFalse(files.canChooseDirectories)
        XCTAssertTrue(files.allowsMultipleSelection)
        XCTAssertEqual(files.prompt, String(localized: "Open", table: "Sidebar"))
        XCTAssertEqual(files.message, String(localized: "Open files in Bailey", table: "Terminal"))
        let previous = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previous)
            TerminalHistoryStore.save(histories)
        }
        let firstManager = self.workspaceApplication.makeWindow()
        let secondManager = self.workspaceApplication.makeWindow()
        defer { firstManager.windowClosed(); secondManager.windowClosed() }
        let first = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 420),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false
        second.isReleasedWhenClosed = false
        defer { first.close(); second.close() }
        firstManager.attach(to: first)
        secondManager.attach(to: second)
        first.orderFront(nil)
        second.makeKeyAndOrderFront(nil)
        let initialProjectCount = firstManager.projects.count
        firstManager.chooseSSHItems()
        XCTAssertTrue(firstManager.isSSHFolderPickerVisible)
        XCTAssertFalse(secondManager.isSSHFolderPickerVisible,
                       "SSH picker must stay on the requesting manager")
        XCTAssertNil(first.attachedSheet, "SSH picker is a window-owned overlay, not a native sheet")
        XCTAssertNil(second.attachedSheet)
        let keyBeforeDismissal = NSApp.keyWindow
        let firstResponderBefore = first.firstResponder
        let secondResponderBefore = second.firstResponder
        firstManager.dismissSSHFolderPicker()
        XCTAssertFalse(firstManager.isSSHFolderPickerVisible)
        firstManager.restoreFocusAfterSSHFolderPicker()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(NSApp.keyWindow === keyBeforeDismissal)
        XCTAssertTrue(first.firstResponder === firstResponderBefore)
        XCTAssertTrue(second.firstResponder === secondResponderBefore,
                      "Dismissing one window's picker must not steal another window's responder")
        firstManager.chooseFolders()
        try await settle { first.attachedSheet != nil }
        XCTAssertNil(second.attachedSheet)
        first.endSheet(try XCTUnwrap(first.attachedSheet), returnCode: .cancel)
        try await settle { first.attachedSheet == nil }
        XCTAssertEqual(firstManager.projects.count, initialProjectCount)

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("p4-picker-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        firstManager.addLocalFolders([folder])
        second.makeKeyAndOrderFront(nil)
        firstManager.chooseFiles()
        try await settle { first.attachedSheet != nil }
        XCTAssertNil(second.attachedSheet, "The Open File sheet belongs to its caller")
        let panel = try XCTUnwrap(first.attachedSheet as? NSOpenPanel)
        XCTAssertTrue(panel.canChooseFiles)
        XCTAssertFalse(panel.canChooseDirectories)
        first.endSheet(panel, returnCode: .cancel)
        try await settle { first.attachedSheet == nil }
        XCTAssertTrue(firstManager.selectedProject?.tabs.isEmpty == true)
        XCTAssertEqual(firstManager.projects.count, initialProjectCount + 1)
    }

    func testSwitcherRendersVisibleGhosttyOutputOnDemandAndStopsAfterCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "terminal-preview-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id

        let viewport = NSRect(x: -2000, y: -2000, width: 620, height: 420)
        let window = NSWindow(contentRect: viewport, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: CGRect(origin: .zero, size: viewport.size))
        let parking = TerminalParkingContainerView(frame: .zero)
        container.addSubview(parking)
        window.contentView = container
        window.orderFront(nil)

        let sessions = (0..<12).map { index in
            let output = index == 0
                ? "printf '\\033[?1049h\\033[2J\\033[3;1H\\033[32mPREVIEW_ALT\\033[0m'; IFS= read -r answer; printf '\\033[?1049l'; "
                : "printf '\\033[31mPREVIEW_\(index)\\033[0m\\n'; "
            return TerminalSession(initialDirectory: directory.path, launchCommand: output + "exec /bin/sh -i")
        }
        defer { sessions.forEach { $0.terminate() } }
        parking.mount(sessions)
        let tabs = sessions.map { PaneTab(content: .session($0)) }
        tabs.forEach(project.append)
        let browser = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(browser)
        try await settle { sessions.allSatisfy { $0.shellPid != nil } }
        let older = sessions[0], newer = sessions[11]
        let olderPID = try XCTUnwrap(older.shellPid)
        let newerPID = try XCTUnwrap(newer.shellPid)
        let switcher = manager.tabSwitcher
        let host = NSHostingView(rootView: NativeSwitcherFixture(project: project, controller: switcher))
        host.frame = container.bounds
        container.addSubview(host)
        func load(_ token: String, in terminal: TerminalSession) async throws {
            try await settle {
                host.layoutSubtreeIfNeeded()
                return switcher.terminalPreviews[terminal.id]?.contains(token) == true
            }
            XCTAssertFalse(switcher.terminalPreviews[terminal.id]?.contains("\u{1b}") ?? true)
        }

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        try await load("PREVIEW_11", in: newer)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertNil(switcher.terminalPreviews[older.id], "An out-of-viewport card must not export its terminal")
        XCTAssertEqual(project.selectedTabID, browser.id)
        for _ in 0..<tabs.count where switcher.highlightedTabID != tabs[0].id {
            XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        }
        XCTAssertEqual(switcher.highlightedTabID, tabs[0].id)
        try await load("PREVIEW_ALT", in: older)
        XCTAssertEqual(project.selectedTabID, browser.id, "Scrolling the switcher is provisional")
        switcher.cancel()
        XCTAssertTrue(switcher.terminalPreviews.isEmpty, "Cancel releases the gesture's preview content")
        XCTAssertEqual(project.selectedTabID, browser.id)
        let marker = directory.appendingPathComponent("same-pty")
        newer.surface.paste(text: "printf '%s' $$ > '\(marker.path)'; printf '\\033[34mPREVIEW_FRESH\\033[0m\\n'\r")
        try await settle { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), String(newerPID))
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        try await load("PREVIEW_FRESH", in: newer)
        XCTAssertNil(switcher.terminalPreviews[older.id])
        XCTAssertEqual(older.shellPid, olderPID)
        XCTAssertEqual(newer.shellPid, newerPID)
        switcher.finish()
        XCTAssertEqual(project.selectedTabID, tabs[11].id)
    }

    func testTabSwitcherKeepsProvisionalSelectionAndCancelsWithoutSideEffects() async throws {
        let saved = SessionStore.load()
        let history = TerminalHistoryStore.load()
        defer { SessionStore.save(saved); TerminalHistoryStore.save(history) }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tab-switcher-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        let project = try XCTUnwrap(manager.selectedProject)
        let tabs = (0..<3).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        tabs.forEach(project.append)
        XCTAssertEqual(project.selectedTabID, tabs[2].id)
        let switcher = manager.tabSwitcher

        func key(_ type: NSEvent.EventType, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil,
                characters: "\t", charactersIgnoringModifiers: "\t",
                isARepeat: false, keyCode: keyCode
            ))
        }

        let previewStarted = expectation(description: "Switcher reports provisional highlight")
        withObservationTracking({ _ = switcher.isPresented; _ = switcher.highlightedTabID }) {
            previewStarted.fulfill()
        }
        let controlTab = try key(.keyDown, 48, [.control])
        XCTAssertNotNil(switcher.handle(controlTab), "The Workspace menu owns the Control-Tab binding")
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        await fulfillment(of: [previewStarted], timeout: 1)
        XCTAssertTrue(switcher.isPresented)
        XCTAssertEqual(switcher.orderedTabIDs, [tabs[2].id, tabs[1].id, tabs[0].id])
        XCTAssertEqual(switcher.highlightedTabID, tabs[1].id)
        XCTAssertEqual(project.selectedTabID, tabs[2].id)

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        XCTAssertEqual(switcher.highlightedTabID, tabs[0].id)
        XCTAssertEqual(project.selectedTabID, tabs[2].id)

        let release = try key(.flagsChanged, 59, [])
        XCTAssertTrue(switcher.handle(release) === release)
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, tabs[0].id)
        XCTAssertEqual(switcher.highlightedTabID, nil)

        // A reverse cycle can be canceled by Escape without committing.
        let original = project.selectedTabID
        XCTAssertTrue(switcher.cycle(in: manager, reverse: true, holdingControl: true))
        XCTAssertTrue(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, original)
        XCTAssertNil(switcher.handle(try key(.keyDown, 53, [.control])))
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, original)
        XCTAssertNotNil(switcher.handle(release))

        // Closing a candidate during preview cannot select a removed tab.
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        let candidate = try XCTUnwrap(switcher.highlightedTabID)
        let closing = try XCTUnwrap(project.tabs.first { $0.id == candidate })
        project.close(closing)
        XCTAssertFalse(switcher.isPresented)
        XCTAssertTrue(switcher.handle(release) === release)
        XCTAssertNotEqual(project.selectedTabID, candidate)
        XCTAssertTrue(project.tabs.contains { $0.id == project.selectedTabID })
    }

    func testTabSwitcherClosesWhenItsOwnerOrSelectionChanges() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher lifetime", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let tabs = (0..<4).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        tabs.forEach(project.append)
        let switcher = manager.tabSwitcher

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        project.selectTab(tabs[0].id)
        XCTAssertFalse(switcher.isPresented, "External selection ends the old gesture synchronously")
        switcher.finish()
        XCTAssertEqual(project.selectedTabID, tabs[0].id)

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        project.selectPanel(.files)
        XCTAssertFalse(switcher.isPresented, "Activating a tool invalidates the gesture even if MRU is unchanged")
        switcher.finish()
        XCTAssertEqual(project.dock.activeGroup?.selected, .files)

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        manager.toggleCommandPalette()
        XCTAssertFalse(switcher.isPresented, "The command palette cannot coexist with the switcher")
        XCTAssertFalse(switcher.cycle(in: manager, reverse: false, holdingControl: true), "A modal overlay owns input")
        switcher.cancel()
        manager.dismissCommandPalette(restoringFocus: false)

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        let candidate = try XCTUnwrap(project.tabs.first { $0.id == switcher.highlightedTabID })
        project.close(candidate)
        XCTAssertFalse(switcher.isPresented, "Removing a candidate ends the frozen gesture")
        XCTAssertTrue(switcher.orderedTabIDs.isEmpty)
        switcher.finish()
        XCTAssertNotEqual(project.selectedTabID, candidate.id)
    }

    func testTabSwitcherRecoversFromMissingReleaseAndDoesNotConsumeLaterInput() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher keys", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let tabs = (0..<3).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        tabs.forEach(project.append)
        let switcher = manager.tabSwitcher
        func key(_ type: NSEvent.EventType, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], repeatKey: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                          timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: repeatKey, keyCode: code))
        }
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        XCTAssertNil(switcher.handle(try key(.keyUp, 48)))
        XCTAssertFalse(switcher.isPresented, "A Tab release without Control must finish a gesture whose flagsChanged was missed")
        XCTAssertEqual(project.selectedTabID, tabs[1].id)
        switcher.cancel()
        project.selectTab(tabs[2].id)

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        let unrelated = try key(.keyDown, 13, [.command])
        XCTAssertTrue(switcher.handle(unrelated) === unrelated)
        XCTAssertFalse(switcher.isPresented, "A different shortcut must not leave a preview above its result")
        XCTAssertEqual(project.selectedTabID, tabs[2].id)
        switcher.cancel()

        let plainTab = try key(.keyDown, 48)
        let plainTabUp = try key(.keyUp, 48)
        XCTAssertTrue(switcher.handle(plainTab) === plainTab)
        XCTAssertTrue(switcher.handle(plainTabUp) === plainTabUp, "An interrupted gesture must not consume a subsequent ordinary Tab release")

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        XCTAssertNil(switcher.handle(try key(.keyDown, 53, [.control])))
        XCTAssertFalse(switcher.isPresented)
        XCTAssertNil(switcher.handle(try key(.keyDown, 48, [.control], repeatKey: true)), "Tab repeat must not reopen a cancelled gesture")
        XCTAssertNil(switcher.handle(try key(.keyDown, 53, [.control], repeatKey: true)), "Escape repeat belongs to the same cancelled gesture")
        XCTAssertNil(switcher.handle(try key(.keyUp, 53, [.control])))
        let freshEscape = try key(.keyDown, 53)
        XCTAssertTrue(switcher.handle(freshEscape) === freshEscape)
    }

    func testTabSwitcherFastCommandsRapidCyclesAndStaleCallbacksStayIndependent() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher cycles", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let switcher = manager.tabSwitcher
        XCTAssertFalse(switcher.cycle(in: manager, reverse: false, holdingControl: false))
        let tabs = (0..<5).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        project.append(tabs[0])
        XCTAssertFalse(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        tabs.dropFirst().forEach(project.append)
        for _ in 0..<30 {
            let target = project.tabsByRecency[1].id
            XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: false))
            XCTAssertFalse(switcher.isPresented, "A late menu command or direct menu selection never leaves a held gesture")
            XCTAssertEqual(project.selectedTabID, target)
            XCTAssertTrue(switcher.orderedTabIDs.isEmpty)
        }
        let original = project.selectedTabID
        let order = project.tabsByRecency.map(\.id)
        XCTAssertTrue(switcher.cycle(in: manager, reverse: true, holdingControl: true))
        let staleID = try XCTUnwrap(switcher.presentationID)
        XCTAssertEqual(switcher.highlightedTabID, order.last)
        switcher.cancel()
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        let currentID = try XCTUnwrap(switcher.presentationID)
        XCTAssertNotEqual(currentID, staleID)
        switcher.highlight(.tab(order[3]), in: project, presentationID: staleID)
        switcher.select(.tab(order[3]), in: project, presentationID: staleID)
        switcher.updateTerminalPreviewDemand([.tab(order[3])], in: project, presentationID: staleID)
        XCTAssertEqual(switcher.highlightedTabID, order[1])
        XCTAssertEqual(project.selectedTabID, original)
        XCTAssertEqual(switcher.presentationID, currentID)
        var index = 1
        for step in 0..<200 {
            let reverse = step % 3 == 0
            XCTAssertTrue(switcher.cycle(in: manager, reverse: reverse, holdingControl: true))
            index = (index + (reverse ? -1 : 1) + order.count) % order.count
            XCTAssertEqual(switcher.highlightedTabID, order[index])
            XCTAssertEqual(switcher.orderedTabIDs, order)
            XCTAssertEqual(project.selectedTabID, original)
        }
        let step = switcher.keyboardStep
        switcher.highlight(.tab(order[0]), in: project, presentationID: currentID)
        XCTAssertEqual(switcher.keyboardStep, step, "Hover must not issue a scroll command")
        XCTAssertEqual(switcher.highlightedTabID, order[0])
        switcher.finish()
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, original)
        XCTAssertTrue(switcher.orderedTabIDs.isEmpty)
        XCTAssertNil(switcher.highlightedTabID)
    }

    func testTabSwitcherMonitorCancelsOnFocusLossAndDetachment() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher window", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        for _ in 0..<2 { project.append(PaneTab(content: .browser(BrowserTab(initialFocus: .none)))) }
        let original = project.selectedTabID
        let switcher = manager.tabSwitcher
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 300, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let monitor = TabSwitcherMonitorView(frame: .zero)
        monitor.controller = switcher
        window.contentView = monitor
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertFalse(switcher.isPresented)
        switcher.finish()
        XCTAssertEqual(project.selectedTabID, original)
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        window.contentView = NSView()
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, original)
    }

    func testTabSwitcherNativePointerRequiresRealMovementAndMatchedPress() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Switcher pointer", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let tabs = (0..<2).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        tabs.forEach(project.append)
        let switcher = manager.tabSwitcher
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        let host = NSHostingView(rootView: NativeSwitcherFixture(project: project, controller: switcher))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 1000, height: 650),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        func cards(in view: NSView) -> [NSView] {
            (String(describing: type(of: view)) == "TabSwitcherInteractionNSView" ? [view] : [])
                + view.subviews.flatMap { cards(in: $0) }
        }
        try await settle { host.layoutSubtreeIfNeeded(); return cards(in: host).count == 2 }
        let native = cards(in: host).sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        let first = try XCTUnwrap(native.first)
        let last = try XCTUnwrap(native.last)
        func event(_ type: NSEvent.EventType, at view: NSView, outside: Bool = false) throws -> NSEvent {
            let point = outside ? CGPoint(x: -100, y: -100) : CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil),
                modifierFlags: [.control], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered,
            location: first.convert(first.bounds.origin, to: nil), modifierFlags: [.control], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        first.mouseEntered(with: enter)
        XCTAssertEqual(switcher.highlightedTabID, tabs[0].id)
        first.mouseMoved(with: try event(.mouseMoved, at: first))
        XCTAssertEqual(switcher.highlightedTabID, tabs[1].id)
        first.mouseUp(with: try event(.leftMouseUp, at: first))
        XCTAssertTrue(switcher.isPresented, "An orphaned release is not a card click")
        first.mouseDown(with: try event(.leftMouseDown, at: first))
        first.mouseUp(with: try event(.leftMouseUp, at: first, outside: true))
        XCTAssertTrue(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, tabs[1].id)
        last.mouseDown(with: try event(.leftMouseDown, at: last))
        XCTAssertEqual(switcher.highlightedTabID, tabs[0].id)
        last.mouseUp(with: try event(.leftMouseUp, at: last))
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, tabs[0].id)
        try await settle { host.layoutSubtreeIfNeeded(); return cards(in: host).isEmpty }

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        try await settle { host.layoutSubtreeIfNeeded(); return cards(in: host).count == 2 }
        let newCards = cards(in: host).sorted { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        let target = try XCTUnwrap(newCards.last)
        target.rightMouseUp(with: try event(.rightMouseUp, at: target))
        XCTAssertTrue(switcher.isPresented)
        target.rightMouseDown(with: try event(.rightMouseDown, at: target))
        target.rightMouseUp(with: try event(.rightMouseUp, at: target))
        XCTAssertFalse(switcher.isPresented)
        XCTAssertEqual(project.selectedTabID, tabs[1].id, "Control-click also works when AppKit routes it as a secondary click")
    }

    func testTabSwitcherCannotCommitOrSelectAfterChangingProjects() throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let first = Project(customDirectory: "/fixture/A", layout: manager.dockLayout)
        let second = Project(customDirectory: "/fixture/B", layout: manager.dockLayout)
        manager.projects = [first, second]
        let firstTabs = (0..<3).map { _ in
            PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        }
        firstTabs.forEach(first.append)
        let secondTab = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        second.append(secondTab)
        manager.selectedProjectID = first.id
        let original = first.selectedTabID

        let switcher = manager.tabSwitcher
        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true))
        let staleCandidate = try XCTUnwrap(switcher.highlightedTabID)
        let stalePresentation = try XCTUnwrap(switcher.presentationID)
        XCTAssertTrue(switcher.isPresented)
        manager.selectedProjectID = second.id
        XCTAssertFalse(switcher.isPresented,
                       "A project change must synchronously cancel old Control-Tab previews")
        switcher.finish()
        XCTAssertEqual(first.selectedTabID, original,
                       "A stale Control release cannot write the old project's MRU")
        XCTAssertEqual(second.selectedTabID, secondTab.id)

        XCTAssertTrue(switcher.cycle(in: manager, reverse: false, holdingControl: true) == false,
                      "One-tab projects cannot open a Control-Tab overlay")
        switcher.select(.tab(staleCandidate), in: first, presentationID: stalePresentation)
        XCTAssertEqual(first.selectedTabID, original,
                       "A stale overlay card cannot select another project's tab")
        XCTAssertEqual(manager.selectedProjectID, second.id)
    }

    func testDeferredBrowserKeepsSavedAddressAndNeverLoadsRetiredContent() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(
            path: "browser-restore-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func page(_ title: String) throws -> URL {
            let file = dir.appending(path: title + ".html")
            try Data("<title>\(title)</title><input value='original'>".utf8).write(to: file)
            return file
        }
        let saved = try page("SavedDestination")
        let chosen = try page("CurrentDestination")
        let browser = BrowserTab(initialURL: saved.absoluteString, initialFocus: .none, deferNativeCreation: true)
        defer { browser.retireContent() }
        XCTAssertEqual(browser.snapshotURL, saved.absoluteString)
        XCTAssertNil(browser.preparedWebView)

        // An explicit action before queued preparation supersedes the saved
        // route. A later background turn must not start that old route.
        browser.navigate(to: chosen.absoluteString)
        let webView = try XCTUnwrap(browser.preparedWebView)
        browser.prepareRestoredPage()
        try await settle { browser.title == "CurrentDestination" && !browser.isLoading }
        XCTAssertTrue(browser.preparedWebView === webView)
        XCTAssertEqual(browser.snapshotURL, chosen.absoluteString)
        let value = try await webView.evaluateJavaScript("document.querySelector('input').value") as? String
        XCTAssertEqual(value, "original")

        let abandoned = BrowserTab(initialURL: saved.absoluteString, initialFocus: .none, deferNativeCreation: true)
        abandoned.retireContent()
        abandoned.prepareRestoredPage()
        XCTAssertNil(abandoned.preparedWebView, "Closing before its turn must not start a WebKit view")
        XCTAssertFalse(abandoned.isLoading)
    }

    func testDeferredBrowserKeepsItsNativeViewAfterFailedRestoreAndRedirect() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "browser-restore-error-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let unavailable = directory.appending(path: "unavailable.html")
        let redirect = directory.appending(path: "redirect.html")
        let destination = directory.appending(path: "complete.html")
        try Data("""
            <!doctype html><meta http-equiv="refresh" content="0; url=complete.html">
            """.utf8).write(to: redirect)
        try Data("<title>Restored</title><h1>Actual destination</h1>".utf8).write(to: destination)

        let browser = BrowserTab(initialURL: unavailable.absoluteString, initialFocus: .none,
                                 deferNativeCreation: true)
        defer { browser.retireContent() }
        browser.prepareRestoredPage()
        let originalView = try XCTUnwrap(browser.preparedWebView)
        try await settle { browser.errorMessage != nil && !browser.isLoading }
        XCTAssertEqual(browser.snapshotURL, unavailable.absoluteString)

        try Data("<title>Available again</title>".utf8).write(to: unavailable)
        browser.reload()
        try await settle { browser.title == "Available again" && !browser.isLoading }
        XCTAssertNil(browser.errorMessage)
        XCTAssertEqual(browser.snapshotURL, unavailable.absoluteString)
        XCTAssertTrue(browser.preparedWebView === originalView)

        browser.navigate(to: redirect.absoluteString)
        try await settle { browser.title == "Restored" && browser.snapshotURL == destination.absoluteString }
        XCTAssertNil(browser.errorMessage)
        XCTAssertTrue(browser.preparedWebView === originalView)
        let heading = try await originalView.evaluateJavaScript("document.querySelector('h1').textContent")
        XCTAssertEqual(heading as? String, "Actual destination")
    }

    func testWindowRestoresVisibleAndBackgroundBrowserPagesAutomatically() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "restored-web-workspace-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        typealias Saved = SessionSnapshot.ProjectSnapshot
        let tabs = try (0..<5).map { i -> Saved.TabSnapshot in
            let url = directory.appending(path: "page-\(i).html")
            try Data("<title>Restored \(i)</title><p>restored document</p>".utf8).write(to: url)
            return .init(content: .browser(url: url.absoluteString))
        }
        let app = WorkspaceApplication()
        let model = app.makeWindow()
        defer { model.windowClosed() }
        let layout = DockWindowLayout().root
        let pane = try XCTUnwrap(layout.groups.first(where: { $0.isVacant }))
        let group = DockSavedGroup(id: pane.id, items: tabs.indices.map { .tab($0) }, selected: .tab(4))
        let project = Saved(customDirectory: directory.path, tabs: tabs, selectedTabIndex: 4, groups: [group])
        XCTAssertTrue(model.restore(from: .init(projects: [project], selectedProjectIndex: 0, layout: layout),
                                    histories: [:]))
        let target = try XCTUnwrap(model.selectedProject)
        let browsers: [BrowserTab] = target.tabs.compactMap {
            if case .browser(let browser) = $0.content { return browser }
            return nil
        }
        XCTAssertEqual(browsers.count, 5)
        XCTAssertTrue(browsers.allSatisfy { $0.preparedWebView == nil },
                      "Window registration must not build the saved WebKit views")
        XCTAssertEqual(model.makeWindowSnapshot().snapshot.projects.first?.tabs, tabs,
                       "Saving before the first WebKit turn must preserve the original destinations")
        XCTAssertEqual(target.selectedTabID, target.tabs[4].id)
        let viewport = NSRect(x: -1900, y: -1900, width: 760, height: 500)
        let window = NSWindow(contentRect: viewport, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: ContentView(manager: model))
        window.contentView = host
        window.orderFront(nil)
        try await settle {
            host.layoutSubtreeIfNeeded()
            return browsers[4].preparedWebView?.window === window
        }
        let first = try XCTUnwrap(browsers[4].preparedWebView, "The visible pane mounts a real WebKit view")
        try await settle { browsers.enumerated().allSatisfy { $0.element.title == "Restored \($0.offset)" } }
        XCTAssertTrue(browsers[4].preparedWebView === first)
        XCTAssertEqual(target.selectedTabID, target.tabs[4].id)
        XCTAssertEqual(Set(browsers.compactMap(\.preparedWebView).map(ObjectIdentifier.init)).count, 5)
    }

    func testBrowserKVOUpdatesObservationHistoryFaviconAndRepeatedFocus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("first.html")
        let second = directory.appendingPathComponent("second.html")
        let icon = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jMZkAAAAASUVORK5CYII="
        try "<title>First fixture</title><link rel='icon' href='\(icon)'><input id='draft'>".write(to: first, atomically: true, encoding: .utf8)
        try "<title>Second fixture</title>Second page".write(to: second, atomically: true, encoding: .utf8)
        let browser = BrowserTab(initialFocus: .none)
        let native = browser.webView
        let project = Project(customDirectory: directory.path, layout: .init())
        project.append(PaneTab(content: .browser(browser)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: VStack {
            BrowserDockControls(browser: browser, metrics: .standard, availableWidth: 400,
                                isActive: true, canFocus: { true }, activate: { true })
            BrowserView(browser: browser, isFocused: true, onFocused: {}, onNewBrowserTab: { _ in })
        })
        window.contentView = host
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        let titleChanged = expectation(description: "WebKit title KVO updates the observed title")
        withObservationTracking({ _ = project.tabs[0].displayTitle }) { titleChanged.fulfill() }
        let navigationChanged = expectation(description: "WebKit URL KVO updates snapshot semantics")
        browser.onSnapshotChange = { navigationChanged.fulfill() }
        native.loadFileURL(first, allowingReadAccessTo: directory)
        try await settle { browser.title == "First fixture" && !browser.isLoading }
        await fulfillment(of: [titleChanged, navigationChanged], timeout: 1)
        browser.onSnapshotChange = nil
        XCTAssertEqual(browser.snapshotURL, first.absoluteString)
        XCTAssertNil(browser.shareURL)
        try await settle { browser.favicon != nil }
        XCTAssertEqual(browser.favicon?.size, NSSize(width: 1, height: 1))
        _ = try await native.evaluateJavaScript("document.getElementById('draft').value='retained draft'")

        native.loadFileURL(second, allowingReadAccessTo: directory)
        try await settle { browser.title == "Second fixture" && !browser.isLoading }
        XCTAssertEqual(browser.snapshotURL, second.absoluteString)
        XCTAssertTrue(browser.canGoBack)
        browser.goBack()
        try await settle { browser.title == "First fixture" && !browser.isLoading }
        XCTAssertTrue(browser.canGoForward)
        let restored = try await native.evaluateJavaScript("document.getElementById('draft').value") as? String
        XCTAssertEqual(restored, "retained draft")
        browser.goForward()
        try await settle { browser.title == "Second fixture" && !browser.isLoading }
        XCTAssertTrue(browser.webView === native)

        let focused = expectation(description: "Repeated address focus requests are observable")
        withObservationTracking({ _ = browser.focusAddressRequest }) { focused.fulfill() }
        browser.requestAddressFocus()
        let initialRequest = try XCTUnwrap(browser.focusAddressRequest)
        await fulfillment(of: [focused], timeout: 1)
        try await settle {
            (window.firstResponder as? NSTextView)?.string == second.absoluteString
        }
        let addressEditor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertNil(browser.focusAddressRequest)
        XCTAssertEqual(addressEditor.selectedRange(), NSRange(location: 0, length: second.absoluteString.utf16.count))
        addressEditor.setSelectedRange(NSRange(location: 0, length: 0))
        browser.requestAddressFocus()
        XCTAssertNotEqual(try XCTUnwrap(browser.focusAddressRequest), initialRequest)
        try await settle {
            browser.focusAddressRequest == nil
                && addressEditor.selectedRange().length == second.absoluteString.utf16.count
        }
        XCTAssertTrue(browser.webView === native)
    }

    func testDockStackRetainsTheLiveBrowserPageAndRejectsDialogsFromItsFoldedMember() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        try "notes".write(to: file, atomically: true, encoding: .utf8)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        project.openFile(file.path)
        let editor = try XCTUnwrap(project.selectedTab)
        let browser = project.newBrowserTab(initialFocus: .none)
        let tab = try XCTUnwrap(project.selectedTab)
        let item = DockItem.tab(tab.id)
        let native = browser.webView

        let window = NSWindow(contentRect: .init(x: -2200, y: -2200, width: 1100, height: 840),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window, content: ContentView(manager: manager))
        window.orderBack(nil)
        defer { manager.dialogs.cancelAll(); window.contentView = nil; window.close() }
        try await settle { native.window === window && native.isDisplayed?() == true }
        native.loadHTMLString("<title>Stack fixture</title><input id='draft'>", baseURL: nil)
        try await settle { native.title == "Stack fixture" && !native.isLoading }
        _ = try await native.evaluateJavaScript("document.getElementById('draft').value = 'retained'")

        XCTAssertTrue(project.dock.compose(item, with: .tab(editor.id)))
        let stack = try XCTUnwrap(project.dock.composition(containing: item))
        try await settle { native.window === window && native.isDisplayed?() == true }
        project.selectTab(editor.id)
        XCTAssertEqual(project.dock.activeMember, .tab(editor.id))
        let confirmation = Task { try await native.evaluateJavaScript("confirm('Visible browser')") as? Bool }
        try await chooseWorkspaceDialog(.confirm, in: window)
        let accepted = try await confirmation.value
        XCTAssertEqual(accepted, true, "A visible member does not need keyboard focus to show its own dialog")
        try await settle { window.attachedSheet == nil }

        XCTAssertTrue(manager.setDockMemberCollapsed(item, in: stack.id, collapsed: true, project: project))
        XCTAssertNotEqual(native.isDisplayed?(), true, "Reject at logical fold, before SwiftUI detaches the page")
        let hidden = try await native.evaluateJavaScript("confirm('Folded browser')") as? Bool
        XCTAssertEqual(hidden, false)
        XCTAssertNil(window.attachedSheet)

        XCTAssertTrue(manager.setDockMemberCollapsed(item, in: stack.id, collapsed: false, project: project))
        try await settle { native.window === window && native.isDisplayed?() == true }
        XCTAssertTrue(project.dock.detach(item, from: stack.id))
        try await settle { native.window === window && native.isDisplayed?() == true }
        XCTAssertTrue(browser.preparedWebView === native)
        let draft = try await native.evaluateJavaScript("document.getElementById('draft').value") as? String
        XCTAssertEqual(draft, "retained")
    }

    func testSharedBrowserSurfaceKeepsTheNewHostWhenMovingBetweenWindows() async throws {
        let browser = BrowserTab(initialFocus: .none)
        defer { browser.retireContent() }
        let native = browser.webView

        func makeWindow() -> NSWindow {
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            return window
        }

        let source = makeWindow()
        let destination = makeWindow()
        defer { destination.close(); source.close() }
        var focused = ""
        var sourceDetaches = 0
        source.contentView = NSHostingView(rootView: BrowserPageSurface(
            webView: native, isRetired: { browser.isRetired },
            onFocused: { focused = "source" }, onDetach: { sourceDetaches += 1 }
        ))
        source.orderBack(nil)
        try await settle { native.window === source }
        native.loadHTMLString("<title>Moving page</title><input id='draft'>", baseURL: nil)
        try await settle { native.title == "Moving page" && !native.isLoading }
        _ = try await native.evaluateJavaScript("document.getElementById('draft').value = 'unsaved'")

        destination.contentView = NSHostingView(rootView: BrowserPageSurface(
            webView: native, isRetired: { browser.isRetired }, onFocused: { focused = "destination" }
        ))
        destination.orderBack(nil)
        try await settle { native.window === destination }
        source.contentView = nil
        source.close()

        native.onFocused?()
        XCTAssertEqual(focused, "destination")
        XCTAssertEqual(sourceDetaches, 0, "The obsolete host must not suspend the live page")
        XCTAssertTrue(native.window === destination)
        XCTAssertEqual(native.title, "Moving page")
        let draft = try await native.evaluateJavaScript("document.getElementById('draft').value") as? String
        XCTAssertEqual(draft, "unsaved")
    }

    func testClosedBrowserRetiresNativePageBeforeHostDismantles() async throws {
        let project = Project(customDirectory: "/fixture/browser", layout: .init())
        let browser = project.newBrowserTab(initialFocus: .none)
        let native = browser.webView
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); project.terminateAll() }
        var newTabs = 0
        let host = NSHostingView(rootView: BrowserView(
            browser: browser, isFocused: false, onFocused: {},
            onNewBrowserTab: { _ in newTabs += 1 }
        ))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        native.loadHTMLString("<title>Retirement fixture</title><input id='draft' value='retired document'>",
                              baseURL: nil)
        try await settle { native.window === window && browser.title == "Retirement fixture"
            && !browser.isLoading && native.onNewBrowserTab != nil }
        XCTAssertNotNil(native.navigationDelegate)
        XCTAssertNotNil(native.uiDelegate)

        // Retain the old SwiftUI host and WKWebView just as AppKit may do
        // until the next view update.
        project.closeContent(.browser(browser))
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertNil(native.navigationDelegate)
        XCTAssertNil(native.uiDelegate)
        XCTAssertNil(native.focusOwner)
        XCTAssertNil(native.onFocused)
        XCTAssertNil(native.onFocusReady)
        XCTAssertNil(native.onNewBrowserTab)
        native.onNewBrowserTab?("about:blank")
        XCTAssertEqual(newTabs, 0)

        try await settle { native.title != "Retirement fixture" && !native.isLoading }
        let retainedDraft = try await native.evaluateJavaScript(
            "document.getElementById('draft') !== null"
        ) as? Bool
        XCTAssertEqual(retainedDraft, false, "Closing a tab must unload its old page")
        XCTAssertEqual(browser.title, "Retirement fixture", "Retirement must stop obsolete KVO updates")
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(native.onNewBrowserTab)
    }

    func testDetachedBrowserRejectsJavaScriptDialogInsteadOfBlockingTheApp() async throws {
        let browser = BrowserTab(initialFocus: .none)
        defer { browser.retireContent() }
        browser.webView.loadHTMLString("<title>Detached dialog</title>", baseURL: nil)
        try await settle { browser.title == "Detached dialog" && !browser.isLoading }
        XCTAssertNil(browser.webView.window)
        let confirmed = try await browser.webView.evaluateJavaScript(
            "confirm('Detached browser must not open a modal window')"
        ) as? Bool
        XCTAssertEqual(confirmed, false)
        XCTAssertNil(NSApp.modalWindow)
    }

    func testWebKitJavaScriptDialogsInvokeNativeDelegateSheets() async throws {
        let browser = BrowserTab(initialFocus: .none)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let dialogs = WorkspaceDialogs()
        defer { browser.retireContent(); dialogs.cancelAll(); window.close() }
        mountWorkspaceDialogs(dialogs, in: window, content: BrowserView(
            browser: browser, isFocused: true, onFocused: {}, onNewBrowserTab: { _ in }
        ))
        window.orderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        browser.webView.loadHTMLString("<title>Delegate fixture</title>", baseURL: nil)
        try await settle { browser.title == "Delegate fixture" && !browser.isLoading }

        let alertTask = Task { @MainActor in
            _ = try await browser.webView.evaluateJavaScript("alert('Native alert check')")
            return true
        }
        try await chooseWorkspaceDialog(.confirm, in: window)
        try await settle { window.attachedSheet == nil && dialogs.notice == nil }
        let alertCompleted = try await alertTask.value
        XCTAssertTrue(alertCompleted)

        let confirmTask = Task {
            try await browser.webView.evaluateJavaScript("confirm('Native confirmation')") as? Bool
        }
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await settle { window.attachedSheet == nil && dialogs.sheet == nil }
        let confirmed = try await confirmTask.value
        XCTAssertEqual(confirmed, false)

        let promptTask = Task {
            try await browser.webView.evaluateJavaScript("prompt('Native prompt', 'default-text')") as? String
        }
        try await chooseWorkspaceDialog(.confirm, in: window)
        try await settle { window.attachedSheet == nil && dialogs.sheet == nil }
        let prompted = try await promptTask.value
        XCTAssertEqual(prompted, "default-text")

        let canceledPrompt = Task {
            try await browser.webView.evaluateJavaScript("prompt('Cancel prompt') === null") as? Bool
        }
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await settle { window.attachedSheet == nil && dialogs.sheet == nil }
        let wasCanceled = try await canceledPrompt.value
        XCTAssertEqual(wasCanceled, true)

        let pending = Task {
            try await browser.webView.evaluateJavaScript("confirm('Close window while waiting')") as? Bool
        }
        try await settle { dialogs.sheet != nil }
        dialogs.cancelAll()
        let canceled = try await pending.value
        XCTAssertEqual(canceled, false)

        // Mount the same presenter again to match the close path of a still-open window.
        dialogs.attach(to: window)
        var retiredRequestFinished = false
        let retiring = Task { @MainActor in
            defer { retiredRequestFinished = true }
            // Retiring the WebView also unloads the page, so WebKit may report
            // the canceled evaluation as an error rather than returning false.
            _ = try? await browser.webView.evaluateJavaScript("confirm('Retire the tab')")
        }
        defer { retiring.cancel() }
        try await settle { window.attachedSheet != nil && dialogs.sheet != nil }
        browser.retireContent()
        try await settle { retiredRequestFinished && window.attachedSheet == nil && dialogs.sheet == nil }
    }

    func testBrowserAndEditorStateSurviveViewRemount() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = directory.appendingPathComponent("page.html")
        try "<title>Retention</title><input id='value'><div style='height:5000px'></div>".write(
            to: page, atomically: true, encoding: .utf8
        )
        let filePath = directory.appendingPathComponent("dirty.txt").path
        try Data("baseline\n".utf8).write(to: URL(fileURLWithPath: filePath))

        let browser = BrowserTab(initialFocus: .none)
        let browserTab = PaneTab(content: .browser(browser))
        let file = FileTab(path: filePath, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        let fileTab = PaneTab(content: .file(file))
        let project = Project(customDirectory: directory.path, layout: .init())
        project.append(browserTab)
        project.append(fileTab)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { window.close() }

        func browserHost() -> NSHostingView<PanelContentView> {
            let view = NSHostingView(rootView: PanelContentView(
                tab: browserTab, isFocused: false,
                onFocused: {}, onNewBrowserTab: { _ in }, onNewFileTab: { _ in }
            ))
            view.frame = container.bounds
            container.addSubview(view)
            view.layoutSubtreeIfNeeded()
            return view
        }
        var browserView: NSHostingView<PanelContentView>? = browserHost()
        let webView = browser.webView
        webView.loadFileURL(page, allowingReadAccessTo: directory)
        try await settle { webView.title == "Retention" && !webView.isLoading }
        _ = try await webView.evaluateJavaScript("document.getElementById('value').value='unsaved'; window.scrollTo(0, 900)")
        let before = try await webView.evaluateJavaScript("document.getElementById('value').value + ':' + scrollY") as! String
        browserView?.removeFromSuperview()
        browserView = browserHost()
        try await Task.sleep(for: .milliseconds(100))
        let after = try await webView.evaluateJavaScript("document.getElementById('value').value + ':' + scrollY") as! String
        XCTAssertEqual(after, before)
        XCTAssertTrue(browser.webView === webView)
        browserView?.removeFromSuperview()

        func editorHost() -> NSHostingView<PanelContentView> {
            let view = NSHostingView(rootView: PanelContentView(
                tab: fileTab, isFocused: false,
                onFocused: {}, onNewBrowserTab: { _ in }, onNewFileTab: { _ in }
            ))
            view.frame = container.bounds
            container.addSubview(view)
            view.layoutSubtreeIfNeeded()
            return view
        }
        var editorView: NSHostingView<PanelContentView>? = editorHost()
        try await settle { file.editorView != nil }
        let editor = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? FocusReportingTextView)
        editor.insertText("edited ", replacementRange: NSRange(location: 0, length: 0))
        try await settle { file.text.hasPrefix("edited ") }
        XCTAssertTrue(file.isDirty)
        let undoManager = try XCTUnwrap(editor.undoManager)
        undoManager.undo()
        try await settle { file.text == "baseline\n" }
        XCTAssertFalse(file.isDirty)
        undoManager.redo()
        try await settle { file.text.hasPrefix("edited ") }
        XCTAssertTrue(file.isDirty)
        editor.setSelectedRange(NSRange(location: 3, length: 2))
        try await settle { file.editorState.selectionLocation == 3 }
        editorView?.removeFromSuperview()
        editorView = editorHost()
        try await settle { file.editorView != nil }
        let restored = try XCTUnwrap((file.editorView as? NSScrollView)?.documentView as? FocusReportingTextView)
        XCTAssertEqual(restored.string, file.text)
        XCTAssertEqual(restored.selectedRange(), NSRange(location: 3, length: 2))
        XCTAssertTrue(file.isDirty)
        XCTAssertTrue(restored === editor)
        let restoredUndo = try XCTUnwrap(restored.undoManager)
        XCTAssertTrue(restoredUndo.canUndo)
        restoredUndo.undo()
        try await settle { file.text == "baseline\n" }
        XCTAssertFalse(file.isDirty)
        restoredUndo.redo()
        try await settle { file.text.hasPrefix("edited ") }
        XCTAssertTrue(file.isDirty)
        editorView?.removeFromSuperview()
    }


    func testClosingMountedFiveFileTabsReleasesTheirNativeDocuments() async throws {
        final class WeakNativeContent {
            weak var file: FileTab?
            weak var editor: FocusReportingTextView?
            init(file: FileTab, editor: FocusReportingTextView) {
                self.file = file
                self.editor = editor
            }
        }

        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-native-close-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = try (0..<5).map { i -> URL in
            let path = folder.appendingPathComponent("pane-\(i).swift")
            try String(repeating: "let value = \"中文 👋\"\n", count: 1_000)
                .write(to: path, atomically: true, encoding: .utf8)
            return path
        }
        var weakContents: [WeakNativeContent] = []
        var secondWeakContents: [WeakNativeContent] = []
        do {
            let manager = self.workspaceApplication.makeWindow()
            defer { manager.windowClosed() }
            manager.addLocalFolders([folder])
            manager.openFile(paths[0].path)
            let project = try XCTUnwrap(manager.selectedProject)
            for path in paths.dropFirst() { project.openFile(path.path) }
            let tabs = project.tabs.map(\.id)
            XCTAssertEqual(tabs.count, 5)
            let groups = (0..<5).map { index in
                DockSavedGroup(id: UUID(), items: [.tab(index)], selected: .tab(index))
            }
            let panes = groups.map { DockNode.group(DockGroup(id: $0.id, items: [])) }
            manager.dockLayout.root = panes.dropFirst().reduce(panes[0]) { partial, pane in
                .split(DockSplit(axis: .horizontal, fraction: 0.5, first: partial, second: pane))
            }
            project.dock.restore(groups, tabIDs: tabs)
            let host = NSHostingView(rootView: NativeRetainedFiles(project: project))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_700, height: 650),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            manager.attach(to: window)
            window.orderFront(nil)
            try await settle {
                host.layoutSubtreeIfNeeded()
                return project.tabs.allSatisfy { tab in
                    guard case .file(let file) = tab.content else { return false }
                    return (file.editorView as? NSScrollView)?.documentView is FocusReportingTextView
                }
            }
            for tab in project.tabs {
                guard case .file(let file) = tab.content else { continue }
                let editor = try XCTUnwrap((file.editorView as? NSScrollView)?
                    .documentView as? FocusReportingTextView)
                XCTAssertNotNil(editor.syntaxCoordinator)
                weakContents.append(WeakNativeContent(file: file, editor: editor))
            }
            XCTAssertEqual(weakContents.count, 5)
            let cachedScrollViews = project.tabs.compactMap { tab -> NSScrollView? in
                guard case .file(let file) = tab.content else { return nil }
                return file.editorView as? NSScrollView
            }
            XCTAssertEqual(cachedScrollViews.count, 5)
            do {
                let selected = try XCTUnwrap(project.selectedTab)
                guard case .file(let file) = selected.content else {
                    return XCTFail("Expected selected file")
                }
                let focusedEditor = try XCTUnwrap((file.editorView as? NSScrollView)?
                    .documentView as? FocusReportingTextView)
                XCTAssertTrue(window.makeFirstResponder(focusedEditor))
                XCTAssertTrue(window.firstResponder === focusedEditor)
            }
            project.closePanels(project.tabs.map { .tab($0.id) })
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertTrue(groups.allSatisfy { project.dock.root.group(id: $0.id)?.isVacant == true })
            XCTAssertTrue(cachedScrollViews.allSatisfy { $0.documentView == nil },
                          "Actual tab closure must retire document views even when AppKit caches old scroll views")
            try await settle { weakContents.allSatisfy { $0.file == nil } }
            XCTAssertTrue(weakContents.allSatisfy { $0.editor?.syntaxCoordinator == nil },
                          "An AppKit-cached native view must not keep its retired parser active")

            // Closing the whole project is another semantic close; the window
            // remains alive and AppKit may retain all five former scroll views.
            project.tabs.forEach(project.close)
            for path in paths { project.openFile(path.path) }
            XCTAssertEqual(project.tabs.count, 5)
            project.dock.restore(groups, tabIDs: project.tabs.map(\.id))
            try await settle {
                host.layoutSubtreeIfNeeded()
                return project.tabs.allSatisfy { tab in
                    guard case .file(let file) = tab.content else { return false }
                    return (file.editorView as? NSScrollView)?.documentView is FocusReportingTextView
                }
            }
            let projectScrollViews = project.tabs.compactMap { tab -> NSScrollView? in
                guard case .file(let file) = tab.content else { return nil }
                return file.editorView as? NSScrollView
            }
            XCTAssertEqual(projectScrollViews.count, 5)
            for tab in project.tabs {
                if case .file(let file) = tab.content,
                   let editor = (file.editorView as? NSScrollView)?.documentView as? FocusReportingTextView {
                    secondWeakContents.append(WeakNativeContent(file: file, editor: editor))
                }
            }
            XCTAssertEqual(secondWeakContents.count, 5)
            manager.close(project)
            XCTAssertFalse(manager.projects.contains { $0 === project })
            XCTAssertTrue(project.tabs.isEmpty, "Closing a project must release every owned tab")
            XCTAssertTrue(projectScrollViews.allSatisfy { $0.documentView == nil },
                          "Closing a project must retire native documents retained by cached AppKit views")
            XCTAssertTrue(secondWeakContents.allSatisfy { $0.editor?.syntaxCoordinator == nil })
        }
        // AppKit may retain a detached text view while the hosting window is alive.
        // After its real owners are torn down, neither generation may survive.
        try await settle {
            (weakContents + secondWeakContents).allSatisfy { $0.file == nil && $0.editor == nil }
        }
        XCTAssertTrue((weakContents + secondWeakContents).allSatisfy {
            $0.file == nil && $0.editor == nil
        })
    }

    func testClosingNativeWindowReleasesItsProjectBeforeSwiftUIDisappears() throws {
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-closed-window-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("sample.swift")
        try "let value = \"中文 👋\"\n".write(to: path, atomically: true, encoding: .utf8)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([folder])
        manager.openFile(path.path)
        weak var retiredFile: FileTab?
        do {
            let pane = try XCTUnwrap(manager.selectedProject?.selectedTab)
            guard case .file(let file) = pane.content else {
                return XCTFail("Expected file to be owned by closed window")
            }
            retiredFile = file
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        window.orderFront(nil)
        window.close()

        XCTAssertNil(manager.attachedWindow,
                     "NSWindow close must release its manager before SwiftUI onDisappear")
        XCTAssertFalse(self.workspaceApplication.containsWindow(manager))
        XCTAssertTrue(manager.projects.isEmpty,
                      "Closing the native window must release its project owner")
        XCTAssertNil(retiredFile, "Closing the window must release its owned FileTab")
    }

    func testHundredThousandLineWorkspaceEditsSavesAndReleasesFile() async throws {
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-100k-workspace-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("large.swift")
        let source = (0..<100_000).map { row in
            "let value_\(row) = \(row) // 中文 👋 edit undo find verify\n"
        }.joined()
        let original = Data(source.utf8)
        XCTAssertGreaterThan(original.count, 5 << 20)
        XCTAssertLessThan(original.count, 8 << 20)
        try original.write(to: path)

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([folder])
        manager.openFile(path.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let host = NSHostingView(rootView: NativeSelectedFile(project: project))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.close() }

        weak var retiredFile: FileTab?
        do {
            let pane = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = pane.content else {
                return XCTFail("Expected a real file tab in WorkspaceDockView")
            }
            retiredFile = file
            try await file.waitForText()
            try await settle {
                host.layoutSubtreeIfNeeded()
                return (file.editorView as? NSScrollView)?.documentView is FocusReportingTextView
            }
            let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
            let editor = try XCTUnwrap(scroll.documentView as? FocusReportingTextView)
            XCTAssertNotNil(editor.syntaxCoordinator)
            XCTAssertEqual(Data(editor.string.utf8), original)

            for position in [0, source.utf16.count / 2, source.utf16.count - 1, 0] {
                editor.scrollRangeToVisible(NSRange(location: position, length: 0))
                editor.layoutSubtreeIfNeeded()
                let viewport = try XCTUnwrap(editor.nativeLayoutManager.textViewportLayoutController.viewportRange)
                let visible = NSRange(viewport, in: editor.nativeContentManager)
                XCTAssertLessThanOrEqual(visible.location, position)
                XCTAssertGreaterThanOrEqual(NSMaxRange(visible), position)
            }

            let appended = "let appended = \"中文 👋\"\n"
            editor.insertText(appended,
                              replacementRange: NSRange(location: source.utf16.count, length: 0))
            editor.breakUndoCoalescing()
            try await settle { file.isDirty }
            XCTAssertEqual(Data(file.text.utf8), original + Data(appended.utf8))
            editor.undoManager?.undo()
            try await settle { !file.isDirty }
            XCTAssertEqual(Data(file.text.utf8), original)
            editor.undoManager?.redo()
            try await settle { file.isDirty }
            XCTAssertEqual(Data(file.text.utf8), original + Data(appended.utf8))

            await file.save()
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(try Data(contentsOf: path), original + Data(appended.utf8))
            project.closeContent(.file(file))
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertNil(scroll.documentView, "Closing the file must detach its TextKit document")
            XCTAssertNil(editor.syntaxCoordinator, "Closing the file must retire its parser")
        }

        try await settle { retiredFile == nil }
        XCTAssertNil(retiredFile, "The live Dock must not retain a closed 100k FileTab")
    }

    func testEmbeddedAndFileMediaOwnIndependentPlayersAndStagingLifetimes() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-shared-media-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("TestFixtures/Media")

        func nativePlayers(in view: NSView) -> [AVPlayerView] {
            if let playerView = view as? AVPlayerView { return [playerView] }
            return view.subviews.flatMap { nativePlayers(in: $0) }
        }
        let project = Project(customDirectory: "/fixture/Shared media", layout: .init())
        defer { project.terminateAll() }
        let host = NSHostingView(rootView: NativeRetainedFiles(project: project))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 1080, height: 560),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1080, height: 560))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        window.contentView = container
        window.setContentSize(container.bounds.size)
        window.orderFront(nil)
        let pid = ProcessInfo.processInfo.processIdentifier
        // Activate the host's native accessibility tree without requiring this
        // offscreen window to appear in the system-wide window list.
        let ax = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(ax, AXError.success.rawValue)

        func attribute(_ element: NSObject, _ name: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(name)) else { return nil }
            return element.value(forKey: name)
        }
        func loadButton(in element: NSObject) -> NSObject? {
            if attribute(element, "accessibilityIdentifier") as? String == "bailey.markdown.media.load" {
                return element
            }
            let children = attribute(element, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(element, "accessibilityChildren") as? [NSObject] ?? []
            for child in children {
                if let found = loadButton(in: child) { return found }
            }
            return nil
        }

        var sources = [
            ("audio", fixtures.appendingPathComponent("demo-audio.m4a")),
            ("video", fixtures.appendingPathComponent("demo-video.mp4")),
        ]
        if let root = ProcessInfo.processInfo.environment["BAILEY_MEDIA_ACCEPTANCE_ROOT"] {
            let samples = URL(fileURLWithPath: root).appendingPathComponent("media")
            sources.append(("audio", samples.appendingPathComponent("音频-定位.wav")))
            sources.append(("video", samples.appendingPathComponent("视频-内置字幕.mp4")))
        }
        for (tag, fixture) in sources {
            let source = folder.appendingPathComponent("shared." + fixture.pathExtension)
            let bytes = try Data(contentsOf: fixture)
            try bytes.write(to: source)
            let document = folder.appendingPathComponent("Media.md")
            let markdown = Data("# Media\n\n<\(tag) controls src=\"\(source.lastPathComponent)\"></\(tag)>\n".utf8)
            try markdown.write(to: document)
            project.openLocalFile(source.path)
            let mediaTab = try XCTUnwrap(project.selectedTab)
            guard case .file(let media) = mediaTab.content else { return XCTFail("Expected media file tab") }
            project.openLocalFile(document.path)
            let markdownTab = try XCTUnwrap(project.selectedTab)
            guard case .file(let file) = markdownTab.content else { return XCTFail("Expected Markdown file tab") }
            file.setFilePreview(true)
            try await file.waitForText()
            try await settle {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                return media.mediaPlayer?.currentItem?.status == .readyToPlay
                    && file.currentMarkdownSnapshot != nil
            }
            let independent = try XCTUnwrap(media.mediaPlayer)
            let mountedPlayers = nativePlayers(in: host).compactMap(\.player)
            XCTAssertEqual(mountedPlayers.count, 1)
            XCTAssertTrue(mountedPlayers.first === independent,
                          "Only the standalone system player may exist before requesting Markdown media")
            // Exercise the real accessible control from this mounted host,
            // as the other native component tests do. Window-server enumeration
            // can omit an offscreen window during a complete host test run.
            XCTAssertTrue(host.window === window)
            try await settle {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                return loadButton(in: host) != nil
            }
            XCTAssertEqual(host.bounds.width, 1080, accuracy: 1,
                           "The window must retain its allocated viewport, not shrink to SwiftUI's ideal size")
            XCTAssertEqual(host.bounds.height, 560, accuracy: 1)
            let load = try XCTUnwrap(loadButton(in: host), "Markdown media button in its owning host")
            XCTAssertEqual(attribute(load, "accessibilityRole") as? String, kAXButtonRole)
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard load.responds(to: selector) else {
                return XCTFail("The real Markdown media button must expose a press action")
            }
            typealias Action = @convention(c) (AnyObject, Selector) -> Bool
            let press = unsafeBitCast(load.method(for: selector), to: Action.self)
            guard press(load, selector) else {
                return XCTFail("The real Markdown media button must perform its press action")
            }
            try await settle {
                host.layoutSubtreeIfNeeded()
                return nativePlayers(in: host).compactMap(\.player).contains {
                    $0 !== independent && $0.currentItem?.status == .readyToPlay
                }
            }
            let embedded = try XCTUnwrap(nativePlayers(in: host).compactMap(\.player).first { $0 !== independent })
            let independentItem = try XCTUnwrap(independent.currentItem)
            let embeddedItem = try XCTUnwrap(embedded.currentItem)
            XCTAssertEqual(independentItem.allowedAudioSpatializationFormats, .monoStereoAndMultichannel)
            XCTAssertEqual(embeddedItem.allowedAudioSpatializationFormats, .monoStereoAndMultichannel)
            let independentAsset = try XCTUnwrap(independentItem.asset as? AVURLAsset)
            let embeddedAsset = try XCTUnwrap(embeddedItem.asset as? AVURLAsset)
            XCTAssertEqual(try Data(contentsOf: independentAsset.url), bytes)
            XCTAssertEqual(try Data(contentsOf: embeddedAsset.url), bytes)
            XCTAssertNotEqual(independentAsset.url, embeddedAsset.url)
            XCTAssertEqual(independentAsset.url.resolvingSymlinksInPath(), source.resolvingSymlinksInPath())
            let stagedFolder = embeddedAsset.url.deletingLastPathComponent()
            XCTAssertTrue(stagedFolder.lastPathComponent.hasPrefix("Bailey-Markdown-"))
            let permissions = try XCTUnwrap(FileManager.default.attributesOfItem(
                atPath: stagedFolder.path
            )[.posixPermissions] as? Int)
            XCTAssertEqual(permissions & 0o077, 0)
            independent.isMuted = true
            embedded.isMuted = true
            let firstPosition = await independent.seek(to: CMTime(seconds: 1, preferredTimescale: 600),
                                                       toleranceBefore: .zero, toleranceAfter: .zero)
            let secondPosition = await embedded.seek(to: CMTime(seconds: 2, preferredTimescale: 600),
                                                   toleranceBefore: .zero, toleranceAfter: .zero)
            XCTAssertTrue(firstPosition)
            XCTAssertTrue(secondPosition)
            embedded.playImmediately(atRate: 1)
            independent.playImmediately(atRate: 1)
            try await settle { independent.rate != 0 && embedded.rate != 0 }
            embedded.pause()
            XCTAssertEqual(embedded.rate, 0)
            XCTAssertNotEqual(independent.rate, 0, "Pausing Markdown must not pause the independent media tab")
            project.closeContent(.file(file))
            try await settle {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                return embedded.currentItem == nil
            }
            XCTAssertNil(embedded.currentItem, "Closing the Markdown reader must retire its own AVPlayerItem")
            XCTAssertFalse(nativePlayers(in: host).contains { $0.player === embedded },
                           "The retired player must no longer be mounted")
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFolder.path),
                           "Staging must be removed at retirement, even while AppKit retains the old view")
            XCTAssertEqual(embedded.rate, 0)
            XCTAssertTrue(independent.currentItem === independentItem)
            XCTAssertTrue(media.mediaPlayer === independent)
            XCTAssertNotEqual(independent.rate, 0, "Closing Markdown must leave the other player's playback untouched")
            independent.pause()
            project.closeContent(.file(media))
            try await settle { independent.currentItem == nil }
            XCTAssertNil(media.mediaPlayer)
            XCTAssertTrue(project.tabs.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source), bytes)
            XCTAssertEqual(try Data(contentsOf: document), markdown)
        }
    }

    func testSevenRealFormatsSurviveOneHundredNativeViewerSwitchesAndClose() async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["BAILEY_PREVIEW_ACCEPTANCE_ROOT"] else {
            throw XCTSkip("Set BAILEY_PREVIEW_ACCEPTANCE_ROOT to the comprehensive sample directory")
        }
        let fixture = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bailey-mixed-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let primary = folder.appending(path: "primary")
        let secondary = folder.appending(path: "secondary")
        for root in [primary, secondary] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            for name in ["Markdown 综合验收.md", "HTML 综合验收.html", "graphics", "images", "media", "styles", "tables"] {
                try FileManager.default.copyItem(at: fixture.appending(path: name), to: root.appending(path: name))
            }
        }
        let names = ["Markdown 综合验收.md", "tables/复杂字段.csv", "graphics/复杂科研图.svg",
                     "HTML 综合验收.html", "images/动画-34帧.gif", "media/音频-定位.m4a",
                     "media/视频-内置字幕.mp4"]
        let paths = names.map { primary.appending(path: $0) }
        let otherPaths = names.map { secondary.appending(path: $0) }
        // Same filenames but different actual data in the second project.
        let otherHTML = try String(contentsOf: otherPaths[3], encoding: .utf8)
            .replacingOccurrences(of: "Bailey / HTML 综合验收", with: "Second window HTML")
        try Data(otherHTML.utf8).write(to: otherPaths[3])
        let otherCSV = try String(contentsOf: otherPaths[1], encoding: .utf8)
            .replacingOccurrences(of: "试样 A", with: "Second window CSV")
        try Data(otherCSV.utf8).write(to: otherPaths[1])
        let baseline = try (paths + otherPaths).map { try Data(contentsOf: $0) }
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }

        final class WeakOwner {
            let label: String
            weak var value: AnyObject?
            init(_ label: String, _ value: AnyObject) { self.label = label; self.value = value }
        }
        func mounted<T: NSView>(_ type: T.Type, in root: NSView, matching: (T) -> Bool = { _ in true }) -> T? {
            if let view = root as? T, view.window != nil, !view.isHiddenOrHasHiddenAncestor, matching(view) {
                return view
            }
            for child in root.subviews {
                if let view = mounted(type, in: child, matching: matching) { return view }
            }
            return nil
        }
        func memoryMiB() -> (resident: Double, peak: Double, footprint: Double) {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            XCTAssertEqual(result, KERN_SUCCESS)
            return (Double(info.resident_size) / 1_048_576, Double(info.resident_size_peak) / 1_048_576,
                    Double(info.phys_footprint) / 1_048_576)
        }

        let before = memoryMiB()
        let started = ProcessInfo.processInfo.systemUptime
        var weakOwners: [WeakOwner] = []
        var weakPlayers: [WeakOwner] = []
        var closedTabIDs = Set<UUID>()
        do {
            let manager = workspaceApplication.makeWindow()
            defer { manager.windowClosed() }
            manager.addLocalFolders([primary])
            let project = try XCTUnwrap(manager.selectedProject)
            var tabs: [PaneTab] = []
            var files: [FileTab] = []
            for path in paths {
                project.openFile(path.path)
                let tab = try XCTUnwrap(project.selectedTab)
                guard case .file(let file) = tab.content else { return XCTFail("Expected a real file tab") }
                tabs.append(tab)
                files.append(file)
                weakOwners.append(WeakOwner("file " + path.lastPathComponent, file))
            }
            XCTAssertEqual(Set(tabs.map(\.id)).count, 7)
            let host = NSHostingView(rootView: NativeSelectedFile(project: project))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            manager.attach(to: window)
            window.orderFront(nil)

            let otherManager = workspaceApplication.makeWindow()
            defer { otherManager.windowClosed() }
            otherManager.addLocalFolders([secondary])
            let otherProject = try XCTUnwrap(otherManager.selectedProject)
            let otherHost = NSHostingView(rootView: NativeSelectedFile(project: otherProject))
            let otherWindow = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 820, height: 560),
                                       styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
            otherWindow.isReleasedWhenClosed = false
            defer { otherWindow.close() }
            otherWindow.contentView = otherHost
            otherManager.attach(to: otherWindow)
            otherWindow.orderBack(nil)

            // Each iteration must reach a mounted native surface, not just a new selected ID.
            func ready(_ index: Int, file: FileTab, tab: PaneTab, project: Project,
                       host: NSView, window: NSWindow) -> Bool {
                host.layoutSubtreeIfNeeded()
                guard project.selectedTabID == tab.id else { return false }
                switch index {
                case 0:
                    return file.currentMarkdownSnapshot != nil
                        && mounted(NSScrollView.self, in: host) != nil
                case 1:
                    // The comprehensive fixture has five named records and
                    // one all-empty logical record; none may disappear.
                    return mounted(DelimitedGrid.self, in: host)?.table.numberOfRows == 6
                case 2:
                    return mounted(SVGPreviewScrollView.self, in: host)?.documentView?.subviews.isEmpty == false
                case 3:
                    guard let preview = file.htmlPreview else { return false }
                    return preview.webView.window === window && !preview.webView.isLoading && preview.webView.url != nil
                        && !preview.failed
                case 4:
                    return mounted(PreviewScrollView.self, in: host) { $0.accessibilityIdentifier() == "bailey.image.inspector" } != nil
                        && file.gifPlayback != nil
                default:
                    guard let player = file.mediaPlayer else { return false }
                    return mounted(AVPlayerView.self, in: host) { $0.player === player } != nil
                        && player.currentItem?.status == .readyToPlay
                }
            }
            var identities: [Int: ObjectIdentifier] = [:]
            var cachedPlayerViews: [Int: AVPlayerView] = [:]
            var memorySamples: [(resident: Double, peak: Double, footprint: Double)] = []
            for step in 0..<100 {
                let index = step % files.count
                let file = files[index]
                project.selectTab(tabs[index].id)
                if step < 4 {
                    try await file.waitForText()
                    project.setFilePreviewMode(.preview, for: tabs[index])
                }
                try await settle {
                    ready(index, file: file, tab: tabs[index], project: project, host: host, window: window)
                }
                guard ready(index, file: file, tab: tabs[index], project: project, host: host, window: window) else {
                    return XCTFail("Unready native viewer at step \(step), \(paths[index].lastPathComponent)")
                }
                XCTAssertFalse(file.isDirty)
                XCTAssertNil(file.reloadError)
                let retained: AnyObject
                switch index {
                case 0, 1, 2: retained = file.nativeTextStorage
                case 3: retained = try XCTUnwrap(file.htmlPreview)
                case 4: retained = try XCTUnwrap(file.gifPlayback)
                default: retained = try XCTUnwrap(file.mediaPlayer)
                }
                if let first = identities[index] {
                    XCTAssertEqual(ObjectIdentifier(retained), first, "Reload/remount must not replace the tab-owned state")
                } else {
                    identities[index] = ObjectIdentifier(retained)
                    // AppKit may cache an empty retired NSTextStorage. The FileTab
                    // must release, and its document must be cleared on true close.
                    if index >= 5, let player = retained as? AVPlayer {
                        let item = try XCTUnwrap(player.currentItem)
                        weakPlayers.append(WeakOwner(paths[index].lastPathComponent, player))
                        weakOwners.append(WeakOwner("item " + paths[index].lastPathComponent, item))
                        weakOwners.append(WeakOwner("asset " + paths[index].lastPathComponent, item.asset))
                    } else if index >= 3 {
                        weakOwners.append(WeakOwner("resource " + paths[index].lastPathComponent, retained))
                    }
                }
                if index == 3 {
                    let webView = try XCTUnwrap(file.htmlPreview?.webView)
                    let title = try await webView.evaluateJavaScript("document.querySelector('h1').textContent", contentWorld: .defaultClient) as? String
                    XCTAssertEqual(title, "Bailey / HTML 综合验收")
                }
                if index == 4, step == 4 {
                    let playback = try XCTUnwrap(file.gifPlayback)
                    playback.togglePause(automaticallyPlays: true)
                    XCTAssertTrue(playback.isPaused(automaticallyPlays: true))
                } else if index == 4 {
                    XCTAssertEqual(file.gifPlayback?.isPaused(automaticallyPlays: true), true)
                }
                // Keep all seven first-window owners alive while actually opening
                // and closing a same-named file in the other native window.
                otherProject.openFile(otherPaths[index].path)
                let otherTab = try XCTUnwrap(otherProject.selectedTab)
                guard case .file(let otherFile) = otherTab.content else {
                    return XCTFail("Expected an independently owned file in the second window")
                }
                XCTAssertTrue(closedTabIDs.insert(otherTab.id).inserted)
                XCTAssertFalse(otherFile === file)
                XCTAssertEqual(otherFile.path, otherPaths[index].path)
                XCTAssertEqual(otherProject.tabs.count, 1)
                weakOwners.append(WeakOwner("second window tab \(step)", otherFile))
                if index < 4 {
                    try await otherFile.waitForText()
                    otherProject.setFilePreviewMode(.preview, for: otherTab)
                }
                try await settle {
                    ready(index, file: otherFile, tab: otherTab, project: otherProject,
                          host: otherHost, window: otherWindow)
                }
                guard ready(index, file: otherFile, tab: otherTab, project: otherProject,
                            host: otherHost, window: otherWindow) else {
                    return XCTFail("Unready second-window viewer at step \(step)")
                }
                XCTAssertFalse(otherFile.isDirty)
                XCTAssertNil(otherFile.reloadError)
                if index < 4 {
                    XCTAssertFalse(otherFile.nativeTextStorage === file.nativeTextStorage)
                }
                if index == 1 {
                    XCTAssertTrue(otherFile.text.contains("Second window CSV"))
                    XCTAssertFalse(file.text.contains("Second window CSV"))
                } else if index == 3 {
                    let preview = try XCTUnwrap(otherFile.htmlPreview)
                    XCTAssertFalse(preview === file.htmlPreview)
                    let title = try await preview.webView.evaluateJavaScript(
                        "document.querySelector('h1').textContent", contentWorld: .defaultClient
                    ) as? String
                    XCTAssertEqual(title, "Second window HTML")
                    weakOwners.append(WeakOwner("second window HTML \(step)", preview))
                } else if index == 4 {
                    let playback = try XCTUnwrap(otherFile.gifPlayback)
                    XCTAssertFalse(playback === file.gifPlayback)
                    weakOwners.append(WeakOwner("second window GIF \(step)", playback))
                } else if index >= 5 {
                    let player = try XCTUnwrap(otherFile.mediaPlayer)
                    XCTAssertFalse(player === file.mediaPlayer)
                    let item = try XCTUnwrap(player.currentItem)
                    weakPlayers.append(WeakOwner("second window player \(step)", player))
                    weakOwners.append(WeakOwner("second window item \(step)", item))
                    weakOwners.append(WeakOwner("second window asset \(step)", item.asset))
                    let asset = try XCTUnwrap(item.asset as? AVURLAsset)
                    XCTAssertEqual(asset.url.resolvingSymlinksInPath().path,
                                   otherPaths[index].resolvingSymlinksInPath().path)
                    player.isMuted = true
                    let moved = await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600),
                                                  toleranceBefore: .zero, toleranceAfter: .zero)
                    XCTAssertTrue(moved)
                    XCTAssertEqual(player.currentTime().seconds, 1, accuracy: 0.1)
                }
                if step == 99 {
                    otherWindow.close()
                    XCTAssertNil(otherManager.attachedWindow)
                    XCTAssertFalse(workspaceApplication.containsWindow(otherManager))
                    XCTAssertTrue(otherManager.projects.isEmpty)
                    otherWindow.contentView = nil
                } else {
                    otherProject.close(otherTab)
                    XCTAssertTrue(otherProject.tabs.isEmpty)
                }
                XCTAssertNil(otherFile.htmlPreview)
                XCTAssertNil(otherFile.gifPlayback)
                XCTAssertNil(otherFile.mediaPlayer)
                XCTAssertTrue(otherFile.text.isEmpty)
                XCTAssertEqual(project.tabs.count, 7)
                XCTAssertTrue(manager.attachedWindow === window)
                XCTAssertTrue(ready(index, file: file, tab: tabs[index], project: project, host: host, window: window),
                              "Closing the other owner must not invalidate the active viewer")

                if index >= 5 {
                    let player = try XCTUnwrap(file.mediaPlayer)
                    player.isMuted = true
                    if step < 7 {
                        let moved = await player.seek(to: CMTime(seconds: 2, preferredTimescale: 600),
                                                      toleranceBefore: .zero, toleranceAfter: .zero)
                        XCTAssertTrue(moved)
                        cachedPlayerViews[index] = try XCTUnwrap(mounted(AVPlayerView.self, in: host) { $0.player === player })
                        player.playImmediately(atRate: 1)
                    } else {
                        XCTAssertEqual(player.rate, 0)
                        XCTAssertEqual(player.currentTime().seconds, 2, accuracy: 0.5)
                    }
                }
                if step > 0 {
                    let last = (step - 1) % files.count
                    if last >= 5 {
                        let player = try XCTUnwrap(files[last].mediaPlayer)
                        try await settle { player.rate == 0 }
                        XCTAssertEqual(player.rate, 0)
                        if let cached = cachedPlayerViews.removeValue(forKey: last) {
                            try await settle { cached.player == nil }
                            guard cached.player == nil else {
                                return XCTFail("A dismantled native view must not own its former player")
                            }
                            XCTAssertFalse(cached.updatesNowPlayingInfoCenter)
                        }
                    }
                }
                if step.isMultiple(of: 10) { memorySamples.append(memoryMiB()) }
            }
            XCTAssertEqual(closedTabIDs.count, 100)
            XCTAssertEqual(project.tabs.count, 7)
            XCTAssertEqual(identities.count, 7)
            project.selectTab(tabs[0].id)
            project.setFilePreviewMode(.source, for: tabs[0])
            let markdown = files[0]
            try await settle { markdown.editorView?.window === window }
            let editor = try XCTUnwrap((markdown.editorView as? NSScrollView)?.documentView as? FocusReportingTextView)
            let original = markdown.text
            editor.insertText("X", replacementRange: NSRange(location: 0, length: 0))
            try await settle { markdown.isDirty }
            XCTAssertTrue(markdown.isDirty)
            try XCTUnwrap(editor.undoManager).undo()
            try await settle { !markdown.isDirty }
            XCTAssertEqual(markdown.text, original)
            XCTAssertFalse(markdown.isDirty)
            XCTAssertEqual(ObjectIdentifier(markdown.nativeTextStorage), identities[0])

            project.closePanels(project.tabs.map { .tab($0.id) })
            XCTAssertTrue(project.tabs.isEmpty)
            for file in files {
                XCTAssertNil(file.mediaPlayer)
                XCTAssertNil(file.htmlPreview)
                XCTAssertNil(file.gifPlayback)
                XCTAssertTrue(file.text.isEmpty)
            }
            manager.close(project)
            XCTAssertFalse(manager.projects.contains { $0 === project })
            window.contentView = nil
            print("PREVIEW_MIXED primary_switches=100 secondary_opens_and_closes=100 elapsed_s=\(ProcessInfo.processInfo.systemUptime - started) initial_mib=\(before) samples_mib=\(memorySamples)")
        }
        try await settle { weakOwners.allSatisfy { $0.value == nil } }
        XCTAssertTrue(weakOwners.allSatisfy { $0.value == nil }, "Closed owners: \(weakOwners.filter { $0.value != nil }.map(\.label))")
        // AVKit can retain an empty AVPlayer via its private controller after
        // the view is dismantled. Test the real media lifetime, and surface
        // any retained shells instead of calling them fully deallocated.
        for owner in weakPlayers {
            if let player = owner.value as? AVPlayer {
                XCTAssertEqual(player.rate, 0)
                XCTAssertNil(player.currentItem)
            }
        }
        for (path, original) in zip(paths + otherPaths, baseline) {
            XCTAssertEqual(try Data(contentsOf: path), original, "Source bytes changed: \(path.path)")
        }
        print("PREVIEW_MIXED after_release_mib=\(memoryMiB()) live_owners=\(weakOwners.filter { $0.value != nil }.count) retained_empty_players=\(weakPlayers.filter { $0.value != nil }.map(\.label))")
    }

    func testFiveLargeFileTabsReleaseNativeDocumentsAfterRealProjectClose() async throws {
        final class WeakFileOwner {
            weak var file: FileTab?
            init(_ file: FileTab) { self.file = file }
        }

        func currentResidentMiB() -> Double {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(
                MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size
            )
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            XCTAssertEqual(result, KERN_SUCCESS)
            return Double(info.resident_size) / 1_048_576
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-large-5tabs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rssBefore = currentResidentMiB()
        for (cycle, sizeMiB) in [0, 8, 16, 32, 32].enumerated() {
            let limit = sizeMiB << 20
            let source = String(repeating: String(repeating: "a", count: 511) + "\n",
                                count: limit / 512)
            XCTAssertEqual(source.utf8.count, limit)
            var paths: [URL] = []
            for index in 0..<5 {
                let path = root.appendingPathComponent("cycle\(cycle)-\(index).txt")
                let data = limit == 0 ? Data() : Data(String(index).utf8) + Data(source.utf8.dropFirst())
                XCTAssertEqual(data.count, limit)
                try data.write(to: path)
                paths.append(path)
            }
            let manager = workspaceApplication.makeWindow()
            defer { manager.windowClosed() }
            manager.addLocalFolders([root])
            manager.openFile(paths[0].path)
            let project = try XCTUnwrap(manager.selectedProject)
            for path in paths.dropFirst() { project.openFile(path.path) }
            XCTAssertEqual(project.tabs.count, 5)

            let host = NSHostingView(rootView: NativeRetainedFiles(project: project))
            let window = NSWindow(
                contentRect: NSRect(x: -950, y: -950, width: 1_600, height: 620),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFront(nil)
            let deadline = Date().addingTimeInterval(90)
            var mounted = false
            while Date() < deadline {
                host.layoutSubtreeIfNeeded()
                mounted = project.tabs.allSatisfy { tab in
                    guard case .file(let file) = tab.content,
                          let scroll = file.editorView as? NSScrollView,
                          let editor = scroll.documentView as? FocusReportingTextView else {
                        return false
                    }
                    return file.nativeTextStorage.length == limit
                        && editor.textStorage === file.nativeTextStorage
                }
                if mounted { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(mounted, "Five native document owners must really mount")
            guard mounted else {
                window.contentView = nil
                window.close()
                throw WorkspaceError.timedOut
            }
            let activeRSS = currentResidentMiB()
            let oldOwners = project.tabs.compactMap { tab -> WeakFileOwner? in
                guard case .file(let file) = tab.content else { return nil }
                return WeakFileOwner(file)
            }
            let oldStorages = project.tabs.compactMap { tab -> NSTextStorage? in
                guard case .file(let file) = tab.content else { return nil }
                return file.nativeTextStorage
            }
            let cachedScrollViews = project.tabs.compactMap { tab -> NSScrollView? in
                guard case .file(let file) = tab.content else { return nil }
                return file.editorView as? NSScrollView
            }
            XCTAssertEqual(oldOwners.count, 5)
            XCTAssertEqual(cachedScrollViews.count, 5)
            XCTAssertTrue(oldStorages.allSatisfy { $0.length == limit })

            // Publish real bytes through the first editor before closing all five.
            if let first = project.tabs.first,
               case .file(let file) = first.content,
               let scroll = file.editorView as? NSScrollView,
               let editor = scroll.documentView as? FocusReportingTextView {
                editor.insertText("Z", replacementRange: NSRange(location: 0, length: limit == 0 ? 0 : 1))
                XCTAssertTrue(file.isDirty)
                await file.save()
                XCTAssertNil(file.saveError)
                XCTAssertFalse(file.isDirty)
                let actual = try Data(contentsOf: paths[0])
                XCTAssertEqual(actual.count, max(1, limit))
                XCTAssertEqual(actual.first, 90)
                let reopened = FileTab(path: paths[0].path, backend: LocalWorkspaceBackend.shared,
                                       workspaceIdentity: nil)
                try await reopened.waitForText()
                XCTAssertEqual(Data(reopened.text.utf8), actual,
                               "Every size must round-trip its final saved bytes")
                reopened.retireContent()
            } else {
                XCTFail("The first native editor must be mounted")
            }

            project.closePanels(project.tabs.map { .tab($0.id) })
            XCTAssertTrue(project.tabs.isEmpty, "Closing the selected tabs must retire all five")
            XCTAssertTrue(project.dock.activeMember?.isWorkspaceBlank == true)
            XCTAssertTrue(cachedScrollViews.allSatisfy { $0.documentView == nil })
            XCTAssertTrue(oldStorages.allSatisfy { $0.length == 0 },
                          "AppKit must not retain the retired text in cached views")
            let releasedDeadline = Date().addingTimeInterval(20)
            while oldOwners.contains(where: { $0.file != nil }), Date() < releasedDeadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(oldOwners.allSatisfy { $0.file == nil },
                          "Closing all tabs must release every FileTab")
            project.tabs.forEach(project.close)
            host.removeFromSuperview()
            window.contentView = nil
            window.close()
            let postCloseRSS = currentResidentMiB()
            print("P3_FIVE_LARGE_TABS cycle=\(cycle) each_mib=\(sizeMiB) "
                  + "resident_before_mib=\(rssBefore) active_mib=\(activeRSS) "
                  + "post_close_with_fixtures_mib=\(postCloseRSS) "
                  + "retained_file_owners=\(oldOwners.filter { $0.file != nil }.count) "
                  + "retained_text_bytes=\(oldStorages.reduce(0) { $0 + $1.length })")
        }
        // System allocators may keep free pages resident; RSS is diagnostic,
        // not a substitute for the assertions about native owners and bytes.
        print("P3_FIVE_LARGE_TABS_FINAL initial_mib=\(rssBefore) "
              + "after_scopes_mib=\(currentResidentMiB())")
    }

    func testFiveConcurrentNativeEditorsReleaseDocumentAndParsingTasks() async throws {
        final class WeakEditor {
            weak var editor: FocusReportingTextView?
            init(_ editor: FocusReportingTextView) { self.editor = editor }
        }
        final class WeakFile {
            weak var file: FileTab?
            init(_ file: FileTab) { self.file = file }
        }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-native-5tabs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let baseline = String(repeating: "let item = \"中文 👋\" // exact data\n", count: 10_000)
        for cycle in 0..<5 {
            var files: [FileTab] = []
            var windows: [NSWindow] = []
            var hosts: [NSHostingView<SourceTextEditor>] = []
            var weakEditors: [WeakEditor] = []
            var weakFiles: [WeakFile] = []
            for i in 0..<5 {
                let url = folder.appendingPathComponent("source\(cycle)-\(i).swift")
                try baseline.write(to: url, atomically: true, encoding: .utf8)
                let file = FileTab(path: url.path, backend: LocalWorkspaceBackend.shared,
                                   workspaceIdentity: nil)
                try await file.waitForText()
                let host = NSHostingView(rootView: SourceTextEditor(
                    file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                    palette: .theme(dark: (cycle + i).isMultiple(of: 2)),
                    wrapLines: !(cycle + i).isMultiple(of: 2), isFocused: false
                ))
                host.frame = NSRect(x: 0, y: 0, width: 680, height: 450)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFront(nil)
                host.layoutSubtreeIfNeeded()
                try await settle { file.editorView != nil }
                let editor = try XCTUnwrap((file.editorView as? NSScrollView)?
                    .documentView as? FocusReportingTextView)
                XCTAssertEqual(editor.string, baseline)
                XCTAssertNotNil(editor.syntaxCoordinator)
                editor.insertText(String(i), replacementRange: NSRange(location: 0, length: 0))
                try await settle { file.isDirty && file.text.hasPrefix(String(i)) }
                editor.undoManager?.undo()
                try await settle { file.text == baseline && !file.isDirty }
                XCTAssertEqual(editor.string, baseline)
                files.append(file)
                hosts.append(host)
                windows.append(window)
                weakEditors.append(WeakEditor(editor))
                weakFiles.append(WeakFile(file))
            }
            print("T5_NATIVE_LIFETIME cycle=\(cycle) simultaneous=\(weakEditors.count) allRetained=\(weakEditors.allSatisfy { $0.editor != nil })")
            XCTAssertTrue(weakEditors.allSatisfy { $0.editor != nil })
            // A real tab/window close retires its TextKit document before
            // releasing the SwiftUI host (Project.close / terminateAll). This
            // test must exercise that ownership contract, not rely on AppKit
            // eventually discarding a cached NSHostingView by itself.
            let cachedScrolls = files.compactMap { $0.editorView as? NSScrollView }
            XCTAssertEqual(cachedScrolls.count, 5)
            for file in files { file.retireContent() }
            XCTAssertTrue(files.allSatisfy { $0.editorView == nil })
            XCTAssertTrue(cachedScrolls.allSatisfy { $0.documentView == nil },
                          "Retired TextKit document must leave the cached scroll views")
            for item in weakEditors {
                guard let editor = item.editor else { continue }
                XCTAssertNil(editor.syntaxCoordinator)
                XCTAssertNil(editor.delegate)
                XCTAssertFalse(editor.isEditable)
                XCTAssertFalse(editor.isSelectable)
                XCTAssertFalse(editor.undoManager?.canUndo ?? true)
                XCTAssertFalse(editor.undoManager?.canRedo ?? true)
                XCTAssertEqual(editor.textStorage?.length ?? 0, 0,
                               "AppKit may retain the view, not the retired source bytes")
            }
            for i in (0..<windows.count).reversed() {
                hosts[i].removeFromSuperview()
                windows[i].contentView = nil
                windows[i].close()
            }
            hosts.removeAll()
            windows.removeAll()
            files.removeAll()
            try await settle { weakFiles.allSatisfy { $0.file == nil } }
            let releasedFiles = weakFiles.filter { $0.file == nil }.count
            XCTAssertEqual(releasedFiles, 5, "cycle \(cycle): FileTab owners still held")
            // NSWindow and TextKit can cache *detached* view instances longer
            // than their document owner. The required guarantee is that those
            // cached views cannot retain live source, parsers or Undo state.
            for item in weakEditors {
                guard let editor = item.editor else { continue }
                XCTAssertNil(editor.superview)
                XCTAssertNil(editor.window)
                XCTAssertNil(editor.syntaxCoordinator)
                XCTAssertNil(editor.delegate)
                XCTAssertFalse(editor.isEditable)
                XCTAssertFalse(editor.isSelectable)
                XCTAssertFalse(editor.undoManager?.canUndo ?? true)
                XCTAssertFalse(editor.undoManager?.canRedo ?? true)
                XCTAssertEqual(editor.textStorage?.length ?? 0, 0)
            }
            let releasedViews = weakEditors.filter { $0.editor == nil }.count
            print("T5_NATIVE_LIFETIME cycle=\(cycle) simultaneous=5 releasedViews=\(releasedViews) retiredViews=5 filesReleased=\(releasedFiles)")
        }
    }

    func testExternalReloadReleasesObsoleteDocumentEvenWhenOldScrollViewIsCached() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("reload.swift")
        let oldText = String(repeating: "let stale = \"中文 😀\"\n", count: 400)
        let newText = "let current = \"updated 👋\"\n"
        try oldText.write(to: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 14, weight: .regular),
            palette: .theme(dark: false), wrapLines: false, isFocused: false
        ))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 700, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        try await settle { host.layoutSubtreeIfNeeded(); return file.editorView != nil }
        // The old SwiftUI host and scroll may be retained by a pending AppKit
        // layout even after its tab's document generation becomes obsolete.
        let cachedScroll = try XCTUnwrap(file.editorView as? NSScrollView)
        var editor: FocusReportingTextView? = try XCTUnwrap(
            cachedScroll.documentView as? FocusReportingTextView)
        // Keep the obsolete view alive on purpose: AppKit may cache it even
        // though the owning FileTab has retired its document.
        let cachedRetiredEditor = try XCTUnwrap(editor)
        XCTAssertEqual(editor?.string, oldText)
        let initialRevision = file.reloadRevision
        // A successful refresh of byte-identical content must not retire the
        // document, reset Undo or replace the tab's native view.
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        XCTAssertEqual(file.reloadRevision, initialRevision)
        XCTAssertTrue(file.editorView === cachedScroll)
        XCTAssertTrue(cachedScroll.documentView === editor)
        XCTAssertTrue(window.makeFirstResponder(editor),
            "Retiring a clean editor must also handle a previously focused NSTextView")
        host.removeFromSuperview()
        try newText.write(to: path, atomically: true, encoding: .utf8)
        file.reloadFromDiskIfClean()
        try await settle { file.text == newText && file.reloadRevision > 0 }
        editor = nil
        XCTAssertNil(file.editorView, "The file must not expose a stale native editor after reload")
        XCTAssertNil(cachedScroll.documentView,
                     "A retired file generation must not keep its obsolete native text document")
        XCTAssertNil(cachedRetiredEditor.superview)
        XCTAssertNil(cachedRetiredEditor.syntaxCoordinator)
        XCTAssertNil(cachedRetiredEditor.delegate)
        XCTAssertFalse(cachedRetiredEditor.isEditable)
        XCTAssertFalse(cachedRetiredEditor.isSelectable)
        XCTAssertFalse(cachedRetiredEditor.undoManager?.canUndo ?? true)
        XCTAssertFalse(cachedRetiredEditor.undoManager?.canRedo ?? true)
        XCTAssertEqual(cachedRetiredEditor.textStorage?.length ?? 0, 0,
                       "A cached obsolete view must release its text immediately")

        let replacementHost = NSHostingView(rootView: FileViewerView(file: file))
        window.contentView = replacementHost
        try await settle {
            replacementHost.layoutSubtreeIfNeeded()
            return file.editorView !== cachedScroll && file.editorView != nil
        }
        let freshScroll = try XCTUnwrap(file.editorView as? NSScrollView)
        var freshEditor: FocusReportingTextView? = try XCTUnwrap(
            freshScroll.documentView as? FocusReportingTextView)
        let cachedReplacementEditor = try XCTUnwrap(freshEditor)
        XCTAssertEqual(freshEditor?.string, newText)
        XCTAssertFalse(freshEditor?.undoManager?.canUndo ?? true)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), newText)

        // The same generation handoff also applies when valid text becomes
        // binary: the old document must leave memory while the real file tab
        // switches to its unsupported-content view.
        let binary = Data([0xFF, 0x00, 0xFE])
        try binary.write(to: path)
        file.reloadFromDiskIfClean()
        try await settle {
            replacementHost.layoutSubtreeIfNeeded()
            if case .unavailable = file.content { return true }
            return false
        }
        freshEditor = nil
        XCTAssertNil(freshScroll.documentView)
        XCTAssertNil(cachedReplacementEditor.superview)
        XCTAssertNil(cachedReplacementEditor.syntaxCoordinator)
        XCTAssertNil(cachedReplacementEditor.delegate)
        XCTAssertFalse(cachedReplacementEditor.isEditable)
        XCTAssertFalse(cachedReplacementEditor.isSelectable)
        XCTAssertFalse(cachedReplacementEditor.undoManager?.canUndo ?? true)
        XCTAssertFalse(cachedReplacementEditor.undoManager?.canRedo ?? true)
        XCTAssertEqual(cachedReplacementEditor.textStorage?.length ?? 0, 0,
                       "Switching to binary must retire the old text without waiting for AppKit")
        XCTAssertTrue(file.text.isEmpty)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), binary)
    }

    func testReloadedDocumentDoesNotShareUndoWithRetiredNativeView() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data("old\n".utf8).write(to: path)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: FileViewerView(file: file))
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 700, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            file.retireContent()
            window.contentView = nil
            window.close()
        }
        window.contentView = host
        window.orderFront(nil)
        try await settle { host.layoutSubtreeIfNeeded(); return file.editorView != nil }
        let oldScroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let oldEditor = try XCTUnwrap(oldScroll.documentView as? NativeCodeTextView)
        let oldUndo = try XCTUnwrap(oldEditor.undoManager)
        oldEditor.insertText("first ", replacementRange: NSRange(location: 0, length: 0))
        oldEditor.breakUndoCoalescing()
        XCTAssertTrue(oldUndo.canUndo)
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data("first old\n".utf8))

        // A byte-identical read and remount must preserve the same history.
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        XCTAssertTrue(file.documentUndoManager === oldUndo)
        XCTAssertTrue(oldUndo.canUndo)

        // An accepted replacement is a different document, even while
        // AppKit still retains the old native responder.
        try Data("new\n".utf8).write(to: path)
        file.reloadFromDiskIfClean()
        try await file.waitForText()
        try await settle {
            host.layoutSubtreeIfNeeded()
            return file.editorView != nil && file.editorView !== oldScroll
        }
        let newScroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let newEditor = try XCTUnwrap(newScroll.documentView as? NativeCodeTextView)
        let newUndo = try XCTUnwrap(newEditor.undoManager)
        XCTAssertFalse(newUndo === oldUndo)
        XCTAssertFalse(oldUndo.canUndo)
        XCTAssertFalse(oldUndo.canRedo)
        XCTAssertFalse(oldEditor.allowsUndo)
        XCTAssertTrue(newUndo === file.documentUndoManager)

        newEditor.insertText("second ", replacementRange: NSRange(location: 0, length: 0))
        newEditor.breakUndoCoalescing()
        XCTAssertEqual(file.text, "second new\n")
        XCTAssertTrue(newUndo.canUndo)
        XCTAssertFalse(oldUndo.canUndo, "The obsolete responder must not acquire current document history")
        if oldUndo.canUndo { oldUndo.undo() }
        XCTAssertEqual(file.text, "second new\n", "An obsolete undo owner must not mutate the current document")
        if newUndo.canUndo { newUndo.undo() }
        XCTAssertEqual(file.text, "new\n")
        if newUndo.canRedo { newUndo.redo() }
        XCTAssertEqual(file.text, "second new\n")
    }

    func testRetiredNativeDocumentReleasesLargeTextFromCachedAppKitView() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("retire.swift")
        let source = String(repeating: "let value = \"中文 👋\"\n", count: 10_000)
        try source.write(to: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        try await file.waitForText()
        let host = NSHostingView(rootView: SourceTextEditor(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: true), wrapLines: false, isFocused: false
        ))
        let window = NSWindow(contentRect: NSRect(x: -910, y: -910, width: 680, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        window.contentView = host
        window.orderFront(nil)
        try await settle { host.layoutSubtreeIfNeeded(); return file.editorView != nil }
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        // Deliberately keep the old view alive: AppKit is entitled to cache
        // detached view objects, but not the retired file's large text buffer.
        let editor = try XCTUnwrap(scroll.documentView as? FocusReportingTextView)
        XCTAssertGreaterThan(editor.textStorage?.length ?? 0, 100_000)
        let contentStorage = try XCTUnwrap(editor.textContentStorage)
        let oldStorage = try XCTUnwrap(editor.textStorage)
        let layoutManager = try XCTUnwrap(editor.textLayoutManager)
        XCTAssertTrue(contentStorage.textLayoutManagers.contains { $0 === layoutManager })
        file.retireContent()
        XCTAssertFalse(contentStorage.textLayoutManagers.contains { $0 === layoutManager },
                       "A retired view must no longer bind the old document to its layout manager")
        XCTAssertNil(file.editorView)
        XCTAssertNil(scroll.documentView)
        XCTAssertNil(editor.syntaxCoordinator)
        XCTAssertFalse(editor.isEditable)
        XCTAssertEqual(oldStorage.length, 0,
                       "The retired document must release its obsolete text bytes")
        XCTAssertEqual(editor.textStorage?.length ?? 0, 0,
                       "A cached retired view must not retain document bytes")
        XCTAssertTrue(file.text.isEmpty, "A retired file must not keep a second text buffer")
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), source)
    }

    func testEditorRetainsScrollAndReleasesRetiredNativeResources() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("scroll.txt")
        let contents = (0..<400).map { "Line \($0) 中文 😀\r\n" }.joined()
        try contents.write(to: path, atomically: true, encoding: .utf8)
        var file: FileTab? = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file?.waitForText()
        weak var releasedFile = file
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.orderFront(nil)
        defer { window.close() }

        func mount(_ file: FileTab) -> NSHostingView<SourceTextEditor> {
            let host = NSHostingView(rootView: SourceTextEditor(
                file: file, font: .monospacedSystemFont(ofSize: 14, weight: .regular),
                palette: .theme(dark: true), wrapLines: false, isFocused: false
            ))
            host.frame = container.bounds
            container.addSubview(host)
            host.layoutSubtreeIfNeeded()
            return host
        }
        var host: NSHostingView<SourceTextEditor>? = mount(try XCTUnwrap(file))
        try await settle { file?.editorView != nil }
        var retiredScroll: NSScrollView? = file?.editorView as? NSScrollView
        var retiredEditor: FocusReportingTextView? = try XCTUnwrap(retiredScroll?.documentView as? FocusReportingTextView)
        weak var releasedEditor = retiredEditor
        retiredScroll?.contentView.setBoundsOrigin(NSPoint(x: 0, y: 900))
        retiredScroll?.reflectScrolledClipView(try XCTUnwrap(retiredScroll?.contentView))
        let before = try XCTUnwrap(retiredScroll?.contentView.bounds.origin)
        XCTAssertGreaterThan(before.y, 0)
        host?.removeFromSuperview()
        host = nil
        host = mount(try XCTUnwrap(file))
        try await settle { file?.editorView != nil }
        XCTAssertTrue(file?.editorView === retiredScroll)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(retiredScroll?.contentView.bounds.origin, before)
        XCTAssertEqual(retiredEditor?.string, contents)

        // An old, now-clean document can still have redo transactions.
        // Replacing its bytes must retire that Undo history, not just its callbacks.
        retiredEditor?.insertText("temporary edit", replacementRange: NSRange(location: 0, length: 0))
        try await settle { file?.isDirty == true }
        retiredEditor?.undoManager?.undo()
        try await settle { file?.isDirty == false }
        XCTAssertTrue(retiredEditor?.undoManager?.canRedo == true)
        host?.removeFromSuperview()
        host = nil
        try "changed on disk\n".write(to: path, atomically: true, encoding: .utf8)
        file?.reloadFromDiskIfClean()
        try await settle { file?.text == "changed on disk\n" }
        XCTAssertFalse(retiredEditor?.isEditable ?? true,
                       "The retired NSTextView must not accept new edits or undo registrations")
        XCTAssertFalse(retiredEditor?.undoManager?.canUndo ?? true)
        XCTAssertFalse(retiredEditor?.undoManager?.canRedo ?? true,
                       "Retired document's UndoManager must not retain obsolete TextKit storage")
        retiredEditor?.insertText("stale editor", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(file?.text, "changed on disk\n")
        XCTAssertFalse(try XCTUnwrap(file).isDirty)
        host = mount(try XCTUnwrap(file))
        try await settle { file?.editorView != nil }
        weak var currentEditor = (file?.editorView as? NSScrollView)?.documentView
        XCTAssertFalse(currentEditor === retiredEditor)
        XCTAssertEqual((currentEditor as? FocusReportingTextView)?.string, "changed on disk\n")
        XCTAssertFalse((currentEditor as? FocusReportingTextView)?.undoManager?.canUndo ?? true)
        // A retired document must be unusable immediately (checked above),
        // but AppKit may keep its views alive until the window is torn down.
        host?.removeFromSuperview()
        host = nil
        file?.retireContent()
        window.contentView = nil
        window.close()
        retiredScroll = nil
        retiredEditor = nil
        file = nil
        try await settle { releasedFile == nil }
        XCTAssertNil(releasedFile, "Closed FileTab is still owned")
        for editor in [releasedEditor, currentEditor as? FocusReportingTextView].compactMap({ $0 }) {
            XCTAssertNil(editor.superview)
            XCTAssertNil(editor.window)
            XCTAssertNil(editor.syntaxCoordinator)
            XCTAssertNil(editor.delegate)
            XCTAssertFalse(editor.isEditable)
            XCTAssertFalse(editor.isSelectable)
            XCTAssertFalse(editor.undoManager?.canUndo ?? true)
            XCTAssertFalse(editor.undoManager?.canRedo ?? true)
            XCTAssertEqual(editor.textStorage?.length ?? 0, 0,
                           "AppKit-cached retired view must not retain the obsolete document")
        }
    }

    func testObservedDockMoveReparentsRealEditorAndPreservesUndoAndScroll() async throws {
        let previousWindows = SessionStore.load()
        let previousHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(previousWindows)
            TerminalHistoryStore.save(previousHistories)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("dock.txt")
        let original = (0..<400).map { "Line \($0) 中文😀\n" }.joined()
        try original.write(to: path, atomically: true, encoding: .utf8)
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        manager.openFile(path.path)
        let project = try XCTUnwrap(manager.selectedProject)
        let pane = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = pane.content else { return XCTFail("Expected a file") }
        let browser = project.newBrowserTab(initialFocus: .none)
        let browserPane = try XCTUnwrap(project.selectedTab)
        let webView = browser.webView
        let source = try XCTUnwrap(project.dock.group(containing: .tab(pane.id)))
        XCTAssertTrue(project.dock.move(.files, into: source.id))
        project.selectTab(browserPane.id)
        project.dock.select(.files, extending: .toggle)
        project.selectTab(pane.id, extending: .toggle)
        let host = NSHostingView(rootView: NativeSelectedFile(project: project))
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        host.frame = root.bounds
        root.addSubview(host)
        let window = NSWindow(contentRect: root.bounds,
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = root
        manager.attach(to: window)
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        try await settle { file.editorView?.window === window }
        let scroll = try XCTUnwrap(file.editorView as? NSScrollView)
        let editor = try XCTUnwrap(scroll.documentView as? FocusReportingTextView)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(editor))
        editor.insertText("E", replacementRange: NSRange(location: 0, length: 0))
        try await settle { file.isDirty }
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 900))
        scroll.reflectScrolledClipView(scroll.contentView)
        // Derive the insertion point from the rendered viewport, not a fixed
        // line number: fonts and pane heights vary across macOS/Xcode runners.
        // A caret outside the pane makes AppKit legitimately scroll it into view.
        let point = CGPoint(x: 20, y: scroll.contentView.bounds.minY + 30)
        let screenPoint = window.convertPoint(toScreen: editor.convert(point, to: nil))
        let offset = editor.characterIndex(for: screenPoint)
        XCTAssertNotEqual(offset, NSNotFound)
        editor.setSelectedRange(NSRange(location: offset, length: 0))
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 900))
        scroll.reflectScrolledClipView(scroll.contentView)
        let scrollBefore = scroll.contentView.bounds.origin
        let heightBefore = scroll.bounds.height
        let target = try XCTUnwrap(project.dock.group(containing: .git))
        XCTAssertTrue(project.movePanels(.tab(pane.id), into: target.id, edge: .bottom))
        // The Dock model moves the same tab. Reparent only its native component
        // here; the real Dock drag, target group, and focus route are UI E2E.
        let destination = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 260))
        root.addSubview(destination)
        host.removeFromSuperview()
        host.frame = destination.bounds
        destination.addSubview(host)
        try await settle {
            host.layoutSubtreeIfNeeded()
            return file.editorView === scroll && scroll.window === window
                && scroll.bounds.height > 0 && scroll.bounds.height < heightBefore
        }
        XCTAssertEqual(project.dock.workEntries.compactMap { $0.id.tabID }, [pane.id, browserPane.id])
        XCTAssertEqual(project.dock.selection(in: try XCTUnwrap(project.dock.activeGroupID)), [.tab(pane.id), .tab(browserPane.id), .files])
        XCTAssertTrue(project.tabs.contains { $0 === browserPane })
        XCTAssertTrue(browser.webView === webView)
        XCTAssertEqual(project.selectedTabID, pane.id)
        XCTAssertTrue(scroll.documentView === editor)
        // Native surface identity is proved here; real key-window transfer
        // is checked by the dedicated XCUIApplication Dock tests.
        if window.isKeyWindow && NSApp.isActive {
            try await settle { window.firstResponder === editor }
        } else {
            XCTAssertTrue(manager.ownsActiveResponder(editor))
            XCTAssertTrue(editor.window === window)
        }
        try await settle { scroll.contentView.bounds.origin == scrollBefore }
        XCTAssertEqual(scroll.contentView.bounds.origin, scrollBefore)
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds))
        scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
        let background = try XCTUnwrap(scroll.backgroundColor.usingColorSpace(.deviceRGB))
        let scale = CGFloat(bitmap.pixelsWide) / scroll.bounds.width
        let glyphPixels = (Int(25 * scale)..<min(bitmap.pixelsHigh, Int(140 * scale)))
            .reduce(0) { count, y in
                count + (Int(80 * scale)..<min(bitmap.pixelsWide, Int(260 * scale)))
                    .filter { x in
                        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                        else { return false }
                        return max(abs(c.redComponent - background.redComponent),
                                   abs(c.greenComponent - background.greenComponent),
                                   abs(c.blueComponent - background.blueComponent)) > 0.3
                    }.count
            }
        XCTAssertGreaterThan(glyphPixels, 30,
            "Dock reparent must restore visible Source glyphs, not only the scroll origin")
        let undo = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        try await settle { file.text == original }
        XCTAssertFalse(file.isDirty)
        undo.redo()
        try await settle { file.text == "E" + original }
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), original)
    }

    func testSystemMenuDisplaySnapshotDoesNotRetainClosedWorkspaceResources() {
        let presentation = MainMenuPresentation()
        weak var releasedProject: Project?
        weak var releasedTab: PaneTab?
        do {
            let project = Project(customDirectory: "/fixture/released-menu-project", layout: .init())
            let tab = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
            project.append(tab)
            releasedProject = project
            releasedTab = tab
            presentation.beginTracking(project: project, projects: [project])
        }
        XCTAssertNil(releasedProject)
        XCTAssertNil(releasedTab)
        XCTAssertEqual(presentation.tracked?.projects.first?.title, "released-menu-project")
        XCTAssertEqual(presentation.tracked?.panels.count, 1)
        presentation.endTracking()
    }

    func testPanelMenuPresentationPinsEntriesOnlyDuringNativeTracking() async {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let project = Project(customDirectory: "/fixture/menu", layout: .init())
        let tab = PaneTab(content: .session(terminal))
        project.append(tab)
        let presentation = MainMenuPresentation()

        terminal.terminalDidChangeTitle("⠋ Meaningful Unicode")
        XCTAssertEqual(presentation.panelEntries(for: project).first?.title, "⠋ Meaningful Unicode")
        presentation.beginTracking(project: project, projects: [project])
        let initial = presentation.panelEntries(for: project)
        let invalidated = expectation(description: "Changing a live title must not update a tracked menu")
        invalidated.isInverted = true
        withObservationTracking({ _ = presentation.panelEntries(for: project).map(\.title) }) {
            invalidated.fulfill()
        }
        for title in ["⠙ Meaningful Unicode", "42% complete", "Elapsed 00:03", "Final title"] {
            terminal.terminalDidChangeTitle(title)
            XCTAssertEqual(tab.displayTitle, title)
            XCTAssertEqual(presentation.panelEntries(for: project).map(\.title), initial.map(\.title))
        }
        let another = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(another)
        XCTAssertEqual(presentation.panelEntries(for: project).map(\.id), initial.map(\.id))
        await fulfillment(of: [invalidated], timeout: 0.1)

        presentation.endTracking()
        XCTAssertEqual(presentation.panelEntries(for: project).first?.title, "Final title")
        XCTAssertEqual(presentation.panelEntries(for: project).count, 2)
        XCTAssertEqual(terminal.title, "Final title")
    }

    func testMenuSelectionTracksActiveDockContentAndFreezesOnlyWhileOpen() throws {
        let project = Project(customDirectory: "/fixture/same", layout: .init())
        let other = Project(customDirectory: "/fixture/same", layout: .init())
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let shell = PaneTab(content: .session(terminal))
        project.append(shell)
        let browser = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(browser)
        let presentation = MainMenuPresentation()
        project.selectTab(shell.id)
        XCTAssertEqual(presentation.activePanel(for: project), .tab(shell.id))
        presentation.beginTracking(project: project, projects: [other, project])
        XCTAssertEqual(presentation.activeProjectID(for: nil), project.id)
        XCTAssertEqual(presentation.activePanel(for: project), .tab(shell.id))
        project.selectTab(browser.id)
        XCTAssertEqual(presentation.activePanel(for: project), .tab(shell.id))
        let oldOrder = ProjectMenuEntry.entries(for: [project, other])
        XCTAssertEqual(presentation.projectDisplay(for: oldOrder[0]).id, project.id)
        XCTAssertEqual(presentation.projectDisplay(for: oldOrder[0]).index, 1)
        presentation.endTracking()
        XCTAssertEqual(presentation.activePanel(for: project), .tab(browser.id))
        project.dock.select(.files)
        XCTAssertEqual(presentation.activePanel(for: project), .files)
        presentation.beginTracking(project: project, projects: [other, project])
        project.dock.select(.git)
        XCTAssertEqual(presentation.activePanel(for: project), .files)
        presentation.endTracking()
        XCTAssertEqual(presentation.activePanel(for: project), .git)
        presentation.beginTracking(project: nil, projects: [])
        XCTAssertNil(presentation.activePanel(for: project))
        XCTAssertNil(presentation.activeProjectID(for: nil))
        presentation.endTracking()
    }

    func testProjectMenuPresentationPinsOrderOnlyWhileTracked() {
        let first = Project(customDirectory: "/fixture/First", layout: .init())
        let second = Project(customDirectory: "/fixture/Second", layout: .init())
        let presentation = MainMenuPresentation()
        XCTAssertEqual(presentation.projectEntries(for: [first]).map(\.title), ["First"])
        presentation.beginTracking(project: nil, projects: [first])
        XCTAssertEqual(presentation.projectEntries(for: [first, second]).map(\.title), ["First"])
        presentation.endTracking()
        XCTAssertEqual(presentation.projectEntries(for: [first, second]).map(\.title),
                       ["First", "Second"])
    }

    func testPositionIndexUsesReorderedDockGroupsAndDoesNotTruncateMenu() throws {
        let project = Project(customDirectory: "/fixture/current", layout: .init())
        let other = Project(customDirectory: "/fixture/other-window", layout: .init())
        let tabs = (0..<10).map { _ in PaneTab(content: .browser(BrowserTab(initialFocus: .none))) }
        tabs.forEach { project.append($0) }
        let otherTab = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        other.append(otherTab)

        let presentation = MainMenuPresentation()
        let original = presentation.panelEntries(for: project)
        let last = try XCTUnwrap(original.last)
        XCTAssertEqual(original.map(\.id), project.dock.workEntries.compactMap { $0.id.tabID }.map(DockItem.tab))
        XCTAssertEqual(last.index, 9)
        XCTAssertNil(ShortcutCommand.PositionFamily.tab.command(at: last.index))
        let target = try XCTUnwrap(project.dock.group(containing: last.id))
        presentation.beginTracking(project: project, projects: [project])
        XCTAssertTrue(project.dock.move(last.id, into: target.id, edge: .left))
        XCTAssertEqual(presentation.panelEntries(for: project).map(\.id), original.map(\.id))

        presentation.endTracking()
        let after = presentation.panelEntries(for: project)
        let first = try XCTUnwrap(after.first)
        XCTAssertEqual(first.id, last.id)
        XCTAssertEqual(ShortcutCommand.PositionFamily.tab.command(at: first.index)?.rawValue, "tab-position-1")
        XCTAssertEqual(after.map(\.id), project.dock.workEntries.compactMap { $0.id.tabID }.map(DockItem.tab))
        XCTAssertEqual(after.count, 10)
        XCTAssertEqual(presentation.panelEntries(for: other).map(\.id), [.tab(otherTab.id)])
        XCTAssertEqual(presentation.panelEntries(for: other).map(\.index), [0])
    }

    func testProjectPositionFollowsVisibleOrderWithoutChangingOtherWindow() {
        let first = Project(customDirectory: "/fixture/first", layout: .init())
        let second = Project(customDirectory: "/fixture/second", layout: .init())
        let other = Project(customDirectory: "/fixture/other-window", layout: .init())
        let presentation = MainMenuPresentation()

        let initial = presentation.projectEntries(for: [first, second])
        let reordered = presentation.projectEntries(for: [second, first])
        XCTAssertEqual(initial.first?.id, first.id)
        XCTAssertEqual(reordered.first?.id, second.id)
        XCTAssertEqual(reordered.last?.id, first.id)
        XCTAssertEqual(reordered.first.flatMap {
            ShortcutCommand.PositionFamily.project.command(at: $0.index)
        }?.rawValue, "project-position-1")
        XCTAssertEqual(presentation.projectEntries(for: [other]).map(\.id), [other.id])
    }

    func testPanelRefreshKeyOnlyChangesForProjectOrCommandCompletion() {
        let project = Project(customDirectory: "/fixture/repo", layout: .init())
        let other = Project(customDirectory: "/fixture/repo", layout: .init())
        let original = project.panelRefreshKey
        let otherOriginal = other.panelRefreshKey
        let terminal = project.newSession(launchCommand: "exec /bin/sh -i")
        defer { project.terminateAll(); other.terminateAll() }
        XCTAssertEqual(project.panelRefreshKey, original, "Opening a terminal does not complete a command")

        let second = project.newSession(launchCommand: "exec /bin/sh -i")
        XCTAssertEqual(project.panelRefreshKey, original)
        terminal.surface.terminalDidFinishCommand(exitCode: 0, durationNanos: 1_000_000)
        let finished = project.panelRefreshKey
        XCTAssertNotEqual(finished, original, "A background terminal must refresh its own project")
        XCTAssertEqual(other.panelRefreshKey, otherOriginal)
        XCTAssertNotEqual(finished, otherOriginal, "Same directory does not mean same project")

        project.closeContent(.session(second))
        XCTAssertEqual(project.panelRefreshKey, finished, "Closing another terminal is not a command")
        project.closeContent(.session(terminal))
        XCTAssertEqual(project.panelRefreshKey, finished, "Closing the last terminal is not a command")
        terminal.surface.terminalDidFinishCommand(exitCode: 0, durationNanos: 1_000_000)
        XCTAssertEqual(project.panelRefreshKey, finished, "Retired terminal callbacks must not refresh")
    }

    func testRepeatedTerminalFindSeedsNewNativeSelection() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -c 'stty -echo -echonl; printf \"alpha     \"; read ignored; printf beta; exec /bin/sleep 60'")
        defer { terminal.terminate() }
        let host = NSHostingView(rootView: TerminalHostView(session: terminal, isFocused: false))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: window.contentLayoutRect)
        host.frame = root.bounds
        host.autoresizingMask = [.width, .height]
        root.addSubview(host)
        window.contentView = root
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await settle { terminal.shellPid != nil }
        let surface = terminal.surface
        // A spawned login PID does not mean Ghostty has received the first prompt.
        // Search only once the real native buffer contains the fixture text.
        let deadline = ContinuousClock.now + .seconds(10)
        while await TerminalHistorySerializer.previewText(from: surface, maxLines: 8, maxColumns: 80)?
            .contains("alpha") != true {
            guard ContinuousClock.now < deadline else { return XCTFail("PTY did not render alpha") }
            try await Task.sleep(for: .milliseconds(25))
        }
        let find = terminal.find
        find.present()
        find.query = "alpha"
        try await settle { find.total == 1 }
        func caretRect() -> CGRect {
            window.convertFromScreen(surface.firstRect(forCharacterRange: .init(location: 0, length: 0),
                                                       actualRange: nil))
        }
        let before = caretRect()
        surface.paste(text: "\n")
        try await settle { caretRect().minX > before.minX + 1 }
        let caret = caretRect()
        XCTAssertEqual(caret.midY, before.midY, accuracy: 1)
        let cellWidth = (caret.minX - before.minX) / 4
        XCTAssertGreaterThan(cellWidth, 0)
        XCTAssertGreaterThan(caret.height, 0)
        // The native IME rectangle now encloses the cursor's cell.
        let rowCenter = caret.midY
        let start = CGPoint(x: before.minX - 0.4 * cellWidth, y: rowCenter)
        let end = CGPoint(x: caret.minX - 0.6 * cellWidth, y: rowCenter)
        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        XCTAssertTrue(window.makeFirstResponder(surface))
        surface.mouseDown(with: try mouse(.leftMouseDown, at: start))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, at: end))
        surface.mouseUp(with: try mouse(.leftMouseUp, at: end))
        try await settle { surface.selectionMenuPoint(at: .zero) != nil }
        XCTAssertTrue(window.firstResponder === surface)
        XCTAssertNotNil(surface.selectionMenuPoint(at: .zero))
        find.present()
        try await settle { find.query == "beta" }
        XCTAssertTrue(find.isPresented)
        XCTAssertEqual(find.query, "beta")
        try await settle { find.total == 1 }
        find.dismiss()
        XCTAssertFalse(find.isPresented)
        find.present()
        XCTAssertTrue(find.isPresented)
        XCTAssertEqual(find.query, "beta")
        try await settle { find.total == 1 }
        let input = NSTextField(string: "")
        root.addSubview(input)
        defer { input.removeFromSuperview() }
        XCTAssertTrue(window.makeFirstResponder(input))
        find.query = "alpha"
        find.present()
        XCTAssertEqual(find.query, "alpha", "Retained terminal selection must not overwrite focused find input")
        XCTAssertTrue(terminal.surface === surface)
        find.dismiss()
    }

    func testTerminalAndFindObservationPreserveNativeSurfaceIdentity() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let surface = terminal.surface
        let project = Project(customDirectory: "/fixture/fallback", layout: .init())
        project.append(PaneTab(content: .session(terminal)))

        let titleChanged = expectation(description: "Terminal title observation")
        withObservationTracking({ _ = terminal.title }) { titleChanged.fulfill() }
        terminal.terminalDidChangeTitle("Observed title")
        await fulfillment(of: [titleChanged], timeout: 2)
        XCTAssertEqual(terminal.title, "Observed title")
        XCTAssertEqual(project.name, "fallback")

        let commandChanged = expectation(description: "Real command completion observation")
        withObservationTracking({ _ = project.commandCompletionSequence }) {
            commandChanged.fulfill()
        }
        let previous = project.commandCompletionSequence
        surface.terminalDidFinishCommand(exitCode: 0, durationNanos: 1_000_000)
        await fulfillment(of: [commandChanged], timeout: 2)
        XCTAssertEqual(project.commandCompletionSequence, previous + 1)
        surface.terminalDidFinishCommand(exitCode: 0, durationNanos: 1_000_000)
        XCTAssertEqual(project.commandCompletionSequence, previous + 2)

        let findChanged = expectation(description: "Find focus request observation")
        withObservationTracking({ _ = terminal.find.focusRequest }) {
            findChanged.fulfill()
        }
        terminal.find.present()
        await fulfillment(of: [findChanged], timeout: 2)
        XCTAssertTrue(terminal.find.isPresented)
        let firstFocus = terminal.find.focusRequest
        terminal.find.present()
        XCTAssertEqual(terminal.find.focusRequest, firstFocus + 1)
        terminal.find.dismiss()
        XCTAssertFalse(terminal.find.isPresented)

        // A headless/closed Ghostty surface must deny OSC 52 rather than
        // accidentally authorizing clipboard access or leaving it unresolved.
        var decisions: [Bool] = []
        terminal.terminalDidRequestClipboardConfirmation(
            TerminalClipboardRequest(
                kind: .programRead, contents: "test clipboard",
                resolve: { decisions.append($0) }
            )
        )
        XCTAssertEqual(decisions, [false])
        XCTAssertTrue(terminal.surface === surface)
    }

    func testUnmanagedForegroundSSHRejectsLocalFinderPathsBeforeAnyRemoteHandoff() async throws {
        try await assertUnmanagedSSHRejectsLocalDrop(replacesRootShell: false)
    }

    func testUnmanagedExecSSHRejectsLocalFinderPathsEvenWhenForegroundPIDIsShellPID() async throws {
        try await assertUnmanagedSSHRejectsLocalDrop(replacesRootShell: true)
    }

    private func assertUnmanagedSSHRejectsLocalDrop(replacesRootShell: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sentinel = directory.appendingPathComponent("local-only.txt")
        try Data("local".utf8).write(to: sentinel)
        let terminal = TerminalSession(initialDirectory: directory.path, launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let tab = PaneTab(content: .session(terminal))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: PanelContentView(
            tab: tab, isFocused: false,
            onFocused: {}, onNewBrowserTab: { _ in }, onNewFileTab: { _ in }
        ))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await settle { terminal.shellPid != nil }
        XCTAssertTrue(terminal.acceptsLocalFileDrop)
        guard case .file? = terminal.terminalLinkTarget(for: sentinel.path) else {
            return XCTFail("Local path must resolve before SSH")
        }

        // An SSH client that bypasses Bailey's helper keeps location == .local.
        // ProxyCommand sleeps over local pipes only: no network, credentials,
        // user SSH config, authorized hosts, or shared ControlMaster is touched.
        terminal.surface.paste(
            text: (replacesRootShell ? "exec " : "")
                + "/usr/bin/ssh -F /dev/null -o BatchMode=yes -o ConnectTimeout=20 "
                + "-o 'ProxyCommand=/bin/sleep 30' fixture.invalid\r"
        )
        if replacesRootShell {
            try await settle {
                guard let root = terminal.shellPid,
                      let executable = processExecutablePath(pid: root)
                else { return false }
                return (executable as NSString).lastPathComponent == "ssh"
            }
        } else {
            try await settle {
                guard let foreground = terminal.surface.foregroundPid,
                      let executable = processExecutablePath(pid: foreground)
                else { return false }
                return (executable as NSString).lastPathComponent == "ssh"
            }
            XCTAssertNotEqual(terminal.surface.foregroundPid, terminal.shellPid)
        }
        XCTAssertNil(terminal.remoteConnection)
        XCTAssertFalse(terminal.acceptsLocalFileDrop,
                       "A foreground ssh is remote input regardless of whether it replaced the root shell")
        XCTAssertNil(terminal.terminalLinkTarget(for: sentinel.path))
        XCTAssertNil(terminal.terminalLinkTarget(for: sentinel.absoluteString))
    }

    func testTerminalStartsAHiddenShellWithoutDrawingAndShowsItsCurrentFrame() async throws {
        let terminal = TerminalSession(launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let surface = terminal.surface
        let host = NSHostingView(rootView: TerminalHostView(session: terminal, isFocused: false))
        let rect = NSRect(x: -1000, y: -1000, width: 520, height: 340)
        let window = TerminalOcclusionTestWindow(contentRect: rect, styleMask: [.titled],
                                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.exposesTerminal = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }

        try await settle {
            host.layoutSubtreeIfNeeded()
            return terminal.shellPid != nil && surface.bounds.width > 400
        }
        let pid = try XCTUnwrap(terminal.shellPid)
        let title = "cold-hidden-terminal-title"
        let fill = String(repeating: String(repeating: " ", count: 36) + "\\r\\n", count: 15)
        surface.paste(text: "printf '%b' '\\033[2J\\033[H\\033[48;2;24;180;35m\(fill)\\033[0m\\033]2;\(title)\\007'\r")
        try await settle { terminal.title == title }
        XCTAssertNil(surface.layer?.contents, "A surface first mounted behind an occluded window has nothing to replace")

        window.exposesTerminal = true
        try await settle {
            host.layoutSubtreeIfNeeded()
            return terminalFrameContains(surface)
        }
        let container = try XCTUnwrap(surface.superview as? TerminalContainerView)
        for _ in 0..<12 {
            container.activateSurfaceAfterLayout()
            container.layoutSubtreeIfNeeded()
        }
        let originalWidth = surface.bounds.width
        window.setContentSize(NSSize(width: 570, height: 370))
        let resizedTitle = "terminal-after-repeated-visible-layout"
        surface.paste(text: "printf '%b' '\\033[2J\\033[H\\033[48;2;190;31;40m\(fill)\\033[0m\\033]2;\(resizedTitle)\\007'\r")
        try await settle {
            host.layoutSubtreeIfNeeded()
            return terminal.title == resizedTitle && surface.bounds.width > originalWidth
                && terminalFrameContains(surface, redDominant: true)
        }
        XCTAssertEqual(terminal.shellPid, pid)
        XCTAssertTrue(terminal.surface === surface)
        XCTAssertFalse(window.isKeyWindow)
    }

    private func terminalFrameContains(_ surface: BaileyTerminalView, redDominant: Bool = false) -> Bool {
        guard let layer = surface.layer, let contents = layer.contents,
              CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID()
        else { return false }
        let pixels = contents as! IOSurface
        let width = IOSurfaceGetWidth(pixels)
        let height = IOSurfaceGetHeight(pixels)
        let scale = layer.contentsScale
        guard scale >= 1,
              abs(width - Int(layer.bounds.width * scale)) <= 1,
              abs(height - Int(layer.bounds.height * scale)) <= 1,
              width > Int(155 * scale), height > Int(125 * scale),
              IOSurfaceGetBytesPerElement(pixels) == 4,
              IOSurfaceLock(pixels, .readOnly, nil) == 0
        else { return false }
        defer { IOSurfaceUnlock(pixels, .readOnly, nil) }
        let row = IOSurfaceGetBytesPerRow(pixels)
        let bytes = IOSurfaceGetBaseAddress(pixels).assumingMemoryBound(to: UInt8.self)
        let strideLength = Int(19 * scale)
        var colored = 0
        for y in stride(from: Int(20 * scale), to: Int(125 * scale), by: strideLength) {
            for x in stride(from: Int(20 * scale), to: Int(155 * scale), by: strideLength) {
                let offset = y * row + x * 4
                let (blue, green, red) = (Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2]))
                if redDominant ? (red > 110 && red > green + 42 && red > blue + 36)
                    : (green > 110 && green > red + 42 && green > blue + 36) {
                    colored += 1
                }
            }
        }
        return colored > 20
    }

    func testOccludedWindowKeepsTerminalAndShowsLatestOutputOnReturn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminal = TerminalSession(initialDirectory: directory.path, launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let surface = terminal.surface
        let host = NSHostingView(rootView: TerminalHostView(session: terminal, isFocused: false))
        let rect = NSRect(x: -1000, y: -1000, width: 520, height: 340)
        let window = TerminalOcclusionTestWindow(contentRect: rect, styleMask: [.titled],
                                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }

        try await settle {
            host.layoutSubtreeIfNeeded()
            return terminal.shellPid != nil && surface.bounds.width > 400 && surface.layer?.contentsScale != nil
        }
        let pid = try XCTUnwrap(terminal.shellPid)
        let size = surface.bounds.size
        let scale = try XCTUnwrap(surface.layer?.contentsScale)
        XCTAssertGreaterThanOrEqual(scale, 1)
        XCTAssertFalse(window.isKeyWindow, "A non-key window can still be visible")

        func shellState(_ phase: String) async throws -> [Int] {
            let output = directory.appendingPathComponent(phase)
            surface.paste(text: "printf '%s %s\\n' \"$$\" \"$(/bin/stty size)\" > '\(output.path)'\r")
            try await settle {
                guard let value = try? String(contentsOf: output, encoding: .utf8) else { return false }
                return value.hasSuffix("\n")
            }
            return try String(contentsOf: output, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        }

        let visibleShell = try await shellState("before-occlusion")
        XCTAssertEqual(visibleShell.count, 3, "The real child reports PID, rows, and columns")
        XCTAssertEqual(visibleShell.first, Int(pid))
        XCTAssertTrue(visibleShell.dropFirst().allSatisfy { $0 > 0 })

        let fill = String(repeating: String(repeating: " ", count: 36) + "\\r\\n", count: 15)
        func paint(_ color: String, title: String) {
            surface.paste(text: "printf '%b' '\\033[2J\\033[H\\033[48;2;\(color)m\(fill)\\033[0m\\033]2;\(title)\\007'\r")
        }

        paint("190;31;40", title: "warm-before-window-hide")
        try await settle {
            terminal.title == "warm-before-window-hide" && terminalFrameContains(surface, redDominant: true)
        }
        window.exposesTerminal = false
        XCTAssertEqual(surface.bounds.size, size)
        let occludedShell = try await shellState("while-occluded")
        XCTAssertEqual(occludedShell, visibleShell, "Compaction must not reset the Shell or resize its PTY")

        // An unrelated window's visibility must not reactivate this renderer.
        let other = TerminalOcclusionTestWindow(contentRect: rect, styleMask: [.titled],
                                               backing: .buffered, defer: false)
        other.exposesTerminal = false
        other.exposesTerminal = true
        paint("24;180;35", title: "fresh-output-while-window-hidden")
        try await settle { terminal.title == "fresh-output-while-window-hidden" }
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertFalse(terminalFrameContains(surface), "Another window must not present this hidden PTY")

        window.exposesTerminal = true
        try await settle {
            host.layoutSubtreeIfNeeded()
            return surface.layer?.contentsScale == scale && terminalFrameContains(surface)
        }
        XCTAssertTrue(terminal.surface === surface)
        XCTAssertEqual(terminal.shellPid, pid)
        XCTAssertEqual(surface.bounds.size, size)
        let restoredShell = try await shellState("after-occlusion")
        XCTAssertEqual(restoredShell, visibleShell)
    }

    func testNativeTerminalImageOnlyPasteSendsControlV() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("image-paste-ready")
        let received = directory.appendingPathComponent("image-paste-byte")
        let command = "stty raw -echo; : > '\(ready.path)'; /usr/bin/od -An -tu1 -N1 > '\(received.path)'; exec /bin/sh -i"
        let terminal = TerminalSession(initialDirectory: directory.path, launchCommand: command)
        defer { terminal.terminate() }
        let window = TerminalOcclusionTestWindow(contentRect: NSRect(x: -1200, y: -1200, width: 600, height: 400),
                                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: PanelContentView(
            tab: PaneTab(content: .session(terminal)), isFocused: false, onFocused: {},
            onNewBrowserTab: { _ in }, onNewFileTab: { _ in }
        ))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await settle { FileManager.default.fileExists(atPath: ready.path) }
        let image = NSImage(size: NSSize(width: 3, height: 4), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertFalse(terminal.surface.pasteTerminalClipboard(from: board))
        board.clearContents()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setData(tiff, forType: .tiff))
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertTrue(terminal.surface.pasteTerminalClipboard(from: board))
        try await settle {
            ((try? Data(contentsOf: received).isEmpty) == false)
        }
        XCTAssertEqual(try String(contentsOf: received, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "22")
    }

    func testNativeTerminalPasteKeepsFileAndTextBytesAndConfirmsMultilineInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ready = directory.appendingPathComponent("terminal-paste-ready")
        let received = directory.appendingPathComponent("terminal-paste-bytes")
        let file = directory.appendingPathComponent("文件 Bob's notes.txt")
        try Data().write(to: file)
        let originalText = "Literal paste text"
        let quotedPath = "\(directory.path)/文件 Bob'\\''s notes.txt"
        let combined = Data(("'\(quotedPath)'" + originalText).utf8)
        let command = "stty raw -echo; : > '\(ready.path)'; /usr/bin/head -c \(combined.count) > '\(received.path)'; exec /bin/sh -i"
        let terminal = TerminalSession(initialDirectory: directory.path, launchCommand: command)
        let dialogs = WorkspaceDialogs()
        defer { dialogs.cancelAll(); terminal.terminate() }
        let window = TerminalOcclusionTestWindow(contentRect: NSRect(x: -1200, y: -1200, width: 600, height: 400),
                                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        mountWorkspaceDialogs(dialogs, in: window, content: TerminalHostView(session: terminal, isFocused: false))
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        try await settle { FileManager.default.fileExists(atPath: ready.path) }
        let image = NSImage(size: NSSize(width: 3, height: 4), flipped: false) { rect in
            NSColor.systemRed.setFill()
            rect.fill()
            return true
        }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        board.clearContents()
        board.setString("first harmless line\nsecond harmless line", forType: .string)
        XCTAssertTrue(terminal.surface.pasteTerminalClipboard(from: board))
        try await chooseWorkspaceDialog(.cancel, in: window)
        XCTAssertTrue((try? Data(contentsOf: received).isEmpty) == true)

        let finder = NSPasteboardItem()
        XCTAssertTrue(finder.setString(file.absoluteString, forType: .fileURL))
        XCTAssertTrue(finder.setString("not the path", forType: .string))
        XCTAssertTrue(finder.setData(tiff, forType: .tiff))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([finder]))
        XCTAssertTrue(terminal.surface.pasteTerminalClipboard(from: board))

        let text = NSPasteboardItem()
        XCTAssertTrue(text.setString(originalText, forType: .string))
        XCTAssertTrue(text.setString("https://example.invalid/other-representation", forType: .URL))
        XCTAssertTrue(text.setData(tiff, forType: .tiff))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([text]))
        XCTAssertTrue(terminal.surface.pasteTerminalClipboard(from: board))
        try await settle { (try? Data(contentsOf: received).count) == combined.count }
        XCTAssertEqual(try Data(contentsOf: received), combined)
    }

    func testTerminalKeepsSameShellAcrossParkingAndRemount() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let terminal = TerminalSession(initialDirectory: directory.path, launchCommand: "exec /bin/sh -i")
        defer { terminal.terminate() }
        let tab = PaneTab(content: .session(terminal))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func host() -> NSHostingView<PanelContentView> {
            let view = NSHostingView(rootView: PanelContentView(
                tab: tab, isFocused: false,
                onFocused: {}, onNewBrowserTab: { _ in }, onNewFileTab: { _ in }
            ))
            view.frame = container.bounds
            return view
        }
        var mounted: NSHostingView<PanelContentView>? = host()
        window.contentView = mounted
        window.orderFront(nil)
        mounted?.layoutSubtreeIfNeeded()
        try await settle { terminal.shellPid != nil }

        let beforeURL = directory.appendingPathComponent("pid-before")
        terminal.surface.paste(text: "printf '%s' $$ > '\(beforeURL.path)'\r")
        try await settle { FileManager.default.fileExists(atPath: beforeURL.path) }
        let before = try String(contentsOf: beforeURL, encoding: .utf8)
        let surface = terminal.surface

        let parking = NSHostingView(rootView: TerminalParkingView(sessions: [terminal]))
        parking.frame = container.bounds
        window.contentView = parking
        mounted = nil
        parking.layoutSubtreeIfNeeded()
        let parkedURL = directory.appendingPathComponent("pid-parked")
        terminal.surface.paste(text: "printf '%s' $$ > '\(parkedURL.path)'\r")
        try await settle { FileManager.default.fileExists(atPath: parkedURL.path) }
        XCTAssertEqual(try String(contentsOf: parkedURL, encoding: .utf8), before)

        mounted = host()
        window.contentView = mounted
        mounted?.layoutSubtreeIfNeeded()
        let afterURL = directory.appendingPathComponent("pid-after")
        terminal.surface.paste(text: "printf '%s' $$ > '\(afterURL.path)'\r")
        try await settle { FileManager.default.fileExists(atPath: afterURL.path) }
        XCTAssertEqual(try String(contentsOf: afterURL, encoding: .utf8), before)
        XCTAssertTrue(terminal.surface === surface)
    }
}

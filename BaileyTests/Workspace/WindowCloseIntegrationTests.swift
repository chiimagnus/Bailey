import AppKit
import SwiftUI
import XCTest
@testable import Bailey

private actor WindowSaveFixture: WorkspaceBackend {
    enum Failure: Error { case writeRejected }
    private var bytes: Data
    private var reject = true
    private var pauseNextWrite = false
    private var resumePendingWrite: CheckedContinuation<Void, Never>?
    private(set) var awaitingWrite = false
    private(set) var writes = 0

    init(_ text: String) { bytes = Data(text.utf8) }
    func permitWrites() { reject = false }
    func pauseOneWrite() { pauseNextWrite = true }
    func releaseWrite() {
        resumePendingWrite?.resume()
        resumePendingWrite = nil
        awaitingWrite = false
    }
    func currentText() -> String { String(decoding: bytes, as: UTF8.self) }

    func read(path: String, maxBytes: Int) async throws -> Data {
        guard bytes.count <= maxBytes else { throw WorkspaceError.tooLarge }
        return bytes
    }
    func write(path: String, data: Data) async throws {
        try await performWrite(data, expected: nil)
    }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        try await performWrite(data, expected: version)
    }
    private func performWrite(_ data: Data, expected: WorkspaceFileVersion?) async throws {
        writes += 1
        if pauseNextWrite {
            pauseNextWrite = false
            awaitingWrite = true
            await withCheckedContinuation { resumePendingWrite = $0 }
        }
        if reject { throw Failure.writeRejected }
        if let expected, !expected.matches(bytes) { throw WorkspaceError.changedExternally }
        bytes = data
    }
    func list(directory: String) async throws -> [WorkspaceEntry] { [] }
    func stat(path: String) async throws -> WorkspaceStat? { nil }
    func readSymlinkDestination(path: String) async throws -> String? { nil }
    func createFile(path: String) async throws { throw WorkspaceError.notFound }
    func createDirectory(path: String) async throws { throw WorkspaceError.notFound }
    func copy(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func rename(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func delete(paths: [String]) async throws { throw WorkspaceError.notFound }
    func run(argv: [String], cwd: String?, env: [String: String]?, stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        throw WorkspaceError.notFound
    }
}

@MainActor
private final class WindowCloseDelegateWitness: NSObject, NSWindowDelegate {
    var closed = false
    func windowWillClose(_ notification: Notification) { closed = true }
}

@MainActor
private final class ModalFallbackWitness {
    var presented = false
}

@MainActor
final class WindowCloseIntegrationTests: XCTestCase {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testWindowCloseSavesAWindowDocumentParkedBehindAProject() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("window-note.txt")
        try "on disk".write(to: url, atomically: true, encoding: .utf8)

        let owner = workspaceApplication.makeWindow()
        defer { owner.windowClosed() }
        XCTAssertTrue(owner.openExternalLocalItems([url]).isEmpty)
        guard case .file(let document) = try XCTUnwrap(owner.windowTabs.selectedTab).content else {
            return XCTFail("Expected a local window document")
        }
        try await document.waitForText()
        owner.addLocalFolders([directory])
        XCTAssertNotNil(owner.selectedProject)
        document.replaceFixtureText("save from the parked workspace")
        document.refreshDirtyState()
        XCTAssertTrue(owner.hasUnsavedEditorsInWindow)
        let allowed = await owner.prepareForNativeClose()
        XCTAssertTrue(allowed)
        XCTAssertFalse(owner.hasUnsavedEditorsInWindow)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "save from the parked workspace")
    }

    func testClosingACompositionRetainsTheEarlierSavedEditorAndLivePTYIfLaterDraftIsCancelled() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/atomic-composition", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id

        let accepted = WindowSaveFixture("saved on disk")
        let rejected = WindowSaveFixture("other on disk")
        await accepted.permitWrites()
        let first = FileTab(path: "/fixture/atomic-composition/one.txt", backend: accepted, workspaceIdentity: nil)
        let second = FileTab(path: "/fixture/atomic-composition/two.txt", backend: rejected, workspaceIdentity: nil)
        try await first.waitForText()
        try await second.waitForText()
        let firstTab = PaneTab(content: .file(first))
        let secondTab = PaneTab(content: .file(second))
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let session = TerminalSession(initialDirectory: temporary.path, launchCommand: "exec /bin/sh -i")
        defer { session.terminate() }
        let terminalTab = PaneTab(content: .session(session))
        for tab in [firstTab, secondTab, terminalTab] { project.append(tab) }
        guard project.dock.compose(.tab(secondTab.id), with: .tab(firstTab.id)),
              let composition = project.dock.composition(containing: .tab(firstTab.id)),
              project.dock.compose(.tab(terminalTab.id), with: composition.item)
        else { return XCTFail("Two plain editors and a terminal must form one outer tab") }

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 920, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { manager.dialogs.cancelAll(); window.contentView = nil; window.close() }
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window, content: WorkspaceDockView(manager: manager, git: manager.git))
        window.orderBack(nil)
        try await wait { window.contentView?.layoutSubtreeIfNeeded(); return session.shellPid != nil }
        let pid = try XCTUnwrap(session.shellPid)
        let nonce = UUID().uuidString
        let before = temporary.appendingPathComponent("before")
        let after = temporary.appendingPathComponent("after")
        func acceptsInput(_ marker: URL, storingNonce: Bool) async throws {
            let prefix = storingNonce ? "dock_nonce='\(nonce)'; " : ""
            session.surface.paste(text: prefix + "printf '%s:%s' $$ \"$dock_nonce\" > '\(marker.path)'\r")
            try await wait {
                (try? String(contentsOf: marker, encoding: .utf8)) == "\(pid):\(nonce)"
            }
        }
        try await acceptsInput(before, storingNonce: true)

        first.replaceFixtureText("accepted edit")
        first.refreshDirtyState()
        second.replaceFixtureText("retained unsaved edit")
        second.refreshDirtyState()
        let expected = project.tabs.map(\.id)
        manager.closePanel(composition.item, in: project)
        try await wait { window.attachedSheet != nil }
        let written = await accepted.currentText()
        XCTAssertEqual(written, "accepted edit")
        XCTAssertEqual(project.tabs.map(\.id), expected,
                       "A completed save must not remove a member while another editor can still cancel")
        XCTAssertEqual(project.dock.composition(containing: .tab(firstTab.id))?.id, composition.id)
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await wait { !project.isClosingPanels }
        XCTAssertEqual(project.tabs.map(\.id), expected)
        XCTAssertFalse(first.isDirty)
        XCTAssertTrue(second.isDirty)
        XCTAssertFalse(session.hasExited)
        XCTAssertEqual(session.shellPid, pid, "Cancellation must keep the actual running PTY")
        try await acceptsInput(after, storingNonce: false)
        let unchanged = await rejected.currentText()
        XCTAssertEqual(unchanged, "other on disk")

        await rejected.permitWrites()
        var publishedTabs: [[UUID]] = []
        project.onSnapshotChange = { publishedTabs.append(project.tabs.map(\.id)) }
        manager.closePanel(composition.item, in: project)
        try await wait { project.tabs.isEmpty && session.hasExited }
        XCTAssertNil(project.dock.composition(containing: .tab(firstTab.id)))
        let finallySaved = await rejected.currentText()
        XCTAssertEqual(finallySaved, "retained unsaved edit")
        XCTAssertEqual(publishedTabs, [project.tabs.map(\.id)],
                       "Publish the final structure only after all members agree to close")
    }

    func testDockCloseDiscardsOnlyTheCSVFailureDraftThatTheUserAccepted() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("grid.csv")
        let bytes = Data("Name,Value\nrow,original\n".utf8)
        try bytes.write(to: url)
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: directory.path, layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        project.openFile(url.path)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .file(let file) = tab.content else { return XCTFail("Expected CSV owner") }
        try await file.waitForText()
        let parsed = try await file.delimitedSnapshot()
        let snapshot = try XCTUnwrap(parsed)
        let browser = project.newBrowserTab(initialFocus: .none)
        let browserTab = try XCTUnwrap(project.selectedTab)
        XCTAssertTrue(project.dock.compose(.tab(browserTab.id), with: .tab(tab.id)))
        let stack = try XCTUnwrap(project.dock.composition(containing: .tab(tab.id)))
        let grid = DelimitedGrid()
        func retain(_ text: String) {
            XCTAssertTrue(file.beginDelimitedEditing(in: grid, using: snapshot))
            file.retainDelimitedEditing(in: grid, draft: .init(cell: .init(row: 1, column: 1), value: text,
                                                               snapshot: snapshot, selection: nil))
        }
        retain("first native draft")
        XCTAssertFalse(tab.content.hasUncommittedInput)
        XCTAssertTrue(tab.content.hasUnresolvedSave)

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 980, height: 760),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window, content: ContentView(manager: manager))
        window.orderBack(nil)
        defer { manager.dialogs.cancelAll(); window.contentView = nil; window.close() }

        manager.closePanel(stack.item, in: project)
        try await wait { window.attachedSheet != nil }
        let firstSheet = try XCTUnwrap(manager.dialogs.sheet?.id)
        let firstRevision = file.draftRevision
        file.discardDelimitedDraft()
        retain("more recent native draft")
        XCTAssertNotEqual(file.draftRevision, firstRevision)
        try await chooseWorkspaceDialog(.destructive, in: window)
        try await wait {
            window.attachedSheet != nil && manager.dialogs.sheet?.id != firstSheet
                && file.delimitedDraft?.value == "more recent native draft"
        }
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertFalse(browser.isRetired)
        try await chooseWorkspaceDialog(.destructive, in: window)
        try await wait { project.tabs.isEmpty && browser.isRetired }
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testClosingPreviewOnlyStackDoesNotRetireItsSourceOrOwnTheWindowTool() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let backend = WindowSaveFixture("unchanged bytes")
        let project = Project(customDirectory: "/fixture/paired-preview", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let file = FileTab(path: "/fixture/paired-preview/guide.md", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        project.setFilePreviewMode(.sideBySide, for: tab)
        let companion = DockItem.filePreview(tab.id)
        let filesSlot = try XCTUnwrap(manager.dockLayout.root.group(containing: .files)?.id)
        XCTAssertTrue(project.dock.compose(.files, with: companion))
        let stack = try XCTUnwrap(project.dock.composition(containing: companion))
        file.replaceFixtureText("unsaved Markdown")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)

        manager.closePanel(stack.item, in: project)
        try await wait { project.dock.group(containing: companion) == nil }
        XCTAssertTrue(project.tabs.first === tab)
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "unsaved Markdown")
        let disk = await backend.currentText()
        XCTAssertEqual(disk, "unchanged bytes")
        XCTAssertEqual(project.dock.group(containing: .files)?.id, filesSlot)
    }

    func testQueuedCloseNeverAdoptsAnEditorAddedToTheSameCompositionBeforeExecution() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/queued-close", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let old = FileTab(path: "/fixture/queued-close/old.txt", backend: WindowSaveFixture("old"), workspaceIdentity: nil)
        let new = FileTab(path: "/fixture/queued-close/new.txt", backend: WindowSaveFixture("new"), workspaceIdentity: nil)
        try await old.waitForText()
        try await new.waitForText()
        let oldTab = PaneTab(content: .file(old)), newTab = PaneTab(content: .file(new))
        project.append(oldTab)
        project.append(newTab)
        XCTAssertTrue(project.dock.compose(.files, with: .tab(oldTab.id)))
        let outer = try XCTUnwrap(project.dock.composition(containing: .tab(oldTab.id)))
        let originalTabs = project.tabs.map(\.id)
        manager.closePanel(outer.item, in: project)
        // Same turn, before the Close task can capture a different membership.
        XCTAssertTrue(project.dock.compose(.tab(newTab.id), with: outer.item))
        let drained = expectation(description: "The queued close had a chance to run")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 1)
        XCTAssertEqual(project.tabs.map(\.id), originalTabs)
        XCTAssertEqual(project.dock.composition(containing: .tab(newTab.id))?.id, outer.id)
        XCTAssertFalse(project.isClosingPanels)
    }

    func testCloseOthersStopsAWorkGroupWhenTheWindowMovesToAnotherProjectDuringSave() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/active", layout: manager.dockLayout)
        let other = Project(customDirectory: "/fixture/other", layout: manager.dockLayout)
        manager.projects = [project, other]
        manager.selectProject(id: project.id)
        let saved = WindowSaveFixture("before")
        await saved.permitWrites()
        let file = FileTab(path: "/fixture/active/test.txt", backend: saved, workspaceIdentity: nil)
        try await file.waitForText()
        let first = PaneTab(content: .file(file))
        let shell = PaneTab(content: .session(TerminalSession(launchCommand: "exec /bin/sh -i")))
        let keep = PaneTab(content: .browser(BrowserTab(initialFocus: .none, deferNativeCreation: true)))
        for tab in [first, shell, keep] { project.append(tab) }
        XCTAssertTrue(project.dock.compose(.tab(shell.id), with: .tab(first.id)))
        let group = try XCTUnwrap(project.dock.composition(containing: .tab(first.id)))
        file.replaceFixtureText("saved while still authorized")
        file.refreshDirtyState()
        await saved.pauseOneWrite()
        manager.closeOtherPanels(keeping: .tab(keep.id), in: project)
        try await wait { await saved.awaitingWrite }
        manager.selectProject(id: other.id)
        await saved.releaseWrite()
        try await wait { !project.isClosingPanels }
        XCTAssertTrue(manager.selectedProject === other)
        XCTAssertEqual(project.dock.composition(containing: .tab(first.id))?.id, group.id)
        XCTAssertTrue(project.tabs.contains { $0 === first })
        XCTAssertTrue(project.tabs.contains { $0 === shell })
        XCTAssertTrue(project.tabs.contains { $0 === keep })
        XCTAssertFalse(file.autoSaveSuspendedForClose)
    }

    func testSpaceDeletionKeepsEveryProjectWhenOneSaveFails() async throws {
        let window = workspaceApplication.makeWindow()
        defer { window.windowClosed() }
        let clean = Project(customDirectory: "/fixture/clean", layout: window.dockLayout)
        let dirty = Project(customDirectory: "/fixture/dirty", layout: window.dockLayout)
        window.projects = [clean, dirty]
        let id = try XCTUnwrap(window.addSpace(named: "Delete me"))
        window.moveProject(clean.id, toSpace: id)
        window.moveProject(dirty.id, toSpace: id)
        let backend = WindowSaveFixture("old")
        let file = FileTab(path: "/fixture/dirty/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        dirty.append(PaneTab(content: .file(file)))
        file.replaceFixtureText("new draft")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)

        let rejected = await window.removeSpace(id)
        XCTAssertFalse(rejected)
        XCTAssertEqual(window.projects(inSpace: id).map(\.id), [clean.id, dirty.id])
        XCTAssertTrue(file.isDirty)
        XCTAssertFalse(file.autoSaveSuspendedForClose)
        let original = await backend.currentText()
        XCTAssertEqual(original, "old")

        await backend.permitWrites()
        let accepted = await window.removeSpace(id)
        XCTAssertTrue(accepted)
        XCTAssertFalse(window.spaces.contains { $0.id == id })
        XCTAssertTrue(window.projects.isEmpty)
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "new draft")
    }

    func testClosingMultipleProjectRootsPreservesAllWhenOneSaveFails() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let clean = Project(customDirectory: "/fixture/clean", layout: manager.dockLayout)
        let dirty = Project(customDirectory: "/fixture/dirty", layout: manager.dockLayout)
        let other = Project(customDirectory: "/fixture/other", layout: manager.dockLayout)
        manager.projects = [clean, dirty, other]
        manager.selectProject(id: other.id)
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: "/fixture/dirty/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        dirty.append(PaneTab(content: .file(file)))
        file.replaceFixtureText("new draft")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)
        manager.closeProjects([clean, dirty])
        XCTAssertEqual(manager.projects.map(\.id), [clean.id, dirty.id, other.id])
        try await wait { !file.autoSaveSuspendedForClose }
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(manager.projects.map(\.id), [clean.id, dirty.id, other.id])
        XCTAssertTrue(manager.selectedProject === other)
        await backend.permitWrites()
        manager.closeProjects([clean, dirty])
        try await wait { manager.projects.map(\.id) == [other.id] }
        XCTAssertTrue(manager.selectedProject === other)
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "new draft")
    }

    func testClosingWindowStillProtectsDirtyEditorInInactiveSpace() async throws {
        let window = workspaceApplication.makeWindow()
        defer { window.windowClosed() }
        let project = Project(customDirectory: "/fixture", layout: window.dockLayout)
        window.projects = [project]
        window.selectProject(id: project.id)
        let other = try XCTUnwrap(window.addSpace(named: "Other"))
        window.selectSpace(other)
        XCTAssertNil(window.selectedProject)

        let backend = WindowSaveFixture("original")
        let file = FileTab(path: "/fixture/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        project.append(PaneTab(content: .file(file)))
        file.replaceFixtureText("draft from hidden Space")
        file.refreshDirtyState()
        XCTAssertTrue(window.hasUnsavedEditorsInWindow)
        let rejected = await window.saveBeforeWindowClose()
        XCTAssertFalse(rejected)
        XCTAssertTrue(file.isDirty)
        let original = await backend.currentText()
        XCTAssertEqual(original, "original")

        await backend.permitWrites()
        let accepted = await window.saveBeforeWindowClose()
        XCTAssertTrue(accepted)
        XCTAssertFalse(window.hasUnsavedEditorsInWindow)
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "draft from hidden Space")
    }

    func testMissingPresentationWindowDoesNotRunAppModalOrDiscardUnsavedEditor() async throws {
        let project = Project(customDirectory: "/fixture", layout: .init())
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: "/fixture/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        file.replaceFixtureText("unsaved draft")
        file.refreshDirtyState()

        // Dismiss an unexpected legacy application-modal panel so this regression
        // fails rather than blocking the isolated test runner.
        let witness = ModalFallbackWitness()
        let watchdog = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard NSApp.modalWindow != nil else { return }
                witness.presented = true
                NSApp.stopModal(withCode: .alertThirdButtonReturn)
            }
        }
        RunLoop.main.add(watchdog, forMode: .modalPanel)
        defer { watchdog.invalidate() }

        project.close(tab)
        try await wait { file.saveError != nil && !file.autoSaveSuspendedForClose }
        XCTAssertFalse(witness.presented, "A close without an owning window must not block other windows")
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(file.text, "unsaved draft")
        let stored = await backend.currentText()
        XCTAssertEqual(stored, "original")

        witness.presented = false
        WorkspaceNativeDialogs.showError(WindowSaveFixture.Failure.writeRejected, in: nil)
        XCTAssertFalse(witness.presented, "An error without an owning window must not open an application-modal panel")
    }

    func testFailedCleanEncodingRetryRequiresNativeSaveDiscardOrCancelChoice() async throws {
        let project = Project(customDirectory: "/fixture", layout: .init())
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: "/fixture/encoding.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        project.append(tab)

        await file.save(as: .utf8BOM)
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(file.isSaving)
        XCTAssertNotNil(file.saveError)

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 720, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        project.onPresentationWindow = { window }
        let dialogs = WorkspaceDialogs()
        mountWorkspaceDialogs(dialogs, in: window)
        defer { dialogs.cancelAll(); window.close() }

        project.close(tab)
        try await wait { window.attachedSheet != nil }
        XCTAssertTrue(project.tabs.contains { $0 === tab })
        try await chooseWorkspaceDialog(.confirm, in: window)
        try await wait { window.attachedSheet == nil && !file.autoSaveSuspendedForClose }
        XCTAssertTrue(project.tabs.contains { $0 === tab },
                      "Save cannot silently dismiss an encoding conversion that still failed")
        XCTAssertNotNil(file.saveError)

        project.close(tab)
        try await wait { window.attachedSheet != nil }
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await wait { window.attachedSheet == nil && !file.autoSaveSuspendedForClose }
        XCTAssertTrue(project.tabs.contains { $0 === tab }, "Cancel must preserve the file")

        project.close(tab)
        try await wait { window.attachedSheet != nil }
        try await chooseWorkspaceDialog(.destructive, in: window)
        try await wait { project.tabs.isEmpty }
        let stored = await backend.currentText()
        XCTAssertEqual(stored, "original", "Only Don't Save may intentionally discard conversion")
    }

    func testExplicitSaveAfterCloseVetoWritesTheOwningDraft() async throws {
        let backend = WindowSaveFixture("original")
        let project = Project(customDirectory: "/fixture", layout: .init())
        let file = FileTab(path: "/fixture/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        file.replaceFixtureText("retry saves the draft")
        file.refreshDirtyState()

        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 720, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let dialogs = WorkspaceDialogs()
        mountWorkspaceDialogs(dialogs, in: window)
        project.onPresentationWindow = { window }
        window.orderFront(nil)
        defer { dialogs.cancelAll(); window.close() }

        project.close(tab)
        try await wait { window.attachedSheet != nil }
        await backend.permitWrites()
        try await chooseWorkspaceDialog(.confirm, in: window)
        try await wait { project.tabs.isEmpty }
        let stored = await backend.currentText()
        XCTAssertEqual(stored, "retry saves the draft")
    }

    func testReopenMenuWaitsForLatestTabWithoutOfferingAnOlderProject() async throws {
        let owner = workspaceApplication.makeWindow()
        defer { owner.windowClosed() }
        let older = Project(customDirectory: "/fixture/older", layout: owner.dockLayout)
        let active = Project(customDirectory: "/fixture/active", layout: owner.dockLayout)
        owner.projects = [older, active]
        owner.selectProject(id: active.id)
        owner.close(older)

        let latest = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        active.append(latest)
        active.closePanels([.tab(latest.id)])

        let backend = WindowSaveFixture("original")
        await backend.permitWrites()
        let draft = FileTab(path: "/fixture/draft.txt", backend: backend, workspaceIdentity: nil)
        try await draft.waitForText()
        let tab = PaneTab(content: .file(draft))
        active.append(tab)
        draft.replaceFixtureText("save before closing")
        draft.refreshDirtyState()
        await backend.pauseOneWrite()
        active.closePanels([.tab(tab.id)])
        try await wait { await backend.awaitingWrite }
        let duringSaveTitle = owner.reopenMenuTitle
        let duringSaveEnabled = owner.canReopenLastClosed
        let duringSaveAction = owner.reopenLastClosed()
        await backend.releaseWrite()
        try await wait { !active.isClosingPanels }
        XCTAssertEqual(duringSaveTitle, String(localized: "Reopen Closed Tab", table: "Interface"))
        XCTAssertFalse(duringSaveEnabled)
        XCTAssertFalse(duringSaveAction)
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "save before closing")
        XCTAssertTrue(owner.reopenLastClosed())
        XCTAssertTrue(owner.reopenLastClosed())
        XCTAssertEqual(owner.reopenMenuTitle, String(localized: "Reopen Closed Project", table: "Interface"))
        XCTAssertTrue(owner.reopenLastClosed())
        XCTAssertTrue(owner.projects.contains { $0.customDirectory == older.customDirectory })
        XCTAssertFalse(owner.canReopenLastClosed)
    }

    func testRestoringSpaceKeepsInterleavedProjectsInOrderAfterReorderDuringSave() async throws {
        let owner = workspaceApplication.makeWindow()
        defer { owner.windowClosed() }
        let a = Project(customDirectory: "/fixture/A", layout: owner.dockLayout)
        let b = Project(customDirectory: "/fixture/B", layout: owner.dockLayout)
        let c = Project(customDirectory: "/fixture/C", layout: owner.dockLayout)
        let d = Project(customDirectory: "/fixture/D", layout: owner.dockLayout)
        owner.projects = [a, c, b, d]
        let space = try XCTUnwrap(owner.addSpace(named: "Work"))
        owner.moveProject(a.id, toSpace: space)
        owner.moveProject(b.id, toSpace: space)
        owner.selectSpace(space)
        let backend = WindowSaveFixture("original")
        await backend.permitWrites()
        let draft = FileTab(path: "/fixture/A/file.txt", backend: backend, workspaceIdentity: nil)
        try await draft.waitForText()
        a.append(PaneTab(content: .file(draft)))
        draft.replaceFixtureText("edited")
        draft.refreshDirtyState()
        await backend.pauseOneWrite()
        let deletion = Task { await owner.removeSpace(space) }
        try await wait { await backend.awaitingWrite }
        owner.moveProject(a.id, to: b.id)
        let expected = owner.projects.map(\.customDirectory)
        await backend.releaseWrite()
        let removed = await deletion.value
        XCTAssertTrue(removed)
        XCTAssertEqual(expected, [b, c, a, d].map(\.customDirectory))
        XCTAssertEqual(owner.projects.map(\.id), [c.id, d.id])
        XCTAssertTrue(owner.reopenLastClosed())
        XCTAssertEqual(owner.projects.map(\.customDirectory), expected)
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "edited")
    }

    func testNewDraftDuringBatchSaveProtectsEarlierCleanBrowserAndTool() async throws {
        let project = Project(customDirectory: "/fixture/new draft", layout: .init())
        let firstBackend = WindowSaveFixture("first original")
        await firstBackend.permitWrites()
        let first = FileTab(path: "/fixture/first.txt", backend: firstBackend, workspaceIdentity: nil)
        try await first.waitForText()
        let firstTab = PaneTab(content: .file(first))
        let browser = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        let lateBackend = WindowSaveFixture("late original")
        let late = FileTab(path: "/fixture/late.txt", backend: lateBackend, workspaceIdentity: nil)
        try await late.waitForText()
        let lateTab = PaneTab(content: .file(late))
        for tab in [firstTab, browser, lateTab] { project.append(tab) }
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 720, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        project.onPresentationWindow = { window }
        let dialogs = WorkspaceDialogs()
        mountWorkspaceDialogs(dialogs, in: window)
        defer { dialogs.cancelAll(); window.close() }
        first.replaceFixtureText("saved first draft")
        first.refreshDirtyState()
        await firstBackend.pauseOneWrite()
        project.closePanels([.tab(firstTab.id), .tab(browser.id), .tab(lateTab.id), .files])
        try await wait { await firstBackend.awaitingWrite }
        late.replaceFixtureText("late unsaved 中文")
        late.refreshDirtyState()
        await firstBackend.releaseWrite()
        try await wait { window.attachedSheet != nil }
        XCTAssertFalse(project.tabs.contains { $0 === firstTab }, "An already accepted save is not rolled back")
        XCTAssertTrue(project.tabs.contains { $0 === browser }, "Clean resources must wait for all newly dirty drafts")
        XCTAssertNotNil(project.dock.group(containing: .files))
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await wait { !project.isClosingPanels }
        XCTAssertEqual(project.tabs.map(\.id), [browser.id, lateTab.id])
        XCTAssertTrue(late.isDirty)
        XCTAssertEqual(late.text, "late unsaved 中文")
        let saved = await firstBackend.currentText()
        let retained = await lateBackend.currentText()
        XCTAssertEqual(saved, "saved first draft")
        XCTAssertEqual(retained, "late original")
    }

    func testMixedSelectionWaitsForDirtySaveBeforeClosingToolAndBrowser() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: "/fixture/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let draft = PaneTab(content: .file(file))
        project.append(draft)
        let browser = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(browser)
        let group = try XCTUnwrap(project.dock.group(containing: .tab(draft.id)))
        XCTAssertTrue(project.dock.move(.files, into: group.id))
        project.selectTab(draft.id)
        project.dock.select(.files, extending: .toggle)
        project.selectTab(browser.id, extending: .toggle)
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 720, height: 520),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window)
        window.orderFront(nil)
        defer { window.close() }
        file.replaceFixtureText("unsaved 中文 😀")
        file.refreshDirtyState()
        manager.closePanel(.files, in: project)
        manager.closePanel(.tab(browser.id), in: project)
        try await wait { window.attachedSheet != nil }
        XCTAssertNotNil(project.dock.group(containing: .files))
        XCTAssertEqual(project.tabs.map(\.id), [draft.id, browser.id])
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await wait { !project.isClosingPanels }
        XCTAssertTrue(file.isDirty)
        let original = await backend.currentText()
        XCTAssertEqual(original, "original")
        await backend.permitWrites()
        await backend.pauseOneWrite()
        manager.closePanel(.files, in: project)
        try await wait { await backend.awaitingWrite }
        XCTAssertNotNil(project.dock.group(containing: .files))
        XCTAssertEqual(project.tabs.count, 2)
        await backend.releaseWrite()
        try await wait { project.tabs.isEmpty && !project.isClosingPanels }
        XCTAssertNil(project.dock.group(containing: .files))
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "unsaved 中文 😀")
    }

    func testDelayedTabCloseDoesNotRemoveAWindowToolAfterProjectSwitch() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/close source", layout: manager.dockLayout)
        let other = Project(customDirectory: "/fixture/close destination", layout: manager.dockLayout)
        manager.projects = [project, other]
        manager.selectProject(id: project.id)
        let backend = WindowSaveFixture("original")
        await backend.permitWrites()
        let file = FileTab(path: "/fixture/close source/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let draft = PaneTab(content: .file(file))
        project.append(draft)
        let group = try XCTUnwrap(project.dock.group(containing: .tab(draft.id)))
        XCTAssertTrue(project.dock.move(.files, into: group.id))
        project.selectTab(draft.id)
        project.dock.select(.files, extending: .toggle)
        file.replaceFixtureText("save in the original project")
        file.refreshDirtyState()
        await backend.pauseOneWrite()
        manager.closePanel(.files, in: project)
        try await wait { await backend.awaitingWrite }

        manager.selectProject(id: other.id)
        await backend.releaseWrite()
        try await wait { !project.isClosingPanels }

        let saved = await backend.currentText()
        XCTAssertEqual(saved, "save in the original project")
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(other.dock.group(containing: .files)?.id, group.id)
        XCTAssertTrue(other.tabs.isEmpty)
    }

    // Mount only native window attachment/close coordination.
    private func chromeSurface(for manager: WorkspaceWindowModel) -> some View {
        Color.clear.background(WindowChromeAccessor(
            onAttach: { manager.attach(to: $0) },
            needsPreparation: { manager.needsPreparationBeforeNativeClose },
            hasUnsavedEdits: { manager.hasUnsavedEditorsInWindow },
            saveBeforeClose: { await manager.prepareForNativeClose() }
        ))
    }

    private func wait(
        _ check: () async -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !(await check()) {
            guard Date() < deadline else {
                XCTFail("Window close operation did not settle", file: file, line: line)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func testNativeChromeAttachesAfterPreviouslyDetachedViewMount() async throws {
        let oldSnapshots = SessionStore.load()
        let oldHistories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(oldSnapshots)
            TerminalHistoryStore.save(oldHistories)
        }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        XCTAssertTrue(manager.projects.isEmpty)
        let host = NSHostingView(rootView: chromeSurface(for: manager))
        host.frame = NSRect(x: 0, y: 0, width: 620, height: 410)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(manager.attachedWindow)

        let window = NSWindow(
            contentRect: NSRect(x: 20, y: 20, width: 620, height: 410),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return manager.attachedWindow === window
        }
        XCTAssertTrue(window.delegate is WindowChromeAccessor.Coordinator)
        manager.chooseFolders()
        try await wait { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .cancel)
        try await wait { window.attachedSheet == nil }
        XCTAssertTrue(manager.projects.isEmpty)
    }

    func testNativeChromeAttachesToTwoDistinctWindowsAndPickers() async throws {
        let snapshots = SessionStore.load()
        let histories = TerminalHistoryStore.load()
        defer {
            SessionStore.save(snapshots)
            TerminalHistoryStore.save(histories)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = self.workspaceApplication.makeWindow()
        let second = self.workspaceApplication.makeWindow()
        defer {
            first.windowClosed()
            second.windowClosed()
        }
        first.addLocalFolders([root])
        XCTAssertTrue(second.projects.isEmpty)

        let firstWindow = NSWindow(
            contentRect: NSRect(x: 10, y: 10, width: 570, height: 400),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        let secondWindow = NSWindow(
            contentRect: NSRect(x: 600, y: 10, width: 570, height: 400),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        firstWindow.isReleasedWhenClosed = false
        secondWindow.isReleasedWhenClosed = false
        defer { firstWindow.close(); secondWindow.close() }
        let firstView = NSHostingView(rootView: chromeSurface(for: first))
        let secondView = NSHostingView(rootView: chromeSurface(for: second))
        firstWindow.contentView = firstView
        secondView.frame = NSRect(x: 0, y: 0, width: 570, height: 400)
        secondView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(second.attachedWindow)
        secondWindow.contentView = secondView
        firstWindow.orderFront(nil)
        secondWindow.makeKeyAndOrderFront(nil)
        try await wait {
            firstView.layoutSubtreeIfNeeded()
            secondView.layoutSubtreeIfNeeded()
            return first.attachedWindow === firstWindow && second.attachedWindow === secondWindow
        }
        XCTAssertTrue(firstWindow.delegate is WindowChromeAccessor.Coordinator)
        XCTAssertTrue(secondWindow.delegate is WindowChromeAccessor.Coordinator)
        second.chooseFolders()
        try await wait { secondWindow.attachedSheet != nil }
        XCTAssertNil(firstWindow.attachedSheet)
        secondWindow.endSheet(try XCTUnwrap(secondWindow.attachedSheet), returnCode: .cancel)
        try await wait { secondWindow.attachedSheet == nil }
        XCTAssertTrue(second.projects.isEmpty)
        XCTAssertEqual(first.projects.count, 1)
        first.chooseFolders()
        try await wait { firstWindow.attachedSheet != nil }
        XCTAssertNil(secondWindow.attachedSheet)
        firstWindow.endSheet(try XCTUnwrap(firstWindow.attachedSheet), returnCode: .cancel)
        try await wait { firstWindow.attachedSheet == nil }
    }

    func testBackgroundProjectDirtyCloseSheetStaysInItsOwningWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let firstFolder = root.appendingPathComponent("first")
        let secondFolder = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: firstFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = self.workspaceApplication.makeWindow()
        let second = self.workspaceApplication.makeWindow()
        defer { first.windowClosed(); second.windowClosed() }
        first.addLocalFolders([firstFolder])
        second.addLocalFolders([secondFolder])
        let project = try XCTUnwrap(first.selectedProject)
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: firstFolder.appendingPathComponent("draft.txt").path,
                           backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let tab = PaneTab(content: .file(file))
        project.append(tab)

        let frame = NSRect(x: -900, y: -900, width: 850, height: 560)
        let firstWindow = NSWindow(contentRect: frame, styleMask: [.titled, .closable],
                                   backing: .buffered, defer: false)
        let secondWindow = NSWindow(contentRect: frame, styleMask: [.titled, .closable],
                                    backing: .buffered, defer: false)
        firstWindow.isReleasedWhenClosed = false
        secondWindow.isReleasedWhenClosed = false
        defer {
            firstWindow.close()
            secondWindow.close()
        }
        mountWorkspaceDialogs(first.dialogs, in: firstWindow)
        mountWorkspaceDialogs(second.dialogs, in: secondWindow)
        first.attach(to: firstWindow)
        second.attach(to: secondWindow)
        firstWindow.orderFront(nil)
        secondWindow.orderFront(nil)
        secondWindow.makeMain()

        file.replaceFixtureText("unsaved 中文 😀")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)
        project.close(tab)
        project.close(tab)
        try await wait { firstWindow.attachedSheet != nil }
        XCTAssertNil(secondWindow.attachedSheet,
                     "Another window must never own this project's close alert")
        try await chooseWorkspaceDialog(.cancel, in: firstWindow)
        try await wait { !file.autoSaveSuspendedForClose }
        let firstAttempts = await backend.writes
        XCTAssertEqual(firstAttempts, 1, "Repeated closing must share a single save and sheet")
        XCTAssertTrue(file.isDirty)

        project.close(tab)
        try await wait { firstWindow.attachedSheet != nil }
        try await chooseWorkspaceDialog(.cancel, in: firstWindow)
        try await wait { !file.autoSaveSuspendedForClose }
        let retryAttempts = await backend.writes
        XCTAssertEqual(retryAttempts, 2, "Cancel must allow a later explicit retry")
        XCTAssertTrue(file.isDirty)
        let stored = await backend.currentText()
        XCTAssertEqual(stored, "original")
        XCTAssertEqual(project.tabs.map(\.id), [tab.id])

        let secondBackend = WindowSaveFixture("second original")
        let secondFile = FileTab(
            path: firstFolder.appendingPathComponent("second.txt").path,
            backend: secondBackend, workspaceIdentity: nil
        )
        try await secondFile.waitForText()
        secondFile.replaceFixtureText("second unsaved")
        secondFile.refreshDirtyState()
        file.autoSaveSuspendedForClose = true
        project.append(PaneTab(content: .file(secondFile)))
        file.autoSaveSuspendedForClose = false
        let retainedBrowser = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        secondFile.autoSaveSuspendedForClose = true
        project.append(retainedBrowser)
        secondFile.autoSaveSuspendedForClose = false
        let targets = project.tabs.map { DockItem.tab($0.id) }
        project.closePanels(targets)
        project.closePanels(targets)
        try await wait { firstWindow.attachedSheet != nil }
        XCTAssertNil(secondWindow.attachedSheet)
        try await chooseWorkspaceDialog(.cancel, in: firstWindow)
        try await wait { !file.autoSaveSuspendedForClose && !secondFile.autoSaveSuspendedForClose }
        XCTAssertEqual(project.tabs.count, 3, "Cancel must retain unclosed clean and dirty tabs")
        XCTAssertTrue(project.tabs.contains { $0 === retainedBrowser },
                      "A repeated batch close must not discard a clean tab before the first batch resolves")
        XCTAssertTrue(file.isDirty)
        XCTAssertTrue(secondFile.isDirty)
        let firstBatchWrites = await backend.writes
        let secondBatchWrites = await secondBackend.writes
        XCTAssertEqual(firstBatchWrites, 3)
        XCTAssertEqual(secondBatchWrites, 0, "Cancel must stop later batch saves")
        let secondStored = await secondBackend.currentText()
        XCTAssertEqual(secondStored, "second original")

        await backend.permitWrites()
        await secondBackend.permitWrites()
        project.closePanels(targets)
        try await wait { project.tabs.isEmpty }
        let savedFirst = await backend.currentText()
        let savedSecond = await secondBackend.currentText()
        XCTAssertEqual(savedFirst, "unsaved 中文 😀")
        XCTAssertEqual(savedSecond, "second unsaved")
        XCTAssertNil(firstWindow.attachedSheet)
        XCTAssertNil(secondWindow.attachedSheet)
    }

    func testRepeatedBatchCloseKeepsCleanTabsUntilDirtyConfirmationResolves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let backend = WindowSaveFixture("original")
        let dirtyFile = FileTab(path: root.appendingPathComponent("draft.txt").path,
                                backend: backend, workspaceIdentity: nil)
        try await dirtyFile.waitForText()
        let draft = PaneTab(content: .file(dirtyFile))
        project.append(draft)
        let cleanTab = PaneTab(content: .browser(BrowserTab(initialFocus: .none)))
        project.append(cleanTab)

        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 720, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
        }
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window)
        window.orderFront(nil)
        dirtyFile.replaceFixtureText("edited while awaiting confirmation")
        dirtyFile.refreshDirtyState()
        XCTAssertTrue(dirtyFile.isDirty)

        let targets: [DockItem] = [.tab(draft.id), .tab(cleanTab.id)]
        project.closePanels(targets)
        project.closePanels(targets)
        XCTAssertEqual(project.tabs.count, 2,
                       "Repeating the batch close must not remove clean tabs while Cancel remains possible")
        try await wait { window.attachedSheet != nil }
        XCTAssertEqual(project.tabs.count, 2)
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await wait { !dirtyFile.autoSaveSuspendedForClose }
        XCTAssertEqual(project.tabs.map(\.id), [draft.id, cleanTab.id])
        XCTAssertTrue(dirtyFile.isDirty)
    }

    func testCloseOtherPanelsPreservesDirtyTabsWhenSaveIsCancelled() async throws {
        let manager = workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/close others", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: "/fixture/close others/draft.txt", backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        let draft = PaneTab(content: .file(file))
        project.append(draft)
        project.newBrowserTab(initialFocus: .none)
        project.newBrowserTab(initialFocus: .none)
        let tabs = project.tabs
        let keep = try XCTUnwrap(tabs.last)
        project.selectTab(keep.id)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 720, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
        }
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window)
        window.orderFront(nil)
        file.replaceFixtureText("edited")
        file.refreshDirtyState()
        XCTAssertTrue(file.isDirty)

        XCTAssertTrue(manager.canCloseOtherPanels)
        manager.closeOtherPanels()
        XCTAssertFalse(manager.canCloseOtherPanels)
        manager.closeOtherPanels()
        try await wait { window.attachedSheet != nil }
        XCTAssertEqual(project.tabs.map(\.id), tabs.map(\.id))
        try await chooseWorkspaceDialog(.cancel, in: window)
        try await wait { !file.autoSaveSuspendedForClose && manager.canCloseOtherPanels }
        XCTAssertEqual(project.tabs.map(\.id), tabs.map(\.id))
        XCTAssertTrue(file.isDirty)

        await backend.permitWrites()
        manager.closeOtherPanels()
        try await wait { project.tabs.count == 1 }
        XCTAssertTrue(project.tabs.first === keep)
        XCTAssertFalse(manager.canCloseOtherPanels)
        let saved = await backend.currentText()
        XCTAssertEqual(saved, "edited")
    }

    func testProjectCloseCannotBypassAnActiveTabClose() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let backend = WindowSaveFixture("original")
        let file = FileTab(path: root.appendingPathComponent("clean.txt").path,
                           backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        project.append(PaneTab(content: .file(file)))
        XCTAssertFalse(file.isDirty)

        file.autoSaveSuspendedForClose = true
        manager.close(project)
        XCTAssertTrue(manager.projects.contains { $0 === project },
                      "Project close must not destroy a tab while its close is still finalizing")
        file.autoSaveSuspendedForClose = false
        manager.close(project)
        XCTAssertFalse(manager.projects.contains { $0 === project })
    }

    func testNativeChromeCloseVetoesFailedWriteAndRetriesAfterRemount() async throws {
        let oldWindows = SessionStore.load()
        let oldHistories = TerminalHistoryStore.load()
        defer { SessionStore.save(oldWindows); TerminalHistoryStore.save(oldHistories) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        let backend = WindowSaveFixture("original")
        let tab = FileTab(path: root.appendingPathComponent("case.txt").path,
                          backend: backend, workspaceIdentity: nil)
        try await tab.waitForText()
        project.append(PaneTab(content: .file(tab)))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 660),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let witness = WindowCloseDelegateWitness()
        window.delegate = witness
        defer { window.close() }
        var host = Optional(NSHostingView(rootView: chromeSurface(for: manager)))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        try await wait {
            host?.layoutSubtreeIfNeeded()
            return manager.attachedWindow === window
        }
        tab.replaceFixtureText("edited, do not discard")
        tab.refreshDirtyState()
        XCTAssertTrue(tab.isDirty)

        window.performClose(nil)
        try await wait { tab.saveError != nil || !window.isVisible }
        XCTAssertTrue(window.isVisible, "Failed write must veto native window close")
        XCTAssertFalse(witness.closed)
        XCTAssertTrue(tab.isDirty)
        let afterFailure = await backend.currentText()
        XCTAssertEqual(afterFailure, "original")
        XCTAssertTrue(manager.projects.contains { $0 === project })

        // Replacing the SwiftUI host must install a live coordinator without
        // losing the original window delegate. SwiftUI owns when the retired
        // host is released; deallocation is not a prerequisite for close.
        let replacement = NSHostingView(rootView: chromeSurface(for: manager))
        window.contentView = replacement
        host = nil
        try await wait {
            replacement.layoutSubtreeIfNeeded()
            return window.contentView === replacement
                && window.delegate is WindowChromeAccessor.Coordinator
                && manager.attachedWindow === window
        }

        await backend.permitWrites()
        await backend.pauseOneWrite()
        window.performClose(nil)
        try await wait { await backend.awaitingWrite }
        XCTAssertTrue(window.isVisible, "Native close must await a pending write")
        window.performClose(nil)
        try await Task.sleep(for: .milliseconds(30))
        let writeCount = await backend.writes
        XCTAssertEqual(writeCount, 2, "Repeated close must not start duplicate writes")
        await backend.releaseWrite()
        try await wait { !window.isVisible }
        XCTAssertFalse(tab.isDirty)
        let afterSuccess = await backend.currentText()
        XCTAssertEqual(afterSuccess, "edited, do not discard")
        XCTAssertTrue(witness.closed, "Original NSWindowDelegate must still receive windowWillClose")
    }
}

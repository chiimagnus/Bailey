import AppKit
import Foundation
import Observation
import os
import SwiftUI
import SwiftTreeSitter
import XCTest
@testable import Bailey

private actor DiffWorkspaceFixture: WorkspaceBackend {
    private var contents: Data
    private var pendingWrite: (Data, WorkspaceFileVersion?, CheckedContinuation<Void, Error>)?
    private var pendingRead: CheckedContinuation<Data, Error>?
    private var pauseRead = false
    private(set) var writing = false
    private(set) var reading = false
    private(set) var writes = 0
    private var mutateIndexDuringBatch = false
    private var indexMoved = false
    private var shortGitBlob = false
    private var holdOneGitTree = false
    private var activeHeldGit = 0
    private var cancelledHeldGit = 0
    private var batchOIDs: [String] = []
    private var batchOverride: Data?

    init(contents: Data = Data("baseline😀\r\n".utf8)) {
        self.contents = contents
    }

    func simulateBatchResponse(_ bytes: Data) {
        mutateIndexDuringBatch = true
        batchOverride = bytes
    }

    func holdNextGitTree() { holdOneGitTree = true }
    func heldGitStats() -> (active: Int, cancelled: Int) {
        (activeHeldGit, cancelledHeldGit)
    }
    func selectedBatchOIDs() -> [String] { batchOIDs }
    func simulateIndexChangeDuringBatch() { mutateIndexDuringBatch = true }
    func simulateIncompleteGitBlob() {
        mutateIndexDuringBatch = true
        shortGitBlob = true
    }

    func finishWrite(failing: Bool = false, publishedBeforeFailure: Bool = false) {
        guard let (data, expected, continuation) = pendingWrite else { return }
        pendingWrite = nil
        writing = false
        if let expected, !expected.matches(contents) {
            continuation.resume(throwing: WorkspaceError.changedExternally)
        } else if failing {
            if publishedBeforeFailure { contents = data }
            continuation.resume(throwing: WorkspaceError.timedOut)
        } else {
            contents = data
            continuation.resume()
        }
    }
    func stored() -> Data { contents }
    func replaceExternally(with data: Data) { contents = data }
    func pauseOneRead() { pauseRead = true }
    func finishRead(with data: Data) {
        let continuation = pendingRead
        pendingRead = nil
        reading = false
        continuation?.resume(returning: data)
    }
    func write(path: String, data: Data) async throws {
        try await stageWrite(data, expected: nil)
    }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        try await stageWrite(data, expected: version)
    }
    private func stageWrite(_ data: Data, expected: WorkspaceFileVersion?) async throws {
        writes += 1
        try await withCheckedThrowingContinuation { continuation in
            writing = true
            pendingWrite = (data, expected, continuation)
        }
    }
    func run(argv: [String], cwd: String?, env: [String: String]?, stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        if holdOneGitTree, argv.contains("ls-tree") {
            holdOneGitTree = false
            activeHeldGit += 1
            defer { activeHeldGit -= 1 }
            do { try await Task.sleep(for: .seconds(8)) }
            catch is CancellationError {
                cancelledHeldGit += 1
                throw CancellationError()
            }
        }
        guard mutateIndexDuringBatch else {
            return .init(status: 0, stdout: Data(), stderr: Data())
        }
        let headID = String(repeating: "a", count: 40)
        let indexID = String(repeating: "b", count: 40)
        let newID = String(repeating: "c", count: 40)
        let head = Data("head\n".utf8)
        let index = Data("indexA\n".utf8)
        let moved = Data("indexB\n".utf8)
        func result(_ data: Data) -> WorkspaceRunResult {
            .init(status: 0, stdout: data, stderr: Data())
        }
        if argv.contains("ls-tree") {
            return result(Data("100644 blob \(headID)\tstable.txt\0".utf8))
        }
        if argv.contains("ls-files") {
            let id = indexMoved ? newID : indexID
            return result(Data("100644 \(id) 0\tstable.txt\0".utf8))
        }
        if argv.contains("cat-file"), argv.contains("--batch"), let stdin {
            let id = String(decoding: stdin, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            batchOIDs.append(id)
            if id == indexID, let batchOverride { return result(batchOverride) }
            let bytes = id == headID ? head : id == indexID ? index
                : id == newID ? moved : Data()
            if id == indexID { indexMoved = true }
            let body = shortGitBlob && id == indexID ? Data(bytes.dropLast()) : bytes
            return result(Data("\(id) blob \(bytes.count)\n".utf8) + body + Data([10]))
        }
        return .init(status: 128, stdout: Data(), stderr: Data("unexpected Git command".utf8))
    }
    func stat(path: String) async throws -> WorkspaceStat? {
        .init(isRegular: true, isDirectory: false, isSymlink: false, size: contents.count, mtime: .distantPast)
    }
    func read(path: String, maxBytes: Int) async throws -> Data {
        if pauseRead {
            pauseRead = false
            reading = true
            return try await withCheckedThrowingContinuation { pendingRead = $0 }
        }
        return contents
    }
    func readSymlinkDestination(path: String) async throws -> String? { nil }
    func list(directory: String) async throws -> [WorkspaceEntry] { [] }
    func createFile(path: String) async throws { throw WorkspaceError.notFound }
    func createDirectory(path: String) async throws { throw WorkspaceError.notFound }
    func copy(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func rename(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func delete(paths: [String]) async throws { throw WorkspaceError.notFound }
}

/// Deterministically interleaves real HEAD and index metadata across a real
/// reset. Both repository states are clean; only a mixed snapshot has a diff.
private actor StagedTransitionBackend: WorkspaceBackend {
    private let root: String
    private let nextCommit: String
    private var switched = false
    private var waitingIndex: [CheckedContinuation<Void, Never>] = []

    init(root: String, nextCommit: String) {
        self.root = root
        self.nextCommit = nextCommit
    }

    func didSwitch() -> Bool { switched }

    func run(argv: [String], cwd: String?, env: [String: String]?,
             stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        if argv.contains("ls-files"), argv.contains("--stage"), !switched {
            await withCheckedContinuation { waitingIndex.append($0) }
        }
        if argv.contains("ls-tree"), argv.contains("HEAD"), !switched {
            let old = try await execute(argv: argv, cwd: cwd, env: env,
                                        stdin: stdin, timeout: timeout)
            let reset = try await LocalWorkspaceBackend.shared.run(
                argv: ["/usr/bin/git", "reset", "--hard", nextCommit],
                cwd: root, env: nil, stdin: nil, timeout: 15
            )
            switched = true
            for continuation in waitingIndex { continuation.resume() }
            waitingIndex.removeAll()
            guard reset.status == 0 else { throw WorkspaceError.notFound }
            return old
        }
        return try await execute(argv: argv, cwd: cwd, env: env,
                                 stdin: stdin, timeout: timeout)
    }

    private func execute(argv: [String], cwd: String?, env: [String: String]?,
                         stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        let executable = argv.first == "git" ? ["/usr/bin/git"] + argv.dropFirst() : argv
        return try await LocalWorkspaceBackend.shared.run(
            argv: executable, cwd: cwd, env: env, stdin: stdin, timeout: timeout
        )
    }

    func list(directory: String) async throws -> [WorkspaceEntry] {
        try await LocalWorkspaceBackend.shared.list(directory: directory)
    }
    func stat(path: String) async throws -> WorkspaceStat? {
        try await LocalWorkspaceBackend.shared.stat(path: path)
    }
    func readSymlinkDestination(path: String) async throws -> String? {
        try await LocalWorkspaceBackend.shared.readSymlinkDestination(path: path)
    }
    func read(path: String, maxBytes: Int) async throws -> Data {
        try await LocalWorkspaceBackend.shared.read(path: path, maxBytes: maxBytes)
    }
    func write(path: String, data: Data) async throws {
        try await LocalWorkspaceBackend.shared.write(path: path, data: data)
    }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        try await LocalWorkspaceBackend.shared.write(path: path, data: data, ifUnchanged: version)
    }
    func createFile(path: String) async throws {
        try await LocalWorkspaceBackend.shared.createFile(path: path)
    }
    func createDirectory(path: String) async throws {
        try await LocalWorkspaceBackend.shared.createDirectory(path: path)
    }
    func copy(from: String, to: String) async throws {
        try await LocalWorkspaceBackend.shared.copy(from: from, to: to)
    }
    func rename(from: String, to: String) async throws {
        try await LocalWorkspaceBackend.shared.rename(from: from, to: to)
    }
    func delete(paths: [String]) async throws {
        try await LocalWorkspaceBackend.shared.delete(paths: paths)
    }
}

/// Use real Git and files with the platform metadata a test needs to control.
private struct LocalDiffGitBackend: WorkspaceBackend {
    var windowsCodePage = false
    var codePageLookup: @Sendable () -> Void = {}
    var statAvailable: @Sendable (String) -> Bool = { _ in true }

    func list(directory: String) async throws -> [WorkspaceEntry] {
        try await LocalWorkspaceBackend.shared.list(directory: directory)
    }
    func stat(path: String) async throws -> WorkspaceStat? {
        guard statAvailable(path) else { return nil }
        return try await LocalWorkspaceBackend.shared.stat(path: path)
    }
    func readSymlinkDestination(path: String) async throws -> String? {
        try await LocalWorkspaceBackend.shared.readSymlinkDestination(path: path)
    }
    func read(path: String, maxBytes: Int) async throws -> Data {
        try await LocalWorkspaceBackend.shared.read(path: path, maxBytes: maxBytes)
    }
    func write(path: String, data: Data) async throws {
        try await LocalWorkspaceBackend.shared.write(path: path, data: data)
    }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        try await LocalWorkspaceBackend.shared.write(path: path, data: data, ifUnchanged: version)
    }
    func createFile(path: String) async throws {
        try await LocalWorkspaceBackend.shared.createFile(path: path)
    }
    func createDirectory(path: String) async throws {
        try await LocalWorkspaceBackend.shared.createDirectory(path: path)
    }
    func copy(from: String, to: String) async throws {
        try await LocalWorkspaceBackend.shared.copy(from: from, to: to)
    }
    func rename(from: String, to: String) async throws {
        try await LocalWorkspaceBackend.shared.rename(from: from, to: to)
    }
    func delete(paths: [String]) async throws {
        try await LocalWorkspaceBackend.shared.delete(paths: paths)
    }
    func run(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?
    ) async throws -> WorkspaceRunResult {
        if windowsCodePage, argv.first == "powershell.exe" {
            codePageLookup()
            return .init(status: 0, stdout: Data("936\n".utf8), stderr: Data())
        }
        let executable = argv.first == "git" ? ["/usr/bin/git"] + argv.dropFirst() : argv
        return try await LocalWorkspaceBackend.shared.run(
            argv: executable, cwd: cwd, env: env, stdin: stdin, timeout: timeout
        )
    }
}

@MainActor
@Observable
private final class DiffSelectionFixture {
    var selected: DiffTab
    init(_ selected: DiffTab) { self.selected = selected }
}

private struct DiffSelectionFixtureView: View {
    let selection: DiffSelectionFixture
    var body: some View { DiffViewerView(diff: selection.selected) }
}

@MainActor
final class NativeDiffTabTests: XCTestCase {
    func testClosingDockStackProtectsAndRechecksRealDiffInputBeforeRetiringTheBrowser() async throws {
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/diff-stack", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectProject(id: project.id)
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture/diff-stack", path: "notes.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        let tab = PaneTab(content: .diff(diff))
        project.append(tab)
        let browser = project.newBrowserTab(initialFocus: .none)
        let browserTab = try XCTUnwrap(project.selectedTab)
        XCTAssertTrue(project.dock.compose(.tab(browserTab.id), with: .tab(tab.id)))
        let stack = try XCTUnwrap(project.dock.composition(containing: .tab(tab.id)))
        project.selectTab(tab.id)
        let window = NSWindow(contentRect: .init(x: -2100, y: -2100, width: 1050, height: 840),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        mountWorkspaceDialogs(manager.dialogs, in: window, content: ContentView(manager: manager))
        window.orderBack(nil)
        defer {
            manager.dialogs.cancelAll()
            window.contentView = nil
            window.close()
        }
        try await wait {
            window.contentView?.layoutSubtreeIfNeeded()
            return diff.canPresentNativeContent && diff.nativeSurface?.window === window
                && browser.preparedWebView?.window === window
        }
        let native = try XCTUnwrap(diff.nativeSurface)
        let editor = try XCTUnwrap(findNativeTextView(in: native, editable: true))
        XCTAssertTrue(window.makeFirstResponder(editor))
        let caret = NSRange(location: 0, length: 0)
        XCTAssertFalse(diff.isDirty, "The document starts clean before the native IME interaction")
        editor.setSelectedRange(caret)
        editor.setMarkedText("pin", selectedRange: .init(location: 3, length: 0), replacementRange: caret)
        try await wait { editor.hasMarkedText() }
        manager.closePanel(stack.item, in: project)
        // The close operation was queued by the actual menu route.
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertTrue(diff.nativeSurface === native)
        XCTAssertFalse(browser.isRetired)
        XCTAssertNil(window.attachedSheet)
        let provisionalWrites = await backend.writes
        XCTAssertEqual(provisionalWrites, 0)

        editor.insertText("拼", replacementRange: .notFound)
        try await wait { diff.isDirty && !editor.hasMarkedText() }
        manager.closePanel(stack.item, in: project)
        try await wait { await backend.writing }
        await backend.finishWrite(failing: true)
        try await wait { window.attachedSheet != nil }
        let firstConsent = diff.draftRevision
        editor.insertText("new", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertNotEqual(diff.draftRevision, firstConsent)
        try await chooseWorkspaceDialog(.destructive, in: window)
        try await wait { await backend.writing }
        XCTAssertTrue(diff.nativeSurface === native)
        XCTAssertFalse(browser.isRetired, "A late edit invalidates the first discard, not the entire group")
        await backend.finishWrite(failing: true)
        try await chooseWorkspaceDialog(.destructive, in: window)
        try await wait { project.tabs.isEmpty }
        XCTAssertTrue(diff.isRetired)
        XCTAssertTrue(browser.isRetired)
    }

    func testObsoleteNativeDiffMountCannotTearDownTheReplacementMount() {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture/diff-stack", path: "notes.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend, workspaceIdentity: nil,
                           deferInitialRead: true)
        defer { diff.retireContent() }
        let first = DiffSurfaceMount()
        let next = DiffSurfaceMount()
        let surface = diff.mountNativeSurface()
        first.attach(surface)
        next.attach(surface)
        var calls = 0
        surface.onFocused = { calls += 1 }
        first.detach()
        surface.onFocused?()
        XCTAssertTrue(surface.superview === next)
        XCTAssertEqual(calls, 1)
        next.detach()
        XCTAssertNil(surface.superview)
        XCTAssertTrue(diff.nativeSurface === surface, "A hidden tab retains its document")
    }

    func testBrowsingKeepsEditedDiffAndDoesNotRetireMarkedText() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let next = directory.appendingPathComponent("next.txt")
        try Data("next file\n".utf8).write(to: next)
        for composing in [false, true] {
            let path = directory.appendingPathComponent(composing ? "composing.txt" : "edited.txt")
            try Data("original\n".utf8).write(to: path)
            let project = Project(customDirectory: directory.path, layout: .init())
            defer { project.terminateAll() }
            project.openDiff(repoRoot: directory.path, path: path.lastPathComponent, staged: false,
                             untracked: true, origPath: nil, activating: false, intent: .browse)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .diff(let diff) = tab.content else { return XCTFail("Expected a working diff") }
            let group = try XCTUnwrap(project.dock.group(containing: .tab(tab.id)))
            XCTAssertEqual(group.browsingTabID, tab.id)
            project.selectTab(tab.id)
            try await wait { diff.canPresentNativeContent }
            let surface = diff.mountNativeSurface()
            let window = NSWindow(contentRect: .init(x: -940, y: -940, width: 740, height: 350),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = surface
            surface.render()
            let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
            window.orderFront(nil)
            XCTAssertTrue(window.makeFirstResponder(editor))
            let initial = NSRange(location: 0, length: 0)
            editor.setSelectedRange(initial)
            if composing {
                editor.setMarkedText("pin", selectedRange: .init(location: 3, length: 0),
                                     replacementRange: initial)
                try await wait { editor.hasMarkedText() }
                XCTAssertFalse(diff.canReplaceBrowsingTab,
                               "Provisional native input owns the original Diff until it settles")
            } else {
                editor.insertText("拼", replacementRange: initial)
                try await wait { diff.isDirty }
                XCTAssertNil(project.dock.root.group(id: group.id)?.browsingTabID,
                             "An accepted native edit immediately keeps the Diff")
            }

            project.browseFile(next.path)
            XCTAssertFalse(diff.isRetired)
            XCTAssertTrue(diff.nativeSurface === surface)
            XCTAssertTrue(project.tabs.contains { $0 === tab })
            XCTAssertEqual(try Data(contentsOf: path), Data("original\n".utf8))
            if composing {
                XCTAssertTrue(editor.hasMarkedText())
                await diff.save()
                XCTAssertEqual(try Data(contentsOf: path), Data("original\n".utf8),
                               "Neither deactivation nor Save may publish provisional marked text")
                editor.insertText("拼", replacementRange: .notFound)
                try await wait { diff.isDirty && !editor.hasMarkedText() }
            }
            await diff.save()
            XCTAssertEqual(try Data(contentsOf: path), Data("拼original\n".utf8))
            XCTAssertFalse(diff.isDirty)
            XCTAssertTrue(project.tabs.contains { $0 === tab })
        }
        XCTAssertTrue(GitCommandExecution.run(["ls-files", "--stage"], in: directory.path).stdout.isEmpty)
    }

    func testClosingDiffRetiresCachedNativeDocumentAfterActualTabClose() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("cached.swift")
        let original = (0..<2_000).map { "let row\($0) = \($0)\n" }.joined()
        try Data(original.utf8).write(to: file)
        let project = Project(customDirectory: directory.path, layout: .init())
        project.openDiff(repoRoot: directory.path, path: file.lastPathComponent, staged: false,
                         untracked: true, origPath: nil, activating: false)
        weak var oldDiff: DiffTab?
        weak var retiredEditor: DiffTextView?
        weak var retiredLayout: NSTextLayoutManager?
        var cachedPane: DiffCodePaneView?
        let cachedScroll: NSScrollView
        do {
            guard case .diff(let diff)? = project.selectedTab?.content else {
                return XCTFail("Expected an owned worktree Diff")
            }
            oldDiff = diff
            try await wait({ diff.canPresentNativeContent }, timeout: 30)
            XCTAssertNil(diff.error)
            let surface = DiffNativeSurface(diff: diff)
            diff.nativeSurface = surface
            surface.frame = NSRect(x: 0, y: 0, width: 800, height: 450)
            surface.render()
            let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .first { $0.mode == .edit })
            XCTAssertTrue(pane.textView.isEditable)
            XCTAssertEqual(Data(pane.textView.string.utf8), Data(original.utf8))
            XCTAssertNotNil(pane.textView.syntaxCoordinator)
            retiredEditor = pane.textView
            retiredLayout = pane.textView.textLayoutManager
            cachedPane = pane
            cachedScroll = pane.scrollView
            XCTAssertTrue(cachedScroll.documentView === pane.textView)
        }
        project.close(try XCTUnwrap(project.tabs.first))
        try await wait({ oldDiff == nil }, timeout: 10)
        XCTAssertTrue(project.tabs.isEmpty)
        let retained = cachedScroll.documentView as? DiffTextView
        XCTAssertNil(cachedScroll.documentView,
                     "A true Diff close must detach its obsolete native document")
        XCTAssertFalse(retained?.isEditable ?? false)
        XCTAssertNil(retained?.syntaxCoordinator)
        do {
            let pane = try XCTUnwrap(cachedPane)
            let gutter = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffGutterView }.first)
            let underlay = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffDecorationUnderlayView }.first)
            XCTAssertFalse(pane.textView.isEditable)
            XCTAssertEqual(pane.textView.textStorage?.length ?? 0, 0)
            // AppKit/AX can retain views after a tab closes. Their queued
            // redraws must not reach the just-detached TextKit document.
            XCTAssertNil(gutter.textView)
            XCTAssertNil(gutter.clipView)
            XCTAssertNil(underlay.textView)
            XCTAssertNil(underlay.clipView)
            XCTAssertTrue(pane.decorations.rows.isEmpty)
            if gutter.textView == nil, underlay.textView == nil {
                let rect = NSRect(x: 0, y: 0, width: 40, height: 40)
                let image = try XCTUnwrap(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image))
                gutter.draw(rect)
                underlay.draw(rect)
                cachedScroll.contentView.scroll(to: CGPoint(x: 0, y: 18))
                pane.needsLayout = true
                pane.layoutSubtreeIfNeeded()
                XCTAssertEqual(pane.textView.textStorage?.length ?? 0, 0)
            }
        }
        cachedPane = nil
        try await wait({ retiredEditor == nil && retiredLayout == nil }, timeout: 10)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
    }

    func testClosingARetainedDiffReleasesItsProjectionAndRejectsStalePresentationBeforeFreshReopen() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "retained.swift"
        let file = directory.appendingPathComponent(name)
        let before = "let before = 1\n"
        let first = "let changed = 2\n"
        let latest = "let reopened = 3 // 中文\n"
        try Data(before.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "--", name], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data(first.utf8).write(to: file)

        let project = Project(customDirectory: directory.path, layout: .init())
        defer { project.terminateAll() }
        func open() throws -> (PaneTab, DiffTab) {
            project.openDiff(repoRoot: directory.path, path: name, staged: false,
                             untracked: false, origPath: nil, activating: false)
            let tab = try XCTUnwrap(project.selectedTab)
            guard case .diff(let model) = tab.content else { throw WorkspaceError.notFound }
            return (tab, model)
        }
        let (tab, diff) = try open()
        try await wait { diff.canPresentNativeContent }
        let surface = diff.mountNativeSurface()
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = surface
        defer { window.close() } // Never order the host window onto the desktop.
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        diff.textFind.attach(to: editor)
        diff.textFind.present()
        diff.textFind.query = "changed"
        try await wait { diff.textFind.total == 1 }
        weak var oldProjection = diff.display
        XCTAssertNotNil(oldProjection)
        XCTAssertFalse(surface.subviews.isEmpty)
        XCTAssertEqual(diff.oldContent, before)
        XCTAssertEqual(diff.editedNewContent, first)

        // The model and a previously mounted viewport are both deliberately
        // retained across the actual Project.close, as SwiftUI/AppKit can do.
        project.close(tab)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertTrue(surface.subviews.isEmpty)
        XCTAssertNil(diff.nativeSurface)
        XCTAssertNil(diff.textFind.target)
        XCTAssertNil(diff.textFind.total)
        XCTAssertNil(diff.textFind.currentMatch)
        XCTAssertNil(oldProjection, "A truly closed model must release its accepted projection immediately")
        XCTAssertTrue(diff.oldContent.isEmpty && diff.newContent.isEmpty && diff.editedNewContent.isEmpty)
        XCTAssertNil(diff.editableBaseline)
        XCTAssertTrue(diff.editDecorations.rows.isEmpty)
        XCTAssertFalse(diff.canPresentNativeContent)

        // These are the actual entry points of delayed SwiftUI callbacks.
        diff.refreshNativeAppearance()
        XCTAssertNil(diff.display, "A stale appearance callback must not recreate a projection")
        let delayed = diff.mountNativeSurface()
        delayed.render()
        XCTAssertTrue(delayed.subviews.isEmpty, "A delayed mount cannot regain an editor from its retired model")
        XCTAssertNil(diff.nativeSurface, "A delayed native mount must not regain a tab-owned surface")
        try Data(latest.utf8).write(to: file)
        diff.reload()
        XCTAssertFalse(diff.isLoading, "A retired model cannot start another Git read")

        let (_, reopened) = try open()
        XCTAssertFalse(reopened === diff)
        try await wait { reopened.canPresentNativeContent }
        XCTAssertEqual(reopened.editedNewContent, latest)
        XCTAssertTrue(diff.editedNewContent.isEmpty, "Late work cannot repopulate the old model")
        XCTAssertEqual(try Data(contentsOf: file), Data(latest.utf8))
    }

    func testRejectedDiffCloseKeepsTheActualEditorDraftAndDoesNotWriteTheRivalFile() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "conflicted.txt"
        let file = directory.appendingPathComponent(name)
        try Data("baseline\n".utf8).write(to: file)
        let project = Project(customDirectory: directory.path, layout: .init())
        project.openDiff(repoRoot: directory.path, path: name, staged: false,
                         untracked: true, origPath: nil, activating: false)
        let tab = try XCTUnwrap(project.selectedTab)
        guard case .diff(let diff) = tab.content else { return XCTFail("Expected actual project Diff") }
        try await wait { diff.canPresentNativeContent }

        let draft = "未保存的原稿\n"
        try replaceNativeDiffText(diff, with: draft)
        let surface = try XCTUnwrap(diff.nativeSurface)
        defer { project.terminateAll() }
        let rival = Data("independent replacement\n".utf8)
        try rival.write(to: file, options: .atomic)
        project.close(tab)
        try await wait { diff.hasSaveConflict && !diff.autoSaveSuspendedForClose }
        XCTAssertTrue(project.tabs.contains { $0 === tab }, "Rejected close must not retire a live dirty tab")
        XCTAssertTrue(diff.nativeSurface === surface)
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(diff.editedNewContent, draft)
        XCTAssertEqual(try Data(contentsOf: file), rival)
    }

    func testProjectShutdownRetiresDiffWithoutRetiringTemporaryMount() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("remount.swift")
        let original = (0..<1_500).map { "let value\($0) = \($0)\n" }.joined()
        try Data(original.utf8).write(to: file)
        let project = Project(customDirectory: directory.path, layout: .init())
        project.openDiff(repoRoot: directory.path, path: file.lastPathComponent, staged: false,
                         untracked: true, origPath: nil, activating: false)
        let diff: DiffTab
        guard case .diff(let opened)? = project.selectedTab?.content else {
            return XCTFail("Expected an owned editable Diff")
        }
        diff = opened
        try await wait({ diff.canPresentNativeContent }, timeout: 20)
        let surface = DiffNativeSurface(diff: diff)
        diff.nativeSurface = surface
        surface.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        surface.render()
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { $0.mode == .edit })
        let cachedScroll = pane.scrollView
        let editor = pane.textView
        XCTAssertEqual(Data(editor.string.utf8), Data(original.utf8))
        let mount = DiffSurfaceMount(frame: surface.frame)
        mount.attach(surface)
        DiffNativeRoot.dismantleNSView(mount, coordinator: DiffNativeRoot.Coordinator())
        XCTAssertTrue(diff.nativeSurface === surface,
                      "SwiftUI dismantle must not destroy the tab-owned editor")
        XCTAssertTrue(cachedScroll.documentView === editor)
        editor.insertText("temporary\n", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(diff.isDirty)
        editor.undoManager?.undo()
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(Data(editor.string.utf8), Data(original.utf8))
        surface.render()
        XCTAssertTrue(cachedScroll.documentView === editor,
                      "Native remount must retain the same TextKit and Undo owner")
        project.terminateAll()
        XCTAssertNil(diff.nativeSurface)
        XCTAssertNil(cachedScroll.documentView)
        XCTAssertFalse(editor.isEditable)
        XCTAssertNil(editor.syntaxCoordinator)
        XCTAssertFalse(editor.undoManager?.canUndo ?? true)
        XCTAssertFalse(editor.undoManager?.canRedo ?? true)
        XCTAssertEqual(try Data(contentsOf: file), Data(original.utf8))
    }

    func testMountedSplitDiffCloseReleasesBothPanesWithoutWindowTeardown() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("mounted.swift")
        let original = (0..<1_200).map { "let source\($0) = \($0)\n" }.joined()
        try Data(original.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", file.lastPathComponent],
                                               in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"],
                                               in: directory.path).status, 0)
        let changed = original.replacingOccurrences(of: "let source600 = 600",
                                                     with: "let source600 = -600")
        try Data(changed.utf8).write(to: file)

        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let project = Project(customDirectory: directory.path, layout: .init())
        let diff = DiffTab(repoRoot: directory.path, path: file.lastPathComponent,
                           source: .worktree, untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: preferences)
        project.append(PaneTab(content: .diff(diff)))
        try await wait({ diff.canPresentNativeContent && diff.editableBaseline != nil },
                       timeout: 20)
        let surface = DiffNativeSurface(diff: diff)
        diff.nativeSurface = surface
        surface.frame = NSRect(x: 0, y: 0, width: 840, height: 500)
        let window = NSWindow(contentRect: surface.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = surface
        window.orderFront(nil)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }
        let edit = try XCTUnwrap(panes.first { $0.mode == .edit })
        let baseline = try XCTUnwrap(panes.first { $0.mode == .review && !$0.isHidden })
        XCTAssertTrue(edit.textView.isEditable)
        XCTAssertFalse(baseline.textView.isEditable)
        let cachedScrolls = [edit.scrollView, baseline.scrollView]
        XCTAssertTrue(window.makeFirstResponder(edit.textView))
        XCTAssertTrue(window.firstResponder === edit.textView)
        XCTAssertEqual(Data(edit.textView.string.utf8), Data(changed.utf8))

        project.closeContent(.diff(diff))
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertNil(diff.nativeSurface)
        XCTAssertTrue(window.contentView === surface,
                      "A cached SwiftUI/AppKit window can still hold the retired Diff surface")
        XCTAssertTrue(surface.subviews.isEmpty)
        for scroll in cachedScrolls {
            XCTAssertNil(scroll.documentView,
                         "All split panes must detach their text storage on true close")
        }
        XCTAssertFalse(edit.textView.isEditable)
        XCTAssertNil(edit.textView.syntaxCoordinator)
        XCTAssertFalse(edit.textView.undoManager?.canUndo ?? true)
        XCTAssertFalse(baseline.textView.isEditable)
        // AppKit can still hold or lay out this retired pane until it releases
        // the old NSView. Keep its TextKit manager valid for that whole lifetime.
        XCTAssertNotNil(edit.textView.textLayoutManager)
        XCTAssertNotNil(baseline.textView.textLayoutManager)
        edit.needsLayout = true
        baseline.needsLayout = true
        edit.layoutSubtreeIfNeeded()
        baseline.layoutSubtreeIfNeeded()
        edit.textView.insertText("late event", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertFalse(diff.isDirty, "A retired native view must ignore late input")
        XCTAssertEqual(try Data(contentsOf: file), Data(changed.utf8))
        let index = GitCommandExecution.runData(["show", ":" + file.lastPathComponent],
                                                in: directory.path)
        XCTAssertEqual(index.status, 0)
        XCTAssertEqual(index.stdout, Data(original.utf8))
    }

    func testTwentyTrueDiffClosesReleaseLayoutsEvenWithCachedScrollViews() async throws {
        final class WeakNativeResource {
            weak var editor: DiffTextView?
            weak var layout: NSTextLayoutManager?
            init(editor: DiffTextView) {
                self.editor = editor
                layout = editor.textLayoutManager
            }
        }

        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = Project(customDirectory: directory.path, layout: .init())
        let initial = (0..<1_000).map { "let value\($0) = \($0) // 中文 🪨\n" }.joined()
        var scrollViews: [NSScrollView] = []
        var weakResources: [WeakNativeResource] = []
        var retainedEditors: [DiffTextView] = []
        var lateHighlightChecks: [() -> Void] = []
        for number in 0..<20 {
            let fileName = "source\(number).swift"
            try Data(initial.utf8).write(to: directory.appendingPathComponent(fileName))
            project.openDiff(repoRoot: directory.path, path: fileName, staged: false,
                             untracked: true, origPath: nil, activating: false)
            guard case .diff(let diff)? = project.selectedTab?.content else {
                return XCTFail("Expected the Diff tab \(number)")
            }
            try await wait({ diff.canPresentNativeContent }, timeout: 20)
            let surface = DiffNativeSurface(diff: diff)
            diff.nativeSurface = surface
            surface.frame = NSRect(x: 0, y: 0, width: 840, height: 480)
            surface.render()
            let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .first { $0.mode == .edit })
            XCTAssertNotNil(pane.textView.syntaxCoordinator)
            XCTAssertEqual(Data(pane.textView.string.utf8), Data(initial.utf8))
            scrollViews.append(pane.scrollView)
            weakResources.append(WeakNativeResource(editor: pane.textView))
            retainedEditors.append(pane.textView)
            let syntax = try XCTUnwrap(pane.textView.syntaxCoordinator)
            lateHighlightChecks.append {
                syntax.updateViewport(IndexSet(integersIn: 0..<100))
                XCTAssertNil(syntax.tsClient.currentRevision)
                XCTAssertTrue(syntax.valid.isEmpty)
            }
        }
        XCTAssertEqual(project.tabs.count, 20)
        XCTAssertEqual(weakResources.count, 20)
        let workGroups = Set(project.tabs.compactMap { project.dock.group(containing: .tab($0.id))?.id })
        let activeGroup = project.dock.activeGroupID
        XCTAssertFalse(workGroups.isEmpty)
        project.closePanels(project.tabs.map { .tab($0.id) })
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(project.dock.activeGroupID, activeGroup)
        for group in workGroups {
            XCTAssertEqual(project.dock.root.group(id: group)?.items, [.workspaceBlank(group)])
        }
        for scrollView in scrollViews {
            XCTAssertNil(scrollView.documentView,
                         "Old cached NSScrollViews must not retain their retired content")
        }
        // A stale viewport update may arrive while AppKit still retains the
        // old surface. It must neither restart syntax nor validate old coverage.
        for check in lateHighlightChecks { check() }
        retainedEditors.removeAll()
        try await wait({
            weakResources.allSatisfy { $0.editor == nil && $0.layout == nil }
        }, timeout: 15)
        for number in 0..<20 {
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("source\(number).swift")),
                           Data(initial.utf8))
        }
    }

    func testSplitHorizontalScrollKeepsLongPaneOffsetWhenShortSiblingClamps() {
        let left = DiffCodePaneView(mode: .review, gutterLayout: .oldOnly)
        let right = DiffCodePaneView(mode: .review, gutterLayout: .newOnly)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 840, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = container
        left.frame = CGRect(x: 0, y: 0, width: 420, height: 400)
        right.frame = CGRect(x: 420, y: 0, width: 420, height: 400)
        container.addSubview(left)
        container.addSubview(right)
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        for pane in [left, right] {
            pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                 textColor: .textColor)
        }
        left.setReviewDocument(NSAttributedString(string: String(repeating: "wide-", count: 200)),
                               decorations: .empty)
        right.setReviewDocument(NSAttributedString(string: "short\n"), decorations: .empty)
        container.layoutSubtreeIfNeeded()
        left.layoutSubtreeIfNeeded()
        right.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(left.textView.frame.width, left.scrollView.contentView.bounds.width)
        XCTAssertEqual(right.textView.frame.width, right.scrollView.contentView.bounds.width,
                       accuracy: 1)
        var feedback = 0
        left.onScroll = { origin in
            feedback += 1
            right.setScrollOffset(origin)
        }
        right.onScroll = { origin in
            feedback += 1
            left.setScrollOffset(origin)
        }
        left.setScrollOffset(NSPoint(x: 250, y: 0))
        let sourceX = left.scrollOffset.x
        XCTAssertGreaterThan(sourceX, 100)
        left.onScroll?(left.scrollOffset)
        XCTAssertEqual(right.scrollOffset.x, 0, accuracy: 1)
        XCTAssertEqual(left.scrollOffset.x, sourceX, accuracy: 1,
                       "Clamping the short pane must never bounce its origin back to the long pane")
        XCTAssertEqual(feedback, 1, "Follower scroll must not echo the original event")

        // When both real lines exceed the selected width cap, they correctly
        // have the same scroll end regardless of their different text lengths.
        for pane in [left, right] {
            pane.applyTypography(font: font,
                                 paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                 textColor: .textColor, longLineDisplayWidth: .compact)
        }
        left.setReviewDocument(NSAttributedString(string: String(repeating: "a", count: 2000)),
                               decorations: .empty)
        right.setReviewDocument(NSAttributedString(string: String(repeating: "b", count: 2500)),
                                decorations: .empty)
        container.layoutSubtreeIfNeeded()
        left.layoutSubtreeIfNeeded()
        right.layoutSubtreeIfNeeded()
        XCTAssertEqual(left.textView.frame.width, CGFloat(LongLineDisplayWidth.compact.rawValue),
                       accuracy: 1)
        XCTAssertEqual(right.textView.frame.width, left.textView.frame.width, accuracy: 1)
        left.setScrollOffset(NSPoint(x: 100_000, y: 0))
        left.onScroll?(left.scrollOffset)
        XCTAssertEqual(right.scrollOffset.x, left.scrollOffset.x, accuracy: 1)
    }

    func testWindowFindCommandsTargetNativeWritableAndStagedDiffPanes() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("find.swift")
        let original = "let target = \"before\"\nlet stable = 1\n"
        let changed = "let target = \"after\"\nlet stable = 1\n"
        try Data(original.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "find.swift"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data(changed.utf8).write(to: file)

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        manager.openDiff(repoRoot: directory.path, path: "find.swift", staged: false,
                         untracked: false, origPath: nil)
        guard case .diff(let writable)? = manager.selectedProject?.focusedContent else {
            return XCTFail("Worktree Diff must own the focused tab")
        }
        try await wait({ writable.canPresentNativeContent }, timeout: 15)
        XCTAssertTrue(manager.canFind, "A native writable Diff must expose the existing Find menu")
        XCTAssertTrue(writable.isEditing && writable.isEditableNow)

        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let surface = DiffNativeSurface(diff: writable)
        writable.nativeSurface = surface
        window.contentView = surface
        window.orderFront(nil)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && $0.textView.isEditable })
        XCTAssertTrue(writable.nativeSurface === surface && pane.window === window)
        let previousStyle = writable.preferences.diffStyle
        defer { writable.preferences.diffStyle = previousStyle }
        let initial = window.firstResponder as? DiffTextView
        if let initial, initial !== pane.textView {
            // A host can inherit Split and AppKit's initial left-pane focus.
            // Find must agree with the actual responder, not the fixture's intention.
            manager.showFind()
            XCTAssertTrue(writable.textFind.target === initial)
            XCTAssertFalse(pane.textView.findOwner?.isPresented == true)
            writable.textFind.dismiss()
        }
        print("AUDIT_DIFF_FIND initialStyle=\(previousStyle) initialEditable=\(String(describing: initial?.isEditable))")
        XCTAssertTrue(window.makeFirstResponder(pane.textView))
        XCTAssertTrue(window.firstResponder === pane.textView)
        XCTAssertTrue(manager.canFind)
        manager.showFind()
        XCTAssertTrue(writable.textFind.target === pane.textView)
        try await wait({ (pane.textView.findOwner?.isPresented == true) }, timeout: 3)
        writable.textFind.dismiss()
        try await wait({ !(pane.textView.findOwner?.isPresented == true) }, timeout: 3)
        surface.presentFind(replacing: true)
        try await wait({ (pane.textView.findOwner?.isPresented == true) }, timeout: 3)
        writable.textFind.dismiss()
        try await wait({ !(pane.textView.findOwner?.isPresented == true) }, timeout: 3)

        writable.setDiffStyle(.split)
        try await wait({ writable.editableBaseline != nil }, timeout: 15)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let baseline = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && $0 !== pane && !$0.textView.isEditable })
        XCTAssertTrue(window.makeFirstResponder(baseline.textView))
        XCTAssertTrue(window.firstResponder === baseline.textView)
        manager.showFind()
        try await wait({ (baseline.textView.findOwner?.isPresented == true) }, timeout: 3)
        XCTAssertFalse((pane.textView.findOwner?.isPresented == true))
        surface.presentFind(replacing: true)
        try await wait({ (pane.textView.findOwner?.isPresented == true) }, timeout: 3)
        XCTAssertFalse((baseline.textView.findOwner?.isPresented == true),
                       "Replace must move to the writable source without leaving a stale baseline Find bar")
        writable.textFind.dismiss()
        try await wait({ !(pane.textView.findOwner?.isPresented == true) }, timeout: 3)
        writable.setDiffStyle(.unified)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        manager.showFind()
        try await wait({ (pane.textView.findOwner?.isPresented == true) }, timeout: 3)
        writable.textFind.dismiss()

        XCTAssertEqual(GitCommandExecution.run(["add", "find.swift"], in: directory.path).status, 0)
        manager.openDiff(repoRoot: directory.path, path: "find.swift", staged: true,
                         untracked: false, origPath: nil)
        guard case .diff(let staged)? = manager.selectedProject?.focusedContent else {
            return XCTFail("Staged Diff must own the focused tab")
        }
        try await wait({ staged.canPresentNativeContent }, timeout: 15)
        XCTAssertTrue(manager.canFind, "Staged Diff must allow searching its read-only text")
        XCTAssertFalse(staged.isEditing && staged.isEditableNow)
        let stagedWindow = NSWindow(contentRect: window.frame, styleMask: [.titled],
                                    backing: .buffered, defer: false)
        stagedWindow.isReleasedWhenClosed = false
        defer { stagedWindow.close() }
        let stagedSurface = DiffNativeSurface(diff: staged)
        staged.nativeSurface = stagedSurface
        stagedWindow.contentView = stagedSurface
        stagedWindow.orderFront(nil)
        stagedSurface.render()
        stagedSurface.layoutSubtreeIfNeeded()
        let readonly = try XCTUnwrap(stagedSurface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && !$0.textView.isEditable })
        stagedSurface.presentFind(replacing: true)
        XCTAssertFalse((readonly.textView.findOwner?.isPresented == true),
                       "Even direct commands cannot enable replacement on a Staged Diff")
        manager.showFind()
        try await wait({ (readonly.textView.findOwner?.isPresented == true) }, timeout: 3)
        staged.textFind.dismiss()
        staged.setDiffStyle(.split)
        stagedSurface.render()
        stagedSurface.layoutSubtreeIfNeeded()
        let readonlyPanes = stagedSurface.subviews.compactMap { $0 as? DiffCodePaneView }
            .filter { !$0.isHidden }
        XCTAssertEqual(readonlyPanes.count, 2)
        let right = try XCTUnwrap(readonlyPanes.max(by: { $0.frame.minX < $1.frame.minX }))
        XCTAssertTrue(stagedWindow.makeFirstResponder(right.textView))
        manager.showFind()
        try await wait({ (right.textView.findOwner?.isPresented == true) }, timeout: 3)
        XCTAssertTrue(manager.canFind)
        XCTAssertFalse(staged.isEditing && staged.isEditableNow)
        staged.textFind.dismiss()
        XCTAssertEqual(try Data(contentsOf: file), Data(changed.utf8))
        XCTAssertNotEqual(GitCommandExecution.run(["diff", "--cached", "--quiet"],
                                               in: directory.path).status, 0)

        let revision = GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path)
        XCTAssertEqual(revision.status, 0)
        let hash = revision.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        manager.selectedProject?.openHistoricalDiff(repoRoot: directory.path, path: "find.swift",
                                                     source: .revision(hash: hash), origPath: nil)
        guard case .diff(let historical)? = manager.selectedProject?.focusedContent else {
            return XCTFail("A historical revision must own its own focused tab")
        }
        try await wait({ historical.canPresentNativeContent }, timeout: 15)
        XCTAssertTrue(manager.canFind)
        XCTAssertFalse(historical.isEditing && historical.isEditableNow)
        let historyWindow = NSWindow(contentRect: window.frame, styleMask: [.titled],
                                     backing: .buffered, defer: false)
        historyWindow.isReleasedWhenClosed = false
        defer { historyWindow.close() }
        let historySurface = DiffNativeSurface(diff: historical)
        historical.nativeSurface = historySurface
        historyWindow.contentView = historySurface
        historyWindow.orderFront(nil)
        historySurface.render()
        historySurface.layoutSubtreeIfNeeded()
        let historyText = try XCTUnwrap(historySurface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && !$0.textView.isEditable })
        XCTAssertEqual(historyText.textView.string, original)
        manager.showFind()
        try await wait({ (historyText.textView.findOwner?.isPresented == true) }, timeout: 3)
        historical.textFind.dismiss()
        XCTAssertEqual(try Data(contentsOf: file), Data(changed.utf8))
    }

    func testFindFillsKeepStagedWordTintsAndFollowTheFocusedDiffColumn() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("find-fills.swift")
        let old = "let method = stablePrefix(redneedle1, redneedle2, commonSuffix)\n"
        let new = "let method = stablePrefix(greenneedle1, greenneedle2, greenneedle3, commonSuffix)\n"
        try Data(old.utf8).write(to: path)
        for command in [["add", path.lastPathComponent], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(command, in: directory.path).status, 0)
        }
        try Data(new.utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", path.lastPathComponent], in: directory.path).status, 0)
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        manager.openDiff(repoRoot: directory.path, path: path.lastPathComponent, staged: true,
                         untracked: false, origPath: nil)
        guard case .diff(let diff)? = manager.selectedProject?.focusedContent else {
            return XCTFail("Expected a real staged Diff")
        }
        try await wait({ diff.canPresentNativeContent }, timeout: 15)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 1400, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let surface = DiffNativeSurface(diff: diff)
        diff.nativeSurface = surface
        window.contentView = surface
        window.orderFront(nil)
        let find = diff.textFind
        let savedThemes = (Theme.terminal(dark: false).name, Theme.terminal(dark: true).name)
        Theme.reloadSelection(light: Theme.defaultLightThemeName, dark: Theme.defaultDarkThemeName)
        defer { Theme.reloadSelection(light: savedThemes.0, dark: savedThemes.1) }

        @MainActor func visiblePanes() -> [DiffCodePaneView] {
            surface.render()
            surface.layoutSubtreeIfNeeded()
            return surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
        }
        @MainActor func parkCaret(_ pane: DiffCodePaneView) {
            pane.textView.setSelectedRange(NSRange(location: pane.textView.string.utf16.count, length: 0))
        }
        @MainActor func capture(_ pane: DiffCodePaneView, word: String, part: String = "needle") throws -> FindGlyphPixels {
            let source = pane.textView.string as NSString
            let token = source.range(of: word)
            XCTAssertNotEqual(token.location, NSNotFound)
            let range = source.range(of: part, range: token)
            XCTAssertNotEqual(range.location, NSNotFound)
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            return try FindGlyphPixels(FindGlyphPixels.bitmap(for: range, in: pane.textView, on: pane))
        }
        @MainActor func attach(_ view: NSView, name: String, width: CGFloat = 640) throws {
            let bounds = view.bounds
            let box = CGRect(x: bounds.minX, y: view.isFlipped ? bounds.minY : bounds.maxY - 82,
                             width: min(width, bounds.width), height: 82)
            let image = try FindGlyphPixels.bitmap(box, on: view)
            let attachment = XCTAttachment(data: try XCTUnwrap(image.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            attachment.name = "Find-fills-diff-" + name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        @MainActor func tintCount(_ expected: NSColor, in sample: FindGlyphPixels) throws -> Int {
            let color = try XCTUnwrap(expected.usingColorSpace(.sRGB))
            let expected = [color.redComponent, color.greenComponent, color.blueComponent].map { Int($0 * 255) }
            return ((sample.height / 3)..<(sample.height * 2 / 3)).reduce(0) { count, y in
                count + (0..<sample.width).count { x in
                    zip(sample.rgb(x: x, y: y), expected).allSatisfy { abs($0.0 - $0.1) < 12 }
                }
            }
        }

        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        for dark in [false, true] {
            let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            NSApp.appearance = appearance
            window.appearance = appearance
            diff.refreshNativeAppearance()
            diff.setDiffStyle(.unified)
            let unifiedPanes = visiblePanes()
            XCTAssertEqual(unifiedPanes.count, 1)
            let unified = try XCTUnwrap(unifiedPanes.first)
            parkCaret(unified)
            let red = try capture(unified, word: "redneedle2")
            let green = try capture(unified, word: "greenneedle1")
            let colors = DiffColorScheme.current(dark: dark)
            let redOutside = try capture(unified, word: "redneedle2", part: "red")
            let greenOutside = try capture(unified, word: "greenneedle1", part: "green")
            XCTAssertGreaterThan(try tintCount(colors.removedEmphasis, in: redOutside), 12)
            XCTAssertGreaterThan(try tintCount(colors.addedEmphasis, in: greenOutside), 12)
            let appearanceName = dark ? "dark" : "light"
            try attach(unified, name: "unified-\(appearanceName)-clear")
            surface.presentFind()
            find.query = "needle"
            try await wait { find.total == 5 && find.current == 0 }
            // Inspect the actual transparent native text surface above the red/green underlay.
            parkCaret(unified)
            let redMarked = try capture(unified, word: "redneedle2")
            let greenMarked = try capture(unified, word: "greenneedle1")
            let current = try capture(unified, word: "redneedle1").backgroundRGB
            let ordinary = redMarked.backgroundRGB
            XCTAssertGreaterThan(current[0] - current[1], ordinary[0] - ordinary[1] + 12)
            XCTAssertGreaterThan(try redMarked.changedInterior(comparedTo: red, minimumChannelDifference: 18), 0.25)
            XCTAssertGreaterThan(try greenMarked.changedInterior(comparedTo: green, minimumChannelDifference: 18), 0.25)
            XCTAssertGreaterThan(redMarked.interiorContrast, 4.5)
            XCTAssertGreaterThan(greenMarked.interiorContrast, 4.5)
            XCTAssertLessThan(zip(ordinary, greenMarked.backgroundRGB).map { abs($0.0 - $0.1) }.max() ?? 0, 6,
                              "The same match should read as yellow on both sides of the diff")
            XCTAssertEqual(try capture(unified, word: "redneedle2", part: "red")
                .changedInterior(comparedTo: redOutside, minimumChannelDifference: 6), 0,
                           "Find must leave the removed word tint outside the exact match")
            XCTAssertEqual(try capture(unified, word: "greenneedle1", part: "green")
                .changedInterior(comparedTo: greenOutside, minimumChannelDifference: 6), 0,
                           "Find must leave the added word tint outside the exact match")
            try attach(unified, name: "unified-\(appearanceName)")
            print("FIND_STAGED_DIFF dark=\(dark) removed=\(red.backgroundRGB) → \(ordinary) "
                + "added=\(green.backgroundRGB) → \(greenMarked.backgroundRGB) "
                + "contrast=\(redMarked.interiorContrast)/\(greenMarked.interiorContrast), "
                + "unmarked=\(red.interiorContrast)/\(green.interiorContrast)")
            find.dismiss()

            diff.setDiffStyle(.split)
            let split = visiblePanes()
            XCTAssertEqual(split.count, 2)
            let left = try XCTUnwrap(split.first)
            let right = try XCTUnwrap(split.last)
            XCTAssertTrue(left !== right)
            parkCaret(left)
            parkCaret(right)
            let leftBefore = try capture(left, word: "redneedle1")
            let rightBefore = try capture(right, word: "greenneedle1")
            XCTAssertTrue(window.makeFirstResponder(left.textView))
            surface.presentFind()
            try await wait { find.target === left.textView && find.total == 2 && find.current == 0 }
            find.navigate(forward: false)
            XCTAssertEqual(find.current, 1)
            find.navigate(forward: true)
            XCTAssertEqual(find.current, 0)
            parkCaret(left)
            XCTAssertGreaterThan(try capture(left, word: "redneedle1")
                .changedInterior(comparedTo: leftBefore, minimumChannelDifference: 18), 0.25)
            XCTAssertEqual(try capture(right, word: "greenneedle1")
                .changedInterior(comparedTo: rightBefore, minimumChannelDifference: 8), 0)
            XCTAssertTrue(window.makeFirstResponder(right.textView))
            try await wait { find.target === right.textView && find.total == 3 && find.current == 0 }
            XCTAssertNil(left.textView.findOwner)
            XCTAssertEqual(try capture(left, word: "redneedle1")
                .changedInterior(comparedTo: leftBefore, minimumChannelDifference: 8), 0)
            // Switching focus does not change that pane's caret. Explicit navigation now stays local.
            find.navigate(forward: true)
            XCTAssertEqual(find.current, 0)
            find.navigate(forward: false)
            XCTAssertEqual(find.current, 2)
            find.navigate(forward: true)
            XCTAssertEqual(find.current, 0)
            parkCaret(right)
            XCTAssertGreaterThan(try capture(right, word: "greenneedle1")
                .changedInterior(comparedTo: rightBefore, minimumChannelDifference: 18), 0.25)
            try attach(surface, name: "split-\(appearanceName)", width: surface.bounds.width)
            find.dismiss()
            XCTAssertEqual(try capture(right, word: "greenneedle1")
                .changedInterior(comparedTo: rightBefore, minimumChannelDifference: 8), 0)
        }
        XCTAssertEqual(try Data(contentsOf: path), Data(new.utf8))
        let index = GitCommandExecution.run(["show", ":\(path.lastPathComponent)"], in: directory.path)
        XCTAssertEqual(index.status, 0)
        XCTAssertEqual(index.stdout, new)
    }

    func testNativeDiffAccessibilityAllowsOnlyEditableTextChanges() {
        // AppKit API-level contract: XCUIApplication exercises the full user
        // interaction separately in GitHistoryUITests and WorkspaceGitUITests.
        let editor = DiffTextView()
        editor.frame = .init(x: 0, y: 0, width: 300, height: 150)
        editor.string = "original"
        for editable in [false, true, false] {
            editor.isEditable = editable
            XCTAssertEqual(editor.isAccessibilitySelectorAllowed(#selector(editor.setAccessibilityValue(_:))), editable)
            let previous = editor.string
            let replacement = editable ? "editable change" : "readonly change"
            editor.setAccessibilityValue(replacement)
            XCTAssertEqual(editor.string, editable ? replacement : previous)
            XCTAssertTrue(editor.isSelectable)
        }
    }

    private func isolatedPreferences() throws -> DiffViewPreferences {
        let domain = "bailey-native-diff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        addTeardownBlock { defaults.removePersistentDomain(forName: domain) }
        return DiffViewPreferences(defaults: defaults)
    }

    private func sRGBColumn(_ bitmap: NSBitmapImageRep, x: Int) -> [NSColor] {
        let maximum = CGFloat((1 << bitmap.bitsPerSample) - 1)
        return (0..<bitmap.pixelsHigh).map { y in
            var pixel = [Int](repeating: 0, count: bitmap.samplesPerPixel)
            bitmap.getPixel(&pixel, atX: x, y: y)
            return NSColor(srgbRed: CGFloat(pixel[0]) / maximum,
                           green: CGFloat(pixel[1]) / maximum,
                           blue: CGFloat(pixel[2]) / maximum, alpha: 1)
        }
    }

    private func sourceGlyphPixelVariety(_ bitmap: NSBitmapImageRep,
                                         in surface: NSView, at point: NSPoint) -> Int {
        let scale = CGFloat(bitmap.pixelsWide) / surface.bounds.width
        let startX = Int(point.x * scale)
        let centerY = Int(point.y * scale)
        func distinctColors(at y: Int) -> Int {
            guard (0..<bitmap.pixelsHigh).contains(y) else { return 0 }
            var colors = Set<String>()
            for x in stride(from: max(0, startX),
                            to: min(bitmap.pixelsWide, startX + Int(140 * scale)),
                            by: 2) {
                guard let color = bitmap.colorAt(x: x, y: y)?
                    .usingColorSpace(.sRGB) else { continue }
                colors.insert(String(format: "%.2f:%.2f:%.2f",
                    color.redComponent, color.greenComponent, color.blueComponent))
            }
            return colors.count
        }
        return max(distinctColors(at: centerY),
                   distinctColors(at: bitmap.pixelsHigh - 1 - centerY))
    }

    func testDocumentWrapModeUpdatesMountedUnifiedAndSplitDiffsByPath() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = AppSettings.shared
        let previous = settings.editorWrapMode
        defer { settings.editorWrapMode = previous }
        let documents = [("README.md", true), ("notes.txt", true), ("source.swift", false)]
        let old = String(repeating: "baseline 中文 word ", count: 80) + "\n"
        let new = String(repeating: "updated 中文 word ", count: 80) + "\n"
        for (name, _) in documents { try Data(old.utf8).write(to: root.appendingPathComponent(name)) }
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
        for (name, _) in documents { try Data(new.utf8).write(to: root.appendingPathComponent(name)) }
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)

        for (name, isDocument) in documents {
            for style in [DiffLayoutStyle.unified, .split] {
                settings.editorWrapMode = .documents
                let preferences = try isolatedPreferences()
                preferences.diffStyle = style
                let diff = DiffTab(repoRoot: root.path, path: name, source: .staged,
                                   untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                                   workspaceIdentity: nil, preferences: preferences)
                let host = NSHostingView(rootView: DiffViewerView(diff: diff))
                let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 700, height: 340),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.orderFront(nil)
                defer { window.contentView = nil; window.close(); diff.retireContent() }
                func visiblePanes() -> [DiffCodePaneView] {
                    diff.nativeSurface?.subviews.compactMap { $0 as? DiffCodePaneView }
                        .filter { !$0.isHidden } ?? []
                }
                try await wait {
                    host.layoutSubtreeIfNeeded()
                    return visiblePanes().count == (style == .split ? 2 : 1)
                }
                let panes = visiblePanes()
                let originals = panes.map { $0.textView.string }
                XCTAssertTrue(panes.allSatisfy { $0.textView.wrapsAtViewport == isDocument }, name)
                for (mode, wraps) in [(EditorWrapMode.all, true), (.off, false), (.documents, isDocument)] {
                    settings.editorWrapMode = mode
                    try await wait {
                        host.layoutSubtreeIfNeeded()
                        return panes.allSatisfy { $0.textView.wrapsAtViewport == wraps }
                    }
                    XCTAssertEqual(visiblePanes().map(ObjectIdentifier.init), panes.map(ObjectIdentifier.init))
                    XCTAssertEqual(panes.map { $0.textView.string }, originals)
                }
                XCTAssertFalse(diff.isDirty)
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(new.utf8))
            }
        }
    }

    func testSingleColumnDiffFollowsViewportWrappingAcrossReloadAndResize() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("long.txt")
        let old = String(repeating: "baseline word ", count: 80) + "\nunchanged tail\n"
        let new = String(repeating: "changed word ", count: 80) + "\nunchanged tail\n"
        try Data(old.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
        let hash = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try Data(new.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)

        let settings = AppSettings.shared
        let originalWrap = settings.editorWrapMode, originalWidth = settings.longLineDisplayWidth
        defer {
            settings.editorWrapMode = originalWrap
            settings.longLineDisplayWidth = originalWidth
        }
        settings.longLineDisplayWidth = .compact
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .unified
        for source: DiffTab.Source in [.worktree, .staged, .revision(hash: hash)] {
            settings.editorWrapMode = .off
            let diff = DiffTab(repoRoot: root.path, path: "long.txt", source: source,
                               untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
            try await wait { diff.canPresentNativeContent }
            let surface = diff.mountNativeSurface()
            let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 560, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = surface
            defer { diff.retireContent(); window.close() }
            surface.render()
            surface.layoutSubtreeIfNeeded()
            let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .first { !$0.isHidden })
            let editor = pane.textView
            let original = editor.string
            XCTAssertFalse(editor.wrapsAtViewport)
            settings.editorWrapMode = .documents
            surface.render()
            surface.layoutSubtreeIfNeeded()
            XCTAssertTrue(editor.wrapsAtViewport, "\(source)")
            XCTAssertTrue(editor.wrapsLines)
            XCTAssertFalse(editor.truncatesLongLines)
            let firstWidth = try XCTUnwrap(editor.textContainer).size.width
            XCTAssertEqual(firstWidth, pane.scrollView.contentView.bounds.width, accuracy: 1)
            let firstHeight = try XCTUnwrap(editor.overrideContentHeight)
            window.setContentSize(NSSize(width: 330, height: 300))
            surface.layoutSubtreeIfNeeded()
            XCTAssertLessThan(try XCTUnwrap(editor.textContainer).size.width, firstWidth)
            XCTAssertGreaterThan(try XCTUnwrap(editor.overrideContentHeight), firstHeight)
            XCTAssertEqual(editor.string, original)
            settings.editorWrapMode = .off
            surface.render()
            surface.layoutSubtreeIfNeeded()
            XCTAssertFalse(editor.wrapsAtViewport)
            XCTAssertEqual(editor.string, original)
            XCTAssertEqual(try Data(contentsOf: file), Data(new.utf8))
        }
    }

    func testSplitDiffAlignsVariableHeightRowsAcrossSourcesAndWidthModes() async throws {
        let settings = AppSettings.shared
        let originalWrap = settings.editorWrapMode, originalWidth = settings.longLineDisplayWidth
        defer {
            settings.editorWrapMode = originalWrap
            settings.longLineDisplayWidth = originalWidth
        }
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        for source: DiffTab.Source in [.worktree, .staged] {
            let root = try repository()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("long.txt")
            let longOld = String(repeating: "long baseline ", count: 400)
            let longNew = String(repeating: "new replacement ", count: 320)
            let old = longOld + "\nshared tail\n" + longOld + "\nshared middle\nshort old\nshared last\nlast\n"
            let new = "short replacement\nshared tail\nshared middle\n" + longNew + "\nshared last\nlast\n"
            try Data(old.utf8).write(to: file)
            XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)
            XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
            try Data(new.utf8).write(to: file)
            if source == .staged {
                XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)
            }
            settings.editorWrapMode = .documents
            settings.longLineDisplayWidth = .compact
            let diff = DiffTab(repoRoot: root.path, path: "long.txt", source: source,
                               untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
            defer { diff.retireContent() }
            try await wait { diff.canPresentNativeContent && (source != .worktree || diff.editableBaseline != nil) }
            let surface = diff.mountNativeSurface()
            let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 760, height: 340),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = surface
            defer { window.close() }
            surface.render()
            surface.layoutSubtreeIfNeeded()
            let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
            XCTAssertEqual(panes.count, 2)
            let left = try XCTUnwrap(panes.first), right = try XCTUnwrap(panes.last)
            func y(_ pane: DiffCodePaneView, matching needle: String) throws -> CGFloat {
                let editor = pane.textView
                let offset = (editor.string as NSString).range(of: needle).location
                let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1),
                                                      in: editor.nativeContentManager))
                editor.nativeLayoutManager.ensureLayout(for: range)
                let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: range.location))
                return fragment.layoutFragmentFrame.minY + editor.textContainerInset.height
            }
            for width: CGFloat in [760, 540, 900] {
                window.setContentSize(NSSize(width: width, height: 340))
                surface.layoutSubtreeIfNeeded()
                XCTAssertTrue(left.textView.wrapsAtViewport)
                XCTAssertTrue(right.textView.wrapsAtViewport)
                let leftY = try y(left, matching: "shared tail")
                let rightY = try y(right, matching: "shared tail")
                XCTAssertGreaterThan(leftY, 2 * DiffTypography.lineHeight(for: TerminalFont.editor()))
                XCTAssertEqual(leftY, rightY, accuracy: 0.5)
                for marker in ["shared middle", "shared last"] {
                    XCTAssertEqual(try y(left, matching: marker), try y(right, matching: marker), accuracy: 0.5)
                }
                XCTAssertEqual(left.textView.frame.height, right.textView.frame.height, accuracy: 1)
            }
            settings.editorWrapMode = .off
            settings.longLineDisplayWidth = .showAll
            surface.render()
            surface.layoutSubtreeIfNeeded()
            XCTAssertEqual(left.textView.longLineDisplayWidth, .showAll)
            XCTAssertEqual(right.textView.longLineDisplayWidth, .showAll)
            XCTAssertFalse(left.textView.truncatesLongLines)
            XCTAssertTrue(left.textView.wrapsLines)
            for marker in ["shared tail", "shared middle", "shared last"] {
                XCTAssertEqual(try y(left, matching: marker), try y(right, matching: marker), accuracy: 0.5)
            }
            XCTAssertEqual(try Data(contentsOf: file), Data(new.utf8))
        }
    }

    func testSplitGeometryMatrixAcrossHistoricalLiveSourcesHardBreaksAndSettings() async throws {
        let settings = AppSettings.shared
        let originalWrap = settings.editorWrapMode, originalWidth = settings.longLineDisplayWidth
        let originalFontSize = settings.editorFontSize
        defer {
            settings.editorWrapMode = originalWrap
            settings.longLineDisplayWidth = originalWidth
            settings.editorFontSize = originalFontSize
        }
        let preferences = try isolatedPreferences()
        for ending in ["\n", "\r\n"] {
            let root = try repository()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("matrix.txt")
            let oldWide = String(repeating: "old\t日本語 e\u{0301} שלום ", count: 300)
            let newWide = String(repeating: "new\t中文 👩🏽‍💻 ", count: 300)
            let markers = ["shared alpha", "shared beta", "shared gamma"]
            let old = [oldWide + "\rseparator\u{2028}tail", markers[0],
                       "removed\rpart\u{2028}tail", markers[1], "short old", markers[2]]
                .joined(separator: ending) + ending
            let new = ["short replacement", markers[0], markers[1],
                       newWide + "\rnew separator", markers[2]].joined(separator: ending) + ending
            try Data(old.utf8).write(to: file)
            func git(_ args: [String]) throws -> String {
                let result = GitCommandExecution.run(args, in: root.path)
                guard result.status == 0 else { throw WorkspaceError.notFound }
                return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try git(["add", "."])
            try git(["commit", "-qm", "base"])
            let base = try git(["rev-parse", "HEAD"])
            try Data(new.utf8).write(to: file)
            for kind in 0..<4 {
                let source: DiffTab.Source
                switch kind {
                case 0: source = .worktree
                case 1: source = .revisionWorktree(hash: base)
                case 2:
                    _ = try git(["add", "."])
                    source = .staged
                default:
                    _ = try git(["commit", "-qm", "changed"])
                    source = .commit(hash: try git(["rev-parse", "HEAD"]), parent: base, status: "M")
                }
                preferences.diffStyle = .split
                settings.editorWrapMode = .all
                let diff = DiffTab(repoRoot: root.path, path: "matrix.txt", source: source,
                                   untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                                   workspaceIdentity: nil, preferences: preferences)
                defer { diff.retireContent() }
                try await wait {
                    diff.canPresentNativeContent && (source != .worktree || diff.editableBaseline != nil)
                }
                let surface = diff.mountNativeSurface()
                let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 820, height: 340),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = surface
                defer { window.contentView = nil; window.close() }
                func y(_ pane: DiffCodePaneView, needle: String) throws -> CGFloat {
                    let editor = pane.textView
                    let offset = (editor.string as NSString).range(of: needle).location
                    XCTAssertNotEqual(offset, NSNotFound)
                    let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1),
                                                          in: editor.nativeContentManager))
                    editor.nativeLayoutManager.ensureLayout(for: range)
                    let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(for: range.location))
                    return fragment.layoutFragmentFrame.minY + editor.textContainerInset.height
                }
                for (wrap, width) in [(true, LongLineDisplayWidth.compact), (false, .compact),
                                      (true, .standard), (false, .standard), (true, .expanded),
                                      (false, .expanded), (true, .showAll), (false, .showAll)] {
                    settings.editorWrapMode = wrap ? .all : .off
                    settings.longLineDisplayWidth = width
                    for (size, appearance, windowWidth) in [
                        (12.0, NSAppearance.Name.aqua, 520.0), (18.0, .darkAqua, 880.0)
                    ] {
                        settings.editorFontSize = size
                        window.appearance = NSAppearance(named: appearance)
                        window.setContentSize(NSSize(width: windowWidth, height: 340))
                        surface.render()
                        surface.layoutSubtreeIfNeeded()
                        let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }
                            .filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
                        XCTAssertEqual(panes.count, 2)
                        let left = try XCTUnwrap(panes.first), right = try XCTUnwrap(panes.last)
                        let context = "\(source) ending=\(ending.utf8.count) wrap=\(wrap) width=\(width) font=\(size)"
                        XCTAssertEqual(left.textView.wrapsAtViewport, wrap, context)
                        XCTAssertEqual(right.textView.wrapsAtViewport, wrap, context)
                        for marker in markers {
                            XCTAssertEqual(try y(left, needle: marker), try y(right, needle: marker),
                                           accuracy: 0.5, "\(context): \(marker)")
                        }
                        XCTAssertEqual(left.textView.frame.height, right.textView.frame.height, accuracy: 1, context)
                    }
                }
                XCTAssertEqual(try Data(contentsOf: file), Data(new.utf8))
            }
        }
    }

    func testDiffShortDocumentsDoNotExposePhantomHorizontalScroll() {
        for mode in [DiffCodePaneView.Mode.review, .edit] {
            let pane = DiffCodePaneView(mode: mode, gutterLayout: .single)
            let window = NSWindow(
                contentRect: NSRect(x: -900, y: -900, width: 720, height: 300),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = pane
            defer { window.close() }
            window.orderFront(nil)
            let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            pane.applyTypography(
                font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                textColor: .textColor
            )
            let shortContent = String(repeating: "ASCII only ", count: 6) + "\n中文 👋\n"
            if mode == .review {
                pane.setReviewDocument(NSAttributedString(string: shortContent),
                                       decorations: .empty)
            } else {
                pane.setEditBufferText(shortContent)
            }
            pane.layoutSubtreeIfNeeded()
            let scroll = pane.scrollView
            let visible = scroll.contentView.bounds
            XCTAssertEqual(pane.textView.frame.width, visible.width, accuracy: 1,
                           "Both review and edit modes must not invent horizontal content width")
            XCTAssertEqual(
                scroll.contentView.constrainBoundsRect(NSRect(
                    x: 500, y: 0, width: visible.width, height: visible.height
                )).minX,
                0, accuracy: 1
            )
        }
    }

    func testNativeDiffRendersRowsThroughTransparentTextSurface() throws {
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -900, y: -900, width: 680, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.appearance = NSAppearance(named: .aqua)
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        let document = DiffComputation.compute(
            oldText: "old value\nshared value\n", newText: "new value\nshared value\n"
        ).unified
        pane.setReviewDocument(NSAttributedString(string: document.text),
                               decorations: .review(document))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(document.rows.contains { $0.kind == .removed })
        XCTAssertTrue(document.rows.contains { $0.kind == .added })
        XCTAssertFalse(pane.textView.drawsBackground,
                       "Native text must not paint over the diff's row tints and word emphasis")
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        let scheme = DiffColorScheme.current(dark: false)
        func near(_ color: NSColor, _ expected: NSColor) -> Bool {
            guard let b = expected.usingColorSpace(.sRGB) else { return false }
            return abs(color.redComponent - b.redComponent) < 0.06
                && abs(color.greenComponent - b.greenComponent) < 0.06
                && abs(color.blueComponent - b.blueComponent) < 0.06
        }
        let body = sRGBColumn(bitmap, x: bitmap.pixelsWide - 50)
        XCTAssertTrue(body.contains { near($0, scheme.addedRow) },
                      "Added rows must paint their green tint across the code canvas")
        XCTAssertTrue(body.contains { near($0, scheme.removedRow) },
                      "Removed rows must paint their red tint across the code canvas")
        let gutter = sRGBColumn(bitmap, x: Int(5 * CGFloat(bitmap.pixelsWide) / pane.bounds.width))
        XCTAssertTrue(gutter.contains { near($0, scheme.addedRow) })
        XCTAssertTrue(gutter.contains { near($0, scheme.removedRow) })
    }

    func testSplitAndUnifiedDiffRowTintsAndWordHighlightsReachPixelsInBothThemes() throws {
        let compared = DiffComputation.compute(
            oldText: "header\u{2028}continued 😀\r\n😀 old value\r\n😀 old name\r\nfooter\n",
            newText: "header\u{2028}continued 😀\r\n😀 new value\r\n😀 new name\r\nfooter\n"
        )
        for dark in [false, true] {
            let scheme = DiffColorScheme.current(dark: dark)
            let cases: [(DiffSideDocument, DiffGutterLayout, [NSColor], [NSColor])] = [
                (compared.unified, .single, [scheme.addedRow, scheme.removedRow], [scheme.addedEmphasis, scheme.removedEmphasis]),
                (compared.splitLeft, .oldOnly, [scheme.removedRow], [scheme.removedEmphasis]),
                (compared.splitRight, .newOnly, [scheme.addedRow], [scheme.addedEmphasis]),
            ]
            for (document, layout, requiredTints, requiredEmphasis) in cases {
                let pane = DiffCodePaneView(mode: .review, gutterLayout: layout)
                let window = NSWindow(
                    contentRect: NSRect(x: -920, y: -920, width: 690, height: 300),
                    styleMask: [.titled], backing: .buffered, defer: false
                )
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = pane
                window.orderFront(nil)
                let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                let paragraphStyle = DiffTypography.paragraphStyle(for: font)
                let textColor = Theme.terminal(dark: dark).foregroundNSColor
                pane.applyTypography(font: font, paragraphStyle: paragraphStyle,
                                     textColor: textColor)
                pane.setReviewDocument(NSAttributedString(string: document.text, attributes: [
                    .font: font, .foregroundColor: textColor, .paragraphStyle: paragraphStyle,
                ]), decorations: .review(document))
                pane.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                    .retagging(with: .sRGB))
                pane.cacheDisplay(in: pane.bounds, to: bitmap)
                let scale = CGFloat(bitmap.pixelsWide) / pane.bounds.width
                let colors = sRGBColumn(bitmap, x: Int(5 * scale))
                let observedPalette = Array(Set(colors.map {
                    String(format: "%.3f,%.3f,%.3f",
                           $0.redComponent, $0.greenComponent, $0.blueComponent)
                })).sorted()
                // Compare bitmap channels and theme colors in the same sRGB
                // space. Do not reinterpret sampled channels as display RGB.
                let background = try XCTUnwrap(scheme.background.usingColorSpace(.sRGB))
                func matches(_ pixel: NSColor, _ expected: NSColor) -> Bool {
                    abs(pixel.redComponent - expected.redComponent) < 0.04
                        && abs(pixel.greenComponent - expected.greenComponent) < 0.04
                        && abs(pixel.blueComponent - expected.blueComponent) < 0.04
                }
                let body = sRGBColumn(bitmap, x: bitmap.pixelsWide - 50)
                for tint in requiredTints {
                    let expected = try XCTUnwrap(tint.usingColorSpace(.sRGB))
                    XCTAssertGreaterThan(body.filter { matches($0, expected) }.count, 8,
                                         "Changed rows must fill the code canvas, dark=\(dark), layout=\(layout)")
                }
                XCTAssertGreaterThan(body.filter { matches($0, background) }.count, 8,
                                     "Unchanged rows keep the theme background")
                let start = Int((pane.scrollView.frame.minX + 2) * scale)
                let end = Int((pane.scrollView.frame.minX + 76) * scale)
                let glyphArea = (start..<end).flatMap { sRGBColumn(bitmap, x: $0) }
                let rendered = pane.textView.string as NSString
                let decorations = pane.decorations
                for (index, row) in decorations.rows.enumerated() where !row.emphasis.isEmpty {
                    let words = row.emphasis.map {
                        rendered.substring(with: NSRange(location: decorations.lineStartOffsets[index] + $0.location,
                                                         length: $0.length))
                    }
                    XCTAssertEqual(words, [row.kind == .added ? "new" : "old"])
                }
                for emphasis in requiredEmphasis {
                    let color = try XCTUnwrap(emphasis.usingColorSpace(.sRGB))
                    XCTAssertGreaterThan(glyphArea.filter { matches($0, color) }.count, 8,
                                         "Word-level emphasis must remain visible on the canvas")
                }
                let backgroundGreen = background.greenComponent - background.redComponent
                let backgroundBlue = background.blueComponent - background.redComponent
                for tint in requiredTints {
                    let expected = try XCTUnwrap(tint.usingColorSpace(.sRGB))
                    let expectedGreen = expected.greenComponent - expected.redComponent - backgroundGreen
                    let expectedBlue = expected.blueComponent - expected.redComponent - backgroundBlue
                    let expectedMagnitude = hypot(expectedGreen, expectedBlue)
                    XCTAssertGreaterThan(expectedMagnitude, 0.01)
                    let matching = colors.filter { sample in
                        let green = sample.greenComponent - sample.redComponent - backgroundGreen
                        let blue = sample.blueComponent - sample.redComponent - backgroundBlue
                        let magnitude = hypot(green, blue)
                        guard magnitude >= expectedMagnitude * 0.6 else { return false }
                        return (green * expectedGreen + blue * expectedBlue)
                            / (magnitude * expectedMagnitude) > 0.9
                    }.count
                    XCTAssertGreaterThan(matching, 8,
                                         "Native \(layout) diff tint must reach pixels, dark=\(dark); appearance=\(pane.effectiveAppearance.name.rawValue); expectedRGB=\(expected); sampledRGB=\(observedPalette.prefix(24))")
                }
                window.close()
            }
        }
    }

    func testChangeMarkersShareHorizontalPixelsThroughReviewAndEdit() throws {
        let old = "old value\nshared\n", current = "new value\nshared\n"
        let core = DiffCore.compute(oldText: old, newText: current)
        let comparison = DiffComputation.build(core: core, revealedLines: [])
        let cases: [(DiffSideDocument?, DiffGutterLayout)] = [
            (comparison.unified, .single), (comparison.splitLeft, .oldOnly),
            (comparison.splitRight, .newOnly), (nil, .single),
        ]
        for dark in [false, true] {
            let font = NSFont.monospacedSystemFont(ofSize: dark ? 17 : 13, weight: .regular)
            for (document, layout) in cases {
                let pane = DiffCodePaneView(mode: document == nil ? .edit : .review, gutterLayout: layout)
                let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 400, height: 140),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = pane
                defer { pane.retireNativeDocument(); window.close() }
                pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                     textColor: .textColor)
                if let document {
                    pane.setReviewDocument(NSAttributedString(string: document.text),
                                           decorations: .review(document))
                } else {
                    pane.setEditBufferText(current)
                    pane.setEditingFolds([], baseDecorations: .edit(
                        state: comparison.editState, lineCount: core.newLines.count, ghostBlocks: [
                            .fixture(anchorLine: 0, firstOldLine: 1, lines: ["old value"])
                        ]), revision: 1)
                }
                pane.layoutSubtreeIfNeeded()
                pane.scrollView.layoutSubtreeIfNeeded()
                pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
                let gutter = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffGutterView }.first)
                let clip = pane.scrollView.contentView
                var rows = DiffRowGeometry.visibleRows(textView: pane.textView, decorations: pane.decorations)
                    .compactMap { row -> (added: Bool, frame: CGRect)? in
                        guard !row.isContinuation, pane.decorations.rows.indices.contains(row.index) else { return nil }
                        let kind = pane.decorations.rows[row.index].kind
                        guard kind == .added || kind == .removed else { return nil }
                        return (kind == .added, row.frame.offsetBy(dx: 0, dy: -clip.bounds.minY))
                    }
                if document == nil {
                    // The leading deletion occupies the row immediately before the first live row.
                    let firstLive = try XCTUnwrap(rows.first?.frame)
                    rows.append((false, firstLive.offsetBy(dx: 0, dy: -firstLive.height)))
                }
                XCTAssertEqual(rows.count, layout == .single ? 2 : 1)

                for scale in [1, 2] {
                    let b = gutter.bounds
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: Int(b.width) * scale, pixelsHigh: Int(b.height) * scale,
                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    let graphic = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
                    NSGraphicsContext.saveGraphicsState()
                    graphic.cgContext.translateBy(x: 0, y: CGFloat(bitmap.pixelsHigh))
                    graphic.cgContext.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: graphic.cgContext, flipped: true)
                    gutter.draw(b)
                    NSGraphicsContext.restoreGraphicsState()

                    if layout == .single, document != nil, !dark, scale == 2 {
                        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        let witness = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                        witness.name = "Native unified plus-minus gutter"
                        witness.lifetime = .keepAlways
                        add(witness)
                    }
                    for (added, frame) in rows {
                        var columns: Set<Int> = [], lines: Set<Int> = []
                        for y in max(0, Int(ceil(frame.minY * CGFloat(scale))))..<min(bitmap.pixelsHigh, Int(floor(frame.maxY * CGFloat(scale)))) {
                            guard let canvas = bitmap.colorAt(x: bitmap.pixelsWide - 1, y: y) else { continue }
                            for x in (bitmap.pixelsWide - 13 * scale)..<(bitmap.pixelsWide - scale) {
                                guard let pixel = bitmap.colorAt(x: x, y: y) else { continue }
                                if max(abs(pixel.redComponent - canvas.redComponent),
                                       abs(pixel.greenComponent - canvas.greenComponent),
                                       abs(pixel.blueComponent - canvas.blueComponent)) > 0.05 {
                                    columns.insert(x)
                                    lines.insert(y)
                                }
                            }
                        }
                        let context = "\(layout) \(document == nil ? "Edit" : "Review") \(scale)x "
                            + "\(dark ? "dark" : "light") \(added ? "+" : "−")"
                        let left = try XCTUnwrap(columns.min(), context), right = try XCTUnwrap(columns.max(), context)
                        let top = try XCTUnwrap(lines.min(), context), bottom = try XCTUnwrap(lines.max(), context)
                        XCTAssertEqual(right - left + 1, 7 * scale, context)
                        XCTAssertEqual(bottom - top + 1, (added ? 7 : 1) * scale, context)
                        XCTAssertEqual(CGFloat(left + right + 1) / 2,
                                       (b.width - 7) * CGFloat(scale), accuracy: 0.5, context)
                        XCTAssertEqual(CGFloat(top + bottom + 1) / 2,
                                       frame.midY * CGFloat(scale), accuracy: 0.5, context)
                    }
                }
            }
        }
    }

    func testLongLeadingDeletionRemainsVisibleAtTopOfEditableDiff() throws {
        let old = (0..<500).map { "removed line \($0)\n" }.joined() + "survivor\n"
            + (0..<500).map { "trailing removed line \($0)\n" }.joined()
        let current = "survivor\n"
        let core = DiffCore.compute(oldText: old, newText: current)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -920, y: -920, width: 680, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(current)
        pane.decorations = .edit(
            state: state, lineCount: 1,
            ghostBlocks: DiffDecorations.GhostBlock.fixture(state.ghosts, original: old)
        )
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        let dark = pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let expected = try XCTUnwrap(DiffColorScheme.current(dark: dark).removedRow.usingColorSpace(.sRGB))
        let matching = sRGBColumn(bitmap, x: bitmap.pixelsWide - 50).reduce(0) { count, color in
            let isRemoval = abs((color.greenComponent - color.redComponent)
                - (expected.greenComponent - expected.redComponent)) < 0.03
                && abs((color.blueComponent - color.redComponent)
                    - (expected.blueComponent - expected.redComponent)) < 0.03
            return count + (isRemoval ? 1 : 0)
        }
        XCTAssertGreaterThan(matching, 8,
                             "Removed lines cannot become blank space when their anchor is below the viewport")
        pane.setVerticalScrollOffset(2_000)
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let scrolled = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: scrolled)
        let middle = sRGBColumn(scrolled, x: scrolled.pixelsWide - 50).filter { color in
            abs((color.greenComponent - color.redComponent)
                - (expected.greenComponent - expected.redComponent)) < 0.03
                && abs((color.blueComponent - color.redComponent)
                    - (expected.blueComponent - expected.redComponent)) < 0.03
        }.count
        XCTAssertGreaterThan(middle, 8, "Removed rows must stay visible while scrolling inside a ghost block")
        pane.setVerticalScrollOffset(10_000)
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let trailing = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: trailing)
        let lastBlock = sRGBColumn(trailing, x: trailing.pixelsWide - 50).filter { color in
            abs((color.greenComponent - color.redComponent)
                - (expected.greenComponent - expected.redComponent)) < 0.03
                && abs((color.blueComponent - color.redComponent)
                    - (expected.blueComponent - expected.redComponent)) < 0.03
        }.count
        XCTAssertGreaterThan(lastBlock, 8,
                             "Deep scrolling must locate the next virtual deletion block")
    }

    func testHundredThousandGitLFRowsReuseNativeIndexButPreserveOtherSeparators() {
        let view = DiffTextView()
        let source = (0..<100_000).map { "let row\($0) = \($0)\n" }.joined()
        view.string = source
        let started = CFAbsoluteTimeGetCurrent()
        view.resetLiveGitLineIndex()
        let initialMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        print("P3_GIT_LF_INDEX_100K cold_ms=\(initialMs)")
        XCTAssertLessThan(initialMs, 25,
                          "Pure LF must reuse the native paragraph index, not rescan 100K rows")
        XCTAssertEqual(view.liveGitSourceLineCount, 100_000)
        let expected = NativeTextLineIndex(gitLF: source)
        for row in [0, 1, 29_999, 50_000, 99_999, 100_000] {
            XCTAssertEqual(view.liveGitOffset(forLine: row), expected.offset(atLine: row))
        }

        // CRLF has the same native/Git LF boundaries, including Unicode content.
        let crlf = String(repeating: "中文👋\r\n", count: 100_000)
        view.string = crlf
        view.resetLiveGitLineIndex()
        let crlfExpected = NativeTextLineIndex(gitLF: crlf)
        for row in [0, 1, 50_000, 99_999, 100_000] {
            XCTAssertEqual(view.liveGitOffset(forLine: row), crlfExpected.offset(atLine: row))
            XCTAssertEqual(view.lineNumber(atUTF16Offset: crlfExpected.offset(atLine: row)),
                           row + 1)
        }

        // Bare CR and Unicode separators belong to native paragraphs, not Git LF.
        let mixed = "a\rb\r\nc\u{2028}d\n猫"
        view.string = mixed
        view.resetLiveGitLineIndex()
        let mixedIndex = NativeTextLineIndex(gitLF: mixed)
        for offset in 0...mixed.utf16.count {
            XCTAssertEqual(view.liveGitLine(atUTF16: offset), mixedIndex.row(at: offset))
        }

        // Both snapshots must continue to track genuine source edits independently.
        view.string = source
        view.resetLiveGitLineIndex()
        let edit = NSRange(location: 0, length: 0)
        view.textStorage?.replaceCharacters(in: edit, with: "插入\n")
        XCTAssertNotNil(view.adjustLiveFoldSource(in: edit, replacement: "插入\n"))
        let updated = NativeTextLineIndex(gitLF: view.string)
        for row in [0, 1, 2, 50_000, 100_000] {
            XCTAssertEqual(view.liveGitOffset(forLine: row), updated.offset(atLine: row))
        }
    }

    func testHundredThousandLineFoldedColdScrollbarJumpsKeepSourceAndExtentAligned() {
        let count = 100_000
        let source = (0..<count).map { "let row\($0) = \($0)" }.joined(separator: "\n")
        let starts = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let folds = stride(from: 50, to: count - 200, by: 200).map { start in
            let hidden = start..<(start + 120)
            return DiffEditFold(range: hidden,
                                separator: DiffCollapsedRun(baselineRange: hidden,
                                                            direction: .both))
        }
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 800, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: starts.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        let visibleLines = count - folds.reduce(0) { $0 + $1.range.count - 1 }
        let originalHeight = pane.textView.frame.height
        let originalKnob = pane.scrollView.verticalScroller?.knobProportion
        XCTAssertEqual(originalHeight, CGFloat(visibleLines) * rowHeight, accuracy: rowHeight)

        let targets = [75_220, 23_220, 92_220, 1_220, 55_220, 30_220, 80_220,
                       9_220, 61_220, 43_220, 95_220, 3_220, 70_220, 11_220,
                       99_220, 21_220, 86_220]
        var durations: [Double] = []
        for target in targets {
            let hiddenBefore = folds.reduce(0) { count, fold in
                count + (fold.range.upperBound <= target ? fold.range.count - 1 : 0)
            }
            let start = CFAbsoluteTimeGetCurrent()
            pane.setVerticalScrollOffset(CGFloat(target - hiddenBefore) * rowHeight)
            let viewport = pane.scrollView.contentView.bounds
            let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                      decorations: pane.decorations)
            durations.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertTrue(visible.contains { $0.index == target && $0.frame.intersects(viewport) },
                          "Cold folded scrollbar jump must show actual source row \(target)")
            XCTAssertEqual(pane.textView.frame.height, originalHeight, accuracy: rowHeight)
            XCTAssertEqual(pane.scrollView.verticalScroller?.knobProportion ?? -1,
                           originalKnob ?? -1, accuracy: 0.001)
        }
        durations.sort()
        print("AUDIT_T1_100K_FOLDED_COLD_JUMPS tested=\(durations.count) median=\(durations[8]) p95=\(durations[15]) worst=\(durations[16])")
        XCTAssertEqual(pane.textView.string, source)

        // Use a fresh TextKit owner for the edit case: visiting 17 other
        // source rows first would prewarm the paragraph cache and mask a bad
        // stale-snapshot offset in the first native jump after editing.
        let editedPane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let editedWindow = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 800, height: 330),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        editedWindow.isReleasedWhenClosed = false
        defer { editedWindow.close() }
        editedWindow.contentView = editedPane
        editedWindow.orderFront(nil)
        editedPane.applyTypography(font: font,
                                   paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                   textColor: .textColor)
        editedPane.setEditBufferText(source)
        editedPane.setEditingFolds(
            folds,
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: starts.count, ghostBlocks: []),
            revision: 1
        )
        editedPane.layoutSubtreeIfNeeded()
        // An in-line edit moves every later source offset but leaves the
        // last published Diff snapshot in place until background recompute.
        let prefix = String(repeating: "inserted", count: 1_000)
        let insertion = NSRange(location: 0, length: 0)
        editedPane.textView.textStorage?.replaceCharacters(in: insertion, with: prefix)
        editedPane.applyLiveNativeEdit(previousRange: insertion, replacement: prefix)
        // A later presentation-only revision can still carry the previously
        // published Diff offsets; it must never replace the live text index.
        editedPane.setEditingFolds(
            folds,
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: starts.count, ghostBlocks: []),
            revision: 2
        )
        let editedTarget = 48_220
        XCTAssertEqual(editedPane.textView.liveGitOffset(forLine: editedTarget),
                       starts[editedTarget] + prefix.utf16.count)
        let editedHidden = folds.reduce(0) { count, fold in
            count + (fold.range.upperBound <= editedTarget ? fold.range.count - 1 : 0)
        }
        editedPane.setVerticalScrollOffset(CGFloat(editedTarget - editedHidden) * rowHeight)
        let editedViewport = editedPane.scrollView.contentView.bounds
        let editedRows = DiffRowGeometry.visibleRows(textView: editedPane.textView,
                                                     decorations: editedPane.decorations)
        XCTAssertTrue(editedRows.contains {
            $0.index == editedTarget && $0.frame.intersects(editedViewport)
        }, "First folded scrollbar jump after an in-line edit must use live source offsets")
        var literalVisibleText = ""
        if let range = editedPane.textView.nativeLayoutManager
            .textViewportLayoutController.viewportRange {
            editedPane.textView.nativeLayoutManager.enumerateTextLayoutFragments(in: range) {
                fragment in
                if fragment.layoutFragmentFrame.intersects(editedViewport),
                   let paragraph = fragment.textElement as? NSTextParagraph {
                    literalVisibleText += paragraph.attributedString.string
                }
                return true
            }
        }
        XCTAssertTrue(literalVisibleText.contains("let row\(editedTarget) = \(editedTarget)"),
                      "Actual native glyph text must match the scrolled-to source line")
        XCTAssertEqual(editedPane.textView.string, prefix + source)
    }

    func testHundredThousandLineFoldedGhostsKeepColdScrollGeometryConsistent() {
        let count = 100_000
        let text = (0..<count).map { "row \($0)" }.joined(separator: "\n")
        let starts = DiffLineSplitter.lines(of: text).lines.map(\.utf16Range.location)
        let folds = stride(from: 50, to: count - 200, by: 200).map { start in
            let hidden = start..<(start + 120)
            return DiffEditFold(range: hidden,
                                separator: DiffCollapsedRun(baselineRange: hidden,
                                                            direction: .both))
        }
        let ghosts = stride(from: 10, to: count, by: 200).map { anchor in
            DiffDecorations.GhostBlock.fixture(anchorLine: anchor, firstOldLine: anchor,
                                       lines: ["deleted \(anchor)"])
        }
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 800, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(text)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: count, ghostBlocks: ghosts),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        let sourceRows = count - folds.reduce(0) { $0 + $1.range.count - 1 }
        let expectedHeight = CGFloat(sourceRows + ghosts.count) * rowHeight
        XCTAssertEqual(pane.textView.frame.height, expectedHeight, accuracy: rowHeight)
        let initialKnob = pane.scrollView.verticalScroller?.knobProportion

        let targets = [75_220, 23_220, 92_220, 1_220, 55_220, 30_220, 80_220,
                       9_220, 61_220, 43_220, 95_220, 3_220, 70_220, 11_220,
                       99_220, 21_220, 86_220]
        var times: [Double] = []
        for target in targets {
            let hidden = folds.reduce(0) {
                $0 + ($1.range.upperBound <= target ? $1.range.count - 1 : 0)
            }
            let deleted = ghosts.reduce(0) {
                $0 + ($1.anchorLine <= target ? $1.lineCount : 0)
            }
            let start = CFAbsoluteTimeGetCurrent()
            pane.setVerticalScrollOffset(CGFloat(target - hidden + deleted) * rowHeight)
            let viewport = pane.scrollView.contentView.bounds
            let rows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                   decorations: pane.decorations)
            times.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertTrue(rows.contains { $0.index == target && $0.frame.intersects(viewport) },
                          "Folded scroll must preserve the real source row with ghost blocks")
            XCTAssertEqual(pane.textView.frame.height, expectedHeight, accuracy: rowHeight)
            XCTAssertEqual(pane.scrollView.verticalScroller?.knobProportion ?? -1,
                           initialKnob ?? -1, accuracy: 0.001)
        }
        times.sort()
        print("AUDIT_T1_100K_FOLDED_GHOST_JUMPS blocks=\(ghosts.count) median=\(times[8]) p95=\(times[15]) worst=\(times[16])")
        XCTAssertEqual(pane.textView.string, text)
    }

    func testHundredThousandLineStructuralInputKeepsFoldGhostAndSourceAligned() {
        let count = 100_000
        let source = (0..<count).map { "row \($0)" }.joined(separator: "\n")
        let starts = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let folds = stride(from: 50, to: count - 200, by: 200).map { start in
            DiffEditFold(range: start..<(start + 120),
                         separator: DiffCollapsedRun(baselineRange: start..<(start + 120),
                                                     direction: .both))
        }
        let ghosts = stride(from: 10, to: count, by: 200).map { anchor in
            DiffDecorations.GhostBlock.fixture(anchorLine: anchor, firstOldLine: anchor,
                                       lines: ["deleted \(anchor)"])
        }
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 800, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            folds, baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: starts.count, ghostBlocks: ghosts),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        pane.textView.isEditable = true
        var callbackTimes: [Double] = []
        pane.textView.onCharacterEdit = { [weak pane] range, replacement, _ in
            let start = CFAbsoluteTimeGetCurrent()
            pane?.applyLiveNativeEdit(previousRange: range, replacement: replacement)
            callbackTimes.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
        }
        for (position, row) in [("start", 0), ("middle", 50_000), ("end", 99_990)] {
            var times: [Double] = []
            callbackTimes.removeAll()
            for _ in 0..<30 {
                guard let offset = pane.textView.liveGitOffset(forLine: row) else {
                    XCTFail("Missing live Git source row")
                    return
                }
                let start = CFAbsoluteTimeGetCurrent()
                pane.textView.insertText("👋\n", replacementRange: NSRange(location: offset, length: 0))
                times.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                XCTAssertEqual(pane.textView.liveGitSourceLineCount, count + 1)
                XCTAssertEqual(pane.decorations.rows.count, count + 1)
                if let ghost = ghosts.first(where: { $0.anchorLine >= row }) {
                    XCTAssertNotNil(pane.decorations.ghostsByAnchor[ghost.anchorLine + 1])
                }
                if let fold = folds.first(where: { $0.range.lowerBound >= row }) {
                    XCTAssertTrue(pane.textView.editingFolds.contains {
                        $0.range.lowerBound == fold.range.lowerBound + 1
                    })
                }
                pane.textView.insertText("", replacementRange: NSRange(location: offset, length: 3))
                XCTAssertEqual(pane.textView.liveGitSourceLineCount, count)
                XCTAssertEqual(pane.decorations.rows.count, count)
                XCTAssertEqual(pane.textView.editingFolds, folds)
                XCTAssertEqual(pane.decorations.ghostsByAnchor.keys.sorted(),
                               ghosts.map(\.anchorLine))
            }
            times.sort()
            callbackTimes.sort()
            print("AUDIT_T1_100K_FOLDED_GHOST_STRUCTURAL_INPUT position=\(position) samples=30 median=\(times[15]) p95=\(times[28]) worst=\(times[29]) callbackP95=\(callbackTimes[callbackTimes.count * 95 / 100 - 1])")
            XCTAssertLessThanOrEqual(times[28], 32, "100,000-row folded structural input at \(position) must meet the P95 budget")
        }
        XCTAssertEqual(pane.textView.string, source)
    }

    func testFoldedNativeDiffScrollbarHasCompleteHeightBeforeDeepScrolling() throws {
        var lines = (0..<24_000).map { "let row\($0) = \($0)\n" }
        let original = lines.joined()
        for index in stride(from: 120, to: lines.count, by: 200) {
            lines[index] = "let row\(index) = -1\n"
        }
        let changed = lines.joined()
        let core = DiffCore.compute(oldText: original, newText: changed)
        let computation = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: computation.unified,
                                             lineCount: core.newLines.count)
        let offsets = core.newLines.map(\.utf16Range.location)
        let ghosts = DiffDecorations.GhostBlock.fixture(computation.editState.ghosts, original: original)
        XCTAssertGreaterThan(folds.count, 50)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 800, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(changed)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(state: computation.editState,
                                   lineCount: offsets.count, ghostBlocks: ghosts),
            revision: 1
        )
        let visibleSourceRows = core.newLines.count - folds.reduce(0) {
            $0 + max(0, $1.range.count - 1)
        }
        let expected = CGFloat(visibleSourceRows + ghosts.reduce(0) { $0 + $1.lineCount })
            * rowHeight
        pane.layoutSubtreeIfNeeded()
        // Verify a fresh native viewport without warming its paragraph cache
        // through explicit source-row navigation first.
        let firstSourceRow = 12_120
        let foldedBeforeFirst = folds.filter { $0.range.upperBound <= firstSourceRow }.reduce(0) {
            $0 + max(0, $1.range.count - 1)
        }
        let ghostsBeforeFirst = ghosts.filter { $0.anchorLine <= firstSourceRow }.reduce(0) {
            $0 + $1.lineCount
        }
        pane.setVerticalScrollOffset(CGFloat(firstSourceRow - foldedBeforeFirst + ghostsBeforeFirst)
                                     * rowHeight)
        let coldRows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                   decorations: pane.decorations)
        XCTAssertTrue(coldRows.contains { $0.index == firstSourceRow &&
            $0.frame.intersects(pane.scrollView.contentView.bounds) },
            "First direct scrollbar jump must resolve native text without prior cache warming")
        let sourceTargets = [120, 12_120, 23_920, 5_120, 18_120, 2_120, 22_120,
                             9_120, 14_120, 7_120, 16_120, 1_120, 20_120, 3_120,
                             23_120, 10_120, 19_120]
        var sourceJumpTimes: [Double] = []
        for sourceRow in sourceTargets {
            let started = CFAbsoluteTimeGetCurrent()
            pane.scrollToRow(sourceRow)
            let rows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                   decorations: pane.decorations)
            let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
            let frame = rows.first { $0.index == sourceRow }?.frame
            XCTAssertNotNil(frame, "A folded source-row jump must show the requested real line")
            if let frame {
                XCTAssertTrue(frame.intersects(pane.scrollView.contentView.bounds))
            }
            sourceJumpTimes.append(elapsed)
        }
        sourceJumpTimes.sort()
        print("AUDIT_T1_FOLDED_SOURCE_JUMPS tested=17 median=\(sourceJumpTimes[8]) p95=\(sourceJumpTimes[15]) worst=\(sourceJumpTimes[16])")
        // These are 17 cold, nonadjacent jumps. The 32 ms P95 budget applies
        // to the separately measured 30-sample hot viewport geometry.
        for sourceRow in sourceTargets {
            let hidden = folds.filter { $0.range.upperBound <= sourceRow }.reduce(0) {
                $0 + max(0, $1.range.count - 1)
            }
            let deleted = ghosts.filter { $0.anchorLine <= sourceRow }.reduce(0) {
                $0 + $1.lineCount
            }
            let y = CGFloat(sourceRow - hidden + deleted) * rowHeight
            pane.setVerticalScrollOffset(y)
            let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                      decorations: pane.decorations)
            let hasTarget = visible.contains { $0.index == sourceRow &&
                $0.frame.intersects(pane.scrollView.contentView.bounds) }
            XCTAssertTrue(hasTarget,
                "Direct scrollbar navigation must show source row \(sourceRow) at y \(y)")
        }
        func height() -> CGFloat {
            pane.layoutSubtreeIfNeeded()
            pane.scrollView.layoutSubtreeIfNeeded()
            pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
            return pane.scrollView.documentView?.frame.height ?? 0
        }
        let initial = height()
        let initialKnob = pane.scrollView.verticalScroller?.knobProportion
        var samples: [CGFloat] = []
        for _ in 0..<8 {
            pane.setVerticalScrollOffset(1_000_000)
            samples.append(height())
            XCTAssertEqual(pane.scrollView.verticalScroller?.knobProportion ?? -1,
                           initialKnob ?? -1, accuracy: 0.001,
                           "Scrolling must not make the native scrollbar thumb shorter")
        }
        XCTAssertEqual(initial, expected, accuracy: rowHeight * 2,
                       "The native scroll range must already account for all folded and ghost rows")
        for sample in samples {
            XCTAssertEqual(sample, initial, accuracy: rowHeight,
                           "Deep scrolling may not resize the document and shrink the scrollbar")
        }
        let bottomRows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                     decorations: pane.decorations)
        XCTAssertTrue(bottomRows.contains { $0.index >= (folds.last?.range.lowerBound ?? Int.max) },
                      "The complete scroll track must reach the final visible Git source row")
        let originalStyle = pane.scrollView.scrollerStyle
        for style: NSScroller.Style in [.overlay, .legacy] {
            pane.scrollView.scrollerStyle = style
            pane.layoutSubtreeIfNeeded()
            pane.setVerticalScrollOffset(0)
            pane.setVerticalScrollOffset(1_000_000)
            let styledRows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                        decorations: pane.decorations)
            XCTAssertTrue(styledRows.contains {
                $0.index >= (folds.last?.range.lowerBound ?? Int.max)
            }, "Both native scroller styles must reach the final folded source row")
        }
        pane.scrollView.scrollerStyle = originalStyle
        let next = DiffComputation.build(core: core, revealedLines:
            try XCTUnwrap(computation.unified.rows.first(where: { $0.collapsed != nil })?.collapsed)
                .revealNext()
        )
        let expandedFolds = DiffEditFold.sourceFolds(in: next.unified, lineCount: core.newLines.count)
        pane.setEditingFolds(
            expandedFolds,
            baseDecorations: .edit(state: next.editState,
                                   lineCount: offsets.count, ghostBlocks: ghosts),
            revision: 2
        )
        pane.layoutSubtreeIfNeeded()
        let expandedRows = core.newLines.count - expandedFolds.reduce(0) {
            $0 + max(0, $1.range.count - 1)
        }
        let expandedHeight = CGFloat(expandedRows + ghosts.reduce(0) { $0 + $1.lineCount })
            * rowHeight
        XCTAssertEqual(try XCTUnwrap(pane.textView.overrideContentHeight),
                       expandedHeight, accuracy: rowHeight,
                       "An expanded fold must update the native height owner before layout")
        XCTAssertEqual(pane.textView.frame.height, expandedHeight, accuracy: rowHeight,
                       "Unfolding must update the full native scroll extent before scrolling")
        pane.setVerticalScrollOffset(1_000_000)
        let expandedBottom = DiffRowGeometry.visibleRows(textView: pane.textView,
            decorations: pane.decorations)
        XCTAssertTrue(expandedBottom.contains {
                $0.index >= (expandedFolds.last?.range.lowerBound ?? Int.max)
            }, "The expanded native scroll track must still reach the last visible source line")
        XCTAssertEqual(pane.textView.string, changed)
    }

    func testFoldedEditorUpdatesSourceOffsetsWithoutRevealingHiddenParagraphs() throws {
        let original = (0..<900).map { "line \($0)\n" }.joined()
        let changed = original.replacingOccurrences(of: "line 500\n", with: "changed 500\n")
        let core = DiffCore.compute(oldText: original, newText: changed)
        let projection = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: projection.unified,
                                             lineCount: core.newLines.count)
        let offsets = core.newLines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -940, y: -940, width: 760, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(changed)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(state: projection.editState,
                                   lineCount: offsets.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        let firstHeight = pane.textView.frame.height
        XCTAssertEqual(firstHeight,
                       max(try XCTUnwrap(pane.textView.overrideContentHeight),
                           pane.scrollView.contentView.bounds.height), accuracy: 1,
                       "A pinned document must fill its viewport before the first edit")
        let edited = changed.replacingOccurrences(of: "changed 500\n",
                                                   with: "changed LARGER 500\n")
        pane.textView.textStorage?.replaceCharacters(
            in: NSRange(location: offsets[500], length: "changed 500".utf16.count),
            with: "changed LARGER 500"
        )
        let updatedCore = DiffCore.compute(oldText: original, newText: edited)
        let updatedProjection = DiffComputation.build(core: updatedCore, revealedLines: [])
        let updatedFolds = DiffEditFold.sourceFolds(in: updatedProjection.unified,
                                                    lineCount: updatedCore.newLines.count)
        XCTAssertEqual(updatedFolds.map(\.range), folds.map(\.range),
                       "Editing inside a changed line shifts UTF-16 offsets, not collapsed Git ranges")
        let nextOffsets = updatedCore.newLines.map(\.utf16Range.location)
        XCTAssertNotEqual(offsets.last, nextOffsets.last)
        pane.setEditingFolds(
            updatedFolds,
            baseDecorations: .edit(state: updatedProjection.editState,
                                   lineCount: nextOffsets.count, ghostBlocks: []),
            revision: 2
        )
        pane.layoutSubtreeIfNeeded()
        let layout = pane.textView.nativeLayoutManager
        layout.ensureLayout(for: layout.documentRange)
        var renderedParagraphs: [String] = []
        layout.enumerateTextLayoutFragments(in: layout.documentRange) { fragment in
            renderedParagraphs.append(
                (fragment.textElement as? NSTextParagraph)?.attributedString.string ?? ""
            )
            return true
        }
        XCTAssertTrue(renderedParagraphs.contains { $0.contains("changed LARGER 500") })
        XCTAssertFalse(renderedParagraphs.contains { $0 == "line 20\n" },
                       "Updating UTF-16 source offsets must not reveal a hidden paragraph")
        XCTAssertEqual(pane.textView.frame.height, firstHeight, accuracy: 1)
        pane.setVerticalScrollOffset(1_000_000)
        XCTAssertEqual(pane.textView.frame.height, firstHeight, accuracy: 1)
        XCTAssertEqual(pane.textView.string, edited)
    }

    func testNativeDiffSwitchingBetweenFullAndFoldedLayoutNeverLosesTheLastRow() throws {
        let original = (0..<2_000).map { "source \($0)\n" }.joined()
        let changed = original.replacingOccurrences(of: "source 1000\n", with: "changed 1000\n")
        let core = DiffCore.compute(oldText: original, newText: changed)
        let projection = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: projection.unified,
                                             lineCount: core.newLines.count)
        XCTAssertFalse(folds.isEmpty)
        let starts = core.newLines.map(\.utf16Range.location)
        let decorations = DiffDecorations.edit(state: projection.editState,
                                                lineCount: starts.count, ghostBlocks: [])
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 750, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let lineHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(changed)
        pane.setEditingFolds([],
                             baseDecorations: decorations, revision: 1)
        pane.layoutSubtreeIfNeeded()
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate)
        pane.setVerticalScrollOffset(1_000_000)
        XCTAssertTrue(DiffRowGeometry.visibleRows(textView: pane.textView,
            decorations: pane.decorations).contains { $0.index == starts.count - 1 })

        pane.setEditingFolds(folds,
                             baseDecorations: decorations, revision: 2)
        pane.layoutSubtreeIfNeeded()
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "Fixed Git LF geometry must remain active while context is folded")
        pane.setVerticalScrollOffset(1_000_000)
        XCTAssertTrue(DiffRowGeometry.visibleRows(textView: pane.textView,
            decorations: pane.decorations).contains {
                $0.index >= (folds.last?.range.lowerBound ?? Int.max)
            }, "Native folded viewport must still reach the last visible context")

        pane.setEditingFolds([],
                             baseDecorations: decorations, revision: 3)
        pane.layoutSubtreeIfNeeded()
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "Returning to full source must resume native fixed-fragment layout")
        XCTAssertEqual(pane.textView.frame.height, CGFloat(starts.count) * lineHeight,
                       accuracy: lineHeight)
        pane.setVerticalScrollOffset(1_000_000)
        XCTAssertTrue(DiffRowGeometry.visibleRows(textView: pane.textView,
            decorations: pane.decorations).contains { $0.index == starts.count - 1 })
        XCTAssertEqual(pane.textView.string, changed)
    }

    func testUnfoldedGitDiffScrollbarReachesEndWithoutHeightGrowth() throws {
        let source = (0..<5_000).map { "row \($0)\n" }.joined()
        let split = DiffLineSplitter.lines(of: source).lines
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 750, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: split.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        let initialHeight = pane.textView.frame.height
        pane.setVerticalScrollOffset(1_000_000)
        pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                   decorations: pane.decorations)
        XCTAssertEqual(initialHeight, CGFloat(split.count) * rowHeight, accuracy: rowHeight)
        XCTAssertTrue(visible.contains { $0.index >= split.count - 1 },
                      "An unfolded worktree diff must reach its last line on the first scroll")
        XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: rowHeight)

        let added = "inserted\n"
        pane.textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: added)
        let edited = added + source
        let next = DiffLineSplitter.lines(of: edited).lines
        let nextOffsets = next.map(\.utf16Range.location)
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: next.count, ghostBlocks: []),
            revision: 2
        )
        pane.layoutSubtreeIfNeeded()
        let revisedHeight = pane.textView.frame.height
        XCTAssertEqual(revisedHeight, initialHeight + rowHeight, accuracy: rowHeight,
                       "Adding a source line must update the complete scroll range")
        pane.setVerticalScrollOffset(1_000_000)
        pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        XCTAssertTrue(DiffRowGeometry.visibleRows(textView: pane.textView,
            decorations: pane.decorations).contains { $0.index >= next.count - 1 },
                      "Editing before the last line must not strand native content below the scrollbar")
        XCTAssertEqual(pane.textView.frame.height, revisedHeight, accuracy: rowHeight)
        XCTAssertEqual(pane.textView.string, edited)
    }

    func testHundredThousandLineUnfoldedViewportRowsAreNotEnumeratedFromDocumentStart() throws {
        let count = 100_000
        let source = String(repeating: "let value = 42\n", count: count)
        let offsets = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 790, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: offsets.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.frame.height, CGFloat(count) * rowHeight,
                       accuracy: rowHeight)
        pane.setVerticalScrollOffset(CGFloat(count - 16) * rowHeight)
        var costs = [Double]()
        for _ in 0..<12 {
            let start = CFAbsoluteTimeGetCurrent()
            let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                      decorations: pane.decorations)
            costs.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertTrue(visible.contains { $0.index >= count - 16 },
                          "Deep native text viewport must resolve its actual Git LF row")
        }
        costs.sort()
        print("AUDIT_T1_VISIBLE_INDEX lines=\(count) median=\(costs[6]) p95=\(costs[11])")
        XCTAssertLessThanOrEqual(costs[11], 32,
                                 "Viewport row lookup must be bounded by visible fragments, not the file prefix")
    }

    func testHundredThousandLineNativeDiffSeventeenFarJumpsKeepTextAndCaretHitCorrect() throws {
        let count = 100_000
        let source = (0..<count).map { String(format: "let row %05d\n", $0) }.joined()
        let offsets = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 790, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let height = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: offsets.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.frame.height, CGFloat(count) * height, accuracy: height)
        let targets = [0, 50_000, 99_999, 12_500, 87_500, 100, 75_000, 500, 62_500,
                       33_333, 91_666, 2_000, 81_818, 12, 99_990, 45_833, 99_999]
        var durations = [Double]()
        for row in targets {
            let start = CFAbsoluteTimeGetCurrent()
            pane.setVerticalScrollOffset(CGFloat(row) * height)
            let rendered = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                       decorations: pane.decorations)
            let matchingRow = rendered.first { $0.index == row }
            XCTAssertNotNil(matchingRow, "Native TextKit viewport must contain row \(row)")
            if let matchingRow {
                XCTAssertTrue(matchingRow.frame.intersects(pane.scrollView.contentView.bounds),
                              "Target row must really intersect native viewport")
            }
            let content = pane.textView.nativeContentManager
            let target = try XCTUnwrap(content.location(content.documentRange.location,
                                                        offsetBy: offsets[row]))
            let fragment = try XCTUnwrap(pane.textView.nativeLayoutManager.textLayoutFragment(for: target))
            let paragraph = try XCTUnwrap(fragment.textElement as? NSTextParagraph)
            XCTAssertTrue(paragraph.attributedString.string.hasPrefix(String(format: "let row %05d", row)))
            let local = CGPoint(x: 25, y: CGFloat(row) * height + height / 2)
            let screen = window.convertPoint(toScreen: pane.textView.convert(local, to: nil))
            let hitOffset = pane.textView.characterIndex(for: screen)
            XCTAssertEqual(pane.textView.liveGitLine(atUTF16: hitOffset), row,
                           "Native character hit testing must resolve its actual Git LF row")
            durations.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
        }
        durations.sort()
        print("AUDIT_T1_NATIVE_JUMPS lines=\(count) tested=\(targets.count) median=\(durations[8]) p95=\(durations[15]) worst=\(durations[16])")
        XCTAssertLessThanOrEqual(durations[15], 32,
                                 "Far jumps, text fragments and caret hit must all remain fast")
        XCTAssertEqual(pane.textView.string, source)
    }

    func testHundredThousandLineReadonlyReviewUsesTheSameNativeFastGeometry() throws {
        let count = 100_000
        let sample = "let row 00000\n"
        let source = (0..<count).map { String(format: "let row %05d\n", $0) }.joined()
        let length = sample.utf16.count
        let starts = (0..<count).map { $0 * length }
        let rows = (0..<count).map { index in
            DiffRow.context(oldLine: index + 1, newLine: index + 1, side: .new,
                            sourceRange: NSRange(location: starts[index], length: length - 1))
        }
        let document = DiffSideDocument(text: source, rows: rows, lineStartOffsets: starts)
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 790, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let height = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setReviewDocument(NSAttributedString(string: source, attributes: [
            .font: font,
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: DiffTypography.paragraphStyle(for: font),
        ]), decorations: .review(document))
        pane.layoutSubtreeIfNeeded()
        XCTAssertFalse(pane.textView.isEditable)
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate)
        XCTAssertEqual(pane.textView.frame.height, CGFloat(count) * height, accuracy: height)
        let targets = [0, 50_000, 99_999, 12_500, 87_500, 100, 75_000, 500, 62_500,
                       33_333, 91_666, 2_000, 81_818, 12, 99_990, 45_833, 99_999]
        var durations = [Double]()
        for row in targets {
            let start = CFAbsoluteTimeGetCurrent()
            pane.setVerticalScrollOffset(CGFloat(row) * height)
            let afterScroll = CFAbsoluteTimeGetCurrent()
            let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                      decorations: pane.decorations)
            let afterRows = CFAbsoluteTimeGetCurrent()
            XCTAssertTrue(visible.contains { $0.index == row },
                          "Review native text must reach actual row \(row)")
            let content = pane.textView.nativeContentManager
            let location = try XCTUnwrap(content.location(content.documentRange.location,
                                                         offsetBy: starts[row]))
            let fragment = try XCTUnwrap(pane.textView.nativeLayoutManager.textLayoutFragment(for: location))
            let paragraph = try XCTUnwrap(fragment.textElement as? NSTextParagraph)
            XCTAssertTrue(paragraph.attributedString.string.hasPrefix(String(format: "let row %05d", row)))
            let afterFragment = CFAbsoluteTimeGetCurrent()
            let screen = window.convertPoint(toScreen: pane.textView.convert(
                CGPoint(x: 25, y: CGFloat(row) * height + height / 2), to: nil
            ))
            XCTAssertEqual(pane.decorations.rowIndex(
                forUTF16Offset: pane.textView.characterIndex(for: screen)), row)
            let afterHit = CFAbsoluteTimeGetCurrent()
            print("AUDIT_T1_REVIEW_DETAIL row=\(row) scroll=\((afterScroll-start)*1000) rows=\((afterRows-afterScroll)*1000) fragment=\((afterFragment-afterRows)*1000) hit=\((afterHit-afterFragment)*1000) viewport=\(String(describing: pane.textView.nativeLayoutManager.textViewportLayoutController.viewportRange))")
            durations.append((afterHit - start) * 1_000)
        }
        durations.sort()
        print("AUDIT_T1_READONLY_JUMPS lines=\(count) median=\(durations[8]) p95=\(durations[15]) worst=\(durations[16])")
        XCTAssertLessThanOrEqual(durations[15], 32)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testNativeCRDiffScrollbarUsesFinalNativeParagraphHeight() throws {
        let source = (0..<1_400).map { "part\($0)" }.joined(separator: "\r") + "\n"
        let split = DiffLineSplitter.lines(of: source).lines
        XCTAssertEqual(split.count, 1)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 750, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: split.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        let initialHeight = pane.textView.frame.height
        XCTAssertGreaterThan(initialHeight, 1_300 * rowHeight,
                             "Git counts one LF row but TextKit must lay out 1400 native CR paragraphs")
        for _ in 0..<5 {
            pane.setVerticalScrollOffset(1_000_000)
            pane.layoutSubtreeIfNeeded()
            XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: rowHeight,
                           "Native CR paragraphs may not grow the scroll range during scrolling")
        }
        XCTAssertEqual(pane.textView.string, source)
    }

    func testLargeNativeCRAndUnicodeParagraphsKeepExactScrollEnd() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let rowHeight = style.maximumLineHeight
        for (name, separator, count) in [
            ("CR-24k", "\r", 24_000),
            ("UnicodeLS-24k", "\u{2028}", 24_000),
            ("UnicodePS-24k", "\u{2029}", 24_000),
            ("CR-100k", "\r", 100_000),
        ] {
            let source = (0..<count).map { "part\($0)" }.joined(separator: separator) + "\n"
            let lines = DiffLineSplitter.lines(of: source).lines
            XCTAssertEqual(lines.count, 1, "Git LF and native paragraph counts differ")
            let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
            let window = NSWindow(
                contentRect: NSRect(x: -950, y: -950, width: 750, height: 300),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = pane
            window.orderFront(nil)
            defer { window.close() }
            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
            pane.setEditBufferText(source)
            pane.setEditingFolds([], baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: lines.count, ghostBlocks: []), revision: 1)
            let started = CFAbsoluteTimeGetCurrent()
            pane.layoutSubtreeIfNeeded()
            let initialHeight = pane.textView.frame.height
            let layoutMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
            XCTAssertGreaterThan(initialHeight, CGFloat(count - 100) * rowHeight)
            pane.setVerticalScrollOffset(1_000_000_000)
            pane.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(pane.scrollOffset.y, initialHeight - 600)
            XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: rowHeight)
            let content = pane.textView.nativeContentManager
            let target = try XCTUnwrap(content.location(
                content.documentRange.location, offsetBy: source.utf16.count - 2
            ))
            let fragment = try XCTUnwrap(pane.textView.nativeLayoutManager.textLayoutFragment(
                for: target
            ))
            let paragraph = try XCTUnwrap(fragment.textElement as? NSTextParagraph)
            XCTAssertTrue(paragraph.attributedString.string.contains("part\(count - 1)"))
            XCTAssertEqual(pane.textView.string, source)
            print("AUDIT_P2_VARIABLE_NATIVE name=\(name) sourceBytes=\(source.utf8.count) "
                  + "nativeParagraphs=\(count) initialLayoutMs=\(layoutMs) "
                  + "documentHeight=\(initialHeight) offset=\(pane.scrollOffset.y)")
            XCTAssertLessThan(layoutMs, 200,
                              "Native fixed-height paragraphs must not force whole-document layout")
        }
    }

    func testUnicodeLineSeparatorKeepsLastNativeGlyphVisibleAfterDeepScroll() throws {
        let count = 36
        let source = (0..<count).map { "visual line \($0)" }
            .joined(separator: "\u{2028}") + "\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 720, height: 180),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds([], baseDecorations: .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: 1, ghostBlocks: []), revision: 1)
        pane.layoutSubtreeIfNeeded()

        let tail = (source as NSString).range(of: "visual line 35").location
        let content = pane.textView.nativeContentManager
        let target = try XCTUnwrap(NSTextRange(NSRange(location: tail, length: 1), in: content))
        let layout = pane.textView.nativeLayoutManager
        layout.ensureLayout(for: target)
        let paragraph = try XCTUnwrap(layout.textLayoutFragment(for: target.location))
        let glyphLines = paragraph.textLineFragments.filter { $0.characterRange.length > 0 }
        XCTAssertEqual(glyphLines.count, count,
                       "U+2028 creates visual lines inside one TextKit paragraph")
        XCTAssertGreaterThanOrEqual(paragraph.layoutFragmentFrame.height,
                                    CGFloat(glyphLines.count) * style.maximumLineHeight - 1,
                                    "The native fragment must cover every visible LS glyph line")

        pane.setVerticalScrollOffset(1_000_000)
        pane.layoutSubtreeIfNeeded()
        let lastLine = try XCTUnwrap(glyphLines.last)
        let glyphY = paragraph.layoutFragmentFrame.minY + lastLine.typographicBounds.midY
            + pane.textView.textContainerInset.height
        let viewport = pane.scrollView.contentView.bounds
        XCTAssertTrue(viewport.minY <= glyphY && glyphY <= viewport.maxY,
                      "Scrolling to the end must reach the final Unicode LS glyph")
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        XCTAssertGreaterThan(sourceGlyphPixelVariety(
            bitmap, in: pane, at: NSPoint(x: 80, y: glyphY - pane.scrollOffset.y)
        ), 3, "The final Unicode LS line must have actual visible glyph pixels")
        XCTAssertEqual(pane.textView.string, source)
    }

    func testHistoricalPlainRevisionColdLayoutAndDeepRowAreNativeAndBounded() throws {
        let count = 100_000
        let source = (0..<count).map { "revision \($0)" }.joined(separator: "\n") + "\n"
        let pane = DiffCodePaneView(mode: .revision, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 740, height: 310),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .standard)
        pane.setEditBufferText(source)
        XCTAssertFalse(pane.textView.isEditable)
        XCTAssertTrue(pane.decorations.rows.isEmpty)
        let started = CFAbsoluteTimeGetCurrent()
        pane.layoutSubtreeIfNeeded()
        let layoutMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        print("AUDIT_P2_PLAIN_REVISION rows=\(count) layoutMs=\(layoutMs) "
              + "height=\(pane.textView.overrideContentHeight ?? -1)")
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "A plain historical source must not force full TextKit document layout")
        XCTAssertLessThan(layoutMs, 300)
        XCTAssertEqual(pane.textView.overrideContentHeight ?? -1,
                       CGFloat(count + 1) * style.maximumLineHeight, accuracy: style.maximumLineHeight)

        for row in [count - 4, 100, count / 2, count - 4] {
            pane.scrollToRow(row)
            pane.layoutSubtreeIfNeeded()
            XCTAssertLessThan(abs(pane.scrollOffset.y - CGFloat(row) * style.maximumLineHeight),
                              pane.scrollView.contentView.bounds.height + style.maximumLineHeight,
                              "Historical plain source must reach row \(row) directly")
        }
        let target = try XCTUnwrap(NSTextRange(
            NSRange(location: source.utf16.count - 2, length: 1),
            in: pane.textView.nativeContentManager
        ))
        pane.textView.nativeLayoutManager.ensureLayout(for: target)
        let last = try XCTUnwrap(pane.textView.nativeLayoutManager.textLayoutFragment(for: target.location))
        XCTAssertTrue((last.textElement as? NSTextParagraph)?.attributedString.string
            .contains("revision \(count - 1)") == true)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testNativeCRGhostsKeepExactHeightWithoutWholeDocumentLayout() throws {
        let count = 24_000
        let source = (0..<count).map { "part\($0)" }.joined(separator: "\r") + "\nlast\n"
        let gitLines = DiffLineSplitter.lines(of: source).lines
        XCTAssertEqual(gitLines.count, 2)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 720, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: gitLines.count,
            ghostBlocks: [
                .fixture(anchorLine: 0, firstOldLine: 1,
                      lines: ["leading deletion"]),
                .fixture(anchorLine: 1, firstOldLine: 2,
                      lines: ["middle deletion"]),
                .fixture(anchorLine: 2, firstOldLine: 3,
                      lines: ["end deletion"])
            ]
        )
        let started = CFAbsoluteTimeGetCurrent()
        pane.layoutSubtreeIfNeeded()
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        let rowHeight = style.maximumLineHeight
        let expected = CGFloat(pane.textView.lineNumber(atUTF16Offset: source.utf16.count) + 3)
            * rowHeight
        print("AUDIT_P2_NATIVE_GHOST count=\(count) initialLayoutMs=\(elapsed) "
              + "height=\(pane.textView.frame.height) expected=\(expected)")
        XCTAssertLessThan(elapsed, 300,
                          "Native CR paragraphs with deleted rows must not trigger full layout")
        XCTAssertEqual(pane.textView.frame.height, expected, accuracy: rowHeight)
        let initialHeight = pane.textView.frame.height
        pane.setVerticalScrollOffset(1_000_000_000)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: 0.5)
        XCTAssertGreaterThan(pane.scrollOffset.y, initialHeight - 500)
        let rows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                               decorations: pane.decorations)
        XCTAssertTrue(rows.contains { $0.index == 1 && $0.frame.intersects(
            pane.scrollView.contentView.bounds) }, "The last Git row must remain reachable")
        XCTAssertEqual(pane.textView.string, source)
    }

    func testFoldedNativeCRParagraphsAndGhostsKeepExactColdScrollGeometry() {
        let gitCount = 1_200
        let partsPerLine = 8
        let source = (0..<gitCount).map { row in
            (0..<partsPerLine).map { "part\(row)-\($0)" }.joined(separator: "\r")
        }.joined(separator: "\n") + "\n"
        let gitLines = DiffLineSplitter.lines(of: source).lines
        let folds = [50..<70, 400..<420, 1_000..<1_020].map { range in
            DiffEditFold(range: range, separator: DiffCollapsedRun(
                baselineRange: range, direction: .both))
        }
        let ghostAnchors = [0, 80, 500, gitCount]
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 720, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        pane.setEditBufferText(source)
        pane.setEditingFolds(folds, baseDecorations: .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: gitCount,
            ghostBlocks: ghostAnchors.map { .fixture(anchorLine: $0, firstOldLine: $0 + 1,
                lines: ["deleted"]) }), revision: 1)
        let started = CFAbsoluteTimeGetCurrent()
        pane.layoutSubtreeIfNeeded()
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        let hidden = folds.reduce(0) { $0 + $1.range.count * partsPerLine - 1 }
        let expected = CGFloat(gitCount * partsPerLine + 1 - hidden + ghostAnchors.count)
            * style.maximumLineHeight
        print("AUDIT_P2_NATIVE_FOLD_GHOST layoutMs=\(elapsed) "
              + "height=\(pane.textView.frame.height) expected=\(expected)")
        XCTAssertLessThan(elapsed, 300)
        XCTAssertEqual(pane.textView.frame.height, expected, accuracy: 1)
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate)
        for sourceRow in [1, 85, 510, 1_000, 1_100, 1_199] {
            pane.scrollToRow(sourceRow)
            let viewport = pane.scrollView.contentView.bounds
            let visible = DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations)
            XCTAssertTrue(visible.contains { $0.index == sourceRow && $0.frame.intersects(viewport) },
                          "Cold native fold+ghost scroll must hit Git row \(sourceRow)")
            XCTAssertEqual(pane.textView.frame.height, expected, accuracy: 1)
        }
        pane.setVerticalScrollOffset(1_000_000)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.frame.height, expected, accuracy: 1)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testShowAllSparseLongLinesAndGhostsAvoidFullTextKitLayout() throws {
        let lineCount = 24_000
        let oversized = String(repeating: "longword_", count: 8_000)
        let source = (0..<lineCount).map { row in
            [9, 12_000, 23_990].contains(row) ? oversized : "short row \(row)"
        }.joined(separator: "\n") + "\n"
        let lines = DiffLineSplitter.lines(of: source).lines
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 720, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .showAll)
        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: lineCount,
            ghostBlocks: [
                .fixture(anchorLine: 20, firstOldLine: 20,
                      lines: ["one deletion"]),
                .fixture(anchorLine: lineCount, firstOldLine: lineCount,
                      lines: ["end deletion"])
            ]
        )
        let started = CFAbsoluteTimeGetCurrent()
        pane.layoutSubtreeIfNeeded()
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        print("AUDIT_P2_SPARSE_WRAPS count=\(lineCount) initialLayoutMs=\(elapsed)")
        XCTAssertTrue(pane.textView.wrapsLines)
        XCTAssertLessThan(elapsed, 350,
                          "Only the three oversized paragraphs need native wrap layout")
        let initialHeight = pane.textView.frame.height
        let native = pane.textView.nativeContentManager
        let layout = pane.textView.nativeLayoutManager
        var extraLines = 0
        for row in [9, 12_000, 23_990] {
            let offset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: row))
            let paragraph = try XCTUnwrap(pane.textView.textStorage?.mutableString.paragraphRange(
                for: NSRange(location: offset, length: 0)))
            let range = try XCTUnwrap(NSTextRange(paragraph, in: native))
            layout.ensureLayout(for: range)
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
            let bodyLines = fragment.textLineFragments.filter {
                $0.characterRange.length > 0
            }.count
            XCTAssertGreaterThan(bodyLines, 1)
            extraLines += bodyLines - 1
        }
        let expectedHeight = CGFloat(lineCount + 1 + extraLines + 2)
            * style.maximumLineHeight
        XCTAssertEqual(initialHeight, expectedHeight, accuracy: style.maximumLineHeight)
        for row in [22_000, 10, 23_999] {
            pane.scrollToRow(row)
            let visible = DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations)
            let hit = visible.contains { $0.index == row && $0.frame.intersects(
                pane.scrollView.contentView.bounds) }
            if !hit {
                let offset = pane.textView.liveGitOffset(forLine: row) ?? 0
                let loc = NSTextRange(NSRange(location: offset, length: 1), in: native)
                if let loc {
                    layout.ensureLayout(for: loc)
                    let fragment = layout.textLayoutFragment(for: loc.location)
                    print("AUDIT_P2_TARGET_FRAGMENT row=\(row) y=\(String(describing: fragment?.layoutFragmentFrame.minY)) "
                          + "height=\(String(describing: fragment?.layoutFragmentFrame.height)) "
                          + "lines=\(fragment?.textLineFragments.count ?? -1)")
                }
                print("AUDIT_P2_WRAP_JUMP_MISS target=\(row) offset=\(pane.scrollOffset.y) "
                      + "viewport=\(pane.scrollView.contentView.bounds) "
                      + "visibleCount=\(visible.count) last=\(visible.last?.index ?? -1):\(visible.last?.frame.minY ?? -1) "
                      + "nativeRange=\(String(describing: layout.textViewportLayoutController.viewportRange))")
            }
            XCTAssertTrue(hit, "Wrapped deep jump must hit row \(row)")
            XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: 1)
        }
        XCTAssertEqual(pane.textView.string, source)
    }

    func testSparseWrapsWithNativeSeparatorsFoldsAndGhostsRetainGeometryAcrossTypography() throws {
        let gitCount = 2_400
        let oversized = String(repeating: "abcdef0123456789", count: 4_000)
        let longRows = [9, 1_203, 2_388]
        let source = (0..<gitCount).map { row in
            "head\(row)\r" + (longRows.contains(row) ? oversized : "middle\(row)")
                + "\u{2028}tail\(row)"
        }.joined(separator: "\n") + "\n"
        let lines = DiffLineSplitter.lines(of: source).lines
        let folds = [50..<70, 400..<420, 2_000..<2_020].map { range in
            DiffEditFold(range: range, separator: DiffCollapsedRun(
                baselineRange: range, direction: .both))
        }
        let ghosts = [0, 85, 1_250, gitCount].map { anchor in
            DiffDecorations.GhostBlock.fixture(anchorLine: anchor, firstOldLine: anchor + 1,
                                       lines: ["deleted"])
        }
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 720, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.setEditBufferText(source)
        pane.setEditingFolds(folds, baseDecorations: .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: gitCount,
            ghostBlocks: ghosts
        ), revision: 1)

        let nativeRows = gitCount * 3 + 1
        let hiddenRows = folds.reduce(0) { $0 + $1.range.count * 3 - 1 }
        for (fontSize, windowWidth) in [(12.0, 720.0), (15.0, 380.0), (12.0, 900.0)] {
            let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let style = DiffTypography.paragraphStyle(for: font)
            window.setContentSize(NSSize(width: windowWidth, height: 300))
            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                                 longLineDisplayWidth: .showAll)
            pane.layoutSubtreeIfNeeded()
            XCTAssertTrue(pane.textView.wrapsLines)
            XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)
            let fragmentRow = try XCTUnwrap(pane.textView.layoutRowForUTF16)
            let separator = try XCTUnwrap(pane.textView.liveGitOffset(forLine: 50))
            let hidden = try XCTUnwrap(pane.textView.liveGitOffset(forLine: 55))
            let nextVisible = try XCTUnwrap(pane.textView.liveGitOffset(forLine: 70))
            XCTAssertEqual(fragmentRow(hidden), fragmentRow(separator),
                           "Every hidden native paragraph must project to the fold separator")
            XCTAssertGreaterThan(fragmentRow(nextVisible), fragmentRow(separator))

            let content = pane.textView.nativeContentManager
            let layout = pane.textView.nativeLayoutManager
            var extraWrapped = 0
            for row in longRows {
                let offset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: row))
                let next = (source as NSString).range(
                    of: "\r", options: [], range: NSRange(location: offset,
                                                            length: min(100, content.length - offset))
                ).location + 1
                let paragraph = try XCTUnwrap(pane.textView.textStorage?.mutableString.paragraphRange(
                    for: NSRange(location: next, length: 0)))
                let range = try XCTUnwrap(NSTextRange(paragraph, in: content))
                layout.ensureLayout(for: range)
                let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
                let bodyLines = fragment.textLineFragments.filter {
                    $0.characterRange.length > 0
                }.count
                XCTAssertGreaterThan(bodyLines, 2)
                // U+2028 separates two counted lines inside one TextKit paragraph.
                extraWrapped += bodyLines - 2
            }
            let expectedHeight = CGFloat(nativeRows - hiddenRows + ghosts.count
                                         + extraWrapped) * style.maximumLineHeight
            XCTAssertEqual(pane.textView.frame.height, expectedHeight,
                           accuracy: style.maximumLineHeight,
                           "Font \(fontSize), width \(windowWidth) must retain complete geometry")
            for row in [0, 9, 85, 1_200, 1_203, 2_388, 2_399] {
                pane.scrollToRow(row)
                let visible = DiffRowGeometry.visibleRows(
                    textView: pane.textView, decorations: pane.decorations)
                XCTAssertTrue(visible.contains {
                    $0.index == row && $0.frame.intersects(pane.scrollView.contentView.bounds)
                }, "Font \(fontSize), width \(windowWidth), cold jump to row \(row)")
                XCTAssertEqual(pane.textView.frame.height, expectedHeight,
                               accuracy: style.maximumLineHeight)
            }
        }
        XCTAssertEqual(pane.textView.string, source)
    }

    func testHundredThousandGitRowsWithWrappedNativeParagraphsAndGhostsStayReachable() throws {
        let gitCount = 100_000
        let oversized = String(repeating: "abcdef0123456789", count: 4_000)
        let longRows = [9, 50_100, 99_990]
        let source = (0..<gitCount).map { row in
            "head\(row)\r" + (longRows.contains(row) ? oversized : "middle\(row)")
                + "\u{2028}tail\(row)"
        }.joined(separator: "\n") + "\n"
        let folds = [20..<50, 50_000..<50_020, 99_000..<99_040].map { range in
            DiffEditFold(range: range, separator: DiffCollapsedRun(
                baselineRange: range, direction: .both))
        }
        let ghostAnchors = [0, 60, 50_200, gitCount]
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 720, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .showAll)
        pane.setEditBufferText(source)
        let lines = DiffLineSplitter.lines(of: source).lines
        let ghosts = ghostAnchors.map { anchor in
            DiffDecorations.GhostBlock.fixture(anchorLine: anchor, firstOldLine: anchor + 1,
                                       lines: ["deleted"])
        }
        pane.setEditingFolds(folds, baseDecorations: .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: gitCount,
            ghostBlocks: ghosts
        ), revision: 1)
        let started = CFAbsoluteTimeGetCurrent()
        pane.layoutSubtreeIfNeeded()
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        print("AUDIT_P2_100K_MIXED_NATIVE firstLayoutMs=\(elapsed)")
        XCTAssertTrue(pane.textView.wrapsLines)
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)

        let projected = try XCTUnwrap(pane.textView.layoutRowForUTF16)
        for fold in folds {
            let separator = try XCTUnwrap(
                pane.textView.liveGitOffset(forLine: fold.range.lowerBound))
            let firstHidden = try XCTUnwrap(
                pane.textView.liveGitOffset(forLine: fold.range.lowerBound + 1))
            let lastHidden = try XCTUnwrap(
                pane.textView.liveGitOffset(forLine: fold.range.upperBound - 1))
            let afterFold = try XCTUnwrap(
                pane.textView.liveGitOffset(forLine: fold.range.upperBound))
            XCTAssertEqual(projected(firstHidden), projected(separator))
            XCTAssertEqual(projected(lastHidden), projected(separator))
            XCTAssertGreaterThan(projected(afterFold), projected(separator))
        }
        let hidden = folds.reduce(0) { $0 + $1.range.count * 3 - 1 }
        let content = pane.textView.nativeContentManager
        let layout = pane.textView.nativeLayoutManager
        var extraWrapped = 0
        for row in longRows {
            let offset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: row))
            let next = (source as NSString).range(
                of: "\r", options: [], range: NSRange(location: offset, length: 100)
            ).location + 1
            let paragraph = try XCTUnwrap(pane.textView.textStorage?.mutableString.paragraphRange(
                for: NSRange(location: next, length: 0)))
            let range = try XCTUnwrap(NSTextRange(paragraph, in: content))
            layout.ensureLayout(for: range)
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
            let bodyLines = fragment.textLineFragments.filter { $0.characterRange.length > 0 }.count
            XCTAssertGreaterThan(bodyLines, 2)
            // The middle and tail share a paragraph, but both are base rows.
            extraWrapped += bodyLines - 2
        }
        let expectedHeight = CGFloat(gitCount * 3 + 1 - hidden + ghosts.count + extraWrapped)
            * style.maximumLineHeight
        XCTAssertEqual(pane.textView.frame.height, expectedHeight, accuracy: style.maximumLineHeight)
        let targets = [0, 9, 51, 1_000, 45_000, 50_100, 98_500, 99_990, 99_999,
                       1_500, 75_000, 50, 50_021, 99_041, 200, 90_000, 51,
                       10, 75, 2_000, 49_998, 50_020, 50_030, 55_000,
                       90_000, 98_999, 99_040, 99_050, 99_998, 51]
        var jumpCosts: [(Int, Double)] = []
        var hitCosts: [(Int, Double)] = []
        for row in targets {
            let startedJump = CFAbsoluteTimeGetCurrent()
            pane.scrollToRow(row)
            let visible = DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations)
            let target = visible.first {
                $0.index == row && $0.frame.intersects(pane.scrollView.contentView.bounds)
            }
            XCTAssertNotNil(target, "100k mixed native jump must display Git row \(row)")
            jumpCosts.append((row, (CFAbsoluteTimeGetCurrent() - startedJump) * 1_000))
            if let target, [51, 50_100, 99_999].contains(row) {
                let startedHit = CFAbsoluteTimeGetCurrent()
                let local = NSPoint(x: 20, y: target.frame.midY)
                let screen = window.convertPoint(toScreen: pane.textView.convert(local, to: nil))
                let hit = pane.textView.characterIndex(for: screen)
                XCTAssertEqual(pane.textView.liveGitLine(atUTF16: hit), row,
                               "Visible source glyph hit must resolve the real Git row")
                hitCosts.append((row, (CFAbsoluteTimeGetCurrent() - startedHit) * 1_000))
            }
            XCTAssertEqual(pane.textView.frame.height, expectedHeight,
                           accuracy: style.maximumLineHeight)
        }
        let sortedJumpCosts = jumpCosts.map { $0.1 }.sorted()
        let p95 = sortedJumpCosts[28]
        print("AUDIT_P2_100K_MIXED_JUMPS samples=\(sortedJumpCosts.count) "
              + "p95Ms=\(p95) worstMs=\(sortedJumpCosts[29]) "
              + jumpCosts.map { "row=\($0.0):\(String(format: "%.1f", $0.1))ms" }
                  .joined(separator: " "))
        XCTAssertLessThanOrEqual(p95, 32, "30 mixed-layout deep jumps must meet the P2 hot viewport budget")
        print("AUDIT_P2_100K_MIXED_HITS " + hitCosts.map {
            "row=\($0.0):\(String(format: "%.1f", $0.1))ms"
        }.joined(separator: " "))
        // Do not warm the target via scrollToRow before the user-scroller path.
        let coldManualRow = 61_234
        let coldOffset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: coldManualRow))
        let expectedManualY = CGFloat(projected(coldOffset)) * style.maximumLineHeight
            + pane.textView.textContainerInset.height
        pane.setVerticalScrollOffset(0)
        let clip = pane.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: expectedManualY))
        pane.scrollView.reflectScrolledClipView(clip)
        let manual = DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations)
        let manualTarget = try XCTUnwrap(manual.first {
            $0.index == coldManualRow && $0.frame.intersects(clip.bounds)
        }, "A cold native scroller jump must show its actual target on the first frame")
        let manualPoint = NSPoint(x: 20, y: manualTarget.frame.midY)
        let manualScreen = window.convertPoint(
            toScreen: pane.textView.convert(manualPoint, to: nil))
        let manualHit = pane.textView.characterIndex(for: manualScreen)
        XCTAssertEqual(pane.textView.liveGitLine(atUTF16: manualHit), coldManualRow,
                       "Cold scroller glyph hit must resolve to the actual source row")
        window.displayIfNeeded()
        let raster = try XCTUnwrap(
            pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?.retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: raster)
        let rasterPoint = pane.textView.convert(
            NSPoint(x: 16, y: manualTarget.frame.midY), to: pane)
        XCTAssertGreaterThan(sourceGlyphPixelVariety(raster, in: pane, at: rasterPoint), 4,
                             "A cold 100k mixed native scroller jump must rasterize its glyphs")
        pane.setVerticalScrollOffset(0)
        pane.setVerticalScrollOffset(expectedHeight)
        let bottom = DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations)
        XCTAssertTrue(bottom.contains { $0.index == gitCount - 1
            && $0.frame.intersects(pane.scrollView.contentView.bounds) },
            "A direct scrollbar jump must not omit the source's final row or EOF ghost")
        XCTAssertEqual(pane.textView.frame.height, expectedHeight,
                       accuracy: style.maximumLineHeight)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testWrappedNativeSeparatorEditsSurviveSwitchToBoundedDisplay() {
        let longLine = String(repeating: "longword", count: 10_000)
        let source = longLine + "\nsecond line\n"
        let gitLines = DiffLineSplitter.lines(of: source).lines
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let editOffset = longLine.utf16.count + 1 + 3

        func verify(_ separator: String) {
            let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
            let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 720, height: 300),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = pane
            window.orderFront(nil)
            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                                 longLineDisplayWidth: .showAll)
            pane.setEditBufferText(source)
            pane.setEditingFolds([], baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: gitLines.count, ghostBlocks: []), revision: 1)
            pane.layoutSubtreeIfNeeded()
            XCTAssertTrue(pane.textView.wrapsLines)
            XCTAssertFalse(pane.textView.hasNativeNonLFSeparators)

            let insertedRange = NSRange(location: editOffset, length: 0)
            pane.textView.insertText(separator, replacementRange: insertedRange)
            pane.applyLiveNativeEdit(previousRange: insertedRange, replacement: separator)
            pane.layoutSubtreeIfNeeded()
            XCTAssertTrue(pane.textView.hasNativeNonLFSeparators,
                          "An inserted native separator must remain visible to the layout owner")

            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                                 longLineDisplayWidth: .standard)
            pane.layoutSubtreeIfNeeded()
            XCTAssertFalse(pane.textView.wrapsLines)
            XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)
            let nativeCount = pane.textView.lineNumber(atUTF16Offset: pane.textView.string.utf16.count)
            XCTAssertGreaterThan(nativeCount, gitLines.count)
            XCTAssertEqual(pane.textView.overrideContentHeight ?? -1,
                           CGFloat(nativeCount) * style.maximumLineHeight,
                           accuracy: style.maximumLineHeight)

            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                                 longLineDisplayWidth: .showAll)
            pane.layoutSubtreeIfNeeded()
            let removedRange = NSRange(location: editOffset, length: separator.utf16.count)
            pane.textView.insertText("", replacementRange: removedRange)
            pane.applyLiveNativeEdit(previousRange: removedRange, replacement: "")
            pane.layoutSubtreeIfNeeded()
            XCTAssertFalse(pane.textView.hasNativeNonLFSeparators,
                           "Deleting the last native separator must clear the layout mode")
            pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                                 longLineDisplayWidth: .standard)
            pane.layoutSubtreeIfNeeded()
            XCTAssertFalse(pane.textView.wrapsLines)
            XCTAssertEqual(pane.textView.string, source)
        }
        for separator in ["\r", "\u{0085}", "\u{2028}", "\u{2029}"] {
            verify(separator)
        }
    }

    func testShowAllShortLinesUseNativeFixedLayoutWithoutUnnecessaryWrapping() {
        let count = 24_000
        let source = (0..<count).map { "short row \($0)" }.joined(separator: "\n") + "\n"
        let lines = DiffLineSplitter.lines(of: source).lines
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 700, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor,
                             longLineDisplayWidth: .showAll)
        pane.setEditBufferText(source)
        pane.setEditingFolds([], baseDecorations: .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: lines.count,
            ghostBlocks: []), revision: 1)
        let started = CFAbsoluteTimeGetCurrent()
        pane.layoutSubtreeIfNeeded()
        let elapsed = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        XCTAssertFalse(pane.textView.wrapsLines,
                       "Show All must not force wrapping after the actual window width is known")
        print("AUDIT_P2_SHOW_ALL_SHORT count=\(count) initialLayoutMs=\(elapsed)")
        XCTAssertLessThan(elapsed, 300)
        let initialHeight = pane.textView.frame.height
        pane.setVerticalScrollOffset(1_000_000)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: 0.5)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testDenseIntralineProjectionCancellationLatency() async throws {
        let lineCount = 100
        let old = String(repeating: String(repeating: "+", count: 400) + "\n", count: lineCount)
        let new = String(repeating: String(repeating: "-", count: 400) + "\n", count: lineCount)
        let core = try XCTUnwrap(DiffCore.fromVerifiedOperations(
            oldText: old, newText: new,
            operations: [.delete(oldStart: 0, count: lineCount),
                         .insert(newStart: 0, count: lineCount)]))
        let entered = expectation(description: "Dense projection started in the real background owner")
        let task = Task {
            await DiffTab.runBackgroundDiffWork {
                entered.fulfill()
                return DiffComputation.review(core: core, revealedLines: [])
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        let started = CFAbsoluteTimeGetCurrent()
        task.cancel()
        let result = await task.value
        XCTAssertNil(result, "Cancelled projection must never publish a partial or stale result")
        print("AUDIT_DIFF_DENSE_CANCELLATION tokens=400 pairs=100 elapsedMs=\((CFAbsoluteTimeGetCurrent() - started) * 1_000)")
    }

    func testCancelledDiffTaskStopsItsBackgroundChild() async {
        let started = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        defer {
            started.continuation.finish()
            gate.continuation.finish()
        }
        let parent = Task { () -> Bool? in
            await DiffTab.runBackgroundDiffWork {
                started.continuation.yield()
                var waiting = gate.stream.makeAsyncIterator()
                _ = await waiting.next()
                return Task.isCancelled
            }
        }
        var ready = started.stream.makeAsyncIterator()
        _ = await ready.next()
        parent.cancel()
        gate.continuation.yield()
        let value = await parent.value
        XCTAssertNil(value,
                     "Cancelling the tab task must also cancel its running background projection")
    }

    func testClosingDiffDuringSyntaxCaptureReleasesItsOwner() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("close-during-color.swift")
        var lines = (0..<24_000).map { "let item\($0) = \($0)\n" }
        try Data(lines.joined().utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", file.lastPathComponent], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: root.path).status, 0)
        lines[12_000] = "let item12000 = -1\n"
        try Data(lines.joined().utf8).write(to: file)
        weak var retained: DiffTab?
        func loadAndRelease() async throws {
            let diff = DiffTab(repoRoot: root.path, path: file.lastPathComponent,
                               source: .worktree, untracked: false, origPath: nil,
                               backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                               preferences: try isolatedPreferences())
            retained = diff
            try await wait({ diff.canPresentNativeContent },
                           pollingInterval: .milliseconds(1), timeout: 20)
            XCTAssertTrue(diff.hasChanges)
        }
        try await loadAndRelease()
        let started = CFAbsoluteTimeGetCurrent()
        try await wait({ retained == nil }, pollingInterval: .milliseconds(1), timeout: 0.4)
        print("AUDIT_DIFF_OWNER_RELEASE milliseconds=\((CFAbsoluteTimeGetCurrent() - started) * 1_000)")
    }

    func testFoldedWorktreeViewportGeometryBudgetWithManyChanges() throws {
        var lines = (0..<24_000).map { "let row\($0) = \($0)\n" }
        let original = lines.joined()
        for index in stride(from: 100, to: lines.count, by: 240) {
            lines[index] = "let row\(index) = -1\n"
        }
        let updated = lines.joined()
        let core = DiffCore.compute(oldText: original, newText: updated)
        let presentation = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: presentation.unified,
                                              lineCount: core.newLines.count)
        let starts = core.newLines.map(\.utf16Range.location)
        let ghosts = DiffDecorations.GhostBlock.fixture(presentation.editState.ghosts, original: original)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(updated)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(state: presentation.editState,
                                   lineCount: starts.count, ghostBlocks: ghosts),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        print("AUDIT_T1_FOLDED_OWNER wraps=\(pane.textView.wrapsLines) nonLF=\(pane.textView.hasNativeNonLFSeparators) rows=\(pane.decorations.rows.count) height=\(pane.textView.frame.height) delegate=\(pane.textView.nativeLayoutManager.delegate != nil)")
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "Pure Git LF folds must use exact native row geometry without full-range layout")
        var samples: [Double] = []
        for index in 0..<30 {
            pane.setVerticalScrollOffset(CGFloat((index * 347) % 9_000))
            pane.layoutSubtreeIfNeeded()
            let started = CFAbsoluteTimeGetCurrent()
            let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                      decorations: pane.decorations)
            samples.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
            XCTAssertFalse(visible.isEmpty, "The native folded viewport must never lose every row")
        }
        samples.sort()
        print("AUDIT_DIFF_FOLDED_GEOMETRY lines=24000 folds=\(folds.count) samples=30 median=\(samples[15]) p95=\(samples[28]) worst=\(samples[29])")
        XCTAssertLessThanOrEqual(samples[28], 32,
                                 "Warm folded TextKit viewport geometry must meet the Debug p95 budget")
        XCTAssertEqual(pane.textView.string, updated)
    }

    func testDiffPipelineTwentyFourThousandLinePhaseCosts() async throws {
        var rows = (0..<24_000).map { "let value\($0) = \($0)\n" }
        let before = rows.joined()
        rows[12_000] = "let value12000 = -1\n"
        let after = rows.joined()
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let queryResult = await HighlightQueryCache.shared.query(for: language)
        let query = try XCTUnwrap(queryResult)
        var coreTimes: [Double] = []
        var projectionTimes: [Double] = []
        var syntaxTimes: [Double] = []
        for _ in 0..<10 {
            var start = CFAbsoluteTimeGetCurrent()
            let core = await Task.detached(priority: .userInitiated) {
                DiffCore.compute(oldText: before, newText: after)
            }.value
            coreTimes.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            start = CFAbsoluteTimeGetCurrent()
            let projection = await Task.detached(priority: .userInitiated) {
                DiffComputation.review(core: core, revealedLines: [])
            }.value
            projectionTimes.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertTrue(projection.unified.rows.contains { $0.kind == .added })
            start = CFAbsoluteTimeGetCurrent()
            let captured = await Task.detached(priority: .userInitiated) {
                (
                    DiffSyntaxOracle.captures(text: before, language: language, query: query),
                    DiffSyntaxOracle.captures(text: after, language: language, query: query)
                )
            }.value
            syntaxTimes.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertFalse(captured.0.isEmpty)
            XCTAssertFalse(captured.1.isEmpty)
        }
        coreTimes.sort()
        projectionTimes.sort()
        syntaxTimes.sort()
        print("AUDIT_DIFF_PHASE lines=24000 samples=10 coreMedian=\(coreTimes[5]) projectionMedian=\(projectionTimes[5]) syntaxMedian=\(syntaxTimes[5]) coreWorst=\(coreTimes[9]) projectionWorst=\(projectionTimes[9]) syntaxWorst=\(syntaxTimes[9])")
    }

    func testVerifiedGitHunksMatchLoadedWorktreeForLineMutationMatrix() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "worktree hunk matrix.txt"
        let file = root.appendingPathComponent(name)
        let original = "alpha\nbeta\nsame\nsame\nsame\nlast\n"
        try Data(original.utf8).write(to: file)
        for arguments in [["add", "--", name], ["commit", "-qm", "baseline"]] {
            let result = GitCommandExecution.run(arguments, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let previous = GitCommandExecution.run(["rev-parse", "HEAD:" + name], in: root.path)
        XCTAssertEqual(previous.status, 0)
        let oldOID = previous.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let variants: [(label: String, value: String)] = [
            ("prepend", "new\n" + original),
            ("append", original + "new\n"),
            ("append blank rows", original + "\n\n"),
            ("only one empty row", "\n"),
            ("delete first", "beta\nsame\nsame\nsame\nlast\n"),
            ("delete all", ""),
            ("change repeated", "alpha\nbeta\nsame\nchanged\nsame\nlast\n"),
            ("two distant edits", "new\nalpha\nbeta\nsame\nsame\nsame\nLAST\n"),
            ("no final LF", "alpha\nbeta\nsame\nsame\nsame\nlast"),
            ("unicode and mixed newlines", "alpha\r\n👩‍🚀\nbeta\r\nsame\nsame\nlast\r\n"),
            ("replace entire", "完全不同\n"),
        ]
        let preferences = try isolatedPreferences()
        func rowSignatures(_ rows: [DiffRow]) -> [String] {
            rows.map { "\($0.kind) \($0.oldLine ?? 0) \($0.newLine ?? 0)" }
        }
        for variant in variants {
            try Data(variant.value.utf8).write(to: file)
            let oid = GitCommandExecution.run(
                ["hash-object", "--path=" + name, name], in: root.path
            )
            XCTAssertEqual(oid.status, 0, variant.label)
            let patch = GitCommandExecution.run(
                ["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv",
                 "--no-color", "--no-renames", "--full-index", "--unified=0",
                 "--inter-hunk-context=0", "HEAD", "--", name], in: root.path
            )
            XCTAssertEqual(patch.status, 0, "\(variant.label): \(patch.stderr)")
            let comparison = try XCTUnwrap(GitWorktreeComparison.resolve(
                old: original, worktree: variant.value, patch: patch.stdout,
                oldOID: oldOID,
                newOID: oid.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            ), variant.label)
            let expected = try XCTUnwrap(DiffCore.fromVerifiedOperations(
                oldText: comparison.old, newText: comparison.new,
                operations: try XCTUnwrap(comparison.operations)
            ), variant.label)
            let tab = DiffTab(repoRoot: root.path, path: name, source: .worktree,
                              untracked: false, origPath: nil,
                              backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                              preferences: preferences)
            try await wait { !tab.isLoading && tab.display != nil }
            XCTAssertNil(tab.error, variant.label)
            XCTAssertEqual(Data(tab.newContent.utf8), Data(variant.value.utf8), variant.label)
            let actual = try XCTUnwrap(tab.display, variant.label).computation
            let direct = DiffComputation.build(core: expected, revealedLines: [])
            XCTAssertEqual(rowSignatures(actual.unified.rows),
                           rowSignatures(direct.unified.rows), variant.label)
            XCTAssertEqual(rowSignatures(actual.splitLeft.rows),
                           rowSignatures(direct.splitLeft.rows), variant.label)
            XCTAssertEqual(rowSignatures(actual.splitRight.rows),
                           rowSignatures(direct.splitRight.rows), variant.label)
            XCTAssertEqual(try Data(contentsOf: file), Data(variant.value.utf8), variant.label)
        }
    }

    func testWritableDiffRetainsItsOnlyNativeDocumentAcrossFailedGitReload() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let filename = "retained.txt"
        let file = root.appendingPathComponent(filename)
        let base = (0..<150).map { "line \($0) 👩‍🚀\n" }.joined()
        let worktree = base.replacingOccurrences(of: "line 60 ", with: "modified 60 ")
        try Data(base.utf8).write(to: file)
        try gitOK(["add", filename], root: root)
        try gitOK(["commit", "-qm", "baseline"], root: root)
        try Data(worktree.utf8).write(to: file)
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .unified
        let diff = DiffTab(repoRoot: root.path, path: filename, source: .worktree,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { diff.canPresentNativeContent }
        XCTAssertNil(diff.display?.review)
        let surface = diff.mountNativeSurface()
        defer { diff.retireContent() }
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        let original = try Data(contentsOf: file)

        let dotGit = root.appendingPathComponent(".git")
        let savedGit = root.appendingPathComponent(".git-reload-failure-fixture")
        try FileManager.default.moveItem(at: dotGit, to: savedGit)
        defer {
            if FileManager.default.fileExists(atPath: savedGit.path) {
                try? FileManager.default.moveItem(at: savedGit, to: dotGit)
            }
        }
        diff.refreshWhenSelected()
        try await wait { !diff.isLoading && diff.error != nil }
        surface.render()
        XCTAssertFalse(editor.isEditable)
        XCTAssertFalse(editor.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(Data(editor.string.utf8), original)
        XCTAssertNil(diff.display?.review)
        XCTAssertEqual(try Data(contentsOf: file), original)

        try FileManager.default.moveItem(at: savedGit, to: dotGit)
        diff.refreshWhenSelected()
        XCTAssertTrue(diff.isLoading)
        XCTAssertFalse(diff.isEditableNow, "A retry must not re-enable editing before validating its result")
        try await wait { !diff.isLoading && diff.error == nil && diff.isEditableNow }
        surface.render()
        XCTAssertIdentical(findNativeTextView(in: surface, editable: true), editor)
        XCTAssertEqual(Data(editor.string.utf8), original)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testLocalGitStagedAndUnstagedDiffReadyLatencyMatrix() async throws {
        let font = TerminalFont.editor()
        print("AUDIT_DIFF_ENV system=\(ProcessInfo.processInfo.operatingSystemVersionString) font=\(font.fontName) size=\(font.pointSize) longLineWidth=\(AppSettings.shared.longLineDisplayWidth) scale=\(NSScreen.main?.backingScaleFactor ?? 0) scroller=\(NSScroller.preferredScrollerStyle.rawValue)")
        for lineCount in [1_000, 24_000, 100_000] {
            let root = try repository()
            defer { try? FileManager.default.removeItem(at: root) }
            let filename = "latency-\(lineCount).swift"
            let file = root.appendingPathComponent(filename)
            var lines = (0..<lineCount).map { "let value\($0) = \($0)\n" }
            try Data(lines.joined().utf8).write(to: file)
            XCTAssertEqual(GitCommandExecution.run(["add", filename], in: root.path).status, 0)
            XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: root.path).status, 0)
            lines[lineCount / 2] = "let value\(lineCount / 2) = -1\n"
            try Data(lines.joined().utf8).write(to: file)
            XCTAssertEqual(GitCommandExecution.run(["add", filename], in: root.path).status, 0)
            lines[lineCount / 2 + 1] = "let value\(lineCount / 2 + 1) = -2\n"
            try Data(lines.joined().utf8).write(to: file)

            let preferences = try isolatedPreferences()
            let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 900, height: 500),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.orderFront(nil)
            func load(_ source: DiffTab.Source) async throws
                -> (model: Double, native: Double, painted: Double) {
                let start = CFAbsoluteTimeGetCurrent()
                let diff = DiffTab(repoRoot: root.path, path: filename, source: source,
                                   untracked: false, origPath: nil,
                                   backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                                   preferences: preferences)
                try await wait({
                    diff.canPresentNativeContent || (!diff.isLoading && diff.error != nil)
                }, pollingInterval: .milliseconds(1), timeout: 25)
                if let error = diff.error {
                    throw NSError(domain: "BaileyNativeDiffReadiness", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "\(lineCount) lines, \(source): \(error)"])
                }
                XCTAssertTrue(diff.hasChanges)
                let model = (CFAbsoluteTimeGetCurrent() - start) * 1_000
                let installedAt = CFAbsoluteTimeGetCurrent()
                let surface = DiffNativeSurface(diff: diff)
                diff.nativeSurface = surface
                window.contentView = surface
                // Every measured tab owns its native TextKit document until this iteration ends.
                defer {
                    window.contentView = nil
                    diff.retireContent()
                }
                let renderStart = CFAbsoluteTimeGetCurrent()
                surface.render()
                let layoutStart = CFAbsoluteTimeGetCurrent()
                surface.layoutSubtreeIfNeeded()
                let bitmapStart = CFAbsoluteTimeGetCurrent()
                let native = (bitmapStart - start) * 1_000
                let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                if lineCount >= 24_000, case .worktree = source {
                    let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
                        .first(where: { !$0.isHidden && $0.mode == .edit }))
                    let viewport = pane.scrollView.contentView.bounds
                    let sourceRows = DiffRowGeometry.visibleRows(
                        textView: pane.textView, decorations: pane.decorations)
                    let firstChange = sourceRows.first {
                        $0.index == lineCount / 2 + 1 && $0.frame.intersects(viewport)
                    }
                    let change = try XCTUnwrap(firstChange,
                        "First paint must contain source row \(lineCount / 2 + 1); "
                        + "viewport=\(viewport), visible=\(sourceRows.map(\.index))")
                    let origin = pane.textView.convert(
                        NSPoint(x: 16, y: change.frame.midY), to: surface)
                    XCTAssertGreaterThan(
                        sourceGlyphPixelVariety(bitmap, in: surface, at: origin), 4,
                        "First cached native paint must contain source glyph pixels "
                        + "at Git row \(lineCount / 2 + 1)")
                }
                if lineCount >= 24_000 {
                    print("AUDIT_GIT_DIFF_NATIVE_PHASES source=\(source) mountMs=\((renderStart - installedAt) * 1_000) renderMs=\((layoutStart - renderStart) * 1_000) layoutMs=\((bitmapStart - layoutStart) * 1_000) rasterMs=\((CFAbsoluteTimeGetCurrent() - bitmapStart) * 1_000)")
                }
                XCTAssertGreaterThan(bitmap.pixelsWide, 0)
                XCTAssertTrue(surface.subviews.compactMap { $0 as? DiffCodePaneView }
                    .contains { !$0.isHidden && !$0.textView.string.isEmpty })
                return (model, native, (CFAbsoluteTimeGetCurrent() - start) * 1_000)
            }
            var staged: [(model: Double, native: Double, painted: Double)] = []
            var unstaged: [(model: Double, native: Double, painted: Double)] = []
            for (label, source) in [("staged", DiffTab.Source.staged), ("unstaged", .worktree)] {
                let first = try await load(source)
                print("AUDIT_GIT_DIFF_FIRST_TAB rows=\(lineCount) source=\(label) model=\(first.model) native=\(first.native) componentPixels=\(first.painted)")
            }
            for run in 0..<30 {
                if run.isMultiple(of: 2) {
                    staged.append(try await load(.staged))
                    unstaged.append(try await load(.worktree))
                } else {
                    unstaged.append(try await load(.worktree))
                    staged.append(try await load(.staged))
                }
            }
            for (source, samples) in [("staged", staged), ("unstaged", unstaged)] {
                for (phase, durations) in [("model", samples.map(\.model)),
                                            ("native", samples.map(\.native)),
                                            ("componentPixels", samples.map(\.painted))] {
                    let sorted = durations.sorted()
                    print("AUDIT_GIT_DIFF_READY rows=\(lineCount) source=\(source) phase=\(phase) samples=30 median=\(sorted[15]) p95=\(sorted[28]) worst=\(sorted[29])")
                }
            }
            XCTAssertEqual(try Data(contentsOf: file), Data(lines.joined().utf8))
        }
    }

    func testNativeDiffInputCostsAndUndoByteIntegrityMatrix() async throws {
        for lineCount in [1_000, 24_000, 100_000] {
            for suffix in ["txt", "swift"] {
                let directory = try repository()
                defer { try? FileManager.default.removeItem(at: directory) }
                let name = "input-cost.\(suffix)"
                let file = directory.appendingPathComponent(name)
                let original = (0..<lineCount).map { "let row\($0) = \($0)\n" }.joined()
                let originalBytes = Data(original.utf8)
                try originalBytes.write(to: file)
                let preferences = try isolatedPreferences()
                let diff = DiffTab(repoRoot: directory.path, path: name, source: .worktree,
                                   untracked: true, origPath: nil,
                                   backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                                   preferences: preferences)
                try await wait({ diff.canPresentNativeContent }, timeout: 30)
                let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 800, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                defer { window.close() }
                let surface = DiffNativeSurface(diff: diff)
                diff.nativeSurface = surface
                window.contentView = surface
                surface.render()
                window.orderFront(nil)
                surface.layoutSubtreeIfNeeded()
                let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
                let undo = try XCTUnwrap(editor.undoManager)
                for (position, offset) in [("start", 0), ("middle", original.utf16.count / 2),
                                            ("end", original.utf16.count)] {
                    // The expected document is immutable for all 30 repetitions.
                    // Compare exact bytes, not Swift's canonical string equality or
                    // a per-character search for the first difference.
                    let editedBytes = Data((original as NSString).replacingCharacters(
                        in: NSRange(location: offset, length: 0), with: "x").utf8)
                    var samples: [Double] = []
                    var getterSamples: [Double] = []
                    var comparisonSamples: [Double] = []
                    for _ in 0..<30 {
                        let start = CFAbsoluteTimeGetCurrent()
                        editor.insertText("x", replacementRange: NSRange(location: offset, length: 0))
                        samples.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                        editor.breakUndoCoalescing()
                        XCTAssertTrue(diff.isDirty)
                        let getterStart = CFAbsoluteTimeGetCurrent()
                        let snapshot = editor.string
                        getterSamples.append((CFAbsoluteTimeGetCurrent() - getterStart) * 1_000)
                        let compareStart = CFAbsoluteTimeGetCurrent()
                        XCTAssertEqual(Data(snapshot.utf8), editedBytes)
                        comparisonSamples.append((CFAbsoluteTimeGetCurrent() - compareStart) * 1_000)
                        undo.undo()
                        XCTAssertFalse(diff.isDirty)
                        XCTAssertEqual(Data(editor.string.utf8), originalBytes)
                    }
                    for (phase, durations) in [("insert", samples), ("getter", getterSamples),
                                                ("exactBytes", comparisonSamples)] {
                        let sorted = durations.sorted()
                        print("AUDIT_DIFF_INPUT rows=\(lineCount) syntax=\(suffix) position=\(position) phase=\(phase) samples=30 median=\(sorted[15]) p95=\(sorted[28]) worst=\(sorted[29])")
                        if lineCount == 100_000, phase == "insert" {
                            XCTAssertLessThanOrEqual(sorted[28], 32,
                                "100,000-row \(suffix) input at \(position) must meet the P95 budget")
                        }
                    }
                }
                editor.insertText("尾", replacementRange: NSRange(location: original.utf16.count, length: 0))
                editor.breakUndoCoalescing()
                await diff.save()
                XCTAssertNil(diff.saveError)
                XCTAssertEqual(try Data(contentsOf: file), Data((original + "尾").utf8))
                XCTAssertEqual(GitCommandExecution.run(["ls-files", "-z"], in: directory.path).stdout, "")
            }
        }
    }

    func testWorktreeDiffWaitsForFoldedDisplayBeforeFirstNativeFrame() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        var lines = (0..<24_000).map { "let entry\($0) = \($0)\n" }
        let path = directory.appendingPathComponent("first-frame.swift")
        try Data(lines.joined().utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "first-frame.swift"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        lines[12_000] = "let entry12000 = 42\n"
        try Data(lines.joined().utf8).write(to: path)
        let tab = DiffTab(repoRoot: directory.path, path: "first-frame.swift",
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: tab, isSelected: false))
        window.contentView = host
        window.orderFront(nil)
        XCTAssertTrue(tab.isLoading)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertNil(tab.nativeSurface, "The in-flight Git read must not mount a source pane")
        try await wait({
            host.layoutSubtreeIfNeeded()
            if tab.hasChanges && !tab.editFoldsReady {
                XCTAssertNil(tab.nativeSurface,
                             "An unfinished diff must not briefly expose the full editable source")
            }
            guard let firstPane = tab.nativeSurface?.subviews.compactMap({ $0 as? DiffCodePaneView })
                .first(where: { !$0.isHidden }) else { return false }
            XCTAssertTrue(tab.editFoldsReady)
            XCTAssertTrue(firstPane.decorations.rows.contains { $0.collapsed != nil },
                          "The first visible native frame must already contain fold separators")
            XCTAssertEqual(firstPane.textView.string, lines.joined())
            return true
        }, pollingInterval: .milliseconds(1), timeout: 20)
        XCTAssertEqual(try Data(contentsOf: path), Data(lines.joined().utf8))
    }

    func testReopeningGitChangesDuringDiffPreparationKeepsTheOriginalRead() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        var lines = (0..<24_000).map { "let value\($0) = \($0)\n" }
        let file = directory.appendingPathComponent("reopen.swift")
        try Data(lines.joined().utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "reopen.swift"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        lines[12_000] = "let value12000 = 42\n"
        try Data(lines.joined().utf8).write(to: file)

        let project = Project(customDirectory: directory.path, layout: .init())
        project.openDiff(repoRoot: directory.path, path: "reopen.swift", staged: false,
                         untracked: false, origPath: nil, activating: false)
        let firstTab = try XCTUnwrap(project.selectedTab)
        guard case .diff(let diff) = firstTab.content else {
            return XCTFail("Git Changes must create a DiffTab")
        }
        try await wait({
            !diff.isLoading && diff.hasChanges && diff.display != nil
        }, pollingInterval: .milliseconds(1), timeout: 15)

        let initial = try XCTUnwrap(diff.display)
        let fold = try XCTUnwrap(initial.computation.unified.rows.compactMap(\.collapsed).first)
        diff.expandRun(fold)
        project.openDiff(repoRoot: directory.path, path: "reopen.swift", staged: false,
                         untracked: false, origPath: nil, activating: false)
        XCTAssertTrue(project.selectedTab === firstTab)
        XCTAssertFalse(diff.isLoading,
                       "A repeat Git row click during real fold preparation must not restart its read")
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.orderFront(nil)
        XCTAssertFalse(diff.isLoading, "Mounting the selected diff must not restart its read")
        try await wait({ diff.display?.id != initial.id }, timeout: 20)
        XCTAssertTrue(try XCTUnwrap(diff.display).computation.unified.rows.contains {
            $0.collapsed != nil
        })
        let keyword = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: "keyword", theme: SyntaxHighlighting.theme
        ))
        func hasColoredKeyword() -> Bool {
            guard let surface = diff.nativeSurface,
                  let view = findNativeTextView(in: surface, editable: false) else { return false }
            let location = (view.string as NSString).range(of: "let value12000").location
            guard location != NSNotFound else { return false }
            return view.textStorage?.attribute(.foregroundColor, at: location, effectiveRange: nil) as? NSColor == keyword
        }
        try await wait({ hasColoredKeyword() }, timeout: 20)

        let previous = try XCTUnwrap(diff.display?.id)
        diff.recomputeDisplay()
        diff.refreshWhenSelected()
        XCTAssertTrue(diff.isLoading, "An explicit reselection is not a duplicate Git row click")
        try await wait({
            !diff.isLoading && diff.display?.id != previous && hasColoredKeyword()
        }, timeout: 20)
        XCTAssertNil(diff.error)

        lines[13_000] = "let value13000 = 43\n"
        let latest = lines.joined()
        try Data(latest.utf8).write(to: file)
        project.openDiff(repoRoot: directory.path, path: "reopen.swift", staged: false,
                         untracked: false, origPath: nil, activating: false)
        try await wait({ diff.newContent == latest && !diff.isLoading }, timeout: 15)
        try await wait({ diff.display?.computation.unified.text.contains("value13000 = 43") == true },
                       timeout: 20)
        XCTAssertEqual(try Data(contentsOf: file), Data(latest.utf8))
    }

    func testShorterReloadNeverProjectsOldFoldsOntoNewText() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("shrinking.swift")
        var lines = (0..<2_400).map { "let row\($0) = \($0)\n" }
        try Data(lines.joined().utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", file.lastPathComponent],
                                               in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"],
                                               in: directory.path).status, 0)
        lines[1_200] = "let row1200 = 42\n"
        try Data(lines.joined().utf8).write(to: file)

        let tab = DiffTab(repoRoot: directory.path, path: file.lastPathComponent,
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        tab.autoSaveSuspendedForClose = true
        try await wait { tab.isEditing && tab.editFoldsReady
            && tab.editFolds.contains { $0.range.lowerBound > 10 }
        }
        let surface = DiffNativeSurface(diff: tab)
        tab.nativeSurface = surface
        surface.frame = NSRect(x: 0, y: 0, width: 800, height: 450)
        surface.render()

        let shorter = "let only = 1\nlet rest = 2\n"
        try Data(shorter.utf8).write(to: file)
        tab.reload()
        try await wait({ tab.newContent == shorter && !tab.isLoading }, timeout: 15)
        XCTAssertTrue(tab.editFolds.isEmpty,
                      "A new text snapshot must retire folds from its former line index")
        surface.render()
        let editor = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first(where: { $0.textView.isEditable }))
        XCTAssertEqual(editor.textView.string, shorter)
        XCTAssertTrue(editor.textView.editingFolds.isEmpty)
        try await wait { tab.editFoldsReady }
        surface.render()
        XCTAssertEqual(editor.textView.string, shorter)
        XCTAssertEqual(try Data(contentsOf: file), Data(shorter.utf8))

        let restored = lines.joined()
        try Data(restored.utf8).write(to: file)
        tab.reload()
        try await wait { tab.newContent == restored && tab.editFoldsReady && !tab.editFolds.isEmpty }
        surface.render()
        XCTAssertEqual(editor.textView.string, restored)

        try Data().write(to: file)
        tab.reload()
        // Observe the accepted native text; background folds may finish
        // before the next run-loop turn. The old line coordinates never apply.
        try await wait({ tab.newContent.isEmpty && !tab.isLoading }, timeout: 15)
        XCTAssertTrue(tab.editFolds.isEmpty)
        surface.render()
        XCTAssertTrue(editor.textView.string.isEmpty)
        XCTAssertTrue(editor.textView.editingFolds.isEmpty)
        try await wait { tab.editFoldsReady }
        XCTAssertEqual(try Data(contentsOf: file), Data())
    }

    func testActiveCleanWorktreeEditorSurvivesNewDiffComputation() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        var lines = (0..<20_000).map { "line \($0)\n" }
        let path = directory.appendingPathComponent("was-clean.txt")
        try Data(lines.joined().utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "was-clean.txt"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        let tab = DiffTab(repoRoot: directory.path, path: "was-clean.txt",
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        try await wait { !tab.isLoading && tab.isEditing && !tab.hasChanges }
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: tab, isSelected: false))
        window.contentView = host
        window.orderFront(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.nativeSurface?.subviews.compactMap { $0 as? DiffCodePaneView }
                .contains { !$0.isHidden && $0.textView.isEditable } == true
        }
        let editor = try XCTUnwrap(tab.nativeSurface?.subviews
            .compactMap { $0 as? DiffCodePaneView }.first { $0.textView.isEditable })
        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        XCTAssertTrue(tab.editorActive)

        let original = lines.joined()
        lines[10_000] = "line 10000 is changed\n"
        let modified = lines.joined()
        try Data(modified.utf8).write(to: path)
        tab.reload()
        XCTAssertTrue(tab.isLoading, "The reload owns a real in-flight Git read")
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(tab.canPresentNativeContent,
                      "A pending diff must not hide a native editor that owns keyboard focus")
        XCTAssertFalse(editor.isHidden)
        XCTAssertEqual(editor.textView.string, original)
        try await wait({
            host.layoutSubtreeIfNeeded()
            return tab.hasChanges && tab.editFoldsReady && tab.display != nil
                && editor.textView.string == modified
        }, timeout: 20)
        XCTAssertNil(tab.display?.review)
        XCTAssertFalse(editor.isHidden)
        XCTAssertEqual(editor.textView.string, modified)
        XCTAssertFalse(tab.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(modified.utf8))

        tab.setDiffStyle(.split)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.editableBaseline != nil && tab.nativeSurface?.subviews
                .compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden }.count == 2
        }
        let surface = try XCTUnwrap(tab.nativeSurface)
        let baseline = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && !$0.textView.isEditable })
        XCTAssertTrue(window.makeFirstResponder(baseline.textView))
        XCTAssertFalse(tab.editorActive)
        lines[15_000] = "line 15000 changed without edit focus\n"
        let latest = lines.joined()
        try Data(latest.utf8).write(to: path)
        tab.reload()
        XCTAssertTrue(tab.isLoading, "The Split case must also enter a real Git reload")
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(tab.canPresentNativeContent,
                      "A mounted editor must remain visible while a new snapshot is computed")
        XCTAssertTrue(surface.superview != nil)
        XCTAssertFalse(editor.isHidden)
        XCTAssertEqual(editor.textView.string, modified)
        try await wait({
            host.layoutSubtreeIfNeeded()
            return tab.newContent == latest && tab.editFoldsReady && tab.editableBaseline != nil
                && editor.textView.string == latest
        }, timeout: 20)
        XCTAssertTrue(tab.nativeSurface === surface)
        XCTAssertEqual(editor.textView.string, latest)
        XCTAssertEqual(try Data(contentsOf: path), Data(latest.utf8))
    }

    func testFoldedGitLineHidesAllItsNativeCRParagraphsExceptSeparator() throws {
        let original = "head\rtail\n" + (0..<240).map { "line \($0)\n" }.joined()
        let modified = original.replacingOccurrences(of: "line 170\n", with: "changed 170\n")
        let core = DiffCore.compute(oldText: original, newText: modified)
        let folds = DiffEditFold.sourceFolds(
            in: DiffComputation.build(core: core, revealedLines: []).unified,
            lineCount: core.newLines.count
        )
        XCTAssertEqual(folds.first?.range.lowerBound, 0)
        let offsets = core.newLines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 700, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.setEditBufferText(modified)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(
                state: DiffComputation.editing(core: core, revealedLines: nil, split: false).state,
                lineCount: offsets.count, ghostBlocks: []
            ), revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        func laidOutParagraphs() -> [String] {
            var result: [String] = []
            pane.textView.nativeLayoutManager.enumerateTextLayoutFragments(
                in: pane.textView.nativeLayoutManager.documentRange
            ) { fragment in
                result.append((fragment.textElement as? NSTextParagraph)?.attributedString.string ?? "")
                return true
            }
            return result
        }
        let collapsed = laidOutParagraphs()
        XCTAssertTrue(collapsed.contains { $0.contains("head") },
                      "The fold's first native paragraph hosts its separator")
        XCTAssertFalse(collapsed.contains { $0.contains("tail") },
                       "A bare CR cannot expose a second paragraph inside a hidden Git LF line")
        XCTAssertEqual(pane.textView.string, modified)
        pane.setEditingFolds([], baseDecorations: .empty, revision: 2)
        XCTAssertTrue(laidOutParagraphs().contains { $0.contains("tail") })
        XCTAssertEqual(pane.textView.string, modified)
    }


    func testFoldIndicatorIsClippedInsideScrollContentAndNeverCoversScroller() throws {
        let before = (0..<320).map { "line \($0)\n" }.joined()
        var after = before
        for line in stride(from: 16, through: 304, by: 16) {
            let replacement = line == 160
                ? "changed " + String(repeating: "long ", count: 100)
                : "changed \(line)"
            after = after.replacingOccurrences(of: "line \(line)\n", with: replacement + "\n")
        }
        let core = DiffCore.compute(oldText: before, newText: after)
        let compared = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: compared.unified, lineCount: core.newLines.count)
        XCTAssertFalse(folds.isEmpty)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        var didScrollHorizontally = false

        for dark in [false, true] {
            for editable in [false, true] {
                for style in [NSScroller.Style.legacy, .overlay] {
                    let window = NSWindow(
                        contentRect: NSRect(x: -900, y: -900, width: 820, height: 400),
                        styleMask: [.titled], backing: .buffered, defer: false
                    )
                    window.isReleasedWhenClosed = false
                    defer { window.close() }
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let pane = DiffCodePaneView(mode: editable ? .edit : .review, gutterLayout: .single)
                    window.contentView = pane
                    window.orderFront(nil)
                    pane.scrollView.scrollerStyle = style
                    pane.scrollView.autohidesScrollers = false
                    pane.applyTypography(
                        font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                        textColor: Theme.terminal(dark: dark).foregroundNSColor
                    )
                    if editable {
                        pane.setEditBufferText(after)
                        let offsets = core.newLines.map(\.utf16Range.location)
                        pane.setEditingFolds(
                            folds,
                            baseDecorations: .edit(
                                state: compared.editState,
                                lineCount: offsets.count, ghostBlocks: []
                            ), revision: 1
                        )
                    } else {
                        pane.setReviewDocument(
                            NSAttributedString(string: compared.unified.text),
                            decorations: .review(compared.unified)
                        )
                    }
                    pane.layoutSubtreeIfNeeded()
                    pane.scrollView.layoutSubtreeIfNeeded()
                    XCTAssertTrue(DiffRowGeometry.visibleRows(
                        textView: pane.textView, decorations: pane.decorations
                    ).contains { $0.index < pane.decorations.rows.count
                        && pane.decorations.rows[$0.index].collapsed != nil })
                    let clip = pane.scrollView.contentView
                    let verticalScroller = try XCTUnwrap(pane.scrollView.verticalScroller)
                    let horizontalScroller = pane.scrollView.horizontalScroller
                    let overlay = try XCTUnwrap(clip.subviews.first {
                        String(describing: type(of: $0)) == "DiffFoldOverlayView"
                    })
                    XCTAssertTrue(pane.scrollView.documentView === pane.textView,
                                  "The clipped overlay must not displace the editable document")
                    XCTAssertFalse(pane.subviews.contains {
                        String(describing: type(of: $0)) == "DiffFoldOverlayView"
                    }, "Fold overlay must not cover the whole scroll view")
                    let layers = pane.scrollView.subviews
                    let clipIndex = try XCTUnwrap(layers.firstIndex(of: clip))
                    let scrollerIndex = try XCTUnwrap(layers.firstIndex(of: verticalScroller))
                    XCTAssertLessThan(clipIndex, scrollerIndex,
                                      "The clipped content must remain behind native scrollers")
                    if let horizontalScroller {
                        let horizontalIndex = try XCTUnwrap(layers.firstIndex(of: horizontalScroller))
                        XCTAssertLessThan(clipIndex, horizontalIndex,
                                          "The clipped content must remain behind the horizontal scroller")
                    }
                    XCTAssertEqual(overlay.frame, clip.bounds,
                                   "Fold label must be clipped to the visible document rectangle")
                    if style == .legacy {
                        XCTAssertLessThanOrEqual(clip.frame.maxX, verticalScroller.frame.minX + 1)
                    }
                    let requested = NSRect(origin: NSPoint(x: 90, y: 160), size: clip.bounds.size)
                    let allowed = clip.constrainBoundsRect(requested).origin
                    pane.setScrollOffset(requested.origin)
                    XCTAssertEqual(clip.bounds.origin.x, allowed.x, accuracy: 1)
                    didScrollHorizontally = didScrollHorizontally || clip.bounds.origin.x > 1
                    XCTAssertGreaterThan(clip.bounds.origin.y, 0)
                    XCTAssertEqual(overlay.frame, clip.bounds,
                                   "Overlay must remain pinned to the viewport while scrolling")
                    window.setContentSize(NSSize(width: 460, height: 300))
                    pane.layoutSubtreeIfNeeded()
                    pane.scrollView.layoutSubtreeIfNeeded()
                    XCTAssertEqual(overlay.frame, clip.bounds,
                                   "Overlay must track viewport changes on resize")
                    pane.scrollView.scrollerStyle = style == .legacy ? .overlay : .legacy
                    pane.scrollView.layoutSubtreeIfNeeded()
                    XCTAssertEqual(overlay.frame, clip.bounds,
                                   "Overlay must track the visible region when scrollbar style changes")
                }
            }
        }
        XCTAssertTrue(didScrollHorizontally,
                      "At least one case must exercise actual horizontal scrolling")
    }

    func testFoldIndicatorUsesTheSameForegroundPixelsInReviewAndEdit() throws {
        let before = (0..<320).map { "line \($0)\n" }.joined()
        let after = before.replacingOccurrences(of: "line 160\n", with: "changed 160\n")
        let core = DiffCore.compute(oldText: before, newText: after)
        let compared = DiffComputation.build(core: core, revealedLines: [])
        let folds = DiffEditFold.sourceFolds(in: compared.unified,
                                              lineCount: core.newLines.count)
        XCTAssertFalse(folds.isEmpty)
        let ghostBlocks = DiffDecorations.GhostBlock.fixture(compared.editState.ghosts, original: before)

        func foldedOverlay(dark: Bool, editable: Bool) throws -> NSBitmapImageRep {
            let window = NSWindow(
                contentRect: NSRect(x: -900, y: -900, width: 820, height: 400),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let pane = DiffCodePaneView(mode: editable ? .edit : .review, gutterLayout: .single)
            window.contentView = pane
            window.orderFront(nil)
            let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            pane.applyTypography(font: font,
                                 paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                 textColor: Theme.terminal(dark: dark).foregroundNSColor)
            if editable {
                pane.setEditBufferText(after)
                let offsets = core.newLines.map(\.utf16Range.location)
                pane.setEditingFolds(
                    folds,
                    baseDecorations: .edit(state: compared.editState,
                                           lineCount: offsets.count, ghostBlocks: ghostBlocks),
                    revision: 1
                )
            } else {
                pane.setReviewDocument(NSAttributedString(string: compared.unified.text),
                                       decorations: .review(compared.unified))
            }
            pane.layoutSubtreeIfNeeded()
            pane.scrollView.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            XCTAssertTrue(DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations
            ).contains { $0.index < pane.decorations.rows.count
                && pane.decorations.rows[$0.index].collapsed != nil })
            let gutter = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffGutterView }.first)
            let button = try XCTUnwrap(gutter.accessibilityChildren()?.first as? NSAccessibilityElement)
            var expanded: DiffCollapsedRun?
            pane.onExpandCollapsedRun = { expanded = $0 }
            XCTAssertTrue(button.accessibilityPerformPress())
            XCTAssertNotNil(expanded,
                            "Both read-only and editable folds must expose an AX expand action")
            let separator = try XCTUnwrap(DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations
            ).first { $0.index < pane.decorations.rows.count
                && pane.decorations.rows[$0.index].collapsed != nil })
            expanded = nil
            let windowPoint = pane.textView.convert(
                NSPoint(x: 24, y: separator.frame.midY), to: nil
            )
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: windowPoint,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            pane.textView.mouseDown(with: event)
            XCTAssertNotNil(expanded,
                            "Clicking the actual folded text row must expand in both modes")
            let overlay = try XCTUnwrap(pane.scrollView.contentView.subviews.first {
                String(describing: type(of: $0)) == "DiffFoldOverlayView"
            })
            let bitmap = try XCTUnwrap(
                overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds)?
                    .retagging(with: .sRGB)
            )
            overlay.cacheDisplay(in: overlay.bounds, to: bitmap)
            return bitmap
        }

        for dark in [false, true] {
            let review = try foldedOverlay(dark: dark, editable: false)
            let edit = try foldedOverlay(dark: dark, editable: true)
            XCTAssertEqual(review.pixelsWide, edit.pixelsWide)
            XCTAssertEqual(review.pixelsHigh, edit.pixelsHigh)
            var differing = 0
            var painted = 0
            for y in 0..<min(review.pixelsHigh, edit.pixelsHigh) {
                for x in 0..<min(220, review.pixelsWide, edit.pixelsWide) {
                    let a = review.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? .clear
                    let b = edit.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) ?? .clear
                    if a.alphaComponent > 0.15 { painted += 1 }
                    if abs(a.alphaComponent - b.alphaComponent) > 0.04 ||
                        abs(a.redComponent - b.redComponent) > 0.04 ||
                        abs(a.greenComponent - b.greenComponent) > 0.04 ||
                        abs(a.blueComponent - b.blueComponent) > 0.04 {
                        differing += 1
                    }
                }
            }
            XCTAssertGreaterThan(painted, 200,
                                 "Both layouts must visibly paint a folded separator")
            XCTAssertLessThan(differing, 160,
                              "Read-only and editable xx unmodified lines must share one visual renderer")
        }
    }

    func testFoldCoordinatesFollowNativeNewlinesBeforeDebouncedDiffArrives() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = (0..<1_200).map { "line \($0)\n" }.joined()
        let modified = original
            .replacingOccurrences(of: "line 400\n", with: "changed 400\n")
            .replacingOccurrences(of: "line 700\n", with: "changed 700\n")
        let path = directory.appendingPathComponent("live-fold-lines.txt")
        try Data(original.utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", path.lastPathComponent],
                                            in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"],
                                            in: directory.path).status, 0)
        try Data(modified.utf8).write(to: path)

        let diff = DiffTab(repoRoot: directory.path, path: path.lastPathComponent,
                           source: .worktree, untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        diff.autoSaveSuspendedForClose = true
        try await wait { diff.isEditing && diff.editFoldsReady && diff.editFolds.count >= 3 }
        let surface = DiffNativeSurface(diff: diff)
        surface.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        diff.nativeSurface = surface
        surface.render()
        let textView = try XCTUnwrap(findNativeTextView(in: surface, editable: true)
                                      as? DiffTextView)
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first(where: { $0.textView === textView }))
        let originalFolds = textView.editingFolds
        let foldIndex = try XCTUnwrap(originalFolds.firstIndex {
            $0.range.lowerBound > 400 && $0.range.lowerBound < 700
        })
        let originalOffsets = DiffLineSplitter.lines(of: modified).lines.map(\.utf16Range.location)
        XCTAssertFalse(originalOffsets.isEmpty)
        XCTAssertEqual(Data(textView.string.utf8), Data(modified.utf8))
        let oldRevision = diff.editPresentationRevision
        let editLocation = (modified as NSString).range(of: "changed 400\n").location
            + "changed 400".utf16.count
        textView.insertText("\n", replacementRange: NSRange(location: editLocation, length: 0))
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(diff.editPresentationRevision, oldRevision,
                       "This test must inspect the live 120 ms debounce interval")
        XCTAssertEqual(textView.editingFolds[foldIndex].range.lowerBound,
                       originalFolds[foldIndex].range.lowerBound + 1,
                       "An inserted LF before the fold must shift the native hidden-range mapping immediately")
        XCTAssertEqual(textView.liveGitSourceLineCount, originalOffsets.count + 1,
                       "The live fold geometry must refer to the edited source")
        textView.breakUndoCoalescing()
        textView.insertText("\n", replacementRange: NSRange(location: editLocation, length: 0))
        textView.breakUndoCoalescing()
        XCTAssertEqual(textView.editingFolds[foldIndex].range.lowerBound,
                       originalFolds[foldIndex].range.lowerBound + 2)
        XCTAssertEqual(pane.decorations.rows.count, originalOffsets.count + 2)
        let undo = try XCTUnwrap(textView.undoManager)
        undo.undo()
        let remainingNewlines = textView.string.utf16.count - modified.utf16.count
        XCTAssertTrue((0...1).contains(remainingNewlines),
                      "Native Undo may group adjacent edits, but must undo at least one")
        XCTAssertEqual(textView.editingFolds[foldIndex].range.lowerBound,
                       originalFolds[foldIndex].range.lowerBound + remainingNewlines)
        XCTAssertEqual(pane.decorations.rows.count,
                       originalOffsets.count + remainingNewlines)
        if remainingNewlines == 0 {
            XCTAssertEqual(Data(textView.string.utf8), Data(modified.utf8))
            XCTAssertFalse(diff.isDirty)
        }
        undo.redo()
        XCTAssertEqual(textView.editingFolds[foldIndex].range.lowerBound,
                       originalFolds[foldIndex].range.lowerBound + 2)
        XCTAssertEqual(pane.decorations.rows.count, originalOffsets.count + 2)
        XCTAssertEqual(try Data(contentsOf: path), Data(modified.utf8),
                       "Editing and Undo during debounce must not save or rewrite the Git file")
    }

    func testHiddenEditBecomesVisibleAfterDiffWithoutExpandingOtherContext() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = (0..<320).map { "line \($0)\n" }.joined()
        let modified = original.replacingOccurrences(of: "line 160\n", with: "changed 160\n")
        let file = directory.appendingPathComponent("hidden-live.txt")
        try Data(original.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", file.lastPathComponent],
                                               in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"],
                                               in: directory.path).status, 0)
        try Data(modified.utf8).write(to: file)
        let diff = DiffTab(repoRoot: directory.path, path: file.lastPathComponent,
                           source: .worktree, untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        diff.autoSaveSuspendedForClose = true
        try await wait { diff.isEditing && diff.editFoldsReady
            && diff.editFolds.contains { $0.range.contains(40) }
        }
        let surface = DiffNativeSurface(diff: diff)
        surface.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        diff.nativeSurface = surface
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true)
                                    as? DiffTextView)
        XCTAssertTrue(editor.editingFolds.contains { $0.range.contains(8) })
        let revision = diff.editPresentationRevision
        let change = (modified as NSString).range(of: "line 40")
        editor.insertText("UPDATED 40", replacementRange: change)
        let expected = modified.replacingOccurrences(of: "line 40", with: "UPDATED 40")
        XCTAssertEqual(Data(editor.string.utf8), Data(expected.utf8))
        XCTAssertTrue(editor.editingFolds.contains { $0.range.contains(8) },
                      "Unrelated hidden lines must stay collapsed before Diff recomputation")
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))
        try await wait { diff.editPresentationRevision > revision
            && !diff.editFolds.contains { $0.range.contains(40) }
        }
        XCTAssertTrue(diff.editFolds.contains { $0.range.contains(8) },
                      "An unrelated range must remain folded after async Diff")
        surface.render()
        XCTAssertEqual(Data(editor.string.utf8), Data(expected.utf8))
        await diff.save()
        try await wait { !diff.isLoading && !diff.isDirty }
        XCTAssertEqual(try Data(contentsOf: file), Data(expected.utf8))
        let index = GitCommandExecution.runData(["show", ":" + file.lastPathComponent],
                                                in: directory.path)
        XCTAssertEqual(index.status, 0)
        XCTAssertEqual(index.stdout, Data(original.utf8))
    }

    func testEditingBeforeExpandedContextRetainsItsSourceLinesWithoutOpeningOtherFolds() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = (0..<1_200).map { "line \($0)\n" }.joined()
        let modified = original
            .replacingOccurrences(of: "line 400\n", with: "changed 400\n")
            .replacingOccurrences(of: "line 700\n", with: "changed 700\n")
        let path = directory.appendingPathComponent("stable-fold.txt")
        try Data(original.utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "stable-fold.txt"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data(modified.utf8).write(to: path)

        let tab = DiffTab(repoRoot: directory.path, path: "stable-fold.txt",
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        tab.autoSaveSuspendedForClose = true
        try await wait { tab.isEditing && tab.editFoldsReady && tab.editFolds.count >= 3 }
        let tail = try XCTUnwrap(tab.editFolds.last)
        XCTAssertGreaterThan(tail.range.lowerBound, 700)
        tab.expandRun(tail.separator)
        try await wait { !tab.editFolds.contains { $0.range.contains(720) } }
        XCTAssertTrue(tab.editFolds.contains { $0.range.contains(500) })

        let priorRevision = tab.editPresentationRevision
        let next = modified.replacingOccurrences(of: "line 180\n", with: "changed 180\n")
        try replaceNativeDiffText(tab, with: next)
        try await wait { tab.editPresentationRevision > priorRevision }
        XCTAssertTrue(tab.isDirty)
        XCTAssertFalse(tab.editFolds.contains { $0.range.contains(720) },
                       "Typing before a revealed region must not refold its original source lines")
        XCTAssertTrue(tab.editFolds.contains { $0.range.contains(500) },
                      "Typing elsewhere must not apply a stale fold ordinal to a different region")
        XCTAssertEqual(try Data(contentsOf: path), Data(modified.utf8))

        await tab.save()
        try await wait {
            !tab.isLoading && tab.newContent == next && tab.editFoldsReady
                && !tab.isDirty
        }
        XCTAssertFalse(tab.editFolds.contains { $0.range.contains(720) },
                       "Saving the edited worktree must not collapse a manually revealed baseline range")
        XCTAssertTrue(tab.editFolds.contains { $0.range.contains(500) },
                      "Saving must not unfold unrelated unchanged regions")
        XCTAssertEqual(try Data(contentsOf: path), Data(next.utf8))
        XCTAssertEqual(GitCommandExecution.run(["status", "--porcelain=v1"], in: directory.path).stdout,
                       " M stable-fold.txt\n")

        XCTAssertEqual(GitCommandExecution.run(["add", "stable-fold.txt"], in: directory.path).status, 0)
        let later = next.replacingOccurrences(of: "changed 400\n", with: "revised 400\n")
        try Data(later.utf8).write(to: path)
        tab.reload()
        try await wait { !tab.isLoading && tab.newContent == later && tab.editFoldsReady }
        XCTAssertTrue(tab.editFolds.contains { $0.range.contains(720) },
                      "A new Git index baseline must discard reveals anchored to the previous index")
        XCTAssertEqual(try Data(contentsOf: path), Data(later.utf8))
        XCTAssertEqual(GitCommandExecution.run(["status", "--porcelain=v1"], in: directory.path).stdout,
                       "MM stable-fold.txt\n")
    }

    func testRapidRepeatedFoldClicksRevealDistinctUnchangedLines() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = (0..<1_200).map { "line \($0)\n" }.joined()
        let modified = original.replacingOccurrences(of: "line 400\n", with: "changed 400\n")
        let file = directory.appendingPathComponent("rapid-fold.txt")
        try Data(original.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "rapid-fold.txt"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data(modified.utf8).write(to: file)

        let tab = DiffTab(repoRoot: directory.path, path: "rapid-fold.txt",
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        tab.autoSaveSuspendedForClose = true
        // Fold candidates can precede the first review snapshot. The visible
        // editor accepts clicks only after its native presentation is ready.
        try await wait {
            tab.isEditing && tab.canPresentNativeContent && tab.editFolds.count >= 2
        }
        let tail = try XCTUnwrap(tab.editFolds.last?.separator)
        XCTAssertEqual(tail.direction, .revealDown)
        XCTAssertTrue(tail.baselineRange.contains(550))
        XCTAssertTrue(tail.baselineRange.contains(650))
        tab.expandRun(tail)
        tab.expandRun(tail)
        try await wait {
            tab.editFoldsReady && tab.editFolds.contains { $0.range.contains(650) }
                && !tab.editFolds.contains { $0.range.contains(550) }
        }
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))
    }

    func testFoldedNativeCommandsMatchFullDocumentAndSaveExactBytes() async throws {
        let original = (0..<320).map { "line \($0) 中文👋\n" }.joined()
        let modified = original.replacingOccurrences(of: "line 160", with: "changed 160")
        let source = modified as NSString
        let visible = source.range(of: "changed 160")
        let crossFold = NSRange(
            location: source.range(of: "line 154").location,
            length: NSMaxRange(visible) - source.range(of: "line 154").location
        )
        let hiddenMatch = source.range(of: "line 20 中文👋")
        let commands: [(String, @MainActor (NSTextView) -> Void)] = [
            ("visibleInsert", { $0.insertText("插入", replacementRange: NSRange(location: visible.location, length: 0)) }),
            ("visiblePaste", { $0.insertText("粘贴\r\n👩🏽‍💻", replacementRange: visible) }),
            ("visibleDelete", {
                $0.setSelectedRange(NSRange(location: visible.location + 3, length: 0))
                $0.deleteBackward(nil)
            }),
            ("composition", {
                $0.setSelectedRange(visible)
                $0.setMarkedText("n", selectedRange: NSRange(location: 1, length: 0), replacementRange: .notFound)
                $0.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: .notFound)
                $0.insertText("你", replacementRange: .notFound)
                $0.unmarkText()
            }),
            ("explicitCrossFoldReplacement", {
                $0.setSelectedRange(crossFold)
                $0.insertText("跨区替换", replacementRange: .notFound)
            }),
            ("explicitHiddenSearchReplacement", {
                $0.setSelectedRange(hiddenMatch)
                $0.insertText("找到的隐藏内容", replacementRange: .notFound)
            }),
            ("explicitSelectAll", {
                $0.selectAll(nil)
                $0.insertText("完整替换\r\n尾👋", replacementRange: .notFound)
            }),
            ("multipleSelections", {
                $0.selectedRanges = [NSValue(range: visible),
                                     NSValue(range: source.range(of: "line 161"))]
                $0.insertText("多选区", replacementRange: .notFound)
            })
        ]
        for (label, command) in commands {
            let directory = try repository()
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("folded-commands.txt")
            try Data(original.utf8).write(to: path)
            XCTAssertEqual(GitCommandExecution.run(["add", "--", path.lastPathComponent], in: directory.path).status, 0)
            XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
            let indexBefore = GitCommandExecution.runData(["show", ":" + path.lastPathComponent], in: directory.path)
            XCTAssertEqual(indexBefore.status, 0)
            XCTAssertEqual(indexBefore.stdout, Data(original.utf8))
            try Data(modified.utf8).write(to: path)
            let diff = DiffTab(repoRoot: directory.path, path: path.lastPathComponent,
                               source: .worktree, untracked: false, origPath: nil,
                               backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                               preferences: try isolatedPreferences())
            diff.autoSaveSuspendedForClose = true
            try await wait { diff.canPresentNativeContent && diff.editFoldsReady && !diff.editFolds.isEmpty }
            XCTAssertTrue(diff.editFolds.contains { $0.range.contains(20) })
            XCTAssertTrue(diff.editFolds.contains { $0.range.contains(154) })
            XCTAssertFalse(diff.editFolds.contains { $0.range.contains(160) })

            let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 800, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let surface = DiffNativeSurface(diff: diff)
            diff.nativeSurface = surface
            window.contentView = surface
            surface.render()
            window.orderFront(nil)
            surface.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
            XCTAssertTrue(editor.window === window)
            XCTAssertFalse(editor.editingFolds.isEmpty)
            XCTAssertEqual(Data(editor.string.utf8), Data(modified.utf8))
            let reference = NativeCodeTextView()
            reference.string = modified
            command(reference)
            if label == "multipleSelections" {
                XCTAssertEqual(Data(reference.string.utf8), Data(modified
                    .replacingOccurrences(of: "changed 160", with: "多选区")
                    .replacingOccurrences(of: "line 161", with: "多选区").utf8))
            }
            command(editor)
            editor.breakUndoCoalescing()
            let expected = Data(reference.string.utf8)
            XCTAssertNotEqual(expected, Data(modified.utf8), label)
            XCTAssertEqual(Data(editor.string.utf8), expected, label)
            XCTAssertEqual(Data(diff.editedNewContent.utf8), expected, label)
            XCTAssertEqual(try Data(contentsOf: path), Data(modified.utf8), label)
            let undo = try XCTUnwrap(editor.undoManager)
            XCTAssertTrue(undo.canUndo, label)
            undo.undo()
            XCTAssertEqual(Data(editor.string.utf8), Data(modified.utf8), label)
            XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(modified.utf8), label)
            XCTAssertFalse(diff.isDirty, label)
            undo.redo()
            XCTAssertEqual(Data(editor.string.utf8), expected, label)
            XCTAssertEqual(Data(diff.editedNewContent.utf8), expected, label)
            XCTAssertTrue(diff.isDirty, label)
            await diff.save()
            XCTAssertNil(diff.saveError, label)
            XCTAssertEqual(try Data(contentsOf: path), expected, label)
            let indexAfter = GitCommandExecution.runData(["show", ":" + path.lastPathComponent], in: directory.path)
            XCTAssertEqual(indexAfter.status, 0)
            XCTAssertEqual(indexAfter.stdout, indexBefore.stdout, label)
            print("AUDIT_DIFF_FOLDED_COMMAND action=\(label) fullDocumentBytes=\(expected.count) undoRedoAndSave=true")
        }
    }

    func testWorktreeFoldedEditorKeepsFoldsOnClickAndExpandsOnlyOnSeparator() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = (0..<320).map { "line \($0)\n" }.joined()
        let modified = original.replacingOccurrences(of: "line 160\n", with: "changed 160\n")
        let path = directory.appendingPathComponent("folded.txt")
        try Data(original.utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "folded.txt"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data(modified.utf8).write(to: path)

        let tab = DiffTab(repoRoot: directory.path, path: "folded.txt", source: .worktree,
                          untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                          workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { tab.display != nil && tab.editDecorations.rows.count == 320 }
        XCTAssertNil(tab.display?.review)
        let foldMapping = tab.editFolds
        XCTAssertFalse(foldMapping.isEmpty,
                       "Fold mapping from actual Git new-line numbers must retain hidden intervals")
        tab.autoSaveSuspendedForClose = true
        let window = NSWindow(contentRect: NSRect(x: -930, y: -930, width: 800, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: tab))
        window.contentView = host
        window.orderFront(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.nativeSurface != nil
        }
        let surface = try XCTUnwrap(tab.nativeSurface)
        let visible = surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .filter { !$0.isHidden }
        XCTAssertEqual(visible.count, 1)
        let editor = try XCTUnwrap(visible.first)
        XCTAssertTrue(editor.textView.isEditable,
                      "The folded presentation must itself be the editable source document")
        XCTAssertEqual(editor.textView.string, modified)
        XCTAssertFalse(tab.isDirty)
        XCTAssertFalse(tab.showsCanonicalComparison)
        XCTAssertFalse(editor.textView.editingFolds.isEmpty,
                       "native fold mapping: \(foldMapping.count), dirty: \(tab.isDirty), editing: \(tab.isEditing), canonical: \(tab.showsCanonicalComparison), source: \(tab.editDecorations.rows.count)")
        XCTAssertTrue(editor.decorations.rows.contains { $0.collapsed != nil })
        editor.layoutSubtreeIfNeeded()
        editor.scrollView.layoutSubtreeIfNeeded()
        editor.textView.layoutSubtreeIfNeeded()
        let visibleRows = DiffRowGeometry.visibleRows(textView: editor.textView,
                                                      decorations: editor.decorations)
        XCTAssertTrue(visibleRows.contains {
            $0.index < editor.decorations.rows.count &&
                editor.decorations.rows[$0.index].collapsed != nil
        }, "Native folded editor must expose real visible separator rows; visible indexes: \(visibleRows.map(\.index)), fold indexes: \(editor.textView.editingFolds.map { $0.range.lowerBound })")
        let before = editor.textView.editingFolds
        let surfaceID = ObjectIdentifier(editor.textView)
        editor.textView.setSelectedRange(NSRange(location: 30, length: 0))
        window.makeFirstResponder(editor.textView)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(editor.textView.editingFolds, before,
                       "Moving the caret and focusing editable code must not unfold context")
        XCTAssertEqual(ObjectIdentifier(editor.textView), surfaceID)
        let gutter = try XCTUnwrap(editor.subviews.compactMap { $0 as? DiffGutterView }.first)
        let previousDisplay = tab.display?.id
        let previousRevision = tab.editPresentationRevision
        tab.expandRun(try XCTUnwrap(before.first).separator)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.display?.id != previousDisplay
                && tab.editPresentationRevision != previousRevision
        }
        XCTAssertNil(tab.display?.review)
        let updatedFolds = tab.editFolds
        XCTAssertLessThan(updatedFolds.reduce(0) { $0 + $1.range.count - 1 },
                          before.reduce(0) { $0 + $1.range.count - 1 },
                          "Explicit expansion must reveal actual source paragraphs")
        try await wait {
            host.layoutSubtreeIfNeeded()
            return editor.textView.editingFolds == updatedFolds
        }
        let next = try XCTUnwrap(updatedFolds.first)
        editor.scrollToRow(next.range.lowerBound)
        host.layoutSubtreeIfNeeded()
        let visibleRowsAfterExpansion = DiffRowGeometry.visibleRows(
            textView: editor.textView, decorations: editor.decorations
        )
        let expectedLabels = visibleRowsAfterExpansion.compactMap { row -> String? in
            guard editor.decorations.rows.indices.contains(row.index),
                  let fold = editor.decorations.rows[row.index].collapsed else { return nil }
            return DiffCollapsedRunLabel.expandAction(hiddenLines: fold.hiddenLines)
        }
        XCTAssertFalse(expectedLabels.isEmpty,
                       "Expanded native Diff must retain a visible AX fold button")
        let actualLabels = (gutter.accessibilityChildren() ?? []).compactMap {
            ($0 as? NSAccessibilityElement)?.accessibilityLabel()
        }
        XCTAssertEqual(actualLabels, expectedLabels,
                       "Accessibility must reflect current visible folds, not a stale first child")
        XCTAssertEqual(ObjectIdentifier(editor.textView), surfaceID)
        XCTAssertEqual(editor.textView.string, modified)
        XCTAssertTrue(tab.isEditing)
        XCTAssertFalse(tab.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(modified.utf8))
    }

    func testSplitBaselineIsNotReplacedByRightSideInlineEditingOrLeftFocus() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("split.swift")
        let original = (0..<140).map { "let value_\($0) = \($0)\n" }.joined()
        try Data(original.utf8).write(to: file)
        for arguments in [["add", "split.swift"], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let modified = original.replacingOccurrences(
            of: "let value_75 = 75\n", with: "let changedValue = 75\n"
        ).replacingOccurrences(
            of: "let value_105 = 105\n",
            with: "let value_105 = 105\nlet newlyAdded = 100\n"
        )
        try Data(modified.utf8).write(to: file)
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let tab = DiffTab(
            repoRoot: directory.path, path: "split.swift", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        tab.autoSaveSuspendedForClose = true
        try await wait { tab.editableBaseline != nil && tab.editFoldsReady }
        let window = NSWindow(
            contentRect: NSRect(x: -920, y: -920, width: 900, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: tab))
        window.contentView = host
        window.orderFront(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.nativeSurface?.subviews.compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden }.count == 2
        }
        let surface = try XCTUnwrap(tab.nativeSurface)
        let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }
        let left = try XCTUnwrap(panes.first { !$0.isHidden && !$0.textView.isEditable })
        let right = try XCTUnwrap(panes.first { !$0.isHidden && $0.textView.isEditable })
        let storage = try XCTUnwrap(left.textView.textStorage)
        let originalLeft = NSAttributedString(attributedString: storage)
        let didReplaceText = expectation(
            forNotification: NSTextStorage.didProcessEditingNotification, object: storage
        ) { notification in
            (notification.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true
        }
        didReplaceText.isInverted = true
        let previousID = try XCTUnwrap(tab.editableBaseline?.id)
        XCTAssertTrue(window.makeFirstResponder(right.textView))
        let caret = (right.textView.string as NSString).range(of: "newlyAdded").location
        right.textView.insertText("typing", replacementRange: NSRange(location: caret, length: 0))
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.editableBaseline?.id != previousID
                && left.renderedDisplayID == tab.editableBaseline?.id
        }
        XCTAssertEqual(left.textView.string, originalLeft.string,
                       "Right-side edits must not rewrite the unchanged left source")
        let baseline = try XCTUnwrap(tab.editableBaseline)
        XCTAssertEqual(storage.string, baseline.document.text)
        XCTAssertEqual(left.decorations.rows.map(\.emphasis),
                       DiffDecorations.review(baseline.document).rows.map(\.emphasis),
                       "Left-side emphasis changes must still be applied")
        XCTAssertTrue(window.makeFirstResponder(left.textView))
        host.layoutSubtreeIfNeeded()
        await fulfillment(of: [didReplaceText], timeout: 0.3)
        XCTAssertTrue(left.textView.textStorage === storage)
        XCTAssertEqual(left.textView.string, originalLeft.string)

        // Adding a whole source line legitimately inserts filler on the left.
        // This still must not replace the existing TextKit document wholesale.
        let beforeNewline = try XCTUnwrap(tab.editableBaseline?.id)
        let updatedLeft = left.textView.string
        let nextCaret = (right.textView.string as NSString).range(of: "newlyAdded").location
        right.textView.insertText("let addedRow = 1\n", replacementRange: NSRange(
            location: nextCaret, length: 0
        ))
        try await wait {
            host.layoutSubtreeIfNeeded()
            return tab.editableBaseline?.id != beforeNewline
                && left.renderedDisplayID == tab.editableBaseline?.id
        }
        XCTAssertNotEqual(left.textView.string, updatedLeft)
        XCTAssertTrue(left.textView.textStorage === storage)
        XCTAssertEqual(storage.string, try XCTUnwrap(tab.editableBaseline).document.text)
        XCTAssertTrue(left.textView.textLayoutManager != nil)
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))

        // Clicking the red read-only side after typing also triggers the
        // editor's focus-loss save and Git reload; neither may unmount it.
        tab.autoSaveSuspendedForClose = false
        XCTAssertTrue(window.makeFirstResponder(right.textView))
        let saveCaret = (right.textView.string as NSString).range(of: "newlyAdded").location
        right.textView.insertText("edited", replacementRange: NSRange(location: saveCaret,
                                                                        length: 0))
        XCTAssertTrue(tab.isDirty)
        let monitor = Task { @MainActor in
            var unavailable = 0
            for _ in 0..<350 {
                host.layoutSubtreeIfNeeded()
                if !tab.canPresentNativeContent || surface.superview == nil
                    || left.isHidden || right.isHidden
                    || left.textView.textLayoutManager == nil {
                    unavailable += 1
                }
                try? await Task.sleep(for: .milliseconds(2))
            }
            return unavailable
        }
        XCTAssertTrue(window.makeFirstResponder(left.textView))
        try await wait {
            host.layoutSubtreeIfNeeded()
            guard let current = try? Data(contentsOf: file) else { return false }
            return !tab.isDirty && current != Data(modified.utf8)
                && tab.nativeSurface === surface && !left.isHidden
                && !tab.isLoading && tab.editFoldsReady && tab.display != nil
        }
        let unavailableCount = await monitor.value
        XCTAssertEqual(unavailableCount, 0,
                       "Autosave and Git reload must keep both native Split panes visible")
        XCTAssertTrue(left.textView.textStorage === storage)
        XCTAssertEqual(storage.string, try XCTUnwrap(tab.editableBaseline).document.text)
        let deletion = try XCTUnwrap(left.decorations.rows.firstIndex { $0.kind == .removed })
        left.scrollToRow(deletion)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(left.bitmapImageRepForCachingDisplay(in: left.bounds)?
            .retagging(with: .sRGB))
        left.cacheDisplay(in: left.bounds, to: bitmap)
        let row = try XCTUnwrap(DiffRowGeometry.visibleRows(
            textView: left.textView, decorations: left.decorations
        ).first { $0.index == deletion })
        XCTAssertGreaterThan(sourceGlyphPixelVariety(
            bitmap, in: left,
            at: NSPoint(x: 95, y: row.frame.midY - left.scrollOffset.y)
        ), 3, "The removed row must still paint its text after focus-loss save")
    }

    func testReviewProjectionRetainsExactUTF16WhenReplacingUnicode() throws {
        let surrogateChange = try XCTUnwrap(NativeCodeTextView.changedTextRanges(
            from: "start \u{1F600} end" as NSString, to: "start \u{1FA00} end" as NSString
        ))
        XCTAssertEqual(surrogateChange.old.length, 2)
        XCTAssertEqual(surrogateChange.new.length, 2)
        XCTAssertNotNil(NativeCodeTextView.changedTextRanges(
            from: "Café" as NSString, to: "Cafe\u{0301}" as NSString
        ))
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let paragraph = DiffTypography.paragraphStyle(for: font)
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -920, y: -920, width: 690, height: 340),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.applyTypography(font: font, paragraphStyle: paragraph, textColor: .textColor)
        let context = String(repeating: "unchanged line\n", count: 120)
        let initial = context + "Cafe\u{0301} 🍎\n" + context
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.textColor
        ]
        let decorations = DiffDecorations.empty
        pane.setReviewDocument(NSAttributedString(string: initial, attributes: attributes),
                               decorations: decorations)
        pane.layoutSubtreeIfNeeded()
        let storage = try XCTUnwrap(pane.textView.textStorage)
        let layout = pane.textView.nativeLayoutManager
        for changed in [context + "Café 🍏\n" + context,
                        context + "Cafe\u{0301} 🍎\n" + context,
                        context + "Cafe\u{0301} 🍎\nnew line\n" + context,
                        initial] {
            pane.setReviewDocument(NSAttributedString(string: changed, attributes: attributes),
                                   decorations: decorations)
            pane.layoutSubtreeIfNeeded()
            XCTAssertTrue(pane.textView.string.utf16.elementsEqual(changed.utf16))
            XCTAssertTrue(pane.textView.textStorage === storage)
            XCTAssertTrue(pane.textView.nativeLayoutManager === layout)
        }
    }

    func testEditableSplitAlignsFullWorktreeWithReadOnlyBaselineAcrossFoldedContext() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = (0..<900).map { "line \($0)\n" }.joined()
        let file = directory.appendingPathComponent("large.txt")
        try Data(original.utf8).write(to: file)
        for arguments in [["add", "large.txt"], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let modified = original.replacingOccurrences(of: "line 600\n", with: "changed 600\n")
        try Data(modified.utf8).write(to: file)
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let tab = DiffTab(
            repoRoot: directory.path, path: "large.txt", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait { tab.display != nil && tab.editDecorations.rows.count == 900 }
        tab.autoSaveSuspendedForClose = true
        let window = NSWindow(contentRect: NSRect(x: -930, y: -930, width: 800, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: tab))
        window.contentView = host
        window.orderFront(nil)
        try await wait {
            let panes = tab.nativeSurface?.subviews.compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden } ?? []
            return panes.count == 2
        }
        let surface = try XCTUnwrap(tab.nativeSurface)
        let compactPanes = surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .filter { !$0.isHidden }
        XCTAssertEqual(compactPanes.filter { $0.textView.isEditable }.count, 1)
        let baseline = try XCTUnwrap(compactPanes.first { !$0.textView.isEditable })
        let editor = try XCTUnwrap(compactPanes.first { $0.textView.isEditable })
        XCTAssertTrue(baseline.decorations.rows.contains { $0.collapsed != nil })
        XCTAssertTrue(editor.decorations.rows.contains { $0.collapsed != nil })
        XCTAssertFalse(editor.textView.editingFolds.isEmpty)
        let originalFolds = editor.textView.editingFolds
        XCTAssertLessThan(baseline.decorations.rows.count, editor.decorations.rows.count,
                          "Only the editable source owns all physical lines")
        XCTAssertEqual(editor.textView.string, modified)
        let content = editor.textView.nativeContentManager
        let offset = try XCTUnwrap(editor.textView.liveGitOffset(forLine: 599))
        let sourceRange = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1), in: content))
        let layout = editor.textView.nativeLayoutManager
        layout.ensureLayout(for: sourceRange)
        let changedFragment = try XCTUnwrap(layout.textLayoutFragment(for: sourceRange.location))
        XCTAssertLessThan(changedFragment.layoutFragmentFrame.minY, 600,
                          "Folded TextKit layout must remove the physical height of hidden lines")
        try await wait {
            host.layoutSubtreeIfNeeded()
            return editor.textView.window === window
        }
        XCTAssertTrue(window.makeFirstResponder(editor.textView))
        XCTAssertTrue(window.firstResponder === editor.textView,
                      "Split focus must reach the mounted native worktree editor")
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(editor.textView.editingFolds.isEmpty,
                       "Split editor focus must not unfold unchanged lines")
        let previousID = tab.editableBaseline?.id
        let caret = (modified as NSString).range(of: "changed 600").location
        editor.textView.insertText("new line\n", replacementRange: NSRange(location: caret, length: 0))
        try await wait {
            tab.editableBaseline?.id != previousID && tab.editDecorations.rows.count == 901
        }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return editor.textView.editingFolds != originalFolds
                && baseline.decorations.rows.contains { $0.collapsed != nil }
        }
        XCTAssertTrue(tab.isDirty)
        XCTAssertGreaterThan(editor.textView.editingFolds.last?.range.lowerBound ?? -1,
                             originalFolds.last?.range.lowerBound ?? -1,
                             "A newline before a later fold must shift the actual hidden source lines")
        XCTAssertEqual(editor.textView.string,
                       (modified as NSString).replacingCharacters(
                           in: NSRange(location: caret, length: 0), with: "new line\n"))
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8),
                       "Typing into a diff cannot write the file before an explicit save")
        editor.textView.undoManager?.undo()
        try await wait { !tab.isDirty }
        XCTAssertEqual(editor.textView.string, modified)
        XCTAssertFalse(editor.textView.editingFolds.isEmpty)
    }

    func testEditableSplitUsesEmptyCaretRowForFirstRemovedFileLine() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("empty.txt")
        try Data("first\nsecond\nthird\n".utf8).write(to: path)
        for arguments in [["add", "empty.txt"], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        try Data().write(to: path)
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let tab = DiffTab(
            repoRoot: directory.path, path: "empty.txt", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait { tab.editableBaseline != nil && !tab.editDecorations.rows.isEmpty }
        let originalRows = try XCTUnwrap(tab.editableBaseline).document.rows.count
        XCTAssertEqual(originalRows, 3)
        XCTAssertEqual(tab.editDecorations.rows.count, 1)
        XCTAssertEqual(
            originalRows,
            tab.editDecorations.rows.count
                + tab.editDecorations.ghostsByAnchor.values.reduce(0) { $0 + $1.lineCount },
            "An empty editor already owns one real cursor row; Split must not add a fourth row"
        )
        XCTAssertEqual(try Data(contentsOf: path), Data())
    }

    func testNativeEditableDiffPaintsDeletedGhostRowsInBothThemes() throws {
        let old = "first\nold value\nlast\n"
        let current = "first\nnew value\nlast\n"
        let core = DiffCore.compute(oldText: old, newText: current)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        let starts = DiffLineSplitter.lines(of: current).lines.map(\.utf16Range.location)
        for dark in [false, true] {
            let pane = DiffCodePaneView(mode: .edit, gutterLayout: .newOnly)
            let window = NSWindow(
                contentRect: NSRect(x: -920, y: -920, width: 680, height: 300),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = pane
            window.orderFront(nil)
            let scheme = DiffColorScheme.current(dark: dark)
            let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            let foreground = Theme.terminal(dark: dark).foregroundNSColor
            pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                                 textColor: foreground)
            pane.setEditBufferText(current)
            let ghostSource = DiffDecorations.GhostBlock.Source(
                id: UUID(), text: old as NSString, foreground: foreground, emphasis: scheme.removedEmphasis
            )
            pane.decorations = .edit(
                state: state, lineCount: starts.count,
                ghostBlocks: state.ghosts.map { .removed($0, source: ghostSource) }
            )
            XCTAssertEqual(state.ghosts.first?.lines.count, 1)
            XCTAssertFalse(state.addedEmphasis.isEmpty)
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                .retagging(with: .sRGB))
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            let expected = try XCTUnwrap(scheme.removedRow.usingColorSpace(.sRGB))
            let matching = sRGBColumn(bitmap, x: Int(5 * CGFloat(bitmap.pixelsWide) / pane.bounds.width)).reduce(0) { total, sample in
                let isRemoval = abs((sample.greenComponent - sample.redComponent)
                    - (expected.greenComponent - expected.redComponent)) < 0.03
                    && abs((sample.blueComponent - sample.redComponent)
                        - (expected.blueComponent - expected.redComponent)) < 0.03
                return total + (isRemoval ? 1 : 0)
            }
            XCTAssertGreaterThan(matching, 8,
                                 "Editable diff deletion ghosts must retain their red gutter, dark=\(dark)")
            let scale = CGFloat(bitmap.pixelsWide) / pane.bounds.width
            func matches(_ pixel: NSColor, _ color: NSColor) -> Bool {
                abs(pixel.redComponent - color.redComponent) < 0.04
                    && abs(pixel.greenComponent - color.greenComponent) < 0.04
                    && abs(pixel.blueComponent - color.blueComponent) < 0.04
            }
            let body = sRGBColumn(bitmap, x: bitmap.pixelsWide - 50)
            for tint in [scheme.removedRow, scheme.addedRow] {
                let color = try XCTUnwrap(tint.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(body.filter { matches($0, color) }.count, 8,
                                     "Editable added rows and deletion ghosts must retain their full-width tints")
            }
            let gutter = sRGBColumn(bitmap, x: Int(5 * scale))
            let added = try XCTUnwrap(scheme.addedRow.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(gutter.filter { matches($0, added) }.count, 8)
            let start = Int((pane.scrollView.frame.minX + 2) * scale)
            let end = Int((pane.scrollView.frame.minX + 80) * scale)
            let glyphArea = (start..<end).flatMap { sRGBColumn(bitmap, x: $0) }
            for emphasis in [scheme.removedEmphasis, scheme.addedEmphasis] {
                let color = try XCTUnwrap(emphasis.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(glyphArea.filter { matches($0, color) }.count, 8,
                                     "Both deleted and added text must retain word emphasis")
            }
            XCTAssertEqual(pane.textView.string, current)
            window.close()
        }
    }

    func testLateGhostDecorationKeepsLiveSourceRowsAtCurrentPositions() throws {
        let source = (0..<120).map { "row \($0)\n" }.joined()
        let offsets = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: .init(x: -900, y: -900, width: 700, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        pane.setEditBufferText(source)

        func applyGhost(anchor: Int?, count: Int) {
            let ghosts: [DiffDecorations.GhostBlock] = anchor.map { anchor in
                [.fixture(anchorLine: anchor, firstOldLine: anchor + 1,
                       lines: (0..<count).map { "deleted \($0)" })]
            } ?? []
            pane.decorations = .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: offsets.count, ghostBlocks: ghosts
            )
            pane.layoutSubtreeIfNeeded()
        }
        func realRowY(_ row: Int) throws -> CGFloat {
            let offset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: row))
            let content = pane.textView.nativeContentManager
            let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1), in: content))
            let layout = pane.textView.nativeLayoutManager
            layout.ensureLayout(for: range)
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
            return fragment.layoutFragmentFrame.minY + pane.textView.textContainerInset.height
        }

        applyGhost(anchor: nil, count: 0)
        XCTAssertEqual(try realRowY(40), 40 * style.maximumLineHeight, accuracy: 1)
        applyGhost(anchor: 40, count: 2)
        XCTAssertEqual(try realRowY(39), 39 * style.maximumLineHeight, accuracy: 1)
        XCTAssertEqual(try realRowY(40), 42 * style.maximumLineHeight, accuracy: 1,
                       "A live row must move down when deleted lines are inserted before it")
        applyGhost(anchor: 45, count: 8)
        XCTAssertEqual(try realRowY(40), 40 * style.maximumLineHeight, accuracy: 1,
                       "Moving a deletion block must not retain old cached source coordinates")
        XCTAssertEqual(try realRowY(45), 53 * style.maximumLineHeight, accuracy: 1)
        applyGhost(anchor: nil, count: 0)
        XCTAssertEqual(try realRowY(45), 45 * style.maximumLineHeight, accuracy: 1)
        let emptyDecorations = pane.decorations
        let fold = DiffEditFold(range: 20..<40, separator: DiffCollapsedRun(
            baselineRange: 20..<40, direction: .both
        ))
        pane.setEditingFolds([fold], baseDecorations: emptyDecorations, revision: 1)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(try realRowY(40), 21 * style.maximumLineHeight, accuracy: 1,
                       "Folding previously laid-out paragraphs must update later rows")
        pane.setEditingFolds([], baseDecorations: emptyDecorations, revision: 2)
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(try realRowY(40), 40 * style.maximumLineHeight, accuracy: 1)
        XCTAssertEqual(pane.textView.string, source)
    }

    func testCachedGhostLayoutFollowsLiveUTF16OffsetsAfterInlineUnicodeEdit() throws {
        let source = (0..<32).map { "let newAdded\($0) = \($0)\n" }.joined()
        let offsets = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: .init(x: -950, y: -950, width: 720, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let rowHeight = style.maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        pane.setEditBufferText(source)
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: offsets.count,
            ghostBlocks: [.fixture(anchorLine: 12, firstOldLine: 12,
                                lines: (0..<8).map { "deleted \($0)" })]
        )
        pane.layoutSubtreeIfNeeded()
        let content = pane.textView.nativeContentManager
        let layout = pane.textView.nativeLayoutManager
        func fragment(_ row: Int) throws -> NSTextLayoutFragment {
            let offset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: row))
            let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1), in: content))
            layout.ensureLayout(for: range)
            return try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        }
        let beforeDeletion = try fragment(11)
        let afterDeletion = try fragment(12)
        XCTAssertEqual(beforeDeletion.layoutFragmentFrame.height, 9 * rowHeight, accuracy: 1)
        XCTAssertEqual(afterDeletion.layoutFragmentFrame.minY, 20 * rowHeight, accuracy: 1)

        func verifyVisibleRows(ghostRows: Int = 8) throws {
            XCTAssertEqual(beforeDeletion.layoutFragmentFrame.height,
                           CGFloat(1 + ghostRows) * rowHeight, accuracy: 1,
                           "Cached fragment must use the current Ghost height after edits")
            XCTAssertEqual(afterDeletion.layoutFragmentFrame.minY,
                           CGFloat(12 + ghostRows) * rowHeight, accuracy: 1,
                           "Cached fragment must not fall onto the preceding live row")
            for row in 10...17 {
                let expected = CGFloat(row + (row >= 12 ? ghostRows : 0)) * rowHeight
                XCTAssertEqual(try fragment(row).layoutFragmentFrame.minY, expected, accuracy: 1)
            }
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                .retagging(with: .sRGB))
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            let visible = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                      decorations: pane.decorations)
            for row in [11, 12, 13] {
                let visual = try XCTUnwrap(visible.first { $0.index == row })
                XCTAssertGreaterThan(sourceGlyphPixelVariety(
                    bitmap, in: pane,
                    at: NSPoint(x: 95, y: visual.frame.midY - pane.scrollOffset.y)
                ), 3, "Row \(row) must have independently visible text pixels")
            }
        }

        // The source row counts do not change. Inserting Unicode, ASCII, and
        // deleting them shifts later UTF-16 offsets in both directions.
        for inserted in ["测试🙂", "阿斯顿", "1234567890"] {
            let lineStart = try XCTUnwrap(pane.textView.liveGitOffset(forLine: 10))
            let location = lineStart + "let newAdded10 = 10".utf16.count
            let insertion = NSRange(location: location, length: 0)
            pane.textView.textStorage?.replaceCharacters(in: insertion, with: inserted)
            pane.applyLiveNativeEdit(previousRange: insertion, replacement: inserted)
            try verifyVisibleRows()
            XCTAssertTrue(pane.textView.string.contains("let newAdded10 = 10\(inserted)"))

            let deletion = NSRange(location: location, length: inserted.utf16.count)
            pane.textView.textStorage?.replaceCharacters(in: deletion, with: "")
            pane.applyLiveNativeEdit(previousRange: deletion, replacement: "")
            try verifyVisibleRows()
            XCTAssertEqual(pane.textView.string, source)
        }
        pane.decorations = .edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: offsets.count, ghostBlocks: []
        )
        pane.layoutSubtreeIfNeeded()
        try verifyVisibleRows(ghostRows: 0)
        let lineStart = try XCTUnwrap(pane.textView.liveGitOffset(forLine: 10))
        let insertion = NSRange(location: lineStart + "let newAdded10 = 10".utf16.count,
                                length: 0)
        pane.textView.textStorage?.replaceCharacters(in: insertion, with: "测试🙂")
        pane.applyLiveNativeEdit(previousRange: insertion, replacement: "测试🙂")
        try verifyVisibleRows(ghostRows: 0)
        XCTAssertTrue(pane.textView.string.contains("let newAdded10 = 10测试🙂"))
    }

    func testLargeDeletionPaintsEveryReservedRowBeforeNewLines() throws {
        let prefix = (0..<578).map { "keep \($0)\n" }.joined()
        let removed = (0..<18).map { "deleted code \($0)\n" }.joined()
        let added = (0..<9).map { "new code \($0)\n" }.joined()
        let suffix = (0..<30).map { "tail \($0)\n" }.joined()
        let before = prefix + removed + suffix
        let after = prefix + added + suffix
        let core = DiffCore.compute(oldText: before, newText: after)
        let compared = DiffComputation.build(core: core, revealedLines: [])
        let state = compared.editState
        let block = try XCTUnwrap(state.ghosts.first)
        XCTAssertEqual(block.anchorLine, 578)
        XCTAssertEqual(block.lines.count, 18)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let ghost = try XCTUnwrap(DiffDecorations.GhostBlock.fixture([block], original: before).first)
        let empty = DiffDecorations.edit(
            state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
            lineCount: core.newLines.count, ghostBlocks: []
        )
        let full = DiffDecorations.edit(
            state: state,
            lineCount: core.newLines.count, ghostBlocks: [ghost]
        )
        let folds = DiffEditFold.sourceFolds(in: compared.unified, lineCount: core.newLines.count)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(
            contentRect: .init(x: -900, y: -900, width: 720, height: 330),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .textColor)
        pane.setEditBufferText(after)
        pane.setEditingFolds(folds, baseDecorations: empty, revision: 1)
        pane.layoutSubtreeIfNeeded()
        pane.scrollToRow(block.anchorLine)
        // Simulate delayed presentation: update the same TextKit owner after
        // it has already materialized source rows without deletion space.
        pane.setEditingFolds(folds, baseDecorations: full, revision: 2)
        pane.layoutSubtreeIfNeeded()
        pane.scrollToRow(block.anchorLine)
        let offset = try XCTUnwrap(pane.textView.liveGitOffset(forLine: block.anchorLine))
        let content = pane.textView.nativeContentManager
        let range = try XCTUnwrap(NSTextRange(NSRange(location: offset, length: 1), in: content))
        let layout = pane.textView.nativeLayoutManager
        layout.ensureLayout(for: range)
        let source = try XCTUnwrap(layout.textLayoutFragment(for: range.location))
        let sourceY = source.layoutFragmentFrame.minY + pane.textView.textContainerInset.height
        pane.setVerticalScrollOffset(max(0, sourceY - 10 * style.maximumLineHeight))
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        let visible = DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations
        )
        let clip = pane.scrollView.contentView.bounds
        for sourceRow in 578..<587 {
            let row = try XCTUnwrap(visible.first {
                $0.index == sourceRow && $0.frame.intersects(clip)
            }, "New row \(sourceRow) must be visible after reserving deletion space")
            XCTAssertGreaterThan(sourceGlyphPixelVariety(
                bitmap, in: pane,
                at: NSPoint(x: 95, y: row.frame.midY - pane.scrollOffset.y)
            ), 3, "New row \(sourceRow) must paint text")
        }
        let dark = pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let removedColor = try XCTUnwrap(DiffColorScheme.current(dark: dark)
            .removedRow.usingColorSpace(.sRGB))
        let colors = sRGBColumn(bitmap, x: Int(5 * CGFloat(bitmap.pixelsWide) / pane.bounds.width))
        let tinted = colors.filter { pixel in
            abs((pixel.greenComponent - pixel.redComponent)
                - (removedColor.greenComponent - removedColor.redComponent)) < 0.03
                && abs((pixel.blueComponent - pixel.redComponent)
                    - (removedColor.blueComponent - removedColor.redComponent)) < 0.03
        }.count
        XCTAssertGreaterThan(tinted, Int(7 * style.maximumLineHeight),
                             "Deleted rows must retain their gutter highlights")
        XCTAssertEqual(pane.textView.string, after)
    }

    func testFoldedEditableDiffDrawsRemovalGhostBesideChangedSource() throws {
        let before = (0..<500).map { "line \($0)\n" }.joined()
        let after = before.replacingOccurrences(of: "line 250\n", with: "changed 250\n")
        let core = DiffCore.compute(oldText: before, newText: after)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        let folds = DiffEditFold.sourceFolds(
            in: DiffComputation.build(core: core, revealedLines: []).unified,
            lineCount: core.newLines.count
        )
        XCTAssertFalse(folds.isEmpty)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: .init(x: -930, y: -930, width: 680, height: 330),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(after)
        let offsets = core.newLines.map(\.utf16Range.location)
        let removed = try XCTUnwrap(state.ghosts.first)
        XCTAssertEqual(removed.anchorLine, 250)
        let base = DiffDecorations.edit(
            state: state, lineCount: offsets.count,
            ghostBlocks: [
                .fixture(anchorLine: removed.anchorLine, firstOldLine: removed.firstOldLine,
                         lines: ["line 250"]),
            ]
        )
        pane.setEditingFolds(folds, baseDecorations: base, revision: 1)
        pane.layoutSubtreeIfNeeded()
        pane.scrollToRow(250)
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
            .retagging(with: .sRGB))
        pane.cacheDisplay(in: pane.bounds, to: bitmap)
        let dark = pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let expected = try XCTUnwrap(DiffColorScheme.current(dark: dark).removedRow.usingColorSpace(.sRGB))
        let count = sRGBColumn(bitmap, x: bitmap.pixelsWide - 50).filter { sample in
            abs((sample.greenComponent - sample.redComponent)
                - (expected.greenComponent - expected.redComponent)) < 0.03 &&
            abs((sample.blueComponent - sample.redComponent)
                - (expected.blueComponent - expected.redComponent)) < 0.03
        }.count
        XCTAssertGreaterThan(count, 8,
                             "Collapsed context must not move real removed rows offscreen")
        XCTAssertEqual(pane.textView.string, after)
    }

    func testLongDeletedBlockRemainsVisibleInsideFoldedEditorViewport() throws {
        let prefix = (0..<400).map { "before \($0)\n" }.joined()
        let removed = (0..<500).map { "deleted \($0)\n" }.joined()
        let suffix = (0..<400).map { "after \($0)\n" }.joined()
        let before = prefix + removed + suffix
        let after = prefix + suffix
        let core = DiffCore.compute(oldText: before, newText: after)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        let folds = DiffEditFold.sourceFolds(
            in: DiffComputation.build(core: core, revealedLines: []).unified,
            lineCount: core.newLines.count
        )
        XCTAssertEqual(state.ghosts.first?.lines.count, 500)
        XCTAssertGreaterThanOrEqual(folds.count, 2)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: .init(x: -930, y: -930, width: 680, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(after)
        let starts = core.newLines.map(\.utf16Range.location)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(state: state,
                                   lineCount: starts.count, ghostBlocks: [
                .fixture(anchorLine: 400, firstOldLine: 401,
                      lines: (0..<500).map { "deleted \($0)" }),
            ]),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        let dark = pane.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let red = try XCTUnwrap(DiffColorScheme.current(dark: dark).removedRow.usingColorSpace(.sRGB))
        for offset: CGFloat in [2_000, 6_000] {
            pane.setVerticalScrollOffset(offset)
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?
                .retagging(with: .sRGB))
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            let redPixels = sRGBColumn(bitmap, x: bitmap.pixelsWide - 50).filter { pixel in
                abs((pixel.greenComponent - pixel.redComponent)
                    - (red.greenComponent - red.redComponent)) < 0.03 &&
                abs((pixel.blueComponent - pixel.redComponent)
                    - (red.blueComponent - red.redComponent)) < 0.03
            }.count
            XCTAssertGreaterThan(redPixels, 8,
                                 "Long deletion must paint inside folded viewport at y=\(offset)")
        }
        XCTAssertEqual(pane.textView.string, after)
    }

    func testLongDiffLineTruncationPreservesGhostSpacingAndTypography() throws {
        let long = String(repeating: "0123456789", count: 2_200)
        let old = long + "\nremoved\nlast\n"
        let current = long + "\nlast\n"
        let core = DiffCore.compute(oldText: old, newText: current)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        let starts = DiffLineSplitter.lines(of: current).lines.map(\.utf16Range.location)
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .newOnly)
        let window = NSWindow(
            contentRect: NSRect(x: -920, y: -920, width: 680, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .black)
        pane.setEditBufferText(current)
        pane.decorations = .edit(
            state: state, lineCount: starts.count,
            ghostBlocks: [.fixture(anchorLine: 1, firstOldLine: 2, lines: ["removed"])]
        )
        pane.layoutSubtreeIfNeeded()

        let editor = pane.textView
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(editor.frame.width, 12288, accuracy: 1)
        let firstStyle = try XCTUnwrap(editor.textStorage?.attribute(
            .paragraphStyle, at: 0, effectiveRange: nil
        ) as? NSParagraphStyle)
        XCTAssertEqual(firstStyle.lineBreakMode, .byTruncatingTail)
        XCTAssertEqual(firstStyle.minimumLineHeight, style.minimumLineHeight)

        let lastStyle = try XCTUnwrap(editor.textStorage?.attribute(
            .paragraphStyle, at: starts[1], effectiveRange: nil
        ) as? NSParagraphStyle)
        XCTAssertEqual(lastStyle.lineBreakMode, .byTruncatingTail)
        XCTAssertEqual(lastStyle.paragraphSpacingBefore, 0, accuracy: 0.5,
                       "Fixed LF draws deleted rows using the same virtual row coordinates")
        XCTAssertEqual(pane.decorations.positionedGhosts.first?.visibleStartRow, 1)
        XCTAssertGreaterThanOrEqual(editor.overrideContentHeight ?? 0,
                                    CGFloat(pane.decorations.rows.count + 1) * style.maximumLineHeight)

        pane.applyTypography(font: font, paragraphStyle: style, textColor: .black)
        XCTAssertEqual(editor.defaultParagraphStyle?.lineBreakMode, .byTruncatingTail)
        XCTAssertEqual(editor.string, current)

        pane.setEditBufferText("short\nlast\n")
        pane.layoutSubtreeIfNeeded()
        XCTAssertFalse(editor.truncatesLongLines)
        XCTAssertEqual(editor.string, "short\nlast\n")
    }

    func testDiffLongLineWidthModesPreserveEditGhostsAndReviewText() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let full = String(repeating: "x", count: 9_000) + "\nshort\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 680, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { window.close() }
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .black,
                             longLineDisplayWidth: .standard)
        pane.setEditBufferText(full)
        let old = String(repeating: "x", count: 9_000) + "\nremoved\nshort\n"
        let core = DiffCore.compute(oldText: old, newText: full)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        let starts = DiffLineSplitter.lines(of: full).lines.map(\.utf16Range.location)
        pane.decorations = .edit(state: state, lineCount: starts.count,
        ghostBlocks: [.fixture(anchorLine: 1, firstOldLine: 2,
                            lines: ["removed"])])
        pane.layoutSubtreeIfNeeded()
        let editor = pane.textView
        XCTAssertEqual(editor.frame.width, 12_288, accuracy: 1)
        let before = try XCTUnwrap(editor.textStorage?.attribute(
            .paragraphStyle, at: 9_001, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(before.paragraphSpacingBefore, 0, accuracy: 0.5,
                       "Fixed LF must reserve removed rows through virtual geometry")
        XCTAssertEqual(pane.decorations.positionedGhosts.first?.visibleStartRow, 1,
                       "Virtual deletion must retain its original source position")
        for mode in [LongLineDisplayWidth.expanded, .showAll, .compact, .standard] {
            pane.applyTypography(font: font, paragraphStyle: style, textColor: .black,
                                 longLineDisplayWidth: mode)
            pane.layoutSubtreeIfNeeded()
            let actual = CGFloat(mode == .showAll
                ? LongLineDisplayWidth.expanded.rawValue : mode.rawValue)
            XCTAssertLessThanOrEqual(editor.frame.width, max(680, actual) + 1)
            let after = try XCTUnwrap(editor.textStorage?.attribute(
                .paragraphStyle, at: 9_001, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(after.paragraphSpacingBefore, 0, accuracy: 0.5,
                           "Deleted rows belong to virtual geometry, not paragraph styles")
            XCTAssertEqual(pane.decorations.positionedGhosts.first?.visibleStartRow, 1,
                           "Changing line width must not move the removed source row")
            XCTAssertEqual(editor.string, full)
            if mode == .showAll {
                XCTAssertTrue(editor.wrapsLines)
                let fragment = try XCTUnwrap(editor.nativeLayoutManager.textLayoutFragment(
                    for: editor.nativeLayoutManager.documentRange.location
                ))
                XCTAssertGreaterThan(fragment.textLineFragments.count, 1)
            }
        }
        let review = DiffCodePaneView(mode: .review, gutterLayout: .single)
        review.frame = CGRect(x: 0, y: 0, width: 600, height: 250)
        window.contentView = review
        review.applyTypography(font: font, paragraphStyle: style, textColor: .black,
                               longLineDisplayWidth: .showAll)
        let document = DiffComputation.compute(oldText: full, newText: full).unified
        review.setReviewDocument(NSAttributedString(string: document.text),
                                 decorations: .review(document))
        review.layoutSubtreeIfNeeded()
        XCTAssertFalse(review.textView.truncatesLongLines)
        XCTAssertTrue(review.textView.wrapsLines)
        XCTAssertGreaterThan(review.textView.overrideContentHeight ?? 0,
                             CGFloat(document.rows.count) * style.maximumLineHeight,
                             "Wrapped review must use measured native layout height, not Git row count")
        XCTAssertEqual(review.textView.string, document.text)
        review.applyTypography(font: font, paragraphStyle: style, textColor: .black,
                               longLineDisplayWidth: .standard)
        XCTAssertTrue(review.textView.truncatesLongLines)
        XCTAssertFalse(review.textView.wrapsLines)
        XCTAssertEqual(review.textView.overrideContentHeight,
                       CGFloat(document.rows.count) * style.maximumLineHeight,
                       "Returning to fixed lines must restore the split/unified row height")
        review.applyTypography(font: font, paragraphStyle: style, textColor: .black,
                               longLineDisplayWidth: .showAll)
        review.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(review.textView.overrideContentHeight ?? 0,
                             CGFloat(document.rows.count) * style.maximumLineHeight)
        XCTAssertEqual(review.textView.string, document.text)
    }

    func testFullDisplayDiffScrollToGitRowUsesWrappedParagraphGeometry() throws {
        let line = String(repeating: "abcdefghij", count: 7_000)
        let source = line + "\nsecond\nthird\n"
        let document = DiffComputation.compute(oldText: source, newText: source).unified
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 650, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pane
        window.orderFront(nil)
        defer { window.close() }
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .black, longLineDisplayWidth: .showAll)
        pane.setReviewDocument(NSAttributedString(string: document.text),
                               decorations: .review(document))
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pane.textView.overrideContentHeight ?? 0,
                             CGFloat(document.rows.count) * 15,
                             "Long wrapped lines must have a stable native scroll range")
        let initialHeight = pane.textView.frame.height
        pane.scrollToRow(1)
        XCTAssertGreaterThan(pane.scrollOffset.y, 80,
                             "Anchor must follow wrapped layout, not a one-row offset")
        pane.setVerticalScrollOffset(1_000_000)
        pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
        XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: 1,
                       "Wrapped source must have its complete scroll range before scrolling")
        let bottom = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                 decorations: pane.decorations)
        XCTAssertTrue(bottom.contains { $0.index >= document.rows.count - 1 },
                      "The final wrapped review line must remain reachable")
        XCTAssertEqual(pane.textView.string, document.text)
    }

    func testLongCRLogicalRowDoesNotPutEOFGhostsAtViewportBoundary() {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -990, y: -990, width: 600, height: 170),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: .textColor
        )
        let source = (0..<150).map { "part\($0)" }.joined(separator: "\r") + "\n"
        pane.setEditBufferText(source)
        let split = DiffLineSplitter.lines(of: source).lines
        let core = DiffCore.compute(oldText: "deleted\n", newText: source)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        XCTAssertEqual(split.count, 1)
        pane.decorations = .edit(
            state: state,
            lineCount: split.count,
            ghostBlocks: [
                .fixture(anchorLine: 1, firstOldLine: 1, lines: ["deleted"])
            ]
        )
        pane.layoutSubtreeIfNeeded()
        let visible = DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations
        ).filter { $0.index == 0 }
        XCTAssertGreaterThan(visible.count, 1)
        XCTAssertLessThan(visible.count, 150, "Viewport must not eagerly paint the entire CR file")
        XCTAssertTrue(visible.allSatisfy { !$0.isLastSegment },
                      "The viewport edge is not the real EOF ghost anchor")
    }

    func testUnicodeLineSeparatorsDecorateEveryNativeVisualSegment() {
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -960, y: -960, width: 650, height: 340),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: .textColor
        )

        for separator in ["\u{2028}", "\u{0085}", "\u{2029}", "\r"] {
            let text = "before" + separator + "after\n"
            let document = DiffComputation.compute(oldText: "", newText: text).unified
            XCTAssertEqual(document.rows.count, 1)
            pane.setReviewDocument(NSAttributedString(string: document.text),
                                   decorations: .review(document))
            pane.layoutSubtreeIfNeeded()
            let paintedRows = DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations
            ).filter { $0.index == 0 }
            XCTAssertEqual(paintedRows.count, 2,
                           "Both native visual lines within one Git LF row must have decoration geometry")
            if paintedRows.count == 2 {
                XCTAssertFalse(paintedRows[0].isContinuation)
                XCTAssertTrue(paintedRows[1].isContinuation,
                              "A continuation must not draw the same gutter number or ghost again")
                XCTAssertFalse(paintedRows[0].isLastSegment,
                               "EOF markers and deletion ghosts belong after the final native part")
                XCTAssertTrue(paintedRows[1].isLastSegment)
                XCTAssertGreaterThan(paintedRows[1].frame.minY, paintedRows[0].frame.minY)
                XCTAssertTrue(paintedRows[0].frame.maxY <= paintedRows[1].frame.minY + 1)
            }
        }
    }

    func testDeletingEveryEditLineKeepsEOFRemovalGhostScrollAccessible() {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -950, y: -950, width: 600, height: 160),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: .textColor
        )
        pane.setEditBufferText("")
        let core = DiffCore.compute(oldText: "deleted one\ndeleted two\n", newText: "")
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        XCTAssertEqual(state.ghosts.first?.anchorLine, 0)
        pane.decorations = .edit(
            state: state, lineCount: 0,
            ghostBlocks: [
                .fixture(anchorLine: 0, firstOldLine: 1, lines: ["deleted one", "deleted two"])
            ]
        )
        XCTAssertEqual(pane.decorations.rows.count, 1, "Empty editable buffer keeps its virtual row")
        XCTAssertEqual(pane.decorations.ghostsByAnchor[1]?.lineCount, 2,
                       "Deletions from an empty buffer belong after its virtual row")
        XCTAssertGreaterThanOrEqual(
            pane.textView.overrideContentHeight ?? 0,
            3 * DiffTypography.paragraphStyle(for: font).maximumLineHeight,
            "An empty edit buffer still needs enough native scroll height to show deleted lines"
        )
        XCTAssertEqual(pane.textView.string, "")
        pane.setEditBufferText("restored\n")
        XCTAssertNil(pane.textView.overrideContentHeight,
                     "Replacing source bytes must retire the previous file's ghost height")
        XCTAssertTrue(pane.decorations.rows.isEmpty)
        XCTAssertTrue(pane.decorations.ghostsByAnchor.isEmpty)
        XCTAssertTrue(pane.textView.editingFolds.isEmpty)
        pane.setEditBufferText("")
        XCTAssertNil(pane.textView.overrideContentHeight,
                     "A second blank document must not resurrect the previous file's ghosts")
        pane.decorations = .empty
        XCTAssertNil(pane.textView.overrideContentHeight)
    }

    func testNativeCRGhostSpacingUsesVirtualRowsWithoutMutatingParagraphs() throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: .textColor
        )
        let source = "first\rsecond\nthird\n"
        pane.setEditBufferText(source)
        let split = DiffLineSplitter.lines(of: source)
        let core = DiffCore.compute(oldText: "deleted\n", newText: source)
        let state = DiffComputation.editing(core: core, revealedLines: nil, split: false).state
        XCTAssertEqual(state.ghosts.first?.anchorLine, 0)
        pane.decorations = .edit(
            state: state,
            lineCount: split.lines.count,
            ghostBlocks: [
                .fixture(anchorLine: 0, firstOldLine: 1, lines: ["deleted"])
            ]
        )
        let attributed = try XCTUnwrap(pane.textView.textStorage)
        let firstStyle = try XCTUnwrap(
            attributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        )
        let secondStyle = try XCTUnwrap(
            attributed.attribute(.paragraphStyle, at: 6, effectiveRange: nil) as? NSParagraphStyle
        )
        XCTAssertEqual(firstStyle.paragraphSpacingBefore, 0)
        XCTAssertEqual(secondStyle.paragraphSpacingBefore, 0,
                       "Native fixed geometry must reserve ghost rows without paragraph spacing")

        pane.decorations = .edit(
            state: state,
            lineCount: split.lines.count,
            ghostBlocks: [
                .fixture(anchorLine: split.lines.count, firstOldLine: 1,
                      lines: ["deleted"])
            ]
        )
        let endAttributes = try XCTUnwrap(pane.textView.textStorage)
        let firstAtEnd = try XCTUnwrap(
            endAttributes.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        )
        let lastAtEnd = try XCTUnwrap(
            endAttributes.attribute(.paragraphStyle, at: 13, effectiveRange: nil) as? NSParagraphStyle
        )
        XCTAssertEqual(firstAtEnd.paragraphSpacingBefore, 0)
        XCTAssertEqual(firstAtEnd.paragraphSpacing, 0)
        XCTAssertEqual(lastAtEnd.paragraphSpacing, 0,
                       "End-of-file deletion must use virtual fixed rows, not native spacing")

        pane.decorations = .edit(
            state: state,
            lineCount: split.lines.count, ghostBlocks: []
        )
        let cleared = try XCTUnwrap(pane.textView.textStorage)
        for offset in [0, 6, 13] {
            let style = try XCTUnwrap(
                cleared.attribute(.paragraphStyle, at: offset, effectiveRange: nil)
                    as? NSParagraphStyle
            )
            XCTAssertEqual(style.paragraphSpacingBefore, 0)
            XCTAssertEqual(style.paragraphSpacing, 0)
        }
        XCTAssertEqual(pane.textView.string, source)
    }

    func testEditGeometryUsesGitLFLinesAcrossNativeBareCRParagraphs() async throws {
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -900, y: -900, width: 730, height: 410),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: .textColor
        )
        let raw = "alpha\rbeta\nsecond\n"
        pane.setEditBufferText(raw)
        let lines = DiffLineSplitter.lines(of: raw).lines
        let computation = DiffComputation.compute(oldText: "", newText: raw)
        pane.decorations = DiffDecorations.edit(
            state: computation.editState,
            lineCount: lines.count, ghostBlocks: []
        )
        try await wait {
            DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations
            ).count >= 3
        }
        let rows = DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations
        )
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(Array(rows.prefix(3).map(\.index)), [0, 0, 1],
                       "TextKit bare-CR paragraphs must share the same Git LF line number")
        XCTAssertEqual(Array(rows.prefix(3).map(\.isContinuation)), [false, true, false],
                       "Only the first native visual fragment may draw Git gutter/ghost metadata")
        XCTAssertEqual(Array(rows.prefix(3).map(\.isLastSegment)), [false, true, true])
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)

        pane.setEditBufferText("alpha\nsecond\n")
        XCTAssertFalse(pane.textView.hasNativeNonLFSeparators)
        pane.textView.insertText("\r", replacementRange: NSRange(location:2,length:0))
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators,
                      "Actual native editing must invalidate the prior layout mapping")
        pane.textView.breakUndoCoalescing()
        pane.textView.undoManager?.undo()
        XCTAssertFalse(pane.textView.hasNativeNonLFSeparators,
                       "Undo must restore the ordinary LF layout mapping")
    }

    func testLiveCRLFBoundaryChangeSwitchesBetweenFixedAndNativeParagraphGeometry() throws {
        let source = "alpha\r\nbeta\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 740, height: 310),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        let starts = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        pane.setEditingFolds(
            [],
            baseDecorations: .edit(
                state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                lineCount: starts.count, ghostBlocks: []),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        XCTAssertFalse(pane.textView.hasNativeNonLFSeparators)
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "Pure LF and CRLF text should use fixed native fragment geometry")

        // Replacing the LF after CR creates a bare CR native paragraph.
        pane.textView.insertText("x", replacementRange: NSRange(location: 6, length: 1))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "Unwrapped native CR paragraphs must reuse the exact native line index")
        XCTAssertEqual(pane.textView.lineNumber(atUTF16Offset: 6), 2,
                       "A bare CR creates an additional native paragraph, not another Git LF line")

        pane.textView.undoManager?.undo()
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.string, source)
        XCTAssertFalse(pane.textView.hasNativeNonLFSeparators)
        XCTAssertNotNil(pane.textView.nativeLayoutManager.delegate,
                        "Undo must restore the fast, accurate LF/CRLF layout owner")
    }

    func testRemovingBareCRWhileOtherNativeSeparatorsRemainUpdatesScrollExtent() {
        let source = (0..<80).map { "part\($0)" }.joined(separator: "\r") + "\n"
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: -950, y: -950, width: 740, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let rowHeight = DiffTypography.paragraphStyle(for: font).maximumLineHeight
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor)
        pane.setEditBufferText(source)
        let starts = DiffLineSplitter.lines(of: source).lines.map(\.utf16Range.location)
        pane.setEditingFolds([],
                             baseDecorations: .edit(
                                 state: DiffEditState(addedLines: [], addedEmphasis: [:], ghosts: []),
                                 lineCount: starts.count, ghostBlocks: []),
                             revision: 1)
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)
        let initialHeight = pane.textView.frame.height
        XCTAssertGreaterThan(initialHeight, 70 * rowHeight)

        pane.textView.insertText("", replacementRange: NSRange(location: 5, length: 1))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators,
                      "Other bare CR paragraphs still require native geometry")
        XCTAssertLessThan(pane.textView.frame.height, initialHeight - rowHeight / 2,
                          "Deleting a bare CR must invalidate the measured native height")
        pane.textView.undoManager?.undo()
        pane.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.textView.string, source)
        XCTAssertEqual(pane.textView.frame.height, initialHeight, accuracy: rowHeight)
    }

    func testBareCRReviewUsesTextKitParagraphHeightInsteadOfLFOnlyHeight() {
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(
            contentRect: NSRect(x: -1000, y: -1000, width: 700, height: 420),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        pane.applyTypography(
            font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
            textColor: .textColor
        )

        let normal = DiffComputation.compute(oldText: "before\n", newText: "after\n").unified
        pane.setReviewDocument(NSAttributedString(string: normal.text), decorations: .review(normal))
        XCTAssertNotNil(pane.textView.overrideContentHeight)
        let crlf = DiffComputation.compute(oldText: "before\r\n", newText: "after\r\n").unified
        pane.setReviewDocument(NSAttributedString(string: crlf.text), decorations: .review(crlf))
        XCTAssertNotNil(pane.textView.overrideContentHeight,
                        "Normal CRLF remains one TextKit paragraph per Git line")

        let manyCRs = (0..<90).map { "part\($0)" }.joined(separator: "\r")
        let unusual = DiffComputation.compute(
            oldText: manyCRs + "\n", newText: manyCRs + "\rchanged\n"
        ).unified
        pane.setReviewDocument(NSAttributedString(string: unusual.text), decorations: .review(unusual))
        pane.layoutSubtreeIfNeeded()
        let elements = pane.textView.nativeContentManager.textElements(
            for: pane.textView.nativeLayoutManager.documentRange
        )
        XCTAssertGreaterThan(elements.count, unusual.rows.count,
                             "Bare CR forms additional TextKit paragraphs within one Git LF line")
        XCTAssertGreaterThan(pane.textView.overrideContentHeight ?? 0,
                             CGFloat(unusual.rows.count) * 15,
                             "Native CR paragraph height must be measured, not inferred from Git LF rows")
        XCTAssertEqual(pane.textView.string, unusual.text)

        let unicode = DiffComputation.compute(
            oldText: "before\u{2028}after\n", newText: "before\u{2028}updated\n"
        ).unified
        pane.setReviewDocument(NSAttributedString(string: unicode.text), decorations: .review(unicode))
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pane.textView.overrideContentHeight ?? 0,
                             CGFloat(unicode.rows.count) * 12,
                             "Unicode separators must use measured native content height")
    }

    func testLinkedWorktreeExternalIndexRefreshKeepsUnsavedWorktreeDiff() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let relative = "external.txt"
        func git(_ arguments: [String], in directory: URL) throws {
            let result = GitCommandExecution.run(arguments, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            if result.status != 0 { throw WorkspaceError.notFound }
        }
        try Data("base\n".utf8).write(to: root.appendingPathComponent(relative))
        try git(["add", "--", relative], in: root)
        try git(["commit", "-qm", "base"], in: root)
        let worktree = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-qb", "linked", worktree.path], in: root)
        let target = worktree.appendingPathComponent(relative)
        try Data("first index\n".utf8).write(to: target, options: .atomic)
        try git(["add", "--", relative], in: worktree)
        let preferences = try isolatedPreferences()
        let staged = DiffTab(repoRoot: worktree.path, path: relative, source: .staged,
                             untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                             workspaceIdentity: nil, preferences: preferences)
        let editable = DiffTab(repoRoot: worktree.path, path: relative, source: .worktree,
                               untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
        try await wait { staged.newContent == "first index\n" && editable.canPresentNativeContent }
        let editableWatch = Task { await editable.watchLocalContent() }
        defer { editableWatch.cancel() }
        try replaceNativeDiffText(editable, with: "unsaved Bailey draft\n")
        XCTAssertTrue(editable.isDirty)

        let external = Data("second index\n".utf8)
        try external.write(to: target, options: .atomic)
        try git(["add", "--", relative], in: worktree)
        // The staged snapshot is already stale when the watcher subscribes.
        let stagedWatch = Task { await staged.watchLocalContent() }
        defer { stagedWatch.cancel() }
        try await wait { staged.newContent == "second index\n" }
        XCTAssertEqual(staged.oldContent, "base\n")
        XCTAssertEqual(editable.editedNewContent, "unsaved Bailey draft\n")
        XCTAssertTrue(editable.isDirty)
        XCTAssertEqual(try Data(contentsOf: target), external)

        try git(["commit", "-qm", "new head"], in: worktree)
        try await wait { staged.oldContent == "second index\n" && !staged.hasChanges }
        XCTAssertEqual(editable.editedNewContent, "unsaved Bailey draft\n")
        XCTAssertEqual(try Data(contentsOf: target), external)
    }

    func testStagedDeletionShowsDeletedLinesInsteadOfMissingRevision() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("deleted.txt")
        let original = "first\r\nsecond\r\n"
        try Data(original.utf8).write(to: path)
        for args in [["add", "deleted.txt"], ["commit", "-qm", "baseline"],
                     ["rm", "deleted.txt"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        let diff = DiffTab(
            repoRoot: root.path, path: "deleted.txt", source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
            preferences: try isolatedPreferences()
        )
        try await wait { !diff.isLoading }
        XCTAssertNil(diff.error)
        XCTAssertEqual(Data(diff.oldContent.utf8), Data(original.utf8))
        XCTAssertEqual(diff.newContent, "")
        try await wait { diff.display != nil }
        let display = try XCTUnwrap(diff.display)
        XCTAssertEqual(display.computation.unified.rows.compactMap(\.oldLine), [1, 2])
        XCTAssertTrue(display.computation.unified.text.contains("second"))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await wait {
            self.findNativeTextView(in: host, editable: false)?.string
                == display.computation.unified.text
        }
    }

    func testVersionPreviewSharesInFlightReadsAndRetainsAcceptedSnapshotThroughDisconnect() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.simulateIndexChangeDuringBatch()
        let diff = DiffTab(repoRoot: "/fixture", path: "stable.txt", source: .staged,
                           untracked: false, origPath: nil, backend: backend,
                           workspaceIdentity: "ssh:fixture", preferences: try isolatedPreferences())
        defer { diff.retireContent() }
        try await wait { !diff.isLoading }
        await backend.holdNextGitTree()
        let first = Task { await diff.prepareVersionPreview(before: true) }
        try await wait({ await backend.heldGitStats().active == 1 }, timeout: 3)
        let second = Task { await diff.prepareVersionPreview(before: true) }
        await Task.yield()
        XCTAssertNil(diff.presentedVersionPreview(before: true),
                     "A duplicate request must not publish around the held read")
        diff.reload()
        await first.value
        await second.value
        try await wait({ await backend.heldGitStats().cancelled == 1 }, timeout: 3)
        try await wait { !diff.isLoading }
        await diff.prepareVersionPreview(before: true)
        guard case .file(let accepted)? = diff.presentedVersionPreview(before: true) else {
            return XCTFail("Expected accepted historical side")
        }
        XCTAssertEqual(accepted.text, "head\n")
        diff.rebindWorkspace(to: nil)
        XCTAssertNotNil(diff.readOnlyReason)
        await diff.prepareVersionPreview(before: true)
        guard case .file(let offline)? = diff.presentedVersionPreview(before: true) else {
            return XCTFail("Disconnect must retain the accepted read-only snapshot")
        }
        XCTAssertTrue(offline === accepted)
        XCTAssertEqual(accepted.text, "head\n")
        diff.rebindWorkspace(to: backend)
        try await wait { !diff.isLoading }
        await diff.prepareVersionPreview(before: true)
        guard case .file(let reconnected)? = diff.presentedVersionPreview(before: true) else {
            return XCTFail("Expected preview after reconnect")
        }
        XCTAssertEqual(reconnected.text, "head\n")
        diff.retireContent()
        XCTAssertNil(diff.presentedVersionPreview(before: true))
        XCTAssertEqual(reconnected.text, "")
        await diff.prepareVersionPreview(before: true)
        XCTAssertNil(diff.presentedVersionPreview(before: true))
    }

    func testSupersededGitReadCancelsActualBackendWork() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.holdNextGitTree()
        let tab = DiffTab(repoRoot: "/fixture", path: "paused.txt", source: .staged,
                          untracked: false, origPath: nil, backend: backend,
                          workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait({ await backend.heldGitStats().active == 1 }, timeout: 3)
        let started = Date()
        tab.reload()
        try await wait({ await backend.heldGitStats().cancelled == 1 }, timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1,
                          "Superseded Git I/O must stop, not just discard the eventual result")
        try await wait({ !tab.isLoading }, timeout: 3)
        let stats = await backend.heldGitStats()
        XCTAssertEqual(stats.active, 0)
        XCTAssertNil(tab.error)
    }

    func testRetiringDiffCancelsInFlightGitWhileTheModelIsStillRetained() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.holdNextGitTree()
        let tab = DiffTab(repoRoot: "/fixture", path: "paused.txt", source: .staged,
                          untracked: false, origPath: nil, backend: backend,
                          workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait({ await backend.heldGitStats().active == 1 }, timeout: 3)
        tab.retireContent()
        try await wait({ await backend.heldGitStats().cancelled == 1 }, timeout: 2)
        XCTAssertFalse(tab.isLoading)
    }

    func testActualProjectCloseCancelsPendingGitAndRejectsARestartFromTheRetainedModel() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.holdNextGitTree()
        let diff = DiffTab(repoRoot: "/fixture", path: "pending.txt", source: .staged,
                           untracked: false, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        let project = Project(customDirectory: "/fixture", layout: .init())
        let tab = PaneTab(content: .diff(diff))
        project.append(tab)
        defer { diff.retireContent() }
        try await wait({ await backend.heldGitStats().active == 1 }, timeout: 3)
        project.close(tab)
        XCTAssertTrue(project.tabs.isEmpty)
        try await wait({ await backend.heldGitStats().cancelled == 1 }, timeout: 2)
        XCTAssertFalse(diff.canPresentNativeContent)

        await backend.holdNextGitTree()
        diff.reload()
        XCTAssertFalse(diff.isLoading, "A stale reload cannot reactivate a retired tab")
        if diff.isLoading {
            try await wait({ await backend.heldGitStats().active == 1 }, timeout: 3)
            diff.retireContent()
        }
        let stats = await backend.heldGitStats()
        XCTAssertEqual(stats.active, 0, "The backend must not see a second Git operation")
        XCTAssertEqual(stats.cancelled, 1)
        XCTAssertNil(diff.display)
    }

    func testClosingDiffCancelsActualBackendReadWithoutRetainingTab() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.holdNextGitTree()
        weak var weakTab: DiffTab?
        do {
            let tab = DiffTab(repoRoot: "/fixture", path: "paused.txt", source: .staged,
                              untracked: false, origPath: nil, backend: backend,
                              workspaceIdentity: nil, preferences: try isolatedPreferences())
            weakTab = tab
            try await wait({ await backend.heldGitStats().active == 1 }, timeout: 3)
        }
        let started = Date()
        try await wait({ await backend.heldGitStats().cancelled == 1 }, timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertNil(weakTab, "A closed Diff tab must release its owner and background work")
    }

    func testConcurrentStagedHeadIndexMetadataUsesOneRepositorySnapshot() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "staged-snapshot.txt"
        let path = root.appendingPathComponent(name)
        func command(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try Data("before\n".utf8).write(to: path)
        _ = command(["add", "--", name])
        _ = command(["commit", "-qm", "before"])
        let beforeCommit = command(["rev-parse", "HEAD"])
        try Data("after\n".utf8).write(to: path)
        _ = command(["add", "--", name])
        _ = command(["commit", "-qm", "after"])
        let afterCommit = command(["rev-parse", "HEAD"])
        XCTAssertNotEqual(beforeCommit, afterCommit)
        _ = command(["reset", "--hard", beforeCommit])
        XCTAssertEqual(GitCommandExecution.run(["diff", "--cached", "--quiet"], in: root.path).status, 0)

        let backend = StagedTransitionBackend(root: root.path, nextCommit: afterCommit)
        let tab = DiffTab(repoRoot: root.path, path: name, source: .staged,
                          untracked: false, origPath: nil, backend: backend,
                          workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait({ !tab.isLoading }, timeout: 20)
        let didSwitch = await backend.didSwitch()
        XCTAssertTrue(didSwitch)
        XCTAssertEqual(command(["rev-parse", "HEAD"]), afterCommit)
        XCTAssertEqual(GitCommandExecution.run(["diff", "--cached", "--quiet"], in: root.path).status, 0)
        XCTAssertNil(tab.error)
        XCTAssertEqual(tab.oldContent, "after\n", "The old HEAD must be rejected after the reset")
        XCTAssertEqual(tab.newContent, "after\n")
        XCTAssertFalse(tab.hasChanges, "Neither clean repository state has a staged diff")
    }

    func testStagedConflictWithoutStageZeroIsNotADeletion() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("conflict.txt")
        try Data("base\n".utf8).write(to: file)
        for args in [["add", "conflict.txt"], ["commit", "-qm", "base"],
                     ["checkout", "-qb", "other"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        try Data("theirs\n".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qam", "other"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["checkout", "-q", "main"], in: root.path).status, 0)
        try Data("ours\n".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qam", "ours"], in: root.path).status, 0)
        XCTAssertNotEqual(GitCommandExecution.run(["merge", "other"], in: root.path).status, 0)
        let unmerged = GitCommandExecution.run(["ls-files", "-u", "--", "conflict.txt"], in: root.path)
        XCTAssertEqual(unmerged.status, 0, unmerged.stderr)
        XCTAssertEqual(unmerged.stdout.split(separator: "\n").count, 3,
                       "The fixture must contain all three conflict stages")
        let diff = DiffTab(
            repoRoot: root.path, path: "conflict.txt", source: .staged,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
            preferences: try isolatedPreferences()
        )
        try await wait { !diff.isLoading }
        XCTAssertNotNil(diff.error)
        XCTAssertFalse(diff.hasLoadedContent)
    }

    func testAppearanceChangeAfterReadErrorKeepsLastSuccessfulDiff() async throws {
        let domain = "bailey-diff-appearance-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        // Keep the same native tab through a read failure and appearance change.
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = .unified
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("review.txt")
        try Data("before\n".utf8).write(to: path)
        for args in [["add", "review.txt"], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        try Data("after\n".utf8).write(to: path)
        let diff = DiffTab(
            repoRoot: root.path, path: "review.txt", source: .worktree,
            untracked: false, origPath: nil,
            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
            preferences: preferences
        )
        try await wait { !diff.isLoading && diff.display != nil }
        let before = try XCTUnwrap(diff.display)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: .aqua)
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await wait {
            self.findNativeTextView(in: host, editable: true)?.string == "after\n"
        }
        let editor = try XCTUnwrap(findNativeTextView(in: host, editable: true))
        let storage = try XCTUnwrap(editor.textStorage)
        let layout = editor.nativeLayoutManager
        let acceptedText = editor.string
        let selection = (acceptedText as NSString).range(of: "after")
        editor.setSelectedRange(selection)
        XCTAssertNil(before.review, "Editable worktrees do not prepare a second read-only document")
        func baseColor() -> NSColor? {
            storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        }
        XCTAssertEqual(baseColor(), EditorPalette.theme(dark: false).text)

        let git = root.appendingPathComponent(".git")
        let unavailable = root.appendingPathComponent(".git-unavailable")
        try FileManager.default.moveItem(at: git, to: unavailable)
        defer { try? FileManager.default.moveItem(at: unavailable, to: git) }
        diff.reload()
        try await wait {
            !diff.isLoading && diff.error != nil && !editor.isEditable && editor.window === window
        }
        XCTAssertTrue(diff.display === before)
        XCTAssertTrue(findNativeTextView(in: host, editable: false) === editor)
        XCTAssertTrue(editor.nativeLayoutManager === layout)
        XCTAssertEqual(editor.string, acceptedText)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertFalse(diff.isEditableNow)

        window.appearance = NSAppearance(named: .darkAqua)
        try await wait({ baseColor() == EditorPalette.theme(dark: true).text }, timeout: 3)
        XCTAssertTrue(diff.display === before, "Only the palette changed, not the last valid document")
        XCTAssertTrue(findNativeTextView(in: host, editable: false) === editor)
        XCTAssertTrue(editor.nativeLayoutManager === layout)
        XCTAssertEqual(editor.string, acceptedText)
        XCTAssertEqual(editor.selectedRange(), selection)
        XCTAssertNotNil(diff.error)

        try FileManager.default.moveItem(at: unavailable, to: git)
        diff.reload()
        try await wait {
            !diff.isLoading && diff.error == nil && editor.isEditable && editor.window === window
        }
        XCTAssertTrue(findNativeTextView(in: host, editable: true) === editor)
        XCTAssertEqual(editor.string, acceptedText)
        XCTAssertEqual(try Data(contentsOf: path), Data(acceptedText.utf8))
    }

    func testIncompleteSelectedGitBlobFailsInsteadOfPublishingTruncatedContent() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.simulateIncompleteGitBlob()
        let domain = "bailey-diff-short-git-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let tab = DiffTab(
            repoRoot: "/fixture", path: "stable.txt", source: .staged,
            untracked: false, origPath: nil, backend: backend,
            workspaceIdentity: nil, preferences: DiffViewPreferences(defaults: defaults)
        )
        try await wait { !tab.isLoading }
        XCTAssertNotNil(tab.error)
        XCTAssertEqual(tab.error, String(localized: "Incomplete Git content", table: "Git"))
        XCTAssertFalse(tab.hasLoadedContent)
        XCTAssertEqual(tab.newContent, "")
    }

    func testSelectedGitBatchRejectsInvalidTypeMissingOIDAndOverLimitHeader() async throws {
        let indexOID = String(repeating: "b", count: 40)
        let cases: [(String, Data, String)] = [
            ("wrong type", Data("\(indexOID) tree 7\nindexA\n\n".utf8),
             String(localized: "Unable to read Git content", table: "Git")),
            ("missing OID", Data("\(indexOID) missing\n".utf8),
             String(localized: "Unable to read Git content", table: "Git")),
            ("mismatched OID", Data("\(String(repeating: "e", count: 40)) blob 7\nindexA\n\n".utf8),
             String(localized: "Unable to read Git content", table: "Git")),
            ("over 5MiB", Data("\(indexOID) blob \(5 * 1024 * 1024 + 1)\n".utf8),
             String(localized: "File is too large to diff", table: "Git")),
            ("trailing bytes", Data("\(indexOID) blob 7\nindexA\n\nextra".utf8),
             String(localized: "Incomplete Git content", table: "Git")),
        ]
        for (name, bytes, expected) in cases {
            let backend = DiffWorkspaceFixture()
            await backend.simulateBatchResponse(bytes)
            let tab = DiffTab(repoRoot: "/fixture", path: "stable.txt", source: .staged,
                              untracked: false, origPath: nil, backend: backend,
                              workspaceIdentity: nil, preferences: try isolatedPreferences())
            try await wait({ !tab.isLoading }, timeout: 5)
            XCTAssertEqual(tab.error, expected, name)
            XCTAssertFalse(tab.hasLoadedContent, name)
            XCTAssertFalse(tab.hasChanges, name)
        }
    }

    func testFoldingPreviousDisplayCannotOverrideNewLoadedDiff() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("pending.swift")
        var lines = (0..<3600).map { "let value\($0) = \($0)\n" }
        try Data(lines.joined().utf8).write(to: file)
        for args in [["add", "."], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        lines[1800] = "let value1800 = 111111\n"
        try Data(lines.joined().utf8).write(to: file)
        let preferences = try isolatedPreferences()
        let tab = DiffTab(
            repoRoot: directory.path, path: "pending.swift", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait({ !tab.isLoading && tab.display != nil }, timeout: 15)
        let oldDisplay = try XCTUnwrap(tab.display)
        let oldFold = try XCTUnwrap(oldDisplay.computation.unified.rows.compactMap(\.collapsed).first)
        lines[1800] = "let value1800 = 222222\n"
        lines[2000] = "let value2000 = 333333\n"
        let latest = lines.joined()
        try Data(latest.utf8).write(to: file)
        tab.reload()
        try await wait({ tab.newContent.utf8.elementsEqual(latest.utf8) }, pollingInterval: .milliseconds(1), timeout: 15)
        XCTAssertNotEqual(tab.display?.id, oldDisplay.id,
                          "A newly accepted snapshot must not show the previous file's row mapping")
        tab.expandRun(oldFold)
        try await wait({ tab.display != nil && tab.display?.id != oldDisplay.id }, timeout: 15)
        let rendered = try XCTUnwrap(tab.display)
        XCTAssertEqual(Data(tab.newContent.utf8), Data(latest.utf8))
        XCTAssertTrue(rendered.computation.unified.text.contains("333333"),
                      "A fold from the previous display must not supersede the newest loaded source")
    }

    func testIndexMutationDuringGitContentReadUsesSelectedImmutableBlob() async throws {
        let backend = DiffWorkspaceFixture()
        await backend.simulateIndexChangeDuringBatch()
        let domain = "bailey-diff-index-race-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let tab = DiffTab(
            repoRoot: "/fixture", path: "stable.txt", source: .staged,
            untracked: false, origPath: nil, backend: backend,
            workspaceIdentity: nil, preferences: DiffViewPreferences(defaults: defaults)
        )
        try await wait { !tab.isLoading }
        XCTAssertNil(tab.error)
        XCTAssertEqual(tab.oldContent, "head\n")
        XCTAssertEqual(tab.newContent, "indexB\n",
                       "A moved index must reload rather than publish the prior staged generation")
        let selected = await backend.selectedBatchOIDs()
        XCTAssertTrue(selected.contains(String(repeating: "b", count: 40)),
                      "The original read must still resolve the immutable first-stage OID")
        XCTAssertTrue(selected.contains(String(repeating: "c", count: 40)),
                      "The coherent reload must consume the final index OID")
    }

    func testWorktreeDiffCannotOverwriteAnotherWindowFileTabSave() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relative = "同名'文档.swift"
        let path = directory.appendingPathComponent(relative)
        let initial = "let item = 1\n"
        try Data(initial.utf8).write(to: path)
        for args in [["add", "--", relative], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let head = GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path).stdout
        let index = GitCommandExecution.run(["ls-files", "-s", "--", relative], in: directory.path).stdout
        let file = FileTab(path: path.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        let diff = DiffTab(repoRoot: directory.path, path: relative, source: .worktree,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await file.waitForText()
        try await wait { diff.canPresentNativeContent }
        file.autoSaveSuspendedForClose = true
        diff.autoSaveSuspendedForClose = true

        // Two independent native hosts share the disk target, not a writable buffer.
        let fileWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        let diffWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        for window in [fileWindow, diffWindow] { window.isReleasedWhenClosed = false }
        defer { fileWindow.close(); diffWindow.close() }
        fileWindow.contentView = NSHostingView(rootView: FileViewerView(file: file, isFocused: false))
        diffWindow.contentView = NSHostingView(rootView: DiffViewerView(diff: diff))
        fileWindow.orderFront(nil)
        diffWindow.orderFront(nil)
        fileWindow.contentView?.layoutSubtreeIfNeeded()
        diffWindow.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(file.isDirty)
        XCTAssertFalse(diff.isDirty)

        file.replaceFixtureText("let item = 2\n")
        try replaceNativeDiffText(diff, with: "let item = 3\n")
        XCTAssertTrue(file.isDirty)
        XCTAssertTrue(diff.isDirty)
        await file.save()
        XCTAssertNil(file.saveError)
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data("let item = 2\n".utf8))
        await diff.save()
        XCTAssertNotNil(diff.saveError, "A different tab must not clobber FileTab's newer bytes")
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data("let item = 3\n".utf8))
        XCTAssertEqual(try Data(contentsOf: path), Data("let item = 2\n".utf8))
        XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path).stdout, head)
        XCTAssertEqual(GitCommandExecution.run(["ls-files", "-s", "--", relative], in: directory.path).stdout, index)
    }

    func testReviewedWorktreeConflictWritesOnlyReviewedDraftAndKeepsGitIndex() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relative = "reviewed.txt"
        let path = directory.appendingPathComponent(relative)
        try Data("base\n".utf8).write(to: path)
        for args in [["add", "--", relative], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let head = GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path).stdout
        let index = GitCommandExecution.run(["ls-files", "-s", "--", relative], in: directory.path).stdout
        let diff = DiffTab(repoRoot: directory.path, path: relative, source: .worktree,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { diff.canPresentNativeContent }
        diff.autoSaveSuspendedForClose = true
        try replaceNativeDiffText(diff, with: "draft 中文\n")
        let external = Data("disk\n".utf8)
        try external.write(to: path, options: .atomic)
        await diff.save()
        XCTAssertTrue(diff.canCompareSaveConflict)
        let first = try await diff.compareSaveConflict()
        XCTAssertEqual(first.diskVersion, WorkspaceFileVersion(data: external))
        XCTAssertTrue(first.review.text.contains("disk"))
        XCTAssertTrue(first.review.text.contains("draft 中文"))
        let newer = Data("second disk\n".utf8)
        try newer.write(to: path, options: .atomic)
        do {
            try await diff.resolveSaveConflict(first)
            XCTFail("Stale confirmation")
        } catch WorkspaceError.changedExternally {}
        XCTAssertEqual(try Data(contentsOf: path), newer)
        XCTAssertTrue(diff.isDirty)
        let second = try await diff.compareSaveConflict()
        try await diff.resolveSaveConflict(second)
        XCTAssertEqual(try Data(contentsOf: path), Data("draft 中文\n".utf8))
        XCTAssertFalse(diff.isDirty)
        XCTAssertNil(diff.saveError)
        XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path).stdout, head)
        XCTAssertEqual(GitCommandExecution.run(["ls-files", "-s", "--", relative], in: directory.path).stdout, index)
    }

    func testLateIndependentDiffPublicationKeepsRecoveryLocationOnRetry() async throws {
        for replacing in [false, true] {
            let directory = try repository()
            defer { try? FileManager.default.removeItem(at: directory) }
            let relative = "table 中文.csv"
            let path = directory.appendingPathComponent(relative)
            let rival = directory.appendingPathComponent("rival.csv")
            let baseline = Data("Name,Value\nItem,old\n".utf8)
            let external = Data("Name,Value\nItem,ext\n".utf8)
            let draft = "Name,Value\nItem,new\n"
            try baseline.write(to: path)
            for args in [["add", "--", relative], ["commit", "-qm", "baseline"]] {
                XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
            }
            try external.write(to: rival)
            let backend = LocalWorkspaceBackend(beforeConditionalPublication: {
                try publishIndependentFile(rival, to: $0, replacing: replacing)
            })
            let diff = DiffTab(repoRoot: directory.path, path: relative, source: .worktree,
                               untracked: false, origPath: nil, backend: backend,
                               workspaceIdentity: nil, preferences: try isolatedPreferences())
            try await wait { diff.canPresentNativeContent }
            diff.autoSaveSuspendedForClose = true
            try replaceNativeDiffText(diff, with: draft)
            XCTAssertTrue(diff.isDirty)
            await diff.save()
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let recovery = try XCTUnwrap(entries.first { $0.lastPathComponent.hasPrefix("Bailey Save Recovery ") })
            let stored = recovery.appendingPathComponent(relative).resolvingSymlinksInPath()
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertTrue(diff.saveError?.contains(LocalPathScope.physicalPath(stored.path)) == true)
            XCTAssertTrue(diff.isDirty)
            XCTAssertEqual(diff.editedNewContent, draft)
            await diff.save()
            XCTAssertTrue(diff.saveError?.contains(LocalPathScope.physicalPath(stored.path)) == true,
                          "A retry must retain the exact recovery location")
            XCTAssertTrue(diff.isDirty)
            XCTAssertEqual(try Data(contentsOf: stored), external)
            XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
            try baseline.write(to: path, options: .atomic)
            await diff.save()
            XCTAssertNil(diff.saveError)
            XCTAssertFalse(diff.isDirty)
            XCTAssertEqual(try Data(contentsOf: path), Data(draft.utf8))
            XCTAssertEqual(try Data(contentsOf: stored), external)
        }
    }

    @MainActor
    private struct PendingNativeEditor {
        static let header = "<main>\r\n"
        static let tail = String(repeating: " ASCII 日本語 é עברית\t", count: 3_300) + "\r\nnext"
        static let original = header + "ab" + tail

        let diff: DiffTab
        let surface: DiffNativeSurface
        let editor: DiffTextView
        let window: NSWindow

        func enqueueNavigation() {
            editor.setSelectedRange(.init(location: 0, length: 0))
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            editor.doCommand(by: #selector(NSResponder.moveRight(_:)))
        }

        func insert(_ input: String) {
            editor.insertText(input, replacementRange: .init(location: NSNotFound, length: 0))
        }

        func close() {
            window.close()
            diff.retireContent()
        }
    }

    private func pendingNativeEditor(backend: WorkspaceBackend,
                                     workspace: String? = nil) async throws -> PendingNativeEditor {
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .unified
        let diff = DiffTab(repoRoot: "/fixture", path: "large.txt", source: .worktree, untracked: true,
                           origPath: nil, backend: backend, workspaceIdentity: workspace,
                           preferences: preferences)
        try await wait { diff.canPresentNativeContent }
        let surface = DiffNativeSurface(diff: diff)
        let window = NSWindow(contentRect: .init(x: -940, y: -940, width: 740, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        diff.nativeSurface = surface
        window.contentView = surface
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { $0.textView === editor })
        let font = TerminalFont.editor()
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .textColor, longLineDisplayWidth: .showAll)
        window.orderFront(nil)
        XCTAssertTrue(window.makeFirstResponder(editor))
        surface.layoutSubtreeIfNeeded()
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(editor.glyphWork.pending, "Exercise actual native deferred paragraph geometry")
        return .init(diff: diff, surface: surface, editor: editor, window: window)
    }

    func testPendingTransposeIsSavedBeforeClosingTheOriginalDiff() async throws {
        let backend = DiffWorkspaceFixture(contents: Data(PendingNativeEditor.original.utf8))
        let fixture = try await pendingNativeEditor(backend: backend)
        defer { fixture.close() }
        let project = Project(customDirectory: "/fixture", layout: .init())
        let tab = PaneTab(content: .diff(fixture.diff))
        project.append(tab)

        fixture.enqueueNavigation()
        XCTAssertFalse(tab.content.hasUnresolvedSave, "Movement alone does not edit the file")
        fixture.editor.doCommand(by: #selector(NSResponder.transpose(_:)))
        XCTAssertTrue(tab.content.hasUnresolvedSave, "An accepted transpose must join the close/save barrier")
        project.close(tab)
        guard project.tabs.contains(where: { $0 === tab }) else {
            return XCTFail("Closing a preparing diff discarded its accepted native transpose")
        }
        try await wait { await backend.writing }
        await backend.finishWrite()
        try await wait { project.tabs.isEmpty }
        let saved = await backend.stored()
        XCTAssertEqual(saved, Data((PendingNativeEditor.header + "ba" + PendingNativeEditor.tail).utf8))
    }

    func testPendingEditStaysInAnOfflineDraftAndSavesOnlyAfterReconnect() async throws {
        try await checkPendingOfflineDraft(ime: false)
    }

    func testPendingCompositionStaysInAnOfflineDraftAndSavesOnlyAfterReconnect() async throws {
        try await checkPendingOfflineDraft(ime: true)
    }

    private func checkPendingOfflineDraft(ime: Bool) async throws {
        let original = Data(PendingNativeEditor.original.utf8)
        let oldChannel = DiffWorkspaceFixture(contents: original)
        let fixture = try await pendingNativeEditor(backend: oldChannel, workspace: "ssh:fixture")
        defer { fixture.close() }
        fixture.enqueueNavigation()
        let committed = ime ? "拼" : "x"
        if ime {
            let caret = NSRange(location: NSNotFound, length: 0)
            fixture.editor.setMarkedText("p", selectedRange: .init(location: 1, length: 0), replacementRange: caret)
            fixture.editor.setMarkedText("pin", selectedRange: .init(location: 3, length: 0), replacementRange: caret)
        }
        fixture.insert(committed)
        XCTAssertTrue(fixture.diff.hasQueuedNativeEdit)
        fixture.diff.rebindWorkspace(to: nil)
        XCTAssertFalse(fixture.editor.isEditable, "Disconnect must stop new input immediately, before a SwiftUI repaint")
        fixture.insert("REJECTED")

        try await wait { !fixture.diff.hasQueuedNativeEdit }
        let expected = PendingNativeEditor.header + "a" + committed + "b" + PendingNativeEditor.tail
        XCTAssertFalse(fixture.editor.isEditable)
        XCTAssertFalse(fixture.editor.hasMarkedText())
        XCTAssertTrue(fixture.diff.isDirty)
        XCTAssertTrue(PaneContent.diff(fixture.diff).hasUnresolvedSave)
        let draft = fixture.diff.editedNewContent
        XCTAssertTrue(draft.utf8.elementsEqual(expected.utf8), "Original caret and bytes: \(draft.prefix(24).debugDescription)")
        XCTAssertTrue(fixture.diff.newContent.utf8.elementsEqual(expected.utf8), "Offline review must present that same draft")
        await fixture.diff.save()
        XCTAssertEqual(fixture.diff.saveError, fixture.diff.readOnlyReason)
        let writes = await oldChannel.writes
        XCTAssertEqual(writes, 0)

        let live = DiffWorkspaceFixture(contents: original)
        fixture.diff.rebindWorkspace(to: live)
        let save = Task { await fixture.diff.save() }
        try await wait { await live.writing }
        await live.finishWrite()
        await save.value
        let persisted = await live.stored()
        XCTAssertEqual(persisted, Data(expected.utf8))
        XCTAssertFalse(fixture.diff.isDirty)
    }

    func testPendingEditCannotWriteTheOldPathAfterAMove() async throws {
        let original = Data(PendingNativeEditor.original.utf8)
        let backend = DiffWorkspaceFixture(contents: original)
        let fixture = try await pendingNativeEditor(backend: backend)
        defer { fixture.close() }
        fixture.enqueueNavigation()
        fixture.insert("x")
        fixture.diff.invalidateMovedFile()
        XCTAssertFalse(fixture.editor.isEditable)
        try await wait { !fixture.diff.hasQueuedNativeEdit }

        let expected = Data((PendingNativeEditor.header + "axb" + PendingNativeEditor.tail).utf8)
        XCTAssertTrue(PaneContent.diff(fixture.diff).hasUnresolvedSave)
        XCTAssertEqual(Data(fixture.diff.editedNewContent.utf8), expected)
        await fixture.diff.save()
        XCTAssertEqual(fixture.diff.saveError, fixture.diff.readOnlyReason)
        let writes = await backend.writes
        XCTAssertEqual(writes, 0, "An accepted draft must not recreate or overwrite the old path")
    }

    func testReopenWithEncodingRejectsAnAcceptedEditBeforeChangingPreferences() async throws {
        let backend = DiffWorkspaceFixture(contents: Data(PendingNativeEditor.original.utf8))
        let fixture = try await pendingNativeEditor(backend: backend)
        defer { fixture.close() }
        fixture.enqueueNavigation()
        fixture.insert("x")
        XCTAssertTrue(fixture.diff.hasQueuedNativeEdit)
        XCTAssertFalse(fixture.diff.canReopenWithEncoding)
        XCTAssertTrue(fixture.diff.canSaveWithEncoding, "Saving already waits for an accepted edit")
        fixture.diff.reopen(using: .latin1)
        XCTAssertNotNil(fixture.diff.saveError, "Reopen must reject before changing the decoding intent")
        XCTAssertEqual(fixture.diff.fileEncoding, .utf8)

        let save = Task { await fixture.diff.save() }
        try await wait { await backend.writing }
        await backend.finishWrite()
        await save.value
        try await wait { !fixture.diff.isLoading }
        let expected = Data((PendingNativeEditor.header + "axb" + PendingNativeEditor.tail).utf8)
        let persisted = await backend.stored()
        XCTAssertEqual(persisted, expected)
        XCTAssertEqual(Data(fixture.diff.editedNewContent.utf8), expected)
        XCTAssertEqual(fixture.diff.fileEncoding, .utf8)
    }

    func testConflictComparisonWaitsForTheAcceptedNativeDraft() async throws {
        let original = Data(PendingNativeEditor.original.utf8)
        let backend = DiffWorkspaceFixture(contents: original)
        let fixture = try await pendingNativeEditor(backend: backend)
        defer { fixture.close() }
        fixture.editor.insertText("!", replacementRange: .init(location: 0, length: 0))
        let first = Task { await fixture.diff.save() }
        try await wait { await backend.writing }
        await backend.replaceExternally(with: Data(("RIVAL" + PendingNativeEditor.original).utf8))
        await backend.finishWrite()
        await first.value
        XCTAssertTrue(fixture.diff.canCompareSaveConflict)

        let pane = try XCTUnwrap(fixture.surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { $0.textView === fixture.editor })
        fixture.window.setContentSize(.init(width: 810, height: 350))
        fixture.surface.layoutSubtreeIfNeeded()
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(fixture.editor.glyphWork.pending)
        fixture.enqueueNavigation()
        fixture.insert("x")
        XCTAssertTrue(fixture.diff.hasQueuedNativeEdit)

        let comparison = try await fixture.diff.compareSaveConflict()
        let expected = Data(("!" + PendingNativeEditor.header + "axb" + PendingNativeEditor.tail).utf8)
        XCTAssertEqual(comparison.draftVersion, WorkspaceFileVersion(data: expected))
        XCTAssertTrue(fixture.diff.isDirty, "A comparison must not save the draft")
        let count = await backend.writes
        XCTAssertEqual(count, 1)
    }

    func testCleanWorktreeDiffEncodingWriteIsProtectedDuringTabAndBatchClose() async throws {
        for batch in [false, true] {
            for failing in [false, true] {
                let backend = DiffWorkspaceFixture()
                let diff = DiffTab(repoRoot: "/fixture", path: "encoding.txt", source: .worktree,
                                   untracked: true, origPath: nil, backend: backend,
                                   workspaceIdentity: nil, preferences: try isolatedPreferences())
                try await wait { diff.canPresentNativeContent }
                let project = Project(customDirectory: "/fixture/Diff close", layout: .init())
                let tab = PaneTab(content: .diff(diff))
                project.append(tab)

                let writing = Task { await diff.save(as: .utf8BOM) }
                try await wait { await backend.writing }
                XCTAssertFalse(diff.isDirty)
                XCTAssertTrue(diff.isSaving)
                XCTAssertTrue(tab.content.hasUnresolvedSave)

                if batch { project.closePanels([.tab(tab.id)]) } else { project.close(tab) }
                XCTAssertTrue(project.tabs.contains { $0 === tab },
                              "An encoding-only Git write must not be closed before completion")

                await backend.finishWrite(failing: failing)
                await writing.value
                if failing {
                    try await wait { !diff.autoSaveSuspendedForClose }
                    XCTAssertTrue(project.tabs.contains { $0 === tab },
                                  "Failed Git encoding write must retain its tab")
                    XCTAssertNotNil(diff.saveError)
                    let stored = await backend.stored()
                    XCTAssertEqual(stored, Data("baseline😀\r\n".utf8))
                } else {
                    try await wait { !project.tabs.contains { $0 === tab } }
                    XCTAssertTrue(project.tabs.isEmpty)
                    XCTAssertTrue(project.dock.activeMember?.isWorkspaceBlank == true)
                    XCTAssertNil(diff.saveError)
                    let stored = await backend.stored()
                    XCTAssertEqual(stored, TextFileEncoding.utf8BOM.encoded("baseline😀\r\n"))
                }
            }
        }
    }

    func testFailedCleanWorktreeDiffEncodingBlocksFileMutationAndGitOperations() async throws {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "failed-encoding.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { diff.canPresentNativeContent }
        let app = WorkspaceApplication()
        let manager = app.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/diff safety", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.append(PaneTab(content: .diff(diff)))

        let converting = Task { await diff.save(as: .utf8BOM) }
        try await wait { await backend.writing }
        await backend.finishWrite(failing: true)
        await converting.value
        XCTAssertFalse(diff.isDirty)
        XCTAssertFalse(diff.isSaving)
        XCTAssertNotNil(diff.saveError)

        XCTAssertFalse(app.canRunGitAction(repository: "/fixture", scope: "local"))
        let gitReady = await app.saveBeforeGitAction(
            repository: "/fixture", scope: "local", isCurrent: { true }
        )
        XCTAssertFalse(gitReady)

        let accepted = await diff.beginFileMutation()
        if accepted { diff.endFileMutation() }
        XCTAssertFalse(accepted, "A failed clean conversion must block a path mutation")
        let stored = await backend.stored()
        XCTAssertEqual(stored, Data("baseline😀\r\n".utf8))

        let retry = Task { await diff.save(as: .utf8BOM) }
        try await wait { await backend.writing }
        await backend.finishWrite()
        await retry.value
        XCTAssertNil(diff.saveError)
        XCTAssertTrue(app.canRunGitAction(repository: "/fixture", scope: "local"))
        let readyAfterSave = await app.saveBeforeGitAction(
            repository: "/fixture", scope: "local", isCurrent: { true }
        )
        XCTAssertTrue(readyAfterSave)
        let readyToMutate = await diff.beginFileMutation()
        XCTAssertTrue(readyToMutate)
        if readyToMutate { diff.endFileMutation() }
        let saved = await backend.stored()
        XCTAssertEqual(saved, TextFileEncoding.utf8BOM.encoded("baseline😀\r\n"))
    }

    func testFailedCleanWorktreeDiffEncodingRemainsUnresolvedAfterWriteEnds() async throws {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "failed-encoding.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { diff.canPresentNativeContent }
        let tab = PaneTab(content: .diff(diff))

        let writing = Task { await diff.save(as: .utf8BOM) }
        try await wait { await backend.writing }
        await backend.finishWrite(failing: true)
        await writing.value

        XCTAssertFalse(diff.isDirty)
        XCTAssertFalse(diff.isSaving)
        XCTAssertNotNil(diff.saveError)
        XCTAssertTrue(tab.content.hasUnresolvedSave,
                      "A failed Git worktree encoding conversion must not become discardable")
        let stored = await backend.stored()
        XCTAssertEqual(stored, Data("baseline😀\r\n".utf8))
    }

    func testWorktreeDiffLostWriteAcknowledgementReconcilesPublishedBytes() async throws {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "ack.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { diff.canPresentNativeContent }
        diff.autoSaveSuspendedForClose = true
        try replaceNativeDiffText(diff, with: "已保存但回执丢失👋\n")
        let saving = Task { await diff.save() }
        try await wait { await backend.writing }
        await backend.finishWrite(failing: true, publishedBeforeFailure: true)
        await saving.value
        let writes = await backend.writes
        let stored = await backend.stored()
        XCTAssertEqual(writes, 1, "An ambiguous acknowledgement must not retry a write")
        XCTAssertEqual(stored, Data("已保存但回执丢失👋\n".utf8))
        XCTAssertNil(diff.saveError)
        XCTAssertFalse(diff.isDirty)
    }

    func testWorktreeDiffReconnectConfirmsPublishedRevisionBeforeTheNextSave() async throws {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "ack-reconnect.csv", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: "ssh:fixture", preferences: try isolatedPreferences())
        defer { diff.retireContent() }
        try await wait { diff.canPresentNativeContent }
        try replaceNativeDiffText(diff, with: "Name,Value\r\n中文,111")
        let written = Data(diff.editedNewContent.utf8)
        let saving = Task { await diff.save() }
        try await wait { await backend.writing }
        diff.rebindWorkspace(to: nil)
        await backend.finishWrite(failing: true, publishedBeforeFailure: true)
        await saving.value
        let stored = await backend.stored()
        XCTAssertEqual(stored, written)
        XCTAssertTrue(diff.isDirty)
        XCTAssertNotNil(diff.readOnlyReason)

        let live = DiffWorkspaceFixture(contents: written)
        diff.rebindWorkspace(to: live)
        try replaceNativeDiffText(diff, with: "Name,Value\r\n中文,222")
        let latest = diff.editedNewContent
        let next = Task { await diff.save() }
        try await wait { await live.writing }
        await live.finishWrite()
        await next.value
        XCTAssertEqual(diff.editedNewContent, latest)
        XCTAssertFalse(diff.isDirty)
        XCTAssertNil(diff.saveError)
        let persisted = await live.stored()
        XCTAssertEqual(persisted, Data(latest.utf8))
        let writes = await live.writes
        XCTAssertEqual(writes, 1)

    }

    func testWorktreeDiffUndoDuringUncertainPublicationKeepsDraftAndRestoresBytes() async throws {
        let latest = "Name,Value\r\n中文,222"
        let live = DiffWorkspaceFixture(contents: Data(latest.utf8))
        let diff = DiffTab(repoRoot: "/fixture", path: "ack-undo.csv", source: .worktree,
                           untracked: true, origPath: nil, backend: live,
                           workspaceIdentity: "ssh:fixture", preferences: try isolatedPreferences())
        defer { diff.retireContent() }
        try await wait { diff.canPresentNativeContent }
        XCTAssertEqual(diff.editedNewContent, latest)
        try replaceNativeDiffText(diff, with: "Name,Value\r\n中文,333")
        let surface = try XCTUnwrap(diff.nativeSurface)
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        let undo = try XCTUnwrap(editor.undoManager)
        let attempted = diff.editedNewContent
        let attempt = Task { await diff.save() }
        try await wait { await live.writing }
        undo.undo()
        XCTAssertEqual(diff.editedNewContent, latest)
        XCTAssertTrue(diff.isDirty, "Undo cannot mark an unconfirmed publication clean")
        await live.finishWrite(failing: true, publishedBeforeFailure: true)
        await attempt.value
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(diff.editedNewContent, latest)
        let actual = await live.stored()
        XCTAssertEqual(actual, Data(attempted.utf8))
        let revert = Task { await diff.save() }
        try await wait { await live.writing }
        await live.finishWrite()
        await revert.value
        XCTAssertFalse(diff.isDirty)
        XCTAssertNil(diff.saveError)
        let final = await live.stored()
        XCTAssertEqual(final, Data(latest.utf8))

    }

    func testWorktreeDiffDisconnectedCleanEncodingPublicationRemainsUnresolved() async throws {
        let latest = "Name,Value\r\n中文,222"
        let live = DiffWorkspaceFixture(contents: Data(latest.utf8))
        let diff = DiffTab(repoRoot: "/fixture", path: "ack-encoding.csv", source: .worktree,
                           untracked: true, origPath: nil, backend: live,
                           workspaceIdentity: "ssh:fixture", preferences: try isolatedPreferences())
        defer { diff.retireContent() }
        try await wait { diff.canPresentNativeContent }
        XCTAssertFalse(diff.isDirty)
        let converting = Task { await diff.save(as: .utf8BOM) }
        try await wait { await live.writing }
        diff.rebindWorkspace(to: nil)
        await live.finishWrite(failing: true)
        await converting.value
        let unchanged = DiffWorkspaceFixture(contents: Data(latest.utf8))
        diff.rebindWorkspace(to: unchanged)
        await diff.save()
        XCTAssertTrue(PaneContent.diff(diff).hasUnresolvedSave)
        XCTAssertEqual(diff.fileEncoding, .utf8)
        diff.reload()
        XCTAssertFalse(diff.isLoading, "Refresh must not discard an unpublished encoding choice")
        XCTAssertTrue(PaneContent.diff(diff).hasUnresolvedSave)
        let retry = Task { await diff.save(as: .utf8BOM) }
        try await wait { await unchanged.writing }
        await unchanged.finishWrite()
        await retry.value
        XCTAssertEqual(diff.fileEncoding, .utf8BOM)
        XCTAssertFalse(PaneContent.diff(diff).hasUnresolvedSave)
        let converted = await unchanged.stored()
        XCTAssertEqual(converted, TextFileEncoding.utf8BOM.encoded(latest))
    }

    func testWorktreeDiffRejectsEncodingThatWouldExceedFiveMiB() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("encoded-limit.txt")
        let initial = Data("seed\n".utf8)
        try initial.write(to: path)
        let diff = DiffTab(repoRoot: directory.path, path: path.lastPathComponent,
                           source: .worktree, untracked: true, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        try await wait { diff.canPresentNativeContent }
        diff.autoSaveSuspendedForClose = true
        let row = String(repeating: "0123456789", count: 8) + "\n"
        let newText = String(repeating: row, count: (5 << 20) / (row.utf16.count * 2) + 1)
        XCTAssertLessThan(newText.utf8.count, 5 << 20)
        XCTAssertGreaterThan(try XCTUnwrap(TextFileEncoding.utf16LEBOM.encoded(newText)).count, 5 << 20)
        let editStart = CFAbsoluteTimeGetCurrent()
        try replaceNativeDiffText(diff, with: newText)
        let editSeconds = CFAbsoluteTimeGetCurrent() - editStart
        print("AUDIT_DIFF_DETACHED_BULK_EDIT bytes=\(newText.utf8.count) seconds=\(editSeconds)")
        XCTAssertLessThan(editSeconds, 10, "A detached editor must not realize the entire document to reveal an invisible caret")
        await diff.save(as: .utf16LEBOM)
        XCTAssertNotNil(diff.saveError, "Oversized encoded output must not publish an unreadable Diff")
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), initial)
        await diff.save()
        XCTAssertNil(diff.saveError)
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(newText.utf8))
        XCTAssertEqual(diff.fileEncoding, .utf8)
    }

    func testWorktreeDiffRejectsExternalSameSizeAndMtimeWithoutLosingDraft() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let relative = "same-size.swift"
        let path = directory.appendingPathComponent(relative)
        let original = "let item = 1\n"
        let external = "let item = 9\n"
        let draft = "let item = 2\n"
        try Data(original.utf8).write(to: path)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: path.path)
        let diff = DiffTab(repoRoot: directory.path, path: relative, source: .worktree,
                           untracked: true, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { diff.canPresentNativeContent }
        diff.autoSaveSuspendedForClose = true
        try replaceNativeDiffText(diff, with: draft)
        try Data(external.utf8).write(to: path)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: path.path)
        XCTAssertEqual(try Data(contentsOf: path).count, original.utf8.count)
        XCTAssertEqual(try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date), timestamp)
        await diff.save()
        XCTAssertNotNil(diff.saveError, "Same byte count and mtime cannot authorize an old snapshot")
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(draft.utf8))
        XCTAssertEqual(try Data(contentsOf: path), Data(external.utf8))
    }

    func testCanonicalEquivalentEditDuringDiffWriteRemainsDirty() async throws {
        let domain = "bailey-canonical-save-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "canonical.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: DiffViewPreferences(defaults: defaults))
        try await wait { !diff.isLoading }
        try replaceNativeDiffText(diff, with: "café")
        let saving = Task { await diff.save() }
        try await wait { await backend.writing }
        try replaceNativeDiffText(diff, with: "cafe\u{301}")
        await backend.finishWrite()
        await saving.value
        let stored = await backend.stored()
        XCTAssertEqual(stored, Data("café".utf8))
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data("cafe\u{301}".utf8))
    }

    func testCanonicalEquivalentGitContentIsARealDiff() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("canonical.txt")
        let composed = "let café = 1\n"
        let decomposed = "let cafe\u{301} = 1\n"
        try Data(composed.utf8).write(to: path)
        for arguments in [["add", "."], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        try Data(decomposed.utf8).write(to: path)
        let domain = "bailey-canonical-diff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let diff = DiffTab(repoRoot: directory.path, path: "canonical.txt", source: .worktree,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { !diff.isLoading }
        XCTAssertNil(diff.error)
        XCTAssertEqual(Data(diff.oldContent.utf8), Data(composed.utf8))
        XCTAssertEqual(Data(diff.newContent.utf8), Data(decomposed.utf8))
        XCTAssertTrue(diff.hasChanges)
        guard diff.hasChanges else { return }
        try await wait { diff.display != nil }
        let display = try XCTUnwrap(diff.display)
        XCTAssertTrue(display.computation.unified.rows.contains { $0.kind == .removed })
        XCTAssertTrue(display.computation.unified.rows.contains { $0.kind == .added })
    }

    func testCP936WorktreeDiffWithUnicodeFilenameAndUnquotedGitPaths() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "中.rpy"
        let path = directory.appendingPathComponent(name)
        let old = "# -*- coding: mbcs -*-\n# 模型 1\n"
        let new = "# -*- coding: mbcs -*-\n# 模型 2\n"
        XCTAssertEqual(GitCommandExecution.run(
            ["config", "core.quotePath", "false"], in: directory.path
        ).status, 0)
        try XCTUnwrap(TextFileEncoding.gbk.encoded(old)).write(to: path)
        for args in [["add", name], ["commit", "-qm", "base"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try XCTUnwrap(TextFileEncoding.gbk.encoded(new)).write(to: path)
        let tab = DiffTab(
            repoRoot: directory.path, path: name, source: .worktree,
            untracked: false, origPath: nil, backend: LocalDiffGitBackend(windowsCodePage: true),
            workspaceIdentity: "ssh:windows", preferences: try isolatedPreferences()
        )
        try await wait { !tab.isLoading }
        XCTAssertNil(tab.error, "Git patch metadata must not mix UTF-8 paths into CP936 hunks")
        XCTAssertEqual(tab.oldContent, old)
        XCTAssertEqual(tab.newContent, new)
        XCTAssertTrue(tab.hasChanges)
        try await wait { tab.display != nil }
    }

    func testCSVWorktreeAndGitBlobKeepCodingCellAndConvertOnlyOnExplicitSave() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "实验.CSV"
        let file = directory.appendingPathComponent(name)
        let old = "# coding: GBK,模型🧪\r\n0,10\r\n"
        let current = "# coding: GBK,模型🧪\r\n0,20\r\n"
        try Data(old.utf8).write(to: file)
        for args in [["add", name], ["commit", "-qm", "CSV baseline"]] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data(current.utf8).write(to: file)
        let tab = DiffTab(
            repoRoot: directory.path, path: name, source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: try isolatedPreferences()
        )
        tab.autoSaveSuspendedForClose = true
        try await wait { !tab.isLoading }
        XCTAssertNil(tab.error)
        XCTAssertEqual(Data(tab.oldContent.utf8), Data(old.utf8))
        XCTAssertEqual(Data(tab.newContent.utf8), Data(current.utf8))
        XCTAssertEqual(tab.fileEncoding, .utf8)
        XCTAssertEqual(try Data(contentsOf: file), Data(current.utf8))

        await tab.save(as: .utf16BEBOM)
        XCTAssertNil(tab.saveError)
        XCTAssertEqual(try Data(contentsOf: file), TextFileEncoding.utf16BEBOM.encoded(current))
    }

    func testEncodingOnlyGitChangeRemainsVisibleWhenDecodedTextMatches() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("encoding.txt")
        let text = "unchanged text\n"
        try Data(text.utf8).write(to: path)
        for args in [["add", "encoding.txt"], ["commit", "-qm", "base"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(text)).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "encoding.txt"], in: directory.path).status, 0)
        let tab = DiffTab(
            repoRoot: directory.path, path: "encoding.txt", source: .staged,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: try isolatedPreferences()
        )
        try await wait { !tab.isLoading }
        XCTAssertNil(tab.error)
        XCTAssertEqual(tab.oldContent, text)
        XCTAssertEqual(tab.newContent, text)
        XCTAssertEqual(tab.fileEncoding, .utf8BOM)
        XCTAssertEqual(tab.encodingOnlyChange, "UTF-8 → UTF-8 BOM")
        XCTAssertTrue(tab.hasChanges, "Git changed only the encoded bytes, not the visible text")
        try await wait { tab.display != nil }

        XCTAssertEqual(GitCommandExecution.run(
            ["restore", "--staged", "--", "encoding.txt"], in: directory.path
        ).status, 0)
        let worktree = DiffTab(
            repoRoot: directory.path, path: "encoding.txt", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: try isolatedPreferences()
        )
        try await wait { !worktree.isLoading }
        XCTAssertNil(worktree.error)
        XCTAssertEqual(worktree.oldContent, text)
        XCTAssertEqual(worktree.newContent, text)
        XCTAssertEqual(worktree.encodingOnlyChange, "UTF-8 → UTF-8 BOM")
        XCTAssertTrue(worktree.hasChanges)
        try await wait { worktree.display != nil }
    }

    func testBOMOnlyEOLChangeIsGitCleanAfterGitNormalization() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("signed.txt")
        try Data("signed.txt text eol=lf\n".utf8).write(
            to: directory.appendingPathComponent(".gitattributes")
        )
        let canonical = "first\nsecond\n"
        let checkout = "first\r\nsecond\r\n"
        try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(canonical)).write(to: file)
        for args in [["add", "."], ["commit", "-qm", "base"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try XCTUnwrap(TextFileEncoding.utf8BOM.encoded(checkout)).write(to: file)
        XCTAssertEqual(
            GitCommandExecution.run(["diff", "--numstat", "--", "signed.txt"],
                                    in: directory.path).stdout,
            ""
        )
        let tab = DiffTab(
            repoRoot: directory.path, path: "signed.txt", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: try isolatedPreferences()
        )
        try await wait { !tab.isLoading }
        XCTAssertNil(tab.error)
        XCTAssertEqual(tab.newContent, checkout)
        XCTAssertFalse(tab.hasChanges, "Git's clean filter must decide, not raw BOM/CRLF")
        XCTAssertNil(tab.display)
        XCTAssertEqual(try Data(contentsOf: file), TextFileEncoding.utf8BOM.encoded(checkout))
    }

    func testBOMEncodedGitTextKeepsCompleteReadAndSaveWithoutTextPatchProjection() async throws {
        for encoding in [TextFileEncoding.utf8BOM, .utf16LEBOM, .utf16BEBOM] {
            let directory = try repository()
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("signed.txt")
            let before = "模型 1\n"
            let after = "模型 2\n"
            try XCTUnwrap(encoding.encoded(before)).write(to: path)
            for args in [["add", "signed.txt"], ["commit", "-qm", "base"]] {
                XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
            }
            try XCTUnwrap(encoding.encoded(after)).write(to: path)
            let tab = DiffTab(
                repoRoot: directory.path, path: "signed.txt", source: .worktree,
                untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                workspaceIdentity: nil, preferences: try isolatedPreferences()
            )
            try await wait({ !tab.isLoading && tab.display != nil }, timeout: 30)
            XCTAssertNil(tab.error)
            XCTAssertEqual(tab.oldContent, before)
            XCTAssertEqual(tab.newContent, after)
            XCTAssertEqual(tab.fileEncoding, encoding)
            XCTAssertTrue(tab.hasChanges)
            try replaceNativeDiffText(tab, with: after + "新增行\n")
            await tab.save()
            XCTAssertNil(tab.saveError)
            XCTAssertEqual(try Data(contentsOf: path), encoding.encoded(after + "新增行\n"))
        }
    }

    func testBOMlessUTF16GitDiffUsesOriginalBlobsAndEditableWorktree() async throws {
        for encoding in [TextFileEncoding.utf16LE, .utf16BE] {
            let directory = try repository()
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("values.txt")
            try Data("values.txt -text -diff\n".utf8).write(to: directory.appendingPathComponent(".gitattributes"))
            let before = "name,value\r\nalpha,模型🧪\rbeta,before\n"
            let stage = "name,value\r\nalpha,模型🧪\rbeta,in-index\n"
            let working = "name,value\r\nalpha,模型🧪\rbeta,in-file\n"
            let afterSave = working + "new,新增\r\n"
            let beforeBytes = try XCTUnwrap(encoding.encoded(before))
            let stageBytes = try XCTUnwrap(encoding.encoded(stage))
            let workingBytes = try XCTUnwrap(encoding.encoded(working))
            try beforeBytes.write(to: path)
            for args in [["add", "."], ["commit", "-qm", "base"]] {
                XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
            }
            let headOID = GitCommandExecution.run(["rev-parse", "HEAD:values.txt"], in: directory.path).stdout
            XCTAssertEqual(headOID, GitCommandExecution.run(["hash-object", "values.txt"], in: directory.path).stdout)
            try stageBytes.write(to: path)
            XCTAssertEqual(GitCommandExecution.run(["add", "values.txt"], in: directory.path).status, 0)
            let indexOID = GitCommandExecution.run(["rev-parse", ":values.txt"], in: directory.path).stdout
            XCTAssertNotEqual(headOID, indexOID)
            XCTAssertEqual(indexOID, GitCommandExecution.run(["hash-object", "values.txt"], in: directory.path).stdout)
            try workingBytes.write(to: path)
            XCTAssertTrue(GitCommandExecution.run(["diff", "--", "values.txt"], in: directory.path).stdout
                .contains("Binary files"), "Git cannot supply text patch coordinates for this source")

            let backend = LocalWorkspaceBackend.shared
            let staged = DiffTab(repoRoot: directory.path, path: "values.txt", source: .staged,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: try isolatedPreferences())
            defer { staged.retireContent() }
            try await wait { !staged.isLoading }
            XCTAssertNil(staged.error)
            XCTAssertEqual(staged.oldContent, before)
            XCTAssertEqual(staged.newContent, stage)
            XCTAssertEqual(staged.fileEncoding, encoding)
            XCTAssertTrue(staged.hasChanges)
            XCTAssertFalse(staged.isEditing)

            let worktree = DiffTab(repoRoot: directory.path, path: "values.txt", source: .worktree,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: try isolatedPreferences())
            defer { worktree.retireContent() }
            try await wait { !worktree.isLoading }
            XCTAssertNil(worktree.error)
            XCTAssertEqual(worktree.oldContent, stage)
            XCTAssertEqual(worktree.newContent, working)
            XCTAssertEqual(worktree.fileEncoding, encoding)
            XCTAssertTrue(worktree.hasChanges)
            try await wait { worktree.display != nil }
            try replaceNativeDiffText(worktree, with: afterSave)
            await worktree.save()
            XCTAssertNil(worktree.saveError)
            XCTAssertEqual(try Data(contentsOf: path), encoding.encoded(afterSave))
            XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD:values.txt"], in: directory.path).stdout, headOID)
            XCTAssertEqual(GitCommandExecution.run(["rev-parse", ":values.txt"], in: directory.path).stdout, indexOID)
        }
    }

    func testMBCSStagedAndWorktreeDiffUseRealGitAndSaveOriginalCP936Bytes() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("abaqus.rpy")
        let before = "# -*- coding: mbcs -*-\n# 模型装配件个数 1\n"
        let stagedText = "# -*- coding: mbcs -*-\n# 模型装配件个数 2\n"
        let worktreeText = "# -*- coding: mbcs -*-\n# 模型装配件个数 3\n"
        try XCTUnwrap(TextFileEncoding.gbk.encoded(before)).write(to: path)
        for args in [["add", "abaqus.rpy"], ["commit", "-qm", "base"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try XCTUnwrap(TextFileEncoding.gbk.encoded(stagedText)).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "abaqus.rpy"], in: directory.path).status, 0)
        try XCTUnwrap(TextFileEncoding.gbk.encoded(worktreeText)).write(to: path)

        let codePageLookups = OSAllocatedUnfairLock(initialState: 0)
        let backend = LocalDiffGitBackend(windowsCodePage: true, codePageLookup: {
            codePageLookups.withLock { $0 += 1 }
        })
        let staged = DiffTab(
            repoRoot: directory.path, path: "abaqus.rpy", source: .staged,
            untracked: false, origPath: nil, backend: backend,
            workspaceIdentity: "ssh:windows", preferences: try isolatedPreferences()
        )
        try await wait { !staged.isLoading }
        XCTAssertNil(staged.error)
        XCTAssertEqual(staged.newContent, stagedText)
        XCTAssertEqual(staged.oldContent, before)
        XCTAssertEqual(staged.fileEncoding, .gbk)
        XCTAssertTrue(staged.hasChanges)
        XCTAssertFalse(staged.isEditing)
        try await wait { staged.display != nil }
        let afterStaged = codePageLookups.withLock { $0 }
        XCTAssertEqual(afterStaged, 2)

        let worktree = DiffTab(
            repoRoot: directory.path, path: "abaqus.rpy", source: .worktree,
            untracked: false, origPath: nil, backend: backend,
            workspaceIdentity: "ssh:windows", preferences: try isolatedPreferences()
        )
        try await wait { !worktree.isLoading }
        XCTAssertNil(worktree.error)
        XCTAssertEqual(worktree.oldContent, stagedText)
        XCTAssertEqual(worktree.newContent, worktreeText)
        XCTAssertEqual(worktree.fileEncoding, .gbk)
        XCTAssertTrue(worktree.hasChanges)
        try await wait { worktree.display != nil }
        XCTAssertEqual(codePageLookups.withLock { $0 } - afterStaged, 2,
                       "Only the two newly read text versions need an encoding lookup.")
        try replaceNativeDiffText(worktree, with: worktreeText + "# 新增一行\n")
        await worktree.save()
        XCTAssertNil(worktree.saveError)
        XCTAssertEqual(try Data(contentsOf: path),
                       TextFileEncoding.gbk.encoded(worktreeText + "# 新增一行\n"))
        await worktree.save(as: .utf8)
        XCTAssertNotNil(worktree.saveError, "A coding cookie cannot silently become false")
        XCTAssertEqual(try Data(contentsOf: path),
                       TextFileEncoding.gbk.encoded(worktreeText + "# 新增一行\n"))
        XCTAssertEqual(GitCommandExecution.run(["status", "--short"], in: directory.path).status, 0)
    }

    func testNewCP936ReplayFileInUnbornStagedRepositoryIsNotBinary() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let contents = "# -*- coding: mbcs -*-\n# 模型装配件个数 4\n"
        let path = directory.appendingPathComponent("abaqus.rpy")
        try XCTUnwrap(TextFileEncoding.gbk.encoded(contents)).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "abaqus.rpy"], in: directory.path).status, 0)
        let diff = DiffTab(
            repoRoot: directory.path, path: "abaqus.rpy", source: .staged,
            untracked: false, origPath: nil, backend: LocalDiffGitBackend(windowsCodePage: true),
            workspaceIdentity: "ssh:windows", preferences: try isolatedPreferences()
        )
        try await wait({ !diff.isLoading && diff.display != nil }, timeout: 30)
        XCTAssertNil(diff.error)
        XCTAssertEqual(diff.oldContent, "")
        XCTAssertEqual(diff.newContent, contents)
        XCTAssertEqual(diff.fileEncoding, .gbk)
        XCTAssertTrue(diff.hasChanges)
        XCTAssertFalse(diff.isEditing)
    }

    func testUnmarkedCP936StagedGitTextCanReopenWithExplicitEncoding() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("legacy.py")
        try Data("baseline\n".utf8).write(to: path)
        for args in [["add", "legacy.py"], ["commit", "-qm", "base"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let changed = "中文注释\n"
        try XCTUnwrap(TextFileEncoding.gbk.encoded(changed)).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "legacy.py"], in: directory.path).status, 0)
        let diff = DiffTab(
            repoRoot: directory.path, path: "legacy.py", source: .staged,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: try isolatedPreferences()
        )
        try await wait { !diff.isLoading }
        XCTAssertNotNil(diff.error)
        XCTAssertTrue(diff.canReopenWithEncoding)
        XCTAssertFalse(diff.canSaveWithEncoding)
        XCTAssertFalse(diff.canChangeLayout, "No text comparison is available until recovery")
        diff.reopen(using: .gbk)
        try await wait { !diff.isLoading }
        XCTAssertNil(diff.error)
        XCTAssertEqual(diff.newContent, changed)
        XCTAssertEqual(diff.oldContent, "baseline\n")
        XCTAssertEqual(diff.fileEncoding, .gbk)
        XCTAssertTrue(diff.hasChanges)
        XCTAssertTrue(diff.canChangeLayout)
        XCTAssertTrue(diff.canReopenWithEncoding)
        XCTAssertFalse(diff.canSaveWithEncoding, "Staged bytes are read-only")
    }

    func testCompactWorktreeFindReplacesTheOriginalLongLineTailAndSavesExactBytes() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "minified.html"
        let file = root.appendingPathComponent(name)
        let originalMarker = "BAILEY_RAW_LONG_LINE_TAIL"
        let replacement = "BAILEY_SAVED_TAIL_尾🎼"
        let chunk = #"<span data-k="10">ASCII 日本語 👩🏽‍💻 é שלום</span>"# + "\t"
        let longLine = String(repeating: chunk, count: ((5 << 20) - 1_024) / chunk.utf8.count)
        let head = "<html>\r\n" + longLine + "<!--"
        let tail = "-->\r\n</html>" // Keep the original CRLF and missing final LF.
        let changed = head + originalMarker + tail
        let original = head + originalMarker + "-->\r\n<p>gone in worktree</p>\r\n</html>"
        let changedBytes = Data(changed.utf8)
        let expected = head + replacement + tail
        XCTAssertGreaterThan(changedBytes.count, 4 << 20)
        XCTAssertLessThan(original.utf8.count, 5 << 20)
        try Data("minified.html -text -filter -working-tree-encoding\n".utf8)
            .write(to: root.appendingPathComponent(".gitattributes"))
        try Data(original.utf8).write(to: file)
        for arguments in [["add", ".gitattributes", name], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: root.path).status, 0)
        }
        let indexedBlob = GitCommandExecution.run(["rev-parse", ":\(name)"], in: root.path)
        XCTAssertEqual(indexedBlob.status, 0)
        try changedBytes.write(to: file, options: .atomic)

        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let diff = DiffTab(repoRoot: root.path, path: name, source: .worktree,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        defer { diff.retireContent() }
        diff.autoSaveSuspendedForClose = true
        try await wait({ diff.canPresentNativeContent && diff.editableBaseline != nil }, timeout: 20)
        XCTAssertTrue(diff.isEditing && diff.isEditableNow)
        let window = NSWindow(contentRect: NSRect(x: -920, y: -920, width: 800, height: 390),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let surface = DiffNativeSurface(diff: diff)
        diff.nativeSurface = surface
        window.contentView = surface
        surface.render()
        let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
        XCTAssertEqual(panes.count, 2)
        let editor = try XCTUnwrap(panes.first(where: { $0.textView.isEditable })?.textView)
        let baselinePane = try XCTUnwrap(panes.first(where: { !$0.textView.isEditable }))
        let baseline = baselinePane.textView
        let viewport = baseline.nativeLayoutManager.textViewportLayoutController
        XCTAssertNil(viewport.viewportRange)
        XCTAssertNil(baselinePane.firstVisibleRowIndex)
        XCTAssertNil(viewport.viewportRange, "Reading an anchor must not lay out the old projection")
        let font = TerminalFont.editor()
        let paragraph = DiffTypography.paragraphStyle(for: font)
        for pane in panes {
            pane.applyTypography(font: font, paragraphStyle: paragraph,
                                 textColor: pane.textView.textColor ?? .textColor,
                                 longLineDisplayWidth: .compact)
        }
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertTrue(window.makeFirstResponder(baseline))

        surface.presentFind(replacing: true)
        let find = diff.textFind
        XCTAssertTrue(find.target === editor && find.isPresented && find.showsReplace)
        find.query = originalMarker
        let requiredRange = (changed as NSString).range(of: originalMarker)
        XCTAssertGreaterThan(requiredRange.location, 16_384)
        try await wait({ find.total == 1 && find.currentMatch == requiredRange }, timeout: 12)
        XCTAssertEqual(editor.selectedRange(), requiredRange)
        find.replacement = replacement
        find.replace(all: true)
        try await wait({ diff.isDirty }, timeout: 12)
        XCTAssertTrue(editor.truncatesLongLines)
        XCTAssertEqual(Data(editor.string.utf8), Data(expected.utf8))
        XCTAssertEqual(try Data(contentsOf: file), changedBytes)
        await diff.save()
        XCTAssertNil(diff.saveError)
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(try Data(contentsOf: file), Data(expected.utf8))
        let indexAfterSave = GitCommandExecution.run(["rev-parse", ":\(name)"], in: root.path)
        XCTAssertEqual(indexAfterSave.status, 0)
        XCTAssertEqual(indexAfterSave.stdout, indexedBlob.stdout)

        find.dismiss()
        diff.setDiffStyle(.unified)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let visible = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
        XCTAssertEqual(visible.count, 1)
        XCTAssertTrue(visible.first?.textView === editor)
        XCTAssertEqual(Data(editor.string.utf8), Data(expected.utf8))
    }

    func testTextContainingGitBinaryPatchWordsOpensAndSavesInWorktreeDiff() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("ordinary.txt")
        try Data("before\n".utf8).write(to: path)
        for arguments in [["add", "ordinary.txt"], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let changed = "Binary files a/x and b/x differ\nGIT binary patch\n"
        try Data(changed.utf8).write(to: path)
        let tab = DiffTab(
            repoRoot: directory.path, path: "ordinary.txt", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: try isolatedPreferences()
        )
        try await wait { !tab.isLoading }
        XCTAssertNil(tab.error, "Text lines must not be treated as binary patch metadata")
        try await wait { tab.display != nil }
        XCTAssertEqual(tab.newContent, changed)
        XCTAssertTrue(tab.hasChanges)
        XCTAssertTrue(tab.isEditing)
        try replaceNativeDiffText(tab, with: changed + "saved\n")
        await tab.save()
        XCTAssertNil(tab.saveError)
        XCTAssertEqual(try Data(contentsOf: path), Data((changed + "saved\n").utf8))
    }

    func testCanonicalEquivalentNativeDiffEditSaveAndReload() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("canonical.txt")
        let composed = "café 中文👋\n"
        let decomposed = "cafe\u{301} 中文👋\n"
        try Data(composed.utf8).write(to: path)
        let domain = "bailey-canonical-edit-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let diff = DiffTab(repoRoot: directory.path, path: "canonical.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { !diff.isLoading && diff.display != nil }
        diff.autoSaveSuspendedForClose = true
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(findNativeTextView(in: host, editable: true))
        editor.insertText(decomposed, replacementRange: NSRange(location: 0, length: composed.utf16.count))
        editor.breakUndoCoalescing()
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(decomposed.utf8))
        XCTAssertTrue(diff.isDirty)
        editor.undoManager?.undo()
        XCTAssertFalse(diff.isDirty)
        editor.undoManager?.redo()
        XCTAssertTrue(diff.isDirty)
        await diff.save()
        XCTAssertEqual(try Data(contentsOf: path), Data(decomposed.utf8))
        XCTAssertFalse(diff.isDirty)
        try await wait { diff.newContent.utf8.elementsEqual(decomposed.utf8) }
        XCTAssertTrue(editor.isEditable)
        XCTAssertEqual(editor.string, decomposed)
        try Data(composed.utf8).write(to: path)
        diff.reload()
        try await wait { !diff.isLoading }
        try await wait { diff.display?.computation.splitRight.text.utf8.elementsEqual(composed.utf8) == true }
        let newDisplayID = diff.display?.id
        try Data(decomposed.utf8).write(to: path)
        diff.reload()
        try await wait { !diff.isLoading }
        try await wait { diff.display?.id != newDisplayID }
        XCTAssertEqual(Data(try XCTUnwrap(diff.display).computation.splitRight.text.utf8), Data(decomposed.utf8))
    }

    func testFourMiBUnknownNativeEditsDoNotRebuildEntireDirtyDictionary() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("large-native-edit.txt")
        let row = String(repeating: "abc ", count: 40) + "\n"
        let source = String(repeating: row, count: (4 << 20) / row.utf8.count)
        try Data(source.utf8).write(to: path)
        let diff = DiffTab(repoRoot: directory.path, path: path.lastPathComponent,
                           source: .worktree, untracked: true, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        try await wait({ diff.canPresentNativeContent }, timeout: 30)
        let surface = DiffNativeSurface(diff: diff)
        surface.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        diff.nativeSurface = surface
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        XCTAssertFalse(diff.isDirty)

        let started = CFAbsoluteTimeGetCurrent()
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 1), with: "Q")
        XCTAssertTrue(diff.isDirty)
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 1), with: "a")
        XCTAssertFalse(diff.isDirty)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
        print("P3_DIFF_UNKNOWN_DIRTY_4M elapsed_ms=\(elapsedMs)")
        XCTAssertLessThan(elapsedMs, 1_200,
                          "Unknown native changes must not rebuild a multi-MiB character-frequency map")
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(source.utf8))
    }

    func testNativeDiffDirtyTrackerDistinguishesInitialLoadManualRevertAndUnicode() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("native-dirty.swift")
        let original = "LEFT_A RIGHT_B café\n"
            + (0..<1_000).map { "let line\($0) = \($0)\n" }.joined()
        try Data(original.utf8).write(to: path)
        let diff = DiffTab(repoRoot: directory.path, path: path.lastPathComponent,
                           source: .worktree, untracked: true, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        try await wait({ diff.canPresentNativeContent }, timeout: 15)
        let surface = DiffNativeSurface(diff: diff)
        surface.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        diff.nativeSurface = surface
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        XCTAssertEqual(Data(editor.string.utf8), Data(original.utf8))
        XCTAssertFalse(diff.isDirty, "Loading the Git snapshot is not a native user edit")

        let source = original as NSString
        let first = source.range(of: "LEFT_A").location + "LEFT_".utf16.count
        let second = source.range(of: "RIGHT_B").location + "RIGHT_".utf16.count
        for (location, content, dirty) in [
            (first, "X", true), (second, "Y", true),
            (first, "A", true), (second, "B", false),
        ] {
            editor.insertText(content, replacementRange: NSRange(location: location, length: 1))
            editor.breakUndoCoalescing()
            XCTAssertEqual(diff.isDirty, dirty, "Manual reversals must match original bytes")
        }
        XCTAssertEqual(Data(editor.string.utf8), Data(original.utf8))

        editor.textStorage?.replaceCharacters(in: NSRange(location: first, length: 1), with: "Q")
        XCTAssertTrue(diff.isDirty, "Direct TextKit edits can bypass shouldChangeTextIn")
        editor.textStorage?.replaceCharacters(in: NSRange(location: first, length: 1), with: "A")
        XCTAssertFalse(diff.isDirty)

        let composed = (editor.string as NSString).range(of: "café")
        editor.insertText("cafe\u{301}", replacementRange: composed)
        XCTAssertTrue(diff.isDirty, "Canonical equality must not imply byte equality")
        XCTAssertFalse(diff.editedNewContent.utf8.elementsEqual(original.utf8))
        editor.insertText("café", replacementRange: NSRange(location: composed.location,
                                                             length: "cafe\u{301}".utf16.count))
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(Data(editor.string.utf8), Data(original.utf8))

        editor.insertText("saved", replacementRange: NSRange(location: original.utf16.count,
                                                              length: 0))
        XCTAssertTrue(diff.isDirty)
        await diff.save()
        XCTAssertNil(diff.saveError)
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data(editor.string.utf8))
        XCTAssertEqual(GitCommandExecution.run(["ls-files", "-z"], in: directory.path).stdout, "")
    }

    private func clickDiffSourceRow(_ pane: DiffCodePaneView, in window: NSWindow) async throws {
        try await wait {
            pane.layoutSubtreeIfNeeded()
            pane.scrollView.layoutSubtreeIfNeeded()
            pane.textView.nativeLayoutManager.textViewportLayoutController.layoutViewport()
            return DiffRowGeometry.visibleRows(
                textView: pane.textView, decorations: pane.decorations
            ).contains { row in
                row.index < pane.decorations.rows.count
                    && pane.decorations.rows[row.index].newLine != nil
            }
        }
        let rows = DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations
        )
        let target = try XCTUnwrap(rows.first {
            $0.index < pane.decorations.rows.count
                && pane.decorations.rows[$0.index].newLine != nil
                && pane.decorations.rows[$0.index].collapsed == nil
        })
        let position = pane.textView.convert(
            NSPoint(x: 12, y: target.frame.midY), to: nil
        )
        let click = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: position, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1,
            clickCount: 1, pressure: 1
        ))
        pane.textView.mouseDown(with: click)
    }

    /// Exercise the storage event path even when the test does not mount SwiftUI.
    private func replaceNativeDiffText(_ diff: DiffTab, with text: String,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) throws {
        let surface: DiffNativeSurface
        if let existing = diff.nativeSurface {
            surface = existing
        } else {
            surface = DiffNativeSurface(diff: diff)
            surface.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
            diff.nativeSurface = surface
        }
        surface.render()
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true),
                                   file: file, line: line)
        editor.insertText(text, replacementRange: NSRange(location: 0,
                                                          length: editor.string.utf16.count))
        editor.breakUndoCoalescing()
        XCTAssertEqual(Data(editor.string.utf8), Data(text.utf8), file: file, line: line)
    }

    private func findNativeSurface(in view: NSView) -> DiffNativeSurface? {
        if let surface = view as? DiffNativeSurface { return surface }
        return view.subviews.lazy.compactMap { self.findNativeSurface(in: $0) }.first
    }

    private func findNativeTextView(in view: NSView, editable: Bool? = nil) -> DiffTextView? {
        if let textView = view as? DiffTextView,
           editable == nil || textView.isEditable == editable { return textView }
        return view.subviews.lazy.compactMap { self.findNativeTextView(in: $0, editable: editable) }.first
    }

    private func wait(
        _ condition: () async -> Bool,
        pollingInterval: Duration = .milliseconds(15),
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("Native or backend operation did not settle", file: file, line: line)
                throw WorkspaceError.timedOut
            }
            try await Task.sleep(for: pollingInterval)
        }
    }

    private func lfsRepository() throws -> URL {
        guard GitCommandExecution.run(["lfs", "version"],
                                      in: FileManager.default.temporaryDirectory.path).status == 0 else {
            throw XCTSkip("Git LFS is not installed on this test host")
        }
        let root = try repository()
        for args in [
            ["config", "core.hooksPath", ".git/hooks"],
            ["lfs", "install", "--local"],
            ["config", "core.hooksPath", "/dev/null"],
            ["lfs", "track", "*.csv"],
        ] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        return root
    }

    private func repository() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitFixture(in: directory, name: "Diff Test", email: "test@invalid",
                                 hooksPath: "/dev/null")
        return directory
    }

    func testSwitchingLoadedDiffTabsKeepsEachNativeDocument() async throws {
        let suite = "bailey-diff-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let aBackend = DiffWorkspaceFixture()
        let bText = "different B document"
        let bBytes = Data(bText.utf8)
        let bBackend = DiffWorkspaceFixture(contents: bBytes)
        let a = DiffTab(repoRoot: "/fixture", path: "A.txt", source: .worktree,
                        untracked: true, origPath: nil, backend: aBackend,
                        workspaceIdentity: nil, preferences: preferences)
        try await wait { a.display != nil }

        let selection = DiffSelectionFixture(a)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 570),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffSelectionFixtureView(selection: selection))
        window.contentView = host
        window.orderFront(nil)
        try await wait { self.findNativeSurface(in: host) === a.nativeSurface && a.nativeSurface != nil }

        await bBackend.pauseOneRead()
        let b = DiffTab(repoRoot: "/fixture", path: "B.txt", source: .worktree,
                        untracked: true, origPath: nil, backend: bBackend,
                        workspaceIdentity: nil, preferences: preferences)
        selection.selected = b
        try await wait { await bBackend.reading }
        await bBackend.finishRead(with: bBytes)
        try await wait { b.display != nil && self.findNativeSurface(in: host) === b.nativeSurface && b.nativeSurface != nil }
        XCTAssertEqual(a.newContent, "baseline😀\r\n")
        XCTAssertEqual(b.newContent, bText)

        selection.selected = a
        try await wait { self.findNativeSurface(in: host)?.diff === a }
        XCTAssertTrue(findNativeSurface(in: host) === a.nativeSurface,
                      "Returning A must mount A's own TextKit document, not B's")
        selection.selected = b
        try await wait { self.findNativeSurface(in: host)?.diff === b }
        XCTAssertTrue(findNativeSurface(in: host) === b.nativeSurface)
    }

    func testNativeDiffEditorFocusLossSavesThroughBackend() async throws {
        let suite = "bailey-diff-focus-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "editable.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { !diff.isLoading && diff.isEditable }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 570),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await wait {
            host.layoutSubtreeIfNeeded()
            return self.findNativeTextView(in: host, editable: true)?.window === window
        }
        let editor = try XCTUnwrap(findNativeTextView(in: host, editable: true))
        XCTAssertTrue(editor.window === window)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        editor.insertText("new🙂", replacementRange: NSRange(location: 0, length: 0))
        try await wait { diff.isDirty }
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(window.firstResponder === editor)
        try await wait { await backend.writing }
        await backend.finishWrite()
        try await wait { !diff.isDirty }
        let saved = await backend.stored()
        XCTAssertEqual(saved, Data("new🙂baseline😀\r\n".utf8))
    }

    func testFocusTriggeredDiffSavePreservesNewestBufferAndFailure() async throws {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "editable.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: "ssh:fixture", preferences: try isolatedPreferences())
        try await wait { !diff.isLoading && diff.isEditable }
        try replaceNativeDiffText(diff, with: "first 中文😀")
        let writesBeforeFocusLoss = await backend.writes
        XCTAssertEqual(writesBeforeFocusLoss, 0, "Editing alone must not automatically write")
        diff.autoSaveOnFocusLoss()
        try await wait { await backend.writing }
        try replaceNativeDiffText(diff, with: "second 中文🪨")
        diff.autoSaveOnFocusLoss()
        await backend.finishWrite()
        try await wait {
            let stored = await backend.stored()
            let writes = await backend.writes
            return stored == Data("first 中文😀".utf8) && writes == 2
        }
        XCTAssertTrue(diff.isDirty)
        await backend.finishWrite()
        try await wait { !diff.isDirty }
        let latest = await backend.stored()
        XCTAssertEqual(latest, Data("second 中文🪨".utf8))

        try replaceNativeDiffText(diff, with: "unsaved during outage")
        diff.autoSaveOnFocusLoss()
        try await wait { await backend.writing }
        await backend.finishWrite(failing: true)
        try await wait { diff.saveError != nil }
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(diff.editedNewContent, "unsaved during outage")
        let retained = await backend.stored()
        XCTAssertEqual(retained, Data("second 中文🪨".utf8))
    }

    func testExactFiveMiBGitIndexWorktreeHistoryAndNativeSaveRemainLossless() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let filename = "exact-limit.swift"
        let path = directory.appendingPathComponent(filename)
        let rowCount = 20_480
        let payload = String(repeating: "x", count: 247)
        let originalRows = (0..<rowCount).map { String(format: "%08d", $0) + payload }
        let original = originalRows.joined(separator: "\n") + "\n"
        XCTAssertEqual(original.utf8.count, 5 << 20)
        try Data(original.utf8).write(to: path)
        for args in [["add", filename], ["commit", "-qm", "five MiB baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let head = GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        var stagedRows = originalRows
        stagedRows[0].replaceSubrange(
            stagedRows[0].startIndex..<stagedRows[0].index(
                stagedRows[0].startIndex, offsetBy: 8), with: "stage000")
        let stagedText = stagedRows.joined(separator: "\n") + "\n"
        try Data(stagedText.utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", filename], in: directory.path).status, 0)
        let stagedIndex = GitCommandExecution.run(
            ["ls-files", "-s", "--", filename], in: directory.path).stdout

        var worktreeRows = stagedRows
        worktreeRows[rowCount / 2].replaceSubrange(
            worktreeRows[rowCount / 2].startIndex..<worktreeRows[rowCount / 2].index(
                worktreeRows[rowCount / 2].startIndex, offsetBy: 8), with: "work0000")
        let worktreeText = worktreeRows.joined(separator: "\n") + "\n"
        try Data(worktreeText.utf8).write(to: path)
        let preferences = try isolatedPreferences()
        let start = CFAbsoluteTimeGetCurrent()
        let historical = DiffTab(repoRoot: directory.path, path: filename,
                                 source: .revision(hash: head), untracked: false,
                                 origPath: nil, backend: LocalWorkspaceBackend.shared,
                                 workspaceIdentity: nil, preferences: preferences)
        let staged = DiffTab(repoRoot: directory.path, path: filename,
                             source: .staged, untracked: false, origPath: nil,
                             backend: LocalWorkspaceBackend.shared,
                             workspaceIdentity: nil, preferences: preferences)
        let worktree = DiffTab(repoRoot: directory.path, path: filename,
                               source: .worktree, untracked: false, origPath: nil,
                               backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
        try await wait({ !historical.isLoading && !staged.isLoading
            && !worktree.isLoading && staged.display != nil
            && worktree.display != nil }, timeout: 60)
        let readyMs = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        XCTAssertNil(historical.error)
        XCTAssertNil(staged.error)
        XCTAssertNil(worktree.error)
        XCTAssertEqual(Data(historical.newContent.utf8), Data(original.utf8))
        XCTAssertEqual(Data(staged.newContent.utf8), Data(stagedText.utf8))
        XCTAssertEqual(Data(worktree.newContent.utf8), Data(worktreeText.utf8))
        XCTAssertFalse(historical.isEditable)
        XCTAssertFalse(staged.isEditable)
        XCTAssertTrue(worktree.isEditable)
        for tab in [staged, worktree] {
            XCTAssertEqual(tab.display?.computation.unified.rows.filter {
                $0.kind == .added
            }.count, 1)
            XCTAssertEqual(tab.display?.computation.unified.rows.filter {
                $0.kind == .removed
            }.count, 1)
        }

        let window = NSWindow(
            contentRect: NSRect(x: -950, y: -950, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let surface = DiffNativeSurface(diff: worktree)
        worktree.nativeSurface = surface
        window.contentView = surface
        window.orderFront(nil)
        let nativeStart = CFAbsoluteTimeGetCurrent()
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let nativeMs = (CFAbsoluteTimeGetCurrent() - nativeStart) * 1_000
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        XCTAssertEqual(Data(editor.string.utf8), Data(worktreeText.utf8))
        XCTAssertFalse(worktree.isDirty)
        editor.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 1),
                                               with: "Z")
        XCTAssertTrue(worktree.isDirty)
        let expected = Data("Z".utf8) + Data(worktreeText.utf8.dropFirst())
        await worktree.save()
        XCTAssertNil(worktree.saveError)
        XCTAssertFalse(worktree.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), expected)
        XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines), head)
        XCTAssertEqual(GitCommandExecution.run(
            ["ls-files", "-s", "--", filename], in: directory.path).stdout, stagedIndex)

        let reopened = DiffTab(repoRoot: directory.path, path: filename,
                               source: .worktree, untracked: false, origPath: nil,
                               backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
        try await wait({ !reopened.isLoading && reopened.display != nil }, timeout: 60)
        XCTAssertNil(reopened.error)
        XCTAssertEqual(Data(reopened.newContent.utf8), expected)
        var usage = rusage()
        _ = getrusage(RUSAGE_SELF, &usage)
        print("P3_DIFF_EXACT_5M ready_ms=\(readyMs) native_ms=\(nativeMs) "
              + "process_peak_rss_mib=\(Double(usage.ru_maxrss) / 1_048_576) "
              + "staged_and_head_unchanged=true saved_bytes=\(expected.count)")
    }

    func testDiffRejectsOversizeAcrossWorktreeStagedAndHistoryWithoutPartialText() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sizes = [(5 << 20) + 1, 8 << 20, 16 << 20, 32 << 20]
        for size in sizes {
            let filename = "oversize-\(size).txt"
            try Data(repeating: 0x61, count: size)
                .write(to: directory.appendingPathComponent(filename))
        }
        for args in [["add", "."], ["commit", "-qm", "oversize sources"]] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let revision = GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let tooLarge = String(localized: "File is too large to diff", table: "Git")
        let preferences = try isolatedPreferences()

        for size in sizes {
            let filename = "oversize-\(size).txt"
            let path = directory.appendingPathComponent(filename)
            let oldIndex = GitCommandExecution.run(
                ["ls-files", "-s", "--", filename], in: directory.path).stdout
            for (label, source) in [
                ("worktree", DiffTab.Source.worktree),
                ("staged", .staged),
                ("revision", .revision(hash: revision))
            ] {
                let tab = DiffTab(repoRoot: directory.path, path: filename, source: source,
                                  untracked: false, origPath: nil,
                                  backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                                  preferences: preferences)
                try await wait({ !tab.isLoading }, timeout: 30)
                XCTAssertEqual(tab.error, tooLarge, "\(label) \(size) bytes")
                XCTAssertFalse(tab.hasLoadedContent, label)
                XCTAssertFalse(tab.isEditable, label)
                XCTAssertEqual(tab.newContent, "", label)
                XCTAssertNil(tab.display, label)
                if case .worktree = source { await tab.save() }
            }
            let actual = try Data(contentsOf: path)
            XCTAssertEqual(actual.count, size)
            XCTAssertEqual(actual.first, 0x61)
            XCTAssertEqual(actual.last, 0x61)
            XCTAssertEqual(GitCommandExecution.run(
                ["ls-files", "-s", "--", filename], in: directory.path).stdout, oldIndex)
            XCTAssertEqual(GitCommandExecution.run(
                ["rev-parse", "HEAD"], in: directory.path).stdout
                    .trimmingCharacters(in: .whitespacesAndNewlines), revision)
            print("P3_DIFF_PRODUCT_LIMIT bytes=\(size) source_count=3 all_rejected=true")
        }
    }

    func testWorktreeStagedHistoryBinarySizeAndSymlink() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = "原文😀\r\n"
        let stagedText = "暂存🪨\r\n"
        let worktreeText = "工作区🙂\r\n"
        let file = directory.appendingPathComponent("tracked.txt")
        try Data(original.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "initial"], in: directory.path).status, 0)
        let hash = GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try Data(stagedText.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "tracked.txt"], in: directory.path).status, 0)
        try Data(worktreeText.utf8).write(to: file)
        let preferences = try isolatedPreferences()

        func diff(_ path: String = "tracked.txt", staged: Bool = false, commit: String? = nil) -> DiffTab {
            DiffTab(repoRoot: directory.path, path: path,
                    source: commit.map { .commit(hash: $0, parent: nil, status: "A") }
                        ?? (staged ? .staged : .worktree), untracked: false,
                    origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                    preferences: preferences)
        }
        let worktree = diff()
        let index = diff(staged: true)
        let history = diff(commit: hash)
        try await wait { !worktree.isLoading && !index.isLoading && !history.isLoading }
        XCTAssertEqual(worktree.oldContent, stagedText)
        XCTAssertEqual(worktree.newContent, worktreeText)
        XCTAssertTrue(worktree.isEditable)
        XCTAssertEqual(index.oldContent, original)
        XCTAssertEqual(index.newContent, stagedText)
        XCTAssertFalse(index.isEditable)
        XCTAssertEqual(history.oldContent, "")
        XCTAssertEqual(history.newContent, original)
        XCTAssertFalse(history.isEditable)

        let pane = PaneTab(content: .diff(worktree))
        let dirty = expectation(description: "Diff dirty propagates through the existing pane")
        withObservationTracking({ _ = pane.content.isDirty }) { dirty.fulfill() }
        try replaceNativeDiffText(worktree, with: "saved😀\r\n")
        await fulfillment(of: [dirty], timeout: 1)
        XCTAssertEqual(worktree.newContent, worktreeText)
        await worktree.save()
        XCTAssertFalse(worktree.isDirty)
        XCTAssertEqual(try Data(contentsOf: file), Data("saved😀\r\n".utf8))

        try Data([0x41, 0x00, 0x42]).write(to: directory.appendingPathComponent("binary.bin"))
        try Data(repeating: 0x41, count: 5 * 1024 * 1024 + 1).write(to: directory.appendingPathComponent("large.txt"))
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("link").path, withDestinationPath: "tracked.txt")
        let binary = diff("binary.bin")
        let large = diff("large.txt")
        let link = diff("link")
        try await wait { !binary.isLoading && !large.isLoading && !link.isLoading }
        XCTAssertNotNil(binary.error)
        XCTAssertFalse(binary.isEditable)
        XCTAssertNotNil(large.error)
        XCTAssertFalse(large.isEditable)
        XCTAssertEqual(link.newContent, "tracked.txt")
        XCTAssertFalse(link.isEditable)
    }

    func testSaveDuringEditFailureAndDisconnectKeepUnsavedContent() async throws {
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "remote.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: "ssh:fixture", preferences: try isolatedPreferences())
        try await wait { !diff.isLoading }
        try replaceNativeDiffText(diff, with: "first😀\r\n")
        let saving = Task { await diff.save() }
        try await wait { await backend.writing }
        try replaceNativeDiffText(diff, with: "second🪨\r\n")
        await backend.finishWrite()
        await saving.value
        XCTAssertTrue(diff.isDirty)
        let firstStored = await backend.stored()
        XCTAssertEqual(firstStored, Data("first😀\r\n".utf8))

        let failing = Task { await diff.save() }
        try await wait { await backend.writing }
        await backend.finishWrite(failing: true)
        await failing.value
        XCTAssertTrue(diff.isDirty)
        XCTAssertNotNil(diff.saveError)

        let outdated = Task { await diff.save() }
        try await wait { await backend.writing }
        let project = Project(customDirectory: "/fixture/offline", layout: .init())
        diff.reevaluateWorkspace(in: project)
        await backend.finishWrite()
        await outdated.value
        XCTAssertTrue(diff.isDirty)
        XCTAssertNotNil(diff.readOnlyReason)
        XCTAssertFalse(diff.isEditableNow)
        XCTAssertEqual(diff.newContent, "second🪨\r\n", "Disconnected native review must still display unsaved edits")
        await diff.save()
        XCTAssertEqual(diff.saveError, diff.readOnlyReason)
        let count = await backend.writes
        XCTAssertEqual(count, 3)
        XCTAssertEqual(diff.editedNewContent, "second🪨\r\n")
        XCTAssertTrue(diff.isDirty)
    }

    func testNativeDiffRendersAndRetainsTextKitSurface() async throws {
        let domain = "bailey-native-render-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "render.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { !diff.isLoading && diff.display != nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func mount() -> NSHostingView<DiffViewerView> {
            let host = NSHostingView(rootView: DiffViewerView(diff: diff))
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            return host
        }

        let first = mount()
        try await wait { diff.nativeSurface != nil && self.findNativeTextView(in: first) != nil }
        let surface = try XCTUnwrap(diff.nativeSurface)
        let textView = try XCTUnwrap(findNativeTextView(in: surface))
        XCTAssertTrue(textView.string.contains("baseline") == true)
        XCTAssertTrue(textView.isEditable)
        XCTAssertTrue(textView.window === window)

        first.removeFromSuperview()
        let second = mount()
        try await wait { self.findNativeTextView(in: second) === textView }
        XCTAssertTrue(diff.nativeSurface === surface)
        XCTAssertTrue(findNativeTextView(in: second) === textView)
        XCTAssertTrue(textView.string.contains("baseline") == true)
        second.removeFromSuperview()
    }


    func testReviewDocumentChangeRestoresHorizontalStartWithoutDiscardingRestyleScroll() throws {
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -940, y: -940, width: 730, height: 370),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.layoutSubtreeIfNeeded()
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .black)

        let oldLine = String(repeating: "before", count: 700)
        let newLine = String(repeating: "after", count: 700)
        let original = DiffComputation.compute(oldText: oldLine + "\n", newText: "initial\n").unified
        pane.setReviewDocument(NSAttributedString(string: original.text), decorations: .review(original))
        pane.layoutSubtreeIfNeeded()
        let clip = pane.scrollView.contentView
        XCTAssertGreaterThan(pane.textView.frame.width, 3000)
        clip.scroll(to: NSPoint(x: 2600, y: 0))
        pane.scrollView.reflectScrolledClipView(clip)
        XCTAssertEqual(clip.bounds.origin.x, 2600, accuracy: 2)

        // A pure restyle/rebuild is the same document and should keep the user's viewport.
        pane.setReviewDocument(NSAttributedString(string: original.text), decorations: .review(original))
        XCTAssertEqual(clip.bounds.origin.x, 2600, accuracy: 2)

        // The new Git snapshot retains a long deleted line, but its newly added
        // content lives near x=0. A stale offset otherwise makes additions blank.
        let changed = DiffComputation.compute(oldText: oldLine + "\n", newText: newLine + "\n").unified
        pane.setReviewDocument(NSAttributedString(string: changed.text), decorations: .review(changed))
        XCTAssertEqual(clip.bounds.origin.x, 0, accuracy: 2)
        XCTAssertEqual(pane.textView.string, changed.text)
    }

    func testWrappedReviewReloadKeepsRealLineAnchorRatherThanFixedPixelEstimate() throws {
        let veryLong = String(repeating: "let a = 1234567890; ", count: 3_300)
        let old = ([veryLong] + (1..<800).map { "line \($0)" }).joined(separator: "\n") + "\n"
        var next = ([veryLong] + (1..<800).map { "line \($0)" })
        next[710] = "line 710 edited"
        let first = DiffComputation.compute(oldText: "", newText: old).unified
        let second = DiffComputation.compute(oldText: "", newText: next.joined(separator: "\n") + "\n").unified
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -950, y: -950, width: 700, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.layoutSubtreeIfNeeded()
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        pane.applyTypography(font: font, paragraphStyle: style, textColor: .black,
                             longLineDisplayWidth: .showAll)
        pane.setReviewDocument(NSAttributedString(string: first.text), decorations: .review(first))
        pane.layoutSubtreeIfNeeded()
        pane.scrollToRow(595)
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let before = try XCTUnwrap(pane.firstVisibleRowIndex)
        XCTAssertGreaterThanOrEqual(before, 593)
        XCTAssertLessThanOrEqual(before, 596)
        XCTAssertTrue(pane.textView.wrapsLines)
        pane.setReviewDocument(NSAttributedString(string: second.text), decorations: .review(second))
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let after = try XCTUnwrap(pane.firstVisibleRowIndex)
        XCTAssertEqual(after, before, "Full display reload must restore the real native paragraph geometry")
        for index in [780, 2, 595] {
            pane.scrollToRow(index)
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let visible = try XCTUnwrap(pane.firstVisibleRowIndex)
            XCTAssertGreaterThanOrEqual(visible, max(0, index - 2))
            XCTAssertLessThanOrEqual(visible, index + 1)
        }
        XCTAssertEqual(pane.textView.string, second.text)
    }

    func testReviewReloadPreservesLogicalRowWithCRLFUnicodeSeparatorsAndFontChanges() throws {
        let source = "start\rbare\u{2028}segment\r\n"
            + (1..<160).map { "line \($0)\r\n" }.joined()
        let updated = source.replacingOccurrences(of: "line 140", with: "line 140 updated")
        let initial = DiffComputation.compute(oldText: "", newText: source).unified
        let changed = DiffComputation.compute(oldText: "", newText: updated).unified
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -930, y: -930, width: 650, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.layoutSubtreeIfNeeded()
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .black)
        pane.setReviewDocument(NSAttributedString(string: initial.text), decorations: .review(initial))
        pane.layoutSubtreeIfNeeded()
        XCTAssertTrue(pane.textView.hasNativeNonLFSeparators)
        pane.scrollToRow(90)
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let before = try XCTUnwrap(pane.firstVisibleRowIndex)
        XCTAssertGreaterThanOrEqual(before, 88)
        XCTAssertLessThanOrEqual(before, 91)
        pane.setReviewDocument(NSAttributedString(string: changed.text), decorations: .review(changed))
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertEqual(pane.firstVisibleRowIndex, before)
        let larger = NSFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        pane.applyTypography(font: larger, paragraphStyle: DiffTypography.paragraphStyle(for: larger),
                             textColor: .black)
        pane.setReviewDocument(NSAttributedString(string: changed.text), decorations: .review(changed))
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(pane.firstVisibleRowIndex), before - 2)
        XCTAssertLessThanOrEqual(try XCTUnwrap(pane.firstVisibleRowIndex), before + 2)
        XCTAssertEqual(pane.textView.string, changed.text)
    }

    func testReviewCompactFoldStartsAtTopAndKeepsContextAfterDeepScroll() throws {
        let original = (0..<900).map { "line \($0)" }
        var edited = original
        edited[594] = "line 594 changed"
        edited[617] = "line 617 changed"
        let oldSource = original.joined(separator: "\n") + "\n"
        let newSource = edited.joined(separator: "\n") + "\n"
        let complete = DiffComputation.compute(oldText: oldSource, newText: newSource).unified
        let compact = DiffComputation.build(core: .compute(oldText: oldSource, newText: newSource),
                                            revealedLines: []).unified
        XCTAssertTrue(compact.rows.contains(where: { $0.collapsed != nil }))
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -930, y: -930, width: 700, height: 750),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.layoutSubtreeIfNeeded()
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.applyTypography(font: font, paragraphStyle: DiffTypography.paragraphStyle(for: font),
                             textColor: .black)
        pane.setReviewDocument(NSAttributedString(string: complete.text), decorations: .review(complete))
        pane.layoutSubtreeIfNeeded()
        let clip = pane.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: 9000))
        pane.scrollView.reflectScrolledClipView(clip)
        XCTAssertGreaterThan(clip.bounds.minY, 750)
        pane.setReviewDocument(NSAttributedString(string: compact.text), decorations: .review(compact))
        pane.layoutSubtreeIfNeeded()
        let expectedHeight = CGFloat(compact.rows.count) * DiffTypography.lineHeight(for: font)
        XCTAssertGreaterThanOrEqual(pane.textView.frame.height, expectedHeight - 2)
        XCTAssertLessThanOrEqual(pane.textView.frame.height,
                                 max(expectedHeight, clip.bounds.height)
                                     + DiffTypography.lineHeight(for: font) + 3)
        XCTAssertEqual(clip.bounds.minY, 0, accuracy: 2,
                       "Collapsing thousands of context lines must not leave an empty viewport")
        let layout = pane.textView.nativeLayoutManager
        let first = try XCTUnwrap(layout.textLayoutFragment(for: layout.documentRange.location))
        XCTAssertLessThan(first.layoutFragmentFrame.minY, 2)
        XCTAssertEqual(pane.textView.string, compact.text)
    }

    func testReviewTypographyUpdatesDoNotEraseTreeSitterForegroundColors() throws {
        let source = "import AppKit\nstruct FileTreePanel: View { let model: Int }\n"
        let document = DiffComputation.compute(oldText: "", newText: source).unified
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        let keyword = (document.text as NSString).range(of: "struct")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
            pane.appearance = NSAppearance(named: appearance)
            let id = UUID()
            pane.presentReview(document, id: id, font: font, paragraphStyle: style, color: .black)
            let storage = try XCTUnwrap(pane.textView.textStorage)
            let paint = [SyntaxForegroundRun(range: keyword, color: .systemPink)]
            pane.setReviewSyntax(paint)
            let larger = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)
            let largerStyle = DiffTypography.paragraphStyle(for: larger)
            pane.presentReview(document, id: id, font: larger, paragraphStyle: largerStyle, color: .black)
            XCTAssertEqual(storage.attribute(.foregroundColor, at: keyword.location,
                                             effectiveRange: nil) as? NSColor, .systemPink,
                           "Font-only restyling must not clear already-published syntax ink")
            XCTAssertEqual(storage.attribute(.font, at: keyword.location, effectiveRange: nil) as? NSFont, larger)
            XCTAssertEqual((storage.attribute(.paragraphStyle, at: keyword.location,
                                               effectiveRange: nil) as? NSParagraphStyle)?.maximumLineHeight,
                           largerStyle.maximumLineHeight)
            pane.presentReview(document, id: id, font: font, paragraphStyle: style, color: .systemBlue)
            // Theme publication remaps only the currently requested syntax ink.
            pane.setReviewSyntax(paint)
            XCTAssertEqual(storage.attribute(.foregroundColor, at: keyword.location,
                                             effectiveRange: nil) as? NSColor, .systemPink)
            XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemBlue)
            XCTAssertTrue(SyntaxForegroundRun.installed(
                in: IndexSet(integersIn: try XCTUnwrap(Range(keyword))),
                on: pane.textView.nativeLayoutManager).isEmpty)
            pane.setReviewSyntax([])
            XCTAssertEqual(storage.attribute(.foregroundColor, at: keyword.location,
                                             effectiveRange: nil) as? NSColor, .systemBlue)
            XCTAssertEqual(pane.renderedDisplayID, id)
            XCTAssertTrue(pane.textView.textStorage === storage)
            XCTAssertEqual(pane.textView.string, document.text)
        }
    }

    func testReviewForegroundSeparatesOrdinaryAndExceptionalNativeParagraphs() throws {
        let limit = SourceContentStorage.paragraphLimit
        let source = "ordinary\n" + String(repeating: "a", count: limit / 2) + "\u{2028}"
            + String(repeating: "b", count: limit / 2) + "\nfollowing\n"
        let document = DiffComputation.compute(oldText: "", newText: source).unified
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let id = UUID()
        pane.presentReview(document, id: id, font: font,
                           paragraphStyle: DiffTypography.paragraphStyle(for: font), color: .black)
        let view = pane.textView
        let storage = try XCTUnwrap(view.textStorage)
        let text = storage.string as NSString
        let ordinary = text.range(of: "ordinary"), exceptional = text.range(of: "bbb")
        let runs = [ordinary, exceptional].map { SyntaxForegroundRun(range: $0, color: .systemPink) }
        let coverage = IndexSet(integersIn: try XCTUnwrap(Range(exceptional)))
        XCTAssertGreaterThan(text.paragraphRange(for: exceptional).length, limit,
                             "U+2028 divides visual lines, not the native paragraph")
        pane.setReviewSyntax(runs)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: ordinary.location, effectiveRange: nil) as? NSColor, .systemPink)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: exceptional.location, effectiveRange: nil) as? NSColor, .black)
        XCTAssertEqual(SyntaxForegroundRun.installed(in: coverage, on: view.nativeLayoutManager), [runs[1]])
        pane.setReviewSyntax([])
        XCTAssertEqual(storage.attribute(.foregroundColor, at: ordinary.location, effectiveRange: nil) as? NSColor, .black)
        XCTAssertTrue(SyntaxForegroundRun.installed(in: coverage, on: view.nativeLayoutManager).isEmpty)
        XCTAssertEqual(storage.string, document.text)
    }

    func testReviewForegroundOwnershipAtNativeParagraphBoundaries() throws {
        let limit = SourceContentStorage.paragraphLimit
        let view = DiffTextView()
        let source = try XCTUnwrap(view.textContentStorage as? SourceContentStorage)
        let storage = try XCTUnwrap(view.textStorage)
        for separator in ["\n", "\r\n", "\r", "\u{85}", "\u{2028}", "\u{2029}", "\u{c}", "\u{b}", ""] {
            for length in [limit - 1, limit, limit + 1] {
                let left = String(repeating: "a", count: length / 2)
                let right = String(repeating: "b", count: length - left.utf16.count - separator.utf16.count)
                let text = left + separator + right
                view.string = text
                let native = text as NSString
                let samples = [0, max(0, left.utf16.count - 1), native.length - 1]
                let coverage = IndexSet(samples)
                let expected = IndexSet(samples.filter {
                    native.paragraphRange(for: NSRange(location: $0, length: 1)).length > limit
                })
                XCTAssertEqual(view.syntaxTemporaryCoverage(in: coverage, source: source), expected,
                               "Length \(length), separator \(separator.unicodeScalars.map(\.value))")
                XCTAssertEqual(storage.string, text)
            }
        }
    }

    func testReadonlySyntaxRestyleKeepsTheExistingSourceSelectionAndScroll() throws {
        let projection = DiffComputation.compute(
            oldText: "let value = 0\n", newText: "let value = 42\n"
        )
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 720, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let source = projection.unified
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        pane.presentReview(source, id: UUID(), font: font,
                           paragraphStyle: DiffTypography.paragraphStyle(for: font), color: .textColor)
        let selection = (source.text as NSString).range(of: "value")
        XCTAssertNotEqual(selection.location, NSNotFound)
        pane.textView.setSelectedRange(selection)
        let scroll = pane.scrollView.contentView.bounds.origin
        let paint = [SyntaxForegroundRun(range: selection, color: .systemPink)]
        pane.setReviewSyntax(paint)
        let storage = try XCTUnwrap(pane.textView.textStorage)
        for offset in try XCTUnwrap(Range(selection)) {
            XCTAssertEqual(storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor,
                           .systemPink)
        }
        XCTAssertTrue(SyntaxForegroundRun.installed(
            in: IndexSet(integersIn: try XCTUnwrap(Range(selection))),
            on: pane.textView.nativeLayoutManager).isEmpty)
        XCTAssertEqual(pane.textView.selectedRange(), selection,
                       "Asynchronous syntax coloring cannot clear a user's read-only selection")
        XCTAssertEqual(pane.scrollView.contentView.bounds.origin, scroll)
        XCTAssertEqual(pane.textView.string, source.text)
    }

    func testMultilineNativeDiffPixelsAcrossSourcesLayoutsAppearancesAndWrapModes() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "multiline 中文.toml"
        let file = root.appendingPathComponent(path)
        func revision(_ label: String) -> Data {
            var lines: [String] = []
            for block in 0..<14 {
                lines += ["[[tasks]]", "id = \"\(block)\"", "note = \"\"\""]
                for row in 0..<12 {
                    let changed = [3, 7, 11].contains(block) && (3...7).contains(row)
                    let value = changed ? label : "context"
                    lines.append("STRING_ROW_\(block)_\(row) \(value) 中文 e\u{301} 👩🏽‍💻 continuation of a long TOML string \\")
                }
                lines += ["\"\"\"", ""]
            }
            return Data(lines.joined(separator: "\n").utf8)
        }
        let base = revision("BASE"), committed = revision("HEAD")
        let staged = revision("INDEX"), working = revision("WORKTREE")
        try base.write(to: file)
        try gitOK(["add", "--", path], root: root)
        try gitOK(["commit", "-qm", "baseline"], root: root)
        let parent = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try committed.write(to: file)
        try gitOK(["add", "--", path], root: root)
        try gitOK(["commit", "-qm", "review"], root: root)
        let head = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path).stdout
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try staged.write(to: file)
        try gitOK(["add", "--", path], root: root)
        try working.write(to: file)
        let settings = AppSettings.shared
        let oldWrap = settings.editorWrapMode, oldWidth = settings.longLineDisplayWidth
        let oldFont = settings.editorFontSize
        defer {
            settings.editorWrapMode = oldWrap
            settings.longLineDisplayWidth = oldWidth
            settings.editorFontSize = oldFont
        }
        let sources: [(String, DiffTab.Source)] = [
            ("commit", .commit(hash: head, parent: parent, status: "M")),
            ("staged", .staged), ("worktree", .worktree),
            ("revision-worktree", .revisionWorktree(hash: parent)), ("revision", .revision(hash: head)),
        ]
        // Test actual native glyphs, not merely the parser or the rendering
        // attributes. The input has an independent, known string on every
        // marker row, even when the opening quote is hidden by a Git fold.
        for (name, source) in sources {
            let preferences = try isolatedPreferences()
            preferences.diffStyle = .unified
            let diff = DiffTab(repoRoot: root.path, path: path, source: source, untracked: false,
                               origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                               preferences: preferences)
            let (window, surface) = try await mountedSyntaxDiff(diff, height: 320)
            defer { window.contentView = nil; window.close(); diff.retireContent() }
            func panes() -> [DiffCodePaneView] {
                surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
            }
            func verify(_ phase: String, dark: Bool) async throws {
                var report = "No marker glyphs"
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                repeat {
                    surface.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    var count = 0
                    var foldedMarkers = 0
                    var failures: [String] = []
                    for pane in panes() {
                        let view = pane.textView
                        let clip = pane.scrollView.contentView
                        let viewport = pane.convert(clip.bounds, from: clip)
                        let text = view.string as NSString
                        guard let bitmap = pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?.retagging(with: .sRGB)
                        else { failures.append("no bitmap"); continue }
                        pane.cacheDisplay(in: pane.bounds, to: bitmap)
                        let sx = CGFloat(bitmap.pixelsWide) / pane.bounds.width
                        let sy = CGFloat(bitmap.pixelsHigh) / pane.bounds.height
                        var localCount = 0
                        let rows = DiffRowGeometry.visibleRows(textView: view, decorations: pane.decorations)
                        for row in rows where !row.isContinuation {
                            let start = pane.mode == .review
                                ? (pane.decorations.lineStartOffsets.indices.contains(row.index)
                                   ? pane.decorations.lineStartOffsets[row.index] : nil)
                                : view.liveGitOffset(forLine: row.index)
                            guard let start, start + 11 <= text.length,
                                  text.substring(with: NSRange(location: start, length: 11)) == "STRING_ROW_"
                            else { continue }
                            let rect = pane.convert(row.frame, from: view)
                            guard rect.minY >= viewport.minY - 0.5, rect.maxY <= viewport.maxY + 0.5 else { continue }
                            // A live fold overlays its retained source paragraph with a
                            // non-syntax placeholder. Do not sample that overlay as source ink.
                            if pane.decorations.rows.indices.contains(row.index),
                               pane.decorations.rows[row.index].collapsed != nil {
                                foldedMarkers += 1
                                continue
                            }
                            let top = pane.isFlipped ? rect.minY : pane.bounds.maxY - rect.maxY
                            let x0 = max(0, Int((viewport.minX + 8) * sx))
                            let x1 = min(bitmap.pixelsWide, Int((min(viewport.minX + 110, viewport.maxX - 12)) * sx))
                            let y0 = max(0, Int((top + 1) * sy))
                            let y1 = min(bitmap.pixelsHigh, Int((top + rect.height - 1) * sy))
                            guard x1 > x0, y1 > y0 else { continue }
                            var ink = 0, colored = 0
                            for y in stride(from: y0, to: y1, by: 2) {
                                for x in stride(from: x0, to: x1, by: 2) {
                                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                                    if dark {
                                        let brightness = min(c.greenComponent, c.blueComponent)
                                        if brightness > 0.55 {
                                            ink += 1
                                            if brightness - c.redComponent > 0.15 { colored += 1 }
                                        }
                                    } else if max(c.redComponent, c.greenComponent, c.blueComponent) < 0.78 {
                                        ink += 1
                                        if c.redComponent - max(c.greenComponent, c.blueComponent) > 0.23 { colored += 1 }
                                    }
                                }
                            }
                            if ink < 12 || Double(colored) / Double(max(ink, 1)) < 0.65 {
                                let probe = IndexSet(integersIn: start..<(start + 11))
                                let installed = SyntaxForegroundRun.installed(in: probe, on: view.nativeLayoutManager)
                                let backing = view.textStorage?.attribute(.foregroundColor, at: start, effectiveRange: nil)
                                let valid = view.syntaxCoordinator?.valid ?? []
                                failures.append("\(pane.mode) row \(row.index): \(colored)/\(ink) start=\(start) visible=\(probe.isSubset(of: view.syntaxVisibleRanges())) valid=\(probe.isSubset(of: valid)) installed=\(installed) backing=\(String(describing: backing)) frame=\(rect)")
                            }
                            localCount += 1
                        }
                        if localCount == 0 {
                            let range = view.nativeLayoutManager.textViewportLayoutController.viewportRange.map { NSRange($0, in: view.nativeContentManager) }
                            let sampleRows = rows.suffix(12).map { row in
                                "\(row.index):\(row.frame):\(row.isContinuation)"
                            }.joined(separator: ";")
                            failures.append("\(pane.mode): no marker rows, frame=\(view.frame), visible=\(view.visibleRect), viewport=\(viewport), clip=\(clip.bounds), range=\(String(describing: range)), rows=\(sampleRows), total=\(pane.decorations.rows.count)")
                        }
                        count += localCount
                    }
                    report = "\(name)/\(phase): \(count) rows; \(foldedMarkers) folded placeholders; \(failures)"
                    if count > 0 && failures.isEmpty {
                        print("NATIVE_DIFF_INK \(report)")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(80))
                } while ContinuousClock.now < deadline
                XCTFail(report)
                throw WorkspaceError.timedOut
            }
            for dark in [true, false] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                for style in [DiffLayoutStyle.unified, .split] {
                    diff.setDiffStyle(style)
                    // Editable split projections are published by background diff work.
                    let expectedPanes = source.isPlainRevision || style == .unified ? 1 : 2
                    try await wait {
                        surface.render()
                        surface.layoutSubtreeIfNeeded()
                        return panes().count == expectedPanes
                            && (source != .worktree || (diff.editableBaseline != nil) == (style == .split))
                    }
                    for (wrap, width, size, windowWidth) in [
                        (EditorWrapMode.off, LongLineDisplayWidth.compact, 12.0, 820.0),
                        (.documents, .standard, 14.0, 960.0),
                        (.all, .expanded, 16.0, 640.0),
                        (.off, .showAll, 12.0, 760.0)
                    ] {
                        settings.editorWrapMode = wrap
                        settings.longLineDisplayWidth = width
                        settings.editorFontSize = size
                        window.setContentSize(NSSize(width: windowWidth, height: 320))
                        surface.render()
                        surface.layoutSubtreeIfNeeded()
                        let active = panes()
                        XCTAssertEqual(active.count, expectedPanes)
                        for pane in active { pane.setVerticalScrollOffset(0) }
                        let phase = "\(dark)/\(style)/\(wrap)/\(width)"
                        try await verify(phase + "/top", dark: dark)
                        for pane in active {
                            pane.setVerticalScrollOffset(max(0, pane.textView.frame.height - pane.scrollView.contentView.bounds.height))
                        }
                        try await verify(phase + "/bottom", dark: dark)
                    }
                }
            }
            XCTAssertFalse(diff.isDirty)
            XCTAssertEqual(try Data(contentsOf: file), working)
            XCTAssertEqual(Data(GitCommandExecution.run(["show", ":" + path], in: root.path).stdout.utf8), staged)
            XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path).stdout
                .trimmingCharacters(in: .whitespacesAndNewlines), head)
        }
    }

    func testHistoricalSourceRevisionSharesWorktreeSyntaxHighlightingWithoutBecomingEditable() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let content = "// syntax revision\nlet value = 42\n"
        try Data(content.utf8).write(to: root.appendingPathComponent("revision.swift"))
        XCTAssertEqual(GitCommandExecution.run(["add", "revision.swift"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: root.path).status, 0)
        let hashResult = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
        XCTAssertEqual(hashResult.status, 0)
        let hash = hashResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let diff = DiffTab(repoRoot: root.path, path: "revision.swift",
                           source: .revision(hash: hash), untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 380),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        window.orderFront(nil)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return diff.nativeSurface != nil && !diff.isLoading
        }
        let source = try XCTUnwrap(findNativeTextView(in: host, editable: false))
        XCTAssertEqual(source.string, content)
        XCTAssertNil(source.onCharacterEdit, "A historical source must not register worktree mutation callbacks")
        XCTAssertNil(source.onPendingEditingChanged)
        XCTAssertNil(source.delegate)
        XCTAssertNotNil(source.syntaxCoordinator,
                        "A historical source is read-only, not plain unhighlighted text")
        let expected = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: "comment", theme: SyntaxHighlighting.theme
        ))
        try await wait {
            source.layoutSubtreeIfNeeded()
            return source.textStorage?.attribute(.foregroundColor, at: 3, effectiveRange: nil) as? NSColor == expected
        }
        XCTAssertEqual(source.string, content)
        XCTAssertFalse(source.isEditable)
    }

    func testStagedAndUnstagedShareUnifiedDiffRowsAndExplicitFoldSemantics() throws {
        let old = (0..<320).map { "line \($0)\n" }.joined()
        let new = old.replacingOccurrences(of: "line 160\n", with: "changed 160\n")
        let core = DiffCore.compute(oldText: old, newText: new)
        let projection = DiffComputation.build(core: core, revealedLines: [])
        let reviewed = DiffDecorations.review(projection.unified)
        let state = projection.editState
        let offsets = core.newLines.map(\.utf16Range.location)
        let ghosts = DiffDecorations.GhostBlock.fixture(state.ghosts, original: old)
        let editable = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: 380),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = editable
        window.orderFront(nil)
        editable.setEditBufferText(new)
        let folds = DiffEditFold.sourceFolds(in: projection.unified,
                                              lineCount: core.newLines.count)
        editable.setEditingFolds(
            folds,
            baseDecorations: .edit(state: state,
                                   lineCount: offsets.count, ghostBlocks: ghosts),
            revision: 1
        )
        editable.layoutSubtreeIfNeeded()
        let editRows = editable.decorations.rows
        XCTAssertEqual(reviewed.rows.compactMap { $0.kind == .added ? $0.newLine : nil },
                       editRows.compactMap { $0.kind == .added ? $0.newLine : nil })
        XCTAssertEqual(reviewed.rows.compactMap { $0.kind == .removed ? $0.oldLine : nil },
                       ghosts.flatMap { block in
                           (0..<block.lineCount).map { block.firstOldLine + $0 }
                       })
        XCTAssertEqual(reviewed.rows.compactMap { $0.collapsed?.hiddenLines },
                       editRows.compactMap { $0.collapsed?.hiddenLines })
        for ghost in editable.decorations.positionedGhosts {
            let hidden = folds.reduce(0) { count, fold in
                let preceding = min(ghost.block.anchorLine, fold.range.upperBound)
                    - fold.range.lowerBound
                return count + max(0, preceding - 1)
            }
            XCTAssertEqual(ghost.visibleStartRow, ghost.startRow - hidden,
                           "Unstaged ghost rows must share the staged diff's folded geometry")
        }
        XCTAssertEqual(editable.textView.string, new,
                       "Shared diff presentation must never replace the writable source with review rows")
        XCTAssertTrue(editable.textView.isEditable)
    }

    private func gitOK(_ args: [String], root: URL) throws {
        let result = GitCommandExecution.run(args, in: root.path)
        guard result.status == 0 else {
            XCTFail(result.stderr)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func hasVisibleReviewSyntax(_ view: DiffTextView) -> Bool {
        guard let storage = view.textStorage else { return false }
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let base = EditorPalette.theme(dark: dark).text
        for offsets in view.syntaxVisibleRanges().rangeView {
            var colored = false
            storage.enumerateAttribute(.foregroundColor, in: NSRange(offsets)) { color, _, stop in
                if let color = color as? NSColor, color != base {
                    colored = true
                    stop.pointee = true
                }
            }
            if colored { return true }
        }
        return false
    }

    private func mountedSyntaxDiff(_ diff: DiffTab, height: CGFloat = 320) async throws -> (NSWindow, DiffNativeSurface) {
        try await wait({ diff.canPresentNativeContent }, pollingInterval: .milliseconds(2), timeout: 20)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 800, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let surface = diff.mountNativeSurface()
        window.contentView = surface
        window.orderFront(nil)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        return (window, surface)
    }

    func testRealJSONToYAMLRenameKeepsBothGrammarsInGitReview() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let json = "config.json", yaml = "config.yaml"
        let rows = (0..<60).map { "  \"entry\($0)\": \($0),\n" }
        let prefix = "{\n" + rows.prefix(30).joined(), suffix = rows.suffix(30).joined()
        // Both are legal JSON-flow spellings, also accepted by YAML. The
        // capture names differ even if a theme visually aliases them.
        let original = prefix + "  \"flag\": true,\n" + suffix.dropLast(2) + "\n}\n"
        let edited = original.replacingOccurrences(of: "\"flag\": true", with: "\"flag\": false")
        try Data(original.utf8).write(to: root.appendingPathComponent(json))
        try gitOK(["add", json], root: root)
        try gitOK(["commit", "-qm", "original JSON"], root: root)
        let parent = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try gitOK(["mv", json, yaml], root: root)
        let file = root.appendingPathComponent(yaml)
        try Data(edited.utf8).write(to: file)
        try gitOK(["add", yaml], root: root)
        let rename = GitCommandExecution.run(["diff", "--cached", "-M", "--name-status"], in: root.path)
        XCTAssertEqual(rename.status, 0)
        XCTAssertTrue(rename.stdout.hasPrefix("R"), rename.stdout)
        XCTAssertTrue(rename.stdout.contains("\tconfig.json\tconfig.yaml"), rename.stdout)
        let oldFlag = (original as NSString).range(of: "true")
        let newFlag = (edited as NSString).range(of: "false")

        func verify(_ mode: DiffTab.Source, path: String, oldPath: String?) async throws {
            let preferences = try isolatedPreferences()
            preferences.diffStyle = .split
            let diff = DiffTab(repoRoot: root.path, path: path, source: mode, untracked: false,
                               origPath: oldPath, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
            let (window, surface) = try await mountedSyntaxDiff(diff, height: 360)
            defer { window.contentView = nil; window.close(); diff.retireContent() }
            let old = try XCTUnwrap(diff.syntaxInput(.old))
            let new = try XCTUnwrap(diff.syntaxInput(.new))
            XCTAssertEqual(old.path, json)
            XCTAssertEqual(new.path, yaml)
            XCTAssertEqual(Data(old.text.utf8), Data(original.utf8))
            XCTAssertEqual(Data(new.text.utf8), Data(edited.utf8))
            func hasBothCaptures() -> Bool {
                let left = surface.visibleSyntax.published(for: old)?.captures ?? []
                let right = surface.visibleSyntax.published(for: new)?.captures ?? []
                return left.contains(.init(range: oldFlag, name: "constant.builtin"))
                    && right.contains(.init(range: newFlag, name: "boolean"))
            }
            for layout in [DiffLayoutStyle.split, .unified] {
                diff.setDiffStyle(layout)
                surface.render()
                try await wait({ surface.layoutSubtreeIfNeeded(); return hasBothCaptures() }, timeout: 8)
            }
            XCTAssertEqual(try Data(contentsOf: file), Data(edited.utf8))
            print("AUDIT_DIFF_RENAME type=\(mode) old=constant.builtin new=boolean git=\(rename.stdout.prefix(4))")
        }

        try await verify(.staged, path: yaml, oldPath: json)
        try await verify(.revisionWorktree(hash: parent), path: json, oldPath: nil)
        try gitOK(["commit", "-qm", "rename and change a value"], root: root)
        let latest = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try await verify(.commit(hash: latest, parent: parent, status: "R"), path: yaml, oldPath: json)
    }

    func testByteIdenticalGitReloadPreservesReviewAndPathOnlyRenameChangesSyntaxIdentity() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let originalPath = "settings.json"
        let newPath = "settings.yaml"
        let file = root.appendingPathComponent(originalPath)
        let values = (0..<24).map { "  \"value\($0)\": \($0)" }.joined(separator: ",\n")
        let original = "{\n" + values + ",\n  \"enabled\": true\n}\n"
        let edited = original.replacingOccurrences(of: "true", with: "false")
        try Data(original.utf8).write(to: file)
        try gitOK(["add", originalPath], root: root)
        try gitOK(["commit", "-qm", "initial file"], root: root)
        try Data(edited.utf8).write(to: file)
        let diff = DiffTab(repoRoot: root.path, path: originalPath, source: .revisionWorktree(hash: "HEAD"),
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: try isolatedPreferences())
        try await wait { !diff.isLoading && diff.display != nil }
        let display = try XCTUnwrap(diff.display)
        let originalInput = try XCTUnwrap(diff.syntaxInput(.old))
        let modifiedInput = try XCTUnwrap(diff.syntaxInput(.new))

        diff.reload()
        try await wait { !diff.isLoading }
        XCTAssertNil(diff.error)
        XCTAssertTrue(diff.display === display)
        XCTAssertEqual(diff.syntaxInput(.old)?.id, originalInput.id)
        XCTAssertEqual(diff.syntaxInput(.new)?.id, modifiedInput.id)

        try gitOK(["mv", originalPath, newPath], root: root)
        try gitOK(["add", newPath], root: root)
        diff.reload()
        try await wait { !diff.isLoading }
        XCTAssertNil(diff.error)
        XCTAssertTrue(diff.display === display, "A path-only refresh must not recompute line layout")
        XCTAssertEqual(diff.syntaxInput(.old)?.id, originalInput.id)
        let renamed = try XCTUnwrap(diff.syntaxInput(.new))
        XCTAssertEqual(renamed.path, newPath)
        XCTAssertNotEqual(renamed.id, modifiedInput.id)
        XCTAssertEqual(Data(renamed.text.utf8), Data(modifiedInput.text.utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(newPath)), Data(edited.utf8))
    }

    func testRealUTF16GitReadAndParsedTreeUseSeparateFiveMiBLimits() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let unicode = String(repeating: "// " + String(repeating: "中", count: 1_000) + "\n", count: 1_800)
        let ascii = String(repeating: "// " + String(repeating: "x", count: 1_000) + "\n", count: 2_700)
        for (path, text, rawCount, decodedCount) in [
            ("below-raw.swift", unicode, 3_614_402, 5_407_200),
            ("above-raw.swift", ascii, 5_421_602, 2_710_800),
        ] {
            var raw = Data([0xff, 0xfe])
            raw += try XCTUnwrap(text.data(using: .utf16LittleEndian))
            XCTAssertEqual(raw.count, rawCount)
            XCTAssertEqual(text.utf8.count, decodedCount)
            let file = root.appendingPathComponent(path)
            try raw.write(to: file)
            try gitOK(["add", path], root: root)
            let evidence = GitCommandExecution.run(["cat-file", "-s", ":\(path)"], in: root.path)
            XCTAssertEqual(Int(evidence.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), rawCount)
            let diff = DiffTab(repoRoot: root.path, path: path, source: .staged, untracked: false,
                               origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                               preferences: try isolatedPreferences())
            defer { diff.retireContent() }
            try await wait({ !diff.isLoading }, timeout: 20)
            if rawCount > 5 << 20 {
                XCTAssertNotNil(diff.error)
                XCTAssertFalse(diff.hasLoadedContent)
                XCTAssertNil(diff.display)
            } else {
                let (window, surface) = try await mountedSyntaxDiff(diff)
                defer { window.contentView = nil; window.close() }
                let input = try XCTUnwrap(diff.syntaxInput(.new))
                let view = try XCTUnwrap(findNativeTextView(in: surface, editable: false))
                XCTAssertEqual(input.text.utf8.count, decodedCount)
                try await wait({
                    surface.layoutSubtreeIfNeeded()
                    return surface.visibleSyntax.published(for: input)?.captures.contains(where: {
                        $0.name == "comment" && NSLocationInRange(7, $0.range)
                    }) == true
                    && self.hasVisibleReviewSyntax(view)
                }, timeout: 20)
                let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
                let owner = SyntaxReadOnlySource(text: input.text, language: language,
                                                 maxRetainedUTF8Bytes: 5 << 20)
                let captures = await owner.captures(in: IndexSet(integersIn: 0..<1_003))
                XCTAssertTrue(try XCTUnwrap(captures).contains(where: { $0.name == "comment" }))
                let retained = await owner.root
                XCTAssertNil(retained)
            }
            XCTAssertEqual(try Data(contentsOf: file), raw)
        }
    }

    func testActualReviewViewportClearsOffscreenSyntaxAndKeepsNativeDocument() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "long-review.swift"
        let file = root.appendingPathComponent(path)
        let old = (0..<400).map { "let old\($0) = \($0) // original\n" }.joined()
        let next = (0..<400).map { "let new\($0) = \($0) // modified\n" }.joined()
        try Data(old.utf8).write(to: file)
        try gitOK(["add", path], root: root)
        try gitOK(["commit", "-qm", "baseline"], root: root)
        try Data(next.utf8).write(to: file)
        try gitOK(["add", path], root: root)
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let diff = DiffTab(repoRoot: root.path, path: path, source: .staged, untracked: false,
                           origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: preferences)
        let (window, surface) = try await mountedSyntaxDiff(diff, height: 210)
        defer { window.contentView = nil; window.close(); diff.retireContent() }
        let input = try XCTUnwrap(diff.syntaxInput(.old))
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }.first {
            !$0.isHidden && $0.textView.string.contains("old200")
        })
        let first = (old as NSString).range(of: "old0")
        let deep = (old as NSString).range(of: "old200")
        let id = try XCTUnwrap(diff.display?.id)
        try await wait({
            surface.layoutSubtreeIfNeeded()
            return surface.visibleSyntax.published(for: input)?.ranges.contains(first.location) == true
        }, timeout: 8)
        XCTAssertFalse(try XCTUnwrap(surface.visibleSyntax.published(for: input)).ranges.contains(deep.location))
        XCTAssertLessThan(try XCTUnwrap(surface.visibleSyntax.published(for: input)).ranges.count, old.utf16.count / 4)
        let lineHeight = try XCTUnwrap(pane.textView.defaultParagraphStyle).maximumLineHeight
        XCTAssertGreaterThan(lineHeight, 0)
        // Move the real clip view like the user's scrollbar. scrollToRow is
        // an internal no-echo reposition and isn't a linked-pane gesture.
        let clip = pane.scrollView.contentView
        clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: 198 * lineHeight))
        pane.scrollView.reflectScrolledClipView(clip)
        pane.layoutSubtreeIfNeeded()
        let other = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }.first {
            !$0.isHidden && $0 !== pane
        })
        XCTAssertEqual(other.scrollOffset.y, pane.scrollOffset.y, accuracy: 1)
        let selected = (pane.textView.string as NSString).range(of: "old200")
        pane.textView.setSelectedRange(selected)
        surface.presentFind()
        let findTarget = try XCTUnwrap(diff.textFind.target)
        let viewportY = pane.scrollOffset.y
        try await wait({
            surface.layoutSubtreeIfNeeded()
            return surface.visibleSyntax.published(for: input)?.ranges.contains(deep.location) == true
        }, timeout: 8)
        XCTAssertFalse(try XCTUnwrap(surface.visibleSyntax.published(for: input)).ranges.contains(first.location))
        XCTAssertEqual(diff.display?.id, id)
        XCTAssertEqual(pane.textView.selectedRange(), selected)
        XCTAssertEqual(pane.scrollOffset.y, viewportY, accuracy: 1)
        XCTAssertTrue(diff.textFind.target === findTarget)
        let storage = try XCTUnwrap(pane.textView.textStorage)
        let base = EditorPalette.theme(dark: pane.textView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua).text
        XCTAssertEqual(storage.attribute(.foregroundColor, at: first.location, effectiveRange: nil) as? NSColor, base,
                       "Retired offscreen syntax must restore the original ink")
        let visible = try XCTUnwrap(surface.visibleSyntax.published(for: input))
        let expected = try XCTUnwrap(SyntaxForegroundRun.resolve(visible.captures,
            in: IndexSet(integer: deep.location)) {
                SyntaxHighlightCoordinator.themeColor(for: $0, theme: SyntaxHighlighting.theme)
            }.first?.color)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: selected.location, effectiveRange: nil) as? NSColor, expected)
        func scope(_ phase: String) {
            let value = surface.subviews.compactMap { $0 as? DiffCodePaneView }.map {
                ($0.scrollOffset.y, $0.textView.syntaxVisibleRanges().first ?? -1)
            }
            print("AUDIT_DIFF_REATTACH \(phase) panes=\(value)")
        }
        scope("before-detach")
        window.contentView = nil
        XCTAssertNil(surface.visibleSyntax.published(for: input))
        window.contentView = surface
        surface.render()
        surface.layoutSubtreeIfNeeded()
        scope("after-reattach")
        try await wait({
            surface.layoutSubtreeIfNeeded()
            return surface.visibleSyntax.published(for: input)?.ranges.contains(deep.location) == true
        }, timeout: 8)
        XCTAssertTrue(pane.superview === surface)
        XCTAssertEqual(diff.display?.id, id)
        XCTAssertEqual(pane.textView.selectedRange(), selected)
        XCTAssertEqual(try Data(contentsOf: file), Data(next.utf8))
    }

    #if DEBUG
    func testRetiringDuringActualDiffQueryPreventsLatePublicationAfterReopen() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "cancel-real.swift"
        let url = root.appendingPathComponent(path)
        let bytes = Data(String(repeating: "let value = 42 // queued\n", count: 2_400).utf8)
        try bytes.write(to: url)
        try gitOK(["add", path], root: root)
        let first = DiffTab(repoRoot: root.path, path: path, source: .staged, untracked: false,
                            origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                            preferences: try isolatedPreferences())
        let entered = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let oldInput: DiffSyntaxInput = try await SyntaxViewportQuery.$testingCheckpoint.withValue({ stage in
            guard case .query = stage else { return }
            let firstVisit = entered.withLock { state in
                if state { return false }
                state = true
                return true
            }
            if firstVisit { _ = release.wait(timeout: .now() + 10) }
        }) {
            XCTAssertNil(first.nativeSurface)
            let (window, surface) = try await mountedSyntaxDiff(first)
            defer { window.contentView = nil; window.close() }
            let input = try XCTUnwrap(first.syntaxInput(.new))
            try await wait({ entered.withLock { $0 } }, timeout: 6)
            first.retireContent()
            release.signal()
            XCTAssertTrue(first.isRetired)
            XCTAssertNil(surface.visibleSyntax.published(for: input))
            XCTAssertNil(surface.diff)
            return input
        }

        let second = DiffTab(repoRoot: root.path, path: path, source: .staged, untracked: false,
                             origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                             preferences: try isolatedPreferences())
        let (window, surface) = try await mountedSyntaxDiff(second)
        defer { window.contentView = nil; window.close(); second.retireContent() }
        let current = try XCTUnwrap(second.syntaxInput(.new))
        XCTAssertNotEqual(current.id, oldInput.id)
        try await wait({ surface.visibleSyntax.published(for: current)?.captures.isEmpty == false }, timeout: 8)
        XCTAssertNil(surface.visibleSyntax.published(for: oldInput))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }
    #endif

    func testLargeSourceVisibleSyntaxUsesProductionParser() async throws {
        let source = String(repeating: "let value = 42\n", count: 115_000)
        XCTAssertGreaterThan(source.utf8.count, 1_500_000)
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "large.swift"))
        let parser = SyntaxReadOnlySource(text: source, language: language)
        let started = CFAbsoluteTimeGetCurrent()
        let result = await parser.captures(in: IndexSet(integersIn: 0..<30))
        let visible = try XCTUnwrap(result)
        print("AUDIT_LARGE_DIFF_VISIBLE_SYNTAX bytes=\(source.utf8.count) milliseconds=\((CFAbsoluteTimeGetCurrent() - started) * 1_000)")
        XCTAssertTrue(visible.contains { NSLocationInRange(2, $0.range) && $0.name == "keyword" })
    }

    func testWarmReadOnlyRustReviewMatchesFreshSyntaxAfterSplitAndReturn() async throws {
        let repo = try repository()
        defer { try? FileManager.default.removeItem(at: repo) }
        let path = "large-sparse.rs"
        let file = repo.appendingPathComponent(path)
        let prefix = (0..<9_000).map { "fn work_\($0)() { consume!(42, \"甲😀\"); }\r\n" }.joined()
        let suffix = (9_000..<18_000).map { "fn work_\($0)() { consume!(43, \"乙🧬\"); }\r\n" }.joined()
        let old = prefix + suffix + "fn eof() {}"
        let new = prefix + "fn inserted() { consume!(99, \"e\u{301}\"); }\r\n" + suffix + "fn eof() {}"
        try Data(old.utf8).write(to: file)
        try gitOK(["add", path], root: repo)
        try gitOK(["commit", "-qm", "original"], root: repo)
        try Data(new.utf8).write(to: file)
        try gitOK(["add", path], root: repo)
        let preferences = try isolatedPreferences()
        preferences.diffStyle = .unified
        let diff = DiffTab(repoRoot: repo.path, path: path, source: .staged, untracked: false,
                           origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: preferences)
        let (window, surface) = try await mountedSyntaxDiff(diff)
        defer { window.contentView = nil; window.close(); diff.retireContent() }
        let left = try XCTUnwrap(diff.syntaxInput(.old)), right = try XCTUnwrap(diff.syntaxInput(.new))
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
        try await wait({ surface.visibleSyntax.published(for: right)?.captures.isEmpty == false }, timeout: 8)
        XCTAssertNil(surface.visibleSyntax.published(for: left), "Unified inserted-only rows don't need the old source")
        XCTAssertNotNil(diff.display?.core.smallSourceReplacement(original: left.text, modified: right.text))

        for _ in 0..<2 {
            diff.setDiffStyle(.split)
            surface.render()
            surface.layoutSubtreeIfNeeded()
            try await wait({ surface.visibleSyntax.published(for: left)?.captures.isEmpty == false
                && surface.visibleSyntax.published(for: right)?.captures.isEmpty == false }, timeout: 8)
            for input in [left, right] {
                let published = try XCTUnwrap(surface.visibleSyntax.published(for: input))
                let reference = await SyntaxReadOnlySource(text: input.text, language: language)
                    .captures(in: published.ranges)
                XCTAssertEqual(DiffSyntaxOracle.sorted(published.captures),
                               DiffSyntaxOracle.sorted(try XCTUnwrap(reference)))
            }
            diff.setDiffStyle(.unified)
            surface.render()
            surface.layoutSubtreeIfNeeded()
            try await wait({ surface.visibleSyntax.published(for: left) == nil }, timeout: 5)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data(new.utf8))
    }

    func testEditableDiffSkipsModifiedOfflineSyntaxWhileReadonlyParsesBothSides() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "editable.swift"
        let file = root.appendingPathComponent(path)
        let original = (0..<320).map { "let count\($0) = \($0)\n" }.joined()
        let modified = original.replacingOccurrences(of: "let count160 = 160\n", with: "let count160 = -1\n")
        try Data(original.utf8).write(to: file)
        try gitOK(["add", path], root: root)
        try gitOK(["commit", "-qm", "baseline"], root: root)
        try Data(modified.utf8).write(to: file)
        for mode in [DiffTab.Source.worktree, .staged] {
            if mode == .staged { try gitOK(["add", path], root: root) }
            let preferences = try isolatedPreferences()
            preferences.diffStyle = .split
            let diff = DiffTab(repoRoot: root.path, path: path, source: mode, untracked: false,
                               origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                               preferences: preferences)
            let (window, surface) = try await mountedSyntaxDiff(diff)
            defer { window.contentView = nil; window.close(); diff.retireContent() }
            let old = try XCTUnwrap(diff.syntaxInput(.old))
            let new = try XCTUnwrap(diff.syntaxInput(.new))
            try await wait {
                surface.render()
                surface.layoutSubtreeIfNeeded()
                return surface.visibleSyntax.published(for: old)?.captures.isEmpty == false
            }
            if mode == .worktree {
                let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
                XCTAssertNotNil(editor.syntaxCoordinator)
                XCTAssertNil(surface.visibleSyntax.published(for: new),
                             "Editable current source has one parser, owned by its native editor")
            } else {
                try await wait { surface.visibleSyntax.published(for: new)?.captures.isEmpty == false }
                XCTAssertNil(findNativeTextView(in: surface, editable: true))
            }
            XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))
        }
    }

    func testVisibleSyntaxUpToFiveMiBReusesOneTreeAcrossThirtyFoldQueries() async throws {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "large.swift"))
        let max = 5 << 20
        let line = "let value = 123 // comment\n"
        let stride = line.utf8.count
        for size in [1_999_998, 2_000_010, max - 1, max, max + 1] {
            let lineCount = size / stride
            let text = String(repeating: line, count: lineCount) + String(repeating: " ", count: size % stride)
            XCTAssertEqual(text.utf8.count, size)
            let source = SyntaxReadOnlySource(text: text, language: language, maxRetainedUTF8Bytes: max)
            let first = IndexSet(integersIn: 0..<(stride - 1))
            let started = CFAbsoluteTimeGetCurrent()
            let cold = await source.captures(in: first)
            let coldMS = (CFAbsoluteTimeGetCurrent() - started) * 1_000
            XCTAssertFalse(try XCTUnwrap(cold).isEmpty)
            let tree = await source.root
            if size > max {
                XCTAssertNil(tree)
                let again = await source.captures(in: first)
                XCTAssertFalse(try XCTUnwrap(again).isEmpty)
                let retained = await source.root
                XCTAssertNil(retained, "Decoded-text retention is not a syntax admission limit")
                continue
            }
            XCTAssertNotNil(tree)
            for count in [1, 10, 100] {
                var ranges = IndexSet()
                for n in 0..<count {
                    let offset = n * (lineCount / 100) * stride
                    ranges.insert(integersIn: offset..<(offset + stride - 1))
                }
                let start = CFAbsoluteTimeGetCurrent()
                for _ in 0..<30 {
                    let result = await source.captures(in: ranges)
                    XCTAssertFalse(try XCTUnwrap(result).isEmpty)
                    let reused = await source.root
                    XCTAssertTrue(reused === tree)
                }
                let warmMS = (CFAbsoluteTimeGetCurrent() - start) * 1_000 / 30
                print("AUDIT_DIFF_SYNTAX_FIVE_MIB bytes=\(size) ranges=\(count) coldMs=\(coldMS) warmMeanMs=\(warmMS) retainedSameTree=1")
            }
        }
    }

    func testThirtyColdParsesAndTenSyntaxOwnersReleaseTheirTrees() async throws {
        final class WeakSource {
            weak var value: SyntaxReadOnlySource?
            init(_ value: SyntaxReadOnlySource) { self.value = value }
        }
        final class WeakTree {
            weak var value: Tree?
            init(_ value: Tree) { self.value = value }
        }
        func residentKiB() throws -> Int {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-o", "rss=", "-p", String(getpid())]
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let result = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return Int(String(decoding: result, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        func allocatedKiB() -> Int {
            var stats = malloc_statistics_t()
            malloc_zone_statistics(malloc_default_zone(), &stats)
            return Int(stats.size_in_use) / 1_024
        }
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let source = String(repeating: "let value = 123 // comment\n", count: 77_000)
        XCTAssertGreaterThan(source.utf8.count, 2_000_000)
        let firstLine = IndexSet(integersIn: 0..<25)
        var owners: [SyntaxReadOnlySource] = []
        var weakOwners: [WeakSource] = []
        var weakTrees: [WeakTree] = []
        var coldTimes: [Double] = []
        for _ in 0..<20 {
            let syntax = SyntaxReadOnlySource(text: source, language: language, maxRetainedUTF8Bytes: 5 << 20)
            let started = CFAbsoluteTimeGetCurrent()
            let matches = await syntax.captures(in: firstLine)
            coldTimes.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
            XCTAssertFalse(try XCTUnwrap(matches).isEmpty)
            let tree = await syntax.root
            XCTAssertNotNil(tree)
        }
        // Measure retained tab owners only after cold parser allocations settle;
        // otherwise global parser warm-up is misattributed to those owners.
        let baseline = try residentKiB()
        let baselineAllocated = allocatedKiB()
        for _ in 0..<10 {
            let syntax = SyntaxReadOnlySource(text: source, language: language, maxRetainedUTF8Bytes: 5 << 20)
            let started = CFAbsoluteTimeGetCurrent()
            let matches = await syntax.captures(in: firstLine)
            coldTimes.append((CFAbsoluteTimeGetCurrent() - started) * 1_000)
            XCTAssertFalse(try XCTUnwrap(matches).isEmpty)
            let tree = await syntax.root
            XCTAssertNotNil(tree)
            owners.append(syntax)
            weakOwners.append(WeakSource(syntax))
            weakTrees.append(WeakTree(try XCTUnwrap(tree)))
        }
        XCTAssertEqual(owners.count, 10)
        XCTAssertTrue(weakOwners.allSatisfy { $0.value != nil })
        XCTAssertTrue(weakTrees.allSatisfy { $0.value != nil })
        let retained = try residentKiB()
        let retainedAllocated = allocatedKiB()
        owners.removeAll()
        XCTAssertTrue(weakOwners.allSatisfy { $0.value == nil },
                      "Closing tabs must retire their syntax owners")
        XCTAssertTrue(weakTrees.allSatisfy { $0.value == nil },
                      "Closing tabs must deinit the actual Tree-sitter trees")
        let released = try residentKiB()
        let releasedAllocated = allocatedKiB()
        XCTAssertGreaterThan(retainedAllocated - baselineAllocated, 128 * 1_024,
                             "Ten actual syntax owners must retain observable live heap")
        // Process-wide malloc includes other XCTest activity; weak native tree
        // lifetime tests the exact resource owner instead of unrelated heap drift.
        coldTimes.sort()
        print("AUDIT_DIFF_SYNTAX_10_OWNERS bytes=\(source.utf8.count) coldSamples=30 coldMedianMs=\(coldTimes[15]) coldP95Ms=\(coldTimes[28]) rssBaselineKiB=\(baseline) rssTenOwnersKiB=\(retained) rssAfterReleaseKiB=\(released) mallocBaselineKiB=\(baselineAllocated) mallocTenOwnersKiB=\(retainedAllocated) mallocAfterReleaseKiB=\(releasedAllocated) releasedOwners=10 releasedTrees=10")
    }

    func testDisjointVisibleSyntaxQueryCostAndReuse() async throws {
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let text = (0..<24_000).map { "let value\($0) = \($0) // comment\n" }.joined()
        let lines = DiffLineSplitter.lines(of: text).lines
        XCTAssertEqual(lines.count, 24_000)
        let disjoint = (0..<1_000).compactMap { Range(lines[$0 * 24].utf16Range) }
        let source = SyntaxReadOnlySource(text: text, language: language, maxRetainedUTF8Bytes: 5 << 20)
        let first = await source.captures(in: IndexSet(integersIn: disjoint[0]))
        let tree = await source.root
        XCTAssertNotNil(tree)
        for count in [1, 10, 100, 1_000] {
            var coverage = IndexSet()
            for span in disjoint.prefix(count) { coverage.insert(integersIn: span) }
            let start = CFAbsoluteTimeGetCurrent()
            let result = await source.captures(in: coverage)
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1_000
            let captures = try XCTUnwrap(result)
            let retained = await source.root
            XCTAssertTrue(retained === tree)
            XCTAssertEqual(captures.filter { $0.range.location < disjoint[0].upperBound }, first)
            XCTAssertGreaterThanOrEqual(captures.count, count)
            print("AUDIT_DIFF_VISIBLE_QUERY ranges=\(count) warmMs=\(elapsed) captures=\(captures.count)")
        }
    }

    func testDiffSyntaxReusesParseTreeAcrossFoldExpansionAndInvalidatesOnByteChanges() async throws {
        let text = (0..<24_000).map { "let value\($0) = \($0) // text\n" }.joined()
        let after = text.replacingOccurrences(of: "let value12000 = 12000", with: "let value12000 = -1")
        let core = DiffCore.compute(oldText: text, newText: after)
        let initial = DiffComputation.build(core: core, revealedLines: [])
        let fold = try XCTUnwrap(initial.unified.rows.compactMap(\.collapsed).first)
        let expanded = DiffComputation.build(core: core, revealedLines: fold.revealNext(excluding: []))
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: "fixture.swift"))
        let first = DiffSyntaxInput.accept(path: "fixture.swift", text: text, previous: nil).input
        let reader = SyntaxReadOnlySource(text: first.text, language: language, maxRetainedUTF8Bytes: 5 << 20)
        var trees: [Tree] = []
        for document in [initial.splitLeft, expanded.splitLeft] {
            let viewport = IndexSet(integersIn: 0..<min(600, document.text.utf16.count))
            let slices = DiffSyntaxSlice.review(document, visible: viewport)
            var ranges = IndexSet()
            for slice in slices { ranges.insert(integersIn: try XCTUnwrap(Range(slice.source))) }
            let spans = await reader.captures(in: ranges)
            XCTAssertFalse(try XCTUnwrap(spans).isEmpty)
            let tree = await reader.root
            trees.append(try XCTUnwrap(tree))
        }
        XCTAssertTrue(trees[0] === trees[1])
        let duplicate = String(decoding: Data(text.utf8), as: UTF8.self)
        let identical = DiffSyntaxInput.accept(path: "fixture.swift", text: duplicate, previous: first)
        XCTAssertEqual(identical.input.id, first.id)
        XCTAssertFalse(identical.textChanged)
        let edited = DiffSyntaxInput.accept(path: "fixture.swift", text: after, previous: first)
        XCTAssertNotEqual(edited.input.id, first.id)
        XCTAssertTrue(edited.textChanged)
        let renamed = DiffSyntaxInput.accept(path: "fixture.yml", text: text, previous: first)
        XCTAssertNotEqual(renamed.input.id, first.id)
        XCTAssertFalse(renamed.textChanged)
        let composed = DiffSyntaxInput.accept(path: "canon.swift", text: "// caf\u{e9}", previous: nil).input
        let decomposed = DiffSyntaxInput.accept(path: "canon.swift", text: "// cafe\u{301}", previous: composed)
        XCTAssertNotEqual(decomposed.input.id, composed.id)
        XCTAssertTrue(decomposed.textChanged)
        let composedPath = DiffSyntaxInput.accept(path: "caf\u{e9}.swift", text: text, previous: nil).input
        let decomposedPath = DiffSyntaxInput.accept(path: "cafe\u{301}.swift", text: text, previous: composedPath)
        XCTAssertNotEqual(decomposedPath.input.id, composedPath.id,
                          "Git paths are exact bytes, not Swift canonical equality")
        XCTAssertFalse(decomposedPath.textChanged)
        let initiallyEmpty = DiffSyntaxInput.accept(path: "empty.swift", text: "", previous: nil)
        XCTAssertFalse(initiallyEmpty.textChanged, "Unloaded comparison sides use an empty display baseline")
    }

    func testVisibleSyntaxRangesMatchFullCapturesAfterFoldingAndExpansion() async throws {
        let cases = [
            ("sample.swift", "let quoted = \"中文 👋\" // comment\n", "let quoted = \"changed\"\n"),
            ("script.py", "# 备注\nvalue = 42\n", "# 修改\nvalue = 43\n"),
            ("script.ts", "const value: number = 42;\r\n", "const value: number = 43;\r\n"),
            ("style.css", "main { color: red; }\n", "main { color: blue; }\n"),
            ("page.html", "<main class=\"old\">Hello</main>\n", "<main class=\"new\">Hello</main>\n"),
        ]
        for (path, line, updated) in cases {
            let original = String(repeating: line, count: 120)
            let edited = String(repeating: line, count: 60) + updated + String(repeating: line, count: 59)
            let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
            let queryResult = await HighlightQueryCache.shared.query(for: language)
            let query = try XCTUnwrap(queryResult)
            let core = DiffCore.compute(oldText: original, newText: edited)
            let plain = DiffComputation.build(core: core, revealedLines: [])
            let fold = try XCTUnwrap(plain.unified.rows.compactMap(\.collapsed).first)
            let expanded = DiffComputation.build(core: core, revealedLines: fold.revealNext(excluding: []))
            for projection in [plain.unified, expanded.unified, expanded.splitLeft, expanded.splitRight] {
                let length = projection.text.utf16.count
                var viewport = IndexSet(integersIn: 0..<min(91, length))
                viewport.insert(integersIn: max(0, length - 112)..<length)
                let slices = DiffSyntaxSlice.review(projection, visible: viewport)
                for (side, source) in [(DiffSyntaxSide.old, original), (.new, edited)] {
                    let rows = slices.filter { $0.side == side }
                    guard !rows.isEmpty else { continue }
                    var coverage = IndexSet()
                    for slice in rows {
                        let a = (source as NSString).substring(with: slice.source)
                        let b = (projection.text as NSString).substring(with: slice.target)
                        XCTAssertEqual(Array(a.utf16), Array(b.utf16), path)
                        coverage.insert(integersIn: try XCTUnwrap(Range(slice.source)))
                    }
                    let fresh = DiffSyntaxOracle.captures(text: source, language: language, query: query,
                                                          coverage: coverage)
                    let result = await SyntaxReadOnlySource(text: source, language: language).captures(in: coverage)
                    XCTAssertEqual(DiffSyntaxOracle.sorted(try XCTUnwrap(result)), DiffSyntaxOracle.sorted(fresh), path)
                }
            }
        }
    }


    func testVisibleEditableDeletionDrawsOldSyntaxWithoutColoringAnExtraWorktreeTree() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "ghost.swift"
        let file = root.appendingPathComponent(path)
        let marker = "only in the deleted string"
        let current = "let surviving = 1\nlet remaining = 2\n"
        let original = "let gone = \"\(marker)\"\n" + current
        try Data(original.utf8).write(to: file)
        try gitOK(["add", path], root: root)
        try gitOK(["commit", "-qm", "baseline"], root: root)
        try Data(current.utf8).write(to: file)
        let diff = DiffTab(repoRoot: root.path, path: path, source: .worktree, untracked: false,
                           origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        let (window, surface) = try await mountedSyntaxDiff(diff)
        defer { window.contentView = nil; window.close(); diff.retireContent() }
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && $0.mode == .edit })
        let old = try XCTUnwrap(diff.syntaxInput(.editOld)), new = try XCTUnwrap(diff.syntaxInput(.new))
        let token = (old.text as NSString).range(of: marker)
        let selection = (current as NSString).range(of: "remaining")
        pane.textView.setSelectedRange(selection)
        let layout = pane.textView.nativeLayoutManager
        let firstLineLength = (original as NSString).range(of: "\n").location
        let expected = IndexSet(integersIn: 0..<firstLineLength)
        let language = try XCTUnwrap(SyntaxHighlighting.language(for: path))
        let cached = await HighlightQueryCache.shared.query(for: language)
        let query = try XCTUnwrap(cached)
        let oracle = DiffSyntaxOracle.captures(text: original, language: language, query: query, coverage: expected)
        XCTAssertTrue(oracle.contains {
            $0.name.hasPrefix("string") && NSIntersectionRange($0.range, token).length == token.length
        }, "The raw old Swift source must have a real string capture")
        do {
            try await wait({
                surface.layoutSubtreeIfNeeded()
                return surface.visibleSyntax.published(for: old)?.captures.isEmpty == false
            }, timeout: 3)
        } catch {
            print("AUDIT_DIFF_GHOST_DIAG style=\(diff.preferences.diffStyle) canonical=\(diff.showsCanonicalComparison) layoutDelegate=\(layout.delegate != nil) ghostCount=\(pane.decorations.positionedGhosts.count) viewport=\(pane.scrollView.contentView.bounds) range=\(pane.visibleGhostSyntax()) original=\(old.path)")
            throw error
        }
        let publication = try XCTUnwrap(surface.visibleSyntax.published(for: old))
        XCTAssertEqual(publication.ranges, IndexSet(integersIn: 0..<firstLineLength))
        XCTAssertNil(surface.visibleSyntax.published(for: new))
        XCTAssertNotNil(pane.textView.syntaxCoordinator)
        let capture = try XCTUnwrap(publication.captures.last {
            $0.name.hasPrefix("string") && NSIntersectionRange($0.range, token).length == token.length
        })
        let color = try XCTUnwrap(SyntaxHighlightCoordinator.themeColor(
            for: capture.name, theme: SyntaxHighlighting.theme)?.usingColorSpace(.sRGB))
        func matches(_ pixel: NSColor) -> Bool {
            let red = abs(pixel.redComponent - color.redComponent)
            let green = abs(pixel.greenComponent - color.greenComponent)
            let blue = abs(pixel.blueComponent - color.blueComponent)
            return max(red, green, blue) < 0.035
        }
        var glyphs = 0
        try await wait({
            window.displayIfNeeded()
            guard let bitmap = pane.bitmapImageRepForCachingDisplay(in: pane.bounds)?.retagging(with: .sRGB)
            else { return false }
            pane.cacheDisplay(in: pane.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / pane.bounds.width
            let start = Int((pane.scrollView.frame.minX + 16) * scale)
            let end = Int((pane.scrollView.frame.minX + 295) * scale)
            glyphs = 0
            for x in start..<end {
                glyphs += self.sRGBColumn(bitmap, x: x).filter(matches).count
            }
            return glyphs > 12
        }, timeout: 3)
        XCTAssertTrue(pane.textView.nativeLayoutManager === layout)
        XCTAssertEqual(pane.textView.selectedRange(), selection)
        XCTAssertEqual(pane.textView.string, current)
        XCTAssertEqual(try Data(contentsOf: file), Data(current.utf8))
        print("AUDIT_DIFF_GHOST oldStringViewportGlyphs=\(glyphs) exactWorktreeBytes=1")
    }

    func testBackgroundSyntaxCapturesReachNativeDiffColors() async throws {
        for (path, source) in [
            ("sample.swift", "let answer = 42\n"),
            ("View.tsx", "const View = () => <main title=\"hi\">Hello</main>;\n"),
            ("script.py", "def answer():\n    return 42\n"),
            ("script.ts", "const answer: number = 42;\n"),
            ("README.md", "# Heading\n\n**bold** text\n"),
            ("style.css", "main { color: red; margin: 1px; }\n"),
            ("data.json", "{\"enabled\": true, \"count\": 42}\n"),
            ("page.html", "<main class=\"hero\">Hello</main>\n"),
            ("query.sql", "SELECT id FROM records WHERE id = 42;\n"),
            ("main.go", "package main\nfunc main() {}\n"),
            ("main.rs", "fn main() { let answer = 42; }\n"),
            ("config.yaml", "enabled: true\nport: 42\n"),
        ] {
            let root = try repository()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent(path)
            try Data(source.utf8).write(to: file)
            try gitOK(["add", path], root: root)
            let diff = DiffTab(repoRoot: root.path, path: path, source: .staged, untracked: false,
                               origPath: nil, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                               preferences: try isolatedPreferences())
            let (window, surface) = try await mountedSyntaxDiff(diff)
            defer { window.contentView = nil; window.close(); diff.retireContent() }
            let input = try XCTUnwrap(diff.syntaxInput(.new))
            let view = try XCTUnwrap(findNativeTextView(in: surface, editable: false))
            try await wait {
                surface.layoutSubtreeIfNeeded()
                return surface.visibleSyntax.published(for: input)?.captures.isEmpty == false
                    && self.hasVisibleReviewSyntax(view)
            }
            XCTAssertEqual(view.string, diff.display?.computation.unified.text, path)
            XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8), path)
        }
    }

    func testLFSWorktreeNativeEditSaveAndExternalWriterConflictKeepRawBytes() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "sheets/层理.csv"
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let baseline = "strain,stress\n0,1\n1,5\n"
        let modified = "strain,stress\n0,1\n1,6\n"
        let saved = "strain,stress\n0,1\n1,8\n"
        let competing = "strain,stress\n0,1\n1,7\n"
        try Data(baseline.utf8).write(to: file)
        for args in [["add", "-A"], ["commit", "-qm", "original LFS CSV"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let commit = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path).stdout
        let stage = GitCommandExecution.run(["ls-files", "--stage", "--", path], in: root.path).stdout
        func media() -> Set<String> {
            let objects = root.appendingPathComponent(".git/lfs/objects")
            let files = FileManager.default.enumerator(at: objects,
                                                        includingPropertiesForKeys: [.isRegularFileKey])
            return Set((files?.allObjects as? [URL] ?? []).map(\.lastPathComponent)
                .filter { $0.utf8.count == 64 })
        }
        let originalMedia = media()
        try Data(modified.utf8).write(to: file)
        let diff = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                           untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        diff.autoSaveSuspendedForClose = true
        try await wait { !diff.isLoading && diff.display != nil }
        XCTAssertNil(diff.error)
        XCTAssertTrue(diff.isEditableNow)
        XCTAssertEqual(diff.oldContent, baseline)
        XCTAssertEqual(diff.newContent, modified)
        try replaceNativeDiffText(diff, with: saved)
        XCTAssertTrue(diff.isDirty)
        await diff.save()
        XCTAssertNil(diff.saveError)
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(try Data(contentsOf: file), Data(saved.utf8))
        XCTAssertEqual(media(), originalMedia,
                       "Native Diff saving worktree bytes must not clean to a new LFS media object")
        XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path).stdout, commit)
        XCTAssertEqual(GitCommandExecution.run(["ls-files", "--stage", "--", path], in: root.path).stdout, stage)

        let stale = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                            untracked: false, origPath: nil,
                            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                            preferences: try isolatedPreferences())
        stale.autoSaveSuspendedForClose = true
        try await wait { !stale.isLoading && stale.display != nil }
        try replaceNativeDiffText(stale, with: modified)
        XCTAssertEqual(saved.utf8.count, competing.utf8.count)
        try Data(competing.utf8).write(to: file)
        await stale.save()
        XCTAssertNotNil(stale.saveError,
                        "An external writer must never be overwritten by a stale LFS editor")
        XCTAssertTrue(stale.isDirty)
        XCTAssertEqual(try Data(contentsOf: file), Data(competing.utf8))
        XCTAssertEqual(media(), originalMedia)
        XCTAssertEqual(GitCommandExecution.run(["ls-files", "--stage", "--", path], in: root.path).stdout, stage)
    }

    func testLFSWorktreeGBKNativeSaveRetainsEncodingAndRealBytes() async throws {
        let root = try lfsRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "曲线数据.csv"
        let file = root.appendingPathComponent(path)
        let previous = "# coding: gbk\n角度,强度\n0,10\n"
        let current = "# coding: gbk\n角度,强度\n0,20\n"
        let edited = "# coding: gbk\n角度,强度\n0,30\n"
        let previousBytes = try XCTUnwrap(TextFileEncoding.gbk.encoded(previous))
        let currentBytes = try XCTUnwrap(TextFileEncoding.gbk.encoded(current))
        let editedBytes = try XCTUnwrap(TextFileEncoding.gbk.encoded(edited))
        try previousBytes.write(to: file)
        for args in [["add", "-A"], ["commit", "-qm", "GBK LFS media"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let index = GitCommandExecution.run(["ls-files", "--stage", "--", path], in: root.path).stdout
        try currentBytes.write(to: file)
        let tab = DiffTab(repoRoot: root.path, path: path, source: .worktree,
                          untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        tab.autoSaveSuspendedForClose = true
        try await wait { !tab.isLoading && tab.display != nil }
        XCTAssertNil(tab.error)
        XCTAssertEqual(tab.oldContent, previous)
        XCTAssertEqual(tab.newContent, current)
        XCTAssertEqual(tab.fileEncoding, .gbk)
        try replaceNativeDiffText(tab, with: edited)
        await tab.save()
        XCTAssertNil(tab.saveError)
        XCTAssertFalse(tab.isDirty)
        XCTAssertEqual(try Data(contentsOf: file), editedBytes)
        XCTAssertEqual(GitCommandExecution.run(["ls-files", "--stage", "--", path], in: root.path).stdout, index)
    }

    func testGitWorktreeDiffUsesGitEOLRulesWithoutChangingEditorBytes() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let ordinary = root.appendingPathComponent("normal space 'quoted'.md")
        let literal = root.appendingPathComponent("literal.txt")
        let explicitEOL = root.appendingPathComponent("explicit-eol.txt")
        let old = "alpha\n中文👋\nlast\n"
        let worktree = "alpha\r\n中文👋\r\nlast\r\n"
        let changed = "alpha\r\n中文👋 edited\r\nlast\r\n"
        try Data(old.utf8).write(to: ordinary)
        try Data(old.utf8).write(to: literal)
        try Data(old.utf8).write(to: explicitEOL)
        try Data("literal.txt -text\nexplicit-eol.txt text eol=crlf\n".utf8)
            .write(to: root.appendingPathComponent(".gitattributes"))
        for args in [["config", "core.autocrlf", "true"], ["add", "."],
                     ["commit", "-qm", "baseline"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data(worktree.utf8).write(to: ordinary)
        try Data(worktree.utf8).write(to: literal)
        try Data(worktree.utf8).write(to: explicitEOL)
        XCTAssertEqual(GitCommandExecution.run(["diff", "--numstat", "HEAD", "--",
                                                 ordinary.lastPathComponent],
                                                in: root.path).stdout, "")

        let preferences = try isolatedPreferences()
        let normal = DiffTab(repoRoot: root.path, path: ordinary.lastPathComponent,
                             source: .worktree, untracked: false, origPath: nil,
                             backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                             preferences: preferences)
        let raw = DiffTab(repoRoot: root.path, path: literal.lastPathComponent,
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: preferences)
        let eol = DiffTab(repoRoot: root.path, path: explicitEOL.lastPathComponent,
                          source: .worktree, untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: preferences)
        try await wait { !normal.isLoading && !raw.isLoading && !eol.isLoading }
        XCTAssertNil(normal.error)
        XCTAssertNil(raw.error)
        XCTAssertNil(eol.error)
        XCTAssertFalse(eol.hasChanges, "Per-path eol=crlf must not invent additions")
        XCTAssertEqual(normal.oldContent, old)
        XCTAssertEqual(normal.newContent, worktree)
        XCTAssertFalse(normal.hasChanges, "Git regards a CRLF checkout as unchanged")
        XCTAssertNil(normal.display)
        XCTAssertTrue(raw.hasChanges, "-text must preserve real CRLF changes")

        let mixed = "alpha\r\n中文👋\nlast\r\n"
        try Data(mixed.utf8).write(to: ordinary)
        XCTAssertEqual(GitCommandExecution.run(
            ["diff", "--numstat", "--", ordinary.lastPathComponent], in: root.path
        ).stdout, "")
        normal.reload()
        try await wait { !normal.isLoading && normal.newContent == mixed }
        XCTAssertFalse(normal.hasChanges, "Mixed LF/CRLF is still Git-equivalent")
        XCTAssertNil(normal.display)

        try Data(changed.utf8).write(to: ordinary)
        normal.reload()
        try await wait { !normal.isLoading && normal.newContent == changed }
        try await wait { normal.display != nil }
        let display = try XCTUnwrap(normal.display)
        let removed = display.computation.unified.rows.filter { $0.kind == .removed }
        let added = display.computation.unified.rows.filter { $0.kind == .added }
        XCTAssertEqual(removed.count, 1)
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(removed.first?.oldLine, 2)
        XCTAssertEqual(added.first?.newLine, 2)
        XCTAssertEqual(try Data(contentsOf: ordinary), Data(changed.utf8))

        normal.autoSaveSuspendedForClose = true
        try await wait { normal.editDecorations.rows.filter { $0.kind == .added }.count == 1 }
        let edited = "alpha\r\n中文👋 edited again\r\nlast\r\n"
        try replaceNativeDiffText(normal, with: edited)
        try await wait {
            normal.editDecorations.rows.filter { $0.kind == .added }.count == 1
                && normal.editedNewContent == edited
        }
        XCTAssertEqual(normal.editDecorations.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(normal.editDecorations.ghostsByAnchor.values.reduce(0) { $0 + $1.lineCount }, 1)
        await normal.save()
        XCTAssertNil(normal.saveError)
        XCTAssertEqual(try Data(contentsOf: ordinary), Data(edited.utf8))
        try await wait {
            !normal.isLoading && normal.newContent == edited
                && normal.display?.computation.unified.rows.filter { $0.kind == .added }.count == 1
        }
        let beforeAppearance = try XCTUnwrap(normal.display)
        normal.refreshNativeAppearance()
        XCTAssertTrue(normal.display === beforeAppearance)
        XCTAssertEqual(normal.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(normal.newContent, edited)
        normal.reload()
        try await wait { !normal.isLoading && normal.newContent == edited }
        try await wait {
            normal.display?.computation.unified.rows.filter { $0.kind == .added }.count == 1
        }

        let oldRevision = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let historical = DiffTab(
            repoRoot: root.path, path: ordinary.lastPathComponent,
            source: .revisionWorktree(hash: oldRevision), untracked: false,
            origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait { !historical.isLoading && historical.display != nil }
        XCTAssertEqual(historical.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        let stagedResult = GitCommandExecution.run(
            ["--literal-pathspecs", "add", "--", ordinary.lastPathComponent], in: root.path
        )
        XCTAssertEqual(stagedResult.status, 0, stagedResult.stderr)
        let staged = DiffTab(repoRoot: root.path, path: ordinary.lastPathComponent,
                             source: .staged, untracked: false, origPath: nil,
                             backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                             preferences: preferences)
        let clean = DiffTab(repoRoot: root.path, path: ordinary.lastPathComponent,
                            source: .worktree, untracked: false, origPath: nil,
                            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                            preferences: preferences)
        try await wait { !staged.isLoading && !clean.isLoading && staged.display != nil }
        XCTAssertNil(staged.error)
        XCTAssertNil(clean.error)
        XCTAssertEqual(staged.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertFalse(clean.hasChanges, "Index and CRLF checkout are Git-equivalent after staging")
        XCTAssertNil(clean.display)
        XCTAssertEqual(clean.newContent, edited)
        XCTAssertEqual(try Data(contentsOf: ordinary), Data(edited.utf8))
    }

    func testGitCleanFiltersShowCanonicalReviewWhenRawLinesDoNotCorrespond() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let attributes = """
        one.txt filter=swap
        lines.txt filter=drop
        """
        try Data((attributes + "\n").utf8).write(
            to: root.appendingPathComponent(".gitattributes")
        )
        let one = root.appendingPathComponent("one.txt")
        let lines = root.appendingPathComponent("lines.txt")
        try Data("value BASE\n".utf8).write(to: one)
        try Data("keep\n".utf8).write(to: lines)
        for args in [
            ["config", "filter.swap.clean", "sed 's/SECRET/BASE/g'"],
            ["config", "filter.drop.clean", "sed '/^TRANSIENT/d'"],
            ["add", "."],
            ["commit", "-qm", "filtered baseline"],
        ] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data("value SECRET\n".utf8).write(to: one)
        try Data("keep\nTRANSIENT\n".utf8).write(to: lines)
        XCTAssertEqual(GitCommandExecution.run(
            ["diff", "--numstat", "HEAD", "--", "one.txt", "lines.txt"],
            in: root.path
        ).stdout, "")
        let prefs = try isolatedPreferences()
        let simple = DiffTab(repoRoot: root.path, path: "one.txt", source: .worktree,
                             untracked: false, origPath: nil,
                             backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                             preferences: prefs)
        let statVisible = OSAllocatedUnfairLock(initialState: true)
        let filteredPath = lines.path
        let backend = LocalDiffGitBackend(statAvailable: { path in
            path != filteredPath || statVisible.withLock { $0 }
        })
        let filtered = DiffTab(repoRoot: root.path, path: "lines.txt", source: .worktree,
                               untracked: false, origPath: nil,
                               backend: backend, workspaceIdentity: nil, preferences: prefs)
        defer { filtered.retireContent() }
        try await wait { !simple.isLoading && !filtered.isLoading }
        XCTAssertNil(simple.error)
        XCTAssertNil(filtered.error)
        XCTAssertFalse(simple.hasChanges)
        XCTAssertFalse(filtered.hasChanges)
        XCTAssertEqual(simple.newContent, "value SECRET\n")
        XCTAssertEqual(filtered.newContent, "keep\nTRANSIENT\n")
        XCTAssertNil(filtered.display)

        try Data("value SECRET edited\n".utf8).write(to: one)
        XCTAssertEqual(GitCommandExecution.run(
            ["diff", "--numstat", "--", "one.txt"], in: root.path
        ).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "1\t1\tone.txt")
        simple.reload()
        try await wait { !simple.isLoading && simple.display != nil }
        XCTAssertEqual(simple.display?.computation.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertEqual(simple.display?.computation.unified.rows.filter { $0.kind == .removed }.count, 1)

        try Data("changed\nTRANSIENT\n".utf8).write(to: lines)
        filtered.reload()
        try await wait { !filtered.isLoading }
        try await wait { !filtered.isLoading && filtered.display != nil }
        XCTAssertNil(filtered.error)
        XCTAssertTrue(filtered.hasChanges)
        XCTAssertEqual(filtered.oldContent, "keep\n")
        XCTAssertEqual(filtered.newContent, "changed\nTRANSIENT\n",
                       "Editable buffer must remain the original unfiltered worktree bytes")
        let visible = try XCTUnwrap(filtered.display)
        let review = try XCTUnwrap(visible.review)
        XCTAssertEqual(review.kind, .normalized)
        XCTAssertNil(review.layouts)
        XCTAssertEqual(review.unified.rows.filter { $0.kind == .removed }.count, 1)
        XCTAssertEqual(review.unified.rows.filter { $0.kind == .added }.count, 1)
        XCTAssertTrue(review.unified.text.contains("changed"))
        XCTAssertFalse(review.unified.text.contains("TRANSIENT"),
                       "Review must show exactly the Git-cleaned comparison")
        let surface = filtered.mountNativeSurface()
        for style in [DiffLayoutStyle.split, .unified, .split] {
            prefs.diffStyle = style
            surface.render()
            let visible = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
            XCTAssertEqual(Set(visible.compactMap { $0.textView.accessibilityIdentifier() }),
                           ["bailey.diff.canonical", "bailey.diff.worktree"])
            XCTAssertEqual(visible.first { $0.textView.accessibilityIdentifier() == "bailey.diff.canonical" }?.textView.string,
                           review.unified.text)
        }
        let editablePane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }.first {
            $0.textView.accessibilityIdentifier() == "bailey.diff.worktree"
        })
        statVisible.withLock { $0 = false }
        filtered.reload()
        try await wait { !filtered.isLoading && filtered.display?.review?.kind == .selectable }
        XCTAssertFalse(filtered.isEditing)
        XCTAssertNotNil(filtered.display?.review?.layouts)
        surface.render()
        XCTAssertTrue(editablePane.isHidden)
        let readOnlyPanes = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
        XCTAssertEqual(Set(readOnlyPanes.compactMap { $0.textView.accessibilityIdentifier() }),
                       ["bailey.diff.baseline", "bailey.diff.readonly-new"])

        statVisible.withLock { $0 = true }
        filtered.reload()
        try await wait { !filtered.isLoading && filtered.display?.review?.kind == .normalized }
        surface.render()
        XCTAssertFalse(editablePane.isHidden)
        XCTAssertNil(filtered.display?.review?.layouts)
        XCTAssertEqual(editablePane.textView.string, "changed\nTRANSIENT\n")
        XCTAssertEqual(filtered.editedNewContent, "changed\nTRANSIENT\n")
        XCTAssertEqual(try Data(contentsOf: lines), Data("changed\nTRANSIENT\n".utf8))
    }

    func testDiffSyntaxDistinguishesAbsentAndEmptyRawEditBaseline() throws {
        let path = "sample.swift"
        let absent = DiffSyntaxInput.accept(path: path, rawBaseline: nil, previous: nil)
        XCTAssertNil(absent.input)
        XCTAssertFalse(absent.changed)

        let empty = DiffSyntaxInput.accept(path: path, rawBaseline: "", previous: absent.input)
        let input = try XCTUnwrap(empty.input)
        XCTAssertEqual(input.text, "")
        XCTAssertTrue(empty.changed)

        let refresh = DiffSyntaxInput.accept(path: path, rawBaseline: "", previous: input)
        XCTAssertEqual(refresh.input?.id, input.id)
        XCTAssertFalse(refresh.changed)

        let removed = DiffSyntaxInput.accept(path: path, rawBaseline: nil, previous: refresh.input)
        XCTAssertNil(removed.input)
        XCTAssertTrue(removed.changed)
    }

    func testLargeSwiftWorktreeWithManyIndependentHunksRendersWithoutReadError() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("DiffEngine.swift")
        let original = (0..<1300).map { "    let value_\($0) = \($0)" }
        try Data((original.joined(separator: "\n") + "\n").utf8).write(to: file)
        for args in [["add", "."], ["commit", "-qm", "Swift baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        var modified = original
        let changed = Array(stride(from: 12, to: 1290, by: 37))
        for row in changed { modified[row] += " + 1" }
        let body = modified.joined(separator: "\n") + "\n"
        try Data(body.utf8).write(to: file)
        let tab = DiffTab(repoRoot: root.path, path: "DiffEngine.swift", source: .worktree,
                          untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        try await wait({ !tab.isLoading && tab.display != nil }, timeout: 30)
        XCTAssertNil(tab.error, "Unrelated Git hunks must never blank the entire editor")
        XCTAssertEqual(tab.display?.computation.unified.rows.filter {
            $0.kind == .added
        }.count, changed.count)
        XCTAssertEqual(tab.display?.computation.unified.rows.filter {
            $0.kind == .removed
        }.count, changed.count)
        XCTAssertEqual(tab.newContent, body)
    }

    func testWorktreeRewriteDuringGitCleanReloadsOneCoherentSnapshot() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("edited.txt")
        let script = root.appendingPathComponent("clean-once.sh")
        try Data("old\n".utf8).write(to: file)
        try Data("edited.txt filter=once\n".utf8)
            .write(to: root.appendingPathComponent(".gitattributes"))
        for args in [["add", "."], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        try Data("""
        #!/bin/sh
        marker='\(root.path)/.git/clean-ran'
        if [ ! -e "$marker" ]; then
            : > "$marker"
            printf 'new\\n' > '\(file.path)'
        fi
        cat
        """.utf8).write(to: script)
        let configured = GitCommandExecution.run(
            ["config", "filter.once.clean", "sh '\(script.path)'"], in: root.path
        )
        XCTAssertEqual(configured.status, 0, configured.stderr)

        let tab = DiffTab(repoRoot: root.path, path: "edited.txt", source: .worktree,
                          untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        try await wait({
            !tab.isLoading && tab.newContent == "new\n" && tab.display != nil
        }, timeout: 30)
        XCTAssertNil(tab.error, "The Git diff should reload if the file changes while reading")
        XCTAssertEqual(try Data(contentsOf: file), Data("new\n".utf8))
        XCTAssertEqual(tab.display?.computation.unified.rows.filter {
            $0.kind == .removed
        }.count, 1)
        XCTAssertEqual(tab.display?.computation.unified.rows.filter {
            $0.kind == .added
        }.count, 1)
    }

    func testConcurrentGitStatusAndNestedMarkdownDiffReachNativeContent() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = ".github/features/git-diff-quality-performance/audit-p3.md"
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("# Audit P3\n\nInitial decision.\n".utf8).write(to: file)
        for args in [["add", "--", name], ["commit", "-qm", "baseline"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let head = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
        let parent = try XCTUnwrap(head.status == 0 ? head.stdout.trimmingCharacters(in: .newlines) : nil,
                                   head.stderr)
        try importGitFixtureHistory(in: root, commits: (0..<31).map {
            GitFixtureCommit(message: "history-\($0)")
        }, parent: parent)
        let changed = "# Audit P3\n\nInitial decision.\n"
            + (0..<75).map { "Finding \($0): verified.\n" }.joined()
        try Data(changed.utf8).write(to: file)

        let status = GitStatusModel()
        status.sync(root: root.path)
        status.refresh()
        let diff = DiffTab(repoRoot: root.path, path: name, source: .worktree,
                           untracked: false, origPath: nil,
                           backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                           preferences: try isolatedPreferences())
        try await wait({
            status.hasResolvedStatus && status.isRepo && !status.isRefreshing
                && diff.canPresentNativeContent
        }, timeout: 10)
        XCTAssertNil(diff.error)
        XCTAssertTrue(diff.hasChanges)
        XCTAssertEqual(diff.newContent, changed)
        XCTAssertTrue(status.changedEntries.contains { $0.path == name })

        let surface = DiffNativeSurface(diff: diff)
        diff.nativeSurface = surface
        surface.frame = CGRect(x: 0, y: 0, width: 850, height: 550)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .contains { !$0.isHidden && $0.textView.string.contains("Finding 74: verified.") })
        diff.retireContent()
    }

    func testGitCleanFilterCannotPublishStaleRawBytesWhenCanonicalOIDIsUnchanged() async throws {
        for source: DiffTab.Source in [.worktree, .revisionWorktree(hash: "HEAD")] {
            let root = try repository()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("filtered.txt")
            let script = root.appendingPathComponent("clean-once.sh")
            let marker = root.appendingPathComponent(".git/clean-ran")
            try Data("original\n".utf8).write(to: file)
            try Data("filtered.txt filter=rewrite\n".utf8)
                .write(to: root.appendingPathComponent(".gitattributes"))
            for args in [["add", "."], ["commit", "-qm", "baseline"]] {
                let result = GitCommandExecution.run(args, in: root.path)
                XCTAssertEqual(result.status, 0, result.stderr)
            }
            try Data("first raw\n".utf8).write(to: file)
            try Data("""
            #!/bin/sh
            if [ ! -e '\(marker.path)' ]; then
                : > '\(marker.path)'
                printf 'second raw\\n' > '\(file.path)'
            fi
            printf 'same canonical\\n'
            """.utf8).write(to: script)
            let configured = GitCommandExecution.run(
                ["config", "filter.rewrite.clean", "sh '\(script.path)'"], in: root.path
            )
            XCTAssertEqual(configured.status, 0, configured.stderr)

            let tab = DiffTab(repoRoot: root.path, path: "filtered.txt", source: source,
                              untracked: false, origPath: nil,
                              backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                              preferences: try isolatedPreferences())
            try await wait({ !tab.isLoading && tab.display != nil }, timeout: 30)
            XCTAssertNil(tab.error)
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                          "The clean filter must actually rewrite the source during reload")
            XCTAssertEqual(try Data(contentsOf: file), Data("second raw\n".utf8))
            XCTAssertEqual(tab.newContent, "second raw\n",
                           "A matching canonical Git OID cannot validate older raw worktree bytes")
        }
    }

    func testInvalidWorktreeReplacementDuringGitCleanKeepsAcceptedEditor() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("filtered.txt")
        let script = root.appendingPathComponent("clean-binary-once.sh")
        let marker = root.appendingPathComponent(".git/clean-binary-ran")
        try Data("original\n".utf8).write(to: file)
        try Data("filtered.txt filter=rewrite diff\n".utf8)
            .write(to: root.appendingPathComponent(".gitattributes"))
        for args in [["add", "."], ["commit", "-qm", "baseline"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data("accepted raw\n".utf8).write(to: file)
        let tab = DiffTab(repoRoot: root.path, path: "filtered.txt", source: .worktree,
                          untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        defer { tab.retireContent() }
        try await wait { !tab.isLoading && tab.display != nil }
        XCTAssertNil(tab.error)
        let surface = tab.mountNativeSurface()
        surface.render()
        let accepted = try XCTUnwrap(tab.display?.id)
        let pane = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }.first {
            $0.textView.accessibilityIdentifier() == "bailey.diff.worktree"
        })
        XCTAssertEqual(pane.textView.string, "accepted raw\n")

        try Data("""
        #!/bin/sh
        if [ ! -e '\(marker.path)' ]; then
            : > '\(marker.path)'
            printf '\\000\\000\\001\\377\\376\\000\\000' > '\(file.path)'
        fi
        printf 'canonical text\\n'
        """.utf8).write(to: script)
        let configured = GitCommandExecution.run(
            ["config", "filter.rewrite.clean", "sh '\(script.path)'"], in: root.path
        )
        XCTAssertEqual(configured.status, 0, configured.stderr)
        try Data("provisional raw\n".utf8).write(to: file)
        tab.reload()
        try await wait { !tab.isLoading && tab.error != nil }

        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(try Data(contentsOf: file), Data([0, 0, 1, 255, 254, 0, 0]))
        XCTAssertEqual(tab.error, TextFileEncoding.DecodeFailure.binary.message)
        surface.render()
        XCTAssertEqual(tab.display?.id, accepted, "The failed reread must not publish the provisional snapshot.")
        XCTAssertEqual(pane.textView.string, "accepted raw\n")
        XCTAssertFalse(pane.textView.isEditable)
    }

    func testWorktreeLinkReplacedWithIdenticalFileBytesStillValidatesEncoding() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("filtered.txt")
        let script = root.appendingPathComponent("clean-replace-link-once.sh")
        let marker = root.appendingPathComponent(".git/clean-replaced-link")
        let encoding = "bailey-unknown-test-encoding"
        let contents = "# coding: \(encoding)"
        try Data("original\n".utf8).write(to: file)
        try Data("filtered.txt filter=rewrite diff\n".utf8)
            .write(to: root.appendingPathComponent(".gitattributes"))
        for args in [["add", "."], ["commit", "-qm", "baseline"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: contents)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), contents)
        try Data("""
        #!/bin/sh
        set -e
        if [ ! -e '\(marker.path)' ]; then
            /bin/rm -- '\(file.path)'
            printf '%s' '\(contents)' > '\(file.path)'
            : > '\(marker.path)'
        fi
        /bin/cat
        """.utf8).write(to: script)
        let configured = GitCommandExecution.run(
            ["config", "filter.rewrite.clean", "sh '\(script.path)'"], in: root.path
        )
        XCTAssertEqual(configured.status, 0, configured.stderr)

        let tab = DiffTab(repoRoot: root.path, path: "filtered.txt", source: .worktree,
                          untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        defer { tab.retireContent() }
        try await wait { !tab.isLoading }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: file), Data(contents.utf8))
        XCTAssertEqual(tab.error, TextFileEncoding.DecodeFailure.unsupportedEncoding(encoding).message)
        XCTAssertFalse(tab.isEditableNow)
        XCTAssertNil(tab.display)
    }

    func testAuthorizedWindowsSSHLegacyMBCSFileAndStagedDiffKeepCP936Bytes() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Real Windows MBCS decoding requires an authorized test host")
        }
        let socket = "/tmp/bailey-mbcs-" + UUID().uuidString + ".sock"
        let backend = SSHWorkspaceBackend(
            runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 45
        )
        let created = try await backend.run(
            argv: ["mktemp", "-d", "/tmp/bailey-mbcs-XXXXXX"],
            cwd: nil, env: nil, stdin: nil, timeout: 30
        )
        XCTAssertEqual(created.status, 0)
        let root = String(decoding: created.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard root.range(of: #"^/tmp/bailey-mbcs-[A-Za-z0-9]{6}$"#,
                         options: .regularExpression) != nil else {
            throw WorkspaceError.notFound
        }

        func execute(_ args: [String]) async throws {
            let result = try await backend.run(
                argv: ["git"] + args, cwd: root, env: nil, stdin: nil, timeout: 45
            )
            XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
            guard result.status == 0 else { throw WorkspaceError.notFound }
        }
        func cleanup() async {
            do { try await backend.delete(paths: [root]) }
            catch { XCTFail("Could not clean owned MBCS fixture: \(error)") }
            if FileManager.default.fileExists(atPath: socket) {
                do {
                    let result = try await Task.detached {
                        try ProcessRemoteCommandRunner.launch(
                            sshPath: "/usr/bin/ssh",
                            arguments: ["-S", socket, "-O", "exit", host],
                            stdin: nil, timeout: 10
                        )
                    }.value
                    XCTAssertEqual(result.status, 0)
                } catch { XCTFail("Could not close owned SSH master: \(error)") }
            }
        }

        do {
            try await execute(["init", "-q", "-b", "main"])
            try await execute(["config", "user.name", "MBCS Test"])
            try await execute(["config", "user.email", "fixture@invalid"])
            try await execute(["config", "commit.gpgsign", "false"])
            let before = "# -*- coding: mbcs -*-\n# 模型装配件个数 1\n"
            let stagedText = "# -*- coding: mbcs -*-\n# 模型装配件个数 2\n"
            let changed = "# -*- coding: mbcs -*-\n# 模型装配件个数 3\n"
            try await backend.write(path: root + "/abaqus.rpy",
                                    data: try XCTUnwrap(TextFileEncoding.gbk.encoded(before)))
            try await execute(["add", "abaqus.rpy"])
            try await execute(["commit", "-qm", "base"])
            try await backend.write(path: root + "/abaqus.rpy",
                                    data: try XCTUnwrap(TextFileEncoding.gbk.encoded(stagedText)))
            try await execute(["add", "abaqus.rpy"])

            let staged = DiffTab(
                repoRoot: root, path: "abaqus.rpy", source: .staged,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: try isolatedPreferences()
            )
            try await wait({ !staged.isLoading && staged.display != nil }, timeout: 90)
            XCTAssertNil(staged.error)
            XCTAssertEqual(staged.oldContent, before)
            XCTAssertEqual(staged.newContent, stagedText)
            XCTAssertEqual(staged.fileEncoding, .gbk)

            let file = FileTab(path: root + "/abaqus.rpy", backend: backend,
                               workspaceIdentity: nil)
            try await file.waitForText()
            XCTAssertEqual(file.text, stagedText)
            XCTAssertEqual(file.fileEncoding, .gbk)
            file.replaceFixtureText(changed)
            file.refreshDirtyState()
            await file.save()
            XCTAssertNil(file.saveError)
            XCTAssertFalse(file.isDirty)
            let stored = try await backend.read(path: root + "/abaqus.rpy", maxBytes: 8192)
            XCTAssertEqual(stored, TextFileEncoding.gbk.encoded(changed))

            let worktree = DiffTab(
                repoRoot: root, path: "abaqus.rpy", source: .worktree,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: try isolatedPreferences()
            )
            try await wait({ !worktree.isLoading && worktree.display != nil }, timeout: 90)
            XCTAssertNil(worktree.error)
            XCTAssertEqual(worktree.oldContent, stagedText)
            XCTAssertEqual(worktree.newContent, changed)
            XCTAssertEqual(worktree.fileEncoding, .gbk)
            XCTAssertTrue(worktree.hasChanges)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    func testAuthorizedWindowsSSHGitReviewAndRawSaveMatchGitCleanRules() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Real SSH Git Review requires an explicitly selected test host")
        }
        let socket = "/tmp/bailey-diff-eol-" + UUID().uuidString + ".sock"
        let backend = SSHWorkspaceBackend(
            runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 45
        )
        let created = try await backend.run(
            argv: ["mktemp", "-d", "/tmp/bailey-diff-eol-XXXXXX"],
            cwd: nil, env: nil, stdin: nil, timeout: 30
        )
        XCTAssertEqual(created.status, 0, String(decoding: created.stderr, as: UTF8.self))
        let root = String(decoding: created.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard root.range(of: #"^/tmp/bailey-diff-eol-[A-Za-z0-9]{6}$"#,
                         options: .regularExpression) != nil else {
            throw WorkspaceError.notFound
        }

        func execute(_ command: [String]) async throws -> String {
            let result = try await backend.run(
                argv: command, cwd: root, env: nil, stdin: nil, timeout: 45
            )
            XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
            guard result.status == 0 else { throw WorkspaceError.notFound }
            return String(decoding: result.stdout, as: UTF8.self)
        }
        func cleanup() async {
            do { try await backend.delete(paths: [root]) }
            catch { XCTFail("Could not clean owned Windows SSH Git fixture: \(error)") }
            if FileManager.default.fileExists(atPath: socket) {
                do {
                    let result = try await Task.detached {
                        try ProcessRemoteCommandRunner.launch(
                            sshPath: "/usr/bin/ssh",
                            arguments: ["-S", socket, "-O", "exit", host],
                            stdin: nil, timeout: 10
                        )
                    }.value
                    XCTAssertEqual(result.status, 0)
                } catch {
                    XCTFail("Could not stop test-owned SSH master: \(error)")
                }
            }
        }

        do {
            _ = try await execute(["git", "init", "-q", "-b", "main"])
            for pair in [
                ["user.name", "Windows Git Review Fixture"],
                ["user.email", "fixture@invalid"],
                ["commit.gpgsign", "false"],
                ["core.autocrlf", "true"],
                ["filter.drop.clean", "sed '/^TRANSIENT/d'"],
            ] {
                _ = try await execute(["git", "config"] + pair)
            }
            try await backend.write(
                path: root + "/.gitattributes",
                data: Data("note.txt text\nraw.txt -text\nfiltered.txt filter=drop\n".utf8)
            )
            let base = "alpha\nbeta\nlast\n"
            try await backend.write(path: root + "/note.txt", data: Data(base.utf8))
            try await backend.write(path: root + "/raw.txt", data: Data(base.utf8))
            try await backend.write(path: root + "/filtered.txt", data: Data("keep\n".utf8))
            _ = try await execute(["git", "add", "--", "."])
            _ = try await execute(["git", "commit", "-qm", "Windows SSH fixture"])
            let checkout = "alpha\r\nbeta\r\nlast\r\n"
            try await backend.write(path: root + "/note.txt", data: Data(checkout.utf8))
            try await backend.write(path: root + "/raw.txt", data: Data(checkout.utf8))
            try await backend.write(
                path: root + "/filtered.txt",
                data: Data("changed\nTRANSIENT\n".utf8)
            )
            let truth = try await execute(["git", "diff", "--numstat", "--"])
            XCTAssertFalse(truth.contains("note.txt"), truth)
            XCTAssertTrue(truth.contains("raw.txt"), truth)
            XCTAssertTrue(truth.contains("filtered.txt"), truth)

            let preferences = try isolatedPreferences()
            let normal = DiffTab(
                repoRoot: root, path: "note.txt", source: .worktree,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: preferences
            )
            let raw = DiffTab(
                repoRoot: root, path: "raw.txt", source: .worktree,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: preferences
            )
            let filtered = DiffTab(
                repoRoot: root, path: "filtered.txt", source: .worktree,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: preferences
            )
            try await wait({ !normal.isLoading && !raw.isLoading && !filtered.isLoading },
                           timeout: 90)
            XCTAssertNil(normal.error)
            XCTAssertNil(raw.error)
            XCTAssertNil(filtered.error)
            XCTAssertFalse(normal.hasChanges, "Windows checkout CRLF is Git-equivalent")
            XCTAssertTrue(raw.hasChanges, "Windows -text must retain real EOL changes")
            XCTAssertEqual(filtered.newContent, "changed\nTRANSIENT\n")
            XCTAssertTrue(filtered.hasChanges)
            try await wait({ filtered.display != nil }, timeout: 30)
            let review = try XCTUnwrap(filtered.display?.review)
            XCTAssertEqual(review.kind, .normalized)
            XCTAssertTrue(review.unified.text.contains("changed"))
            XCTAssertFalse(review.unified.text.contains("TRANSIENT"))
            XCTAssertEqual(review.unified.rows.filter { $0.kind == .removed }.count, 1)
            XCTAssertEqual(review.unified.rows.filter { $0.kind == .added }.count, 1)

            XCTAssertTrue(filtered.isEditing)
            try replaceNativeDiffText(filtered, with: "changed again\nTRANSIENT\n")
            await filtered.save()
            XCTAssertNil(filtered.saveError)
            let persisted = try await backend.read(path: root + "/filtered.txt", maxBytes: 128)
            XCTAssertEqual(persisted, Data("changed again\nTRANSIENT\n".utf8))
            try await wait({
                !filtered.isLoading && !filtered.isDirty
                    && filtered.newContent == "changed again\nTRANSIENT\n"
                    && filtered.display?.review?.unified.text.contains("changed again") == true
            }, timeout: 90)
            XCTAssertNil(filtered.error)
            XCTAssertEqual(filtered.display?.review?.unified.rows.filter {
                $0.kind == .added
            }.count, 1)
            let after = try await execute(["git", "diff", "--numstat", "--", "filtered.txt"])
            XCTAssertEqual(after.trimmingCharacters(in: .whitespacesAndNewlines),
                           "1\t1\tfiltered.txt")

            // Clean filters that change the source row mapping use the
            // canonical comparison, not an editable Split baseline.
            XCTAssertTrue(filtered.showsCanonicalComparison)
            XCTAssertFalse(raw.showsCanonicalComparison)
            // Exercise the native Split editor using real Windows CRLF bytes.
            raw.setDiffStyle(.split)
            try await wait({ raw.editableBaseline != nil && raw.editFoldsReady }, timeout: 90)
            let window = NSWindow(
                contentRect: NSRect(x: -920, y: -920, width: 900, height: 480),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let hostView = NSHostingView(rootView: DiffViewerView(diff: raw))
            window.contentView = hostView
            window.orderFront(nil)
            try await wait({
                hostView.layoutSubtreeIfNeeded()
                return raw.nativeSurface?.subviews.compactMap { $0 as? DiffCodePaneView }
                    .filter { !$0.isHidden }.count == 2
            }, timeout: 30)
            let native = try XCTUnwrap(raw.nativeSurface)
            let panes = native.subviews.compactMap { $0 as? DiffCodePaneView }
            let left = try XCTUnwrap(panes.first { !$0.isHidden && !$0.textView.isEditable })
            let right = try XCTUnwrap(panes.first { !$0.isHidden && $0.textView.isEditable })
            let storage = try XCTUnwrap(left.textView.textStorage)
            XCTAssertTrue(left.decorations.rows.contains { $0.kind == .removed })
            XCTAssertTrue(window.makeFirstResponder(right.textView))
            let caret = (right.textView.string as NSString).range(of: "beta").location
            right.textView.insertText("远程🙂 ", replacementRange: NSRange(location: caret, length: 0))
            XCTAssertTrue(raw.isDirty)
            let expected = right.textView.string
            let monitor = Task { @MainActor in
                var hidden = 0
                while !Task.isCancelled {
                    hostView.layoutSubtreeIfNeeded()
                    if native.superview == nil || left.isHidden || right.isHidden
                        || !raw.canPresentNativeContent {
                        hidden += 1
                    }
                    try? await Task.sleep(for: .milliseconds(15))
                }
                return hidden
            }
            XCTAssertTrue(window.makeFirstResponder(left.textView))
            do {
                try await wait({
                    hostView.layoutSubtreeIfNeeded()
                    return !raw.isDirty && !raw.isLoading
                        && raw.newContent.utf8.elementsEqual(expected.utf8)
                        && raw.editableBaseline != nil
                        && left.renderedDisplayID == raw.editableBaseline?.id
                }, timeout: 90)
            } catch {
                monitor.cancel()
                _ = await monitor.value
                throw error
            }
            monitor.cancel()
            let hidden = await monitor.value
            XCTAssertEqual(hidden, 0, "Remote focus-loss save must keep both Split panes visible")
            XCTAssertNil(raw.saveError)
            XCTAssertTrue(left.textView.textStorage === storage)
            XCTAssertEqual(storage.string, try XCTUnwrap(raw.editableBaseline).document.text)
            let remoteBytes = try await backend.read(path: root + "/raw.txt", maxBytes: 512)
            XCTAssertEqual(remoteBytes, Data(expected.utf8),
                           "Remote autosave must preserve exact Unicode and transient raw bytes")

            _ = try await execute(["git", "add", "--", "raw.txt"])
            let staged = DiffTab(
                repoRoot: root, path: "raw.txt", source: .staged,
                untracked: false, origPath: nil, backend: backend,
                workspaceIdentity: nil, preferences: preferences
            )
            try await wait({ !staged.isLoading && staged.display != nil }, timeout: 90)
            XCTAssertNil(staged.error)
            XCTAssertTrue(staged.hasChanges)
            XCTAssertFalse(staged.isEditing)
            XCTAssertTrue(staged.display?.computation.unified.text.contains("远程🙂") == true)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    func testEOLOnlyEditAndSaveConvergesToCleanGitReview() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("eol-edit.txt")
        let canonical = "alpha\nbeta\nlast\n"
        let checkedOut = "alpha\r\nbeta\r\nlast\r\n"
        try Data(canonical.utf8).write(to: path)
        for args in [["config", "core.autocrlf", "true"], ["add", "."],
                     ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        try Data(checkedOut.utf8).write(to: path)
        let tab = DiffTab(repoRoot: root.path, path: "eol-edit.txt", source: .worktree,
                          untracked: false, origPath: nil,
                          backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil,
                          preferences: try isolatedPreferences())
        try await wait { !tab.isLoading }
        XCTAssertFalse(tab.hasChanges)
        try replaceNativeDiffText(tab, with: canonical)
        await tab.save()
        XCTAssertNil(tab.saveError)
        XCTAssertEqual(try Data(contentsOf: path), Data(canonical.utf8))
        XCTAssertEqual(GitCommandExecution.run(
            ["diff", "--numstat", "--", "eol-edit.txt"], in: root.path
        ).stdout, "")
        try await wait { !tab.isLoading && !tab.hasChanges }
        XCTAssertNil(tab.display, "Review must converge to Git's clean state after saving")

        try replaceNativeDiffText(tab, with: checkedOut)
        tab.autoSaveOnFocusLoss()
        try await wait {
            !tab.isLoading && !tab.isDirty && !tab.hasChanges
                && (try? Data(contentsOf: path)) == Data(checkedOut.utf8)
        }
        XCTAssertNil(tab.saveError)
        XCTAssertNil(tab.display, "Auto-save must refresh the Git comparison baseline")
    }

    func testCRLFNativeReviewRowsAndEditUndoSavePreserveBytes() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("crlf.txt")
        let old = "one\r\nold\r\nlast\n"
        let new = "one\r\nnew\r\nlast\n"
        try Data(old.utf8).write(to: file)
        for args in [["add", "."], ["commit", "-qm", "baseline"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try Data(new.utf8).write(to: file)
        let domain = "bailey-crlf-native-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let diff = DiffTab(
            repoRoot: directory.path, path: "crlf.txt", source: .worktree,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait { !diff.isLoading && diff.display != nil }
        XCTAssertNil(diff.error)
        XCTAssertEqual(Data(diff.oldContent.utf8), Data(old.utf8))
        XCTAssertEqual(Data(diff.newContent.utf8), Data(new.utf8))
        let display = try XCTUnwrap(diff.display)
        XCTAssertEqual(display.computation.unified.rows.compactMap(\.oldLine), [1, 2, 3])
        XCTAssertEqual(display.computation.unified.rows.compactMap(\.newLine), [1, 2, 3])
        XCTAssertEqual(display.computation.splitLeft.rows.count, display.computation.splitRight.rows.count)
        let decorated = DiffDecorations.review(display.computation.unified)
        XCTAssertEqual(decorated.rows.count, 4)
        XCTAssertEqual(decorated.lineStartOffsets.count, 4)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 830, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        try await wait { self.findNativeTextView(in: host, editable: true) != nil }
        let editor = try XCTUnwrap(findNativeTextView(in: host, editable: true))
        XCTAssertEqual(Data(editor.string.utf8), Data(new.utf8))
        try await wait { diff.editDecorations.ghostsByAnchor.values.reduce(0) { $0 + $1.lineCount } == 1 }
        let surface = try XCTUnwrap(diff.nativeSurface)
        diff.setDiffStyle(.split)
        try await wait {
            let visible = surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden }
            return visible.count == 2 && visible.filter { $0.textView.isEditable }.count == 1
        }
        XCTAssertTrue(findNativeTextView(in: surface, editable: true) === editor)
        XCTAssertTrue(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .contains { !$0.isHidden && !$0.textView.isEditable })
        diff.setDiffStyle(.unified)
        let replacement = (editor.string as NSString).range(of: "new")
        XCTAssertNotEqual(replacement.location, NSNotFound)
        editor.insertText("newer", replacementRange: replacement)
        let edited = "one\r\nnewer\r\nlast\n"
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(edited.utf8))
        editor.undoManager?.undo()
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(new.utf8))
        editor.undoManager?.redo()
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(edited.utf8))
        await diff.save()
        XCTAssertNil(diff.error)
        XCTAssertEqual(try Data(contentsOf: file), Data(edited.utf8))
        try await wait { diff.newContent.utf8.elementsEqual(edited.utf8) }
    }

    func testNativeDiffUnicodeAndSplitAlignmentWithFoldExpansion() {
        let old = "one\r\n中文😀\r\nlast\n"
        let new = "one\r\n中文🪨\r\nlast"
        let compared = DiffComputation.compute(oldText: old, newText: new)
        XCTAssertEqual(compared.splitLeft.rows.count, compared.splitRight.rows.count)
        XCTAssertEqual(compared.unified.rows.count, compared.unified.lineStartOffsets.count)
        XCTAssertTrue(compared.unified.rows.contains { if case .removed = $0.kind { true } else { false } })
        XCTAssertTrue(compared.unified.rows.contains { if case .added = $0.kind { true } else { false } })
        XCTAssertTrue(compared.unified.rows.contains { $0.missingNewline })
        XCTAssertTrue(compared.unified.text.contains("中文"))

        let oldLines = (0..<240).map { "line \($0)" }
        var newLines = oldLines
        newLines[120] = "line 120 changed"
        let oldText = oldLines.joined(separator: "\n") + "\n"
        let newText = newLines.joined(separator: "\n") + "\n"
        let core = DiffCore.compute(oldText: oldText, newText: newText)
        let folded = DiffComputation.build(core: core, revealedLines: [])
        let folds = folded.unified.rows.compactMap(\.collapsed)
        XCTAssertFalse(folds.isEmpty)
        XCTAssertEqual(folded.splitLeft.rows.count, folded.splitRight.rows.count)
        let expanded = DiffComputation.build(
            core: core,
            revealedLines: folds[0].revealNext()
        )
        XCTAssertGreaterThan(expanded.unified.rows.count, folded.unified.rows.count)
        XCTAssertEqual(expanded.splitLeft.rows.count, expanded.splitRight.rows.count)
    }

    func testCollapsedDiffAccessibilityPressReachesNativeExpansion() async throws {
        let oldLines = (0..<240).map { "line \($0)" }
        var newLines = oldLines
        newLines[120] = "line 120 changed"
        let old = oldLines.joined(separator: "\n") + "\n"
        let new = newLines.joined(separator: "\n") + "\n"
        let compared = DiffComputation.build(
            core: DiffCore.compute(oldText: old, newText: new), revealedLines: []
        )
        XCTAssertTrue(compared.unified.rows.contains { $0.collapsed != nil })

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        window.contentView = pane
        window.orderFront(nil)
        pane.setReviewDocument(
            NSAttributedString(string: compared.unified.text),
            decorations: DiffDecorations.review(compared.unified)
        )
        pane.layoutSubtreeIfNeeded()
        let gutter = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffGutterView }.first)
        var expanded: DiffCollapsedRun?
        pane.onExpandCollapsedRun = { expanded = $0 }
        try await wait {
            pane.layoutSubtreeIfNeeded()
            return (gutter.accessibilityChildren()?.count ?? 0) > 0
        }
        let controls = try XCTUnwrap(gutter.accessibilityChildren())
        let first = try XCTUnwrap(controls.first as? NSAccessibilityElement)
        let expectedRow = try XCTUnwrap(DiffRowGeometry.visibleRows(
            textView: pane.textView, decorations: pane.decorations
        ).first { $0.index < pane.decorations.rows.count
            && pane.decorations.rows[$0.index].collapsed != nil })
        let axFrame = first.accessibilityFrame()
        let center = NSPoint(x: axFrame.midX, y: axFrame.midY)
        let cursor = gutter.convert(window.convertPoint(fromScreen: center), from: nil)
        let expectedY = expectedRow.frame.midY - pane.scrollView.contentView.bounds.origin.y
        XCTAssertEqual(cursor.y, expectedY, accuracy: 2,
                       "The actual center of an AX fold button must hit the native gutter separator")
        XCTAssertTrue(first.accessibilityPerformPress())
        let activated = try XCTUnwrap(expanded)
        XCTAssertTrue(compared.unified.rows.contains {
            $0.collapsed?.baselineRange == activated.baselineRange
        })
    }

    func testEditableFoldAccessibilityFrameMatchesActualClickAfterScrolling() throws {
        let unchanged = (0..<900).map { "line \($0)\n" }.joined()
        let old = "deleted before first line\n" + unchanged
        let modified = unchanged.replacingOccurrences(of: "line 594\n", with: "changed 594\n")
            .replacingOccurrences(of: "line 617\n", with: "changed 617\n")
        let core = DiffCore.compute(oldText: old, newText: modified)
        let projection = DiffComputation.build(core: core, revealedLines: [])
        let offsets = core.newLines.map(\.utf16Range.location)
        let folds = DiffEditFold.sourceFolds(in: projection.unified, lineCount: offsets.count)
        let ghosts = DiffDecorations.GhostBlock.fixture(projection.editState.ghosts, original: old)
        XCTAssertTrue(ghosts.contains { $0.anchorLine == 0 },
                      "The AX regression must include a genuine leading deletion")
        let pane = DiffCodePaneView(mode: .edit, gutterLayout: .single)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 750, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        pane.applyTypography(font: .monospacedSystemFont(ofSize: 12, weight: .regular),
                             paragraphStyle: DiffTypography.paragraphStyle(
                                 for: .monospacedSystemFont(ofSize: 12, weight: .regular)),
                             textColor: .textColor)
        pane.setEditBufferText(modified)
        pane.setEditingFolds(
            folds,
            baseDecorations: .edit(state: projection.editState,
                                   lineCount: offsets.count, ghostBlocks: ghosts),
            revision: 1
        )
        pane.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(pane.textView.textContainerInset.height, 0,
                             "The leading removed row must offset the native body")
        let gutter = try XCTUnwrap(pane.subviews.compactMap { $0 as? DiffGutterView }.first)
        let scroll = pane.scrollView.contentView
        var expanded: DiffCollapsedRun?
        pane.onExpandCollapsedRun = { expanded = $0 }
        for offset in [0.0, 50.0, 100.0] {
            pane.setVerticalScrollOffset(offset)
            pane.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let rows = DiffRowGeometry.visibleRows(textView: pane.textView,
                                                   decorations: pane.decorations)
            let folded = rows.filter { $0.index < pane.decorations.rows.count
                && pane.decorations.rows[$0.index].collapsed != nil }
            let children = gutter.accessibilityChildren() ?? []
            XCTAssertEqual(children.count, folded.count)
            for (row, child) in zip(folded, children) {
                let button = try XCTUnwrap(child as? NSAccessibilityElement)
                let frame = button.accessibilityFrame()
                let cursor = gutter.convert(window.convertPoint(fromScreen: NSPoint(
                    x: frame.midX, y: frame.midY
                )), from: nil)
                let expected = row.frame.midY - scroll.bounds.origin.y
                XCTAssertEqual(cursor.y, expected, accuracy: 2,
                               "A scrolled editable AX fold button must hit its actual separator")
                XCTAssertEqual(button.accessibilityRole(), .button)
                if expanded == nil {
                    XCTAssertTrue(button.accessibilityPerformPress())
                    XCTAssertEqual(expanded?.baselineRange,
                                   pane.decorations.rows[row.index].collapsed?.baselineRange,
                                   "AX Press must expand the same visible folded row")
                }
            }
        }
        XCTAssertNotNil(expanded, "At least one real folded row must have an AX Press action")
        XCTAssertEqual(pane.textView.string, modified)
    }

    func testDiffLayoutCommandKeepsItsTargetAcrossRepeatedTogglesAndToolFocus() async throws {
        let suite = "bailey-layout-command-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = .unified
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        let project = Project(customDirectory: "/fixture/Diff menu", layout: manager.dockLayout)
        manager.projects = [project]
        manager.selectedProjectID = project.id

        let diff = DiffTab(
            repoRoot: "/fixture", path: "layout.txt", source: .worktree,
            untracked: true, origPath: nil, backend: DiffWorkspaceFixture(),
            workspaceIdentity: project.workspaceIdentity, preferences: preferences
        )
        try await wait { diff.hasLoadedContent && diff.hasChanges }
        let tab = PaneTab(content: .diff(diff))
        project.append(tab)
        project.selectTab(tab.id)

        XCTAssertTrue(manager.diffLayoutTarget === diff)
        manager.toggleDiffLayout()
        XCTAssertEqual(preferences.diffStyle, .split)
        XCTAssertTrue(manager.diffLayoutTarget === diff,
                      "Changing the native layout must not revoke the menu command")
        manager.toggleDiffLayout()
        XCTAssertEqual(preferences.diffStyle, .unified)

        project.dock.select(.git)
        XCTAssertTrue(manager.diffLayoutTarget === diff,
                      "The Git panel can still toggle its displayed Diff preview")
        manager.toggleDiffLayout()
        XCTAssertEqual(preferences.diffStyle, .split)
        project.dock.select(.files)
        XCTAssertTrue(manager.diffLayoutTarget === diff,
                      "The same project's most recent Diff remains available from Files")
        manager.toggleDiffLayout()
        XCTAssertEqual(preferences.diffStyle, .unified)

        let recentPreferences = DiffViewPreferences(defaults: defaults)
        let recentDiff = DiffTab(
            repoRoot: "/fixture", path: "recent.txt", source: .worktree,
            untracked: true, origPath: nil, backend: DiffWorkspaceFixture(),
            workspaceIdentity: project.workspaceIdentity, preferences: recentPreferences
        )
        try await wait { recentDiff.hasLoadedContent && recentDiff.hasChanges }
        let recentTab = PaneTab(content: .diff(recentDiff))
        project.append(recentTab)
        project.selectTab(recentTab.id)
        project.dock.select(.files)
        XCTAssertTrue(manager.diffLayoutTarget === recentDiff,
                      "When multiple Diffs exist, the most recently selected one owns the menu")

        let other = Project(customDirectory: "/fixture/other", layout: manager.dockLayout)
        manager.projects.append(other)
        manager.selectedProjectID = other.id
        XCTAssertNil(manager.diffLayoutTarget,
                     "Project changes must invalidate the former Diff menu target")
    }

    func testStagedContextRevealKeepsVerifiedWordEmphasis() async throws {
        let count = 3000
        let edge = count / 20
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("retained-fold.txt")
        let original = (0..<count).map { "let v\($0) = redneedle safe 🥝\r\n" }
        var staged = original
        for index in edge..<(count - edge) {
            staged[index] = "let v\(index) = greenneedle safe 🥝\r\n"
        }
        func git(_ args: [String]) {
            let run = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(run.status, 0, run.stderr)
        }
        try Data(original.joined().utf8).write(to: file)
        git(["add", "--", file.lastPathComponent])
        git(["commit", "-qm", "original"])
        try Data(staged.joined().utf8).write(to: file)
        git(["add", "--", file.lastPathComponent])

        let preferences = try isolatedPreferences()
        preferences.diffStyle = .split
        let diff = DiffTab(repoRoot: directory.path, path: file.lastPathComponent, source: .staged,
                           untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait({ diff.canPresentNativeContent }, pollingInterval: .milliseconds(1), timeout: 30)
        let accepted = try XCTUnwrap(diff.display)
        let oldReview = try XCTUnwrap(accepted.review?.layouts)
        let fold = try XCTUnwrap(oldReview.unified.rows.compactMap(\.collapsed).first)
        let window = NSWindow(contentRect: NSRect(x: -2450, y: -2450, width: 1100, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        let surface = diff.mountNativeSurface()
        window.contentView = surface
        window.orderBack(nil)
        defer { diff.retireContent(); window.contentView = nil; window.close() }
        func activeNewPane() throws -> DiffCodePaneView {
            try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }.first {
                !$0.isHidden && $0.textView.accessibilityIdentifier() == "bailey.diff.readonly-new"
            })
        }
        func paintedChange(in pane: DiffCodePaneView, from review: DiffSideDocument, token: String) throws {
            let index = try XCTUnwrap(review.rows.firstIndex { $0.kind == .added && $0.newLine == edge + 1 })
            let full = NSRange(location: review.lineStartOffsets[index], length: review.rows[index].sourceRange.length)
            let text = pane.textView.string as NSString
            let actual = text.range(of: token, range: full)
            XCTAssertNotEqual(actual.location, NSNotFound)
            guard actual.location != NSNotFound else { return }
            pane.scrollToRow(index)
            pane.layoutSubtreeIfNeeded()
            let pixels = try FindGlyphPixels(FindGlyphPixels.bitmap(for: actual, in: pane.textView, on: pane))
            let expected = try XCTUnwrap(DiffColorScheme.current(dark: false).addedEmphasis.usingColorSpace(.sRGB))
            let rgb = [expected.redComponent, expected.greenComponent, expected.blueComponent].map { Int($0 * 255) }
            let tintSamples = ((pixels.height / 3)..<(pixels.height * 2 / 3)).reduce(0) { count, y in
                count + (0..<pixels.width).count { x in
                    zip(pixels.rgb(x: x, y: y), rgb).allSatisfy { abs($0.0 - $0.1) < 12 }
                }
            }
            XCTAssertGreaterThan(tintSamples, 12, "The first visible paint must already contain the word emphasis")
        }
        func changedRows(in review: DiffSideDocument) -> [DiffRow] {
            review.rows.filter { $0.kind == .removed || $0.kind == .added }
        }

        surface.render()
        surface.layoutSubtreeIfNeeded()
        let pane = try activeNewPane()
        try paintedChange(in: pane, from: oldReview.splitRight, token: "greenneedle")
        let reveal = try XCTUnwrap(pane.onExpandCollapsedRun)
        let first = fold.revealNext()
        let second = fold.revealNext(excluding: first)
        XCTAssertFalse(first.isEmpty)
        XCTAssertFalse(second.isEmpty)
        reveal(fold)
        reveal(fold)
        try await wait({ diff.display?.id != accepted.id && diff.display != nil },
                       pollingInterval: .milliseconds(1), timeout: 30)
        let revealed = try XCTUnwrap(diff.display?.review?.layouts)
        let context = Set(revealed.unified.rows.compactMap { row in row.kind == .context ? row.oldLine : nil })
        XCTAssertTrue((first + second).joined().allSatisfy { context.contains($0 + 1) })
        XCTAssertGreaterThan(revealed.unified.rows.count, oldReview.unified.rows.count)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(try activeNewPane() === pane, "The review keeps the same native pane")
        try paintedChange(in: pane, from: revealed.splitRight, token: "greenneedle")
        for (a,b) in zip([revealed.unified, revealed.splitLeft, revealed.splitRight],
                         [oldReview.unified, oldReview.splitLeft, oldReview.splitRight]) {
            let after = changedRows(in: a)
            let before = changedRows(in: b)
            XCTAssertEqual(after.count, before.count)
            XCTAssertTrue(zip(after,before).allSatisfy { x,y in
                x.kind == y.kind && x.oldLine == y.oldLine && x.newLine == y.newLine
                    && x.source == y.source && x.sourceRange == y.sourceRange
                    && x.emphasis == y.emphasis && x.missingNewline == y.missingNewline
            })
        }

        let prior = try XCTUnwrap(diff.display?.id)
        staged[edge] = "let v\(edge) = violetreplacementneedle safe 🥝\r\n"
        let updated = staged.joined()
        try Data(updated.utf8).write(to: file)
        git(["add", "--", file.lastPathComponent])
        diff.reload()
        try await wait({ diff.display != nil && diff.display?.id != prior
            && diff.newContent.utf8.elementsEqual(updated.utf8) }, timeout: 15)
        surface.render()
        surface.layoutSubtreeIfNeeded()
        let latest = try XCTUnwrap(diff.display?.review?.layouts)
        try paintedChange(in: try activeNewPane(), from: latest.splitRight, token: "violetreplacementneedle")
    }

    func testOverviewFollowsNativeScrollerAcrossRetainedDiffLayoutChanges() async throws {
        let root = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("overview.txt")
        let old = (0..<160).map { "old \($0)\n" }.joined()
        let new = (0..<160).map { "new \($0)\n" }.joined()
        try Data(old.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
        try Data(new.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: root.path).status, 0)
        try Data((0..<160).map { "worktree \($0)\n" }.joined().utf8).write(to: file)
        let preferences = try isolatedPreferences()
        for source: DiffTab.Source in [.worktree, .staged] {
            preferences.diffStyle = .unified
            let diff = DiffTab(repoRoot: root.path, path: "overview.txt", source: source,
                               untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
                               workspaceIdentity: nil, preferences: preferences)
            try await wait { diff.canPresentNativeContent }
            let surface = diff.mountNativeSurface()
            let window = NSWindow(contentRect: NSRect(x: -1000, y: -1000, width: 900, height: 360),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = surface
            window.orderFront(nil)
            defer { diff.retireContent(); window.contentView = nil; window.close() }
            for style: DiffLayoutStyle in [.unified, .split, .unified, .split, .unified] {
                diff.setDiffStyle(style)
                if source == .worktree && style == .split {
                    try await wait { diff.editableBaseline != nil }
                }
                surface.render()
                surface.layoutSubtreeIfNeeded()
                let allPanes = surface.subviews.compactMap { $0 as? DiffCodePaneView }
                let panes = allPanes.filter { !$0.isHidden }
                XCTAssertEqual(panes.count, style == .split ? 2 : 1)
                if style == .unified, let visible = panes.first {
                    let origin = visible.scrollOffset
                    for hidden in allPanes where hidden.isHidden {
                        let previous = hidden.scrollOffset.y
                        let target: CGFloat = previous > 100 ? 0 : 300
                        hidden.scrollView.contentView.scroll(to: NSPoint(x: 0, y: target))
                        XCTAssertNotEqual(hidden.scrollOffset.y, previous, "The retained hidden pane must actually scroll")
                        XCTAssertEqual(visible.scrollOffset.y, origin.y, accuracy: 0.5,
                                       "A hidden split pane must not drive the visible document")
                        XCTAssertNil(hidden.onScroll, "Hidden panes must release their former split binding")
                    }
                }
                for scrollerStyle: NSScroller.Style in [.overlay, .legacy, .overlay] {
                    for pane in panes { pane.scrollView.scrollerStyle = scrollerStyle }
                    for width: CGFloat in [900, 540, 1040] {
                        window.setContentSize(NSSize(width: width, height: 360))
                        surface.layoutSubtreeIfNeeded()
                        for pane in panes {
                            let scroll = pane.scrollView
                            let bar = try XCTUnwrap(scroll.verticalScroller)
                            let ruler = try XCTUnwrap(pane.textView.overviewRuler)
                            let knob = bar.rect(for: .knob)
                            let slot = knob.isEmpty ? bar.rect(for: .knobSlot) : knob
                            let edge = pane.convert(slot, from: bar).maxX
                            XCTAssertLessThan(abs(pane.bounds.maxX - edge), 20, "Native scroller may not stay at the previous column edge")
                            XCTAssertEqual(ruler.frame.maxX, edge, accuracy: 0.5, "\(source), \(style), \(scrollerStyle), width \(width)")
                            XCTAssertEqual(ruler.frame.width, 3, accuracy: 0.5)
                        }
                    }
                }
            }
            if source == .staged {
                let hidden = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter(\.isHidden)
                XCTAssertEqual(hidden.count, 2)
                XCTAssertTrue(hidden.allSatisfy { !$0.decorations.rows.isEmpty },
                              "A same-revision layout switch must keep its rows warm")
                let previousID = try XCTUnwrap(diff.display?.id)
                try Data("tiny replacement\n".utf8).write(to: file)
                XCTAssertEqual(GitCommandExecution.run(["add", "overview.txt"], in: root.path).status, 0)
                diff.reload()
                try await wait { !diff.isLoading && (diff.display?.id).map { $0 != previousID } == true }
                surface.render()
                XCTAssertTrue(hidden.allSatisfy { $0.isHidden && $0.decorations.rows.isEmpty },
                              "Hidden panes must release only the superseded row projection")
                diff.setDiffStyle(.split)
                surface.render()
                for pane in hidden {
                    XCTAssertFalse(pane.isHidden)
                    XCTAssertEqual(pane.renderedDisplayID, diff.display?.id)
                    XCTAssertFalse(pane.decorations.rows.isEmpty)
                    XCTAssertTrue(pane.superview === surface)
                }
                let updated = try XCTUnwrap(hidden.first {
                    $0.textView.accessibilityIdentifier() == "bailey.diff.readonly-new"
                })
                XCTAssertTrue(updated.textView.string.contains("tiny replacement"))
            }
        }
    }

    func testDiscardedHiddenReviewRowsCanBeReinstalledForTheSameOwner() throws {
        let review = DiffComputation.unifiedReview(core: .compute(oldText: "old word\n", newText: "new word\n"))
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let id = UUID()
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let paragraphStyle = DiffTypography.paragraphStyle(for: font)
        func install() {
            pane.presentReview(review, id: id, font: font, paragraphStyle: paragraphStyle, color: .labelColor)
        }
        install()
        let storage = try XCTUnwrap(pane.textView.textStorage)
        pane.isHidden = true

        pane.discardStaleReviewRows(keeping: id)
        XCTAssertEqual(pane.renderedDisplayID, id)
        XCTAssertEqual(pane.decorations.rows.count, review.rows.count)

        pane.discardStaleReviewRows(keeping: UUID())
        XCTAssertNil(pane.renderedDisplayID)
        XCTAssertTrue(pane.decorations.rows.isEmpty)
        XCTAssertTrue(pane.textView.textStorage === storage)

        install()
        XCTAssertEqual(pane.renderedDisplayID, id)
        XCTAssertEqual(pane.decorations.rows.count, review.rows.count)
        XCTAssertEqual(pane.textView.string, review.text)
        XCTAssertTrue(pane.textView.textStorage === storage)
    }

    func testHiddenReviewReloadRetainsLogicalReadingAnchorAfterEarlierReflow() throws {
        func makeReview(firstLineRepeats: Int) -> DiffSideDocument {
            let first = String(repeating: "scrolled out header ", count: firstLineRepeats)
            let rest = (1...160).map { "line \($0)\n" }.joined()
            return DiffComputation.unifiedReview(core: .compute(oldText: "", newText: first + "\n" + rest))
        }
        let original = makeReview(firstLineRepeats: 50)
        let updated = makeReview(firstLineRepeats: 190)
        let pane = DiffCodePaneView(mode: .review, gutterLayout: .single)
        let window = NSWindow(contentRect: NSRect(x: -900, y: -900, width: 540, height: 250),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = pane
        window.orderFront(nil)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let style = DiffTypography.paragraphStyle(for: font)
        func install(_ document: DiffSideDocument, id: UUID) {
            pane.presentReview(document, id: id, font: font, paragraphStyle: style, color: .labelColor,
                               wrapLines: true)
        }
        install(original, id: UUID())
        pane.layoutSubtreeIfNeeded()
        pane.scrollToRow(90)
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let before = try XCTUnwrap(pane.firstVisibleRowIndex)
        XCTAssertGreaterThanOrEqual(before, 88)
        XCTAssertLessThanOrEqual(before, 91)
        let previousY = pane.scrollOffset.y

        pane.isHidden = true
        let replacementID = UUID()
        pane.discardStaleReviewRows(keeping: replacementID)
        XCTAssertTrue(pane.decorations.rows.isEmpty)
        pane.layout()
        install(updated, id: replacementID)
        pane.layout()
        pane.isHidden = false
        pane.needsLayout = true
        pane.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        XCTAssertEqual(pane.firstVisibleRowIndex, before,
                       "The hidden old projection must restore its logical line, not its old pixel offset")
        XCTAssertGreaterThan(pane.scrollOffset.y, previousY + 15)
        XCTAssertEqual(pane.textView.string, updated.text)
    }

    func testNativeDiffSplitLayoutPreservesPaneIdentity() async throws {
        let domain = "bailey-native-layout-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = .unified
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(
            repoRoot: "/fixture", path: "split.txt", source: .worktree,
            untracked: true, origPath: nil, backend: backend,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait { !diff.isLoading && diff.display != nil }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(window.isVisible, "Responder ownership is testable without opening a window")
        try await wait { diff.nativeSurface != nil && self.findNativeTextView(in: host) != nil }
        let surface = try XCTUnwrap(diff.nativeSurface)
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        XCTAssertEqual(editor.string, diff.newContent)

        // The worktree has one editable TextKit document independent of the
        // layout preference; changing the preference cannot replace its undo stack.
        let manager = try XCTUnwrap(editor.undoManager)
        diff.setDiffStyle(.split)
        try await wait {
            let visible = surface.subviews.compactMap { $0 as? DiffCodePaneView }
                .filter { !$0.isHidden }
            return visible.count == 2 && visible.filter { $0.textView.isEditable }.count == 1
        }
        XCTAssertTrue(findNativeTextView(in: surface, editable: true) === editor)
        let baseline = try XCTUnwrap(surface.subviews.compactMap { $0 as? DiffCodePaneView }
            .first { !$0.isHidden && !$0.textView.isEditable }).textView
        XCTAssertTrue(window.makeFirstResponder(baseline))
        XCTAssertTrue(window.firstResponder === baseline)
        XCTAssertFalse(baseline.undoManager === manager)
        XCTAssertFalse(baseline.delegate?.undoManager?(for: baseline) === manager)
        diff.setDiffStyle(.unified)
        XCTAssertTrue(findNativeTextView(in: surface, editable: true) === editor)
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(editor.undoManager === manager)
        XCTAssertTrue(editor.delegate?.undoManager?(for: editor) === manager,
                      "The focused editor must still supply its document's manager to AppKit")
    }

    func testSplitDiffSynchronizesHorizontalAndVerticalScrolling() async throws {
        let settings = AppSettings.shared
        let previousWrapMode = settings.editorWrapMode
        settings.editorWrapMode = .off
        defer { settings.editorWrapMode = previousWrapMode }
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("wide.txt")
        let oldText = ([String(repeating: "a", count: 200)]
            + (0..<150).map { "before \($0)" }).joined(separator: "\n") + "\n"
        let newText = ([String(repeating: "b", count: 420)]
            + (0..<150).map { "after \($0)" }).joined(separator: "\n") + "\n"
        try Data(oldText.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "wide.txt"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data(newText.utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "wide.txt"], in: directory.path).status, 0)

        let suite = "bailey-diff-scroll-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DiffViewPreferences(defaults: defaults)
        preferences.diffStyle = .split
        let diff = DiffTab(
            repoRoot: directory.path, path: "wide.txt", source: .staged,
            untracked: false, origPath: nil, backend: LocalWorkspaceBackend.shared,
            workspaceIdentity: nil, preferences: preferences
        )
        try await wait { !diff.isLoading && diff.display != nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 430),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.contentView = host
        window.orderFront(nil)

        try await wait {
            host.layoutSubtreeIfNeeded()
            guard let surface = diff.nativeSurface else { return false }
            surface.layoutSubtreeIfNeeded()
            let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
            guard panes.count == 2 else { return false }
            return panes.allSatisfy { pane in
                pane.layoutSubtreeIfNeeded()
                return (pane.scrollView.documentView?.frame.width ?? 0)
                    > pane.scrollView.contentView.bounds.width + 300
            }
        }
        let surface = try XCTUnwrap(diff.nativeSurface)
        let panes = surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }
        let left = try XCTUnwrap(panes.first)
        let right = try XCTUnwrap(panes.last)
        XCTAssertFalse(left === right)

        let leftClip = left.scrollView.contentView
        let rightClip = right.scrollView.contentView
        leftClip.scroll(to: NSPoint(x: 120, y: 60))
        left.scrollView.reflectScrolledClipView(leftClip)
        XCTAssertEqual(leftClip.bounds.origin.x, 120, accuracy: 1)
        XCTAssertEqual(rightClip.bounds.origin.x, leftClip.bounds.origin.x, accuracy: 1)
        XCTAssertEqual(rightClip.bounds.origin.y, leftClip.bounds.origin.y, accuracy: 1)

        rightClip.scroll(to: NSPoint(x: 240, y: 100))
        right.scrollView.reflectScrolledClipView(rightClip)
        XCTAssertEqual(rightClip.bounds.origin.x, 240, accuracy: 1)
        XCTAssertEqual(leftClip.bounds.origin.x, rightClip.bounds.origin.x, accuracy: 1)
        XCTAssertEqual(leftClip.bounds.origin.y, rightClip.bounds.origin.y, accuracy: 1)

        // A longer right-hand line can scroll farther without being pulled
        // back by the shorter left-hand document.
        let leftEnd = (left.scrollView.documentView?.frame.width ?? 0) - leftClip.bounds.width
        let rightEnd = (right.scrollView.documentView?.frame.width ?? 0) - rightClip.bounds.width
        XCTAssertGreaterThan(rightEnd, leftEnd + 200)
        rightClip.scroll(to: NSPoint(x: leftEnd + 120, y: 100))
        right.scrollView.reflectScrolledClipView(rightClip)
        XCTAssertEqual(leftClip.bounds.origin.x, leftEnd, accuracy: 2)
        XCTAssertEqual(rightClip.bounds.origin.x, leftEnd + 120, accuracy: 2)

        diff.setDiffStyle(.unified)
        try await wait { surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }.count == 1 }
        diff.setDiffStyle(.split)
        try await wait { surface.subviews.compactMap { $0 as? DiffCodePaneView }.filter { !$0.isHidden }.count == 2 }
        XCTAssertEqual(leftClip.bounds.origin.x, leftEnd, accuracy: 2)
        XCTAssertEqual(rightClip.bounds.origin.x, leftEnd + 120, accuracy: 2)
        leftClip.scroll(to: NSPoint(x: 30, y: 0))
        left.scrollView.reflectScrolledClipView(leftClip)
        XCTAssertEqual(rightClip.bounds.origin.x, 30, accuracy: 1)
    }

    func testReadInFlightCannotReplaceEditingOrDisconnectedContent() async throws {
        let domain = "bailey-native-stale-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "stale.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend,
                           workspaceIdentity: "ssh:fixture", preferences: preferences)
        try await wait { !diff.isLoading }
        let baseline = diff.newContent
        await backend.pauseOneRead()
        diff.reload()
        try await wait { await backend.reading }
        try replaceNativeDiffText(diff, with: "editing during read")
        await backend.finishRead(with: Data("stale result".utf8))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(diff.isDirty)
        XCTAssertEqual(diff.newContent, baseline)

        XCTAssertFalse(diff.isLoading, "Invalidated read must release its loading state")

        try replaceNativeDiffText(diff, with: baseline)
        XCTAssertEqual(Data(diff.editedNewContent.utf8), Data(baseline.utf8))
        XCTAssertFalse(diff.isDirty)
        await backend.pauseOneRead()
        diff.reload()
        try await wait { await backend.reading }
        let project = Project(customDirectory: "/fixture/disconnected", layout: .init())
        diff.reevaluateWorkspace(in: project)
        await backend.finishRead(with: Data("outdated before outage".utf8))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNotNil(diff.readOnlyReason)
        XCTAssertEqual(diff.newContent, baseline)
        XCTAssertFalse(diff.isEditableNow)
        XCTAssertFalse(diff.isLoading, "Disconnect must release the invalidated read")
    }

    func testGitReloadUpdatesCleanMountedEditSurfaceWithoutLosingDirtyText() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("reload.txt")
        try Data("before\n".utf8).write(to: file)
        let domain = "bailey-git-reload-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let diff = DiffTab(repoRoot: directory.path, path: "reload.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { !diff.isLoading && diff.isEditable }
        let window = NSWindow(contentRect: .init(x: -1200, y: -1200, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: DiffViewerView(diff: diff))
        window.orderFront(nil)
        try await wait { self.findNativeTextView(in: window.contentView!, editable: true) != nil }
        let editor = try XCTUnwrap(findNativeTextView(in: window.contentView!, editable: true))
        let undo = try XCTUnwrap(editor.undoManager)
        editor.insertText("saved ", replacementRange: NSRange(location: 0, length: 0))
        editor.breakUndoCoalescing()
        try await wait { diff.isDirty }
        XCTAssertTrue(undo.canUndo)
        await diff.save()
        try await wait { !diff.isDirty && !diff.isLoading }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "saved before\n")
        XCTAssertTrue(undo.canUndo, "An identical accepted save must keep native Undo")
        try Data("after Git\n".utf8).write(to: file)
        diff.reload()
        try await wait {
            !diff.isLoading && diff.canPresentNativeContent && editor.string == "after Git\n"
                && self.findNativeTextView(in: window.contentView!, editable: true) === editor
        }
        XCTAssertTrue(findNativeTextView(in: window.contentView!, editable: true) === editor)
        XCTAssertFalse(undo.canUndo, "Accepting different content invalidates the previous document's ranges")
        XCTAssertFalse(undo.canRedo)
        editor.insertText("draft ", replacementRange: .init(location: 0, length: 0))
        editor.breakUndoCoalescing()
        XCTAssertTrue(undo.canUndo)
        XCTAssertTrue(NSApp.sendAction(#selector(UndoManager.undo), to: undo, from: nil))
        XCTAssertEqual(editor.string, "after Git\n")
        XCTAssertFalse(undo.canUndo, "No older generation may remain below the current edit")
        XCTAssertTrue(NSApp.sendAction(#selector(UndoManager.redo), to: undo, from: nil))
        try await wait { diff.isDirty }
        try Data("external\n".utf8).write(to: file)
        diff.reload()
        XCTAssertEqual(editor.string, "draft after Git\n")
        XCTAssertTrue(diff.isDirty)
    }

    func testNativeDiffEditUndoScrollSaveAndReparent() async throws {
        let directory = try repository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("editor.txt")
        let original = (0..<180).map { "line \($0) 中文😀\n" }.joined()
        try Data(original.utf8).write(to: file)
        let domain = "bailey-native-diff-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let diff = DiffTab(repoRoot: directory.path, path: "editor.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil, preferences: preferences)
        try await wait { !diff.isLoading && diff.isEditable && diff.display != nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = container
        var host: NSHostingView<DiffViewerView>?
        func mount() {
            let root = NSHostingView(rootView: DiffViewerView(diff: diff))
            root.frame = container.bounds
            host = root
            container.addSubview(root)
            window.orderFront(nil)
            root.layoutSubtreeIfNeeded()
        }
        mount()
        try await wait { diff.nativeSurface != nil && self.findNativeTextView(in: container, editable: true) != nil }
        let surface = try XCTUnwrap(diff.nativeSurface)
        let editor = try XCTUnwrap(findNativeTextView(in: surface, editable: true))
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        editor.insertText("E", replacementRange: NSRange(location: 0, length: 0))
        try await wait { diff.isDirty }
        XCTAssertEqual(editor.string, "E" + original)
        // Keep the native insertion point inside the viewport before
        // checking that reparenting preserves the reader's scroll offset.
        editor.setSelectedRange(NSRange(
            location: (editor.string as NSString).range(of: "line 45").location,
            length: 0
        ))
        let scroll = try XCTUnwrap(editor.enclosingScrollView)
        scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 700))
        scroll.reflectScrolledClipView(scroll.contentView)
        let previousOffset = scroll.contentView.bounds.origin
        XCTAssertGreaterThan(previousOffset.y, 0)
        let undoManager = try XCTUnwrap(editor.undoManager)
        XCTAssertTrue(undoManager.canUndo)
        let routedUndo = try XCTUnwrap(editor.delegate?.undoManager?(for: editor),
                                       "Native edits exist, but AppKit also needs the editor's Undo delegate")
        XCTAssertTrue(routedUndo === undoManager)

        host?.removeFromSuperview()
        host = nil
        mount()
        try await wait { self.findNativeTextView(in: container, editable: true) === editor }
        XCTAssertTrue(diff.nativeSurface === surface)
        XCTAssertTrue(findNativeTextView(in: container, editable: true) === editor)
        XCTAssertEqual(scroll.contentView.bounds.origin, previousOffset,
                       "Reparent scroll: editor=\(editor.frame), clip=\(scroll.contentView.bounds), doc=\(String(describing: scroll.documentView?.frame))")
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(editor.delegate?.undoManager?(for: editor) === routedUndo)
        XCTAssertTrue(routedUndo.canUndo)
        routedUndo.undo()
        try await wait { !diff.isDirty }
        XCTAssertEqual(editor.string, original)
        routedUndo.redo()
        try await wait { diff.isDirty }
        XCTAssertEqual(editor.string, "E" + original)
        await diff.save()
        XCTAssertFalse(diff.isDirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "E" + original)

        // Save completion must update the comparison without replacing the editor.
        try await wait { diff.newContent == "E" + original && diff.display != nil }
        XCTAssertEqual(diff.newContent, "E" + original)
        host?.removeFromSuperview()
    }

    func testDirectWorktreeEditingDiscardsInFlightReadAndKeepsSharedPreferences() async throws {
        let domain = "bailey-diff-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = DiffViewPreferences(defaults: defaults)
        let backend = DiffWorkspaceFixture()
        let diff = DiffTab(repoRoot: "/fixture", path: "editing.txt", source: .worktree,
                           untracked: true, origPath: nil, backend: backend, workspaceIdentity: nil,
                           preferences: preferences)
        try await wait { !diff.isLoading }
        let baseline = diff.newContent
        await backend.pauseOneRead()
        diff.reload()
        try await wait { await backend.reading }
        XCTAssertTrue(diff.preferences === preferences)
        XCTAssertTrue(diff.isEditing, "A regular worktree is directly editable")
        try replaceNativeDiffText(diff, with: "current buffer")
        XCTAssertTrue(diff.isDirty)
        await backend.finishRead(with: Data("stale before editor appeared".utf8))
        try await wait { !diff.isLoading }
        XCTAssertEqual(diff.newContent, baseline)
        XCTAssertEqual(diff.editedNewContent, "current buffer")
        diff.reload()
        XCTAssertEqual(diff.newContent, baseline)
        XCTAssertTrue(diff.isDirty)
        diff.setDiffStyle(.split)
        XCTAssertEqual(defaults.string(forKey: "diffView.layout"), "split")
    }
}

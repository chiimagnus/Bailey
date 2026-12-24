import AppKit
import ApplicationServices
import CoreServices
import Darwin
import Foundation
import Observation
import SwiftUI
import Synchronization
import XCTest
@testable import Bailey

private actor CountingFileBackend: WorkspaceBackend {
    private(set) var requests: [String: Int] = [:]
    private(set) var lastBatch: [String]?
    private var unavailable = false
    private var delayedPath: String?
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var awaitingDirectory = false
    private var delayedStatPath: String?
    private var statGate: CheckedContinuation<Void, Never>?
    private(set) var awaitingStat = false
    private let base = LocalWorkspaceBackend.shared
    private let followsSymlinkStat: Bool
    private var beforeCopy: (@Sendable () throws -> Void)?

    init(followsSymlinkStat: Bool = false) { self.followsSymlinkStat = followsSymlinkStat }

    func onNextCopy(_ action: @escaping @Sendable () throws -> Void) { beforeCopy = action }

    func setUnavailable(_ value: Bool) { unavailable = value }
    func delay(_ path: String) { delayedPath = path }
    func delayStat(_ path: String) { delayedStatPath = path }
    func releaseStat() {
        statGate?.resume()
        statGate = nil
        awaitingStat = false
    }
    func release() {
        gate?.resume()
        gate = nil
        awaitingDirectory = false
    }
    func list(directory: String) async throws -> [WorkspaceEntry] {
        requests[directory, default: 0] += 1
        if delayedPath == directory {
            delayedPath = nil
            awaitingDirectory = true
            await withCheckedContinuation { gate = $0 }
        }
        if unavailable { throw WorkspaceError.timedOut }
        return try await base.list(directory: directory)
    }
    func list(directories: [String]) async -> [String: [WorkspaceEntry]] {
        lastBatch = directories
        var result: [String: [WorkspaceEntry]] = [:]
        for directory in directories {
            result[directory] = try? await list(directory: directory)
        }
        return result
    }
    func stat(path: String) async throws -> WorkspaceStat? {
        if delayedStatPath == path {
            delayedStatPath = nil
            awaitingStat = true
            await withCheckedContinuation { statGate = $0 }
        }
        let stat = try await base.stat(path: path)
        guard followsSymlinkStat, stat?.isSymlink == true,
              let resolved = try await base.stat(path: LocalPathScope.physicalPath(path)) else { return stat }
        return WorkspaceStat(isRegular: resolved.isRegular, isDirectory: resolved.isDirectory,
                             isSymlink: true, size: resolved.size, mtime: resolved.mtime)
    }
    func readSymlinkDestination(path: String) async throws -> String? { try await base.readSymlinkDestination(path: path) }
    func read(path: String, maxBytes: Int) async throws -> Data { try await base.read(path: path, maxBytes: maxBytes) }
    func write(path: String, data: Data) async throws { try await base.write(path: path, data: data) }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        try await base.write(path: path, data: data, ifUnchanged: version)
    }
    func createFile(path: String) async throws { try await base.createFile(path: path) }
    func createDirectory(path: String) async throws { try await base.createDirectory(path: path) }
    func copy(from: String, to: String) async throws {
        if let hook = beforeCopy {
            beforeCopy = nil
            try hook()
        }
        try await base.copy(from: from, to: to)
    }
    func rename(from: String, to: String) async throws { try await base.rename(from: from, to: to) }
    func delete(paths: [String]) async throws { try await base.delete(paths: paths) }
    func run(argv: [String], cwd: String?, env: [String: String]?, stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        if followsSymlinkStat, argv.first == "realpath", let path = argv.last {
            return WorkspaceRunResult(status: 0, stdout: Data((LocalPathScope.physicalPath(path) + "\n").utf8),
                                      stderr: Data())
        }
        let command = argv.first == "pwd" ? ["/bin/pwd"] + argv.dropFirst() : argv
        return try await base.run(argv: command, cwd: cwd, env: env, stdin: stdin, timeout: timeout)
    }
}

@MainActor
class FileTreeFixture: XCTestCase {
    fileprivate func waitForCondition(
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

    // These capacity fixtures need real, distinct empty files, not repeated
    // Foundation URL resolution and attribute handling for each creation.
    fileprivate func createEmptyFiles(in directory: URL, count: Int,
                                      named name: (Int) -> String) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                          userInfo: [NSFilePathErrorKey: directory.path])
        }
        defer { close(fd) }
        for index in 0..<count {
            let filename = name(index)
            let child = openat(fd, filename, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o666))
            guard child >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                              userInfo: [NSFilePathErrorKey: directory.appendingPathComponent(filename).path])
            }
            close(child)
        }
    }

    fileprivate var fixture: URL!
    fileprivate let backend = LocalWorkspaceBackend.shared

    override func setUpWithError() throws {
        fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixture)
    }
}

@MainActor
final class FileTreeWatcherLifetimeTests: FileTreeFixture {
    private let watcherMember = UUID()

    func testLocalFileEventsRefreshRealDiskChangesWithoutIdleListing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: backend)

        let file = root.appendingPathComponent("外部 文件.swift")
        try Data("hello".utf8).write(to: file)
        try await waitForCondition("External create must update the tree without a polling call") {
            tree.items.contains { $0.path == file.path }
        }
        let createdRevision = tree.contentRevision
        let createdReadCount = await backend.requests[root.path, default: 0]
        try await Task.sleep(for: .seconds(10.2))
        let idleReadCount = await backend.requests[root.path, default: 0]
        // FSEvents may finish delivering the earlier create as extra directory events.
        // A two-second polling loop would issue at least five reads in this interval.
        XCTAssertLessThan(idleReadCount - createdReadCount, 3,
                          "Idle local Files must not periodically query directories")

        try FileManager.default.removeItem(at: file)
        try await waitForCondition("External delete must remove the real disk entry") {
            !tree.items.contains { $0.path == file.path }
        }
        XCTAssertGreaterThan(tree.contentRevision, createdRevision)
    }

    func testNativeLocalWatcherRecoversAfterRootMoveWhenReopened() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("working")
        let moved = base.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let original = root.appendingPathComponent("original.swift")
        try Data().write(to: original)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(tree.items.contains { $0.path == original.path })
        try FileManager.default.moveItem(at: root, to: moved)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertTrue(tree.items.contains { $0.path == original.path },
                      "A vanished root must not erase the previous verified snapshot")

        tree.setLocalFileEventsEnabled(false, member: watcherMember)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let replacement = root.appendingPathComponent("replacement.swift")
        try Data().write(to: replacement)
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(tree.items.contains { $0.path == replacement.path },
                      "Reopening Files must reconcile the recreated root")
        XCTAssertFalse(tree.items.contains { $0.path == original.path },
                       "The moved-away root cannot override the replacement")
        tree.setLocalFileEventsEnabled(false, member: watcherMember)
    }

    func testNativeLocalWatcherReleasesOnDisableAndRootSwitch() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        await tree.sync(root: first.path, backend: backend)
        await tree.sync(root: second.path, backend: backend)

        let old = first.appendingPathComponent("old.swift")
        let current = second.appendingPathComponent("current.swift")
        try Data().write(to: old)
        try Data().write(to: current)
        try await waitForCondition("Only the new root must follow external changes") {
            tree.items.contains { $0.path == current.path }
        }
        XCTAssertFalse(tree.items.contains { $0.path == old.path })
        tree.setLocalFileEventsEnabled(false, member: watcherMember)
        let stopped = second.appendingPathComponent("stopped.swift")
        try Data().write(to: stopped)
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertFalse(tree.items.contains { $0.path == stopped.path },
                       "A hidden Files panel must release its watcher")
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        await tree.sync(root: second.path, backend: backend)
        XCTAssertTrue(tree.items.contains { $0.path == stopped.path },
                      "Reactivation must reconcile changes missed while hidden")
        tree.setLocalFileEventsEnabled(false, member: watcherMember)
    }

    func testSeparateFileEventsConsumersKeepOneWatcherAliveUntilLastUnsubscribes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = FileTreeModel()
        let filesPanel = UUID()
        let palette = UUID()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        tree.setLocalFileEventsEnabled(true, member: filesPanel)
        tree.setLocalFileEventsEnabled(true, member: palette)
        defer {
            tree.setLocalFileEventsEnabled(false, member: filesPanel)
            tree.setLocalFileEventsEnabled(false, member: palette)
        }

        tree.setLocalFileEventsEnabled(false, member: filesPanel)
        let created = root.appendingPathComponent("palette-only.swift")
        try Data("changed".utf8).write(to: created)
        try await waitForCondition("Palette must retain file notifications after Files closes") {
            tree.items.contains { $0.path == created.path }
        }
        XCTAssertTrue(ProjectFileIndex.load(in: root.path).contains { $0.absolutePath == created.path })

        tree.setLocalFileEventsEnabled(false, member: palette)
        let invisible = root.appendingPathComponent("after-palette-closes.swift")
        try Data("new".utf8).write(to: invisible)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(tree.items.contains { $0.path == invisible.path },
                       "A hidden Files tree without a palette must not keep polling or watching")
    }
}

@MainActor
final class FileTreeSymlinkEventTests: FileTreeFixture {
    private let watcherMember = UUID()

    func testNativeLocalWatcherObservesAtomicRetargetOfSymlinkedProjectRoot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        let linkParent = base.appendingPathComponent("links")
        let alias = linkParent.appendingPathComponent("project-link")
        let staged = linkParent.appendingPathComponent("staged-link")
        try FileManager.default.createDirectory(at: linkParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("old".utf8).write(to: first.appendingPathComponent("old.swift"))
        try Data("new".utf8).write(to: second.appendingPathComponent("new.swift"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
        let tree = FileTreeModel()
        let backend = CountingFileBackend()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: alias.path, backend: backend)
        XCTAssertTrue(tree.items.contains { $0.path == alias.appendingPathComponent("old.swift").path })
        XCTAssertFalse(tree.items.contains { $0.path == alias.appendingPathComponent("new.swift").path })

        // Changing only the link's inode cannot generate an event inside its
        // previously resolved target. The watcher must also observe that link.
        try FileManager.default.createSymbolicLink(at: staged, withDestinationURL: second)
        let renamed = staged.path.withCString { source in
            alias.path.withCString { destination in Darwin.rename(source, destination) }
        }
        XCTAssertEqual(renamed, 0)
        try await waitForCondition("Replacing a symlinked root must refresh to the new physical target") {
            tree.items.contains { $0.path == alias.appendingPathComponent("new.swift").path }
                && !tree.items.contains { $0.path == alias.appendingPathComponent("old.swift").path }
        }
        XCTAssertEqual(try String(contentsOf: alias.appendingPathComponent("new.swift"), encoding: .utf8),
                       "new")
        let oldOnly = first.appendingPathComponent("old-target.swift")
        _ = try await nativeCreation(of: oldOnly, in: first)
        XCTAssertFalse(tree.items.contains { $0.path == alias.appendingPathComponent(oldOnly.lastPathComponent).path })

        let rebound = second.appendingPathComponent("after-rebinding.swift")
        _ = try await nativeCreation(of: rebound, in: second)
        try await waitForCondition("After retargeting, the watcher must follow the new physical root") {
            tree.items.contains { $0.path == alias.appendingPathComponent(rebound.lastPathComponent).path }
        }

        tree.setLocalFileEventsEnabled(false, member: watcherMember)
        let hidden = second.appendingPathComponent("while-hidden.swift")
        _ = try await nativeCreation(of: hidden, in: second)
        XCTAssertFalse(tree.items.contains { $0.path == alias.appendingPathComponent(hidden.lastPathComponent).path },
                       "A hidden symlinked root must release its parent watcher")
    }

    func testNativeUnrelatedSiblingAndOldTargetEventsDoNotRescanSymlinkedFiles() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let parent = base.appendingPathComponent("links")
        let old = base.appendingPathComponent("old")
        let current = base.appendingPathComponent("current")
        defer { try? FileManager.default.removeItem(at: base) }
        for directory in [parent, old, current] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let alias = parent.appendingPathComponent("project-link")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: current)
        try Data().write(to: current.appendingPathComponent("retained.swift"))
        let roots = GitFileEventWatcher.paths(root: alias.path, gitDirectory: nil, worktrees: [parent.path])
        XCTAssertEqual(Set(roots), Set([parent, current].map { LocalPathScope.physicalPath($0.path) }))

        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: alias.path, backend: backend)
        let rows = tree.items
        XCTAssertEqual(rows.map(\.path), [alias.appendingPathComponent("retained.swift").path])
        let revision = tree.contentRevision
        let before = await backend.requests

        // The real events belong to other scopes. Evaluate only their batch,
        // without asynchronous prior retarget or catch-up work in this model.
        for directory in [parent, old] {
            let sibling = directory.appendingPathComponent("unrelated.swift")
            let event = try await nativeCreation(of: sibling, in: directory)
            await tree.refreshForLocalEvents([event])
            let after = await backend.requests
            XCTAssertEqual(after, before, event.path)
            XCTAssertEqual(tree.items, rows)
            XCTAssertEqual(tree.contentRevision, revision)
        }
    }

    private func nativeCreation(of file: URL, in directory: URL) async throws -> GitFileEventWatcher.Event {
        let root = LocalPathScope.physicalPath(directory.path)
        let path = (root as NSString).appendingPathComponent(file.lastPathComponent)
        let event = expectation(description: "Actual FSEvent for \(file.lastPathComponent)")
        let captured = Mutex<GitFileEventWatcher.Event?>(nil)
        let watcher = try XCTUnwrap(GitFileEventWatcher(paths: [root]) { events in
            let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)
            guard let candidate = events.first(where: { $0.path == path && $0.flags & created != 0 }) else { return }
            let first = captured.withLock {
                guard $0 == nil else { return false }
                $0 = candidate
                return true
            }
            if first { event.fulfill() }
        })
        defer { withExtendedLifetime(watcher) {} }
        try Data().write(to: file)
        await fulfillment(of: [event], timeout: 3)
        return try XCTUnwrap(captured.withLock { $0 })
    }

    func testTopLevelRootSymlinksNeverWatchFilesystemRootRecursively() throws {
        for path in ["/tmp", "/var", "/etc"] {
            XCTAssertNil(FileTreeModel.watchedRootSymlinkPath(path),
                         "Top-level aliases cannot expand FSEvents to the entire filesystem")
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let actual = base.appendingPathComponent("real")
        let links = base.appendingPathComponent("links")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let alias = links.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: actual)
        let watchPath = try XCTUnwrap(FileTreeModel.watchedRootSymlinkPath(alias.path))
        XCTAssertTrue(watchPath.hasSuffix("/links/alias"))
        XCTAssertNotEqual((watchPath as NSString).deletingLastPathComponent, "/")
    }

    func testNativeAtomicReplacementOfFileByDirectorySymlinkUpdatesItsRow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let replaced = root.appendingPathComponent("replaced")
        let staged = root.appendingPathComponent("staged-link")
        try Data("original file".utf8).write(to: replaced)
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: CountingFileBackend())
        XCTAssertFalse(try XCTUnwrap(tree.items.first { $0.path == replaced.path }).isDirectory)
        try FileManager.default.createSymbolicLink(at: staged, withDestinationURL: target)
        let status = staged.path.withCString { source in
            replaced.path.withCString { destination in Darwin.rename(source, destination) }
        }
        XCTAssertEqual(status, 0)
        try await waitForCondition("Atomic replacement of a file by a directory symlink must change the row") {
            tree.items.contains { $0.path == replaced.path && $0.isDirectory }
        }
    }

    func testNativeLocalEventsFollowSymlinkedProjectRoot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let physical = base.appendingPathComponent("actual")
        let alias = base.appendingPathComponent("project-link")
        try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physical)
        defer { try? FileManager.default.removeItem(at: base) }
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: alias.path, backend: CountingFileBackend())

        let physicalFile = physical.appendingPathComponent("external.swift")
        try Data("test".utf8).write(to: physicalFile)
        let logicalFile = alias.appendingPathComponent("external.swift")
        try await waitForCondition("A symlinked project root must see its physical target") {
            tree.items.contains { $0.path == logicalFile.path }
        }
    }

    func testNativeLocalEventsRefreshExpandedExternalDirectorySymlink() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let physical = base.appendingPathComponent("outside")
        let other = base.appendingPathComponent("retargeted")
        let root = base.appendingPathComponent("project")
        let alias = root.appendingPathComponent("linked")
        let second = root.appendingPathComponent("second")
        for directory in [physical, other, root] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physical)
        try FileManager.default.createSymbolicLink(atPath: second.path, withDestinationPath: "../outside")
        let watchPaths = GitFileEventWatcher.paths(root: root.path, gitDirectory: nil, worktrees: [alias.path, second.path])
        XCTAssertEqual(Set(watchPaths), Set([root.path, physical.path].map(LocalPathScope.physicalPath)))
        XCTAssertEqual(watchPaths.count, 2, "The aliases share a single physical watcher target")

        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: CountingFileBackend())
        for link in [alias, second] {
            let row = try XCTUnwrap(tree.visibleItem(at: link.path))
            await tree.toggle(row)
        }
        try await Task.sleep(for: .milliseconds(800)) // Allow initial symlink setup events to drain.
        try Data().write(to: physical.appendingPathComponent("external.swift"))
        let firstFile = alias.appendingPathComponent("external.swift")
        let secondFile = second.appendingPathComponent("external.swift")
        try await waitForCondition("One physical event must refresh both independent logical rows") {
            tree.visibleItem(at: firstFile.path) != nil && tree.visibleItem(at: secondFile.path) != nil
        }

        // Change only the target of one symlink, leaving its displayed type and path fixed.
        let temporary = base.appendingPathComponent("replacement-link")
        try Data().write(to: other.appendingPathComponent("new-target.swift"))
        try FileManager.default.createSymbolicLink(at: temporary, withDestinationURL: other)
        let status = temporary.path.withCString { source in
            alias.path.withCString { destination in Darwin.rename(source, destination) }
        }
        XCTAssertEqual(status, 0)
        try await waitForCondition("Retarget changes the expanded alias, not the other view of the old target") {
            tree.visibleItem(at: alias.appendingPathComponent("new-target.swift").path) != nil
                && tree.visibleItem(at: firstFile.path) == nil && tree.visibleItem(at: secondFile.path) != nil
        }
        try Data().write(to: other.appendingPathComponent("after-retarget.swift"))
        try await waitForCondition("A new external event follows the retargeted path") {
            tree.visibleItem(at: alias.appendingPathComponent("after-retarget.swift").path) != nil
                && tree.visibleItem(at: second.appendingPathComponent("after-retarget.swift").path) == nil
        }
    }

    func testNativeLocalEventsRefreshCompressedExternalDirectorySymlink() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("project")
        let outside = base.appendingPathComponent("outside")
        let nested = outside.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appendingPathComponent("a.swift"))
        try Data().write(to: nested.appendingPathComponent("b.swift"))
        let alias = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: base) }

        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: CountingFileBackend())
        let collapsed = try XCTUnwrap(tree.items.first { $0.path == alias.path })
        XCTAssertEqual(collapsed.displayName, "linked")
        await tree.toggle(collapsed)
        let child = try XCTUnwrap(tree.items.first {
            $0.path == alias.appendingPathComponent("child").path
        })
        XCTAssertEqual(child.displayName, "child")
        await tree.toggle(child)
        let compacted = try XCTUnwrap(tree.items.first)
        XCTAssertEqual(compacted.path, child.path)
        XCTAssertEqual(compacted.displayName, "linked / child")
        let marker = String(localized: "Symbolic Link", table: "Sidebar")
        XCTAssertEqual(compacted.accessibilityLabel, "linked, " + marker + " / child")
        XCTAssertTrue(tree.hasVisibleDirectorySymlinks,
                      "Compacted symlink paths must preserve Windows fallback polling")
        try await Task.sleep(for: .milliseconds(800))

        try Data().write(to: outside.appendingPathComponent("new.txt"))
        try await waitForCondition("A collapsed external symlink must refresh its compacted row") {
            tree.items.contains { $0.path == alias.path && $0.displayName == "linked" }
        }
    }
}

@MainActor
final class FileTreeNativeEventTests: FileTreeFixture {
    private let watcherMember = UUID()

    func testNativeLocalEventsSupportUnicodeAndNewlineFileNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString + "-中文 café"
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: CountingFileBackend())

        for name in ["e\u{301} filename.swift", "line\nwrapped.swift"] {
            let file = root.appendingPathComponent(name)
            try Data().write(to: file)
            try await waitForCondition("FSEvents must refresh a path with canonical Unicode or newlines") {
                tree.items.contains { $0.path == file.path }
            }
            try FileManager.default.removeItem(at: file)
            try await waitForCondition("Deleting unusual names must remove their displayed rows") {
                !tree.items.contains { $0.path == file.path }
            }
        }
    }

    func testNativeLocalEventsTrackMoveAcrossExpandedDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = left.appendingPathComponent("before.swift")
        let moved = right.appendingPathComponent("after.swift")
        try Data("moved".utf8).write(to: old)
        let tree = FileTreeModel()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: CountingFileBackend())
        for directory in [left.path, right.path] {
            await tree.toggle(try XCTUnwrap(tree.items.first { $0.path == directory }))
        }
        try FileManager.default.moveItem(at: old, to: moved)
        try await waitForCondition("External move must refresh source and destination") {
            tree.items.contains { $0.path == moved.path }
                && !tree.items.contains { $0.path == old.path }
        }
    }

    func testNativeLocalEventsCoalesceBurstAndConvergeToDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = FileTreeModel()
        let backend = CountingFileBackend()
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: backend)
        for index in 0..<160 {
            try Data().write(to: root.appendingPathComponent("burst-\(index).txt"))
        }
        try await waitForCondition("A burst must converge to the real directory contents") {
            tree.items.filter { $0.name.hasPrefix("burst-") }.count == 160
        }
        let reads = await backend.requests[root.path, default: 0]
        XCTAssertLessThan(reads, 30, "One burst must not read the directory per FSEvent")
    }

    func testTemporaryMetadataPathFollowsNativeRenameAndDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let metadata = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = metadata.appendingPathComponent("before.swift")
        let moved = metadata.appendingPathComponent("after.swift")
        let sibling = metadata.appendingPathComponent("hidden.swift")
        try Data("source".utf8).write(to: old)
        try Data("other".utf8).write(to: sibling)
        let backend = CountingFileBackend()
        let settings = AppSettings(configURL: root.appendingPathComponent("test.toml"))
        let context = PanelContext(identity: .init(project: UUID(), workspace: nil, directory: root.path),
                                   backend: backend)
        let tree = FileTreeModel(settings: settings)
        tree.setLocalFileEventsEnabled(true, member: watcherMember)
        defer { tree.setLocalFileEventsEnabled(false, member: watcherMember) }
        await tree.sync(root: root.path, backend: backend, panelIdentity: context.identity,
                        displayedFiles: [old.path])
        let opened = await tree.revealFile(old.path, automatically: true)
        XCTAssertTrue(opened)
        XCTAssertFalse(tree.items.contains { $0.path == sibling.path })

        try FileManager.default.moveItem(at: old, to: moved)
        try await waitForCondition("The original excluded row must disappear on a real metadata rename") {
            !tree.items.contains { $0.path == old.path }
        }
        XCTAssertFalse(tree.items.contains { $0.path == moved.path })
        await tree.updateDisplayedFiles([moved.path], in: context)
        XCTAssertTrue(tree.items.contains { $0.path == moved.path })
        try FileManager.default.removeItem(at: moved)
        try await waitForCondition("Deletion must drop even a path still listed as displayed") {
            !tree.items.contains { $0.path == metadata.path }
        }
        XCTAssertFalse(tree.items.contains { $0.path == sibling.path })
    }
}

@MainActor
final class FileTreeEventRecoveryTests: FileTreeFixture {
    func testContentOnlyLocalFileEventDoesNotEnumerateUnchangedParent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("content.swift")
        try Data("initial".utf8).write(to: file)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let oldRows = tree.items
        let oldRevision = tree.contentRevision
        let before = await backend.requests[root.path, default: 0]
        try Data("edited".utf8).write(to: file)
        await tree.refreshForLocalEvents([
            .init(path: file.path, flags: UInt32(
                kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile
            ))
        ])
        let after = await backend.requests[root.path, default: 0]
        XCTAssertEqual(after, before, "File bytes changed, but its parent's filename listing did not")
        XCTAssertEqual(tree.items, oldRows)
        XCTAssertEqual(tree.contentRevision, oldRevision)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "edited")
    }

    func testMustScanSubDirsWithoutRenameFlagDetectsMovedDirectoryFromParent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let old = root.appendingPathComponent("old")
        let renamed = root.appendingPathComponent("renamed")
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: old.appendingPathComponent("inside.swift"))
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(tree.items.contains { $0.path == old.path })

        try FileManager.default.moveItem(at: old, to: renamed)
        await tree.refreshForLocalEvents([
            .init(path: old.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        ])
        XCTAssertTrue(tree.items.contains { $0.path == renamed.path },
                      "A missing event batch must re-read the moved directory's parent")
        XCTAssertFalse(tree.items.contains { $0.path == old.path })
    }

    func testMustScanSubDirsRescansLoadedSubtreeWithoutQueryingSiblings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let branch = root.appendingPathComponent("branch")
        let nested = branch.appendingPathComponent("nested")
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: nested.appendingPathComponent("one.swift"))
        try Data().write(to: nested.appendingPathComponent("two.swift"))
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let branchRow = try XCTUnwrap(tree.items.first { $0.path == branch.path })
        await tree.toggle(branchRow)
        let nestedRow = try XCTUnwrap(tree.items.first { $0.path == nested.path })
        await tree.toggle(nestedRow)
        let siblingRow = try XCTUnwrap(tree.items.first { $0.path == other.path })
        await tree.toggle(siblingRow)
        let loaded = await backend.requests
        XCTAssertNotNil(loaded[nested.path])
        XCTAssertNotNil(loaded[other.path])

        try Data().write(to: branch.appendingPathComponent("new.swift"))
        await tree.refreshForLocalEvents([
            .init(path: branch.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        ])
        XCTAssertTrue(tree.items.contains { $0.path == branch.path },
                      "Subtree rescan must reproject a formerly compressed directory")
        let after = await backend.requests
        XCTAssertGreaterThan(after[branch.path, default: 0], loaded[branch.path, default: 0])
        XCTAssertGreaterThan(after[nested.path, default: 0], loaded[nested.path, default: 0])
        XCTAssertEqual(after[other.path], loaded[other.path],
                       "MustScanSubDirs must not requery an unaffected sibling")
        XCTAssertGreaterThan(after[root.path, default: 0], loaded[root.path, default: 0],
                             "A lost event may also hide the moved directory's old name")
    }

    func testLocalFileEventsRefreshOnlyAffectedCachedDirectoryAndRecoverDroppedEvents() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        for directory in [first.path, second.path] {
            let item = try XCTUnwrap(tree.items.first { $0.path == directory })
            await tree.toggle(item)
        }
        let firstReads = await backend.requests[first.path, default: 0]
        let secondReads = await backend.requests[second.path, default: 0]
        let rootReads = await backend.requests[root.path, default: 0]
        let newFile = first.appendingPathComponent("new.swift")
        try Data().write(to: newFile)
        await tree.refreshForLocalEvents([
            .init(path: newFile.path, flags: UInt32(kFSEventStreamEventFlagItemCreated))
        ])
        XCTAssertTrue(tree.items.contains { $0.path == newFile.path })
        let refreshedFirst = await backend.requests[first.path, default: 0]
        let untouchedSecond = await backend.requests[second.path, default: 0]
        let untouchedRoot = await backend.requests[root.path, default: 0]
        XCTAssertGreaterThan(refreshedFirst, firstReads)
        XCTAssertEqual(untouchedSecond, secondReads)
        XCTAssertEqual(untouchedRoot, rootReads)
        let revision = tree.contentRevision
        await tree.refreshForLocalEvents([
            .init(path: newFile.path, flags: UInt32(kFSEventStreamEventFlagItemCreated))
        ])
        XCTAssertEqual(tree.contentRevision, revision, "The same disk snapshot must not republish")

        let missedFile = second.appendingPathComponent("missed.swift")
        try Data().write(to: missedFile)
        await tree.refreshForLocalEvents([
            .init(path: first.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped)),
            .init(path: first.path, flags: UInt32(kFSEventStreamEventFlagItemModified))
        ])
        XCTAssertTrue(tree.items.contains { $0.path == missedFile.path },
                      "A dropped event must recheck every loaded directory")
        let recoveredReads = await backend.requests[second.path, default: 0]
        XCTAssertGreaterThan(recoveredReads, untouchedSecond)
    }

    func testLocalFileEventsRejectOldRootAndPreserveTrustworthyRowsWhenRootDisappears() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = base.appendingPathComponent("first")
        let second = base.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let oldFile = first.appendingPathComponent("old.swift")
        let currentFile = second.appendingPathComponent("current.swift")
        try Data().write(to: oldFile)
        try Data().write(to: currentFile)
        let tree = FileTreeModel()
        let backend = CountingFileBackend()
        await tree.sync(root: first.path, backend: backend)
        await tree.sync(root: second.path, backend: backend)
        await tree.refreshForLocalEvents([
            .init(path: oldFile.path, flags: UInt32(kFSEventStreamEventFlagItemRemoved))
        ])
        XCTAssertTrue(tree.items.contains { $0.path == currentFile.path })
        XCTAssertFalse(tree.items.contains { $0.path == oldFile.path })

        try FileManager.default.removeItem(at: second)
        await tree.refreshForLocalEvents([
            .init(path: second.path, flags: UInt32(kFSEventStreamEventFlagRootChanged))
        ])
        XCTAssertTrue(tree.items.contains { $0.path == currentFile.path },
                      "A missing root is not proof that a previous verified list was deleted")
    }

    func testExcludedButCachedSubtreeStructuralEventInvalidatesQuickOpen() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("project")
        let hidden = root.appendingPathComponent("hidden")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data().write(to: hidden.appendingPathComponent("before.swift"))
        defer { try? FileManager.default.removeItem(at: base) }
        let settings = AppSettings(configURL: base.appendingPathComponent("settings.toml"))
        try settings.applyFilesExclude([])
        let backend = CountingFileBackend()
        let tree = FileTreeModel(settings: settings)
        await tree.sync(root: root.path, backend: backend)
        await tree.toggle(try XCTUnwrap(tree.items.first { $0.path == hidden.path }))
        try settings.applyFilesExclude(["hidden"])
        await tree.refreshVisibility()
        XCTAssertFalse(tree.items.contains { $0.path == hidden.path })
        let revision = tree.contentRevision
        let reads = await backend.requests[hidden.path, default: 0]

        let addition = hidden.appendingPathComponent("after.swift")
        try Data().write(to: addition)
        await tree.refreshForLocalEvents([
            .init(path: addition.path, flags: UInt32(kFSEventStreamEventFlagItemCreated))
        ])
        XCTAssertGreaterThan(tree.contentRevision, revision,
                             "Files exclude cannot hide file changes from Cmd+P")
        XCTAssertFalse(tree.items.contains { $0.path == hidden.path })
        let afterReads = await backend.requests[hidden.path, default: 0]
        XCTAssertEqual(afterReads, reads, "The invisible folder must not be listed only for Cmd+P")
    }

    func testRootMustScanSubDirsInvalidatesUnloadedProjectFileIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let deep = root.appendingPathComponent("unexpanded/deep")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let initialRevision = tree.contentRevision
        let oldRows = tree.items
        let oldDeepReads = await backend.requests[deep.path, default: 0]

        let created = deep.appendingPathComponent("from-external-process.swift")
        try Data("real file".utf8).write(to: created)
        await tree.refreshForLocalEvents([
            .init(path: root.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))
        ])
        XCTAssertGreaterThan(tree.contentRevision, initialRevision,
                             "Coalesced root events must invalidate Cmd+P beyond the cached frontier")
        XCTAssertEqual(tree.items, oldRows, "A root event must not expand an unopened folder")
        let deepReads = await backend.requests[deep.path, default: 0]
        XCTAssertEqual(deepReads, oldDeepReads, "Do not enumerate deep Files folders for Cmd+P")
        XCTAssertTrue(ProjectFileIndex.load(in: root.path).contains { $0.absolutePath == created.path })
    }

    func testUnloadedSubtreeStructuralEventInvalidatesQuickOpenWithoutTreeScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let src = root.appendingPathComponent("src")
        let deep = src.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data().write(to: src.appendingPathComponent("sibling.txt"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("other"), withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let initial = tree.contentRevision
        let displayed = tree.items
        let beforeReads = await backend.requests[deep.path, default: 0]
        XCTAssertEqual(beforeReads, 0, "Unexpanded deep directories should remain unloaded")

        let newFile = deep.appendingPathComponent("outside.swift")
        try Data().write(to: newFile)
        await tree.refreshForLocalEvents([
            .init(path: newFile.path, flags: UInt32(kFSEventStreamEventFlagItemCreated))
        ])
        XCTAssertEqual(tree.items, displayed, "Unexpanded directory events must not scan the whole tree")
        let afterReads = await backend.requests[deep.path, default: 0]
        XCTAssertEqual(afterReads, beforeReads)
        XCTAssertGreaterThan(tree.contentRevision, initial,
                             "An open Cmd+P index must be invalidated for deep file additions")

        let afterCreate = tree.contentRevision
        await tree.refreshForLocalEvents([
            .init(path: newFile.path, flags: UInt32(kFSEventStreamEventFlagItemModified))
        ])
        XCTAssertEqual(tree.contentRevision, afterCreate,
                       "A content-only event must not rebuild the filename index")
    }
}

@MainActor
final class FileTreeIndexEventTests: FileTreeFixture {
    func testCoalescedExternalWorktreeGitDirectoryEventInvalidatesQuickOpen() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repository = base.appendingPathComponent("repository")
        let linked = base.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func git(_ arguments: [String], at directory: URL = repository) {
            let result = GitCommandExecution.run(arguments, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        git(["init", "-q", "-b", "main"])
        git(["config", "user.name", "BaileyTest"])
        git(["config", "user.email", "test@example.invalid"])
        git(["config", "commit.gpgsign", "false"])
        git(["commit", "--allow-empty", "-qm", "base"])
        git(["worktree", "add", "-q", "-b", "feature", linked.path])

        let gitDirectory = try XCTUnwrap(ProjectFileIndex.gitDirectory(in: linked.path))
        XCTAssertFalse(LocalPathScope.contains(gitDirectory, in: linked.path))
        let tree = FileTreeModel()
        await tree.sync(root: linked.path, backend: LocalWorkspaceBackend.shared)
        let member = UUID()
        tree.setLocalFileEventsEnabled(true, member: member)
        tree.setLocalFileIndexGitDirectory(gitDirectory)
        defer {
            tree.setLocalFileIndexGitDirectory(nil)
            tree.setLocalFileEventsEnabled(false, member: member)
        }
        let revision = tree.contentRevision
        // Under load, native FSEvents may coalesce children of an external Git
        // metadata directory into a notification for that directory itself.
        // It is not equivalent to a harmless index.lock event: the index may
        // have been atomically replaced, so Cmd+P must invalidate its listing.
        await tree.refreshForLocalEvents([
            .init(path: gitDirectory, flags: UInt32(
                kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsDir))
        ])
        XCTAssertGreaterThan(tree.contentRevision, revision,
                             "Coalesced external Git metadata must invalidate the file index")
        let afterExactDirectory = tree.contentRevision
        await tree.refreshForLocalEvents([
            .init(path: gitDirectory + "-other", flags: UInt32(
                kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsDir))
        ])
        XCTAssertEqual(tree.contentRevision, afterExactDirectory,
                       "A different worktree must not invalidate this index")
        await tree.refreshForLocalEvents([
            .init(path: (gitDirectory as NSString).deletingLastPathComponent, flags: UInt32(
                kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsDir))
        ])
        XCTAssertGreaterThan(tree.contentRevision, afterExactDirectory,
                             "A coalesced ancestor of the real index must invalidate Quick Open")
    }

    func testNativeLinkedWorktreeGitIndexOutsideProjectInvalidatesQuickOpen() async throws {
        try await assertLinkedWorktreeIndexInvalidation(changeBeforeSubscription: false)
    }

    func testLinkedWorktreeIndexChangeBeforeSubscriptionInvalidatesQuickOpen() async throws {
        try await assertLinkedWorktreeIndexInvalidation(changeBeforeSubscription: true)
    }

    private func assertLinkedWorktreeIndexInvalidation(changeBeforeSubscription: Bool) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repository = base.appendingPathComponent("repository")
        let linked = base.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        XCTAssertEqual(GitCommandExecution.run(["init", "-q", "-b", "main"], in: repository.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["config", "user.name", "BaileyTest"], in: repository.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["config", "user.email", "test@example.invalid"], in: repository.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["config", "commit.gpgsign", "false"], in: repository.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["config", "core.hooksPath", "/dev/null"], in: repository.path).status, 0)
        try Data("seed".utf8).write(to: repository.appendingPathComponent("seed.txt"))
        XCTAssertEqual(GitCommandExecution.run(["add", "seed.txt"], in: repository.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "fixture"], in: repository.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(
            ["worktree", "add", "-q", "-b", "feature", linked.path], in: repository.path
        ).status, 0)
        let ignored = linked.appendingPathComponent("untracked.tmp")
        try Data("*.tmp\n".utf8).write(to: linked.appendingPathComponent(".gitignore"))
        try Data("linked bytes".utf8).write(to: ignored)
        let tree = FileTreeModel()
        await tree.sync(root: linked.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertFalse(ProjectFileIndex.load(in: linked.path).contains { $0.absolutePath == ignored.path })
        let gitDirectory = try XCTUnwrap(ProjectFileIndex.gitDirectory(in: linked.path))
        XCTAssertFalse(LocalPathScope.contains(gitDirectory, in: linked.path),
                       "A linked worktree stores its index outside the visible project")
        let owner = UUID()
        if !changeBeforeSubscription { tree.setLocalFileIndexGitDirectory(gitDirectory) }
        tree.setLocalFileEventsEnabled(true, member: owner)
        defer {
            tree.setLocalFileEventsEnabled(false, member: owner)
            tree.setLocalFileIndexGitDirectory(nil)
        }
        let revision = tree.contentRevision
        let rows = tree.items
        if changeBeforeSubscription {
            // An independent observer proves the actual external index event
            // was delivered before the Files stream subscribed to that path.
            let indexEvent = expectation(description: "External Git index event delivered")
            let physical = LocalPathScope.physicalPath(gitDirectory)
            let observer = try XCTUnwrap(GitFileEventWatcher(paths: [physical], onEvents: { events in
                if events.contains(where: { $0.path == physical + "/index" || $0.path == physical }) {
                    indexEvent.fulfill()
                }
            }))
            defer { withExtendedLifetime(observer) {} }
            XCTAssertEqual(GitCommandExecution.run(["add", "-f", "untracked.tmp"], in: linked.path).status, 0)
            await fulfillment(of: [indexEvent], timeout: 3)
            XCTAssertTrue(ProjectFileIndex.load(in: linked.path).contains { $0.absolutePath == ignored.path })
            XCTAssertEqual(tree.contentRevision, revision,
                           "The checkout-only stream must not have observed the external Git index")
            tree.setLocalFileIndexGitDirectory(gitDirectory)
        } else {
            XCTAssertEqual(GitCommandExecution.run(["add", "-f", "untracked.tmp"], in: linked.path).status, 0)
        }
        try await waitForCondition(changeBeforeSubscription
            ? "Replacing the watcher must reconcile missed external index changes"
            : "Real worktree index changes must reach the single Files watcher") {
            tree.contentRevision > revision
        }
        XCTAssertEqual(tree.items, rows, "Staging a file must not change the Files rows")
        XCTAssertTrue(ProjectFileIndex.load(in: linked.path).contains { $0.absolutePath == ignored.path },
                      "An ignored file staged in a linked worktree must appear in ⌘P")
    }

    func testNativeLinkedWorktreeSharedExcludeInvalidatesQuickOpenAcrossPathAliases() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let repository = base.appendingPathComponent("repository")
        let linked = base.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func git(_ args: [String], at directory: URL = repository) {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        git(["init", "-q", "-b", "main"])
        git(["config", "user.name", "BaileyTest"])
        git(["config", "user.email", "test@example.invalid"])
        git(["config", "commit.gpgsign", "false"])
        git(["config", "core.hooksPath", "/dev/null"])
        git(["config", "core.excludesFile", "/dev/null"])
        git(["commit", "--allow-empty", "-qm", "fixture"])
        git(["worktree", "add", "-q", "-b", "feature", linked.path])
        let sharedExclude = repository.appendingPathComponent(".git/info/exclude")
        let original = Data("# Shared ignore rules\n".utf8)
        try FileManager.default.createDirectory(at: sharedExclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: sharedExclude)
        let ignored = linked.appendingPathComponent("shared-exclude.tmp")
        try Data("untracked".utf8).write(to: ignored)
        XCTAssertTrue(ProjectFileIndex.load(in: linked.path).contains { $0.absolutePath == ignored.path })

        let tree = FileTreeModel()
        await tree.sync(root: linked.path, backend: LocalWorkspaceBackend.shared)
        let gitDirectory = try XCTUnwrap(ProjectFileIndex.gitDirectory(in: linked.path))
        // Subscribe to both roots before enabling the watcher, so recovery from
        // a stream replacement cannot satisfy this native-event assertion.
        tree.setLocalFileIndexGitDirectory(gitDirectory)
        let member = UUID()
        tree.setLocalFileEventsEnabled(true, member: member)
        defer { tree.setLocalFileEventsEnabled(false, member: member) }
        let revision = tree.contentRevision
        try (original + Data("\nshared-exclude.tmp\n".utf8)).write(to: sharedExclude, options: .atomic)
        try await waitForCondition("The physical path of the shared Git exclude must invalidate the file index") {
            tree.contentRevision > revision
        }
        XCTAssertFalse(ProjectFileIndex.load(in: linked.path).contains { $0.absolutePath == ignored.path })
        XCTAssertEqual(try Data(contentsOf: ignored), Data("untracked".utf8))
    }

    func testGitIgnoreAndIndexMetadataChangesInvalidateQuickOpenWithoutTreeChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initialized = GitCommandExecution.run(["init", "-q", "-b", "main"], in: root.path)
        XCTAssertEqual(initialized.status, 0)
        let ignored = root.appendingPathComponent("ignored.tmp")
        let rules = root.appendingPathComponent(".gitignore")
        try Data().write(to: rules)
        try Data("real bytes".utf8).write(to: ignored)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertTrue(ProjectFileIndex.load(in: root.path).contains { $0.absolutePath == ignored.path })
        let initialRevision = tree.contentRevision
        let displayed = tree.items

        try Data("*.tmp\n".utf8).write(to: rules)
        await tree.refreshForLocalEvents([
            .init(path: rules.path, flags: UInt32(kFSEventStreamEventFlagItemModified))
        ])
        XCTAssertGreaterThan(tree.contentRevision, initialRevision)
        XCTAssertEqual(tree.items, displayed, "Editing .gitignore content does not add/remove Files rows")
        XCTAssertFalse(ProjectFileIndex.load(in: root.path).contains { $0.absolutePath == ignored.path })

        let ignoredRevision = tree.contentRevision
        XCTAssertEqual(GitCommandExecution.run(["add", "-f", "--", "ignored.tmp"], in: root.path).status, 0)
        let indexPath = root.appendingPathComponent(".git/index").path
        await tree.refreshForLocalEvents([
            .init(path: indexPath, flags: UInt32(kFSEventStreamEventFlagItemModified))
        ])
        XCTAssertGreaterThan(tree.contentRevision, ignoredRevision)
        XCTAssertTrue(ProjectFileIndex.load(in: root.path).contains { $0.absolutePath == ignored.path },
                      "A file staged by -f must become searchable without a directory change")

        let afterIndex = tree.contentRevision
        await tree.refreshForLocalEvents([
            .init(path: ignored.path, flags: UInt32(kFSEventStreamEventFlagItemModified)),
            .init(path: root.appendingPathComponent(".git/index.lock").path,
                  flags: UInt32(kFSEventStreamEventFlagItemCreated))
        ])
        XCTAssertEqual(tree.contentRevision, afterIndex,
                       "File bytes and temporary Git lock files are not filename-index changes")
    }
}

@MainActor
final class FileTreeTests: FileTreeFixture {
    func testReleaseLocalFileEventBurstsAtScale() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_FILES_EVENT_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BAILEY_FILES_EVENT_BENCHMARK=1 to measure event bursts")
        }
        let manager = FileManager.default
        func summary(_ measurements: [Double]) -> String {
            let sorted = measurements.sorted()
            return String(format: "%.3f/%.3f/%.3f", (sorted[14] + sorted[15]) / 2, sorted[28], sorted[29])
        }
        for capacity in [1_000, 10_000, 100_000] {
            let root = fixture.appendingPathComponent("event-content-\(capacity)")
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            try createEmptyFiles(in: root, count: capacity) { "entry-\($0).swift" }
            let backend = CountingFileBackend()
            let tree = FileTreeModel()
            let loaded = await tree.sync(root: root.path, backend: backend)
            XCTAssertTrue(loaded)
            XCTAssertEqual(tree.items.count, capacity)
            let edited = root.appendingPathComponent("entry-0.swift")
            let flags = UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
            let events = Array(repeating: GitFileEventWatcher.Event(path: edited.path, flags: flags),
                               count: capacity)
            let requests = await backend.requests
            let revision = tree.contentRevision
            var elapsed: [Double] = []
            for index in 0..<32 {
                try Data("\(index)".utf8).write(to: edited)
                let started = ProcessInfo.processInfo.systemUptime
                await tree.refreshForLocalEvents(events)
                if index >= 2 { elapsed.append((ProcessInfo.processInfo.systemUptime - started) * 1_000) }
            }
            let after = await backend.requests
            XCTAssertEqual(after, requests, "Pure file edits must not list directories")
            XCTAssertEqual(tree.contentRevision, revision, "Pure file edits must not publish a new file index")
            XCTAssertEqual(try Data(contentsOf: edited), Data("31".utf8))
            print("FILES_EVENTS content files=\(capacity) raw_events=\(events.count) read_delta=0 revision_delta=0"
                  + " wall_p50_p95_max_ms=\(summary(elapsed))")
        }

        let root = fixture.appendingPathComponent("event-rename")
        let folders = ["left", "right"].map { root.appendingPathComponent($0) }
        for folder in folders {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try createEmptyFiles(in: folder, count: 3_000) { "entry-\($0).swift" }
        }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        let loaded = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(loaded)
        for folder in folders {
            await tree.toggle(try XCTUnwrap(tree.visibleItem(at: folder.path)))
        }
        XCTAssertEqual(tree.items.count, 6_002)
        let a = folders[0].appendingPathComponent("entry-0.swift")
        let b = folders[0].appendingPathComponent("实验\n改名.swift")
        let rename = UInt32(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile)
        let modify = UInt32(kFSEventStreamEventFlagItemModified)
        let events = (0..<6_000).flatMap { index in
            [GitFileEventWatcher.Event(path: a.path, flags: index.isMultiple(of: 2) ? modify : rename),
             GitFileEventWatcher.Event(path: b.path, flags: rename)]
        }
        let requests = await backend.requests
        let revision = tree.contentRevision
        var elapsed: [Double] = []
        for index in 0..<32 {
            let (old, new) = index.isMultiple(of: 2) ? (a, b) : (b, a)
            try manager.moveItem(at: old, to: new)
            let started = ProcessInfo.processInfo.systemUptime
            await tree.refreshForLocalEvents(events)
            if index >= 2 { elapsed.append((ProcessInfo.processInfo.systemUptime - started) * 1_000) }
            XCTAssertNil(tree.visibleItem(at: old.path))
            XCTAssertNotNil(tree.visibleItem(at: new.path))
        }
        let after = await backend.requests
        XCTAssertEqual(after[folders[0].path, default: 0] - requests[folders[0].path, default: 0], 32)
        XCTAssertEqual(after[folders[1].path], requests[folders[1].path])
        XCTAssertEqual(after[root.path], requests[root.path])
        XCTAssertEqual(tree.contentRevision - revision, 32)
        print("FILES_EVENTS rename visible=\(tree.items.count) raw_events=\(events.count)"
              + " read_delta=32 revision_delta=32 wall_p50_p95_max_ms=\(summary(elapsed))")
    }

    func testExplorerKeepsRootCursorUntilExplicitNavigationAfterListing() async throws {
        let root = fixture.appendingPathComponent("root-cursor")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = root.appendingPathComponent("alpha.swift")
        try Data("original".utf8).write(to: first)
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        manager.showPanel(.files)
        let cursor = ProjectFilesCursor.root(project)

        let host = NSHostingView(rootView: ProjectFilesPanel(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -1000, y: -1000, width: 380, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        XCTAssertNil(project.fileTree.selectedPath)
        try await waitForCondition("The mounted explorer must list the actual directory") {
            host.layoutSubtreeIfNeeded()
            return project.fileTree.visibleItem(at: first.path) != nil
        }
        XCTAssertNil(project.fileTree.selectedPath)
        XCTAssertTrue(project.tabs.isEmpty)
        XCTAssertEqual(cursor.moving(by: 1, in: [project]), .file(project))
        XCTAssertEqual(project.fileTree.selectedPath, first.path)
        XCTAssertTrue(project.fileTree.selectedPaths.isEmpty)
        XCTAssertTrue(project.tabs.isEmpty)
    }

    func testNativeFilesViewportAtOneTenAndHundredThousandRealFiles() async throws {
        let scaleRoot = fixture.appendingPathComponent("native-capacity")
        try FileManager.default.createDirectory(at: scaleRoot, withIntermediateDirectories: true)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }

        for capacity in [1_000, 10_000, 100_000] {
            let root = scaleRoot.appendingPathComponent(String(capacity))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let createdAt = Date()
            try createEmptyFiles(in: root, count: capacity) { String(format: "entry-%06d.swift", $0) }
            let createSeconds = Date().timeIntervalSince(createdAt)
            let application = WorkspaceApplication()
            let manager = application.makeWindow()
            defer { manager.windowClosed() }
            manager.addLocalFolders([root])
            let project = try XCTUnwrap(manager.selectedProject)
            manager.showPanel(.files)
            let tree = project.fileTree
            let syncedAt = Date()
            let synced = await project.syncFiles(isCurrent: { true })
            let syncSeconds = Date().timeIntervalSince(syncedAt)
            XCTAssertNotNil(synced)
            XCTAssertEqual(tree.items.count, capacity)
            let first = try XCTUnwrap(tree.items.first)
            let last = try XCTUnwrap(tree.items.last)
            XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: last.path))

            let window = NSWindow(
                contentRect: NSRect(x: -1000, y: -1000, width: 380, height: 260),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            do {
                defer { window.contentView = nil; window.close() }
                let host = NSHostingView(rootView: ProjectFilesPanel(manager: manager, git: manager.git))
                host.sizingOptions = []
                let mountStarted = Date()
                window.contentView = host
                manager.attach(to: window)
                window.orderFront(nil)
                host.layoutSubtreeIfNeeded()
                let deadline = Date().addingTimeInterval(25)
                var scroll: NSScrollView?
                while Date() < deadline {
                    host.layoutSubtreeIfNeeded()
                    scroll = descendants(host).compactMap { $0 as? NSScrollView }
                        .first { $0.contentSize.height > 80 }
                    if scroll != nil { break }
                    try await Task.sleep(for: .milliseconds(30))
                }
                let viewport = try XCTUnwrap(scroll, "The real native Files viewport must mount")
                let mountSeconds = Date().timeIntervalSince(mountStarted)
                XCTAssertLessThan(viewport.contentSize.height, 300,
                                  "The fixed-height native Files panel must not expand to all rows")
                let before = viewport.contentView.bounds.minY
                var beforeUsage = rusage()
                _ = getrusage(RUSAGE_SELF, &beforeUsage)
                let focusStarted = Date()
                tree.focus(last)
                let focusDeadline = Date().addingTimeInterval(3)
                while Date() < focusDeadline {
                    host.layoutSubtreeIfNeeded()
                    if viewport.contentView.bounds.minY > before + 100 { break }
                    try await Task.sleep(for: .milliseconds(30))
                }
                XCTAssertEqual(tree.selectedPath, last.path)
                XCTAssertGreaterThan(viewport.contentView.bounds.minY, before + 100,
                                     "The last real file must scroll into the native viewport")
                let documentHeight = try XCTUnwrap(viewport.documentView).frame.height
                XCTAssertGreaterThan(documentHeight, CGFloat(capacity) * 16,
                                     "The real Files document must retain scroll space for every row")
                let bottomOffset = max(0, documentHeight - viewport.contentSize.height)
                XCTAssertGreaterThanOrEqual(viewport.contentView.bounds.minY, bottomOffset - 90,
                                            "The actual scroll viewport must reach the last of \(capacity) files")
                XCTAssertTrue(tree.selectedPaths.isEmpty,
                              "Moving the keyboard cursor must not invent a selection")
                XCTAssertTrue(project.tabs.isEmpty, "Navigating 100k files must not open editor tabs")
                var usage = rusage()
                _ = getrusage(RUSAGE_SELF, &usage)
                let peakRSS = Double(usage.ru_maxrss) / 1_048_576
                let scrollSeconds = Date().timeIntervalSince(focusStarted)
                print("P5_NATIVE_FILES_SCALE count=\(capacity) create_s=\(createSeconds) "
                      + "sync_s=\(syncSeconds) mount_s=\(mountSeconds) "
                      + "focus_scroll_s=\(scrollSeconds) peak_rss_mib=\(peakRSS) "
                      + "views=\(descendants(host).count)")
                XCTAssertLessThan(scrollSeconds, 2, "A distant reveal must not walk offscreen SwiftUI identities")
                XCTAssertLessThan(Double(usage.ru_maxrss - beforeUsage.ru_maxrss) / 1_048_576, 350,
                                  "Revealing one row must not allocate a view graph for the entire directory")

                if capacity == 100_000 {
                    let document = try XCTUnwrap(viewport.documentView)
                    let rowHeight = TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: AppSettings.shared.panelFontSize)))
                    var worst: TimeInterval = 0
                    for index in [0, capacity / 2, capacity - 1, capacity / 4, 1, capacity - 2, 0] {
                        let target = tree.items[index]
                        let top = 4 + CGFloat(index + 1) * rowHeight
                        let started = Date()
                        tree.focus(target)
                        var hit: FileTreeNativeDragView?
                        try await waitForCondition("The actual target row must mount at its indexed position") {
                            host.layoutSubtreeIfNeeded()
                            let visible = viewport.documentVisibleRect
                            guard visible.minY <= top + 1, visible.maxY >= top + rowHeight - 1 else { return false }
                            hit = descendants(host).compactMap { $0 as? FileTreeNativeDragView }.first {
                                $0.beginDrag != nil && abs($0.convert($0.bounds, to: document).minY - top) < 1
                            }
                            return hit != nil
                        }
                        let row = try XCTUnwrap(hit)
                        let record = try XCTUnwrap(row.beginDrag?())
                        XCTAssertEqual(record.source.paths, [target.path], "The native row must route to the exact disk item")
                        row.endDrag?(record.nonce)
                        XCTAssertFalse(tree.hasActiveDrag)
                        XCTAssertEqual(tree.selectedPath, target.path)
                        XCTAssertTrue(tree.selectedPaths.isEmpty)
                        XCTAssertTrue(project.tabs.isEmpty)
                        XCTAssertEqual(document.frame.height, documentHeight, accuracy: 1)
                        XCTAssertLessThan(descendants(host).count, 500)
                        worst = max(worst, Date().timeIntervalSince(started))
                    }
                    var repeatedUsage = rusage()
                    _ = getrusage(RUSAGE_SELF, &repeatedUsage)
                    XCTAssertLessThan(worst, 2)
                    XCTAssertLessThan(Double(repeatedUsage.ru_maxrss - beforeUsage.ru_maxrss) / 1_048_576, 350)
                    print("P5_NATIVE_FILES_JUMPS count=\(capacity) max_s=\(worst) peak_rss_mib=\(Double(repeatedUsage.ru_maxrss) / 1_048_576)")
                }
            }
        }
    }

    func testNativeFilesSmallScrollsReuseMountedRowsWithoutGaps() async throws {
        try createEmptyFiles(in: fixture, count: 600) { String(format: "row-%03d.swift", $0) }
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([fixture])
        manager.showPanel(.files)
        let project = try XCTUnwrap(manager.selectedProject)
        let synced = await project.syncFiles(isCurrent: { true })
        XCTAssertNotNil(synced)
        project.filesRootExpanded = true
        XCTAssertEqual(project.fileTree.items.count, 600)

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let height = TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: AppSettings.shared.panelFontSize)))
        let host = NSHostingView(rootView: ProjectFilesPanel(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -1000, y: -1000, width: 380, height: height * 32),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await waitForCondition("The Files viewport must lay out its real scroll document") {
            host.layoutSubtreeIfNeeded()
            return descendants(host).contains {
                ($0 as? NSScrollView)?.documentView.map { $0.frame.height > height * 590 } ?? false
            }
        }
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }
            .first { ($0.documentView?.frame.height ?? 0) > height * 590 })
        let document = try XCTUnwrap(scroll.documentView)

        func scrollAndReadRows(_ topRow: CGFloat) async throws -> Set<Int> {
            let offset = 4 + topRow * height
            let clip = scroll.contentView
            clip.scroll(to: CGPoint(x: 0, y: offset))
            scroll.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
            let visible = scroll.documentVisibleRect
            XCTAssertEqual(visible.minY, offset, accuracy: 1)
            let mounted = Set(descendants(document).compactMap { descendant -> Int? in
                guard let row = descendant as? FileTreeNativeDragView, row.beginDrag != nil,
                      !row.isHiddenOrHasHiddenAncestor, row.bounds.height > 0 else { return nil }
                return Int(floor((row.convert(row.bounds, to: document).midY - 4) / height))
            })
            let firstVisible = max(1, Int(ceil((visible.minY - 4) / height)))
            let fullyVisible = firstVisible..<Int(floor((visible.maxY - 4) / height))
            XCTAssertTrue(fullyVisible.allSatisfy(mounted.contains), "Missing visible row at scroll offset \(offset)")
            return mounted
        }

        var previous = try await scrollAndReadRows(80.25)
        var changes = 0
        let positions = Array(81...110) + Array((80..<110).reversed())
        for row in positions {
            let mounted = try await scrollAndReadRows(CGFloat(row) + 0.25)
            if mounted != previous { changes += 1 }
            previous = mounted
        }
        print("FILES_NATIVE_SCROLL steps=\(positions.count) mount_range_changes=\(changes)")
        XCTAssertLessThanOrEqual(changes, positions.count / 2,
                                 "Native single-row scrolling must not update the mounted range on every step")
        _ = try await scrollAndReadRows(480.25)
        _ = try await scrollAndReadRows(25.25)
        XCTAssertTrue(scroll.documentView === document)
        XCTAssertTrue(project.fileTree.selectedPaths.isEmpty)
        XCTAssertTrue(project.tabs.isEmpty)
    }

    func testNativeExplorerViewportPagingUsesRootAndFileRows() async throws {
        let root = fixture.appendingPathComponent("paging")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for index in 0..<80 {
            try Data("row".utf8).write(to: root.appendingPathComponent(String(format: "%03d.txt", index)))
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        defer { settings.panelFontSize = original }
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([root])
        let project = try XCTUnwrap(manager.selectedProject)
        manager.showPanel(.files)
        let tree = project.fileTree
        let synced = await project.syncFiles(isCurrent: { true })
        XCTAssertNotNil(synced)
        let rows = tree.items
        XCTAssertEqual(rows.count, 80)
        let host = NSHostingView(rootView: ProjectFilesPanel(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -1000, y: -1000, width: 380, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await waitForCondition("Explorer must mount one native viewport and responder") {
            host.layoutSubtreeIfNeeded()
            return descendants(host).filter { $0 is TreeKeyboardView }.count == 1
                && descendants(host).contains { $0 is NSScrollView && $0.bounds.height > 80 }
        }
        let keyboard = try XCTUnwrap(descendants(host).compactMap { $0 as? TreeKeyboardView }.first)
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }
            .max { $0.contentSize.height < $1.contentSize.height })
        for font in [8.0, 17, 32] {
            settings.panelFontSize = font
            for height in [220.0, 440.0] {
                window.setContentSize(.init(width: 380, height: height))
                host.layoutSubtreeIfNeeded()
                let page = max(1, Int(scroll.contentSize.height /
                    TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: font)))))
                XCTAssertGreaterThan(page, 1)
                tree.select(rows[1])
                tree.select(rows[3], toggling: true)
                let selected = tree.selectedPaths
                var cursor = ProjectFilesCursor.file(project).moving(by: -81, in: [project])
                XCTAssertEqual(cursor, .root(project))
                XCTAssertNil(tree.selectedPath)
                cursor = cursor.moving(by: page, in: [project])
                XCTAssertEqual(cursor, .file(project))
                XCTAssertEqual(tree.selectedPath, rows[page - 1].path)
                cursor = cursor.moving(by: page, in: [project])
                XCTAssertEqual(tree.selectedPath, rows[min(page * 2 - 1, 79)].path)
                try await waitForCondition("Paging must scroll the actual native viewport") {
                    host.layoutSubtreeIfNeeded()
                    return scroll.contentView.bounds.minY > 100
                }
                cursor = cursor.moving(by: 81, in: [project])
                XCTAssertEqual(tree.selectedPath, rows.last?.path)
                cursor = cursor.moving(by: -81, in: [project])
                XCTAssertEqual(cursor, .root(project))
                XCTAssertEqual(tree.selectedPaths, selected)
                XCTAssertTrue(project.tabs.isEmpty)
                XCTAssertEqual(descendants(host).filter { $0 is TreeKeyboardView }.count, 1)
                XCTAssertTrue(descendants(host).contains { $0 === keyboard })
            }
        }
        tree.beginRename(rows[0])
        let actions = ProjectFilesTarget(manager: manager, project: project, git: manager.git).keyboardActions
        XCTAssertFalse(actions.canNavigate)
        tree.cancelRename()
        await tree.beginNewFile(in: root.path)
        XCTAssertNotNil(tree.draft)
        XCTAssertFalse(actions.canNavigate)
        await tree.cancelDraft()
        XCTAssertTrue(actions.canNavigate)

        let empty = fixture.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        project.customDirectory = empty.path
        _ = await project.syncFiles(isCurrent: { true })
        XCTAssertEqual(ProjectFilesCursor.root(project).moving(by: 80, in: [project]), .root(project))
        XCTAssertNil(tree.selectedPath)
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(descendants(host).contains { $0 === keyboard },
                      "A change to one project root must not rebuild the explorer responder")
        let only = empty.appendingPathComponent("only.txt")
        try Data("only".utf8).write(to: only)
        _ = await project.syncFiles(isCurrent: { true })
        XCTAssertEqual(ProjectFilesCursor.root(project).moving(by: 80, in: [project]), .file(project))
        XCTAssertEqual(tree.selectedPath, only.path)
        XCTAssertTrue(tree.selectedPaths.isEmpty)
    }

    func testNativeExplorerRevealsSwitchedProjectWithoutTakingKeyboardFocus() async throws {
        let settings = AppSettings.shared
        let previousAutoCollapse = settings.filesProjectCollapseScope
        let previousSpaces = settings.spacesEnabled
        defer {
            settings.filesProjectCollapseScope = previousAutoCollapse
            settings.spacesEnabled = previousSpaces
        }
        settings.filesProjectCollapseScope = .previous
        settings.spacesEnabled = false
        let roots = ["first", "second", "empty"].map { fixture.appendingPathComponent($0) }
        for (index, root) in roots.enumerated() {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if index < 2 {
                for row in 0..<80 {
                    try Data().write(to: root.appendingPathComponent(String(format: "%03d.txt", row)))
                }
            }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders(roots)
        let projects = manager.displayedProjects
        XCTAssertEqual(projects.count, 3)
        let first = try XCTUnwrap(projects.first)
        let second = projects[1]
        let empty = projects[2]
        manager.selectProject(id: first.id)
        for project in projects {
            let synced = await project.syncFiles(isCurrent: { true })
            XCTAssertNotNil(synced)
            project.filesRootExpanded = project === first
            project.fileTree.focusRoot()
        }
        manager.showPanel(.git)
        let host = NSHostingView(rootView: ProjectFilesPanel(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -1000, y: -1000, width: 380, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await waitForCondition("The shared Files viewport must mount") {
            host.layoutSubtreeIfNeeded()
            return descendants(host).contains { $0 is NSScrollView && $0.bounds.height > 80 }
        }
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }
            .first { $0.bounds.height > 80 })
        let document = try XCTUnwrap(scroll.documentView)
        let keyboard = try XCTUnwrap(descendants(host).compactMap { $0 as? TreeKeyboardView }.first)
        let height = TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: settings.panelFontSize)))
        func scrollAwayFromRoots() async throws {
            scroll.contentView.scroll(to: CGPoint(x: 0, y: height * 45))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await waitForCondition("The old scroll position must be far from either project root") {
                host.layoutSubtreeIfNeeded()
                return scroll.documentVisibleRect.minY > height * 40
            }
        }
        func assertVisibleRoot(_ project: Project, index: Int) async throws {
            let top = 4 + CGFloat(index) * height
            try await waitForCondition("Switching to \(project.name) must reveal its root without a scroll gesture") {
                host.layoutSubtreeIfNeeded()
                let visible = scroll.documentVisibleRect
                return visible.minY <= top + 1 && visible.maxY >= top + height - 1
                    && descendants(host).compactMap { $0 as? FileTreeNativeDragView }.contains {
                        $0.directory == project.customDirectory && $0.beginDrag == nil
                            && abs($0.convert($0.bounds, to: document).minY - top) < 1
                    }
            }
            XCTAssertTrue(scroll.documentView === document)
            XCTAssertTrue(descendants(host).contains { $0 === keyboard })
            XCTAssertFalse(window.firstResponder === keyboard, "Project changes must not give Files keyboard focus")
            XCTAssertNil(project.fileTree.selectedPath)
            XCTAssertTrue(project.fileTree.selectedPaths.isEmpty)
        }
        try await scrollAwayFromRoots()
        manager.selectProject(id: second.id)
        XCTAssertFalse(first.filesRootExpanded == true)
        XCTAssertTrue(second.filesRootExpanded == true)
        try await assertVisibleRoot(second, index: 1)
        try await scrollAwayFromRoots()
        manager.selectProject(id: empty.id)
        try await assertVisibleRoot(empty, index: 2)
        manager.selectProject(id: first.id)
        try await assertVisibleRoot(first, index: 0)
        try await scrollAwayFromRoots()
        manager.selectProject(id: second.id)
        try await assertVisibleRoot(second, index: 1)

        settings.filesProjectCollapseScope = .none
        first.filesRootExpanded = true
        manager.selectProject(id: first.id)
        try await assertVisibleRoot(first, index: 0)
        manager.selectProject(id: second.id)
        try await assertVisibleRoot(second, index: 81)
        XCTAssertTrue(first.filesRootExpanded == true)
        XCTAssertTrue(second.filesRootExpanded == true)
        try await scrollAwayFromRoots()
        manager.selectProject(id: second.id)
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, height * 40,
                             "Selecting the already active project must not reset manual scrolling")
    }

    func testNativeExplorerRevealsExactRowsAcrossProjectCollapseAndFontChanges() async throws {
        let roots = [fixture.appendingPathComponent("first"), fixture.appendingPathComponent("second")]
        for root in roots {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for index in 0..<80 {
                try Data().write(to: root.appendingPathComponent(String(format: "%03d.txt", index)))
            }
        }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let settings = AppSettings.shared
        let original = settings.panelFontSize
        defer { settings.panelFontSize = original }
        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders(roots)
        let projects = manager.displayedProjects
        XCTAssertEqual(projects.count, 2)
        let first = try XCTUnwrap(projects.first)
        let second = try XCTUnwrap(projects.last)
        manager.selectProject(id: second.id)
        manager.showPanel(.files)
        for project in projects {
            project.filesRootExpanded = true
            let synced = await project.syncFiles(isCurrent: { true })
            XCTAssertNotNil(synced)
            XCTAssertEqual(project.fileTree.items.count, 80)
        }
        let host = NSHostingView(rootView: ProjectFilesPanel(manager: manager, git: manager.git))
        host.sizingOptions = []
        let window = NSWindow(contentRect: .init(x: -1000, y: -1000, width: 380, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await waitForCondition("The multi-project explorer must mount its shared viewport") {
            host.layoutSubtreeIfNeeded()
            return descendants(host).contains { $0 is NSScrollView && $0.bounds.height > 80 }
        }
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }
            .first { $0.bounds.height > 80 })
        let document = try XCTUnwrap(scroll.documentView)
        let tree = second.fileTree
        for font in [8.0, 17, 32] {
            settings.panelFontSize = font
            let height = TreeRowStyle.rowHeight(CGFloat(PanelTypography.scale(for: font)))
            for (expanded, index) in [(true, 75), (false, 12)] {
                first.filesRootExpanded = expanded
                let target = tree.items[index]
                let top = 4 + CGFloat((expanded ? 81 : 1) + 1 + index) * height
                tree.focus(target)
                var hit: FileTreeNativeDragView?
                try await waitForCondition("Indexed offset: font=\(font), expanded=\(expanded), row=\(index), top=\(top)") {
                    host.layoutSubtreeIfNeeded()
                    let visible = scroll.documentVisibleRect
                    guard visible.minY <= top + 1, visible.maxY >= top + height - 1 else { return false }
                    hit = descendants(host).compactMap { $0 as? FileTreeNativeDragView }.first {
                        $0.beginDrag != nil && abs($0.convert($0.bounds, to: document).minY - top) < 1
                    }
                    return hit != nil
                }
                let row = try XCTUnwrap(hit, "visible=\(scroll.documentVisibleRect), extent=\(document.frame), expectedTop=\(top), mounted=\(descendants(host).compactMap { $0 as? FileTreeNativeDragView }.map { $0.convert($0.bounds, to: document).minY })")
                let record = try XCTUnwrap(row.beginDrag?())
                XCTAssertEqual(record.source.paths, [target.path])
                row.endDrag?(record.nonce)
                XCTAssertEqual(manager.selectedProjectID, second.id)
                XCTAssertTrue(tree.selectedPaths.isEmpty)
                XCTAssertTrue(second.tabs.isEmpty)
            }
        }
    }

    /// Only a purpose-built test disk image can activate these destructive tests.
    private func mountedClipboardTestVolume() throws -> URL {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let marker = project.appendingPathComponent(".build/.file-clipboard-test-volume")
        guard let mount = try? String(contentsOf: marker, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              (mount.hasPrefix("/private/tmp/bailey-clipboard-vol.") ||
                  mount.hasPrefix("/tmp/bailey-clipboard-vol.")),
              mount.hasSuffix("/mounted") else {
            throw XCTSkip("Requires an isolated mounted test volume; never a user volume")
        }
        return URL(fileURLWithPath: mount)
    }

    func testCrossVolumeFailedSourceRemovalReportsVerifiedCopyAndPreservesSource() async throws {
        let mount = try mountedClipboardTestVolume()
        let readonlyParent = mount.appendingPathComponent("readonly-" + UUID().uuidString)
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-UITest-CrossVolume-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: readonlyParent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readonlyParent.path)
            try? FileManager.default.removeItem(at: readonlyParent)
            try? FileManager.default.removeItem(at: destination)
        }
        let source = readonlyParent.appendingPathComponent("kept.bin")
        let bytes = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        XCTAssertNotEqual(try XCTUnwrap(LocalFileIdentity.read(source.path)).device,
                          try XCTUnwrap(LocalFileIdentity.read(destination.path)).device)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readonlyParent.path)
        let outcome = try await LocalWorkspaceBackend.shared.transferLocalFile(
            from: source.path, into: destination.path, move: true
        )
        guard case .copiedWithoutRemoval(let copied, let retained) = outcome else {
            return XCTFail("A read-only source directory cannot authorize deletion, even after a complete copy")
        }
        XCTAssertEqual(try XCTUnwrap(LocalFileIdentity.read(copied)),
                       try XCTUnwrap(LocalFileIdentity.read(
                           destination.appendingPathComponent("kept.bin").path)))
        XCTAssertEqual(try XCTUnwrap(LocalFileIdentity.read(retained)),
                       try XCTUnwrap(LocalFileIdentity.read(source.path)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copied)), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testCrossVolumeDirectoryMovePreservesNestedBytesAndLinks() async throws {
        let mount = try mountedClipboardTestVolume()
        // Source on the disposable volume keeps its Trash inside the disposable
        // image; the user's actual Trash must never receive test content.
        let origin = mount.appendingPathComponent("dir-" + UUID().uuidString)
        let nested = origin.appendingPathComponent("nested")
        let into = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-UITest-CrossVolume-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: into)
            try? FileManager.default.removeItem(at: origin)
        }
        let file = nested.appendingPathComponent("payload.bin")
        let bytes = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: file)
        let symbolic = origin.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: symbolic.path, withDestinationPath: "missing")
        let originIdentity = try XCTUnwrap(LocalFileIdentity.read(origin.path))
        let destinationIdentity = try XCTUnwrap(LocalFileIdentity.read(into.path))
        XCTAssertNotEqual(originIdentity.device, destinationIdentity.device)
        let outcome = try await LocalWorkspaceBackend.shared.transferLocalFile(
            from: origin.path, into: into.path, move: true
        )
        let destination = into.appendingPathComponent(origin.lastPathComponent)
        guard case .moved(let actualPath) = outcome else {
            return XCTFail("Cross-volume directory must be verified and removed from source")
        }
        XCTAssertEqual(actualPath, destination.path)
        XCTAssertNil(LocalFileIdentity.read(origin.path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("nested/payload.bin")),
                       bytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: destination.appendingPathComponent("dangling").path
        ), "missing")
    }

    func testCrossVolumeMoveVerifiesRealDiskAndRemovesOnlySource() async throws {
        let mount = try mountedClipboardTestVolume()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let into = mount.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: into)
        }
        let source = root.appendingPathComponent("cross-volume.bin")
        let bytes = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        let identity = try XCTUnwrap(LocalFileIdentity.read(source.path))
        let destinationVolume = try XCTUnwrap(LocalFileIdentity.read(into.path))
        XCTAssertNotEqual(identity.device, destinationVolume.device,
                          "This must exercise the actual EXDEV branch, not same-volume rename")
        let outcome = try await LocalWorkspaceBackend.shared.transferLocalFile(
            from: source.path, into: into.path, move: true
        )
        guard case .moved(let path) = outcome else {
            return XCTFail("Verified cross-volume file transfer must remove the original")
        }
        XCTAssertEqual(try XCTUnwrap(LocalFileIdentity.read(path)),
                       try XCTUnwrap(LocalFileIdentity.read(
                           into.appendingPathComponent("cross-volume.bin").path)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        XCTAssertNil(LocalFileIdentity.read(source.path))
    }

    func testFileTreeBatchCopyMoveAndDeleteReportRealPartialResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target = root.appendingPathComponent("target")
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.txt")
        let b = root.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        try Data("occupied".utf8).write(to: target.appendingPathComponent("b.txt"))
        try Data("nested".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)

        let copy = await tree.performFileOperation(.copy, paths: [a.path, b.path], into: target.path)
        XCTAssertEqual(copy.succeeded.map(\.source), [a.path])
        XCTAssertEqual(copy.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8), "a")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("b.txt"), encoding: .utf8), "occupied")
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "a")
        XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "b")

        let move = await tree.performFileOperation(
            .move, paths: [folder.appendingPathComponent("child.txt").path, folder.path],
            into: target.path
        )
        XCTAssertEqual(move.succeeded.count, 1, "Parent/child selection must move once")
        XCTAssertEqual(move.succeeded.first?.source, folder.path)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("folder/child.txt"),
                                  encoding: .utf8), "nested")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        let deleted = await tree.performFileOperation(.delete, paths: [a.path], into: nil)
        XCTAssertEqual(deleted.succeeded.map(\.source), [a.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8), "a")
    }

    func testTreeEditKeyEquivalentIsOwnedBySystemMenu() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let tree = TreeKeyboardView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        window.contentView = tree
        var handled = 0
        tree.onKeyDown = { event in
            guard event.keyCode == 9 else { return false }
            handled += 1
            return true
        }
        let commandV = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "v", charactersIgnoringModifiers: "v",
            isARepeat: false, keyCode: 9
        ))
        XCTAssertTrue(window.makeFirstResponder(tree))
        XCTAssertFalse(tree.performKeyEquivalent(with: commandV))
        XCTAssertEqual(handled, 0, "The native Edit menu, not the tree, owns Command+V")
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertFalse(tree.performKeyEquivalent(with: commandV))
        XCTAssertEqual(handled, 0, "An unfocused Files/Git tree must never steal a command")
    }

    func testTreeStandardEditMenuRoutesOnlyToFocusedFiles() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: window.contentView!.bounds)
        let tree = TreeKeyboardView(frame: container.bounds)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        container.addSubview(tree)
        container.addSubview(field)
        window.contentView = container

        var received: [TreeEditAction] = []
        tree.canEditCommand = { $0 != .paste }
        tree.onEditCommand = { received.append($0) }
        XCTAssertTrue(window.makeFirstResponder(tree))

        for (selector, action) in [
            (#selector(TreeKeyboardView.copy(_:)), TreeEditAction.copy),
            (#selector(TreeKeyboardView.cut(_:)), .cut),
            (#selector(TreeKeyboardView.delete(_:)), .delete),
            (#selector(TreeKeyboardView.selectAll(_:)), .selectAll),
            (#selector(TreeKeyboardView.deselectAll(_:)), .deselectAll),
        ] {
            let item = NSMenuItem(title: "Edit", action: selector, keyEquivalent: "")
            XCTAssertTrue(tree.validateMenuItem(item))
            XCTAssertTrue(tree.responds(to: selector))
            _ = tree.perform(selector, with: nil)
            XCTAssertEqual(received.last, action)
        }

        let paste = NSMenuItem(
            title: "Paste", action: #selector(TreeKeyboardView.paste(_:)), keyEquivalent: "v"
        )
        XCTAssertFalse(tree.validateMenuItem(paste))
        tree.paste(nil)
        XCTAssertEqual(received.count, 5, "Unavailable commands must not run")
        tree.canEditCommand = { _ in true }
        XCTAssertTrue(tree.validateMenuItem(paste))
        tree.paste(nil)
        XCTAssertEqual(received.last, .paste)

        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertFalse(tree.validateMenuItem(paste))
        tree.copy(nil)
        tree.deselectAll(nil)
        XCTAssertEqual(received.count, 6, "A text field must not copy or deselect Files")
    }

    func testMoveHereNativeMenuActionNeedsFocusedFilesResponder() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: window.contentView!.bounds)
        let tree = TreeKeyboardView(frame: container.bounds)
        let editor = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 25))
        container.addSubview(tree)
        container.addSubview(editor)
        window.contentView = container

        var commands: [TreeEditAction] = []
        tree.onEditCommand = { commands.append($0) }
        tree.canEditCommand = { $0 == .moveTo }
        let action = NSMenuItem(
            title: "Move Here", action: #selector(TreeKeyboardView.moveTo(_:)), keyEquivalent: "v"
        )
        action.keyEquivalentModifierMask = [.command, .option]
        XCTAssertTrue(window.makeFirstResponder(tree))
        XCTAssertTrue(tree.validateMenuItem(action))
        tree.moveTo(nil)
        XCTAssertEqual(commands, [.moveTo])
        tree.canEditCommand = { _ in false }
        XCTAssertFalse(tree.validateMenuItem(action))
        tree.moveTo(nil)
        XCTAssertEqual(commands, [.moveTo], "Unavailable commands must not move files")
        tree.canEditCommand = { _ in true }
        XCTAssertTrue(window.makeFirstResponder(editor))
        XCTAssertFalse(tree.validateMenuItem(action))
        tree.moveTo(nil)
        XCTAssertEqual(commands, [.moveTo], "Text/terminal focus must not route to Files")
    }

    func testObservableTreeKeepsRealFileOperationsAndErrorsOutsideModelUI() async throws {
        let existing = fixture.appendingPathComponent("existing.txt")
        let candidate = fixture.appendingPathComponent("candidate.txt")
        try Data("preserved".utf8).write(to: existing)
        try Data("source".utf8).write(to: candidate)

        let tree = FileTreeModel()
        let changed = expectation(description: "File tree entries became observable")
        withObservationTracking({ _ = tree.items }) { changed.fulfill() }
        await tree.sync(root: fixture.path, backend: backend)
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertTrue(tree.items.contains { $0.path == existing.path })

        // There is no FileTreePanel here: an outer window still receives
        // operation errors through the model's presentation callback.
        var failures: [(title: String, detail: String)] = []
        tree.onError = { title, detail in failures.append((title, detail)) }

        await tree.beginNewFile(in: fixture.path)
        let rejected = await tree.commitDraft(name: "invalid/name")
        XCTAssertNil(rejected)
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].title.contains("invalid/name"))
        XCTAssertTrue(failures[0].detail.contains("/"))
        XCTAssertNil(tree.draft)

        await tree.beginNewFile(in: fixture.path)
        let duplicate = await tree.commitDraft(name: "existing.txt")
        XCTAssertNil(duplicate)
        XCTAssertEqual(failures.count, 2)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "preserved")

        // Normal creation uses a new name. Verify the actual file instead of
        // treating an error dialog or a visible draft row as success.
        let unique = fixture.appendingPathComponent("unique-smoke.txt")
        await tree.beginNewFile(in: fixture.path)
        let created = await tree.commitDraft(name: unique.lastPathComponent)
        XCTAssertEqual(created, unique.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: unique.path))
        XCTAssertEqual(failures.count, 2)

        let source = try XCTUnwrap(tree.items.first { $0.path == candidate.path })
        let collision = await tree.rename(source, to: "existing.txt")
        XCTAssertNil(collision)
        XCTAssertEqual(failures.count, 3)
        XCTAssertEqual(try String(contentsOf: candidate, encoding: .utf8), "source")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "preserved")

        // Cancelling an inline new-file row cannot create anything on disk.
        await tree.beginNewFolder(in: fixture.path)
        await tree.cancelDraft()
        XCTAssertNil(tree.draft)
        XCTAssertEqual(failures.count, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.path).sorted(),
                       ["candidate.txt", "existing.txt", "unique-smoke.txt"])
    }

    func testFileCommandTargetsDoNotScaleWithUnselectedRows() async throws {
        var medians: [Double] = []
        for count in [1_000, 30_000] {
            let root = fixture.appendingPathComponent("command-targets-\(count)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try createEmptyFiles(in: root, count: count) { String(format: "file-%06d.txt", $0) }
            let tree = FileTreeModel()
            await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
            XCTAssertEqual(tree.items.count, count)
            let first = try XCTUnwrap(tree.items.first)
            let last = try XCTUnwrap(tree.items.last)
            tree.select(last)
            tree.select(first, toggling: true)
            let expected = [first.path, last.path]
            var times: [Double] = []
            for _ in 0..<30 {
                let start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<10 {
                    XCTAssertEqual(tree.selectedOperationPaths, expected)
                    XCTAssertEqual(tree.contextSelection(for: last), expected)
                    XCTAssertEqual(tree.selectedItem?.path, first.path)
                }
                times.append(ProcessInfo.processInfo.systemUptime - start)
            }
            times.sort()
            let median = (times[14] + times[15]) / 2
            medians.append(median)
            print("FILES_COMMAND_TARGETS rows=\(count) median_ms=\(median * 1000) p95_ms=\(times[28] * 1000) max_ms=\(times[29] * 1000)")
            tree.clearExplicitSelection()
            XCTAssertEqual(tree.selectedOperationPaths, [first.path])
            tree.focus(last)
            XCTAssertEqual(tree.selectedOperationPaths, [last.path])
            tree.selectAllVisible()
            XCTAssertEqual(tree.selectedOperationPaths, tree.items.map(\.path))
            XCTAssertEqual(tree.contextSelection(for: last), tree.items.map(\.path))
        }
        XCTAssertLessThan(medians[1], max(medians[0] * 5, 0.005),
                          "Menu validation must not scan every unrelated row for a sparse selection")
    }

    func testLargeCachedFolderProjection() async throws {
        let root = fixture.appendingPathComponent("large-tree")
        let folders = ["first", "second"].map { root.appendingPathComponent($0) }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try createEmptyFiles(in: folder, count: 3_000) { "file-\($0).swift" }
        }
        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting)
        for folder in folders {
            await tree.toggle(try XCTUnwrap(tree.items.first { $0.path == folder.path }))
        }
        XCTAssertEqual(tree.items.count, 6_002)
        let original = tree.items
        let requests = await counting.requests
        let folder = try XCTUnwrap(original.first { $0.path == folders[0].path })
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            await tree.toggle(folder)
            XCTAssertEqual(tree.items.count, 3_002)
            await tree.toggle(folder)
            XCTAssertEqual(tree.items, original)
        }
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        XCTAssertLessThan(elapsed, 1_000, "Warm disclosure must reuse prepared directory rows")
        let after = await counting.requests
        XCTAssertEqual(after, requests, "Warm disclosure must not enumerate directories again")
        print("FILES_TREE_SCALE rows=\(original.count) warm_10_ms=\(elapsed)")
        let switchStart = CFAbsoluteTimeGetCurrent()
        await tree.sync(root: root.path, backend: counting)
        XCTAssertEqual(tree.items, original)
        print("FILES_TREE_SCALE rows=\(original.count) remount_ms=\((CFAbsoluteTimeGetCurrent() - switchStart) * 1_000)")
    }

    func testSingleDirectoryEntryChangesPreserveNaturalOrderAndTheSelectedFile() async throws {
        let capacity = ProcessInfo.processInfo.environment["BAILEY_FILES_PROJECTION_BENCHMARK"] == "1" ? 100_000 : 20
        let root = fixture.appendingPathComponent("single-directory-entry")
        let folder = root.appendingPathComponent("Assets", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try createEmptyFiles(in: root, count: capacity) { String(format: "entry-%06d.swift", $0) }
        let settings = AppSettings(configURL: fixture.appendingPathComponent("config.toml"))
        let tree = FileTreeModel(settings: settings)
        let backend = LocalWorkspaceBackend.shared
        let synced = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(synced)
        let original = tree.items
        XCTAssertEqual(original.count, capacity + 1)
        let selected = original[capacity / 2 + 1]
        tree.select(selected)

        func refresh(_ phase: String) async {
            let start = DispatchTime.now().uptimeNanoseconds
            let startCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let success = await tree.sync(root: root.path, backend: backend)
            let endCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let end = DispatchTime.now().uptimeNanoseconds
            print("FILES_MEMBERSHIP|\(capacity)|\(phase)|wall_ms=\(Double(end-start)/1e6)|cpu_ms=\(Double(endCPU-startCPU)/1e6)")
            XCTAssertTrue(success)
            XCTAssertEqual(tree.selectedPath, selected.path)
        }

        let additions = ["entry-000017-extra.swift", "line\nbreak—中文.swift", "A café.swift"]
        for (index, name) in additions.enumerated() {
            let item = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: item)
            await refresh("add-\(index)")
            let added = try XCTUnwrap(tree.visibleItem(at: item.path))
            var expected = original + [added]
            TreeDisplayModel.sortChildren(&expected)
            XCTAssertEqual(tree.items, expected)
            XCTAssertEqual(tree.displayRowIndex(of: item.path, includingDraft: false), expected.firstIndex(of: added))
            try FileManager.default.removeItem(at: item)
            await refresh("remove-\(index)")
            XCTAssertEqual(tree.items, original)
            XCTAssertNil(tree.displayRowIndex(of: item.path, includingDraft: false))
        }

        let hidden = root.appendingPathComponent(".DS_Store")
        let beforeHidden = tree.contentRevision
        try Data().write(to: hidden)
        await refresh("hidden-add")
        XCTAssertGreaterThan(tree.contentRevision, beforeHidden)
        XCTAssertEqual(tree.items, original)
        await tree.setShowExcluded(true)
        XCTAssertNotNil(tree.visibleItem(at: hidden.path), "The raw listing must also keep the hidden member")
        await tree.setShowExcluded(false)
        XCTAssertNil(tree.visibleItem(at: hidden.path))
        try FileManager.default.removeItem(at: hidden)
        await refresh("hidden-remove")
        XCTAssertEqual(tree.items, original)

        let alias = root.appendingPathComponent("LocalAlias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        await refresh("alias-add")
        let directoryAlias = try XCTUnwrap(tree.visibleItem(at: alias.path))
        XCTAssertTrue(directoryAlias.isDirectory && directoryAlias.isSymlink)
        XCTAssertTrue(tree.hasVisibleDirectorySymlinks)
        try FileManager.default.removeItem(at: alias)
        await refresh("alias-remove")
        XCTAssertEqual(tree.items, original)
        XCTAssertFalse(tree.hasVisibleDirectorySymlinks)
    }

    func testDirectoryRefreshWithRenameAndAdditionKeepsBothNewLocations() async throws {
        let root = fixture.appendingPathComponent("rename-and-add")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try createEmptyFiles(in: root, count: 128) { String(format: "entry-%03d.swift", $0) }
        let settings = AppSettings(configURL: fixture.appendingPathComponent("config.toml"))
        let tree = FileTreeModel(settings: settings)
        let backend = LocalWorkspaceBackend.shared
        let synced = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(synced)
        let previous = try XCTUnwrap(tree.items.last)
        let selected = tree.items[74]
        tree.select(selected)
        let renamed = root.appendingPathComponent("entry-117-from-end.swift")
        let added = root.appendingPathComponent("gone-now-replaced.swift")
        try FileManager.default.moveItem(atPath: previous.path, toPath: renamed.path)
        try Data("added".utf8).write(to: added)
        let refreshed = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(refreshed)
        XCTAssertNil(tree.displayRowIndex(of: previous.path, includingDraft: false))
        XCTAssertNotNil(tree.displayRowIndex(of: renamed.path, includingDraft: false))
        XCTAssertNotNil(tree.displayRowIndex(of: added.path, includingDraft: false))
        XCTAssertEqual(tree.selectedPath, selected.path)
        let clean = FileTreeModel(settings: settings)
        let reread = await clean.sync(root: root.path, backend: backend)
        XCTAssertTrue(reread)
        XCTAssertEqual(tree.items, clean.items)
    }

    func testUnchangedDirectoryProjectionKeepsSelectionAndUpdatesLookupAfterRename() async throws {
        let capacity = ProcessInfo.processInfo.environment["BAILEY_FILES_PROJECTION_BENCHMARK"] == "1"
            ? 100_000 : 1_000
        let root = fixture.appendingPathComponent("same-directory-projection")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try createEmptyFiles(in: root, count: capacity) { "entry-\($0).swift" }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        let synced = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(synced)
        let selected = tree.items[capacity / 2]
        tree.select(selected)
        let requests = await backend.requests
        let original = tree.items
        var cpu: [Double] = []
        for _ in 0..<7 {
            let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            await tree.refreshVisibility()
            cpu.append(Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start) / 1e6)
            XCTAssertEqual(tree.displayRowIndex(of: selected.path, includingDraft: true), capacity / 2)
            XCTAssertEqual(tree.selectedPath, selected.path)
        }
        XCTAssertEqual(tree.items, original)
        let after = await backend.requests
        XCTAssertEqual(after, requests, "An identical visible projection does not reread disk")
        let named = root.appendingPathComponent("renamed.swift")
        try FileManager.default.moveItem(atPath: selected.path, toPath: named.path)
        let resynced = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(resynced)
        XCTAssertNil(tree.displayRowIndex(of: selected.path, includingDraft: true))
        XCTAssertEqual(tree.displayRowIndex(of: named.path, includingDraft: true), capacity - 1)
        cpu.sort()
        print("FILES_UNCHANGED_PROJECT rows=\(capacity) cpu_p50_ms=\(cpu[3]) cpu_max_ms=\(cpu.last!)")
    }

    func testColdFoldersReleaseListingsAndReopenFromDisk() async throws {
        let root = fixture.appendingPathComponent("bounded-listings")
        let folders = (0..<12).map { root.appendingPathComponent("folder-\($0)") }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try createEmptyFiles(in: folder, count: 1_000) { "file-\($0).swift" }
        }
        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting)
        for folder in folders {
            let row = try XCTUnwrap(tree.items.first { $0.path == folder.path })
            await tree.toggle(row)
            XCTAssertEqual(tree.items.count, folders.count + 1_000)
            await tree.toggle(row)
            XCTAssertEqual(tree.items.count, folders.count)
        }
        let before = await counting.requests
        await tree.sync(root: root.path, backend: counting)
        let lastBatch = await counting.lastBatch
        let batch = try XCTUnwrap(lastBatch)
        XCTAssertEqual(batch.count, 9, "Refresh must only enumerate the root and the warm entry budget")
        XCTAssertFalse(batch.contains(folders[0].path))
        XCTAssertTrue(batch.contains(folders[11].path))
        let refreshed = await counting.requests
        XCTAssertEqual(refreshed[folders[0].path], before[folders[0].path])
        let warm = try XCTUnwrap(tree.items.first { $0.path == folders[11].path })
        await tree.toggle(warm)
        let warmReads = await counting.requests
        XCTAssertEqual(warmReads, refreshed)
        await tree.toggle(warm)
        let newFile = folders[0].appendingPathComponent("new.swift")
        try Data().write(to: newFile)
        let revision = tree.contentRevision
        await tree.refreshForLocalEvents([.init(path: newFile.path, flags: UInt32(kFSEventStreamEventFlagItemCreated))])
        XCTAssertGreaterThan(tree.contentRevision, revision, "Quick Open must still invalidate for cold directories")
        let eventReads = await counting.requests
        XCTAssertEqual(eventReads, refreshed)
        await tree.toggle(try XCTUnwrap(tree.items.first { $0.path == folders[0].path }))
        XCTAssertEqual(tree.items.count, folders.count + 1_001)
        XCTAssertTrue(tree.items.contains { $0.path == newFile.path })
        let reopened = await counting.requests
        XCTAssertEqual(reopened[folders[0].path], 2)
    }

    func testNativeDragRespectsModifierFilteredAppKitOperationMask() {
        XCTAssertEqual(FileTreeNativeDragView.preferredInternalOperation(from: [.move, .copy]), .move,
                       "Normal Files drag moves by default")
        XCTAssertEqual(FileTreeNativeDragView.preferredInternalOperation(from: .copy), .copy,
                       "The system filters Option drags to Copy")
        XCTAssertEqual(FileTreeNativeDragView.preferredInternalOperation(from: .move), .move,
                       "An explicit Move mask must move")
        XCTAssertEqual(FileTreeNativeDragView.preferredInternalOperation(from: []), [],
                       "An invalid drag must be rejected")
        XCTAssertEqual(FileTreeNativeDragView.preferredInternalOperation(from: .link), [],
                       "An unsupported Option-Command Link must not modify files")
    }

    func testSharedTreeRowsExposeNativeButtonRolesForFilesAndGit() async throws {
        let file = TreeDisplayModel.Row(name: "file.swift", path: "/fixture/file.swift",
                                        isDirectory: false, status: .modified)
        let window = NSWindow(
            contentRect: .init(x: -1500, y: -1500, width: 300, height: 85),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var opened = 0
        let host = NSHostingView(rootView: TreeFileRow(
            row: file, scale: 1, open: { opened += 1 }
        ) { _ in EmptyView() })
        host.frame = window.contentView?.bounds ?? .zero
        window.contentView = host
        window.orderFront(nil)

        func attribute(_ element: NSObject, _ key: String) -> Any? {
            guard element.responds(to: NSSelectorFromString(key)) else { return nil }
            return element.value(forKey: key)
        }
        func flatten(_ element: NSObject) -> [NSObject] {
            let children = attribute(element, "accessibilityChildrenInNavigationOrder") as? [NSObject]
                ?? attribute(element, "accessibilityChildren") as? [NSObject] ?? []
            return [element] + children.flatMap(flatten)
        }
        func namedElement(_ id: String) -> NSObject? {
            (host.accessibilityChildren() as? [NSObject] ?? [])
                .flatMap(flatten)
                .first { attribute($0, "accessibilityIdentifier") as? String == id }
        }
        func role(_ element: NSObject) -> String {
            String(describing: attribute(element, "accessibilityRole") ?? "nil")
        }
        func press(_ element: NSObject) -> Bool {
            let selector = NSSelectorFromString("accessibilityPerformPress")
            guard element.responds(to: selector) else { return false }
            typealias Press = @convention(c) (AnyObject, Selector) -> Bool
            let invoke = unsafeBitCast(element.method(for: selector), to: Press.self)
            return invoke(element, selector)
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let axAvailable = await Task.detached {
            var windows: CFTypeRef?
            return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid),
                kAXWindowsAttribute as CFString, &windows).rawValue
        }.value
        XCTAssertEqual(axAvailable, AXError.success.rawValue)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let target = try XCTUnwrap(namedElement("bailey.tree.file"))
        XCTAssertEqual(role(target), "AXButton",
                       "File and Git rows must expose an AXButton, not a scroll area")
        XCTAssertTrue(press(target), "The accessibility button must perform the real open action")
        XCTAssertEqual(opened, 1)
        let marker = String(localized: "Symbolic Link", table: "Sidebar")
        func label(_ element: NSObject) -> String {
            attribute(element, "accessibilityLabel") as? String
                ?? attribute(element, "accessibilityTitle") as? String ?? ""
        }
        XCTAssertFalse(label(target).contains(marker))
        var alias = file
        alias.isSymlink = true
        host.rootView = TreeFileRow(row: alias, scale: 1, isSelected: true,
                                    listActive: true, open: { opened += 1 }) { _ in EmptyView() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let linked = try XCTUnwrap(namedElement("bailey.tree.file"))
        XCTAssertEqual(role(linked), "AXButton")
        XCTAssertTrue(label(linked).contains("file.swift, " + marker))
        XCTAssertTrue(press(linked))
        XCTAssertEqual(opened, 2)

        let folder = TreeDisplayModel.Row(name: "folder", path: "/fixture/folder",
                                          isDirectory: true, isExpanded: false)
        var toggled = 0
        let folderHost = NSHostingView(rootView: TreeFolderRow(
            row: folder, scale: 1, toggle: { toggled += 1 }
        ))
        folderHost.frame = host.frame
        window.contentView = folderHost
        folderHost.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let folderElement = try XCTUnwrap(
            (folderHost.accessibilityChildren() as? [NSObject] ?? [])
                .flatMap(flatten)
                .first { attribute($0, "accessibilityIdentifier") as? String == "bailey.tree.folder" }
        )
        XCTAssertEqual(role(folderElement), "AXButton")
        XCTAssertTrue(press(folderElement), "Accessibility must toggle the actual folder")
        XCTAssertEqual(toggled, 1)

        var pressedSegments: [Int] = []
        let compact = TreeDisplayModel.Row(name: "leaf", path: "/fixture/root/leaf",
                                           isDirectory: true,
                                           compactPrefix: [.init(name: "root", path: "/fixture/root", isSymlink: true)])
        let compactHost = NSHostingView(rootView: TreeFolderRow(
            row: compact, scale: 1,
            compactSegment: { component, index in
                AnyView(TreeCompactSegment(
                    component: component, index: index,
                    onClick: { pressedSegments.append(index) },
                    onContextClick: {}, onMenuClosed: {}
                ) { EmptyView() })
            }, toggle: {}
        ))
        compactHost.frame = host.frame
        window.contentView = compactHost
        compactHost.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let compactElements = (compactHost.accessibilityChildren() as? [NSObject] ?? [])
            .flatMap(flatten)
        let compactRow = try XCTUnwrap(compactElements.first {
            attribute($0, "accessibilityIdentifier") as? String == "bailey.tree.folder"
        })
        let rowChildren = flatten(compactRow)
        for index in 0..<2 {
            let id = "bailey.tree.folder.component.\(index)"
            let component = try XCTUnwrap(rowChildren.first {
                attribute($0, "accessibilityIdentifier") as? String == id
            }, "Compressed path components must remain children of their folder row")
            XCTAssertEqual(role(component), "AXButton")
            XCTAssertEqual(label(component), index == 0 ? "root, " + marker : "leaf")
            XCTAssertEqual(attribute(component, "accessibilityValue") as? String,
                           index == 0 ? "/fixture/root" : "/fixture/root/leaf")
            XCTAssertTrue(press(component), "Each compressed path must have its own action")
        }
        XCTAssertEqual(pressedSegments, [0, 1])
    }

    func testSharedTreeOnlyMountsHorizontalScrollForOverflowingLabels() async throws {
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 320, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let short = TreeDisplayModel.Row(name: "a.swift", path: "/fixture/a.swift", isDirectory: false)
        let longName = String(repeating: "中文長文件🧪", count: 18) + ".swift"
        let long = TreeDisplayModel.Row(name: longName, path: "/fixture/" + longName, isDirectory: false)
        let folder = TreeDisplayModel.Row(name: "leaf", path: "/fixture/root/leaf",
                                          isDirectory: true, compactPrefix: [.init(name: "root", path: "/fixture/root")])
        for scale: CGFloat in [0.8, 1, 1.6] {
            for dark in [false, true] {
                for (name, row, directory, overflow) in [
                    ("short", short, nil, false),
                    ("long Unicode", long, nil, true),
                    ("long directory", short, String(repeating: "parent/", count: 35), true)
                ] as [(String, TreeDisplayModel.Row, String?, Bool)] {
                    let view = TreeFileRow(row: row, scale: scale, directory: directory, open: {}) {
                        _ in EmptyView()
                    }.environment(\.colorScheme, dark ? .dark : .light)
                    let host = NSHostingView(rootView: view)
                    host.sizingOptions = []
                    window.contentView = host
                    window.orderFront(nil)
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let mounted = scrolls(host)
                    XCTAssertEqual(mounted.count, overflow ? 1 : 0,
                                   "\(name) scale=\(scale) dark=\(dark)")
                    if overflow, let scroll = mounted.first {
                        let extent = try XCTUnwrap(scroll.documentView?.frame.width)
                        XCTAssertGreaterThan(extent, scroll.contentSize.width + 80)
                        scroll.contentView.scroll(to: NSPoint(x: 70, y: 0))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        XCTAssertGreaterThan(scroll.contentView.bounds.minX, 50)
                    }
                }
                let host = NSHostingView(rootView: TreeFolderRow(
                    row: folder, scale: scale,
                    compactSegment: { component, index in
                        AnyView(TreeCompactSegment(component: component, index: index,
                            onClick: {}, onContextClick: {}, onMenuClosed: {}) { EmptyView() })
                    }, toggle: {}
                ).environment(\.colorScheme, dark ? .dark : .light))
                host.sizingOptions = []
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                XCTAssertTrue(scrolls(host).isEmpty, "Short compact paths should not mount a scroll host")
            }
        }
    }

    func testMaterialAliasColorUsesTheBundledIconVariant() throws {
        func pigment(_ path: String, light: Bool = false) throws -> Int {
            let variant = MaterialFileIcon.variant(forPath: path, light: light)
            let color = try XCTUnwrap(NSColor(MaterialFileIcon.color(variant: variant)).usingColorSpace(.sRGB))
            func byte(_ value: CGFloat) -> Int { Int((value * 255).rounded()) }
            return byte(color.redComponent) << 16 | byte(color.greenComponent) << 8 | byte(color.blueComponent)
        }

        XCTAssertEqual(try pigment("/fixture/notes.md"), 0x42a5f5)
        XCTAssertEqual(try pigment("/other/alias.md", light: true), 0x42a5f5)
        XCTAssertTrue([0x0288d1, 0xfdd835].contains(try pigment("/fixture/verify.py")))
        XCTAssertEqual(try pigment("/fixture/deno.json"), 0xcfd8dc)
        XCTAssertEqual(try pigment("/fixture/deno.json", light: true), 0x455a64)
        XCTAssertEqual(try pigment("/fixture/no-file-extension"), 0x90a4ae)
    }

    func testProjectFolderIconsDistinguishLocalAndSSHProjects() {
        let kinds = TreeRowStyle.FolderKind.allCases
        for expanded in [false, true] {
            XCTAssertEqual(TreeRowStyle.FolderKind.local.symbol(expanded: expanded), expanded ? "folder" : "folder.fill")
            XCTAssertEqual(TreeRowStyle.FolderKind.remote.symbol(expanded: expanded), "globe")
            let row = TreeDisplayModel.Row(name: "fixture", path: "/fixture",
                isDirectory: true, isExpanded: expanded)
            for kind in kinds {
                XCTAssertNotNil(NSImage(systemSymbolName: kind.symbol(expanded: expanded), accessibilityDescription: nil))
                for scale: CGFloat in [8.0 / 14, 1, 17.0 / 14, 32.0 / 14] {
                    let host = NSHostingView(rootView: TreeRowIcon(row: row, scale: scale, folderKind: kind))
                    XCTAssertEqual(host.fittingSize.width, TreeRowStyle.iconSize * scale, accuracy: 0.5)
                    XCTAssertEqual(host.fittingSize.height, TreeRowStyle.iconSize * scale, accuracy: 0.5)
                }
            }
        }
    }

    func testSharedTreeIconGeometryFollowsFontScaleForFilesFoldersAndAliases() {
        for directory in [false, true] {
            for linked in [false, true] {
                var row = TreeDisplayModel.Row(name: "fixture", path: "/fixture", isDirectory: directory)
                row.isSymlink = linked
                let scales: [CGFloat] = [8.0 / 14, 1, 17.0 / 14, 32.0 / 14]
                for scale in scales {
                    let host = NSHostingView(rootView: TreeRowIcon(row: row, scale: scale))
                    XCTAssertEqual(host.fittingSize.width, TreeRowStyle.iconSize * scale, accuracy: 0.5)
                    XCTAssertEqual(host.fittingSize.height, TreeRowStyle.iconSize * scale, accuracy: 0.5)
                }
            }
        }
    }

    func testSharedTreePaintsAliasArrowInIconCornerWithoutMovingNames() throws {
        let size = CGSize(width: 180, height: 24)
        let previousLight = Theme.terminal(dark: false).name
        let previousDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: previousLight, dark: previousDark) }
        func capture(_ row: TreeDisplayModel.Row, selected: Bool, listActive: Bool,
                     dark: Bool, scale: CGFloat) throws -> NSBitmapImageRep {
            let content = row.isDirectory
                ? AnyView(TreeFolderRow(row: row, scale: 1, isSelected: selected, listActive: listActive, toggle: {}))
                : AnyView(TreeFileRow(row: row, scale: 1, isSelected: selected, listActive: listActive, open: {}) {
                    _ in EmptyView()
                })
            let background = Theme.terminal(dark: dark).backgroundNSColor
            let host = NSHostingView(rootView: content.background(Color(nsColor: background))
                .environment(\.colorScheme, dark ? .dark : .light)
                .environment(\.controlActiveState, listActive ? .key : .inactive))
            let window = NSWindow(contentRect: .init(origin: .init(x: -1200, y: -1200), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defer { window.close() }
            window.contentView = host
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }

        let file = TreeDisplayModel.Row(name: "notes.md", path: "/fixture/notes.md", isDirectory: false)
        let folder = TreeDisplayModel.Row(name: "scripts", path: "/fixture/scripts", isDirectory: true)
        let compact = TreeDisplayModel.Row(name: "bin", path: "/fixture/tools/bin", isDirectory: true,
                                           compactPrefix: [.init(name: "tools", path: "/fixture/tools")])
        let themes = [(Theme.defaultDarkThemeName, true), ("TokyoNight", true), ("Nord", true),
                      (Theme.defaultLightThemeName, false), ("iTerm2 Solarized Light", false)]
        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                + abs(a.blueComponent - b.blueComponent)
        }
        let selections = [(false, true), (true, true), (true, false)]
        for (name, dark) in themes {
            XCTAssertTrue(Theme.isCommonTheme(named: name, dark: dark))
            Theme.reloadSelection(light: dark ? previousLight : name, dark: dark ? name : previousDark)
            XCTAssertEqual(Theme.terminal(dark: dark).name, name)
            for (selected, listActive) in selections {
                for scale: CGFloat in [1, 2] {
                    for row in [file, folder, compact] {
                        var linked = row
                        if row.compactPrefix.isEmpty { linked.isSymlink = true }
                        else { linked.compactPrefix[0].isSymlink = true }
                        let regular = try capture(row, selected: selected, listActive: listActive, dark: dark, scale: scale)
                        let alias = try capture(linked, selected: selected, listActive: listActive, dark: dark, scale: scale)
                        // Half the 14 pt icon plus one point for edge coverage;
                        // the opposite half and the text must remain untouched.
                        let cornerWidth = TreeRowStyle.iconSize / 2 + 1
                        let cornerStart = Int(TreeRowStyle.leadingInset * scale)
                        let cornerEnd = Int((TreeRowStyle.leadingInset + cornerWidth) * scale)
                        let corner = cornerStart..<cornerEnd
                        var cornerChanges = 0
                        var outsideChanges = 0
                        var alphaChanges = 0
                        var addedInk = 0
                        var clearedInk = 0
                        let checkNordGap = name == "Nord" && selected && scale == 1 && row.isDirectory
                        for y in 0..<alias.pixelsHigh {
                            for x in 0..<alias.pixelsWide {
                                let a = try XCTUnwrap(regular.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                                let b = try XCTUnwrap(alias.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                                if abs(a.alphaComponent - b.alphaComponent) > 0.02 { alphaChanges += 1 }
                                let insideCorner = corner.contains(x) && y >= alias.pixelsHigh / 2
                                if checkNordGap && insideCorner {
                                    let fill = try XCTUnwrap(regular.colorAt(x: regular.pixelsWide - 16, y: y)?.usingColorSpace(.sRGB))
                                    let contrastChange = distance(b, fill) - distance(a, fill)
                                    if contrastChange > 0.14 { addedInk += 1 }
                                    if contrastChange < -0.14 { clearedInk += 1 }
                                }
                                guard distance(a, b) > 0.25 else { continue }
                                if insideCorner { cornerChanges += 1 } else { outsideChanges += 1 }
                            }
                        }
                        let witness = "\(row.displayName) \(name) selected=\(selected) active=\(listActive) scale=\(scale)"
                        XCTAssertGreaterThan(cornerChanges, 4, witness)
                        XCTAssertEqual(alphaChanges, 0, "The arrow gap never punches through the row: \(witness)")
                        XCTAssertEqual(outsideChanges, 0, "The base icon outside its corner and the name stay fixed: \(witness)")
                        if checkNordGap {
                            XCTAssertGreaterThan(addedInk, 0, "Arrow ink remains distinct on this selection fill: \(witness)")
                            XCTAssertGreaterThan(clearedInk, 0, "The arrow is separated by the same selection fill: \(witness)")
                        }
                    }
                }
            }
        }
    }

    func testTreeRowActiveInactiveSelectionAndKeyboardFocusRenderIndependently() throws {
        func bitmap(
            isSelected: Bool, listActive: Bool, focusRing: Bool,
            displayed: Bool = false, contextRing: Bool = false,
            isDropTarget: Bool = false
        ) throws -> NSBitmapImageRep {
            let row = TreeRowSurface(depth: 0, scale: 1, displayed: displayed,
                                     isSelected: isSelected, listActive: listActive,
                                     focusRing: focusRing, contextRing: contextRing,
                                     isDropTarget: isDropTarget,
                                     outerInset: 0, showsGuides: false) { _, layout in
                Color.clear.frame(height: layout.height)
            }
            let window = NSWindow(
                contentRect: NSRect(x: -1200, y: -1200, width: 180, height: 24),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: row.background(Color.white).environment(\.colorScheme, .light))
            host.frame = window.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 180, height: 24)
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        func delta(_ a: NSColor, _ b: NSColor) -> CGFloat {
            abs(a.redComponent - b.redComponent)
                + abs(a.greenComponent - b.greenComponent)
                + abs(a.blueComponent - b.blueComponent)
        }
        func color(_ bitmap: NSBitmapImageRep, x: Int, y: Int) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
        }
        let normalImage = try bitmap(isSelected: false, listActive: true, focusRing: false)
        let activeImage = try bitmap(isSelected: true, listActive: true, focusRing: false)
        let inactiveImage = try bitmap(isSelected: true, listActive: false, focusRing: false)
        let focusImage = try bitmap(isSelected: false, listActive: true, focusRing: true)
        let selectedAndFocused = try bitmap(isSelected: true, listActive: true, focusRing: true)
        let displayedImage = try bitmap(
            isSelected: false, listActive: true, focusRing: false, displayed: true
        )
        let selectedAndDisplayed = try bitmap(
            isSelected: true, listActive: true, focusRing: false, displayed: true
        )
        let menuAndSelected = try bitmap(
            isSelected: true, listActive: true, focusRing: false, contextRing: true
        )
        let moveTarget = try bitmap(
            isSelected: false, listActive: true, focusRing: false, isDropTarget: true
        )
        let copyTarget = try bitmap(
            isSelected: true, listActive: true, focusRing: false, isDropTarget: true
        )
        let centerX = normalImage.pixelsWide / 2
        let centerY = normalImage.pixelsHigh / 2
        let neutral = try color(normalImage, x: centerX, y: centerY)
        let active = try color(activeImage, x: centerX, y: centerY)
        let inactive = try color(inactiveImage, x: centerX, y: centerY)
        let focus = try color(focusImage, x: centerX, y: centerY)
        XCTAssertGreaterThan(delta(neutral, active), 0.08)
        XCTAssertGreaterThan(delta(active, inactive), 0.08,
                             "VS Code uses distinct active and inactive Selection fills")
        XCTAssertGreaterThan(delta(neutral, inactive), 0.04)
        XCTAssertLessThan(delta(neutral, focus), 0.03,
                          "Moving the keyboard focus cannot manufacture Selection background")
        let displayed = try color(displayedImage, x: centerX, y: centerY)
        XCTAssertGreaterThan(delta(neutral, displayed), 0.04,
                             "The currently displayed file retains its own subtle fill")
        for image in [selectedAndFocused, selectedAndDisplayed] {
            let center = try color(image, x: centerX, y: centerY)
            XCTAssertLessThan(delta(active, center), 0.03,
                              "Keyboard focus and display cannot override Selection")
        }
        XCTAssertLessThan(delta(neutral, try color(menuAndSelected, x: centerX, y: centerY)),
                          0.03, "A menu target displays only its outline, even when selected")
        for highlighted in [moveTarget, copyTarget] {
            XCTAssertGreaterThan(delta(neutral, try color(highlighted, x: centerX, y: centerY)),
                                 0.07, "A valid drag destination must be visibly filled")
        }
        func changedPixels(_ base: NSBitmapImageRep, _ outlined: NSBitmapImageRep) throws -> Int {
            var count = 0
            for y in 0..<base.pixelsHigh {
                for x in 0..<base.pixelsWide {
                    if try delta(color(base, x: x, y: y),
                                 color(outlined, x: x, y: y)) > 0.07 {
                        count += 1
                    }
                }
            }
            return count
        }
        XCTAssertGreaterThan(try changedPixels(normalImage, focusImage), 8,
                             "Focus outline must render without Selection")
        XCTAssertGreaterThan(try changedPixels(activeImage, selectedAndFocused), 8,
                             "Focus outline must remain visible together with Selection")
        XCTAssertGreaterThan(try changedPixels(normalImage, menuAndSelected), 8,
                             "The menu target must have an outline without a Selection fill")
        XCTAssertGreaterThan(try changedPixels(normalImage, moveTarget), 25,
                             "Move destination must have a distinct row highlight and border")
        XCTAssertGreaterThan(try changedPixels(activeImage, copyTarget), 25,
                             "Copy destination must be visible even above an existing selection")
    }

    func testNativeHighContrastAquaAndDarkAquaPreserveSelectionAndFocusBorders() throws {
        func image(
            appearance: NSAppearance.Name, selected: Bool, focused: Bool
        ) throws -> NSBitmapImageRep {
            let window = NSWindow(
                contentRect: NSRect(x: -1200, y: -1200, width: 180, height: 24),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
            let dark = appearance == .accessibilityHighContrastDarkAqua
            let row = TreeRowSurface(
                depth: 0, scale: 1, displayed: false,
                isSelected: selected, listActive: true, focusRing: focused,
                outerInset: 0, showsGuides: false
            ) { _, layout in
                Color.clear.frame(height: layout.height)
            }
            let host = NSHostingView(rootView: row
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light))
            host.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap
        }
        func distance(_ first: NSColor, _ second: NSColor) -> CGFloat {
            let a = first.usingColorSpace(.sRGB)!
            let b = second.usingColorSpace(.sRGB)!
            return abs(a.redComponent - b.redComponent)
                + abs(a.greenComponent - b.greenComponent)
                + abs(a.blueComponent - b.blueComponent)
        }
        for appearance: NSAppearance.Name in [
            .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
        ] {
            let normal = try image(appearance: appearance, selected: false, focused: false)
            let selection = try image(appearance: appearance, selected: true, focused: false)
            let focus = try image(appearance: appearance, selected: false, focused: true)
            let x = normal.pixelsWide / 2
            let y = normal.pixelsHigh / 2
            let neutral = try XCTUnwrap(normal.colorAt(x: x, y: y))
            XCTAssertGreaterThan(
                try distance(neutral, XCTUnwrap(selection.colorAt(x: x, y: y))), 0.04,
                "The selected row must keep a visible fill in \(appearance.rawValue)"
            )
            XCTAssertLessThan(
                try distance(neutral, XCTUnwrap(focus.colorAt(x: x, y: y))), 0.04,
                "A focused but unselected row must not gain a selection fill"
            )
            var changedBorderPixels = 0
            for row in 0..<min(2, normal.pixelsHigh) {
                for column in 0..<normal.pixelsWide {
                    if try distance(
                        XCTUnwrap(normal.colorAt(x: column, y: row)),
                        XCTUnwrap(focus.colorAt(x: column, y: row))
                    ) > 0.05 {
                        changedBorderPixels += 1
                    }
                }
            }
            XCTAssertGreaterThan(
                changedBorderPixels, 8, "Native high-contrast keyboard focus must paint an outline"
            )
        }
    }

    func testSharedRowVisualPriorityCoversEveryFlagCombinationAcrossAppearancesAndThemes() throws {
        let previousLight = Theme.terminal(dark: false).name
        let previousDark = Theme.terminal(dark: true).name
        defer { Theme.reloadSelection(light: previousLight, dark: previousDark) }
        func render(_ mask: Int, appearance: ColorScheme) throws -> (center: NSColor, border: NSColor) {
            let window = NSWindow(contentRect: NSRect(x: -1200, y: -1200, width: 180, height: 24),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: Color.clear
                .modifier(RowHighlightStyle(isSelected: mask & 1 != 0, listActive: mask & 2 != 0,
                    displayed: mask & 4 != 0, focusRing: mask & 8 != 0,
                    contextRing: mask & 16 != 0, hovering: mask & 32 != 0))
                .background(appearance == .dark ? Color.black : Color.white)
                .environment(\.colorScheme, appearance))
            host.frame = NSRect(x: 0, y: 0, width: 180, height: 24)
            window.contentView = host
            window.orderFront(nil)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return (
                try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB)),
                try XCTUnwrap(image.colorAt(x: 1, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            )
        }
        func distance(_ first: NSColor, _ second: NSColor) -> CGFloat {
            abs(first.redComponent - second.redComponent) + abs(first.greenComponent - second.greenComponent)
                + abs(first.blueComponent - second.blueComponent)
        }
        for (light, dark) in [(Theme.defaultLightThemeName, Theme.defaultDarkThemeName), ("Ayu Light", "Dracula")] {
            Theme.reloadSelection(light: light, dark: dark)
            for appearance in [ColorScheme.light, .dark] {
                var reference: [Int: (center: NSColor, border: NSColor)] = [:]
                for mask in [0, 1, 3, 4, 32, 8, 9, 11, 12] {
                    reference[mask] = try render(mask, appearance: appearance)
                }
                for mask in 0..<64 {
                    let selected = mask & 1 != 0
                    let focused = mask & 8 != 0
                    let context = mask & 16 != 0
                    let fill: Int = if context { 0 }
                        else if selected { mask & 2 != 0 ? 3 : 1 }
                        else if mask & 4 != 0 { 4 }
                        else if mask & 32 != 0 && !focused { 32 }
                        else { 0 }
                    let expected = try XCTUnwrap(reference[fill | (focused || context ? 8 : 0)])
                    let actual = try render(mask, appearance: appearance)
                    XCTAssertLessThan(distance(actual.center, expected.center), 0.015,
                                      "\(light)/\(dark), \(appearance), mask=\(mask), fill")
                    XCTAssertLessThan(distance(actual.border, expected.border), 0.015,
                                      "\(light)/\(dark), \(appearance), mask=\(mask), border")
                }
            }
        }
    }

    func testSharedPathTreeRepeatedDisclosureAtOneTenAndHundredThousandRows() {
        for count in [1_000, 10_000, 100_000] {
            let files = (0..<count).map { index in
                TreeDisplayModel.Row(name: "file-\(index).swift",
                    path: "Sources/group-\(index / (count / 10))/nested/file-\(index).swift",
                    isDirectory: false, status: .modified)
            }
            let tree = TreeDisplayModel.PathTree(files, section: "history")
            let expanded = tree.rows(collapsed: [])
            let foldedKeys = Set((0..<10).map { "history:Sources/group-\($0)/nested" })
            let folded = tree.rows(collapsed: foldedKeys)
            XCTAssertEqual(expanded.count, count + 11)
            XCTAssertEqual(folded.count, 11)
            XCTAssertTrue(folded.dropFirst().allSatisfy { $0.isDirectory && !$0.isExpanded })
            XCTAssertEqual(expanded.filter { !$0.isDirectory }.count, count)
            var open: [Double] = [], closed: [Double] = []
            for _ in 0..<30 {
                var start = CFAbsoluteTimeGetCurrent()
                let reopened = tree.rows(collapsed: [])
                open.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                XCTAssertEqual(reopened.count, expanded.count)
                start = CFAbsoluteTimeGetCurrent()
                let refolded = tree.rows(collapsed: foldedKeys)
                closed.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                XCTAssertEqual(refolded, folded)
            }
            XCTAssertEqual(tree.rows(collapsed: []), expanded)
            let partial = tree.rows(collapsed: ["history:Sources/group-0/nested"])
            XCTAssertEqual(partial.count, expanded.count - count / 10)
            print("PATH_TREE_DISCLOSURE count=\(count) open_median=\(open.sorted()[15]) open_p95=\(open.sorted()[28]) open_max=\(open.max()!) folded_median=\(closed.sorted()[15]) folded_p95=\(closed.sorted()[28]) folded_max=\(closed.max()!)")
        }
    }

}

@MainActor
final class FileTreeProjectionTests: FileTreeFixture {
    func testFailedDirectoryRefreshReportsFailureWithoutDiscardingTrustedRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.txt")
        let added = root.appendingPathComponent("added.txt")
        try Data("old".utf8).write(to: original)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()

        let initial = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(initial)
        XCTAssertTrue(tree.items.contains { $0.path == original.path })

        try Data("new".utf8).write(to: added)
        await backend.setUnavailable(true)
        let failed = await tree.sync(root: root.path, backend: backend)
        XCTAssertFalse(failed, "A missing remote batch response must restore watcher fallback polling")
        XCTAssertTrue(tree.items.contains { $0.path == original.path })
        XCTAssertFalse(tree.items.contains { $0.path == added.path })

        await backend.setUnavailable(false)
        let recovered = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(recovered)
        XCTAssertTrue(tree.items.contains { $0.path == added.path })
    }

    func testConcurrentSameTargetSyncReportsTheCompletedReadInsteadOfFalseFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("real.swift")
        try Data("actual directory entry".utf8).write(to: file)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await backend.delay(root.path)
        let first = Task { await tree.sync(root: root.path, backend: backend) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaiting = await backend.awaitingDirectory
        XCTAssertTrue(awaiting, "The first read must be pending before a second Files refresh")
        let release = Task {
            try? await Task.sleep(for: .milliseconds(100))
            await backend.release()
        }
        let secondSucceeded = await tree.sync(root: root.path, backend: backend)
        await release.value
        let firstSucceeded = await first.value
        XCTAssertTrue(firstSucceeded)
        XCTAssertTrue(secondSucceeded,
                      "A coalesced refresh must report its completed disk read, not false failure")
        XCTAssertEqual(tree.rootPath, root.path)
        XCTAssertTrue(tree.items.contains { $0.path == file.path },
                      "Both completed requests must observe the real disk entry")
    }

    func testConcurrentSameTargetSyncKeepsFailedDiskReadAsFailureUntilRecovered() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await backend.delay(root.path)
        await backend.setUnavailable(true)
        let first = Task { await tree.sync(root: root.path, backend: backend) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaiting = await backend.awaitingDirectory
        XCTAssertTrue(awaiting)
        let release = Task {
            try? await Task.sleep(for: .milliseconds(100))
            await backend.release()
        }
        let secondSucceeded = await tree.sync(root: root.path, backend: backend)
        await release.value
        let firstSucceeded = await first.value
        XCTAssertFalse(firstSucceeded)
        XCTAssertFalse(secondSucceeded,
                       "Failed shared SSH reads must not be misreported as healthy")
        await backend.setUnavailable(false)
        let recovered = await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(recovered, "A subsequent successful disk read must recover")
    }

    func testQueuedSameTargetSyncCannotClaimSuccessAfterRootSwitch() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let oldRoot = base.appendingPathComponent("old")
        let newRoot = base.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: oldRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: newRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let oldFile = oldRoot.appendingPathComponent("old.swift")
        let newFile = newRoot.appendingPathComponent("new.swift")
        try Data("old".utf8).write(to: oldFile)
        try Data("new".utf8).write(to: newFile)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await backend.delay(oldRoot.path)
        let first = Task { await tree.sync(root: oldRoot.path, backend: backend) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaiting = await backend.awaitingDirectory
        XCTAssertTrue(awaiting)
        let replacement = Task {
            try? await Task.sleep(for: .milliseconds(100))
            let succeeded = await tree.sync(root: newRoot.path, backend: backend)
            await backend.release()
            return succeeded
        }
        let outdated = await tree.sync(root: oldRoot.path, backend: backend)
        let newSucceeded = await replacement.value
        let firstSucceeded = await first.value
        XCTAssertFalse(outdated, "A queued old-root refresh cannot validate the new workspace")
        XCTAssertFalse(firstSucceeded)
        XCTAssertTrue(newSucceeded)
        XCTAssertEqual(tree.rootPath, newRoot.path)
        XCTAssertTrue(tree.items.contains { $0.path == newFile.path })
        XCTAssertFalse(tree.items.contains { $0.path == oldFile.path },
                       "A late response cannot revive rows from an obsolete root")
    }

    func testFilesDistinguishRealSymbolicLinksWithoutChangingDirectoryType() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.txt")
        try Data("target contents".utf8).write(to: original)

        let directoryLink = root.appendingPathComponent("directory-link")
        let relativeDirectory = root.appendingPathComponent("relative-directory-link")
        let fileLink = root.appendingPathComponent("file-link.txt")
        let dangling = root.appendingPathComponent("dangling.txt")
        let loop = root.appendingPathComponent("cycle")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: folder)
        try FileManager.default.createSymbolicLink(atPath: relativeDirectory.path, withDestinationPath: folder.lastPathComponent)
        try FileManager.default.createSymbolicLink(atPath: fileLink.path, withDestinationPath: original.lastPathComponent)
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "not-present")
        try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: loop.lastPathComponent)

        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let marker = String(localized: "Symbolic Link", table: "Sidebar")
        for (url, isDirectory, isLink) in [
            (folder, true, false), (original, false, false), (directoryLink, true, true),
            (relativeDirectory, true, true), (fileLink, false, true),
            (dangling, false, true), (loop, false, true)
        ] {
            let row = try XCTUnwrap(tree.visibleItem(at: url.path))
            XCTAssertEqual(row.isDirectory, isDirectory, url.lastPathComponent)
            XCTAssertEqual(row.accessibilityLabel, isLink ? row.name + ", " + marker : row.name)
        }
        XCTAssertTrue(tree.hasVisibleDirectorySymlinks)
        let requests = await backend.requests
        XCTAssertEqual(requests, [root.path: 1], "Closed and unresolved symlinks are not enumerated")
        let file = FileTab(path: fileLink.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        defer { file.retireContent() }
        try await file.waitForText()
        XCTAssertEqual(file.text, "target contents")
        let identity = try XCTUnwrap(tree.visibleItem(at: fileLink.path)).id
        try FileManager.default.removeItem(at: fileLink)
        try Data("replacement".utf8).write(to: fileLink)
        await tree.sync(root: root.path, backend: backend)
        let replacement = try XCTUnwrap(tree.visibleItem(at: fileLink.path))
        XCTAssertEqual(replacement.id, identity, "Link metadata changes should not replace the row identity")
        XCTAssertEqual(replacement.accessibilityLabel, fileLink.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: original), Data("target contents".utf8))
    }

    func testPaletteRootMatchingRejectsSamePathFromAnotherMachine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let local = PanelContext(
            identity: .init(project: id, workspace: nil, directory: root.path),
            backend: LocalWorkspaceBackend.shared
        )
        let remote = PanelContext(
            identity: .init(project: id, workspace: "ssh:fixture", directory: root.path),
            backend: CountingFileBackend()
        )
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: local.backend, scope: local.scope,
                        panelIdentity: local.identity, connectionRevision: local.connectionRevision)
        XCTAssertTrue(tree.matchesIndexTarget(root: root.path, context: local))
        XCTAssertFalse(tree.matchesIndexTarget(root: root.path, context: remote),
                       "Equal path strings on different machines are never the same file-index root")
        await tree.sync(root: root.path, backend: remote.backend, scope: remote.scope,
                        panelIdentity: remote.identity, connectionRevision: remote.connectionRevision)
        XCTAssertTrue(tree.matchesIndexTarget(root: root.path, context: remote))
        XCTAssertFalse(tree.matchesIndexTarget(root: root.path, context: local))
    }

    func testExternalRefreshOnlyChangesFileIndexRevisionOnNewDiskContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.swift")
        let second = root.appendingPathComponent("second.swift")
        try Data("first".utf8).write(to: first)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let initial = tree.contentRevision
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.contentRevision, initial,
                       "Unchanged refresh must not reindex an open Command Palette")

        try Data("second".utf8).write(to: second)
        await backend.setUnavailable(true)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.contentRevision, initial,
                       "A missing remote listing is not a directory deletion")
        XCTAssertFalse(tree.items.contains { $0.path == second.path })
        await backend.setUnavailable(false)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertGreaterThan(tree.contentRevision, initial)
        XCTAssertTrue(tree.items.contains { $0.path == second.path })
        let afterCreation = tree.contentRevision
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.contentRevision, afterCreation)
        try FileManager.default.removeItem(at: first)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertGreaterThan(tree.contentRevision, afterCreation)
        XCTAssertFalse(tree.items.contains { $0.path == first.path })
    }

    func testPinnedSSHReconnectKeepsTrustedRowsIfNewChannelCannotListRoot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldFile = root.appendingPathComponent("old.swift")
        let newFile = root.appendingPathComponent("new.swift")
        try Data("original".utf8).write(to: oldFile)

        let backend = CountingFileBackend()
        let identity = PanelContext.Identity(
            project: UUID(), workspace: "ssh:fixture", directory: root.path
        )
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend,
                        scope: "ssh:fixture", panelIdentity: identity, connectionRevision: 1)
        let row = try XCTUnwrap(tree.items.first { $0.path == oldFile.path })
        tree.select(row)
        tree.selectForContextMenu(row)
        let drag = try XCTUnwrap(tree.beginDrag(for: row))
        await backend.setUnavailable(true)
        await tree.sync(root: root.path, backend: backend,
                        scope: "ssh:fixture", panelIdentity: identity, connectionRevision: 2)
        XCTAssertEqual(tree.items.map(\.path), [oldFile.path],
                       "An unreadable new SSH channel must preserve the last trustworthy tree")
        XCTAssertEqual(tree.selectedPath, oldFile.path,
                       "Reconnection alone must not discard the current cursor")
        XCTAssertEqual(tree.selectedPaths, [oldFile.path],
                       "An unreadable new channel retains the last trustworthy Selection")
        XCTAssertNil(tree.contextMenuTargetPath)
        XCTAssertFalse(tree.hasActiveDrag, "A drag cannot survive replacement of its SSH channel")
        XCTAssertFalse(tree.consumeDrag(nonce: drag.nonce, paths: drag.paths))
        let destination = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let denied = await tree.performFileOperation(
            .move, paths: [oldFile.path], into: destination.path
        )
        XCTAssertTrue(denied.succeeded.isEmpty)
        XCTAssertFalse(denied.failures.isEmpty,
                       "Old rows must remain visible but not editable on an unverified connection")
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("old.swift").path))
        let deniedRename = await tree.rename(row, to: "unsafe.swift")
        XCTAssertNil(deniedRename)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFile.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("unsafe.swift").path))
        let deniedCopy = await tree.performFileOperation(
            .copy, paths: [oldFile.path], into: destination.path
        )
        XCTAssertTrue(deniedCopy.succeeded.isEmpty,
                      "Stale SSH rows must not start a copy into an unverified destination")
        XCTAssertFalse(deniedCopy.failures.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent("old.swift").path))
        await tree.beginNewFile(in: root.path)
        let deniedCreate = await tree.commitDraft(name: "stale-file.swift")
        XCTAssertNil(deniedCreate)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("stale-file.swift").path))
        await tree.cancelDraft()
        await tree.beginNewFolder(in: root.path)
        _ = await tree.commitDraft(name: "stale-folder")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("stale-folder").path))
        await tree.cancelDraft()

        await backend.setUnavailable(false)
        try FileManager.default.removeItem(at: oldFile)
        try Data("replacement".utf8).write(to: newFile)
        await tree.sync(root: root.path, backend: backend,
                        scope: "ssh:fixture", panelIdentity: identity, connectionRevision: 2)
        XCTAssertEqual(tree.items.map(\.path), [destination.path, newFile.path],
                       "Only a successful new listing may replace preserved rows")
        XCTAssertFalse(tree.selectedPaths.contains(oldFile.path))
        let verifiedCopy = await tree.performFileOperation(
            .copy, paths: [newFile.path], into: destination.path
        )
        XCTAssertTrue(verifiedCopy.failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("new.swift")),
                       Data("replacement".utf8))
        await tree.beginNewFile(in: root.path)
        let verifiedCreate = await tree.commitDraft(name: "verified.swift")
        XCTAssertEqual(verifiedCreate, root.appendingPathComponent("verified.swift").path)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("verified.swift")), Data())
        await tree.beginNewFolder(in: root.path)
        _ = await tree.commitDraft(name: "verified-folder")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("verified-folder").path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testSamePinnedSSHIdentityNewConnectionRefreshDoesNotWaitForOldBackend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldFile = root.appendingPathComponent("old.swift")
        let newFile = root.appendingPathComponent("new.swift")
        try Data("old".utf8).write(to: oldFile)
        let backend = CountingFileBackend()
        let identity = PanelContext.Identity(
            project: UUID(), workspace: "ssh:fixture", directory: root.path
        )
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend,
                        scope: "ssh:fixture", panelIdentity: identity, connectionRevision: 1)
        await backend.delay(root.path)
        let oldRefresh = Task {
            await tree.sync(root: root.path, backend: backend,
                            scope: "ssh:fixture", panelIdentity: identity, connectionRevision: 1)
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let blocked = await backend.awaitingDirectory
        XCTAssertTrue(blocked)
        try FileManager.default.removeItem(at: oldFile)
        try Data("new".utf8).write(to: newFile)

        await tree.sync(root: root.path, backend: backend,
                        scope: "ssh:fixture", panelIdentity: identity, connectionRevision: 2)
        XCTAssertTrue(tree.items.contains { $0.path == newFile.path },
                      "Fresh connection must not wait for previous SSH request to time out")
        XCTAssertFalse(tree.items.contains { $0.path == oldFile.path })
        await backend.release()
        await oldRefresh.value
        XCTAssertTrue(tree.items.contains { $0.path == newFile.path },
                      "Late data from the old channel must not replace new results")
        XCTAssertFalse(tree.items.contains { $0.path == oldFile.path })
    }

    func testFilesExcludeGlobAnchoringUnicodeAndInvalidRules() throws {
        func excludes(_ path: String, patterns: [String], ignoreCase: Bool = true) throws -> Bool {
            try FilesExcludeGlob(patterns).excludes(path, ignoreCase: ignoreCase)
        }
        let patterns = ["**/.git", "**/node_modules", "src/**/build?.log"]
        XCTAssertTrue(try excludes(".git", patterns: patterns))
        XCTAssertTrue(try excludes("src/inner/.git", patterns: patterns))
        XCTAssertTrue(try excludes("node_modules", patterns: patterns))
        XCTAssertTrue(try excludes("src/x/node_modules", patterns: patterns))
        XCTAssertTrue(try excludes("src/build1.log", patterns: patterns))
        XCTAssertTrue(try excludes("src/a/b/buildZ.log", patterns: patterns))
        XCTAssertFalse(try excludes("build1.log", patterns: patterns))
        XCTAssertFalse(try excludes("src/build11.log", patterns: patterns))
        XCTAssertFalse(try excludes(".gitignore", patterns: patterns))
        XCTAssertTrue(try excludes("rapport.log", patterns: ["*.log"]))
        XCTAssertFalse(try excludes("notes/rapport.log", patterns: ["*.log"]))
        XCTAssertTrue(try excludes("notes/rapport.log", patterns: ["**/*.log"]))
        XCTAssertTrue(try excludes("notes/café.txt", patterns: ["notes/cafe\u{301}.txt"]))
        XCTAssertTrue(try excludes("folder/a b.swift", patterns: ["**/a b.swift"]))
        XCTAssertTrue(try excludes("folder/CAFÉ.txt", patterns: ["**/cafe\u{301}.txt"]))
        XCTAssertFalse(try excludes("folder/CAFÉ.txt", patterns: ["**/cafe\u{301}.txt"], ignoreCase: false))
        let mixed = try FilesExcludeGlob(["**/{cache,build}", "src/**/*.log", "!cache/keep"])
        XCTAssertTrue(mixed.excludes("cache/private/item.swift"))
        XCTAssertFalse(mixed.excludes("cache/keep/item.swift"))
        XCTAssertTrue(mixed.excludes("src/nested/debug.log"))
        XCTAssertFalse(mixed.excludes("src/building/item.swift"))
        XCTAssertFalse(try excludes("folder/a b.swift", patterns: ["**/ a b.swift"]))
        XCTAssertTrue(try excludes("src/Build3.LOG", patterns: ["src/{build[1-9],output}.log"]))
        XCTAssertFalse(try excludes("src/Build3.LOG", patterns: ["src/{build[1-9],output}.log"], ignoreCase: false))
        XCTAssertTrue(try excludes("src/output.log", patterns: ["src/{build[1-9],output}.log"]))
        XCTAssertFalse(try excludes("src/buildA.log", patterns: ["src/{build[1-9],output}.log"]))
        XCTAssertTrue(try excludes("src/routes/[id]/page.swift", patterns: ["src/routes/[[]id[]]/**"]))
        XCTAssertTrue(try excludes("more/a.html", patterns: ["{**/*.html,**/*.txt}"]))
        XCTAssertFalse(try excludes("folder/readme.md", patterns: []))
        let metadataRules = try FilesExcludeGlob(["**/.git", "!.GIT/hooks", "!**/first.log"])
        XCTAssertTrue(metadataRules.excludes(".git/hooks/first.log", ignoreCase: false))
        XCTAssertFalse(metadataRules.excludes(".git/hooks/first.log", ignoreCase: true))
        for invalid in ["", "/tmp", "../a", "foo/../bar", "foo//bar",
                        "./foo", "bar[0-9", "{foo,bar", "a\\b", "!/tmp", "!"] {
            XCTAssertThrowsError(try FilesExcludeGlob([invalid]), "Accepted: \(invalid)")
        }
        XCTAssertNoThrow(try FilesExcludeGlob(["**/.git", "src/**/foo?.log", " a ",
                                                         "{foo,bar}", "bar[0-9]", "folder/"]))
    }

    func testDirectoryChildVisibilityMatchesFullPathsWithoutChangingUnicodeRules() throws {
        let patterns = [
            FilesExcludeGlob.defaults,
            try FilesExcludeGlob(["**/cache", "**/café", "**/ος", "**/k"]),
            try FilesExcludeGlob(["**/cache", "**/*.log", "!cache/keep", "src/build", "src/**/data?.txt"]),
            try FilesExcludeGlob([])
        ]
        let prefixes = ["", "src/", "src/CACHE/", "词/子/", "a/cafe\u{301}/", "a/ος/", "a/OΣ/",
                        "a/K/", ".GIT/", ".git/", "a/\u{0600}/", "a/\u{0600}/b/"]
        let names = ["keep", "CACHE", "index.swift", "build", "log.log", ".GIT", ".DS_Store", "Thumbs.db",
                     "café", "cafe\u{301}", "中.txt", "\u{301}first", "Σ", "K", "👩‍💻", "a/b", ""]
        for rules in patterns {
            for ignoreCase in [false, true] {
                for prefix in prefixes {
                    let visible = rules.visibilityForChildren(of: prefix, ignoreCase: ignoreCase)
                    for name in names {
                        for directory in [false, true] {
                            let exact = rules.isVisible(prefix + name, directory: directory, ignoreCase: ignoreCase)
                            XCTAssertEqual(visible(name, directory), exact,
                                           "prefix=\(prefix.debugDescription) name=\(name.debugDescription) directory=\(directory) ignoreCase=\(ignoreCase) rules=\(rules.patterns)")
                        }
                    }
                }
            }
        }
    }

    func testFilesExcludeExceptionsKeepOnlyReachableBranches() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = directory.appendingPathComponent("project")
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = ["cache/kept/first.log", "cache/kept/hidden.log", "cache/private/other.log",
                     ".git/objects/first.log", ".git/hooks/example", "nested/.DS_Store", "node_modules/plugin"]
        for path in paths {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
        let settings = AppSettings(configURL: directory.appendingPathComponent("config.toml"))
        let backend = CountingFileBackend()
        let tree = FileTreeModel(settings: settings)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertNotNil(tree.items.first { $0.name == "node_modules" })
        XCTAssertFalse(tree.items.contains { $0.name == ".git" })
        let hidden = root.appendingPathComponent("nested/.DS_Store").path
        let defaultReveal = await tree.revealFile(hidden, automatically: true)
        XCTAssertFalse(defaultReveal)

        let defaults = AppSettings.defaultFilesExclude
        try settings.applyFilesExclude(defaults + ["!**/first.log", "cache"])
        await tree.refreshVisibility()
        let first = root.appendingPathComponent("cache/kept/first.log").path
        let revealed = await tree.revealFile(first, automatically: true)
        XCTAssertTrue(revealed, "The exception, not Show Excluded, keeps its ancestors accessible")
        XCTAssertFalse(tree.showExcluded)
        XCTAssertFalse(tree.items.contains { $0.name == "hidden.log" || $0.name == ".git" })
        let requests = await backend.requests
        XCTAssertNil(requests[root.appendingPathComponent(".git").path],
                     "Broad exceptions must not enumerate the repository's metadata")

        try settings.applyFilesExclude(defaults + ["cache", "!cache/kept", "**/*.log", "!.git/hooks"])
        await tree.refreshVisibility()
        XCTAssertTrue(tree.items.contains { $0.name == "hidden.log" },
                      "An excepted folder restores its whole subtree regardless of the rule order")
        XCTAssertFalse(tree.items.contains { $0.name == "private" || $0.name == "objects" })
        let hook = root.appendingPathComponent(".git/hooks/example").path
        let hookRevealed = await tree.revealFile(hook, automatically: true)
        XCTAssertTrue(hookRevealed)
        XCTAssertFalse(tree.showExcluded)
        XCTAssertFalse(tree.items.contains { $0.name == "objects" })
    }

    func testFilesExcludeVisibilityTogglePreservesCachedDirectoryListings() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let config = fixture.appendingPathComponent("settings/config.toml")
        let root = fixture.appendingPathComponent("tree")
        for dir in [".git", ".visible", "node_modules", "folder", "folder/nested"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(dir), withIntermediateDirectories: true
            )
        }
        for file in ["folder/readme.md", "folder/nested/check.log"] {
            try Data("content".utf8).write(to: root.appendingPathComponent(file))
        }
        defer { try? FileManager.default.removeItem(at: fixture) }

        let settings = AppSettings(configURL: config)
        let backend = CountingFileBackend()
        let tree = FileTreeModel(settings: settings)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertFalse(tree.items.contains { $0.name == ".git" })
        XCTAssertTrue(tree.items.contains { $0.name == ".visible" })
        XCTAssertTrue(tree.items.contains { $0.name == "node_modules" })
        let folder = try XCTUnwrap(tree.items.first { $0.path == root.appendingPathComponent("folder").path })
        await tree.toggle(folder)
        XCTAssertTrue(tree.items.contains { $0.path == root.appendingPathComponent("folder/readme.md").path })
        let initialRequests = await backend.requests

        try settings.applyFilesExclude(["**/.git", "folder", "node_modules"])
        await tree.refreshVisibility()
        XCTAssertFalse(tree.items.contains { $0.path == folder.path })
        XCTAssertFalse(tree.items.contains { $0.name == "node_modules" })
        let hiddenRequests = await backend.requests
        XCTAssertEqual(hiddenRequests, initialRequests,
                       "Visibility changes must reproject raw cached directory entries")

        try settings.applyFilesExclude(["**/.git"])
        await tree.refreshVisibility()
        XCTAssertTrue(tree.items.contains { $0.path == folder.path })
        XCTAssertTrue(tree.items.contains { $0.path == root.appendingPathComponent("folder/readme.md").path })
        XCTAssertTrue(tree.items.contains { $0.name == "node_modules" })
        let unhiddenRequests = await backend.requests
        XCTAssertEqual(unhiddenRequests, initialRequests,
                       "Unhiding an expanded directory must not list it again")

        await tree.setShowExcluded(true)
        let gitFolder = try XCTUnwrap(tree.items.first { $0.name == ".git" })
        let beforeOpening = await backend.requests
        XCTAssertNil(beforeOpening[gitFolder.path], "Revealing a collapsed folder must not read it")
        await tree.toggle(gitFolder)
        XCTAssertEqual(settings.filesExclude, ["**/.git"])
        await tree.setShowExcluded(false)
        XCTAssertFalse(tree.items.contains { $0.name == ".git" })
        var expectedRequests = initialRequests
        expectedRequests[root.appendingPathComponent(".git").path] = 1
        let finalRequests = await backend.requests
        XCTAssertEqual(finalRequests, expectedRequests,
                       "A newly revealed directory may be listed once; cached ones must not re-list")
    }

    func testFilesExcludeChangedWhileDirectoryReadIsPendingUsesLatestProjection() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = fixture.appendingPathComponent("project")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".git"), withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("logs"), withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: fixture) }
        let settings = AppSettings(configURL: fixture.appendingPathComponent("settings.toml"))
        let backend = CountingFileBackend()
        await backend.delay(root.path)
        let tree = FileTreeModel(settings: settings)
        let read = Task { await tree.sync(root: root.path, backend: backend) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaiting = await backend.awaitingDirectory
        XCTAssertTrue(awaiting, "The original tree query must still be in flight")
        try settings.applyFilesExclude([])
        await tree.refreshVisibility()
        await backend.release()
        await read.value
        XCTAssertTrue(tree.items.contains { $0.name == ".git" },
                      "An old query must not overwrite the newer visibility rules")
        XCTAssertTrue(tree.items.contains { $0.name == "logs" })
    }

    func testRevealFileExpandsHiddenAncestorsWithoutPersistingShowExcluded() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = fixture.appendingPathComponent("project")
        let nested = root.appendingPathComponent("hidden/a/b")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let target = nested.appendingPathComponent("code.swift")
        let sibling = nested.appendingPathComponent("other.swift")
        try Data("let x = 1".utf8).write(to: target)
        try Data("let y = 2".utf8).write(to: sibling)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let settings = AppSettings(configURL: fixture.appendingPathComponent("settings.toml"))
        try settings.applyFilesExclude(["hidden"])
        let tree = FileTreeModel(settings: settings)
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertFalse(tree.items.contains { $0.path == target.path })
        XCTAssertFalse(tree.showExcluded)

        let automatic = await tree.revealFile(target.path, automatically: true)
        XCTAssertFalse(automatic, "Auto Reveal must respect the configured exclusions")
        XCTAssertNil(tree.selectedPath)
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        XCTAssertFalse(tree.showExcluded)

        let revealed = await tree.revealFile(target.path)
        XCTAssertTrue(revealed)
        XCTAssertEqual(tree.selectedPath, target.path)
        XCTAssertTrue(tree.items.contains { $0.path == target.path })
        XCTAssertFalse(tree.showExcluded)
        XCTAssertFalse(tree.items.contains { $0.path == sibling.path })
        XCTAssertEqual(settings.filesExclude, ["hidden"])
        XCTAssertTrue(tree.items.contains { $0.path == nested.path })

        await tree.setShowExcluded(true)
        XCTAssertTrue(tree.items.contains { $0.path == sibling.path })
        await tree.setShowExcluded(false)
        XCTAssertFalse(tree.items.contains { $0.path == target.path })
        XCTAssertEqual(settings.filesExclude, ["hidden"], "Reveal must never change persisted rules")
    }

    func testDisplayedExcludedFilesProjectOnlyTheirRowsAndReuseCachedListings() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = fixture.appendingPathComponent("project")
        let hidden = root.appendingPathComponent("Hidden")
        let similarRoot = fixture.appendingPathComponent("project-other")
        for directory in [hidden, similarRoot] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: fixture) }
        let a = hidden.appendingPathComponent("A.swift")
        let b = hidden.appendingPathComponent("B.swift")
        let c = hidden.appendingPathComponent("C.swift")
        let outside = similarRoot.appendingPathComponent("outside.swift")
        let escaped = hidden.appendingPathComponent("escape.swift")
        for file in [a, b, c, outside] { try Data("content".utf8).write(to: file) }
        try FileManager.default.createSymbolicLink(at: escaped, withDestinationURL: outside)
        let settings = AppSettings(configURL: fixture.appendingPathComponent("settings.toml"))
        try settings.applyFilesExclude(["hidden"])
        let backend = CountingFileBackend()
        let context = PanelContext(identity: .init(project: UUID(), workspace: nil, directory: root.path),
                                   backend: backend)
        let tree = FileTreeModel(settings: settings)
        await tree.sync(root: root.path, backend: backend, panelIdentity: context.identity)
        XCTAssertFalse(tree.items.contains { $0.path == hidden.path })

        await tree.updateDisplayedFiles([a.path, escaped.path, outside.path, hidden.path + "/../Hidden/C.swift"],
                                        in: context)
        let opened = await tree.revealFile(a.path, automatically: true)
        XCTAssertTrue(opened)
        XCTAssertEqual(tree.selectedPaths, [a.path])
        XCTAssertTrue(tree.items.contains { $0.path == hidden.path })
        XCTAssertFalse(tree.items.contains { [b.path, c.path, escaped.path, outside.path].contains($0.path) })
        XCTAssertFalse(tree.showExcluded)

        let listed = await backend.requests
        await tree.updateDisplayedFiles([a.path, b.path], in: context)
        XCTAssertTrue(tree.items.contains { $0.path == a.path })
        XCTAssertTrue(tree.items.contains { $0.path == b.path })
        XCTAssertFalse(tree.items.contains { $0.path == c.path })
        XCTAssertEqual(tree.selectedPaths, [a.path], "A split's visibility must not select its file")
        await tree.updateDisplayedFiles([b.path], in: context)
        XCTAssertFalse(tree.items.contains { $0.path == a.path })
        XCTAssertTrue(tree.items.contains { $0.path == b.path })
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        await tree.updateDisplayedFiles([], in: context)
        XCTAssertFalse(tree.items.contains { $0.path == hidden.path })
        let finalListings = await backend.requests
        XCTAssertEqual(finalListings, listed, "Switching displayed files only reprojects unchanged listings")
        let newer = hidden.appendingPathComponent("newer.swift")
        try Data("created after the directory was listed".utf8).write(to: newer)
        await tree.updateDisplayedFiles([newer.path], in: context)
        XCTAssertTrue(tree.items.contains { $0.path == newer.path }, "An actual document can postdate a cold/stale listing")
        var refreshed = finalListings
        refreshed[hidden.path, default: 0] += 1
        let finalWithNewFile = await backend.requests
        XCTAssertEqual(finalWithNewFile, refreshed, "Only the stale parent should be listed again")
        await tree.setShowExcluded(true)
        XCTAssertTrue(tree.items.contains { $0.path == c.path })
        await tree.setShowExcluded(false)
        XCTAssertTrue(tree.items.contains { $0.path == newer.path })
        XCTAssertFalse(tree.items.contains { $0.path == c.path })
        XCTAssertEqual(settings.filesExclude, ["hidden"])
    }

    func testDisplayedExcludedRemoteSymlinkNeverRevealsAnOutsideTarget() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = fixture.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let inside = root.appendingPathComponent("inside.txt")
        let outside = fixture.appendingPathComponent("outside.txt")
        try Data("inside".utf8).write(to: inside)
        try Data("outside".utf8).write(to: outside)
        let confined = root.appendingPathComponent("confined-link")
        let escaping = root.appendingPathComponent("escaping-link")
        try FileManager.default.createSymbolicLink(at: confined, withDestinationURL: inside)
        try FileManager.default.createSymbolicLink(at: escaping, withDestinationURL: outside)
        let backend = CountingFileBackend(followsSymlinkStat: true)
        let settings = AppSettings(configURL: fixture.appendingPathComponent("settings.toml"))
        try settings.applyFilesExclude(["*-link"])
        let context = PanelContext(identity: .init(project: UUID(), workspace: "ssh:fixture",
                                                   directory: root.path), backend: backend)
        let tree = FileTreeModel(settings: settings)
        await tree.sync(root: root.path, backend: backend, scope: context.scope,
                        panelIdentity: context.identity, displayedFiles: [confined.path, escaping.path])
        XCTAssertTrue(tree.items.contains { $0.path == confined.path && $0.isSymlink })
        XCTAssertFalse(tree.items.contains { $0.path == escaping.path })
        let unsafe = await tree.revealFile(escaping.path)
        XCTAssertFalse(unsafe)
        let safe = await tree.revealFile(confined.path, automatically: true)
        XCTAssertTrue(safe)
        XCTAssertEqual(tree.selectedPaths, [confined.path])
    }

    func testDisplayedExcludedFilesFollowLatestProjectionAndWorkspaceIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("first.swift")
        let b = root.appendingPathComponent("next.swift")
        try Data("first".utf8).write(to: a)
        try Data("next".utf8).write(to: b)
        let backend = CountingFileBackend()
        let settings = AppSettings(configURL: root.appendingPathComponent("settings.toml"))
        try settings.applyFilesExclude(["*.swift"])
        let context = PanelContext(identity: .init(project: UUID(), workspace: nil, directory: root.path),
                                   backend: backend)
        let foreign = PanelContext(identity: .init(project: UUID(), workspace: "ssh:fixture", directory: root.path),
                                   backend: backend)
        let tree = FileTreeModel(settings: settings)
        await backend.delay(root.path)
        let load = Task {
            await tree.sync(root: root.path, backend: backend, panelIdentity: context.identity,
                            displayedFiles: [a.path])
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaiting = await backend.awaitingDirectory
        XCTAssertTrue(awaiting)
        await tree.updateDisplayedFiles([b.path], in: context)
        await tree.updateDisplayedFiles([a.path], in: foreign)
        await backend.release()
        _ = await load.value
        XCTAssertFalse(tree.items.contains { $0.path == a.path })
        XCTAssertTrue(tree.items.contains { $0.path == b.path })
        await tree.sync(root: root.path, backend: backend, scope: foreign.scope,
                        panelIdentity: foreign.identity, displayedFiles: [])
        XCTAssertFalse(tree.items.contains { [a.path, b.path].contains($0.path) })
        await tree.updateDisplayedFiles([a.path], in: context)
        XCTAssertFalse(tree.items.contains { $0.path == a.path })
    }

    func testRevealFileRejectsMissingOutsideAndEscapingDirectorySymlinks() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = fixture.appendingPathComponent("project")
        let outside = fixture.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outside.appendingPathComponent("secret.swift"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link"), withDestinationURL: outside
        )
        defer { try? FileManager.default.removeItem(at: fixture) }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let outsideResult = await tree.revealFile(outside.appendingPathComponent("secret.swift").path)
        let missingResult = await tree.revealFile(root.appendingPathComponent("missing.swift").path)
        let rootResult = await tree.revealFile(root.path)
        let escapingLinkResult = await tree.revealFile(
            root.appendingPathComponent("link/secret.swift").path
        )
        XCTAssertFalse(outsideResult)
        XCTAssertFalse(missingResult)
        XCTAssertFalse(rootResult)
        XCTAssertFalse(escapingLinkResult,
                       "A directory symlink must not reveal a file outside the workspace")
        XCTAssertNil(tree.selectedPath)
    }

    func testRevealLocalFileSymlinkSelectsItsOwnRowAndRejectsInvalidTargets() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = fixture.appendingPathComponent("project")
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let target = folder.appendingPathComponent("actual.swift")
        try Data("let value = 1".utf8).write(to: target)
        let link = folder.appendingPathComponent("alias.swift")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let broken = folder.appendingPathComponent("missing.swift")
        try FileManager.default.createSymbolicLink(
            at: broken, withDestinationURL: folder.appendingPathComponent("absent.swift")
        )
        let folderLink = root.appendingPathComponent("directory-link")
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: folder)
        let outside = fixture.appendingPathComponent("outside.swift")
        try Data("outside".utf8).write(to: outside)
        let escaping = folder.appendingPathComponent("external.swift")
        try FileManager.default.createSymbolicLink(at: escaping, withDestinationURL: outside)

        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let selected = await tree.revealFile(link.path)
        XCTAssertTrue(selected, "An open local symlink to a file should reveal the link's own row")
        XCTAssertEqual(tree.selectedPath, link.path)
        XCTAssertTrue(tree.items.contains { $0.path == link.path })
        let missing = await tree.revealFile(broken.path)
        let directory = await tree.revealFile(folderLink.path)
        let outsideTarget = await tree.revealFile(escaping.path)
        XCTAssertFalse(missing)
        XCTAssertFalse(directory)
        XCTAssertFalse(outsideTarget, "File symlinks may not escape the current workspace")
    }

    func testRevealWaitsForExistingRefreshAndSelectsTheRightFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("target.swift")
        try Data("target".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: root) }

        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        await backend.delay(root.path)
        let refresh = Task { await tree.sync(root: root.path, backend: backend) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingDirectory { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let wasAwaiting = await backend.awaitingDirectory
        XCTAssertTrue(wasAwaiting)
        let reveal = Task { await tree.revealFile(file.path) }
        try await Task.sleep(for: .milliseconds(20))
        await backend.release()
        await refresh.value
        let succeeded = await reveal.value
        XCTAssertTrue(succeeded)
        XCTAssertEqual(tree.selectedPath, file.path)
    }
}

@MainActor
final class FileTreeSelectionTests: FileTreeFixture {
    func testDisclosureArrowsApplyOneDirectionToTheMixedSelection() async throws {
        let first = fixture.appendingPathComponent("alpha")
        let second = fixture.appendingPathComponent("目录")
        let outside = fixture.appendingPathComponent("outside")
        let leaf = fixture.appendingPathComponent("readme.txt")
        for directory in [first, second, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: directory.appendingPathComponent("child.txt"))
        }
        try Data().write(to: leaf)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: fixture.path, backend: backend)
        let firstRow = try XCTUnwrap(tree.visibleItem(at: first.path))
        let secondRow = try XCTUnwrap(tree.visibleItem(at: second.path))
        let fileRow = try XCTUnwrap(tree.visibleItem(at: leaf.path))
        await tree.toggle(firstRow)
        tree.select(firstRow)
        tree.select(secondRow, toggling: true)
        tree.select(fileRow, toggling: true)
        let actions = FileTreeKeyboardActions(model: tree, sshHost: nil, isAvailable: { true },
            isCurrent: { true }, activateTarget: { true }, openFile: { _, _ in XCTFail("Disclosing must not open files") },
            canPasteFiles: { false }, onCommand: { _ in XCTFail("Disclosing must not mutate files") })
        func press(_ keyCode: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: keyCode))
            XCTAssertTrue(actions.handleKey(event, focusParentRoot: { XCTFail("Batch must not move the cursor") }))
        }

        XCTAssertTrue(tree.isExpanded(firstRow))
        XCTAssertFalse(tree.isExpanded(secondRow))
        try press(124)
        try await waitForCondition("Both selected directories should show their children") {
            [first, second].allSatisfy { tree.visibleItem(at: $0.appendingPathComponent("child.txt").path) != nil }
        }
        let opened = await backend.lastBatch
        XCTAssertEqual(opened, [second.path])
        try press(123)
        try await waitForCondition("Both selected directories should hide their children") {
            [first, second].allSatisfy { tree.visibleItem(at: $0.appendingPathComponent("child.txt").path) == nil }
        }
        XCTAssertEqual(tree.selectedPaths, [first.path, second.path, leaf.path])
        XCTAssertEqual(tree.selectedPath, leaf.path)
        let requests = await backend.requests
        XCTAssertNil(requests[outside.path])
    }

    func testAutomaticFileRevealCannotReplaceNewerManualMultiSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.swift")
        let last = root.appendingPathComponent("last.swift")
        for file in [first, last] { try Data("source\n".utf8).write(to: file) }

        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let firstRow = try XCTUnwrap(tree.items.first { $0.path == first.path })
        let lastRow = try XCTUnwrap(tree.items.first { $0.path == last.path })
        tree.select(firstRow)
        await backend.delayStat(first.path)
        let pending = Task { await tree.revealFile(first.path, automatically: true) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingStat { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let awaiting = await backend.awaitingStat
        XCTAssertTrue(awaiting, "Auto Reveal must have started before the user changes selection")
        tree.select(lastRow, toggling: true)
        XCTAssertEqual(tree.selectedPaths, [first.path, last.path])
        XCTAssertEqual(tree.selectedPath, last.path)
        await backend.releaseStat()
        let completed = await pending.value
        XCTAssertFalse(completed, "Stale automatic navigation was cancelled, not performed")
        XCTAssertEqual(tree.selectedPaths, [first.path, last.path],
                       "A completed older automatic reveal cannot clear newer manual selection")
        XCTAssertEqual(tree.selectedPath, last.path)
        let explicitlyRevealed = await tree.revealFile(first.path)
        XCTAssertTrue(explicitlyRevealed,
                      "An explicitly requested reveal must still move selection")
        XCTAssertEqual(tree.selectedPaths, [first.path])
    }

    func testAutomaticRevealCannotOverrideSelectionAfterUserReturnsToSameState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.swift")
        let last = root.appendingPathComponent("last.swift")
        for file in [first, last] { try Data("source\n".utf8).write(to: file) }

        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let firstRow = try XCTUnwrap(tree.items.first { $0.path == first.path })
        let lastRow = try XCTUnwrap(tree.items.first { $0.path == last.path })
        tree.select(firstRow)
        await backend.delayStat(last.path)
        let pending = Task { await tree.revealFile(last.path, automatically: true) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if await backend.awaitingStat { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let suspended = await backend.awaitingStat
        XCTAssertTrue(suspended)
        tree.select(lastRow)
        tree.select(firstRow)
        XCTAssertEqual(tree.selectedPath, first.path)
        XCTAssertEqual(tree.selectedPaths, [first.path])
        await backend.releaseStat()
        let applied = await pending.value
        XCTAssertFalse(applied, "An intervening user action must supersede stale auto reveal even after returning to its prior state")
        XCTAssertEqual(tree.selectedPath, first.path)
        XCTAssertEqual(tree.selectedPaths, [first.path])
    }

    func testStaleAutomaticRevealCannotClearNewerContextMenuOrActiveDrag() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.swift")
        let last = root.appendingPathComponent("last.swift")
        for file in [first, last] { try Data("source\n".utf8).write(to: file) }

        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let firstRow = try XCTUnwrap(tree.items.first { $0.path == first.path })
        let lastRow = try XCTUnwrap(tree.items.first { $0.path == last.path })
        tree.select(firstRow)

        func delayedReveal() async -> Task<Bool, Never> {
            await backend.delayStat(first.path)
            let request = Task { await tree.revealFile(first.path, automatically: true) }
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if await backend.awaitingStat { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let pending = await backend.awaitingStat
            XCTAssertTrue(pending, "The old automatic reveal must be waiting on real stat")
            return request
        }

        let menuRequest = await delayedReveal()
        tree.selectForContextMenu(lastRow)
        XCTAssertEqual(tree.contextMenuTargetPath, last.path)
        await backend.releaseStat()
        let menuResult = await menuRequest.value
        XCTAssertFalse(menuResult, "A new context target must cancel stale navigation")
        XCTAssertEqual(tree.contextMenuTargetPath, last.path,
                       "The old automatic reveal must not dismiss the user's menu")
        XCTAssertEqual(tree.selectedPath, first.path)
        tree.dismissContextMenu(target: last.path)

        let dragRequest = await delayedReveal()
        let drag = try XCTUnwrap(tree.beginDrag(for: lastRow))
        XCTAssertTrue(tree.hasActiveDrag)
        await backend.releaseStat()
        let dragResult = await dragRequest.value
        XCTAssertFalse(dragResult, "A new drag must cancel stale navigation")
        XCTAssertTrue(tree.hasActiveDrag,
                      "The old automatic reveal must not cancel a newer file drag")
        XCTAssertTrue(tree.consumeDrag(nonce: drag.nonce, paths: drag.paths),
                      "The active drag must still be valid for its actual target")
    }

    func testLargeDirectoryCursorClampsToVisibleBoundsAndPreservesUnicodeIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<1_024 {
            let path = root.appendingPathComponent(String(format: "entry-%04d.swift", index))
            XCTAssertTrue(FileManager.default.createFile(atPath: path.path, contents: Data()))
        }
        let unicode = ["空格 名字.swift", "emoji-😀.swift", String(repeating: "长", count: 48) + ".swift"]
        for name in unicode {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertEqual(tree.items.count, 1_024 + unicode.count)
        let first = try XCTUnwrap(tree.items.first)
        let last = try XCTUnwrap(tree.items.last)
        XCTAssertEqual(tree.moveSelection(by: tree.items.count + 10)?.path, last.path)
        XCTAssertEqual(tree.moveSelection(by: 1)?.path, last.path)
        XCTAssertEqual(tree.moveSelection(by: -(tree.items.count + 10))?.path, first.path)
        XCTAssertEqual(tree.moveSelection(by: -1)?.path, first.path)
        for name in unicode {
            let path = root.appendingPathComponent(name).path
            let item = try XCTUnwrap(tree.items.first { $0.path == path })
            tree.select(item)
            XCTAssertEqual(tree.selectedPath, path)
        }
        tree.clearSelection()
        XCTAssertNil(tree.selectedPath)
    }

    func testFocusedRowNavigationTracksVisibleItemsAndResetsOnRootChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let otherRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        for name in ["alpha.swift", "beta.swift"] {
            try "let x = 1\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let folder = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "let nested = 1\n".write(to: folder.appendingPathComponent("child.swift"),
                                       atomically: true, encoding: .utf8)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertNil(tree.selectedPath)
        let first = try XCTUnwrap(tree.items.first { !$0.isDraft })
        tree.select(first)
        XCTAssertEqual(tree.selectedPath, first.path)
        let next = try XCTUnwrap(tree.moveSelection(by: 1))
        XCTAssertEqual(tree.selectedPath, next.path)
        XCTAssertEqual(tree.selectedPaths, [first.path],
                       "VS Code keeps Selection while arrow keys move only Focus")
        XCTAssertEqual(tree.selectedOperationPaths, [next.path],
                       "An Edit action follows Focus when it is outside Selection")
        XCTAssertEqual(tree.moveSelection(by: -1)?.path, first.path)
        XCTAssertEqual(tree.selectedPath, first.path)

        let directory = try XCTUnwrap(tree.items.first { $0.path == folder.path })
        XCTAssertNil(tree.nextVisibleChild(of: directory),
                     "Right Arrow on a collapsed directory must not jump to a sibling")
        await tree.toggle(directory)
        let child = try XCTUnwrap(tree.items.first { $0.path == folder.appendingPathComponent("child.swift").path })
        XCTAssertEqual(tree.nextVisibleChild(of: directory)?.path, child.path)
        XCTAssertEqual(tree.visibleParent(of: child)?.path, directory.path)
        XCTAssertNil(tree.visibleParent(of: directory))
        tree.select(child)
        XCTAssertEqual(tree.selectedPath, child.path)
        await tree.toggle(directory)
        XCTAssertEqual(tree.selectedPath, folder.path,
                       "Collapsing a selected descendant should focus the visible ancestor")
        XCTAssertNil(tree.nextVisibleChild(of: directory),
                     "Right Arrow on a collapsed tree must not choose another directory")
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared,
                        scope: "remote-workspace-with-same-directory-string")
        XCTAssertNil(tree.selectedPath, "A machine change with the same pathname must clear selection")
        tree.select(try XCTUnwrap(tree.items.first { !$0.isDraft }))
        await tree.sync(root: otherRoot.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertNil(tree.selectedPath, "A new root must never inherit the old selection")
    }

    func testIndexedRowsAndSelectionExcludeOnlyTheDraft() async throws {
        let root = fixture.appendingPathComponent("draft-projection")
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for url in [folder.appendingPathComponent("inside.txt"), root.appendingPathComponent("outside.txt")] {
            try Data().write(to: url)
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        await tree.beginNewFile(in: folder.path)
        let all = tree.items
        let draftIndex = try XCTUnwrap(all.firstIndex { $0.isDraft })
        XCTAssertGreaterThan(draftIndex, 0)
        XCTAssertLessThan(draftIndex, all.count - 1)
        let actual = all.filter { !$0.isDraft }
        for includingDraft in [false, true] {
            let expected = includingDraft ? all : actual
            XCTAssertEqual(tree.displayRowCount(includingDraft: includingDraft), expected.count)
            for (index, row) in expected.enumerated() {
                XCTAssertEqual(tree.displayRow(at: index, includingDraft: includingDraft).id, row.id)
                XCTAssertEqual(tree.displayRowIndex(of: row.path, includingDraft: includingDraft), index)
            }
        }
        XCTAssertNil(tree.displayRowIndex(of: all[draftIndex].path, includingDraft: false))
        tree.select(actual[0])
        XCTAssertEqual(tree.moveSelection(by: 1)?.id, actual[1].id)
        tree.select(actual[0])
        tree.select(try XCTUnwrap(actual.last), extending: true)
        XCTAssertEqual(tree.selectedPaths, Set(actual.map(\.path)))
        tree.selectAllVisible()
        XCTAssertEqual(tree.selectedOperationPaths, actual.map(\.path))
    }

    func testFileTreeMultiSelectionRespectsVisibleOrderAndKeepsSingleCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["alpha", "beta", "gamma", "delta"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let rows = tree.items
        XCTAssertEqual(rows.count, 4)

        tree.select(rows[0])
        XCTAssertEqual(tree.selectedPaths, [rows[0].path])
        tree.select(rows[2], extending: true)
        XCTAssertEqual(tree.selectedPaths, Set(rows[0...2].map(\.path)))
        XCTAssertEqual(tree.selectedPath, rows[2].path)
        tree.select(rows[1], toggling: true)
        XCTAssertEqual(tree.selectedPaths, [rows[0].path, rows[2].path])
        XCTAssertEqual(tree.selectedPath, rows[1].path)
        XCTAssertEqual(tree.contextSelection(for: rows[2]), [rows[0].path, rows[2].path])
        XCTAssertEqual(tree.contextSelection(for: rows[3]), [rows[3].path])

        tree.select(rows[1])
        _ = tree.moveSelection(by: 1, extending: true)
        _ = tree.moveSelection(by: 1, extending: true)
        XCTAssertEqual(tree.selectedPaths, Set(rows[1...3].map(\.path)))
        _ = tree.moveSelection(by: -1, extending: true)
        XCTAssertEqual(tree.selectedPaths, Set(rows[1...2].map(\.path)))
        tree.selectAllVisible()
        XCTAssertEqual(tree.selectedPaths, Set(rows.map(\.path)))
        tree.clearSelection()
        XCTAssertNil(tree.selectedPath)
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        _ = tree.moveSelection(by: 1)
        XCTAssertTrue(tree.selectedPaths.isEmpty, "Focus navigation never creates Selection")
        XCTAssertEqual(tree.selectedPath, rows[0].path)
        XCTAssertEqual(tree.selectedOperationPaths, [rows[0].path])
        tree.select(rows[2])
        tree.clearExplicitSelection()
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        XCTAssertEqual(tree.selectedPath, rows[2].path,
                       "Escape clears Selection without discarding the keyboard Focus")
        XCTAssertEqual(tree.selectedOperationPaths, [rows[2].path])
        tree.focus(rows[1])
        XCTAssertTrue(tree.selectedPaths.isEmpty,
                      "Focusing a row must not silently create a Selection")
        XCTAssertEqual(tree.selectedPath, rows[1].path)
    }

    func testMouseRangeSelectionPreservesOtherIslandsAndCopiesOnlyItsTargets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b", "c", "d", "e", "文件🙂"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let rows = tree.items
        XCTAssertEqual(rows.count, 6)

        tree.select(rows[0])
        tree.select(rows[2], toggling: true)
        tree.select(rows[4], extending: true)
        XCTAssertEqual(tree.selectedPaths, Set([0, 2, 3, 4].map { rows[$0].path }))
        tree.select(rows[3], extending: true)
        XCTAssertEqual(tree.selectedPaths, Set([0, 2, 3].map { rows[$0].path }))
        tree.select(rows[1], extending: true)
        XCTAssertEqual(tree.selectedPaths, Set([0, 1, 2].map { rows[$0].path }))

        for mask in 0..<(1 << rows.count) {
            let selected = Set(rows.indices.filter { mask & (1 << $0) != 0 })
            for anchor in rows.indices {
                for target in rows.indices {
                    tree.clearSelection()
                    for index in selected.sorted() { tree.select(rows[index], toggling: true) }
                    tree.focus(rows[anchor])
                    let connected = selected.union([anchor])
                    var lower = anchor
                    var upper = anchor
                    while lower > 0 && connected.contains(lower - 1) { lower -= 1 }
                    while upper + 1 < rows.count && connected.contains(upper + 1) { upper += 1 }
                    let expected = selected.subtracting(lower...upper)
                        .union(min(anchor, target)...max(anchor, target))
                    tree.select(rows[target], extending: true)
                    XCTAssertEqual(tree.selectedPaths, Set(expected.map { rows[$0].path }),
                                   "mask=\(mask), anchor=\(anchor), target=\(target)")
                    XCTAssertEqual(tree.selectedPath, rows[target].path)
                    XCTAssertEqual(tree.selectedOperationPaths, expected.sorted().map { rows[$0].path })
                }
            }
        }

        tree.select(rows[0])
        tree.select(rows[2], toggling: true)
        tree.select(rows[4], extending: true)
        let targets = tree.selectedOperationPaths
        let destination = root.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let result = await tree.performFileOperation(.copy, paths: targets, into: destination.path)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(Set(result.succeeded.map(\.source)), Set(targets))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(),
                       targets.map { ($0 as NSString).lastPathComponent }.sorted())
        for path in targets {
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent((path as NSString).lastPathComponent)),
                           try Data(contentsOf: URL(fileURLWithPath: path)))
        }
    }

    func testKeyboardRangeSelectionUsesFocusMembershipAndDoesNotMutateAtEdges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a", "b", "c", "d", "e", "文件🙂"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let rows = tree.items
        XCTAssertEqual(rows.count, 6)
        for mask in 0..<(1 << rows.count) {
            let selected = Set(rows.indices.filter { mask & (1 << $0) != 0 })
            for cursor in rows.indices {
                for direction in [-1, 1] {
                    tree.clearSelection()
                    for index in selected.sorted() { tree.select(rows[index], toggling: true) }
                    tree.focus(rows[cursor])
                    let next = max(0, min(rows.count - 1, cursor + direction))
                    var expected = selected
                    if next != cursor {
                        if selected.contains(next) { expected.remove(cursor) }
                        else { expected.insert(next) }
                    }
                    XCTAssertEqual(tree.moveSelection(by: direction, extending: true)?.path, rows[next].path)
                    XCTAssertEqual(tree.selectedPaths, Set(expected.map { rows[$0].path }),
                                   "mask=\(mask), cursor=\(cursor), direction=\(direction)")
                }
            }
        }
        tree.clearSelection()
        XCTAssertEqual(tree.moveSelection(by: 1, extending: true)?.path, rows[0].path)
        XCTAssertEqual(tree.selectedPaths, [rows[0].path])
        tree.clearSelection()
        XCTAssertEqual(tree.moveSelection(by: -1, extending: true)?.path, rows.last?.path)
        XCTAssertEqual(tree.selectedPaths, [try XCTUnwrap(rows.last).path])

        tree.focus(rows[2])
        tree.selectAllVisible()
        _ = tree.moveSelection(by: 1, extending: true)
        tree.select(rows[5], extending: true)
        XCTAssertEqual(tree.selectedPaths, Set([0, 1, 3, 4, 5].map { rows[$0].path }),
                       "Select All clears Anchor; subsequent mouse Shift starts at the current Focus")
        tree.clearExplicitSelection()
        tree.select(rows[3], extending: true)
        XCTAssertEqual(tree.selectedPaths, Set(rows[3...5].map(\.path)))
    }

    func testContextSelectionPreservesExplicitSelectionWhileTargetingClickedRow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["alpha", "beta", "gamma"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let rows = tree.items
        XCTAssertEqual(rows.count, 3)

        tree.select(rows[0])
        tree.select(rows[2], toggling: true)
        tree.focus(rows[1])
        XCTAssertEqual(tree.selectedPaths, [rows[0].path, rows[2].path])
        XCTAssertEqual(tree.selectedOperationPaths, [rows[0].path, rows[2].path],
                       "VS Code Explorer getContext(true) uses multi-Selection even if Focus is outside")
        tree.selectForContextMenu(rows[0])
        XCTAssertEqual(tree.contextSelection(for: rows[0]), [rows[0].path, rows[2].path],
                       "A right-click inside multi-selection uses the selection")
        XCTAssertEqual(tree.selectedPath, rows[1].path,
                       "Right click cannot replace the current keyboard cursor")
        XCTAssertEqual(tree.selectedOperationPaths, [rows[0].path, rows[2].path],
                       "Context-clicking one of the selected rows keeps the selected set")

        tree.selectForContextMenu(rows[1])
        XCTAssertEqual(tree.contextSelection(for: rows[1]), [rows[1].path],
                       "Right-click outside the selection uses the clicked row")
        XCTAssertEqual(tree.contextMenuTargetPath, rows[1].path)
        XCTAssertEqual(tree.selectedPath, rows[1].path)
        XCTAssertEqual(tree.selectedPaths, [rows[0].path, rows[2].path],
                       "A context click only changes the temporary menu target")
        XCTAssertEqual(tree.contextSelection(for: rows[1]), [rows[1].path],
                       "An unselected context target is still acted on alone")
        tree.dismissContextMenu(target: rows[1].path)
        XCTAssertNil(tree.contextMenuTargetPath,
                     "Canceling the menu must restore ordinary File commands")
        XCTAssertEqual(tree.selectedOperationPaths, [rows[0].path, rows[2].path],
                       "Esc must leave the original explicit selection and Edit target intact")
    }

    func testContextMenuRingHasOneOwnerAndDismissalDoesNotClearNewerTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["alpha", "beta", "gamma"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let rows = tree.items
        tree.select(rows[0])
        XCTAssertNil(tree.contextMenuTargetPath)

        tree.selectForContextMenu(rows[1])
        XCTAssertEqual(tree.contextMenuTargetPath, rows[1].path)
        XCTAssertEqual(tree.selectedPaths, [rows[0].path])
        tree.selectForContextMenu(rows[2])
        XCTAssertEqual(tree.selectedPaths, [rows[0].path])
        XCTAssertEqual(tree.contextMenuTargetPath, rows[2].path,
                       "The next context click must replace the previous outline")
        tree.dismissContextMenu(target: rows[1].path)
        XCTAssertEqual(tree.contextMenuTargetPath, rows[2].path,
                       "A delayed menu-close callback must not clear the newer target")
        tree.dismissContextMenu(target: rows[2].path)
        XCTAssertNil(tree.contextMenuTargetPath,
                     "The context outline must end with its menu")
        tree.selectForContextMenu(rows[1])
        tree.select(rows[0])
        XCTAssertNil(tree.contextMenuTargetPath,
                     "A left click must leave no old context outline")
        tree.selectForContextMenu(rows[1])
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared,
                        scope: "different-machine-with-same-root-path")
        XCTAssertNil(tree.contextMenuTargetPath,
                     "Changing the underlying machine must not retain a context outline")
    }

    func testEscapeClearsSelectionAndInvalidatesPendingFileDrag() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.txt")
        try Data("keep".utf8).write(to: file)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let row = try XCTUnwrap(tree.items.first { $0.path == file.path })
        tree.select(row)
        let oldDrag = try XCTUnwrap(tree.beginDrag(for: row))
        XCTAssertTrue(tree.hasActiveDrag)
        tree.clearExplicitSelection()
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        XCTAssertEqual(tree.selectedPath, file.path, "Escape must retain keyboard focus")
        XCTAssertFalse(tree.hasActiveDrag, "Escape must invalidate the earlier drag payload")
        XCTAssertFalse(tree.consumeDrag(nonce: oldDrag.nonce, paths: oldDrag.paths),
                       "Late drop cannot act on files whose Selection was cancelled")
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
    }

    func testCommandDeselectionStaysEmptyAfterDirectoryRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("selected.txt")
        try Data("unchanged".utf8).write(to: file)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let row = try XCTUnwrap(tree.items.first { $0.path == file.path })
        tree.select(row)
        tree.select(row, toggling: true)
        XCTAssertEqual(tree.selectedPath, file.path, "Keyboard cursor must remain independent")
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        XCTAssertEqual(tree.selectedPath, file.path)
        XCTAssertTrue(tree.selectedPaths.isEmpty,
                      "Refresh must not reselect an explicitly deselected row")
        XCTAssertEqual(tree.selectedOperationPaths, [file.path],
                       "With no Selection the VS Code command context uses Focus")
    }

    func testFileTreeMultiSelectionTracksCollapseRenameAndWorkspaceSwitch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let child = folder.appendingPathComponent("child.swift")
        try Data().write(to: child)
        let sibling = root.appendingPathComponent("z.swift")
        try Data().write(to: sibling)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let dir = try XCTUnwrap(tree.items.first { $0.path == folder.path })
        await tree.toggle(dir)
        let childRow = try XCTUnwrap(tree.items.first { $0.path == child.path })
        let siblingRow = try XCTUnwrap(tree.items.first { $0.path == sibling.path })
        tree.select(childRow)
        tree.select(siblingRow, toggling: true)
        XCTAssertEqual(tree.selectedPaths.count, 2)
        XCTAssertEqual(tree.selectedOperationPaths, [child.path, sibling.path])
        await tree.beginNewFile(in: root.path)
        XCTAssertNotNil(tree.visibleDraftPath)
        XCTAssertEqual(tree.selectedOperationPaths, [child.path, sibling.path])
        XCTAssertEqual(tree.moveSelection(by: -1)?.path, child.path)
        XCTAssertEqual(tree.moveSelection(by: 1)?.path, sibling.path)
        await tree.cancelDraft()
        XCTAssertNil(tree.visibleDraftPath)
        XCTAssertEqual(tree.selectedOperationPaths, [child.path, sibling.path])

        let newFolder = root.appendingPathComponent("renamed")
        let moved = await tree.rename(dir, to: newFolder.lastPathComponent)
        XCTAssertEqual(moved, newFolder.path)
        XCTAssertTrue(tree.selectedPaths.contains(newFolder.appendingPathComponent("child.swift").path))
        XCTAssertTrue(tree.selectedPaths.contains(sibling.path))
        XCTAssertEqual(tree.selectedOperationPaths, [newFolder.appendingPathComponent("child.swift").path, sibling.path])
        let renamedDir = try XCTUnwrap(tree.items.first { $0.path == newFolder.path })
        await tree.toggle(renamedDir)
        XCTAssertFalse(tree.selectedPaths.contains(newFolder.appendingPathComponent("child.swift").path))
        XCTAssertTrue(tree.selectedPaths.contains(sibling.path))
        XCTAssertEqual(tree.selectedOperationPaths, [sibling.path])
        XCTAssertNil(tree.visibleItem(at: newFolder.appendingPathComponent("child.swift").path))

        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared, scope: "ssh:another-machine")
        XCTAssertTrue(tree.selectedPaths.isEmpty)
        XCTAssertNil(tree.selectedPath)
        XCTAssertTrue(tree.selectedOperationPaths.isEmpty)
    }

    func testSelectionAnchorFollowsRenameMoveDeletionAndVisibilityWithoutRevivingOldPaths() async throws {
        let root = fixture.appendingPathComponent("projection")
        let destination = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let settings = AppSettings(configURL: fixture.appendingPathComponent("config.toml"))
        let tree = FileTreeModel(settings: settings)
        for name in ["a", "b", "c", "d", "e", "f"] {
            try Data(name.utf8).write(to: root.appendingPathComponent(name))
        }
        await tree.sync(root: root.path, backend: backend)
        func row(_ name: String) throws -> FileTreeModel.Item {
            try XCTUnwrap(tree.items.first { $0.path == root.appendingPathComponent(name).path })
        }
        func paths(_ names: [String]) -> Set<String> {
            Set(names.map { root.appendingPathComponent($0).path })
        }
        tree.select(try row("a"))
        tree.select(try row("c"), toggling: true)
        let renamed = await tree.rename(try row("c"), to: "cc")
        XCTAssertEqual(renamed, root.appendingPathComponent("cc").path)
        tree.select(try row("e"), extending: true)
        XCTAssertEqual(tree.selectedPaths, paths(["a", "cc", "d", "e"]))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("cc")), Data("c".utf8))

        await tree.toggle(try row("folder"))
        let moved = await tree.performFileOperation(.move, paths: [try row("cc").path], into: destination.path)
        XCTAssertTrue(moved.failures.isEmpty)
        XCTAssertEqual(tree.selectedPaths, paths(["a", "folder/cc", "d", "e"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("cc").path))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("cc")), Data("c".utf8))
        tree.select(try row("a"), extending: true)
        XCTAssertEqual(tree.selectedPaths, paths(["folder/cc", "a", "d", "e"]))

        try FileManager.default.removeItem(at: destination.appendingPathComponent("cc"))
        await tree.sync(root: root.path, backend: backend)
        tree.select(try row("f"), extending: true)
        XCTAssertEqual(tree.selectedPaths, paths(["a", "b", "d", "e", "f"]))
        XCTAssertEqual(tree.selectedPath, root.appendingPathComponent("f").path)
        try settings.applyFilesExclude(["b", "e"])
        await tree.refreshVisibility()
        XCTAssertEqual(tree.selectedPaths, paths(["a", "d", "f"]))
        try settings.applyFilesExclude([])
        await tree.refreshVisibility()
        XCTAssertEqual(tree.selectedPaths, paths(["a", "d", "f"]), "Unhiding cannot revive Selection")
        try FileManager.default.removeItem(at: root.appendingPathComponent("a"))
        try Data("replacement".utf8).write(to: root.appendingPathComponent("a"))
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.selectedPaths, paths(["a", "d", "f"]), "Identity is the scoped path, not an inode")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a")), Data("replacement".utf8))
    }

    func testRenameKeepsFilesCursorOnRenamedFileAndDirectoryDescendant() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("old-file.swift")
        try "unchanged\n".write(to: file, atomically: true, encoding: .utf8)
        let folder = root.appendingPathComponent("old-folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let child = folder.appendingPathComponent("child.swift")
        try "child\n".write(to: child, atomically: true, encoding: .utf8)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)

        let originalFile = try XCTUnwrap(tree.items.first { $0.path == file.path })
        tree.select(originalFile)
        let renamedFile = root.appendingPathComponent("new-file.swift")
        let movedFilePath = await tree.rename(originalFile, to: renamedFile.lastPathComponent)
        XCTAssertEqual(movedFilePath, renamedFile.path)
        XCTAssertEqual(tree.selectedPath, renamedFile.path)
        XCTAssertEqual(try String(contentsOf: renamedFile, encoding: .utf8), "unchanged\n")

        let originalFolder = try XCTUnwrap(tree.items.first { $0.path == folder.path })
        await tree.toggle(originalFolder)
        let descendant = try XCTUnwrap(tree.items.first { $0.path == child.path })
        tree.select(descendant)
        let renamedFolder = root.appendingPathComponent("new-folder")
        let movedFolderPath = await tree.rename(originalFolder, to: renamedFolder.lastPathComponent)
        XCTAssertEqual(movedFolderPath, renamedFolder.path)
        XCTAssertEqual(tree.selectedPath, renamedFolder.appendingPathComponent("child.swift").path)
        XCTAssertNotNil(tree.selectedItem)
        XCTAssertEqual(try String(contentsOf: renamedFolder.appendingPathComponent("child.swift"),
                                  encoding: .utf8), "child\n")
    }
}

@MainActor
final class FileTreeTransferTests: FileTreeFixture {
    func testLocalWorkspaceCopyPreservesFilesDirectoriesAndLinksWithoutOverwriting() async throws {
        let source = fixture.appendingPathComponent("source '中文")
        let destination = fixture.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("hello.txt")
        let bytes = Data([0, 255, 10, 0, 128])
        try bytes.write(to: file)
        let linked = source.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: "missing")
        let folder = source.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: folder.appendingPathComponent("child.txt"))

        let backend = LocalWorkspaceBackend.shared
        try await backend.copy(from: file.path, to: destination.appendingPathComponent("file-copy.txt").path)
        try await backend.copy(from: linked.path, to: destination.appendingPathComponent("link-copy").path)
        try await backend.copy(from: folder.path, to: destination.appendingPathComponent("folder-copy").path)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file-copy.txt")), bytes)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder-copy/child.txt")), bytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: destination.appendingPathComponent("link-copy").path
        ), "missing")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let occupied = destination.appendingPathComponent("file-copy.txt")
        do {
            try await backend.copy(from: folder.path, to: occupied.path)
            XCTFail("Copy must not overwrite a competing file")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: occupied), bytes)
        do {
            try await backend.copy(from: folder.path, to: folder.appendingPathComponent("subfolder").path)
            XCTFail("Cannot publish a recursive self-copy")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("subfolder").path))
        let alternate = source.appendingPathComponent("alternate.bin")
        try Data("other".utf8).write(to: alternate)
        let racing = destination.appendingPathComponent("winner.bin")
        let won = await withTaskGroup(of: Bool.self) { group in
            for path in [file.path, alternate.path] {
                group.addTask {
                    do { try await backend.copy(from: path, to: racing.path); return true }
                    catch { return false }
                }
            }
            var results: [Bool] = []
            for await value in group { results.append(value) }
            return results
        }
        XCTAssertEqual(won.filter { $0 }.count, 1)
        XCTAssertTrue([bytes, Data("other".utf8)].contains(try Data(contentsOf: racing)))
    }

    func testUnifiedLocalCopyAndFinderUseOneNumberingPolicy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("报告.txt")
        let directory = root.appendingPathComponent("directory")
        try Data([0, 255, 17]).write(to: file)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let backend = LocalWorkspaceBackend.shared

        let first = await backend.transferLocalFiles([file], into: root.path)
        let second = await backend.transferLocalFiles([file], into: root.path)
        XCTAssertEqual(first.copied, [root.appendingPathComponent("报告 copy.txt").path])
        XCTAssertEqual(second.copied, [root.appendingPathComponent("报告 copy 2.txt").path])
        XCTAssertTrue(first.failures.isEmpty)
        XCTAssertTrue(second.failures.isEmpty)

        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let internalCopy = await tree.performFileOperation(.copy, paths: [file.path], into: root.path)
        XCTAssertEqual(internalCopy.succeeded.first?.destination,
                       root.appendingPathComponent("报告 copy 3.txt").path)
        for name in ["报告.txt", "报告 copy.txt", "报告 copy 2.txt", "报告 copy 3.txt"] {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data([0, 255, 17]))
        }
        let folderCopy = await backend.transferLocalFiles([directory], into: root.path)
        XCTAssertEqual(folderCopy.copied, [root.appendingPathComponent("directory copy").path])
        let forbidden = await backend.transferLocalFiles([directory], into: directory.path)
        XCTAssertTrue(forbidden.copied.isEmpty)
        XCTAssertEqual(forbidden.failures.count, 1)
    }

    func testLocalCopyPreservesPermissionsTimesAndExtendedAttributes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let into = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("binary.dat")
        let content = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0) })
        try content.write(to: original)
        try FileManager.default.setAttributes([
            .posixPermissions: 0o640,
            .modificationDate: Date(timeIntervalSince1970: 1_700_000_000)
        ], ofItemAtPath: original.path)
        let attribute = Data("custom-marker".utf8)
        let written = attribute.withUnsafeBytes { bytes in
            original.path.withCString { path in
                "com.chiimagnus.bailey.test".withCString { key in
                    setxattr(path, key, bytes.baseAddress, attribute.count, 0, 0)
                }
            }
        }
        XCTAssertEqual(written, 0)
        let result = await LocalWorkspaceBackend.shared.transferLocalFiles([original], into: into.path)
        XCTAssertEqual(result.copied.count, 1, result.failures.joined(separator: "\n"))
        let copied = into.appendingPathComponent("binary.dat")
        XCTAssertEqual(try Data(contentsOf: copied), content)
        let sourceInfo = try XCTUnwrap(LocalFileIdentity.read(original.path))
        let copyInfo = try XCTUnwrap(LocalFileIdentity.read(copied.path))
        XCTAssertEqual(sourceInfo.mode & 0o7777, copyInfo.mode & 0o7777)
        XCTAssertEqual(sourceInfo.modifiedSeconds, copyInfo.modifiedSeconds)
        XCTAssertEqual(sourceInfo.modifiedNanoseconds, copyInfo.modifiedNanoseconds)
        var copiedAttribute = [UInt8](repeating: 0, count: attribute.count)
        let read = copiedAttribute.withUnsafeMutableBufferPointer { bytes in
            copied.path.withCString { path in
                "com.chiimagnus.bailey.test".withCString { key in
                    getxattr(path, key, bytes.baseAddress, bytes.count, 0, 0)
                }
            }
        }
        XCTAssertEqual(read, attribute.count)
        XCTAssertEqual(Data(copiedAttribute), attribute)
    }

    func testLocalCopyHandlesLongUnicodeNamesAndMoreThanOneHundredNumberedConflicts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("entry.txt")
        try Data("exact".utf8).write(to: source)
        for number in 1...105 {
            let suffix = number == 1 ? " copy" : " copy \(number)"
            try Data("existing \(number)".utf8).write(
                to: root.appendingPathComponent("entry\(suffix).txt")
            )
        }
        let backend = LocalWorkspaceBackend.shared
        let result = await backend.transferLocalFiles([source], into: root.path)
        XCTAssertEqual(result.copied, [root.appendingPathComponent("entry copy 106.txt").path],
                       "Numbering must not silently stop after an arbitrary limit")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("entry copy 106.txt")),
                       Data("exact".utf8))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("entry copy 105.txt")),
                       Data("existing 105".utf8))

        let longName = String(repeating: "名", count: 83) + ".txt"
        let long = root.appendingPathComponent(longName)
        try Data("unicode bytes".utf8).write(to: long)
        let duplicate = await backend.transferLocalFiles([long], into: root.path)
        XCTAssertEqual(duplicate.copied.count, 1, duplicate.failures.joined(separator: "\n"))
        let created = try XCTUnwrap(duplicate.copied.first)
        XCTAssertTrue(created.hasSuffix(" copy.txt"))
        XCTAssertLessThanOrEqual((created as NSString).lastPathComponent.utf8.count, 255)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: created)), Data("unicode bytes".utf8))
        XCTAssertEqual(try Data(contentsOf: long), Data("unicode bytes".utf8))
    }

    func testLocalPasteBindsEachSourceIdentityAfterAsyncPreparation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sourceFolder = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("destination")
        for folder in [sourceFolder, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let original = sourceFolder.appendingPathComponent("payload.txt")
        try Data("the selected file".utf8).write(to: original)
        let originalIdentity = try XCTUnwrap(LocalFileIdentity.read(original.path))
        let replacement = sourceFolder.appendingPathComponent("replacement.txt")
        try Data("a different file".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: original)
        try FileManager.default.moveItem(at: replacement, to: original)

        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let rejectedTransfer = await tree.importFromFinder(
            [original], into: destination.path, move: true,
            expectedIdentities: [original.path: originalIdentity], isCurrentTarget: { true }
        )
        let refused = try XCTUnwrap(rejectedTransfer)
        XCTAssertTrue(refused.moved.isEmpty)
        XCTAssertEqual(refused.failures.count, 1)
        XCTAssertEqual(try Data(contentsOf: original), Data("a different file".utf8))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: destination.appendingPathComponent(original.lastPathComponent).path
        ))

        let appearedLate = sourceFolder.appendingPathComponent("late.txt")
        try Data("late arrival".utf8).write(to: appearedLate)
        let lateTransfer = await tree.importFromFinder(
            [appearedLate], into: destination.path, move: true,
            expectedIdentities: [:], isCurrentTarget: { true }
        )
        let absentAtStart = try XCTUnwrap(lateTransfer)
        XCTAssertTrue(absentAtStart.moved.isEmpty)
        XCTAssertEqual(absentAtStart.failures.count, 1)
        XCTAssertEqual(try Data(contentsOf: appearedLate), Data("late arrival".utf8))
    }

    func testLocalTransferBackendRechecksAuthorizedDestinationRoot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let authorized = root.appendingPathComponent("authorized")
        let outside = root.appendingPathComponent("outside")
        let redirected = authorized.appendingPathComponent("redirection")
        for folder in [authorized, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let source = outside.appendingPathComponent("file.txt")
        try Data("must never escape".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: outside)
        let backend = LocalWorkspaceBackend.shared
        let result = await backend.transferLocalFiles(
            [source], into: redirected.path, authorizedRoot: authorized.path
        )
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: outside.appendingPathComponent("file copy.txt").path
        ))
        XCTAssertEqual(try Data(contentsOf: source), Data("must never escape".utf8))
        try FileManager.default.removeItem(at: redirected)
        try FileManager.default.createDirectory(at: redirected, withIntermediateDirectories: false)
        let valid = await backend.transferLocalFiles(
            [source], into: redirected.path, authorizedRoot: authorized.path
        )
        XCTAssertEqual(valid.copied.count, 1, valid.failures.joined(separator: "\n"))
        XCTAssertEqual(try Data(contentsOf: redirected.appendingPathComponent("file.txt")),
                       Data("must never escape".utf8))
    }

    func testLocalMoveIsExclusiveAndKeepsEntityIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let from = root.appendingPathComponent("from")
        let into = root.appendingPathComponent("into")
        for folder in [from, into] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let source = from.appendingPathComponent("payload.bin")
        try Data([3, 2, 0, 255]).write(to: source)
        let originalIdentity = try XCTUnwrap(LocalFileIdentity.read(source.path))
        let backend = LocalWorkspaceBackend.shared
        let unchanged = try await backend.transferLocalFile(from: source.path, into: from.path, move: true)
        if case .unchanged = unchanged {} else { XCTFail("Moving to the same parent must be a no-op") }
        XCTAssertEqual(LocalFileIdentity.read(source.path), originalIdentity)

        let outcome = try await backend.transferLocalFile(from: source.path, into: into.path, move: true)
        if case .moved(let path) = outcome {
            XCTAssertEqual(path, into.appendingPathComponent("payload.bin").path)
        } else { XCTFail("Expected an atomic same-volume move") }
        let destination = into.appendingPathComponent("payload.bin")
        XCTAssertTrue(LocalFileIdentity.read(destination.path)?.refersToSameEntry(as: originalIdentity) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try Data(contentsOf: destination), Data([3, 2, 0, 255]))
        try Data("collision".utf8).write(to: source)
        do {
            _ = try await backend.transferLocalFile(from: source.path, into: into.path, move: true)
            XCTFail("Existing destination must never be overwritten")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: source), Data("collision".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data([3, 2, 0, 255]))
    }

    func testLocalMoveRejectsStaleSourceAndNeverDeletesSubstitutedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let into = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("original.txt")
        try Data("first".utf8).write(to: source)
        let snapshot = try XCTUnwrap(LocalFileIdentity.read(source.path))
        let replaced = root.appendingPathComponent("substitution")
        try Data("new file".utf8).write(to: replaced)
        try FileManager.default.removeItem(at: source)
        try FileManager.default.moveItem(at: replaced, to: source)

        do {
            _ = try await LocalWorkspaceBackend.shared.transferLocalFile(
                from: source.path, into: into.path, move: true, expectedIdentity: snapshot
            )
            XCTFail("A substituted source must be rejected before the move")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: source), Data("new file".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: into.appendingPathComponent("original.txt").path))
    }

    func testLocalTransfersCoalesceParentChildAndPreserveInputOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let nested = source.appendingPathComponent("nested")
        let into = root.appendingPathComponent("target")
        for folder in [nested, into] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let child = nested.appendingPathComponent("child.txt")
        let standalone = source.appendingPathComponent("z.txt")
        try Data("child".utf8).write(to: child)
        try Data("standalone".utf8).write(to: standalone)

        let report = await LocalWorkspaceBackend.shared.transferLocalFiles(
            [standalone, child, nested, standalone], into: into.path
        )
        XCTAssertEqual(report.copied.map { ($0 as NSString).lastPathComponent }, ["z.txt", "nested"])
        XCTAssertTrue(report.failures.isEmpty, report.failures.joined(separator: "\n"))
        XCTAssertEqual(try Data(contentsOf: into.appendingPathComponent("nested/child.txt")),
                       Data("child".utf8))
        XCTAssertEqual(try Data(contentsOf: into.appendingPathComponent("z.txt")), Data("standalone".utf8))
        let invalid = await LocalWorkspaceBackend.shared.transferLocalFiles(
            [URL(string: "https://example.com/no-file")!], into: into.path
        )
        XCTAssertTrue(invalid.copied.isEmpty)
        XCTAssertEqual(invalid.failures.count, 1)
    }

    func testCopyPastedIntoSameFolderCreatesNumberedCopiesWithoutOverwriting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("hello.txt")
        try Data("original".utf8).write(to: source)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let first = await tree.performFileOperation(.copy, paths: [source.path], into: root.path)
        XCTAssertTrue(first.failures.isEmpty)
        XCTAssertEqual(first.succeeded.first?.destination, root.appendingPathComponent("hello copy.txt").path)
        let second = await tree.performFileOperation(.copy, paths: [source.path], into: root.path)
        XCTAssertTrue(second.failures.isEmpty)
        XCTAssertEqual(second.succeeded.first?.destination, root.appendingPathComponent("hello copy 2.txt").path)
        for name in ["hello.txt", "hello copy.txt", "hello copy 2.txt"] {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8),
                           "original")
        }

        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let folderCopy = await tree.performFileOperation(.copy, paths: [folder.path], into: root.path)
        XCTAssertEqual(folderCopy.succeeded.first?.destination,
                       root.appendingPathComponent("folder copy").path)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("folder copy/child.txt")),
                       Data("nested".utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("child.txt")),
                       Data("nested".utf8))
        let again = await tree.performFileOperation(.copy, paths: [folder.path], into: folder.path)
        XCTAssertTrue(again.succeeded.isEmpty)
        XCTAssertEqual(again.failures.count, 1,
                       "A real directory cannot be pasted into itself or a descendant")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("folder copy 2").path))
    }

    func testRenameAndCreateCannotEscapeProjectThroughDirectorySymlink() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("project")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = outside.appendingPathComponent("external.txt")
        try Data("untouched".utf8).write(to: source)
        let alias = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let directory = try XCTUnwrap(tree.items.first { $0.path == alias.path })
        await tree.toggle(directory)
        let externalRow = try XCTUnwrap(tree.items.first {
            $0.path == alias.appendingPathComponent("external.txt").path
        })
        let renamed = await tree.rename(externalRow, to: "renamed.txt")
        XCTAssertNil(renamed)
        XCTAssertEqual(try Data(contentsOf: source), Data("untouched".utf8))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: outside.appendingPathComponent("renamed.txt").path
        ))
        await tree.beginNewFile(in: alias.path)
        let created = await tree.commitDraft(name: "unauthorized.txt")
        XCTAssertNil(created)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: outside.appendingPathComponent("unauthorized.txt").path
        ))
        await tree.beginNewFolder(in: alias.path)
        _ = await tree.commitDraft(name: "unauthorized-folder")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: outside.appendingPathComponent("unauthorized-folder").path
        ))
    }

    func testFileTreeCopyUsesResolvedParentWhenDirectorySymlinkChangesDuringIO() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("project")
        let inside = root.appendingPathComponent("inside")
        let outside = base.appendingPathComponent("outside")
        let target = root.appendingPathComponent("target")
        for folder in [inside, outside, target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }
        let alias = root.appendingPathComponent("alias")
        let source = alias.appendingPathComponent("a.txt")
        try Data("inside".utf8).write(to: inside.appendingPathComponent("a.txt"))
        try Data("outside".utf8).write(to: outside.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: inside)
        let backend = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        await backend.onNextCopy {
            try FileManager.default.removeItem(at: alias)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        }
        let result = await tree.performFileOperation(
            .copy, paths: [source.path], into: target.path
        )
        XCTAssertTrue(result.failures.isEmpty, result.failures.joined(separator: "\n"))
        XCTAssertEqual(result.succeeded.count, 1)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a.txt")), Data("inside".utf8))
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("a.txt")), Data("outside".utf8))
    }

    func testFileTreeBatchCannotWriteThroughOutsideRootSymlinkOrDeleteRoot() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = root.appendingPathComponent("source.txt")
        try Data("safe".utf8).write(to: source)
        let symlink = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(atPath: symlink.path, withDestinationPath: outside.path)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)

        let blocked = await tree.performFileOperation(.copy, paths: [source.path], into: symlink.path)
        XCTAssertTrue(blocked.succeeded.isEmpty)
        XCTAssertEqual(blocked.failures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("source.txt").path))

        let outsideFile = outside.appendingPathComponent("untouched.txt")
        try Data("outside content".utf8).write(to: outsideFile)
        let deleteOutside = await tree.performFileOperation(
            .delete, paths: [symlink.appendingPathComponent("untouched.txt").path], into: nil
        )
        XCTAssertTrue(deleteOutside.succeeded.isEmpty)
        XCTAssertEqual(deleteOutside.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "outside content")
        let moveOutside = await tree.performFileOperation(
            .move, paths: [symlink.appendingPathComponent("untouched.txt").path], into: root.path
        )
        XCTAssertTrue(moveOutside.succeeded.isEmpty)
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "outside content")

        let rootDelete = await tree.performFileOperation(.delete, paths: [root.path], into: nil)
        XCTAssertTrue(rootDelete.succeeded.isEmpty)
        XCTAssertEqual(rootDelete.failures.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testFilenameWhitespaceIsPreservedForRenameAndDraftCreation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent(" original ")
        try Data("kept".utf8).write(to: source)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: LocalWorkspaceBackend.shared)
        let item = try XCTUnwrap(tree.items.first { $0.path == source.path })
        let renamed = await tree.rename(item, to: " renamed ")
        XCTAssertEqual(renamed, root.appendingPathComponent(" renamed ").path)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(" renamed "), encoding: .utf8), "kept")
        await tree.beginNewFile(in: root.path)
        _ = await tree.commitDraft(name: " new file ")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(" new file ").path))
        await tree.beginNewFolder(in: root.path)
        _ = await tree.commitDraft(name: " dir ")
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(" dir ").path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testExclusiveCreationAndConcurrentRace() async throws {
        let file = fixture.appendingPathComponent("exclusive.txt")
        try await backend.createFile(path: file.path)
        XCTAssertEqual(try Data(contentsOf: file), Data())
        try Data("preserve".utf8).write(to: file)
        do {
            try await backend.createFile(path: file.path)
            XCTFail("Existing file must not be overwritten")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: file), Data("preserve".utf8))

        let race = fixture.appendingPathComponent("race.txt").path
        let winners = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    do { try await LocalWorkspaceBackend.shared.createFile(path: race); return true }
                    catch { return false }
                }
            }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        XCTAssertEqual(winners, 1)
    }
}

@MainActor
final class FileTreeFinderImportTests: FileTreeFixture {
    func testFinderImportDirectoryBoundaryIncludesRootButNotSiblingNames() {
        let root = "/"
        XCTAssertTrue(LocalPathScope.contains(root, in: root))
        XCTAssertTrue(LocalPathScope.contains("/tmp", in: root))
        XCTAssertTrue(LocalPathScope.contains("/private/tmp/child.txt", in: root))
        XCTAssertTrue(LocalPathScope.contains("/tmp/child", in: "/tmp"))
        XCTAssertTrue(LocalPathScope.contains("/tmp", in: "/tmp"))
        XCTAssertFalse(LocalPathScope.contains("/tmp-other", in: "/tmp"))
        XCTAssertFalse(LocalPathScope.contains("/tmp/child", in: "/tmp/children"))
        XCTAssertFalse(LocalPathScope.contains("/tmp", in: "/tmp/child"))
        XCTAssertFalse(LocalPathScope.contains("tmp/child", in: "/"))
        XCTAssertFalse(LocalPathScope.contains("/", in: "/tmp"))
        XCTAssertFalse(LocalPathScope.contains("/tmp", in: ""))
    }

    func testFinderImportIntoSubdirectoryWhenWorkspaceRootIsSlash() async throws {
        let sourceDir = fixture.appendingPathComponent("source")
        let targetDir = fixture.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let source = sourceDir.appendingPathComponent("root-scope.txt")
        let destination = targetDir.appendingPathComponent(source.lastPathComponent)
        let data = Data("root-project-import".utf8)
        try data.write(to: source)

        let tree = FileTreeModel()
        await tree.sync(root: "/", backend: backend)
        let result = await tree.importFromFinder(
            [source], into: targetDir.path, isCurrentTarget: { true }
        )
        XCTAssertEqual(result?.copied, [destination.path])
        XCTAssertEqual(result?.failures, [])
        XCTAssertEqual(try Data(contentsOf: destination), data)
        XCTAssertEqual(try Data(contentsOf: source), data)
    }

    func testFinderDropCopiesFilesAndDirectoriesIntoExactLocalTargetAndRefreshesTree() async throws {
        let sources = fixture.appendingPathComponent("source")
        let workspace = fixture.appendingPathComponent("workspace")
        let nested = workspace.appendingPathComponent("nested")
        let package = sources.appendingPathComponent("folder")
        for folder in [sources, nested, package] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let sourceFile = sources.appendingPathComponent("文件 with spaces.txt")
        let nestedSource = package.appendingPathComponent("inner.md")
        try Data("source-content".utf8).write(to: sourceFile)
        try Data("nested-content".utf8).write(to: nestedSource)

        let tree = FileTreeModel()
        await tree.sync(root: workspace.path, backend: backend)
        let folderRow = try XCTUnwrap(tree.items.first { $0.path == nested.path })
        await tree.toggle(folderRow)
        let dropped = await tree.importFromFinder(
            [sourceFile, package], into: nested.path, isCurrentTarget: { true }
        )
        let report = try XCTUnwrap(dropped)
        XCTAssertEqual(report.copied.count, 2)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent(sourceFile.lastPathComponent)),
                       Data("source-content".utf8))
        XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("folder/inner.md")),
                       Data("nested-content".utf8))
        XCTAssertEqual(try Data(contentsOf: sourceFile), Data("source-content".utf8))
        XCTAssertEqual(try Data(contentsOf: nestedSource), Data("nested-content".utf8))
        XCTAssertTrue(tree.items.contains { $0.path == nested.appendingPathComponent("folder").path },
                      "Visible Files tree must refresh after the copy")
    }

    func testFinderDropNeverOverwritesAndReportsPartialConflictsAndSelfCopy() async throws {
        let sources = fixture.appendingPathComponent("origin")
        let target = fixture.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let duplicate = sources.appendingPathComponent("duplicate.txt")
        let unique = sources.appendingPathComponent("unique.txt")
        try Data("source-value".utf8).write(to: duplicate)
        try Data("unique-value".utf8).write(to: unique)
        try Data("keep-original".utf8).write(to: target.appendingPathComponent("duplicate.txt"))

        let tree = FileTreeModel()
        await tree.sync(root: target.path, backend: backend)
        var shownErrors: [String] = []
        tree.onError = { _, detail in shownErrors.append(detail) }
        let dropped = await tree.importFromFinder(
            [duplicate, unique], into: target.path, isCurrentTarget: { true }
        )
        let report = try XCTUnwrap(dropped)
        XCTAssertEqual(report.copied.count, 1)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(shownErrors.count, 1)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("duplicate.txt")),
                       Data("keep-original".utf8))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("unique.txt")),
                       Data("unique-value".utf8))
        XCTAssertEqual(try Data(contentsOf: duplicate), Data("source-value".utf8))
        XCTAssertEqual(try Data(contentsOf: unique), Data("unique-value".utf8))

        let sub = target.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let recursive = await tree.importFromFinder(
            [target], into: sub.path, isCurrentTarget: { true }
        )
        let selfReport = try XCTUnwrap(recursive)
        XCTAssertTrue(selfReport.copied.isEmpty)
        XCTAssertEqual(selfReport.failures.count, 1, "A folder cannot be copied into its descendant")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sub.appendingPathComponent("dest").path))
    }

    func testFinderCopyFailureDoesNotPublishPartiallyCopiedDirectory() async throws {
        let source = fixture.appendingPathComponent("incomplete-folder")
        let target = fixture.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let readable = source.appendingPathComponent("a-allowed.txt")
        let blocked = source.appendingPathComponent("z-unreadable.txt")
        try Data("allowed".utf8).write(to: readable)
        try Data("blocked".utf8).write(to: blocked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blocked.path) }
        if (try? Data(contentsOf: blocked)) != nil {
            throw XCTSkip("Test host bypasses POSIX source-read protection")
        }

        let result = await backend.transferLocalFiles([source], into: target.path)
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(source.lastPathComponent).path),
                       "A failed recursive import must not leave a partial visible folder")
        XCTAssertEqual(try Data(contentsOf: readable), Data("allowed".utf8))
    }

    func testConcurrentFinderCopySameDestinationHasOneWinnerWithoutOverwrite() async throws {
        let sourceDirectory = fixture.appendingPathComponent("source")
        let target = fixture.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("same.txt")
        let content = Data("concurrent-copy-source".utf8)
        try content.write(to: source)

        let reports = await withTaskGroup(of: LocalFileTransferResult.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    await LocalWorkspaceBackend.shared.transferLocalFiles([source], into: target.path)
                }
            }
            var reports: [LocalFileTransferResult] = []
            for await report in group { reports.append(report) }
            return reports
        }
        XCTAssertEqual(reports.flatMap(\.copied).count, 1,
                       "Atomic no-overwrite publish admits only one concurrent importer")
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(source.lastPathComponent)), content)
        XCTAssertEqual(try Data(contentsOf: source), content)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [source.lastPathComponent],
                       "Failed imports leave no partial or temporary workspace entries")
    }

    func testFinderCopyRefusesOutsideSymlinkTargetsAndExistingDanglingDestinations() async throws {
        let workspace = fixture.appendingPathComponent("root")
        let outside = fixture.appendingPathComponent("outside")
        let sourceFolder = fixture.appendingPathComponent("source")
        for folder in [workspace, outside, sourceFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let source = sourceFolder.appendingPathComponent("dangling.txt")
        try Data("safe".utf8).write(to: source)
        let link = workspace.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let tree = FileTreeModel()
        await tree.sync(root: workspace.path, backend: backend)
        var errors: [(title: String, detail: String)] = []
        tree.onError = { title, detail in errors.append((title, detail)) }
        let rejected = await tree.importFromFinder([source], into: link.path, isCurrentTarget: { true })
        XCTAssertNil(rejected, "A symlink row must not redirect Finder import beyond project root")
        XCTAssertEqual(errors.count, 1, "The accepted drop must explain why its visible target was rejected")
        XCTAssertTrue(errors.first?.detail.contains(link.lastPathComponent) == true)
        let outsideRoot = await tree.importFromFinder([source], into: outside.path, isCurrentTarget: { true })
        XCTAssertNil(outsideRoot)
        XCTAssertEqual(errors.count, 2, "An out-of-root folder also needs an explicit error")
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent(source.lastPathComponent).path))

        let destination = workspace.appendingPathComponent("dangling.txt")
        try FileManager.default.createSymbolicLink(
            at: destination, withDestinationURL: fixture.appendingPathComponent("missing.txt")
        )
        let attempted = await tree.importFromFinder(
            [source], into: workspace.path, isCurrentTarget: { true }
        )
        let report = try XCTUnwrap(attempted)
        XCTAssertTrue(report.copied.isEmpty)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path),
                       fixture.appendingPathComponent("missing.txt").path)
        XCTAssertEqual(try Data(contentsOf: source), Data("safe".utf8))
    }

    func testFinderImportUsesValidatedPhysicalDestinationForInRootDirectoryAlias() async throws {
        let workspace = fixture.appendingPathComponent("workspace")
        let sourceDir = fixture.appendingPathComponent("origin")
        let realDestination = workspace.appendingPathComponent("real")
        let outside = fixture.appendingPathComponent("outside")
        for directory in [sourceDir, realDestination, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let source = sourceDir.appendingPathComponent("safe.txt")
        let bytes = Data([0, 255, 10, 128])
        try bytes.write(to: source)
        let alias = workspace.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: realDestination)
        let tree = FileTreeModel()
        await tree.sync(root: workspace.path, backend: backend)

        let result = await tree.importFromFinder([source], into: alias.path, isCurrentTarget: { true })
        XCTAssertEqual(result?.failures, [])
        XCTAssertEqual(result?.copied, [realDestination.appendingPathComponent("safe.txt").path],
                       "Import must pin the physical directory validated before asynchronous I/O")
        XCTAssertEqual(try Data(contentsOf: realDestination.appendingPathComponent("safe.txt")), bytes)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("safe.txt").path))
        XCTAssertEqual(try Data(contentsOf: realDestination.appendingPathComponent("safe.txt")), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testFinderCopyPreservesSymlinksInsteadOfDereferencingOrRejectingThem() async throws {
        let fm = FileManager.default
        let origin = fixture.appendingPathComponent("origin")
        let workspace = fixture.appendingPathComponent("workspace")
        let target = workspace.appendingPathComponent("target")
        for directory in [origin, target] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let missing = origin.appendingPathComponent("no-longer-here")
        let brokenLink = origin.appendingPathComponent("dangling-link")
        let directoryLink = origin.appendingPathComponent("workspace-link")
        let regular = origin.appendingPathComponent("good.txt")
        try fm.createSymbolicLink(at: brokenLink, withDestinationURL: missing)
        try fm.createSymbolicLink(at: directoryLink, withDestinationURL: workspace)
        try Data("still good".utf8).write(to: regular)

        let tree = FileTreeModel()
        await tree.sync(root: workspace.path, backend: backend)
        let result = await tree.importFromFinder(
            [brokenLink, directoryLink, regular], into: target.path, isCurrentTarget: { true }
        )
        let report = try XCTUnwrap(result)
        XCTAssertEqual(Set(report.copied), Set([
            target.appendingPathComponent("dangling-link").path,
            target.appendingPathComponent("workspace-link").path,
            target.appendingPathComponent("good.txt").path,
        ]), "Copy the links themselves, not a recursive copy of their destinations")
        XCTAssertTrue(report.failures.isEmpty, report.failures.joined(separator: "\n"))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: target.appendingPathComponent("dangling-link").path), missing.path)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: target.appendingPathComponent("workspace-link").path), workspace.path)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("good.txt")), Data("still good".utf8))
        XCTAssertEqual(try Data(contentsOf: regular), Data("still good".utf8))
    }

    func testFinderCopyRejectsSpecialFilesWithoutReadingPipesOrDevices() async throws {
        let origin = fixture.appendingPathComponent("specials")
        let target = fixture.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let pipe = origin.appendingPathComponent("blocking.fifo")
        XCTAssertEqual(Darwin.mkfifo(pipe.path, 0o600), 0)
        let report = await backend.transferLocalFiles([pipe, URL(fileURLWithPath: "/dev/null")], into: target.path)
        XCTAssertTrue(report.copied.isEmpty)
        XCTAssertEqual(report.failures.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("blocking.fifo").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("null").path))
    }

    func testFinderCopyLargeMixedBatchKeepsDuplicatesAndCollisionsIsolated() async throws {
        let origin = fixture.appendingPathComponent("origin")
        let other = fixture.appendingPathComponent("other")
        let target = fixture.appendingPathComponent("target")
        for directory in [origin, other, target] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var inputs: [URL] = []
        for index in 0..<55 {
            let file = origin.appendingPathComponent(String(format: "item-%03d.txt", index))
            try Data("payload-\(index)".utf8).write(to: file)
            inputs.append(file)
        }
        let collision = other.appendingPathComponent("item-022.txt")
        try Data("must stay separate".utf8).write(to: collision)
        let report = await backend.transferLocalFiles(inputs + [inputs[0], collision], into: target.path)
        XCTAssertEqual(report.copied.count, 55, "Same URL is idempotent; unique files keep copying")
        XCTAssertEqual(report.failures.count, 1, "Different source with an already used name cannot overwrite")
        for index in 0..<55 {
            let filename = String(format: "item-%03d.txt", index)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(filename)), Data("payload-\(index)".utf8))
            XCTAssertEqual(try Data(contentsOf: origin.appendingPathComponent(filename)), Data("payload-\(index)".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: collision), Data("must stay separate".utf8))
    }

    func testFinderDropRejectsRemoteOrStaleTreeAndOutsideRoot() async throws {
        let root = fixture.appendingPathComponent("root")
        let external = fixture.appendingPathComponent("outside.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("remain outside".utf8).write(to: external)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend, scope: "ssh:remote")
        let remote = await tree.importFromFinder([external], into: root.path, isCurrentTarget: { true })
        XCTAssertNil(remote)
        await tree.sync(root: root.path, backend: backend)
        let stale = await tree.importFromFinder([external], into: root.path, isCurrentTarget: { false })
        XCTAssertNil(stale)
        let outside = await tree.importFromFinder([external], into: fixture.path, isCurrentTarget: { true })
        XCTAssertNil(outside)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("outside.txt").path))
    }
}

@MainActor
final class FileTreeCacheTests: FileTreeFixture {
    func testCapacityFixtureCreatesDistinctRealFilesWithoutOverwriting() throws {
        let names = ["plain.swift", "空 格.swift", "line\nbreak.swift", "👩‍🚀.swift"]
        try createEmptyFiles(in: fixture, count: names.count) { names[$0] }
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.path)), Set(names))
        var inodes = Set<ino_t>()
        for name in names {
            let path = fixture.appendingPathComponent(name).path
            var info = Darwin.stat()
            XCTAssertEqual(lstat(path, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFREG)
            XCTAssertEqual(info.st_size, 0)
            XCTAssertEqual(info.st_nlink, 1)
            XCTAssertTrue(inodes.insert(info.st_ino).inserted)
        }
        let existing = fixture.appendingPathComponent(names[0])
        let bytes = Data("original".utf8)
        try bytes.write(to: existing)
        XCTAssertThrowsError(try createEmptyFiles(in: fixture, count: 1) { _ in names[0] })
        XCTAssertEqual(try Data(contentsOf: existing), bytes)
    }

    func testTreeExpansionDraftAndRename() async throws {
        let root = fixture.appendingPathComponent("root")
        let nested = root.appendingPathComponent("dir/inner")
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let original = nested.appendingPathComponent("a.swift")
        try Data().write(to: original)

        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let dir = try XCTUnwrap(tree.items.first { $0.path == root.appendingPathComponent("dir").path })
        await tree.toggle(dir)
        let inner = try XCTUnwrap(tree.items.first { $0.path == nested.path })
        XCTAssertEqual(inner.displayName, "inner")
        await tree.toggle(inner)
        let compact = try XCTUnwrap(tree.items.first { $0.path == nested.path })
        XCTAssertEqual(compact.displayName, "dir / inner")
        XCTAssertTrue(tree.items.contains { $0.path == original.path })

        await tree.beginNewFile(in: nested.path)
        XCTAssertTrue(tree.items.contains { $0.isDraft && $0.depth == 1 })
        let created = await tree.commitDraft(name: "draft.swift")
        XCTAssertEqual(created, nested.appendingPathComponent("draft.swift").path)
        XCTAssertTrue(tree.items.contains { $0.path == created }, "Created item must appear immediately")

        let renamed = await tree.rename(compact, to: "renamed")
        XCTAssertEqual(renamed, root.appendingPathComponent("dir/renamed").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed! + "/draft.swift"))
        XCTAssertEqual(tree.items.first { $0.path == renamed }?.displayName, "dir / renamed")
    }

    func testExpansionIsScopedByRootAndWorkspaceIdentity() async throws {
        let firstRoot = fixture.appendingPathComponent("a")
        let secondRoot = fixture.appendingPathComponent("b")
        let firstNested = firstRoot.appendingPathComponent("dir/inner")
        let secondNested = secondRoot.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: firstNested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondNested, withIntermediateDirectories: true)
        try Data().write(to: firstNested.appendingPathComponent("a.swift"))
        try Data().write(to: secondNested.appendingPathComponent("b.swift"))

        let tree = FileTreeModel()
        await tree.sync(root: firstRoot.path, backend: backend)
        let dir = try XCTUnwrap(tree.items.first { $0.path == firstRoot.appendingPathComponent("dir").path })
        await tree.toggle(dir)
        let compact = try XCTUnwrap(tree.items.first { $0.path == firstNested.path })
        await tree.toggle(compact)
        XCTAssertTrue(tree.isExpanded(compact))

        await tree.sync(root: secondRoot.path, backend: backend)
        XCTAssertFalse(tree.isExpanded(compact))
        await tree.sync(root: firstRoot.path, backend: backend)
        XCTAssertTrue(tree.isExpanded(compact))
        await tree.sync(root: firstRoot.path, backend: backend, scope: "ssh:fixture")
        XCTAssertFalse(tree.isExpanded(compact))
        await tree.sync(root: firstRoot.path, backend: backend, scope: "local")
        XCTAssertTrue(tree.isExpanded(compact))
    }

    func testExternalRefreshAndUnreadableRootPreservesDisplayedEntries() async throws {
        let root = fixture.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(tree.items.isEmpty)

        let created = root.appendingPathComponent("created.txt")
        try Data("created\n".utf8).write(to: created)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.items.map(\.path), [created.path])

        let renamed = root.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: created, to: renamed)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.items.map(\.path), [renamed.path])

        let savedRoot = fixture.appendingPathComponent("temporarily-unreachable")
        try FileManager.default.moveItem(at: root, to: savedRoot)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.items.map(\.path), [renamed.path],
                       "A failed directory read must not report an empty folder")
        try FileManager.default.moveItem(at: savedRoot, to: root)
        try FileManager.default.removeItem(at: renamed)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertTrue(tree.items.isEmpty)
    }

    func testSymlinkDirectoryBrokenLinkAndCycleRemainBounded() async throws {
        let root = fixture.appendingPathComponent("symlinks")
        let nested = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: nested.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: nested.appendingPathComponent("b.txt"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"),
                                                    withDestinationURL: nested)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("broken"),
                                                    withDestinationURL: root.appendingPathComponent("absent"))
        try FileManager.default.createSymbolicLink(at: nested.appendingPathComponent("loop"),
                                                    withDestinationURL: nested)

        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        let alias = try XCTUnwrap(tree.items.first { $0.path == root.appendingPathComponent("alias").path })
        XCTAssertTrue(alias.isDirectory)
        XCTAssertTrue(tree.hasVisibleDirectorySymlinks,
                      "Windows event streams do not follow external symlink targets")
        let broken = try XCTUnwrap(tree.items.first { $0.path == root.appendingPathComponent("broken").path })
        XCTAssertFalse(broken.isDirectory)
        await tree.toggle(alias)
        XCTAssertTrue(tree.items.contains { $0.path == alias.path + "/a.txt" })
        XCTAssertTrue(tree.items.contains { $0.path == alias.path + "/loop" })
        let nestedCycle = try XCTUnwrap(tree.items.first { $0.path == alias.path + "/loop" })
        await tree.toggle(nestedCycle)
        XCTAssertLessThan(tree.items.count, 75, "Symlink loops cannot generate an unbounded tree")
    }

    func testColdCompactedDirectoryPreservesRowIdentityAndRereadsOnOpen() async throws {
        let root = fixture.appendingPathComponent("bounded-compact")
        let a = root.appendingPathComponent("A")
        let b = a.appendingPathComponent("B")
        let c = b.appendingPathComponent("C")
        try FileManager.default.createDirectory(at: c, withIntermediateDirectories: true)
        for index in 0..<9_000 {
            try Data().write(to: c.appendingPathComponent("file-\(index).swift"))
        }
        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting)
        for directory in [a, b, c] {
            await tree.toggle(try XCTUnwrap(tree.items.first { $0.path == directory.path }))
        }
        let row = try XCTUnwrap(tree.items.first { $0.path == c.path })
        XCTAssertEqual(row.displayName, "A / B / C")
        XCTAssertEqual(tree.items.count, 9_001)
        tree.select(row)
        await tree.toggle(row)
        XCTAssertEqual(tree.items.count, 1)
        XCTAssertEqual(tree.items.first?.path, c.path)
        XCTAssertEqual(tree.items.first?.displayName, row.displayName)
        let before = await counting.requests
        await tree.sync(root: root.path, backend: counting)
        let after = await counting.requests
        XCTAssertEqual(after[c.path], before[c.path], "A folded oversized directory must not refresh its entire listing")
        XCTAssertEqual(tree.items.first?.displayName, row.displayName)
        XCTAssertEqual(tree.selectedPath, c.path)
        let newFile = c.appendingPathComponent("new.swift")
        try Data().write(to: newFile)
        await tree.toggle(try XCTUnwrap(tree.items.first))
        XCTAssertEqual(tree.items.count, 9_002)
        XCTAssertTrue(tree.items.contains { $0.path == newFile.path })
        XCTAssertEqual(tree.items.first?.displayName, row.displayName)
        let reopened = await counting.requests
        XCTAssertEqual(reopened[c.path], 2)
    }

    func testCollapsedAndExpandedFoldersDoNotRereadUnchangedDirectories() async throws {
        let root = fixture.appendingPathComponent("cached")
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("initial".utf8).write(to: root.appendingPathComponent("root.txt"))
        try Data("child".utf8).write(to: sub.appendingPathComponent("child.txt"))
        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting)
        let folder = try XCTUnwrap(tree.items.first { $0.path == sub.path })
        let readsAfterInitial = await counting.requests
        XCTAssertNil(readsAfterInitial[sub.path], "Cold tree must not read a collapsed directory")
        await tree.toggle(folder)
        XCTAssertTrue(tree.items.contains { $0.path == sub.appendingPathComponent("child.txt").path })
        let readsAfterExpansion = await counting.requests
        XCTAssertEqual(readsAfterExpansion[sub.path], 1, "Only the clicked folder should be fetched")
        await tree.toggle(folder)
        await tree.toggle(folder)
        let readsAfterRepeat = await counting.requests
        XCTAssertEqual(readsAfterRepeat, readsAfterExpansion)
        await tree.sync(root: root.path, backend: counting)
        let batch = await counting.lastBatch
        XCTAssertEqual(batch?.contains(sub.path), true)
    }

    func testFolderIconChangesBeforeRemoteContentsArrive() async throws {
        let root = fixture.appendingPathComponent("slow")
        let parent = root.appendingPathComponent("parent")
        let first = parent.appendingPathComponent("first")
        let second = parent.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data().write(to: first.appendingPathComponent("a.txt"))
        try Data().write(to: second.appendingPathComponent("b.txt"))

        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting)
        let folder = try XCTUnwrap(tree.items.first { $0.path == parent.path })
        XCTAssertFalse(folder.isExpanded)
        await counting.delay(parent.path)
        defer { Task { await counting.release() } }
        let opening = Task { await tree.toggle(folder) }
        let deadline = Date().addingTimeInterval(5)
        while await !counting.awaitingDirectory && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(tree.items.first(where: { $0.path == parent.path })?.isExpanded == true,
                      "The open icon must not wait for the SSH reply")
        await counting.release()
        await opening.value
        XCTAssertTrue(tree.items.contains { $0.path == first.path })
    }

    func testOfflineRefreshRetainsExistingTreeWithoutCrossWorkspaceLeak() async throws {
        let root = fixture.appendingPathComponent("offline")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("keep.txt"))
        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting, scope: "ssh:one")
        let previous = tree.items
        XCTAssertFalse(previous.isEmpty)
        await counting.setUnavailable(true)
        await tree.sync(root: root.path, backend: counting, scope: "ssh:one")
        XCTAssertEqual(tree.items, previous)
        await tree.sync(root: root.path, backend: counting, scope: "ssh:two")
        XCTAssertTrue(tree.items.isEmpty, "A different SSH target cannot inherit the old tree")
    }

    func testCompactFoldersReadOnlyTheClickedLevel() async throws {
        let root = fixture.appendingPathComponent("lazy-compact")
        let a = root.appendingPathComponent("A")
        let b = a.appendingPathComponent("B")
        let c = b.appendingPathComponent("C")
        let sibling = root.appendingPathComponent("unopened")
        try FileManager.default.createDirectory(at: c, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data().write(to: c.appendingPathComponent("leaf.swift"))

        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting, scope: "ssh:lazy-test")
        XCTAssertEqual(Set(tree.items.map(\.path)), [a.path, sibling.path])
        let initialReads = await counting.requests
        XCTAssertEqual(initialReads, [root.path: 1],
                       "An unopened folder must not be queried to compute compact names")

        let first = try XCTUnwrap(tree.items.first { $0.path == a.path })
        tree.select(first)
        await tree.toggle(first)
        XCTAssertEqual(tree.selectedPath, a.path)
        XCTAssertEqual(tree.items.first(where: { $0.path == a.path })?.isExpanded, true,
                       "Clicking a folder must visibly expand it, not only rename its row")
        XCTAssertEqual(tree.items.first(where: { $0.path == b.path })?.displayName, "B")
        let afterA = await counting.requests
        XCTAssertEqual(afterA[a.path], 1)
        XCTAssertNil(afterA[b.path], "Compaction may use A's entry metadata but must not read B")
        XCTAssertNil(afterA[c.path])
        XCTAssertNil(afterA[sibling.path])

        let second = try XCTUnwrap(tree.items.first { $0.path == b.path })
        tree.select(second)
        await tree.toggle(second)
        XCTAssertEqual(tree.selectedPath, b.path)
        XCTAssertEqual(tree.items.first(where: { $0.path == b.path })?.displayName, "A / B")
        XCTAssertEqual(tree.items.first(where: { $0.path == b.path })?.isExpanded, true)
        XCTAssertEqual(tree.items.first(where: { $0.path == c.path })?.displayName, "C")
        let afterB = await counting.requests
        XCTAssertEqual(afterB[b.path], 1)
        XCTAssertNil(afterB[c.path], "Do not inspect C until its row is opened")

        let third = try XCTUnwrap(tree.items.first { $0.path == c.path })
        tree.select(third)
        await tree.toggle(third)
        XCTAssertEqual(tree.selectedPath, c.path)
        XCTAssertEqual(tree.items.first(where: { $0.path == c.path })?.displayName, "A / B / C")
        let leaf = try XCTUnwrap(tree.visibleItem(at: c.appendingPathComponent("leaf.swift").path))
        XCTAssertEqual(tree.visibleParent(of: leaf)?.path, c.path)
        XCTAssertNil(tree.visibleParent(of: try XCTUnwrap(tree.visibleItem(at: c.path))),
                     "Compacted ancestors do not become separate keyboard targets")
        let afterC = await counting.requests
        XCTAssertEqual(afterC[c.path], 1)
        XCTAssertNil(afterC[sibling.path])
    }

    func testCompactedRowTargetsEachRealDirectoryAndCreatesAtSelectedLevel() async throws {
        let root = fixture.appendingPathComponent("compact-actions")
        let a = root.appendingPathComponent("a1")
        let b = a.appendingPathComponent("b1")
        let c = b.appendingPathComponent("c1")
        try FileManager.default.createDirectory(at: c, withIntermediateDirectories: true)
        try Data().write(to: c.appendingPathComponent("existing.swift"))
        let other = root.appendingPathComponent("other.swift")
        try Data().write(to: other)
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        for path in [a.path, b.path, c.path] {
            let row = try XCTUnwrap(tree.items.first { $0.path == path })
            await tree.toggle(row)
        }
        let compact = try XCTUnwrap(tree.items.first { $0.path == c.path })
        XCTAssertEqual(compact.displayName, "a1 / b1 / c1")
        XCTAssertEqual(compact.compactComponents.map(\.path), [a.path, b.path, c.path])
        for part in compact.compactComponents {
            XCTAssertEqual(tree.operationDirectory(for: compact.item(for: part)), part.path)
        }
        let existing = c.appendingPathComponent("existing.swift")
        let file = try XCTUnwrap(tree.items.first { $0.path == existing.path })
        tree.select(file)
        XCTAssertEqual(tree.selectedDirectoryPath, c.path)
        XCTAssertEqual(tree.operationDirectory(for: file), c.path)

        tree.select(compact)
        tree.select(try XCTUnwrap(tree.items.first { $0.path == other.path }), toggling: true)
        XCTAssertEqual(tree.selectedPaths, [compact.path, other.path])
        tree.selectForContextMenu(compact, componentPath: a.path)
        XCTAssertEqual(tree.selectedPaths, [compact.path, other.path],
                       "Right-clicking a compact segment must not mutate the prior multi-selection")
        XCTAssertEqual(tree.selectedOperationPaths, [compact.path, other.path],
                       "The ordinary Edit target must remain the explicit selection")
        XCTAssertEqual(tree.contextMenuTargetPath, a.path,
                       "The context menu must separately identify the compact component")

        tree.select(compact, componentPath: a.path)
        XCTAssertEqual(tree.selectedDirectoryPath, a.path)
        XCTAssertEqual(tree.selectedOperationPaths, [a.path])
        tree.select(compact, componentPath: b.path)
        XCTAssertEqual(tree.selectedDirectoryPath, b.path)
        XCTAssertEqual(tree.selectedOperationPaths, [b.path])
        tree.select(compact, componentPath: c.path)
        XCTAssertEqual(tree.selectedDirectoryPath, c.path)

        for (dir, name) in [(c.path, "in-c.swift"), (b.path, "in-b.swift"), (a.path, "in-a.swift")] {
            await tree.beginNewFile(in: dir)
            let result = await tree.commitDraft(name: name)
            XCTAssertEqual(result, (dir as NSString).appendingPathComponent(name))
            XCTAssertTrue(FileManager.default.fileExists(atPath: result!))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.appendingPathComponent("in-a.swift").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.appendingPathComponent("in-b.swift").path))
    }

    func testCompactFolderRenameAndDragTargetAncestorsWithoutUnfoldState() async throws {
        let root = fixture.appendingPathComponent("compact-edit")
        let a = root.appendingPathComponent("a1")
        let b = a.appendingPathComponent("b1")
        let c = b.appendingPathComponent("c1")
        try FileManager.default.createDirectory(at: c, withIntermediateDirectories: true)
        try Data().write(to: c.appendingPathComponent("leaf.swift"))
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: backend)
        for path in [a.path, b.path, c.path] {
            await tree.toggle(try XCTUnwrap(tree.items.first { $0.path == path }))
        }
        let compact = try XCTUnwrap(tree.items.first { $0.path == c.path })
        let ancestor = compact.item(for: compact.compactComponents[0])
        let drag = try XCTUnwrap(tree.beginDrag(for: ancestor))
        XCTAssertEqual(drag.paths, [a.path])
        XCTAssertTrue(tree.consumeDrag(nonce: drag.nonce, paths: drag.paths))

        let other = fixture.appendingPathComponent("compact-other-root")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        await tree.sync(root: other.path, backend: backend)
        await tree.sync(root: root.path, backend: backend)
        XCTAssertEqual(tree.items.filter(\.isDirectory).map(\.displayName),
                       ["a1 / b1 / c1"], "Compaction must survive switching back to the project")

        tree.beginRename(ancestor)
        try await waitForCondition("Renaming an intermediate folder must reveal the real row") {
            tree.items.contains { $0.path == a.path }
        }
        let renamed = await tree.rename(ancestor, to: "renamed-a1")
        let destination = root.appendingPathComponent("renamed-a1")
        XCTAssertEqual(renamed, destination.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("b1/c1/leaf.swift").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
    }

    func testFirstLoadDoesNotReadCollapsedSiblingFolders() async throws {
        let root = fixture.appendingPathComponent("siblings")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folders = (0..<12).map { root.appendingPathComponent("dir\($0)") }
        for folder in folders {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("content.txt"))
        }
        let counting = CountingFileBackend()
        let tree = FileTreeModel()
        await tree.sync(root: root.path, backend: counting)
        XCTAssertEqual(tree.items.filter(\.isDirectory).count, folders.count)
        let batch = await counting.lastBatch
        XCTAssertEqual(batch, [root.path], "Cold tree must query only the root")
        let initialReads = await counting.requests
        XCTAssertEqual(initialReads, [root.path: 1])
        let first = try XCTUnwrap(tree.items.first { $0.path == folders[0].path })
        await tree.toggle(first)
        let afterClick = await counting.requests
        XCTAssertEqual(afterClick[folders[0].path], 1)
        XCTAssertTrue(folders.dropFirst().allSatisfy { afterClick[$0.path] == nil },
                      "Siblings remain unloaded until clicked")
    }

    func testSharedTreePreservesFileAndDirectoryWithTheSamePath() {
        for (fileStatus, childStatus) in [
            (TreeDisplayModel.Status.deleted, TreeDisplayModel.Status.added),
            (.added, .deleted),
        ] {
            let changes = [
                TreeDisplayModel.Row(name: "tool", path: "pkg/tool", isDirectory: false,
                                     status: fileStatus),
                TreeDisplayModel.Row(name: "a.swift", path: "pkg/tool/a.swift", isDirectory: false,
                                     status: childStatus),
                TreeDisplayModel.Row(name: "b.swift", path: "pkg/tool/sub/b.swift", isDirectory: false,
                                     status: childStatus),
                TreeDisplayModel.Row(name: "neighbor", path: "pkg/neighbor", isDirectory: false,
                                     status: .modified),
            ]
            for input in [changes, Array(changes.reversed())] {
                let rows = TreeDisplayModel.PathTree(input, section: "history").rows(collapsed: [])
                let leaves = rows.filter { !$0.isDirectory }
                XCTAssertEqual(Set(leaves.map(\.path)), Set(changes.map(\.path)))
                XCTAssertEqual(leaves.count, changes.count)
                let namesakes = rows.filter { $0.path == "pkg/tool" }
                XCTAssertEqual(namesakes.count, 2)
                XCTAssertEqual(Set(namesakes.map(\.id)).count, 2,
                               "File and directory must have distinct SwiftUI identities")
                XCTAssertEqual(namesakes.first(where: { $0.isDirectory })?.status, childStatus)
                XCTAssertEqual(namesakes.first(where: { !$0.isDirectory })?.status, fileStatus)
                XCTAssertEqual(rows.first(where: { $0.path == "pkg" })?.status, .deleted)

                let collapsed = TreeDisplayModel.PathTree(input, section: "history").rows(collapsed: ["history:pkg/tool"])
                XCTAssertEqual(collapsed.filter { !$0.isDirectory }.map(\.path).sorted(),
                               ["pkg/neighbor", "pkg/tool"])
                XCTAssertEqual(collapsed.first(where: { $0.path == "pkg/tool" && $0.isDirectory })?
                    .isExpanded, false)
            }
        }
    }

    func testFlatRootRetainsLeafMetadataAndDoesNotShareMutations() {
        let root = "/root"
        let draft = TreeDisplayModel.Row(name: "", path: root + "/draft", isDirectory: false, isDraft: true)
        let alias = TreeDisplayModel.Row(name: "alias", path: root + "/alias", isDirectory: false,
                                         isSymlink: true, status: .renamed, namespace: "changes:")
        var listing = [draft, alias]
        var flat = TreeDisplayModel.Traversal(root: root, inspectDirectory: { _ in
            XCTFail("Leaf rows are not directories")
            return false
        }) { _ in
            XCTFail("Leaf rows are not expandable")
            return false
        }
        XCTAssertEqual(flat.nextDirectory(), root)
        flat.receive(listing)
        listing[1].status = .deleted
        XCTAssertNil(flat.nextDirectory())
        XCTAssertTrue(flat.rootReadable)
        XCTAssertEqual(flat.rows, [draft, alias])

        listing[1].depth = 9
        listing[1].isExpanded = true
        var unnormalized = TreeDisplayModel.Traversal(root: root) { _ in true }
        XCTAssertEqual(unnormalized.nextDirectory(), root)
        unnormalized.receive(listing)
        XCTAssertNil(unnormalized.nextDirectory())
        XCTAssertEqual(unnormalized.rows.map(\.depth), [0, 0])
        XCTAssertEqual(unnormalized.rows.map(\.isExpanded), [false, false])
        XCTAssertEqual(unnormalized.rows.last?.status, .deleted)

        for supplied in [Optional<[TreeDisplayModel.Row]>.none, []] {
            var empty = TreeDisplayModel.Traversal(root: root) { _ in true }
            XCTAssertEqual(empty.nextDirectory(), root)
            empty.receive(supplied)
            XCTAssertNil(empty.nextDirectory())
            XCTAssertEqual(empty.rootReadable, supplied != nil)
            XCTAssertTrue(empty.rows.isEmpty)
        }
    }

    func testTreeTraversalKeepsBatchOrderAndCompactReadBeforePendingSiblings() {
        func directory(_ name: String, _ path: String, draft: Bool = false) -> TreeDisplayModel.Row {
            .init(name: name, path: path, isDirectory: true, isDraft: draft)
        }
        let root = "/top"
        var traversal = TreeDisplayModel.Traversal(root: root) { $0 == "/top/a/inner" }
        XCTAssertEqual(traversal.nextDirectory(), root)
        traversal.receive([
            directory("", "/top/\u{1}draft", draft: true), directory("a", "/top/a"),
            directory("b", "/top/b"), directory("c", "/top/c"),
        ])
        XCTAssertEqual(traversal.pendingDirectories, ["/top/c", "/top/b", "/top/a"])
        XCTAssertEqual(traversal.nextDirectory(), "/top/a")
        traversal.receive([directory("inner", "/top/a/inner")])
        XCTAssertEqual(traversal.pendingDirectories, ["/top/c", "/top/b", "/top/a/inner"])
        XCTAssertEqual(traversal.nextDirectory(), "/top/a/inner")
        traversal.receive([.init(name: "note.txt", path: "/top/a/inner/note.txt", isDirectory: false)])
        XCTAssertEqual(traversal.nextDirectory(), "/top/b")
        traversal.receive(nil)
        XCTAssertEqual(traversal.nextDirectory(), "/top/c")
        traversal.receive([])
        XCTAssertNil(traversal.nextDirectory())
        XCTAssertEqual(traversal.rows.map(\.depth), [0, 0, 1, 0, 0])
        XCTAssertEqual(traversal.rows.map(\.path), [
            "/top/\u{1}draft", "/top/a/inner", "/top/a/inner/note.txt", "/top/b", "/top/c",
        ])
        XCTAssertEqual(traversal.rows[1].compactPrefix.map(\.path), ["/top/a"])
    }

    func testSharedTreePreservesExistingFileRowIdentityAndCompaction() {
        let files = [
            TreeDisplayModel.Row(name: "one", path: "root/folder/one", isDirectory: false),
            TreeDisplayModel.Row(name: "two", path: "root/folder/two", isDirectory: false),
        ]
        let rows = TreeDisplayModel.PathTree(files, section: "ordinary").rows(collapsed: [])
        XCTAssertEqual(rows.first?.displayName, "root / folder")
        XCTAssertEqual(rows.first?.id, "ordinary:root/folder/")
        XCTAssertEqual(rows.filter { !$0.isDirectory }.map(\.id).sorted(),
                       ["ordinary:root/folder/one", "ordinary:root/folder/two"])
        XCTAssertEqual(TreeDisplayModel.PathTree([], section: "ordinary").rows(collapsed: []), [])
    }

    func testSharedTreeStatusAndCompaction() {
        let statuses: [(Character, TreeDisplayModel.Status)] = [
            ("M", .modified), ("A", .added), ("?", .untracked), ("D", .deleted),
            ("R", .renamed), ("C", .copied), ("U", .conflict), ("!", .ignored), ("T", .changed),
        ]
        let rows = statuses.map { character, status -> TreeDisplayModel.Row in
            XCTAssertEqual(TreeDisplayModel.Status(character), status)
            return TreeDisplayModel.Row(
                name: "\(character).swift",
                path: "dir/renamed/\(character).swift",
                isDirectory: false,
                status: status
            )
        }
        let display = TreeDisplayModel.PathTree(rows, section: "unstaged").rows(collapsed: [])
        XCTAssertEqual(display.first?.displayName, "dir / renamed")
        XCTAssertEqual(display.first?.depth, 0)
        XCTAssertTrue(display.dropFirst().allSatisfy { !$0.isDirectory && $0.depth == 1 })

        let boundary = ["dir/a.swift", "dir/sub/deep/b.swift", "file10.swift", "file2.swift"].map {
            TreeDisplayModel.Row(name: ($0 as NSString).lastPathComponent, path: $0, isDirectory: false)
        }
        XCTAssertEqual(
            TreeDisplayModel.PathTree(boundary, section: "boundary").rows(collapsed: []).map(\.displayName),
            ["dir", "sub / deep", "b.swift", "a.swift", "file2.swift", "file10.swift"]
        )
    }
}

import Darwin
import Foundation
import Observation
import Synchronization
import XCTest
@testable import Bailey

private actor SuspendedGitStatusBackend: WorkspaceBackend {
    private let delay: Duration
    private let passthrough: DiscardRemoteWorkspaceFixture?
    private let blockedSubcommand: String?
    private var running = 0
    private var started = 0
    private var cancelled = 0

    init(delay: Duration = .seconds(8),
         passthrough: DiscardRemoteWorkspaceFixture? = nil,
         blockedSubcommand: String? = nil) {
        self.delay = delay
        self.passthrough = passthrough
        self.blockedSubcommand = blockedSubcommand
    }

    func counts() -> (running: Int, started: Int, cancelled: Int) {
        (running, started, cancelled)
    }

    func run(argv: [String], cwd: String?, env: [String: String]?,
             stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        let matchingRead = argv.count > 1 && argv[0] == "git"
            && argv[1] == blockedSubcommand
            && (blockedSubcommand != "diff" || argv.contains("--name-status"))
        if let passthrough, !matchingRead {
            return try await passthrough.run(
                argv: argv, cwd: cwd, env: env, stdin: stdin, timeout: timeout
            )
        }
        running += 1
        started += 1
        defer { running -= 1 }
        do {
            try await Task.sleep(for: delay)
        } catch is CancellationError {
            cancelled += 1
            throw CancellationError()
        }
        return .init(status: -2, stdout: Data(), stderr: Data())
    }

    func list(directory: String) async throws -> [WorkspaceEntry] { [] }
    func stat(path: String) async throws -> WorkspaceStat? { nil }
    func readSymlinkDestination(path: String) async throws -> String? { nil }
    func read(path: String, maxBytes: Int) async throws -> Data { throw WorkspaceError.notFound }
    func write(path: String, data: Data) async throws { throw WorkspaceError.notFound }
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        throw WorkspaceError.notFound
    }
    func createFile(path: String) async throws { throw WorkspaceError.notFound }
    func createDirectory(path: String) async throws { throw WorkspaceError.notFound }
    func copy(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func rename(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func delete(paths: [String]) async throws { throw WorkspaceError.notFound }
}

@MainActor
class GitStatusFixture: XCTestCase {
    fileprivate func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() {
            guard Date() < deadline else {
                XCTFail("Git model did not settle")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    fileprivate func requireHistoricalFiles(
        _ commit: GitStatusModel.RecentCommit, in model: GitStatusModel
    ) async throws -> [GitStatusModel.RecentCommit.FileChange] {
        model.loadHistoricalFiles(for: commit)
        try await wait { model.historicalFiles(for: commit) != nil }
        return try XCTUnwrap(model.historicalFiles(for: commit))
    }
}

@MainActor
final class GitStatusModelTests: GitStatusFixture {
    @MainActor private lazy var workspaceApplication = WorkspaceApplication()

    func testChangesNavigationKeepsTheVisibleSectionBoundaries() {
        func row(_ path: String, in section: GitStatusModel.ChangeSection,
                 directory: Bool = false) -> GitStatusModel.ChangeItem {
            .init(kind: section, row: .init(name: path, path: path, isDirectory: directory),
                  entry: directory ? nil : .init(path: path, staged: "M", unstaged: "M"))
        }
        let conflicts = [row("same", in: .merge)]
        let staged = [row("root", in: .staged, directory: true), row("root/file", in: .staged),
                      row("same", in: .staged)]
        let unstaged = [row("same", in: .unstaged), row("last", in: .unstaged)]
        for mask in 0..<8 {
            let merge = mask & 1 == 0 ? [] : conflicts
            let stage = mask & 2 == 0 ? [] : staged
            let changes = mask & 4 == 0 ? [] : unstaged
            let navigation = GitStatusModel.ChangeNavigation(merge: merge, staged: stage, changed: changes)
            let expected = merge + stage + changes
            XCTAssertEqual(navigation.count, expected.count)
            XCTAssertEqual(Array(navigation.reversed()).map(\.kind), expected.reversed().map(\.kind))
            for end in navigation.indices {
                XCTAssertEqual(navigation[..<end].last(where: { $0.row.isDirectory })?.row.id,
                               expected[..<end].last(where: { $0.row.isDirectory })?.row.id)
            }
            for index in navigation.indices {
                XCTAssertEqual(navigation[index].kind, expected[index].kind)
                XCTAssertEqual(navigation[index].row.id, expected[index].row.id)
                XCTAssertEqual(navigation[index].entry, expected[index].entry)
            }
        }
    }

    func testStatusMembershipKeepsSamePathAlternativesAndRequiresVerification() throws {
        let tracked = "\u{e9}.txt"
        let untracked = "e\u{301}.txt"
        let oid = String(repeating: "b", count: 40)
        XCTAssertEqual(tracked, untracked) // Distinct Git bytes, one Swift path key.
        XCTAssertNotEqual(Array(tracked.utf8), Array(untracked.utf8))
        var status = GitStatusModel.parseStatus(
            "1 .M N... 100644 100644 100644 \(oid) \(oid) \(tracked)\0? \(untracked)\0"
        )
        status.topLevel = "/tmp/bailey-verified-fixture"
        status.branch = "main"
        status.headOID = oid
        let original = GitStatusModel.StatusPresentation(status, generation: 22)
        let section = try XCTUnwrap(original.sections[.unstaged])
        XCTAssertEqual(section.positions[tracked], 0)
        XCTAssertEqual(section.positions[untracked], 0, "Visible lookup keeps the first row")
        let rows = section.entries
        XCTAssertEqual(rows.map(\.staged), [".", "?"])
        XCTAssertEqual(Set(rows).count, 2)
        for row in rows {
            XCTAssertTrue(original.contains(row, in: .unstaged))
            XCTAssertFalse(original.contains(row, in: .staged))
            var wrong = row
            wrong.origPath = "previous.txt"
            XCTAssertFalse(original.contains(wrong, in: .unstaged))
        }
        let cached = original.rebound(to: 22, verified: false)
        XCTAssertEqual(cached.sections[.unstaged]?.entries, rows)
        for row in rows { XCTAssertFalse(cached.contains(row, in: .unstaged)) }
        let accepted = cached.rebound(to: 22, verified: true)
        for row in rows { XCTAssertTrue(accepted.contains(row, in: .unstaged)) }
        let retargeted = original.rebound(to: 23, verified: true)
        for row in rows { XCTAssertFalse(retargeted.contains(row, in: .unstaged)) }
        let retargetedRows = try XCTUnwrap(retargeted.sections[.unstaged]?.entries)
        for row in retargetedRows { XCTAssertTrue(retargeted.contains(row, in: .unstaged)) }
    }

    func testPorcelainStatusKeepsExactPathsAndRenameRecordBoundaries() throws {
        let original = "旧 名字\nwith\tspaces.swift"
        let destination = "e\u{301}-😀 queue.swift"
        let duplicate = "dual\nentry.swift"
        let remaining = "still independent.txt"
        let conflict = "has both sides.txt"
        let ignored = "build/generated.txt"
        let oid = String(repeating: "a", count: 40)
        let result = GitStatusModel.parseStatus([
            "# branch.oid \(oid)", "# branch.head (detached)", "# branch.upstream origin/next", "# branch.ab +3 -2",
            "", "2 malformed", "? \(remaining)",
            "2 R. N... 100644 100644 100644 \(oid) \(oid) R100 \(destination)", "", original,
            "1 D. N... 100644 000000 000000 \(oid) \(oid) \(duplicate)", "? \(duplicate)", "? \(duplicate)",
            "u UU N... 100644 100644 100644 100644 \(oid) \(oid) \(oid) \(conflict)", "! \(ignored)",
        ].joined(separator: "\0"))
        XCTAssertTrue(result.hasHead)
        XCTAssertEqual(result.headOID, oid)
        XCTAssertEqual(result.branch, "detached HEAD")
        XCTAssertEqual(result.upstream, "origin/next")
        XCTAssertEqual(result.ahead, 3)
        XCTAssertEqual(result.behind, 2)
        XCTAssertEqual(result.entries.map(\.path), [remaining, destination, duplicate, duplicate, conflict])
        let rename = try XCTUnwrap(result.entries.first { $0.staged == "R" })
        XCTAssertEqual(Array(rename.path.utf8), Array(destination.utf8))
        XCTAssertEqual(Array(try XCTUnwrap(rename.origPath).utf8), Array(original.utf8))
        XCTAssertEqual(result.entries.filter { $0.path == duplicate }.map(\.staged), ["D", "?"])
        XCTAssertTrue(try XCTUnwrap(result.entries.last).isConflict)
        XCTAssertEqual(result.ignoredPaths, [ignored])
    }

    func testVerifiedGitEntriesKeepValueEqualityAndRejectStaleTargets() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-EntryOrigin-" + UUID().uuidString, isDirectory: true)
        let root = base.appendingPathComponent("primary", isDirectory: true)
        let clone = base.appendingPathComponent("same-history", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try initializeGitFixture(in: root, name: "Entry Origin Fixture", email: "origin@invalid")
        @discardableResult
        func git(_ args: [String], in directory: URL? = nil) throws -> String {
            let result = GitCommandExecution.run(args, in: (directory ?? root).path)
            _ = try XCTUnwrap(result.status == 0 ? true : nil, result.stderr)
            return result.stdout.trimmingCharacters(in: .newlines)
        }
        let path = "kept.txt"
        let file = root.appendingPathComponent(path)
        let changed = Data("working content\n".utf8)
        try Data("baseline\n".utf8).write(to: file)
        try git(["add", "--", path])
        try git(["commit", "-qm", "base"])
        try git(["clone", "-q", "--local", root.path, clone.path], in: base)
        try changed.write(to: file)
        try changed.write(to: clone.appendingPathComponent(path))

        let current = GitStatusModel()
        let independentlyVerified = GitStatusModel()
        let foreign = GitStatusModel()
        for model in [current, independentlyVerified, foreign] { model.setLocalFileEventsForeground(false) }
        defer { for model in [current, independentlyVerified, foreign] { model.sync(root: "") } }
        current.sync(root: root.path)
        independentlyVerified.sync(root: root.path)
        foreign.sync(root: clone.path)
        try await wait {
            [current, independentlyVerified, foreign].allSatisfy {
                $0.hasResolvedStatus && !$0.isRefreshing && $0.changedEntries.map(\.path) == [path]
            }
        }
        let original = try XCTUnwrap(current.changedEntries.first)
        let sameValues = try XCTUnwrap(independentlyVerified.changedEntries.first)
        XCTAssertEqual(original, sameValues, "Separate reads with the same snapshot values still match")
        XCTAssertTrue(Set([original]).contains(sameValues))
        XCTAssertEqual(current.headOID, foreign.headOID)
        XCTAssertEqual(current.branch, foreign.branch)

        func assertRefuses(_ entry: GitStatusModel.Entry) throws {
            let actualIndex = root.appendingPathComponent(".git/index")
            let before = try Data(contentsOf: actualIndex)
            let accepted = try XCTUnwrap(current.changedEntries.first)
            XCTAssertNotEqual(entry, accepted)
            XCTAssertFalse(Set([accepted]).contains(entry))
            XCTAssertFalse(current.isCurrent(entry))
            current.stageEntries([entry])
            XCTAssertFalse(current.isBusy)
            XCTAssertEqual(try Data(contentsOf: actualIndex), before)
            XCTAssertEqual(try Data(contentsOf: file), changed)
        }

        try assertRefuses(XCTUnwrap(foreign.changedEntries.first)) // Only the repository differs.
        current.sync(root: "")
        current.sync(root: root.path)
        try await wait { current.hasResolvedStatus && !current.isRefreshing && current.changedEntries.map(\.path) == [path] }
        try assertRefuses(original) // Same repository and HEAD, a new target generation.
        let previousBranch = try XCTUnwrap(current.changedEntries.first)
        let headBeforeSwitching = current.headOID
        try git(["switch", "-q", "-c", "new-target"])
        current.refresh()
        try await wait { !current.isRefreshing && current.branch == "new-target" }
        XCTAssertEqual(current.headOID, headBeforeSwitching)
        try assertRefuses(previousBranch) // Same commit, real branch switch.

        let previousHead = try XCTUnwrap(current.changedEntries.first)
        try git(["commit", "-qm", "advance only HEAD", "--allow-empty"])
        current.refresh()
        try await wait { !current.isRefreshing && current.headOID != headBeforeSwitching }
        XCTAssertEqual(current.branch, "new-target")
        try assertRefuses(previousHead) // Same branch, a new commit.
        let currentEntry = try XCTUnwrap(current.changedEntries.first)
        XCTAssertTrue(current.isCurrent(currentEntry))
        let index = root.appendingPathComponent(".git/index")
        let indexBeforeInvalidRows = try Data(contentsOf: index)
        var wrongOriginal = currentEntry
        wrongOriginal.origPath = "another-visible-path.txt"
        var wrongStatus = currentEntry
        wrongStatus.isConflict.toggle()
        for mismatched in [wrongOriginal, wrongStatus] {
            XCTAssertTrue(current.isCurrent(mismatched), "Origin checks alone must not authorize a different row")
            XCTAssertTrue(current.prepareLocalDiscard([mismatched]).isEmpty)
            current.stageEntries([mismatched])
            XCTAssertFalse(current.isBusy)
            XCTAssertEqual(try Data(contentsOf: index), indexBeforeInvalidRows)
            XCTAssertEqual(try Data(contentsOf: file), changed)
        }
        current.stageEntries([currentEntry])
        try await wait { !current.isBusy && !current.isRefreshing && current.stagedEntries.map(\.path) == [path] }
        XCTAssertEqual(try git(["diff", "--cached", "--name-only"]), path)
        XCTAssertEqual(try Data(contentsOf: file), changed)
    }


    func testGitNavigationSurvivesPanelRemountButNotDifferentProjectOrRoot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Git-Nav-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = Project(customDirectory: directory.path, layout: .init())
        let second = Project(customDirectory: directory.path, layout: .init())
        XCTAssertNotEqual(first.id, second.id)
        let git = GitStatusModel()
        git.syncSelectedProject(project: first, isCurrent: { _ in true })
        let selection = GitStatusModel.ChangeSelection(
            scope: "local", repository: directory.path,
            section: "unstaged", path: "same-name.txt"
        )
        let commit = String(repeating: "a", count: 40)
        git.changeCursor = selection
        git.selectChange(selection, visible: .init([selection]))
        git.expandedCommitIDs = [commit]

        git.syncSelectedProject(project: first, isCurrent: { _ in true })
        XCTAssertEqual(git.changeCursor, selection)
        XCTAssertEqual(git.selectedChanges, [selection])
        XCTAssertEqual(git.expandedCommitIDs, [commit],
                       "Rebinding the same panel target must preserve valid disclosure")

        git.syncSelectedProject(project: second, isCurrent: { _ in true })
        XCTAssertNil(git.changeCursor,
                     "Two different projects sharing the same Git root must not share the cursor")
        XCTAssertTrue(git.selectedChanges.isEmpty)
        XCTAssertTrue(git.expandedCommitIDs.isEmpty,
                      "The previous project's Graph must not appear in the new project")

        git.changeCursor = selection
        git.selectChange(selection, visible: .init([selection]))
        git.expandedCommitIDs = [commit]
        git.sync(root: directory.appendingPathComponent("other").path)
        XCTAssertNil(git.changeCursor)
        XCTAssertTrue(git.selectedChanges.isEmpty)
        XCTAssertTrue(git.expandedCommitIDs.isEmpty)
    }

    func testSameProjectRefreshDoesNotInvalidatePanelIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = Project(customDirectory: directory.path, layout: .init())
        let identity = project.panelContext.identity
        let model = GitStatusModel()
        model.syncSelectedProject(project: project) { $0 === project }
        try await wait { model.hasResolvedStatus && !model.isRefreshing }

        let invalidated = expectation(description: "Same-project refresh preserves the panel identity")
        invalidated.isInverted = true
        withObservationTracking({ _ = model.matchesPanelTarget(identity) }) { invalidated.fulfill() }
        model.syncSelectedProject(project: project) { $0 === project }
        try await wait { !model.isRefreshing }
        await fulfillment(of: [invalidated], timeout: 0.1)
        XCTAssertTrue(model.matchesPanelTarget(identity))
    }

    func testSwitchingProjectsAtSameRepositoryKeepsNativeWatcherCurrent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for arguments in [
            ["init", "-q", "-b", "main"],
            ["config", "user.name", "Watcher Test"],
            ["config", "user.email", "watcher@invalid"],
            ["config", "commit.gpgsign", "false"],
            ["commit", "--allow-empty", "-qm", "initial"],
        ] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let first = Project(customDirectory: directory.path, layout: .init())
        let second = Project(customDirectory: directory.path, layout: .init())
        let model = GitStatusModel()
        model.setLocalFileEventsForeground(true)
        model.syncSelectedProject(project: first) { $0 === first }
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        try Data("first project".utf8).write(to: directory.appendingPathComponent("first.txt"))
        try await wait { model.changedEntries.contains(where: { $0.path == "first.txt" }) && !model.isRefreshing }

        model.syncSelectedProject(project: second) { $0 === second }
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.matchesPanelTarget(second.panelContext.identity))
        XCTAssertFalse(model.matchesPanelTarget(first.panelContext.identity))
        try Data("second project".utf8).write(to: directory.appendingPathComponent("second.txt"))
        try await wait { model.changedEntries.contains(where: { $0.path == "second.txt" }) && !model.isRefreshing }
        XCTAssertEqual(Set(model.changedEntries.map(\.path)), ["first.txt", "second.txt"])
    }

    func testWindowRestoresGitFoldersIndependentlyAndReconcilesOfflineStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in ["same", "移动"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        func git(_ args: [String]) {
            let result = GitCommandExecution.run(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args,
                                                in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        func write(_ path: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(path))
        }
        let staged = "same/staged.txt"
        let working = "same/working.txt"
        let moving = "移动/file.txt"
        git(["init", "-q", "-b", "main"])
        for path in [staged, working, moving] { try write(path, "base\n") }
        git(["add", "."])
        git(["-c", "user.name=Bailey", "-c", "user.email=test@invalid", "commit", "-qm", "base"])
        for path in [staged, working, moving] { try write(path, "changed\n") }
        git(["add", "--", staged])

        let app = WorkspaceApplication()
        let source = app.makeWindow()
        source.addLocalFolders([root])
        func load(_ window: WorkspaceWindowModel, scope: String = "local") async throws {
            window.git.sync(root: root.path, scope: scope)
            try await wait { window.git.canUseCurrentStatus && window.git.totalChangeCount == 3 && !window.git.isRefreshing }
        }
        func visible(_ window: WorkspaceWindowModel, _ path: String, _ section: GitStatusModel.ChangeSection) -> Bool {
            window.git.displayChanges(mode: .tree, closed: []).file(path: path, sections: [section]) != nil
        }
        try await load(source)
        source.git.toggleChangeFolder("same", section: .staged)
        source.git.toggleChangeFolder("移动", section: .unstaged)
        XCTAssertFalse(visible(source, staged, .staged))
        XCTAssertTrue(visible(source, working, .unstaged))
        XCTAssertFalse(visible(source, moving, .unstaged))

        let other = app.makeWindow()
        try await load(other)
        XCTAssertTrue(visible(other, staged, .staged), "Independent windows must not share disclosure")
        other.windowClosed()

        let bytes = try JSONEncoder().encode(source.makeWindowSnapshot().snapshot)
        let saved = try JSONDecoder().decode(SessionSnapshot.self, from: bytes)
        source.windowClosed()
        source.git.sync(root: "")
        git(["add", "--", moving])

        let reopened = app.makeWindow()
        defer { reopened.git.sync(root: ""); reopened.windowClosed() }
        try await load(reopened)
        XCTAssertFalse(visible(reopened, staged, .staged), "Last window reopen must preserve Staged disclosure")
        XCTAssertTrue(visible(reopened, working, .unstaged))
        XCTAssertFalse(visible(reopened, moving, .staged), "A verified move while closed inherits disclosure exactly once")

        let cold = WorkspaceApplication().makeWindow()
        defer { cold.git.sync(root: ""); cold.windowClosed() }
        var updates = 0
        cold.git.onWorktreeFolderSnapshotChange = { updates += 1 }
        XCTAssertTrue(cold.restore(from: saved, histories: [:]))
        XCTAssertEqual(updates, 0, "Loading saved state does not request a rewrite")
        try await load(cold, scope: "ssh:other-machine")
        XCTAssertTrue(visible(cold, staged, .staged), "An identical path on a different machine must not inherit disclosure")
        try await load(cold)
        XCTAssertFalse(visible(cold, staged, .staged), "New model must restore the encoded Staged folder")
        XCTAssertTrue(visible(cold, working, .unstaged))
        XCTAssertFalse(visible(cold, moving, .staged))
        XCTAssertEqual(updates, 1, "Persist the accepted cross-section migration")
        cold.git.refresh()
        try await wait { !cold.git.isRefreshing }
        XCTAssertEqual(updates, 1, "An unchanged refresh must not schedule another snapshot")

        cold.git.toggleChangeFolder("same", section: .staged)
        cold.git.toggleChangeFolder("移动", section: .staged)
        XCTAssertEqual(updates, 3)
        XCTAssertNil(cold.makeWindowSnapshot().snapshot.gitWorktreeFolders, "No empty scopes are stored")
        let reopenedExpanded = WorkspaceApplication().makeWindow()
        defer { reopenedExpanded.git.sync(root: ""); reopenedExpanded.windowClosed() }
        XCTAssertTrue(reopenedExpanded.restore(from: cold.makeWindowSnapshot().snapshot, histories: [:]))
        try await load(reopenedExpanded)
        XCTAssertTrue(visible(reopenedExpanded, staged, .staged))
        XCTAssertTrue(visible(reopenedExpanded, moving, .staged))
    }

    func testChangeFolderDisclosureSurvivesStagingAndCompaction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = GitStatusModel()
        defer {
            model.sync(root: "")
            try? FileManager.default.removeItem(at: root)
        }
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + args,
                                                 in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func write(_ path: String, _ value: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(value.utf8).write(to: file)
        }
        _ = git(["init", "-q", "-b", "main"])
        let first = "src/one/a.txt"
        let second = "src/two/b.txt"
        let sibling = "src-other/c.txt"
        for path in [first, second, sibling] { try write(path, "base") }
        _ = git(["add", "."])
        _ = git(["-c", "user.name=Bailey", "-c", "user.email=test@invalid", "commit", "-qm", "base"])
        for path in [first, second, sibling] { try write(path, "index candidate") }
        model.sync(root: root.path)
        try await wait { model.canUseCurrentStatus && model.changedEntries.count == 3 && !model.isRefreshing }

        func tree() -> GitStatusModel.ChangeDisplay {
            model.displayChanges(mode: .tree, closed: [])
        }
        XCTAssertNotNil(tree().file(path: first, sections: [.unstaged]))
        model.toggleChangeFolder("src", section: .unstaged)
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]))
        XCTAssertNotNil(tree().file(path: sibling, sections: [.unstaged]))

        model.stageEntries(model.changedEntries.filter { $0.path == first })
        try await wait { model.stagedEntries.map(\.path) == [first] && !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(git(["diff", "--cached", "--name-only"]), first)
        XCTAssertNotNil(tree().file(path: first, sections: [.staged]), "Partial staging adds a new independent row")
        XCTAssertNil(tree().file(path: second, sections: [.unstaged]))

        try write(first, "worktree after stage")
        model.refresh()
        try await wait { model.changedEntries.contains(where: { $0.path == first }) && !model.isRefreshing }
        model.toggleChangeFolder("src", section: .unstaged)
        let expanded = tree()
        XCTAssertNotNil(expanded.file(path: first, sections: [.staged]))
        XCTAssertNotNil(expanded.file(path: first, sections: [.unstaged]))
        XCTAssertNotEqual(expanded.file(path: first, sections: [.staged])?.row.id,
                          expanded.file(path: first, sections: [.unstaged])?.row.id)

        model.toggleChangeFolder("src/one", section: .staged)
        XCTAssertNil(tree().file(path: first, sections: [.staged]))
        XCTAssertNotNil(tree().file(path: first, sections: [.unstaged]))
        model.toggleChangeFolder("src", section: .unstaged)
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]))
        model.toggleChangeFolder("src/one", section: .staged)
        XCTAssertNotNil(tree().file(path: first, sections: [.staged]))
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]),
                     "Opening a staged folder must not open its simultaneously visible unstaged counterpart")

        model.unstageEntries(model.stagedEntries)
        try await wait { model.stagedEntries.isEmpty && !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(git(["diff", "--cached", "--name-only"]), "")
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]),
                     "Moving into an existing destination must not override the destination")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(first), encoding: .utf8),
                       "worktree after stage")

        _ = git(["add", "--", "src"])
        model.refresh()
        try await wait { model.stagedEntries.count == 2 && !model.isRefreshing }
        XCTAssertEqual(tree().stagedRows.map(\.row.path), ["src"], "An exclusive move carries the folded ancestor")
        XCTAssertNil(tree().file(path: first, sections: [.staged]))
        XCTAssertNotNil(model.displayChanges(mode: .list, closed: []).file(path: first, sections: [.staged]))
        model.unstageEntries(model.stagedEntries)
        try await wait { model.stagedEntries.isEmpty && !model.isBusy && !model.isRefreshing }
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]))

        let checkout = model.repoRoot
        let subfolder = root.appendingPathComponent("src")
        model.sync(root: subfolder.path)
        try await wait { model.canUseCurrentStatus && !model.isRefreshing }
        XCTAssertEqual(model.repoRoot, checkout)
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]),
                     "Opening the same checkout through a subdirectory must preserve disclosure")

        model.sync(root: subfolder.path, scope: "ssh:fixture")
        try await wait { model.canUseCurrentStatus && !model.isRefreshing }
        XCTAssertNotNil(tree().file(path: first, sections: [.unstaged]),
                        "The same checkout path on another machine has independent disclosure")
        model.sync(root: root.path)
        try await wait { model.canUseCurrentStatus && !model.isRefreshing }
        XCTAssertNil(tree().file(path: first, sections: [.unstaged]))
    }

    func testChangeDisclosureDoesNotConfuseFileWithSamePathFolder() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-ChangeDisclosure-DF-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Disclosure D/F Test", email: "disclosure@invalid")
        func git(_ arguments: [String]) throws {
            let run = GitCommandExecution.run(arguments, in: root.path)
            _ = try XCTUnwrap(run.status == 0 ? true : nil, run.stderr)
        }
        let path = root.appendingPathComponent("overlap")
        try Data("old tracked file\n".utf8).write(to: path)
        try git(["config", "status.renames", "false"])
        try git(["add", "--", "overlap"])
        try git(["commit", "-qm", "baseline"])
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let child = path.appendingPathComponent("𝄞 new.swift")
        try Data("let replacement: Int = 42\n".utf8).write(to: child)
        try git(["add", "-A"])

        let model = GitStatusModel()
        defer { model.sync(root: "") }
        model.setLocalFileEventsForeground(false)
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let childPath = "overlap/" + child.lastPathComponent
        XCTAssertEqual(Set(model.stagedEntries.map(\.path)), ["overlap", childPath])
        let expanded = model.displayChanges(mode: .tree, closed: [])
        XCTAssertTrue(expanded.stagedRows.contains { $0.row.isDirectory && $0.row.path == "overlap" })
        XCTAssertNotNil(expanded.file(path: childPath, sections: [.staged]))
        model.toggleChangeFolder("overlap", section: .staged)
        let folded = model.displayChanges(mode: .tree, closed: [])
        XCTAssertNil(folded.file(path: childPath, sections: [.staged]))
        XCTAssertNotNil(folded.file(path: "overlap", sections: [.staged]))
        XCTAssertTrue(model.worktreeFolderSnapshot?["local"]?[model.repoRoot]?["overlap"]?.folded.contains(.staged) == true)

        // A later verified index leaves only the same-path leaf. Its exact key
        // must not keep a stale directory disclosure from the preceding index.
        try FileManager.default.removeItem(at: path)
        try Data("edited tracked file\n".utf8).write(to: path)
        try git(["add", "-A"])
        model.refresh()
        try await wait { !model.isRefreshing && model.stagedEntries.map(\.path) == ["overlap"] }
        XCTAssertNil(model.worktreeFolderSnapshot?["local"]?[model.repoRoot]?["overlap"])
        model.toggleChangeFolder("overlap", section: .staged)
        XCTAssertNil(model.worktreeFolderSnapshot?["local"]?[model.repoRoot]?["overlap"])
    }

    func testLargeChangeTreeIsBuiltOnlyWhenItsActualInputsChange() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Git-Scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = GitStatusModel()
        defer {
            model.sync(root: "")
            try? FileManager.default.removeItem(at: root)
        }
        let initResult = GitCommandExecution.run(["init", "-q", "-b", "main"], in: root.path)
        XCTAssertEqual(initResult.status, 0, initResult.stderr)
        let count = 5_701
        for group in 0..<58 {
            let folder = root.appendingPathComponent("src/group-\(group)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for index in 0..<count {
            let file = root.appendingPathComponent("src/group-\(index / 100)/file-\(index).txt")
            try Data("x\n".utf8).write(to: file)
        }
        model.sync(root: root.path)
        try await wait { model.changedEntries.count == count && model.hasResolvedStatus }
        let initial = model.displayChanges(mode: .tree, closed: [])
        XCTAssertEqual(initial.changedCount, count)
        XCTAssertEqual(initial.changedRows.compactMap(\.entry).count, count)
        XCTAssertEqual(initial.navigation.count, initial.selections.count)
        XCTAssertEqual(initial.file(path: "src/group-57/file-5700.txt", sections: [.unstaged])?.entry?.path,
                       "src/group-57/file-5700.txt")
        XCTAssertNil(initial.file(path: "src/group-57/file-5700.txt", sections: [.staged]))
        XCTAssertNil(initial.file(path: "src/group-57", sections: [.unstaged]))
        let end = try XCTUnwrap(initial.selections.last)
        let startKey = try XCTUnwrap(initial.selections.first)
        XCTAssertEqual(initial.selections.ordered([end, startKey]), [startKey, end])
        XCTAssertEqual(initial.pathFlags[.unstaged]?["src"], [.untracked, .hasDescendants])
        XCTAssertEqual(initial.pathFlags[.unstaged]?["src/group-0"], [.untracked, .hasDescendants])
        XCTAssertEqual(initial.pathFlags[.unstaged]?["src/group-57/file-5700.txt"], .untracked)
        XCTAssertNil(initial.pathFlags[.unstaged]?["src/group-00"])
        let first = initial

        let start = CFAbsoluteTimeGetCurrent()
        for index in 0..<250 {
            model.changeCursor = first.selections[index]
            let displayed = model.displayChanges(mode: .tree, closed: [])
            XCTAssertEqual(displayed.revision, first.revision)
        }
        let cachedMS = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        XCTAssertLessThan(cachedMS, 1_000, "250 cursor moves must not rebuild the Git tree")
        print("GIT_CHANGE_SCALE entries=\(count) reused_250_ms=\(cachedMS)")

        model.toggleCollapsedFolder(GitStatusModel.historyFolderPrefix(model.repoRoot) + "abcd:ignored")
        XCTAssertEqual(model.displayChanges(mode: .tree, closed: []).revision,
                       first.revision, "Graph folder state must not rebuild Changes")
        model.toggleChangeFolder("src", section: .unstaged)
        let folded = model.displayChanges(mode: .tree, closed: [])
        XCTAssertLessThan(folded.changedRows.count, first.changedRows.count)
        XCTAssertEqual(folded.changedCount, count)
        XCTAssertNil(folded.file(path: "src/group-57/file-5700.txt", sections: [.unstaged]))
        XCTAssertNil(folded.selections.ordered([end, startKey]))
        model.toggleChangeFolder("src", section: .unstaged)
        XCTAssertEqual(model.displayChanges(mode: .tree, closed: []).selections,
                       first.selections)
        let foldStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<5 {
            model.toggleChangeFolder("src", section: .unstaged)
            XCTAssertEqual(model.displayChanges(mode: .tree, closed: []).changedRows.count, 1)
            model.toggleChangeFolder("src", section: .unstaged)
            XCTAssertEqual(model.displayChanges(mode: .tree, closed: []).selections, first.selections)
        }
        let foldMS = (CFAbsoluteTimeGetCurrent() - foldStart) * 1_000
        print("GIT_CHANGE_SCALE entries=\(count) fold_10_ms=\(foldMS)")
        XCTAssertLessThan(foldMS, 1_500, "Disclosure must not rebuild or re-sort the status hierarchy")

        let other = root.deletingLastPathComponent().appendingPathComponent("Bailey-Git-Scale-Other-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        XCTAssertEqual(GitCommandExecution.run(["init", "-q", "-b", "main"], in: other.path).status, 0)
        // Return to a previously loaded repository through the production cache,
        // not by assigning a mock display to the Git model.
        model.sync(root: other.path)
        try await wait { model.isRepo && model.rootPath == other.path && !model.isRefreshing }
        let switchStart = CFAbsoluteTimeGetCurrent()
        model.sync(root: root.path)
        let returned = model.displayChanges(mode: .tree, closed: [])
        print("GIT_CHANGE_SCALE entries=\(count) cached_switch_ms=\((CFAbsoluteTimeGetCurrent() - switchStart) * 1_000)")
        XCTAssertEqual(returned.changedCount, count)
        XCTAssertEqual(returned.selections, first.selections)
        XCTAssertEqual(returned.file(path: "src/group-57/file-5700.txt", sections: [.unstaged])?.entry?.path,
                       "src/group-57/file-5700.txt")
        try await wait { !model.isRefreshing }

        let list = model.displayChanges(mode: .list, closed: [])
        XCTAssertEqual(list.changedRows.count, count)
        XCTAssertTrue(list.changedRows.allSatisfy { !$0.row.isDirectory })
        XCTAssertEqual(model.displayChanges(mode: .list, closed: [.unstaged])
                       .changedRows.count, 0)

        let beforeRefresh = model.changeEntriesRevision
        model.refresh(kind: .indexOnly)
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.changeEntriesRevision, beforeRefresh)
        let refreshed = model.displayChanges(mode: .tree, closed: [])
        XCTAssertEqual(model.displayChanges(mode: .tree, closed: []).revision,
                       refreshed.revision)

        guard let entry = model.changedEntries.first else {
            XCTFail("Expected untracked files")
            return
        }
        model.stageEntries([entry])
        try await wait {
            model.stagedEntries.contains { $0.path == entry.path }
                && !model.isBusy && !model.isRefreshing
        }
        let stagedDisplay = model.displayChanges(mode: .tree, closed: [])
        XCTAssertEqual(stagedDisplay.stagedCount, 1)
        XCTAssertEqual(stagedDisplay.changedCount, count - 1)
        let stagedPath = GitCommandExecution.run(["ls-files", "--", entry.path], in: root.path)
        XCTAssertEqual(stagedPath.status, 0)
        XCTAssertEqual(stagedPath.stdout.trimmingCharacters(in: .whitespacesAndNewlines), entry.path)

        guard let staged = model.stagedEntries.first(where: { $0.path == entry.path }) else {
            XCTFail("Expected staged entry")
            return
        }
        model.unstageEntries([staged])
        try await wait {
            model.stagedEntries.isEmpty && model.changedEntries.count == count
                && !model.isBusy && !model.isRefreshing
        }

        model.stageAll()
        try await wait {
            model.stagedEntries.count == count && model.changedEntries.isEmpty
                && !model.isBusy && !model.isRefreshing
        }
        model.unstageAll()
        try await wait {
            model.stagedEntries.isEmpty && model.changedEntries.count == count
                && !model.isBusy && !model.isRefreshing
        }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(entry.path)),
                       Data("x\n".utf8), "Git operations must preserve actual worktree bytes")
    }

    func testBulkSelectionUsesPathComponentsAndDoesNotSearchSelectedKeysQuadratically() {
        let entries = (0..<20_000).map { index in
            GitStatusModel.Entry(
                path: "src/group-\(index / 500)/file-\(index).txt",
                staged: "?", unstaged: "?"
            )
        }
        let chosen = Set(entries.prefix(10_000).map(\.path))
        let start = CFAbsoluteTimeGetCurrent()
        let selected = GitStatusModel.entriesUnderSelection(entries, selectedPaths: chosen)
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1_000
        XCTAssertEqual(selected.count, 10_000)
        XCTAssertEqual(GitStatusModel.entriesUnderSelection(
            entries, selectedPaths: ["src/group-39"]).count, 500)
        XCTAssertEqual(GitStatusModel.entriesUnderSelection(
            entries, selectedPaths: ["src/group-3"]).count, 500)
        XCTAssertEqual(GitStatusModel.entriesUnderSelection(
            [.init(path: "中文/层理/😀.swift", staged: "?", unstaged: "?")],
            selectedPaths: ["中文/层理"]
        ).count, 1)
        XCTAssertLessThan(elapsed, 1_500)
        print("GIT_SELECTED_SCALE entries=20000 selected=10000 elapsed_ms=\(elapsed)")
    }

    func testGitChangeSelectionProjectionCostsAtOneHundredAndTenThousandRows() {
        func p95(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[Int(Double(sorted.count - 1) * 0.95)]
        }
        for count in [1, 100, 10_000] {
            let rows = (0..<count).map { index in
                TreeDisplayModel.Row(
                    name: "entry\(index).swift", path: "dir/entry\(index).swift",
                    isDirectory: false, status: .init("M")
                )
            }
            let model = GitStatusModel()
            var projectionCosts: [Double] = []
            var selectionCosts: [Double] = []
            for sample in 0..<30 {
                let t0 = CFAbsoluteTimeGetCurrent()
                let visible = rows.map {
                    GitStatusModel.ChangeSelection(
                        scope: "local", repository: "/fixture",
                        section: "unstaged", path: $0.path
                    )
                }
                let order = GitStatusModel.ChangeSelectionOrder(visible)
                let t1 = CFAbsoluteTimeGetCurrent()
                let position = [0, count / 2, count - 1][sample % 3]
                model.selectChange(visible[position], visible: order,
                                   extending: sample % 3 == 2,
                                   toggling: sample % 3 == 1)
                let t2 = CFAbsoluteTimeGetCurrent()
                projectionCosts.append((t1 - t0) * 1_000)
                selectionCosts.append((t2 - t1) * 1_000)
                XCTAssertEqual(visible.count, count)
                XCTAssertTrue(visible.contains(model.changeCursor ?? visible[position]))
            }
            print("AUDIT_P2_T5_GIT_SELECTION rows=\(count) samples=30 projection_p95_ms=\(p95(projectionCosts)) selection_p95_ms=\(p95(selectionCosts))")
        }
    }

    func testVisibleChangeIndexPreservesSparseOrderAndRejectsAmbiguousTargetsAtScale() {
        for count in [1_000, 10_000, 100_000] {
            let keys = (0..<count).map {
                GitStatusModel.ChangeSelection(scope: "local", repository: "/fixture",
                    section: "unstaged", path: "Sources/Module-\($0).swift")
            }
            let order = GitStatusModel.ChangeSelectionOrder(keys)
            let selected: Set<GitStatusModel.ChangeSelection> = [keys[0], keys[count / 2], keys[count - 1]]
            let expected = [keys[0], keys[count / 2], keys[count - 1]]
            var scan: [Double] = []
            var indexed: [Double] = []
            for _ in 0..<30 {
                let start = CFAbsoluteTimeGetCurrent()
                XCTAssertEqual(keys.filter { selected.contains($0) }, expected)
                scan.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                let begin = CFAbsoluteTimeGetCurrent()
                XCTAssertEqual(order.ordered(selected), expected)
                XCTAssertEqual(order.position(of: keys[count - 1]), count - 1)
                indexed.append((CFAbsoluteTimeGetCurrent() - begin) * 1_000)
            }
            XCTAssertNil(order.ordered([.init(scope: "remote", repository: "/fixture",
                                               section: "unstaged", path: keys[0].path)]))
            let duplicate = GitStatusModel.ChangeSelectionOrder([keys[0], keys[0], keys[1]])
            XCTAssertEqual(duplicate.position(of: keys[0]), 0)
            XCTAssertNil(duplicate.ordered([keys[0]]))
            XCTAssertEqual(duplicate.ordered([keys[1]]), [keys[1]])
            XCTAssertEqual(order.ordered(Set(keys)), keys)
            print("GIT_SELECTION_INDEX count=\(count) scan=\(scan.sorted()[15]) indexed=\(indexed.sorted()[15]) scan_p95=\(scan.sorted()[28]) indexed_p95=\(indexed.sorted()[28]) scan_max=\(scan.max()!) indexed_max=\(indexed.max()!)")
        }
    }

    func testUnchangedBackgroundRefreshDoesNotRepublishChangesOrGraph() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for arguments in [
            ["init", "-q", "-b", "main"],
            ["config", "user.name", "Event Test"],
            ["config", "user.email", "event@invalid"],
            ["config", "commit.gpgsign", "false"],
        ] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let file = directory.appendingPathComponent("tracked.txt")
        try Data("one\n".utf8).write(to: file)
        for arguments in [["add", "."], ["commit", "-qm", "initial"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        try Data("one\ntwo\n".utf8).write(to: file)

        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:poll-test")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let originalChanges = model.changedEntries
        XCTAssertEqual(originalChanges.map(\.path), ["tracked.txt"])
        let originalCommits = model.recentCommits

        let changesPublished = expectation(description: "Unchanged refresh does not republish Changes")
        changesPublished.isInverted = true
        withObservationTracking({
            _ = model.branch
            _ = model.changedEntries
        }) { changesPublished.fulfill() }
        let menuChanged = expectation(description: "Unchanged refresh does not rebuild graph menu")
        menuChanged.isInverted = true
        withObservationTracking({
            _ = model.recentCommits
            _ = model.stashes
            _ = model.refsByName
            _ = model.worktreeLocations
            _ = model.statusError
            _ = model.hasResolvedStatus
            _ = model.isResolvingInitialStatus
        }) { menuChanged.fulfill() }

        await backend.suspendNextGitRequest()
        model.refresh()
        let deadline = Date().addingTimeInterval(10)
        while !(await backend.awaitingGit), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let suspended = await backend.awaitingGit
        XCTAssertTrue(suspended, "The test must observe an actual in-flight refresh")
        XCTAssertEqual(model.changedEntries, originalChanges, "In-flight refresh must preserve confirmed entries")
        await backend.releaseGitRequest()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.recentCommits, originalCommits)
        await fulfillment(of: [changesPublished, menuChanged], timeout: 0.2)

        try Data("another change\n".utf8).write(to: directory.appendingPathComponent("other.txt"))
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(Set(model.changedEntries.map(\.path)), ["tracked.txt", "other.txt"])
        XCTAssertEqual(model.recentCommits, originalCommits)
    }

    func testSourceIndexRefreshFollowsEachVerifiedCoreAndNotDetailsOrCache() async throws {
        @MainActor final class Receipts {
            var count = 0
        }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-IndexRefresh-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try initializeGitFixture(in: base, name: "Index Source Test", email: "index@invalid")
        let root = LocalPathScope.physicalPath(base.path)
        let file = base.appendingPathComponent("tracked.swift")
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: root)
            guard result.status == 0 else { XCTFail(result.stderr); throw WorkspaceError.notFound }
        }
        try Data("let value = 0\n".utf8).write(to: file)
        try git(["add", "tracked.swift"])
        try git(["commit", "-qm", "base"])
        let receipts = Receipts()
        let event = NotificationCenter.default.addObserver(
            forName: GitStatusModel.repositoryStatusRefreshed, object: LocalWorkspaceBackend.shared, queue: .main
        ) { notification in
            guard notification.userInfo?["root"] as? String == root else { return }
            MainActor.assumeIsolated { receipts.count += 1 }
        }
        defer { NotificationCenter.default.removeObserver(event) }
        let model = GitStatusModel()
        // Isolate the exact receipt of each explicit, real Git refresh.
        model.setLocalFileEventsForeground(false)
        model.sync(root: root)
        try await wait { model.canUseCurrentHistory && !model.isRefreshing }
        XCTAssertEqual(receipts.count, 1, "One core+details refresh is one index read request")

        try Data("let value = 1\n".utf8).write(to: file)
        try git(["add", "tracked.swift"])
        model.refresh()
        try await wait { model.stagedEntries.map(\.path) == ["tracked.swift"] && !model.isRefreshing }
        XCTAssertEqual(receipts.count, 2, "A genuinely newer index still sends another request")

        model.sync(root: "")
        model.sync(root: root)
        XCTAssertEqual(receipts.count, 2, "Display-only cached rows cannot announce an index read")
        try await wait { model.canUseCurrentHistory && !model.isRefreshing }
        XCTAssertEqual(receipts.count, 3)
    }

    func testWatcherRebindRefreshesIndexWrittenAfterItsFirstCore() async throws {
        @MainActor final class Stage {
            var outcome: Int32?
        }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-IndexRebind-\(UUID())", isDirectory: true)
        let primary = base.appendingPathComponent("primary", isDirectory: true)
        let linked = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = LocalPathScope.physicalPath(primary.path)
        let file = primary.appendingPathComponent("tracked.swift")
        try initializeGitFixture(in: primary, name: "Index Rebind Test", email: "rebind@invalid")
        try Data("let value = 0\n".utf8).write(to: file)
        for command in [["add", "tracked.swift"], ["commit", "-qm", "base"],
                        ["worktree", "add", "-qb", "linked", linked.path]] {
            let result = GitCommandExecution.run(command, in: root)
            guard result.status == 0 else { XCTFail(result.stderr); throw WorkspaceError.notFound }
        }
        let blob = GitCommandExecution.runData(
            ["hash-object", "-w", "--stdin"], in: root, stdin: Data("let value = 1\n".utf8))
        let oid = String(decoding: blob.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        XCTAssertEqual(blob.status, 0, blob.stderr)
        let staged = Stage()
        let observer = NotificationCenter.default.addObserver(
            forName: GitStatusModel.repositoryStatusRefreshed, object: LocalWorkspaceBackend.shared, queue: .main
        ) { notification in
            guard notification.userInfo?["root"] as? String == root else { return }
            MainActor.assumeIsolated {
                guard staged.outcome == nil else { return }
                // The first core already read a clean index. Its details
                // have not yet discovered the linked checkout's watch path.
                staged.outcome = GitCommandExecution.run(
                    ["update-index", "--cacheinfo", "100644,\(oid),tracked.swift"], in: root).status
            }
        }
        let model = GitStatusModel()
        defer {
            model.setLocalFileEventsForeground(false)
            NotificationCenter.default.removeObserver(observer)
        }
        model.sync(root: root)
        try await wait {
            model.worktreeLocations.count == 2
                && model.stagedEntries.map(\.path) == ["tracked.swift"] && !model.isRefreshing
        }
        XCTAssertEqual(staged.outcome, 0)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let value = 0\n")
    }

    func testLocalFileChangesRefreshWithoutPollingOrManualRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for arguments in [
            ["init", "-q", "-b", "main"],
            ["config", "user.name", "Event Test"],
            ["config", "user.email", "event@invalid"],
            ["config", "commit.gpgsign", "false"],
            ["commit", "--allow-empty", "-qm", "initial"],
        ] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let tracked = directory.appendingPathComponent("tracked.txt")
        try Data("initial\n".utf8).write(to: tracked)
        for arguments in [["add", "tracked.txt"], ["commit", "-qm", "tracked"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)

        try Data("modified\n".utf8).write(to: tracked)
        try await wait { model.changedEntries.contains { $0.path == "tracked.txt" } }
        XCTAssertTrue(model.changedEntries.contains { $0.path == "tracked.txt" })

        let nested = directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("external edit\n".utf8).write(to: nested.appendingPathComponent("external.txt"))
        try await wait {
            model.changedEntries.contains { $0.path == "nested/external.txt" }
        }
        XCTAssertTrue(model.changedEntries.contains { $0.path == "nested/external.txt" })

        XCTAssertEqual(GitCommandExecution.run(["tag", "external-tag"], in: directory.path).status, 0)
        try await wait { model.refsByName["refs/tags/external-tag"] != nil }
        XCTAssertNotNil(model.refsByName["refs/tags/external-tag"])
    }

    func testLocalGitDirectoriesKeepCommonStorageAndCheckoutOperationsDistinct() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-DirectoryPair-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for (name, storage) in [("ordinary", ".git"), ("separate", "storage\nmetadata")] {
            let group = base.appendingPathComponent(name, isDirectory: true)
            let primary = group.appendingPathComponent("primary", isDirectory: true)
            let linked = group.appendingPathComponent("linked", isDirectory: true)
            let metadata = storage == ".git"
                ? primary.appendingPathComponent(storage, isDirectory: true)
                : group.appendingPathComponent(storage, isDirectory: true)
            try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
            @discardableResult
            func git(_ args: [String], in directory: URL? = nil) throws -> String {
                let result = GitCommandExecution.run(args, in: (directory ?? primary).path)
                _ = try XCTUnwrap(result.status == 0 ? true : nil, result.stderr)
                return result.stdout
            }
            let storageArguments = storage == ".git" ? [] : ["--separate-git-dir", metadata.path]
            try git(["init", "-qb", "main"] + storageArguments)
            _ = try git(["config", "user.name", "Git Directory Test"])
            _ = try git(["config", "user.email", "directory@invalid"])
            _ = try git(["config", "commit.gpgsign", "false"])
            _ = try git(["commit", "-qm", "base", "--allow-empty"])
            _ = try git(["worktree", "add", "-qb", "linked", linked.path])
            let linkedMetadata = try git(["rev-parse", "--absolute-git-dir"], in: linked)
            XCTAssertTrue(linkedMetadata.hasSuffix("\n"))
            let linkedDirectory = URL(fileURLWithPath: String(linkedMetadata.dropLast()), isDirectory: true)
            XCTAssertNotEqual(linkedDirectory.standardizedFileURL, metadata.standardizedFileURL)
            // This in-progress Revert belongs only to the linked checkout,
            // despite both checkouts using one shared Git storage directory.
            let head = try git(["rev-parse", "HEAD"], in: linked)
            try Data(head.utf8).write(to: linkedDirectory.appendingPathComponent("REVERT_HEAD"))
            let linkedModel = GitStatusModel()
            let primaryModel = GitStatusModel()
            defer { linkedModel.sync(root: ""); primaryModel.sync(root: "") }
            linkedModel.setLocalFileEventsForeground(false)
            primaryModel.setLocalFileEventsForeground(false)
            linkedModel.sync(root: linked.path)
            primaryModel.sync(root: primary.path)
            try await wait {
                linkedModel.hasResolvedStatus && !linkedModel.isRefreshing
                    && primaryModel.hasResolvedStatus && !primaryModel.isRefreshing
            }
            XCTAssertTrue(linkedModel.canUseCurrentStatus)
            XCTAssertTrue(primaryModel.canUseCurrentStatus)
            XCTAssertTrue(linkedModel.canUseCurrentHistory)
            XCTAssertTrue(primaryModel.canUseCurrentHistory)
            XCTAssertEqual(linkedModel.worktreeLocations.count, 2)
            XCTAssertEqual(primaryModel.worktreeLocations.count, 2)
            XCTAssertEqual(linkedModel.repositoryOperation, String(localized: "Revert in progress", table: "Git"))
            XCTAssertNil(primaryModel.repositoryOperation)
        }
    }

    func testLinkedWorktreeWatchesCommonGitMetadata() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let primary = base.appendingPathComponent("primary", isDirectory: true)
        let linked = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func git(_ args: [String]) {
            let run = GitCommandExecution.run(args, in: primary.path)
            XCTAssertEqual(run.status, 0, "\(args): \(run.stderr)")
        }
        try initializeGitFixture(in: primary, name: "Worktree Watch Test", email: "watch@invalid")
        git(["commit", "--allow-empty", "-qm", "initial"])
        git(["worktree", "add", "-qb", "feature", linked.path])

        let model = GitStatusModel()
        model.sync(root: linked.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let gitDir = GitCommandExecution.run(["rev-parse", "--absolute-git-dir"], in: linked.path)
        XCTAssertEqual(gitDir.status, 0)
        let watched = GitFileEventWatcher.paths(
            root: linked.path,
            gitDirectory: gitDir.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        XCTAssertTrue(watched.contains(LocalPathScope.physicalPath(linked.path)))
        XCTAssertTrue(watched.contains(LocalPathScope.physicalPath(primary.appendingPathComponent(".git").path)),
                      "Linked worktree must watch the shared refs directory")

        git(["branch", "another-from-primary"])
        try await wait { model.refsByName["refs/heads/another-from-primary"] != nil }
        XCTAssertNotNil(model.refsByName["refs/heads/another-from-primary"])

        let nested = linked.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("from outside Bailey\n".utf8).write(to: nested.appendingPathComponent("new.swift"))
        try await wait { model.changedEntries.contains(where: { $0.path == "src/new.swift" }) }
        XCTAssertTrue(model.changedEntries.contains(where: { $0.path == "src/new.swift" }))
    }

    func testPrimaryWorktreeDetectsUncommittedChangesInAnotherWorktree() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let primary = base.appendingPathComponent("main", isDirectory: true)
        let linked = base.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for args in [
            ["init", "-q", "-b", "main"],
            ["config", "user.name", "Linked Changes"],
            ["config", "user.email", "worktrees@invalid"],
            ["config", "commit.gpgsign", "false"],
            ["commit", "--allow-empty", "-qm", "initial"],
        ] {
            XCTAssertEqual(GitCommandExecution.run(args, in: primary.path).status, 0)
        }
        XCTAssertEqual(GitCommandExecution.run(
            ["worktree", "add", "-qb", "linked", linked.path], in: primary.path
        ).status, 0)
        let model = GitStatusModel()
        model.sync(root: primary.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing
            && model.worktreeLocations.count == 2 }
        XCTAssertTrue(model.otherWorktrees.allSatisfy { $0.entries.isEmpty })
        let linkedRoot = GitCommandExecution.run(
            ["rev-parse", "--show-toplevel"], in: linked.path
        ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(model.worktreeLocations.contains { $0.path == linkedRoot })

        try Data("from another working tree\n".utf8)
            .write(to: linked.appendingPathComponent("external.txt"))
        try await wait {
            model.otherWorktrees.contains {
                $0.path == linkedRoot && $0.entries.contains { $0.path == "external.txt" }
            }
        }
        XCTAssertTrue(model.otherWorktrees.contains {
            $0.path == linkedRoot && $0.entries.contains { $0.path == "external.txt" }
        })
    }

    func testContinuousNativeFileEventsCannotStarveGitRefresh() async throws {
        actor NativeCallbackCount {
            var value = 0
            func record() { value += 1 }
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-GitEventBurst-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q", "-b", "main"],
            ["config", "user.name", "Event Burst Test"],
            ["config", "user.email", "burst@invalid"],
            ["config", "commit.gpgsign", "false"],
            ["commit", "--allow-empty", "-qm", "initial"],
        ] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)

        // Observe the same native stream class as the real Git model, so a
        // delayed or absent OS event cannot masquerade as a debounce failure.
        let callbacks = NativeCallbackCount()
        let probe = try XCTUnwrap(GitFileEventWatcher(paths: [directory.path], onChange: {
            Task { await callbacks.record() }
        }))
        let producer = Task.detached(priority: .utility) {
            for index in 0..<85 {
                try Task.checkCancellation()
                let file = directory.appendingPathComponent("burst-\(index).txt")
                try Data("\(index)".utf8).write(to: file)
                try await Task.sleep(for: .milliseconds(60))
            }
        }
        defer { producer.cancel() }
        let deadline = Date().addingTimeInterval(3)
        var refreshedDuringBurst = false
        while Date() < deadline {
            if model.changedEntries.contains(where: { $0.path.hasPrefix("burst-") }) {
                refreshedDuringBurst = true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        producer.cancel()
        _ = try? await producer.value
        withExtendedLifetime(probe) {}
        let nativeCallbacks = await callbacks.value
        print("P2_GIT_NATIVE_BURST callbacks=\(nativeCallbacks) refreshed_while_writing=\(refreshedDuringBurst)")
        XCTAssertGreaterThan(nativeCallbacks, 3,
                             "The real native FSEvents stream must deliver multiple batches")
        XCTAssertTrue(refreshedDuringBurst,
                      "Continuous events must not cancel the 400 ms refresh forever")
    }

    func testLocalWatcherStopsFollowingPreviousWorkspace() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("first", isDirectory: true)
        let second = base.appendingPathComponent("second", isDirectory: true)
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for args in [
                ["init", "-q", "-b", "main"],
                ["config", "user.name", "Switch Test"],
                ["config", "user.email", "switch@invalid"],
                ["config", "commit.gpgsign", "false"],
                ["commit", "--allow-empty", "-qm", "initial"],
            ] {
                XCTAssertEqual(GitCommandExecution.run(args, in: folder.path).status, 0)
            }
        }
        let model = GitStatusModel()
        model.sync(root: first.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        model.sync(root: second.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let resolvedSecond = GitCommandExecution.run(
            ["rev-parse", "--show-toplevel"], in: second.path
        ).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(model.repoRoot, resolvedSecond)

        let unexpected = expectation(description: "Old worktree events do not query the new repository")
        unexpected.isInverted = true
        withObservationTracking({ _ = model.isRefreshing }) { unexpected.fulfill() }
        try Data("old worktree only\n".utf8).write(to: first.appendingPathComponent("external.txt"))
        await fulfillment(of: [unexpected], timeout: 1)
        XCTAssertEqual(model.repoRoot, resolvedSecond)
        XCTAssertTrue(model.changedEntries.isEmpty)

        try Data("new worktree\n".utf8).write(to: second.appendingPathComponent("external.txt"))
        try await wait { model.changedEntries.contains(where: { $0.path == "external.txt" }) }
    }

    func testInitializeRepositoryUsesTheProjectRootWithoutTerminalSessions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("source.txt")
        let original = Data("original project bytes".utf8)
        try original.write(to: file)
        let project = Project(customDirectory: directory.path, layout: .init())
        let model = GitStatusModel()
        model.syncSelectedProject(project: project) { $0 === project }
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertFalse(model.isRepo)
        XCTAssertTrue(project.sessions.isEmpty)

        let succeeded = await withCheckedContinuation { continuation in
            model.initializeRepository { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(succeeded)
        try await wait { model.isRepo && model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path))
        XCTAssertTrue(project.sessions.isEmpty)
        XCTAssertEqual(project.customDirectory, directory.path)
        XCTAssertTrue(model.changedEntries.contains { $0.path == "source.txt" })
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCreatingLocalGitRepositoryIsObservedWithoutPolling() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertFalse(model.isRepo)
        XCTAssertEqual(GitCommandExecution.run(["init", "-q", "-b", "main"], in: directory.path).status, 0)
        try await wait { model.isRepo && model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
    }

    func testLocalFileEventsPauseInBackgroundAndRestoreOnActivation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q", "-b", "main"], ["config", "user.name", "App State Test"],
            ["config", "user.email", "app@invalid"],
            ["config", "commit.gpgsign", "false"],
            ["commit", "--allow-empty", "-qm", "initial"],
        ] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }

        model.setLocalFileEventsForeground(false)
        try Data("background edit\n".utf8).write(to: directory.appendingPathComponent("background.txt"))
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(model.changedEntries.isEmpty,
                      "Background filesystem events must not start Git queries")

        model.setLocalFileEventsForeground(true)
        try await wait { model.changedEntries.contains(where: { $0.path == "background.txt" }) }
        XCTAssertTrue(model.changedEntries.contains(where: { $0.path == "background.txt" }))

        try Data("foreground edit\n".utf8).write(to: directory.appendingPathComponent("active.txt"))
        try await wait { model.changedEntries.contains(where: { $0.path == "active.txt" }) }
    }

    func testReviewedDiscardRejectsDirtyEditorInOtherWindowAndKeepsUnrelatedDraft() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Git-Discard-Editors-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .newlines)
        }
        try initializeGitFixture(in: directory, name: "Discard Safety", email: "tests@example.invalid")
        let affected = directory.appendingPathComponent("affected.txt")
        let unrelated = directory.appendingPathComponent("unrelated.txt")
        try "baseline\n".write(to: affected, atomically: true, encoding: .utf8)
        try "other\n".write(to: unrelated, atomically: true, encoding: .utf8)
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "baseline"])
        try "disk edit\n".write(to: affected, atomically: true, encoding: .utf8)

        let application = WorkspaceApplication()
        let first = application.makeWindow()
        let second = application.makeWindow()
        defer {
            first.windowClosed()
            second.windowClosed()
        }
        first.addLocalFolders([directory])
        second.addLocalFolders([directory])
        let otherProject = try XCTUnwrap(second.selectedProject)
        let file = FileTab(path: affected.path, backend: LocalWorkspaceBackend.shared,
                           workspaceIdentity: nil)
        let otherFile = FileTab(path: unrelated.path, backend: LocalWorkspaceBackend.shared,
                                workspaceIdentity: nil)
        try await file.waitForText()
        try await otherFile.waitForText()
        otherProject.append(PaneTab(content: .file(file)))
        otherProject.append(PaneTab(content: .file(otherFile)))
        file.replaceFixtureText("unsaved elsewhere\n")
        file.refreshDirtyState()
        otherFile.replaceFixtureText("unrelated draft\n")
        otherFile.refreshDirtyState()
        XCTAssertTrue(file.isDirty && otherFile.isDirty)

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let entry = try XCTUnwrap(model.changedEntries.first { $0.path == "affected.txt" })
        let original = model.prepareLocalDiscard([entry])
        XCTAssertEqual(original.count, 1)
        let mayDiscard: @MainActor @Sendable () -> Bool = {
            application.canRunGitAction(
                repository: directory.path, scope: "local", affectedPaths: [affected.path])
        }
        XCTAssertFalse(mayDiscard())
        XCTAssertFalse(model.confirmLocalDiscard(original, isCurrentTarget: mayDiscard))
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(try String(contentsOf: affected, encoding: .utf8), "disk edit\n")
        XCTAssertEqual(try git(["status", "--porcelain=v1", "--", "affected.txt"]), " M affected.txt")

        let staleReview = try await application.withProtectedFiles(
            paths: [affected.path], workspace: nil
        ) {
            model.confirmLocalDiscard(original, isCurrentTarget: mayDiscard)
        }
        XCTAssertFalse(staleReview, "Saving the draft must invalidate the original discard review")
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try String(contentsOf: affected, encoding: .utf8), "unsaved elsewhere\n")
        XCTAssertTrue(otherFile.isDirty)

        model.refresh()
        try await wait { !model.isRefreshing }
        let updated = try XCTUnwrap(model.changedEntries.first { $0.path == "affected.txt" })
        let reviews = model.prepareLocalDiscard([updated])
        XCTAssertTrue(mayDiscard(), "An unrelated dirty file must not block a scoped discard")
        let completed = try await application.withProtectedFiles(
            paths: [affected.path], workspace: nil
        ) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                _ = model.confirmLocalDiscard(reviews, isCurrentTarget: mayDiscard) { success in
                    application.reloadAfterGitAction(
                        repository: directory.path, scope: "local", affectedPaths: [affected.path]
                    )
                    continuation.resume(returning: success)
                }
            }
        }
        XCTAssertTrue(completed)
        try await wait { !model.isBusy && model.operation?.finishedAt != nil }
        try await wait { file.text == "baseline\n" }
        XCTAssertEqual(try String(contentsOf: affected, encoding: .utf8), "baseline\n")
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "other\n")
        XCTAssertEqual(otherFile.text, "unrelated draft\n")
        XCTAssertTrue(otherFile.isDirty)
        XCTAssertTrue(try git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testScopedGitReloadRefreshesOnlyMatchingStagedDiff() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Git-Index-Reload-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: directory, name: "Scoped Diff Test", email: "tests@example.invalid")
        let a = directory.appendingPathComponent("a.txt")
        let b = directory.appendingPathComponent("b.txt")
        try "a-base\n".write(to: a, atomically: true, encoding: .utf8)
        try "b-base\n".write(to: b, atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-qm", "baseline"])
        try "a-staged\n".write(to: a, atomically: true, encoding: .utf8)
        try "b-staged\n".write(to: b, atomically: true, encoding: .utf8)
        try git(["add", "a.txt", "b.txt"])

        let application = WorkspaceApplication()
        let manager = application.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([directory])
        let project = try XCTUnwrap(manager.selectedProject)
        let first = DiffTab(repoRoot: directory.path, path: "a.txt", source: .staged,
                            untracked: false, origPath: nil,
                            backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        let second = DiffTab(repoRoot: directory.path, path: "b.txt", source: .staged,
                             untracked: false, origPath: nil,
                             backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        project.append(PaneTab(content: .diff(first)))
        project.append(PaneTab(content: .diff(second)))
        try await wait { !first.isLoading && !second.isLoading }
        XCTAssertNil(first.error)
        XCTAssertNil(second.error)
        XCTAssertEqual(first.newContent, "a-staged\n")
        XCTAssertEqual(second.newContent, "b-staged\n")

        try git(["reset", "-q", "--", "a.txt", "b.txt"])
        application.reloadAfterGitAction(
            repository: directory.path, scope: "local", affectedPaths: [a.path]
        )
        try await wait { first.newContent == "a-base\n" }
        XCTAssertEqual(second.newContent, "b-staged\n",
                       "A scoped Git refresh must leave unrelated staged Diff tabs untouched")
    }

    func testReleaseStatusRefreshPhasesOnLargeWorktrees() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_GIT_REFRESH_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BAILEY_GIT_REFRESH_BENCHMARK=1 to measure full status refresh")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-status-benchmark-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func runGit(_ args: [String], in repository: URL) throws {
            let result = GitCommandExecution.run(args, in: repository.path, timeout: 90)
            _ = try XCTUnwrap(result.status == 0 ? true : nil, "Could not build Git benchmark fixture: \(result.stderr)")
        }
        let body = Data("line\n".utf8)
        for fileCount in [1_000, 10_000, 100_000] {
            let repository = directory.appendingPathComponent(String(fileCount))
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
            for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Status benchmark"],
                         ["config", "user.email", "bench@invalid"], ["config", "commit.gpgsign", "false"]] {
                try runGit(args, in: repository)
            }
            try Data("*.cache\n".utf8).write(to: repository.appendingPathComponent(".gitignore"))
            for i in 0..<(fileCount / 2) {
                try body.write(to: repository.appendingPathComponent("tracked-\(i).txt"))
            }
            try runGit(["add", "-A"], in: repository)
            try runGit(["commit", "-qm", "baseline"], in: repository)
            for i in 0..<(fileCount / 2) {
                try body.write(to: repository.appendingPathComponent("new-\(i).txt"))
            }
            let ignoredCount = min(fileCount / 10, 1_000)
            for i in 0..<ignoredCount {
                try body.write(to: repository.appendingPathComponent("ignored-\(i).cache"))
            }
            var core: [Double] = []
            var full: [Double] = []
            for sample in 0..<32 {
                let model = GitStatusModel()
                defer { model.sync(root: "") }
                let times = Mutex((core: 0.0, full: 0.0))
                let done = expectation(description: "Complete status published")
                let start = ProcessInfo.processInfo.systemUptime
                model.sync(root: repository.path)
                withObservationTracking({ _ = model.hasResolvedStatus }) {
                    times.withLock { $0.core = ProcessInfo.processInfo.systemUptime - start }
                }
                withObservationTracking({ _ = model.isRefreshing }) {
                    Task { @MainActor in
                        times.withLock { $0.full = ProcessInfo.processInfo.systemUptime - start }
                        done.fulfill()
                    }
                }
                await fulfillment(of: [done], timeout: 12)
                XCTAssertTrue(model.canUseCurrentStatus)
                XCTAssertTrue(model.canUseCurrentHistory)
                XCTAssertEqual(model.changedEntries.count, fileCount / 2)
                XCTAssertEqual(model.ignoredPaths.count, ignoredCount)
                XCTAssertNil(model.detailError)
                let elapsed = times.withLock { $0 }
                XCTAssertGreaterThan(elapsed.core, 0)
                XCTAssertGreaterThanOrEqual(elapsed.full, elapsed.core)
                if sample >= 2 {
                    core.append(elapsed.core * 1_000)
                    full.append(elapsed.full * 1_000)
                }
            }
            func summary(_ values: [Double]) -> String {
                let sorted = values.sorted()
                let p50 = (sorted[14] + sorted[15]) / 2
                return String(format: "%.3f/%.3f/%.3f", p50, sorted[28], sorted[29])
            }
            print("GIT_REFRESH_RELEASE files=\(fileCount) samples=\(core.count) core_ms_p50_p95_max=\(summary(core))"
                  + " full_ms_p50_p95_max=\(summary(full))")
        }
    }

    func testReleaseLocalRefreshWithManyActualWorktrees() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_GIT_WORKTREES_BENCHMARK"] == "1" else {
            throw XCTSkip("Set BAILEY_GIT_WORKTREES_BENCHMARK=1 to measure linked worktree refreshes")
        }
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-git-multi-worktree-" + UUID().uuidString)
        let body = Data("worktree content\n".utf8)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        func runGit(_ arguments: [String], in directory: URL) throws {
            let run = GitCommandExecution.run(arguments, in: directory.path, timeout: 20)
            _ = try XCTUnwrap(run.status == 0 ? true : nil, run.stderr)
        }
        func childCPU() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_CHILDREN, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000
        }
        func summary(_ values: [Double]) -> String {
            let sorted = values.sorted()
            let p50 = (sorted[14] + sorted[15]) / 2
            return String(format: "%.3f/%.3f/%.3f", p50, sorted[28], sorted[29])
        }
        for (count, divergent) in [(1, false), (4, true), (20, false), (20, true)] {
            let group = fixture.appendingPathComponent("\(count)-\(divergent)")
            let root = group.appendingPathComponent("main")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for arguments in [["init", "-q", "-b", "main"], ["config", "user.name", "Benchmark"],
                              ["config", "user.email", "benchmark@invalid"],
                              ["config", "commit.gpgsign", "false"]] {
                try runGit(arguments, in: root)
            }
            let tracked = root.appendingPathComponent("tracked")
            try FileManager.default.createDirectory(at: tracked, withIntermediateDirectories: true)
            for file in 0..<1024 {
                try body.write(to: tracked.appendingPathComponent("file-\(file).txt"))
            }
            try runGit(["add", "-A"], in: root)
            try runGit(["commit", "-qm", "baseline"], in: root)
            if divergent {
                let base = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path).stdout
                    .trimmingCharacters(in: .newlines)
                var input = ""
                for reference in ["refs/heads/line", "refs/remotes/origin/main"] {
                    for index in 0..<12_000 {
                        input += "commit \(reference)\n"
                            + "committer Benchmark <benchmark@invalid> \(1_600_000_000 + index) +0000\n"
                            + "data \(reference.utf8.count)\n\(reference)\n"
                        if index == 0 { input += "from \(base)\n" }
                        input += "\n"
                    }
                }
                let imported = GitCommandExecution.runData(
                    ["fast-import", "--quiet"], in: root.path, timeout: 30,
                    stdin: Data(input.utf8)
                )
                _ = try XCTUnwrap(imported.status == 0 ? true : nil, imported.stderr)
                try runGit(["config", "remote.origin.url", "."], in: root)
                try runGit(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], in: root)
            }
            for other in 1..<count {
                let path = group.appendingPathComponent("checkout \(other)\n测试")
                try runGit(["worktree", "add", "-q", "-b", "branch-\(other)", path.path,
                            divergent ? "line" : "HEAD"], in: root)
                if divergent { try runGit(["branch", "--set-upstream-to=origin/main"], in: path) }
                if other.isMultiple(of: 2) {
                    try body.write(to: path.appendingPathComponent("修改\nnot tracked.txt"))
                }
            }
            let model = GitStatusModel()
            model.setLocalFileEventsForeground(false)
            defer { model.sync(root: "") }
            var elapsed: [Double] = []
            var cpu: [Double] = []
            for sample in 0..<32 {
                if sample % 3 == 1 {
                    try Data("user edit \(sample)\n".utf8)
                        .write(to: tracked.appendingPathComponent("file-2.txt"))
                }
                let start = ProcessInfo.processInfo.systemUptime
                let cpuStart = childCPU()
                if sample == 0 { model.sync(root: root.path) } else { model.refresh() }
                let done = expectation(description: "Git worktree details published")
                withObservationTracking({ _ = model.isRefreshing }) {
                    Task { @MainActor in done.fulfill() }
                }
                await fulfillment(of: [done], timeout: 12)
                let end = ProcessInfo.processInfo.systemUptime
                let cpuEnd = childCPU()
                XCTAssertTrue(model.hasResolvedStatus)
                XCTAssertTrue(model.canUseCurrentStatus)
                XCTAssertTrue(model.canUseCurrentHistory)
                XCTAssertTrue(model.hasCurrentWorktrees)
                XCTAssertEqual(model.worktreeLocations.count, count)
                XCTAssertEqual(model.otherWorktrees.count, (count - 1) / 2)
                XCTAssertTrue(model.otherWorktrees.allSatisfy {
                    $0.entries.count == 1 && $0.entries.first?.path == "修改\nnot tracked.txt"
                })
                XCTAssertEqual(model.changedEntries.map(\.path), sample == 0 ? [] : ["tracked/file-2.txt"])
                XCTAssertNil(model.detailError)
                if sample >= 2 {
                    elapsed.append((end - start) * 1_000)
                    cpu.append(cpuEnd - cpuStart)
                }
            }
            print("GIT_WORKTREES_RELEASE worktrees=\(count) divergent=\(divergent) samples=\(elapsed.count)"
                    + " full_ms_p50_p95_max=\(summary(elapsed)) child_cpu_ms=\(summary(cpu))")
        }
    }

    func testLinkedWorktreeStatusOmitsUnusedReachabilityButKeepsCurrentCountsAndRows() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-linked-tracking-\(UUID())")
        let main = fixture.appendingPathComponent("main")
        let other = fixture.appendingPathComponent("worktree 空格\n二")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        func git(_ args: [String], in root: URL) throws -> String {
            let result = GitCommandExecution.run(args, in: root.path, timeout: 10)
            return try XCTUnwrap(result.status == 0 ? result.stdout : nil, result.stderr)
                .trimmingCharacters(in: .newlines)
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Fixture"],
                     ["config", "user.email", "fixture@invalid"],
                     ["config", "commit.gpgsign", "false"],
                     ["commit", "--allow-empty", "-qm", "baseline"]] {
            _ = try git(args, in: main)
        }
        _ = try git(["config", "status.aheadBehind", "true"], in: main)
        let upstream = try git(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "upstream"], in: main)
        _ = try git(["config", "remote.origin.url", "."], in: main)
        _ = try git(["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], in: main)
        _ = try git(["update-ref", "refs/remotes/origin/main", upstream], in: main)
        _ = try git(["branch", "--set-upstream-to=origin/main"], in: main)
        _ = try git(["commit", "--allow-empty", "-qm", "local"], in: main)
        let head = try git(["rev-parse", "HEAD"], in: main)
        _ = try git(["worktree", "add", "-q", "-b", "topic", other.path], in: main)
        _ = try git(["branch", "--set-upstream-to=origin/main"], in: other)
        let path = "中文\nrenamed.txt"
        try Data("linked".utf8).write(to: other.appendingPathComponent(path))
        _ = try git(["add", "--", path], in: other)
        try Data("both changed".utf8).write(to: other.appendingPathComponent(path))
        XCTAssertTrue(try git(["status", "--porcelain=v2", "--branch", "-z"], in: other)
            .contains("# branch.ab +1 -1\0"))

        let backend = DiscardRemoteWorkspaceFixture()
        for remote in [false, true] {
            let model = GitStatusModel()
            let scope = remote ? "ssh:linked-status" : "local"
            model.setLocalFileEventsForeground(false)
            model.sync(root: main.path, backend: remote ? backend : nil, scope: scope)
            defer { model.sync(root: "", backend: remote ? backend : nil, scope: scope) }
            try await wait { model.hasResolvedStatus && !model.isRefreshing }
            XCTAssertEqual(model.ahead, 1)
            XCTAssertEqual(model.behind, 1)
            XCTAssertTrue(model.canUseCurrentStatus)
            XCTAssertTrue(model.canUseCurrentReferences)
            XCTAssertTrue(model.hasCurrentWorktrees)
            XCTAssertNil(model.detailError)
            let linked = try XCTUnwrap(model.otherWorktrees.first)
            XCTAssertEqual(linked.branch, "topic")
            XCTAssertEqual(linked.headOID, head)
            XCTAssertEqual(linked.entries.map(\.path), [path])
            XCTAssertEqual(linked.entries.first?.staged, "A")
            XCTAssertEqual(linked.entries.first?.unstaged, "M")
            XCTAssertTrue(model.graphCommits.contains { $0.worktree == linked })
            XCTAssertTrue(model.graphCommits.contains { $0.hash == head && $0.worktree == nil })
        }
        let scripts = (await backend.commands).filter { $0.hasPrefix("sh -s ") }
        XCTAssertEqual(scripts.filter { $0.contains("'--no-ahead-behind'") }.count, 1,
                       "Only the batched linked-worktree read omits the unused traversal")
        XCTAssertFalse(try XCTUnwrap(scripts.first).contains("'--no-ahead-behind'"),
                       "The current worktree must not lose its upstream counts")
    }

    func testFullRefreshReadsChangesAndIgnoreDecorationsWithOneStatusScan() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-shared-status-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout
        }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Shared Status"],
                     ["config", "user.email", "fixture@invalid"], ["config", "commit.gpgsign", "false"]] {
            _ = git(args)
        }
        let tracked = directory.appendingPathComponent("tracked.txt")
        try Data("baseline\n".utf8).write(to: tracked)
        try Data("ignored/\n*.tmp\n".utf8).write(to: directory.appendingPathComponent(".gitignore"))
        _ = git(["add", "-A"])
        _ = git(["commit", "-qm", "baseline"])
        try Data("modified\n".utf8).write(to: tracked)
        let untracked = "new\n中文.txt"
        try Data("new\n".utf8).write(to: directory.appendingPathComponent(untracked))
        let ignored = directory.appendingPathComponent("ignored")
        try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: true)
        try Data("not a change\n".utf8).write(to: ignored.appendingPathComponent("cache.txt"))

        func statusScans(_ commands: [String]) -> Int {
            commands.reduce(0) { count, command in
                count + command.components(separatedBy: " LC_ALL=C git 'status' ").count - 1
                    + (command.hasPrefix("git status ") ? 1 : 0)
            }
        }
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:shared-status")
        defer { model.sync(root: "", backend: backend, scope: "ssh:shared-status") }
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let firstCommands = await backend.commands
        XCTAssertEqual(statusScans(firstCommands), 1, "Full refresh must not scan the same worktree twice")
        XCTAssertEqual(firstCommands.filter { $0.hasPrefix("sh -s ") }.count, 2,
                       "Combined status must use the existing core and detail batches")
        XCTAssertEqual(Set(model.changedEntries.map(\.path)), ["tracked.txt", untracked])
        XCTAssertEqual(model.branch, "main")
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertTrue(model.ignoredPaths.contains("ignored/"))
        XCTAssertEqual(model.fileDecoration(for: ignored.appendingPathComponent("cache.txt").path,
                                            isDirectory: false), .ignored)

        for kind: GitStatusModel.RefreshKind in [.indexOnly, .historyOnly] {
            let start = await backend.commands.count
            model.refresh(kind: kind)
            try await wait { !model.isRefreshing }
            let commands = Array((await backend.commands).dropFirst(start))
            XCTAssertEqual(statusScans(commands), 1)
            XCTAssertFalse(commands.joined(separator: "\n").contains("'--ignored=matching'"),
                           "Partial refresh must keep its existing query range")
            XCTAssertEqual(Set(model.changedEntries.map(\.path)), ["tracked.txt", untracked])
            XCTAssertTrue(model.ignoredPaths.contains("ignored/"))
        }

        // Ignore failure must preserve current core actions, not repeat a failed decoration scan.
        await backend.setIgnoredStatusUnavailable(true)
        let start = await backend.commands.count
        model.refresh()
        try await wait { !model.isRefreshing }
        let recoveryCommands = Array((await backend.commands).dropFirst(start))
        XCTAssertEqual(statusScans(recoveryCommands), 2, "Only a failed combined read may retry the original core")
        let fallback = try XCTUnwrap(recoveryCommands.firstIndex { $0.hasPrefix("git status ") })
        let recoveryTimeouts = Array((await backend.requestTimeouts).dropFirst(start))
        XCTAssertLessThan(try XCTUnwrap(recoveryTimeouts[fallback]), try XCTUnwrap(recoveryTimeouts[0]),
                          "The fallback must consume only the remaining request budget")
        XCTAssertNil(model.statusError)
        XCTAssertNotNil(model.detailError)
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertTrue(model.ignoredPaths.contains("ignored/"))
        model.stageAll()
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNil(model.lastError)
        XCTAssertEqual(Set(git(["diff", "--cached", "--name-only", "-z"]).split(separator: "\0").map(String.init)),
                       ["tracked.txt", untracked])
        XCTAssertEqual(Set(model.stagedEntries.map(\.path)), ["tracked.txt", untracked])

        await backend.setIgnoredStatusUnavailable(false)
        // An explicitly ignored directory still appears in Git status when empty.
        try FileManager.default.removeItem(at: ignored)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.detailError)
        XCTAssertTrue(model.ignoredPaths.isEmpty, "A fresh empty ignore set must replace the previous snapshot")
    }

    func testStatusWatchdogCancelsTheCommandInsteadOfOnlyHidingSpinner() async throws {
        let backend = SuspendedGitStatusBackend(delay: .seconds(40))
        let model = GitStatusModel()
        model.sync(root: "/tmp/bailey-watchdog", backend: backend, scope: "ssh:watchdog")
        let startedDeadline = Date().addingTimeInterval(3)
        while Date() < startedDeadline {
            if await backend.counts().started > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await backend.counts()
        XCTAssertEqual(started.started, 1)
        let deadline = Date().addingTimeInterval(35)
        while model.isRefreshing && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertFalse(model.isRefreshing)
        XCTAssertTrue(model.hasResolvedStatus)
        XCTAssertNotNil(model.statusError)
        let cancelDeadline = Date().addingTimeInterval(1)
        while Date() < cancelDeadline {
            if await backend.counts().running == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let leftover = await backend.counts()
        XCTAssertEqual(leftover.cancelled, 1)
        XCTAssertEqual(leftover.running, 0)
    }

    func testReconnectCancelsHistoricalBinaryReadAndAllowsImmediateRetry() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-History-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "History Cancel Test"],
                     ["config", "user.email", "history@invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data([0, 1, 2, 3]).write(to: root.appendingPathComponent("binary.bin"))
        XCTAssertEqual(GitCommandExecution.run(["add", "binary.bin"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "binary"], in: root.path).status, 0)

        let old = SuspendedGitStatusBackend(
            delay: .seconds(20), passthrough: DiscardRemoteWorkspaceFixture(),
            blockedSubcommand: "show"
        )
        let current = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: old, scope: "ssh:history-cancel")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first)
        model.loadHistoricalChangeDetails(for: commit)
        let startDeadline = Date().addingTimeInterval(3)
        while Date() < startDeadline {
            if await old.counts().started == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await old.counts()
        XCTAssertEqual(started.started, 1)

        model.sync(root: root.path, backend: current, scope: "ssh:history-cancel")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        model.loadHistoricalChangeDetails(for: commit)
        let retryDeadline = Date().addingTimeInterval(3)
        while model.historicalChangeDetails[commit.hash] == nil && Date() < retryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isHistoricalBinaryFile(commit: commit, path: "binary.bin"),
                      "A reconnected channel must not inherit an old permanently pending read")
        let cancelDeadline = Date().addingTimeInterval(1)
        while Date() < cancelDeadline {
            if await old.counts().running == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let leftover = await old.counts()
        XCTAssertEqual(leftover.cancelled, 1)
        XCTAssertEqual(leftover.running, 0)
    }

    func testCollapsingHistoryCancelsPendingFileReadAndReleasesResults() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-History-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "History Cancel Test"],
                     ["config", "user.email", "history@invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data([0, 1, 2, 3]).write(to: root.appendingPathComponent("binary.bin"))
        XCTAssertEqual(GitCommandExecution.run(["add", "binary.bin"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "binary"], in: root.path).status, 0)

        let old = SuspendedGitStatusBackend(
            delay: .seconds(20), passthrough: DiscardRemoteWorkspaceFixture(),
            blockedSubcommand: "show"
        )
        let current = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: old, scope: "ssh:history-cancel")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first)
        model.expandedCommitIDs.insert(commit.id)
        let startDeadline = Date().addingTimeInterval(3)
        while Date() < startDeadline {
            if await old.counts().started == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await old.counts()
        XCTAssertEqual(started.started, 1)

        XCTAssertEqual(model.historicalFilesByOID[commit.hash], .loading)
        model.expandedCommitIDs.remove(commit.id)
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
        let cancelDeadline = Date().addingTimeInterval(2)
        while await old.counts().running > 0 && Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cancelled = await old.counts()
        XCTAssertEqual(cancelled.cancelled, 1)
        XCTAssertEqual(cancelled.running, 0)

        model.sync(root: root.path, backend: current, scope: "ssh:history-cancel")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        model.expandedCommitIDs.insert(commit.id)
        try await wait { model.historicalFiles(for: commit) != nil }
        XCTAssertEqual(model.historicalFiles(for: commit)?.map(\.path), ["binary.bin"])
        try await wait { model.historicalChangeDetails[commit.hash] != nil }
        XCTAssertTrue(model.isHistoricalBinaryFile(commit: commit, path: "binary.bin"))
        model.expandedCommitIDs.remove(commit.id)
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
        XCTAssertNil(model.historicalChangeDetails[commit.hash])
        model.expandedCommitIDs.insert(commit.id)
        try await wait { model.historicalFiles(for: commit) != nil }
        XCTAssertEqual(model.historicalFiles(for: commit)?.map(\.path), ["binary.bin"])
    }

    func testReconnectCancelsStashDetailReadWithoutLosingCurrentFiles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Stash-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "Stash Cancel Test"],
                     ["config", "user.email", "stash@invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let file = root.appendingPathComponent("tracked.txt")
        try Data("base\n".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "tracked.txt"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
        try Data("changed\n".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["stash", "push", "-qm", "saved"], in: root.path).status, 0)

        let old = SuspendedGitStatusBackend(
            delay: .seconds(20), passthrough: DiscardRemoteWorkspaceFixture(),
            blockedSubcommand: "diff"
        )
        let current = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: old, scope: "ssh:stash-cancel")
        try await wait { model.hasCurrentStashes && !model.isRefreshing }
        let stash = try XCTUnwrap(model.stashes.first)
        model.loadStashFiles(for: stash)
        let startDeadline = Date().addingTimeInterval(3)
        while Date() < startDeadline {
            if await old.counts().started == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await old.counts()
        XCTAssertEqual(started.started, 1)

        model.sync(root: root.path, backend: current, scope: "ssh:stash-cancel")
        try await wait { model.hasCurrentStashes && !model.isRefreshing }
        model.loadStashFiles(for: try XCTUnwrap(model.stashes.first))
        try await wait {
            if case .loaded = model.stashFilesByOID[stash.oid] { return true }
            return false
        }
        if case .loaded(let changes) = model.stashFilesByOID[stash.oid] {
            XCTAssertEqual(changes.map(\.path), ["tracked.txt"])
        } else {
            XCTFail("The reconnected channel must load real stash file names")
        }
        let cancelDeadline = Date().addingTimeInterval(1)
        while Date() < cancelDeadline {
            if await old.counts().running == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let leftover = await old.counts()
        XCTAssertEqual(leftover.cancelled, 1)
        XCTAssertEqual(leftover.running, 0)
    }

    func testRemovingStashCancelsItsUnconsumedDetailRead() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Stash-Drop-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "Stash Drop Test"],
                     ["config", "user.email", "stash-drop@invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        let path = root.appendingPathComponent("tracked.txt")
        try Data("base\n".utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["add", "tracked.txt"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
        try Data("changed\n".utf8).write(to: path)
        XCTAssertEqual(GitCommandExecution.run(["stash", "push", "-qm", "to drop"], in: root.path).status, 0)
        let backend = SuspendedGitStatusBackend(
            delay: .seconds(20), passthrough: DiscardRemoteWorkspaceFixture(),
            blockedSubcommand: "diff"
        )
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:stash-drop")
        try await wait { model.hasCurrentStashes && !model.isRefreshing }
        let stash = try XCTUnwrap(model.stashes.first)
        model.loadStashFiles(for: stash)
        let startDeadline = Date().addingTimeInterval(3)
        while await backend.counts().started == 0 && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await backend.counts()
        XCTAssertEqual(started.started, 1)
        XCTAssertEqual(GitCommandExecution.run(["stash", "drop", stash.selector], in: root.path).status, 0)
        model.refresh()
        try await wait { model.hasCurrentStashes && model.stashes.isEmpty && !model.isRefreshing }
        XCTAssertNil(model.stashFilesByOID[stash.oid])
        let cancelDeadline = Date().addingTimeInterval(1)
        while await backend.counts().running > 0 && Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let counts = await backend.counts()
        XCTAssertEqual(counts.cancelled, 1,
                       "Dropping an expanded stash must stop its obsolete Git process")
        XCTAssertEqual(counts.running, 0)
    }

    func testRewrittenHistoryCancelsInvisibleBinaryDetailRead() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-History-Reset-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "History Reset Test"],
                     ["config", "user.email", "history-reset@invalid"],
                     ["config", "commit.gpgsign", "false"],
                     ["commit", "--allow-empty", "-qm", "base"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        try Data([0, 1, 2, 3]).write(to: root.appendingPathComponent("binary.bin"))
        XCTAssertEqual(GitCommandExecution.run(["add", "binary.bin"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "binary"], in: root.path).status, 0)
        let backend = SuspendedGitStatusBackend(
            delay: .seconds(20), passthrough: DiscardRemoteWorkspaceFixture(),
            blockedSubcommand: "show"
        )
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:history-reset")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        let oldCommit = try XCTUnwrap(model.recentCommits.first)
        model.loadHistoricalChangeDetails(for: oldCommit)
        model.loadHistoricalChangeDetails(for: oldCommit)
        let startDeadline = Date().addingTimeInterval(3)
        while await backend.counts().started == 0 && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await backend.counts()
        XCTAssertEqual(started.started, 1,
                       "Repeated expansion must share the same in-flight read")
        XCTAssertEqual(GitCommandExecution.run(["reset", "--hard", "HEAD~1"], in: root.path).status, 0)
        model.refresh()
        try await wait {
            model.hasCurrentHistory && !model.isRefreshing
                && !model.recentCommits.contains(where: { $0.hash == oldCommit.hash })
        }
        let cancelDeadline = Date().addingTimeInterval(1)
        while await backend.counts().running > 0 && Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let counts = await backend.counts()
        XCTAssertEqual(counts.cancelled, 1,
                       "History no longer displayed by Git must not retain a running metadata query")
        XCTAssertEqual(counts.running, 0)
        XCTAssertNil(model.historicalChangeDetails[oldCommit.hash])
    }

    func testReleasingGitPanelCancelsPendingStashDetails() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Stash-Owner-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "Stash Owner Test"],
                     ["config", "user.email", "stash-owner@invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: root.path).status, 0)
        }
        let file = root.appendingPathComponent("tracked.txt")
        try Data("base\n".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "tracked.txt"], in: root.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: root.path).status, 0)
        try Data("stash\n".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["stash", "push", "-qm", "saved"], in: root.path).status, 0)
        let backend = SuspendedGitStatusBackend(
            delay: .seconds(20), passthrough: DiscardRemoteWorkspaceFixture(),
            blockedSubcommand: "diff"
        )
        var model: GitStatusModel? = GitStatusModel()
        model?.sync(root: root.path, backend: backend, scope: "ssh:owner")
        try await wait { model?.hasCurrentStashes == true && model?.isRefreshing == false }
        let stash = try XCTUnwrap(model?.stashes.first)
        model?.loadStashFiles(for: stash)
        let startDeadline = Date().addingTimeInterval(3)
        while await backend.counts().started == 0 && Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await backend.counts()
        XCTAssertEqual(started.started, 1)
        weak var released = model
        model = nil
        XCTAssertNil(released, "Detached metadata operations cannot retain the Git panel")
        let cancelDeadline = Date().addingTimeInterval(1)
        while await backend.counts().running > 0 && Date() < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let counts = await backend.counts()
        XCTAssertEqual(counts.cancelled, 1)
        XCTAssertEqual(counts.running, 0)
    }

    func testNativeFSEventsWatcherCanReleaseItselfFromCallbackWithoutQueueDeadlock() async throws {
        final class Owner: @unchecked Sendable {
            private let lock = NSLock()
            private var watcher: GitFileEventWatcher?

            func install(_ watcher: GitFileEventWatcher?) {
                lock.withLock { self.watcher = watcher }
            }

            func releaseInCallback() {
                lock.withLock { watcher = nil }
            }

            var hasWatcher: Bool { lock.withLock { watcher != nil } }
        }

        for fileEvents in [false, true] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("Bailey-FSEvents-Lifetime-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let released = expectation(description: "FSEvents callback self-release fileEvents=\(fileEvents)")
            released.assertForOverFulfill = false
            let owner = Owner()
            let notify: @Sendable () -> Void = { [weak owner] in
                // The final owner is released on the FSEvents delivery queue,
                // not the main actor. The former queue.sync deinit crashed here.
                guard let owner else { return }
                owner.releaseInCallback()
                released.fulfill()
            }
            owner.install(fileEvents
                ? GitFileEventWatcher(paths: [root.path], onEvents: { _ in notify() })
                : GitFileEventWatcher(paths: [root.path], onChange: notify))
            XCTAssertTrue(owner.hasWatcher, "The native watcher must actually start")
            try Data("change".utf8).write(to: root.appendingPathComponent("changed.txt"))
            await fulfillment(of: [released], timeout: 10)
            XCTAssertFalse(owner.hasWatcher, "All owned watcher resources must be released")
        }
    }

    func testFSEventsCallbackOwnerReleasesOnNormalStopAcrossRepeatedSubscriptions() async throws {
        final class Lifetime: @unchecked Sendable {
            private let lock = NSLock()
            private var observed = 0
            let released: XCTestExpectation

            init(released: XCTestExpectation) { self.released = released }
            func receive(_ events: [GitFileEventWatcher.Event]) {
                lock.withLock { observed += events.count }
            }
            deinit { released.fulfill() }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-FSEvents-Stop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<32 {
            let released = expectation(description: "FSEvents context releases callback \(index)")
            weak var retained: Lifetime?
            var watcher: GitFileEventWatcher?
            do {
                let lifetime = Lifetime(released: released)
                retained = lifetime
                watcher = GitFileEventWatcher(paths: [root.path], onEvents: { [lifetime] events in
                    lifetime.receive(events)
                })
            }
            XCTAssertNotNil(watcher)
            XCTAssertNotNil(retained, "The active stream must own its callback")
            watcher = nil
            await fulfillment(of: [released], timeout: 3)
            XCTAssertNil(retained, "Stopping the stream must release the callback exactly once")
        }
        XCTAssertNil(GitFileEventWatcher(paths: [], onEvents: { _ in }),
                     "No stream or retained callback should be created for an empty target")
    }

    func testNativeFileEventsReportExternalLinkedWorktreeHeadCommit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Linked-HEAD-Event-" + UUID().uuidString)
        let main = root.appendingPathComponent("main")
        let linked = root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ arguments: [String], at directory: URL = main) -> String {
            let result = GitCommandExecution.run(arguments, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Linked HEAD Event", email: "head-event@invalid")
        _ = git(["commit", "--allow-empty", "-qm", "base"])
        _ = git(["worktree", "add", "-q", "--detach", linked.path, "HEAD"])
        let original = git(["rev-parse", "HEAD"], at: linked)
        let gitDirectory = main.appendingPathComponent(".git").path
        let watched = GitFileEventWatcher.paths(
            root: main.path, gitDirectory: gitDirectory, worktrees: [linked.path]
        )
        XCTAssertTrue(watched.contains { LocalPathScope.contains(LocalPathScope.physicalPath(gitDirectory), in: $0) },
                      "The shared Git metadata must be covered by a recursive watcher root")
        XCTAssertTrue(watched.contains { LocalPathScope.contains(LocalPathScope.physicalPath(linked.path), in: $0) },
                      "The linked checkout must also be covered by a watcher root")
        let received = expectation(description: "External linked HEAD commit reaches native FSEvents")
        received.assertForOverFulfill = false
        var watcher = GitFileEventWatcher(paths: watched, onChange: { received.fulfill() })
        XCTAssertNotNil(watcher)
        defer { watcher = nil }

        _ = git(["commit", "--allow-empty", "-qm", "external HEAD"], at: linked)
        XCTAssertNotEqual(git(["rev-parse", "HEAD"], at: linked), original)
        await fulfillment(of: [received], timeout: 10)
    }

    func testWorktreeProtectionUsesEachContentsMachineInsteadOfItsProjectsMachine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bailey-混合-\(UUID())")
        let tree = root.appendingPathComponent("checkout")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: tree)
        try Data("keep".utf8).write(to: tree.appendingPathComponent("file.txt"))
        defer { try? FileManager.default.removeItem(at: root) }
        for projectScope in ["local", "ssh:alpha"] {
            for contentScope in ["local", "ssh:alpha", "ssh:beta"] {
                for kind in ["file", "diff"] {
                    let application = WorkspaceApplication()
                    let window = application.makeWindow()
                    defer { window.windowClosed() }
                    let project = Project(customDirectory: root.appendingPathComponent("elsewhere").path, sshHost: projectScope == "local" ? nil : "alpha", layout: window.dockLayout)
                    let identity = contentScope == "local" ? nil : contentScope
                    let content: PaneContent
                    switch kind {
                    case "file":
                        content = .file(FileTab(path: tree.appendingPathComponent("file.txt").path,
                            backend: LocalWorkspaceBackend.shared, workspaceIdentity: identity))
                    default:
                        content = .diff(DiffTab(repoRoot: tree.path, path: "file.txt", source: .worktree,
                            untracked: true, origPath: nil, backend: LocalWorkspaceBackend.shared,
                            workspaceIdentity: identity))
                    }
                    project.tabs = [PaneTab(content: content)]
                    window.projects = [project]
                    for scope in ["local", "ssh:alpha", "ssh:beta"] {
                        XCTAssertEqual(application.isWorktreeInUse(path: tree.path, scope: scope),
                                       scope == contentScope, "\(projectScope), \(contentScope), \(kind), \(scope)")
                    }
                    XCTAssertFalse(application.isWorktreeInUse(path: tree.path + "-other", scope: contentScope))
                    XCTAssertEqual(application.isWorktreeInUse(path: alias.path, scope: contentScope),
                                   contentScope == "local")
                }
            }
        }
    }

    func testFixedSSHTerminalWorktreeProtectionKeepsItsProjectsScope() throws {
        let application = WorkspaceApplication()
        let window = application.makeWindow()
        defer { window.windowClosed() }
        let project = Project(customDirectory: "/fixture/original", sshHost: "fixture-alias", layout: window.dockLayout)
        window.projects = [project]
        let session = project.newSession(launchCommand: "exec /bin/sh -i")
        session.terminalDidChangeWorkingDirectory("/fixture/other-worktree/subdirectory")
        XCTAssertFalse(session.acceptsLocalFileDrop)
        XCTAssertEqual(project.panelContext.scope, "ssh:fixture-alias")
        for connected in [false, true] {
            if connected {
                let connection = RemoteConnection(user: "fixture", host: "fixture.invalid", port: 2222,
                    controlSocket: URL(fileURLWithPath: "/tmp/bailey-unused-\(UUID())"), sshPID: 0)
                connection.workingDirectory = session.workingDirectory
                connection.markConnected()
                session.remoteConnection = connection
                XCTAssertNotEqual(connection.workspaceIdentity, project.panelContext.scope)
            }
            XCTAssertTrue(application.isWorktreeInUse(path: "/fixture/other-worktree", scope: "ssh:fixture-alias"))
            XCTAssertFalse(application.isWorktreeInUse(path: "/fixture/other-worktree", scope: "local"))
            XCTAssertFalse(application.isWorktreeInUse(path: "/fixture/other-worktree", scope: "ssh:other"))
            XCTAssertFalse(application.isWorktreeInUse(path: "/fixture/other-worktree-copy", scope: "ssh:fixture-alias"))
        }
    }

    func testWorktreeInUseProtectsOpenProjectAndKeepsMachineAndSiblingPathsSeparate() throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-worktree-in-use-" + UUID().uuidString)
        let tree = fixture.appendingPathComponent("checkout")
        let sibling = fixture.appendingPathComponent("checkout-other")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([tree])
        XCTAssertTrue(self.workspaceApplication.isWorktreeInUse(path: tree.path, scope: "local"))
        XCTAssertTrue(self.workspaceApplication.isWorktreeInUse(
            path: tree.resolvingSymlinksInPath().path, scope: "local"
        ), "Equivalent /var and /private/var paths must identify the same checkout")
        XCTAssertFalse(self.workspaceApplication.isWorktreeInUse(path: sibling.path, scope: "local"))
        XCTAssertFalse(self.workspaceApplication.isWorktreeInUse(path: tree.path, scope: "ssh:windows"))

        manager.projects.append(Project(customDirectory: "/d/Github/bailey-test-worktree",
                                        sshHost: "windows", layout: manager.dockLayout))
        XCTAssertTrue(self.workspaceApplication.isWorktreeInUse(
            path: "/d/Github/bailey-test-worktree", scope: "ssh:windows"
        ))
        XCTAssertFalse(self.workspaceApplication.isWorktreeInUse(
            path: "/d/Github/bailey-test-worktree", scope: "local"
        ))
        XCTAssertFalse(self.workspaceApplication.isWorktreeInUse(
            path: "/d/Github/bailey-test-worktree-copy", scope: "ssh:windows"
        ))
    }

    func testWorktreeFileActionsReadIndependentIndexAndWorkingBytes() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-diff-worktree-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let other = fixture.appendingPathComponent("feature workspace")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        func git(_ args: [String], in directory: URL = main) throws -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Diff Worktree Test", email: "worktree-diff@invalid")
        try Data("baseline\n".utf8).write(to: main.appendingPathComponent("tracked.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "baseline"])
        _ = try git(["worktree", "add", "-q", "-b", "feature", other.path, "HEAD"])

        try Data("mac main content\n".utf8).write(to: main.appendingPathComponent("tracked.txt"))
        try Data("other staged\n".utf8).write(to: other.appendingPathComponent("tracked.txt"))
        _ = try git(["add", "tracked.txt"], in: other)
        try Data("other latest content\n".utf8).write(to: other.appendingPathComponent("tracked.txt"))

        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([main])
        let project = try XCTUnwrap(manager.selectedProject)
        let otherRoot = try git(["rev-parse", "--show-toplevel"], in: other)

        manager.openDiff(
            repoRoot: otherRoot, path: "tracked.txt",
            staged: true, untracked: false, origPath: nil
        )
        guard case .diff(let staged)? = project.focusedContent else {
            return XCTFail("Expected staged DiffTab")
        }
        try await wait { staged.hasLoadedContent || staged.error != nil }
        XCTAssertNil(staged.error)
        XCTAssertEqual(staged.oldContent, "baseline\n")
        XCTAssertEqual(staged.newContent, "other staged\n")
        XCTAssertEqual(staged.repoRoot, otherRoot)
        XCTAssertEqual(staged.source, .staged)

        manager.openDiff(
            repoRoot: otherRoot, path: "tracked.txt",
            staged: false, untracked: false, origPath: nil
        )
        guard case .diff(let unstaged)? = project.focusedContent else {
            return XCTFail("Expected worktree DiffTab")
        }
        try await wait { unstaged.hasLoadedContent || unstaged.error != nil }
        XCTAssertNil(unstaged.error)
        XCTAssertEqual(unstaged.oldContent, "other staged\n")
        XCTAssertEqual(unstaged.newContent, "other latest content\n")
        XCTAssertEqual(unstaged.repoRoot, otherRoot)
        XCTAssertEqual(unstaged.source, .worktree)

        // Neither opening another checkout's diff nor switching tabs may
        // rewrite the branch's index or the Mac checkout's working files.
        XCTAssertEqual(
            try String(contentsOf: main.appendingPathComponent("tracked.txt"), encoding: .utf8),
            "mac main content\n"
        )
        XCTAssertEqual(
            try git(["show", ":tracked.txt"], in: other),
            "other staged"
        )
    }

    func testStagedRenameInOtherWorktreeUsesDestinationIndexForUnstagedDiff() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-graph-rename-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let other = fixture.appendingPathComponent("other checkout")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        func git(_ arguments: [String], in directory: URL = main) throws -> String {
            let run = GitCommandExecution.run(arguments, in: directory.path, timeout: 12)
            XCTAssertEqual(run.status, 0, run.stderr)
            return run.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Git Graph", email: "git-graph@invalid")
        let baseline = "alpha\nbeta\ngamma\ndelta\nepsilon\n"
        try Data(baseline.utf8).write(to: main.appendingPathComponent("before.txt"))
        try git(["add", "before.txt"])
        try git(["commit", "-qm", "base"])
        try git(["worktree", "add", "-q", "-b", "feature", other.path, "HEAD"])
        try git(["mv", "before.txt", "after.txt"], in: other)
        let modified = baseline + "uncommitted addition\n"
        try Data(modified.utf8).write(to: other.appendingPathComponent("after.txt"))

        let model = GitStatusModel()
        model.sync(root: main.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let entry = try XCTUnwrap(
            model.graphCommits.compactMap(\.worktree)
                .first(where: { !$0.isCurrent })?.entries.first
        )
        XCTAssertEqual(entry.staged, "R")
        XCTAssertEqual(entry.unstaged, "M")
        XCTAssertEqual(entry.origPath, "before.txt")
        XCTAssertEqual(entry.diffOriginalPath(staged: true), "before.txt")
        XCTAssertNil(entry.diffOriginalPath(staged: false),
                     "The working tree must compare the renamed destination with its own index")
        let otherRoot = try git(["rev-parse", "--show-toplevel"], in: other)
        let manager = self.workspaceApplication.makeWindow()
        defer { manager.windowClosed() }
        manager.addLocalFolders([main])
        let project = try XCTUnwrap(manager.selectedProject)

        manager.openDiff(repoRoot: otherRoot, path: entry.path,
                         staged: true, untracked: false,
                         origPath: entry.diffOriginalPath(staged: true))
        guard case .diff(let stagedTab)? = project.focusedContent else {
            return XCTFail("Expected staged diff")
        }
        try await wait { stagedTab.hasLoadedContent || stagedTab.error != nil }
        XCTAssertNil(stagedTab.error)
        XCTAssertEqual(stagedTab.oldContent, baseline)
        XCTAssertEqual(stagedTab.newContent, baseline)

        manager.openDiff(repoRoot: otherRoot, path: entry.path,
                         staged: false, untracked: false,
                         origPath: entry.diffOriginalPath(staged: false))
        guard case .diff(let workingTab)? = project.focusedContent else {
            return XCTFail("Expected working tree diff")
        }
        try await wait { workingTab.hasLoadedContent || workingTab.error != nil }
        XCTAssertNil(workingTab.error)
        XCTAssertEqual(workingTab.oldContent, baseline)
        XCTAssertEqual(workingTab.newContent, modified)
        XCTAssertEqual(try git(["show", ":after.txt"], in: other), baseline.trimmingCharacters(in: .newlines))
        XCTAssertEqual(try String(contentsOf: main.appendingPathComponent("before.txt"), encoding: .utf8), baseline)
    }

    func testInactiveRepositorySnapshotsEvictDeepHistoryAndOldRootsWithoutLosingDraft() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let roots = (0..<8).map { base.appendingPathComponent("project-\($0)") }
        for (index, root) in roots.enumerated() {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            XCTAssertEqual(GitCommandExecution.run(["init", "-q", "-b", "main"], in: root.path).status, 0)
            var script = ""
            for revision in 0..<(index == 0 ? 96 : 1) {
                let message = "project \(index) revision \(revision)"
                script += "commit refs/heads/main\ncommitter Test <test@invalid> \(1_700_000_000 + revision) +0000\n"
                script += "data \(message.utf8.count)\n" + message + "\n\n"
            }
            let imported = GitCommandExecution.runData(["fast-import", "--quiet"], in: root.path,
                timeout: 15, stdin: Data(script.utf8))
            XCTAssertEqual(imported.status, 0, imported.stderr)
        }
        let model = GitStatusModel()
        model.setLocalFileEventsForeground(false)
        model.sync(root: roots[0].path)
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        for expected in [60, 90, 96] {
            XCTAssertTrue(model.loadMoreCommits())
            try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
            XCTAssertEqual(model.recentCommits.count, expected)
        }
        let expectedHistory = model.recentCommits
        model.commitMessage = "unsaved draft for project 0"
        let folderKey = GitStatusModel.historyFolderPrefix(model.repoRoot) + "head:Sources"
        model.toggleCollapsedFolder(folderKey)
        model.sync(root: roots[1].path)
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        model.sync(root: roots[0].path)
        XCTAssertTrue(model.hasResolvedStatus, "A warm snapshot must restore immediately")
        XCTAssertFalse(model.canUseCurrentStatus, "Cached status is not mutation authority")
        XCTAssertEqual(model.recentCommits, Array(expectedHistory.prefix(60)))
        XCTAssertTrue(model.hasMoreRecentCommits)
        XCTAssertEqual(model.commitMessage, "unsaved draft for project 0")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.count, 60)
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertEqual(model.recentCommits, Array(expectedHistory.prefix(90)))

        for root in roots.dropFirst() {
            model.sync(root: root.path)
            try await wait { model.hasCurrentHistory && !model.isRefreshing }
            XCTAssertEqual(model.recentCommits.count, 1)
        }
        model.sync(root: roots[6].path)
        XCTAssertTrue(model.hasResolvedStatus, "Recent projects still receive the fast cached display")
        XCTAssertEqual(model.recentCommits.first?.subject, "project 6 revision 0")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        model.sync(root: roots[0].path)
        XCTAssertFalse(model.hasResolvedStatus, "Least recently used project must be cold")
        XCTAssertTrue(model.recentCommits.isEmpty)
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits, Array(expectedHistory.prefix(30)))
        XCTAssertEqual(model.commitMessage, "unsaved draft for project 0")
        XCTAssertEqual(model.collapsedFolders, [folderKey])
        model.syncSelectedProject(project: nil) { _ in false }
        model.sync(root: roots[6].path)
        XCTAssertFalse(model.hasResolvedStatus, "Closing the last workspace must release snapshots")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.first?.subject, "project 6 revision 0")
    }

    func testInactiveRepositorySnapshotRecordBudgetEvictsOldLargeProject() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let roots = (0..<3).map { base.appendingPathComponent("project-\($0)") }
        let count = 26_000
        for (index, root) in roots.enumerated() {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            XCTAssertEqual(GitCommandExecution.run(["init", "-q", "-b", "main"], in: root.path).status, 0)
            if index < 2 {
                let folder = root.appendingPathComponent("Sources")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for file in 0..<count {
                    try Data().write(to: folder.appendingPathComponent("file-\(file).swift"))
                }
            }
        }
        let model = GitStatusModel()
        model.setLocalFileEventsForeground(false)
        for root in roots {
            model.sync(root: root.path)
            try await wait { model.hasResolvedStatus && !model.isRefreshing }
            XCTAssertNil(model.statusError)
            XCTAssertEqual(model.changedEntries.count, root == roots[2] ? 0 : count)
        }
        model.sync(root: roots[1].path)
        XCTAssertTrue(model.hasResolvedStatus, "The newest inactive large project remains warm")
        XCTAssertEqual(model.changedEntries.count, count)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        model.sync(root: roots[0].path)
        XCTAssertFalse(model.hasResolvedStatus, "Two 26,000-record snapshots exceed the shared budget")
        XCTAssertTrue(model.changedEntries.isEmpty)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertEqual(model.changedEntries.count, count, "Eviction must not truncate active data")
    }

    func testUnbornRepositoryAndPagedHistorySurviveRepositorySwitch() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = fixture.appendingPathComponent("first")
        let second = fixture.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        func git(_ args: [String], in repository: URL) throws -> String {
            let result = GitCommandExecution.run(args, in: repository.path, timeout: 15)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for repository in [first, second] {
            try initializeGitFixture(in: repository, name: "Git Model Test", email: "test@invalid")
        }

        let model = GitStatusModel()
        model.sync(root: first.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertFalse(model.hasHead)
        XCTAssertNil(model.headOID)
        XCTAssertTrue(model.recentCommits.isEmpty)

        try Data("first commit\n".utf8).write(to: first.appendingPathComponent("initial.txt"))
        model.refresh()
        try await wait { !model.isRefreshing }
        let untracked = try XCTUnwrap(model.changedEntries.first { $0.path == "initial.txt" })
        model.stageEntries([untracked])
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(try git(["diff", "--cached", "--name-only"], in: first), "initial.txt")

        let staged = try XCTUnwrap(model.stagedEntries.first { $0.path == "initial.txt" })
        model.unstageEntries([staged])
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertTrue(try git(["diff", "--cached", "--name-only"], in: first).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.appendingPathComponent("initial.txt").path))

        model.stageEntries([try XCTUnwrap(model.changedEntries.first { $0.path == "initial.txt" })])
        try await wait { !model.isBusy && !model.isRefreshing }
        model.commit(message: "first")
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(try git(["log", "-1", "--format=%s"], in: first), "first")
        XCTAssertTrue(model.hasHead)

        let firstCommit = try git(["rev-parse", "HEAD"], in: first)
        try importGitFixtureHistory(in: first, commits: (1...31).map {
            GitFixtureCommit(message: "revision-\($0)")
        }, parent: firstCommit)
        XCTAssertEqual(try git(["rev-list", "--count", "HEAD"], in: first), "32")
        model.refresh()
        try await wait { !model.isRefreshing && model.recentCommits.count == 30 }
        XCTAssertTrue(model.hasMoreRecentCommits)
        XCTAssertEqual(model.recentCommits.first?.subject, "revision-31")
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits && model.recentCommits.count == 32 }
        XCTAssertFalse(model.hasMoreRecentCommits)
        XCTAssertEqual(model.recentCommits.last?.subject, "first")

        model.sync(root: second.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertFalse(model.hasHead)
        XCTAssertTrue(model.recentCommits.isEmpty)

        model.sync(root: first.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.hasHead)
        XCTAssertEqual(model.recentCommits.count, 32)
        XCTAssertFalse(model.hasMoreRecentCommits)
        XCTAssertEqual(model.recentCommits.first?.subject, "revision-31")
    }
}

@MainActor
final class GitStatusProjectionTests: GitStatusFixture {
    func testFolderBatchSpansSectionsAndHistoryWithoutMutatingGit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Disclosure fixture", email: "disclosure@invalid")
        let replaced = root.appendingPathComponent("staged")
        try Data("old file\n".utf8).write(to: replaced)
        for args in [["add", "--", "staged"], ["commit", "-qm", "Original file"]] {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try FileManager.default.removeItem(at: replaced)
        for folder in ["staged", "目录"] {
            let url = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("test\n".utf8).write(to: url.appendingPathComponent("item.txt"))
        }
        XCTAssertEqual(GitCommandExecution.run(["add", "--", "staged"], in: root.path).status, 0)
        let status = GitCommandExecution.run(["status", "--porcelain=v1", "-z"], in: root.path)
        XCTAssertEqual(status.status, 0, status.stderr)
        let model = GitStatusModel()
        model.setLocalFileEventsForeground(false)
        model.sync(root: root.path)
        try await wait { model.canUseCurrentStatus && !model.isRefreshing }
        let before = model.displayChanges(mode: .tree, closed: [])
        XCTAssertEqual(Set(before.navigation.filter(\.row.isDirectory).map(\.row.path)), ["staged", "目录"])
        let overlapping = before.selections.filter { $0.path == "staged" }
        XCTAssertEqual(Set(overlapping.map(\.isDirectory)), [true, false])
        let oldFile = try XCTUnwrap(overlapping.first { !$0.isDirectory })
        XCTAssertTrue(before.folders(in: [oldFile]).isEmpty)
        model.selectAllChanges(visible: before.selections)
        let selected = model.selectedChanges
        let folders = before.folders(in: selected)
        XCTAssertEqual(Set(folders.map(\.kind)), [.staged, .unstaged])
        let keys = Set(folders.map { $0.kind.folderPrefix(in: model.repoRoot) + $0.row.path })
        let history = GitStatusModel.historyFolderPrefix(model.repoRoot) + "commit:目录"
        let stale = GitStatusModel.historyFolderPrefix("/other") + "commit:目录"
        let notAFolder = GitStatusModel.ChangeSection.staged.folderPrefix(in: model.repoRoot) + "staged/item.txt"
        let batch = keys.union([history, stale, notAFolder])
        var writes = 0
        model.onWorktreeFolderSnapshotChange = { writes += 1 }
        model.toggleChangeFolder("staged", section: .staged)
        model.setFolderExpansion(false, keys: batch)
        XCTAssertEqual(model.collapsedFolders, keys.union([history]))
        XCTAssertEqual(writes, 2)
        let folded = model.displayChanges(mode: .tree, closed: [])
        XCTAssertTrue(folded.navigation.filter(\.row.isDirectory).allSatisfy { !$0.row.isExpanded })
        XCTAssertEqual(folded.navigation.compactMap(\.entry).map(\.path), ["staged"])
        model.setFolderExpansion(false, keys: batch)
        XCTAssertEqual(writes, 2)
        model.setFolderExpansion(true, keys: keys)
        XCTAssertEqual(writes, 3, "One batch publishes and persists once even across sections")
        XCTAssertEqual(model.collapsedFolders, [history])
        XCTAssertEqual(model.displayChanges(mode: .tree, closed: []).selections.keys, before.selections.keys)
        XCTAssertEqual(model.selectedChanges, selected)
        let after = GitCommandExecution.run(["status", "--porcelain=v1", "-z"], in: root.path)
        XCTAssertEqual(after.status, 0, after.stderr)
        XCTAssertEqual(after.stdout, status.stdout)
    }

    func testCollapsingLargeGraphSelectionCancelsInflightAndQueuedReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try initializeGitFixture(in: root, name: "Batch history", email: "history@invalid")
        for index in 0..<12 {
            let result = GitCommandExecution.run(["commit", "--allow-empty", "-qm", "Commit \(index)"], in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let backend = SuspendedGitStatusBackend(delay: .seconds(20),
            passthrough: DiscardRemoteWorkspaceFixture(), blockedSubcommand: "show")
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:batch-disclosure")
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        let ids = Set(model.recentCommits.map(\.id))
        XCTAssertEqual(ids.count, 12)
        model.expandedCommitIDs = ids
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await backend.counts().started < 4 && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await backend.counts()
        XCTAssertEqual(started.running, 4)
        XCTAssertEqual(model.historicalFilesByOID.count, 4)
        model.expandedCommitIDs.removeAll()
        while await backend.counts().running != 0 && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let ended = await backend.counts()
        XCTAssertEqual(ended.running, 0)
        XCTAssertEqual(ended.cancelled, 4)
        XCTAssertEqual(ended.started, 4)
        model.loadExpandedHistoryFiles()
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
        model.expandedCommitIDs = [try XCTUnwrap(model.recentCommits.last?.id)]
        XCTAssertEqual(model.historicalFilesByOID.count, 1, "Re-expansion must not revive the cancelled queue")
        model.releaseHistoryDetails()

        let local = GitStatusModel()
        local.setLocalFileEventsForeground(false)
        local.sync(root: root.path)
        try await wait { local.hasCurrentHistory && !local.isRefreshing }
        XCTAssertEqual(Set(local.recentCommits.map(\.id)), ids)
        local.expandedCommitIDs = ids
        try await wait { local.recentCommits.allSatisfy { local.historicalFiles(for: $0) == [] } }
        XCTAssertEqual(Set(local.historicalFilesByOID.keys), ids, "Pending reads must advance past the first batch")
    }

    func testRemoteURLParserUsesFetchAddressesAndSupportsCRLF() {
        let output = """
        origin\thttps://github.com/team/repo.git (fetch)
        origin\tgit@github.com:team/repo.git (push)
        mirror\tgit@gitee.com:team/repo.git (fetch)
        mirror\tgit@gitee.com:team/repo.git (push)
        """
        let expected = [
            "origin": "https://github.com/team/repo.git",
            "mirror": "git@gitee.com:team/repo.git"
        ]
        XCTAssertEqual(GitStatusModel.parseRemoteURLs(output), expected)
        XCTAssertEqual(GitStatusModel.parseRemoteURLs(
            output.replacingOccurrences(of: "\n", with: "\r\n")
        ), expected)
    }

    func testHistoricalChangeDetailsPreserveCountsAndBinaryRenamePaths() throws {
        let bytes = Data("12\t3\tordinary.txt\u{0}0\t0\t\u{0}old\u{0}new\u{0}-\t-\t\u{0}old.bin\u{0}new.bin\u{0}2\t1\tUnicode 文\t件\n名.txt\u{0}".utf8)
        let details = try XCTUnwrap(GitStatusModel.parseHistoricalChangeDetails(bytes))
        XCTAssertEqual(details.insertions, 14)
        XCTAssertEqual(details.deletions, 4)
        XCTAssertEqual(details.binaryPaths, ["new.bin"])
        XCTAssertEqual(GitStatusModel.parseHistoricalChangeDetails(Data()), .init())
        for malformed in ["1\t2\tfile", "-\t1\tfile\u{0}", "1\t2\t\u{0}old\u{0}",
                          "1\t-2\tfile\u{0}", "\(Int.max)\t0\ta\u{0}1\t0\tb\u{0}"] {
            XCTAssertNil(GitStatusModel.parseHistoricalChangeDetails(Data(malformed.utf8)))
        }
    }

    func testVisibleChangeLineCountsKeepIndexAndWorktreeSeparateAndRefreshSamePaths() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
        }
        try initializeGitFixture(in: root, name: "Stats fixture", email: "stats@invalid")
        try write("dual.swift", "base\nold\nkeep\n")
        try write("deleted.txt", "first\nsecond\n")
        try write("rename-old.txt", "unchanged\n")
        try git(["add", "-A"])
        try git(["commit", "-qm", "Initial"])
        try write("dual.swift", "base\nnew-a\nnew-b\nkeep\n")
        try git(["add", "--", "dual.swift"])
        try git(["rm", "--", "deleted.txt"])
        try git(["mv", "--", "rename-old.txt", "rename-new.txt"])
        try git(["config", "status.renames", "true"])
        try git(["config", "diff.renames", "false"])
        try write("dual.swift", "base\nnew-a\nnew-b\nkeep\nmore\n")
        try write("new 'file\nname.txt", "one\ntwo")
        try write("empty.txt", "")
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("binary.bin"))
        try write("intent.txt", "first\n")
        try git(["add", "-N", "--", "intent.txt"])
        let backend = DiscardRemoteWorkspaceFixture()
        for workspace in [LocalWorkspaceBackend.shared as WorkspaceBackend, backend as WorkspaceBackend] {
            let model = GitStatusModel()
            model.sync(root: root.path, backend: workspace, scope: "stats")
            try await wait { model.hasResolvedStatus && !model.isRefreshing }
            XCTAssertNil(model.changeLineCounts(in: .staged), "Hidden status reads no numstat")
            let request = try XCTUnwrap(model.changeLineCountsRequest)
            await model.loadChangeLineCounts(request: request)
            XCTAssertEqual(model.changeLineCounts(in: .staged), .init(insertions: 2, deletions: 3))
            XCTAssertEqual(model.changeLineCounts(in: .unstaged), .init(insertions: 4, deletions: 0))
            XCTAssertNil(model.changeLineCounts(in: .merge))
            try write("dual.swift", "base\nnew-a\nnew-b\nkeep\nmore\nlast\n")
            model.refresh()
            try await wait { !model.isRefreshing && model.changeLineCountsRequest != request }
            await model.loadChangeLineCounts(request: try XCTUnwrap(model.changeLineCountsRequest))
            XCTAssertEqual(model.changeLineCounts(in: .unstaged), .init(insertions: 5, deletions: 0))
            model.sync(root: "")
            XCTAssertNil(model.changeLineCountsRequest)
            await model.loadChangeLineCounts(request: request)
            XCTAssertNil(model.changeLineCounts(in: .unstaged))
            try write("dual.swift", "base\nnew-a\nnew-b\nkeep\nmore\n")
        }
        let commands = await backend.commands
        XCTAssertTrue(commands.contains { $0.contains("--numstat") })
    }

    func testCommitMessageReadsMultilineTextWithoutExpandingHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) {
            let result = GitCommandExecution.run(args, in: root.path, timeout: 15)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: root, name: "Tooltip fixture",
                                 email: "tooltip@invalid", hooksPath: "/dev/null")
        let file = root.appendingPathComponent("中文.txt")
        try Data("before\n".utf8).write(to: file)
        git(["add", "-A"])
        git(["commit", "-qm", "root"])
        try Data("after\nextra\n".utf8).write(to: file)
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("binary.dat"))
        git(["add", "-A"])
        git(["commit", "-qm", "tooltip title", "-m", "第一段\n\n第二段"])
        git(["commit", "--allow-empty", "-qm", "empty commit"])

        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasCurrentHistory && model.recentCommits.count == 3 }
        let target = model.actionTarget()
        let commits = model.recentCommits
        let latest = await model.readCommitMessage(for: commits[0], target: target)
        let changed = await model.readCommitMessage(for: commits[1], target: target)
        let initial = await model.readCommitMessage(for: commits[2], target: target)
        XCTAssertEqual(latest, "")
        XCTAssertEqual(changed, "第一段\n\n第二段")
        XCTAssertEqual(initial, "")
        XCTAssertTrue(model.historicalFilesByOID.isEmpty, "Reading a message does not expand or load history files")

        model.sync(root: root.path, scope: "local:changed-context")
        let stale = await model.readCommitMessage(for: commits[1], target: target)
        XCTAssertNil(stale)
    }

    func testHostedCommitAvailabilityUpdatesAfterRealPushToEachRemote() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Hosted-\(UUID().uuidString)")
        let repo = folder.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: repo.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: repo, name: "Bailey Test", email: "bailey@example.invalid")
        try Data("base\n".utf8).write(to: repo.appendingPathComponent("test.txt"))
        _ = git(["add", "test.txt"])
        _ = git(["commit", "-qm", "base"])
        let base = git(["rev-parse", "HEAD"])
        for remote in ["origin", "upstream"] {
            _ = git(["init", "--bare", "-q", folder.appendingPathComponent(remote + ".git").path])
            _ = git(["remote", "add", remote, folder.appendingPathComponent(remote + ".git").path])
            _ = git(["push", "-q", remote, "main"])
        }

        try Data("origin only\n".utf8).write(to: repo.appendingPathComponent("test.txt"))
        _ = git(["add", "test.txt"])
        _ = git(["commit", "-qm", "origin only"])
        let originOnly = git(["rev-parse", "HEAD"])
        _ = git(["push", "-q", "origin", "main"])

        try Data("local only\n".utf8).write(to: repo.appendingPathComponent("test.txt"))
        _ = git(["add", "test.txt"])
        _ = git(["commit", "-qm", "local only"])
        let localOnly = git(["rev-parse", "HEAD"])

        let model = GitStatusModel()
        model.sync(root: repo.path)
        try await wait {
            model.hasCurrentHistory && model.canUseCurrentReferences
                && model.recentCommits.contains(where: { $0.hash == localOnly })
        }
        XCTAssertEqual(model.knownRemotesByCommit[base], Set(["origin", "upstream"]))
        XCTAssertEqual(model.knownRemotesByCommit[originOnly], Set(["origin"]))
        XCTAssertNil(model.knownRemotesByCommit[localOnly])

        _ = git(["push", "-q", "upstream", "main"])
        model.refresh()
        try await wait {
            model.hasCurrentHistory && model.canUseCurrentReferences
                && model.refsByName["refs/remotes/upstream/main"]?.oid == localOnly
        }
        XCTAssertEqual(model.knownRemotesByCommit[localOnly], Set(["upstream"]))
        XCTAssertEqual(model.knownRemotesByCommit[originOnly], Set(["origin", "upstream"]))

        _ = git(["remote", "remove", "upstream"])
        model.refresh()
        try await wait {
            model.hasCurrentHistory && model.canUseCurrentReferences
                && !model.remotes.contains("upstream")
        }
        XCTAssertNil(model.knownRemotesByCommit[localOnly])
        XCTAssertEqual(model.knownRemotesByCommit[originOnly], Set(["origin"]))
    }

    func testHostedBranchUsesRealUpstreamAndReversesTrackingAliases() async throws {
        let repo = FileManager.default.temporaryDirectory.appendingPathComponent("Bailey-HostedBranch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: repo.path)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: repo, name: "Bailey Test", email: "bailey@example.invalid")
        _ = git(["commit", "-qm", "pushed tip", "--allow-empty"])
        let pushed = git(["rev-parse", "HEAD"])
        let endpoint = "https://github.com/fork/fixture.git"
        let remoteRef = "refs/heads/topic/fix#12+%"
        _ = git(["remote", "add", "origin", endpoint])
        _ = git(["remote", "add", "upstream", "https://gitlab.com/team/base.git"])
        _ = git(["config", "--replace-all", "remote.origin.fetch", "+\(remoteRef):refs/remotes/origin/alias"])
        _ = git(["update-ref", "refs/remotes/origin/alias", pushed])
        _ = git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/alias"])
        _ = git(["config", "branch.main.remote", "origin"])
        _ = git(["config", "branch.main.merge", remoteRef])
        _ = git(["branch", "local-only"])
        _ = git(["commit", "-qm", "one unpublished change", "--allow-empty"])
        let local = git(["rev-parse", "HEAD"])
        let model = GitStatusModel()
        model.sync(root: repo.path)
        try await wait { model.hasCurrentHistory && model.canUseCurrentReferences }
        let current = GitStatusModel.RecentCommit.Reference(kind: .currentBranch, name: "main")
        let mapped = try XCTUnwrap(model.hostedBranch(current, oid: local))
        XCTAssertEqual(mapped.branch, "topic/fix#12+%")
        XCTAssertEqual(mapped.oid, pushed, "Never send an unpublished local tip to the forge")
        let remote = GitStatusModel.RecentCommit.Reference(kind: .remoteBranch, name: "origin/alias")
        let alias = GitStatusModel.RecentCommit.Reference(kind: .remoteAlias, name: "origin/HEAD")
        for (reference, oid) in [(current, local), (remote, pushed), (alias, pushed)] {
            let target = await model.resolveHostedObject(.branch(reference, oid: oid), on: "origin", expectedURL: endpoint)
            XCTAssertEqual(target?.absoluteString, "https://github.com/fork/fixture/tree/topic/fix%2312%2B%25")
        }
        let commitPage = await model.resolveHostedObject(.commit(pushed), on: "origin", expectedURL: endpoint)
        XCTAssertEqual(commitPage?.absoluteString, "https://github.com/fork/fixture/commit/\(pushed)")
        let wrongRemote = await model.resolveHostedObject(.branch(remote, oid: pushed), on: "upstream",
                                                         expectedURL: "https://gitlab.com/team/base.git")
        XCTAssertNil(wrongRemote)
        let unpushed = GitStatusModel.RecentCommit.Reference(kind: .localBranch, name: "local-only")
        XCTAssertNil(model.hostedBranch(unpushed, oid: pushed))
        _ = git(["remote", "set-url", "origin", "https://github.com/different/fixture.git"])
        let redirected = await model.resolveHostedObject(.branch(remote, oid: pushed), on: "origin", expectedURL: endpoint)
        XCTAssertNil(redirected, "A stale menu never silently opens a newly configured repository")
        XCTAssertEqual(git(["rev-parse", "HEAD"]), local)
    }

    func testHostedRemoteRefspecRejectsAmbiguousAndExcludedTargets() {
        let ref = "refs/remotes/origin/dev/topic"
        let source = "+refs/heads/releases/*:refs/remotes/origin/dev/*"
        XCTAssertEqual(GitStatusModel.originalRemoteBranch(trackingRef: ref, fetchSpecs: source), "releases/topic")
        XCTAssertNil(GitStatusModel.originalRemoteBranch(
            trackingRef: ref, fetchSpecs: source + "\n^refs/heads/releases/topic"))
        XCTAssertNil(GitStatusModel.originalRemoteBranch(
            trackingRef: ref, fetchSpecs: source + "\nrefs/heads/other:refs/remotes/origin/dev/topic"))
    }

    func testGitResourceSelectionPreservesIslandsAndSeparatesIndexSections() {
        let model = GitStatusModel()
        func row(_ path: String, section: String = "unstaged") -> GitStatusModel.ChangeSelection {
            .init(scope: "local", repository: "/fixture", section: section, path: path)
        }
        let visible = ["a", "b", "c", "d", "e"].map { row($0) }
        model.selectChange(visible[0], visible: .init(visible))
        model.selectChange(visible[2], visible: .init(visible), toggling: true)
        XCTAssertEqual(model.selectedChanges, [visible[0], visible[2]])
        model.selectChange(visible[4], visible: .init(visible), extending: true)
        XCTAssertEqual(model.selectedChanges, [visible[0], visible[2], visible[3], visible[4]])
        model.selectChange(visible[3], visible: .init(visible), extending: true)
        XCTAssertEqual(model.selectedChanges, [visible[0], visible[2], visible[3]],
                       "Mouse Shift retracts the anchor's contiguous range but preserves islands")

        model.moveChangeCursor(visible: .init(visible), by: 1, extending: true)
        XCTAssertEqual(model.selectedChanges, [visible[0], visible[2], visible[3], visible[4]])
        model.moveChangeCursor(visible: .init(visible), by: -1, extending: true)
        XCTAssertEqual(model.selectedChanges, [visible[0], visible[2], visible[3]],
                       "Keyboard Shift incrementally retracts without replaying mouse range")

        let staged = row("c", section: "staged")
        model.selectChange(staged, visible: .init(visible + [staged]), toggling: true)
        XCTAssertTrue(model.selectedChanges.contains(staged))
        XCTAssertTrue(model.selectedChanges.contains(visible[2]),
                      "Staged and unstaged paths are different resources")
        model.reconcileChangeSelection(visible: .init([visible[0], visible[1], staged]))
        XCTAssertEqual(model.selectedChanges, [visible[0], staged])
        XCTAssertEqual(model.changeCursor, staged)

        model.selectAllChanges(visible: .init(visible + [staged]))
        XCTAssertEqual(model.selectedChanges.count, visible.count + 1)
        model.clearChangeSelection()
        XCTAssertTrue(model.selectedChanges.isEmpty)
        XCTAssertNil(model.changeAnchor)
        XCTAssertEqual(model.changeCursor, staged,
                       "Escape clears Selection without clearing the keyboard cursor")
    }

    func testStaleGitEntriesCannotStageOrUnstageWrongSectionAfterRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Git-Stale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.path
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: root)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout
        }
        try initializeGitFixture(in: directory, name: "SCM Selection", email: "scm@invalid")
        let file = directory.appendingPathComponent("tracked.txt")
        try Data("before\n".utf8).write(to: file)
        _ = git(["add", "tracked.txt"])
        _ = git(["commit", "-qm", "original"])
        try Data("after\n".utf8).write(to: file)
        let model = GitStatusModel()
        model.sync(root: root)
        try await wait { model.changedEntries.contains(where: { $0.path == "tracked.txt" }) }
        let unstaged = try XCTUnwrap(model.changedEntries.first { $0.path == "tracked.txt" })
        _ = git(["add", "tracked.txt"])
        model.refresh()
        try await wait {
            model.changedEntries.isEmpty
                && model.stagedEntries.contains(where: { $0.path == "tracked.txt" })
        }
        let staged = try XCTUnwrap(model.stagedEntries.first { $0.path == "tracked.txt" })
        model.stageEntries([unstaged])
        XCTAssertFalse(model.isBusy, "Old Changes entry must not mutate the new STAGED Section")
        XCTAssertEqual(git(["show", ":tracked.txt"]), "after\n")
        _ = git(["restore", "--staged", "--", "tracked.txt"])
        model.refresh()
        try await wait {
            model.stagedEntries.isEmpty
                && model.changedEntries.contains(where: { $0.path == "tracked.txt" })
        }
        model.unstageEntries([staged])
        XCTAssertFalse(model.isBusy, "Old STAGED entry must not operate on the changed index")
        XCTAssertEqual(git(["show", ":tracked.txt"]), "before\n")
        XCTAssertEqual(try Data(contentsOf: file), Data("after\n".utf8))
    }

    func testCommitNameStatusParserRejectsIncompleteAndInvalidUTF8() {
        let rename = Data("R100\0from name.txt\0to name.txt\0M\0中文.txt\0".utf8)
        let files = GitStatusModel.parseGitFileChanges(rename)
        XCTAssertEqual(files?.map(\.path), ["to name.txt", "中文.txt"])
        XCTAssertEqual(files?.first?.originalPath, "from name.txt")
        XCTAssertNil(GitStatusModel.parseGitFileChanges(Data("R100\0old\0".utf8)))
        XCTAssertNil(GitStatusModel.parseGitFileChanges(Data([0x4d, 0x00, 0xff, 0x00])))
        XCTAssertEqual(GitStatusModel.parseGitFileChanges(Data()), [])
    }

    func testStageUnstageDiscardCommitAndScopedDrafts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.path
        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: root, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func write(_ text: String) throws {
            try Data(text.utf8).write(to: directory.appendingPathComponent("tracked.txt"))
        }
        try initializeGitFixture(in: directory, name: "Bailey Test", email: "test@invalid", initArguments: [])
        try write("original\n")
        _ = try git(["add", "."])
        _ = try git(["commit", "-m", "initial"])

        let model = GitStatusModel()
        model.sync(root: root)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertFalse(model.canStageAllChanges)
        XCTAssertFalse(model.canCommit)

        let draftChanged = expectation(description: "Commit draft is observed")
        withObservationTracking({ _ = model.commitMessage }) { draftChanged.fulfill() }
        model.commitMessage = "local draft"
        await fulfillment(of: [draftChanged], timeout: 1)

        let collapseChanged = expectation(description: "Scoped Git folder state is observed")
        withObservationTracking({ _ = model.collapsedFolders }) { collapseChanged.fulfill() }
        let folderKey = GitStatusModel.historyFolderPrefix(model.repoRoot) + "head:docs"
        model.toggleCollapsedFolder(folderKey)
        await fulfillment(of: [collapseChanged], timeout: 1)
        XCTAssertTrue(model.collapsedFolders.contains(folderKey))
        model.sync(root: root, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.commitMessage.isEmpty)
        model.commitMessage = "remote draft"
        model.sync(root: root)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertEqual(model.commitMessage, "local draft")

        try write("changed\n")
        let statusChanged = expectation(description: "Git changes list is observed")
        withObservationTracking({ _ = model.changedEntries }) { statusChanged.fulfill() }
        model.refresh()
        try await wait { !model.isRefreshing }
        await fulfillment(of: [statusChanged], timeout: 1)
        let changed = try XCTUnwrap(model.changedEntries.first)
        XCTAssertTrue(model.canStageAllChanges)
        XCTAssertTrue(model.canCommit)
        model.stageEntries([changed])
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(try git(["diff", "--cached", "--name-only"]), "tracked.txt")
        XCTAssertTrue(model.canCommit,
                      "A staged change and valid draft enable the current project's commit")

        let staged = try XCTUnwrap(model.stagedEntries.first)
        model.unstageEntries([staged])
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertTrue(try git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertTrue(model.canCommit)

        let discard = model.prepareLocalDiscard([try XCTUnwrap(model.changedEntries.first)])
        XCTAssertTrue(model.confirmLocalDiscard(discard))
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("tracked.txt"), encoding: .utf8), "original\n")

        try write("committed\n")
        model.refresh()
        try await wait { !model.isRefreshing }
        model.commitMessage = "submitted"
        model.commit(message: model.commitMessage)
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(try git(["log", "-1", "--format=%s"]), "submitted")
        XCTAssertTrue(model.commitMessage.isEmpty)
    }

    func testFileDecorationsMatchFullScanForModifiedRenamedIgnoredAndDuplicatePath() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, "\(args): \(result.stderr)")
        }
        func write(_ path: String, _ content: String) throws {
            let file = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file)
        }
        try initializeGitFixture(in: directory, name: "Decoration Test", email: "decor@invalid")
        try write(".gitignore", "ignored/\nfoo/ignored.log\n")
        for path in ["foo/file.swift", "foobar/file.swift", "tracked/nested/first.swift",
                     "tracked/nested/second.swift", "tracked/dupe.swift", "tracked/delete.swift"] {
            try write(path, "distinct baseline for \(path)\n")
        }
        git(["add", "-A"])
        git(["commit", "-qm", "baseline"])
        try write("foo/file.swift", "modified\n")
        try write("tracked/nested/first.swift", "staged\n")
        git(["add", "tracked/nested/first.swift"])
        try write("tracked/nested/first.swift", "staged\nagain\n")
        git(["mv", "tracked/nested/second.swift", "tracked/nested/renamed.swift"])
        git(["rm", "--cached", "--", "tracked/dupe.swift"])
        git(["rm", "--", "tracked/delete.swift"])
        try write("ignored/deeper/cache", "ignored\n")
        try write("foo/ignored.log", "ignored\n")
        try write("foo/untracked.swift", "new\n")
        try write("foo/added.swift", "added\n")
        git(["add", "foo/added.swift"])
        try write("foo/added.swift", "added\nmodified\n")
        try write("foo/quote' and tab\t.swift", "untracked\n")
        try write("tracked/nested/换行\n名字.swift", "special name\n")
        try write("ignored/emoji-😀.txt", "ignored\n")

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertTrue(model.stagedEntries.contains { $0.path == "tracked/dupe.swift" })
        XCTAssertTrue(model.changedEntries.contains { $0.path == "tracked/dupe.swift" })
        XCTAssertTrue(model.changedEntries.contains { $0.path == "foo/untracked.swift" })
        XCTAssertEqual(model.fileDecorations["foo/added.swift"], .added)
        XCTAssertEqual(model.fileDecorations["tracked/nested/first.swift"], .modified)
        XCTAssertEqual(model.fileDecorations["tracked/nested/renamed.swift"], .renamed)
        XCTAssertEqual(model.fileDecorations["tracked/delete.swift"], .deleted)
        XCTAssertEqual(model.fileDecorations["tracked/dupe.swift"], .deleted)

        // Contract oracle: the original complete scan, independent of the new index.
        func slow(_ relative: String, isDirectory: Bool) -> GitStatusModel.FileDecoration? {
            if let direct = model.fileDecorations[relative] { return direct }
            if model.ignoredPaths.contains(where: { path in
                if path.hasSuffix("/") {
                    let prefix = String(path.dropLast())
                    return relative == prefix || relative.hasPrefix(prefix + "/")
                }
                return relative == path
            }) { return .ignored }
            guard isDirectory, !relative.isEmpty else { return nil }
            let prefix = relative + "/"
            return model.fileDecorations.filter { $0.key.hasPrefix(prefix) }
                .map(\.value).max { $0.directoryPriority < $1.directoryPriority }
        }
        let candidates = ["", "foo", "foo/file.swift", "foo/added.swift", "foo/untracked.swift", "foo/ignored.log",
                          "foo/quote' and tab\t.swift", "tracked/nested/换行\n名字.swift", "ignored/emoji-😀.txt",
                          "foobar", "foobar/file.swift", "foobar-extra", "tracked", "tracked/nested",
                          "tracked/nested/renamed.swift", "tracked/dupe.swift", "tracked/delete.swift",
                          "ignored", "ignored/deeper", "ignored/deeper/cache", "ignored-extra",
                          "other", "tracked-unrelated", "tracked/nested/file.swift"]
        for path in candidates {
            let absolute = (model.repoRoot as NSString).appendingPathComponent(path)
            for isDirectory in [false, true] {
                XCTAssertEqual(model.fileDecoration(for: absolute, isDirectory: isDirectory),
                               slow(path, isDirectory: isDirectory), "path=\(path), directory=\(isDirectory)")
            }
        }
        XCTAssertEqual(model.fileDecoration(for: (model.repoRoot as NSString).appendingPathComponent("ignored/deeper/cache"),
                                            isDirectory: false), .ignored)
        XCTAssertNil(model.fileDecoration(for: "/tmp/outside-bailey-decoration-\(UUID().uuidString)", isDirectory: true))
        XCTAssertNotNil(model.fileDecoration(for: model.repoRoot + "/tracked", isDirectory: true))
        for index in 0..<1_500 {
            let prefix = ["foo", "foobar", "tracked/nested", "ignored/deeper", "tracked-other"][index % 5]
            let path = "\(prefix)/candidate-\(index)/leaf-\(index % 11).swift"
            let absolute = (model.repoRoot as NSString).appendingPathComponent(path)
            XCTAssertEqual(model.fileDecoration(for: absolute, isDirectory: false),
                           slow(path, isDirectory: false), "seeded path \(index)")
            XCTAssertEqual(model.fileDecoration(for: absolute, isDirectory: true),
                           slow(path, isDirectory: true), "seeded directory \(index)")
        }

        try write("foo/file.swift", "updated once more\n")
        model.refresh()
        try await wait { !model.isRefreshing }
        for path in candidates {
            let absolute = (model.repoRoot as NSString).appendingPathComponent(path)
            XCTAssertEqual(model.fileDecoration(for: absolute, isDirectory: true),
                           slow(path, isDirectory: true), "after external update: \(path)")
        }
        model.sync(root: FileManager.default.temporaryDirectory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertNil(model.fileDecoration(for: directory.appendingPathComponent("tracked").path, isDirectory: true))
    }

    func testDirectoryDecorationPreservesConflictPriorityAfterMerge() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String], expected: Int32 = 0) {
            let run = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(run.status, expected, "\(args): \(run.stderr)")
        }
        func write(_ path: String, _ text: String) throws {
            let url = directory.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try initializeGitFixture(in: directory, name: "Conflict Test", email: "conflict@invalid")
        try write("nested/conflicted.txt", "original\n")
        try write("nested/modified.txt", "unchanged\n")
        git(["add", "-A"])
        git(["commit", "-qm", "baseline"])
        git(["switch", "-qc", "other"])
        try write("nested/conflicted.txt", "other\n")
        git(["commit", "-qam", "other change"])
        git(["switch", "main"])
        try write("nested/conflicted.txt", "main\n")
        git(["commit", "-qam", "main change"])
        try write("nested/modified.txt", "new\n")
        git(["merge", "other", "--no-edit"], expected: 1)

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertEqual(model.fileDecorations["nested/conflicted.txt"], .conflict)
        XCTAssertEqual(model.fileDecorations["nested/modified.txt"], .modified)
        XCTAssertEqual(model.fileDecoration(for: directory.appendingPathComponent("nested").path,
                                            isDirectory: true), .conflict)
        XCTAssertNil(model.fileDecoration(for: directory.appendingPathComponent("nested-other").path,
                                          isDirectory: true))
        git(["merge", "--abort"])
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.fileDecoration(for: directory.appendingPathComponent("nested").path,
                                            isDirectory: true), .modified)
    }

    func testIndexedRenameAndCopyDiffPathsPreserveBothCorrectStages() {
        for indexStatus: Character in ["R", "C"] {
            let entry = GitStatusModel.Entry(
                path: "new name.txt", staged: indexStatus, unstaged: "M",
                origPath: "old name.txt"
            )
            XCTAssertEqual(entry.diffOriginalPath(staged: true), "old name.txt")
            XCTAssertNil(entry.diffOriginalPath(staged: false))
        }
        let unstagedRename = GitStatusModel.Entry(
            path: "destination", staged: ".", unstaged: "R", origPath: "original"
        )
        XCTAssertEqual(unstagedRename.diffOriginalPath(staged: false), "original")
        let plain = GitStatusModel.Entry(path: "plain.txt", staged: "M", unstaged: "M")
        XCTAssertNil(plain.diffOriginalPath(staged: true))
        XCTAssertNil(plain.diffOriginalPath(staged: false))
    }
}

@MainActor
final class GitStatusDiscardTests: GitStatusFixture {
    func testDiscardReviewGuardsContentSymlinkAndRepositoryScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: directory, name: "Discard Review Test",
                                 email: "test@invalid", initArguments: [])
        let tracked = directory.appendingPathComponent("tracked.txt")
        try Data("original\n".utf8).write(to: tracked)
        try git(["add", "."])
        try git(["commit", "-qm", "baseline"])

        let untracked = directory.appendingPathComponent("untracked.txt")
        let firstTarget = directory.appendingPathComponent("first.txt")
        let secondTarget = directory.appendingPathComponent("second.txt")
        let link = directory.appendingPathComponent("alias.txt")
        try Data("new".utf8).write(to: untracked)
        try Data("first".utf8).write(to: firstTarget)
        try Data("second".utf8).write(to: secondTarget)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: firstTarget
        )
        try Data("modified\n".utf8).write(to: tracked)

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let trackedEntry = try XCTUnwrap(model.changedEntries.first { $0.path == "tracked.txt" })
        let untrackedEntry = try XCTUnwrap(model.changedEntries.first { $0.path == "untracked.txt" })
        let linkEntry = try XCTUnwrap(model.changedEntries.first { $0.path == "alias.txt" })

        // A new edit or a symlink retargeted while the confirmation is open
        // must not delete anything from the reviewed set.
        let originalReviews = model.prepareLocalDiscard([trackedEntry, untrackedEntry, linkEntry])
        XCTAssertEqual(originalReviews.count, 3)
        try Data("modified again (longer)\n".utf8).write(to: tracked)
        XCTAssertFalse(model.confirmLocalDiscard(originalReviews))
        XCTAssertEqual(try String(contentsOf: tracked, encoding: .utf8), "modified again (longer)\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: untracked.path))

        let linkReview = try XCTUnwrap(model.prepareLocalDiscard([linkEntry]).first)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: secondTarget
        )
        XCTAssertFalse(model.confirmLocalDiscard([linkReview]))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                       secondTarget.path)

        // Dismissing a valid confirmation never invokes a Git or delete action.
        let cancelled = model.prepareLocalDiscard([untrackedEntry])
        XCTAssertEqual(cancelled.count, 1)
        XCTAssertEqual(try String(contentsOf: untracked, encoding: .utf8), "new")

        let oldScope = try XCTUnwrap(model.prepareLocalDiscard([trackedEntry]).first)
        model.sync(root: directory.path, scope: "ssh:unrelated-host")
        XCTAssertFalse(model.confirmLocalDiscard([oldScope]))
        XCTAssertEqual(try String(contentsOf: tracked, encoding: .utf8), "modified again (longer)\n")

        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let current = try XCTUnwrap(model.changedEntries.first { $0.path == "tracked.txt" })
        let reviewed = model.prepareLocalDiscard([current])
        XCTAssertTrue(model.confirmLocalDiscard(reviewed))
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(try String(contentsOf: tracked, encoding: .utf8), "original\n")
        XCTAssertEqual(try String(contentsOf: untracked, encoding: .utf8), "new")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                       secondTarget.path)

        XCTAssertFalse(model.canOpen(untrackedEntry, isRemote: false),
                       "An old file row cannot be reused after switching repository scope")
        let currentUntracked = try XCTUnwrap(model.changedEntries.first {
            $0.path == "untracked.txt"
        })
        XCTAssertTrue(model.canOpen(currentUntracked, isRemote: false))
        try FileManager.default.removeItem(at: untracked)
        XCTAssertFalse(model.canOpen(currentUntracked, isRemote: false))
        XCTAssertTrue(model.canOpen(currentUntracked, isRemote: true))
    }

    func testReviewedNewFilesRecheckIndexAndIgnoreRulesWithoutTouchingOtherChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: root.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout
        }
        func write(_ text: String, _ path: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(path))
        }
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }

        git(["init", "-q", "-b", "main"])
        git(["config", "user.name", "Discard Test"])
        git(["config", "user.email", "test@example.invalid"])
        try write("before", "tracked.txt")
        git(["add", "--", "tracked.txt"])
        git(["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "base"])
        try write("after", "tracked.txt")
        try write("staged outside Bailey", "external.txt")
        try write("was not ignored", "ignore-later.txt")
        try write("intent", "intent.txt")
        git(["add", "-N", "--", "intent.txt"])
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:discard-fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }

        func entry(_ path: String) throws -> GitStatusModel.Entry {
            try XCTUnwrap(model.changedEntries.first { $0.path == path })
        }
        let externalReview = try await model.prepareRemoteDiscard([entry("external.txt")])
        git(["add", "--", "external.txt"])
        var outcome: Bool?
        _ = await model.confirmRemoteDiscard(externalReview, completion: { outcome = $0 })
        try await wait { outcome != nil && !model.isRefreshing }
        XCTAssertEqual(outcome, false)
        let afterExternalStage = await backend.deleteAttempts
        XCTAssertEqual(afterExternalStage, 0)
        XCTAssertEqual(git(["show", ":external.txt"]), "staged outside Bailey")
        XCTAssertEqual(try read("external.txt"), "staged outside Bailey")

        let ignoredReview = try await model.prepareRemoteDiscard([entry("tracked.txt"), entry("ignore-later.txt")])
        try write("ignore-later.txt\n", ".gitignore")
        outcome = nil
        _ = await model.confirmRemoteDiscard(ignoredReview, completion: { outcome = $0 })
        try await wait { outcome != nil && !model.isRefreshing }
        XCTAssertEqual(outcome, false)
        XCTAssertEqual(try read("tracked.txt"), "after")
        XCTAssertEqual(try read("ignore-later.txt"), "was not ignored")
        let afterIgnore = await backend.deleteAttempts
        XCTAssertEqual(afterIgnore, 0)

        let intentReview = try await model.prepareRemoteDiscard([entry("intent.txt")])
        git(["add", "--", "intent.txt"])
        outcome = nil
        _ = await model.confirmRemoteDiscard(intentReview, completion: { outcome = $0 })
        try await wait { outcome != nil && !model.isRefreshing }
        XCTAssertEqual(outcome, false)
        XCTAssertEqual(git(["show", ":intent.txt"]), "intent")
        XCTAssertEqual(try read("intent.txt"), "intent")
        let afterIntentStage = await backend.deleteAttempts
        XCTAssertEqual(afterIntentStage, 0)
    }

    func testExplicitDiscardRestoresStagedAdditionAndRemovesOnlyReviewedNewFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Bailey-Discard-" + UUID().uuidString)
        let files = root.appendingPathComponent("group")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: root.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout
        }
        func write(_ text: String, _ path: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(path))
        }
        func read(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }

        git(["init", "-q", "-b", "main"])
        try write("*.ignored\n", ".gitignore")
        git(["add", "--", ".gitignore"])
        git(["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
             "-c", "core.hooksPath=/dev/null", "commit", "-qm", "base"])
        let staged = "group/staged.txt"
        let intent = "group/intent-" + UUID().uuidString + ".txt"
        let candidate = "group/:(glob)literal-" + UUID().uuidString + ".txt"
        try write("index version", staged)
        let stagedOnly = "group/staged-only.txt"
        try write("staged without edits", stagedOnly)
        git(["add", "--", staged, stagedOnly])
        try write("later edits", staged)
        try write("intent-to-add", intent)
        git(["add", "-N", "--", intent])
        try write("only this exact file", candidate)
        try write("not selected", "group/neighbor.txt")
        try write("ignored", "group/keep.ignored")
        git(["init", "-q", "embedded"])
        try write("embedded checkout contents", "embedded/README.md")

        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        func entry(_ path: String) throws -> GitStatusModel.Entry {
            try XCTUnwrap(model.changedEntries.first { $0.path == path })
        }
        let stagedEntry = try XCTUnwrap(model.stagedEntries.first { $0.path == stagedOnly })
        XCTAssertTrue(model.prepareLocalDiscard([stagedEntry]).isEmpty, "The index-side row is not discardable")
        XCTAssertTrue(model.prepareLocalDiscard([try entry("embedded/"), try entry(candidate)]).isEmpty,
                      "A mixed target must not drop an embedded checkout or discard only part of the selection")

        let review = model.prepareLocalDiscard([try entry(staged), try entry(candidate), try entry(intent)])
        XCTAssertEqual(review.count, 3)
        var result: Bool?
        XCTAssertTrue(model.confirmLocalDiscard(review, completion: { result = $0 }))
        try await wait { result != nil && !model.isRefreshing }
        XCTAssertEqual(result, true, model.lastError ?? "")
        XCTAssertEqual(try read(staged), "index version")
        XCTAssertEqual(git(["show", ":\(staged)"]), "index version")
        XCTAssertEqual(git(["show", ":\(stagedOnly)"]), "staged without edits")
        XCTAssertEqual(try read(stagedOnly), "staged without edits")
        XCTAssertTrue(git(["diff", "--name-only"]).isEmpty)
        XCTAssertEqual(git(["ls-files", "--", intent]), "")
        for path in [intent, candidate] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path))
        }
        XCTAssertEqual(try read("group/neighbor.txt"), "not selected")
        XCTAssertEqual(try read("group/keep.ignored"), "ignored")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("embedded/.git").path))

        let original = "copy-source.txt"
        let copy = "group/git-copy.txt"
        let source = String(repeating: "file being copied\n", count: 32)
        try write(source, original)
        git(["add", "--", original])
        git(["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
             "-c", "core.hooksPath=/dev/null", "commit", "-qm", "add copy source", "--", original])
        git(["config", "status.renames", "copies"])
        git(["config", "diff.renames", "copies"])
        try write(source + "later edit", original)
        try write(source, copy)
        git(["add", "-N", "--", copy])
        model.refresh()
        try await wait { !model.isRefreshing }
        let copyEntry = try entry(copy)
        XCTAssertTrue(copyEntry.isWorktreeCopy)
        XCTAssertTrue(model.prepareLocalDiscard([copyEntry]).isEmpty)
        XCTAssertEqual(try read(copy), source)
    }

    func testRemoteDiscardStopsWhenALaterSelectedFileBecomesStaged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let initResult = GitCommandExecution.run(["init", "-q"], in: root.path, timeout: 10)
        XCTAssertEqual(initResult.status, 0, initResult.stderr)
        let names = ["first.txt", "second.txt", "third.txt"]
        let urls = names.map { root.appendingPathComponent($0) }
        for file in urls { try Data(file.lastPathComponent.utf8).write(to: file) }
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let entries = try names.map { name in try XCTUnwrap(model.changedEntries.first { $0.path == name }) }
        let review = try await model.prepareRemoteDiscard(entries)
        let liveRoot = URL(fileURLWithPath: model.repoRoot, isDirectory: true)
        await backend.stageDuringDiscard(directory: liveRoot,
                                         allowed: Set(names.map { liveRoot.appendingPathComponent($0).path }), name: names[1])
        var completed: Bool?
        let accepted = await model.confirmRemoteDiscard(review, completion: { completed = $0 })
        XCTAssertTrue(accepted)
        try await wait { completed != nil && !model.isRefreshing }
        XCTAssertEqual(completed, false)
        XCTAssertFalse(fm.fileExists(atPath: urls[0].path))
        for file in urls.dropFirst() { XCTAssertEqual(try Data(contentsOf: file), Data(file.lastPathComponent.utf8)) }
        let staged = GitCommandExecution.run(["ls-files", "--", names[1]], in: root.path, timeout: 10)
        XCTAssertEqual(staged.stdout.trimmingCharacters(in: .newlines), names[1])
        let attempts = await backend.deleteAttempts
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(model.operation?.output.contains(names[0]) == true)
    }

    func testRemoteDiscardDoesNotDeleteAReplacementPublishedAfterStatus() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initResult = GitCommandExecution.run(["init", "-q"], in: root.path, timeout: 10)
        XCTAssertEqual(initResult.status, 0, initResult.stderr)
        let file = root.appendingPathComponent("reviewed.txt")
        let old = Data("reviewed".utf8)
        let replacement = Data("new file".utf8)
        try old.write(to: file)
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let entry = try XCTUnwrap(model.changedEntries.first { $0.path == "reviewed.txt" })
        let review = try await model.prepareRemoteDiscard([entry])
        await backend.replaceBeforeDiscardDelete(file, with: replacement)
        var completed: Bool?
        let accepted = await model.confirmRemoteDiscard(review, completion: { completed = $0 })
        XCTAssertTrue(accepted)
        try await wait { completed != nil && !model.isRefreshing }
        XCTAssertEqual(completed, false)
        let attempts = await backend.deleteAttempts
        XCTAssertEqual(attempts, 0, "Never call permanent deletion by name for a replacement inode")
        XCTAssertEqual(try Data(contentsOf: file), replacement)
    }

    func testRemoteDiscardReviewRejectsDisconnectionAndInFlightScopeChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: directory, name: "Remote Review Test",
                                 email: "test@invalid", initArguments: [])
        let tracked = directory.appendingPathComponent("tracked.txt")
        try Data("baseline".utf8).write(to: tracked)
        try git(["add", "."])
        try git(["commit", "-qm", "baseline"])
        let candidate = directory.appendingPathComponent("remote-only.txt")
        try Data("preserved remote fixture".utf8).write(to: candidate)

        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo, model.statusError ?? "Remote fixture must resolve Git")
        let entry = try XCTUnwrap(model.changedEntries.first { $0.path == "remote-only.txt" })

        let reviewed = try await model.prepareRemoteDiscard([entry])
        XCTAssertEqual(reviewed.count, 1)
        let rejectedByEditor = await model.confirmRemoteDiscard(
            reviewed, isCurrentTarget: { false }
        )
        XCTAssertFalse(rejectedByEditor,
                       "An editor changed after confirmation must veto remote permanent deletion")
        let deletedBeforeConfirmation = await backend.deleteAttempts
        XCTAssertEqual(deletedBeforeConfirmation, 0)
        XCTAssertEqual(try String(contentsOf: candidate, encoding: .utf8),
                       "preserved remote fixture")

        await backend.setOnline(false)
        let disconnected = await model.confirmRemoteDiscard(reviewed)
        XCTAssertFalse(disconnected)
        XCTAssertEqual(try String(contentsOf: candidate, encoding: .utf8),
                       "preserved remote fixture")
        let attemptsAfterDisconnect = await backend.deleteAttempts
        XCTAssertEqual(attemptsAfterDisconnect, 0)

        await backend.setOnline(true)
        let oldReview = try await model.prepareRemoteDiscard([entry])
        try Data("changed after review".utf8).write(to: candidate)
        let contentChanged = await model.confirmRemoteDiscard(oldReview)
        XCTAssertFalse(contentChanged)
        XCTAssertEqual(try String(contentsOf: candidate, encoding: .utf8),
                       "changed after review")
        let attemptsAfterChange = await backend.deleteAttempts
        XCTAssertEqual(attemptsAfterChange, 0)

        await backend.setPauseMetadata(true)
        let previousReads = await backend.metadataReads
        let reviewing = Task {
            try await model.prepareRemoteDiscard([entry])
        }
        let deadline = Date().addingTimeInterval(5)
        while await backend.metadataReads == previousReads, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let readsAfterStart = await backend.metadataReads
        XCTAssertGreaterThan(readsAfterStart, previousReads)
        model.sync(root: directory.path, backend: backend, scope: "ssh:another-host")
        do {
            _ = try await reviewing.value
            XCTFail("Metadata gathered in the old SSH context must be rejected")
        } catch GitStatusModel.DiscardReviewError.stale {
            // Expected: context changed before async preflight completed.
        }
        XCTAssertEqual(try String(contentsOf: candidate, encoding: .utf8),
                       "changed after review")
        let attemptsAfterSwitch = await backend.deleteAttempts
        XCTAssertEqual(attemptsAfterSwitch, 0)
    }
}

@MainActor
final class GitHistoryPagingTests: GitStatusFixture {
    func testIndexMutationAndPaginationAvoidUnrelatedGitQueries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Refresh Test"],
                     ["config", "user.email", "refresh@invalid"], ["config", "commit.gpgsign", "false"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try importGitFixtureHistory(in: directory, commits: (0..<34).map {
            GitFixtureCommit(message: "change \($0)")
        })
        try Data("one\ntwo\n".utf8).write(to: directory.appendingPathComponent("fresh.txt"))
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:scoped-refresh")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertEqual(model.recentCommits.count, 30)
        XCTAssertTrue(model.hasMoreRecentCommits)
        let initialHead = model.headOID
        let initialHistory = model.recentCommits

        let beforeStage = await backend.commands.count
        model.stageAll()
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(model.headOID, initialHead)
        XCTAssertEqual(model.recentCommits, initialHistory)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertEqual(model.stagedEntries.map(\.path), ["fresh.txt"])
        XCTAssertEqual(GitCommandExecution.run(["diff", "--cached", "--name-only"], in: directory.path).stdout,
            "fresh.txt\n")
        let stagedCommands = Array((await backend.commands).dropFirst(beforeStage)).joined(separator: "\n")
        XCTAssertFalse(stagedCommands.contains("git 'log' "), stagedCommands)
        XCTAssertFalse(stagedCommands.contains("git 'for-each-ref' "), stagedCommands)
        XCTAssertFalse(stagedCommands.contains("git 'stash' 'list' "), stagedCommands)

        try Data("three\n".utf8).write(to: directory.appendingPathComponent("untracked.txt"))
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.changedEntries.map(\.path), ["untracked.txt"])

        let beforePage = await backend.commands.count
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isLoadingMoreCommits && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.count, 34)
        XCTAssertFalse(model.hasMoreRecentCommits)
        let pageCommands = Array((await backend.commands).dropFirst(beforePage)).joined(separator: "\n")
        XCTAssertTrue(pageCommands.contains("git 'log' "), pageCommands)
        XCTAssertTrue(pageCommands.contains("'--no-patch'"), pageCommands)
        XCTAssertFalse(pageCommands.contains("'--name-status'"), pageCommands)
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
        XCTAssertFalse(pageCommands.contains("git 'diff' '--numstat' "), pageCommands)
        XCTAssertFalse(pageCommands.contains("count_bytes()"), pageCommands)
        XCTAssertFalse(pageCommands.contains("git 'stash' 'list' "), pageCommands)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertEqual(model.changedEntries.map(\.path), ["untracked.txt"])

        XCTAssertEqual(GitCommandExecution.run(["tag", "outside"], in: directory.path).status, 0)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNotNil(model.refsByName["refs/tags/outside"])
    }

    func testHistoryPagesLoadHeadersAndReleaseExpandedDetails() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("source")
        let shallow = base.appendingPathComponent("shallow")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        func git(_ args: [String], in directory: URL) throws -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 30)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout
        }
        _ = try git(["init", "-q", "-b", "main"], in: root)
        // Each real commit modifies an existing file and introduces a new path.
        // fast-import keeps creation time independent of process startup latency.
        var script = ""
        for index in 0..<96 {
            let message = "revision \(index)"
            let content = "real source \(index)\n"
            script += "commit refs/heads/main\ncommitter Bailey Test <test@invalid> \(1_700_000_000 + index) +0000\n"
            script += "data \(message.utf8.count)\n" + message + "\n"
            for path in ["shared.swift", "Sources/file-\(index).swift"] {
                script += "M 100644 inline \(path)\ndata \(content.utf8.count)\n" + content + "\n"
            }
            script += "\n"
        }
        let imported = GitCommandExecution.runData(["fast-import", "--quiet"], in: root.path,
            timeout: 30, stdin: Data(script.utf8))
        XCTAssertEqual(imported.status, 0, imported.stderr)
        _ = try git(["reset", "--hard", "main"], in: root)
        func fullHistory(_ model: GitStatusModel, at directory: URL) throws -> [GitStatusModel.RecentCommit] {
            let output = try git(["log", "--branches", "--remotes", "--tags",
                "--date-order", "--diff-merges=first-parent", "--decorate=full",
                "--pretty=format:%x1e%H%x1f%h%x1f%s%x1f%an%x1f%ct%x1f%P%x1f%(decorate:prefix=,suffix=,separator=%x1d)",
                "--no-patch", "-z"], in: directory)
            return GitStatusModel.parseRecentCommits(output, refsByName: model.refsByName)
        }
        for remote in [false, true] {
            let model = GitStatusModel()
            model.setLocalFileEventsForeground(false)
            let backend: any WorkspaceBackend = remote
                ? DiscardRemoteWorkspaceFixture() : LocalWorkspaceBackend.shared
            model.sync(root: root.path, backend: backend, scope: remote ? "ssh:incremental" : "local")
            try await wait { model.hasCurrentHistory && !model.isRefreshing }
            let expected = try fullHistory(model, at: root)
            XCTAssertEqual(expected.count, 96)
            for limit in [30, 60, 90, 96] {
                XCTAssertTrue(model.historicalFilesByOID.isEmpty)
                XCTAssertEqual(model.recentCommits, Array(expected.prefix(limit)))
                XCTAssertEqual(model.hasMoreRecentCommits, limit < expected.count)
                let graph = CommitGraphLayout(commits: model.recentCommits)
                XCTAssertEqual(graph.rows.last?.bottomRails.count, limit < expected.count ? 1 : 0,
                               "Real Git parent edges continue to the page boundary, not a fabricated parent row")
                if limit < expected.count {
                    XCTAssertTrue(model.loadMoreCommits())
                    try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
                }
            }
            for commit in [expected[0], expected[48], expected[95]] {
                let raw = GitCommandExecution.runData(["show", "--format=", "--name-status", "-z",
                    "--diff-merges=first-parent", commit.hash, "--"], in: root.path)
                XCTAssertEqual(raw.status, 0, raw.stderr)
                let changes = try XCTUnwrap(GitStatusModel.parseGitFileChanges(raw.stdout))
                for _ in 0..<2 {
                    model.expandedCommitIDs.insert(commit.id)
                    try await wait { model.historicalFiles(for: commit) != nil }
                    XCTAssertEqual(model.historicalFiles(for: commit), changes)
                    XCTAssertEqual(model.historicalFilesByOID.count, 1)
                    model.expandedCommitIDs.remove(commit.id)
                    XCTAssertTrue(model.historicalFilesByOID.isEmpty)
                }
            }
        }
        _ = try git(["clone", "--quiet", "--depth=45", "--no-local", root.path, shallow.path], in: base)
        let model = GitStatusModel()
        model.setLocalFileEventsForeground(false)
        model.sync(root: shallow.path)
        try await wait { model.hasCurrentHistory && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.count, 30)
        XCTAssertTrue(model.hasMoreRecentCommits)
        // The branch tips remain identical, but a new shallow boundary changes
        // a parent inside the already-loaded prefix. Never append stale rows.
        let oldRefs = model.refsByName
        let boundary = model.recentCommits[14]
        model.expandedCommitIDs.insert(boundary.id)
        try await wait { model.historicalFiles(for: boundary) != nil }
        XCTAssertFalse(boundary.parentHashes.isEmpty)
        _ = try git(["fetch", "--quiet", "--depth=15", "origin", "main"], in: shallow)
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertEqual(model.refsByName, oldRefs)
        let expected = try fullHistory(model, at: shallow)
        XCTAssertEqual(expected.count, 15)
        XCTAssertEqual(model.recentCommits, expected)
        XCTAssertFalse(model.hasMoreRecentCommits)
        let newBoundary = try XCTUnwrap(expected.last)
        XCTAssertEqual(newBoundary.hash, boundary.hash)
        XCTAssertTrue(newBoundary.parentHashes.isEmpty)
        XCTAssertTrue(CommitGraphLayout(commits: model.recentCommits).rows.last?.bottomRails.isEmpty == true,
                      "A true shallow boundary has no known outgoing parent edge")
        try await wait { model.historicalFiles(for: newBoundary) != nil }
        let raw = GitCommandExecution.runData(["show", "--format=", "--name-status", "-z",
            "--diff-merges=first-parent", newBoundary.hash, "--"], in: shallow.path)
        XCTAssertEqual(raw.status, 0, raw.stderr)
        XCTAssertEqual(model.historicalFiles(for: newBoundary), GitStatusModel.parseGitFileChanges(raw.stdout))
        model.releaseHistoryDetails()
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
        XCTAssertTrue(model.expandedCommitIDs.contains(newBoundary.id))
        model.loadExpandedHistoryFiles()
        try await wait { model.historicalFiles(for: newBoundary) != nil }
        model.expandedCommitIDs.remove(newBoundary.id)
        XCTAssertTrue(model.historicalFilesByOID.isEmpty)
    }

    func testIndexMutationDoesNotDowngradeQueuedFullRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Pending Test"],
                     ["config", "user.email", "pending@invalid"], ["config", "commit.gpgsign", "false"],
                     ["commit", "--allow-empty", "-qm", "initial"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:pending")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertNil(model.refsByName["refs/tags/new-external"])
        XCTAssertEqual(GitCommandExecution.run(["tag", "new-external"], in: directory.path).status, 0)
        try Data("new\n".utf8).write(to: directory.appendingPathComponent("new.txt"))
        model.stageAll()
        model.refresh()
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNotNil(model.refsByName["refs/tags/new-external"])
        XCTAssertEqual(model.stagedEntries.map(\.path), ["new.txt"])
    }

    func testHistoryPageEscalatesWhenExternalReferenceChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Page Test"],
                     ["config", "user.email", "page@invalid"], ["config", "commit.gpgsign", "false"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try importGitFixtureHistory(in: directory, commits: (0..<35).map {
            GitFixtureCommit(message: "page \($0)")
        })
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:page")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        await backend.suspendHistoryRequest()
        XCTAssertTrue(model.loadMoreCommits())
        let deadline = Date().addingTimeInterval(10)
        while !(await backend.awaitingGit), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let suspended = await backend.awaitingGit
        XCTAssertTrue(suspended)
        XCTAssertEqual(GitCommandExecution.run(["tag", "external-in-flight"], in: directory.path).status, 0)
        await backend.releaseGitRequest()
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertEqual(model.recentCommits.count, 35)
        XCTAssertNotNil(model.refsByName["refs/tags/external-in-flight"])
        XCTAssertTrue(model.canUseCurrentHistory)
    }

    func testFailedHistoryPageRetainsLastPageWithoutRequeryingStashOrNumstat() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Page Failure Test"],
                     ["config", "user.email", "page-failure@invalid"],
                     ["config", "commit.gpgsign", "false"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try importGitFixtureHistory(in: directory, commits: (0..<32).map {
            GitFixtureCommit(message: "page \($0)")
        })
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:page-error")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.count, 30)
        await backend.setHistoryLogUnavailable(true)
        let before = await backend.commands.count
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertNotNil(model.detailError)
        XCTAssertEqual(model.recentCommits.count, 30)
        XCTAssertTrue(model.canUseCurrentHistory, "The previously loaded page remains verified")
        let commands = Array((await backend.commands).dropFirst(before)).joined(separator: "\n")
        XCTAssertFalse(commands.contains("git 'stash' 'list' "), commands)
        XCTAssertFalse(commands.contains("git 'diff' '--numstat' "), commands)
        await backend.setHistoryLogUnavailable(false)
        model.refresh(kind: .historyOnly)
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.detailError)
        XCTAssertEqual(model.recentCommits.count, 32)
    }

    func testHistoryPageDoesNotLoseFullRefreshForConcurrentFileChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Page Change Test"],
                     ["config", "user.email", "page-change@invalid"], ["config", "commit.gpgsign", "false"]] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        try importGitFixtureHistory(in: directory, commits: (0..<32).map {
            GitFixtureCommit(message: "page \($0)")
        })
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:page-files")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.changedEntries.isEmpty)
        await backend.suspendHistoryRequest()
        XCTAssertTrue(model.loadMoreCommits())
        let deadline = Date().addingTimeInterval(10)
        while !(await backend.awaitingGit), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let suspended = await backend.awaitingGit
        XCTAssertTrue(suspended)
        try Data("fresh\n".utf8).write(to: directory.appendingPathComponent("new.txt"))
        // A change occurring after the page's core scan requires the normal
        // full-refresh event; the history query cannot infer an unseen write.
        model.refresh()
        await backend.releaseGitRequest()
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertEqual(model.recentCommits.count, 32)
        XCTAssertEqual(model.changedEntries.map(\.path), ["new.txt"])
    }

    func testCommitNavigationUsesRealParentsAndChildrenForMergeBranches() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Graph-Navigation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 20)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: directory, name: "Navigation", email: "graph@invalid")
        try Data("base".utf8).write(to: directory.appendingPathComponent("base.txt"))
        _ = git(["add", "."])
        _ = git(["commit", "-qm", "base"])
        let base = git(["rev-parse", "HEAD"])
        _ = git(["switch", "-qc", "feature"])
        try Data("feature".utf8).write(to: directory.appendingPathComponent("feature.txt"))
        _ = git(["add", "."])
        _ = git(["commit", "-qm", "feature"])
        let feature = git(["rev-parse", "HEAD"])
        _ = git(["switch", "-q", "main"])
        try Data("main".utf8).write(to: directory.appendingPathComponent("main.txt"))
        _ = git(["add", "."])
        _ = git(["commit", "-qm", "main"])
        let main = git(["rev-parse", "HEAD"])
        _ = git(["merge", "--no-ff", "-qm", "merge", "feature"])
        let merge = git(["rev-parse", "HEAD"])
        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.canUseCurrentHistory
            && model.recentCommits.contains(where: { $0.hash == base }) }
        let graph = model.graphCommits
        let layout = CommitGraphLayout(commits: graph)
        let mergeCommit = try XCTUnwrap(graph.first { $0.hash == merge && $0.stash == nil })
        let baseCommit = try XCTUnwrap(graph.first { $0.hash == base && $0.stash == nil })
        XCTAssertEqual(mergeCommit.parentHashes, [main, feature])
        XCTAssertEqual(RecentCommitsView.navigationTarget(
            commits: graph, current: mergeCommit, parent: true, alternate: false, layout: layout
        )?.hash, main)
        XCTAssertEqual(RecentCommitsView.navigationTarget(
            commits: graph, current: mergeCommit, parent: true, alternate: true, layout: layout
        )?.hash, feature)
        let missingFirstParent = graph.filter { $0.hash != main }
        let missingLayout = CommitGraphLayout(commits: missingFirstParent)
        XCTAssertNil(RecentCommitsView.navigationTarget(
            commits: missingFirstParent, current: mergeCommit, parent: true, alternate: false, layout: missingLayout
        ), "Missing first parent must not silently navigate to the second parent")
        XCTAssertEqual(RecentCommitsView.navigationTarget(
            commits: missingFirstParent, current: mergeCommit, parent: true, alternate: true, layout: missingLayout
        )?.hash, feature)
        XCTAssertNil(RecentCommitsView.navigationTarget(
            commits: graph, current: baseCommit, parent: true, alternate: false, layout: layout
        ))
        let child = RecentCommitsView.navigationTarget(
            commits: graph, current: baseCommit, parent: false, alternate: false, layout: layout
        )
        let alternative = RecentCommitsView.navigationTarget(
            commits: graph, current: baseCommit, parent: false, alternate: true, layout: layout
        )
        let baseLane = layout.rows[try XCTUnwrap(graph.firstIndex { $0.hash == base })].node.lane
        let childrenInOrder = zip(graph, layout.rows).filter {
            $0.0.parentHashes.contains(base) && $0.0.stash == nil && $0.0.worktree == nil
        }
        let preferred = childrenInOrder.first { $0.1.node.lane == baseLane } ?? childrenInOrder.first
        XCTAssertEqual(child?.hash, preferred?.0.hash)
        XCTAssertEqual(Set([child?.hash, alternative?.hash].compactMap { $0 }), [main, feature],
                       "Normal and alternative child navigation must reach both real branches")
        XCTAssertEqual(git(["rev-parse", "HEAD"]), merge)
        XCTAssertTrue(git(["status", "--porcelain=v1"]).isEmpty)
    }

    func testRealHistoryRetainsBothKindsOfNodesWhenPathsAreReused() async throws {
        for format in ["sha1", "sha256"] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("Bailey-History-Paths-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            func git(_ args: [String]) -> String {
                let result = GitCommandExecution.run(args, in: root.path, timeout: 20)
                XCTAssertEqual(result.status, 0, result.stderr)
                return result.stdout.trimmingCharacters(in: .newlines)
            }
            func write(_ path: String, _ text: String) throws {
                let url = root.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url)
            }
            _ = git(["init", "-q", "-b", "main", "--object-format=\(format)"])
            for args in [
                ["config", "user.name", "History"],
                ["config", "user.email", "history@invalid"],
                ["config", "commit.gpgsign", "false"],
                ["config", "diff.renames", "false"],
            ] { _ = git(args) }
            try write("pkg/tool", "an old plain file\n")
            try write("pkg/dirToFile/inside.txt", "an old nested file\n")
            _ = git(["add", "-A"])
            _ = git(["commit", "-qm", "base"])
            let base = git(["rev-parse", "HEAD"])
            _ = git(["update-index", "--add", "--cacheinfo", "160000,\(base),pkg/link"])
            _ = git(["commit", "-qm", "gitlink"])

            try FileManager.default.removeItem(at: root.appendingPathComponent("pkg/tool"))
            try FileManager.default.removeItem(at: root.appendingPathComponent("pkg/dirToFile"))
            _ = git(["rm", "--cached", "--", "pkg/link"])
            try write("pkg/tool/a.swift", "new nested Swift content\n")
            try write("pkg/tool/中 文.txt", "Chinese filename\n")
            try write("pkg/tool/n\nline.txt", "a path with a newline\n")
            try write("pkg/dirToFile", "new leaf replacement\n")
            try write("pkg/link/from-gitlink.txt", "new gitlink descendant\n")
            _ = git(["add", "-A"])
            _ = git(["commit", "-qm", "replace paths"])
            let head = git(["rev-parse", "HEAD"])
            let expected = Set([
                "D|pkg/tool", "A|pkg/tool/a.swift", "A|pkg/tool/中 文.txt",
                "A|pkg/tool/n\nline.txt", "D|pkg/dirToFile/inside.txt",
                "A|pkg/dirToFile", "D|pkg/link", "A|pkg/link/from-gitlink.txt",
            ])
            let raw = git(["diff", "--name-status", "-z", "--no-renames", "HEAD^", "HEAD"])
            let parsed = try XCTUnwrap(GitStatusModel.parseGitFileChanges(Data(raw.utf8)))
            XCTAssertEqual(Set(parsed.map { "\($0.status)|\($0.path)" }), expected)
            XCTAssertEqual(parsed.count, expected.count)

            let model = GitStatusModel()
            model.sync(root: root.path)
            try await wait { model.canUseCurrentHistory
                && model.recentCommits.contains(where: { $0.hash == head }) }
            let commit = try XCTUnwrap(model.recentCommits.first { $0.hash == head })
            XCTAssertTrue(model.historicalFilesByOID.isEmpty)
            let files = try await requireHistoricalFiles(commit, in: model)
            XCTAssertEqual(Set(files.map { "\($0.status)|\($0.path)" }), expected)
            XCTAssertEqual(files.count, parsed.count)
            let rows = files.map {
                TreeDisplayModel.Row(name: $0.fileName, path: $0.path,
                                     isDirectory: false, status: .init($0.status))
            }
            let tree = TreeDisplayModel.PathTree(rows, section: "commit").rows(collapsed: [])
            let leaves = tree.filter { !$0.isDirectory }
            XCTAssertEqual(Set(leaves.map(\.id)).count, expected.count)
            XCTAssertEqual(Set(leaves.map(\.path)), Set(files.map(\.path)))
            for change in files {
                XCTAssertEqual(leaves.first(where: { $0.path == change.path })?.status,
                               TreeDisplayModel.Status(change.status))
            }
            XCTAssertEqual(leaves.count, files.count)
            for path in ["pkg/tool", "pkg/dirToFile", "pkg/link"] {
                XCTAssertTrue(tree.contains { $0.path == path && $0.isDirectory })
                XCTAssertTrue(tree.contains { $0.path == path && !$0.isDirectory })
            }
            let folded = TreeDisplayModel.PathTree(rows, section: "commit").rows(collapsed: ["commit:pkg/tool"])
            XCTAssertTrue(folded.contains { $0.path == "pkg/tool" && !$0.isDirectory })
            XCTAssertFalse(folded.contains { $0.path == "pkg/tool/a.swift" })
            XCTAssertEqual(git(["rev-parse", "HEAD"]), head)
            XCTAssertTrue(git(["status", "--porcelain=v1"]).isEmpty)
        }
    }

    func testRecentCommitsKeepMergeParentsAndTypedReferences() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func git(_ arguments: [String]) throws -> String {
            let result = GitCommandExecution.run(arguments, in: directory.path, timeout: 15)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: directory, name: "Graph Test", email: "graph@invalid")
        try "root".write(to: directory.appendingPathComponent("root.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "root"])
        let root = try git(["rev-parse", "HEAD"])
        _ = try git(["switch", "-qc", "feature/nested"])
        try "side".write(to: directory.appendingPathComponent("side.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "side"])
        let side = try git(["rev-parse", "HEAD"])
        _ = try git(["switch", "-q", "main"])
        try "main".write(to: directory.appendingPathComponent("main.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "main"])
        let firstParent = try git(["rev-parse", "HEAD"])
        _ = try git(["merge", "-q", "--no-ff", "-m", "merge", "feature/nested"])
        let merge = try git(["rev-parse", "HEAD"])
        _ = try git(["branch", "release/stable", merge])
        _ = try git(["branch", "feature,hotfix", merge])
        _ = try git(["tag", "v1.0", merge])
        _ = try git(["tag", "v1,hotfix", merge])
        _ = try git(["update-ref", "refs/remotes/origin/main", merge])
        _ = try git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        // A second tip that HEAD cannot reach must still appear in the graph.
        _ = try git(["switch", "-qc", "experiment/other", root])
        _ = try git(["commit", "--allow-empty", "-qm", "independent tip"])
        let extra = try git(["rev-parse", "HEAD"])
        _ = try git(["switch", "-q", "main"])

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let rows = model.recentCommits
        let top = try XCTUnwrap(rows.first { $0.hash == merge })
        XCTAssertEqual(top.parentHashes, [firstParent, side])
        let mergeFiles = try await requireHistoricalFiles(top, in: model)
        XCTAssertEqual(mergeFiles.map(\.path), ["side.txt"], "Merge files must compare with the first parent")
        XCTAssertEqual(rows.first { $0.hash == root }?.parentHashes, [])
        XCTAssertNotNil(rows.first { $0.hash == extra })
        XCTAssertEqual(
            Set(top.references),
            Set([
                .init(kind: .currentBranch, name: "main"),
                .init(kind: .localBranch, name: "release/stable"),
                .init(kind: .localBranch, name: "feature,hotfix"),
                .init(kind: .remoteBranch, name: "origin/main"),
                .init(kind: .remoteAlias, name: "origin/HEAD"),
                .init(kind: .tag, name: "v1.0", objectOID: merge),
                .init(kind: .tag, name: "v1,hotfix", objectOID: merge),
            ])
        )
        XCTAssertEqual(rows.first { $0.hash == side }?.references,
                       [.init(kind: .localBranch, name: "feature/nested")])
        let sideCommit = try XCTUnwrap(rows.first { $0.hash == side })
        let sideFiles = try await requireHistoricalFiles(sideCommit, in: model)
        XCTAssertEqual(sideFiles.map(\.path), ["side.txt"])
    }

    func testHistoricalBranchMustPointAtSelectedCommitWithoutSwitchingHEAD() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: directory, name: "History Test", email: "history@invalid")
        _ = try git(["commit", "--allow-empty", "-qm", "first"])
        let selected = try git(["rev-parse", "HEAD"])
        _ = try git(["commit", "--allow-empty", "-qm", "second"])
        let head = try git(["rev-parse", "HEAD"])

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let target = try XCTUnwrap(model.recentCommits.first { $0.hash == selected })
        let expectedRepository = model.repoRoot
        model.createBranch(named: "history/first", at: selected,
            checkout: false, replacing: nil, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git(["rev-parse", "refs/heads/history/first"]), selected)
        XCTAssertEqual(try git(["rev-parse", "HEAD"]), head)
        XCTAssertEqual(try git(["branch", "--show-current"]), "main")
        XCTAssertTrue(model.recentCommits.first { $0.hash == selected }?.references.contains {
            $0.kind == .localBranch && $0.name == "history/first"
        } == true)

        model.createTag(named: "v1-local", at: selected, replacing: nil, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git(["rev-parse", "refs/tags/v1-local"]), selected)
        XCTAssertTrue(model.recentCommits.first { $0.hash == selected }?.references.contains {
            $0.kind == .tag && $0.name == "v1-local"
        } == true)

        model.createBranch(named: "history/first", at: selected,
            checkout: false, replacing: nil, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNotNil(model.lastError, "Duplicate branch must fail without force")
        XCTAssertEqual(try git(["rev-parse", "refs/heads/history/first"]), selected)

        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        func otherGit(_ args: [String]) -> Int32 {
            GitCommandExecution.run(args, in: other.path, timeout: 10).status
        }
        XCTAssertEqual(otherGit(["init", "-q", "-b", "other"]), 0)
        let before = model.operation
        model.sync(root: other.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        model.createTag(named: "should-not-exist", at: selected, replacing: nil, target: model.actionTarget())
        XCTAssertNotNil(model.lastError)
        XCTAssertNotEqual(model.operation, before)
        XCTAssertNotEqual(otherGit(["show-ref", "--verify", "--quiet",
                                    "refs/tags/should-not-exist"]), 0)
    }
}

@MainActor
final class GitStatusRecoveryTests: GitStatusFixture {
    func testCoreStatusIsUsableWhileHistoryIsSuspended() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.name", "Core Test"],
                          ["config", "user.email", "core@invalid"], ["config", "commit.gpgsign", "false"],
                          ["commit", "--allow-empty", "-qm", "initial"]] {
            let result = GitCommandExecution.run(arguments, in: directory.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data("new text\n".utf8).write(to: directory.appendingPathComponent("new.txt"))
        let backend = DiscardRemoteWorkspaceFixture()
        await backend.suspendHistoryRequest()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:core-test")
        let deadline = Date().addingTimeInterval(10)
        while !(await backend.awaitingGit), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let suspended = await backend.awaitingGit
        XCTAssertTrue(suspended)
        XCTAssertTrue(model.hasResolvedStatus)
        XCTAssertTrue(model.isRepo)
        XCTAssertEqual(model.branch, "main")
        XCTAssertTrue(model.hasHead)
        XCTAssertNotNil(model.headOID)
        XCTAssertEqual(model.changedEntries.map(\.path), ["new.txt"])
        XCTAssertNil(model.repositoryOperation)
        XCTAssertFalse(model.canUseCurrentHistory)
        let timeouts = await backend.requestTimeouts
        XCTAssertTrue(timeouts.allSatisfy { $0 != nil && $0! > 0 && $0! <= 24 })
        let runsBeforeAction = await backend.gitRuns
        model.fetch()
        XCTAssertFalse(model.isBusy)
        XCTAssertNotNil(model.lastError)
        let runsAfterAction = await backend.gitRuns
        XCTAssertEqual(runsBeforeAction, runsAfterAction)
        model.stageAll()
        try await wait { !model.isBusy && !model.isRefreshing }
        model.commit(message: "amended without history", amend: true)
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNil(model.lastError)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["amended without history"])
        XCTAssertTrue(model.canUseCurrentHistory)
        let amended = model.headOID
        await backend.releaseGitRequest()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.headOID, amended)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["amended without history"])
        XCTAssertEqual(GitCommandExecution.run(["show", "HEAD:new.txt"], in: directory.path).stdout, "new text\n")
    }

    func testCoreIsDeliveredBeforeRefMetadataAndSurvivesRefFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q", "-b", "main"], ["config", "user.name", "Core Ref Test"],
            ["config", "user.email", "core-ref@invalid"],
            ["commit", "--allow-empty", "-qm", "initial"]
        ] {
            XCTAssertEqual(GitCommandExecution.run(args, in: directory.path).status, 0)
        }
        let file = directory.appendingPathComponent("untracked.txt")
        try Data("new\n".utf8).write(to: file)
        let backend = DiscardRemoteWorkspaceFixture()
        await backend.suspendRefSnapshotRequest()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:slow-refs")
        let deadline = Date().addingTimeInterval(10)
        while !(await backend.awaitingGit), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let suspendedOnRefs = await backend.awaitingGit
        XCTAssertTrue(suspendedOnRefs)
        XCTAssertTrue(model.hasResolvedStatus, "Core must publish before waiting on refs")
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertEqual(model.changedEntries.map(\.path), ["untracked.txt"])
        XCTAssertEqual(model.branch, "main")
        XCTAssertFalse(model.canUseCurrentReferences)
        await backend.releaseGitRequest()
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentReferences)

        let stashResult = GitCommandExecution.run(
            ["stash", "push", "--include-untracked", "--message", "preserved"],
            in: directory.path
        )
        XCTAssertEqual(stashResult.status, 0, stashResult.stderr)
        await backend.setRefSnapshotUnavailable(true)
        try Data("newer\n".utf8).write(to: file)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.statusError)
        XCTAssertNotNil(model.detailError)
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertFalse(model.canUseCurrentReferences)
        XCTAssertEqual(model.changedEntries.map(\.path), ["untracked.txt"])
        XCTAssertEqual(model.stashes.count, 1)
        XCTAssertTrue(model.canUseCurrentStashes, "A verified Stash list does not depend on remote Ref metadata")

        await backend.setStashListUnavailable(true)
        await backend.setHistoryLogUnavailable(true)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertFalse(model.canUseCurrentReferences)
        XCTAssertFalse(model.canUseCurrentHistory)
        XCTAssertFalse(model.canUseCurrentStashes)
        XCTAssertEqual(model.stashes.count, 1, "Failed optional queries must retain read-only contents")
        await backend.setRefSnapshotUnavailable(false)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertFalse(model.canUseCurrentHistory)
        XCTAssertFalse(model.canUseCurrentStashes)
        await backend.setHistoryLogUnavailable(false)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertFalse(model.canUseCurrentStashes)
        await backend.setStashListUnavailable(false)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentStashes)
        XCTAssertNil(model.detailError)
    }

    func testMissingRemoteCoreBatchIsFailureWithoutIndividualRetry() async throws {
        let backend = DiscardRemoteWorkspaceFixture()
        await backend.omitNextBatch()
        let model = GitStatusModel()
        model.sync(root: "/tmp", backend: backend, scope: "ssh:missing-frame")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertNotNil(model.statusError)
        XCTAssertFalse(model.isRepo)
        let runs = await backend.gitRuns
        XCTAssertEqual(runs, 1)
    }

    func testRemoteCoreResolvesAndReturnsTheRepositoryRootOnce() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-remote-root-\(UUID())")
        defer { try? FileManager.default.removeItem(at: fixture) }

        for name in ["repo 路径 $'scoped'", "repo with trailing newline\n"] {
            let root = fixture.appendingPathComponent(name)
            let nested = root.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            for args in [
                ["init", "-q", "-b", "main"],
                ["-c", "user.name=Fixture", "-c", "user.email=fixture@invalid",
                 "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "baseline"],
            ] {
                let result = GitCommandExecution.run(args, in: root.path)
                XCTAssertEqual(result.status, 0, result.stderr)
            }
            let head = GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
                .stdout.trimmingCharacters(in: .newlines)
            XCTAssertFalse(head.isEmpty)
            let contents = Data("worktree text\n".utf8)
            let changed = root.appendingPathComponent("root-only.txt")
            try contents.write(to: changed)
            let backend = DiscardRemoteWorkspaceFixture()
            let model = GitStatusModel()
            model.sync(root: nested.path, backend: backend, scope: "ssh:once")
            defer { model.sync(root: "", backend: backend, scope: "ssh:once") }
            try await wait { model.hasResolvedStatus && !model.isRefreshing }

            XCTAssertNil(model.statusError)
            XCTAssertNil(model.detailError)
            let canonical = try XCTUnwrap(realpath(root.path, nil))
            defer { free(canonical) }
            XCTAssertEqual(model.repoRoot, String(cString: canonical))
            XCTAssertEqual(model.branch, "main")
            XCTAssertEqual(model.headOID, head)
            XCTAssertTrue(model.canUseCurrentReferences)
            XCTAssertTrue(model.canUseCurrentHistory)
            XCTAssertEqual(model.changedEntries.map(\.path), ["root-only.txt"])
            XCTAssertEqual(try Data(contentsOf: changed), contents)
            XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: root.path)
                .stdout.trimmingCharacters(in: .newlines), head)
            XCTAssertEqual(GitCommandExecution.run(["diff", "--cached", "--name-only"], in: root.path).stdout, "")

            let batches = await backend.commands.filter { $0.hasPrefix("sh -s ") }
            let core = try XCTUnwrap(batches.first)
            XCTAssertEqual(core.components(separatedBy: "--show-toplevel").count - 1, 1,
                           "The first successful resolution is also the framed root result")
            XCTAssertTrue(batches.dropFirst().allSatisfy { !$0.contains("--show-toplevel") })
        }
    }

    func testStatusRefreshDoesNotReadChangedFileBodies() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Status Test"],
                     ["config", "user.email", "status@invalid"], ["config", "commit.gpgsign", "false"]] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let tracked = directory.appendingPathComponent("tracked.txt")
        try Data("staged\n".utf8).write(to: tracked)
        XCTAssertEqual(GitCommandExecution.run(["add", "tracked.txt"], in: directory.path).status, 0)
        try Data("staged\nunstaged\n".utf8).write(to: tracked)
        let untrackedName = "新\n记录.txt"
        let untracked = directory.appendingPathComponent(untrackedName)
        let body = Data(repeating: 65, count: (8 << 20) + 1)
        try body.write(to: untracked)

        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:metadata-only")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertFalse(model.hasHead)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertNil(model.statusError)
        XCTAssertEqual(model.stagedEntries.map(\.path), ["tracked.txt"])
        XCTAssertEqual(Set(model.changedEntries.map(\.path)), ["tracked.txt", untrackedName])

        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "initial"], in: directory.path).status, 0)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertTrue(model.hasHead)
        XCTAssertEqual(model.recentCommits.count, 1)
        XCTAssertTrue(model.stagedEntries.isEmpty)
        XCTAssertEqual(Set(model.changedEntries.map(\.path)), ["tracked.txt", untrackedName])
        XCTAssertEqual(model.fileDecorations["tracked.txt"], .modified)
        XCTAssertEqual(model.fileDecorations[untrackedName], .untracked)
        XCTAssertEqual(try Data(contentsOf: untracked), body)

        let commands = await backend.commands
        XCTAssertTrue(commands.contains { $0.contains("--porcelain=v2") })
        XCTAssertFalse(commands.contains { $0.contains("--numstat") },
                       "Refresh cannot request invisible repository-wide diff totals")
        XCTAssertFalse(commands.contains { $0.contains("count_bytes()") },
                       "Refresh cannot read untracked file bodies to compute invisible totals")
    }

    func testDetailsQualificationFollowsCoreIdentityRatherThanRefreshActivity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for arguments in [["init", "-q", "-b", "main"], ["config", "user.name", "Qualification Test"],
                          ["config", "user.email", "qualification@invalid"], ["config", "commit.gpgsign", "false"],
                          ["commit", "--allow-empty", "-qm", "initial"]] {
            XCTAssertEqual(GitCommandExecution.run(arguments, in: directory.path).status, 0)
        }
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:qualification")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let oldHead = try XCTUnwrap(model.headOID)
        for changesHead in [false, true] {
            if changesHead {
                XCTAssertEqual(GitCommandExecution.run(["commit", "--allow-empty", "-qm", "changed"],
                    in: directory.path).status, 0)
            }
            await backend.suspendHistoryRequest()
            model.refresh()
            XCTAssertTrue(model.canUseCurrentHistory, "Merely starting a query must not cancel a valid retry")
            let deadline = Date().addingTimeInterval(10)
            while !(await backend.awaitingGit), Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let suspended = await backend.awaitingGit
            XCTAssertTrue(suspended)
            XCTAssertEqual(model.canUseCurrentHistory, !changesHead)
            if changesHead { XCTAssertNotEqual(model.headOID, oldHead) }
            await backend.releaseGitRequest()
            try await wait { !model.isRefreshing }
            XCTAssertTrue(model.canUseCurrentHistory)
        }
        await backend.setHistoryLogUnavailable(true)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNotNil(model.detailError)
        XCTAssertNil(model.statusError, "An optional Git history failure must not disable verified core status")
        XCTAssertFalse(model.canUseCurrentHistory)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["changed", "initial"])
    }

    func testTransientGitFailurePreservesLastRepositorySnapshotAndRecovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: directory, name: "Git Recovery Test",
                                 email: "test@invalid", initArguments: [])
        try "baseline\n".write(to: directory.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try "ignored.tmp\n".write(to: directory.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "ignored contents".write(to: directory.appendingPathComponent("ignored.tmp"), atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-qm", "first"])
        try git(["commit", "--allow-empty", "-qm", "second"])
        try git(["branch", "topic/safe"])
        try git(["tag", "v1"])
        try git(["remote", "add", "origin", directory.path])
        try "changed\n".write(to: directory.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)

        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        let priorChanges = model.changedEntries
        XCTAssertEqual(priorChanges.map(\.path), ["tracked.txt"])
        let priorBranch = model.branch
        let priorRefs = model.refsByName
        let priorRemotes = model.remotes
        XCTAssertNotNil(priorRefs["refs/heads/topic/safe"])
        XCTAssertNotNil(priorRefs["refs/tags/v1"])
        XCTAssertEqual(priorRemotes, ["origin"])
        XCTAssertTrue(model.ignoredPaths.contains("ignored.tmp"))
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertTrue(model.canUseCurrentStashes)

        await backend.setGitUnavailable(true)
        model.refresh()
        try await wait { model.statusError != nil && !model.isRefreshing }
        XCTAssertTrue(model.isRepo, "Temporary SSH/Git errors must not erase the repository")
        XCTAssertEqual(model.branch, priorBranch)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        XCTAssertEqual(model.changedEntries, priorChanges)
        XCTAssertFalse(model.isCurrent(model.actionTarget()), "Stale SSH status must not authorize writes")
        model.stageEntries([try XCTUnwrap(priorChanges.first,
                                          "A verified file change is required before testing stale writes")])
        let index = GitCommandExecution.run(["diff", "--cached", "--name-only"], in: directory.path)
        XCTAssertEqual(index.stdout, "", "A stale snapshot must never stage user files")

        await backend.setGitUnavailable(false)
        model.refresh()
        try await wait { model.statusError == nil && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        XCTAssertEqual(model.changedEntries, priorChanges)

        // The main status command can succeed while the history subcommand
        // fails. That must not silently publish an empty Git Graph.
        await backend.setHistoryLogUnavailable(true)
        model.refresh()
        try await wait { model.detailError != nil && !model.isRefreshing }
        XCTAssertNil(model.statusError, "History failure cannot invalidate the core Git status")
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        XCTAssertEqual(model.changedEntries, priorChanges)
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertFalse(model.canUseCurrentHistory)
        XCTAssertTrue(model.canUseCurrentStashes)

        // Returning to the same repository restores readable Graph history,
        // not fresh permission to act on that unverified history.
        model.sync(root: "", backend: backend, scope: "ssh:fixture")
        model.sync(root: directory.path, backend: backend, scope: "ssh:fixture")
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        XCTAssertFalse(model.canUseCurrentStatus)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertFalse(model.canUseCurrentHistory)
        XCTAssertTrue(model.canUseCurrentStashes)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        await backend.setHistoryLogUnavailable(false)
        model.refresh()
        try await wait { model.detailError == nil && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertTrue(model.canUseCurrentStashes)

        // Ignored decorations can be expensive on large SSH repositories.
        // A failure here cannot turn valid HEAD, refs, and working files stale.
        await backend.setIgnoredStatusUnavailable(true)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.statusError, "Ignored-file scanning must be optional")
        XCTAssertNotNil(model.detailError)
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertTrue(model.canUseCurrentHistory, "Ignored decoration is not an input to Graph actions")
        XCTAssertTrue(model.canUseCurrentStashes, "Ignored decoration is not an input to Stash actions")
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertEqual(model.changedEntries.map(\.path), priorChanges.map(\.path))
        XCTAssertFalse(model.isCurrent(priorChanges[0]), "The old row must stay invalid after switching repositories")
        XCTAssertTrue(model.isCurrent(model.changedEntries[0]), "The fresh row must be writable once core status is verified")
        XCTAssertTrue(model.ignoredPaths.contains("ignored.tmp"))
        model.refresh(kind: .historyOnly)
        try await wait { !model.isRefreshing }
        XCTAssertNotNil(model.detailError, "Paging must not erase an unrelated ignored-scan warning")
        await backend.setIgnoredStatusUnavailable(false)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.statusError)
        XCTAssertNil(model.detailError)

        // An individual metadata query failing must not publish a partial
        // successful snapshot that hides Branch/Tag menus or an in-progress operation.
        for kind in 0..<3 {
            switch kind {
            case 0: await backend.setRefSnapshotUnavailable(true)
            case 1: await backend.setRemoteListUnavailable(true)
            default: await backend.setGitDirectoryUnavailable(true)
            }
            model.refresh()
            try await wait { !model.isRefreshing }
            if kind == 2 {
                XCTAssertNotNil(model.statusError, "Git directory is required before core can publish")
            } else {
                XCTAssertNil(model.statusError, "Ref/remote failure cannot invalidate core status")
                XCTAssertNotNil(model.detailError)
                XCTAssertTrue(model.canUseCurrentStatus)
                XCTAssertFalse(model.canUseCurrentReferences)
            }
            XCTAssertEqual(model.refsByName, priorRefs)
            XCTAssertEqual(model.remotes, priorRemotes)
            XCTAssertEqual(model.recentCommits.map(\.subject), ["second", "first"])
            switch kind {
            case 0: await backend.setRefSnapshotUnavailable(false)
            case 1: await backend.setRemoteListUnavailable(false)
            default: await backend.setGitDirectoryUnavailable(false)
            }
            model.refresh()
            try await wait { !model.isRefreshing }
            XCTAssertNil(model.statusError)
        }

        try git(["stash", "push", "-qm", "preserve on query failure"])
        model.refresh()
        try await wait { !model.isRefreshing }
        let priorStashes = model.stashes
        XCTAssertEqual(priorStashes.count, 1)
        await backend.setStashListUnavailable(true)
        model.refresh()
        try await wait { model.detailError != nil && !model.isRefreshing }
        XCTAssertNil(model.statusError)
        XCTAssertEqual(model.stashes, priorStashes)
        XCTAssertEqual(model.stashes.count, 1)
        XCTAssertTrue(model.canUseCurrentReferences)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertFalse(model.canUseCurrentStashes)
        await backend.setStashListUnavailable(false)
        try git(["stash", "clear"])
        model.refresh()
        try await wait { model.detailError == nil && !model.isRefreshing }
        XCTAssertTrue(model.stashes.isEmpty)
        XCTAssertTrue(model.canUseCurrentStashes)

        // A failed remote marker check must not turn an in-progress merge
        // into a clean repository that enables other commit actions.
        let marker = directory.appendingPathComponent(".git/MERGE_HEAD")
        try (try XCTUnwrap(model.headOID) + "\n").write(to: marker, atomically: true, encoding: .utf8)
        model.refresh()
        try await wait { !model.isRefreshing }
        let priorOperation = try XCTUnwrap(model.repositoryOperation)
        await backend.setOperationMarkerUnavailable(true)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNotNil(model.statusError, "Failed SSH marker check must not be treated as no operation")
        XCTAssertEqual(model.repositoryOperation, priorOperation)
        await backend.setOperationMarkerUnavailable(false)
        try FileManager.default.removeItem(at: marker)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.statusError)
        XCTAssertNil(model.repositoryOperation)
    }

    func testSSHCoreStatusAppearsWhileSlowHistoryIsStillLoading() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q"], ["config", "user.name", "Core Status"],
            ["config", "user.email", "core@invalid"], ["commit", "--allow-empty", "-qm", "first"]
        ] {
            let command = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(command.status, 0, command.stderr)
        }
        try Data("pending".utf8).write(to: directory.appendingPathComponent("new.txt"))
        let backend = DiscardRemoteWorkspaceFixture()
        await backend.suspendHistory()
        defer { Task { await backend.releaseHistory() } }
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:core-first")
        let deadline = Date().addingTimeInterval(10)
        while await !backend.historyWaiting && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await backend.historyWaiting
        XCTAssertTrue(waiting, "History must be a distinct SSH request")
        XCTAssertTrue(model.hasResolvedStatus, "Core status must publish before history finishes")
        XCTAssertTrue(model.isRepo)
        XCTAssertTrue(model.hasHead, "A verified HEAD requires a Graph section even before history arrives")
        XCTAssertTrue(model.recentCommits.isEmpty, "The suspended history query has not loaded commits")
        XCTAssertTrue(model.isRefreshing, "Core status remains usable during history loading")
        XCTAssertEqual(model.changedEntries.map(\.path), ["new.txt"])
        XCTAssertNil(model.statusError)
        await backend.releaseHistory()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.map(\.subject), ["first"])
    }

    func testCleanRepositoryGraphSectionRemainsAvailableWhileHistoryLoads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q", "-b", "main"], ["config", "user.name", "Graph Visibility"],
            ["config", "user.email", "graph@invalid"], ["commit", "--allow-empty", "-qm", "first"]
        ] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }

        let backend = DiscardRemoteWorkspaceFixture()
        await backend.suspendHistory()
        defer { Task { await backend.releaseHistory() } }
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:graph-loading")
        let deadline = Date().addingTimeInterval(10)
        while await !backend.historyWaiting && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let waiting = await backend.historyWaiting
        XCTAssertTrue(waiting)
        XCTAssertTrue(model.hasResolvedStatus)
        XCTAssertTrue(model.isRepo)
        XCTAssertTrue(model.hasHead, "The Graph section must remain visible before the commit list arrives")
        XCTAssertTrue(model.isRefreshing)
        XCTAssertTrue(model.graphCommits.isEmpty, "A clean repo has no synthetic uncommitted node")

        await backend.releaseHistory()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.graphCommits.map(\.subject), ["first"])
    }
}

@MainActor
final class GitWorktreeHistoryTests: GitStatusFixture {
    func testUnavailableRemoteWorktreeListRetainsLastGraphSnapshot() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-worktree-failure-" + UUID().uuidString)
        let root = fixture.appendingPathComponent("root")
        let other = fixture.appendingPathComponent("checkout\n更新")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: root.path, timeout: 10)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: root, name: "Test", email: "test@invalid")
        try git(["commit", "--allow-empty", "-qm", "baseline"])
        try git(["worktree", "add", "-q", "-b", "feature", other.path, "HEAD"])
        try Data("other checkout untracked".utf8).write(
            to: other.appendingPathComponent("new.txt")
        )

        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.graphCommits.contains {
            $0.worktree?.entries.contains(where: { $0.path == "new.txt" }) == true
        })
        let previousHistory = model.recentCommits
        // A commit in the other checkout changes for-each-ref while main's HEAD
        // stays unchanged. Failure must not mistake invalidated refs for clean status.
        let moved = GitCommandExecution.run(
            ["commit", "--allow-empty", "-qm", "other branch advanced"],
            in: other.path, timeout: 10
        )
        XCTAssertEqual(moved.status, 0, moved.stderr)
        await backend.setWorktreeListUnavailable(true)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNotNil(model.detailError)
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertEqual(model.recentCommits, previousHistory)
        XCTAssertFalse(model.canUseCurrentHistory)
        XCTAssertTrue(model.graphCommits.contains {
            $0.worktree?.entries.contains(where: { $0.path == "new.txt" }) == true
        }, "Updated refs and an unavailable worktree query must retain the last known dirty state")

        await backend.setWorktreeListUnavailable(false)
        model.refresh()
        try await wait { !model.isRefreshing }
        let actual = GitCommandExecution.run(["rev-parse", "HEAD"], in: other.path)
        XCTAssertEqual(actual.status, 0)
        XCTAssertEqual(model.otherWorktrees.first?.headOID,
                       actual.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertNil(model.detailError)
    }

    func testDetachedWorktreeHistoryIncludesCleanDirtyAndSharedHeadsOnBothBackends() async throws {
        for format in ["sha1", "sha256"] {
            let fixture = FileManager.default.temporaryDirectory
                .appendingPathComponent("bailey-detached-history-" + UUID().uuidString)
            let main = fixture.appendingPathComponent("main")
            let detached = fixture.appendingPathComponent("游离 worktree\n目录")
            let shared = fixture.appendingPathComponent("shared")
            let branched = fixture.appendingPathComponent("branched")
            try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fixture) }
            func git(_ args: [String], at path: URL = main) throws -> String {
                let result = GitCommandExecution.run(args, in: path.path, timeout: 12)
                XCTAssertEqual(result.status, 0, result.stderr)
                return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            try initializeGitFixture(in: main, name: "Worktree History",
                                     email: "history@invalid", initArguments: ["--object-format=\(format)", "-b", "main"])
            _ = try git(["commit", "--allow-empty", "-qm", "base"])
            let base = try git(["rev-parse", "HEAD"])
            _ = try git(["worktree", "add", "-q", "--detach", detached.path, base])
            try Data("committed\n".utf8).write(to: detached.appendingPathComponent("committed.txt"))
            _ = try git(["add", "."], at: detached)
            _ = try git(["commit", "-qm", "detached first"], at: detached)
            let first = try git(["rev-parse", "HEAD"], at: detached)
            _ = try git(["commit", "--allow-empty", "-qm", "detached second"], at: detached)
            let tip = try git(["rev-parse", "HEAD"], at: detached)
            XCTAssertEqual(try git(["for-each-ref", "--contains", tip]), "")
            _ = try git(["worktree", "add", "-q", "--detach", shared.path, tip])
            _ = try git(["worktree", "add", "-q", "-b", "feature", branched.path, base])
            _ = try git(["commit", "--allow-empty", "-qm", "feature commit"], at: branched)
            let feature = try git(["rev-parse", "HEAD"], at: branched)
            try Data("stash only\n".utf8).write(to: main.appendingPathComponent("stash.txt"))
            _ = try git(["stash", "push", "-qu", "-m", "hidden internal commits"])
            let stash = try git(["rev-parse", "refs/stash"])
            let stashIndex = try git(["rev-parse", "refs/stash^2"])
            // The backend matrix reads the same real Git state at each phase.
            // Only the fixture owner writes; both models retain independent requests and scope.
            let readers: [(model: GitStatusModel, backend: any WorkspaceBackend, scope: String)] = [
                (GitStatusModel(), LocalWorkspaceBackend.shared, "local"),
                (GitStatusModel(), DiscardRemoteWorkspaceFixture(), "ssh:fixture"),
            ]
            for reader in readers {
                reader.model.sync(root: main.path, backend: reader.backend, scope: reader.scope)
            }
            for reader in readers {
                let model = reader.model
                try await wait { model.hasResolvedStatus && !model.isRefreshing }
                XCTAssertNil(model.detailError, reader.scope)
                XCTAssertEqual(Set(model.recentCommits.map(\.hash)), Set([base, first, tip, feature]), reader.scope)
                XCTAssertEqual(model.recentCommits.count, 4, reader.scope)
                XCTAssertFalse(model.recentCommits.contains { $0.hash == stash || $0.hash == stashIndex }, reader.scope)
                let committed = try XCTUnwrap(model.recentCommits.first { $0.hash == first }, reader.scope)
                XCTAssertEqual(committed.parentHashes, [base], reader.scope)
                let files = try await requireHistoricalFiles(committed, in: model)
                XCTAssertEqual(files.map(\.path), ["committed.txt"], reader.scope)
                let tipRow = try XCTUnwrap(model.graphCommits.first { $0.hash == tip }, reader.scope)
                XCTAssertEqual(tipRow.parentHashes, [first], reader.scope)
                XCTAssertEqual(tipRow.checkedOutWorktrees.count, 2, reader.scope)
                XCTAssertTrue(model.graphCommits.compactMap(\.worktree).isEmpty, reader.scope)
                XCTAssertEqual(try git(["show", "\(first):committed.txt"]), "committed", reader.scope)
            }

            try Data("dirty\n".utf8).write(to: detached.appendingPathComponent("dirty.txt"))
            for reader in readers { reader.model.refresh() }
            for reader in readers {
                let model = reader.model
                try await wait { !model.isRefreshing }
                let rows = model.graphCommits
                let dirtyIndex = try XCTUnwrap(rows.firstIndex { $0.worktree?.headOID == tip }, reader.scope)
                let headIndex = try XCTUnwrap(rows.firstIndex { $0.hash == tip }, reader.scope)
                let layout = CommitGraphLayout(commits: rows)
                XCTAssertFalse(layout.rows[dirtyIndex].links.isEmpty, reader.scope)
                XCTAssertEqual(layout.rows[dirtyIndex].node, layout.rows[headIndex].node, reader.scope)
                XCTAssertEqual(model.recentCommits.count, 4, reader.scope)
            }

            _ = try git(["commit", "--allow-empty", "-qm", "external worktree commit"], at: shared)
            let advanced = try git(["rev-parse", "HEAD"], at: shared)
            // Native FSEvents delivery has separate integration tests; this matrix
            // validates the snapshot requested through each real Git read path.
            for reader in readers { reader.model.refresh() }
            for reader in readers {
                let model = reader.model
                try await wait {
                    !model.isRefreshing && model.recentCommits.contains { $0.hash == advanced }
                }
                XCTAssertEqual(model.graphCommits.first { $0.hash == advanced }?.checkedOutWorktrees.count, 1, reader.scope)
                XCTAssertEqual(try git(["rev-parse", "HEAD"]), base, reader.scope)
            }

            for reader in readers {
                reader.model.sync(root: detached.path, backend: reader.backend, scope: reader.scope)
            }
            for reader in readers {
                let model = reader.model
                try await wait { model.hasResolvedStatus && !model.isRefreshing }
                XCTAssertEqual(model.headOID, tip, reader.scope)
                XCTAssertEqual(Set(model.recentCommits.map(\.hash)), Set([base, first, tip, feature, advanced]), reader.scope)
                XCTAssertEqual(model.graphCommits.first { $0.hash == tip }?.checkedOutWorktrees.count, 1, reader.scope)
                XCTAssertEqual(try git(["rev-parse", "HEAD"]), base, reader.scope)
            }
        }
    }
    func testDetachedWorktreeHistoryPaginationChecksHeadsAndRetainsFailedPages() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-detached-pages-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let detached = fixture.appendingPathComponent("detached")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        func git(_ args: [String], at path: URL = main) throws -> String {
            let result = GitCommandExecution.run(args, in: path.path, timeout: 12)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Worktree Pages", email: "pages@invalid")
        _ = try git(["commit", "--allow-empty", "-qm", "base"])
        let base = try git(["rev-parse", "HEAD"])
        _ = try git(["worktree", "add", "-q", "--detach", detached.path, base])
        try importGitFixtureHistory(in: detached, commits: (0..<64).map {
            GitFixtureCommit(message: "detached \($0)")
        }, parent: base, reference: "HEAD")
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: main.path, backend: backend, scope: "ssh:pages")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.count, 30)
        XCTAssertTrue(model.hasMoreRecentCommits)
        let previous = model.recentCommits
        await backend.setWorktreeListUnavailable(true)
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertNotNil(model.detailError)
        XCTAssertEqual(model.recentCommits, previous)
        await backend.setWorktreeListUnavailable(false)
        model.refresh(kind: .historyOnly)
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.detailError)
        XCTAssertEqual(model.recentCommits.count, 60)

        _ = try git(["commit", "--allow-empty", "-qm", "advanced without changing refs"], at: detached)
        let tip = try git(["rev-parse", "HEAD"], at: detached)
        let before = await backend.commands.count
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        XCTAssertEqual(model.recentCommits.count, 66)
        XCTAssertFalse(model.hasMoreRecentCommits)
        XCTAssertTrue(model.worktreeLocations.contains { $0.headOID == tip })
        XCTAssertEqual(model.graphCommits.first { $0.hash == tip }?.checkedOutWorktrees.count, 1)
        XCTAssertTrue(model.canUseCurrentHistory)
        let queries = Array((await backend.commands).dropFirst(before)).joined(separator: "\n")
        XCTAssertTrue(queries.contains("git 'stash' 'list' "), "A changed worktree HEAD requires a full snapshot")
        XCTAssertEqual(model.headOID, base)

        _ = try git(["worktree", "remove", detached.path])
        model.refresh(kind: .historyOnly)
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.map(\.hash), [base])
        XCTAssertEqual(model.worktreeLocations.count, 1)
        XCTAssertFalse(model.hasMoreRecentCommits)
    }

    func testUnbornCurrentWorktreeStillShowsOtherWorktreeHistoryAndPreservesLogFailures() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-unborn-worktree-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let detached = fixture.appendingPathComponent("detached")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        func git(_ args: [String], at path: URL = main) throws -> String {
            let result = GitCommandExecution.run(args, in: path.path, timeout: 12)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Unborn Worktree", email: "unborn@invalid")
        _ = try git(["commit", "--allow-empty", "-qm", "base"])
        let base = try git(["rev-parse", "HEAD"])
        _ = try git(["worktree", "add", "-q", "--detach", detached.path, base])
        _ = try git(["commit", "--allow-empty", "-qm", "independent"], at: detached)
        let tip = try git(["rev-parse", "HEAD"], at: detached)
        _ = try git(["switch", "--orphan", "empty"])
        _ = try git(["branch", "-D", "main"])
        XCTAssertEqual(try git(["for-each-ref"]), "")
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: main.path, backend: backend, scope: "ssh:unborn")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertFalse(model.hasHead)
        XCTAssertNil(model.detailError)
        XCTAssertEqual(Set(model.recentCommits.map(\.hash)), Set([base, tip]))

        await backend.setHistoryLogUnavailable(true)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNotNil(model.detailError)
        XCTAssertEqual(Set(model.recentCommits.map(\.hash)), Set([base, tip]))
        XCTAssertFalse(model.canUseCurrentHistory)
        await backend.setHistoryLogUnavailable(false)
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertNil(model.detailError)
        XCTAssertTrue(model.canUseCurrentHistory)
        XCTAssertEqual(model.graphCommits.first { $0.hash == tip }?.checkedOutWorktrees.count, 1)
    }
}

@MainActor
final class GitWorktreeMutationTests: GitStatusFixture {
    func testWorktreeListParserPreservesExactPathsAndRejectsMalformedMetadata() {
        let sha1 = String(repeating: "a", count: 40)
        let sha256 = String(repeating: "b", count: 64)
        let source = "worktree /tmp/空 格\n路径\u{0}HEAD \(sha1)\u{0}branch refs/heads/topic/a\u{0}\u{0}"
            + "worktree /tmp/detached\u{0}HEAD \(sha256)\u{0}detached\u{0}\u{0}"
            + "worktree C:/Users/workspace folder\u{0}HEAD \(sha1)\u{0}branch refs/heads/windows\u{0}\u{0}"
            + "worktree /tmp/removed\u{0}HEAD \(sha1)\u{0}prunable gitdir file points to non-existent location\u{0}\u{0}"
        let locations = GitStatusModel.parseWorktreeList(source)
        XCTAssertEqual(locations?.count, 4)
        XCTAssertEqual(locations?.first?.path, "/tmp/空 格\n路径")
        XCTAssertEqual(locations?.first?.branch, "topic/a")
        XCTAssertEqual(locations?[1].path, "/tmp/detached")
        XCTAssertNil(locations?[1].branch)
        XCTAssertEqual(locations?[1].headOID, sha256)
        XCTAssertEqual(locations?.map(\.isMain), [true, false, false, false])
        XCTAssertTrue(locations?.allSatisfy { !$0.isLocked } == true)
        XCTAssertEqual(locations?[2].path, "C:/Users/workspace folder")
        XCTAssertEqual(locations?[2].branch, "windows")
        XCTAssertEqual(locations?.last?.path, "/tmp/removed")
        XCTAssertEqual(locations?.last?.isPrunable, true)
        XCTAssertNil(GitStatusModel.parseWorktreeList("worktree /tmp/bad\u{0}HEAD malformed\u{0}\u{0}"))
        XCTAssertNil(GitStatusModel.parseWorktreeList("worktree /tmp/truncated\u{0}"))
        let locked = "worktree /tmp/root\u{0}HEAD \(sha1)\u{0}branch refs/heads/main\u{0}\u{0}"
            + "worktree /tmp/locked\u{0}HEAD \(sha1)\u{0}locked automatic maintenance\u{0}\u{0}"
        XCTAssertEqual(GitStatusModel.parseWorktreeList(locked)?.map(\.isLocked), [false, true])
    }

    func testGitGraphReadsUncommittedChangesFromEachRealWorktree() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-worktree-graph-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let other = fixture.appendingPathComponent("另一个 worktree")
        let detached = fixture.appendingPathComponent("detached")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        func git(_ args: [String], at path: URL = main) throws -> String {
            let result = GitCommandExecution.run(args, in: path.path, timeout: 12)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Working Tree Test", email: "worktrees@invalid")
        try Data("base\n".utf8).write(to: main.appendingPathComponent("tracked.txt"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "base"])
        let head = try git(["rev-parse", "HEAD"])
        _ = try git(["worktree", "add", "-q", "-b", "feature/topic", other.path, "HEAD"])
        _ = try git(["worktree", "add", "-q", "--detach", detached.path, "HEAD"])

        try Data("staged\n".utf8).write(to: main.appendingPathComponent("tracked.txt"))
        _ = try git(["add", "tracked.txt"])
        try Data("unstaged\n".utf8).write(to: main.appendingPathComponent("tracked.txt"))
        try Data("other\n".utf8).write(to: other.appendingPathComponent("特殊\n目录.txt"))
        try Data("detached\n".utf8).write(to: detached.appendingPathComponent("detached.txt"))
        let model = GitStatusModel()
        model.sync(root: main.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }

        let gitMain = try git(["rev-parse", "--show-toplevel"], at: main)
        let gitOther = try git(["rev-parse", "--show-toplevel"], at: other)
        let gitDetached = try git(["rev-parse", "--show-toplevel"], at: detached)
        let trees = model.graphCommits.compactMap(\.worktree)
        XCTAssertEqual(trees.count, 3)
        XCTAssertEqual(Set(trees.map(\.path)), Set([gitMain, gitOther, gitDetached]))
        XCTAssertEqual(trees.first(where: { $0.path == gitMain })?.entries.first?.staged, "M")
        XCTAssertEqual(trees.first(where: { $0.path == gitMain })?.entries.first?.unstaged, "M")
        XCTAssertEqual(trees.first(where: { $0.path == gitOther })?.branch, "feature/topic")
        XCTAssertEqual(trees.first(where: { $0.path == gitDetached })?.branch, nil)
        XCTAssertEqual(trees.first(where: { $0.path == gitOther })?.entries.first?.path, "特殊\n目录.txt")
        XCTAssertTrue(trees.allSatisfy { $0.headOID == head })
        let headRow = try XCTUnwrap(model.graphCommits.first {
            $0.hash == head && $0.worktree == nil && $0.stash == nil
        })
        XCTAssertEqual(Set(headRow.checkedOutWorktrees.map(\.path)),
                       Set([gitMain, gitOther, gitDetached]))
        XCTAssertEqual(headRow.checkedOutWorktrees.filter(\.isMain).map(\.path), [gitMain])
        XCTAssertTrue(model.hasCurrentWorktrees)
        XCTAssertEqual(Set(model.graphCommits.map(\.id)).count, model.graphCommits.count)
        let graph = CommitGraphLayout(commits: model.graphCommits)
        XCTAssertEqual(graph.knownHeadHistory, [head])
        for (index, record) in model.graphCommits.enumerated() where record.worktree != nil {
            XCTAssertFalse(graph.rows[index].links.isEmpty, "Dirty worktree must lead to the actual HEAD")
        }

        // Independently changing another checkout cannot be inferred from main's status.
        try FileManager.default.removeItem(at: detached.appendingPathComponent("detached.txt"))
        model.refresh()
        try await wait { !model.isRefreshing }
        XCTAssertEqual(model.graphCommits.compactMap(\.worktree).count, 2)
        XCTAssertEqual(model.graphCommits.first(where: { $0.hash == head && $0.worktree == nil })?
            .checkedOutWorktrees.count, 3, "Clean linked worktrees must keep a badge")
        XCTAssertTrue(model.changedEntries.contains { $0.path == "tracked.txt" })
        XCTAssertEqual(try git(["status", "--porcelain", "--untracked-files=all"], at: detached), "")

        let folder = "fold:另一个"
        let file = folder + "/a"
        try FileManager.default.createDirectory(at: other.appendingPathComponent(folder), withIntermediateDirectories: true)
        try Data("first".utf8).write(to: other.appendingPathComponent(file))
        model.refresh()
        try await wait { !model.isRefreshing && model.otherWorktrees.contains { $0.path == gitOther && $0.entries.contains { $0.path == file } } }
        let beforeKey = GitStatusModel.ChangeSection.unstaged.folderPrefix(in: gitOther) + folder
        let afterKey = GitStatusModel.ChangeSection.staged.folderPrefix(in: gitOther) + folder
        model.toggleCollapsedFolder(beforeKey)
        XCTAssertTrue(model.collapsedFolders.contains(beforeKey))
        _ = try git(["add", "--", file], at: other)
        model.refresh()
        try await wait { !model.isRefreshing && model.otherWorktrees.contains { $0.path == gitOther && $0.entries.contains { $0.path == file && $0.isStaged } } }
        XCTAssertTrue(model.collapsedFolders.contains(afterKey))
        XCTAssertFalse(model.collapsedFolders.contains(beforeKey))

        model.sync(root: other.path)
        try await wait { model.canUseCurrentStatus && !model.isRefreshing }
        XCTAssertNil(model.displayChanges(mode: .tree, closed: []).file(path: file, sections: [.staged]),
                     "The same section in the linked checkout must consume the Graph's disclosure")
        try Data("second".utf8).write(to: other.appendingPathComponent(file))
        model.refresh()
        try await wait { model.changedEntries.contains { $0.path == file } && !model.isRefreshing }
        let both = model.displayChanges(mode: .tree, closed: [])
        XCTAssertNil(both.file(path: file, sections: [.staged]))
        XCTAssertNotNil(both.file(path: file, sections: [.unstaged]))
    }

    func testWorktreeCreateRemoveKeepsBranchAndRefusesDirtyLockedAndMain() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-worktree-actions-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let topic = fixture.appendingPathComponent("topic 空格😀")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        @discardableResult
        func git(_ args: [String], at path: URL = main) throws -> String {
            let result = GitCommandExecution.run(args, in: path.path, timeout: 15)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Worktree Test", email: "worktree@invalid")
        _ = try git(["commit", "--allow-empty", "-qm", "base"])
        _ = try git(["branch", "topic/review"])
        let oid = try git(["rev-parse", "refs/heads/topic/review"])
        let model = GitStatusModel()
        model.sync(root: main.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.canCreateWorktree(for: "topic/review"))

        model.createWorktree(for: "topic/review", at: topic.path,
                             expectedOID: oid, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git(["symbolic-ref", "HEAD"], at: topic), "refs/heads/topic/review")
        let canonicalTopic = try git(["rev-parse", "--show-toplevel"], at: topic)
        XCTAssertTrue(model.worktreeLocations.contains { $0.path == canonicalTopic })
        XCTAssertFalse(model.canCreateWorktree(for: "topic/review"))
        XCTAssertEqual(model.graphCommits.compactMap(\.worktree).count, 0,
                       "A clean checkout must not create an Uncommitted Changes node")
        XCTAssertEqual(model.graphCommits.first(where: { $0.hash == oid && $0.worktree == nil })?
                       .checkedOutWorktrees.count, 2)

        model.createWorktree(for: "topic/review", at: fixture.appendingPathComponent("duplicate").path,
                             expectedOID: oid, target: model.actionTarget())
        XCTAssertNotNil(model.lastError)
        let selected = try XCTUnwrap(model.worktreeLocations.first { $0.path == canonicalTopic })
        let primary = try XCTUnwrap(model.worktreeLocations.first { $0.isMain })
        model.removeWorktree(primary, target: model.actionTarget())
        XCTAssertNotNil(model.lastError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: main.path))

        try Data("important".utf8).write(to: topic.appendingPathComponent("untracked.txt"))
        model.removeWorktree(selected, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNotNil(model.lastError)
        XCTAssertEqual(try String(contentsOf: topic.appendingPathComponent("untracked.txt"),
                                  encoding: .utf8), "important")
        try FileManager.default.removeItem(at: topic.appendingPathComponent("untracked.txt"))
        _ = try git(["worktree", "lock", topic.path])
        model.refresh()
        try await wait { !model.isRefreshing }
        let locked = try XCTUnwrap(model.worktreeLocations.first { $0.path == canonicalTopic })
        XCTAssertTrue(locked.isLocked)
        model.removeWorktree(locked, target: model.actionTarget())
        XCTAssertNotNil(model.lastError)
        _ = try git(["worktree", "unlock", topic.path])
        model.refresh()
        try await wait { !model.isRefreshing }
        let clean = try XCTUnwrap(model.worktreeLocations.first { $0.path == canonicalTopic })
        model.removeWorktree(clean, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNil(model.lastError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: topic.path))
        XCTAssertEqual(try git(["rev-parse", "refs/heads/topic/review"]), oid,
                       "Removing a Worktree must never remove its branch")
    }

    func testWorktreeRemovalRejectsStaleHeadWithoutDeletingFiles() async throws {
        let fixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-worktree-stale-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let linked = fixture.appendingPathComponent("linked")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        @discardableResult
        func git(_ args: [String], at path: URL = main) -> String {
            let run = GitCommandExecution.run(args, in: path.path, timeout: 15)
            XCTAssertEqual(run.status, 0, run.stderr)
            return run.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Worktree Test", email: "worktree@invalid")
        git(["commit", "--allow-empty", "-qm", "base"])
        git(["worktree", "add", "-q", "-b", "topic", linked.path])
        let model = GitStatusModel()
        model.sync(root: main.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let actualPath = git(["rev-parse", "--show-toplevel"], at: linked)
        let before = try XCTUnwrap(model.worktreeLocations.first { $0.path == actualPath })
        git(["commit", "--allow-empty", "-qm", "changed externally"], at: linked)
        model.removeWorktree(before, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNotNil(model.lastError, "The original selection must not remove a checkout whose HEAD moved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: linked.path))
    }

    func testUnbornRepositoryWithUntrackedFilesHasUncommittedGraphNode() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-unborn-graph-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(GitCommandExecution.run(["init", "-q", "-b", "main"],
                       in: root.path).status, 0)
        try Data("fixture".utf8).write(to: root.appendingPathComponent("尚未跟踪.txt"))
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertFalse(model.hasHead)
        XCTAssertTrue(model.recentCommits.isEmpty)
        XCTAssertEqual(model.graphCommits.count, 1)
        XCTAssertEqual(model.graphCommits[0].worktree?.entries.first?.path, "尚未跟踪.txt")
        XCTAssertTrue(CommitGraphLayout(commits: model.graphCommits).rows[0].links.isEmpty)
    }
}

@MainActor
final class GitGraphHistoryOrderTests: GitStatusFixture {
    func testGitGraphParsesRealSHA256MergeAndUnicodeRemoteDecorations() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-graph-sha256-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 15)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: directory, name: "Graph SHA256 Test",
                                 email: "sha256@invalid", initArguments: ["--object-format=sha256", "-b", "main"])
        _ = try git(["commit", "--allow-empty", "-qm", "root"])
        _ = try git(["switch", "-qc", "修复/topic,β"])
        _ = try git(["commit", "--allow-empty", "-qm", "side"])
        let side = try git(["rev-parse", "HEAD"])
        _ = try git(["switch", "-q", "main"])
        _ = try git(["commit", "--allow-empty", "-qm", "main"])
        let main = try git(["rev-parse", "HEAD"])
        _ = try git(["merge", "--no-ff", "-qm", "merge", "修复/topic,β"])
        let head = try git(["rev-parse", "HEAD"])
        XCTAssertEqual(head.count, 64)
        _ = try git(["tag", "版本,β"])
        _ = try git(["remote", "add", "origin", directory.path])
        _ = try git(["remote", "add", "upstream", directory.path])
        _ = try git(["update-ref", "refs/remotes/origin/main", head])
        _ = try git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        _ = try git(["symbolic-ref", "refs/remotes/origin/ALIAS", "refs/remotes/origin/main"])
        _ = try git(["update-ref", "refs/remotes/upstream/HEAD", head])

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let commit = try XCTUnwrap(model.recentCommits.first { $0.hash == head })
        XCTAssertEqual(commit.hash.count, 64)
        XCTAssertEqual(commit.parentHashes, [main, side])
        XCTAssertEqual(Set(commit.references), Set([
            .init(kind: .currentBranch, name: "main"),
            .init(kind: .tag, name: "版本,β", objectOID: head),
            .init(kind: .remoteBranch, name: "origin/main"),
            .init(kind: .remoteBranch, name: "upstream/HEAD"),
            .init(kind: .remoteAlias, name: "origin/HEAD"),
            .init(kind: .remoteAlias, name: "origin/ALIAS"),
        ]))
        XCTAssertEqual(
            model.recentCommits.first { $0.hash == side }?.references,
            [.init(kind: .localBranch, name: "修复/topic,β")]
        )
        XCTAssertEqual(CommitGraphLayout(commits: model.graphCommits).knownHeadHistory.count,
                       4, "Both parents and the root must remain reachable from HEAD")
    }

    func testRealBranchSwitchPreservesGraphOrderLanesAndColors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Bailey-GraphSwitch-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dates = [
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:00+0000",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:00+0000",
        ]
        @discardableResult
        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.runData(args, in: root.path, environment: dates)
            XCTAssertEqual(result.status, 0, result.stderr)
            return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: root, name: "Graph Switch", email: "graph@invalid")
        try git(["commit", "--allow-empty", "-qm", "root"])
        let base = try git(["rev-parse", "HEAD"])
        for name in ["main", "feature", "zebra"] {
            try importGitFixtureHistory(in: root, commits: (0..<12).map {
                GitFixtureCommit(message: "\(name)-\($0)")
            }, parent: base, reference: "refs/heads/\(name)", environment: dates)
        }
        try git(["tag", "-a", "v1", "-m", "tag", base])
        try git(["update-ref", "refs/remotes/origin/main", "main"])
        try git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
        let refs = try git(["show-ref"])
        let model = GitStatusModel()
        try git(["switch", "-q", "main"])
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertNil(model.detailError)
        let initial = model.graphCommits
        XCTAssertEqual(initial.count, 30)
        var cache = CommitGraphLayoutCache()
        let first = cache.layout(for: initial)
        for branch in ["feature", "zebra", "main"] {
            try git(["switch", "-q", branch])
            model.refresh()
            try await wait { !model.isRefreshing && model.branch == branch }
            XCTAssertNil(model.detailError)
            let rows = model.graphCommits
            let layout = cache.layout(for: rows)
            XCTAssertEqual(rows.map(\.hash), initial.map(\.hash), "Checkout must not reorder the first page")
            XCTAssertEqual(layout.rows.map(\.node), first.rows.map(\.node))
            XCTAssertEqual(layout.rows.map(\.links), first.rows.map(\.links))
            XCTAssertEqual(layout.rows.map(\.bottomRails), first.rows.map(\.bottomRails))
            let head = try git(["rev-parse", "HEAD"])
            XCTAssertEqual(model.headOID, head)
            XCTAssertTrue(layout.knownHeadHistory.contains(head))
            XCTAssertTrue(rows.first { $0.hash == head }?.references.contains(
                .init(kind: .currentBranch, name: branch)) == true)
            XCTAssertEqual(try git(["show-ref"]), refs)
            XCTAssertEqual(try git(["status", "--porcelain=v1"]), "")
        }
        XCTAssertTrue(model.loadMoreCommits())
        try await wait { !model.isRefreshing && !model.isLoadingMoreCommits }
        let full = model.graphCommits
        XCTAssertEqual(full.count, 37)
        XCTAssertEqual(Set(full.map(\.date)).count, 1)
        XCTAssertEqual(Array(full.prefix(30)).map(\.hash), initial.map(\.hash))
        let expanded = cache.layout(for: full)
        XCTAssertEqual(Array(expanded.rows.prefix(30)).map(\.node), first.rows.map(\.node))
        for branch in ["feature", "zebra", "main"] {
            try git(["switch", "-q", branch])
            model.refresh()
            try await wait { !model.isRefreshing && model.branch == branch }
            XCTAssertEqual(model.graphCommits.map(\.hash), full.map(\.hash))
            let layout = cache.layout(for: model.graphCommits)
            XCTAssertEqual(layout.rows.map(\.node), expanded.rows.map(\.node))
            XCTAssertEqual(layout.rows.map(\.links), expanded.rows.map(\.links))
        }
        try git(["switch", "-q", "--detach", "feature~2"])
        let detached = try git(["rev-parse", "HEAD"])
        model.refresh()
        try await wait { !model.isRefreshing && model.headOID == detached }
        XCTAssertEqual(model.graphCommits.map(\.hash), full.map(\.hash))
        let layout = cache.layout(for: model.graphCommits)
        XCTAssertEqual(layout.rows.map(\.node), expanded.rows.map(\.node))
        XCTAssertEqual(layout.rows.map(\.links), expanded.rows.map(\.links))
        XCTAssertTrue(model.graphCommits.first { $0.hash == detached }?.references.contains(
            .init(kind: .detachedHead, name: "HEAD")) == true)
        XCTAssertEqual(layout.knownHeadHistory, Set(try git(["rev-list", "HEAD"]).split(separator: "\n").map(String.init)))
        XCTAssertEqual(try git(["show-ref"]), refs)
    }

    func testEqualDateDetachedWorktreesPreserveHistoryOrderAcrossCheckouts() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("Bailey-GraphWorktrees-" + UUID().uuidString)
        let main = fixture.appendingPathComponent("main")
        let left = fixture.appendingPathComponent("detached-left")
        let right = fixture.appendingPathComponent("detached-right")
        try FileManager.default.createDirectory(at: main, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let dates = [
            "GIT_AUTHOR_DATE": "2026-01-01T00:00:00+0000",
            "GIT_COMMITTER_DATE": "2026-01-01T00:00:00+0000",
        ]
        @discardableResult
        func git(_ args: [String], at root: URL = main) throws -> String {
            let result = GitCommandExecution.runData(args, in: root.path, environment: dates)
            XCTAssertEqual(result.status, 0, result.stderr)
            return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try initializeGitFixture(in: main, name: "Graph Worktrees", email: "graph@invalid")
        try git(["commit", "--allow-empty", "-qm", "base"])
        let base = try git(["rev-parse", "HEAD"])
        for root in [left, right] {
            try git(["worktree", "add", "-q", "--detach", root.path, base])
            try importGitFixtureHistory(in: root, commits: (0..<4).map {
                GitFixtureCommit(message: "\(root.lastPathComponent)-\($0)")
            }, parent: base, reference: "HEAD", environment: dates)
            XCTAssertTrue(try git(["for-each-ref", "--contains", "HEAD"], at: root).isEmpty)
        }
        let refs = try git(["show-ref"])
        for remote in [false, true] {
            let backend: any WorkspaceBackend = remote
                ? DiscardRemoteWorkspaceFixture() : LocalWorkspaceBackend.shared
            let model = GitStatusModel()
            var cache = CommitGraphLayoutCache()
            model.sync(root: main.path, backend: backend, scope: remote ? "ssh:graph-order" : "local")
            try await wait { model.hasResolvedStatus && !model.isRefreshing }
            XCTAssertNil(model.detailError)
            let original = model.graphCommits
            XCTAssertEqual(original.count, 9)
            XCTAssertEqual(Set(original.map(\.date)).count, 1)
            let first = cache.layout(for: original)
            for root in [left, right, main] {
                let head = try git(["rev-parse", "HEAD"], at: root)
                model.sync(root: root.path, backend: backend, scope: remote ? "ssh:graph-order" : "local")
                try await wait { model.hasResolvedStatus && !model.isRefreshing && model.headOID == head }
                XCTAssertNil(model.detailError)
                let rows = model.graphCommits
                let layout = cache.layout(for: rows)
                XCTAssertEqual(rows.map(\.hash), original.map(\.hash), "Equal-date independent tips must not favor the current checkout")
                XCTAssertEqual(layout.rows.map(\.node), first.rows.map(\.node))
                XCTAssertEqual(layout.rows.map(\.links), first.rows.map(\.links))
                XCTAssertEqual(layout.knownHeadHistory, Set(try git(["rev-list", "HEAD"], at: root).split(separator: "\n").map(String.init)))
                XCTAssertEqual(try git(["show-ref"], at: root), refs)
            }
        }
    }

    func testGitGraphUsesCommitDateOrderWithoutBreakingMergeParents() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-git-order-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        func git(_ args: [String]) throws -> String {
            let result = GitCommandExecution.run(args, in: directory.path, timeout: 15)
            XCTAssertEqual(result.status, 0, result.stderr)
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func datedGit(_ args: [String], date: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["git"] + args
            process.currentDirectoryURL = directory
            var environment = ProcessInfo.processInfo.environment
            environment["GIT_AUTHOR_DATE"] = date
            environment["GIT_COMMITTER_DATE"] = date
            process.environment = environment
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }

        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Graph Date Order"])
        _ = try git(["config", "user.email", "graph@invalid"])
        _ = try git(["config", "commit.gpgsign", "false"])
        try datedGit(["commit", "--allow-empty", "-qm", "root"], date: "2026-10-05T00:00:00+0000")
        let root = try git(["rev-parse", "HEAD"])
        for (subject, date) in [
            ("main1", "2026-10-07T11:26:00+0000"),
            ("main2", "2026-10-07T12:02:00+0000"),
            ("main3", "2026-10-07T12:15:00+0000"),
        ] {
            try datedGit(["commit", "--allow-empty", "-qm", subject], date: date)
        }
        _ = try git(["switch", "-qc", "side", root])
        for (subject, date) in [
            ("side1", "2026-10-07T19:08:00+0000"),
            ("side2", "2026-10-07T19:24:00+0000"),
        ] {
            try datedGit(["commit", "--allow-empty", "-qm", subject], date: date)
        }
        try datedGit(["merge", "-q", "--no-ff", "-m", "merged", "main"],
                     date: "2026-10-08T14:20:00+0000")

        let model = GitStatusModel()
        model.sync(root: directory.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertEqual(model.recentCommits.map(\.subject),
                       ["merged", "side2", "side1", "main3", "main2", "main1", "root"],
                       "Git Graph must interleave branches by commit date, not group them topologically")
        let indexByHash = Dictionary(uniqueKeysWithValues: model.recentCommits.enumerated()
            .map { ($0.element.hash, $0.offset) })
        for (index, commit) in model.recentCommits.enumerated() {
            for parent in commit.parentHashes {
                XCTAssertGreaterThan(indexByHash[parent] ?? -1, index,
                                     "Git Graph must still place every child above its parent")
            }
        }
    }
}

@MainActor
final class GitStatusTransportTests: GitStatusFixture {
    func testStashFileLoadRejectsStaleSSHChannelAndRetriesAfterFailure() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-stash-ssh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q", "-b", "main"],
            ["config", "user.name", "Stash Channel Test"],
            ["config", "user.email", "stash-ssh@invalid"],
            ["config", "commit.gpgsign", "false"]
        ] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let file = directory.appendingPathComponent("tracked.txt")
        try "baseline\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "base"], in: directory.path).status, 0)
        try "stash change\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(GitCommandExecution.run(
            ["stash", "push", "-qm", "saved"], in: directory.path
        ).status, 0)

        let oldChannel = DiscardRemoteWorkspaceFixture()
        let newChannel = DiscardRemoteWorkspaceFixture()
        defer { Task { await oldChannel.releaseGitRequest() } }
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: oldChannel, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing && model.isRepo }
        let selected = try XCTUnwrap(model.stashes.first)
        await oldChannel.suspendNextGitRequest()
        model.loadStashFiles(for: selected)
        let deadline = Date().addingTimeInterval(5)
        while await !oldChannel.awaitingGit, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = await oldChannel.awaitingGit
        XCTAssertTrue(paused)
        XCTAssertEqual(model.stashFilesByOID[selected.oid], .loading)

        model.sync(root: directory.path, backend: newChannel, scope: "ssh:fixture")
        XCTAssertNil(model.stashFilesByOID[selected.oid],
                     "Replacing a channel must release the old loading indicator")
        try await wait { model.hasResolvedStatus && !model.isRefreshing && model.isRepo }
        let current = try XCTUnwrap(model.stashes.first)
        await newChannel.setGitUnavailable(true)
        model.loadStashFiles(for: current)
        try await wait {
            if case .failed = model.stashFilesByOID[current.oid] { return true }
            return false
        }
        await newChannel.setGitUnavailable(false)
        model.loadStashFiles(for: current)
        try await wait {
            if case .loaded = model.stashFilesByOID[current.oid] { return true }
            return false
        }
        await oldChannel.setGitUnavailable(true)
        await oldChannel.releaseGitRequest()
        if case .loaded(let changes) = model.stashFilesByOID[current.oid] {
            XCTAssertEqual(changes.map(\.path), ["tracked.txt"])
        } else {
            XCTFail("A completed new SSH read must not be overwritten by the old channel")
        }
    }

    func testFixedSSHReconnectInvalidatesGitOnTheSameBackend() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q", "-b", "main"], ["config", "user.name", "SSH Verification"],
            ["config", "user.email", "ssh-verification@invalid"], ["config", "commit.gpgsign", "false"],
            ["commit", "--allow-empty", "-qm", "baseline"],
        ] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try Data("old".utf8).write(to: directory.appendingPathComponent("old.txt"))
        let host = "fixture-reconnect-" + UUID().uuidString
        let scope = "ssh:" + host
        let identity = PanelContext.Identity(project: UUID(), workspace: scope, directory: directory.path)
        let backend = DiscardRemoteWorkspaceFixture()
        defer { Task { await backend.releaseGitRequest() } }
        let model = GitStatusModel()
        SSHHostWorkspaces.setConnected(true, for: host)
        model.sync(root: directory.path, backend: backend, scope: scope, panelIdentity: identity)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let previous = model.actionTarget()
        let old = try XCTUnwrap(model.changedEntries.first)
        XCTAssertTrue(model.isCurrent(previous))

        await backend.suspendNextGitRequest()
        model.refresh()
        let startDeadline = Date().addingTimeInterval(3)
        while await !backend.awaitingGit, Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let suspended = await backend.awaitingGit
        XCTAssertTrue(suspended)

        SSHHostWorkspaces.setConnected(false, for: host)
        XCTAssertTrue(model.matchesPanelTarget(identity))
        XCTAssertFalse(model.isRefreshing, "A disconnected channel must retire its pending query")
        XCTAssertFalse(model.isCurrent(previous))
        XCTAssertFalse(model.canUseCurrentStatus)
        XCTAssertNotNil(model.statusError)
        XCTAssertEqual(model.changedEntries.map(\.path), ["old.txt"])
        model.stageEntries([old])
        XCTAssertFalse(model.isBusy, "Old rows cannot start a Git mutation on a disconnected host")

        try FileManager.default.removeItem(at: directory.appendingPathComponent("old.txt"))
        try Data("new".utf8).write(to: directory.appendingPathComponent("new.txt"))
        SSHHostWorkspaces.setConnected(true, for: host)
        let reconnectDeadline = Date().addingTimeInterval(4)
        while (model.isRefreshing || model.changedEntries.map(\.path) != ["new.txt"]),
              Date() < reconnectDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(model.changedEntries.map(\.path), ["new.txt"],
                       "The new connection cannot queue behind the abandoned channel")
        let oldRequestStillSuspended = await backend.awaitingGit
        XCTAssertTrue(oldRequestStillSuspended)
        XCTAssertTrue(model.canUseCurrentStatus)
        XCTAssertFalse(model.isCurrent(previous), "An old confirmation cannot authorize a new connection")
        await backend.releaseGitRequest()
        try await wait { !model.isRefreshing && !model.isBusy }
        XCTAssertEqual(model.changedEntries.map(\.path), ["new.txt"])
        XCTAssertEqual(GitCommandExecution.run(["diff", "--cached", "--name-only"], in: directory.path).stdout, "")
    }

    func testReplacingSSHChannelKeepsCachedGitReadOnlyUntilCoreIsVerified() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [
            ["init", "-q"], ["config", "user.name", "SSH Verification"],
            ["config", "user.email", "ssh-verification@invalid"],
            ["config", "commit.gpgsign", "false"]
        ] {
            let run = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(run.status, 0, run.stderr)
        }
        let file = directory.appendingPathComponent("tracked.txt")
        try Data("baseline".utf8).write(to: file)
        XCTAssertEqual(GitCommandExecution.run(["add", "."], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
        try Data("changed".utf8).write(to: file)
        let oldChannel = DiscardRemoteWorkspaceFixture()
        let newChannel = DiscardRemoteWorkspaceFixture()
        defer { Task { await newChannel.releaseGitRequest() } }
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: oldChannel, scope: "ssh:verification")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let pending = try XCTUnwrap(model.changedEntries.first)
        XCTAssertTrue(model.isCurrent(model.actionTarget()))

        await newChannel.suspendNextGitRequest()
        model.sync(root: directory.path, backend: newChannel, scope: "ssh:verification")
        let deadline = Date().addingTimeInterval(5)
        while await !newChannel.awaitingGit, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let suspended = await newChannel.awaitingGit
        XCTAssertTrue(suspended)
        XCTAssertEqual(model.changedEntries.map(\.path), ["tracked.txt"])
        XCTAssertFalse(model.isCurrent(model.actionTarget()),
                       "A new SSH channel is not yet verified and cannot write from old Git status")
        model.stageEntries([pending])
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(GitCommandExecution.run(["diff", "--cached", "--name-only"], in: directory.path).stdout, "")
        await newChannel.releaseGitRequest()
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isCurrent(model.actionTarget()))

        // Reopening the same repo from the remembered snapshot must also
        // remain read-only until the restored checkout is freshly verified.
        model.sync(root: "", backend: newChannel, scope: "ssh:verification")
        await newChannel.suspendNextGitRequest()
        model.sync(root: directory.path, backend: newChannel, scope: "ssh:verification")
        XCTAssertEqual(model.changedEntries.map(\.path), ["tracked.txt"])
        XCTAssertFalse(model.isCurrent(model.actionTarget()))
        let reopenDeadline = Date().addingTimeInterval(5)
        while await !newChannel.awaitingGit, Date() < reopenDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await newChannel.releaseGitRequest()
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isCurrent(model.actionTarget()))
    }

    func testReplacingRepositoryCancelsAbandonedGitStatusIO() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Status-Cancel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initResult = GitCommandExecution.run(["init", "-q"], in: root.path)
        XCTAssertEqual(initResult.status, 0, initResult.stderr)

        let abandoned = SuspendedGitStatusBackend()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: abandoned, scope: "ssh:abandoned")
        let startedDeadline = Date().addingTimeInterval(3)
        while Date() < startedDeadline {
            if await abandoned.counts().started > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await abandoned.counts()
        XCTAssertEqual(started.started, 1)
        model.sync(root: root.path)
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertNil(model.statusError)

        let cancelDeadline = Date().addingTimeInterval(1)
        while Date() < cancelDeadline {
            if await abandoned.counts().running == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let leftover = await abandoned.counts()
        XCTAssertEqual(leftover.cancelled, 1,
                       "Switching the only Git panel consumer must cancel its previous I/O")
        XCTAssertEqual(leftover.running, 0,
                       "The obsolete SSH command must not continue consuming a connection")
    }

    func testReplacingSSHChannelCancelsAbandonedStatusAndPublishesCurrentGit() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Bailey-Status-Channel-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initResult = GitCommandExecution.run(["init", "-q"], in: root.path)
        XCTAssertEqual(initResult.status, 0, initResult.stderr)
        try Data("fresh-worktree".utf8).write(to: root.appendingPathComponent("tracked.txt"))

        let abandoned = SuspendedGitStatusBackend()
        let current = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: abandoned, scope: "ssh:channel-test")
        let startedDeadline = Date().addingTimeInterval(3)
        while Date() < startedDeadline {
            if await abandoned.counts().started > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await abandoned.counts()
        XCTAssertEqual(started.started, 1)
        model.sync(root: root.path, backend: current, scope: "ssh:channel-test")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertNil(model.statusError)
        XCTAssertEqual(model.changedEntries.map(\.path), ["tracked.txt"])

        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if await abandoned.counts().running == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let leftover = await abandoned.counts()
        XCTAssertEqual(leftover.cancelled, 1)
        XCTAssertEqual(leftover.running, 0)
    }

    func testStatusModelDeinitCancelsItsUnneededSSHWorker() async throws {
        let backend = SuspendedGitStatusBackend()
        var model: GitStatusModel? = GitStatusModel()
        model?.sync(root: "/tmp/bailey-inactive-status", backend: backend, scope: "ssh:deinit")
        let startedDeadline = Date().addingTimeInterval(3)
        while Date() < startedDeadline {
            if await backend.counts().started > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await backend.counts()
        XCTAssertEqual(started.started, 1)
        weak var released = model
        model = nil
        XCTAssertNil(released)
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            if await backend.counts().running == 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let leftover = await backend.counts()
        XCTAssertEqual(leftover.cancelled, 1)
        XCTAssertEqual(leftover.running, 0)
    }

    func testReplacingSSHBackendDoesNotWaitForStaleGitWorker() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func git(_ args: [String]) throws {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        try initializeGitFixture(in: directory, name: "Git Channel Test", email: "test@invalid", initArguments: [])
        try "hello".write(to: directory.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try git(["add", "."])
        try git(["commit", "-qm", "baseline"])

        let oldChannel = DiscardRemoteWorkspaceFixture()
        let newChannel = DiscardRemoteWorkspaceFixture()
        await oldChannel.suspendNextGitRequest()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: oldChannel, scope: "ssh:fixture")
        let oldDeadline = Date().addingTimeInterval(5)
        while await !oldChannel.awaitingGit, Date() < oldDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let oldStarted = await oldChannel.awaitingGit
        XCTAssertTrue(oldStarted)
        // The same host and repository, but a different SSH connection.
        model.sync(root: directory.path, backend: newChannel, scope: "ssh:fixture")
        let deadline = Date().addingTimeInterval(1.5)
        while await newChannel.gitRuns == 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let launched = await newChannel.gitRuns
        await oldChannel.setGitUnavailable(true)
        await oldChannel.releaseGitRequest()
        XCTAssertGreaterThan(launched, 0, "A new SSH channel must not wait for an old Git worker")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        XCTAssertTrue(model.isRepo)
        XCTAssertNil(model.statusError)
        XCTAssertEqual(model.recentCommits.map(\.subject), ["baseline"])
    }

    func testContextChangeDuringMutationPreflightDoesNotSwitchOldRepository() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"],
                     ["config", "user.name", "Preflight Test"],
                     ["config", "user.email", "preflight@invalid"],
                     ["config", "commit.gpgsign", "false"],
                     ["commit", "--allow-empty", "-qm", "root"],
                     ["branch", "other"]] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:first")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        await backend.suspendNextGitRequest()
        model.switchBranch(to: "other",
                           expectedOID: try XCTUnwrap(model.refsByName["refs/heads/other"]?.oid))
        let deadline = Date().addingTimeInterval(5)
        while await !backend.awaitingGit, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let paused = await backend.awaitingGit
        XCTAssertTrue(paused)
        model.sync(root: directory.path, backend: backend, scope: "ssh:second")
        await backend.releaseGitRequest()
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(GitCommandExecution.run(["branch", "--show-current"], in: directory.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines), "main")
    }

    func testNewEditDuringCommitPreflightStopsBeforeFirstMutation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Late Edit"],
                     ["config", "user.email", "edit@invalid"], ["config", "commit.gpgsign", "false"],
                     ["commit", "--allow-empty", "-qm", "first"], ["commit", "--allow-empty", "-qm", "second"]] {
            let result = GitCommandExecution.run(args, in: directory.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: directory.path, backend: backend, scope: "ssh:fixture")
        try await wait { model.hasResolvedStatus && !model.isRefreshing }
        let target = try XCTUnwrap(model.recentCommits.last)
        let head = model.headOID
        let filePath = directory.appendingPathComponent("editing.txt")
        try Data("baseline".utf8).write(to: filePath)
        let file = FileTab(path: filePath.path, backend: LocalWorkspaceBackend.shared, workspaceIdentity: nil)
        try await file.waitForText()
        await backend.suspendNextGitRequest()
        model.actOnCommit(target, action: .checkout, target: model.actionTarget(),
                          prepare: { true }, isCurrentTarget: { !file.isDirty })
        let deadline = Date().addingTimeInterval(5)
        while await !backend.awaitingGit, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        file.replaceFixtureText("new edit during preflight")
        file.refreshDirtyState()
        await backend.releaseGitRequest()
        try await wait { !model.isBusy && !model.isRefreshing }
        XCTAssertNotNil(model.lastError)
        XCTAssertEqual(file.text, "new edit during preflight")
        XCTAssertTrue(file.isDirty)
        XCTAssertEqual(try String(contentsOf: filePath, encoding: .utf8), "baseline")
        XCTAssertEqual(GitCommandExecution.run(["rev-parse", "HEAD"], in: directory.path)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines), head)
    }
}

import Foundation
import XCTest
@testable import Bailey

@MainActor
final class GitSmartCommitTests: XCTestCase {
    private var directory: URL!
    private var model: GitStatusModel!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-smart-commit-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try git("init", "-q", "-b", "main")
        _ = try git("config", "user.name", "Bailey Test")
        _ = try git("config", "user.email", "smart-commit@invalid")
        _ = try git("config", "commit.gpgsign", "false")
        _ = try git("config", "core.hooksPath", ".git/hooks")
        model = GitStatusModel()
    }

    override func tearDown() async throws {
        model?.sync(root: "")
        model = nil
        try FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let result = GitCommandExecution.run(arguments, in: directory.path, timeout: 10)
        guard result.status == 0 else {
            XCTFail("\(arguments): \(result.stderr)")
            throw WorkspaceError.notFound
        }
        return result.stdout
    }

    private func write(_ text: String, to path: String) throws {
        let target = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: target)
    }

    private func makeBase() throws {
        try write("base\n", to: "tracked")
        try write("delete me\n", to: "deleted")
        try write("ignored\n", to: ".gitignore")
        try git("add", "--all")
        try git("commit", "-qm", "base")
    }

    private func settle() async throws {
        let deadline = Date().addingTimeInterval(15)
        while !model.hasResolvedStatus || model.isBusy || model.isRefreshing {
            guard Date() < deadline else { throw WorkspaceError.timedOut }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func openRepository(at path: String? = nil) async throws {
        model.sync(root: path ?? directory.path)
        try await settle()
    }

    private func commit(_ message: String) async throws {
        model.commitMessage = message
        XCTAssertTrue(model.canCommit)
        model.commit(message: message, includeAll: false)
        try await settle()
    }

    func testDefaultCommitWithAnEmptyIndexIncludesChangesAndUnignoredNewFiles() async throws {
        try makeBase()
        try write("changed\n", to: "tracked")
        try FileManager.default.removeItem(at: directory.appendingPathComponent("deleted"))
        let name = "nested/new\nfile.txt"
        try write("new\n", to: name)
        try write("ignore me\n", to: "ignored")
        try await openRepository(at: directory.appendingPathComponent("nested").path)
        XCTAssertTrue(model.stagedEntries.isEmpty)
        try await commit("all changes")
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "all changes\n")
        XCTAssertEqual(try git("show", "HEAD:tracked"), "changed\n")
        XCTAssertEqual(try git("show", "HEAD:" + name), "new\n")
        XCTAssertEqual(try git("ls-tree", "--name-only", "HEAD", "deleted", "ignored"), "")
        XCTAssertEqual(try git("status", "--porcelain"), "")
        XCTAssertTrue(model.commitMessage.isEmpty)
    }

    func testDefaultCommitWithStagedChangesDoesNotCommitWorktreeVersionsOrUntrackedFiles() async throws {
        try makeBase()
        try write("selected\n", to: "tracked")
        try git("add", "tracked")
        try write("not selected\n", to: "tracked")
        try write("new\n", to: "new")
        try await openRepository()
        try await commit("only the index")
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git("show", "HEAD:tracked"), "selected\n")
        XCTAssertEqual(try git("ls-tree", "--name-only", "HEAD", "new"), "")
        XCTAssertEqual(try git("status", "--porcelain"), " M tracked\n?? new\n")
    }

    func testDefaultCommitCreatesAnInitialCommitFromOnlyUntrackedFiles() async throws {
        try write("new\n", to: "first")
        try await openRepository()
        XCTAssertFalse(model.hasHead)
        try await commit("first commit")
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "first commit\n")
        XCTAssertEqual(try git("show", "HEAD:first"), "new\n")
    }

    func testHookFailurePreservesMessageAndShowsThatWorktreeChangesAreNowStaged() async throws {
        try makeBase()
        let hook = ".git/hooks/pre-commit"
        try write("#!/bin/sh\nprintf 'fixture refused the commit\\n' >&2\nexit 1\n", to: hook)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent(hook).path
        )
        try write("changed\n", to: "tracked")
        try write("new\n", to: "new")
        try await openRepository()
        try await commit("preserve this message")
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "base\n")
        XCTAssertEqual(try git("status", "--porcelain"), "A  new\nM  tracked\n")
        XCTAssertEqual(model.commitMessage, "preserve this message")
        XCTAssertTrue(model.operation?.output.contains("fixture refused the commit") == true)
        XCTAssertTrue(model.lastError?.contains(String(localized:
            "Changes were staged, but Git did not report a successful commit. Review the changes before trying again.", table: "Git")) == true)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(hook))
        try await commit(model.commitMessage)
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "preserve this message\n")
        XCTAssertTrue(model.commitMessage.isEmpty)
    }

    func testExternalStagingBeforeTheOperationIsDetectedWithoutCommittingOrChangingTheIndex() async throws {
        try makeBase()
        try write("selected\n", to: "tracked")
        try write("new\n", to: "new")
        try await openRepository()
        XCTAssertTrue(model.stagedEntries.isEmpty)
        model.setLocalFileEventsForeground(false)
        try git("add", "tracked")
        try await commit("stale worktree choice")
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "base\n")
        XCTAssertEqual(try git("status", "--porcelain"), "M  tracked\n?? new\n")
        XCTAssertEqual(model.commitMessage, "stale worktree choice")
        XCTAssertNotNil(model.lastError)
    }

    func testLateMergeConflictIsNotMarkedResolvedByAutomaticStaging() async throws {
        try makeBase()
        try git("checkout", "-qb", "other")
        try write("other\n", to: "tracked")
        try git("commit", "-qam", "other")
        try git("checkout", "main")
        try write("ours\n", to: "tracked")
        try git("commit", "-qam", "ours")
        try write("new\n", to: "new")
        let before = try git("rev-parse", "HEAD")
        try await openRepository()
        model.setLocalFileEventsForeground(false)
        let merge = GitCommandExecution.run(["merge", "other"], in: directory.path)
        XCTAssertNotEqual(merge.status, 0)
        try await commit("must not resolve conflicts")
        XCTAssertEqual(try git("rev-parse", "HEAD"), before)
        XCTAssertEqual(try git("status", "--porcelain"), "UU tracked\n?? new\n")
        XCTAssertEqual(model.commitMessage, "must not resolve conflicts")
        XCTAssertNotNil(model.lastError)
    }

    func testMergeWithoutIndexChangesDoesNotAbsorbUntrackedFiles() async throws {
        try makeBase()
        try git("checkout", "-qb", "other")
        try git("commit", "--allow-empty", "-qm", "other")
        try git("checkout", "main")
        try git("commit", "--allow-empty", "-qm", "ours")
        try write("unrelated\n", to: "new")
        let before = try git("rev-parse", "HEAD")
        try await openRepository()
        model.setLocalFileEventsForeground(false)

        // A no-content merge leaves both MERGE_HEAD and an empty index diff.
        try git("merge", "--no-ff", "--no-commit", "other")
        try await commit("do not include new files in this merge")
        XCTAssertEqual(try git("rev-parse", "HEAD"), before)
        XCTAssertEqual(try git("status", "--porcelain"), "?? new\n")
        XCTAssertNotNil(model.repositoryOperation)
        XCTAssertNotNil(model.lastError)
        XCTAssertFalse(model.canCommit)

        try write("include this\n", to: "tracked")
        try git("add", "tracked")
        model.refresh()
        try await settle()
        try await commit("merge the staged change")
        XCTAssertNil(model.lastError)
        XCTAssertEqual(try git("rev-list", "--parents", "-1", "HEAD").split(separator: " ").count, 3)
        XCTAssertEqual(try git("show", "HEAD:tracked"), "include this\n")
        XCTAssertEqual(try git("status", "--porcelain"), "?? new\n")
    }

    func testExternalUnstagingDoesNotTurnAnIndexCommitIntoAnAllChangesCommit() async throws {
        try makeBase()
        try write("selected\n", to: "tracked")
        try write("new\n", to: "new")
        try git("add", "tracked")
        try await openRepository()
        XCTAssertFalse(model.stagedEntries.isEmpty)
        model.setLocalFileEventsForeground(false)
        try git("restore", "--staged", "tracked")
        try await commit("stale index choice")
        XCTAssertEqual(try git("log", "-1", "--format=%s"), "base\n")
        XCTAssertEqual(try git("status", "--porcelain"), " M tracked\n?? new\n")
        XCTAssertEqual(model.commitMessage, "stale index choice")
        XCTAssertNotNil(model.lastError)
    }
}

import Foundation
import XCTest
@testable import Bailey

@MainActor
final class GitConcurrentProjectTests: XCTestCase {
    func testIndependentProjectCanRefreshAndStageWhileAnotherFetchIsRunning() async throws {
        try await independentOperation(.fetch)
    }

    func testIndependentProjectCanRefreshAndStageWhileAnotherPushIsRunning() async throws {
        try await independentOperation(.push)
    }

    private func independentOperation(_ command: HeldRemote.Command) async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let first = try fixture.repository("first")
        let second = try fixture.repository("second")
        let held = try fixture.hold(command, in: first)
        let expectedHead = try fixture.git(["rev-parse", "HEAD"], in: first)
        if command == .fetch {
            let endpoint = fixture.folder.appendingPathComponent("first.git")
            _ = try fixture.git(["update-ref", "refs/heads/fetched-during-switch", expectedHead], in: endpoint)
        }
        try Data("second change\n".utf8).write(to: second.appendingPathComponent("second.txt"))
        let model = GitStatusModel()
        model.sync(root: second.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        model.sync(root: first.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        held.start(in: model)
        try await wait { held.hasStarted }
        XCTAssertTrue(model.isBusy)

        model.sync(root: second.path)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && (!model.canUseCurrentStatus || model.isBusy || model.isRefreshing) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(held.hasReleased)
        XCTAssertFalse(model.isBusy, "A pending transfer must not mark an independent repository busy")
        XCTAssertTrue(model.canUseCurrentStatus, "Verify the second repository before the first transfer finishes")
        model.stageAll()
        let stageDeadline = Date().addingTimeInterval(2)
        while Date() < stageDeadline {
            if try fixture.git(["diff", "--cached", "--name-only"], in: second) == "second.txt" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: second), "second.txt",
                       "The real index must change before the first transfer is released")
        try held.release()
        try await wait { held.hasReleased }
        try await wait { !model.isBusy && !model.isRefreshing && model.canUseCurrentStatus }
        XCTAssertEqual(LocalPathScope.physicalPath(model.repoRoot), LocalPathScope.physicalPath(second.path))
        XCTAssertEqual(model.branch, "main")
        XCTAssertNil(model.lastError, "Late results from the first operation cannot overwrite the selected repository")
        // Wait for the original process as well before removing its disposable repository.
        model.sync(root: first.path)
        try await wait { !model.isBusy && !model.isRefreshing && model.canUseCurrentReferences }
        XCTAssertEqual(model.headOID, expectedHead)
        if command == .fetch {
            XCTAssertEqual(model.refsByName["refs/remotes/origin/fetched-during-switch"]?.oid, expectedHead)
        } else {
            XCTAssertEqual(model.ahead, 0)
            let endpoint = fixture.folder.appendingPathComponent("first.git")
            XCTAssertEqual(try fixture.git(["rev-parse", "refs/heads/main"], in: endpoint), expectedHead)
        }
        model.sync(root: "")
    }

    func testLateFirstCompletionDoesNotReleaseAnotherRepositoryOperation() async throws {
        try await lateCompletion(failing: false)
    }

    func testLateFirstFailureDoesNotOverwriteAnotherRepositoryOperation() async throws {
        try await lateCompletion(failing: true)
    }

    private func lateCompletion(failing: Bool) async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let first = try fixture.repository("first")
        let second = try fixture.repository("second")
        let a = try fixture.hold(.fetch, in: first)
        if failing { try a.prepare(failing: true) }
        let b = try fixture.hold(.push, in: second)
        let model = GitStatusModel()
        model.sync(root: first.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        a.start(in: model)
        try await wait { a.hasStarted }
        model.sync(root: second.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        b.start(in: model)
        try await wait { b.hasStarted }
        let operation = try XCTUnwrap(model.operation?.id)
        try a.release()
        try await wait { a.hasReleased }
        // A's native command is allowed to complete while B still owns its lock.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(model.isBusy)
        XCTAssertEqual(model.operation?.id, operation)
        XCTAssertNil(model.lastError)
        XCTAssertFalse(b.hasReleased)
        try b.release()
        try await wait { b.hasReleased && !model.isBusy && !model.isRefreshing }
        XCTAssertEqual(model.operation?.state, .succeeded)
        model.sync(root: "")
    }

    func testAliasesAndLinkedWorktreesRetainRepositoryMutualExclusion() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("main")
        let nested = root.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let alias = fixture.folder.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let linked = fixture.folder.appendingPathComponent("linked")
        _ = try fixture.git(["worktree", "add", "-q", "-b", "linked", linked.path], in: root)
        let held = try fixture.hold(.fetch, in: root)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        held.start(in: model)
        try await wait { held.hasStarted }
        let operation = model.operation?.id
        for target in [nested, alias, linked] {
            let name = "blocked.txt"
            try Data("not staged\n".utf8).write(to: target.appendingPathComponent(name))
            model.sync(root: target.path)
            try await wait { model.hasResolvedStatus && !model.isRefreshing }
            XCTAssertTrue(model.isBusy, "One common Git directory must share operation ownership")
            XCTAssertEqual(model.operation?.id, operation)
            model.stageAll()
            XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: target), "")
            XCTAssertFalse(held.hasReleased)
        }
        try held.release()
        try await wait { held.hasReleased && !model.isBusy && !model.isRefreshing }
        model.stageAll()
        try await wait { !model.isBusy && !model.isRefreshing && !model.stagedEntries.isEmpty }
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: linked), "blocked.txt")
        model.sync(root: "")
    }

    func testSeparateWindowModelCanOperateAnIndependentRepository() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let first = try fixture.repository("first")
        let second = try fixture.repository("second")
        let held = try fixture.hold(.fetch, in: first)
        let a = GitStatusModel()
        let b = GitStatusModel()
        a.sync(root: first.path)
        b.sync(root: second.path)
        try await wait { a.canUseCurrentReferences && b.canUseCurrentReferences && !a.isRefreshing && !b.isRefreshing }
        held.start(in: a)
        try await wait { held.hasStarted }
        try Data("separate window\n".utf8).write(to: second.appendingPathComponent("new.txt"))
        b.refresh()
        try await wait { !b.isRefreshing && b.changedEntries.count == 1 }
        b.stageAll()
        try await wait { !b.isBusy && !b.isRefreshing && b.stagedEntries.count == 1 }
        XCTAssertTrue(a.isBusy)
        XCTAssertFalse(held.hasReleased)
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: second), "new.txt")
        try held.release()
        try await wait { held.hasReleased && !a.isBusy && !a.isRefreshing }
        a.sync(root: "")
        b.sync(root: "")
    }

    func testTheSamePathOnDifferentMachineScopesDoesNotShareOperationOwnership() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("scoped")
        let held = try fixture.hold(.fetch, in: root)
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        // The backend executes local disposable Git, standing in for two
        // isolated machines with the same absolute path. No second write is run.
        model.sync(root: root.path, backend: backend, scope: "ssh:first-fixture")
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        held.start(in: model)
        try await wait { held.hasStarted }
        model.sync(root: root.path, backend: backend, scope: "ssh:second-fixture")
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(held.hasReleased)
        XCTAssertEqual(model.currentScope, "ssh:second-fixture")
        try held.release()
        try await wait { held.hasReleased && !model.isRefreshing }
        model.sync(root: root.path, backend: backend, scope: "ssh:first-fixture")
        try await wait { !model.isBusy && !model.isRefreshing && model.canUseCurrentStatus }
        model.sync(root: "")
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() {
            guard Date() < deadline else { XCTFail("Git concurrency fixture did not settle"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private final class Repositories {
        let folder: URL
        private var held: [HeldRemote] = []
        init() throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("GitConcurrent-" + UUID().uuidString)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        func git(_ args: [String], in root: URL) throws -> String {
            let result = GitCommandExecution.run(args, in: root.path, timeout: 5)
            guard result.status == 0 else {
                throw NSError(domain: "GitConcurrencyFixture", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: result.stderr])
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func repository(_ name: String) throws -> URL {
            let root = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Concurrent fixture"],
                         ["config", "user.email", "fixture@example.invalid"], ["config", "commit.gpgsign", "false"],
                         ["config", "core.hooksPath", "/dev/null"], ["commit", "--allow-empty", "-qm", name]] {
                _ = try git(args, in: root)
            }
            return root
        }
        func hold(_ command: HeldRemote.Command, in root: URL) throws -> HeldRemote {
            let endpoint = folder.appendingPathComponent(root.lastPathComponent + ".git")
            _ = try git(["init", "--bare", "-q", endpoint.path], in: root)
            _ = try git(["remote", "add", "origin", endpoint.path], in: root)
            _ = try git(["push", "-q", "-u", "origin", "main"], in: root)
            let result = HeldRemote(root: root, command: command)
            try result.prepare()
            held.append(result)
            switch command {
            case .fetch:
                _ = try git(["config", "remote.origin.uploadpack", result.script.path], in: root)
            case .push:
                _ = try git(["config", "core.hooksPath", result.script.deletingLastPathComponent().path], in: root)
                _ = try git(["commit", "--allow-empty", "-qm", "to push"], in: root)
            }
            return result
        }
        func cleanUp() {
            for operation in held { try? operation.release() }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private final class HeldRemote {
        enum Command { case fetch, push }
        let root: URL
        let command: Command
        let script: URL
        private let started: URL
        private let released: URL
        private let releaseFile: URL
        var hasStarted: Bool { FileManager.default.fileExists(atPath: started.path) }
        var hasReleased: Bool { FileManager.default.fileExists(atPath: released.path) }

        init(root: URL, command: Command) {
            self.root = root
            self.command = command
            let hooks = root.appendingPathComponent("fixture-hooks")
            script = hooks.appendingPathComponent(command == .fetch ? "upload-pack" : "pre-push")
            started = hooks.appendingPathComponent("started")
            released = hooks.appendingPathComponent("released")
            releaseFile = hooks.appendingPathComponent("release")
        }
        func prepare(failing: Bool = false) throws {
            try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
            let ending = failing ? "exit 23" : (command == .fetch ? "exec /usr/bin/git-upload-pack \"$@\"" : "exit 0")
            let text = """
            #!/bin/sh
            printf running > '\(started.path)'
            count=0
            while [ ! -e '\(releaseFile.path)' ] && [ "$count" -lt 400 ]; do
                /bin/sleep 0.05
                count=$((count + 1))
            done
            printf released > '\(released.path)'
            \(ending)
            """
            try Data(text.utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        }
        @MainActor func start(in model: GitStatusModel) {
            switch command { case .fetch: model.fetch(); case .push: model.push() }
        }
        func release() throws { try Data().write(to: releaseFile) }
    }
}

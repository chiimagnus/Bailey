import Foundation
import XCTest
@testable import Bailey

@MainActor
final class GitConcurrentProjectTests: XCTestCase {
    func testUnresolvedProjectDoesNotDisableTheRetryThatRediscoversItsRoot() {
        let model = GitStatusModel()
        XCTAssertTrue(model.rootPath.isEmpty)
        XCTAssertTrue(model.canRefresh)
    }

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
        XCTAssertTrue(model.remotes.isEmpty)
        XCTAssertNil(model.refsByName["refs/remotes/origin/fetched-during-switch"])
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

    func testTwoActualWindowsCannotRaceToOverwriteTheSameBranchUpstream() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("publisher")
        let first = fixture.folder.appendingPathComponent("first-endpoint.git")
        let second = fixture.folder.appendingPathComponent("second-endpoint.git")
        let heldAt = fixture.folder.appendingPathComponent("push-started")
        let release = fixture.folder.appendingPathComponent("push-release")
        for (name, endpoint) in [("first", first), ("second", second)] {
            _ = try fixture.git(["init", "--bare", "-q", "-b", "main", endpoint.path], in: root)
            _ = try fixture.git(["remote", "add", name, endpoint.path], in: root)
        }
        let hooks = fixture.folder.appendingPathComponent("hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let script = hooks.appendingPathComponent("pre-push")
        try """
            #!/bin/sh
            if [ "$1" = first ]; then
                : > '\(heldAt.path)'
                n=0
                while [ "$n" -lt 600 ]; do
                    [ ! -e '\(release.path)' ] || exit 0
                    /bin/sleep 0.05
                    n=$((n + 1))
                done
                exit 1
            fi
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        _ = try fixture.git(["config", "core.hooksPath", hooks.path], in: root)
        defer { try? Data().write(to: release) }

        let application = WorkspaceApplication(persistence: .transient)
        var firstWindow: WorkspaceWindowModel? = application.makeWindow()
        let secondWindow = application.makeWindow()
        defer { firstWindow?.windowClosed(); secondWindow.windowClosed() }
        func attach(_ window: WorkspaceWindowModel) {
            let project = Project(customDirectory: root.path, layout: window.dockLayout)
            window.projects = [project]
            window.selectedProjectID = project.id
        }
        attach(try XCTUnwrap(firstWindow))
        attach(secondWindow)
        var a = firstWindow?.git
        weak var formerModel = a
        let b = secondWindow.git
        try XCTUnwrap(firstWindow).syncGitStatus(XCTUnwrap(a))
        secondWindow.syncGitStatus(b)
        try await wait { a?.canUseCurrentReferences == true && b.canUseCurrentReferences
            && a?.isRefreshing == false && !b.isRefreshing }
        a?.publish(to: "first")
        try await wait { FileManager.default.fileExists(atPath: heldAt.path) }
        XCTAssertTrue(a?.isBusy == true)
        XCTAssertNil(b.operation, "The other window shows no private operation log")
        firstWindow?.windowClosed()
        firstWindow = nil
        a = nil
        XCTAssertNil(formerModel, "The command must not require its window to stay alive")
        XCTAssertTrue(b.isBusy, "The other window shares the same branch config and refs")
        b.publish(to: "second")
        XCTAssertTrue(b.isBusy, "The reservation must survive closing its owner")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.appendingPathComponent("refs/heads/main").path),
                       "A second publisher must not change the upstream while the first is held")
        try Data().write(to: release)
        try await wait { !b.isBusy && !b.isRefreshing && b.hasUpstream }
        XCTAssertEqual(try fixture.git(["config", "branch.main.remote"], in: root), "first")
        XCTAssertNil(b.operation)
        XCTAssertNil(b.lastError)
        b.publish(to: "second")
        try await wait { !b.isBusy && !b.isRefreshing && b.operation?.state == .succeeded }
        XCTAssertEqual(try fixture.git(["config", "branch.main.remote"], in: root), "second")
        b.sync(root: "")
    }

    func testSeparateWindowModelCanOperateAnIndependentRepository() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let first = try fixture.repository("first")
        let second = try fixture.repository("second")
        let held = try fixture.hold(.fetch, in: first)
        let application = WorkspaceApplication(persistence: .transient)
        let firstWindow = application.makeWindow()
        let secondWindow = application.makeWindow()
        defer { firstWindow.windowClosed(); secondWindow.windowClosed() }
        let projectA = Project(customDirectory: first.path, layout: firstWindow.dockLayout)
        let projectB = Project(customDirectory: second.path, layout: secondWindow.dockLayout)
        firstWindow.projects = [projectA]
        secondWindow.projects = [projectB]
        firstWindow.selectedProjectID = projectA.id
        secondWindow.selectedProjectID = projectB.id
        let a = firstWindow.git
        let b = secondWindow.git
        firstWindow.syncGitStatus(a)
        secondWindow.syncGitStatus(b)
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

    func testFetchPermitsStatusHistoryAndTagReadsButNotAnotherMutation() async throws {
        try await networkReadAccess(.fetch)
    }

    func testPushPermitsStatusHistoryAndTagReadsButNotAnotherMutation() async throws {
        try await networkReadAccess(.push)
    }

    private func networkReadAccess(_ command: HeldRemote.Command) async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("history")
        for index in 0..<35 {
            try Data("revision \(index)\n".utf8).write(to: root.appendingPathComponent("history.txt"))
            _ = try fixture.git(["add", "history.txt"], in: root)
            _ = try fixture.git(["commit", "-qm", "item \(index)", "-m", "body \(index)"], in: root)
        }
        _ = try fixture.git(["-c", "tag.gpgsign=false", "tag", "-a", "fixture", "-m", "saved tag"], in: root)
        let held = try fixture.hold(command, in: root)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.canUseCurrentHistory && !model.isRefreshing }
        XCTAssertTrue(model.hasMoreRecentCommits)
        let commit = try XCTUnwrap(model.recentCommits.first { $0.subject == "item 34" })
        let target = model.actionTarget()
        held.start(in: model)
        try await wait { held.hasStarted }

        // Fixed Git objects remain readable during a network transfer.
        let body = await model.readCommitMessage(for: commit, target: target)
        XCTAssertEqual(body, "body 34")
        model.loadHistoricalFiles(for: commit)
        try await wait { model.historicalFiles(for: commit) != nil }
        XCTAssertEqual(model.historicalFiles(for: commit)?.map(\.path), ["history.txt"])
        let tag = await model.tagDetails(named: "fixture", target: target)
        XCTAssertEqual(tag?.message, "saved tag")
        XCTAssertTrue(model.isBusy)

        try Data("new change\n".utf8).write(to: root.appendingPathComponent("during-network.txt"))
        model.refresh(kind: .indexOnly)
        XCTAssertTrue(model.loadMoreCommits(), "History paging must not wait for a network transfer")
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline && (!model.changedEntries.contains { $0.path == "during-network.txt" }
                                    || model.recentCommits.count <= 30 || model.isRefreshing) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(model.changedEntries.contains { $0.path == "during-network.txt" })
        XCTAssertGreaterThan(model.recentCommits.count, 30)
        XCTAssertTrue(model.isBusy)
        XCTAssertFalse(held.hasReleased)
        // Ref/index/worktree mutations remain serialized in this repository.
        model.stageAll()
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: root), "")
        try held.release()
        try await wait { held.hasReleased && !model.isBusy && !model.isRefreshing }
        XCTAssertTrue(model.changedEntries.contains { $0.path == "during-network.txt" })
        XCTAssertGreaterThan(model.recentCommits.count, 30)
        model.sync(root: "")
    }

    func testTagDetailsKeepTheSelectedObjectWhenItsRefMovesDuringTheRead() async throws {
        try await changedTagDuringRead(deleting: false)
    }

    func testTagDetailsKeepTheSelectedObjectWhenItsRefIsDeletedDuringTheRead() async throws {
        try await changedTagDuringRead(deleting: true)
    }

    private func changedTagDuringRead(deleting: Bool) async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("tag")
        let original = try fixture.git(["rev-parse", "HEAD"], in: root)
        _ = try fixture.git(["-c", "tag.gpgsign=false", "tag", "-a", "fixture", "-m", "original tag"], in: root)
        let object = try fixture.git(["rev-parse", "refs/tags/fixture"], in: root)
        _ = try fixture.git(["commit", "--allow-empty", "-qm", "new tip"], in: root)
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:tag-fixture")
        try await wait { model.canUseCurrentHistory && !model.isRefreshing }
        let target = model.actionTarget()
        await backend.suspendNextGitRequest()
        let reading = Task { await model.tagDetails(named: "fixture", target: target) }
        for _ in 0..<200 {
            if await backend.awaitingGit { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let suspended = await backend.awaitingGit
        XCTAssertTrue(suspended)
        if deleting {
            _ = try fixture.git(["tag", "-d", "fixture"], in: root)
        } else {
            _ = try fixture.git(["-c", "tag.gpgsign=false", "tag", "-f", "-a", "fixture", "-m", "new tag"], in: root)
        }
        await backend.releaseGitRequest()
        let details = await reading.value
        XCTAssertEqual(details?.objectOID, object)
        XCTAssertEqual(details?.message, "original tag")
        XCTAssertEqual(details?.commitOID, original,
                       "The annotation and peeled commit must come from the same captured object")
        XCTAssertNil(model.lastError)
        model.refresh()
        try await wait { !model.isRefreshing }
        if deleting {
            let missing = await model.tagDetails(named: "fixture", target: model.actionTarget())
            XCTAssertNil(missing)
        }
        model.sync(root: "")
    }

    func testFinishedFetchDiscardsAnIntermediateStatusReadBeforeFinalRefresh() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("snapshot")
        let held = try fixture.hold(.fetch, in: root)
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:snapshot-fixture")
        try await wait { model.canUseCurrentHistory && !model.isRefreshing }
        held.start(in: model)
        try await wait { held.hasStarted }
        await backend.suspendHistoryResponse()
        model.refresh()
        for _ in 0..<200 {
            if await backend.historyWaiting { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waiting = await backend.historyWaiting
        XCTAssertTrue(waiting)
        _ = try fixture.git(["commit", "--allow-empty", "-qm", "updated during fetch"], in: root)
        let finalOID = try fixture.git(["rev-parse", "HEAD"], in: root)
        try held.release()
        try await wait { !model.isBusy && !model.isRefreshing && model.headOID == finalOID }
        XCTAssertEqual(model.recentCommits.first?.hash, finalOID)
        await backend.releaseHistory()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.headOID, finalOID)
        XCTAssertEqual(model.recentCommits.first?.hash, finalOID)
        XCTAssertEqual(model.operation?.state, .succeeded)
        model.sync(root: "")
    }

    func testTagReadFailureDoesNotReplaceTheCommandReceipt() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("tag-error")
        _ = try fixture.git(["-c", "tag.gpgsign=false", "tag", "-a", "fixture", "-m", "annotation"], in: root)
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:tag-error")
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        model.createTag(named: "invalid tag", at: try fixture.git(["rev-parse", "HEAD"], in: root),
                        type: .lightweight, message: "", replacing: nil, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        let receipt = try XCTUnwrap(model.operation)
        let error = model.lastError
        await backend.setGitUnavailable(true)
        let details = await model.tagDetails(named: "fixture", target: model.actionTarget())
        XCTAssertNil(details)
        XCTAssertEqual(model.operation?.id, receipt.id)
        XCTAssertEqual(model.lastError, error)
        model.sync(root: "")
    }

    func testLateTagReadCannotOverwriteTheNextProjectError() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let first = try fixture.repository("tag-first")
        let second = try fixture.repository("tag-second")
        _ = try fixture.git(["-c", "tag.gpgsign=false", "tag", "-a", "fixture", "-m", "first annotation"], in: first)
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: first.path, backend: backend, scope: "ssh:tag-first")
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        await backend.suspendNextGitRequest()
        let target = model.actionTarget()
        let reading = Task { await model.tagDetails(named: "fixture", target: target) }
        for _ in 0..<200 {
            if await backend.awaitingGit { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let waiting = await backend.awaitingGit
        XCTAssertTrue(waiting)
        model.sync(root: second.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        model.createTag(named: "invalid tag", at: try fixture.git(["rev-parse", "HEAD"], in: second),
                        type: .lightweight, message: "", replacing: nil, target: model.actionTarget())
        try await wait { !model.isBusy && !model.isRefreshing }
        let receipt = try XCTUnwrap(model.operation)
        let error = model.lastError
        await backend.releaseGitRequest()
        let details = await reading.value
        XCTAssertNil(details)
        XCTAssertEqual(model.operation?.id, receipt.id)
        XCTAssertEqual(model.lastError, error)
        XCTAssertEqual(LocalPathScope.physicalPath(model.repoRoot), LocalPathScope.physicalPath(second.path))
        XCTAssertEqual(try fixture.git(["tag", "--list"], in: second), "")
        model.sync(root: "")
    }

    func testMixedPullAndPushDefersTheSameRepositorySnapshotUntilItFinishes() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("mixed-sync")
        let held = try fixture.hold(.fetch, in: root)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        model.syncChanges()
        try await wait { held.hasStarted }
        XCTAssertTrue(model.isBusy)
        XCTAssertFalse(model.canRefresh, "Pull can touch the index and worktree, unlike pure Fetch/Push")
        try Data("changed during pull\n".utf8).write(to: root.appendingPathComponent("during-mixed.txt"))
        model.refresh(kind: .indexOnly)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertFalse(model.changedEntries.contains { $0.path == "during-mixed.txt" })
        XCTAssertFalse(held.hasReleased)
        try held.release()
        try await wait { !model.isBusy && !model.isRefreshing && model.operation?.state == .succeeded }
        XCTAssertTrue(model.changedEntries.contains { $0.path == "during-mixed.txt" })
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: root), "")
        model.sync(root: "")
    }

    func testMalformedCommonDirectoryIdentityKeepsTheCachedRepositoryReadOnly() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("spaces and ' apostrophe")
        try Data("not staged\n".utf8).write(to: root.appendingPathComponent("untouched.txt"))
        let backend = DiscardRemoteWorkspaceFixture()
        let model = GitStatusModel()
        model.sync(root: root.path, backend: backend, scope: "ssh:malformed-identity")
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        let oldHead = try XCTUnwrap(model.headOID)
        await backend.corruptCommonDirectoryIdentity(true)
        model.refresh()
        try await wait { !model.isRefreshing && model.statusError != nil }
        XCTAssertEqual(model.headOID, oldHead)
        XCTAssertFalse(model.canUseCurrentStatus)
        model.stageAll()
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: root), "")
        await backend.corruptCommonDirectoryIdentity(false)
        model.refresh()
        try await wait { model.canUseCurrentStatus && !model.isRefreshing }
        model.stageAll()
        try await wait { !model.isBusy && !model.isRefreshing && !model.stagedEntries.isEmpty }
        XCTAssertEqual(try fixture.git(["diff", "--cached", "--name-only"], in: root), "untouched.txt")
        model.sync(root: "")
    }

    func testReplacingTheGitDirectoryCannotKeepTheOldOperationInTheSamePath() async throws {
        let fixture = try Repositories()
        defer { fixture.cleanUp() }
        let root = try fixture.repository("replaced")
        let held = try fixture.hold(.fetch, in: root)
        try held.prepare(failing: true)
        let model = GitStatusModel()
        model.sync(root: root.path)
        try await wait { model.canUseCurrentReferences && !model.isRefreshing }
        let originalHead = try XCTUnwrap(model.headOID)
        held.start(in: model)
        try await wait { held.hasStarted }
        let oldOperation = try XCTUnwrap(model.operation?.id)
        let metadata = root.appendingPathComponent(".git")
        let replacement = fixture.folder.appendingPathComponent("replacement.git")
        try FileManager.default.copyItem(at: metadata, to: replacement)
        try FileManager.default.moveItem(at: metadata, to: fixture.folder.appendingPathComponent("old.git"))
        try FileManager.default.moveItem(at: replacement, to: metadata)
        model.refresh()
        try await wait { !model.isBusy && !model.isRefreshing && model.canUseCurrentReferences }
        XCTAssertEqual(model.headOID, originalHead)
        XCTAssertFalse(held.hasReleased)
        XCTAssertNotEqual(model.operation?.id, oldOperation,
                          "The old operation must not remain attached to a replacement at the same path")

        try held.release()
        try await wait { held.hasReleased }
        model.refresh()
        try await wait { !model.isRefreshing && model.canUseCurrentReferences }
        XCTAssertNil(model.operation)
        XCTAssertNil(model.lastError)
        model.sync(root: "")
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() {
            guard Date() < deadline else { throw WorkspaceError.timedOut }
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

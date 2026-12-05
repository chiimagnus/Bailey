import Foundation
import XCTest
@testable import Bailey

@MainActor
final class GitWorkspaceSSHTests: XCTestCase {
    private func settle(_ model: GitStatusModel) async throws {
        let deadline = Date().addingTimeInterval(40)
        while !model.hasResolvedStatus || model.isBusy || model.isRefreshing {
            guard Date() < deadline else { throw WorkspaceError.timedOut }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(model.lastError, model.lastError ?? "")
    }

    func testAuthorizedWindowsCaseAliasesDoNotBypassAnInFlightRepositoryOperation() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Requires an authorized Git for Windows SSH fixture")
        }
        let socket = "/tmp/bailey-case-ssh-\(UUID().uuidString.prefix(12)).sock"
        let backend = SSHWorkspaceBackend(runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 25)
        let created = try await backend.run(argv: ["mktemp", "-d", "/tmp/bailey-git-case-XXXXXX"],
                                            cwd: nil, env: nil, stdin: nil, timeout: 25)
        let root = String(decoding: created.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard created.status == 0, (root as NSString).deletingLastPathComponent == "/tmp",
              (root as NSString).lastPathComponent.hasPrefix("bailey-git-case-") else {
            throw WorkspaceError.notFound
        }
        let repo = root + "/Repo With Space"
        let alias = root + "/REPO WITH SPACE"
        let model = GitStatusModel()

        func shell(_ script: String) async throws -> String {
            let result = try await backend.run(argv: ["sh", "-s"], cwd: root, env: nil,
                                               stdin: Data(script.utf8), timeout: 25)
            guard result.status == 0 else {
                throw NSError(domain: "BaileyWindowsGitFixture", code: Int(result.status),
                              userInfo: [NSLocalizedDescriptionKey: String(decoding: result.stderr, as: UTF8.self)])
            }
            return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        func git(_ args: [String], in path: String) async throws -> String {
            let response = await GitCommandExecution.run(args, in: path, timeout: 10, backend: backend)
            guard response.status == 0 else {
                throw NSError(domain: "BaileyWindowsGitFixture", code: Int(response.status),
                              userInfo: [NSLocalizedDescriptionKey: response.stderr])
            }
            return response.stdout.trimmingCharacters(in: .newlines)
        }

        func eventually(_ check: () async throws -> Bool) async throws {
            let end = Date().addingTimeInterval(15)
            while try await !check() {
                guard Date() < end else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        func cleanup() async {
            _ = try? await shell(": > release")
            model.sync(root: "")
            do { try await backend.delete(paths: [root]) }
            catch { XCTFail("Test-owned Windows Git fixture cleanup failed: \(error)") }
            _ = try? await Task.detached {
                try ProcessRemoteCommandRunner.launch(sshPath: "/usr/bin/ssh",
                    arguments: ["-S", socket, "-O", "exit", host], stdin: nil, timeout: 5)
            }.value
        }

        do {
            _ = try await shell("""
                set -eu
                git init -q -b main 'Repo With Space'
                git init -q --bare 'peer.git'
                cd 'Repo With Space'
                git config user.name 'Fixture Tester'
                git config user.email fixture@invalid
                git config commit.gpgsign false
                git config core.hooksPath /dev/null
                git commit --allow-empty -qm baseline
                git remote add origin ../peer.git
                git push -qu origin main
                mkdir .git/fixture-hooks
                printf '%s\n' '#!/bin/sh' ': > ../started' 'n=0' \\
                  'while [ ! -e ../release ] && [ "$n" -lt 900 ]; do sleep .1; n=$((n + 1)); done' \\
                  'test -e ../release' > .git/fixture-hooks/pre-push
                chmod +x .git/fixture-hooks/pre-push
                git config core.hooksPath .git/fixture-hooks
                git commit --allow-empty -qm 'held push'
                printf 'not staged\n' > candidate.txt
                """)
            let firstPath = try await git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: repo)
            let aliasPath = try await git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: alias)
            let both = try await shell("stat -L -c '%d:%i' -- 'Repo With Space/.git' 'REPO WITH SPACE/.git'")
                .split(separator: "\n")
            XCTAssertEqual(both.count, 2)
            XCTAssertEqual(both.first, both.last)
            XCTAssertNotEqual(firstPath, aliasPath, "Test precondition: Git reports both spellings")

            model.sync(root: repo, backend: backend, scope: "ssh:" + host)
            try await eventually { model.canUseCurrentReferences && !model.isRefreshing }
            model.push()
            try await eventually { try await backend.stat(path: root + "/started") != nil }
            XCTAssertTrue(model.isBusy)
            model.sync(root: alias, backend: backend, scope: "ssh:" + host)
            try await eventually { model.canUseCurrentReferences && !model.isRefreshing }
            let sameReservation = model.isBusy
            XCTAssertTrue(sameReservation, "The case alias is the same physical common directory")
            model.stageAll()
            if !sameReservation {
                try await eventually { !model.isBusy && !model.isRefreshing }
            }
            let staged = try await git(["diff", "--cached", "--name-only"], in: alias)
            XCTAssertTrue(staged.isEmpty, "An alias must not permit writes into the same real index")
            _ = try await shell(": > release")
            let pushed = try await git(["rev-parse", "HEAD"], in: repo)
            try await eventually { try await git(["rev-parse", "refs/remotes/origin/main"], in: repo) == pushed }
            try await eventually { !model.isBusy && !model.isRefreshing && model.canUseCurrentStatus }
            if sameReservation {
                model.stageAll()
                try await eventually { !model.isBusy && !model.isRefreshing }
                let stagedAfterRelease = try await git(["diff", "--cached", "--name-only"], in: alias)
                XCTAssertEqual(stagedAfterRelease, "candidate.txt")
            }
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    func testAuthorizedSSHWorktreeCreationAndRemovalPreservesBranch() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Set BAILEY_P4_TEST_SSH_HOST to an authorized dedicated SSH test host")
        }
        let socket = "/tmp/bailey-issue33-ssh-\(UUID().uuidString.prefix(8)).sock"
        let backend = SSHWorkspaceBackend(
            runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 25
        )
        let created = try await backend.run(
            argv: ["mktemp", "-d", "/tmp/bailey-issue33-XXXXXX"],
            cwd: nil, env: nil, stdin: nil, timeout: 25
        )
        XCTAssertEqual(created.status, 0, String(decoding: created.stderr, as: UTF8.self))
        let root = String(decoding: created.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard (root as NSString).deletingLastPathComponent == "/tmp",
              (root as NSString).lastPathComponent.hasPrefix("bailey-issue33-") else {
            throw WorkspaceError.notFound
        }
        let repo = root + "/repo"
        let linked = root + "/linked-with-space"
        func cleanup() async {
            do { try await backend.delete(paths: [root]) }
            catch { XCTFail("Could not remove test-owned SSH directory \(root): \(error)") }
            do {
                let stopped = try await Task.detached {
                    try ProcessRemoteCommandRunner.launch(
                        sshPath: "/usr/bin/ssh",
                        arguments: ["-S", socket, "-O", "exit", host], stdin: nil, timeout: 10
                    )
                }.value
                XCTAssertEqual(stopped.status, 0)
            } catch { XCTFail("Could not close test-owned SSH socket \(socket): \(error)") }
        }
        func git(_ args: [String]) async throws -> String {
            let result = await GitCommandExecution.run(
                args, in: repo, timeout: 25, backend: backend
            )
            guard result.status == 0 else {
                XCTFail(result.stderr)
                throw WorkspaceError.notFound
            }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            let setup = """
            set -eu
            git init -q -b main repo
            cd repo
            git config user.name 'Worktree SSH Test'
            git config user.email worktree-ssh@invalid
            git config commit.gpgsign false
            git config core.hooksPath /dev/null
            git commit --allow-empty -qm baseline
            git branch feature/worktree-ssh
            """
            let run = try await backend.run(
                argv: ["sh", "-s"], cwd: root, env: nil,
                stdin: Data(setup.utf8), timeout: 25
            )
            XCTAssertEqual(run.status, 0, String(decoding: run.stderr, as: UTF8.self))
            let oid = try await git(["rev-parse", "refs/heads/feature/worktree-ssh"])
            let model = GitStatusModel()
            model.sync(root: repo, backend: backend, scope: "ssh:" + host)
            try await settle(model)
            XCTAssertTrue(model.canCreateWorktree(for: "feature/worktree-ssh"))
            model.createWorktree(
                for: "feature/worktree-ssh", at: linked,
                expectedOID: oid, target: model.actionTarget()
            )
            try await settle(model)
            let remoteBranch = try await git(["-C", linked, "symbolic-ref", "HEAD"])
            XCTAssertEqual(remoteBranch, "refs/heads/feature/worktree-ssh")
            let location = try XCTUnwrap(model.worktreeLocations.first { $0.path == linked })
            XCTAssertFalse(location.isMain)
            XCTAssertEqual(model.graphCommits.first {
                $0.hash == oid && $0.worktree == nil
            }?.checkedOutWorktrees.count, 2)
            XCTAssertFalse(model.canCreateWorktree(for: "feature/worktree-ssh"))

            try await backend.write(
                path: linked + "/untracked.txt", data: Data("preserve".utf8)
            )
            model.removeWorktree(location, target: model.actionTarget())
            let deadline = Date().addingTimeInterval(40)
            while model.isBusy || model.isRefreshing {
                guard Date() < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(model.lastError, "Remote dirty Worktree must not be removed")
            let protectedBytes = try await backend.read(path: linked + "/untracked.txt", maxBytes: 32)
            XCTAssertEqual(protectedBytes, Data("preserve".utf8))
            model.dismissOperation()
            try await backend.delete(paths: [linked + "/untracked.txt"])
            model.refresh()
            try await settle(model)
            let clean = try XCTUnwrap(model.worktreeLocations.first { $0.path == linked })
            model.removeWorktree(clean, target: model.actionTarget())
            try await settle(model)
            let removed = try await backend.stat(path: linked)
            XCTAssertNil(removed)
            let persistedOID = try await git(["rev-parse", "refs/heads/feature/worktree-ssh"])
            XCTAssertEqual(persistedOID, oid)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    func testAuthorizedSSHRefArchiveBinaryResetStashCleanAndIgnorePersistOnWindows() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] else {
            throw XCTSkip("Set BAILEY_P4_TEST_SSH_HOST to an explicitly authorized dedicated SSH test host")
        }
        let socket = "/tmp/kp4-git-\(UUID().uuidString.prefix(8)).sock"
        let backend = SSHWorkspaceBackend(runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 25)
        let created = try await backend.run(argv: ["mktemp", "-d", "/tmp/bailey-p4-git-XXXXXX"],
                                            cwd: nil, env: nil, stdin: nil, timeout: 25)
        XCTAssertEqual(created.status, 0, String(decoding: created.stderr, as: UTF8.self))
        let root = String(decoding: created.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (root as NSString).deletingLastPathComponent == "/tmp",
              (root as NSString).lastPathComponent.hasPrefix("bailey-p4-git-") else {
            throw WorkspaceError.notFound
        }
        let repo = root + "/workspace"
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("bailey-p4-download-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        func cleanup() async {
            do { try await backend.delete(paths: [root]) }
            catch { XCTFail("Could not remove test-owned remote directory \(root): \(error)") }
            do {
                let stopped = try await Task.detached {
                    try ProcessRemoteCommandRunner.launch(sshPath: "/usr/bin/ssh",
                        arguments: ["-S", socket, "-O", "exit", host], stdin: nil, timeout: 10)
                }.value
                XCTAssertEqual(stopped.status, 0)
            } catch { XCTFail("Could not stop test-owned master \(socket): \(error)") }
        }
        func git(_ args: [String]) async throws -> String {
            let result = await GitCommandExecution.run(args, in: repo, timeout: 25, backend: backend)
            guard result.status == 0 else { XCTFail(result.stderr); throw WorkspaceError.notFound }
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            let setup = """
            set -eu
            git init --bare -q origin.git
            git init -q -b main workspace
            cd workspace
            git config user.name 'P4 SSH Git'
            git config user.email ssh-git@invalid
            git config commit.gpgsign false
            git config core.hooksPath /dev/null
            git config core.autocrlf false
            git remote add origin ../origin.git
            """
            let result = try await backend.run(argv: ["sh", "-s"], cwd: root, env: nil,
                                               stdin: Data(setup.utf8), timeout: 25)
            XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
            let historical = Data([0, 255, 13, 10, 128, 7])
            try await backend.write(path: repo + "/literal[1].bin", data: historical)
            _ = try await git(["add", "."])
            _ = try await git(["commit", "-qm", "historical binary"])
            let revision = try await git(["rev-parse", "HEAD"])
            _ = try await git(["branch", "export/history"])
            try await backend.write(path: repo + "/literal[1].bin", data: Data([22, 33, 44]))
            _ = try await git(["commit", "-qam", "new binary"])
            let head = try await git(["rev-parse", "HEAD"])
            let model = GitStatusModel()
            model.sync(root: repo, backend: backend, scope: "ssh:" + host)
            try await settle(model)
            XCTAssertEqual(model.repoRoot, repo)
            model.pushBranch("export/history", remotes: ["origin"], setUpstream: true,
                             mode: .normal, target: model.actionTarget())
            try await settle(model)
            let server = try await git(["ls-remote", "origin", "refs/heads/export/history"])
            XCTAssertTrue(server.hasPrefix(revision + "\t"))
            let destination = local.appendingPathComponent("download.zip")
            await model.createArchive(reference: "refs/heads/export/history", objectOID: revision,
                destination: destination, target: model.actionTarget())
            try await settle(model)
            XCTAssertTrue(try Data(contentsOf: destination).starts(with: Data("PK".utf8)))
            let extracted = try await LocalWorkspaceBackend.shared.run(
                argv: ["/usr/bin/unzip", "-p", destination.path, "literal[[]1].bin"],
                cwd: local.path, env: nil, stdin: nil, timeout: 10)
            XCTAssertEqual(extracted.status, 0, String(decoding: extracted.stderr, as: UTF8.self))
            XCTAssertEqual(extracted.stdout, historical, "Remote ZIP must contain selected Ref, not HEAD")
            let remote = try XCTUnwrap(model.remoteBranch(named: "origin/export/history"))
            model.deleteRemoteBranch(remote, target: model.actionTarget())
            try await settle(model)
            let remaining = try await git(["ls-remote", "origin", "refs/heads/export/history"])
            XCTAssertEqual(remaining, "")
            let commit = try XCTUnwrap(model.recentCommits.first { $0.hash == revision })
            model.loadHistoricalFiles(for: commit)
            let deadline = Date().addingTimeInterval(40)
            while model.historicalFiles(for: commit) == nil {
                guard Date() < deadline else { throw WorkspaceError.timedOut }
                try await Task.sleep(for: .milliseconds(20))
            }
            let captured = await model.historicalFileState("literal[1].bin", target: model.actionTarget())
            let state = try XCTUnwrap(captured)
            model.resetHistoricalFile("literal[1].bin", at: commit,
                target: model.actionTarget(), expectedFileState: state)
            try await settle(model)
            let worktree = try await backend.read(path: repo + "/literal[1].bin", maxBytes: 100)
            let index = await GitCommandExecution.runData(["show", ":literal[1].bin"],
                in: repo, timeout: 25, backend: backend)
            XCTAssertEqual(worktree, historical)
            XCTAssertEqual(index.status, 0, index.stderr)
            XCTAssertEqual(index.stdout, historical)
            let unchangedHead = try await git(["rev-parse", "HEAD"])
            XCTAssertEqual(unchangedHead, head)
            model.stash(message: "SSH selected stash", target: model.actionTarget())
            try await settle(model)
            let selected = try XCTUnwrap(model.stashes.first)
            XCTAssertTrue(selected.message.contains("SSH selected stash"))
            model.actOnStash(selected, action: .pop, reinstateIndex: true,
                             target: model.actionTarget())
            try await settle(model)
            XCTAssertTrue(model.stashes.isEmpty)
            let restored = try await backend.read(path: repo + "/literal[1].bin", maxBytes: 100)
            XCTAssertEqual(restored, historical)
            let restoredIndex = await GitCommandExecution.runData(["show", ":literal[1].bin"],
                in: repo, timeout: 25, backend: backend)
            XCTAssertEqual(restoredIndex.status, 0, restoredIndex.stderr)
            XCTAssertEqual(restoredIndex.stdout, historical)
            try await backend.createDirectory(path: repo + "/untracked-dir")
            try await backend.write(path: repo + "/untracked-dir/keep.txt", data: Data("keep".utf8))
            try await backend.write(path: repo + "/remove.txt", data: Data("remove".utf8))
            model.refresh()
            try await settle(model)
            model.cleanUntracked(includeDirectories: false, target: model.actionTarget())
            try await settle(model)
            let removed = try await backend.stat(path: repo + "/remove.txt")
            let kept = try await backend.stat(path: repo + "/untracked-dir/keep.txt")
            XCTAssertNil(removed)
            XCTAssertNotNil(kept)
            model.cleanUntracked(includeDirectories: true, target: model.actionTarget())
            try await settle(model)
            let removedDirectory = try await backend.stat(path: repo + "/untracked-dir")
            XCTAssertNil(removedDirectory)
            let project = Project(customDirectory: repo, sshHost: host, layout: .init())
            let context = project.panelContext
            try await project.ignoreGitPaths(["literal[2].txt"], isDirectory: false,
                repository: repo, context: context, isCurrent: { true })
            let rules = try await backend.read(path: repo + "/.gitignore", maxBytes: 1024)
            XCTAssertEqual(String(decoding: rules, as: UTF8.self), "/literal\\[2\\].txt\n")
            let ignored = try await git(["check-ignore", "--no-index", "--", "literal[2].txt"])
            XCTAssertEqual(ignored, "literal[2].txt")
            guard case .file(let file) = project.selectedTab?.content else {
                XCTFail("SSH Ignore must use an ordinary FileTab")
                throw WorkspaceError.notFound
            }
            XCTAssertFalse(file.isDirty)
            XCTAssertEqual(file.workspaceIdentity, "ssh:" + host)

            try await backend.write(path: repo + "/.gitignore", data: Data("external-remote-rule\n".utf8))
            try await project.ignoreGitPaths(["new-remote.txt"], isDirectory: false,
                repository: repo, context: context, isCurrent: { true })
            let refreshed = try await backend.read(path: repo + "/.gitignore", maxBytes: 1024)
            XCTAssertEqual(String(decoding: refreshed, as: UTF8.self),
                           "external-remote-rule\n/new-remote.txt\n")
            XCTAssertFalse(file.isDirty)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}

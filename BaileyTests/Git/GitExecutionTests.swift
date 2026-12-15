import Darwin
import Foundation
import XCTest
@testable import Bailey

private actor GitBackendFixture: WorkspaceBackend {
    var result = WorkspaceRunResult(status: 7, stdout: Data([0, 255, 10]), stderr: Data("remote error".utf8))
    var failure: WorkspaceError?
    private(set) var arguments: [String] = []
    private(set) var directory: String?
    private(set) var environment: [String: String]?
    private(set) var input: Data?
    private(set) var deadline: TimeInterval?

    func configure(failure: WorkspaceError?) { self.failure = failure }
    func configure(result: WorkspaceRunResult) { self.result = result }
    func run(argv: [String], cwd: String?, env: [String: String]?, stdin: Data?, timeout: TimeInterval?) async throws -> WorkspaceRunResult {
        arguments = argv
        directory = cwd
        environment = env
        input = stdin
        deadline = timeout
        if let failure { throw failure }
        return result
    }
    func list(directory: String) async throws -> [WorkspaceEntry] { [] }
    func stat(path: String) async throws -> WorkspaceStat? { nil }
    func readSymlinkDestination(path: String) async throws -> String? { nil }
    func read(path: String, maxBytes: Int) async throws -> Data { Data() }
    func write(path: String, data: Data) async throws {}
    func write(path: String, data: Data, ifUnchanged version: WorkspaceFileVersion) async throws {
        guard version.matches(Data()) else { throw WorkspaceError.changedExternally }
    }
    func createFile(path: String) async throws {}
    func createDirectory(path: String) async throws {}
    func copy(from: String, to: String) async throws { throw WorkspaceError.notFound }
    func rename(from: String, to: String) async throws {}
    func delete(paths: [String]) async throws {}
}

final class GitExecutionTests: XCTestCase {
    func testHostGitConfigurationIsIsolatedAndExplicitFixtureOverridesStillWork() throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = GitCommandExecution.run([
            "-c", "alias.bailey-fixture-environment=!printf '%s:%s' \"$GIT_CONFIG_GLOBAL\" \"$GIT_CONFIG_NOSYSTEM\"",
            "bailey-fixture-environment",
        ], in: directory.path)
        XCTAssertEqual(environment.status, 0, environment.stderr)
        XCTAssertTrue(environment.stdout == "/dev/null:1",
                      "Host Git must not inherit the user's global/system configuration")

        // The Makefile's ordinary host run uses an isolated zsh login profile.
        // Explicit caller profiles and Xcode IDE runs retain their own shell configuration.
        if ProcessInfo.processInfo.environment["BAILEY_TEST_SHELL_PROFILE"] == "1",
           LocalWorkspaceBackend.loginShell == "/bin/zsh" {
            let developer = try XCTUnwrap(ProcessInfo.processInfo.environment["DEVELOPER_DIR"])
            let login = GitCommandExecution.loadLoginEnvironment()
            XCTAssertEqual(login.status, 0, login.stderr)
            // A Git alias prepends Git's own libexec directory to PATH; resolve
            // before launching Git, just as the production env launcher does.
            let resolved = try LocalWorkspaceBackend.runSync(
                argv: ["/bin/sh", "-c", "command -v git"], cwd: directory.path,
                env: login.values, stdin: nil, timeout: 5
            )
            XCTAssertEqual(resolved.status, 0, String(decoding: resolved.stderr, as: UTF8.self))
            XCTAssertEqual(String(decoding: resolved.stdout, as: UTF8.self)
                .trimmingCharacters(in: .newlines), developer + "/usr/bin/git")
        }

        let fixtureConfig = directory.appendingPathComponent("test-global.gitconfig")
        try "[bailey-fixture]\n\tmarker = explicit\n".write(to: fixtureConfig, atomically: true, encoding: .utf8)
        let override = ["GIT_CONFIG_GLOBAL": fixtureConfig.path]
        let defaultResult = GitCommandExecution.run(["config", "--get", "bailey-fixture.marker"], in: directory.path)
        XCTAssertEqual(defaultResult.status, 1)
        let explicit = GitCommandExecution.runData(["config", "--get", "bailey-fixture.marker"],
                                                  in: directory.path, environment: override)
        XCTAssertEqual(explicit.status, 0, explicit.stderr)
        XCTAssertEqual(explicit.stdout, Data("explicit\n".utf8))
        XCTAssertEqual(GitCommandExecution.run(["config", "--local", "bailey-fixture.marker", "repository"],
                                               in: directory.path).status, 0)
        let local = GitCommandExecution.runData(["config", "--get", "bailey-fixture.marker"],
                                               in: directory.path, environment: override)
        XCTAssertEqual(local.stdout, Data("repository\n".utf8))
    }

    func testSquashCommitAuthorEnvironmentAndStdinReachRemoteBackend() async {
        let backend = GitBackendFixture()
        let message = Data("中文标题\n\n提交正文\n".utf8)
        await backend.configure(result: WorkspaceRunResult(
            status: 0, stdout: Data("abc\n".utf8), stderr: Data()
        ))
        let result = await GitCommandExecution.runData(
            ["commit-tree", "abc", "-F", "-"], in: "/synthetic/repo",
            stdin: message, environment: [
                "GIT_AUTHOR_NAME": "作者",
                "GIT_AUTHOR_EMAIL": "author@example.invalid",
                "GIT_AUTHOR_DATE": "2020-01-02T03:04:05+00:00",
                "GIT_OPTIONAL_LOCKS": "1",
                "GIT_TERMINAL_PROMPT": "1",
                "LC_ALL": "en_US.UTF-8",
            ], backend: backend
        )
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, Data("abc\n".utf8))
        let args = await backend.arguments
        XCTAssertEqual(args, ["git", "commit-tree", "abc", "-F", "-"])
        let forwarded = await backend.environment
        XCTAssertEqual(forwarded?["GIT_AUTHOR_NAME"], "作者")
        XCTAssertEqual(forwarded?["GIT_AUTHOR_EMAIL"], "author@example.invalid")
        XCTAssertEqual(forwarded?["GIT_AUTHOR_DATE"], "2020-01-02T03:04:05+00:00")
        XCTAssertEqual(forwarded?["GIT_OPTIONAL_LOCKS"], "0")
        XCTAssertEqual(forwarded?["GIT_TERMINAL_PROMPT"], "0")
        XCTAssertEqual(forwarded?["LC_ALL"], "C")
        let input = await backend.input
        XCTAssertEqual(input, message)
    }

    func testFirstLoginEnvironmentLoadCannotCacheCancelledRequest() async {
        let result = await Task.detached(priority: .utility) {
            withUnsafeCurrentTask { $0?.cancel() }
            return GitCommandExecution.loadLoginEnvironment()
        }.value
        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertFalse((result.values["PATH"] ?? "").isEmpty)
    }

    func testGitObjectReadPhaseLatencyAndBatchCompleteness() async throws {
        for lineCount in [1_000, 24_000] {
            let directory = try makeRepository()
            defer { try? FileManager.default.removeItem(at: directory) }
            let name = "object-cost.swift"
            let bytes = Data((0..<lineCount).map { "let row\($0) = \($0)\n" }.joined().utf8)
            try bytes.write(to: directory.appendingPathComponent(name))
            XCTAssertEqual(GitCommandExecution.run(["add", "--", name], in: directory.path).status, 0)
            XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "baseline"], in: directory.path).status, 0)
            let selected = GitCommandExecution.run(["rev-parse", "HEAD:" + name], in: directory.path)
            XCTAssertEqual(selected.status, 0, selected.stderr)
            let oid = selected.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            var durations: [String: [Double]] = [:]
            for _ in 0..<30 {
                for (phase, arguments) in [
                    ("metadata", ["--no-literal-pathspecs", "ls-files", "--stage", "-z", "--",
                     ":(literal)" + name, ":(exclude,literal)" + name + "/"]),
                    ("size", ["cat-file", "-s", oid]),
                    ("blob", ["cat-file", "blob", oid])
                ] {
                    let start = CFAbsoluteTimeGetCurrent()
                    let result = GitCommandExecution.runData(arguments, in: directory.path)
                    durations[phase, default: []].append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                    XCTAssertEqual(result.status, 0, result.stderr)
                    if phase == "blob" { XCTAssertEqual(result.stdout, bytes) }
                    if phase == "size" {
                        XCTAssertEqual(Int(String(decoding: result.stdout, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)), bytes.count)
                    }
                }
                let start = CFAbsoluteTimeGetCurrent()
                let result = try await LocalWorkspaceBackend.shared.run(
                    argv: ["/usr/bin/env", "git", "cat-file", "--batch"], cwd: directory.path,
                    env: ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"],
                    stdin: Data((oid + "\n").utf8), timeout: 10)
                durations["batchViaBackend", default: []].append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
                XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
                let header = Data("\(oid) blob \(bytes.count)\n".utf8)
                XCTAssertEqual(result.stdout, header + bytes + Data([10]))
            }
            for phase in durations.keys.sorted() {
                let samples = try XCTUnwrap(durations[phase]).sorted()
                print("AUDIT_GIT_OBJECT_PHASE rows=\(lineCount) phase=\(phase) samples=30 median=\(samples[15]) p95=\(samples[28]) worst=\(samples[29])")
            }
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(name)), bytes)
        }
    }

    func testConcurrentShortLivedGitCommandsReturnTheirCompleteOutput() async throws {
        let root = try makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "short-lived-output.swift"
        let contents = Data("let answer = 42\n".utf8)
        try contents.write(to: root.appendingPathComponent(name))
        let expected = Data((name + "\0filter\0unspecified\0").utf8)
        let args = ["--literal-pathspecs", "check-attr", "-z", "filter", "--", name]
        await withTaskGroup(of: [String].self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var failures: [String] = []
                    for iteration in 0..<64 {
                        let result = await GitCommandExecution.runData(
                            args, in: root.path, timeout: 10,
                            stdoutLimit: 4096, backend: LocalWorkspaceBackend.shared
                        )
                        if result.status != 0 || result.stdout != expected || !result.stderr.isEmpty {
                            failures.append("worker=\(worker) iteration=\(iteration) "
                                + "status=\(result.status) stdoutBytes=\(result.stdout.count) "
                                + "stderr=\(result.stderr)")
                        }
                    }
                    return failures
                }
            }
            for await failures in group {
                XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
            }
        }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), contents)
    }

    func testConcurrentRepositoryDiscoveryAlwaysReturnsItsActualRoot() async throws {
        let roots = try [makeRepository(), makeRepository()]
        defer { for root in roots { try? FileManager.default.removeItem(at: root) } }
        await withTaskGroup(of: [String].self) { group in
            for worker in 0..<8 {
                group.addTask {
                    var errors: [String] = []
                    for iteration in 0..<32 {
                        let root = roots[(worker + iteration) % roots.count]
                        let result = await GitCommandExecution.run(
                            ["rev-parse", "--show-toplevel"], in: root.path,
                            backend: LocalWorkspaceBackend.shared
                        )
                        let discovered = URL(fileURLWithPath: result.stdout.trimmingCharacters(in: .newlines))
                            .resolvingSymlinksInPath().path
                        if result.status != 0 || discovered != root.resolvingSymlinksInPath().path {
                            errors.append("\(root.lastPathComponent): \(result.status), stdout=\(result.stdout.debugDescription), stderr=\(result.stderr)")
                        }
                    }
                    return errors
                }
            }
            for await errors in group {
                XCTAssertTrue(errors.isEmpty, errors.joined(separator: "\n"))
            }
        }
    }

    func testInterleavedStagedMetadataCanDescribeNoCoherentGitSnapshot() throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "staged-snapshot.txt"
        let path = directory.appendingPathComponent(name)
        try Data("before\n".utf8).write(to: path)
        func git(_ arguments: [String]) -> (status: Int32, stdout: String, stderr: String) {
            GitCommandExecution.run(arguments, in: directory.path)
        }
        XCTAssertEqual(git(["add", "--", name]).status, 0)
        XCTAssertEqual(git(["commit", "-qm", "before"]).status, 0)
        let beforeHead = git(["rev-parse", "HEAD"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try Data("after\n".utf8).write(to: path)
        XCTAssertEqual(git(["add", "--", name]).status, 0)
        XCTAssertEqual(git(["commit", "-qm", "after"]).status, 0)
        let afterHead = git(["rev-parse", "HEAD"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(git(["reset", "--hard", beforeHead]).status, 0)
        XCTAssertEqual(git(["diff", "--cached", "--quiet"]).status, 0)

        // These are the two independent metadata calls made by a Staged Diff.
        let tree = GitCommandExecution.runData(
            ["--literal-pathspecs", "ls-tree", "-z", "--full-tree", "HEAD", "--", name],
            in: directory.path)
        XCTAssertEqual(tree.status, 0)
        XCTAssertEqual(git(["reset", "--hard", afterHead]).status, 0)
        let index = GitCommandExecution.runData(
            ["--no-literal-pathspecs", "ls-files", "--stage", "-z", "--",
                     ":(literal)" + name, ":(exclude,literal)" + name + "/"],
            in: directory.path)
        XCTAssertEqual(index.status, 0)
        XCTAssertEqual(git(["diff", "--cached", "--quiet"]).status, 0)

        let treeRecord = String(decoding: tree.stdout.dropLast(), as: UTF8.self)
        let indexRecord = String(decoding: index.stdout.dropLast(), as: UTF8.self)
        let treeOID = try XCTUnwrap(treeRecord.split(separator: "\t").first?.split(separator: " ").last)
        let indexOID = try XCTUnwrap(indexRecord.split(separator: "\t").first?.split(separator: " ").dropLast().last)
        XCTAssertNotEqual(treeOID, indexOID)
        let oldBlob = GitCommandExecution.runData(["cat-file", "blob", String(treeOID)], in: directory.path)
        let newBlob = GitCommandExecution.runData(["cat-file", "blob", String(indexOID)], in: directory.path)
        XCTAssertEqual(oldBlob.stdout, Data("before\n".utf8))
        XCTAssertEqual(newBlob.stdout, Data("after\n".utf8))
        XCTAssertNotEqual(oldBlob.stdout, newBlob.stdout)
        XCTAssertEqual(try Data(contentsOf: path), Data("after\n".utf8))
        print("AUDIT_GIT_STAGED_CROSS_SNAPSHOT heads=2 stages=2 bothClean=true hybridDiff=true")
    }

    private func makeRepository() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try initializeGitFixture(in: directory, name: "Execution Test", email: "test@invalid",
                                 hooksPath: "/dev/null", initArguments: [])
        return directory
    }

    func testLiteralPathsBinaryDataLimitsAndEnvironment() throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "space 'quote'; $(touch SHOULD_NOT_EXIST).bin"
        let binary = Data([0, 255, 1, 10])
        try binary.write(to: directory.appendingPathComponent(name))
        let large = Data(repeating: 65, count: 256 * 1024)
        try large.write(to: directory.appendingPathComponent("large.txt"))
        try Data("text\n".utf8).write(to: directory.appendingPathComponent("text.txt"))
        XCTAssertEqual(GitCommandExecution.run(["--literal-pathspecs", "add", "--", name, "large.txt", "text.txt"], in: directory.path).status, 0)
        XCTAssertEqual(GitCommandExecution.run(["commit", "-qm", "fixture"], in: directory.path).status, 0)

        let bytes = GitCommandExecution.runData(["cat-file", "blob", "HEAD:" + name], in: directory.path)
        XCTAssertEqual(bytes.status, 0)
        XCTAssertEqual(bytes.stdout, binary)
        let limited = GitCommandExecution.runData(["cat-file", "blob", "HEAD:large.txt"], in: directory.path, stdoutLimit: 5)
        XCTAssertEqual(limited.status, -3, "Truncated stdout cannot be a successful Git object")
        XCTAssertLessThanOrEqual(limited.stdout.count, 5)
        XCTAssertEqual(limited.stderr, String(localized: "Git output exceeded the allowed size.", table: "Git"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("SHOULD_NOT_EXIST").path))

        let channels = GitCommandExecution.run(["-c", "alias.channels=!printf out; printf err >&2; exit 7", "channels"], in: directory.path)
        XCTAssertEqual(channels.status, 7)
        XCTAssertEqual(channels.stdout, "out")
        XCTAssertEqual(channels.stderr, "err")
        let environment = GitCommandExecution.run(["-c", "alias.environment=!printf '%s:%s:%s' \"$GIT_OPTIONAL_LOCKS\" \"$GIT_TERMINAL_PROMPT\" \"$LC_ALL\"", "environment"], in: directory.path)
        XCTAssertEqual(environment.stdout, "0:0:C")
    }

    func testCancelActuallyStopsInFlightLocalWorkspaceAndGitCommands() async throws {
        let started = Date()
        let workspace = Task.detached(priority: .utility) {
            try await LocalWorkspaceBackend.shared.runLimited(
                argv: ["/bin/sleep", "8"], cwd: nil, env: nil, stdin: nil,
                timeout: 4, stdoutLimit: 32, stderrLimit: 32
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        workspace.cancel()
        do {
            _ = try await workspace.value
            XCTFail("Cancelled workspace command must throw cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Cancellation must not become a timeout: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1,
                          "Cancellation must release the actual process within one second")

        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gitStarted = Date()
        let git = Task.detached(priority: .utility) {
            await GitCommandExecution.runData(
                ["-c", "alias.pause=!exec /bin/sleep 8", "pause"],
                in: directory.path, timeout: 4, stdoutLimit: 32,
                backend: LocalWorkspaceBackend.shared
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        git.cancel()
        let response = await git.value
        XCTAssertEqual(response.status, -4, "Cancelled Git must not report a timeout or success")
        XCTAssertLessThan(Date().timeIntervalSince(gitStarted), 1)
    }

    func testCancellingLocalProcessReapsItsExactPID() async throws {
        let repository = try makeRepository()
        defer { try? FileManager.default.removeItem(at: repository) }
        let pidURL = repository.appendingPathComponent("cancelled-local.pid")
        let path = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let child = Task.detached(priority: .utility) {
            try await LocalWorkspaceBackend.shared.runLimited(
                argv: ["/bin/sh", "-c", "echo $$ > \(path); exec /bin/sleep 8"],
                cwd: repository.path, env: nil, stdin: nil, timeout: 5,
                stdoutLimit: 128, stderrLimit: 128
            )
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidURL.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pidText = try String(contentsOf: pidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText))
        XCTAssertEqual(Darwin.kill(pid, 0), 0)
        child.cancel()
        do {
            _ = try await child.value
            XCTFail("Cancelled child must not succeed")
        } catch is CancellationError {
        }
        var exited = false
        for _ in 0..<50 {
            if Darwin.kill(pid, 0) == -1 && errno == ESRCH { exited = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(exited, "The owned PID must be reaped; cancelling its Task is insufficient")
    }

    func testCompletedLocalCommandFailsPromptlyWhenDescendantHoldsUnwrittenInput() async throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidURL = directory.appendingPathComponent("unread-input.pid")
        let escaped = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        defer {
            if let text = try? String(contentsOf: pidURL, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = Darwin.kill(pid, SIGTERM)
            }
        }
        let started = Date()
        do {
            _ = try await LocalWorkspaceBackend.shared.runLimited(
                argv: ["/bin/sh", "-c",
                       "exec 3<&0; /bin/sleep 4 0<&3 >/dev/null 2>&1 & echo $! > \(escaped); exit 0"],
                cwd: directory.path, env: nil,
                stdin: Data(repeating: 0x61, count: 2 * 1024 * 1024), timeout: 2,
                stdoutLimit: 128, stderrLimit: 128
            )
            XCTFail("A child cannot report success without consuming the requested stdin")
        } catch {
            XCTAssertEqual((error as NSError).domain, NSPOSIXErrorDomain)
            XCTAssertEqual((error as NSError).code, Int(EPIPE))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCancelInterruptsStdinWriterWhenChildExitsButDescendantHoldsInput() async throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidURL = directory.appendingPathComponent("inherited-stdin.pid")
        let escaped = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let started = Date()
        let task = Task.detached(priority: .utility) {
            try await LocalWorkspaceBackend.shared.runLimited(
                argv: ["/bin/sh", "-c",
                       "exec 3<&0; /bin/sleep 4 0<&3 >/dev/null 2>&1 & echo $! > \(escaped); /bin/sleep 0.5; exit 0"],
                cwd: directory.path, env: nil,
                stdin: Data(repeating: 0x61, count: 2 * 1024 * 1024), timeout: 3,
                stdoutLimit: 128, stderrLimit: 128
            )
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidURL.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if Darwin.kill(pid, 0) == 0 { _ = Darwin.kill(pid, SIGTERM) } }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation must not wait for an inherited stdin pipe")
        } catch is CancellationError {
        } catch {
            XCTFail("Cancelled stdin writer returned the wrong error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1,
                          "The input writer must stop with its owning process request")
    }

    func testCompletedLocalCommandDoesNotWaitForInheritedOutputPipes() async throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidURL = directory.appendingPathComponent("output-descendant.pid")
        let escaped = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        defer {
            if let text = try? String(contentsOf: pidURL, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = Darwin.kill(pid, SIGTERM)
            }
        }
        let started = Date()
        let output = try await LocalWorkspaceBackend.shared.runLimited(
            argv: ["/bin/sh", "-c",
                   "/bin/sleep 4 & echo $! > \(escaped); printf out; printf err >&2"],
            cwd: directory.path, env: nil, stdin: nil, timeout: 2,
            stdoutLimit: 3, stderrLimit: 3
        )
        XCTAssertEqual(output.status, 0)
        XCTAssertEqual(output.stdout, Data("out".utf8))
        XCTAssertEqual(output.stderr, Data("err".utf8))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1,
                          "A descendant's inherited output pipes cannot extend the completed command")
    }

    func testExactGitStdoutBudgetAndLocalWorkspacePipeBoundary() async throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let args = ["-c", "alias.bytes=!printf 12345", "bytes"]
        let exact = GitCommandExecution.runData(args, in: directory.path, stdoutLimit: 5)
        XCTAssertEqual(exact.status, 0, exact.stderr)
        XCTAssertEqual(exact.stdout, Data("12345".utf8))
        for limit in [0, 4] {
            let exceeded = GitCommandExecution.runData(args, in: directory.path, stdoutLimit: limit)
            XCTAssertEqual(exceeded.status, -3)
            XCTAssertLessThanOrEqual(exceeded.stdout.count, limit)
            XCTAssertEqual(exceeded.stderr, String(localized: "Git output exceeded the allowed size.", table: "Git"))
        }
        let stdout = try await LocalWorkspaceBackend.shared.runLimited(
            argv: ["/bin/sh", "-c", "printf out; printf err >&2"],
            cwd: nil, env: nil, stdin: nil, timeout: 2,
            stdoutLimit: 3, stderrLimit: 3
        )
        XCTAssertEqual(stdout.status, 0)
        XCTAssertEqual(stdout.stdout, Data("out".utf8))
        XCTAssertEqual(stdout.stderr, Data("err".utf8))
        for (outLimit, errLimit) in [(2, 3), (3, 2)] {
            do {
                _ = try await LocalWorkspaceBackend.shared.runLimited(
                    argv: ["/bin/sh", "-c", "printf out; printf err >&2"],
                    cwd: nil, env: nil, stdin: nil, timeout: 2,
                    stdoutLimit: outLimit, stderrLimit: errLimit
                )
                XCTFail("Output over the exact boundary must fail")
            } catch WorkspaceError.tooLarge {
            }
        }
    }

    func testNativeGitBatchReceiverChecksFiveMiBBoundaryBeforeAllocating() async throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let maxBytes = 5 * 1024 * 1024
        for count in [maxBytes, maxBytes + 1] {
            let data = Data(repeating: 0x41, count: count)
            let name = "batch-\(count).txt"
            try data.write(to: directory.appendingPathComponent(name))
            let hashed = GitCommandExecution.run(["hash-object", "-w", "--", name], in: directory.path)
            XCTAssertEqual(hashed.status, 0, hashed.stderr)
            let oid = hashed.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(oid.count, 40)
            let budget = maxBytes + Data("\(oid) blob \(maxBytes)\n".utf8).count + 1
            let batch = await GitCommandExecution.runData(
                ["cat-file", "--batch"], in: directory.path, timeout: 10,
                stdoutLimit: budget, stdin: Data((oid + "\n").utf8),
                backend: LocalWorkspaceBackend.shared
            )
            if count == maxBytes {
                XCTAssertEqual(batch.status, 0, batch.stderr)
                XCTAssertEqual(batch.stdout, Data("\(oid) blob \(count)\n".utf8) + data + Data([10]))
            } else {
                XCTAssertEqual(batch.status, -3, "One byte beyond the pipe budget must fail")
                XCTAssertLessThanOrEqual(batch.stdout.count, budget)
            }
        }
    }

    func testLocalBoundedGitReaderEndsEndlessStdoutAndStderr() throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (alias, stream) in [
            ("streamout", "printf 0123456789"),
            ("streamerr", "printf 0123456789 >&2"),
        ] {
            let started = Date()
            let result = GitCommandExecution.runData(
                ["-c", "alias.\(alias)=!while :; do \(stream); done", alias],
                in: directory.path, timeout: 3, stdoutLimit: 512
            )
            XCTAssertEqual(result.status, -3, "Limit violations must stop Git, not time out")
            XCTAssertLessThanOrEqual(result.stdout.count, 512)
            XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        }
    }

    func testLocalBackendHashStdinLatencyAndSnapshot() async throws {
        let root = try makeRepository()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "latency.swift"
        let content = Data((0..<24_000).map { "let value\($0) = \($0)\n" }.joined().utf8)
        try content.write(to: root.appendingPathComponent(name))
        let expected = GitCommandExecution.run(["hash-object", "--", name], in: root.path)
        XCTAssertEqual(expected.status, 0)
        let backend = LocalWorkspaceBackend.shared
        var times: [Double] = []
        for _ in 0..<17 {
            let start = CFAbsoluteTimeGetCurrent()
            let result = try await backend.run(
                argv: ["/usr/bin/env", "GIT_OPTIONAL_LOCKS=0", "GIT_TERMINAL_PROMPT=0",
                       "LC_ALL=C", "git", "hash-object", "--path=" + name, "--stdin"],
                cwd: root.path, env: nil, stdin: content, timeout: 60
            )
            times.append((CFAbsoluteTimeGetCurrent() - start) * 1_000)
            XCTAssertEqual(result.status, 0)
            XCTAssertEqual(String(data: result.stdout, encoding: .utf8), expected.stdout)
        }
        times.sort()
        print("AUDIT_GIT_BACKEND_HASH_STDIN rows=24000 medianMs=\(times[8]) p95Ms=\(times[15])")
    }

    func testTimeoutReturnsPartialOutputWithoutHanging() throws {
        let directory = try makeRepository()
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = Date()
        let result = GitCommandExecution.run(
            ["-c", "alias.pause=!printf partial; printf warning >&2; exec /bin/sleep 5", "pause"],
            in: directory.path,
            timeout: 0.5
        )
        XCTAssertEqual(result.status, -2)
        XCTAssertEqual(result.stdout, "partial")
        XCTAssertTrue(result.stderr.contains("warning"))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testRemoteOutputLimitNeverReturnsPartialSuccess() async {
        let backend = GitBackendFixture()
        let payload = Data(repeating: 65, count: 8 * 1_024 * 1_024)
        let errorOutput = Data(repeating: 66, count: 1_024 * 1_024)
        await backend.configure(result: WorkspaceRunResult(
            status: 7, stdout: payload, stderr: errorOutput
        ))
        let limit = 1_024
        let result = await GitCommandExecution.runData(
            ["cat-file", "blob", "012345"], in: "/repo", stdoutLimit: limit,
            backend: backend
        )
        XCTAssertEqual(result.status, -3)
        XCTAssertLessThanOrEqual(result.stdout.count, limit)
        XCTAssertEqual(result.stderr, String(localized: "Git output exceeded the allowed size.", table: "Git"))
    }

    func testStringCommandForwardsReadOnlyObjectPolicyToTheRemoteBackend() async {
        let backend = GitBackendFixture()
        _ = await GitCommandExecution.run(
            ["status", "-z"], in: "/repo", environment: ["GIT_NO_LAZY_FETCH": "1"], backend: backend
        )
        let environment = await backend.environment
        XCTAssertEqual(environment?["GIT_NO_LAZY_FETCH"], "1")
        XCTAssertEqual(environment?["GIT_OPTIONAL_LOCKS"], "0")
    }

    func testRemoteBackendMapping() async {
        let backend = GitBackendFixture()
        let result = await GitCommandExecution.runData(["status", "-z"], in: "/repo", timeout: 3, backend: backend)
        XCTAssertEqual(result.status, 7)
        XCTAssertEqual(result.stdout, Data([0, 255, 10]))
        XCTAssertEqual(result.stderr, "remote error")
        let captured = await (backend.arguments, backend.directory, backend.environment, backend.deadline)
        XCTAssertEqual(captured.0, ["git", "status", "-z"])
        XCTAssertEqual(captured.1, "/repo")
        XCTAssertEqual(captured.2, ["GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"])
        XCTAssertEqual(captured.3, 3)

        await backend.configure(failure: .timedOut)
        let timeout = await GitCommandExecution.runData(["status"], in: "/repo", backend: backend)
        XCTAssertEqual(timeout.status, -2)
        await backend.configure(failure: .notFound)
        let missing = await GitCommandExecution.run(["status"], in: "/repo", backend: backend)
        XCTAssertEqual(missing.status, -1)
    }

    func testLoginShellEnvironmentValidation() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        var environment = ProcessInfo.processInfo.environment
        environment["ZDOTDIR"] = fixture.path
        environment["BAILEY_TEST_VALUE"] = "fixture"
        try "export PATH='/usr/bin:/bin:/usr/sbin:/sbin'\nexport BAILEY_FROM_LOGIN=ok\n".write(
            to: fixture.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8
        )
        let loaded = GitCommandExecution.loadLoginEnvironment(shell: "/bin/zsh", environment: environment, timeout: 2)
        XCTAssertEqual(loaded.status, 0, loaded.stderr)
        XCTAssertEqual(loaded.values["BAILEY_FROM_LOGIN"], "ok")
        XCTAssertNotNil(loaded.values["PATH"])

        try "/bin/sleep 5\n".write(to: fixture.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        XCTAssertEqual(GitCommandExecution.loadLoginEnvironment(shell: "/bin/zsh", environment: environment, timeout: 0.1).status, -2)
    }
}

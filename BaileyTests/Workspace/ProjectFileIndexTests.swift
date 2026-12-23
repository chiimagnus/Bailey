import Foundation
import XCTest
@testable import Bailey

private actor IndexFailureRunner: RemoteCommandRunner {
    enum Scenario: Sendable { case permissionDenied, disconnected, oversized, oversizedDirectory }
    let scenario: Scenario
    private(set) var commands: [String] = []

    init(_ scenario: Scenario) { self.scenario = scenario }

    func run(
        _ argv: [String], stdin: Data?, timeout: TimeInterval
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        let command = argv.joined(separator: " ")
        commands.append(command)
        if command.contains("printf") && command.contains("HOME") {
            return (0, Data("/remote/project\0/remote/home\0".utf8), Data())
        }
        if case .disconnected = scenario { throw WorkspaceError.timedOut }
        if case .oversized = scenario {
            return (0, Data(repeating: 0x41, count: 4 * 1024 * 1024 + 128), Data())
        }
        if case .oversizedDirectory = scenario, command.contains("find -H") {
            return (0, Data(repeating: 0x41, count: 4 * 1024 * 1024 + 128), Data())
        }
        guard let tagStart = command.range(of: "bailey-index-")?.lowerBound else {
            return (1, Data(), Data("Unexpected command".utf8))
        }
        let tag = String(command[tagStart...].prefix(49))
        let error = if case .oversizedDirectory = scenario {
            "fatal: not a git repository"
        } else {
            "fatal: permission denied"
        }
        return (0, Data(("\n" + tag + "128\n").utf8), Data(error.utf8))
    }
}

private actor IndexAliasRunner: RemoteCommandRunner {
    let physicalDirectory: String
    let physicalHome: String
    private(set) var commands: [String] = []
    private(set) var commandTimeouts: [TimeInterval] = []

    init(physicalDirectory: String, physicalHome: String) {
        self.physicalDirectory = physicalDirectory
        self.physicalHome = physicalHome
    }

    func run(
        _ argv: [String], stdin: Data?, timeout: TimeInterval
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        let command = argv.joined(separator: " ")
        commands.append(command)
        commandTimeouts.append(timeout)
        if command.contains("HOME") {
            return (0, Data("\(physicalDirectory)\0\(physicalHome)\0".utf8), Data())
        }
        guard let markerStart = command.range(of: "bailey-index-")?.lowerBound else {
            return (1, Data(), Data("Unexpected indexing command".utf8))
        }
        let marker = String(command[markerStart...].prefix(49))
        if command.contains("rev-parse") {
            return (0, Data(("\n" + marker + "128\n").utf8),
                    Data("fatal: not a git repository".utf8))
        }
        if command.contains("find -H"),
           let tagRange = command.range(
               of: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#,
               options: .regularExpression
           ) {
            let tag = String(command[tagRange])
            let output = "f\tf\t中文😀.swift\0l\tf\talias.swift\0\n\(tag) 0 0\n\n\(marker)0\n"
            return (0, Data(output.utf8), Data())
        }
        return (1, Data(), Data("Unexpected indexing command".utf8))
    }
}

private actor IndexShellRunner: RemoteCommandRunner {
    let disconnected: Bool
    private(set) var commands: [String] = []

    init(disconnected: Bool = false) { self.disconnected = disconnected }

    func run(_ argv: [String], stdin: Data?, timeout: TimeInterval) async throws
        -> (status: Int32, stdout: Data, stderr: Data) {
        commands.append(argv.joined(separator: " "))
        if disconnected { throw WorkspaceError.timedOut }
        guard argv.count == 1 else { throw CocoaError(.fileReadUnknown) }
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/bin/sh", "-c", argv[0]], cwd: nil, env: nil, stdin: stdin, timeout: timeout
        )
        return (result.status, result.stdout, result.stderr)
    }
}

class ProjectFileIndexFixture: XCTestCase {
    fileprivate func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-palette-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    fileprivate func write(_ text: String, _ name: String, in root: URL) throws {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: file)
    }
}

final class ProjectFileIndexTests: ProjectFileIndexFixture {
    @MainActor

    func testAuthorizedWindowsSSHProjectIndexGitAndPlainRealFiles() async throws {
        guard let host = ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"],
              !host.isEmpty else {
            throw XCTSkip("Set BAILEY_P4_TEST_SSH_HOST to the approved isolated Windows SSH target")
        }
        let socket = "/tmp/bailey-p3-index-\(UUID().uuidString.prefix(8)).sock"
        let backend = SSHWorkspaceBackend(
            runner: SSHHostCommandRunner(host: host, socket: socket), timeout: 25
        )
        let temporary = try await backend.run(
            argv: ["mktemp", "-d", "/tmp/bailey-p3-index-XXXXXX"],
            cwd: nil, env: nil, stdin: nil, timeout: 25
        )
        XCTAssertEqual(temporary.status, 0, String(decoding: temporary.stderr, as: UTF8.self))
        let root = String(decoding: temporary.stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard (root as NSString).deletingLastPathComponent == "/tmp",
              (root as NSString).lastPathComponent.hasPrefix("bailey-p3-index-") else {
            throw WorkspaceError.notFound
        }
        func run(_ argv: [String], in directory: String? = nil) async throws {
            let result = try await backend.run(
                argv: argv, cwd: directory, env: nil, stdin: nil, timeout: 25
            )
            XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
        }
        var phase = "fixture setup"
        do {
            let gitRoot = root + "/git-repository"
            let plainRoot = root + "/plain-folder"
            try await backend.createDirectory(path: gitRoot)
            try await backend.createDirectory(path: plainRoot)
            try await backend.createDirectory(path: gitRoot + "/nested")
            try await backend.createDirectory(path: plainRoot + "/child")
            try await run(["git", "init", "-q", "-b", "main"], in: gitRoot)
            let special = "nested/中文 😀 file.swift"
            try await backend.write(path: gitRoot + "/" + special, data: Data("remote tracked\n".utf8))
            try await backend.write(path: gitRoot + "/new.swift", data: Data("remote untracked\n".utf8))
            try await backend.write(path: gitRoot + "/ignored.log", data: Data("ignored\n".utf8))
            try await backend.write(path: gitRoot + "/.gitignore", data: Data("*.log\n".utf8))
            try await run(["git", "add", "--", special, ".gitignore"], in: gitRoot)
            try await backend.write(path: plainRoot + "/child/远端目录.txt", data: Data("plain remote\n".utf8))

            phase = "Git index"
            let gitIndex = try await ProjectFileIndex.loadRemote(in: gitRoot, backend: backend)
            XCTAssertFalse(gitIndex.limited)
            XCTAssertEqual(Set(gitIndex.files.map(\.relativePath)),
                           Set([special, ".gitignore", "new.swift"]))
            XCTAssertEqual(gitIndex.files.first(where: { $0.relativePath == special })?.absolutePath,
                           gitRoot + "/" + special)
            phase = "plain directory index"
            let plainIndex = try await ProjectFileIndex.loadRemote(in: plainRoot, backend: backend)
            XCTAssertFalse(plainIndex.limited)
            XCTAssertEqual(plainIndex.files.map(\.relativePath), ["child/远端目录.txt"])
            // Recreate only this test's multiplexed SSH master; user sessions
            // and the Windows SSH service remain untouched.
            phase = "close test SSH master"
            let closedForReconnect = try await Task.detached {
                try ProcessRemoteCommandRunner.launch(
                    sshPath: "/usr/bin/ssh", arguments: ["-S", socket, "-O", "exit", host],
                    stdin: nil, timeout: 10
                )
            }.value
            XCTAssertEqual(closedForReconnect.status, 0)
            phase = "reindex after SSH reconnect"
            let reconnected = try await ProjectFileIndex.loadRemote(in: plainRoot, backend: backend)
            XCTAssertEqual(reconnected.files.map(\.relativePath), ["child/远端目录.txt"],
                           "A fresh SSH connection must provide the same remote files")
            phase = "read and delete Git file"
            let actualBytes = try await backend.read(path: gitRoot + "/" + special, maxBytes: 256)
            XCTAssertEqual(actualBytes, Data("remote tracked\n".utf8))
            try await backend.delete(paths: [gitRoot + "/" + special])
            phase = "Git index after file deletion"
            let afterDelete = try await ProjectFileIndex.loadRemote(in: gitRoot, backend: backend)
            XCTAssertFalse(afterDelete.files.contains { $0.relativePath == special })
            phase = "remote HOME restriction"
            let home = try await backend.run(
                argv: ["/bin/sh", "-c", "printf '%s' \"$HOME\""],
                cwd: nil, env: nil, stdin: nil, timeout: 25
            )
            XCTAssertEqual(home.status, 0)
            let homePath = String(decoding: home.stdout, as: UTF8.self)
            do {
                _ = try await ProjectFileIndex.loadRemote(in: homePath + "/.", backend: backend)
                XCTFail("A normalized spelling of remote HOME must not be indexed")
            } catch ProjectFileIndex.RemoteIndexError.restrictedRoot {
                // Expected, without traversing the user's actual HOME.
            }
        } catch {
            print("BAILEY_WINDOWS_INDEX_FAILURE phase=\(phase) error=\(error)")
            try? await backend.delete(paths: [root])
            throw error
        }
        try await backend.delete(paths: [root])
        let deleted = try await backend.stat(path: root)
        XCTAssertNil(deleted, "Only the owned remote fixture may be removed")
        let disconnected = try await Task.detached {
            try ProcessRemoteCommandRunner.launch(
                sshPath: "/usr/bin/ssh", arguments: ["-S", socket, "-O", "exit", host],
                stdin: nil, timeout: 10
            )
        }.value
        XCTAssertEqual(disconnected.status, 0,
                       "Close only this test's private SSH master, not any user connection")
    }
}

final class ProjectFileIndexModelTests: ProjectFileIndexFixture {
    func testPaletteRankingPreservesBasenamePriorityAndNaturalTieOrder() async {
        func file(_ path: String) -> ProjectFileIndex.File {
            ProjectFileIndex.File(
                name: (path as NSString).lastPathComponent,
                relativePath: path,
                absolutePath: "/fixture/" + path
            )
        }
        let duplicates = (1...55).reversed().map { file("Layer\($0)/needle.swift") }
        let mixed = [file("needle-directory/other.swift"), file("module-b/File.swift"),
                     file("notes/Café.md"), file("备注/工作区.swift")] + duplicates
        let basename = await CommandPaletteView.rankFiles(in: mixed, pattern: "needle")
        XCTAssertEqual(basename.map(\.relativePath), (1...50).map { "Layer\($0)/needle.swift" })
        let otherOrder = await CommandPaletteView.rankFiles(in: Array(mixed.reversed()), pattern: "needle")
        XCTAssertEqual(otherOrder.map(\.relativePath), basename.map(\.relativePath))

        let pathOnly = file("needle-directory/other.swift")
        let basenamePaths = (1...49).map { "Layer\($0)/needle.swift" }
        let withFallback = basenamePaths.reversed().map { file($0) } + [pathOnly]
        let ranked = await CommandPaletteView.rankFiles(in: withFallback, pattern: "NEEDLE")
        XCTAssertEqual(ranked.map(\.relativePath), basenamePaths + [pathOnly.relativePath])
        let path = await CommandPaletteView.rankFiles(in: mixed, pattern: "module-b/File.swift")
        XCTAssertEqual(path.map(\.relativePath), ["module-b/File.swift"])
        let unicode = await CommandPaletteView.rankFiles(in: mixed, pattern: "工作区")
        XCTAssertEqual(unicode.map(\.relativePath), ["备注/工作区.swift"])
        let latin = await CommandPaletteView.rankFiles(in: mixed, pattern: "Café")
        XCTAssertEqual(latin.map(\.relativePath), ["notes/Café.md"])
    }

    func testCancelledPaletteRankingDoesNotPublishRows() async {
        let files = [ProjectFileIndex.File(name: "needle.swift", relativePath: "needle.swift",
                                           absolutePath: "/fixture/needle.swift")]
        let task = Task { await CommandPaletteView.rankFiles(in: files, pattern: "needle") }
        task.cancel()
        let result = await task.value
        XCTAssertTrue(result.isEmpty)
    }

    func testGitIndexIncludesTrackedAndNonignoredUntrackedWithExactUTF8Paths() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: [String]) {
            let result = GitCommandExecution.run(args, in: root.path)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        git(["init", "-q"])
        try write("ignored.tmp\n", ".gitignore", in: root)
        try write("tracked", "tracked.swift", in: root)
        let unicode = "nested/中文😀\nname.swift"
        try write("unicode", unicode, in: root)
        try write("hidden", "ignored.tmp", in: root)
        try write("new", "untracked.js", in: root)
        git(["add", "--", "tracked.swift", unicode, ".gitignore"])

        let files = ProjectFileIndex.load(in: root.path)
        let paths = Set(files.map(\.relativePath))
        XCTAssertTrue(paths.contains("tracked.swift"))
        XCTAssertTrue(paths.contains(unicode))
        XCTAssertTrue(paths.contains("untracked.js"))
        XCTAssertTrue(paths.contains(".gitignore"))
        XCTAssertFalse(paths.contains("ignored.tmp"))
        XCTAssertFalse(paths.contains { $0.hasPrefix(".git/") })
        XCTAssertEqual(files.first { $0.relativePath == unicode }?.name, "中文😀\nname.swift")
        XCTAssertEqual(
            files.first { $0.relativePath == unicode }?.parentPath, "nested"
        )

        try FileManager.default.removeItem(at: root.appendingPathComponent("tracked.swift"))
        XCTAssertFalse(ProjectFileIndex.load(in: root.path).contains {
            $0.relativePath == "tracked.swift"
        })
    }

    func testBoundedRemoteGitUsesActualWorkspaceBackendAndNULPaths() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let initialized = GitCommandExecution.run(["init", "-q"], in: root.path)
        XCTAssertEqual(initialized.status, 0, initialized.stderr)
        try write("tracked", "nested/中文😀\nname.swift", in: root)
        try write("new", "new.swift", in: root)
        try write("ignored", "ignored.log", in: root)
        try write("*.log\n", ".gitignore", in: root)
        XCTAssertEqual(GitCommandExecution.run(
            ["add", "--", "nested/中文😀\nname.swift", ".gitignore"], in: root.path
        ).status, 0)
        let result = try await ProjectFileIndex.loadRemote(
            in: root.path, backend: LocalWorkspaceBackend.shared
        )
        XCTAssertFalse(result.limited)
        let paths = Set(result.files.map(\.relativePath))
        XCTAssertTrue(paths.contains("nested/中文😀\nname.swift"))
        XCTAssertTrue(paths.contains("new.swift"))
        XCTAssertTrue(paths.contains(".gitignore"))
        XCTAssertFalse(paths.contains("ignored.log"))
        XCTAssertFalse(paths.contains { $0.hasPrefix(".git/") })
        try FileManager.default.removeItem(
            at: root.appendingPathComponent("nested/中文😀\nname.swift")
        )
        let after = try await ProjectFileIndex.loadRemote(
            in: root.path, backend: LocalWorkspaceBackend.shared
        )
        XCTAssertFalse(after.files.contains { $0.relativePath == "nested/中文😀\nname.swift" })
    }

    func testExactRelativeLookupBypassesExcludedAndGitIgnoredFilesWithoutWideningIndex() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ["generated/Café '中文😀.swift", "generated/trailing\n", ".DS_Store"]
        for path in paths { try write(path, path, in: root) }
        try write("generated/\n", ".gitignore", in: root)
        XCTAssertEqual(GitCommandExecution.run(["init", "-q"], in: root.path).status, 0)
        let rules = try FilesExcludeGlob(FilesExcludeGlob.defaults.patterns + ["generated"])
        let index = ProjectFileIndex.load(in: root.path, excluding: rules)
        XCTAssertFalse(index.contains { paths.contains($0.relativePath) })
        for backend: WorkspaceBackend in [LocalWorkspaceBackend.shared,
                                         SSHWorkspaceBackend(runner: IndexShellRunner())] {
            for path in paths {
                let found = try await ProjectFileIndex.relativePathFile(
                    matching: "./" + path, in: root.path, backend: backend
                )
                let file = try XCTUnwrap(found, path)
                XCTAssertEqual(file.relativePath, path)
                let bytes = try await backend.read(path: file.absolutePath, maxBytes: 1024)
                XCTAssertEqual(bytes, Data(path.utf8))
            }
            for query in ["generated/", "generated/missing.swift", "Café", "",
                          "/absolute/file", "../outside/file", "generated/../../outside",
                          "generated/unsafe\0file", "generated/$(touch injected)"] {
                let found = try await ProjectFileIndex.relativePathFile(
                    matching: query, in: root.path, backend: backend
                )
                XCTAssertNil(found, query)
            }
        }
        let afterLookup = ProjectFileIndex.load(in: root.path, excluding: rules)
        XCTAssertEqual(afterLookup.count, index.count)
        XCTAssertEqual(Set(afterLookup.map(\.relativePath)), Set(index.map(\.relativePath)),
                       "Exact lookup cannot mutate the search index or Git")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("injected").path))
    }

    func testExactRelativeLookupCorrectsLocalCaseAndRejectsAccountRoots() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("case bytes", "Nested/MixedCase.swift", in: root)
        let backend = LocalWorkspaceBackend.shared
        let file = try await ProjectFileIndex.relativePathFile(
            matching: "Nested/MixedCase.swift", in: root.path, backend: backend
        )
        XCTAssertEqual(file?.relativePath, "Nested/MixedCase.swift")
        let alternate = try await ProjectFileIndex.relativePathFile(
            matching: "nested/mixedcase.swift", in: root.path, backend: backend
        )
        let volume = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        switch volume.volumeSupportsCaseSensitiveNames {
        case true?: XCTAssertNil(alternate)
        case false?: XCTAssertEqual(alternate?.relativePath, "Nested/MixedCase.swift")
        case nil: if let alternate { XCTAssertEqual(alternate.relativePath, "Nested/MixedCase.swift") }
        }
        let alias = root.appendingPathComponent("filesystem-root")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "/")
        for restricted in ["/", alias.path, FileManager.default.homeDirectoryForCurrentUser.path] {
            let found = try await ProjectFileIndex.relativePathFile(
                matching: "nested/file.swift", in: restricted, backend: LocalWorkspaceBackend.shared
            )
            XCTAssertNil(found)
        }
        let runner = IndexShellRunner()
        let rejected = try await ProjectFileIndex.relativePathFile(
            matching: "nested/file.swift", in: "/", backend: SSHWorkspaceBackend(runner: runner)
        )
        XCTAssertNil(rejected)
        let commands = await runner.commands
        XCTAssertTrue(commands.isEmpty, "A filesystem root query must not reach the backend")
    }

    func testExactRelativeLookupConfinesSymlinksAndKeepsBackendIdentity() async throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("workspace")
        try write("inside", "nested/inside.swift", in: root)
        try write("outside", "outside.swift", in: directory)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("escape").path, withDestinationPath: directory.path
        )
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("nested/outside.swift").path,
            withDestinationPath: directory.appendingPathComponent("outside.swift").path
        )
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("alias").path,
            withDestinationPath: root.appendingPathComponent("nested").path
        )
        for backend: WorkspaceBackend in [LocalWorkspaceBackend.shared,
                                         SSHWorkspaceBackend(runner: IndexShellRunner())] {
            let inside = try await ProjectFileIndex.relativePathFile(
                matching: "alias/inside.swift", in: root.path, backend: backend
            )
            XCTAssertEqual(inside?.absolutePath, root.appendingPathComponent("nested/inside.swift").path)
            for query in ["escape/outside.swift", "nested/outside.swift"] {
                do {
                    let escaped = try await ProjectFileIndex.relativePathFile(
                        matching: query, in: root.path, backend: backend
                    )
                    XCTAssertNil(escaped, "An explicit query cannot authorize an outside symlink")
                } catch {
                    XCTAssertEqual((error as NSError).code, CocoaError.fileReadNoPermission.rawValue)
                }
            }
        }
        let disconnected = IndexShellRunner(disconnected: true)
        do {
            _ = try await ProjectFileIndex.relativePathFile(
                matching: "nested/inside.swift", in: root.path,
                backend: SSHWorkspaceBackend(runner: disconnected)
            )
            XCTFail("A remote failure cannot open the same existing path on the Mac")
        } catch WorkspaceError.timedOut {}
        let commands = await disconnected.commands
        XCTAssertEqual(commands.count, 1)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProjectFileIndex.relativePathFile(
                matching: "nested/inside.swift", in: root.path, backend: LocalWorkspaceBackend.shared
            )
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled lookup must not publish a file") }
        catch is CancellationError {}
    }

    func testConfiguredExcludesAndExceptionsApplyToBothLocalAndRemoteGitIndexes() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(GitCommandExecution.run(["init", "-q"], in: root.path).status, 0)
        try write("ignored/**\n", ".gitignore", in: root)
        try write("not searchable", ".DS_Store", in: root)
        try write("tracked but hidden", "generated/deep/code.swift", in: root)
        try write("restored exception", "ignored/published/code.swift", in: root)
        try write("still ignored", "ignored/private/code.swift", in: root)
        try write("normal", "src/code.swift", in: root)
        try write("no implicit package exclusion", "node_modules/code.js", in: root)
        XCTAssertEqual(GitCommandExecution.run(
            ["add", "--", "generated/deep/code.swift"], in: root.path
        ).status, 0)

        let rules = try FilesExcludeGlob(FilesExcludeGlob.defaults.patterns
                                        + ["generated", "!ignored/published"])
        let remote = try await ProjectFileIndex.loadRemote(in: root.path, backend: LocalWorkspaceBackend.shared,
                                                          excluding: rules)
        let local = ProjectFileIndex.load(in: root.path, excluding: rules)
        let expected = Set([".gitignore", "src/code.swift", "ignored/published/code.swift", "node_modules/code.js"])
        XCTAssertEqual(Set(local.map(\.relativePath)), expected)
        XCTAssertEqual(Set(remote.files.map(\.relativePath)), expected)
        XCTAssertFalse(remote.limited)
        XCTAssertTrue(GitCommandExecution.run(["ls-files", "--", "generated"], in: root.path)
            .stdout.contains("generated/deep/code.swift"), "Exclude never alters Git tracking")
    }

    func testConfiguredExcludesPrunePlainIndexesButKeepEligibleDescendants() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("hidden", "generated/removed.log", in: root)
        try write("kept", "generated/keep/sample.log", in: root)
        try write("root-only glob", "src/output.log", in: root)
        try write("excluded at root", "output.log", in: root)
        try write("default metadata", "src/.DS_Store", in: root)
        let rules = try FilesExcludeGlob(FilesExcludeGlob.defaults.patterns
                                        + ["generated/**", "!generated/keep", "*.log"])
        let remote = try await ProjectFileIndex.loadRemote(in: root.path, backend: LocalWorkspaceBackend.shared,
                                                          excluding: rules)
        let local = ProjectFileIndex.load(in: root.path, excluding: rules)
        let expected = Set(["generated/keep/sample.log", "src/output.log"])
        XCTAssertEqual(Set(local.map(\.relativePath)), expected)
        XCTAssertEqual(Set(remote.files.map(\.relativePath)), expected)
        XCTAssertFalse(remote.limited)
    }

    func testRemotePlainDirectoryListingAvoidsGitObjectsAndDirectorySymlinkCycles() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("one", "src/code.swift", in: root)
        try write("two", "top.txt", in: root)
        try write("private", ".git/objects/abc", in: root)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("src/loop"),
            withDestinationURL: root
        )
        let result = try await ProjectFileIndex.loadRemote(
            in: root.path, backend: LocalWorkspaceBackend.shared
        )
        XCTAssertFalse(result.limited)
        XCTAssertEqual(result.files.count, 2)
        XCTAssertEqual(Set(result.files.map(\.relativePath)), ["src/code.swift", "top.txt"])
    }

    func testRemoteRootAndHomeAreNotIndexed() async throws {
        for root in ["/", NSHomeDirectory()] {
            do {
                _ = try await ProjectFileIndex.loadRemote(
                    in: root, backend: LocalWorkspaceBackend.shared
                )
                XCTFail("Root should have been restricted: \(root)")
            } catch ProjectFileIndex.RemoteIndexError.restrictedRoot {
                // Expected: no remote-home or whole-filesystem scan.
            } catch {
                XCTFail("Wrong error for restricted root: \(error)")
            }
        }
    }

    func testRemoteNongitBoundedDirectoryListingReturnsActualFiles() async throws {
        let runner = IndexAliasRunner(
            physicalDirectory: "/remote/project", physicalHome: "/remote/home"
        )
        let result = try await ProjectFileIndex.loadRemote(
            in: "/remote/project", backend: SSHWorkspaceBackend(runner: runner)
        )
        XCTAssertFalse(result.limited)
        XCTAssertEqual(result.files.map(\.relativePath), ["中文😀.swift"])
        XCTAssertEqual(result.files.first?.absolutePath, "/remote/project/中文😀.swift")
        let commands = await runner.commands
        XCTAssertEqual(commands.count, 3)
        XCTAssertTrue(commands.last?.contains("head -c") == true)
    }

    func testRemotePhysicalRootRejectsHomeAndFilesystemAliasesBeforeIndexing() async throws {
        let aliases = [
            (root: "/remote/home/.", physical: "/remote/home"),
            (root: "/remote/home-alias", physical: "/remote/home"),
            (root: "//", physical: "//"),
        ]
        for alias in aliases {
            let runner = IndexAliasRunner(
                physicalDirectory: alias.physical, physicalHome: "/remote/home"
            )
            do {
                _ = try await ProjectFileIndex.loadRemote(
                    in: alias.root, backend: SSHWorkspaceBackend(runner: runner)
                )
                XCTFail("Root alias should not be indexed: \(alias.root)")
            } catch ProjectFileIndex.RemoteIndexError.restrictedRoot {
                let commands = await runner.commands
                XCTAssertEqual(commands.count, 1, "Do not run Git or enumeration on a restricted root")
                let timeouts = await runner.commandTimeouts
                XCTAssertEqual(timeouts, [25],
                               "SSH root identity checks must share the index command time budget")
            } catch {
                XCTFail("Wrong error for restricted alias \(alias.root): \(error)")
            }
        }
    }

    func testRemoteGitPermissionAndDisconnectionNeverFallbackToLocal() async throws {
        for scenario: IndexFailureRunner.Scenario in [.permissionDenied, .disconnected] {
            let runner = IndexFailureRunner(scenario)
            let backend = SSHWorkspaceBackend(runner: runner)
            do {
                _ = try await ProjectFileIndex.loadRemote(in: "/remote/project", backend: backend)
                XCTFail("Expected remote failure")
            } catch ProjectFileIndex.RemoteIndexError.unavailable {
                guard case .permissionDenied = scenario else {
                    return XCTFail("A dropped connection cannot be Git permission failure")
                }
            } catch WorkspaceError.timedOut {
                guard case .disconnected = scenario else {
                    return XCTFail("Git permission failure cannot be a connection timeout")
                }
            }
            let commands = await runner.commands
            XCTAssertEqual(commands.count, 2, "Only remote HOME and Git probe may execute")
        }
    }

    func testRemoteGitOutputCapRejectsTruncation() async throws {
        let runner = IndexFailureRunner(.oversized)
        let backend = SSHWorkspaceBackend(runner: runner)
        do {
            _ = try await ProjectFileIndex.loadRemote(in: "/remote/project", backend: backend)
            XCTFail("Oversized Git output must not be interpreted as a complete index")
        } catch ProjectFileIndex.RemoteIndexError.tooLarge {
            let commands = await runner.commands
            XCTAssertEqual(commands.count, 2)
        }
    }

    func testRemoteNongitDirectoryListingIsBoundedBeforeTransport() async throws {
        let runner = IndexFailureRunner(.oversizedDirectory)
        let backend = SSHWorkspaceBackend(runner: runner)
        do {
            _ = try await ProjectFileIndex.loadRemote(in: "/remote/project", backend: backend)
            XCTFail("An oversized single directory must not be accepted")
        } catch ProjectFileIndex.RemoteIndexError.tooLarge {
            let commands = await runner.commands
            XCTAssertEqual(commands.count, 3)
            XCTAssertTrue(commands.last?.contains("find -H") == true)
            XCTAssertTrue(commands.last?.contains("head -c") == true,
                          "The byte cap must run before the SSH transport reads the listing")
        }
    }

    func testRemoteFallbackLimitsDirectoryBudgetWithoutRecursingForever() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<420 {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent("folder-\(index)"),
                withIntermediateDirectories: true
            )
        }
        let result = try await ProjectFileIndex.loadRemote(
            in: root.path, backend: LocalWorkspaceBackend.shared
        )
        XCTAssertTrue(result.limited, "Plain-directory fallback must report incomplete results")
        XCTAssertTrue(result.files.isEmpty)
    }

    func testPlainIndexPreservesSymlinkedRootAndDoesNotFollowChildSymlinks() throws {
        let directory = try fixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("Real project")
        let alias = directory.appendingPathComponent("Project alias")
        let relative = "Bundle.app/Contents/子目录 #?%/谱\n%2F.swift"
        try write("data", relative, in: root)
        try write("outside", "neighbor/outside.swift", in: directory)
        let manager = FileManager.default
        try manager.createSymbolicLink(at: alias, withDestinationURL: root)
        try manager.createSymbolicLink(at: root.appendingPathComponent("linked directory"),
                                       withDestinationURL: directory.appendingPathComponent("neighbor"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("linked file"),
                                       withDestinationURL: root.appendingPathComponent(relative))
        try manager.createSymbolicLink(at: root.appendingPathComponent("missing"),
                                       withDestinationURL: root.appendingPathComponent("not there"))

        let files = ProjectFileIndex.load(in: alias.path)
        XCTAssertEqual(files.map(\.relativePath), [relative])
        XCTAssertEqual(files.first?.name, "谱\n%2F.swift")
        XCTAssertEqual(files.first?.absolutePath, alias.appendingPathComponent(relative).path)
    }

    func testPlainDirectoryFallbackSkipsVCSMetadataAndHonorsCancellation() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("alpha", "nested/a.swift", in: root)
        try write("bravo", "b.swift", in: root)
        try write("internal", ".git/objects/private", in: root)

        let files = ProjectFileIndex.load(in: root.path)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(files.map(\.relativePath)), ["b.swift", "nested/a.swift"])
        XCTAssertEqual(files.first { $0.relativePath == "b.swift" }?.absolutePath,
                       root.appendingPathComponent("b.swift").path)

        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return ProjectFileIndex.load(in: root.path)
        }.value
        XCTAssertTrue(cancelled.isEmpty, "A canceled index must not publish stale files")
    }
}

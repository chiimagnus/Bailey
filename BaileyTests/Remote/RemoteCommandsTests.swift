import Darwin
import Foundation
import XCTest
@testable import Bailey

private actor BatchDirectoryRunnerFixture: RemoteCommandRunner {
    private(set) var calls = 0
    private var expectedPaths: [String] = []
    private var entries: [[WorkspaceEntry]?] = []

    func configure(paths: [String], entries: [[WorkspaceEntry]?]) {
        expectedPaths = paths
        self.entries = entries
    }

    func run(_ argv: [String], stdin: Data?, timeout: TimeInterval) async throws
        -> (status: Int32, stdout: Data, stderr: Data)
    {
        calls += 1
        let script = String(decoding: stdin ?? Data(), as: UTF8.self)
        guard argv == ["sh", "-s"],
              expectedPaths.allSatisfy({ script.contains(RemoteCommands.quote($0)) }),
              let tag = script.components(separatedBy: "'").first(where: {
                  $0.count == 36 && $0.filter({ $0 == "-" }).count == 4
              })
        else { return (1, Data(), Data("bad batch".utf8)) }
        var output = Data()
        for (index, directoryEntries) in entries.enumerated() {
            for entry in directoryEntries ?? [] {
                output.append(Data("\(entry.isSymlink ? "l" : entry.isDirectory ? "d" : "f")\t\(entry.isDirectory ? "d" : "f")\t\(entry.name)\0".utf8))
            }
            output.append(Data("\n\(tag) \(index) \(directoryEntries == nil ? 44 : 0)\n".utf8))
        }
        return (0, output, Data())
    }
}

private actor ScriptedCommandRunnerFixture: RemoteCommandRunner {
    private(set) var result: (status: Int32, stdout: Data, stderr: Data) = (128, Data(), Data())
    func set(_ status: Int32, output: String, error: String) {
        result = (status, Data(output.utf8), Data(error.utf8))
    }
    func run(_ argv: [String], stdin: Data?, timeout: TimeInterval) async throws
        -> (status: Int32, stdout: Data, stderr: Data) { result }
}

private actor LocalShellRunnerFixture: RemoteCommandRunner {
    private(set) var repositoryRootQueries = 0
    private var raceDestination: (path: String, directory: Bool)?
    private var stageInterruption: String?
    private var atomicSaveInterruption = false
    enum WritePayloadFault { case truncated, corrupted, appended }
    private var nextWritePayloadFault: WritePayloadFault?
    private var targetMutationAfterStaging: String?
    private var nextAcknowledgementLost = false

    func corruptNextAtomicWrite(_ fault: WritePayloadFault) { nextWritePayloadFault = fault }
    func mutateTargetAfterStaging(_ value: String) { targetMutationAfterStaging = value }
    func loseNextWriteAcknowledgement() { nextAcknowledgementLost = true }

    func insertDestinationImmediatelyBeforeMove(_ path: String, asDirectory: Bool = false) {
        raceDestination = (path, asDirectory)
    }
    func interruptDuringCaseOnlyRename(signal: Bool = false) {
        stageInterruption = signal ? "kill -TERM $$" : "exit 70"
    }
    func interruptAtomicSaveAfterStaging() { atomicSaveInterruption = true }

    func run(_ argv: [String], stdin: Data?, timeout: TimeInterval) async throws
        -> (status: Int32, stdout: Data, stderr: Data)
    {
        guard argv.count == 1 else { return (1, Data(), Data("unexpected argv".utf8)) }
        var command = argv[0]
        if command.contains(#""rev-parse" "--show-toplevel""#) { repositoryRootQueries += 1 }
        if let stageInterruption {
            self.stageInterruption = nil
            command = command.replacingOccurrences(
                of: "\"$temp/item\" || exit 1",
                with: "\"$temp/item\" || exit 1; " + stageInterruption
            )
        }
        if atomicSaveInterruption {
            atomicSaveInterruption = false
            let marker = "cat > \"$stage/item\""
            guard command.contains(marker) else {
                return (98, Data(), Data("atomic write marker missing".utf8))
            }
            command = command.replacingOccurrences(of: marker, with: marker + "; exit 70")
        }
        if let mutation = targetMutationAfterStaging {
            targetMutationAfterStaging = nil
            let marker = #"[ "$actualHash" = "$3" ] || { echo "Remote upload checksum mismatch" >&2; exit 1; }"#
            guard command.contains(marker) else {
                return (98, Data(), Data("version check marker missing".utf8))
            }
            command = command.replacingOccurrences(
                of: marker, with: marker + "; printf %s "
                    + RemoteCommands.doubleQuote(mutation) + #" > "$1""#
            )
        }
        if let raceDestination {
            self.raceDestination = nil
            let marker = command.contains("mv -n -- ") ? "mv -n -- " : "mv -- "
            let mutation = raceDestination.directory
                ? "mkdir -- \(RemoteCommands.quote(raceDestination.path)); "
                : "printf 'concurrent target' > \(RemoteCommands.quote(raceDestination.path)); "
            command = command.replacingOccurrences(of: marker, with: mutation + marker)
        }
        var transmitted = stdin
        if let fault = nextWritePayloadFault, var payload = transmitted,
           command.contains(#"cat > "$stage/item""#) {
            nextWritePayloadFault = nil
            switch fault {
            case .truncated: if !payload.isEmpty { payload.removeLast() }
            case .corrupted: if !payload.isEmpty { payload[0] ^= 0x1 }
            case .appended: payload.append(0xA5)
            }
            transmitted = payload
        }
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/bin/sh", "-c", command], cwd: nil, env: nil,
            stdin: transmitted, timeout: timeout
        )
        if nextAcknowledgementLost, command.contains(#"cat > "$stage/item""#), result.status == 0 {
            nextAcknowledgementLost = false
            return (255, Data(), Data("SSH transport acknowledgement lost".utf8))
        }
        return (result.status, result.stdout, result.stderr)
    }
}

private actor ReadLimitProbe: RemoteCommandRunner {
    private(set) var requestedStdoutLimit: Int?

    func run(_ argv: [String], stdin: Data?, timeout: TimeInterval) async throws
        -> (status: Int32, stdout: Data, stderr: Data) {
        (0, Data(repeating: 0x41, count: 1 << 20), Data())
    }

    func runLimited(
        _ argv: [String], stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int, stderrLimit: Int
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        requestedStdoutLimit = stdoutLimit
        return (0, Data(repeating: 0x41, count: stdoutLimit), Data())
    }
}

final class RemoteCommandsTests: XCTestCase {
    func testLocalCommandCompletionAndTimeoutIgnoreInheritedOutputPipe() async throws {
        for descriptor in [1, 2] {
            for parentExitsImmediately in [false, true] {
                // A cold Python interpreter can exceed the 0.2s command deadline
                // before the parent even reaches fork(). Exercise the pipe owner
                // with a native shell, not interpreter startup latency.
                let fixture = """
                    ( sleep 1.5; printf 'inherited pipe still open\\n' >&\(descriptor) ) &
                    \(parentExitsImmediately ? "exit 0" : "sleep 0.6")
                    """
                let started = ProcessInfo.processInfo.systemUptime
                if parentExitsImmediately {
                    let completed = try await LocalWorkspaceBackend.shared.run(
                        argv: ["/bin/sh", "-c", fixture], cwd: nil, env: nil,
                        stdin: nil, timeout: 0.2
                    )
                    XCTAssertEqual(completed.status, 0)
                    XCTAssertTrue(completed.stdout.isEmpty)
                    XCTAssertTrue(completed.stderr.isEmpty)
                } else {
                    do {
                        _ = try await LocalWorkspaceBackend.shared.run(
                            argv: ["/bin/sh", "-c", fixture], cwd: nil, env: nil,
                            stdin: nil, timeout: 0.2
                        )
                        XCTFail("A still-running command must honor its deadline")
                    } catch WorkspaceError.timedOut {}
                }
                XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 0.85,
                                  "A descendant-held pipe cannot extend a completed or timed-out command")
            }
        }
    }

    func testLocalCommandDrainsLargeStdoutAndStderrWithoutDataLoss() async throws {
        let fixture = """
            import sys
            sys.stdout.buffer.write(b"A" * 262144)
            sys.stdout.flush()
            sys.stderr.buffer.write(b"B" * 262144)
            sys.stderr.flush()
            """
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/usr/bin/python3", "-c", fixture], cwd: nil, env: nil,
            stdin: nil, timeout: 5
        )
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, Data(repeating: 65, count: 262144))
        XCTAssertEqual(result.stderr, Data(repeating: 66, count: 262144))
    }

    func testSuccessfulParentExitCannotHideStalledStdinDescendant() async throws {
        let command = "sleep 2 <&0 >/dev/null 2>&1 & exit 0"
        let payload = Data(repeating: 0x41, count: 1 << 20)

        let localStart = ProcessInfo.processInfo.systemUptime
        do {
            let result = try await LocalWorkspaceBackend.shared.run(
                argv: ["/bin/sh", "-c", command], cwd: nil, env: nil,
                stdin: payload, timeout: 0.25
            )
            XCTAssertNotEqual(result.status, 0, "Unconsumed stdin cannot be considered successful")
        } catch {}
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - localStart, 1.5,
                          "Local process timeout must include outstanding stdin")

        let remoteStart = ProcessInfo.processInfo.systemUptime
        let remote = ProcessRemoteCommandRunner.run(
            sshPath: "/bin/sh", arguments: ["-c", command],
            stdin: payload, timeout: 0.25
        )
        XCTAssertNotEqual(remote.status, 0, "Unconsumed stdin cannot be considered successful")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - remoteStart, 1.5,
                          "Remote process timeout must include outstanding stdin")
    }

    func testLocalProcessClosedStdinReturnsStatusWithoutTerminatingHost() async throws {
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/bin/sh", "-c", "exit 52"], cwd: nil, env: nil,
            stdin: Data(repeating: 0x41, count: 1 << 20), timeout: 5
        )
        XCTAssertEqual(result.status, 52)
        do {
            let ignored = try await LocalWorkspaceBackend.shared.run(
                argv: ["/bin/sh", "-c", "exit 0"], cwd: nil, env: nil,
                stdin: Data(repeating: 0x41, count: 1 << 20), timeout: 5
            )
            XCTAssertNotEqual(ignored.status, 0, "A successful exit cannot excuse dropped stdin bytes")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    func testRemoteProcessClosedStdinReturnsErrorWithoutTerminatingHost() {
        let result = ProcessRemoteCommandRunner.run(
            sshPath: "/bin/sh", arguments: ["-c", "exit 52"],
            stdin: Data(repeating: 0x41, count: 1 << 20), timeout: 5
        )
        XCTAssertEqual(result.status, 52)
        let ignored = ProcessRemoteCommandRunner.run(
            sshPath: "/bin/sh", arguments: ["-c", "exit 0"],
            stdin: Data(repeating: 0x41, count: 1 << 20), timeout: 5
        )
        XCTAssertNotEqual(ignored.status, 0, "A successful exit cannot excuse dropped stdin bytes")
    }

    @MainActor
    func testMarkdownRepositoryRootUsesTheSameBackendAndSharesOnlyTheCurrentResourceGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let repository = root.appending(path: "repo with spaces")
        let docs = repository.appending(path: "docs")
        let actual = repository.appending(path: "actual")
        let child = actual.appending(path: "child")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = LocalShellRunnerFixture()
        let backend = SSHWorkspaceBackend(runner: runner, timeout: 5)
        let git = await GitCommandExecution.run(["init", "-q"], in: repository.path, backend: backend)
        XCTAssertEqual(git.status, 0, git.stderr)
        let document = docs.appending(path: "README.md")
        let asset = actual.appending(path: "图 #100%.dat")
        let contents = Data("actual shell resource".utf8)
        try Data("# Test".utf8).write(to: document)
        try contents.write(to: asset)
        try FileManager.default.createSymbolicLink(at: docs.appending(path: "alias"), withDestinationURL: child)
        let file = FileTab(path: document.path, backend: backend, workspaceIdentity: "ssh:fixture")
        let resource = file.previewResource(in: root.path)
        let relative = try XCTUnwrap(URL(string: "alias/../%E5%9B%BE%20%23100%25.dat"))
        let bytes = try await resource.read(relative, maxBytes: 128)
        XCTAssertEqual(bytes, contents)
        let queriesBeforeRoot = await runner.repositoryRootQueries
        XCTAssertEqual(queriesBeforeRoot, 0)
        let second = file.previewResource(in: root.path)
        let absolute = try XCTUnwrap(URL(string: "/actual/%E5%9B%BE%20%23100%25.dat?raw=true#read"))
        async let read = resource.read(absolute, maxBytes: 128)
        async let locate = second.resolvedFile(absolute)
        let (rootBytes, resolved) = try await (read, locate)
        XCTAssertEqual(rootBytes, contents)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: resolved)), contents)
        let queries = await runner.repositoryRootQueries
        XCTAssertEqual(queries, 1, "Images and links share one real git lookup")
        file.refreshPreviewAssets()
        let refreshed = try await file.previewResource(in: root.path).read(absolute, maxBytes: 128)
        XCTAssertEqual(refreshed, contents)
        let refreshedQueries = await runner.repositoryRootQueries
        XCTAssertEqual(refreshedQueries, 2)
        file.retireContent()
    }

    func testSSHWorkspaceEnvironmentNamesCannotChangeShellControlFlow() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-ssh-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("injected")
        let dangerousKey = "TRIGGER; /usr/bin/touch \(RemoteCommands.quote(marker.path)); #"
        let values: [(key: String, value: String)] = [
            (dangerousKey, "literal-value"),
            ("-u", "leading-hyphen"),
            ("-S", "option-like-name"),
            ("中文 空格;$`\"", "emoji 🙂 $PATH `echo broken` \" \\ \nline"),
            ("line\nbreak", "actual\nnewline"),
            ("NORMAL", "ordinary"),
        ]
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture(), timeout: 5)
        for (key, value) in values {
            for bounded in [false, true] {
                let argv = ["/usr/bin/python3", "-c",
                            "import os,sys; sys.stdout.buffer.write(os.environ[sys.argv[1]].encode('utf-8'))",
                            key]
                let result: WorkspaceRunResult
                if bounded {
                    result = try await backend.runLimited(
                        argv: argv, cwd: directory.path, env: [key: value], stdin: nil,
                        timeout: 5, stdoutLimit: 65_536, stderrLimit: 65_536)
                } else {
                    result = try await backend.run(
                        argv: argv, cwd: directory.path, env: [key: value],
                        stdin: nil, timeout: 5)
                }
                XCTAssertEqual(result.status, 0, "key \(key), bounded \(bounded)")
                XCTAssertEqual(result.stdout, Data(value.utf8),
                               "Environment key and value must round-trip literally")
                XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                               "An environment name must never execute an extra shell statement")
            }
        }
        for invalidKey in ["", "A=B", "NUL\u{0000}name"] {
            for bounded in [false, true] {
                do {
                    let argv = ["/usr/bin/true"]
                    if bounded {
                        _ = try await backend.runLimited(
                            argv: argv, cwd: nil, env: [invalidKey: "v"], stdin: nil,
                            timeout: 5, stdoutLimit: 65_536, stderrLimit: 65_536)
                    } else {
                        _ = try await backend.run(
                            argv: argv, cwd: nil, env: [invalidKey: "v"], stdin: nil,
                            timeout: 5)
                    }
                    XCTFail("Environment names containing '=' or empty must be rejected")
                } catch let error as NSError {
                    XCTAssertEqual(error.domain, NSPOSIXErrorDomain)
                    XCTAssertEqual(error.code, Int(EINVAL))
                }
            }
        }
    }

    func testSSHReadUsesTheActualBoundedRunnerForFiniteRequests() async throws {
        let runner = ReadLimitProbe()
        let backend = SSHWorkspaceBackend(runner: runner)
        do {
            _ = try await backend.read(path: "/fixture/file.txt", maxBytes: 12)
            XCTFail("A remote 13-byte result exceeds the requested 12-byte limit")
        } catch WorkspaceError.tooLarge {}
        let bound = await runner.requestedStdoutLimit
        XCTAssertEqual(bound, 13)
        let prefix = try await backend.readPrefix(path: "/fixture/file.txt", maxBytes: 12)
        XCTAssertEqual(prefix.count, 12)
        let prefixBound = await runner.requestedStdoutLimit
        XCTAssertEqual(prefixBound, 12)
    }

    func testSSHReadRejectsSpecialFilesAndNULPathWithoutBlocking() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-ssh-read-kind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let regular = directory.appendingPathComponent("file.txt")
        let linked = directory.appendingPathComponent("file-link")
        let fifo = directory.appendingPathComponent("pipe")
        let fifoLink = directory.appendingPathComponent("pipe-link")
        let emptyFile = directory.appendingPathComponent("empty")
        try Data("hello".utf8).write(to: regular)
        try Data().write(to: emptyFile)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: regular)
        try FileManager.default.createSymbolicLink(at: fifoLink, withDestinationURL: fifo)
        XCTAssertEqual(mkfifo(fifo.path, mode_t(0o600)), 0)

        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture(), timeout: 2)
        let linkedBytes = try await backend.read(path: linked.path, maxBytes: 5)
        XCTAssertEqual(linkedBytes, Data("hello".utf8))
        let emptyBytes = try await backend.read(path: emptyFile.path, maxBytes: 0)
        XCTAssertEqual(emptyBytes, Data())
        let prefix = try await backend.readPrefix(path: linked.path, maxBytes: 3)
        XCTAssertEqual(prefix, Data("hel".utf8))
        let completePrefix = try await backend.readPrefix(path: linked.path, maxBytes: 20)
        XCTAssertEqual(completePrefix, Data("hello".utf8))
        for path in [directory.path, fifo.path, fifoLink.path, "/dev/null"] {
            let started = ProcessInfo.processInfo.systemUptime
            do {
                _ = try await backend.read(path: path, maxBytes: 64)
                XCTFail("Nonregular remote path must not succeed: \(path)")
            } catch let error as NSError {
                XCTAssertEqual(error.domain, NSPOSIXErrorDomain, path)
                XCTAssertEqual(error.code, Int(ENOTSUP), path)
            }
            do {
                _ = try await backend.readPrefix(path: path, maxBytes: 64)
                XCTFail("Nonregular remote path must not expose a prefix: \(path)")
            } catch let error as NSError {
                XCTAssertEqual(error.domain, NSPOSIXErrorDomain, path)
                XCTAssertEqual(error.code, Int(ENOTSUP), path)
            }
            XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 1.5,
                              "FIFO or device access must not wait for an SSH timeout")
        }
        for (path, limit) in [(regular.path + "\u{0000}suffix", 8),
                              (regular.path, -1), (regular.path, Int.max)] {
            do {
                _ = try await backend.read(path: path, maxBytes: limit)
                XCTFail("Invalid read arguments must not run a truncated command")
            } catch let error as NSError {
                XCTAssertEqual(error.domain, NSPOSIXErrorDomain)
                XCTAssertEqual(error.code, Int(EINVAL))
            }
        }
    }

    func testSSHStatDetectsRegularFileAndSymlinkOnMacBSDStat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let regular = root.appendingPathComponent("script.sh")
        let link = root.appendingPathComponent("symlink")
        try Data("abcd".utf8).write(to: regular)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: regular.path)
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        let actual = try await backend.stat(path: regular.path)
        XCTAssertEqual(actual?.size, 4)
        XCTAssertEqual(actual?.isRegular, true)
        let symbolic = try await backend.stat(path: link.path)
        XCTAssertEqual(symbolic?.isSymlink, true)
        XCTAssertEqual(symbolic?.isRegular, true)
        XCTAssertEqual(symbolic?.size, 4)
    }

    func testSSHBackendEnforcesByteLimitAndPreservesBinaryWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        let limit = 32 << 20
        for length in [0, 1, (8 << 20) - 1, 8 << 20, (8 << 20) + 1,
                       16 << 20, limit - 1, limit, limit + 1, 64 << 20] {
            let path = root.appendingPathComponent("file' 中文 \(length).bin")
            let bytes = Data(repeating: 0x41, count: length)
            try bytes.write(to: path)
            if length <= limit {
                let received = try await backend.read(path: path.path, maxBytes: limit)
                XCTAssertEqual(received, bytes)
            } else {
                do {
                    _ = try await backend.read(path: path.path, maxBytes: limit)
                    XCTFail("Remote read must reject maxBytes + 1")
                } catch WorkspaceError.tooLarge {}
            }
        }
        let target = root.appendingPathComponent("atomic' 二进制.bin")
        try Data("old".utf8).write(to: target)
        let replacement = Data([0x00, 0xFF, 0x0A, 0x80, 0x22, 0x27])
        try await backend.write(path: target.path, data: replacement)
        XCTAssertEqual(try Data(contentsOf: target), replacement)
        let reloaded = try await backend.read(path: target.path, maxBytes: 6)
        XCTAssertEqual(reloaded, replacement)
        do {
            _ = try await backend.read(path: root.appendingPathComponent("missing").path, maxBytes: limit)
            XCTFail("Expected remote not-found failure")
        } catch WorkspaceError.notFound {}

        let failing = ScriptedCommandRunnerFixture()
        let disconnected = SSHWorkspaceBackend(runner: failing)
        await failing.set(255, output: "", error: "Disconnected")
        do {
            _ = try await disconnected.read(path: target.path, maxBytes: limit)
            XCTFail("Connection loss must propagate")
        } catch let error as RemoteCommandFailure {
            XCTAssertEqual(error.status, 255)
        }
    }

    func testSSHUploadVerificationRejectsTruncatedCorruptedAndAppendedStdin() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("quoted' 中文.bin")
        let original = Data("old whole bytes".utf8)
        let replacement = Data(repeating: 0x41, count: 100_000) + Data("末尾🙂".utf8)
        let runner = LocalShellRunnerFixture()
        let backend = SSHWorkspaceBackend(runner: runner, timeout: 10)
        for fault in [LocalShellRunnerFixture.WritePayloadFault.truncated,
                      .corrupted, .appended] {
            try original.write(to: path)
            await runner.corruptNextAtomicWrite(fault)
            do {
                try await backend.write(path: path.path, data: replacement)
                XCTFail("Receiver must never publish altered payload \(fault)")
            } catch let error as RemoteCommandFailure {
                XCTAssertNotEqual(error.status, 0)
            }
            XCTAssertEqual(try Data(contentsOf: path), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                           [path.lastPathComponent], "Failed upload must remove private staging")
        }
        try await backend.write(path: path.path, data: replacement)
        XCTAssertEqual(try Data(contentsOf: path), replacement)
    }

    func testSSHConditionalWriteRejectsLateTargetOverwriteAfterStaging() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("remote' 中🙂.txt")
        let original = Data("source version".utf8)
        let competitor = "rival! version"
        XCTAssertEqual(original.count, Data(competitor.utf8).count)
        try original.write(to: path)
        let runner = LocalShellRunnerFixture()
        await runner.mutateTargetAfterStaging(competitor)
        let backend = SSHWorkspaceBackend(runner: runner, timeout: 10)
        do {
            try await backend.write(path: path.path, data: Data("Bailey revision".utf8),
                                    ifUnchanged: WorkspaceFileVersion(data: original))
            XCTFail("The second source check must reject external edits after staging")
        } catch WorkspaceError.changedExternally {}
        XCTAssertEqual(try Data(contentsOf: path), Data(competitor.utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       [path.lastPathComponent])
    }

    @MainActor
    func testSSHFileTabReadBackAfterLostWriteAcknowledgement() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("remote-ack.txt")
        try Data("previous version".utf8).write(to: path)
        let runner = LocalShellRunnerFixture()
        let backend = SSHWorkspaceBackend(runner: runner, timeout: 10)
        let file = FileTab(path: path.path, backend: backend, workspaceIdentity: nil)
        try await file.waitForText()
        file.autoSaveSuspendedForClose = true
        file.text = "new complete version 中文"
        await runner.loseNextWriteAcknowledgement()
        await file.save()
        XCTAssertEqual(try Data(contentsOf: path), Data("new complete version 中文".utf8))
        XCTAssertFalse(file.isDirty, "Read-back of the exact published bytes confirms success")
        XCTAssertNil(file.saveError)
        file.text = "subsequent write"
        await file.save()
        XCTAssertFalse(file.isDirty)
        XCTAssertEqual(try Data(contentsOf: path), Data("subsequent write".utf8))
    }

    func testSSHAtomicSaveNeverWritesThroughPreexistingTempSymlink() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-atomic-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let victim = folder.appendingPathComponent("other.txt")
        let target = folder.appendingPathComponent("quote' 中文 target.txt")
        let oldTemporary = URL(fileURLWithPath: target.path + ".bailey-tmp")
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        try Data("victim must survive".utf8).write(to: victim)
        try Data("original".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: oldTemporary, withDestinationURL: victim)
        try await backend.write(path: target.path, data: Data("replacement".utf8))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "replacement")
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "victim must survive",
                       "Writing a target must not follow a stale sibling temp symlink")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: oldTemporary.path),
                       victim.path, "A preexisting unrelated entry must not be removed either")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)),
                       Set(["other.txt", "quote' 中文 target.txt", "quote' 中文 target.txt.bailey-tmp"]))
    }

    func testSSHAtomicSavePublishesOneWholeVersionUnderConcurrentWrites() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-concurrent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("shared.txt")
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        let a = Data(repeating: 0x41, count: 512 * 1_024)
        let b = Data(repeating: 0x42, count: 512 * 1_024)
        try Data("before".utf8).write(to: target)
        async let first: Void = backend.write(path: target.path, data: a)
        async let second: Void = backend.write(path: target.path, data: b)
        try await first
        try await second
        let final = try Data(contentsOf: target)
        XCTAssertTrue(final == a || final == b, "Last complete save must win atomically")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       ["shared.txt"], "Each transaction must clean up only its own staging files")
    }

    func testSSHAtomicSaveInterruptedBeforePublishKeepsOldBytesAndCleansPrivateStage() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-abort-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("target.txt")
        try Data("original".utf8).write(to: target)
        let runner = LocalShellRunnerFixture()
        await runner.interruptAtomicSaveAfterStaging()
        let backend = SSHWorkspaceBackend(runner: runner)
        do {
            try await backend.write(path: target.path, data: Data(repeating: 0x41, count: 256 * 1_024))
            XCTFail("An incomplete publish cannot be reported as success")
        } catch let error as RemoteCommandFailure {
            XCTAssertEqual(error.status, 70, "The fixture must abort the real post-write script")
        }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "original")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       ["target.txt"], "Failure must retire its own uncommitted staging directory")
    }

    func testSSHSaveSupportsLongLegalFileName() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-ssh-long-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent(String(repeating: "b", count: 240) + ".txt")
        let baseline = Data("before".utf8)
        let updated = Data("after".utf8)
        try baseline.write(to: target)
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        try await backend.write(path: target.path, data: updated,
                                ifUnchanged: WorkspaceFileVersion(data: baseline))
        XCTAssertEqual(try Data(contentsOf: target), updated)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       [target.lastPathComponent])
    }

    func testSSHAtomicSaveRejectsDirectoryWithoutMovingContentInside() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-target-directory-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appendingPathComponent("marker.txt")
        try Data("keep".utf8).write(to: marker)
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        do {
            try await backend.write(path: directory.path, data: Data("unwanted".utf8))
            XCTFail("Saving a text file onto a directory must fail")
        } catch {}
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "keep")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path),
                       ["marker.txt"], "A failed save must not publish a child file")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path),
                       ["target"], "Failed transaction must not leave staging artifacts")
    }

    func testSSHAtomicSavePreservesModeAndReplacesSymlinkEntryNotItsTarget() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-mode-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        let target = folder.appendingPathComponent("source.sh")
        try Data("old".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o754], ofItemAtPath: target.path)
        try await backend.write(path: target.path, data: Data("new".utf8))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.uint16Value, 0o754)
        let victim = folder.appendingPathComponent("victim")
        let linked = folder.appendingPathComponent("linked")
        try Data("untouched".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: victim)
        try await backend.write(path: linked.path, data: Data("new link contents".utf8))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "untouched")
        XCTAssertEqual(try String(contentsOf: linked, encoding: .utf8), "new link contents")
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: linked.path))

        let directory = folder.appendingPathComponent("directory")
        let directoryLink = folder.appendingPathComponent("directory-link")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: directory)
        try await backend.write(path: directoryLink.path, data: Data("not inside".utf8))
        XCTAssertEqual(try String(contentsOf: directoryLink, encoding: .utf8), "not inside")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty,
                      "Publishing at a symlink to a directory must replace the link, not write inside it")

        let fresh = folder.appendingPathComponent("fresh file.txt")
        try await backend.write(path: fresh.path, data: Data())
        XCTAssertEqual(try Data(contentsOf: fresh), Data())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
                       ["directory", "directory-link", "fresh file.txt", "linked", "source.sh", "victim"])
    }

    func testRemoteWorkspaceCopyStagesAndRejectsOccupiedTargets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source '中文")
        let target = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("a.txt")
        let payload = Data([0, 255, 10, 64, 128])
        try payload.write(to: file)
        let nested = source.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try payload.write(to: nested.appendingPathComponent("child"))
        let link = source.appendingPathComponent("broken-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())

        try await backend.copy(from: file.path, to: target.appendingPathComponent("copy.txt").path)
        try await backend.copy(from: nested.path, to: target.appendingPathComponent("copied-folder").path)
        try await backend.copy(from: link.path, to: target.appendingPathComponent("copied-link").path)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("copy.txt")), payload)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("copied-folder/child")), payload)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(
            atPath: target.appendingPathComponent("copied-link").path
        ), "missing")
        let occupied = target.appendingPathComponent("copy.txt")
        do {
            try await backend.copy(from: file.path, to: occupied.path)
            XCTFail("Remote copy must never silently skip or replace an occupied destination")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: occupied), payload)
        do {
            try await backend.copy(from: root.appendingPathComponent("absent").path,
                                   to: target.appendingPathComponent("absent").path)
            XCTFail("A missing remote source must not silently create a copy")
        } catch WorkspaceError.notFound {}
        let dangling = target.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "absent")
        do {
            try await backend.copy(from: file.path, to: dangling.path)
            XCTFail("A dangling destination symlink is still an occupied name")
        } catch {}
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path), "absent")
        do {
            try await backend.copy(from: nested.path, to: nested.appendingPathComponent("child-copy").path)
            XCTFail("Remote recursive self-copy must be rejected")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: nested.appendingPathComponent("child-copy").path))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: target.path)),
                       Set(["copy.txt", "copied-folder", "copied-link", "dangling"]))
    }

    func testRemoteDeleteReportsMissingPathsAndUnlinksOnlySymlinkEntry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target.txt")
        let link = root.appendingPathComponent("link.txt")
        try Data("safe".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(atPath: link.path,
                                                   withDestinationPath: target.path)
        let backend = SSHWorkspaceBackend(runner: LocalShellRunnerFixture())
        try await backend.delete(paths: [link.path])
        XCTAssertEqual(try Data(contentsOf: target), Data("safe".utf8))
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        do {
            try await backend.delete(paths: [link.path])
            XCTFail("Deleting a vanished remote entry must not be reported as success")
        } catch {}
        do {
            try await backend.delete(paths: [root.appendingPathComponent("absent").path])
            XCTFail("rm should reject a missing path instead of silently succeeding")
        } catch {}
    }

    func testSSHStartupDestinationSeparatorKeepsRemoteCommandsUnfollowable() {
        XCTAssertEqual(BaileySSHPassthrough.classify(["-tt", "--", "windows"]), .interactiveSession)
        XCTAssertEqual(BaileySSHPassthrough.classify(["--", "windows", "git", "status"]), .notFollowable)
        XCTAssertEqual(BaileySSHPassthrough.classify(["--"]), .notFollowable)
        XCTAssertEqual(BaileySSHPassthrough.classify(["-tt", "windows", "git status"]), .notFollowable)
        XCTAssertEqual(BaileySSHPassthrough.classify(["-S", "/tmp/user-master", "windows"]), .notFollowable)
    }

    func testShellQuotingAndFileCommands() throws {
        XCTAssertEqual(RemoteCommands.quote("/home/ubuntu/bailey probe"), "'/home/ubuntu/bailey probe'")
        XCTAssertEqual(RemoteCommands.quote("it's"), #"'it'"'"'s'"#)

        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let file = fixture.appendingPathComponent("quote' space.txt")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", RemoteCommands.createFileCommand(path: file.path)]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(RemoteCommands.atomicWriteCommand(path: "/tmp/x", expectedBytes: 1, sha256: String(repeating: "a", count: 64)).contains("chmod --reference="))
        XCTAssertTrue(RemoteCommands.atomicWriteCommand(path: "/tmp/x", expectedBytes: 1, sha256: String(repeating: "a", count: 64)).contains("mv -f"))
    }

    func testSSHFileRenamePreservesDanglingSymlinksAndRejectsOccupiedDestinations() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let runner = LocalShellRunnerFixture()
        let backend = SSHWorkspaceBackend(runner: runner)
        let missing = fixture.appendingPathComponent("missing")
        let broken = fixture.appendingPathComponent("broken")
        let moved = fixture.appendingPathComponent("moved")
        try FileManager.default.createSymbolicLink(at: broken, withDestinationURL: missing)
        try await backend.rename(from: broken.path, to: moved.path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: moved.path), missing.path)
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: broken.path))

        let source = fixture.appendingPathComponent("source")
        let occupied = fixture.appendingPathComponent("occupied")
        try Data("preserve".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: occupied, withDestinationURL: missing)
        do {
            try await backend.rename(from: source.path, to: occupied.path)
            XCTFail("A dangling destination is still occupied and must not be overwritten")
        } catch {}
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "preserve")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: occupied.path), missing.path)

        // Two hard links share an inode but are different directory entries.
        // Treating equal inode numbers as permission to overwrite loses a name.
        let hardSource = fixture.appendingPathComponent("hard-source")
        let hardDestination = fixture.appendingPathComponent("hard-destination")
        try Data("shared payload".utf8).write(to: hardSource)
        try FileManager.default.linkItem(at: hardSource, to: hardDestination)
        do {
            try await backend.rename(from: hardSource.path, to: hardDestination.path)
            XCTFail("Identical inode does not authorize replacing a separate hard-link entry")
        } catch {}
        XCTAssertEqual(try String(contentsOf: hardSource, encoding: .utf8), "shared payload")
        XCTAssertEqual(try String(contentsOf: hardDestination, encoding: .utf8), "shared payload")

        // Another process can create the destination after the shell check.
        let racingSource = fixture.appendingPathComponent("racing-source")
        let racingTarget = fixture.appendingPathComponent("racing-target")
        try Data("original source".utf8).write(to: racingSource)
        await runner.insertDestinationImmediatelyBeforeMove(racingTarget.path)
        do {
            try await backend.rename(from: racingSource.path, to: racingTarget.path)
            XCTFail("A destination created during rename may not be overwritten")
        } catch {}
        XCTAssertEqual(try String(contentsOf: racingSource, encoding: .utf8), "original source")
        XCTAssertEqual(try String(contentsOf: racingTarget, encoding: .utf8), "concurrent target")

        let directoryRaceSource = fixture.appendingPathComponent("race-directory-source")
        let directoryRaceDestination = fixture.appendingPathComponent("race-directory-destination")
        try Data("must not move into folder".utf8).write(to: directoryRaceSource)
        await runner.insertDestinationImmediatelyBeforeMove(directoryRaceDestination.path, asDirectory: true)
        do {
            try await backend.rename(from: directoryRaceSource.path, to: directoryRaceDestination.path)
            XCTFail("Concurrent directory creation cannot convert rename into move-inside-directory")
        } catch {}
        XCTAssertEqual(try String(contentsOf: directoryRaceSource, encoding: .utf8), "must not move into folder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directoryRaceDestination.path), [])

        let directorySource = fixture.appendingPathComponent("race-source-folder")
        let destinationDirectory = fixture.appendingPathComponent("race-target-folder")
        try FileManager.default.createDirectory(at: directorySource, withIntermediateDirectories: true)
        try Data("nested content".utf8).write(to: directorySource.appendingPathComponent("nested.txt"))
        await runner.insertDestinationImmediatelyBeforeMove(destinationDirectory.path, asDirectory: true)
        do {
            try await backend.rename(from: directorySource.path, to: destinationDirectory.path)
            XCTFail("Concurrent directory creation cannot move a source directory into another directory")
        } catch {}
        XCTAssertEqual(try String(contentsOf: directorySource.appendingPathComponent("nested.txt"), encoding: .utf8),
                       "nested content")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destinationDirectory.path), [])

        for signal in [false, true] {
            let interruptedSource = fixture.appendingPathComponent("interrupted-source-\(signal)")
            let interruptedTarget = fixture.appendingPathComponent("interrupted-hardlink-\(signal)")
            try Data("interrupt-safe".utf8).write(to: interruptedSource)
            try FileManager.default.linkItem(at: interruptedSource, to: interruptedTarget)
            await runner.interruptDuringCaseOnlyRename(signal: signal)
            do {
                try await backend.rename(from: interruptedSource.path, to: interruptedTarget.path)
                XCTFail("An interrupted staged rename must fail")
            } catch {}
            XCTAssertEqual(try String(contentsOf: interruptedSource, encoding: .utf8), "interrupt-safe")
            XCTAssertEqual(try String(contentsOf: interruptedTarget, encoding: .utf8), "interrupt-safe")
            let residual = try FileManager.default.contentsOfDirectory(atPath: fixture.path)
            XCTAssertFalse(residual.contains { $0.hasPrefix(".bailey-rename.") })
        }

        let escaped = fixture.appendingPathComponent("-quotes'\tnewline\n😀")
        let escapedTarget = fixture.appendingPathComponent("-renamed'\n😀")
        try Data("special path payload".utf8).write(to: escaped)
        try await backend.rename(from: escaped.path, to: escapedTarget.path)
        XCTAssertEqual(try String(contentsOf: escapedTarget, encoding: .utf8), "special path payload")
        XCTAssertFalse(FileManager.default.fileExists(atPath: escaped.path))

        let missingSource = fixture.appendingPathComponent("absent-source")
        do {
            try await backend.rename(from: missingSource.path, to: fixture.appendingPathComponent("absent-target").path)
            XCTFail("A nonexistent remote source must fail")
        } catch WorkspaceError.notFound {}

        let lowerLink = fixture.appendingPathComponent("dangling-lower")
        let upperLink = fixture.appendingPathComponent("DANGLING-LOWER")
        try FileManager.default.createSymbolicLink(at: lowerLink, withDestinationURL: missing)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: upperLink.path)) == missing.path {
            try await backend.rename(from: lowerLink.path, to: upperLink.path)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: upperLink.path), missing.path)
            let present = try FileManager.default.contentsOfDirectory(atPath: fixture.path)
            XCTAssertTrue(present.contains("DANGLING-LOWER"))
            XCTAssertFalse(present.contains("dangling-lower"))
        }

        let lower = fixture.appendingPathComponent("case.txt")
        let upper = fixture.appendingPathComponent("Case.txt")
        try Data("case preserved".utf8).write(to: lower)
        if FileManager.default.fileExists(atPath: upper.path) {
            try await backend.rename(from: lower.path, to: upper.path)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.path).filter {
                $0.lowercased() == "case.txt"
            }, ["Case.txt"])
        }
    }

    func testDirectoryStatAndProcessParsers() {
        let listing = Data("f\tf\tscript.sh\0d\td\tsub\0l\td\tlink-to-sub\0l\tL\tbroken\0".utf8)
        let entries = RemoteCommands.parseDirectoryListing(listing)
        XCTAssertEqual(entries, [
            WorkspaceEntry(name: "script.sh", isDirectory: false, isSymlink: false),
            WorkspaceEntry(name: "sub", isDirectory: true, isSymlink: false),
            WorkspaceEntry(name: "link-to-sub", isDirectory: true, isSymlink: true),
            WorkspaceEntry(name: "broken", isDirectory: false, isSymlink: true),
        ])

        let stat = RemoteCommands.parseStat("regular file\t29\t1788328250\t755\nregular file\t29\t1788328250\t755")
        XCTAssertEqual(stat?.mode, 0o755)
        XCTAssertEqual(stat?.stat.size, 29)
        XCTAssertEqual(stat?.stat.isRegular, true)
        XCTAssertEqual(stat?.stat.isSymlink, false)

    }

    func testGitBatchParsers() {
        let input = RemoteCommands.untrackedLineCountsInput(paths: ["/a b", "/c"])
        XCTAssertEqual(input, Data("/a b\u{0}/c\u{0}".utf8))
        let counts = RemoteCommands.parseUntrackedLineCounts("3\t27\t1\n1\t0\t1\n",
            maximumFiles: 2, totalByteBudget: 27, perFileByteCap: 27)!
        XCTAssertEqual(counts.count, 2)
        XCTAssertEqual(counts[0].bytesRead, 27)
        XCTAssertEqual(counts[0].lines, 3)

        var batch = Data("/repo".utf8)
        batch.append(Data("\nTAG-1 root 0\n".utf8))
        batch.append(Data([0x61, 0x00, 0x62]))
        batch.append(Data("\nTAG-1 st 1\n".utf8))
        let parsed = RemoteCommands.parseBatch(batch, tag: "TAG-1")
        XCTAssertEqual(parsed["root"]?.status, 0)
        XCTAssertEqual(parsed["st"]?.stdout, Data([0x61, 0x00, 0x62]))

    }

    func testUntrackedCountsRejectForgedFilenameRecordsAndNegativeCounts() {
        for output in ["-1\t-1\t/repo/file\n", "0\t0\t/repo/file\n99999999\t0\tforged\n",
                       "99999999\t0\t1\n", "1\t20\t1\n", "0\t0\t0", "0\t0\t2\n",
                       "0\t8\t1\n0\t8\t1\n", "1\t1\t1\n\n"] {
            XCTAssertNil(RemoteCommands.parseUntrackedLineCounts(output,
                maximumFiles: 2, totalByteBudget: 10, perFileByteCap: 8), output)
        }
    }

    func testUntrackedCountScriptPreservesUnusualNamesAndBoundsRealReads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("name\n99999999\t0\t1")
        let empty = directory.appendingPathComponent("empty")
        let binary = directory.appendingPathComponent("binary")
        let lateNul = directory.appendingPathComponent("late-nul")
        let link = directory.appendingPathComponent("link")
        let large = directory.appendingPathComponent("large")
        try Data("one\ntwo".utf8).write(to: source)
        try Data().write(to: empty)
        try Data(repeating: 0, count: 20_000).write(to: binary)
        try (Data(repeating: 65, count: 8_000) + Data([0, 10])).write(to: lateNul)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        try Data(repeating: 65, count: 20_001).write(to: large)
        let paths = [source, empty, binary, lateNul, link, large].map(\.path)
        let script = RemoteCommands.untrackedLineCountsCommand(totalByteBudget: 40_000, perFileByteCap: 20_000)
            .replacingOccurrences(of: "stat -c %s --", with: "stat -f %z --")
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/bin/sh", "-c", script], cwd: nil, env: nil,
            stdin: RemoteCommands.untrackedLineCountsInput(paths: paths), timeout: 10
        )
        XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
        let output = String(decoding: result.stdout, as: UTF8.self)
        let counts = try XCTUnwrap(RemoteCommands.parseUntrackedLineCounts(output,
            maximumFiles: paths.count, totalByteBudget: 40_000, perFileByteCap: 20_000))
        XCTAssertEqual(counts.map(\.lines), [2, 0, 0, 1, 1, 0])
        XCTAssertEqual(counts.map(\.bytesRead), [7, 0, 8_000, 8_002, 0, 0])
        XCTAssertEqual(counts.map(\.complete), [true, true, true, true, true, false])
        for (index, url) in [source, empty, binary, lateNul, link, large].enumerated() {
            let local = try GitStatusModel.textLineCount(at: url, maximumBytes: 20_000,
                deadline: Date().addingTimeInterval(10))
            XCTAssertEqual(local.lines, counts[index].lines)
            XCTAssertEqual(local.bytesRead, counts[index].bytesRead)
            XCTAssertEqual(local.complete, counts[index].complete)
        }
        XCTAssertFalse(output.contains(source.path))
    }

    func testLocalLineReaderNeverReadsPastRemainingBudgetAndPropagatesFailure() throws {
        for cap in [0, 3, 7_999, 8_000, 8_001, 100_001] {
            var offset = 0
            let count = try GitStatusModel.countTextLines(maximumBytes: cap) { requested in
                XCTAssertLessThanOrEqual(requested, cap - offset)
                XCTAssertGreaterThan(requested, 0)
                offset += requested
                return Data(repeating: 10, count: requested)
            }
            XCTAssertEqual(count.lines, cap)
            XCTAssertEqual(count.bytesRead, cap)
            XCTAssertEqual(offset, cap)
        }
        var reads = 0
        XCTAssertThrowsError(try GitStatusModel.countTextLines(maximumBytes: 9_000) { requested in
            reads += 1
            if reads == 2 { throw WorkspaceError.notFound }
            return Data(repeating: 65, count: requested)
        })
    }

    func testRemoteCountBudgetSurvivesGrowthAfterStatAndCapsTheProbe() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("growing")
        let next = directory.appendingPathComponent("next")
        let marker = directory.appendingPathComponent("grow-once")
        try Data("a".utf8).write(to: file)
        try Data("b".utf8).write(to: next)
        try Data().write(to: marker)
        let growing = """
            stat() {
            /usr/bin/stat -f %z -- "$4"
            if [ -e "\(marker.path)" ]; then
            /bin/rm "\(marker.path)"; printf "0123456789" >> "$4"
            fi
            }
            """
        let command = RemoteCommands.untrackedLineCountsCommand(totalByteBudget: 3, perFileByteCap: 3)
        let script = command.replacingOccurrences(of: "set -o pipefail", with: growing + "\nset -o pipefail")
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/bin/sh", "-c", script], cwd: nil, env: nil,
            stdin: RemoteCommands.untrackedLineCountsInput(paths: [file.path, next.path]), timeout: 10
        )
        XCTAssertEqual(result.status, 0, String(decoding: result.stderr, as: UTF8.self))
        let counts = try XCTUnwrap(RemoteCommands.parseUntrackedLineCounts(
            String(decoding: result.stdout, as: UTF8.self), maximumFiles: 2,
            totalByteBudget: 3, perFileByteCap: 3))
        XCTAssertEqual(counts.count, 1)
        XCTAssertEqual(counts.first?.bytesRead, 3)
        XCTAssertEqual(counts.first?.lines, 0)
        XCTAssertEqual(counts.first?.complete, false)
        XCTAssertEqual(try Data(contentsOf: file).count, 11)
    }

    func testUntrackedDirectoryDoesNotFailTheRemoteSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = try await LocalWorkspaceBackend.shared.run(
            argv: ["/bin/sh", "-c", RemoteCommands.untrackedLineCountsCommand(
                totalByteBudget: 10, perFileByteCap: 10)], cwd: nil, env: nil,
            stdin: RemoteCommands.untrackedLineCountsInput(paths: [directory.path]), timeout: 10)
        XCTAssertEqual(result.status, 0)
        let counts = try XCTUnwrap(RemoteCommands.parseUntrackedLineCounts(
            String(decoding: result.stdout, as: UTF8.self), maximumFiles: 1,
            totalByteBudget: 10, perFileByteCap: 10))
        XCTAssertEqual(counts.count, 1)
        XCTAssertEqual(counts.first?.lines, 0)
        XCTAssertEqual(counts.first?.bytesRead, 0)
        XCTAssertEqual(counts.first?.complete, false)
    }

    func testBatchDirectoryListingKeepsFailuresIndependent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let one = root.appendingPathComponent("dir' one")
        let two = root.appendingPathComponent("二")
        try FileManager.default.createDirectory(at: one, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: two, withIntermediateDirectories: true)
        try Data().write(to: one.appendingPathComponent("a\nline.txt"))
        try Data().write(to: two.appendingPathComponent("b.txt"))

        let runner = BatchDirectoryRunnerFixture()
        let paths = [one.path, root.appendingPathComponent("missing").path, two.path]
        await runner.configure(paths: paths, entries: [
            [WorkspaceEntry(name: "a\nline.txt", isDirectory: false, isSymlink: false)],
            nil,
            [WorkspaceEntry(name: "b.txt", isDirectory: false, isSymlink: false)],
        ])
        let backend = SSHWorkspaceBackend(runner: runner)
        let result = await backend.list(directories: paths)
        XCTAssertEqual(result[one.path]?.map(\.name), ["a\nline.txt"])
        XCTAssertEqual(result[two.path]?.map(\.name), ["b.txt"])
        XCTAssertNil(result[root.appendingPathComponent("missing").path])
        let calls = await runner.calls
        XCTAssertEqual(calls, 1)
    }

    func testLocalPortProbe() throws {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(socketFD, 0)
        defer { close(socketFD) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socketFD, $0, length) == 0 && listen(socketFD, 1) == 0
                    && getsockname(socketFD, $0, &length) == 0
            }
        }
        guard listening else { return XCTFail("Could not bind loopback fixture") }
        let port = UInt16(bigEndian: address.sin_port)
        XCTAssertFalse(RemoteCommands.isLocalPortFree(port))
        XCTAssertFalse(RemoteCommands.isLocalPortFree(0))
    }
}

import Darwin
import Foundation
import Observation
import XCTest
@testable import Bailey

final class RemoteLifetimeTests: XCTestCase {
    @MainActor
    func testExhaustedMultiplexBudgetDoesNotStartALivenessCheck() async {
        let connection = RemoteConnection(user: "fixture", host: "invalid", port: 2222,
            controlSocket: URL(fileURLWithPath: "/tmp/bailey-budget-" + UUID().uuidString), sshPID: 0)
        for budget: TimeInterval in [0, -1] {
            do {
                _ = try await connection.run(["true"], timeout: budget)
                XCTFail("Expected exhausted budget")
            } catch {
                guard case WorkspaceError.timedOut = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(connection.state, .connecting)
        }
    }

    @MainActor
    func testIsolatedSSHFailureDoesNotInvalidateSharedHostConnection() async throws {
        // An invalid hostname fails before network access, but still exercises
        // the real OpenSSH exit status and host connection publication.
        let host = "invalid host " + UUID().uuidString
        let normal = try await SSHHostCommandRunner(host: host).run(
            ["true"], stdin: nil, timeout: 3
        )
        XCTAssertEqual(normal.status, 255)
        XCTAssertEqual(SSHHostWorkspaces.connectionState(for: host), false)
        SSHHostWorkspaces.setConnected(true, for: host)
        let revision = SSHHostWorkspaces.connectionRevision(for: host)

        let isolated = try await SSHHostCommandRunner(
            host: host, socket: "/tmp/bailey-ssh-isolated-\(UUID().uuidString).sock"
        ).run(["true"], stdin: nil, timeout: 3)
        XCTAssertEqual(isolated.status, 255)
        XCTAssertEqual(SSHHostWorkspaces.connectionState(for: host), true)
        XCTAssertEqual(SSHHostWorkspaces.connectionRevision(for: host), revision,
                       "A separate SSH master cannot invalidate the workspace connection")
    }

    func testLargeSSHTransfersKeepDeadlineWhileMakingProgress() throws {
        let payload = Data(repeating: 0x41, count: 512 * 1024)
        let slowUpload = try ProcessRemoteCommandRunner.launch(
            sshPath: "/usr/bin/perl",
            arguments: ["-e", """
                my $n = 0;
                while (1) {
                    my $read = read(STDIN, my $chunk, 8192);
                    die "read failed" unless defined $read;
                    last if $read == 0;
                    $n += $read;
                    select undef, undef, undef, 0.03;
                }
                print $n;
                """],
            stdin: payload, timeout: 0.35
        )
        XCTAssertEqual(slowUpload.status, 0)
        XCTAssertEqual(slowUpload.stdout, Data(String(payload.count).utf8))

        let slowDownload = try ProcessRemoteCommandRunner.launch(
            sshPath: "/usr/bin/perl",
            arguments: ["-e", """
                $| = 1;
                for (1..32) {
                    print "x" x 8192;
                    select undef, undef, undef, 0.03;
                }
                """],
            stdin: nil, timeout: 0.35,
            stdoutLimit: 256 * 1024, stderrLimit: 1024
        )
        XCTAssertEqual(slowDownload.status, 0)
        XCTAssertEqual(slowDownload.stdout.count, 256 * 1024)
    }

    func testUnboundedSSHCommandKeepsTotalDeadlineDespiteOutput() throws {
        let start = Date()
        XCTAssertThrowsError(try ProcessRemoteCommandRunner.launch(
            sshPath: "/usr/bin/perl",
            arguments: ["-e", "$| = 1; for (1..40) { print '.'; select undef, undef, undef, 0.06; }"],
            stdin: nil, timeout: 0.35
        )) { error in
            guard case WorkspaceError.timedOut = error else {
                return XCTFail("Expected ordinary command timeout, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testLargeSSHTransferStillTimesOutWhenProgressStops() throws {
        let start = Date()
        XCTAssertThrowsError(try ProcessRemoteCommandRunner.launch(
            sshPath: "/usr/bin/perl",
            arguments: ["-e", "$| = 1; print 'start'; sleep 2;"],
            stdin: nil, timeout: 0.35,
            stdoutLimit: 256 * 1024, stderrLimit: 1024
        )) { error in
            guard case WorkspaceError.timedOut = error else {
                return XCTFail("Expected transfer inactivity timeout, got \(error)")
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
    }

    func testIndependentCommandRunnerPreservesStreamsAndBoundsPipes() throws {
        let normal = try ProcessRemoteCommandRunner.launch(
            sshPath: "/bin/sh",
            arguments: ["-c", "printf out; printf err >&2; cat"],
            stdin: Data("input".utf8),
            timeout: 2
        )
        XCTAssertEqual(normal.status, 0)
        XCTAssertEqual(normal.stdout, Data("outinput".utf8))
        XCTAssertEqual(normal.stderr, Data("err".utf8))

        let failure = try ProcessRemoteCommandRunner.launch(
            sshPath: "/bin/sh", arguments: ["-c", "exit 7"], stdin: nil, timeout: 2
        )
        XCTAssertEqual(failure.status, 7)

        let started = Date()
        let completed = try ProcessRemoteCommandRunner.launch(
            sshPath: "/bin/sh",
            arguments: ["-c", "(sleep 2) & printf retained"],
            stdin: nil, timeout: 1
        )
        XCTAssertEqual(completed.status, 0)
        XCTAssertEqual(completed.stdout, Data("retained".utf8))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCompletedSSHRunnerDoesNotWaitForInheritedOutputPipes() throws {
        let pidURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-remote-output-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let escaped = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        defer {
            if let text = try? String(contentsOf: pidURL, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = Darwin.kill(pid, SIGTERM)
            }
        }
        let started = Date()
        let result = try ProcessRemoteCommandRunner.launch(
            sshPath: "/bin/sh",
            arguments: ["-c", "/bin/sleep 4 & echo $! > \(escaped); printf out; printf err >&2"],
            stdin: nil, timeout: 2, stdoutLimit: 3, stderrLimit: 3
        )
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout, Data("out".utf8))
        XCTAssertEqual(result.stderr, Data("err".utf8))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCancelStopsTheActualRemoteCommandRunnerProcess() async throws {
        let started = Date()
        let command = Task.detached(priority: .utility) {
            try ProcessRemoteCommandRunner.launch(
                sshPath: "/bin/sleep", arguments: ["8"], stdin: nil, timeout: 4,
                stdoutLimit: 32, stderrLimit: 32
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        command.cancel()
        do {
            _ = try await command.value
            XCTFail("Cancelled SSH process must not return a successful result")
        } catch is CancellationError {
        } catch {
            XCTFail("Cancelled SSH process returned the wrong failure: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCompletedSSHCommandFailsPromptlyWhenDescendantHoldsUnwrittenInput() throws {
        let pidURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-remote-unread-input-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let escaped = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        defer {
            if let text = try? String(contentsOf: pidURL, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = Darwin.kill(pid, SIGTERM)
            }
        }
        let started = Date()
        do {
            _ = try ProcessRemoteCommandRunner.launch(
                sshPath: "/bin/sh",
                arguments: ["-c", "exec 3<&0; /bin/sleep 4 0<&3 >/dev/null 2>&1 & echo $! > \(escaped); exit 0"],
                stdin: Data(repeating: 0x62, count: 2 * 1024 * 1024), timeout: 2,
                stdoutLimit: 128, stderrLimit: 128
            )
            XCTFail("An SSH command cannot succeed with unwritten input")
        } catch RemoteConnectionError.commandFailed(let status, let message) {
            XCTAssertEqual(status, -1)
            XCTAssertFalse(message.isEmpty)
        } catch {
            XCTFail("Expected an incomplete-input command error, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCancelledRemoteInputWriterDoesNotWaitForInheritedPipeTimeout() async throws {
        let pidURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-remote-stdin-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let escaped = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let started = Date()
        let command = Task.detached(priority: .utility) {
            try ProcessRemoteCommandRunner.launch(
                sshPath: "/bin/sh",
                arguments: ["-c", "exec 3<&0; /bin/sleep 4 0<&3 >/dev/null 2>&1 & echo $! > \(escaped); /bin/sleep 0.5; exit 0"],
                stdin: Data(repeating: 0x62, count: 2 * 1024 * 1024), timeout: 3,
                stdoutLimit: 128, stderrLimit: 128
            )
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidURL.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { if Darwin.kill(pid, 0) == 0 { _ = Darwin.kill(pid, SIGTERM) } }
        command.cancel()
        do {
            _ = try await command.value
            XCTFail("Cancelled remote stdin writer must not report success")
        } catch is CancellationError {
        } catch {
            XCTFail("Cancelled remote stdin writer returned the wrong error: \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1,
                          "Remote stdout completion cannot conceal a stuck stdin writer")
    }

    func testCancelledRemoteRunnerReapsItsExactPID() async throws {
        let pidURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-remote-cancel-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        let path = "'" + pidURL.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let command = Task.detached(priority: .utility) {
            try ProcessRemoteCommandRunner.launch(
                sshPath: "/bin/sh",
                arguments: ["-c", "echo $$ > \(path); exec /bin/sleep 8"],
                stdin: nil, timeout: 5, stdoutLimit: 128, stderrLimit: 128
            )
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidURL.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let pidText = try String(contentsOf: pidURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(pidText))
        XCTAssertEqual(Darwin.kill(pid, 0), 0)
        command.cancel()
        do {
            _ = try await command.value
            XCTFail("Cancelled child must not succeed")
        } catch is CancellationError {
        }
        var exited = false
        for _ in 0..<50 {
            if Darwin.kill(pid, 0) == -1 && errno == ESRCH { exited = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(exited, "An abandoned SSH command must not leave its process running")
    }

    func testBoundedRemotePipeStopsBeforeLargeOutputIsCollected() throws {
        let exact = try ProcessRemoteCommandRunner.launch(
            sshPath: "/bin/sh", arguments: ["-c", "printf abcde; printf err >&2"],
            stdin: nil, timeout: 2, stdoutLimit: 5, stderrLimit: 3
        )
        XCTAssertEqual(exact.status, 0)
        XCTAssertEqual(exact.stdout, Data("abcde".utf8))
        XCTAssertEqual(exact.stderr, Data("err".utf8))

        let scripts = [
            "print STDOUT 'x' x (16 * 1024 * 1024)",
            "print STDERR 'e' x (16 * 1024 * 1024)",
            "$|=1; while (1) { print STDOUT 'a' x 4096; print STDERR 'b' x 4096 }",
        ]
        for script in scripts {
            let start = Date()
            let output = ProcessRemoteCommandRunner.run(
                sshPath: "/usr/bin/perl", arguments: ["-e", script],
                stdin: nil, timeout: 4, stdoutLimit: 4_096, stderrLimit: 4_096
            )
            XCTAssertEqual(output.status, -3, "An oversized stream must not publish success")
            XCTAssertLessThanOrEqual(output.stdout.count, 4_096)
            XCTAssertLessThanOrEqual(output.stderr.count, 4_096)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2,
                              "A rejected command must stop rather than drain the full stream")
            XCTAssertThrowsError(try ProcessRemoteCommandRunner.launch(
                sshPath: "/usr/bin/perl", arguments: ["-e", script],
                stdin: nil, timeout: 4, stdoutLimit: 4_096, stderrLimit: 4_096
            )) { error in
                guard case WorkspaceError.tooLarge = error else {
                    return XCTFail("Expected output limit, got \(error)")
                }
            }
        }

        let abnormal = try ProcessRemoteCommandRunner.launch(
            sshPath: "/bin/sh", arguments: ["-c", "printf abc; printf warning >&2; exit 7"],
            stdin: nil, timeout: 2, stdoutLimit: 8, stderrLimit: 16
        )
        XCTAssertEqual(abnormal.status, 7)
        XCTAssertEqual(abnormal.stdout, Data("abc".utf8))
        XCTAssertEqual(abnormal.stderr, Data("warning".utf8))
    }

    func testPrivateSSHSocketHandoffCompletesAcrossWorkerAndMainActor() async throws {
        let path = "/tmp/bailey-ssh-test-\(UUID().uuidString.prefix(8)).sock"
        let listener = try BaileySSHSocketServer(path: path) { request, reply in
            Task { @MainActor in
                reply(BaileySSHResponse(
                    socket: request.token == "valid" && request.host == "fixture.invalid"
                        ? "/tmp/fixture-master.sock" : nil
                ))
            }
        }
        let valid = BaileySSHRequest(
            token: "valid", terminalID: UUID().uuidString,
            user: "fixture", host: "fixture.invalid", port: 2222, pid: getpid()
        )
        let accepted = try await Task.detached {
            try BaileySSHSocketServer.exchange(path: path, request: valid, timeout: 3)
        }.value
        XCTAssertEqual(accepted.socket, "/tmp/fixture-master.sock")

        let rejected = BaileySSHRequest(
            token: "invalid", terminalID: valid.terminalID,
            user: valid.user, host: valid.host, port: valid.port, pid: valid.pid
        )
        let refused = try await Task.detached {
            try BaileySSHSocketServer.exchange(path: path, request: rejected, timeout: 3)
        }.value
        XCTAssertNil(refused.socket)
        withExtendedLifetime(listener) {}
    }

    @MainActor
    func testSSHStateAndWorkingDirectoryAreObserved() async {
        let connection = RemoteConnection(
            user: "fixture", host: "invalid", port: 2222,
            controlSocket: URL(fileURLWithPath: "/tmp/bailey-observation-fixture-missing"),
            sshPID: 0
        )
        let stateChanged = expectation(description: "SSH state observation")
        withObservationTracking({ _ = connection.state }) { stateChanged.fulfill() }
        connection.markConnected()
        await fulfillment(of: [stateChanged], timeout: 1)
        XCTAssertEqual(connection.state, .connected)

        let directoryChanged = expectation(description: "Remote directory observation")
        withObservationTracking({ _ = connection.workingDirectory }) {
            directoryChanged.fulfill()
        }
        connection.workingDirectory = "/repo"
        await fulfillment(of: [directoryChanged], timeout: 1)
        XCTAssertEqual(connection.workingDirectory, "/repo")

        connection.markDisconnected(reason: "fixture")
        connection.workingDirectory = "/repo/project"
        XCTAssertEqual(connection.state, .disconnected)
        XCTAssertEqual(connection.workspaceIdentity, "fixture@invalid:2222")
    }

    @MainActor
    func testAuthorizedWindowsInteractiveTerminalsResolveAndRecoverIndependently() async throws {
        guard ProcessInfo.processInfo.environment["BAILEY_P4_TEST_SSH_HOST"] == "windows-tailscale" else {
            throw XCTSkip("Requires the authorized Windows SSH test host")
        }
        let host = "windows-tailscale"
        let ssh = "/usr/bin/ssh"
        let base = ["-oBatchMode=yes", "-oStrictHostKeyChecking=yes", "-oConnectTimeout=8"]

        func remote(_ command: String) async throws -> String {
            let task = Task.detached {
                ProcessRemoteCommandRunner.run(
                    sshPath: ssh, arguments: base + ["-S", "none", "--", host, command],
                    stdin: nil, timeout: 12
                )
            }
            let result = await task.value
            _ = try XCTUnwrap(result.status == 0 ? true : nil, String(decoding: result.stderr, as: UTF8.self))
            return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        }

        let identifier = UUID().uuidString.lowercased().prefix(8)
        let fixture = "/tmp/bailey-dock-\(identifier)"
        let local = URL(fileURLWithPath: "/tmp/bailey-dock-\(identifier)", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: local) }
        let left = fixture + "/left with space"
        let right = fixture + "/right 二"
        let changed = fixture + "/left after cd"
        let fresh = fixture + "/next session"
        let created = try await remote("umask 077; mkdir -- \(RemoteCommands.quote(fixture))")
        XCTAssertEqual(created, "")
        addTeardownBlock {
            let check = "rm -rf -- \(RemoteCommands.quote(fixture)); test ! -e \(RemoteCommands.quote(fixture))"
            let result = await Task.detached {
                ProcessRemoteCommandRunner.run(
                    sshPath: ssh, arguments: base + ["-S", "none", "--", host, check],
                    stdin: nil, timeout: 15
                )
            }.value
            XCTAssertEqual(result.status, 0, "Only the test-owned remote root should be removed")
        }
        _ = try await remote("mkdir -- " + [left, right, changed, fresh].map(RemoteCommands.quote).joined(separator: " "))

        func awaitState(_ reason: String, seconds: Int = 15, _ condition: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(seconds))
            while !condition(), clock.now < deadline { try await Task.sleep(for: .milliseconds(35)) }
            _ = try XCTUnwrap(condition() ? true : nil, reason)
        }

        typealias Session = (process: Process, input: Pipe, terminal: TerminalSession, connection: RemoteConnection)
        var sessions: [Session] = []
        defer {
            for session in sessions {
                session.terminal.terminate()
                if session.process.isRunning {
                    Darwin.kill(session.process.processIdentifier, SIGCONT)
                    session.process.terminate()
                    session.process.waitUntilExit()
                }
            }
        }

        func write(_ command: String, to session: Session) throws {
            try session.input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
        }

        func start(_ name: String, directory: String) async throws -> Session {
            let terminal = TerminalSession()
            let socket = local.appendingPathComponent(name)
            let process = Process()
            let input = Pipe()
            process.executableURL = URL(fileURLWithPath: ssh)
            process.arguments = base + ["-tt", "-M", "-S", socket.path, "-oControlPersist=no", "--", host,
                "export TERM=dumb HISTFILE=/dev/null LC_BAILEY_TERMINAL=\(terminal.id.uuidString); "
                    + "exec bash --noprofile --norc -i"]
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let connection = RemoteConnection(user: "", host: host, port: 22, controlSocket: socket,
                                              sshPID: process.processIdentifier)
            let session = (process, input, terminal, connection)
            sessions.append(session)
            try await awaitState("The real Windows control socket must become available") {
                process.isRunning && connection.controlSocketExists
            }
            try write("cd -- \(RemoteCommands.quote(directory))", to: session)
            XCTAssertTrue(terminal.beginRemoteConnection(connection))
            return session
        }

        let a = try await start("a", directory: left)
        let b = try await start("b", directory: right)
        try await awaitState("Interactive MSYS cwd must be discovered from each session's own shell") {
            a.connection.state == .connected && a.connection.workingDirectory == left
                && b.connection.state == .connected && b.connection.workingDirectory == right
        }
        try write("cd -- \(RemoteCommands.quote(changed))", to: a)
        try await awaitState("A real cd in the first PTY must not overwrite the other pane's cwd") {
            a.connection.workingDirectory == changed && b.connection.workingDirectory == right
        }
        let stallStarted = ContinuousClock.now
        XCTAssertEqual(Darwin.kill(a.process.processIdentifier, SIGSTOP), 0)
        try await awaitState("Only the suspended test-owned transport must be declared disconnected") {
            a.connection.state == .disconnected && b.connection.state == .connected
        }
        XCTAssertGreaterThan(stallStarted.duration(to: .now), .seconds(5),
                             "Do not publish a failure after the first remote timeout")
        XCTAssertEqual(a.connection.workingDirectory, changed)
        XCTAssertEqual(b.connection.workingDirectory, right)
        XCTAssertEqual(Darwin.kill(a.process.processIdentifier, SIGCONT), 0)
        try await awaitState("The existing live socket must recover without rebinding either pane") {
            a.connection.state == .connected && a.connection.workingDirectory == changed
                && b.connection.state == .connected
        }
        try write("exit", to: a)
        try await awaitState("An ended SSH process must release only its own binding") {
            !a.process.isRunning && !a.connection.controlSocketExists && a.terminal.remoteConnection == nil
                && b.connection.state == .connected
        }
        let c = try await start("c", directory: fresh)
        try await awaitState("A replacement authenticated session and the original survivor stay independent") {
            c.connection.state == .connected && c.connection.workingDirectory == fresh
                && b.connection.state == .connected && b.connection.workingDirectory == right
        }
    }

    @MainActor
    func testInteractiveMonitorUsesOneChannelPerProbeAndKeepsEachTerminalState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bailey-ssh-watch-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let client = root.appendingPathComponent("ssh")
        try #"""
        #!/bin/sh
        set -eu
        socket=
        mode=
        command=
        config=
        proxy=
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -S) socket=$2; shift ;;
                -O) mode=$2; shift ;;
                -F) config=$2; shift ;;
                ProxyCommand=*) proxy=$1 ;;
                --) shift; command=$1; break ;;
            esac
            shift
        done
        [ -f "$socket" ] || exit 255
        if [ "$mode" = check ]; then
            printf 'check\n' >> "$socket.calls"
            exit 0
        fi
        [ "$config" = /dev/null ] && [ "$proxy" = ProxyCommand=/usr/bin/false ] || exit 88
        tag=$(cat "$socket.tag")
        case "$command" in *"$tag"*) ;; *) exit 87 ;; esac
        reply=$(cat "$socket.reply")
        case "$reply" in
            empty) printf 'empty\n' >> "$socket.calls" ;;
            offline) printf 'offline\n' >> "$socket.calls"; exit 255 ;;
            *) printf 'cwd\n' >> "$socket.calls"; printf '4321 %s\n' "$reply" ;;
        esac
        """#.write(to: client, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: client.path)

        let first = TerminalSession()
        let second = TerminalSession()
        defer {
            first.endRemoteConnection(reason: "monitor fixture ended")
            second.endRemoteConnection(reason: "monitor fixture ended")
            first.terminate()
            second.terminate()
        }

        func reply(_ value: String, to socket: URL) throws {
            try value.write(to: socket.appendingPathExtension("reply"), atomically: true, encoding: .utf8)
        }

        func connection(_ terminal: TerminalSession, name: String, directory: String) throws -> RemoteConnection {
            let socket = root.appendingPathComponent(name)
            try Data().write(to: socket)
            try terminal.id.uuidString.write(to: socket.appendingPathExtension("tag"),
                                             atomically: true, encoding: .utf8)
            try reply(directory, to: socket)
            return RemoteConnection(user: "fixture", host: "fixture.invalid", port: 22,
                                    controlSocket: socket, sshPID: getpid(), sshPath: client.path)
        }

        func calls(_ connection: RemoteConnection) -> [String] {
            let file = connection.controlSocket.appendingPathExtension("calls")
            return (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n")
                .map(String.init) ?? []
        }

        func verify(_ message: String, _ condition: () -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(7))
            while !condition(), clock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try XCTUnwrap(condition() ? true : nil, message)
        }

        let a = try connection(first, name: "one", directory: "/work/alpha")
        let b = try connection(second, name: "two", directory: "/work/beta with spaces")
        XCTAssertEqual(a.workspaceIdentity, "fixture@fixture.invalid")
        XCTAssertNotEqual(a.controlSocket, b.controlSocket)
        XCTAssertTrue(first.beginRemoteConnection(a))
        XCTAssertTrue(second.beginRemoteConnection(b))
        try await verify("Initial handshakes must discover each terminal's own cwd") {
            a.workingDirectory == "/work/alpha" && b.workingDirectory == "/work/beta with spaces"
        }
        XCTAssertEqual(calls(a), ["check", "cwd"], "The established probe must not fork a second local check")
        XCTAssertEqual(calls(b), ["check", "cwd"])

        try reply("empty", to: a.controlSocket)
        try reply("/work/beta after cd", to: b.controlSocket)
        try await verify("An empty successful channel and the other terminal's cd are distinct outcomes") {
            calls(a).contains("empty") && b.workingDirectory == "/work/beta after cd"
        }
        XCTAssertEqual(a.state, .connected)
        XCTAssertEqual(a.workingDirectory, "/work/alpha")

        try reply("offline", to: a.controlSocket)
        try await verify("Observe the first missed remote reply") { calls(a).contains("offline") }
        XCTAssertEqual(a.state, .connected, "One missed remote reply must not flicker offline")
        try await verify("Two missed remote replies confirm a drop") { a.state == .disconnected }
        XCTAssertEqual(calls(a).filter { $0 == "offline" }.count, 2)
        XCTAssertEqual(b.state, .connected)
        XCTAssertEqual(a.workingDirectory, "/work/alpha", "A failed remote probe must not publish a local cwd")

        try reply("/work/alpha after reconnect", to: a.controlSocket)
        try await verify("The same authenticated channel can recover") {
            a.state == .connected && a.workingDirectory == "/work/alpha after reconnect"
        }
        try FileManager.default.removeItem(at: a.controlSocket)
        try await verify("A missing control socket fails independently of SSH output") { a.state == .disconnected }
        XCTAssertEqual(b.state, .connected)
        XCTAssertEqual(b.workingDirectory, "/work/beta after cd")
        XCTAssertEqual(calls(a).filter { $0 == "check" }.count, 1)
        XCTAssertEqual(calls(b).filter { $0 == "check" }.count, 1)
    }

    @MainActor
    func testPrivateSSHServiceHandoffOnlyResolvesSessionsInItsOwningApplication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstOwner = WorkspaceApplication()
        let otherOwner = WorkspaceApplication()
        let first = firstOwner.makeWindow()
        let second = otherOwner.makeWindow()
        first.addLocalFolders([root])
        second.addLocalFolders([root])
        let session = try XCTUnwrap(second.selectedProject?.newSession(directory: root.path))

        let service = BaileySSHService.shared
        let previousOwner = service.application
        let previousNotificationOwner = TerminalNotificationService.shared.application
        defer {
            first.windowClosed()
            second.windowClosed()
            service.application = previousOwner
            TerminalNotificationService.shared.application = previousNotificationOwner
        }
        let environment = service.terminalEnvironment(for: session.id)
        let socket = try XCTUnwrap(environment["BAILEY_SSH_SOCKET"])
        let token = try XCTUnwrap(environment["BAILEY_SSH_TOKEN"])
        let request = BaileySSHRequest(
            token: token,
            terminalID: session.id.uuidString,
            user: "fixture", host: "fixture.invalid", port: 2222, pid: getpid()
        )
        func exchange(_ input: BaileySSHRequest) async throws -> BaileySSHResponse {
            try await Task.detached {
                try BaileySSHSocketServer.exchange(path: socket, request: input, timeout: 3)
            }.value
        }

        // Even a genuine token must not find a session in another window owner.
        firstOwner.connectServices()
        let wrongOwnerResponse = try await exchange(request)
        XCTAssertNil(wrongOwnerResponse.socket)
        XCTAssertNil(session.remoteConnection)

        otherOwner.connectServices()
        let wrongToken = BaileySSHRequest(
            token: "unrecognized", terminalID: request.terminalID,
            user: request.user, host: request.host, port: request.port, pid: request.pid
        )
        let wrongTokenResponse = try await exchange(wrongToken)
        XCTAssertNil(wrongTokenResponse.socket)
        let accepted = try await exchange(request)
        XCTAssertNotNil(accepted.socket)
        XCTAssertEqual(session.remoteConnection?.controlSocket.path, accepted.socket)

        // Closing a window revokes access to its terminal, even when the
        // authenticated token is replayed before the service mapping expires.
        second.windowClosed()
        XCTAssertNil(otherOwner.session(id: session.id))
        let closedWindowResponse = try await exchange(request)
        XCTAssertNil(closedWindowResponse.socket)
    }

}

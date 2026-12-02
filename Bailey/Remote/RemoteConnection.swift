import Darwin
import Foundation
import Observation

enum RemoteConnectionError: Error, LocalizedError {
    case notConnected
    case commandFailed(status: Int32, message: String)
    case socketPathTooLong(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return String(localized: "The remote connection is not available.", table: "Workspace")
        case .commandFailed(let status, let message):
            return message.isEmpty
                ? String(localized: "The remote command failed with status \(status).", table: "Workspace")
                : message
        case .socketPathTooLong(let path):
            return String(localized: "The control socket path is too long: \(path)", table: "Workspace")
        }
    }
}

/// One multiplexed ssh session, shared with the interactive `ssh` the user
/// typed. Bailey never authenticates: the control socket is created by that
/// process, and every command here rides the existing channel.
@MainActor
@Observable
final class RemoteConnection: Identifiable, RemoteCommandRunner {
    nonisolated enum State: Hashable, Sendable {
        case connecting
        case connected
        case disconnected
    }

    nonisolated let id = UUID()
    nonisolated let user: String
    nonisolated let host: String
    nonisolated let port: Int
    /// Created and owned by the user's ssh process; Bailey only names it.
    nonisolated let controlSocket: URL
    /// The interactive ssh itself. The helper `exec`s ssh over its own
    /// process, so the pid it reports stays valid for the session's life.
    nonisolated let sshPID: pid_t
    private nonisolated let sshPath: String

    private(set) var state: State = .connecting
    /// Remote working directory, filled in by the cwd probe.
    var workingDirectory: String?
    /// Unix socket paths are capped at 104 bytes by `sockaddr_un`, which rules
    /// out Application Support. Same `/tmp` convention as the automation
    /// socket, one directory per app process at 0700.
    private static let maximumSocketPathBytes = 104

    nonisolated var destination: String {
        user.isEmpty ? host : "\(user)@\(host)"
    }

    init(user: String, host: String, port: Int, controlSocket: URL, sshPID: pid_t,
         sshPath: String = "/usr/bin/ssh") {
        self.user = user
        self.host = host
        self.port = port
        self.controlSocket = controlSocket
        self.sshPID = sshPID
        self.sshPath = sshPath
        NSLog(
            "bailey: remote connection %@ state connecting (socket %@, ssh pid %d)",
            destination, controlSocket.path, sshPID
        )
    }

    // MARK: - Control socket allocation

    /// Directory holding this app process's control sockets, created 0700.
    static func controlSocketDirectory() throws -> URL {
        let url = URL(
            fileURLWithPath:
                "/tmp/bailey-\(getuid())-\(ProcessInfo.processInfo.processIdentifier)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return url
    }

    /// A fresh control socket path, short enough for `sockaddr_un`.
    static func allocateControlSocket() throws -> URL {
        let directory = try controlSocketDirectory()
        let nonce = UUID().uuidString.prefix(8).lowercased()
        let url = directory.appendingPathComponent("ssh-\(nonce).sock")
        guard url.path.utf8.count <= maximumSocketPathBytes else {
            throw RemoteConnectionError.socketPathTooLong(url.path)
        }
        return url
    }

    // MARK: - State

    func markConnected() {
        guard state != .connected else { return }
        state = .connected
        NSLog("bailey: remote connection %@ state connected", destination)
    }

    func markDisconnected(reason: String) {
        guard state != .disconnected else { return }
        state = .disconnected
        NSLog(
            "bailey: remote connection %@ state disconnected (%@)",
            destination, reason
        )
    }

    /// True while the interactive ssh process still exists. `kill(pid, 0)`
    /// reports `EPERM` for a live process we do not own, which still means
    /// alive; only `ESRCH` means gone.
    nonisolated var isSSHProcessAlive: Bool {
        guard sshPID > 1 else { return false }
        if Darwin.kill(sshPID, 0) == 0 { return true }
        return errno != ESRCH
    }

    /// The master removes its socket when the session ends, so a missing
    /// file is a disconnect Bailey can see without running ssh at all.
    nonisolated var controlSocketExists: Bool {
        FileManager.default.fileExists(atPath: controlSocket.path)
    }

    // MARK: - Multiplex commands

    /// `ssh -S <socket> -O check <destination>`: does the master still answer?
    nonisolated func check(timeout: TimeInterval = 5) async -> Bool {
        let result = await runSSH(
            arguments: controlArguments + ["-O", "check", destination],
            stdin: nil,
            timeout: timeout
        )
        return result.status == 0
    }

    /// The interactive monitor needs a real remote reply, not another
    /// process running a local check. An OpenSSH channel open already checks
    /// its master; the dedicated socket and disabled proxy keep it on that
    /// authenticated transport without consulting user forwards or settings.
    nonisolated func probeWorkingDirectory(terminalTag: String) async throws -> String? {
        try Task.checkCancellation()
        guard controlSocketExists else { throw RemoteConnectionError.notConnected }
        let command = RemoteCommands.shellDiscoveryCommand(terminalTag: terminalTag) + "; :"
        let result = await runSSH(
            arguments: ["-F", "/dev/null"] + channelArguments + [command],
            stdin: nil, timeout: 3
        )
        try Task.checkCancellation()
        if result.status == -2 { throw WorkspaceError.timedOut }
        guard result.status == 0 else {
            throw RemoteConnectionError.commandFailed(
                status: result.status, message: String(decoding: result.stderr, as: UTF8.self)
            )
        }
        return RemoteCommands.parseShellDiscovery(String(decoding: result.stdout, as: UTF8.self))?.directory
    }

    /// Runs one command on the remote over the shared channel.
    ///
    /// `argv` is handed to ssh as the remote command words, which ssh joins
    /// with spaces for the remote login shell to interpret. Callers that have
    /// already built a shell command pass it as a single element.
    ///
    /// A missing master fails the liveness check immediately. The channel
    /// options also forbid a new transport, so a master exiting after that
    /// check cannot make ssh authenticate behind the user's back.
    nonisolated func run(
        _ argv: [String],
        stdin: Data? = nil,
        timeout: TimeInterval = 20
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        try await execute(argv, stdin: stdin, timeout: timeout, limits: nil)
    }

    nonisolated func runLimited(
        _ argv: [String], stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int, stderrLimit: Int
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        try await execute(argv, stdin: stdin, timeout: timeout,
                          limits: (stdout: stdoutLimit, stderr: stderrLimit))
    }

    private nonisolated func execute(
        _ argv: [String], stdin: Data?, timeout: TimeInterval,
        limits: (stdout: Int, stderr: Int)?
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        // Deliberately not gated on `.connected`: the liveness probe has to
        // keep running while the connection is disconnected, or nothing could
        // ever notice it coming back.
        //
        // `-O check` only asks the LOCAL multiplexing master, which answers
        // happily with the network down, so it proves the socket is ours and
        // nothing more. It is kept as the cheap fast-fail; the channel options
        // below prevent a new transport even if the master exits next.
        let started = ProcessInfo.processInfo.systemUptime
        guard timeout > 0 else { throw WorkspaceError.timedOut }
        let reachable: Bool
        if controlSocketExists {
            reachable = await check(timeout: min(5, timeout))
        } else {
            reachable = false
        }
        // An abandoned Diff read must not mark a healthy shared SSH channel
        // disconnected just because its own liveness probe was cancelled.
        try Task.checkCancellation()
        guard reachable else {
            await MainActor.run {
                markDisconnected(reason: "control socket is gone")
            }
            throw RemoteConnectionError.notConnected
        }
        let remaining = timeout - (ProcessInfo.processInfo.systemUptime - started)
        try Task.checkCancellation()
        guard remaining > 0 else { throw WorkspaceError.timedOut }
        let result = await runSSH(
            arguments: channelArguments + argv,
            stdin: stdin, timeout: remaining,
            stdoutLimit: limits?.stdout, stderrLimit: limits?.stderr
        )
        if result.status == -3 { throw WorkspaceError.tooLarge }
        if result.status == -4 { throw CancellationError() }
        return result
    }


    nonisolated private var channelArguments: [String] {
        controlArguments + ["-o", "BatchMode=yes", destination, "--"]
    }

    /// Options naming the shared channel. `-S` is ssh's own "use this control
    /// socket" switch and overrides any ControlPath from a config file.
    nonisolated private var controlArguments: [String] {
        [
            "-S", controlSocket.path, "-p", String(port),
            "-o", "ControlMaster=no", "-o", "ProxyCommand=/usr/bin/false",
        ]
    }


    // MARK: - Process

    /// Runs `/usr/bin/ssh` off the main actor. Bailey always uses the system
    /// client here, never the bundle's helper symlink, which would recurse.
    private nonisolated func runSSH(
        arguments: [String],
        stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int? = nil, stderrLimit: Int? = nil
    ) async -> (status: Int32, stdout: Data, stderr: Data) {
        let sshPath = self.sshPath
        let command = Task.detached(priority: .userInitiated) {
            ProcessRemoteCommandRunner.run(
                sshPath: sshPath, arguments: arguments,
                stdin: stdin, timeout: timeout,
                stdoutLimit: stdoutLimit, stderrLimit: stderrLimit
            )
        }
        return await withTaskCancellationHandler {
            await command.value
        } onCancel: {
            command.cancel()
        }
    }

}

extension RemoteConnection {
    /// Names the machine a file or diff belongs to. The port appears only when
    /// it is not the default, so the common case reads as `user@host`.
    var workspaceIdentity: String {
        port == 22 ? destination : "\(destination):\(port)"
    }
}

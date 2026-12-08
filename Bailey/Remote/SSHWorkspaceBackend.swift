import Darwin
import Foundation

/// Runs one command on the remote machine and returns what it printed.
///
/// Both an interactive connection and a configured SSH host implement this
/// boundary; the workspace does not own their authentication or lifetime.
nonisolated protocol RemoteCommandRunner: Sendable {
    func run(
        _ argv: [String], stdin: Data?, timeout: TimeInterval
    ) async throws -> (status: Int32, stdout: Data, stderr: Data)
    func runLimited(
        _ argv: [String], stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int, stderrLimit: Int
    ) async throws -> (status: Int32, stdout: Data, stderr: Data)
}

extension RemoteCommandRunner {
    func runLimited(
        _ argv: [String], stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int, stderrLimit: Int
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        // Test runners have in-memory output; real SSH runners constrain pipes.
        let result = try await run(argv, stdin: stdin, timeout: timeout)
        guard result.stdout.count <= stdoutLimit, result.stderr.count <= stderrLimit else {
            throw WorkspaceError.tooLarge
        }
        return result
    }
}

/// A remote command that failed, carrying the remote's own message so the
/// panel can show what the remote said rather than a generic failure.
nonisolated struct RemoteCommandFailure: LocalizedError {
    let command: String
    let status: Int32
    let message: String

    var errorDescription: String? {
        message.isEmpty ? "Remote command failed (status \(status))." : message
    }
}

/// Files and Git operations reached through an SSH command runner.
///
/// Every method is a single round trip: build the command with
/// `RemoteCommands`, run it, parse the output.
nonisolated final class SSHWorkspaceBackend: WorkspaceBackend {
    private let runner: RemoteCommandRunner
    private let timeout: TimeInterval

    init(runner: RemoteCommandRunner, timeout: TimeInterval = 10) {
        self.runner = runner
        self.timeout = timeout
    }

    /// Exit codes the built commands use to report a condition precisely,
    /// rather than leaving it to be guessed from an error message.
    private enum ExitCode {
        static let missing: Int32 = 44
        static let exists: Int32 = 45
        static let notRegular: Int32 = 46
        static let changedExternally: Int32 = 47
    }

    // MARK: - Running

    @discardableResult
    private func shell(_ command: String, stdin: Data? = nil) async throws -> Data {
        let result = try await runner.run([command], stdin: stdin, timeout: timeout)
        guard result.status == 0 else {
            throw failure(command: command, result: result)
        }
        return result.stdout
    }

    private func failure(
        command: String, result: (status: Int32, stdout: Data, stderr: Data)
    ) -> Error {
        switch result.status {
        case ExitCode.missing: return WorkspaceError.notFound
        case ExitCode.exists: return CocoaError(.fileWriteFileExists)
        case ExitCode.notRegular:
            return NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        case ExitCode.changedExternally: return WorkspaceError.changedExternally
        default:
            let message = String(decoding: result.stderr, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return RemoteCommandFailure(
                command: command, status: result.status, message: message
            )
        }
    }

    private func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    /// Guards a command so a missing path is reported as `notFound` rather
    /// than as whatever message the tool happened to print.
    private func requiring(_ path: String, _ command: String) -> String {
        "[ -e \(RemoteCommands.quote(path)) ] || exit \(ExitCode.missing); " + command
    }

    // MARK: - Files

    @concurrent func list(directory: String) async throws -> [WorkspaceEntry] {
        let command = requiring(directory, RemoteCommands.listDirectoryCommand(path: directory))
        return RemoteCommands.parseDirectoryListing(try await shell(command))
    }

    /// Re-read visible directories in a single SSH round trip. Failures leave
    /// their keys absent so a disconnected folder keeps its last contents.
    @concurrent func list(directories: [String]) async -> [String: [WorkspaceEntry]] {
        guard !directories.isEmpty else { return [:] }
        let tag = UUID().uuidString
        let commands = directories.enumerated().map { index, directory in
            let quoted = RemoteCommands.quote(directory)
            return (
                name: String(index),
                command: "[ -d \(quoted) ] && "
                    + RemoteCommands.listDirectoryCommand(path: directory) + " 2>/dev/null"
            )
        }
        let script = RemoteCommands.batchCommand(commands, tag: tag)
        guard let response = try? await runner.run(
            ["sh", "-s"], stdin: Data(script.utf8), timeout: timeout
        ), response.status == 0 else { return [:] }
        let parsed = RemoteCommands.parseBatch(response.stdout, tag: tag)
        var result: [String: [WorkspaceEntry]] = [:]
        for (index, directory) in directories.enumerated() {
            guard let entry = parsed[String(index)], entry.status == 0 else { continue }
            result[directory] = RemoteCommands.parseDirectoryListing(entry.stdout)
        }
        return result
    }

    func stat(path: String) async throws -> WorkspaceStat? {
        // A missing path is not an error here: the local backend answers nil.
        let output = try await shell(RemoteCommands.statCommand(path: path) + "; :")
        return RemoteCommands.parseStat(text(output))?.stat
    }

    func readSymlinkDestination(path: String) async throws -> String? {
        let quoted = RemoteCommands.quote(path)
        let output = try await shell("readlink -- \(quoted) 2>/dev/null; :")
        let destination = text(output).trimmingCharacters(in: .newlines)
        return destination.isEmpty ? nil : destination
    }

    /// Reads one byte past the cap so an oversized file can be told apart from
    /// one that happens to be exactly `maxBytes` long.
    func read(path: String, maxBytes: Int) async throws -> Data {
        try await read(path: path, maxBytes: maxBytes, prefixOnly: false)
    }

    func readPrefix(path: String, maxBytes: Int) async throws -> Data {
        try await read(path: path, maxBytes: maxBytes, prefixOnly: true)
    }

    private func read(path: String, maxBytes: Int, prefixOnly: Bool) async throws -> Data {
        try Task.checkCancellation()
        guard maxBytes >= 0, maxBytes < .max, !path.utf8.contains(0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        let quoted = RemoteCommands.quote(path)
        let limit = prefixOnly ? maxBytes : maxBytes + 1
        let command = requiring(path,
            "[ -f \(quoted) ] || exit \(ExitCode.notRegular); head -c \(limit) -- \(quoted)")
        let result = try await runner.runLimited(
            [command], stdin: nil, timeout: timeout,
            stdoutLimit: limit, stderrLimit: 64 << 10)
        guard result.status == 0 else { throw failure(command: command, result: result) }
        if !prefixOnly, result.stdout.count == limit { throw WorkspaceError.tooLarge }
        return result.stdout
    }

    @concurrent func write(path: String, data: Data) async throws {
        let version = WorkspaceFileVersion(data: data)
        try await shell(RemoteCommands.atomicWriteCommand(
            path: path, expectedBytes: version.byteCount, sha256: version.sha256
        ), stdin: data)
    }

    @concurrent func write(path: String, data: Data,
                           ifUnchanged version: WorkspaceFileVersion) async throws {
        let written = WorkspaceFileVersion(data: data)
        try await shell(RemoteCommands.atomicWriteCommand(
            path: path, expectedBytes: written.byteCount, sha256: written.sha256,
            ifUnchanged: version
        ), stdin: data)
    }

    @concurrent func writeNewFile(path: String, data: Data) async throws {
        let version = WorkspaceFileVersion(data: data)
        try await shell(RemoteCommands.atomicWriteCommand(
            path: path, expectedBytes: version.byteCount, sha256: version.sha256,
            exclusive: true
        ), stdin: data)
    }

    func createFile(path: String) async throws {
        try await shell(RemoteCommands.createFileCommand(path: path))
    }

    /// No `-p`: the local backend creates one level and fails when the
    /// directory already exists, and the panel's wording depends on that.
    func createDirectory(path: String) async throws {
        try await shell("mkdir -- \(RemoteCommands.quote(path))")
    }

    /// Copy through a private sibling, then reuse the no-clobber rename path.
    func copy(from: String, to: String) async throws {
        let source = RemoteCommands.quote(from)
        let destination = RemoteCommands.quote(to)
        let parent = (to as NSString).deletingLastPathComponent
        let stage = (parent as NSString).appendingPathComponent(".bailey-copy-" + UUID().uuidString)
        let stagedItem = (stage as NSString).appendingPathComponent("item")
        try await shell("""
            if [ ! -e \(source) ] && [ ! -L \(source) ]; then exit \(ExitCode.missing); fi
            if [ -e \(destination) ] || [ -L \(destination) ]; then exit \(ExitCode.exists); fi
            if [ ! -f \(source) ] && [ ! -d \(source) ] && [ ! -L \(source) ]; then exit 1; fi
            if [ -d \(source) ] && [ ! -L \(source) ]; then
                sourceReal=$(cd \(source) && pwd -P) || exit 1
                parentReal=$(cd \(RemoteCommands.quote(parent)) && pwd -P) || exit 1
                case "$parentReal/" in "$sourceReal/"*) exit 1 ;; esac
            fi
            stage=\(RemoteCommands.quote(stage))
            mkdir -- "$stage" || exit 1
            trap 'rm -rf -- "$stage"' EXIT
            cp -a -- \(source) "$stage/item" || exit 1
            trap - EXIT
            """)
        do {
            try await rename(from: stagedItem, to: to)
        } catch {
            _ = try? await shell("rm -rf -- \(RemoteCommands.quote(stage))")
            throw error
        }
        try await shell("rmdir -- \(RemoteCommands.quote(stage))")
    }

    /// Never overwrite a competing name, including a dangling symlink.
    /// Case-only renames on case-insensitive volumes need a temporary sibling:
    /// equal inodes alone cannot distinguish an alias from two hard links.
    func rename(from: String, to: String) async throws {
        let source = RemoteCommands.quote(from)
        let destination = RemoteCommands.quote(to)
        let nestedDestination = RemoteCommands.quote(
            (to as NSString).appendingPathComponent((from as NSString).lastPathComponent)
        )
        let temporary = RemoteCommands.quote(
            ((from as NSString).deletingLastPathComponent as NSString)
                .appendingPathComponent(".bailey-rename.XXXXXXXX")
        )
        try await shell("""
            if [ ! -e \(source) ] && [ ! -L \(source) ]; then exit \(ExitCode.missing); fi
            sourceID=$(ls -id -- \(source)) || exit \(ExitCode.missing)
            sourceID=${sourceID%% *}
            restoreNested() {
                if [ ! -e \(source) ] && [ ! -L \(source) ] && [ -d \(destination) ]; then
                    nestedID=$(ls -id -- \(nestedDestination) 2>/dev/null) || return 0
                    nestedID=${nestedID%% *}
                    if [ "$nestedID" = "$sourceID" ]; then
                        mv -n -- \(nestedDestination) \(source) || return 1
                    fi
                fi
            }
            verifyDestination() {
                actualID=$(ls -id -- \(destination)) || return 1
                actualID=${actualID%% *}
                if [ "$actualID" != "$sourceID" ]; then
                    restoreNested || return 1
                    return \(ExitCode.exists)
                fi
            }
            if [ -e \(destination) ] || [ -L \(destination) ]; then
                if [ ! \(source) -ef \(destination) ] && [ ! -L \(source) ]; then
                    exit \(ExitCode.exists)
                fi
                temp=$(mktemp -d \(temporary)) || exit 1
                restoreSource() {
                    if [ -e "$temp/item" ] || [ -L "$temp/item" ]; then
                        if [ ! -e \(source) ] && [ ! -L \(source) ]; then
                            mv -n -- "$temp/item" \(source) || :
                        fi
                    fi
                    rmdir "$temp" 2>/dev/null || :
                    restoreNested || :
                }
                trap 'restoreSource' EXIT
                trap 'exit 1' HUP INT TERM
                mv -- \(source) "$temp/item" || exit 1
                if [ -e \(destination) ] || [ -L \(destination) ]; then
                    exit \(ExitCode.exists)
                fi
                mv -n -- "$temp/item" \(destination) || exit 1
                if [ -e "$temp/item" ] || [ -L "$temp/item" ]; then
                    exit \(ExitCode.exists)
                fi
                verifyDestination || exit "$?"
                trap - EXIT HUP INT TERM
                rmdir "$temp"
            else
                mv -n -- \(source) \(destination) || exit 1
                if [ -e \(source) ] || [ -L \(source) ]; then exit \(ExitCode.exists); fi
                verifyDestination || exit "$?"
            fi
            """)
    }

    /// There is no remote Trash: freedesktop trash semantics vary between
    /// distributions, and a file quietly moved somewhere unexpected is worse
    /// than an explicit delete. The caller confirms first.
    func delete(paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        let quoted = paths.map(RemoteCommands.quote).joined(separator: " ")
        // Without -f, a path removed by another process is an error, not a false success.
        try await shell("rm -r -- \(quoted)")
    }

    func discardFingerprint(path: String) async throws -> WorkspaceDiscardFingerprint {
        do {
            let bytes = try await shell(Self.reviewedDiscardCommand(path: path))
            return .entry(text(bytes))
        } catch WorkspaceError.notFound {
            return .missing
        }
    }

    func deleteReviewed(path: String, matching fingerprint: WorkspaceDiscardFingerprint) async throws {
        guard case .entry(let expected) = fingerprint else { throw WorkspaceError.changedExternally }
        try Task.checkCancellation()
        try await shell(Self.reviewedDiscardCommand(path: path, expected: expected))
    }

    /// Keep the comparison and unlink in one command and resolve relative to
    /// the same open working directory. POSIX does not offer compare-and-unlink.
    private static func reviewedDiscardCommand(path: String, expected: String? = nil) -> String {
        let parent = RemoteCommands.quote((path as NSString).deletingLastPathComponent)
        let leaf = RemoteCommands.quote("./" + (path as NSString).lastPathComponent)
        let check = """
            cd \(parent) || exit \(ExitCode.missing)
            entry() {
                [ -e \(leaf) ] || [ -L \(leaf) ] || return \(ExitCode.missing)
                pwd -P || return 1
                (LC_ALL=C stat -c '%d:%i' -- . 2>/dev/null ||
                    LC_ALL=C stat -f '%d:%i' -- . 2>/dev/null) || return 1
                LC_ALL=C stat -c '%d:%i:%f:%s:%y:%z' -- \(leaf) 2>/dev/null ||
                    LC_ALL=C stat -f '%d:%i:%p:%z:%Fm:%Fc' -- \(leaf) 2>/dev/null
            }
            current=$(entry) || exit "$?"
            """
        guard let expected else { return check + "\nprintf '%s' \"$current\"" }
        return check + """

            [ "$current" = \(RemoteCommands.quote(expected)) ] || exit \(ExitCode.changedExternally)
            [ ! -d \(leaf) ] || [ -L \(leaf) ] || exit \(ExitCode.changedExternally)
            rm -- \(leaf)
            """
    }

    // MARK: - Commands

    func run(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?
    ) async throws -> WorkspaceRunResult {
        try await execute(argv: argv, cwd: cwd, env: env, stdin: stdin, timeout: timeout,
                          limits: nil)
    }

    func runLimited(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?, stdoutLimit: Int, stderrLimit: Int
    ) async throws -> WorkspaceRunResult {
        try await execute(argv: argv, cwd: cwd, env: env, stdin: stdin, timeout: timeout,
                          limits: (stdout: stdoutLimit, stderr: stderrLimit))
    }

    private func execute(
        argv: [String], cwd: String?, env: [String: String]?,
        stdin: Data?, timeout: TimeInterval?, limits: (stdout: Int, stderr: Int)?
    ) async throws -> WorkspaceRunResult {
        guard !argv.isEmpty else { throw WorkspaceError.notFound }
        guard env?.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=")
            && !$0.key.utf8.contains(0) && !$0.value.utf8.contains(0) }) ?? true else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }
        var command = ""
        if let cwd { command += "cd \(RemoteCommands.doubleQuote(cwd)) && " }
        if let env, !env.isEmpty {
            let assignments = env.sorted { $0.key < $1.key }.map {
                RemoteCommands.doubleQuote("\($0.key)=\($0.value)")
            }
            command += "env -- " + assignments.joined(separator: " ") + " "
        }
        command += argv.map(RemoteCommands.doubleQuote).joined(separator: " ")

        let result: (status: Int32, stdout: Data, stderr: Data)
        if let limits {
            result = try await runner.runLimited(
                [command], stdin: stdin, timeout: timeout ?? self.timeout,
                stdoutLimit: limits.stdout, stderrLimit: limits.stderr
            )
        } else {
            result = try await runner.run([command], stdin: stdin, timeout: timeout ?? self.timeout)
        }
        return WorkspaceRunResult(
            status: result.status, stdout: result.stdout, stderr: result.stderr
        )
    }
}

/// Shared subprocess execution for independent SSH workspace commands.
nonisolated enum ProcessRemoteCommandRunner {

    static func launch(
        sshPath: String, arguments: [String], stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int? = nil, stderrLimit: Int? = nil
    ) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let result = run(sshPath: sshPath, arguments: arguments, stdin: stdin,
                         timeout: timeout, stdoutLimit: stdoutLimit, stderrLimit: stderrLimit)
        if result.status == -2 { throw WorkspaceError.timedOut }
        if result.status == -3 { throw WorkspaceError.tooLarge }
        if result.status == -4 { throw CancellationError() }
        if result.status == -1 {
            throw RemoteConnectionError.commandFailed(
                status: result.status, message: String(decoding: result.stderr, as: UTF8.self)
            )
        }
        return result
    }

    static func run(
        sshPath: String, arguments: [String], stdin: Data?, timeout: TimeInterval,
        stdoutLimit: Int? = nil, stderrLimit: Int? = nil
    ) -> (status: Int32, stdout: Data, stderr: Data) {
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        // Transfers need an inactivity deadline; ordinary commands still
        // use their original total timeout.
        let streaming = (stdin?.count ?? 0) > 0 || stdoutLimit != nil
        do {
            let result = try LocalWorkspaceBackend.runSync(
                argv: [sshPath] + arguments, cwd: nil, env: environment,
                stdin: stdin, timeout: timeout,
                stdoutLimit: stdoutLimit, stderrLimit: stderrLimit,
                preservePartialOnTimeout: true,
                resetTimeoutOnTransferProgress: streaming
            )
            var details = result.stderr
            if result.status == -2 {
                details.append(Data("\nssh did not respond in time.\n".utf8))
            }
            return (result.status, result.stdout, details)
        } catch is CancellationError {
            return (-4, Data(), Data())
        } catch WorkspaceError.tooLarge {
            return (-3, Data(), Data())
        } catch WorkspaceError.timedOut {
            return (-2, Data(), Data("\nssh did not respond in time.\n".utf8))
        } catch {
            return (-1, Data(), Data(error.localizedDescription.utf8))
        }
    }
}

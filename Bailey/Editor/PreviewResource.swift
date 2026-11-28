import Foundation

nonisolated struct PreviewResource: Sendable {
    let path: String
    let directory: String?
    let backend: any WorkspaceBackend

    // One lazy lookup per resource generation, shared by mounted images and links.
    private let repository = RepositoryRoot()

    private actor RepositoryRoot {
        private var lookup: Task<String?, Never>?
        private var generation: UInt = 0

        deinit { lookup?.cancel() }

        func resolve(for path: String, backend: any WorkspaceBackend) async throws -> String {
            if lookup == nil {
                generation &+= 1
                lookup = Task {
                    let result = await GitCommandExecution.runData(
                        ["rev-parse", "--show-toplevel"], in: (path as NSString).deletingLastPathComponent,
                        timeout: 5, stdoutLimit: 16_384, backend: backend
                    )
                    guard result.status == 0,
                          let value = String(data: result.stdout, encoding: .utf8) else { return nil }
                    let root = value.hasSuffix("\n") ? String(value.dropLast()) : value
                    return root.hasPrefix("/") && !root.utf8.contains(0) ? root : nil
                }
            }
            let request = generation
            let root = await lookup?.value
            if root == nil, generation == request { lookup = nil }
            try Task.checkCancellation()
            guard let root else { throw CocoaError(.fileReadNoPermission) }
            return root
        }
    }

    private func authorizedDirectory() throws -> String {
        guard let directory, LocalPathScope.contains(path, in: directory) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return directory
    }

    private func markdownPath(for url: URL) async throws -> (candidate: String, directory: String) {
        let directory = try authorizedDirectory()
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == nil, components.host == nil,
              !components.path.isEmpty, !components.path.contains("\\"), !components.path.utf8.contains(0),
              components.query == nil || components.query == "raw=true" else {
            throw CocoaError(.fileReadNoPermission)
        }
        if components.path.hasPrefix("/") {
            let root = try await repository.resolve(for: path, backend: backend)
            let candidate = root + components.path
            guard let lexical = LocalPathScope.lexicalPath(candidate),
                  LocalPathScope.contains(lexical, in: root) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return (candidate, directory)
        }
        return ((path as NSString).deletingLastPathComponent + "/" + components.path, directory)
    }

    func read(_ url: URL, maxBytes: Int) async throws -> Data {
        let (candidate, directory) = try await markdownPath(for: url)
        return try await readScoped(candidate, directory: directory, maxBytes: maxBytes)
    }

    func read(path absolutePath: String, maxBytes: Int) async throws -> Data {
        let directory = try authorizedDirectory()
        guard absolutePath.hasPrefix("/"), !absolutePath.contains("\\"), !absolutePath.utf8.contains(0) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try await readScoped(absolutePath, directory: directory, maxBytes: maxBytes)
    }

    // Preserve symlink/.. until the backend resolves the actual file.
    private func readScoped(_ candidate: String, directory: String, maxBytes: Int) async throws -> Data {
        if let local = backend as? LocalWorkspaceBackend {
            return try await local.read(path: candidate, maxBytes: maxBytes, confinedTo: directory)
        }
        return try await remoteResource(candidate, directory: directory, maxBytes: maxBytes)
    }

    func resolvedFile(_ url: URL) async throws -> String {
        let (candidate, directory) = try await markdownPath(for: url)
        if let local = backend as? LocalWorkspaceBackend {
            return try await local.confinedFilePath(candidate, in: directory)
        }
        let bytes = try await remoteResource(candidate, directory: directory, maxBytes: nil)
        guard let resolved = String(data: bytes, encoding: .utf8),
              LocalPathScope.contains(resolved, in: directory) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return resolved
    }

    private func remoteResource(_ candidate: String, directory: String, maxBytes: Int?) async throws -> Data {
        if let maxBytes, maxBytes < 0 || maxBytes == .max { throw WorkspaceError.tooLarge }
        let count = maxBytes.map { String($0 + 1) } ?? ""
        let result = try await backend.runLimited(
            argv: ["sh", "-c", """
                root=$(realpath -- "$1" && printf '.') || exit 1
                root=${root%?}; root=${root%?}
                candidate=$(realpath -- "$2" && printf '.') || exit 1
                candidate=${candidate%?}; candidate=${candidate%?}
                [ -n "$root" ] && [ -d "$root" ] && [ -f "$candidate" ] || exit 1
                case "$candidate" in "${root%/}/"*) ;; *) exit 1;; esac
                if [ -n "$3" ]; then
                    exec 3< "$candidate" || exit 1
                    descriptor=/proc/$$/fd/3
                    [ -f "$descriptor" ] || exit 1
                    opened=$(realpath -- "$descriptor" && printf '.') || exit 1
                    opened=${opened%?}; opened=${opened%?}
                    case "$opened" in "${root%/}/"*) ;; *) exit 1;; esac
                    [ "$descriptor" -ef "$opened" ] || exit 1
                    head -c "$3" <&3
                else
                    relative=${candidate#"${root%/}/"}
                    printf '%s/%s' "${1%/}" "$relative"
                fi
                """, "bailey-preview", directory, candidate, count],
            cwd: nil, env: nil, stdin: nil, timeout: 25, stdoutLimit: maxBytes.map { $0 + 1 } ?? 16_384,
            stderrLimit: 16_384
        )
        guard result.status == 0 else { throw CocoaError(.fileReadNoPermission) }
        if let maxBytes, result.stdout.count > maxBytes { throw WorkspaceError.tooLarge }
        return result.stdout
    }
}

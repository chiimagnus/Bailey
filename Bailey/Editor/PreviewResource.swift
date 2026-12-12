import Foundation

nonisolated struct PreviewResource: Sendable {
    let path: String
    let directory: String?
    let backend: any WorkspaceBackend

    /// Takes a scoped repository-relative path, never a worktree path.
    private struct Version: Sendable {
        let id = UUID()
        let label: String
        let read: @Sendable (String, Int) async throws -> Data
    }
    private let version: Version?
    private var readVersion: (@Sendable (String, Int) async throws -> Data)? { version?.read }
    var isPinnedVersion: Bool { version != nil }
    var versionID: UUID? { version?.id }
    var versionLabel: String? { version?.label }

    init(path: String, directory: String?, backend: any WorkspaceBackend,
         versionLabel: String = "Git",
         readVersion: (@Sendable (String, Int) async throws -> Data)? = nil) {
        self.path = path
        self.directory = directory
        self.backend = backend
        self.version = readVersion.map { Version(label: versionLabel, read: $0) }
    }

    private init(path: String, directory: String, backend: any WorkspaceBackend, version: Version) {
        self.path = path
        self.directory = directory
        self.backend = backend
        self.version = version
    }

    struct AssetVersion: Sendable {
        let bytes: WorkspaceFileVersion
        let localFile: LocalWorkspaceBackend.ReadableFile?
    }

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
            let root = if readVersion != nil { directory }
                       else { try await repository.resolve(for: path, backend: backend) }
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

    func read(path absolutePath: String, maxBytes: Int, prefixOnly: Bool = false) async throws -> Data {
        let directory = try authorizedDirectory()
        guard absolutePath.hasPrefix("/"), !absolutePath.contains("\\"), !absolutePath.utf8.contains(0) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try await readScoped(absolutePath, directory: directory, maxBytes: maxBytes, prefixOnly: prefixOnly)
    }

    func revalidate(_ url: URL, maxBytes: Int, previous: AssetVersion?) async throws
        -> (replacement: Data?, version: AssetVersion) {
        let (candidate, directory) = try await markdownPath(for: url)
        return try await revalidateScoped(candidate, directory: directory, maxBytes: maxBytes, previous: previous)
    }

    func revalidate(path absolutePath: String, maxBytes: Int, previous: AssetVersion?) async throws
        -> (replacement: Data?, version: AssetVersion) {
        let directory = try authorizedDirectory()
        guard absolutePath.hasPrefix("/"), !absolutePath.contains("\\"), !absolutePath.utf8.contains(0) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try await revalidateScoped(absolutePath, directory: directory, maxBytes: maxBytes, previous: previous)
    }

    @concurrent private func revalidateScoped(
        _ candidate: String, directory: String, maxBytes: Int, previous: AssetVersion?
    ) async throws -> (replacement: Data?, version: AssetVersion) {
        let bytes: Data
        let localFile: LocalWorkspaceBackend.ReadableFile?
        if readVersion != nil {
            bytes = try await readScoped(candidate, directory: directory, maxBytes: maxBytes)
            localFile = nil
        } else if let backend = backend as? LocalWorkspaceBackend {
            let sample = try await backend.revalidatePreviewFile(
                candidate, maxBytes: maxBytes, confinedTo: directory, previous: previous?.localFile)
            if let data = sample.data {
                bytes = data
            } else if let previous {
                return (nil, previous)
            } else {
                throw WorkspaceError.changedExternally
            }
            localFile = sample.file
        } else {
            // No comparable descriptor stamp is available through SSH. Compare
            // the exact bytes from the bounded, confined read, not size/mtime.
            bytes = try await remoteResource(candidate, directory: directory, maxBytes: maxBytes)
            localFile = nil
        }
        try Task.checkCancellation()
        let version = AssetVersion(bytes: WorkspaceFileVersion(data: bytes), localFile: localFile)
        return (previous?.bytes == version.bytes ? nil : bytes, version)
    }

    // Preserve symlink/.. until the backend resolves the actual file.
    private func readScoped(_ candidate: String, directory: String, maxBytes: Int, prefixOnly: Bool = false) async throws -> Data {
        if let readVersion {
            guard let normalized = LocalPathScope.lexicalPath(candidate),
                  normalized != directory, LocalPathScope.contains(normalized, in: directory) else {
                throw CocoaError(.fileReadNoPermission)
            }
            let prefix = directory.hasSuffix("/") ? directory : directory + "/"
            return try await readVersion(String(normalized.dropFirst(prefix.count)), maxBytes)
        }
        if let local = backend as? LocalWorkspaceBackend {
            return try await local.read(path: candidate, maxBytes: maxBytes, confinedTo: directory, prefixOnly: prefixOnly)
        }
        return try await remoteResource(candidate, directory: directory, maxBytes: maxBytes, prefixOnly: prefixOnly)
    }

    private func navigationCandidate(_ action: MarkdownNavigation) async throws -> (candidate: String, directory: String) {
        let candidate: String
        let directory: String
        switch action {
        case .sourcePath(let path), .htmlPath(let path, _):
            directory = try authorizedDirectory()
            guard !path.isEmpty, !path.hasPrefix("~"), !path.hasPrefix("//"),
                  !path.contains("\\"), !path.utf8.contains(0) else { throw CocoaError(.fileReadNoPermission) }
            candidate = path.hasPrefix("/") ? path : (self.path as NSString).deletingLastPathComponent + "/" + path
        case .sourceURL(let url) where url.isFileURL:
            guard !isPinnedVersion else { throw CocoaError(.fileReadNoPermission) }
            directory = try authorizedDirectory()
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.host == nil || components.host == "" || components.host == "localhost",
                  components.query == nil, components.path.hasPrefix("/"),
                  !components.path.contains("\\"), !components.path.utf8.contains(0) else {
                throw CocoaError(.fileReadNoPermission)
            }
            candidate = components.path
        case .reader(let url), .sourceURL(let url):
            (candidate, directory) = try await markdownPath(for: url)
        }
        return (candidate, directory)
    }

    func resolvedNavigation(_ action: MarkdownNavigation) async throws -> (path: String, location: MarkdownFileLocation?) {
        guard !isPinnedVersion else { throw CocoaError(.fileReadNoPermission) }
        let (candidate, directory) = try await navigationCandidate(action)
        do {
            return (try await confinedFile(candidate, directory: directory), nil)
        } catch WorkspaceError.notFound {
            guard let (path, location) = MarkdownFileLocation.split(candidate) else { throw WorkspaceError.notFound }
            return (try await confinedFile(path, directory: directory), location)
        }
    }

    /// Resolve and read a linked document in the exact same immutable Git
    /// scope, never through the checkout's stat/read or a newer index.
    @concurrent func linkedVersion(_ action: MarkdownNavigation, limit: @Sendable (String) -> Int) async throws
        -> (resource: PreviewResource, data: Data, version: WorkspaceFileVersion, location: MarkdownFileLocation?) {
        guard let version else { throw CocoaError(.fileReadNoPermission) }
        let (candidate, directory) = try await navigationCandidate(action)
        func read(_ path: String, location: MarkdownFileLocation?) async throws
            -> (resource: PreviewResource, data: Data, version: WorkspaceFileVersion, location: MarkdownFileLocation?) {
            guard let normalized = LocalPathScope.lexicalPath(path),
                  normalized != directory, LocalPathScope.contains(normalized, in: directory)
            else { throw CocoaError(.fileReadNoPermission) }
            let resource = PreviewResource(path: normalized, directory: directory, backend: backend, version: version)
            let bytes = try await resource.read(path: normalized, maxBytes: limit(normalized))
            try Task.checkCancellation()
            return (resource, bytes, WorkspaceFileVersion(data: bytes), location)
        }
        do { return try await read(candidate, location: nil) }
        catch WorkspaceError.notFound {
            guard let (path, location) = MarkdownFileLocation.split(candidate) else { throw WorkspaceError.notFound }
            return try await read(path, location: location)
        }
    }

    private func confinedFile(_ candidate: String, directory: String) async throws -> String {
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

    private func remoteResource(_ candidate: String, directory: String, maxBytes: Int?, prefixOnly: Bool = false) async throws -> Data {
        if let maxBytes, maxBytes < 0 || maxBytes == .max { throw WorkspaceError.tooLarge }
        let limit = maxBytes.map { $0 + (prefixOnly ? 0 : 1) }
        let count = limit.map(String.init) ?? ""
        let result = try await backend.runLimited(
            argv: ["sh", "-c", """
                root=$(realpath -- "$1" && printf '.') || exit 1
                root=${root%?}; root=${root%?}
                candidate=$(realpath -- "$2" && printf '.') || exit 1
                candidate=${candidate%?}; candidate=${candidate%?}
                [ -n "$root" ] && [ -d "$root" ] || exit 1
                case "$candidate" in "${root%/}/"*) ;; *) exit 1;; esac
                if [ ! -e "$candidate" ]; then
                    [ ! -L "$2" ] && [ -d "${candidate%/*}" ] && [ -x "${candidate%/*}" ] && exit 2
                    exit 1
                fi
                [ -f "$candidate" ] || exit 1
                exec 3< "$candidate" || exit 1
                descriptor=/proc/$$/fd/3
                [ -f "$descriptor" ] || exit 1
                opened=$(realpath -- "$descriptor" && printf '.') || exit 1
                opened=${opened%?}; opened=${opened%?}
                case "$opened" in "${root%/}/"*) ;; *) exit 1;; esac
                [ "$descriptor" -ef "$opened" ] || exit 1
                if [ -n "$3" ]; then
                    head -c "$3" <&3
                else
                    relative=${opened#"${root%/}/"}
                    printf '%s/%s' "${1%/}" "$relative"
                fi
                """, "bailey-preview", directory, candidate, count],
            cwd: nil, env: nil, stdin: nil, timeout: 25, stdoutLimit: max(1, limit ?? 16_384),
            stderrLimit: 16_384
        )
        if result.status == 2 { throw WorkspaceError.notFound }
        guard result.status == 0 else { throw CocoaError(.fileReadNoPermission) }
        if let maxBytes, result.stdout.count > maxBytes { throw WorkspaceError.tooLarge }
        return result.stdout
    }
}
